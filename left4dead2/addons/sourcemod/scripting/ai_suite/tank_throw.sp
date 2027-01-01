/**
 * tank_throw.sp —— Tank 跳砖与投石动作（原 modules/AI_Tank.sp）
 *
 * 负责：
 *   - 跳砖：投石起手时的起跳 + 前冲（TANK_JUMP_* 常量，默认 TANK_JUMP_TIME=0 关闭）；
 *   - 投石动画加速与 CThrow 4 个 CountdownTimer 对齐（TANK_THROW_* 常量）；
 *   - 低抛改双手投掷、挥拳转向、投石时微调朝向、障碍物/低矮动作播放倍率。
 * 投石弹道瞄准在 tank_rock.sp（原同样位于 AI_HardSI_new.sp）。
 */

#define SEQUENCE_ONEHAND 49
#define SEQUENCE_UNDERHAND 50
#define SEQUENCE_TWOHAND 51

float g_fTankFaceTargetUntil[MAXPLAYERS + 1];

// =========================================================================
// 跳砖：投石起手时给 Tank 一次"起跳 + 前冲"
//
// 以前的两个硬伤：
//   1. 水平速度写死 200，而 Tank 跑速是 300 —— 起跳瞬间反而把速度砍下来，所以"不远"；
//   2. 竖直冲量只在一帧里试一次，那一帧如果不在 FL_ONGROUND（下坡、被 NextBot 顶离地、
//      起手帧地面标记还没回来），之后再也不补 —— 表现就是"完全没跳，只是往前挪一下"。
//
// 现在的做法：
//   - 竖直方向在窗口内逐帧重试，不再"试一次就算"；前几帧直接写 m_vecAbsVelocity，
//     连续几帧还在地面就改用 m_vecBaseVelocity（movement 会把它并入速度，不受地面吸附影响）；
//   - 不用 IN_JUMP：跳跃按钮有可能打断投掷动作，宁可走速度这条路；
//   - 水平取 max(当前速度, TANK_JUMP_SPEED)，只会加速不会减速；
//   - 参数通过顶部 #define 调整；TANK_JUMP_TIME 默认为 0，即关闭跳砖。
// =========================================================================
#define TANK_JUMP_DIRECT_TRIES 3   // 前 N 帧直接写竖直速度，之后改 base velocity
#define TANK_MELEE_SCAN_DELAY 0.0  // 近战挥拳扫描间隔（原 AI_Tank.sp 顶部定义，0 = 每帧）
// 固定参数（原 ConVar 默认值）
#define TANK_JUMP_SPEED 250.0			// 跳砖水平冲刺速度（不低于 Tank 当前速度）
#define TANK_JUMP_HEIGHT 250.0			// 跳砖起跳竖直速度
#define TANK_JUMP_TIME 0.0			// 跳砖水平推力持续时间(秒)，0=关闭跳砖（原默认）
#define TANK_JUMP_MAX_HEIGHT 120.0		// 跳砖期间相对起跳地面的最大高度
#define TANK_THROW_PLAYBACK_RATE 1.5		// 投石前半段（抓石头）播放倍率
#define TANK_THROW_FAST_CYCLE 0.55		// 前半段加速截止进度，之后恢复 1.0 倍速播完举手→挥臂扔出

// ConVars（仅开关）
ConVar g_hTankJumpDebug;

