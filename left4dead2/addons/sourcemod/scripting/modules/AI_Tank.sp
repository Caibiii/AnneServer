#pragma semicolon 1
// RockThrowSequence
#define SEQUENCE_ONEHAND 49
#define SEQUENCE_UNDERHAND 50
#define SEQUENCE_TWOHAND 51

#pragma semicolon 1

#define BoostForward 60.0 // Bhop
#define TANK_MELEE_SCAN_DELAY 0.0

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
//   - 水平取 max(当前速度, ai_tank_jump_speed)，只会加速不会减速；
//   - 参数全可调，ai_tank_jump_time 设 0 等于关掉跳砖。
// =========================================================================
#define TANK_JUMP_DIRECT_TRIES 3   // 前 N 帧直接写竖直速度，之后改 base velocity
ConVar g_hTankJumpSpeed;
ConVar g_hTankJumpHeight;
ConVar g_hTankJumpTime;
ConVar g_hTankJumpDebug;

float g_fTankJumpDir[MAXPLAYERS + 1][3];
float g_fTankJumpUntil[MAXPLAYERS + 1];
bool  g_bTankJumpLaunched[MAXPLAYERS + 1];   // 竖直方向已解决：引擎跳成功，或手动补过速度
bool  g_bTankInThrowSeq[MAXPLAYERS + 1];
int   g_iTankJumpTries[MAXPLAYERS + 1];

#define VelocityOvr_None 0
#define VelocityOvr_Velocity 1
#define VelocityOvr_OnlyWhenNegative 2
#define VelocityOvr_InvertReuseVelocity 3

public void Tank_OnModuleStart() 
{

	HookEvent("tank_spawn", evt_TankSpawn);

	g_hTankJumpSpeed  = CreateConVar("ai_tank_jump_speed", "300.0", "跳砖的水平冲刺速度, 不会低于 Tank 当前速度; 0=不加速", FCVAR_NOTIFY, true, 0.0, true, 1500.0);
	g_hTankJumpHeight = CreateConVar("ai_tank_jump_height", "250.0", "跳砖的起跳竖直速度, 350 约等于 76 单位高度, 400 约 100", FCVAR_NOTIFY, true, 0.0, true, 1500.0);
	g_hTankJumpTime   = CreateConVar("ai_tank_jump_time", "0.4", "跳砖水平推力的持续时间(秒), 0=关闭跳砖", FCVAR_NOTIFY, true, 0.0, true, 2.0);
	g_hTankJumpDebug  = CreateConVar("ai_tank_jump_debug", "0", "跳砖调试日志：是否触发、是否真的离地、推了多少速度", FCVAR_NONE, true, 0.0, true, 1.0);

}

public void Tank_OnModuleEnd() 
{

}
// **************
//		事件
// *************
public void evt_TankSpawn(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client <= 0 || client > MaxClients)
		return;

	// 换 Tank / 重复刷 Tank 都要把上一次的推力状态清掉
	Tank_ResetJump(client);

	// tank_spawn 每次刷 Tank 都会进来一次：先摘再挂，保证 PostThink 只挂一份，
	// 同时也能兜住客户端索引复用（重连后 SDKHook 已被清掉）的情况
	SDKUnhook(client, SDKHook_PostThinkPost, UpdateThink);
	SDKHook(client, SDKHook_PostThinkPost, UpdateThink);
}

