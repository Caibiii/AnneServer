#pragma semicolon 1
#pragma tabsize 0
#pragma newdecls required
#include <sourcemod>
#include <sdktools>
#include <left4dhooks>

#define TEAM_SURVIVOR 2
#define TEAM_INFECTED 3

enum L4D2_Team
{
	L4D2Team_Spectator = 1,
	L4D2Team_Survivor,
	L4D2Team_Infected
};

enum L4D2_Infected
{
	L4D2Infected_Smoker = 1,
	L4D2Infected_Boomer,
	L4D2Infected_Hunter,
	L4D2Infected_Spitter,
	L4D2Infected_Jockey,
	L4D2Infected_Charger,
	L4D2Infected_Witch,
	L4D2Infected_Tank
};

stock bool IsSurvivor(int client)
{
	return IsValidClient(client) && view_as<L4D2_Team>(GetClientTeam(client)) == L4D2Team_Survivor;
}

stock bool IsPinned(int client)
{
	if(GetEntPropEnt(client, Prop_Send, "m_pummelAttacker") > 0)
		return true;
	if(GetEntPropEnt(client, Prop_Send, "m_carryAttacker") > 0)
		return true;
	if(GetEntPropEnt(client, Prop_Send, "m_pounceAttacker") > 0)
		return true;
	if(GetEntPropEnt(client, Prop_Send, "m_jockeyAttacker") > 0)
		return true;
	if(GetEntPropEnt(client, Prop_Send, "m_tongueOwner") > 0)
		return true;
	return false;
}

stock int GetClosestSurvivor(float vPos[3], int excludeSurvivor = -1)
{
	int iClosest = -1;
	float fMinDist = 999999.0, vTarg[3], dist;

	for (int i = 1; i <= MaxClients; i++)
	{
		if(IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) && !IsPinned(i) && i != excludeSurvivor)
		{
			GetClientAbsOrigin(i, vTarg);
			dist = GetVectorDistance(vPos, vTarg);
			if (dist < fMinDist)
			{
				fMinDist = dist;
				iClosest = i;
			}
		}
	}
	return iClosest;
}

stock L4D2_Infected GetInfectedClass(int client)
{
	return view_as<L4D2_Infected>(GetEntProp(client, Prop_Send, "m_zombieClass"));
}

stock bool IsBotInfected(int client)
{
	return IsValidClient(client) && view_as<L4D2_Team>(GetClientTeam(client)) == L4D2Team_Infected && IsFakeClient(client);
}

stock bool IsValidClient(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client);
}

stock float NearestSurvivorDistance(int client)
{
	float fMin = -1.0, dist;
	static float self[3], target[3];
	GetClientAbsOrigin(client, self);

	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i))
		{
			GetClientAbsOrigin(i, target);
			dist = GetVectorDistance(self, target);
			if (fMin < 0.0 || dist < fMin)
				fMin = dist;
		}
	}
	return fMin;
}

float g_fPinDistCache[MAXPLAYERS + 1];
float g_fPinDistCacheTime[MAXPLAYERS + 1];
stock float NearestUnpinnedSurvivorDistance(int client)
{
	float fNow = GetGameTime();
	if (g_fPinDistCacheTime[client] == fNow)
		return g_fPinDistCache[client];

	float fMin = 999999.0, dist;
	static float self[3], target[3];
	GetClientAbsOrigin(client, self);
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) && !IsPinned(i))
		{
			GetClientAbsOrigin(i, target);
			dist = GetVectorDistance(self, target);
			if (dist < fMin)
				fMin = dist;
		}
	}
	g_fPinDistCache[client] = fMin;
	g_fPinDistCacheTime[client] = fNow;
	return fMin;
}

float g_fDelay[MAXPLAYERS + 1][8];
stock void DelayStart(int client, int no)
{
	g_fDelay[client][no] = GetGameTime();
}

stock bool DelayExpired(int client, int no, float delay)
{
	return GetGameTime() - g_fDelay[client][no] > delay;
}

int g_iState[MAXPLAYERS + 1][8];
stock void SetState(int client, int no, int value)
{
	g_iState[client][no] = value;
}

stock int GetState(int client, int no)
{
	return g_iState[client][no];
}

stock void InitStatus()
{
	float time = GetGameTime();
	for(int i; i < MAXPLAYERS + 1; ++i)
	{
		for(int j; j < 8; ++j)
		{
			g_fDelay[i][j] = time;
			g_iState[i][j] = 0;
		}
	}
}

bool Do_Bhop(int client, int &buttons, float vec[3])
{
	if (buttons & IN_FORWARD || buttons & IN_BACK || buttons & IN_MOVELEFT || buttons & IN_MOVERIGHT)
	{
		if (ClientPush(client, vec))
		{
			return true;
		}
	}
	return false;
}

bool ClientPush(int client, float vec[3])
{
	float curvel[3] = {0.0};
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", curvel);
	AddVectors(curvel, vec, curvel);
	if (GetVectorLength(curvel) <= 250.0)
	{
		NormalizeVector(curvel, curvel);
		ScaleVector(curvel, 251.0);
	}
	TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, curvel);
	return true;
}

float[] CalculateVel(float self_pos[3], float target_pos[3], float force)
{
	float vecbuffer[3] = {0.0};
	SubtractVectors(target_pos, self_pos, vecbuffer);
	NormalizeVector(vecbuffer, vecbuffer);
	ScaleVector(vecbuffer, force);
	return vecbuffer;
}

bool IsValidSurvivor(int client)
{
	if (client > 0 && client <= MaxClients && IsClientInGame(client) && GetClientTeam(client) == 2)
	{
		return true;
	}
	else
	{
		return false;
	}
}

#define HUNTERATTACKTIME   10.0
#define HUNTERREPEATSPEED  4
#define HUNTERONGTOUNDSTATE 1
#define HUNTERFLYSTATE     2
#define HUNTERCOOLDOWNTIME 0.0
#define VEM_MAX            200.0

#define ZC_HUNTER 3
#define POSITIVE 0
#define NEGETIVE 1
#define HX 0
#define HY 1
#define HZ 2
#define EULERS_E 2.71828

enum AimType
{
	AimEye,
	AimBody,
	AimChest
};

ConVar g_hHunterFastPounceDistance, g_hPounceVerticalAngle, g_hPounceAngleMean, g_hPounceAngleStd,
	g_hStraightPounceDistance, g_hHunterAimOffset, g_hHunterTarget, g_hShotGunCheckRange;
ConVar g_hLungeInterval;

int g_iPounceVerticalAngle, g_iPounceAngleMean, g_iPounceAngleStd, g_iHunterAimOffset;
float g_fHunterFastPounceDistance, g_fStraightPounceDistance;

bool g_bHasQueuedLunge[MAXPLAYERS + 1], g_bCanLunge[MAXPLAYERS + 1];

int g_iAimTick[MAXPLAYERS + 1];

