#pragma semicolon 1
#pragma newdecls required

// 头文件
#include <sourcemod>
#include <sdktools>
#include <left4dhooks>
#include <colors>
#include <treeutil>
#include <logger2>
#include <actions>

#define CVAR_FLAGS FCVAR_NOTIFY
// 将插件日志前缀改成自己插件的日志前缀
#define PLUGIN_PREFIX "Ai-Smoker3"

#define GAMEDATA "l4d2_ai_smoker3"
#define SIG_SMOKER_MOVE_2_ATTACK_POSITION			"SmokerMoveToAttackPosition::SmokerMoveToAttackPosition"
#define SIG_GET_RUN_TOP_SPEED						"CTerrorPlayer::GetRunTopSpeed"
#define SIG_SMOKER_MOVE_2_ATTACK_POSITION_UPDATE	"SmokerMoveToAttackPosition::Update"
#define SIG_SMOKER_TONGUE_VICTIM					"SmokerTongueVictim::SmokerTongueVictim"

#define ACT_NAME_MOVE_TO_ATTACK_POSITION			"SmokerMoveToAttackPosition"
#define ACT_NAME_TONGUE_VICTIM						"SmokerTongueVictim"
#define ACT_NAME_RETREAT							"SmokerRetreatToCover"
#define ACT_NAME_MOVETO								"BehaviorMoveTo"

#define ACT_SIZE_TONGUE_VICTIM						72	// 0x48u

#define DEFAULT_TONGUE_RANGE						750.0

// CommandABot 的目标点不可达时的回退步长 (朝自身方向退这么多再试一次)
#define CHASE_CMD_FALLBACK_STEP						120.0

// TongueVictim 行为挂在 Smoker 身上时, 行为内部会让它停下来不再移动,
// 所以"舌头到底吐没吐出去"必须有个硬上限: 超过这个时间还没吐出去 (没咬住人), 就说明这次吐不出去
// (技能还在冷却 / 目标被抢走 / 被挡住), 必须结束行为把移动还给它, 否则它会一直站在生还者视野里不动
#define TONGUE_ACTION_MAX_WAIT						1.2

// 上一条行为因为"吐不出去"被结束后, 这段时间内不要再强行挂 TongueVictim
// 免得它被反复钉在原地 (给行为树/无技能追击留出真正能移动的时间)
#define TONGUE_FORCE_BACKOFF						2.0

// 追击目标点离 Smoker 自身的最近距离
// 生还者被舌头拉到面前后舌头被砍断时, 追击点会正好落在 Smoker 自己脚下,
// CommandABot 到一个"自己站的位置"不会有任何位移, 它就原地站着等技能冷却
#define CHASE_MIN_GOAL_DIST							150.0

// 判定"没有位移"的速度阈值, 以及持续多久算卡住
#define SMOKER_STILL_SPEED							25.0
#define SMOKER_STUCK_TIME							2.0

// 已经开始下发追击命令却仍然没有位移, 超过这个时间就直接在 usercmd 上替他按前进键
// (行为树里有些行为 (TongueVictim / 到达攻击位后的等待) 会自己把 bot 停住, BOT_CMD_MOVE 抢不过它)
#define SMOKER_DRIVE_STUCK_TIME						0.6
// 手动驱动时, 距离减少超过这个值算"在靠近"; 连续 SMOKER_DRIVE_NO_PROGRESS 秒没靠近就放弃 (被挡住)
#define SMOKER_DRIVE_PROGRESS						10.0
#define SMOKER_DRIVE_NO_PROGRESS					1.0

// 技能就绪却持续没有位移: infected_control 把 SpecialsShouldRetreatToCover 钉成 false 之后,
// 原生 "技能没好 -> 换掩体等 CD -> 技能好了 -> MoveToAttackPosition" 这条链不再生成,
// 行为树做完一个动作 (Done) 之后没有 RetreatToCover 可回落, 可能停在一个没有任何动作的状态,
// 表现就是舌头 CD 走完了却一动不动。超过这个时间没有任何位移就重新下发一次追击命令把它拉起来
#define SMOKER_READY_IDLE_RESCUE					1.5
// 两次拉起之间的最小间隔, 拉起后给行为树留时间重新走一遍决策
#define SMOKER_READY_RESCUE_INTERVAL				3.0
// 拉起后这段时间内不要 RESET, 否则刚下发的命令会被自己立刻掐掉
#define SMOKER_READY_RESCUE_KEEP					0.3

ConVar
	g_cvPluginName,
	g_cvEnableBhop,
	g_cvBhopImpulse,
	g_cvBhopNoVision,
	g_cvBhopMinSpeed,
	g_cvBhopMaxSpeed,
	g_cvBhopMinDist,
	g_cvBhopMaxDist,
	g_cvBhopSideMinAng,
	g_cvBhopSideMaxAng,
	g_cvAirVecModifyDegree,
	g_cvBhopNoVisionMaxAng,
	g_cvAirVecModifyMaxDegree,
	g_cvAirVecModifyInterval,
	g_cvImmPull,
	g_cvPullBackVision,
	g_cvAntiRetreat,
	g_cvAntiRetreatRefresh,
	g_cvAntiRetreatStopDist,
	g_cvMove2NewTarInterval,
	g_cvCooldownDrive,
	g_cvStopSmokerWarnSnd,
	g_cvLogLevel;

ConVar
	cvTongueRange;

float
	g_fTongueRange;

bool
	g_bLateLoad;

Logger log;

ActionConstructor
	g_hSmokerMove2AtkPosConstructor;

Handle
	g_hSdkGetRunTopSpeed,
	g_hSdkSmokerTongueVictim;

enum struct AiSmoker {
	int		m_iTarget;					// 当前目标的 userId
	int		m_iTongueAction;			// 插件强制创建的 TongueVictim 行为地址 (仅用于校验这条行为是否还有效)
	int		m_iTongueTarget;			// 该 TongueVictim 行为锁定的目标 userId
	float	m_flTongueWaitStart;		// 该 TongueVictim 行为开始等待吐舌头的时间
	float	m_flTongueForceBlockUntil;	// 在这之前不要再强行挂 TongueVictim 行为
	float	m_flStillSince;				// 开始持续没有位移的时间, 0 = 当前在移动
	bool	m_bStuckLogged;				// 这次卡住是否已经记录过日志, 避免刷屏
	bool	m_bIsMove2ChangeTar;		// 是否是无技能追击时转换目标 (BehaviroMoveTo -> ChangeNewTarget)
	float	m_vecMoveToPos[3];			// 当前无技能追击的目标位置
	float	m_flLastMoveToTime;			// 上次移动到目标位置的时间, 用于更新追击位置
	float	m_flLastAirModifyTime;		// 上次防止连跳过头空中速度修正时间
	bool	m_bIsVisible2Target;		// 当前目标是否可见
	bool 	m_bToggleSide;				// 连跳时方向是否向左偏移, 若向左偏移, 则下次连跳向右偏移
	float	m_flLastAtkBtnPressTime;	// 上次按下攻击键的时间, 用于判断是否可以进行攻击
	bool	m_bChaseForced;				// 是否已经下发过 BOT_CMD_MOVE 强制追击命令 (需要 BOT_CMD_RESET 撤销)
	float	m_flLastChaseCmdTime;		// 上次下发强制追击命令的时间
	float	m_flLastTarCheckTime;		// 上次检测更近的生还者的时间
	int		m_iTongueWatchAction;		// 正在观察的 TongueVictim 行为地址 (行为树自己建的那种)
	float	m_flTongueWatchStart;		// 这条被观察的行为开始时间
	bool	m_bDriveLogged;				// 这次卡住是否已经记录过"手动驱动"日志
	float	m_flDriveUntil;				// 手动驱动持续到什么时候
	float	m_flDriveDist;				// 手动驱动时上一次与目标的距离, 用于判断有没有在靠近
	float	m_flDriveDistTime;			// 上一次距离发生变化的时间
	float	m_flDriveRetryTime;			// 手动驱动被判定为走不通后, 在这之前不再尝试
	float	m_flLastRescueTime;			// 上次"技能就绪却不动"时重新拉起攻击行为的时间
	float	m_flLastActionTick;			// 上一次已知行为 (找位/攻击/逃跑/拉人) 回调的时间, 用来判断行为树是不是空了