// =========================================================================
// 投石动画加速（抓石头 → 举起 → 扔出）
//
// 原版没有现成 ConVar 能缩短这段（z_tank_throw_interval 只是两次投掷的冷却间隔）。
// 坦克投石走动画序列 49/50/51（见顶部 SEQUENCE_*），"抓石头"就在序列前半段，
// 加速手段是提高 m_flPlaybackRate —— 默认只加速前半段（抓石头，55%），
// 过了分界点（举手→挥臂扔出）恢复 1.0 倍速原速播完：
//   之前整段 1.5x 时“扔出那一下”甩手太快、看起来跳帧衔接不上，而且出手点会被带到
//   动画末尾的侧身/收手位置；所以出手段必须保持原速，保证石头在正常挥臂帧脱手。
//
// 但光提速动画是不够的（实测会出现"动作播完 Tank 杵着不动 / 没有扔出衔接"）：
// 反汇编 server.dll 的 CThrow::ActivateAbility(0x10367c70)、CThrow::UpdateAbility(0x103696a0)
// 可以确认，投石节奏其实由 CThrow 自己身上的 4 个 CountdownTimer 控制，
// 它们全由引擎按【原版 1.0x 的动画时长/动画事件】写入，跟 m_flPlaybackRate 无关。
//
// 锚点 A 的取法与 smart_ai_rock.sp 相同：FindSendPropInfo("CThrow","m_hasBeenUsed") 返回 0x448，
// +4 得到 0x44c —— 注意 A 正好是 T1（总时长计时器）的起始地址，不是 m_throwTimer。
// 4 个计时器相对 A 的偏移（反汇编确认的绝对偏移写在括号里）：
//   T1 = A + 0x00 (0x44c) : 投掷总时长（兜底，到点强制清场、结束能力；smart_ai_rock 用它当投掷结束时间）
//   T2 = A + 0x0c (0x458) : 激活 0.7s 后触发一次起手动作事件
//   T3 = A + 0x1c (0x468) : 生成石头并攥到 Tank 手里（m_throwTimer，抓石头）
//   T4 = A + 0x28 (0x474) : 释放石头 CTankRock::OnRelease（真正把石头扔出去）
// 其中 T3/T4 在动画活动切到投掷后，还会被 UpdateAbility 用当前序列的动画事件时间
// 重新覆盖一次（所以只在 ActivateAbility 时改一次 m_throwTimer 会被引擎覆盖回去）。
// CountdownTimer 结构（12 字节）：+0 指针 / +4 duration / +8 timestamp。
//
// 因此这里的做法是：每帧（PostThinkPost）检查这 4 个计时器的时间戳，
// 一旦发现引擎写了新值，就把"剩余的原版动画时间"按【与动画播放完全相同的分段规则】
// 换算成实际墙钟时间（Tank_ThrowAnimToWallTime）写回并记下来；
// 引擎重写（激活后的事件同步）时再换算一次。这样 4 个计时器始终跟分段加速后的动画对齐：
// 抓石头在加速段内触发、石头在恢复原速的挥臂段里扔出、收尾在动画播完时结束。
//   - 分段换算用的序列总时长 D 从引擎写入的 T1 原始值里直接读（T1 = 当前时间 + D），不写死数字；
//   - 只影响动画播放与 CThrow 内部计时，不改坦克移速，也不改石头出手速度（那是 z_tank_throw_force）；
//   - 投掷冷却（CThrow +0x43c/+0x444/+0x438 等）刻意不动：只缩短动作，不改两次投掷的间隔；
//   - 离开投掷序列后引擎 SetSequence 会把 m_flPlaybackRate 重置回 1.0，无需手动恢复；
//   - 倍率建议 1.3 ~ 2.0，别学 taunt 的 999（投掷依赖动画事件，跳帧会哑弹/卡动作）；
//   - 与跳砖的兼容性：1.5 倍时最短起手仍有 ~1.3s，远大于跳砖常量 TANK_JUMP_TIME 的默认值（0，关闭），
//     跳砖推力窗口仍完整落在起手期内。
// =========================================================================

// CThrow 4 个计时器相对锚点 A（= CThrow__GetThrowTimer 返回的 0x44c = T1 起始地址）的偏移
enum
{
	CTHROW_TIMER_TOTAL = 0,   // T1 总时长兜底（0x44c）
	CTHROW_TIMER_CUE,         // T2 0.7s 起手动作事件（0x458）
	CTHROW_TIMER_SPAWN,       // T3 生成石头 m_throwTimer（0x468）
	CTHROW_TIMER_RELEASE,     // T4 释放石头（0x474）
	CTHROW_TIMER_COUNT
}
int g_iCThrowTimerOffsets[CTHROW_TIMER_COUNT] = { 0x00, 0x0c, 0x1c, 0x28 };
#define CTHROW_TIMER_TIMESTAMP_OFFSET 8   // CountdownTimer 结构：+8 为时间戳（+4 为 duration）

// 记录每个 Tank 上次见到（并已压缩过）的 4 个时间戳，用来识别"引擎又写了新值"
float g_fTankThrowLastTs[MAXPLAYERS + 1][CTHROW_TIMER_COUNT];
// 引擎写入的 T1 原始剩余时长（= 该投掷序列原版 1.0x 的总时长 D，单位秒）
// 分段加速的时间换算要用它把"原版动画秒数"换算成"实际墙钟秒数"
float g_fTankThrowAnimDur[MAXPLAYERS + 1];
// 本次投掷"加速段 → 原速段"的切换时刻（GetGameTime 墙钟时间），0 = 还没拿到序列时长（保持加速）
// 用绝对时间切换，和 Tank_ThrowAnimToWallTime 的换算用同一套时钟，保证动画进度与计时器触发点严格一致
float g_fTankThrowSlowAt[MAXPLAYERS + 1];

float g_fTankJumpDir[MAXPLAYERS + 1][3];
float g_fTankJumpUntil[MAXPLAYERS + 1];
bool  g_bTankJumpLaunched[MAXPLAYERS + 1];   // 竖直方向已解决：引擎跳成功，或手动补过速度
bool  g_bTankInThrowSeq[MAXPLAYERS + 1];
int   g_iTankJumpTries[MAXPLAYERS + 1];
bool  g_bTankJumpCapActive[MAXPLAYERS + 1];  // 跳砖限高：起跳后一直跟踪到落地
float g_fTankJumpGroundZ[MAXPLAYERS + 1];    // 跳砖限高基准：最近一次踩地的高度