public void Hunter_OnModuleStart()
{
	g_hHunterFastPounceDistance = CreateConVar("ai_HunterFastPounceDistance", "2000", "在距离目标多近Hunter开始快速突袭", FCVAR_NOTIFY, true, 0.0);
	g_hPounceVerticalAngle = CreateConVar("ai_HunterPounceVerticalAngle", "1", "Hunter突袭的垂直角度限制（单位：度）", FCVAR_NOTIFY, true, 0.0);
	g_hPounceAngleMean = CreateConVar("ai_HunterPounceAngleMean", "5", "Hunter突袭的平均角度（由随机数发生器产生）", FCVAR_NOTIFY, true, 0.0);
	g_hPounceAngleStd = CreateConVar("ai_HunterPounceAngleStd", "10", "Hunter突袭角度与平均角度的偏差（由随机数发生器产生）", FCVAR_NOTIFY, true, 0.0);
	g_hStraightPounceDistance = CreateConVar("ai_HunterStraightPounceDistance", "200.0", "Hunter在离生还者多近时允许直扑", FCVAR_NOTIFY, true, 0.0);
	g_hHunterAimOffset = CreateConVar("ai_HunterAimOffset", "1", "目标与Hunter处在这一角度范围内，Hunter将不会直扑", FCVAR_NOTIFY, true, 0.0);
	g_hHunterTarget = CreateConVar("ai_HunterTarget", "1", "Hunter目标选择：1=自然目标选择，2=最近目标，3=手持非霰弹枪的生还者", FCVAR_NOTIFY, true, 1.0, true, 3.0);
	g_hShotGunCheckRange = CreateConVar("ai_HunterShotGunCheckRange", "250.0", "目标选择为3时，Hunter在大于这个距离时允许进行目标枪械检测", FCVAR_NOTIFY, true, 0.0);
	g_hLungeInterval = FindConVar("z_lunge_interval");
	SetConVarInt(FindConVar("z_pounce_crouch_delay"), 0);

	g_hHunterFastPounceDistance.AddChangeHook(HunterConVarChanged_Cvars);
	g_hPounceVerticalAngle.AddChangeHook(HunterConVarChanged_Cvars);
	g_hPounceAngleMean.AddChangeHook(HunterConVarChanged_Cvars);
	g_hPounceAngleStd.AddChangeHook(HunterConVarChanged_Cvars);
	g_hStraightPounceDistance.AddChangeHook(HunterConVarChanged_Cvars);
	g_hHunterAimOffset.AddChangeHook(HunterConVarChanged_Cvars);
	g_hHunterTarget.AddChangeHook(HunterConVarChanged_Cvars);
	g_hShotGunCheckRange.AddChangeHook(HunterConVarChanged_Cvars);
	GetHunterCvars();
}

public void Hunter_OnModuleEnd()
{
}

void HunterConVarChanged_Cvars(ConVar convar, const char[] oldValue, const char[] newValue)
{
	GetHunterCvars();
}

void GetHunterCvars()
{
	g_fHunterFastPounceDistance = g_hHunterFastPounceDistance.FloatValue;
	g_iPounceVerticalAngle = g_hPounceVerticalAngle.IntValue;
	g_iPounceAngleMean = g_hPounceAngleMean.IntValue;
	g_iPounceAngleStd = g_hPounceAngleStd.IntValue;
	g_fStraightPounceDistance = g_hStraightPounceDistance.FloatValue;
	g_iHunterAimOffset = g_hHunterAimOffset.IntValue;
}

public Action Hunter_OnPlayerRunCmd(int hunter, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon)
{
	if (GetEntityMoveType(hunter) == MOVETYPE_LADDER)
		return Plugin_Continue;

	Action react = Plugin_Continue;
	bool internaltrigger = false;
	int iFlags = GetEntityFlags(hunter);

	if (!DelayExpired(hunter, 1, HUNTERATTACKTIME))
	{
		buttons |= IN_DUCK;
		if (!(GetRandomInt(0, HUNTERREPEATSPEED)))
		{
			buttons |= IN_ATTACK;
			internaltrigger = true;
		}
		react = Plugin_Changed;
	}
	if (!(iFlags & FL_ONGROUND) && GetState(hunter, HUNTERFLYSTATE) == 0)
	{
		DelayStart(hunter, 2);
		SetState(hunter, HUNTERONGTOUNDSTATE, 0);
		SetState(hunter, HUNTERFLYSTATE, 1);
	}
	else if (!(iFlags & FL_ONGROUND))
	{
		if (GetState(hunter, 0) == IN_FORWARD)
		{
			buttons |= IN_FORWARD;
			vel[0] = VEM_MAX;
			if (GetState(hunter, HUNTERONGTOUNDSTATE) == 0 && DelayExpired(hunter, 2, 0.2))
			{
				if (angles[2] == 0.0)
				{
					angles[0] = GetRandomFloat(-10.0, 10.0);
					TeleportEntity(hunter, NULL_VECTOR, angles, NULL_VECTOR);
				}
				SetState(hunter, HUNTERONGTOUNDSTATE, 1);
			}
			react = Plugin_Changed;
		}
		else if (!(GetState(hunter, 2) == 1))
		{
			SetState(hunter, HUNTERFLYSTATE, 0);
		}
	}
	if (DelayExpired(hunter, 0, 0.1) && (buttons & IN_ATTACK) && (iFlags & FL_ONGROUND))
	{
		float dist = NearestUnpinnedSurvivorDistance(hunter);
		DelayStart(hunter, 0);
		if (!internaltrigger && !(buttons & IN_BACK) && dist < 1000.0 && DelayExpired(hunter, 1, HUNTERATTACKTIME + HUNTERCOOLDOWNTIME))
		{
			DelayStart(hunter, 1);
		}
		if (GetRandomInt(0, 1) == 0)
		{
			if (dist < 1000.0)
			{
				if (angles[2] == 0.0)
				{
					if (GetRandomInt(0, 4))
					{
						angles[0] = GetRandomFloat(20.0, 10.0);
					}
					else
					{
						angles[0] = GetRandomFloat(-10.0, -20.0);
					}
					TeleportEntity(hunter, NULL_VECTOR, angles, NULL_VECTOR);
				}
				SetState(hunter, 0, IN_FORWARD);
			}
			else
			{
				SetState(hunter, 0, 0);
			}
		}
		else
		{
			SetState(hunter, 0, 0);
		}
		react = Plugin_Changed;
	}

	bool bHasSight = view_as<bool>(GetEntProp(hunter, Prop_Send, "m_hasVisibleThreats"));
	if (bHasSight)
	{
		if (++g_iAimTick[hunter] % 3 == 0)
		{
			int iTarget = GetClientAimTarget(hunter, true);
			if (iTarget > 0)
			{
				float fTargetAngles[3];
				HunterComputeAimAngles(hunter, iTarget, fTargetAngles, AimEye);
				fTargetAngles[2] = 0.0;
				TeleportEntity(hunter, NULL_VECTOR, fTargetAngles, NULL_VECTOR);
			}
		}
		if ((iFlags & FL_DUCKING) && (iFlags & FL_ONGROUND)
			&& NearestUnpinnedSurvivorDistance(hunter) < g_fHunterFastPounceDistance)
		{
			buttons &= ~IN_ATTACK;
			react = Plugin_Changed;
			if (!g_bHasQueuedLunge[hunter])
			{
				g_bCanLunge[hunter] = false;
				g_bHasQueuedLunge[hunter] = true;
				CreateTimer(g_hLungeInterval.FloatValue, Timer_LungeInterval, hunter, TIMER_FLAG_NO_MAPCHANGE);
			}
			else if (g_bCanLunge[hunter])
			{
				buttons |= IN_ATTACK;
				g_bHasQueuedLunge[hunter] = false;
			}
		}
	}
	return react;
}