	void initData() {
		this.m_iTarget = -1;
		this.m_iTongueAction = 0;
		this.m_iTongueTarget = -1;
		this.m_flTongueWaitStart = 0.0;
		this.m_flTongueForceBlockUntil = 0.0;
		this.m_flStillSince = 0.0;
		this.m_bStuckLogged = false;
		this.m_bIsMove2ChangeTar = false;
		this.m_vecMoveToPos = NULL_VECTOR;
		this.m_flLastMoveToTime = 0.0;
		this.m_flLastAirModifyTime = 0.0;
		this.m_bIsVisible2Target = false;
		this.m_bToggleSide = false;
		this.m_flLastAtkBtnPressTime = 0.0;
		this.m_bChaseForced = false;
		this.m_flLastChaseCmdTime = 0.0;
		this.m_flLastTarCheckTime = 0.0;
		this.m_iTongueWatchAction = 0;
		this.m_flTongueWatchStart = 0.0;
		this.m_bDriveLogged = false;
		this.m_flDriveUntil = 0.0;
		this.m_flDriveDist = 0.0;
		this.m_flDriveDistTime = 0.0;
		this.m_flDriveRetryTime = 0.0;
		this.m_flLastRescueTime = 0.0;
		this.m_flLastActionTick = 0.0;
	}
}
AiSmoker g_AiSmokers[MAXPLAYERS + 1];

#include "./stocks_smoker.sp"

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max) {
	EngineVersion test = GetEngineVersion();
    //API
	if (test != Engine_Left4Dead && test != Engine_Left4Dead2) {
		strcopy(error, err_max, "Plugin Supports L4D(2) Only!");
		return APLRes_SilentFailure;
	}
	g_bLateLoad = late;
	return APLRes_Success;
}

public Plugin myinfo = 
{
	name 			= "Ai-Smoker 3.0",
	author 			= "夜羽真白",
	description 	= "Ai-Smoker 增强 3.0 版本",
	version 		= "1.0.0.0",
	url 			= "https://steamcommunity.com/id/saku_ra/"
}

public void OnPluginStart() {

	// bhop enable?
	g_cvEnableBhop = CreateConVar("ai_smoker3_bhop", "1", "是否允许Smoker进行连跳操作", CVAR_FLAGS, true, 0.0, true, 1.0);
	// Smoker can continue to bhop when he has no target survivor's sight
	g_cvBhopNoVision = CreateConVar("ai_smoker3_bhop_no_vision", "1", "是否允许无目标视野情况下进行连跳操作", CVAR_FLAGS, true, 0.0, true, 1.0);
	// used to control the speed acceleration during Smoker each jump from the ground
	g_cvBhopImpulse = CreateConVar("ai_SmokerBhopSpeed", "90", "连跳加速度", CVAR_FLAGS, true, 0.0);
	// when Smoker's speed is higher than 'ai_smoker3_bhop_min_speed', he is allowed to bhop, and his max bhop speed will not above 'ai_smoker3_bhop_max_speed'
	g_cvBhopMinSpeed = CreateConVar("ai_smoker3_bhop_min_speed", "200", "允许连跳的最小速度", CVAR_FLAGS, true, 0.0);
	g_cvBhopMaxSpeed = CreateConVar("ai_smoker3_bhop_max_speed", "400", "连跳时的最大速度", CVAR_FLAGS, true, 0.0);
	// Smoker can bhop when he and his target are within the distance (ai_smoker3_bhop_min_dist, ai_smoker3_bhop_max_dist) 
	g_cvBhopMinDist = CreateConVar("ai_smoker3_bhop_min_dist", "75", "允许连跳的最小距离, 与目标距离小于这个值不允许连跳", CVAR_FLAGS, true, 0.0);
	g_cvBhopMaxDist = CreateConVar("ai_smoker3_bhop_max_dist", "9999", "允许连跳的最大距离, 与目标距离大于这个值时不允许连跳", CVAR_FLAGS, true, 0.0);
	// when Smoker bhop towards his target, the direction of velocity vector will deviate horizontally by [ai_smoker3_bhop_side_minang, ai_smoker3_bhop_side_maxang]
	g_cvBhopSideMinAng = CreateConVar("ai_smoker3_bhop_side_minang", "15.0", "连跳时连跳方向最小左右侧偏角度", CVAR_FLAGS, true, 0.0, true, 180.0);
	g_cvBhopSideMaxAng = CreateConVar("ai_smoker3_bhop_side_maxang", "30.0", "连跳时连跳方向最大左右侧偏角度", CVAR_FLAGS, true, 0.0, true, 180.0);
	// when Smoker has no sight of any survivors, he is allowed to bhop when his speed vector and eye angle forward vector within this degree
	g_cvBhopNoVisionMaxAng = CreateConVar("_ai_smoker3_bhop_nvis_maxang", "75.0", "无生还者视野时速度向量与视角前向向量在这个角度范围内, 允许连跳", CVAR_FLAGS, true, 0.0);
	// when the angle that Smoker's speed vector and his direction vector towards the target is within (ai_smoker3_airvec_modify_degree, ai_smoker3_airvec_modify_degree_max), when Smoker is in air, Smoker will modify the speed vector at interval: ai_smoker3_airvec_modify_interval (this will push Smoker to his target direction)
	g_cvAirVecModifyDegree = CreateConVar("ai_smoker3_airvec_modify_degree", "50.0", "在空中速度方向与自身到目标方向角度超过这个值进行速度修正", CVAR_FLAGS, true, 0.0);
	g_cvAirVecModifyMaxDegree = CreateConVar("ai_smoker3_airvec_modify_degree_max", "105.0", "在空中速度方向与自身到目标方向角度超过这个值不进行速度修正", CVAR_FLAGS, true, 0.0);
	g_cvAirVecModifyInterval = CreateConVar("ai_smoker3_airvec_modify_interval", "0.3", "空中速度修正间隔", CVAR_FLAGS, true, 0.1);
	// allowed for Smoker to fire his tongue immediately once the target distance is less than tongue_range
	g_cvImmPull = CreateConVar("ai_smoker3_imm_pull", "1", "是否允许Smoker与目标距离一旦满足TongueRange立刻拉人", CVAR_FLAGS, true, 0.0, true, 1.0);
	// allow Smoker to turn it's vision to behind when he is pulling survivor
	g_cvPullBackVision = CreateConVar("ai_smoker3_pull_back_vision", "0", "是否允许Smoker拉人时视角转向背后", CVAR_FLAGS, true, 0.0, true, 1.0);

	// prevent smoker from retreating to cover when he has no ability?
	g_cvAntiRetreat = CreateConVar("ai_smoker3_anti_retreat", "1", "是否防止Smoker无技能时逃跑 (将无技能逃跑改为追击)", CVAR_FLAGS, true, 0.0, true, 1.0);
	// 强制追击命令的下发间隔, 越小越黏人, 但 CommandABot 走 VScript, 不要小于 0.15
	g_cvAntiRetreatRefresh = CreateConVar("ai_smoker3_anti_retreat_refresh", "0.25", "无技能追击时强制追击命令 (BOT_CMD_MOVE) 的下发间隔, 建议 0.2 ~ 0.5", CVAR_FLAGS, true, 0.1, true, 2.0);
	// 无技能追击时保持的距离, 避免 Smoker 在舌头 CD 期间直接贴到生还者脸上送死, 0 = 直接追到脚下
	g_cvAntiRetreatStopDist = CreateConVar("ai_smoker3_anti_retreat_stop_dist", "0.0", "无技能追击时与目标保持的距离, 0 = 使用默认的 150 (插件内部最小也是 150, 避免目标点落在自己脚下导致站着不动)", CVAR_FLAGS, true, 0.0);
	// when move to target and has no ability, the time interval for detecting the nearest survivor and changing targets (it is recommended not to be less than 0.5, otherwise it will cause Smoker movement lagging)
	g_cvMove2NewTarInterval = CreateConVar("ai_smoker3_move2_newtar_interval", "1.0", "无技能追击时, 检测距离最近的生还者并更换目标的时间间隔 (建议不要小于 0.5 否则会导致Smoker移动卡顿)", CVAR_FLAGS, true, 0.0);
	// 追击命令下发后仍然一动不动时, 是否直接在 usercmd 上替 Smoker 按前进键朝目标走 (最后兜底, 只在这个卡死场景生效)
	g_cvCooldownDrive = CreateConVar("ai_smoker3_cooldown_drive", "1", "冷却/无技能追击时, 若追击命令下发后仍然不动, 是否直接驱动输入朝目标前进 (兜底, 0 = 关闭)", CVAR_FLAGS, true, 0.0, true, 1.0);

	// stop the warning sound effect when Smoker is about to fire his tongue?
	g_cvStopSmokerWarnSnd = CreateConVar("ai_smoker3_stop_warn_snd", "0", "是否停止Smoker准备吐舌时发出的警告音效", CVAR_FLAGS, true, 0.0, true, 1.0);

	// 将插件名称改成自己插件名称
	g_cvPluginName = CreateConVar("ai_smoker3_plugin_name", "ai_smoker3");

	char cvName[64];
	g_cvPluginName.GetString(cvName, sizeof(cvName));
	FormatEx(cvName, sizeof(cvName), "%s_log_level", cvName);
	g_cvLogLevel = CreateConVar(cvName, "1", "日志记录级别, 1=关闭, 2=控制台输出, 4=log文件输出, 8=聊天框输出, 16=服务器控制台输出, 32=error文件输出, 数字相加", CVAR_FLAGS);

	HookEvent("player_spawn", evtPlayerSpawn);

	log = new Logger(PLUGIN_PREFIX, g_cvLogLevel.IntValue);

	// 添加声音 Hook
	AddNormalSoundHook(sndHookSmokerWarn);

	if (g_bLateLoad) {
		for (int i = 1; i <= MaxClients; i++) {
			if (!isAiSmoker(i))
				continue;
			g_AiSmokers[i].initData();
		}
	}

}