#define VelocityOvr_None 0
#define VelocityOvr_Velocity 1
#define VelocityOvr_OnlyWhenNegative 2
#define VelocityOvr_InvertReuseVelocity 3

void TankThrow_OnPluginStart()
{

	g_hTankJumpDebug  = CreateConVar("ai_tank_jump_debug", "0", "跳砖调试日志：是否触发、是否真的离地、推了多少速度", FCVAR_NONE, true, 0.0, true, 1.0);

}

void TankThrow_OnPluginEnd()
{
	// 显式摘掉所有客户端上的 PostThinkPost 钩子，避免插件卸载/重载时残留 SDKHook
	for (int i = 1; i <= MaxClients; i++)
		SDKUnhook(i, SDKHook_PostThinkPost, TankThrow_UpdateThink);
}

// **************
//		事件
// *************
void TankThrow_OnEventTankSpawn(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client <= 0 || client > MaxClients)
		return;

	// 换 Tank / 重复刷 Tank 都要把上一次的推力状态清掉
	Tank_ResetJump(client);

	// tank_spawn 每次刷 Tank 都会进来一次：先摘再挂，保证 PostThink 只挂一份，
	// 同时也能兜住客户端索引复用（重连后 SDKHook 已被清掉）的情况
	SDKUnhook(client, SDKHook_PostThinkPost, TankThrow_UpdateThink);
	SDKHook(client, SDKHook_PostThinkPost, TankThrow_UpdateThink);
}

Action TankThrow_OnPlayerRunCmd(int client, int &buttons)
{
	if (!IsAiTank(client))
		return Plugin_Continue;

	Action result = Plugin_Continue;

	// ---- 跳砖限高：碰撞（撞人/撞物体）可能给 Tank 一个很大的向上速度，先压回安全范围 ----
	Tank_ClampJumpHeight(client);

	// ---- 跳砖：水平前冲 + 起跳（全程走速度，不占跳跃按钮，避免打断投掷动作）----
	if (Tank_IsJumpBoostActive(client))
		Tank_PushVelocity(client, !g_bTankJumpLaunched[client]);

	if (GetEntityMoveType(client) == MOVETYPE_LADDER || !(GetEntityFlags(client) & FL_ONGROUND))
		return result;

	float tankPos[3], targetPos[3];
	GetClientAbsOrigin(client, tankPos);
	int target = GetClientAimTarget(client, true);
	if (!IsSurvivor(target) || !IsPlayerAlive(target))
		return result;
	GetClientAbsOrigin(target, targetPos);
	float targetDistance = GetVectorDistance(tankPos, targetPos);

	if (DelayExpired(client, 0, TANK_MELEE_SCAN_DELAY))
	{
		DelayStart(client, 0);
		static ConVar swingRange;
		if (swingRange == null)
			swingRange = FindConVar("tank_swing_range");
		float range = swingRange == null ? 75.0 : swingRange.FloatValue;
		if (targetDistance < range * 0.95)
		{
			buttons |= IN_ATTACK;
			result = Plugin_Changed;
		}
	}

	if (targetDistance < 100.0)
		TankLookAtClient(client, target);
	return result;
}

void TankLookAtClient(int client, int target)
{
	float clientEye[3], targetEye[3], targetAngles[3], forwardVec[3], aimPos[3], direction[3], aimAngles[3];
	GetClientEyePosition(client, clientEye);
	GetClientEyePosition(target, targetEye);
	GetClientEyeAngles(target, targetAngles);
	GetAngleVectors(targetAngles, forwardVec, NULL_VECTOR, NULL_VECTOR);
	ScaleVector(forwardVec, 7.0);
	AddVectors(targetEye, forwardVec, aimPos);
	MakeVectorFromPoints(clientEye, aimPos, direction);
	GetVectorAngles(direction, aimAngles);
	aimAngles[2] = 0.0;
	TeleportEntity(client, NULL_VECTOR, aimAngles, NULL_VECTOR);
}

