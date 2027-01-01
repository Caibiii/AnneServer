/**
 * smoker.sp —— Smoker AI（原 ai_smoker3.sp + stocks_smoker.sp）
 *
 * 负责：
 *   - 连跳与空中速度修正、拉人时视角控制；
 *   - 立即拉人（ai_smoker3_imm_pull）：进入舌头射程且可见时把 MoveToAttackPosition 行为切成 TongueVictim；
 *   - 无技能不后退（ai_smoker3_anti_retreat）：接管 SmokerRetreatToCover，改为持续 BOT_CMD_MOVE 追击；
 *   - 行为树 hook（OnActionCreated），目标统一读取 l4d_target_override；
 *
 * 合并改动：
 *   - 删除 stocks_smoker.sp 中从未被调用的函数（isAiTank/Boomer/.../Spitter 判定、clientPush、
 *     hasSightOfSurvivor、getClosestSurvivor、clientIsVisibleToClient、dumpSigPattern 等，目标统一走 l4d_target_override）；
 *   - IsAiSmoker / angleNormalize / floatIsNan 统一由 core.sp 提供；
 *   - Smoker_TraceWallFilter 改名 Smoker_TraceWallFilter（与 Charger 同名过滤器区分），定义保留在本文件；
 *   - Logger 实例改名 g_LogSmoker；g_hSdkGetRunTopSpeed 与 Charger 共用 core.sp 中的同一个句柄。
 */
// 将插件日志前缀改成自己插件的日志前缀
#define SMOKER_LOG_PREFIX "Ai-Smoker3"

// 统一 gamedata 文件名由 core.sp 提供（GAMEDATA = "ai_suite"）
#define SIG_SMOKER_MOVE_2_ATTACK_POSITION			"SmokerMoveToAttackPosition::SmokerMoveToAttackPosition"
#define SMOKER_SIG_GET_RUN_TOP_SPEED						"CTerrorPlayer::GetRunTopSpeed"
#define SIG_SMOKER_MOVE_2_ATTACK_POSITION_UPDATE	"SmokerMoveToAttackPosition::Update"
#define SIG_SMOKER_TONGUE_VICTIM					"SmokerTongueVictim::SmokerTongueVictim"

#define ACT_NAME_MOVE_TO_ATTACK_POSITION			"SmokerMoveToAttackPosition"
#define ACT_NAME_TONGUE_VICTIM						"SmokerTongueVictim"
#define ACT_NAME_RETREAT							"SmokerRetreatToCover"
#define ACT_NAME_MOVETO								"BehaviorMoveTo"

#define ACT_SIZE_TONGUE_VICTIM						72	// 0x48u

#define DEFAULT_TONGUE_RANGE						750.0
#define DEFAULT_SMOKER_TONGUE_DELAY					1.5		// smoker_tongue_delay 默认值

// CommandABot 的目标点不可达时的回退步长 (朝自身方向退这么多再试一次)
#define CHASE_CMD_FALLBACK_STEP						120.0

// TongueVictim 行为挂上后会 Vocalize("SmokerZombie.Warn") 并且把 Smoker 钉在原地,
// 如果这次吐舌最终没吐出去, 行为被结束/重建时就会再叫一次, 表现就是"一直叫还吐不出来".
// 所以吐舌前摇 (smoker_tongue_delay) 结束后再多等这么久还没咬到人, 就判定这次失败, 主动结束行为
#define TONGUE_ACTION_WAIT_MARGIN					0.5
// 吐舌失败后这段时间内不强行挂 TongueVictim / 不冻结移动, 避免无间隔地重复 "叫一声->失败->再叫"
#define TONGUE_FORCE_BACKOFF						2.0

// 固定参数（原 ConVar 默认值）
#define SMOKER_BHOP_IMPULSE 90.0			// 连跳加速度
#define SMOKER_BHOP_MIN_SPEED 200.0			// 允许连跳的最小速度
#define SMOKER_BHOP_MAX_SPEED 400.0			// 连跳时的最大速度
#define SMOKER_BHOP_MIN_DIST 75.0			// 允许连跳的最小距离
#define SMOKER_BHOP_MAX_DIST 9999.0			// 允许连跳的最大距离
#define SMOKER_BHOP_SIDE_MIN_ANG 15.0			// 连跳方向最小左右侧偏角度
#define SMOKER_BHOP_SIDE_MAX_ANG 30.0			// 连跳方向最大左右侧偏角度
#define SMOKER_BHOP_NO_VISION_MAX_ANG 75.0		// 无视野时速度与视角前向允许连跳的最大夹角
#define SMOKER_AIR_VEC_MODIFY_DEGREE 50.0		// 空中速度方向与目标方向超过此角度开始修正
#define SMOKER_AIR_VEC_MODIFY_MAX_DEGREE 105.0		// 超过此角度放弃修正
#define SMOKER_AIR_VEC_MODIFY_INTERVAL 0.3		// 空中速度修正间隔
#define SMOKER_ANTI_RETREAT_REFRESH 0.25		// 无技能追击时强制追击命令下发间隔
#define SMOKER_ANTI_RETREAT_STOP_DIST 0.0		// 保留常量占位: 追击始终朝生还者当前位置走, 不再停在身后保持距离
#define SMOKER_CHASE_MIN_GOAL_DIST 0.0			// 已经贴近到生还者这个距离内就不再继续往前推 (追击不会往后退)
#define SMOKER_STILL_SPEED 25.0				// 判定原地不动的水平速度阈值
#define SMOKER_STUCK_TIME 2.0				// 持续不动多久记录卡住日志
#define SMOKER_DRIVE_STUCK_TIME 0.6			// 0.6 秒内实际位移不足阈值就判定没在走, 改为 usercmd 驱动
#define SMOKER_DRIVE_PROGRESS 20.0			// 手动驱动时距离减少/锚点位移超过该值算有进展
#define SMOKER_DRIVE_NO_PROGRESS 1.0			// 手动驱动连续多久没靠近就放弃, 交给 CommandABot 绕路
#define SMOKER_MELEE_SHOVE_DIST 90.0			// 技能冷却时进入该距离就右键推击输出
#define SMOKER_MELEE_SHOVE_INTERVAL 0.75		// 两次右键推击的最小间隔
#define SMOKER_MELEE_SHOVE_HOLD 0.12			// 每次右键按下保持的时长
#define SMOKER_READY_IDLE_RESCUE 1.5			// 技能就绪但持续不动多久后重新拉起攻击行为
#define SMOKER_READY_RESCUE_INTERVAL 3.0		// 两次重新拉起的最小间隔
#define SMOKER_READY_RESCUE_KEEP 0.3			// 重新拉起后这段时间内不 RESET, 让行为树有机会转换
#define SMOKER_LOG_LEVEL 1				// 日志记录级别，1=关闭

// ConVars（仅开关）
ConVar
	g_cvEnableBhop,
	g_cvSmokerBhopNoVision,
	g_cvImmPull,
	g_cvPullBackVision,
	g_cvSmokerAntiRetreat,
	g_cvSmokerMeleeShove,
	g_cvStopSmokerWarnSnd;

ConVar
	cvTongueRange,
	cvSmokerTongueDelay;

bool
	g_bTongueRangeHooked;

float
	g_fTongueRange;


Logger g_LogSmoker;

ActionConstructor
	g_hSmokerMove2AtkPosConstructor;

Handle
	g_hSdkSmokerTongueVictim;
enum struct AiSmoker {
	float	m_vecMoveToPos[3];			// 当前无技能追击的目标位置
	float	m_flLastMoveToTime;			// 上次移动到目标位置的时间, 用于更新追击位置
	float	m_flLastAirModifyTime;		// 上次防止连跳过头空中速度修正时间
	bool	m_bIsVisible2Target;		// 当前目标是否可见
	bool 	m_bToggleSide;				// 连跳时方向是否向左偏移, 若向左偏移, 则下次连跳向右偏移
	float	m_flLastAtkBtnPressTime;	// 上次按下攻击键的时间, 用于判断是否可以进行攻击
	bool	m_bChaseForced;				// 是否已经下发过 BOT_CMD_MOVE 强制追击命令 (需要 BOT_CMD_RESET 撤销)
	float	m_flLastChaseCmdTime;		// 上次下发强制追击命令的时间
	float	m_flStillSince;				// 开始持续没有位移的时间, 0 = 当前在移动
	bool	m_bStuckLogged;				// 这次卡住是否已经记录过日志
	bool	m_bDriveLogged;				// 这次卡住是否已经记录过手动驱动日志
	float	m_flDriveUntil;				// 手动驱动持续到什么时候
	float	m_flDriveDist;				// 手动驱动时上一次与目标的距离
	float	m_flDriveDistTime;			// 上次距离变化的时间
	float	m_flDriveRetryTime;			// 手动驱动判定走不通后, 在这之前不再尝试
	float	m_flDriveAnchorTime;			// 上一次记录位移锚点的时间, 用来判断是不是原地打转/没挪窝
	float	m_flDriveAnchorPos[3];			// 位移锚点位置
	float	m_flLastRescueTime;			// 上次技能就绪却不动时重新拉起攻击行为的时间
	float	m_flLastActionTick;			// 上一次已知行为回调的时间, 用于判断行为树是不是空了
	int		m_iMove2AtkTarget;			// SmokerMoveToAttackPosition 行为当前对应的目标（检测 target override 切换目标）
	int		m_iTongueAction;			// 正在监控的 TongueVictim 行为地址
	float	m_flTongueActionStart;		// 该 TongueVictim 行为开始 (发出警告音) 的时间
	float	m_flTongueForceBlockUntil;	// 在这之前不再强行挂 TongueVictim / 不冻结移动 (吐舌失败回退)
	float	m_flLastTongueCreateTime;	// 上次强制创建 TongueVictim 行为的时间
	int		m_iTongueAbility;			// 已确认的 ability_tongue 实体索引缓存
	float	m_flLastShoveTime;			// 上次按右键推击的时间

	void initData() {
		this.m_vecMoveToPos = NULL_VECTOR;
		this.m_flLastMoveToTime = 0.0;
		this.m_flLastAirModifyTime = 0.0;
		this.m_bIsVisible2Target = false;
		this.m_bToggleSide = false;
		this.m_flLastAtkBtnPressTime = 0.0;
		this.m_bChaseForced = false;
		this.m_flLastChaseCmdTime = 0.0;
		this.m_flStillSince = 0.0;
		this.m_bStuckLogged = false;
		this.m_bDriveLogged = false;
		this.m_flDriveUntil = 0.0;
		this.m_flDriveDist = 0.0;
		this.m_flDriveDistTime = 0.0;
		this.m_flDriveRetryTime = 0.0;
		this.m_flDriveAnchorTime = 0.0;
		this.m_flDriveAnchorPos = NULL_VECTOR;
		this.m_flLastRescueTime = 0.0;
		this.m_flLastActionTick = 0.0;
		this.m_iMove2AtkTarget = -1;
		this.m_iTongueAction = 0;
		this.m_flTongueActionStart = 0.0;
		this.m_flTongueForceBlockUntil = 0.0;
		this.m_flLastTongueCreateTime = 0.0;
		this.m_iTongueAbility = -1;
		this.m_flLastShoveTime = 0.0;
	}
}
AiSmoker g_AiSmokers[MAXPLAYERS + 1];