public void OnAllPluginsLoaded() {
	char path[PLATFORM_MAX_PATH];
	BuildPath(Path_SM, path, sizeof(path), "gamedata/%s.txt", GAMEDATA);
	if (!FileExists(path))
		SetFailState("Mising required gamedata file: %s.", path);

	GameData hGamedata = new GameData(GAMEDATA);
	if (!hGamedata)
		SetFailState("Failed to load %s gamedata.", GAMEDATA);

	// ============================================================
	// Read action constructor of action'SmokerMoveToAttackPosition'
	// ============================================================
	g_hSmokerMove2AtkPosConstructor = ActionConstructor.SetupFromConf(hGamedata, SIG_SMOKER_MOVE_2_ATTACK_POSITION);
	if (!g_hSmokerMove2AtkPosConstructor)
		SetFailState("Failed to find signature: %s in gamedata file: %s.", SIG_SMOKER_MOVE_2_ATTACK_POSITION, GAMEDATA);
	
	// ============================================================
	// Read SDK function 'CTerrorPlayer::GetRunTopSpeed'
	// ============================================================
	StartPrepSDKCall(SDKCall_Entity);
	PrepSDKCall_SetFromConf(hGamedata, SDKConf_Signature, SIG_GET_RUN_TOP_SPEED);
	PrepSDKCall_SetReturnInfo(SDKType_Float, SDKPass_Plain);
	g_hSdkGetRunTopSpeed = EndPrepSDKCall();
	if (!g_hSdkGetRunTopSpeed)
		SetFailState("Failed to find signature: %s in gamedata file: %s.", SIG_GET_RUN_TOP_SPEED, GAMEDATA);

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

	delete hGamedata;
}

public void OnConfigsExecuted() {
	if (!cvTongueRange)
		cvTongueRange = FindConVar("tongue_range");
	g_fTongueRange = !cvTongueRange ? DEFAULT_TONGUE_RANGE : cvTongueRange.FloatValue;
	if (cvTongueRange)
		cvTongueRange.AddChangeHook(cvTongueRangeChangeHook);
}

public void OnPluginEnd() {
	delete log;
	delete g_hSdkGetRunTopSpeed;
	delete g_hSdkSmokerTongueVictim;
}

void evtPlayerSpawn(Event event, const char[] name, bool dontBroadcast) {
	static int client;
	client = GetClientOfUserId(event.GetInt("userid"));
	if (!isAiSmoker(client))
		return;
	
	// 复活/刷出后旧的强制追击命令必须撤销, 否则新生的 Smoker 会直接往旧目标跑
	resetSmokerChaseCommand(client);
	g_AiSmokers[client].initData();
}