//Tank障碍攀爬速度增加
// 动画序列：9=正常走路，49=单手举过头顶投掷，50=低抛，51=双手举过头顶投掷
// 25=爬梯子，16=上低矮障碍物，19/20/21=爬墙/空调机/正常围栏，15=落地或上低矮障碍物，17=爬灌木/低矮围栏，22=爬房车，23=爬大货车，梯子由于有ladderboost不用加了
public void TankThrow_UpdateThink(int client)
{
	if (!IsAiTank(client))
		return;

	// 每帧（移动后）也压一次，避免碰撞当帧就飞高
	Tank_ClampJumpHeight(client);

	int sequence = GetEntProp(client, Prop_Send, "m_nSequence");

	// 投掷序列起手这一帧起跳（ActivateAbility 的 forward 没进来时靠这里兜底），
	// 一次投掷只跳一次，序列离开 49~51 才重新上膛
	if (sequence >= SEQUENCE_ONEHAND && sequence <= SEQUENCE_TWOHAND)
	{
		if (!g_bTankInThrowSeq[client])
		{
			g_bTankInThrowSeq[client] = true;
			Tank_BeginThrowJump(client);
			TankRock_LockTarget(client);   // 起手锁定视线可见、未被控制、未倒地的生还者
		}
	}
	else
	{
		if (g_bTankInThrowSeq[client])
			TankRock_ClearLockedTarget(client);
		g_bTankInThrowSeq[client] = false;
	}

	// 起跳是否成功 + 每帧维持推力
	if (Tank_IsJumpBoostActive(client))
	{
		if (!g_bTankJumpLaunched[client])
		{
			if (!(GetEntityFlags(client) & FL_ONGROUND))
			{
				// 已经离地：引擎跳成功（或手动补的速度生效了），把竖直速度抬到设定值，
				// 否则引擎自己的跳跃速度太小，看起来还是"跳得矮"
				g_bTankJumpLaunched[client] = true;
				Tank_BoostVertical(client);
				TankJumpDebug(client, "launched after %d tries", g_iTankJumpTries[client]);
			}
			else
			{
				g_iTankJumpTries[client]++;
			}
		}

		Tank_PushVelocity(client, !g_bTankJumpLaunched[client]);
	}

	// 投石计时器与动画倍率对齐（抓石头 / 出手 / 收尾都跟着加速后的动画走）
	Tank_SyncThrowTimers(client, sequence);

	switch (sequence)
	{
		case 15, 16, 17:
		{
			SetTankPlaybackRate(client, 2.0);
		}
		case 18, 19, 20, 21, 22, 23:
		{
			SetTankPlaybackRate(client, 4.0);
		}
		case SEQUENCE_ONEHAND, SEQUENCE_UNDERHAND, SEQUENCE_TWOHAND:   // 49/50/51 投石序列：抓石头起手加速
		{
			// 分段倍率：前半段（抓石头）按 TANK_THROW_PLAYBACK_RATE 加速；
			// 到 g_fTankThrowSlowAt 时刻（同步时按"分界进度 × 序列时长 / 倍率"算好）恢复 1.0 倍速，
			// 把举起→挥臂扔出原速播完，扔出动作才不跳、能衔接上。
			// 注意：这里不用 m_flCycle 判断进度（服务器端该属性的更新时机不可靠，曾导致提前恢复原速、
			// 石头先飞出去动画还没挥臂），改用和计时器换算完全相同的一套墙钟时间，二者天然对齐。
			// 倍率取 cvar，1.0 时 SetTankPlaybackRate 不会写入，等于原版
			float baseRate = TANK_THROW_PLAYBACK_RATE;
			float playRate = baseRate;
			if (baseRate > 1.0)
			{
				float slowAt = g_fTankThrowSlowAt[client];
				if (slowAt > 0.0 && GetGameTime() >= slowAt)
					playRate = 1.0;
			}
			SetTankPlaybackRate(client, playRate);
		}
		case 54, 55, 56, 57, 58, 59, 60:
		{
			SetTankPlaybackRate(client, 999.0);
		}
	}
}

void SetTankPlaybackRate(int client, float rate)
{
	if (GetEntPropFloat(client, Prop_Send, "m_flPlaybackRate") != rate)
		SetEntPropFloat(client, Prop_Send, "m_flPlaybackRate", rate);
}