public Action Timer_LungeInterval(Handle timer, int client)
{
	g_bCanLunge[client] = true;
	return Plugin_Continue;
}

public void Hunter_OnPounce(int hunter)
{
	int iEntLunge = GetEntPropEnt(hunter, Prop_Send, "m_customAbility");
	float fDistance = NearestSurvivorDistance(hunter);
	if (IsHunterWatchingAttacker(hunter, g_iHunterAimOffset) && fDistance > g_fStraightPounceDistance)
	{
		float fPounceAngle = GaussianRNG(float(g_iPounceAngleMean), float(g_iPounceAngleStd));
		AngleLunge(iEntLunge, fPounceAngle);
		LimitLungeVerticality(iEntLunge);
	}
}

void AngleLunge(int iEntLunge, float turnAngle)
{
	float fLunge[3];
	GetEntPropVector(iEntLunge, Prop_Send, "m_queuedLunge", fLunge);
	float x = fLunge[HX];
	float y = fLunge[HY];
	float z = fLunge[HZ];
	turnAngle = DegToRad(turnAngle);
	float fForced[3];
	fForced[HX] = x * Cosine(turnAngle) - y * Sine(turnAngle);
	fForced[HY] = x * Sine(turnAngle) + y * Cosine(turnAngle);
	fForced[HZ] = z;
	SetEntPropVector(iEntLunge, Prop_Send, "m_queuedLunge", fForced);
}

void LimitLungeVerticality(int iEntLunge)
{
	float maxVertAngle = float(g_iPounceVerticalAngle);
	if (maxVertAngle <= 0.0) return;

	float fLunge[3];
	GetEntPropVector(iEntLunge, Prop_Send, "m_queuedLunge", fLunge);

	float horizontalLength = SquareRoot(fLunge[HX] * fLunge[HX] + fLunge[HY] * fLunge[HY]);
	if (horizontalLength <= 0.0) return;

	float currentVertAngle = RadToDeg(ArcTangent(fLunge[HZ] / horizontalLength));
	float clampedVertAngle = ClampFloat(currentVertAngle, -maxVertAngle, maxVertAngle);

	float clampedVertRad = DegToRad(clampedVertAngle);
	fLunge[HZ] = horizontalLength * Tangent(clampedVertRad);
	SetEntPropVector(iEntLunge, Prop_Send, "m_queuedLunge", fLunge);
}

float ClampFloat(float value, float minVal, float maxVal)
{
	if (value < minVal) return minVal;
	if (value > maxVal) return maxVal;
	return value;
}

float GaussianRNG(float mean, float std)
{
	float fChanceToken = GetRandomFloat(0.0, 1.0);
	int iSignBit = (fChanceToken > 0.5) ? POSITIVE : NEGETIVE;

	float x1, x2, w;
	do
	{
		float rand1 = GetRandomFloat(0.0, 1.0);
		float rand2 = GetRandomFloat(0.0, 1.0);
		x1 = 2.0 * rand1 - 1.0;
		x2 = 2.0 * rand2 - 1.0;
		w = x1 * x1 + x2 * x2;
	} while (w >= 1.0);

	w = SquareRoot(-2.0 * (Logarithm(w, EULERS_E) / w));
	float y1 = x1 * w;

	float finalAngle = y1 * std + mean;
	if (iSignBit == NEGETIVE)
	{
		finalAngle = -finalAngle;
	}
	return finalAngle;
}

bool IsAiHunter(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && IsPlayerAlive(client)
		&& IsFakeClient(client) && GetClientTeam(client) == TEAM_INFECTED
		&& GetEntProp(client, Prop_Send, "m_zombieClass") == ZC_HUNTER
		&& GetEntProp(client, Prop_Send, "m_isGhost") != 1;
}

bool IsHunterWatchingAttacker(int attacker, int offset)
{
	bool bIsWatching = true;
	if (GetClientTeam(attacker) == TEAM_INFECTED && IsPlayerAlive(attacker))
	{
		int iTarget = GetClientAimTarget(attacker);
		if (IsSurvivor(iTarget))
		{
			int iOffset = RoundToNearest(GetHunterAimOffset(iTarget, attacker));
			bIsWatching = (iOffset <= offset);
		}
	}
	return bIsWatching;
}

float GetHunterAimOffset(int attacker, int target)
{
	int realAttacker = target;
	int realTarget = attacker;
	if (IsClientConnected(realAttacker) && IsClientInGame(realAttacker) && IsPlayerAlive(realAttacker) &&
		IsClientConnected(realTarget) && IsClientInGame(realTarget) && !L4D_IsPlayerIncapacitated(realTarget) && IsPlayerAlive(realTarget))
	{
		float fAttackerPos[3], fTargetPos[3], fAimVector[3], fDirectVector[3];
		GetClientEyeAngles(realAttacker, fAimVector);
		fAimVector[0] = fAimVector[2] = 0.0;
		GetAngleVectors(fAimVector, fAimVector, NULL_VECTOR, NULL_VECTOR);
		NormalizeVector(fAimVector, fAimVector);

		GetClientAbsOrigin(realTarget, fTargetPos);
		GetClientAbsOrigin(realAttacker, fAttackerPos);
		fAttackerPos[2] = fTargetPos[2] = 0.0;

		MakeVectorFromPoints(fAttackerPos, fTargetPos, fDirectVector);
		NormalizeVector(fDirectVector, fDirectVector);

		float dotProduct = ClampFloat(GetVectorDotProduct(fAimVector, fDirectVector), -1.0, 1.0);
		return RadToDeg(ArcCosine(dotProduct));
	}
	return -1.0;
}