Action Tank_OnPlayerRunCmd(int client, int &buttons)
{
	if (!IsAiTank(client))
		return Plugin_Continue;

	Action result = Plugin_Continue;

	// ---- 跳砖：水平前冲 + 起跳（全程走速度，不占跳跃按钮，避免打断投掷动作）----
	if (Tank_IsJumpBoostActive(client))
		Tank_PushVelocity(client, !g_bTankJumpLaunched[client]);

	if (GetEntityMoveType(client) == MOVETYPE_LADDER || !(GetEntityFlags(client) & FL_ONGROUND))
		return result;

	float tankPos[3], targetPos[3];
	GetClientAbsOrigin(client, tankPos);
	int target = GetClosestSurvivor(tankPos);
	if (target == -1)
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
public void UpdateThink(int client)
{
	if (!IsAiTank(client))
		return;

	int sequence = GetEntProp(client, Prop_Send, "m_nSequence");

	// 投掷序列起手这一帧起跳（ActivateAbility 的 forward 没进来时靠这里兜底），
	// 一次投掷只跳一次，序列离开 49~51 才重新上膛
	if (sequence >= SEQUENCE_ONEHAND && sequence <= SEQUENCE_TWOHAND)
	{
		if (!g_bTankInThrowSeq[client])
		{
			g_bTankInThrowSeq[client] = true;
			Tank_BeginThrowJump(client);
		}
	}
	else
	{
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
	if (sequence == SEQUENCE_UNDERHAND)
	{
		sequence = GetRandomInt(0, 1) ? SEQUENCE_ONEHAND : SEQUENCE_TWOHAND;
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

// 坦克挥拳时设定减少拳头力度
public void L4D_TankClaw_DoSwing_Pre(int tank, int claw)
{
	SetConVarString(FindConVar("z_tank_throw_force"), "500");
	if (IsAiTank(tank) && GetGameTime() < g_fTankFaceTargetUntil[tank])
	{
		float tankPos[3], targetPos[3], direction[3], angles[3];
		GetClientAbsOrigin(tank, tankPos);
		int target = GetClosestSurvivor(tankPos);
		if (target != -1)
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

	// 弹道瞄准放在主文件 AI_HardSI_new.sp 的 TankRock_AimOnRelease
	return TankRock_AimOnRelease(tank, rock, vecPos, vecVel);
}

//Tank跳砖设置
public Action L4D_OnCThrowActivate(int ability)
{
	SetConVarString(FindConVar("z_tank_throw_force"), "1000");
	int tankclient = GetEntPropEnt(ability, Prop_Data, "m_hOwnerEntity");
	if (IsAiTank(tankclient))
		Tank_BeginThrowJump(tankclient);
	return Plugin_Continue;
}

// =========================================================================
// 跳砖实现
// =========================================================================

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
}

// 起跳：记下方向与窗口；竖直速度交给 Tank_PushVelocity 逐帧处理
void Tank_BeginThrowJump(int tank)
{
	float now = GetGameTime();
	if (g_fTankJumpUntil[tank] > now)   // 这次投掷已经起跳了，别叠第二次
		return;

	if (g_hTankJumpTime.FloatValue <= 0.0)
		return;

	float tankPos[3], targetPos[3], direction[3];
	GetClientAbsOrigin(tank, tankPos);
	int target = GetClosestSurvivor(tankPos);
	if (target == -1)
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
	g_fTankJumpUntil[tank]    = now + g_hTankJumpTime.FloatValue;
	g_iTankJumpTries[tank]    = 0;

	// 起手时已经在空中（比如从高处跳下时扔石头）：只给水平推力，不补竖直，免得在空中被"弹"一下
	g_bTankJumpLaunched[tank] = !(GetEntityFlags(tank) & FL_ONGROUND);

	TankJumpDebug(tank, "begin: dir %.2f/%.2f, until %.2f, airborne=%d",
		direction[0], direction[1], g_fTankJumpUntil[tank], g_bTankJumpLaunched[tank] ? 1 : 0);

	// 立刻推一帧，避免 ActivateAbility 到下一次 RunCmd 之间的空窗
	Tank_PushVelocity(tank, !g_bTankJumpLaunched[tank]);
}

// 离地后把竖直速度顶到设定值：直接写速度那条路可能只抬了一点点，
// 这里兜一次，保证最后看到的高度就是 ai_tank_jump_height 对应的高度
void Tank_BoostVertical(int tank)
{
	float velocity[3];
	GetEntPropVector(tank, Prop_Data, "m_vecAbsVelocity", velocity);

	float want = g_hTankJumpHeight.FloatValue;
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
	baseVel[2] = g_hTankJumpHeight.FloatValue;
	SetEntPropVector(tank, Prop_Data, "m_vecBaseVelocity", baseVel);

	TankJumpDebug(tank, "force lift via base velocity %.0f", baseVel[2]);
}

// withLift=true 时同时处理竖直：前几帧直接写速度，之后改用 base velocity
void Tank_PushVelocity(int tank, bool withLift)
{
	float velocity[3];
	GetEntPropVector(tank, Prop_Data, "m_vecAbsVelocity", velocity);

	float speed = SquareRoot(velocity[0] * velocity[0] + velocity[1] * velocity[1]);
	float target = g_hTankJumpSpeed.FloatValue;
	if (target > 0.0 && speed > target)
		target = speed;   // 绝不比 Tank 自己现在的速度快 —— 只加速，不减速

	velocity[0] = g_fTankJumpDir[tank][0] * target;
	velocity[1] = g_fTankJumpDir[tank][1] * target;

	bool baseLift = false;
	if (withLift)
	{
		if (g_iTankJumpTries[tank] < TANK_JUMP_DIRECT_TRIES)
			velocity[2] = g_hTankJumpHeight.FloatValue;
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

bool IsAiTank(int client)
{
	if (client > 0 && client <= MaxClients && IsClientInGame(client) && IsPlayerAlive(client) && IsFakeClient(client) && GetClientTeam(client) == 3 && GetEntProp(client, Prop_Send, "m_zombieClass") == 8 && GetEntProp(client, Prop_Send, "m_isGhost") != 1)
	{
		return true;
	}
	else
	{
		return false;
	}
}