void Smoker_OnPluginStart() {

	// bhop enable?
	g_cvEnableBhop = CreateConVar("ai_smoker3_bhop", "0", "是否允许Smoker进行连跳操作", CVAR_FLAGS, true, 0.0, true, 1.0);
	// Smoker can continue to bhop when he has no target survivor's sight
	g_cvSmokerBhopNoVision = CreateConVar("ai_smoker3_bhop_no_vision", "0", "是否允许无目标视野情况下进行连跳操作", CVAR_FLAGS, true, 0.0, true, 1.0);
	// allowed for Smoker to fire his tongue immediately once the target distance is less than tongue_range
	g_cvImmPull = CreateConVar("ai_smoker3_imm_pull", "1", "是否允许Smoker与目标距离一旦满足TongueRange立刻拉人", CVAR_FLAGS, true, 0.0, true, 1.0);
	// allow Smoker to turn it's vision to behind when he is pulling survivor
	g_cvPullBackVision = CreateConVar("ai_smoker3_pull_back_vision", "0", "是否允许Smoker拉人时视角转向背后", CVAR_FLAGS, true, 0.0, true, 1.0);

	// prevent smoker from retreating to cover when he has no ability?
	g_cvSmokerAntiRetreat = CreateConVar("ai_smoker3_anti_retreat", "1", "是否防止Smoker无技能时逃跑 (将无技能逃跑改为追击)", CVAR_FLAGS, true, 0.0, true, 1.0);
	// Smoker tongue on cooldown: go melee/shove survivors with right click
	g_cvSmokerMeleeShove = CreateConVar("ai_smoker3_melee_shove", "1", "是否允许Smoker舌头冷却时靠近生还者用右键推击输出", CVAR_FLAGS, true, 0.0, true, 1.0);

	// stop the warning sound effect when Smoker is about to fire his tongue?
	g_cvStopSmokerWarnSnd = CreateConVar("ai_smoker3_stop_warn_snd", "0", "是否停止Smoker准备吐舌时发出的警告音效", CVAR_FLAGS, true, 0.0, true, 1.0);

	g_LogSmoker = new Logger(SMOKER_LOG_PREFIX, SMOKER_LOG_LEVEL);

	// 添加声音 Hook
	AddNormalSoundHook(sndHookSmokerWarn);

	if (g_bLateLoad) {
		for (int i = 1; i <= MaxClients; i++) {
			if (!IsAiSmoker(i))
				continue;
			g_AiSmokers[i].initData();
		}
	}

}

void Smoker_OnAllPluginsLoaded() {
	// gamedata 已在主入口 Core_LoadGameData() 中统一加载，这里直接使用共享句柄 g_hSuiteGameData
	GameData hGamedata = g_hSuiteGameData;

	// ============================================================
	// Read action constructor of action'SmokerMoveToAttackPosition'
	// ============================================================
	g_hSmokerMove2AtkPosConstructor = ActionConstructor.SetupFromConf(hGamedata, SIG_SMOKER_MOVE_2_ATTACK_POSITION);
	if (!g_hSmokerMove2AtkPosConstructor)
		SetFailState("Failed to find signature: %s in gamedata file: %s.", SIG_SMOKER_MOVE_2_ATTACK_POSITION, GAMEDATA);
	
	// ============================================================
	// Read SDK function 'CTerrorPlayer::GetRunTopSpeed'
	// ============================================================
	if (g_hSdkGetRunTopSpeed == null)
	{
		StartPrepSDKCall(SDKCall_Entity);
		PrepSDKCall_SetFromConf(hGamedata, SDKConf_Signature, SMOKER_SIG_GET_RUN_TOP_SPEED);
		PrepSDKCall_SetReturnInfo(SDKType_Float, SDKPass_Plain);
		g_hSdkGetRunTopSpeed = EndPrepSDKCall();
		if (!g_hSdkGetRunTopSpeed)
			SetFailState("Failed to find signature: %s in gamedata file: %s.", SMOKER_SIG_GET_RUN_TOP_SPEED, GAMEDATA);
	}

	// ============================================================
	// Search for action constructor of 'SmokerTongueVictim'
	// ============================================================
	OS_Type osType = GetOSType();
	if (osType == OS_windows) {
		// 获取父函数入口地址
		Address pSmokerMove2AtkPosUpdate = hGamedata.GetMemSig(SIG_SMOKER_MOVE_2_ATTACK_POSITION_UPDATE);
		if (pSmokerMove2AtkPosUpdate == Address_Null)
			SetFailState("Failed to find signature address: %s in gamedata file: %s.", SIG_SMOKER_MOVE_2_ATTACK_POSITION_UPDATE, GAMEDATA);
		// 读取 call SmokerTongueVictim 语句距离父函数起始位置的偏移量
		int offset = hGamedata.GetOffset(SIG_SMOKER_TONGUE_VICTIM);
		if (offset < 0)
			SetFailState("Failed to get offset of signature: %s in gamedata file: %s.", SIG_SMOKER_TONGUE_VICTIM, GAMEDATA);
		// E8 imm32, 从 call 指令首地址 +1 字节位置读入 SmokerTongueVictim 函数入口地址的偏移量
		Address pCall = pSmokerMove2AtkPosUpdate + view_as<Address>(offset);
		int rel = LoadFromAddress(pCall + view_as<Address>(1), NumberType_Int32);
		// 计算入口地址
		Address pFunc = pCall + view_as<Address>(5) + view_as<Address>(rel);
		StartPrepSDKCall(SDKCall_Raw);
		PrepSDKCall_SetAddress(pFunc);
		PrepSDKCall_AddParameter(SDKType_CBaseEntity, SDKPass_Pointer);
		g_hSdkSmokerTongueVictim = EndPrepSDKCall();
	} else {
		// Linux and Mac
		StartPrepSDKCall(SDKCall_Raw);
		PrepSDKCall_SetFromConf(hGamedata, SDKConf_Signature, SIG_SMOKER_TONGUE_VICTIM);
		PrepSDKCall_AddParameter(SDKType_CBaseEntity, SDKPass_Pointer);
		g_hSdkSmokerTongueVictim = EndPrepSDKCall();
	}
	if (!g_hSdkSmokerTongueVictim)
		SetFailState("Failed to find signature address: %s in gamedata file: %s.", SIG_SMOKER_TONGUE_VICTIM, GAMEDATA);

}

void Smoker_OnConfigsExecuted() {
	if (!cvTongueRange)
		cvTongueRange = FindConVar("tongue_range");
	g_fTongueRange = !cvTongueRange ? DEFAULT_TONGUE_RANGE : cvTongueRange.FloatValue;
	// OnConfigsExecuted 每张图都会执行：只挂一次 change hook，避免换图后重复注册回调
	if (cvTongueRange && !g_bTongueRangeHooked)
	{
		cvTongueRange.AddChangeHook(cvTongueRangeChangeHook);
		g_bTongueRangeHooked = true;
	}
	if (!cvSmokerTongueDelay)
		cvSmokerTongueDelay = FindConVar("smoker_tongue_delay");
}

void Smoker_OnPluginEnd() {
	if (cvTongueRange != null && g_bTongueRangeHooked)
	{
		cvTongueRange.RemoveChangeHook(cvTongueRangeChangeHook);
		g_bTongueRangeHooked = false;
	}
	RemoveNormalSoundHook(sndHookSmokerWarn);
	delete g_LogSmoker;
	// g_hSdkGetRunTopSpeed 与 g_hSuiteGameData 由主入口统一释放
	delete g_hSdkSmokerTongueVictim;
	delete g_hSmokerMove2AtkPosConstructor;
}

void Smoker_OnEventPlayerSpawn(Event event) {
	static int client;
	client = GetClientOfUserId(event.GetInt("userid"));
	if (!IsAiSmoker(client))
		return;
	
	// 复活/刷出后旧的强制追击命令必须撤销, 否则新生的 Smoker 会直接往旧目标跑
	resetSmokerChaseCommand(client);
	g_AiSmokers[client].initData();
}

Action sndHookSmokerWarn(int clients[MAXPLAYERS], int& numClients, char sample[PLATFORM_MAX_PATH], int& entity,
						int& channel, float& volume, int& level, int& pitch, int& flags, char soundEntry[PLATFORM_MAX_PATH], int& seed) {
	if (entity <= 0 || entity > MaxClients || !IsAiSmoker(entity))
		return Plugin_Continue;
	if (g_cvStopSmokerWarnSnd.BoolValue &&
		((StrContains(sample, "Smoker_Warn", false) >= 0) || (StrContains(sample, "Smoker_LaunchTongue", false) >= 0))) {
		return Plugin_Stop;
	}
	return Plugin_Continue;
}

void cvTongueRangeChangeHook(ConVar convar, const char[] oldValue, const char[] newValue) {
	g_fTongueRange = convar.FloatValue;
}

// ============================================================
// 冷却期间手动驱动 (最后兜底)
// ============================================================

