#pragma semicolon 1
// RockThrowSequence
#define SEQUENCE_ONEHAND 49
#define SEQUENCE_UNDERHAND 50
#define SEQUENCE_TWOHAND 51

#pragma semicolon 1

#define BoostForward 60.0 // Bhop
#define TANK_MELEE_SCAN_DELAY 0.0

float g_fTankFaceTargetUntil[MAXPLAYERS + 1];

// 跳砖：投石起手时给自己一次前冲 + 起跳。
// 原实现是 ActivateAbility 之后用 RequestFrame 一次性 TeleportEntity 速度，AI Tank 的 NextBot
// 每 tick 都会重算 m_vecAbsVelocity，那一下就没了，所以改成在 RunCmd / PostThink 里逐帧推一小段。
#define TANK_JUMP_BOOST_SPEED   200.0   // 水平冲刺速度
#define TANK_JUMP_BOOST_HEIGHT  200.0   // 起跳竖直速度
#define TANK_JUMP_BOOST_TIME    0.35    // 逐帧推力的持续时间

float g_fTankJumpBoostDir[MAXPLAYERS + 1][3];
float g_fTankJumpBoostUntil[MAXPLAYERS + 1];
bool g_bTankJumpBoostLifted[MAXPLAYERS + 1];
bool g_bTankInThrowSeq[MAXPLAYERS + 1];
ConVar g_hTankJumpDebug;

#define VelocityOvr_None 0
#define VelocityOvr_Velocity 1
#define VelocityOvr_OnlyWhenNegative 2
#define VelocityOvr_InvertReuseVelocity 3

public void Tank_OnModuleStart() 
{

	HookEvent("tank_spawn", evt_TankSpawn);
	g_hTankJumpDebug = CreateConVar("ai_tank_jump_debug", "0", "跳砖调试日志：投石起手是否触发、推力是否真的推了", FCVAR_NONE, true, 0.0, true, 1.0);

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
	if (IsAiTank(client))
	{
		g_fTankJumpBoostUntil[client] = 0.0;
		g_bTankJumpBoostLifted[client] = false;
		g_bTankInThrowSeq[client] = false;
		SDKHook(client, SDKHook_PostThinkPost, UpdateThink);
		//SDKHook(client, SDKHook_OnTakeDamage, OnTakeDamage);
	}
}

Action Tank_OnPlayerRunCmd(int client, int &buttons)
{
	if (!IsAiTank(client))
		return Plugin_Continue;

	// 跳砖推力要在 RunCmd 里推，NextBot 每 tick 会覆盖速度
	Tank_UpdateThrowJump(client);

	if (GetEntityMoveType(client) == MOVETYPE_LADDER || !(GetEntityFlags(client) & FL_ONGROUND))
		return Plugin_Continue;

	float tankPos[3], targetPos[3];
	GetClientAbsOrigin(client, tankPos);
	int target = GetClosestSurvivor(tankPos);
	if (target == -1)
		return Plugin_Continue;
	GetClientAbsOrigin(target, targetPos);
	float targetDistance = GetVectorDistance(tankPos, targetPos);

	Action result = Plugin_Continue;
	if (DelayExpired(client, 0, TANK_MELEE_SCAN_DELAY))
	{
		DelayStart(client, 0);
		static ConVar swingRange;
		if (swingRange == null)
			swingRange = FindConVar("tank_swing_range");
		float range = swingRange == null ? 56.0 : swingRange.FloatValue;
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

	// PostThink 再推一次，保证 AI 的速度不被 NextBot 覆盖
	Tank_UpdateThrowJump(client);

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

// 起跳：记下方向与窗口，真正推速度交给 Tank_UpdateThrowJump 逐帧做
void Tank_BeginThrowJump(int tank)
{
	float now = GetGameTime();
	if (g_fTankJumpBoostUntil[tank] > now)   // 这次投掷已经起跳了，别叠第二次
		return;

	float tankPos[3], targetPos[3], direction[3];
	GetClientAbsOrigin(tank, tankPos);
	int target = GetClosestSurvivor(tankPos);
	if (target == -1)
	{
		TankJumpDebug("begin: no valid survivor, skip");
		return;
	}

	GetClientAbsOrigin(target, targetPos);
	MakeVectorFromPoints(tankPos, targetPos, direction);
	direction[2] = 0.0;
	if (NormalizeVector(direction, direction) <= 0.0)
		return;

	g_fTankJumpBoostDir[tank] = direction;
	g_fTankJumpBoostUntil[tank] = now + TANK_JUMP_BOOST_TIME;
	g_bTankJumpBoostLifted[tank] = false;
	TankJumpDebug("begin: dir %.2f/%.2f until %.2f", direction[0], direction[1], g_fTankJumpBoostUntil[tank]);
}

// 逐帧维持前冲速度：竖直冲量只给一次，之后交给重力
void Tank_UpdateThrowJump(int tank)
{
	if (g_fTankJumpBoostUntil[tank] <= GetGameTime())
		return;

	float velocity[3];
	GetEntPropVector(tank, Prop_Data, "m_vecAbsVelocity", velocity);
	velocity[0] = g_fTankJumpBoostDir[tank][0] * TANK_JUMP_BOOST_SPEED;
	velocity[1] = g_fTankJumpBoostDir[tank][1] * TANK_JUMP_BOOST_SPEED;

	if (!g_bTankJumpBoostLifted[tank])
	{
		g_bTankJumpBoostLifted[tank] = true;
		if (GetEntityFlags(tank) & FL_ONGROUND)
			velocity[2] = TANK_JUMP_BOOST_HEIGHT;
		TankJumpDebug("push: onGround=%d vel %.0f/%.0f/%.0f", (GetEntityFlags(tank) & FL_ONGROUND) ? 1 : 0, velocity[0], velocity[1], velocity[2]);
	}

	TeleportEntity(tank, NULL_VECTOR, NULL_VECTOR, velocity);
}

void TankJumpDebug(const char[] fmt, any ...)
{
	if (g_hTankJumpDebug == null || !g_hTankJumpDebug.BoolValue)
		return;

	char buffer[192];
	VFormat(buffer, sizeof(buffer), fmt, 2);
	PrintToServer("[AI_Tank][jump] %s", buffer);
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