void HunterComputeAimAngles(int client, int target, float angles[3], AimType type = AimEye)
{
	float selfpos[3], targetpos[3], lookat[3];
	GetClientEyePosition(client, selfpos);

	if (type == AimEye)
	{
		GetClientEyePosition(target, targetpos);
	}
	else if (type == AimBody)
	{
		GetClientAbsOrigin(target, targetpos);
	}
	else if (type == AimChest)
	{
		GetClientAbsOrigin(target, targetpos);
		targetpos[2] += 45.0;
	}
	else
	{
		GetClientEyePosition(target, targetpos);
	}

	MakeVectorFromPoints(selfpos, targetpos, lookat);
	GetVectorAngles(lookat, angles);
}

ConVar g_hJockeyLeapRange;
ConVar g_hHopActivationProximity;
ConVar g_hJockeyLeapAgain;

float g_fLeftGroundMaxSpeed[MAXPLAYERS + 1];

public void Jockey_OnModuleStart()
{
	g_hHopActivationProximity = CreateConVar("ai_hop_activation_proximity", "800", "How close a jockey will approach before it starts hopping");
	g_hJockeyLeapRange = FindConVar("z_jockey_leap_range");
	g_hJockeyLeapRange.SetInt(1000);
	g_hJockeyLeapAgain = FindConVar("z_jockey_leap_again_timer");
	g_hJockeyLeapAgain.SetFloat(0.1);
	FindConVar("z_leap_attach_distance").SetFloat(250.0);
	FindConVar("z_leap_force_attach_distance").SetFloat(250.0);
	FindConVar("z_leap_far_attach_delay").SetFloat(0.0);
	FindConVar("z_leap_max_distance").SetFloat(600.0);
	FindConVar("z_leap_power").SetFloat(450.0);
	for (int i = 0; i <= MAXPLAYERS; i++)
		g_fLeftGroundMaxSpeed[i] = -1.0;
}

public void Jockey_OnModuleEnd()
{
	g_hJockeyLeapRange.RestoreDefault();
	g_hJockeyLeapAgain.RestoreDefault();
	FindConVar("z_leap_attach_distance").RestoreDefault();
	FindConVar("z_leap_force_attach_distance").RestoreDefault();
	FindConVar("z_leap_far_attach_delay").RestoreDefault();
	FindConVar("z_leap_max_distance").RestoreDefault();
	FindConVar("z_leap_power").RestoreDefault();
}

public Action Jockey_OnPlayerRunCmd(int jockey, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon, bool hasBeenShoved)
{
	if (GetEntProp(jockey, Prop_Send, "m_hasVisibleThreats") == 0 || hasBeenShoved)
		return Plugin_Continue;

	int flags = GetEntityFlags(jockey);
	if (!(flags & FL_ONGROUND) && g_fLeftGroundMaxSpeed[jockey] == -1.0)
		g_fLeftGroundMaxSpeed[jockey] = GetEntPropFloat(jockey, Prop_Data, "m_flMaxspeed");

	float Velocity[3];
	GetEntPropVector(jockey, Prop_Data, "m_vecVelocity", Velocity);
	float currentspeed = SquareRoot(Pow(Velocity[0], 2.0) + Pow(Velocity[1], 2.0));
	if (currentspeed <= 130.0)
		return Plugin_Continue;

	float dist = NearestSurvivorDistance(jockey);
	if (dist >= g_hHopActivationProximity.FloatValue)
		return Plugin_Continue;

	int target = GetClientAimTarget(jockey, true);

	if (flags & FL_ONGROUND)
	{
		if (dist < 250.0 && DelayExpired(jockey, 0, g_hJockeyLeapAgain.FloatValue))
		{
			if (g_fLeftGroundMaxSpeed[jockey] != -1.0 && currentspeed > 250.0)
			{
				float CurVelVec[3];
				GetEntPropVector(jockey, Prop_Data, "m_vecAbsVelocity", CurVelVec);
				if (GetVectorLength(CurVelVec) > g_fLeftGroundMaxSpeed[jockey])
				{
					NormalizeVector(CurVelVec, CurVelVec);
					ScaleVector(CurVelVec, g_fLeftGroundMaxSpeed[jockey]);
					TeleportEntity(jockey, NULL_VECTOR, NULL_VECTOR, CurVelVec);
				}
				g_fLeftGroundMaxSpeed[jockey] = -1.0;
			}

			if (GetState(jockey, 0) == IN_JUMP)
			{
				bool IsWatchingJockey = IsTargetWatchingAttacker(jockey, 20);
				if (angles[2] == 0.0 && IsWatchingJockey)
				{
					angles[0] = GetRandomFloat(-20.0, 0.0);
					TeleportEntity(jockey, NULL_VECTOR, angles, NULL_VECTOR);
				}

				buttons |= IN_ATTACK;
				SetState(jockey, 0, IN_ATTACK);
			}
			else
			{
				if (angles[2] == 0.0)
				{
					angles[0] = GetRandomFloat(20.0, 0.0);
					TeleportEntity(jockey, NULL_VECTOR, angles, NULL_VECTOR);
				}

				buttons |= IN_JUMP;
				switch (GetRandomInt(0, 2))
				{
					case 0:
						buttons |= IN_DUCK;
					case 1:
						buttons |= IN_ATTACK2;
				}
				SetState(jockey, 0, IN_JUMP);
			}
		}
		else if (IsValidSurvivor(target) && !IsPinned(target))
		{
			float target_pos[3] = {0.0}, vel_buffer[3] = {0.0};
			GetClientAbsOrigin(target, target_pos);
			vel_buffer = CalculateVel(Velocity, target_pos, 90.0);
			buttons |= IN_ATTACK;
			if (Do_Bhop(jockey, buttons, vel_buffer))
			{
				return Plugin_Changed;
			}
		}
	}

	if (GetEntityMoveType(jockey) == MOVETYPE_LADDER)
	{
		buttons &= ~IN_JUMP;
		buttons &= ~IN_DUCK;
	}

	return Plugin_Continue;
}

public void Jockey_OnShoved(int botJockey)
{
	DelayStart(botJockey, 0);
}

bool IsAiJockey(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && IsPlayerAlive(client)
		&& IsFakeClient(client) && GetClientTeam(client) == 3
		&& GetEntProp(client, Prop_Send, "m_zombieClass") == 5
		&& GetEntProp(client, Prop_Send, "m_isGhost") != 1;
}

#define SEQUENCE_ONEHAND   49
#define SEQUENCE_UNDERHAND 50
#define SEQUENCE_TWOHAND   51

// =========================================================================
// 跳砖：投石起手时给 Tank 一次"起跳 + 前冲"
//   1. 水平方向取 max(当前速度, ai_tank_jump_speed)，只加速不减速；
//   2. 竖直方向在同一投掷窗口内逐帧重试，前几帧直接写 m_vecAbsVelocity，
//      连续几帧还在地面就改用 m_vecBaseVelocity（movement 会并入速度，不受贴地吸附影响）；
//   3. 不用 IN_JUMP：跳跃按钮有可能打断投掷动作，宁可走速度这条路；
//   4. 参数全可调，ai_tank_jump_time 设 0 等于关掉跳砖。
// =========================================================================
#define TANK_JUMP_DIRECT_TRIES 3   // 前 N 帧直接写竖直速度，之后改 base velocity
#define TANK_MELEE_SCAN_DELAY 0.0  // 近身挥拳的检测间隔(秒)，0=每帧都判