Action sndHookSmokerWarn(int clients[MAXPLAYERS], int& numClients, char sample[PLATFORM_MAX_PATH], int& entity,
						int& channel, float& volume, int& level, int& pitch, int& flags, char soundEntry[PLATFORM_MAX_PATH], int& seed) {
	if (entity <= 0 || entity > MaxClients || !isAiSmoker(entity))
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
* 为什么需要这一层: 行为树里 TongueVictim / 走到攻击位之后的等待 这类行为会自己把 bot 停住,
* 它们在每一帧 Update 里把移动清零, 我们无论挂在 PreUpdate、PostUpdate 还是 OnPlayerRunCmd 里下发的
* CommandABot 都可能被同一帧覆盖, 结果就是"看得见 + 够近 + 技能没好"时完全不动
* usercmd 是行为树决策之后才交给引擎的, 改这里不会被行为树覆盖
* 只在前面的追击命令确实没让它动起来时生效 (连续 SMOKER_DRIVE_STUCK_TIME 秒没有位移), 不影响正常寻路/拉人
* @param client Smoker 索引
* @param buttons 本次 usercmd 的按键
* @param vel 本次 usercmd 的前进/侧移速度
* @param angles 本次 usercmd 的视角
**/
stock void driveSmokerTowardTarget(int client, int &buttons, float vel[3], float angles[3]) {
	if (!isAiSmoker(client) || !g_cvAntiRetreat.BoolValue)
		return;

	// 正在拉人 / 正挂着舌头行为等出手, 都不许动
	if (isPullingSomeone(client) || g_AiSmokers[client].m_iTongueAction != 0)
		return;

	if (L4D_IsPlayerStaggering(client) || GetEntityMoveType(client) != MOVETYPE_WALK)
		return;
	if (GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1)
		return;

	// 刚才直线走过去也没靠近 (被墙/障碍挡住), 这段时间先让 CommandABot 绕路
	if (GetGameTime() < g_AiSmokers[client].m_flDriveRetryTime)
		return;

	static int target;
	if (!resolveSmokerChaseTarget(client, target))
		return;

	static float pos[3], targetPos[3], vDir[3], vAng[3], len;
	GetClientAbsOrigin(client, pos);
	GetClientEyePosition(target, targetPos);
	MakeVectorFromPoints(pos, targetPos, vDir);
	vDir[2] = 0.0;
	len = GetVectorLength(vDir);
	// 已经到自己该停的距离了, 不用再往前推
	if (len < CHASE_MIN_GOAL_DIST * 0.8)
		return;

	static bool driving;
	driving = GetGameTime() < g_AiSmokers[client].m_flDriveUntil;

	if (!driving) {
		// 只有"已经确定卡住"才接管, 正常能走的时候交给 CommandABot 寻路
		if (g_AiSmokers[client].m_flStillSince <= 0.0
			|| GetGameTime() - g_AiSmokers[client].m_flStillSince < SMOKER_DRIVE_STUCK_TIME)
			return;
		g_AiSmokers[client].m_flDriveDist = len;
		g_AiSmokers[client].m_flDriveDistTime = GetGameTime();
	} else {
		// 已经在驱动: 只要还在靠近就继续推, 避免"走两帧停一帧"的抽搐
		if (len < g_AiSmokers[client].m_flDriveDist - SMOKER_DRIVE_PROGRESS) {
			g_AiSmokers[client].m_flDriveDist = len;
			g_AiSmokers[client].m_flDriveDistTime = GetGameTime();
		} else if (GetGameTime() - g_AiSmokers[client].m_flDriveDistTime > SMOKER_DRIVE_NO_PROGRESS) {
			// 一直靠近不了: 说明直线方向被挡住了, 放手交给 CommandABot 绕路
			g_AiSmokers[client].m_flDriveUntil = 0.0;
			g_AiSmokers[client].m_flDriveRetryTime = GetGameTime() + SMOKER_DRIVE_NO_PROGRESS * 2.0;
			log.debugAll("Smoker(%N) drive blocked (distance stuck at %.0f), hand back to CommandABot", client, len);
			return;
		}
	}
	g_AiSmokers[client].m_flDriveUntil = GetGameTime() + 0.4;

	GetVectorAngles(vDir, vAng);

	// 引擎按视角方向计算前进方向, 所以把视角转到目标方向再给前进量, 就是朝目标走
	angles[0] = 0.0;
	angles[1] = vAng[1];
	angles[2] = 0.0;
	buttons &= ~(IN_BACK | IN_MOVELEFT | IN_MOVERIGHT | IN_DUCK | IN_JUMP);
	buttons |= IN_FORWARD;
	// usercmd 里真正决定位移的是 forwardmove / sidemove, 按键只是给玩家侧用的, 两个一起给最稳
	vel[0] = 450.0;
	vel[1] = 0.0;

	if (!g_AiSmokers[client].m_bDriveLogged) {
		g_AiSmokers[client].m_bDriveLogged = true;
		log.debugAll("Smoker(%N) is pinned by behavior, drive him toward %N by usercmd (%.0f away)", client, target, len);
	}
}

// ============================================================
// Main
// ============================================================
public Action OnPlayerRunCmd(int client, int& buttons, int& impulse, float vel[3], float angles[3], int& weapon) {
	if (!isAiSmoker(client))
		return Plugin_Continue;

	// 无技能追击看门狗: 不依赖行为树 hook, 每帧兜底一次, 防止行为树重新决策时又跑向掩体
	checkSmokerAntiRetreat(client);

	// 行为树死不放手 (TongueVictim / 攻击位等待) 时, 直接驱动输入朝目标走
	if (g_cvCooldownDrive.BoolValue)
		driveSmokerTowardTarget(client, buttons, vel, angles);

	static int target;
	target = GetClientOfUserId(g_AiSmokers[client].m_iTarget);
	if (!IsValidSurvivor(target) || !IsPlayerAlive(target))
		return Plugin_Continue;

	static float pos[3], targetPos[3], dist;
	GetClientAbsOrigin(client, pos);
	GetClientEyePosition(target, targetPos);
	dist = GetVectorDistance(pos, targetPos);
	
	static bool visible;
	visible = L4D2_IsVisibleToPlayer(client, TEAM_INFECTED, 0, 0, targetPos);
	g_AiSmokers[client].m_bIsVisible2Target = visible;

	// 无法立刻攻击时, 判断是否允许进行连跳操作
	checkeEnableBhop(client, target, buttons, pos, targetPos, dist, visible);
	// 是否允许拉人时视角转向背后
	checkShouldBackVision(client);
}

/**
* 检测目标是否进入到 tongue_range 范围内
* @param client Smoker 客户端索引
* @param target 目标索引
* @param dist 传入的检测距离
* @return bool 是否进入攻击范围
**/
stock bool isTargetEnterAttackRange(int client, int target, const float dist) {
	if (!isAiSmoker(client) || !IsValidSurvivor(target) || !IsPlayerAlive(target))
		return false;
	// 目标已经被别的特感控住 / 倒地 / 挂边时, 舌头是拉不上去的, 不算进入攻击范围
	if (!isSurvivorGrabbable(target))
		return false;
	// 检查是否可以直视目标
	if (!g_AiSmokers[client].m_bIsVisible2Target)
		return false;
	// 保留一点余量
	return dist <= (g_fTongueRange * 0.95);
}

// ============================================================
// Pulling Survivor Turn Vision Back 拉人时是否允许视角转向身后
// ============================================================
Action checkShouldBackVision(int client) {
	if (!g_cvPullBackVision.BoolValue || !isAiSmoker(client))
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
	if (!isAiSmoker(client))
		return false;

	// 舌头已经吐出去并咬住了生还者: 只要 m_tongueVictim 有效就是拉人状态
	// 注意不能再要求"动作必须是 ACT_HOP / ACT_LEAP": 舌头咬住到被拉到面前之间还有一段时间,
	// 那段时间里动画还没切到 HOP, 旧写法会误判成"没在拉人", 结果就是舌头被自己的插件砍断
	static int victim;
	victim = GetEntPropEnt(client, Prop_Send, "m_tongueVictim");
	if (IsValidSurvivor(victim) && IsPlayerAlive(victim))
		return true;

	static int animSeq;
	animSeq = GetEntProp(client, Prop_Send, "m_nSequence");
	// Smoker 拉人时, 30 ACT_HOP, 把人拉到面前后 31 ACT_LEAP
	if (animSeq < 0 || (animSeq != L4D2_ACT_HOP && animSeq != L4D2_ACT_LEAP))
		return false;

	return true;
}

/**
* 检查 Smoker 技能是否冷却完毕
* @param client 客户端索引
* @return bool 是否冷却完毕
**/
stock bool isSmokerReadyToAttack(int client) {
	if (!isAiSmoker(client))
		return false;

	static int ability;
	ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
	if (!IsValidEdict(ability))
		return false;
	static char clsName[32];
	GetEntityClassname(ability, clsName, sizeof(clsName));
	if (strcmp(clsName, "ability_tongue", false) != 0)
		return false;
	
	static float timestamp;
	timestamp = GetEntPropFloat(ability, Prop_Send, "m_timestamp");
	return GetGameTime() >= timestamp;
}

// ============================================================
// Bhop 连跳操作
// ============================================================
Action checkeEnableBhop(int client, int target, int& buttons, const float pos[3], const float targetPos[3], const float dist, const bool visible) {
	if (!g_cvEnableBhop.BoolValue || !isAiSmoker(client) || !IsValidSurvivor(target))
		return Plugin_Continue;
	// 无生还视野不允许连跳
	if (!g_cvBhopNoVision.BoolValue && !visible)
		return Plugin_Continue;
	// 开启进入范围内秒拉, 则技能准备就绪后自身与目标范围满足 tongue_range 之后不允许连跳
	if (g_cvImmPull.BoolValue && isSmokerReadyToAttack(client) && isTargetEnterAttackRange(client, target, dist))
		return Plugin_Continue;

	if (L4D_IsPlayerStaggering(client))
		return Plugin_Continue;

	if (GetEntityMoveType(client) == MOVETYPE_LADDER || GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1)
		return Plugin_Continue;
	
	static float vecVel[3], speed;
	GetEntPropVector(client, Prop_Data, "m_vecVelocity", vecVel);
	speed = SquareRoot(Pow(vecVel[0], 2.0) + Pow(vecVel[1], 2.0));
	if (speed < g_cvBhopMinSpeed.FloatValue)
		return Plugin_Continue;

	if (dist < g_cvBhopMinDist.FloatValue || dist > g_cvBhopMaxDist.FloatValue)
		return Plugin_Continue;

	static float vAbsVelVec[3], vTargetAbsVelVec[3];
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", vAbsVelVec);
	GetEntPropVector(target, Prop_Data, "m_vecAbsVelocity", vTargetAbsVelVec);

	if (IsClientOnGround(client) && nextTickPosCheck(client, visible)) {
		static float vPredict[3], vDir[3], vFwd[3], vRight[3];
		// 不可见目标的情况下, 使用当前速度向量角度进行连跳加速
		if (!visible) {
			GetVectorAngles(vecVel, vDir);
			GetAngleVectors(vDir, vFwd, vRight, NULL_VECTOR);
		} else {
			// 计算目标下一帧的位置, 然后根据这个位置进行连跳加速
			AddVectors(targetPos, vTargetAbsVelVec, vPredict);
			MakeVectorFromPoints(pos, vPredict, vDir);
			vDir[2] = 0.0;
			NormalizeVector(vDir, vDir);
			// vFwd 为加速度方向向量, vDir 为到目标方向向量
			vFwd = vDir;
			// 增加水平偏移让跳跃轨迹稍微左右摆动
			if (g_cvBhopSideMaxAng.FloatValue > 0.0) {
				static float vFwdAng[3], yawOff;
				GetVectorAngles(vFwd, vFwdAng);
				yawOff = GetRandomFloatInRange(g_cvBhopSideMinAng.FloatValue, g_cvBhopSideMaxAng.FloatValue);
				if (!g_AiSmokers[client].m_bToggleSide)
					yawOff = -yawOff;
				g_AiSmokers[client].m_bToggleSide = !g_AiSmokers[client].m_bToggleSide;
				// 应用水平方向偏移
				vFwdAng[1] = angleNormalize(vFwdAng[1] + yawOff);
				// 转回向量
				GetAngleVectors(vFwdAng, vFwd, NULL_VECTOR, NULL_VECTOR);
			}
		}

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
				NormalizeVector(vFwd, vFwd);
				ScaleVector(vFwd, g_cvBhopImpulse.FloatValue);
				AddVectors(vAbsVelVec, vFwd, vAbsVelVec);
				TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vAbsVelVec);
			} else {
				// 有生还者视野, 向前时, 直接使用原来已经计算好的前向向量替换当前速度向量, 达到轨迹左右摆动效果
				NormalizeVector(vFwd, vFwd);
				ScaleVector(vFwd, (speed + g_cvBhopImpulse.FloatValue));
				AddVectors(vAbsVelVec, vFwd, vAbsVelVec);
				TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vFwd);
			}
		} else if (backOnly && (vecVel[0] > 0.0 && vecVel[1] > 0.0)) {
			vFwd[0] = vecVel[0];
			vFwd[1] = vecVel[1];
			vFwd[2] = 0.0;
			NormalizeVector(vFwd, vFwd);
			ScaleVector(vFwd, g_cvBhopImpulse.FloatValue);
			AddVectors(vAbsVelVec, vFwd, vAbsVelVec);
			// 向后连跳, 使用当前速度方向作为加速度方向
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
			NormalizeVector(vRight, vRight);
			// 避免左右键同时按下仍触发侧向加速
			if (rightOnly ^ leftOnly) {
				ScaleVector(vRight, g_cvBhopImpulse.FloatValue * (rightOnly ? 1.0 : -1.0));
				AddVectors(vAbsVelVec, vRight, vAbsVelVec);
				TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vAbsVelVec);
			}
		}
		return Plugin_Changed;
	}

	// 检查空速是否大于限制速度
	if (speed > g_cvBhopMaxSpeed.FloatValue) {
		NormalizeVector(vecVel, vecVel);
		ScaleVector(vecVel, g_cvBhopMaxSpeed.FloatValue);
		SetEntPropVector(client, Prop_Data, "m_vecVelocity", vecVel);
	}
	// 在空中的时候, 检查是否连跳过头
	static float angle, vDir[3], vAbsVelVecCpy[3];
	vAbsVelVecCpy = vAbsVelVec;
	NormalizeVector(vAbsVelVec, vAbsVelVec);
	MakeVectorFromPoints(pos, targetPos, vDir);
	NormalizeVector(vDir, vDir);
	vAbsVelVec[2] = vDir[2] = 0.0;

	static float dx, dz, pitch;
	dx = SquareRoot(Pow(targetPos[0] - pos[0], 2.0) + Pow(targetPos[1] - pos[1], 2.0));
	dz = targetPos[2] - pos[2];
	pitch = RadToDeg(ArcTangent(dz / dx));
	// 如果玩家处在Smoker上方或者下方, 俯仰角大于 45 度, 放弃速度修正
	// if target is above or below Smoker, pitch > 45°, give up air velocity vector direction modify
	if (pitch > 45.0)
		return Plugin_Continue;

	// 计算夹角, 夹角不超过范围, 且可视, 没有按后退键才允许修正
	angle = RadToDeg(ArcCosine(GetVectorDotProduct(vAbsVelVec, vDir)));
	if (visible
		&& angle > g_cvAirVecModifyDegree.FloatValue && angle < g_cvAirVecModifyMaxDegree.FloatValue
		&& GetEngineTime() - g_AiSmokers[client].m_flLastAirModifyTime > g_cvAirVecModifyInterval.FloatValue
		&& ((buttons & IN_FORWARD) && !(buttons & IN_BACK))) {
			log.debugAll("%N triggered air speed modify, current vector angle: %.2f", client, angle);
			static float runTopSpeed;
			runTopSpeed = SDKCall(g_hSdkGetRunTopSpeed, client);
			ScaleVector(vDir, runTopSpeed + g_cvBhopImpulse.FloatValue);
			log.debugAll("%N's run top speed: %.2f, speed vec len: %.2f, new vector length: %.2f", client, runTopSpeed, speed, GetVectorLength(vDir));
			vDir[2] = vAbsVelVecCpy[2];
			// 应用新的速度方向
			TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, vDir);
			g_AiSmokers[client].m_flLastAirModifyTime = GetEngineTime();
	}

	return Plugin_Continue;
}

