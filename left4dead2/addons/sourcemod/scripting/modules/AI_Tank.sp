#pragma semicolon 1
// RockThrowSequence
#define SEQUENCE_ONEHAND 49
#define SEQUENCE_UNDERHAND 50
#define SEQUENCE_TWOHAND 51

#pragma semicolon 1

#define BoostForward 60.0 // Bhop
#define TANK_MELEE_SCAN_DELAY 0.0

float g_fTankFaceTargetUntil[MAXPLAYERS + 1];

#define VelocityOvr_None 0
#define VelocityOvr_Velocity 1
#define VelocityOvr_OnlyWhenNegative 2
#define VelocityOvr_InvertReuseVelocity 3

public void Tank_OnModuleStart() 
{

	HookEvent("tank_spawn", evt_TankSpawn);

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
		SDKHook(client, SDKHook_PostThinkPost, UpdateThink);
		//SDKHook(client, SDKHook_OnTakeDamage, OnTakeDamage);
	}
}

Action Tank_OnPlayerRunCmd(int client, int &buttons)
{
	if (!IsAiTank(client) || GetEntityMoveType(client) == MOVETYPE_LADDER
		|| !(GetEntityFlags(client) & FL_ONGROUND))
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
	switch (GetEntProp(client, Prop_Send, "m_nSequence"))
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
	if (IsAiTank(tank))
		g_fTankFaceTargetUntil[tank] = GetGameTime() + 5.0;
	return Plugin_Continue;
}

//Tank跳砖设置
public Action L4D_OnCThrowActivate(int ability)
{
	SetConVarString(FindConVar("z_tank_throw_force"), "500");
	int tankclient = GetEntPropEnt(ability, Prop_Data, "m_hOwnerEntity");
	if (IsAiTank(tankclient))
	{
		float tankpos[3] = {0.0};
		GetClientAbsOrigin(tankclient, tankpos);
		int target = GetClosestSurvivor(tankpos);
		if (IsSurvivor(target))
		{
			int flags = GetEntityFlags(tankclient);
			if (flags & FL_ONGROUND)
			{
				RequestFrame(TankThrowJumpNextFrame, GetClientUserId(tankclient));
			}
		}
	}
	return Plugin_Continue;
}

void TankThrowJumpNextFrame(int userid)
{
	int tank = GetClientOfUserId(userid);
	if (!IsAiTank(tank) || !(GetEntityFlags(tank) & FL_ONGROUND))
		return;

	float tankPos[3], targetPos[3], velocity[3];
	GetClientAbsOrigin(tank, tankPos);
	int target = GetClosestSurvivor(tankPos);
	if (target == -1)
		return;

	GetClientAbsOrigin(target, targetPos);
	MakeVectorFromPoints(tankPos, targetPos, velocity);
	velocity[2] = 0.0;
	NormalizeVector(velocity, velocity);
	ScaleVector(velocity, 200.0);
	velocity[2] = 200.0;
	TeleportEntity(tank, NULL_VECTOR, NULL_VECTOR, velocity);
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