/**
* 技能没好却站着不动时, 直接在 usercmd 上替他按前进键, 朝目标走过去
* 行为树里的攻击位等待 / TongueVictim 等行为会自己把 bot 停住并覆盖 CommandABot,
* 只有改 usercmd 不会被行为树覆盖; 只在前面的追击命令确实没让 Smoker 动起来时生效
* @param client Smoker 索引
* @param buttons 本次 usercmd 的按键
* @param vel 本次 usercmd 的前进/侧移速度
* @param angles 本次 usercmd 的视角
* @return bool 是否修改了 usercmd
**/
stock bool driveSmokerTowardTarget(int client, int &buttons, float vel[3], float angles[3]) {
	if (!IsAiSmoker(client) || !g_cvSmokerAntiRetreat.BoolValue)
		return false;

	// 正在拉人 / 正挂着舌头行为等出手, 都不许动
	if (isPullingSomeone(client) || g_AiSmokers[client].m_iTongueAction != 0) {
		g_AiSmokers[client].m_flDriveUntil = 0.0;
		g_AiSmokers[client].m_flDriveDist = 0.0;
		g_AiSmokers[client].m_flDriveDistTime = 0.0;
		return false;
	}

	if (L4D_IsPlayerStaggering(client) || GetEntityMoveType(client) != MOVETYPE_WALK) {
		g_AiSmokers[client].m_flDriveUntil = 0.0;
		g_AiSmokers[client].m_flDriveDist = 0.0;
		g_AiSmokers[client].m_flDriveDistTime = 0.0;
		return false;
	}
	if (GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1) {
		g_AiSmokers[client].m_flDriveUntil = 0.0;
		g_AiSmokers[client].m_flDriveDist = 0.0;
		g_AiSmokers[client].m_flDriveDistTime = 0.0;
		return false;
	}

	static int target;
	if (!resolveSmokerChaseTarget(client, target)) {
		g_AiSmokers[client].m_flDriveUntil = 0.0;
		g_AiSmokers[client].m_flDriveDist = 0.0;
		g_AiSmokers[client].m_flDriveDistTime = 0.0;
		return false;
	}

	static float pos[3], targetPos[3], vDir[3], vAng[3], len, now;
	GetClientAbsOrigin(client, pos);
	GetClientEyePosition(target, targetPos);
	MakeVectorFromPoints(pos, targetPos, vDir);
	vDir[2] = 0.0;
	len = GetVectorLength(vDir);
	now = GetGameTime();

	// 已经到自己该停的距离并且看得到目标了, 不用再往前推
	static bool visible;
	visible = L4D2_IsVisibleToPlayer(client, TEAM_INFECTED, 0, 0, targetPos);
	if (len <= SMOKER_CHASE_MIN_GOAL_DIST && visible) {
		g_AiSmokers[client].m_flDriveUntil = 0.0;
		g_AiSmokers[client].m_flDriveDist = 0.0;
		g_AiSmokers[client].m_flDriveDistTime = 0.0;
		return false;
	}

	// 刚才直线走过去也没靠近 (被墙/障碍挡住), 这段时间先让 CommandABot 绕路
	if (now < g_AiSmokers[client].m_flDriveRetryTime) {
		g_AiSmokers[client].m_flDriveDist = len;
		g_AiSmokers[client].m_flDriveDistTime = now;
		return false;
	}

	static bool driving;
	driving = now < g_AiSmokers[client].m_flDriveUntil;

	if (driving) {
		// 已经在驱动: 只要还在靠近就继续推, 避免走两帧停一帧; 距离持续不缩短说明被挡住, 放手交给 CommandABot
		if (len < g_AiSmokers[client].m_flDriveDist - SMOKER_DRIVE_PROGRESS) {
			g_AiSmokers[client].m_flDriveDist = len;
			g_AiSmokers[client].m_flDriveDistTime = now;
		} else if (now - g_AiSmokers[client].m_flDriveDistTime > SMOKER_DRIVE_NO_PROGRESS) {
			g_AiSmokers[client].m_flDriveUntil = 0.0;
			g_AiSmokers[client].m_flDriveRetryTime = now + 0.8;
			g_AiSmokers[client].m_flDriveDist = len;
			g_AiSmokers[client].m_flDriveDistTime = now;
			g_LogSmoker.debugAll("Smoker(%N) drive blocked (distance stuck at %.0f), hand back to CommandABot", client, len);
			return false;
		}
	} else {
		// 没有在驱动: 看与目标的距离是不是在持续缩短 (而不是只看速度/位移大小)。
		// 原生逃跑行为也会让 Smoker 走起来, 只看位移会误以为它在正常追击;
		// 距离不缩短甚至变远 (往掩体跑) 就立刻用 usercmd 接管, 把它朝目标方向推
		if (g_AiSmokers[client].m_flDriveDistTime <= 0.0) {
			g_AiSmokers[client].m_flDriveDist = len;
			g_AiSmokers[client].m_flDriveDistTime = now;
			return false;
		}
		if (len < g_AiSmokers[client].m_flDriveDist - SMOKER_DRIVE_PROGRESS) {
			g_AiSmokers[client].m_flDriveDist = len;
			g_AiSmokers[client].m_flDriveDistTime = now;
			return false;
		}
		// 距离在变远 (正在往掩体/反方向跑) 直接接管; 原地不动则等一小段确认时间
		static bool movingAway;
		movingAway = (len > g_AiSmokers[client].m_flDriveDist + SMOKER_DRIVE_PROGRESS);
		if (!movingAway && now - g_AiSmokers[client].m_flDriveDistTime < SMOKER_DRIVE_STUCK_TIME)
			return false;

		g_AiSmokers[client].m_flDriveDist = len;
		g_AiSmokers[client].m_flDriveDistTime = now;
	}
	g_AiSmokers[client].m_flDriveUntil = now + 0.25;

	GetVectorAngles(vDir, vAng);

	// 引擎按视角方向计算前进方向, 把视角转到目标方向再给前进量就是朝目标走
	angles[0] = 0.0;
	angles[1] = vAng[1];
	angles[2] = 0.0;
	buttons &= ~(IN_BACK | IN_MOVELEFT | IN_MOVERIGHT | IN_DUCK | IN_JUMP);
	buttons |= IN_FORWARD;
	vel[0] = 450.0;
	vel[1] = 0.0;

	// 兜底: 另类 AI 行为会把 bot 自己停住, usercmd 的速度对特感 bot 不一定生效,
	// 直接按目标方向改一次水平速度, 保证就算 CommandABot 命令也被原生行为抵消它也会往前走
	if (len < 1.0)
		return false;
	static float pushVel[3], curVel[3];
	pushVel = vDir;
	NormalizeVector(pushVel, pushVel);
	ScaleVector(pushVel, 300.0);
	GetEntPropVector(client, Prop_Data, "m_vecVelocity", curVel);
	pushVel[2] = curVel[2];
	if (pushVel[2] > 300.0)
		pushVel[2] = 300.0;
	TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, pushVel);

	if (!g_AiSmokers[client].m_bDriveLogged) {
		g_AiSmokers[client].m_bDriveLogged = true;
		g_LogSmoker.debugAll("Smoker(%N) is retreating/pinned, drive him toward %N by usercmd (%.0f away)", client, target, len);
	}
	return true;
}

// ============================================================
// 技能冷却时靠近右键推击输出
// ============================================================
stock bool trySmokerMeleeShove(int client, int target, float dist, int &buttons, float angles[3]) {
	if (!g_cvSmokerMeleeShove.BoolValue || !IsAiSmoker(client))
		return false;
	if (!isChaseTargetUsable(target) || isPullingSomeone(client))
		return false;
	if (L4D_IsPlayerStaggering(client) || GetEntityMoveType(client) != MOVETYPE_WALK)
		return false;

	// 技能已经就绪 (且不在吐舌失败回退期) 时优先交给舌头攻击, 不抢输出
	if (isSmokerReadyToAttack(client) && GetGameTime() >= g_AiSmokers[client].m_flTongueForceBlockUntil)
		return false;

	// 必须先靠近到推击距离内并且能看到目标, 避免隔墙空挥
	if (dist > SMOKER_MELEE_SHOVE_DIST || !g_AiSmokers[client].m_bIsVisible2Target)
		return false;

	static float now;
	now = GetGameTime();
	if (g_AiSmokers[client].m_flLastShoveTime <= 0.0
		|| now - g_AiSmokers[client].m_flLastShoveTime >= SMOKER_MELEE_SHOVE_INTERVAL) {
		g_AiSmokers[client].m_flLastShoveTime = now;
	}
	if (now - g_AiSmokers[client].m_flLastShoveTime > SMOKER_MELEE_SHOVE_HOLD)
		return false;

	// 推击前把视角对准目标
	static float pos[3], targetPos[3], vDir[3], vAng[3];
	GetClientAbsOrigin(client, pos);
	GetClientEyePosition(target, targetPos);
	MakeVectorFromPoints(pos, targetPos, vDir);
	vDir[2] = 0.0;
	GetVectorAngles(vDir, vAng);
	angles[0] = 0.0;
	angles[1] = vAng[1];
	angles[2] = 0.0;

	buttons |= IN_ATTACK2;
	return true;
}

// ============================================================
// Main
// ============================================================
Action Smoker_OnPlayerRunCmd(int client, int& buttons, int& impulse, float vel[3], float angles[3]) {
	if (!IsAiSmoker(client))
		return Plugin_Continue;

	// 无技能追击看门狗: 不依赖行为树 hook, 每帧兜底一次, 防止行为树重新决策时又跑向掩体
	// tongueReady: -1=未计算, 0=冷却中, 1=已就绪（本帧复用，避免重复解析 ability 实体）
	static int tongueReady;
	tongueReady = -1;
	checkSmokerAntiRetreat(client, tongueReady);

	// 行为树死不放手 (攻击位等待 / TongueVictim) 时, 直接驱动输入朝目标走
	static bool driven;
	driven = driveSmokerTowardTarget(client, buttons, vel, angles);

	static int target;
	if (!resolveSmokerChaseTarget(client, target))
		return driven ? Plugin_Changed : Plugin_Continue;

	static float pos[3], targetPos[3], dist;
	GetClientAbsOrigin(client, pos);
	GetClientEyePosition(target, targetPos);
	dist = GetVectorDistance(pos, targetPos);
	
	static bool visible;
	visible = L4D2_IsVisibleToPlayer(client, TEAM_INFECTED, 0, 0, targetPos);
	g_AiSmokers[client].m_bIsVisible2Target = visible;

	// 技能没CD, 且生还符合使用技能条件: 原地停下来吐舌头, 不再连跳和移动
	if (isSmokerCanUseTongueNow(client, target, dist, tongueReady)) {
		stopSmokerMoveForTongue(client, buttons, vel);
		return Plugin_Changed;
	}

	// 技能冷却/回退期间: 追到生还者身边后用右键推击输出
	if (trySmokerMeleeShove(client, target, dist, buttons, angles))
		driven = true;

	// 无法立刻攻击时, 判断是否允许进行连跳操作
	checkeEnableBhop(client, target, buttons, pos, targetPos, dist, visible);
	// 是否允许拉人时视角转向背后
	checkShouldBackVision(client);

	return driven ? Plugin_Changed : Plugin_Continue;
}

// 缓存并校验 Smoker 的 ability_tongue 实体：只在实体变化或失效时查一次 classname
stock int getTongueAbilityEnt(int client) {
	static int ability;
	ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
	if (ability <= 0 || !IsValidEdict(ability)) {
		g_AiSmokers[client].m_iTongueAbility = -1;
		return -1;
	}
	if (ability == g_AiSmokers[client].m_iTongueAbility)
		return ability;

	static char clsName[32];
	GetEntityClassname(ability, clsName, sizeof(clsName));
	if (strcmp(clsName, "ability_tongue", false) != 0)
		return -1;
	g_AiSmokers[client].m_iTongueAbility = ability;
	return ability;
}

/**
* 检测目标是否进入到 tongue_range 范围内
* @param client Smoker 客户端索引
* @param target 目标索引
* @param dist 传入的检测距离
* @return bool 是否进入攻击范围
**/
stock bool isTargetEnterAttackRange(int client, const float dist) {
	// 调用方 isSmokerCanUseTongueNow 已校验 client/target；这里只做距离与视野判定
	if (!g_AiSmokers[client].m_bIsVisible2Target)
		return false;
	// 保留一点余量
	return dist <= (g_fTongueRange * 0.8);
}