ConVar g_hTankJumpSpeed;
ConVar g_hTankJumpHeight;
ConVar g_hTankJumpTime;
ConVar g_hTankJumpDebug;

float g_fTankJumpDir[MAXPLAYERS + 1][3];
float g_fTankJumpUntil[MAXPLAYERS + 1];
bool g_bTankJumpLaunched[MAXPLAYERS + 1];	// 竖直方向已解决：引擎跳成功，或手动补过速度
bool g_bTankInThrowSeq[MAXPLAYERS + 1];
int g_iTankJumpTries[MAXPLAYERS + 1];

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

public void evt_TankSpawn(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client <= 0 || client > MaxClients)
		return;

	// 换 Tank / 重复刷 Tank 都要把上一次的推力状态清掉
	Tank_ResetJump(client);

	if (IsAiTank(client))
	{
		// 先摘再挂，保证 PostThink 只挂一份
		SDKUnhook(client, SDKHook_PostThinkPost, UpdateThink);
		SDKHook(client, SDKHook_PostThinkPost, UpdateThink);
	}
}

public void UpdateThink(int client)
{
	int sequence = GetEntProp(client, Prop_Send, "m_nSequence");

	// 投掷序列起手这一帧起跳（ActivateAbility 的 forward 没进来时靠这里兜底），
	// 一次投掷只跳一次，序列离开 49~51 才重新上膛
	if (IsAiTank(client))
	{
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
	}

	switch (sequence)
	{
		case 15, 16, 17:
		{
			SetEntPropFloat(client, Prop_Send, "m_flPlaybackRate", 2.0);
		}
		case 18, 19, 20, 21, 22, 23:
		{
			SetEntPropFloat(client, Prop_Send, "m_flPlaybackRate", 4.0);
		}
		case 54, 55, 56, 57, 58, 59, 60:
		{
			SetEntPropFloat(client, Prop_Send, "m_flPlaybackRate", 999.0);
		}
	}
}