// 禁止Tank低抛石头
public Action L4D2_OnSelectTankAttack(int client, int &sequence)
{
	if (sequence == SEQUENCE_UNDERHAND || sequence == SEQUENCE_TWOHAND)
	{
		sequence = SEQUENCE_ONEHAND;
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

// 坦克挥拳时设定减少拳头力度
public void L4D_TankClaw_DoSwing_Pre(int tank, int claw)
{
	static ConVar throwForce;
	if (throwForce == null)
		throwForce = FindConVar("z_tank_throw_force");
	if (throwForce != null && throwForce.FloatValue != 500.0)
		throwForce.SetFloat(500.0);
	if (IsAiTank(tank) && GetGameTime() < g_fTankFaceTargetUntil[tank])
	{
		float tankPos[3], targetPos[3], direction[3], angles[3];
		GetClientAbsOrigin(tank, tankPos);
		int target = GetClientAimTarget(tank, true);
		if (IsSurvivor(target) && IsPlayerAlive(target))
		{
			GetClientAbsOrigin(target, targetPos);
			MakeVectorFromPoints(tankPos, targetPos, direction);
			GetVectorAngles(direction, angles);
			angles[0] = 0.0;
			angles[2] = 0.0;
			TeleportEntity(tank, NULL_VECTOR, angles, NULL_VECTOR);
		}
	}
}

public Action L4D_TankRock_OnRelease(int tank, int rock, float vecPos[3], float vecAng[3], float vecVel[3], float vecRot[3])
{
	if (!IsAiTank(tank))
		return Plugin_Continue;

	g_fTankFaceTargetUntil[tank] = GetGameTime() + 5.0;

	// 弹道瞄准放在 tank_rock.sp 的 TankRock_AimOnRelease
	return TankRock_AimOnRelease(tank, rock, vecPos, vecAng, vecVel);
}

//Tank跳砖设置 + 投石预检
public Action L4D_OnCThrowActivate(int ability)
{
	static ConVar throwForce;
	if (throwForce == null)
		throwForce = FindConVar("z_tank_throw_force");
	if (throwForce != null && throwForce.FloatValue != 800.0)
		throwForce.SetFloat(800.0);
	int tankclient = GetEntPropEnt(ability, Prop_Data, "m_hOwnerEntity");
	if (IsAiTank(tankclient))
	{
		// 投石瞬间先做弹道预检：没有可预判命中的目标就阻止本次投石（返回 Plugin_Handled 会阻止 CThrow::ActivateAbility）
		if (!TankRock_CanPredictHit(tankclient))
		{
			TankRock_ClearLockedTarget(tankclient);
			return Plugin_Handled;
		}
		Tank_BeginThrowJump(tankclient);
	}
	return Plugin_Continue;
}

// =========================================================================
// 投石计时器同步（核心修复：动画加速后"动作播完不扔石头 / Tank 杵着不动"）
//
// 为什么不能只在 L4D_OnCThrowActivate_Post 里改一次 m_throwTimer：
//   1. 引擎在动画活动切到投掷后的下一次 UpdateAbility 里，会用当前序列的动画事件时间
//      重新 Start 一次 m_throwTimer(T3) 和 T4，把钩子里改的值直接覆盖掉；
//   2. 真正把石头扔出去(CTankRock::OnRelease)的是 T4，不是 m_throwTimer；
//   3. 结束能力/收尾看的是 T1（总时长），T2 是起手动作事件。
// 所以改成每帧巡检：引擎每写一次新时间戳（激活时一次、事件同步时一次），就压缩一次；
// 压缩后的值记到 g_fTankThrowLastTs，下一帧看到相等就不再动它，避免重复压缩。
// =========================================================================
void Tank_SyncThrowTimers(int client, int sequence)
{
	float rate = TANK_THROW_PLAYBACK_RATE;

	// 绝大多数帧 Tank 并不在投石序列里：直接跳过 ability 实体/属性查询，
	// 只在离开投石序列后的第一帧清理一次状态
	if (sequence < SEQUENCE_ONEHAND || sequence > SEQUENCE_TWOHAND)
	{
		if (g_fTankThrowLastTs[client][0] != -1.0
			|| g_fTankThrowAnimDur[client] != 0.0
			|| g_fTankThrowSlowAt[client] != 0.0)
		{
			for (int i = 0; i < CTHROW_TIMER_COUNT; i++)
				g_fTankThrowLastTs[client][i] = -1.0;
			g_fTankThrowAnimDur[client] = 0.0;
			g_fTankThrowSlowAt[client] = 0.0;
		}
		return;
	}

	// 只在倍率 > 1 且 Tank 身上确实挂着 CThrow 能力实体（ability_throw）时才处理
	int ability = -1;
	bool bThrowAbility = false;
	if (rate > 1.0001)
	{
		ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
		// 用 m_hasBeenUsed 这个 CThrow 专有发送属性确认拿到的是 CThrow，避免改错实体内存
		bThrowAbility = ability > 0 && IsValidEntity(ability) && HasEntProp(ability, Prop_Send, "m_hasBeenUsed");
	}

	if (!bThrowAbility)
	{
		// 没在投掷（或倍率回到 1）：清掉记录，下次投掷重新开始比对
		for (int i = 0; i < CTHROW_TIMER_COUNT; i++)
			g_fTankThrowLastTs[client][i] = -1.0;
		g_fTankThrowAnimDur[client] = 0.0;
		g_fTankThrowSlowAt[client] = 0.0;
		return;
	}

	Address baseAddr = CThrow__GetThrowTimer(ability);
	float now = GetGameTime();

	for (int i = 0; i < CTHROW_TIMER_COUNT; i++)
	{
		Address tsAddr = baseAddr + view_as<Address>(g_iCThrowTimerOffsets[i] + CTHROW_TIMER_TIMESTAMP_OFFSET);
		float ts = view_as<float>(LoadFromAddress(tsAddr, NumberType_Int32));

		if (ts < 0.0)
		{
			// 引擎已经 Invalidate（-1）或还没启动：清记录，等下一次新值
			g_fTankThrowLastTs[client][i] = -1.0;
			if (i == CTHROW_TIMER_TOTAL)
			{
				// T1 被清空 = 本次投掷结束（或还没开始）
				g_fTankThrowAnimDur[client] = 0.0;
				g_fTankThrowSlowAt[client] = 0.0;
			}
			continue;
		}

		if (ts == g_fTankThrowLastTs[client][i])
			continue;   // 还是本插件上次处理过的值，不重复压缩

		float remaining = ts - now;
		if (remaining <= 0.0)
		{
			// 已经到点，交给引擎这一帧自己触发
			g_fTankThrowLastTs[client][i] = ts;
			continue;
		}

		// T1 是总时长兜底，它的原始剩余量 = 当前序列原版 1.0x 的总时长 D
		// （事件同步时引擎会按动画时长重写 T1，所以这里拿到的是真实序列时长）
		if (i == CTHROW_TIMER_TOTAL)
		{
			g_fTankThrowAnimDur[client] = remaining;

			// 算出"加速段 → 原速段"的切换时刻（墙钟）：
			// 加速段走完 分界进度×D 的动画时长，墙钟耗时 = 分界进度×D / 倍率
			float fastRate = TANK_THROW_PLAYBACK_RATE;
			if (fastRate > 1.0001)
				g_fTankThrowSlowAt[client] = now + remaining * TANK_THROW_FAST_CYCLE / fastRate;
			else
				g_fTankThrowSlowAt[client] = 0.0;
		}

		// 已经进入原速段（扔出动作段）：引擎之后再重写计时器时，剩余时间就是 1:1 的墙钟时间，
		// 不能再拿去除以倍率，否则 T4 会被二次压缩、石头抢在挥臂动画前面出去。
		float scaled;
		if (g_fTankThrowSlowAt[client] > 0.0 && now >= g_fTankThrowSlowAt[client])
		{
			scaled = now + remaining;
		}
		else
		{
			// 引擎刚写入的新到期时间：按"分段倍率"换算成实际墙钟时间后写回
			// （这里与上面设置的 g_fTankThrowSlowAt 用的是同一套分段时钟，动画到哪、计时器就到哪）
			scaled = now + Tank_ThrowAnimToWallTime(remaining, g_fTankThrowAnimDur[client]);
		}

		StoreToAddress(tsAddr, view_as<int>(scaled), NumberType_Int32);
		g_fTankThrowLastTs[client][i] = scaled;
	}
}

// 把"原版 1.0x 动画时间轴上的秒数"换算成"分段加速后的实际墙钟秒数"
//   animSec : 按原版速度播放时距离触发还剩多少秒（引擎写进时间戳的原始剩余量）
//   dur     : 当前投掷序列原版 1.0x 的总时长（秒），未知时传 <=0
// 规则与 UpdateThink 里设置 m_flPlaybackRate 的规则一致（由 g_fTankThrowSlowAt 切换）：
//   动画时间 [0, TANK_THROW_FAST_CYCLE * dur] 段按 TANK_THROW_PLAYBACK_RATE 倍速播放，
//   之后（举起→挥臂扔出）恢复 1.0 倍速。
// 所以：前段每秒 = 1/rate 墙钟秒；超过分界点后按 1:1 累加。
float Tank_ThrowAnimToWallTime(float animSec, float dur)
{
	float rate = TANK_THROW_PLAYBACK_RATE;
	if (rate <= 1.0001)
		return animSec;

	if (dur <= 0.0)
		return animSec / rate;   // 还不知道总时长（激活那一帧）：先按整段加速估，事件同步后会被覆盖重算

	float cutSec = dur * TANK_THROW_FAST_CYCLE;
	if (animSec <= cutSec)
		return animSec / rate;                       // 整个触发点都在加速段内

	return cutSec / rate + (animSec - cutSec);       // 加速段压缩 + 分界点之后原速
}

// CThrow 计时器锚点 A：FindSendPropInfo("CThrow", "m_hasBeenUsed") 返回 0x448，+4 得到 0x44c
// —— 注意：0x44c 是 T1（投掷总时长计时器）的 CountdownTimer 起始地址，不是 m_throwTimer！
// （smart_ai_rock.sp 里的 CThrow__GetThrowTimer 用的也是这个偏移，它取的是 T1 的 timestamp 当"投掷结束时间"）
// 另外 3 个计时器 T2/T3/T4 都在锚点 A 的固定相对偏移上（见文件上方 CTHROW_TIMER_* 说明）
Address CThrow__GetThrowTimer(int ability)
{
	static int s_iOffs_throwTimerAnchor = -1;
	if (s_iOffs_throwTimerAnchor == -1)
		s_iOffs_throwTimerAnchor = FindSendPropInfo("CThrow", "m_hasBeenUsed") + 4;

	return GetEntityAddress(ability) + view_as<Address>(s_iOffs_throwTimerAnchor);
}

// =========================================================================
// 跳砖实现
// =========================================================================

// 跳砖限高：只干预"跳砖起手后到再次落地"这段滞空。
// 碰撞（尤其撞到生还者或其他实体）会给 Tank 一个很大的向上速度，引擎没有上限，
// 表现就是跳砖时一撞就窜到半空/屋顶。这里按 v²/(2g) 限制剩余上升速度，
// 已经超过上限则压回上限高度并清掉向上速度，水平移动不受影响。
void Tank_ClampJumpHeight(int tank)
{
	if (!g_bTankJumpCapActive[tank] )
		return;

	float maxHeight = TANK_JUMP_MAX_HEIGHT;
	if (maxHeight <= 0.0)
		return;

	float pos[3], velocity[3];
	GetClientAbsOrigin(tank, pos);
	GetEntPropVector(tank, Prop_Data, "m_vecAbsVelocity", velocity);

	if (GetEntityFlags(tank) & FL_ONGROUND)
	{
		// 每次踩地都刷新基准，落地且跳砖窗口结束后不再干预正常移动
		g_fTankJumpGroundZ[tank] = pos[2];
		if (!Tank_IsJumpBoostActive(tank))
			g_bTankJumpCapActive[tank] = false;
		return;
	}

	float height = pos[2] - g_fTankJumpGroundZ[tank];
	if (height >= maxHeight && (height > maxHeight || velocity[2] > 0.0))
	{
		pos[2] = g_fTankJumpGroundZ[tank] + maxHeight;
		if (velocity[2] > 0.0)
			velocity[2] = 0.0;
		TeleportEntity(tank, pos, NULL_VECTOR, velocity);
		TankJumpDebug(tank, "clamp height %.0f -> %.0f (ceiling/limit)", height, maxHeight);
		return;
	}

	static ConVar svGravity;
	if (svGravity == null)
		svGravity = FindConVar("sv_gravity");
	float gravity = (svGravity == null || svGravity.FloatValue <= 0.0) ? 800.0 : svGravity.FloatValue;

	float remaining = maxHeight - height;
	if (remaining < 0.0)
		remaining = 0.0;
	float maxUpSpeed = SquareRoot(2.0 * gravity * remaining);
	if (velocity[2] > maxUpSpeed)
	{
		TankJumpDebug(tank, "clamp up speed %.0f -> %.0f (height %.0f/%.0f)", velocity[2], maxUpSpeed, height, maxHeight);
		velocity[2] = maxUpSpeed;
		TeleportEntity(tank, NULL_VECTOR, NULL_VECTOR, velocity);
	}
}

bool Tank_IsJumpBoostActive(int tank)
{
	return g_fTankJumpUntil[tank] > GetGameTime();
}

void Tank_ResetJump(int tank)
{
	g_fTankJumpUntil[tank]    = 0.0;
	g_bTankJumpLaunched[tank] = false;
	g_bTankInThrowSeq[tank]   = false;
	g_iTankJumpTries[tank]    = 0;
	g_bTankJumpCapActive[tank] = false;
	g_fTankJumpGroundZ[tank]  = 0.0;

	// 投石计时器跟踪记录一并清掉（换 Tank / 重刷 Tank 时避免拿旧值比对）
	for (int i = 0; i < CTHROW_TIMER_COUNT; i++)
		g_fTankThrowLastTs[tank][i] = -1.0;
	g_fTankThrowAnimDur[tank] = 0.0;
	g_fTankThrowSlowAt[tank] = 0.0;
}

// 起跳：记下方向与窗口；竖直速度交给 Tank_PushVelocity 逐帧处理
void Tank_BeginThrowJump(int tank)
{
	float now = GetGameTime();
	if (g_fTankJumpUntil[tank] > now)   // 这次投掷已经起跳了，别叠第二次
		return;

	if (TANK_JUMP_TIME <= 0.0)
		return;

	float tankPos[3], targetPos[3], direction[3];
	GetClientAbsOrigin(tank, tankPos);
	int target = GetClientAimTarget(tank, true);
	if (!IsSurvivor(target) || !IsPlayerAlive(target))
	{
		TankJumpDebug(tank, "begin: no valid survivor, skip");
		return;
	}

	GetClientAbsOrigin(target, targetPos);
	MakeVectorFromPoints(tankPos, targetPos, direction);
	direction[2] = 0.0;
	if (NormalizeVector(direction, direction) <= 0.0)
	{
		TankJumpDebug(tank, "begin: zero direction, skip");
		return;
	}

	g_fTankJumpDir[tank]      = direction;
	g_fTankJumpUntil[tank]    = now + TANK_JUMP_TIME;
	g_iTankJumpTries[tank]    = 0;

	// 起手时已经在空中（比如从高处跳下时扔石头）：只给水平推力，不补竖直，免得在空中被"弹"一下
	g_bTankJumpLaunched[tank] = !(GetEntityFlags(tank) & FL_ONGROUND);

	// 记录限高基准：地面起跳取脚下高度；空中起手取当前高度，只限制后续碰撞带来的异常上升
	g_bTankJumpCapActive[tank] = true;
	if (GetEntityFlags(tank) & FL_ONGROUND)
	{
		GetClientAbsOrigin(tank, tankPos);
		g_fTankJumpGroundZ[tank] = tankPos[2];
	}
	else
	{
		g_fTankJumpGroundZ[tank] = tankPos[2];
	}

	TankJumpDebug(tank, "begin: dir %.2f/%.2f, until %.2f, airborne=%d",
		direction[0], direction[1], g_fTankJumpUntil[tank], g_bTankJumpLaunched[tank] ? 1 : 0);

	// 立刻推一帧，避免 ActivateAbility 到下一次 RunCmd 之间的空窗
	Tank_PushVelocity(tank, !g_bTankJumpLaunched[tank]);
}

// 离地后把竖直速度顶到设定值：直接写速度那条路可能只抬了一点点，
// 这里兜一次，保证最后看到的高度就是 TANK_JUMP_HEIGHT 对应的高度
void Tank_BoostVertical(int tank)
{
	float velocity[3];
	GetEntPropVector(tank, Prop_Data, "m_vecAbsVelocity", velocity);

	float want = TANK_JUMP_HEIGHT;
	if (want <= 0.0 || velocity[2] >= want)
		return;

	velocity[2] = want;
	TeleportEntity(tank, NULL_VECTOR, NULL_VECTOR, velocity);

	TankJumpDebug(tank, "boost vertical to %.0f", want);
}

// 直接写 m_vecAbsVelocity 连续几帧都抬不起来时的兜底：
// m_vecBaseVelocity 会被 movement 并入速度再清零，不受"贴地吸附"影响
void Tank_ForceLift(int tank)
{
	float baseVel[3];
	GetEntPropVector(tank, Prop_Data, "m_vecBaseVelocity", baseVel);
	baseVel[2] = TANK_JUMP_HEIGHT;
	SetEntPropVector(tank, Prop_Data, "m_vecBaseVelocity", baseVel);

	TankJumpDebug(tank, "force lift via base velocity %.0f", baseVel[2]);
}

// withLift=true 时同时处理竖直：前几帧直接写速度，之后改用 base velocity
void Tank_PushVelocity(int tank, bool withLift)
{
	float velocity[3];
	GetEntPropVector(tank, Prop_Data, "m_vecAbsVelocity", velocity);

	float speed = SquareRoot(velocity[0] * velocity[0] + velocity[1] * velocity[1]);
	float target = TANK_JUMP_SPEED;
	if (target > 0.0 && speed > target)
		target = speed;   // 绝不比 Tank 自己现在的速度快 —— 只加速，不减速

	velocity[0] = g_fTankJumpDir[tank][0] * target;
	velocity[1] = g_fTankJumpDir[tank][1] * target;

	bool baseLift = false;
	if (withLift)
	{
		if (g_iTankJumpTries[tank] < TANK_JUMP_DIRECT_TRIES)
			velocity[2] = TANK_JUMP_HEIGHT;
		else
			baseLift = true;   // 直接写速度抬不起来，换 base velocity，别两种叠加
	}

	TeleportEntity(tank, NULL_VECTOR, NULL_VECTOR, velocity);

	if (baseLift)
		Tank_ForceLift(tank);

	if (withLift)
	{
		TankJumpDebug(tank, "push: onGround=%d speed %.0f->%.0f, lift=%s, try %d",
			(GetEntityFlags(tank) & FL_ONGROUND) ? 1 : 0, speed, target,
			baseLift ? "base" : "velocity", g_iTankJumpTries[tank]);
	}
}

void TankJumpDebug(int tank, const char[] fmt, any ...)
{
	if (g_hTankJumpDebug == null || !g_hTankJumpDebug.BoolValue)
		return;

	char buffer[192];
	VFormat(buffer, sizeof(buffer), fmt, 3);
	PrintToServer("[AI_Tank][jump] #%d %s", tank, buffer);
}