/**
* 舌头技能 (ability_tongue) 当前是否真的把 target 锁定为可吐目标
* 原生 SmokerTongueVictim::Update 在 smoker_tongue_delay 前摇结束后, 第一件事就是检查
* CTongue::HasAbilityTarget() (= m_potentialTarget 有效且该生还者还活着), 不满足就直接 Done("Lost my target"),
* 舌头根本不会吐出去; 然后行为树重建 TongueVictim 又会再触发一次 Vocalize("SmokerZombie.Warn"),
* 这就是"一直叫却吐不出来"的原因.
* 另外 m_tongueState != 0 说明舌头已经不在嘴里 (正在吐/拉人/回收), 也不能算可用.
* @param client Smoker 客户端索引
* @param target 目标索引
* @return bool 舌头技能是否已锁定该目标且处于可吐状态
**/
stock bool isTongueAbilityHasTarget(int client, int target) {
	static int ability;
	ability = getTongueAbilityEnt(client);
	if (ability <= 0)
		return false;
	// 舌头已经在外面 (extending / attached / misfire ...): 不能再次进入吐舌行为
	if (GetEntProp(ability, Prop_Send, "m_tongueState") != 0)
		return false;

	// 与原生 SmokerTongueVictim::Update 的判断保持一致: 舌头扫描 (TongueTargetScan) 当前锁定的生还者必须是 target
	return GetEntPropEnt(ability, Prop_Send, "m_potentialTarget") == target;
}

/**
* 是否已经符合"立刻使用技能(吐舌头)"的条件: 技能没CD + 生还者可见、进入 tongue_range 且处于可攻击状态
* + 舌头技能已经真正锁定了该生还者 (m_potentialTarget == target)
* 满足时 Smoker 应该原地停下来吐舌头, 不允许再连跳和移动
* @param client Smoker 客户端索引
* @param target 目标索引
* @param dist 传入的检测距离
* @return bool 是否可立刻吐舌头
**/
stock bool isSmokerCanUseTongueNow(int client, int target, const float dist, int readyOverride = -1) {
	if (!IsAiSmoker(client))
		return false;
	// 刚吐舌失败过, 回退时间内不要强行冻结/挂吐舌行为, 先把移动还给行为树
	if (GetGameTime() < g_AiSmokers[client].m_flTongueForceBlockUntil)
		return false;
	if (!isSmokerReadyToAttack(client, readyOverride) || !isChaseTargetUsable(target))
		return false;
	if (!isTargetEnterAttackRange(client, dist))
		return false;
	return isTongueAbilityHasTarget(client, target);
}

/**
* 已符合立刻使用技能的条件: 清掉移动/跳跃输入并把水平速度刹停, 让 Smoker 原地站定吐舌头
* @param client Smoker 客户端索引
* @param buttons 本次 usercmd 的按键
* @param vel 本次 usercmd 的移动输入 (forwardmove / sidemove / upmove)
**/
stock void stopSmokerMoveForTongue(int client, int& buttons, float vel[3]) {
	// 先撤销可能还挂着的强制追击命令, 避免 BOT_CMD_MOVE 继续驱动它跑
	resetSmokerChaseCommand(client);

	// 清掉移动/跳跃按键与 usercmd 里的移动输入
	buttons &= ~(IN_FORWARD | IN_BACK | IN_MOVELEFT | IN_MOVERIGHT | IN_JUMP | IN_DUCK);
	vel[0] = 0.0;
	vel[1] = 0.0;
	vel[2] = 0.0;

	// 把当前水平速度也直接清零, 连跳在空中的惯性同样原地停住 (保留垂直速度, 空中会自然落地)
	static float vecVel[3];
	GetEntPropVector(client, Prop_Data, "m_vecVelocity", vecVel);
	if (vecVel[0] != 0.0 || vecVel[1] != 0.0) {
		vecVel[0] = 0.0;
		vecVel[1] = 0.0;
		TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vecVel);
	}
}

// ============================================================
// Pulling Survivor Turn Vision Back 拉人时是否允许视角转向身后
// ============================================================
Action checkShouldBackVision(int client) {
	if (!g_cvPullBackVision.BoolValue)
		return Plugin_Continue;
	
	static int animSeq;
	animSeq = GetEntProp(client, Prop_Send, "m_nSequence");
	// Smoker 拉人时, 30 ACT_HOP, 把人拉到面前后 31 ACT_LEAP
	if (animSeq < 0 || (animSeq != L4D2_ACT_HOP && animSeq != L4D2_ACT_LEAP))
		return Plugin_Continue;

	static int victim;
	victim = GetEntPropEnt(client, Prop_Send, "m_tongueVictim");
	if (!IsValidSurvivor(victim) || !IsPlayerAlive(victim))
		return Plugin_Continue;

	static float pos[3], targetPos[3], vDir[3];
	GetClientAbsOrigin(client, pos);
	GetClientAbsOrigin(victim, targetPos);
	MakeVectorFromPoints(pos, targetPos, vDir);
	GetVectorAngles(vDir, vDir);
	vDir[1] += 180.0;
	vDir[1] = angleNormalize(vDir[1]);
	
	TeleportEntity(client, NULL_VECTOR, vDir, NULL_VECTOR);
	return Plugin_Continue;
}

/**
* 检查 Smoker 是否处于拉人状态
* @param client 客户端索引
* @return bool 是否处于拉人状态
**/
stock bool isPullingSomeone(int client) {
	if (!IsAiSmoker(client))
		return false;

	// 舌头已经吐出去并咬住了生还者: 只要 m_tongueVictim 有效就是拉人状态
	// 不能再靠 m_nSequence 比较 L4D2_ACT_HOP / L4D2_ACT_LEAP: 那是 activity 枚举值,
	// 不是 Smoker 模型的 sequence 编号, 正常移动/待机时也可能刚好撞上这两个数字,
	// 一旦误判成"正在拉人", 防逃跑的追击和 usercmd 兜底会被整体跳过, 表现出来就是还会逃跑
	static int victim;
	victim = GetEntPropEnt(client, Prop_Send, "m_tongueVictim");
	if (IsValidSurvivor(victim) && IsPlayerAlive(victim)
		&& GetEntPropEnt(victim, Prop_Send, "m_tongueOwner") == client)
		return true;

	return false;
}

/**
* 检查 Smoker 技能是否冷却完毕
* @param client 客户端索引
* @return bool 是否冷却完毕
**/
stock bool isSmokerReadyToAttack(int client, int knownReady = -1) {
	if (knownReady >= 0)
		return knownReady == 1;
	if (!IsAiSmoker(client))
		return false;

	int ability = getTongueAbilityEnt(client);
	if (ability <= 0)
		return false;
	
	static float timestamp;
	timestamp = GetEntPropFloat(ability, Prop_Send, "m_timestamp");
	return GetGameTime() >= timestamp;
}