stock bool nextTickPosCheck(int client, bool visible) {
	if (!isAiSmoker(client))
		return false;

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
	hTrace = TR_TraceHullFilterEx(pos, endPos, {-36.0, -36.0, 10.0}, {36.0, 36.0, 72.0}, MASK_PLAYERSOLID, _TraceWallFilter, client);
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
		if (floatIsNan(angle) || angle > g_cvBhopNoVisionMaxAng.FloatValue) {
			delete hTrace;
			return false;
		}
	}

	delete hTrace;
	// 检测下一帧向下的位置是否会死亡
	static float downPos[3];
	downPos = endPos;
	downPos[2] -= 99999.0;
	hTrace = TR_TraceHullFilterEx(endPos, downPos, {-16.0, -16.0, 0.0}, {16.0, 16.0, 0.0}, MASK_PLAYERSOLID, _TraceWallFilter, client);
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
// 目标缓存
// ============================================================
public Action L4D2_OnChooseVictim(int smoker, int &curTarget) {
	if (!isAiSmoker(smoker) || !IsValidSurvivor(curTarget))
		return Plugin_Continue;
	// Smoker 无能力强制追击目标且处于切换更近目标状态时, 不覆盖
	if (g_AiSmokers[smoker].m_bIsMove2ChangeTar)
		return Plugin_Continue;

	if (!IsValidSurvivor(g_AiSmokers[smoker].m_iTarget) || GetClientOfUserId(g_AiSmokers[smoker].m_iTarget) != curTarget)
		g_AiSmokers[smoker].m_iTarget = GetClientUserId(curTarget);

	return Plugin_Continue;
}