public Action L4D2_OnSelectTankAttack(int client, int &sequence)
{
	if (sequence == SEQUENCE_UNDERHAND)
	{
		sequence = GetRandomInt(0, 1) ? SEQUENCE_ONEHAND : SEQUENCE_TWOHAND;
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

public void L4D_TankClaw_DoSwing_Pre(int tank, int claw)
{
	SetConVarString(FindConVar("z_tank_throw_force"), "500");
}

public Action L4D_OnCThrowActivate(int ability)
{
	SetConVarString(FindConVar("z_tank_throw_force"), "1000");
	int tankclient = GetEntPropEnt(ability, Prop_Data, "m_hOwnerEntity");
	if (IsAiTank(tankclient))
	{
		Tank_BeginThrowJump(tankclient);
	}
	return Plugin_Continue;
}

bool IsAiTank(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && IsPlayerAlive(client)
		&& IsFakeClient(client) && GetClientTeam(client) == 3
		&& GetEntProp(client, Prop_Send, "m_zombieClass") == 8
		&& GetEntProp(client, Prop_Send, "m_isGhost") != 1;
}

// =========================================================================
// 跳砖实现
// =========================================================================

// 每帧：跳砖推力 + 近身自动挥拳
public Action Tank_OnPlayerRunCmd(int client, int &buttons)
{
	if (!IsAiTank(client))
		return Plugin_Continue;

	Action result = Plugin_Continue;

	// ---- 跳砖：水平前冲 + 起跳（全程走速度，不占跳跃按钮）----
	if (Tank_IsJumpBoostActive(client))
		Tank_PushVelocity(client, !g_bTankJumpLaunched[client]);

	// 空中、梯子上不判挥拳：距离和地面状态都不靠谱
	if (GetEntityMoveType(client) == MOVETYPE_LADDER || !(GetEntityFlags(client) & FL_ONGROUND))
		return result;

	float tankPos[3], targetPos[3];
	GetClientAbsOrigin(client, tankPos);
	int target = GetClosestSurvivor(tankPos);
	if (target == -1)
		return result;
	GetClientAbsOrigin(target, targetPos);
	float targetDistance = GetVectorDistance(tankPos, targetPos);

	// 贴脸自动挥拳：按 tank_swing_range 的 95% 出手，留一点余量给位移和朝向误差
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

	return result;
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
}

// 起跳：记下方向与窗口；竖直速度交给 Tank_PushVelocity 逐帧处理
void Tank_BeginThrowJump(int tank)
{
	float now = GetGameTime();
	if (g_fTankJumpUntil[tank] > now)	// 这次投掷已经起跳了，别叠第二次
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

	g_fTankJumpDir[tank]   = direction;
	g_fTankJumpUntil[tank] = now + g_hTankJumpTime.FloatValue;
	g_iTankJumpTries[tank] = 0;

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
		target = speed;	// 绝不比 Tank 自己现在的速度快 —— 只加速，不减速

	velocity[0] = g_fTankJumpDir[tank][0] * target;
	velocity[1] = g_fTankJumpDir[tank][1] * target;

	bool baseLift = false;
	if (withLift)
	{
		if (g_iTankJumpTries[tank] < TANK_JUMP_DIRECT_TRIES)
			velocity[2] = g_hTankJumpHeight.FloatValue;
		else
			baseLift = true;	// 直接写速度抬不起来，换 base velocity，别两种叠加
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

// 石头离手：交给弹道解算改写初速度（实现见文件末尾 TANK ROCK AIM）
public Action L4D_TankRock_OnRelease(int tank, int rock, float vecPos[3], float vecAng[3], float vecVel[3], float vecRot[3])
{
	if (!IsAiTank(tank))
		return Plugin_Continue;

	return TankRock_AimOnRelease(tank, rock, vecPos, vecVel);
}

bool g_bHasBeenShoved[MAXPLAYERS + 1];

// 被推冷却：Hunter/Jockey 被生还者推开后，这段时间内不能再扑/骑
ConVar g_hShoveControlCooldown;
float g_fShoveControlCooldownEnd[MAXPLAYERS + 1];

// Tank 投石瞄准（弹道解算目标锁定，实现在文件末尾 TANK ROCK AIM 段落）
ConVar g_hTankRockAim;
ConVar g_hTankRockAimMinDist;
ConVar g_hTankRockAimMaxDist;
ConVar g_hTankRockAimAdjust;
ConVar g_hTankRockAimLead;
ConVar g_hTankRockAimDebug;
ConVar g_hTankRockGravity;

public void OnPluginStart()
{
	HookEvent("round_start", Event_RoundEnd);
	HookEvent("player_spawn", InitialiseSpecialInfected);
	HookEvent("ability_use", OnAbilityUse);
	HookEvent("player_shoved", OnPlayerShoved);
	HookEvent("player_jump", OnPlayerJump);
	Hunter_OnModuleStart();
	Jockey_OnModuleStart();
	Tank_OnModuleStart();

	g_hShoveControlCooldown = CreateConVar("ai_si_shove_cooldown", "1.5", "AI Hunter/Jockey 被生还者推开后，这段时间内不能再扑/骑，0=不限制", FCVAR_NOTIFY, true, 0.0);

	g_hTankRockAim = CreateConVar("ai_tank_rock_aim", "1", "AI Tank 投石时按弹道解算瞄准生还者胸口，0=关闭", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockAimMinDist = CreateConVar("ai_tank_rock_aim_min_dist", "200.0", "出手优先选择的最小水平距离，范围内无目标时放开限制", FCVAR_NOTIFY, true, 0.0, true, 5000.0);
	g_hTankRockAimMaxDist = CreateConVar("ai_tank_rock_aim_max_dist", "450.0", "出手优先选择的最大水平距离，范围内无目标时放开限制", FCVAR_NOTIFY, true, 0.0, true, 5000.0);
	g_hTankRockAimAdjust = CreateConVar("ai_tank_rock_aim_adjust", "1", "1=出手时在可视生还者里选最近的；0=只打当前追击目标", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockAimLead = CreateConVar("ai_tank_rock_aim_lead", "1", "是否按飞行时间给移动中的生还者算水平提前量", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockAimDebug = CreateConVar("ai_tank_rock_aim_debug", "0", "1=每次投石在服务端控制台打印瞄准参数（目标/距离/速度/重力/仰角），排查用", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockGravity = CreateConVar("ai_tank_rock_gravity", "0.0", "投石弹道用的重力，0=自动（sv_gravity * 石头 m_flGravity）。石头总是打短就调大，总是打过就调小", FCVAR_NOTIFY, true, 0.0, true, 5000.0);
}

public void OnPluginEnd()
{
	Hunter_OnModuleEnd();
	Jockey_OnModuleEnd();
	Tank_OnModuleEnd();
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
}

public Action L4D_OnFirstSurvivorLeftSafeArea()
{
	InitStatus();
}

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon)
{
	if (!IsFakeClient(client) || IsPinningASurvivor(client))
		return Plugin_Continue;

	if (g_bHasBeenShoved[client])
		return Plugin_Continue;

	switch (GetInfectedClass(client))
	{
		case L4D2Infected_Hunter:
		{
			return Hunter_OnPlayerRunCmd(client, buttons, impulse, vel, angles, weapon);
		}
		case L4D2Infected_Jockey:
		{
			return Jockey_OnPlayerRunCmd(client, buttons, impulse, vel, angles, weapon, g_bHasBeenShoved[client]);
		}
		case L4D2Infected_Tank:
		{
			return Tank_OnPlayerRunCmd(client, buttons);
		}
	}
	return Plugin_Continue;
}

public Action InitialiseSpecialInfected(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	g_fShoveControlCooldownEnd[client] = 0.0;
	if (IsAiHunter(client))
	{
		g_bHasBeenShoved[client] = false;
		g_bHasQueuedLunge[client] = false;
	}
	return Plugin_Continue;
}

public Action OnAbilityUse(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (IsAiJockey(client) || IsAiHunter(client))
	{
		g_bHasBeenShoved[client] = false;
		static char sAbilityName[32];
		sAbilityName[0] = 0;
		event.GetString("ability", sAbilityName, sizeof(sAbilityName));
		if (strcmp(sAbilityName, "ability_lunge") == 0 && !IsShoveControlCooldownActive(client))
			Hunter_OnPounce(client);
	}
	return Plugin_Continue;
}

public Action OnPlayerShoved(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (IsAiJockey(client))
	{
		g_bHasBeenShoved[client] = true;
		Jockey_OnShoved(client);
	}
	return Plugin_Continue;
}

/**********************************************************************************************************************

																SHOVE CONTROL COOLDOWN

	被推修复：AI Hunter / Jockey 被生还者推开后，从引擎层面把技能按住一段时间，
	不然它们被推飞的瞬间就能再扑一次（z_jockey_leap_again_timer 只有 0.1）。
	- 起冷却：L4D_OnShovedBySurvivor_Post
	- 掐技能：L4D_ActivateAbility_Hunter / L4D2_ActivateAbility_Jockey 冷却内返回 Handled
	- 兜底：L4D_OnPouncedOnSurvivor / L4D2_OnJockeyRide 冷却内把已经发生的扑/骑打掉并清技能状态
	时长由 ai_si_shove_cooldown 控制

***********************************************************************************************************************/

bool IsShoveControlCooldownActive(int client)
{
	return GetGameTime() < g_fShoveControlCooldownEnd[client];
}

void StartShoveControlCooldown(int client)
{
	g_fShoveControlCooldownEnd[client] = GetGameTime() + g_hShoveControlCooldown.FloatValue;
}

public void L4D_OnShovedBySurvivor_Post(int client, int victim, const float vecDir[3])
{
	if (IsAiHunter(victim) || IsAiJockey(victim))
		StartShoveControlCooldown(victim);
}

public Action L4D_ActivateAbility_Hunter(int client, int ability)
{
	if (IsAiHunter(client) && IsShoveControlCooldownActive(client))
		return Plugin_Handled;
	return Plugin_Continue;
}

public Action L4D2_ActivateAbility_Jockey(int client, int ability)
{
	if (IsAiJockey(client) && IsShoveControlCooldownActive(client))
		return Plugin_Handled;
	return Plugin_Continue;
}

public Action L4D_OnPouncedOnSurvivor(int victim, int attacker)
{
	if (IsAiHunter(attacker) && IsShoveControlCooldownActive(attacker))
	{
		ResetBlockedInfectedAbility(attacker);
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

public Action L4D2_OnJockeyRide(int victim, int attacker)
{
	if (IsAiJockey(attacker) && IsShoveControlCooldownActive(attacker))
	{
		ResetBlockedInfectedAbility(attacker);
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

// 把被掐掉的技能时间轴清零，让它冷却结束后立刻能用，而不是白等一整轮
void ResetInfectedAbility(int client, float time)
{
	int ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
	if (ability > 0)
	{
		SetEntPropFloat(ability, Prop_Send, "m_duration", time);
		SetEntPropFloat(ability, Prop_Send, "m_timestamp", GetGameTime() + time);
	}
}

void ResetBlockedInfectedAbility(int attacker)
{
	ResetInfectedAbility(attacker, 0.0);
	RequestFrame(ResetBlockedInfectedAbilityNextFrame, GetClientUserId(attacker));
}

void ResetBlockedInfectedAbilityNextFrame(int userid)
{
	int attacker = GetClientOfUserId(userid);
	if (IsBotInfected(attacker) && IsPlayerAlive(attacker))
		ResetInfectedAbility(attacker, 0.0);
}

public Action OnPlayerJump(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (IsBotInfected(client) && IsPlayerAlive(client))
	{
		g_bHasBeenShoved[client] = false;
	}
	return Plugin_Continue;
}

bool IsTargetWatchingAttacker(int attacker, int offsetThreshold)
{
	static bool isWatching;
	isWatching = true;
	if (IsBotInfected(attacker) && IsPlayerAlive(attacker))
	{
		int target = GetClientAimTarget(attacker);
		if (IsSurvivor(target) && IsPlayerAlive(target))
		{
			int aimOffset = RoundToNearest(GetPlayerAimOffset(target, attacker));
			if (aimOffset <= offsetThreshold)
				isWatching = true;
			else
				isWatching = false;
		}
	}
	return isWatching;
}

float GetPlayerAimOffset(int attacker, int target)
{
	if (!IsClientInGame(attacker) || !IsPlayerAlive(attacker))
		ThrowError("Client is not Alive.");
	if (!IsClientInGame(target) || !IsPlayerAlive(target))
		ThrowError("Target is not Alive.");

	static float attackerPos[3], targetPos[3];
	static float aimVector[3], directVector[3];

	GetClientEyeAngles(attacker, aimVector);
	aimVector[0] = aimVector[2] = 0.0;
	GetAngleVectors(aimVector, aimVector, NULL_VECTOR, NULL_VECTOR);
	NormalizeVector(aimVector, aimVector);

	GetClientAbsOrigin(target, targetPos);
	GetClientAbsOrigin(attacker, attackerPos);
	attackerPos[2] = targetPos[2] = 0.0;
	MakeVectorFromPoints(attackerPos, targetPos, directVector);
	NormalizeVector(directVector, directVector);

	return RadToDeg(ArcCosine(GetVectorDotProduct(aimVector, directVector)));
}

bool IsPinningASurvivor(int client)
{
	bool isPinning = false;
	if (IsBotInfected(client) && IsPlayerAlive(client))
	{
		if (GetEntPropEnt(client, Prop_Send, "m_tongueVictim") > 0) isPinning = true;
		if (GetEntPropEnt(client, Prop_Send, "m_pounceVictim") > 0) isPinning = true;
		if (GetEntPropEnt(client, Prop_Send, "m_carryVictim") > 0) isPinning = true;
		if (GetEntPropEnt(client, Prop_Send, "m_pummelVictim") > 0) isPinning = true;
		if (GetEntPropEnt(client, Prop_Send, "m_jockeyVictim") > 0) isPinning = true;
	}
	return isPinning;
}

/***********************************************************************************************************************************************************************************

																	TANK ROCK AIM

	投石瞄准：石头离手时用抛物线解算改写初速度，让 AI Tank 的石头飞向生还者胸口。
	- 目标：可视、活着、没倒地、没挂边、没被控；优先 [min_dist, max_dist] 内最近的一个，没有就放开距离限制
	- 仰角：按石头实际出手速度与 sv_gravity * 石头 m_flGravity 解低抛解
	- 提前量：用解出的水平速度反推飞行时间，预测目标位置后再解一次仰角
	调用点：本文件 L4D_TankRock_OnRelease

***********************************************************************************************************************************************************************************/

#define TANK_ROCK_CHEST_HEIGHT      52.0
#define TANK_ROCK_DEFAULT_FORCE     800.0
#define TANK_ROCK_DEFAULT_GRAVITY   800.0

// 水平距离，忽略 Z 轴
float TankRock_Distance2D(const float from[3], const float to[3])
{
	float delta[3];
	SubtractVectors(to, from, delta);
	delta[2] = 0.0;
	return GetVectorLength(delta);
}

// 值得打的目标：活着、没倒地、没挂边、没被控
bool TankRock_IsValidTarget(int survivor)
{
	if (!IsSurvivor(survivor) || !IsPlayerAlive(survivor) || IsPinned(survivor))
		return false;
	if (GetEntProp(survivor, Prop_Send, "m_isIncapacitated"))
		return false;
	if (GetEntProp(survivor, Prop_Send, "m_isHangingFromLedge"))
		return false;
	return true;
}

public bool TankRock_TraceFilter(int entity, int contentsMask, any data)
{
	if (entity == data)
		return false;
	// 忽略玩家本体，只让世界与道具遮挡
	if (entity > 0 && entity <= MaxClients)
		return false;
	return true;
}

bool TankRock_IsVisible(int tank, int target)
{
	float from[3], to[3];
	GetClientEyePosition(tank, from);
	GetClientEyePosition(target, to);

	Handle trace = TR_TraceRayFilterEx(from, to, MASK_VISIBLE, RayType_EndPoint, TankRock_TraceFilter, tank);
	bool visible = !TR_DidHit(trace);
	delete trace;
	return visible;
}

// 选target：adjust=1 时在可视生还者里挑最近的，否则只检查当前追击目标
int TankRock_SelectTarget(int tank, bool limitDistance)
{
	float tankPos[3];
	GetClientAbsOrigin(tank, tankPos);

	int only = -1;
	if (!g_hTankRockAimAdjust.BoolValue)
		only = GetClosestSurvivor(tankPos);

	int best = -1;
	float bestDist = 0.0;
	for (int survivor = 1; survivor <= MaxClients; survivor++)
	{
		if (only != -1 && survivor != only)
			continue;
		if (!TankRock_IsValidTarget(survivor))
			continue;
		if (!TankRock_IsVisible(tank, survivor))
			continue;

		float survivorPos[3];
		GetClientAbsOrigin(survivor, survivorPos);
		float dist = GetVectorDistance(tankPos, survivorPos);
		if (limitDistance && (dist < g_hTankRockAimMinDist.FloatValue || dist > g_hTankRockAimMaxDist.FloatValue))
			continue;
		if (best == -1 || dist < bestDist)
		{
			best = survivor;
			bestDist = dist;
		}
	}
	return best;
}

// 弹道解算：给定出手点、落点、初速、重力，解出低抛仰角
bool TankRock_SolvePitch(const float from[3], const float to[3], float speed, float gravity, float &pitch)
{
	float dx = TankRock_Distance2D(from, to);
	float dz = to[2] - from[2];
	if (dx < 1.0 || speed <= 0.0 || gravity <= 0.0)
		return false;

	float speedSquared = speed * speed;
	float delta = speedSquared * speedSquared - gravity * (gravity * dx * dx + 2.0 * dz * speedSquared);
	if (delta < 0.0)
		return false;

	pitch = RadToDeg(ArcTangent((speedSquared - SquareRoot(delta)) / (gravity * dx)));
	return pitch > -89.0 && pitch < 89.0;
}

// 调试日志：ai_tank_rock_aim_debug 1 时把每次出手的真实参数打到服务端控制台
void RockAimDebug(const char[] fmt, any ...)
{
	if (g_hTankRockAimDebug == null || !g_hTankRockAimDebug.BoolValue)
		return;

	char buffer[256];
	VFormat(buffer, sizeof(buffer), fmt, 2);
	PrintToServer("[AI_Tank][rock] %s", buffer);
}

// 出手回调核心：算出 vecVel 并返回 Plugin_Changed
Action TankRock_AimOnRelease(int tank, int rock, const float vecPos[3], float vecVel[3])
{
	if (!g_hTankRockAim.BoolValue)
		return Plugin_Continue;
	if (!IsValidEntity(rock) || !HasEntProp(rock, Prop_Data, "m_flGravity"))
	{
		RockAimDebug("放弃：石头无效或缺 m_flGravity（rock=%d）", rock);
		return Plugin_Continue;
	}

	// 优先打距离区间内的目标，没有就放开距离限制兜底
	int aimTarget = TankRock_SelectTarget(tank, true);
	if (aimTarget <= 0)
		aimTarget = TankRock_SelectTarget(tank, false);
	if (aimTarget <= 0)
	{
		RockAimDebug("放弃：没有可视目标");
		return Plugin_Continue;
	}

	static ConVar throwForce, svGravity;
	if (throwForce == null)
		throwForce = FindConVar("z_tank_throw_force");
	if (svGravity == null)
		svGravity = FindConVar("sv_gravity");

	// 出手速度沿用游戏已经算好的 vecVel 长度，只换方向。
	// 不能读 z_tank_throw_force 重算：L4D_OnCThrowActivate（跳砖）会把它提到 1000，
	// L4D_TankClaw_DoSwing_Pre 每次挥拳又写回 500，读 cvar 会把跳砖的力度吃掉，石头变半速。
	float throwSpeed = GetVectorLength(vecVel);
	if (throwSpeed <= 1.0)
	{
		throwSpeed = throwForce == null ? TANK_ROCK_DEFAULT_FORCE : throwForce.FloatValue;
		if (throwSpeed <= 0.0)
			throwSpeed = TANK_ROCK_DEFAULT_FORCE;
	}

	// m_flGravity 正常是倍率（tank_rock 约 0.4），乘 sv_gravity；
	// 万一读到的是绝对值（成百上千），直接当重力用，别乘出天文数字让解算恒无解
	float gravityScale = GetEntPropFloat(rock, Prop_Data, "m_flGravity");
	float svGravityValue = (svGravity == null || svGravity.FloatValue <= 0.0) ? TANK_ROCK_DEFAULT_GRAVITY : svGravity.FloatValue;

	float gravity;
	if (g_hTankRockGravity != null && g_hTankRockGravity.FloatValue > 0.0)
		gravity = g_hTankRockGravity.FloatValue;
	else if (gravityScale <= 0.0)
		gravity = svGravityValue;
	else if (gravityScale <= 4.0)
		gravity = svGravityValue * gravityScale;
	else
		gravity = gravityScale;

	// 命中点取 origin → eye 的 72% 处（约胸口），蹲下、站台阶上都能跟着变
	float origin[3], eye[3], targetPos[3], targetVelocity[3];
	GetClientAbsOrigin(aimTarget, origin);
	GetClientEyePosition(aimTarget, eye);
	for (int axis = 0; axis < 3; axis++)
		targetPos[axis] = origin[axis] + (eye[axis] - origin[axis]) * 0.72;
	GetEntPropVector(aimTarget, Prop_Data, "m_vecAbsVelocity", targetVelocity);

	// 出手点：vecPos 按文档就是石头位置，直接信它；
	// 只有它明显无效（零向量）时才退回石头实体自己的坐标
	float launch[3], rockPos[3];
	launch = vecPos;
	GetEntPropVector(rock, Prop_Send, "m_vecOrigin", rockPos);
	if (GetVectorLength(launch) < 1.0 && GetVectorLength(rockPos) > 1.0)
		launch = rockPos;

	float pitch;
	if (!TankRock_SolvePitch(launch, targetPos, throwSpeed, gravity, pitch))
	{
		float dx = TankRock_Distance2D(launch, targetPos);

		// 贴脸（水平距离几乎为 0）时公式除零，直接瞄向目标
		if (dx < 1.0)
		{
			float direct[3];
			MakeVectorFromPoints(launch, targetPos, direct);
			if (NormalizeVector(direct, direct) <= 0.0)
				return Plugin_Continue;
			ScaleVector(direct, throwSpeed);
			vecVel = direct;
			RockAimDebug("贴脸直瞄 dx=%.1f 速度=%.0f", dx, throwSpeed);
			return Plugin_Changed;
		}

		// 超出射程：按 45 度甩最大距离，总强于交回默认瞄准
		pitch = 45.0;
		RockAimDebug("超出射程：dx=%.0f 最大约=%.0f 改按45度", dx, throwSpeed * throwSpeed / gravity);
	}

	float predicted[3];
	predicted = targetPos;

	if (g_hTankRockAimLead.BoolValue)
	{
		// 移动目标：用当前仰角反推飞行时间，预测落点后再解一次，迭代两轮足够
		for (int iter = 0; iter < 2; iter++)
		{
			float horizontalSpeed = throwSpeed * Cosine(DegToRad(pitch));
			if (horizontalSpeed <= 1.0)
				break;

			float flightTime = TankRock_Distance2D(launch, predicted) / horizontalSpeed;
			float trial[3];
			trial[0] = targetPos[0] + targetVelocity[0] * flightTime;
			trial[1] = targetPos[1] + targetVelocity[1] * flightTime;
			trial[2] = targetPos[2];

			float trialPitch;
			if (!TankRock_SolvePitch(launch, trial, throwSpeed, gravity, trialPitch))
				break;

			pitch = trialPitch;
			predicted = trial;
		}
	}

	float aimAngles[3], direction[3];
	aimAngles[0] = -pitch;
	aimAngles[1] = RadToDeg(ArcTangent2(predicted[1] - launch[1], predicted[0] - launch[0]));
	aimAngles[2] = 0.0;
	GetAngleVectors(aimAngles, direction, NULL_VECTOR, NULL_VECTOR);
	NormalizeVector(direction, direction);
	ScaleVector(direction, throwSpeed);
	vecVel = direction;

	RockAimDebug("目标#%d 距离=%.0f 预测=%.0f 速度=%.0f 重力=%.0f(倍率=%.2f) 仰角=%.1f 偏航=%.1f vecPos与石头差=%.0f",
		aimTarget, TankRock_Distance2D(launch, targetPos), TankRock_Distance2D(launch, predicted),
		throwSpeed, gravity, gravityScale, pitch, aimAngles[1], GetVectorDistance(vecPos, rockPos));

	return Plugin_Changed;
}