// ============================================================
// Bhop 连跳操作
// ============================================================
Action checkeEnableBhop(int client, int target, int& buttons, const float pos[3], const float targetPos[3], const float dist, const bool visible) {
	// 调用方 Smoker_OnPlayerRunCmd 已完成 IsAiSmoker / 目标校验，且已经确认当前不能立刻吐舌
	if (!g_cvEnableBhop.BoolValue || !IsValidSurvivor(target))
		return Plugin_Continue;
	// 无生还视野不允许连跳
	if (!g_cvSmokerBhopNoVision.BoolValue && !visible)
		return Plugin_Continue;
	if (dist < SMOKER_BHOP_MIN_DIST || dist > SMOKER_BHOP_MAX_DIST)
		return Plugin_Continue;

	if (L4D_IsPlayerStaggering(client))
		return Plugin_Continue;

	if (GetEntityMoveType(client) == MOVETYPE_LADDER || GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1)
		return Plugin_Continue;
	
	static float vecVel[3], speed;
	GetEntPropVector(client, Prop_Data, "m_vecVelocity", vecVel);
	speed = GetHorizontalSpeed(vecVel);
	if (speed < SMOKER_BHOP_MIN_SPEED)
		return Plugin_Continue;

	static float vAbsVelVec[3], vTargetAbsVelVec[3];
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", vAbsVelVec);
	GetEntPropVector(target, Prop_Data, "m_vecAbsVelocity", vTargetAbsVelVec);

	if (IsClientOnGround(client) && smokerNextTickPosCheck(client, visible)) {
		static float vPredict[3], vDir[3], vFwd[3], vRight[3];
		// 不可见目标的情况下, 使用当前速度向量角度进行连跳加速
		if (!visible) {
			static float flatVel[3];
			flatVel = vecVel;
			flatVel[2] = 0.0;
			GetVectorAngles(flatVel, vDir);
			GetAngleVectors(vDir, vFwd, vRight, NULL_VECTOR);
		} else {
			// 计算目标下一帧的位置, 然后根据这个位置进行连跳加速
			AddVectors(targetPos, vTargetAbsVelVec, vPredict);
			MakeVectorFromPoints(pos, vPredict, vDir);
			vDir[2] = 0.0;
			// 水平方向为零时不能用 NormalizeVector: 零向量归一化会退化成 (0,0,1),
			// 再乘上速度就是纯向上速度, 会把 Smoker 直接推上天
			if (GetVectorLength(vDir) < 1.0)
				return Plugin_Continue;
			NormalizeVector(vDir, vDir);
			// vFwd 为加速度方向向量, vDir 为到目标方向向量
			vFwd = vDir;
			// 增加水平偏移让跳跃轨迹稍微左右摆动
			if (SMOKER_BHOP_SIDE_MAX_ANG > 0.0) {
				static float vFwdAng[3], yawOff;
				GetVectorAngles(vFwd, vFwdAng);
				yawOff = GetRandomFloatInRange(SMOKER_BHOP_SIDE_MIN_ANG, SMOKER_BHOP_SIDE_MAX_ANG);
				if (!g_AiSmokers[client].m_bToggleSide)
					yawOff = -yawOff;
				g_AiSmokers[client].m_bToggleSide = !g_AiSmokers[client].m_bToggleSide;
				// 应用水平方向偏移
				vFwdAng[1] = angleNormalize(vFwdAng[1] + yawOff);
				// 转回向量
				GetAngleVectors(vFwdAng, vFwd, NULL_VECTOR, NULL_VECTOR);
			}
		}
		// 连跳加速度只作用于水平方向, 不能带垂直分量
		vFwd[2] = 0.0;
		if (GetVectorLength(vFwd) < 0.001)
			return Plugin_Continue;
		NormalizeVector(vFwd, vFwd);

		buttons |= IN_DUCK;
		buttons |= IN_JUMP;

		static bool fwdOnly, backOnly, leftOnly, rightOnly;
		fwdOnly = ((buttons & IN_FORWARD) && !(buttons & IN_BACK));
		backOnly = ((buttons & IN_BACK) && !(buttons & IN_FORWARD));
		leftOnly = ((buttons & IN_LEFT) && !(buttons & IN_RIGHT));
		rightOnly = ((buttons & IN_RIGHT) && !(buttons & IN_LEFT));

		// Smoker 在有生还者视野时可能也会向后走, 因此要 IN_FORWARD 和 IN_BACK 要分开处理
		if (fwdOnly) {
			if (!visible) {
				// 无生还者视野, vFwd 为当前速度方向, 使用当前速度方向作为加速度方向
				ScaleVector(vFwd, SMOKER_BHOP_IMPULSE);
				AddVectors(vAbsVelVec, vFwd, vAbsVelVec);
				if (vAbsVelVec[2] > 300.0)
					vAbsVelVec[2] = 300.0;
				TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vAbsVelVec);
			} else {
				// 有生还者视野, 向前时, 替换水平速度, 保留当前垂直速度, 达到轨迹左右摆动效果
				// 之前这里错误地 Teleport vFwd (z=0), 会破坏跳跃高度; 并且如果水平方向退化会直接向上飞
				ScaleVector(vFwd, (speed + SMOKER_BHOP_IMPULSE));
				vFwd[2] = vAbsVelVec[2];
				if (vFwd[2] > 300.0)
					vFwd[2] = 300.0;
				TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vFwd);
			}
		} else if (backOnly && (vecVel[0] > 0.0 && vecVel[1] > 0.0)) {
			vFwd[0] = vecVel[0];
			vFwd[1] = vecVel[1];
			vFwd[2] = 0.0;
			NormalizeVector(vFwd, vFwd);
			ScaleVector(vFwd, SMOKER_BHOP_IMPULSE);
			AddVectors(vAbsVelVec, vFwd, vAbsVelVec);
			// 向后连跳, 使用当前速度方向作为加速度方向
			if (vAbsVelVec[2] > 300.0)
				vAbsVelVec[2] = 300.0;
			TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vAbsVelVec);
		} else {
			static float baseFwd[3];
			if (fwdOnly) {
				baseFwd[0] = vFwd[0];
				baseFwd[1] = vFwd[1];
				baseFwd[2] = 0.0;
			} else if (backOnly && (vecVel[0] > 0.0 && vecVel[1] > 0.0)) {
				baseFwd[0] = vecVel[0];
				baseFwd[1] = vecVel[1];
				baseFwd[2] = 0.0;
			} else {
				baseFwd[0] = vDir[0];
				baseFwd[1] = vDir[1];
				baseFwd[2] = 0.0;
			}
			GetVectorCrossProduct({0.0, 0.0, 1.0}, baseFwd, vRight);
			if (GetVectorLength(vRight) < 1.0)
				return Plugin_Changed;
			NormalizeVector(vRight, vRight);
			// 避免左右键同时按下仍触发侧向加速
			if (rightOnly ^ leftOnly) {
				ScaleVector(vRight, SMOKER_BHOP_IMPULSE * (rightOnly ? 1.0 : -1.0));
				AddVectors(vAbsVelVec, vRight, vAbsVelVec);
				if (vAbsVelVec[2] > 300.0)
					vAbsVelVec[2] = 300.0;
				TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vAbsVelVec);
			}
		}
		return Plugin_Changed;
	}

	// 检查空速是否大于限制速度
	if (speed > SMOKER_BHOP_MAX_SPEED) {
		NormalizeVector(vecVel, vecVel);
		ScaleVector(vecVel, SMOKER_BHOP_MAX_SPEED);
		SetEntPropVector(client, Prop_Data, "m_vecVelocity", vecVel);
	}
	// 在空中的时候, 检查是否连跳过头
	static float angle, vDir[3], vAbsVelVecCpy[3];
	vAbsVelVecCpy = vAbsVelVec;
	NormalizeVector(vAbsVelVec, vAbsVelVec);
	MakeVectorFromPoints(pos, targetPos, vDir);
	if (GetHorizontalDistance(targetPos, pos) < 1.0)
		return Plugin_Continue;
	vDir[2] = 0.0;
	NormalizeVector(vDir, vDir);
	vAbsVelVec[2] = 0.0;

	static float dx, dz, pitch;
	dx = GetHorizontalDistance(targetPos, pos);
	dz = targetPos[2] - pos[2];
	pitch = RadToDeg(ArcTangent(dz / dx));
	// 如果玩家处在Smoker上方或者下方, 俯仰角大于 45 度, 放弃速度修正
	// if target is above or below Smoker, pitch > 45°, give up air velocity vector direction modify
	if (pitch > 45.0)
		return Plugin_Continue;

	// 计算夹角, 夹角不超过范围, 且可视, 没有按后退键才允许修正
	angle = RadToDeg(ArcCosine(GetVectorDotProduct(vAbsVelVec, vDir)));
	if (visible
		&& angle > SMOKER_AIR_VEC_MODIFY_DEGREE && angle < SMOKER_AIR_VEC_MODIFY_MAX_DEGREE
		&& GetEngineTime() - g_AiSmokers[client].m_flLastAirModifyTime > SMOKER_AIR_VEC_MODIFY_INTERVAL
		&& ((buttons & IN_FORWARD) && !(buttons & IN_BACK))) {
			g_LogSmoker.debugAll("%N triggered air speed modify, current vector angle: %.2f", client, angle);
			static float runTopSpeed;
			runTopSpeed = SDKCall(g_hSdkGetRunTopSpeed, client);
			ScaleVector(vDir, runTopSpeed + SMOKER_BHOP_IMPULSE);
			g_LogSmoker.debugAll("%N's run top speed: %.2f, speed vec len: %.2f, new vector length: %.2f", client, runTopSpeed, speed, GetVectorLength(vDir));
			vDir[2] = vAbsVelVecCpy[2];
			if (vDir[2] > 300.0)
				vDir[2] = 300.0;
			// 应用新的速度方向
			TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vDir);
			g_AiSmokers[client].m_flLastAirModifyTime = GetEngineTime();
	}

	return Plugin_Continue;
}

stock bool smokerNextTickPosCheck(int client, bool visible) {
	static float vMins[3], vMaxs[3];
	GetClientMins(client, vMins);
	GetClientMaxs(client, vMaxs);

	static float pos[3], endPos[3], vecVel[3], speed;
	GetClientAbsOrigin(client, pos);
	GetEntPropVector(client, Prop_Data, "m_vecVelocity", vecVel);
	speed = GetVectorLength(vecVel);
	NormalizeVector(vecVel, vecVel);
	// 为下一帧检测的位置留出一些余量 (bbox 宽度 + 3), endPos 为下一帧位置
	ScaleVector(vecVel, speed + FloatAbs(vMaxs[0] - vMins[0]) + 3.0);
	AddVectors(pos, vecVel, endPos);
	pos[2] += 10.0;
	endPos[2] += 10.0;

	// 射线检测
	static Handle hTrace;
	hTrace = TR_TraceHullFilterEx(pos, endPos, {-36.0, -36.0, 10.0}, {36.0, 36.0, 72.0}, MASK_PLAYERSOLID, Smoker_TraceWallFilter, client);
	if (TR_DidHit(hTrace)) {
		// 防止下次连跳速度方向撞墙 (速度方向与墙的法向量垂直为 180 度)
		static float rayEndPos[3], hitNormal[3];
		TR_GetEndPosition(rayEndPos, hTrace);
		TR_GetPlaneNormal(hTrace, hitNormal);
		NormalizeVector(hitNormal, hitNormal);
		NormalizeVector(vecVel, vecVel);
		if (RadToDeg(ArcCosine(GetVectorDotProduct(hitNormal, vecVel))) > 165.0) {
			delete hTrace;
			return false;
		}
	}

	if (!visible) {
		// 无视野情况, 计算视角与速度向量夹角, 若太大则禁止连跳
		static float eyeAng[3], dir[3], angle;
		GetClientEyeAngles(client, eyeAng);
		GetAngleVectors(eyeAng, dir, NULL_VECTOR, NULL_VECTOR);
		NormalizeVector(dir, dir);
		NormalizeVector(vecVel, vecVel);
		dir[2] = vecVel[2] = 0.0;
		angle = RadToDeg(ArcCosine(GetVectorDotProduct(dir, vecVel)));
		if (floatIsNan(angle) || angle > SMOKER_BHOP_NO_VISION_MAX_ANG) {
			delete hTrace;
			return false;
		}
	}

	delete hTrace;
	// 检测下一帧向下的位置是否会死亡
	static float downPos[3];
	downPos = endPos;
	downPos[2] -= 99999.0;
	hTrace = TR_TraceHullFilterEx(endPos, downPos, {-16.0, -16.0, 0.0}, {16.0, 16.0, 0.0}, MASK_PLAYERSOLID, Smoker_TraceWallFilter, client);
	// 太高了, 返回 false
	if (!TR_DidHit(hTrace)) {
		delete hTrace;
		return false;
	}

	static int hitEnt;
	hitEnt = TR_GetEntityIndex(hTrace);
	if (IsValidEntity(hitEnt)) {
		static char className[32];
		GetEntityClassname(hitEnt, className, sizeof(className));
		if (strcmp(className, "trigger_hurt", false) == 0) {
			delete hTrace;
			return false;
		}
	}
	delete hTrace;
	return true;
}

// ============================================================
// Actions Hook 是否启用无技能追击
// ============================================================
void Smoker_OnActionCreated(BehaviorAction action, int actor, const char[] name) {
	if (!IsAiSmoker(actor))
		return;

	// 防止 Smoker 舌头被切断后卡在 TongueVictim 行为; 同时监控这条行为是否"只叫不吐"
	if (strcmp(name, ACT_NAME_TONGUE_VICTIM, false) == 0) {
		action.OnUpdate = onSmokerTongueVictimOnUpdate;
		// 新行为: 清掉旧地址记录, 让 OnUpdate 里按当前行为重新开始计时
		g_AiSmokers[actor].m_iTongueAction = 0;
		g_AiSmokers[actor].m_flTongueActionStart = 0.0;
	}

	if (g_cvImmPull.BoolValue) {
		// Smoker 进入 tongue_range 范围内立刻将 MoveToAttackPosition 行为替换为 TongueVictim 行为, 令其吐舌头
		if (strcmp(name, ACT_NAME_MOVE_TO_ATTACK_POSITION, false) == 0) {
			action.OnUpdate = onSmokerMoveToAtkPosOnUpdate;
			g_AiSmokers[actor].m_iMove2AtkTarget = GetSITarget(actor);
		}
	}

	// 技能冷却期间不吐舌头, 但也不能站在攻击位干等: 在原生更新之后补一条追击命令
	if (g_cvSmokerAntiRetreat.BoolValue) {
		if (strcmp(name, ACT_NAME_MOVE_TO_ATTACK_POSITION, false) == 0) {
			action.OnUpdatePost = onSmokerAtkPosMovePost;
		}
	}

	if (g_cvSmokerAntiRetreat.BoolValue) {
		// Smoker 正在逃跑的时候, hook 每帧更新函数
		// 注意: 这里不能在创建行为时用 isSmokerReadyToAttack 做一次性判断
		// SmokerRetreatToCover 是一个会长驻的行为, 创建时机和"当时有没有技能"并不完全同步,
		// 只要创建的那一刻技能"看起来"是就绪的, 整个这次逃跑就不会被接管, 表现就是"有时候管用, 有时候还是跑"
		if (strcmp(name, ACT_NAME_RETREAT, false) == 0) {
			// PreUpdate: 无技能时也直接把逃跑行为换成找攻击位/追击
			action.OnUpdate = onSmokerRetreatOnUpdate;
			// PostUpdate: 重新下发追击命令
			// 这是核心: 原生 SmokerRetreatToCover::Update 会在同一帧内下发"去掩体"的 CommandABot,
			// 如果我们也挂在 PreUpdate 上, 我们的命令会先发、原生后发, 直接被覆盖, 看起来就还在逃跑
			action.OnUpdatePost = onSmokerRetreatMovePost;
		}
		// 移动到目标位置过程中检测每帧调用的 OnUpdate 函数
		// 如果不 hook BehaviorMoveTo, 行为树会因为目标位置在生还者的脚底下而一直抠人, 舌头 CD 好了也不会放技能
		if (strcmp(name, ACT_NAME_MOVETO, false) == 0) {
			action.OnUpdate = onMove2Change2Attack;
		}
	}
}