// ============================================================
// Actions Hook 是否启用无技能追击
// ============================================================
public void OnActionCreated(BehaviorAction action, int actor, const char[] name) {
	if (!isAiSmoker(actor))
		return;

	// 防止 Smoker 舌头被切断后卡在 TongueVictim 行为
	if (strcmp(name, ACT_NAME_TONGUE_VICTIM, false) == 0) {
		action.OnUpdate = onSmokerTongueVictimOnUpdate;
	}

	// Smoker 进入 tongue_range 范围内立刻将 MoveToAttackPosition 行为替换为 TongueVictim 行为, 令其吐舌头
	if (strcmp(name, ACT_NAME_MOVE_TO_ATTACK_POSITION, false) == 0) {
		if (g_cvImmPull.BoolValue) {
			action.OnUpdate = onSmokerMoveToAtkPosOnUpdate;
		}
		// 技能冷却期间不吐舌头, 但也不能站在攻击位干等: 这里在每帧原生更新之后补一条追击命令
		// 必须挂在 PostUpdate, 和逃跑行为一样: 同一帧里原生行为会先下发它自己的命令, 早发的会被覆盖
		if (g_cvAntiRetreat.BoolValue) {
			action.OnUpdatePost = onSmokerAtkPosMovePost;
		}
	}

	if (g_cvAntiRetreat.BoolValue) {
		// Smoker 正在逃跑的时候, hook 每帧更新函数
		// 注意: 这里不能在创建行为时用 isSmokerReadyToAttack 做一次性判断
		// SmokerRetreatToCover 是一个会长驻的行为, 创建时机和"当时有没有技能"并不完全同步,
		// 只要创建的那一刻技能"看起来"是就绪的, 整个这次逃跑就不会被接管, 表现就是"有时候管用, 有时候还是跑"
		if (strcmp(name, ACT_NAME_RETREAT, false) == 0) {
			// PreUpdate: 技能 CD 结束后把逃跑行为换成找位置吐舌头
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
* Smoker 技能已经准备就绪, 进入 SmokerMoveToAttackPosition 行为, 进行攻击找位, Hook OnUpdate 每帧更新函数
* 检测若与目标距离在 tongue_range 范围内, 则将 MoveToAttackPosition 行为更改为 TongueVictim 行为, 令其吐舌头
* @param action 当前动作
* @param actor 动作父实体
* @param interval 上一次调用到这次调用的间隔时间
* @param result 上一次执行子行为的返回结果
* @return Action
**/
Action onSmokerMoveToAtkPosOnUpdate(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!g_cvImmPull.BoolValue || !isAiSmoker(actor))
    	return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	// TongueVictim 行为一挂上, 行为内部就会让 Smoker 停下来 (不再寻路移动),
	// 只有舌头真的吐出去 / 行为被结束才会解放, 所以绝不能"舌头根本吐不出去"的时候还挂它:
	// 1. 舌头还没冷却完 (典型: 舌头刚被砍断) -> 挂上去也只会在原地等, 生还者只要在视野里它就一直不动
	// 2. 上一次挂上去没吐出去, 刚被结束 -> 给一段回退时间, 先把移动还给行为树
	if (!isSmokerReadyToAttack(actor) || GetGameTime() < g_AiSmokers[actor].m_flTongueForceBlockUntil)
		return Plugin_Continue;
	
	// 目标可能已经被别的特感抢走了 (被 Charger 撞住 / Hunter 扑住 / Jockey 骑住 / 另一个 Smoker 拉住),
	// 或者已经倒地、挂边、死亡。这种目标 Smoker 的舌头是拉不上去的: checkShouldAttack 会一直返回 ANSWER_NO,
	// 如果仍然照旧构造 TongueVictim 行为, Smoker 就会永远卡在这个行为里, 站在目标旁边一动不动。
	// 所以这里先解析出一个真正可以被攻击的目标 (缓存目标失效时会自动换成最近的可用目标)
	static int target;
	if (!resolveSmokerChaseTarget(actor, target))
		return Plugin_Continue;

	static float pos[3], targetPos[3], dist;
	GetClientAbsOrigin(actor, pos);
	GetClientEyePosition(target, targetPos);
	dist = GetVectorDistance(pos, targetPos);
	// 目标没有进入到攻击范围, 不处理
	if (!isTargetEnterAttackRange(actor, target, dist))
		return Plugin_Continue;
	
	static BehaviorAction newAction;
	newAction = createSmokerTongueVictim(actor, target);
	if (!newAction)
		return Plugin_Continue;

	// 已经决定吐舌头了, 先把之前追击时下发的那条移动命令撤掉, 否则它会一边往目标点跑一边吐舌头
	resetSmokerChaseCommand(actor);

	action.ChangeTo(newAction);
	return Plugin_Changed;
}

/**
* SmokerMoveToAttackPosition 行为每帧更新结束后的回调 (PostUpdate)
* 原生行为走到攻击位 / 找不到合适攻击位时, 会原地等 checkShouldAttack 变成 YES,
* 舌头在冷却期间这个"等"就是生还者看到的"站在视线里一动不动" (只有生还者出了视野, 行为树换成逃跑行为才会重新移动)
* 这里在技能没好 (含刚试过吐不出去的回退时间) 时, 用和逃跑追击完全相同的一套 BOT_CMD_MOVE 让它压上去
* @param action 当前动作
* @param actor 动作父实体
* @param interval 上一次调用到这次调用的间隔时间
* @param result 上一次执行子行为的返回结果
* @return Action
**/
Action onSmokerAtkPosMovePost(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!g_cvAntiRetreat.BoolValue || !isAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	// 正在拉人, 不能动
	if (isPullingSomeone(actor))
		return Plugin_Continue;

	// 技能真的就绪了: 把控制权交回原生行为, 它自己会找位置, 进范围后由 onSmokerMoveToAtkPosOnUpdate 换成吐舌头
	// 同时必须撤掉追击命令, 否则 BOT_CMD_MOVE 会一直生效, 它跑到目标点也不会吐舌头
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
* 由于 checkShouldAttack 函数存在, Smoker 一旦生成在距离目标 tongue_range 范围内, 则会立刻攻击, 若此时舌头被砍断, 则会卡在 SmokerTongueVictim 行为中, 无法转换到逃跑行为
* 因此 Hook 这个行为的 OnUpdate 函数, 检测若 Smoker 技能未冷却完毕且不是在拉人状态中卡在这个行为, 则将这个行为结束
* SmokerTongueVictim 行为每帧的更新函数
* @param action 当前动作
* @param actor 动作父实体
* @param interval 上一次调用到这次调用的间隔时间
* @param result 上一次执行子行为的返回结果
* @return Action
**/
Action onSmokerTongueVictimOnUpdate(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!isAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	// 舌头已经咬住生还者, 不要动它
	if (isPullingSomeone(actor)) {
		g_AiSmokers[actor].m_iTongueWatchAction = 0;
		return Plugin_Continue;
	}

	// 如果舌头技能未冷却完毕, 且没有在拉人, 这时候如果处于 TongueVictim 行为则会令舌头卡住, 结束这个行为
	if (!isSmokerReadyToAttack(actor)) {
		g_AiSmokers[actor].m_iTongueWatchAction = 0;
		resetSmokerTongueRecord(actor);
		action.Done();
		return Plugin_Changed;
	}

	// 不是插件自己构造的 TongueVictim 行为 (行为树自己建的那条): 同样不能让它无限占着
	// 行为树在这个行为里会让 bot 停下来, 舌头不吐出去就一直站着, 表现就是"看得见、够近、就是不动"
	// 这里按行为地址计时, 同一条行为超过 TONGUE_ACTION_MAX_WAIT 还没咬住人就直接结束
	if (g_AiSmokers[actor].m_iTongueAction == 0 || view_as<int>(action) != g_AiSmokers[actor].m_iTongueAction) {
		if (g_AiSmokers[actor].m_iTongueWatchAction != view_as<int>(action)) {
			g_AiSmokers[actor].m_iTongueWatchAction = view_as<int>(action);
			g_AiSmokers[actor].m_flTongueWatchStart = GetGameTime();
			return Plugin_Continue;
		}

		if (GetGameTime() - g_AiSmokers[actor].m_flTongueWatchStart <= TONGUE_ACTION_MAX_WAIT)
			return Plugin_Continue;

		log.debugAll("Smoker(%N) native tongue action stuck %.2fs, done it and back off %.1fs",
			actor, GetGameTime() - g_AiSmokers[actor].m_flTongueWatchStart, TONGUE_FORCE_BACKOFF);
		g_AiSmokers[actor].m_flTongueForceBlockUntil = GetGameTime() + TONGUE_FORCE_BACKOFF;
		g_AiSmokers[actor].m_iTongueWatchAction = 0;
		action.Done();
		return Plugin_Changed;
	}

	// 技能就绪却一直放不出舌头, 原因基本只有一个: 目标已经被别的特感抢走了 (被控住) / 倒地 / 挂边 / 死亡
	// 这种目标舌头永远吐不出去, checkShouldAttack 一直返回 ANSWER_NO, 原生行为树也不会自己结束这个行为,
	// 表现就是 Smoker 站在原地一动不动, 直到这一回合结束
	static int tongueTarget;
	tongueTarget = GetClientOfUserId(g_AiSmokers[actor].m_iTongueTarget);
	if (!isChaseTargetUsable(tongueTarget)) {
		log.debugAll("Smoker(%N) tongue action invalid, target %d is not grabbable anymore, done it", actor, tongueTarget);
		g_AiSmokers[actor].m_flTongueForceBlockUntil = GetGameTime() + TONGUE_FORCE_BACKOFF;
		resetSmokerTongueRecord(actor);
		action.Done();
		return Plugin_Changed;
	}

	// 目标还有效但迟迟吐不出去 (技能其实还在冷却 / 被挡住 / 跑出射程 / 缩回掩体),
	// 超时后同样结束行为, 把移动还给它, 并且回退一段时间, 避免它被反复钉在原地
	if (GetGameTime() - g_AiSmokers[actor].m_flTongueWaitStart > TONGUE_ACTION_MAX_WAIT) {
		static float pos[3], targetPos[3];
		GetClientAbsOrigin(actor, pos);
		GetClientEyePosition(tongueTarget, targetPos);
		log.debugAll("Smoker(%N) tongue action stuck %.2fs, dist %.0f, ready %d, done it and back off %.1fs",
			actor, GetGameTime() - g_AiSmokers[actor].m_flTongueWaitStart,
			GetVectorDistance(pos, targetPos), isSmokerReadyToAttack(actor) ? 1 : 0, TONGUE_FORCE_BACKOFF);
		g_AiSmokers[actor].m_flTongueForceBlockUntil = GetGameTime() + TONGUE_FORCE_BACKOFF;
		resetSmokerTongueRecord(actor);
		action.Done();
		return Plugin_Changed;
	}

	return Plugin_Continue;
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
	if (!g_cvAntiRetreat.BoolValue || !isAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	// Smoker 拉到人时也会进入 SmokerRetreatToCover, 不要打断
	if (isPullingSomeone(actor))
		return Plugin_Continue;

	static int target;
	if (!resolveSmokerChaseTarget(actor, target))
		return Plugin_Continue;

	// 技能 CD 已经走完: 主动切到找位置吐舌头的行为, 不要等原生逻辑自己决策
	// (刚试过吐不出去、还在回退时间里就不切, 否则切过去也只会在原地等)
	if (isSmokerReadyToAttack(actor) && GetGameTime() >= g_AiSmokers[actor].m_flTongueForceBlockUntil) {
		// 撤销强制追击, 否则 BOT_CMD_MOVE 会一直生效, 它会跑到最后那个点而不吐舌头
		resetSmokerChaseCommand(actor);

		static BehaviorAction newAction;
		newAction = createSmokerMoveToPosition(target);
		if (!newAction)
			return Plugin_Continue;

		g_AiSmokers[actor].m_bIsMove2ChangeTar = false;
		action.ChangeTo(newAction, "Cooldown End, Force Attack");
		return Plugin_Changed;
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
	if (!g_cvAntiRetreat.BoolValue || !isAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	if (isPullingSomeone(actor))
		return Plugin_Continue;

	// 技能就绪: 交给 onSmokerRetreatOnUpdate 换成找攻击位行为, 这里只负责把移动命令撤掉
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
* 2. 或者发现比当前目标更近的生还者，则切换追击目标
* @param action 当前动作
* @param actor 动作父实体
* @return Action
**/
Action onMove2Change2Attack(BehaviorAction action, int actor, float interval, ActionResult result) {
	if (!g_cvAntiRetreat.BoolValue || !isAiSmoker(actor))
		return Plugin_Continue;
	g_AiSmokers[actor].m_flLastActionTick = GetGameTime();

	static int target, nearestTar;
	target = GetClientOfUserId(g_AiSmokers[actor].m_iTarget);
	// 当前目标 (无论是缓存的原目标, 还是更换的更近的目标) 一旦无效, 立即释放 m_bIsMove2ChangeTar, 让 L4D2_OnChooseVictim 选择目标
	if (!isChaseTargetUsable(target)) {
		g_AiSmokers[actor].m_bIsMove2ChangeTar = false;
		// 立即完成当前动作, 回到 RetreatToCover 状态决策下一步动作
		action.Done();
		return Plugin_Changed;
	}
	
	// 检查 Smoker 技能冷却时间, 如果冷却完了, 立即构造 SmokerMoveToAttackPosition 令 Smoker 攻击目标
	if (isSmokerReadyToAttack(actor)) {
		log.debugAll("Smoker(%N) cooldown end, force him to attack %N", actor, target);
		// 撤销强制追击, 把控制权交回行为树
		resetSmokerChaseCommand(actor);

		// 更改当前动作
		static BehaviorAction newAction;
		newAction = createSmokerMoveToPosition(target);
		if (!newAction)
			return Plugin_Continue;
		
		// 直到技能冷却结束, 允许之后使用 L4D2_OnChooseVictim 中的目标覆盖缓存中的目标, 然后将当前 BehaviorMoveTo 行为更改为 MoveToAttackPosition 行为
		g_AiSmokers[actor].m_bIsMove2ChangeTar = false;
		action.ChangeTo(newAction, "Cooldown End, Force Attack");
		return Plugin_Changed;
	}

	// 每隔 ai_smoker3_move2_newtar_interval 秒, 检测是否还有比当前目标更近的生还者, 有则改为追更近的
	if (GetEngineTime() - g_AiSmokers[actor].m_flLastTarCheckTime >= g_cvMove2NewTarInterval.FloatValue) {
		g_AiSmokers[actor].m_flLastTarCheckTime = GetEngineTime();
		nearestTar = getClosestSurvivorAndValid(actor, -1);
		if (isChaseTargetUsable(nearestTar) && nearestTar != target) {
			// 更换当前目标到最近的生还者
			g_AiSmokers[actor].m_iTarget = GetClientUserId(nearestTar);
			g_AiSmokers[actor].m_bIsMove2ChangeTar = true;
			log.debugAll("Smoker(%N) target %N, find a nearer target %N, change to move to %N", actor, target, nearestTar, nearestTar);
		}
	}

	// 这里绝对不要再用 action.Done() 去"刷新"追击位置:
	// Done 会让行为树退回 SmokerRetreatToCover 重新决策, 每重新决策一次就有一次重新选掩体继续逃跑的机会,
	// 表现出来就是 Smoker 在"追你"和"往掩体跑"之间来回切换 (经常看起来还是在逃跑的原因之一)
	// 新的目标点由 PostUpdate 的 onSmokerRetreatMovePost 按 ai_smoker3_anti_retreat_refresh 重新下发, 行为树不需要重建
	return Plugin_Continue;
}

/**
* 创建 SmokerMoveToPosition 行为
* @param target 目标生还者索引
* @return BehaviorAction
**/
stock BehaviorAction createSmokerMoveToPosition(int target) {
	if (!IsValidSurvivor(target))
		return INVALID_ACTION;

	static BehaviorAction action;
	// 调用构造函数初始化申请的内存块
	action = g_hSmokerMove2AtkPosConstructor.Execute(target);
	if (action == INVALID_ACTION)
		return INVALID_ACTION;

	// 自己构造的行为不一定走 OnActionCreated, 这里显式挂上两个 hook,
	// 否则"技能就绪 -> 去攻击位"以后没人接管: 走不到位置上吐舌头, 也不会在冷却时追击
	if (g_cvImmPull.BoolValue)
		action.OnUpdate = onSmokerMoveToAtkPosOnUpdate;
	if (g_cvAntiRetreat.BoolValue)
		action.OnUpdatePost = onSmokerAtkPosMovePost;

	return action;
}

/**
* 创建 SmokerTongueVictim 行为
* @param actor Smoker 索引
* @param target 目标生还者索引
* @return BehaviorAction
**/
stock BehaviorAction createSmokerTongueVictim(int actor, int target) {
	if (!IsValidSurvivor(target) || !isAiSmoker(actor))
		return INVALID_ACTION;

	static BehaviorAction action;
	action = ActionsManager.Allocate(ACT_SIZE_TONGUE_VICTIM);
	if (action == INVALID_ACTION)
		return INVALID_ACTION;
	
	SDKCall(g_hSdkSmokerTongueVictim, action, target);

	// 自己构造的行为不一定走 OnActionCreated, 这里显式挂上监控, 保证"吐不出去"能被及时发现并结束
	action.OnUpdate = onSmokerTongueVictimOnUpdate;

	// 把这条行为锁定的目标记录下来, 后面 Update 时才能校验这条行为的条件是否还成立
	g_AiSmokers[actor].m_iTongueAction = view_as<int>(action);
	g_AiSmokers[actor].m_iTongueTarget = GetClientUserId(target);
	g_AiSmokers[actor].m_flTongueWaitStart = GetGameTime();
	return action;
}

/**
* 清掉插件记录的 TongueVictim 行为信息
* @param actor Smoker 索引
**/
stock void resetSmokerTongueRecord(int actor) {
	if (actor <= 0 || actor > MaxClients)
		return;

	g_AiSmokers[actor].m_iTongueAction = 0;
	g_AiSmokers[actor].m_iTongueTarget = -1;
	g_AiSmokers[actor].m_flTongueWaitStart = 0.0;
}

stock int getClosestSurvivorAndValid(int smoker, int excludeTar = -1) {
	if (!isAiSmoker(smoker))
		return -1;
	
	static int target;
	static float pos[3], targetPos[3];
	// 这个静态 ArrayList 不能再 delete: delete 之后句柄变量并不会变成 null,
	// 下一次调用会拿一个已经释放的 handle 去 Push, 抛 Invalid Handle 错误, 函数直接中断返回 0,
	// 表现出来就是"找不到目标", 换目标 / 无技能追击全部失效
	static ArrayList targets;
	if (!targets)
		targets = new ArrayList(2);

	targets.Clear();

	GetClientAbsOrigin(smoker, pos);
	for (int i = 1; i <= MaxClients; i++) {
		if (i == smoker || i == excludeTar)
			continue;
		if (!IsValidSurvivor(i) || !IsPlayerAlive(i) || IsClientPinned(i) || IsClientIncapped(i) || IsClientHanging(i))
			continue;

		GetClientAbsOrigin(i, targetPos);
		targets.Set(targets.Push(GetVectorDistance(pos, targetPos)), i, 1);
	}

	if (targets.Length < 1)
		return -1;

	SortADTArray(targets, Sort_Ascending, Sort_Float);
	target = targets.Get(0, 1);
	return target;
}

// ============================================================
// 无技能追击 (Anti Retreat)
// ============================================================

/**
* 生还者当前是否还能被特感控住 (没有被任何特感控住 / 没有倒地 / 没有挂边)
* 已经被 Charger 撞住、Hunter 扑住、Jockey 骑住, 或者被另一个 Smoker 拉住的生还者,
* Smoker 的舌头是拉不上去的 (checkShouldAttack 会一直返回 ANSWER_NO), 这种目标不能当作攻击目标
* @param target 生还者索引
* @return bool 是否可攻击
**/
stock bool isSurvivorGrabbable(int target) {
	if (!IsValidSurvivor(target) || !IsPlayerAlive(target))
		return false;
	if (IsClientIncapped(target) || IsClientHanging(target) || IsClientPinned(target))
		return false;

	return true;
}

/**
* 判断能否作为无技能追击的目标
* 注意: IsValidSurvivor 只判断队伍, 不判断死活, 所以这里必须自己补 IsPlayerAlive,
* 否则会给已死/已倒地的生还者下发 BOT_CMD_MOVE, 命令下发失败后 Smoker 就继续按原生逻辑逃跑
* @param target 生还者索引
* @return bool 是否可用
**/
stock bool isChaseTargetUsable(int target) {
	return isSurvivorGrabbable(target);
}

/**
* 解析无技能追击的目标: 优先用缓存目标, 缓存失效时回退到最近的可用生还者
* @param smoker Smoker 索引
* @param target 输出目标索引
* @return bool 是否解析到有效目标
**/
stock bool resolveSmokerChaseTarget(int smoker, int &target) {
	target = GetClientOfUserId(g_AiSmokers[smoker].m_iTarget);
	if (isChaseTargetUsable(target))
		return true;

	target = getClosestSurvivorAndValid(smoker, -1);
	if (!isChaseTargetUsable(target)) {
		target = -1;
		return false;
	}

	// 同步回缓存, 避免 L4D2_OnChooseVictim 没被触发时一直拿空目标
	g_AiSmokers[smoker].m_iTarget = GetClientUserId(target);
	return true;
}

/**
* 以 pointPos 为基准, 沿"pointPos -> selfPos"方向偏移 distance 得到新的目标点
* 用这个函数保证追击/站位目标点永远离 Smoker 自己有距离:
* CommandABot 的目标点如果就是自己站着的那个位置, BOT_CMD_MOVE 不会有任何位移 (多数情况下还会直接返回 false),
* 典型场景: 生还者被舌头拉到 Smoker 面前, 舌头刚好被砍断, 这时追击点正好压在自己身上,
* 结果就是 Smoker 一动不动地等到技能冷却结束, 看起来像卡死
* @param selfPos Smoker 位置
* @param pointPos 基准点 (生还者位置), 同时也是输出目标点
* @param distance 偏移距离
**/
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
* 目标点永远取"生还者 -> 自身"方向上、距离生还者 standoff 的点:
* standoff 优先用 ai_smoker3_anti_retreat_stop_dist, 没配 (0) 时至少保持 CHASE_MIN_GOAL_DIST,
* 这样 Smoker 在舌头 CD 期间是站在生还者外侧压着, 而不是贴到脸上送死, 也不会因为目标点在自己脚下而站着不动
* @param smoker Smoker 索引
* @param target 目标生还者索引
* @param goalPos 输出目标点
**/
stock void computeSmokerChaseGoal(int smoker, int target, float goalPos[3]) {
	GetClientAbsOrigin(target, goalPos);

	static float selfPos[3], standoff;
	standoff = g_cvAntiRetreatStopDist.FloatValue;
	if (standoff < CHASE_MIN_GOAL_DIST)
		standoff = CHASE_MIN_GOAL_DIST;
	GetClientAbsOrigin(smoker, selfPos);
	placeGoalAtDistance(selfPos, goalPos, standoff);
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

	log.debugAll("Smoker(%N) failed to issue BOT_CMD_MOVE, goal is unreachable", smoker);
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
	if (GetEngineTime() - g_AiSmokers[client].m_flLastChaseCmdTime < g_cvAntiRetreatRefresh.FloatValue)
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
	log.debugAll("Smoker(%N) forced chase command has been reset", smoker);
}

/**
* 无技能追击看门狗 (每帧由 OnPlayerRunCmd 调用)
* 不依赖行为树 hook: 只要舌头没冷却完, 就持续把 Smoker 的 BOT_CMD_MOVE 钉在生还者身上,
* 这样即使行为树又把动作重新决策成 RetreatToCover, 最多一帧就会被拉回来
* @param client Smoker 索引
**/
void checkSmokerAntiRetreat(int client) {
	if (!isAiSmoker(client))
		return;

	// 记录"连续多久没有水平位移", 只用于诊断 (舌头被砍断 / 目标被抢走之后如果还是站着不动, 日志里能看出卡在哪)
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
	if (!g_cvAntiRetreat.BoolValue
		|| pulling
		|| L4D_IsPlayerStaggering(client)
		|| GetEntityMoveType(client) == MOVETYPE_LADDER
		|| GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1) {
		resetSmokerChaseCommand(client);
		return;
	}

	// 缓存的目标已经被别的特感抢走 / 倒地 / 挂边 / 死亡时, 立刻清掉缓存并解除换目标锁定,
	// 让 L4D2_OnChooseVictim 和 resolveSmokerChaseTarget 可以重新选目标,
	// 否则插件会一直抱着一个"永远拉不上"的目标不放, 行为树也会跟着在这个目标上打转
	if (!isChaseTargetUsable(GetClientOfUserId(g_AiSmokers[client].m_iTarget))) {
		g_AiSmokers[client].m_iTarget = -1;
		g_AiSmokers[client].m_bIsMove2ChangeTar = false;
	}

	static int target;
	if (!resolveSmokerChaseTarget(client, target)) {
		resetSmokerChaseCommand(client);
		// 场上没有可以追击的目标时会走到这里, 顺手记一条日志, 方便判断"站着不动"到底是缺目标还是命令没生效
		if (!g_AiSmokers[client].m_bStuckLogged && g_AiSmokers[client].m_flStillSince > 0.0
			&& GetGameTime() - g_AiSmokers[client].m_flStillSince >= SMOKER_STUCK_TIME) {
			g_AiSmokers[client].m_bStuckLogged = true;
			log.debugAll("Smoker(%d) idle: no usable chase target (cached %d), still %.1fs",
				client, g_AiSmokers[client].m_iTarget, GetGameTime() - g_AiSmokers[client].m_flStillSince);
		}
		return;
	}

	// 技能就绪: 正常情况下把控制权交回原生行为, 它自己会找攻击位、进范围后吐舌头
	// 舌头"看起来就绪"但刚试过吐不出去 (m_flTongueForceBlockUntil 还没过) 时不算就绪, 继续追击
	static bool ready;
	ready = isSmokerReadyToAttack(client) && GetGameTime() >= g_AiSmokers[client].m_flTongueForceBlockUntil;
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
	static float pos[3];
	tickSmokerChaseCommand(client, target);

	// 诊断: 命令一直在下发却还是原地不动, 说明 CommandABot 没真正生效 (目标点不可达 / 状态被锁),
	// 这种时候把当时的状态打出来, 比在游戏里肉眼猜要靠谱
	if (!g_AiSmokers[client].m_bStuckLogged && g_AiSmokers[client].m_flStillSince > 0.0
		&& GetGameTime() - g_AiSmokers[client].m_flStillSince >= SMOKER_STUCK_TIME) {
		g_AiSmokers[client].m_bStuckLogged = true;
		GetClientAbsOrigin(client, pos);
		log.debugAll("Smoker(%d) issued chase but not moving: still %.1fs, target %d, goalDist %.0f, ready %d, pulling %d, seq %d, forced %d",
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
static void rescueReadySmoker(int client, int target) {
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
	log.debugAll("Smoker(%N) ready but still %.1fs, re-issue attack behavior toward %N",
		client, GetGameTime() - g_AiSmokers[client].m_flStillSince, target);
}