/**
* 行为销毁: 清掉 TongueVictim 行为地址记录, 避免 m_iTongueAction 残留非 0
* 把后续的 usercmd 追击兜底 / skill-ready 拉起永久挡掉
**/
void Smoker_OnActionDestroyed(BehaviorAction action, int actor, const char[] name) {
	#pragma unused name
	if (!IsAiSmoker(actor))
		return;

	if (view_as<int>(action) == g_AiSmokers[actor].m_iTongueAction) {
		g_AiSmokers[actor].m_iTongueAction = 0;
		g_AiSmokers[actor].m_flTongueActionStart = 0.0;
	}
}

/**
* Smoker 技能已经准备就绪, 进入 SmokerMoveToAttackPosition 行为, 进行攻击找位, Hook OnUpdate 每帧更新函数
* 检测若与目标距离在 tongue_range 范围内, 则将 MoveToAttackPosition 行为更改为 TongueVictim 行为, 令其吐舌头
* @param action 当前动作
* @param actor 动作父实体
* @param interval 上一次调用到这次调用的间隔时间
* @param result 上一次执行子行为的返回结果
* @return Action
**/
Action onSmokerMoveToAtkPosOnUpdate(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!g_cvImmPull.BoolValue || !IsAiSmoker(actor))
    	return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();
	
	static int target;
	if (!resolveSmokerChaseTarget(actor, target))
		return Plugin_Continue;

	// l4d_target_override 切换目标后重建找位行为，避免继续走到旧目标附近
	if (target != g_AiSmokers[actor].m_iMove2AtkTarget) {
		static BehaviorAction retargetAction;
		retargetAction = createSmokerMoveToPosition(target);
		if (retargetAction) {
			g_AiSmokers[actor].m_iMove2AtkTarget = target;
			action.ChangeTo(retargetAction, "Target Override Changed");
			return Plugin_Changed;
		}
	}

	static float pos[3], targetPos[3], dist;
	GetClientAbsOrigin(actor, pos);
	GetClientEyePosition(target, targetPos);
	dist = GetVectorDistance(pos, targetPos);
	// 技能没CD, 且目标进入攻击范围 (可见 + 进入 tongue_range + 舌头已锁定该目标): 立刻切到吐舌头行为
	if (!isSmokerCanUseTongueNow(actor, target, dist))
		return Plugin_Continue;

	// 上一条 TongueVictim 行为刚挂上就结束 (舌头根本没吐出去就被 Done), 说明这次强制吐舌失败:
	// 记一次回退, 让行为树先恢复移动/瞄准, 不要在原地反复 "叫一声 -> 失败 -> 再叫"
	static float now;
	now = GetGameTime();
	if (now - g_AiSmokers[actor].m_flLastTongueCreateTime < 0.35) {
		g_AiSmokers[actor].m_flTongueForceBlockUntil = now + TONGUE_FORCE_BACKOFF;
		g_LogSmoker.debugAll("Smoker(%N) tongue action ended almost immediately, back off %.1fs", actor, TONGUE_FORCE_BACKOFF);
		return Plugin_Continue;
	}
	g_AiSmokers[actor].m_flLastTongueCreateTime = now;

	static BehaviorAction newAction;
	newAction = createSmokerTongueVictim(target);
	if (!newAction)
		return Plugin_Continue;

	// 新行为: 清掉旧地址记录, 让 onSmokerTongueVictimOnUpdate 按这条新行为重新计时
	g_AiSmokers[actor].m_iTongueAction = 0;
	g_AiSmokers[actor].m_flTongueActionStart = 0.0;

	action.ChangeTo(newAction);
	return Plugin_Changed;
}

/**
* SmokerMoveToAttackPosition 行为每帧更新结束后的回调 (PostUpdate)
* 原生行为到攻击位 / 找不到位置时会原地等技能就绪, 冷却期间表现为站在视野里不动;
* 这里在技能没好 (含吐舌失败回退时间) 时, 用和逃跑追击相同的一套 BOT_CMD_MOVE 压上去
* 必须挂在 PostUpdate, 否则同一帧会被原生行为的命令覆盖
* @param action 当前动作
* @param actor 动作父实体
* @param interval 上一次调用到这次调用的间隔时间
* @param result 上一次执行子行为的返回结果
* @return Action
**/
Action onSmokerAtkPosMovePost(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!g_cvSmokerAntiRetreat.BoolValue || !IsAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	// 正在拉人, 不能动
	if (isPullingSomeone(actor))
		return Plugin_Continue;

	// 技能真的就绪了: 把控制权交回原生行为, 同时撤掉追击命令, 否则它跑到目标点也不会吐舌头
	if (isSmokerReadyToAttack(actor) && GetGameTime() >= g_AiSmokers[actor].m_flTongueForceBlockUntil) {
		resetSmokerChaseCommand(actor);
		return Plugin_Continue;
	}

	static int target;
	if (!resolveSmokerChaseTarget(actor, target))
		return Plugin_Continue;

	tickSmokerChaseCommand(actor, target);
	return Plugin_Continue;
}

/**
* SmokerTongueVictim 行为每帧的更新函数
* 1. 舌头技能未冷却完毕且不在拉人: 直接结束行为 (防止舌头被砍断后卡在这个行为里)
* 2. 同一行为存活超过 smoker_tongue_delay (吐舌前摇) + 余量 还没咬到人: 判定这次吐舌失败,
*    结束行为并回退 TONGUE_FORCE_BACKOFF 秒, 避免行为树立刻重建 TongueVictim 反复触发
*    Vocalize("SmokerZombie.Warn") 导致 "一直叫却吐不出来"
* @param action 当前动作
* @param actor 动作父实体
* @param interval 上一次调用到这次调用的间隔时间
* @param result 上一次执行子行为的返回结果
* @return Action
**/
Action onSmokerTongueVictimOnUpdate(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!IsAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	// 舌头已经咬住人: 正常拉人状态, 不要打断, 清掉失败监控
	if (isPullingSomeone(actor)) {
		g_AiSmokers[actor].m_iTongueAction = 0;
		return Plugin_Continue;
	}

	// 如果舌头技能未冷却完毕 (舌头被切断/打断等), 这时候卡在 TongueVictim 行为会令舌头卡住, 结束这个行为
	if (!isSmokerReadyToAttack(actor)) {
		g_AiSmokers[actor].m_iTongueAction = 0;
		g_AiSmokers[actor].m_flTongueForceBlockUntil = GetGameTime() + TONGUE_FORCE_BACKOFF;
		action.Done();
		return Plugin_Changed;
	}

	// 按行为地址计时: 新行为挂上先记录开始时间 (此时原生 OnStart 已经发过警告音)
	if (g_AiSmokers[actor].m_iTongueAction != view_as<int>(action)) {
		g_AiSmokers[actor].m_iTongueAction = view_as<int>(action);
		g_AiSmokers[actor].m_flTongueActionStart = GetGameTime();
		return Plugin_Continue;
	}

	static float tongueDelay;
	tongueDelay = cvSmokerTongueDelay ? cvSmokerTongueDelay.FloatValue : DEFAULT_SMOKER_TONGUE_DELAY;
	if (GetGameTime() - g_AiSmokers[actor].m_flTongueActionStart <= tongueDelay + TONGUE_ACTION_WAIT_MARGIN)
		return Plugin_Continue;

	// 前摇结束很久还没咬到人: 这次舌头吐不出去 (目标离开范围/被挡住/技能被沉默等) 或者行为卡死,
	// 主动结束行为并回退, 避免行为树马上重建 TongueVictim -> 再叫一声 -> 再失败 的循环
	g_AiSmokers[actor].m_iTongueAction = 0;
	g_AiSmokers[actor].m_flTongueForceBlockUntil = GetGameTime() + TONGUE_FORCE_BACKOFF;
	g_LogSmoker.debugAll("Smoker(%N) tongue action failed after %.2fs (delay %.2f), done it and back off %.1fs",
		actor, GetGameTime() - g_AiSmokers[actor].m_flTongueActionStart, tongueDelay, TONGUE_FORCE_BACKOFF);
	action.Done();
	return Plugin_Changed;
}

/**
* Smoker 无技能逃跑状态的 PreUpdate 回调
* 只做决策: 舌头 CD 走完之后把 SmokerRetreatToCover 换成 SmokerMoveToAttackPosition, 让它去找位置吐舌头
* 注意: PreUpdate 里只做决策, 移动命令必须放到 PostUpdate 里下, 否则会被原生 Update 的命令覆盖
* @param action 当前动作
* @param actor 动作父实体
* @param interval 上一次调用到这次调用的间隔时间
* @param result 上一次执行子行为的返回结果
* @return Action
**/
Action onSmokerRetreatOnUpdate(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!g_cvSmokerAntiRetreat.BoolValue || !IsAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	// Smoker 拉到人时也会进入 SmokerRetreatToCover, 不要打断
	if (isPullingSomeone(actor))
		return Plugin_Continue;

	// 冷却期间不能切 SmokerMoveToAttackPosition:
	// 原生找位行为在技能没好时会立刻 Done, 行为树再回到 RetreatToCover, 形成每帧切行为+反复 RESET 追击命令的死循环,
	// 表现就是 CD 期间原地摸鱼; 冷却期间保持当前行为, 由 PostUpdate 的 BOT_CMD_MOVE 压着它追
	// 只有技能真正就绪 (且不在吐舌失败回退期) 才切成找攻击位行为
	if (!isSmokerReadyToAttack(actor) || GetGameTime() < g_AiSmokers[actor].m_flTongueForceBlockUntil)
		return Plugin_Continue;

	static int target;
	if (resolveSmokerChaseTarget(actor, target)) {
		// 撤销强制追击, 否则 BOT_CMD_MOVE 会一直生效, 它跑到最后那个点而不吐舌头
		resetSmokerChaseCommand(actor);

		static BehaviorAction newAction;
		newAction = createSmokerMoveToPosition(target);
		if (newAction) {
			g_AiSmokers[actor].m_iMove2AtkTarget = target;
			action.ChangeTo(newAction, "Cooldown End, Force Attack");
			return Plugin_Changed;
		}
	}

	return Plugin_Continue;
}

/**
* Smoker 无技能逃跑状态的 PostUpdate 回调, 重新下发强制追击命令
* 原始行为: 朝掩体方向移动 -> 等待技能 CD 结束 -> MoveToAttackPosition -> TongueVictim
* 修改行为: 舌头没好的时候持续用 BOT_CMD_MOVE 把 Smoker 钉在生还者身上, 舌头一好立刻转攻击
* @param action 当前动作
* @param actor 动作父实体
* @param interval 上一次调用到这次调用的间隔时间
* @param result 上一次执行子行为的返回结果
* @return Action
**/
Action onSmokerRetreatMovePost(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!g_cvSmokerAntiRetreat.BoolValue || !IsAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();
	if (isPullingSomeone(actor))
		return Plugin_Continue;

	// 技能真就绪 (且不在吐舌失败回退期) 时停止追击, 让原生行为接管
	if (isSmokerReadyToAttack(actor) && GetGameTime() >= g_AiSmokers[actor].m_flTongueForceBlockUntil) {
		resetSmokerChaseCommand(actor);
		return Plugin_Continue;
	}

	static int target;
	if (!resolveSmokerChaseTarget(actor, target))
		return Plugin_Continue;

	tickSmokerChaseCommand(actor, target);
	return Plugin_Continue;
}

/**
* 受到 CommandABot 命令时转换为 BehaviorMoveTo 状态, 该状态的 Update 函数
* 检查条件: 
* 1. Smoker 技能冷却时间已结束, 则立即切换到攻击目标的 MoveToAttackPosition 行为寻找攻击位置攻击
* 目标统一由 l4d_target_override 选择，不再自行切换更近目标
* @param action 当前动作
* @param actor 动作父实体
* @return Action
**/
Action onMove2Change2Attack(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!g_cvSmokerAntiRetreat.BoolValue || !IsAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	static int target;
	if (!resolveSmokerChaseTarget(actor, target)) {
		// 目标无效时结束当前动作, 回到 RetreatToCover 状态等待目标恢复
		action.Done();
		return Plugin_Changed;
	}
	
	// 冷却/回退期间保持 BehaviorMoveTo 本身: CommandABot 的 BOT_CMD_MOVE 会直接驱动它移动,
	// 目标点由 tickSmokerChaseCommand 持续刷新到生还者方向;
	// 这里如果切成 SmokerMoveToAttackPosition, 原生行为会因技能没好立刻 Done, 行为树反复重建,
	// 同时把移动命令抵消掉, 最后变成原地摸鱼
	if (!isSmokerReadyToAttack(actor) || GetGameTime() < g_AiSmokers[actor].m_flTongueForceBlockUntil)
		return Plugin_Continue;

	// 技能就绪: 切成找位/吐舌行为
	g_LogSmoker.debugAll("Smoker(%N) cooldown end, force him to attack %N", actor, target);
	// 撤销强制追击, 把控制权交回行为树
	resetSmokerChaseCommand(actor);

	static BehaviorAction newAction;
	newAction = createSmokerMoveToPosition(target);
	if (!newAction)
		return Plugin_Continue;

	g_AiSmokers[actor].m_iMove2AtkTarget = target;
	action.ChangeTo(newAction, "Cooldown End, Force Attack");
	return Plugin_Changed;
}

/**
* 创建 SmokerMoveToPosition 行为
* @param target 目标生还者索引
* @return BehaviorAction
**/
stock BehaviorAction createSmokerMoveToPosition(int target) {
	if (!IsValidSurvivor(target))
		return INVALID_ACTION;
	
	// 调用构造函数初始化申请的内存块
	static BehaviorAction action;
	action = g_hSmokerMove2AtkPosConstructor.Execute(target);
	if (action == INVALID_ACTION)
		return INVALID_ACTION;

	// 自己构造的行为不一定走 OnActionCreated, 这里显式挂上 imm_pull 的 hook,
	// 否则"技能就绪 -> 去攻击位"以后没人接管: 走不到位置上吐舌头
	if (g_cvImmPull.BoolValue)
		action.OnUpdate = onSmokerMoveToAtkPosOnUpdate;
	// 技能冷却期间在攻击位等待 / 找不到攻击位时, 也需要 PostUpdate 兜底追击
	if (g_cvSmokerAntiRetreat.BoolValue)
		action.OnUpdatePost = onSmokerAtkPosMovePost;

	return action;
}

/**
* 创建 SmokerTongueVictim 行为
* @param target 目标生还者索引
* @return BehaviorAction
**/
stock BehaviorAction createSmokerTongueVictim(int target) {
	if (!IsValidSurvivor(target))
		return INVALID_ACTION;

	static BehaviorAction action;
	action = ActionsManager.Allocate(ACT_SIZE_TONGUE_VICTIM);
	if (action == INVALID_ACTION)
		return INVALID_ACTION;
	
	SDKCall(g_hSdkSmokerTongueVictim, action, target);

	// 注意: 这里绝对不能设置 action.OnUpdate
	// ActionsManager.Allocate 只调用 operator new 分配内存, 并没有把该行为登记到 actions 扩展里,
	// 此时 hook 会被扩展判定为非法行为, 抛出 "Attempt to hook invalid action" 异常 (且 hook 失败)
	// 由调用方执行 action.ChangeTo(newAction) 后, 扩展才会注册该行为并触发 OnActionCreated,
	// OnActionCreated 中已经统一为 TongueVictim 行为挂上了 onSmokerTongueVictimOnUpdate
	return action;
}



// ============================================================
// 无技能追击 (Anti Retreat)
// ============================================================

/**
* 判断能否作为无技能追击的目标
* 注意: IsValidSurvivor 只判断队伍, 不判断死活, 所以这里必须自己补 IsPlayerAlive,
* 否则会给已死/已倒地的生还者下发 BOT_CMD_MOVE, 命令下发失败后 Smoker 就继续按原生逻辑逃跑
* @param target 生还者索引
* @return bool 是否可用
**/
stock bool isChaseTargetUsable(int target) {
	if (!IsValidSurvivor(target) || !IsPlayerAlive(target))
		return false;
	if (IsClientIncapped(target) || IsClientHanging(target) || IsClientPinned(target))
		return false;

	return true;
}

/**
* 找最近的可用生还者 (仅在 target override 还没有当前目标时兜底, 例如
* ChooseVictim 尚未调用 / 配置文件缺失 / 目标被清空; 与原 ai_smoker3 的兜底一致)
* @param smoker Smoker 索引
* @return int 生还者索引, 没有则返回 0
**/
stock int getClosestUsableSurvivor(int smoker) {
	static float pos[3], targetPos[3], dist, bestDist;
	static int best;
	best = 0;
	bestDist = 0.0;
	GetClientAbsOrigin(smoker, pos);

	for (int i = 1; i <= MaxClients; i++) {
		if (i == smoker || !isChaseTargetUsable(i))
			continue;
		GetClientAbsOrigin(i, targetPos);
		dist = GetVectorDistance(pos, targetPos, true);
		if (best == 0 || dist < bestDist) {
			best = i;
			bestDist = dist;
		}
	}
	return best;
}

/**
* 解析无技能追击的目标: 优先使用 l4d_target_override 当前目标,
* 取不到时兜底到最近的可攻击生还者 (不能让目标解析返回 0 让整条追击链直接失效)
* @param smoker Smoker 索引
* @param target 输出目标索引
* @return bool 是否解析到有效目标
**/
stock bool resolveSmokerChaseTarget(int smoker, int &target) {
	target = GetSITarget(smoker);
	if (isChaseTargetUsable(target))
		return true;

	target = getClosestUsableSurvivor(smoker);
	if (!isChaseTargetUsable(target)) {
		target = -1;
		return false;
	}
	return true;
}

stock void placeGoalAtDistance(const float selfPos[3], float pointPos[3], float distance) {
	static float basePos[3], vDir[3], len;
	// pointPos 会被覆写, 先把基准点拷出来
	basePos = pointPos;
	MakeVectorFromPoints(basePos, selfPos, vDir);
	vDir[2] = 0.0;
	len = GetVectorLength(vDir);
	if (len < 1.0) {
		// 和生还者几乎重合, 方向算不出来, 随机挑一个方向出去
		static float ang;
		ang = GetRandomFloat(0.0, 6.2831853);
		vDir[0] = Cosine(ang);
		vDir[1] = Sine(ang);
		vDir[2] = 0.0;
	} else {
		ScaleVector(vDir, 1.0 / len);
	}

	pointPos[0] = basePos[0] + vDir[0] * distance;
	pointPos[1] = basePos[1] + vDir[1] * distance;
	pointPos[2] = basePos[2];
}

/**
* 计算追击命令要下发的目标点
* 目标点取在"生还者 -> Smoker"连线上、离生还者 standoff 的位置:
* 舌头刚拉到生还者面前就被砍断时, 生还者坐标几乎和 Smoker 重合,
* 直接把生还者原点当目标点会导致 CommandABot 到自己脚下而失败, 追击命令等于没发,
* Smoker 就会回到原生行为找掩体; 但站位距离也不能固定 150 (离得近时会落到 Smoker 身后变成后退),
* 所以这里按当前距离动态取一半、最多 100, 保证目标点始终在 Smoker 与生还者之间
* @param smoker Smoker 索引
* @param target 目标生还者索引
* @param goalPos 输出目标点
**/
stock void computeSmokerChaseGoal(int smoker, int target, float goalPos[3]) {
	static float selfPos[3], vDir[3], dist, standoff;
	GetClientAbsOrigin(target, goalPos);
	GetClientAbsOrigin(smoker, selfPos);
	MakeVectorFromPoints(goalPos, selfPos, vDir);
	vDir[2] = 0.0;
	dist = GetVectorLength(vDir);
	if (dist <= 1.0)
		return;

	ScaleVector(vDir, 1.0 / dist);
	standoff = dist * 0.5;
	if (standoff > 100.0)
		standoff = 100.0;
	goalPos[0] += vDir[0] * standoff;
	goalPos[1] += vDir[1] * standoff;
	goalPos[2] = selfPos[2];
}

/**
* 下发强制追击命令
* BOT_CMD_MOVE 一旦生效, 特感会无条件执行这条移动命令而不执行自身 AI,
* 但目标点不可达时 (生还者站在车顶/箱子/门口, 或者中间有碰撞体挡住) CommandABot 会返回 false, 命令根本没生效,
* Smoker 就会继续按原生逻辑逃跑, 这是"还是会经常逃跑"最主要的来源之一, 所以必须检查返回值
* @param smoker Smoker 索引
* @param goalPos 目标点
* @return bool 是否成功下发
**/
stock bool issueSmokerChaseCommand(int smoker, float goalPos[3]) {
	static float selfPos[3], vDir[3], fallbackPos[3], len;

	// 优先直接命令到目标点, 让引擎自己用导航寻路
	if (L4D2_CommandABot(smoker, 0, BOT_CMD_MOVE, goalPos))
		return true;

	// 目标点不可达, 退一步: 沿"目标点 -> 自身"方向退 CHASE_CMD_FALLBACK_STEP 再试一次
	GetClientAbsOrigin(smoker, selfPos);
	MakeVectorFromPoints(goalPos, selfPos, vDir);
	vDir[2] = 0.0;
	len = GetVectorLength(vDir);
	if (len > 1.0) {
		ScaleVector(vDir, 1.0 / len);
		fallbackPos[0] = goalPos[0] + vDir[0] * CHASE_CMD_FALLBACK_STEP;
		fallbackPos[1] = goalPos[1] + vDir[1] * CHASE_CMD_FALLBACK_STEP;
		fallbackPos[2] = goalPos[2];
		if (L4D2_CommandABot(smoker, 0, BOT_CMD_MOVE, fallbackPos))
			return true;
	}

	g_LogSmoker.debugAll("Smoker(%N) failed to issue BOT_CMD_MOVE, goal is unreachable", smoker);
	return false;
}

/**
* 下发一次追击命令 (带节流)
* 逃跑行为 / 找攻击位行为 / 每帧看门狗三处共用同一套追击逻辑:
* 舌头没好就把生还者当作移动目标压上去, 这样"冷却期间"和"逃跑转追击"的移动表现完全一致
* @param client Smoker 索引
* @param target 目标生还者索引
**/
stock void tickSmokerChaseCommand(int client, int target) {
	// 节流: CommandABot 走的是 VScript, 没必要每帧下发
	if (GetEngineTime() - g_AiSmokers[client].m_flLastChaseCmdTime < SMOKER_ANTI_RETREAT_REFRESH)
		return;

	static float goalPos[3];
	computeSmokerChaseGoal(client, target, goalPos);
	g_AiSmokers[client].m_flLastChaseCmdTime = GetEngineTime();
	g_AiSmokers[client].m_vecMoveToPos = goalPos;
	g_AiSmokers[client].m_flLastMoveToTime = g_AiSmokers[client].m_flLastChaseCmdTime;
	if (issueSmokerChaseCommand(client, goalPos))
		g_AiSmokers[client].m_bChaseForced = true;
}

/**
* 撤销强制追击命令
* 必须复位, 否则 BOT_CMD_MOVE 会一直生效, Smoker 舌头 CD 好了也不会吐, 只会一直往最后那个点跑
* @param smoker Smoker 索引
**/
stock void resetSmokerChaseCommand(int smoker) {
	if (!g_AiSmokers[smoker].m_bChaseForced)
		return;

	L4D2_CommandABot(smoker, 0, BOT_CMD_RESET);
	g_AiSmokers[smoker].m_bChaseForced = false;
	g_LogSmoker.debugAll("Smoker(%N) forced chase command has been reset", smoker);
}

/**
* 无技能追击看门狗 (每帧由 OnPlayerRunCmd 调用)
* 不依赖行为树 hook: 只要舌头没冷却完, 就持续把 Smoker 的 BOT_CMD_MOVE 钉在生还者身上,
* 这样即使行为树又把动作重新决策成 RetreatToCover, 最多一帧就会被拉回来
* @param client Smoker 索引
**/
void checkSmokerAntiRetreat(int client, int &tongueReady) {
	if (!g_cvSmokerAntiRetreat.BoolValue)
		return;

	// 记录"连续多久没有水平位移", 只用于诊断和手动驱动兜底
	// 正在拉人时站着不动是正常的, 不计入
	static bool pulling;
	pulling = isPullingSomeone(client);

	static float vecVel[3], speed;
	GetEntPropVector(client, Prop_Data, "m_vecVelocity", vecVel);
	vecVel[2] = 0.0;
	speed = GetVectorLength(vecVel);
	if (speed > SMOKER_STILL_SPEED || pulling) {
		g_AiSmokers[client].m_flStillSince = 0.0;
		g_AiSmokers[client].m_bStuckLogged = false;
		g_AiSmokers[client].m_bDriveLogged = false;
	} else if (g_AiSmokers[client].m_flStillSince <= 0.0) {
		g_AiSmokers[client].m_flStillSince = GetGameTime();
	}

	// 这些状态下必须把控制权交还原生 AI, 否则会打断拉人/硬直
	if (pulling
		|| L4D_IsPlayerStaggering(client)
		|| GetEntityMoveType(client) == MOVETYPE_LADDER
		|| GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1) {
		resetSmokerChaseCommand(client);
		return;
	}

	static int target;
	if (!resolveSmokerChaseTarget(client, target)) {
		resetSmokerChaseCommand(client);
		// 场上没有可以追击的目标时会走到这里, 顺手记一条日志, 方便判断"站着不动"到底是缺目标还是命令没生效
		if (!g_AiSmokers[client].m_bStuckLogged && g_AiSmokers[client].m_flStillSince > 0.0
			&& GetGameTime() - g_AiSmokers[client].m_flStillSince >= SMOKER_STUCK_TIME) {
			g_AiSmokers[client].m_bStuckLogged = true;
			g_LogSmoker.debugAll("Smoker(%d) idle: no usable chase target, still %.1fs",
				client, GetGameTime() - g_AiSmokers[client].m_flStillSince);
		}
		return;
	}

	// 舌头"看起来就绪"但刚试过吐不出去 (m_flTongueForceBlockUntil 还没过) 时不算就绪, 继续追击
	static bool ready;
	ready = isSmokerReadyToAttack(client) && GetGameTime() >= g_AiSmokers[client].m_flTongueForceBlockUntil;
	// 下游 isSmokerCanUseTongueNow 用原始技能就绪状态, 回退期由它内部自己判断
	tongueReady = isSmokerReadyToAttack(client) ? 1 : 0;

	if (ready) {
		// 刚拉起的那条命令先让它跑完转换: 每帧 RESET 会把它立刻掐死, 等于白拉
		if (GetGameTime() - g_AiSmokers[client].m_flLastRescueTime > SMOKER_READY_RESCUE_KEEP)
			resetSmokerChaseCommand(client);
		rescueReadySmoker(client, target);
		return;
	}

	// 和逃跑状态 / 找攻击位状态用的是同一条追击路径 (tickSmokerChaseCommand 内部自带节流)
	// 注意这里是 OnPlayerRunCmd, 命令会比行为树的 Update 更早下发, 可能被原生行为覆盖;
	// 真正兜底的是 onSmokerAtkPosMovePost / onSmokerRetreatMovePost 这两个 PostUpdate
	tickSmokerChaseCommand(client, target);

	// 诊断: 命令一直在下发却还是原地不动, 说明 CommandABot 没真正生效 (目标点不可达 / 状态被锁)
	if (!g_AiSmokers[client].m_bStuckLogged && g_AiSmokers[client].m_flStillSince > 0.0
		&& GetGameTime() - g_AiSmokers[client].m_flStillSince >= SMOKER_STUCK_TIME) {
		static float pos[3];
		g_AiSmokers[client].m_bStuckLogged = true;
		GetClientAbsOrigin(client, pos);
		g_LogSmoker.debugAll("Smoker(%d) issued chase but not moving: still %.1fs, target %d, goalDist %.0f, ready %d, pulling %d, seq %d, forced %d",
			client, GetGameTime() - g_AiSmokers[client].m_flStillSince, target,
			GetVectorDistance(pos, g_AiSmokers[client].m_vecMoveToPos),
			isSmokerReadyToAttack(client) ? 1 : 0, isPullingSomeone(client) ? 1 : 0,
			GetEntProp(client, Prop_Send, "m_nSequence"), g_AiSmokers[client].m_bChaseForced ? 1 : 0);
	}
}

/**
* 技能就绪却持续没有位移时的兜底 (禁止逃跑之后原生决策链断掉的那一格)
* infected_control 把 SpecialsShouldRetreatToCover 钉成 false 之后, 原生那条
* "技能没好 -> 换掩体等 CD -> 技能好了 -> MoveToAttackPosition" 的链不再生成:
* 行为树做完一个动作 (Done / 目标失效) 之后没有 RetreatToCover 可以回落,
* 也可能停在一个根本够不着目标的攻击位上死等, 表现都是"舌头 CD 走完了却一动不动"
* 这里只认"连续没有位移": 超过 SMOKER_READY_IDLE_RESCUE 秒没动过, 重新下发一次 BOT_CMD_MOVE,
* 命令会把 bot 切回 BehaviorMoveTo, onMove2Change2Attack 见技能就绪立刻换成 MoveToAttackPosition,
* 原生找位 -> 进范围 -> TongueVictim 的流程就重新接上了
* @param client Smoker 索引
* @param target 目标生还者索引
**/
stock void rescueReadySmoker(int client, int target) {
	// 正在拉人 / 自己挂着舌头行为等出手, 不能抢 (抢了会把舌头缩回去)
	if (isPullingSomeone(client) || g_AiSmokers[client].m_iTongueAction != 0)
		return;

	// 行为树还在跑已知行为 (找攻击位 / 逃跑 / 拉人) 时, 站着不动是它自己选的攻击位, 不插手;
	// 只有"已经没有已知行为在更新"又持续没有位移, 才是禁止逃跑之后 Done() 无处可回的空转状态
	if (g_AiSmokers[client].m_flLastActionTick > 0.0
		&& GetGameTime() - g_AiSmokers[client].m_flLastActionTick < SMOKER_READY_IDLE_RESCUE)
		return;

	if (g_AiSmokers[client].m_flStillSince <= 0.0
		|| GetGameTime() - g_AiSmokers[client].m_flStillSince < SMOKER_READY_IDLE_RESCUE)
		return;

	// 刚拉起过: 让行为树有时间重新走一遍决策, 别在这里反复打断
	if (GetGameTime() - g_AiSmokers[client].m_flLastRescueTime < SMOKER_READY_RESCUE_INTERVAL)
		return;

	static float goalPos[3];
	computeSmokerChaseGoal(client, target, goalPos);

	g_AiSmokers[client].m_flLastRescueTime = GetGameTime();
	g_AiSmokers[client].m_flLastChaseCmdTime = GetEngineTime();
	g_AiSmokers[client].m_vecMoveToPos = goalPos;
	g_AiSmokers[client].m_flLastMoveToTime = g_AiSmokers[client].m_flLastChaseCmdTime;
	if (!issueSmokerChaseCommand(client, goalPos))
		return;

	// 标记成"插件下发的命令", 行为树换成攻击行为后会由 resetSmokerChaseCommand 撤掉
	g_AiSmokers[client].m_bChaseForced = true;
	g_LogSmoker.debugAll("Smoker(%N) ready but still %.1fs, re-issue attack behavior toward %N",
		client, GetGameTime() - g_AiSmokers[client].m_flStillSince, target);
}

// 原 stocks_smoker.sp：Smoker 墙壁/遮挡过滤（忽略自身与普通感染者、玩家）
stock bool Smoker_TraceWallFilter(int entity, int contentsMask, any data) {
	if (entity == data || entity <= 0)
		return false;
	// 玩家（生还者 / 特感）一律忽略，直接按索引判断，省掉 classname 查询
	if (entity <= MaxClients)
		return false;

	static char className[32];
	GetEntityClassname(entity, className, sizeof(className));
	if (strcmp(className, "infected", false) == 0)
		return false;
	return true;
}
