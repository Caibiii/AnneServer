#pragma semicolon 1
#pragma tabsize 0
#pragma newdecls required
#include <sourcemod>
#include <sdktools>
#include <left4dhooks>
#include "modules/AI_Hunter2.sp"
#include "modules/AI_Hunter.sp"
#include "modules/AI_Jockey.sp"
#include "modules/AI_Tank.sp"

Handle g_hTimer;

ConVar g_hAssaultReminderInterval;
#pragma unused g_hAssaultReminderInterval

ConVar g_hShoveControlCooldown;
float g_fShoveControlCooldownEnd[MAXPLAYERS + 1];

// Tank 投石瞄准
ConVar g_hTankRockAim;
ConVar g_hTankRockAimMinDist;
ConVar g_hTankRockAimMaxDist;
ConVar g_hTankRockAimAdjust;
ConVar g_hTankRockAimLead;
ConVar g_hTankRockAimDebug;
ConVar g_hTankRockGravity;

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

float g_fDelay[MAXPLAYERS + 1][8];
int g_iState[MAXPLAYERS + 1][8];

int GetAnyValidClient()
{
	for (int client = 1; client <= MaxClients; client++)
	{
		if (IsClientInGame(client))
			return client;
	}
	return -1;
}

void CheatCommand(const char[] command, const char[] argument1 = "", const char[] argument2 = "")
{
	if (GetCommandFlags(command) == INVALID_FCVAR_FLAGS)
		return;

	int dummy = GetAnyValidClient();
	bool temporary = false;
	if (dummy == -1)
	{
		dummy = CreateFakeClient("DummyBot");
		temporary = dummy > 0;
	}

	if (dummy <= 0)
	{
		LogError("Could not find or create a client to execute cheat command %s", command);
		return;
	}

	int adminFlags = GetUserFlagBits(dummy);
	int commandFlags = GetCommandFlags(command);
	SetUserFlagBits(dummy, ADMFLAG_ROOT);
	SetCommandFlags(command, commandFlags & ~FCVAR_CHEAT);
	FakeClientCommand(dummy, "%s %s %s", command, argument1, argument2);
	SetCommandFlags(command, commandFlags);
	SetUserFlagBits(dummy, adminFlags);
	if (temporary)
		KickClient(dummy);
}

bool IsValidClient(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client);
}

bool IsSurvivor(int client)
{
	return IsValidClient(client) && GetClientTeam(client) == 2;
}

bool IsBotInfected(int client)
{
	return IsValidClient(client) && GetClientTeam(client) == 3 && IsFakeClient(client);
}

L4D2_Infected GetInfectedClass(int client)
{
	return view_as<L4D2_Infected>(GetEntProp(client, Prop_Send, "m_zombieClass"));
}

bool IsPinned(int client)
{
	return GetEntPropEnt(client, Prop_Send, "m_pummelAttacker") > 0
		|| GetEntPropEnt(client, Prop_Send, "m_carryAttacker") > 0
		|| GetEntPropEnt(client, Prop_Send, "m_pounceAttacker") > 0
		|| GetEntPropEnt(client, Prop_Send, "m_jockeyAttacker") > 0
		|| GetEntPropEnt(client, Prop_Send, "m_tongueOwner") > 0;
}

// 倒地（失去行动能力）或挂在边缘：还活着，但已经不能行动，不该继续当攻击目标
bool IsDownedSurvivor(int client)
{
	if (!IsSurvivor(client) || !IsPlayerAlive(client))
		return false;
	if (GetEntProp(client, Prop_Send, "m_isIncapacitated"))
		return true;
	if (GetEntProp(client, Prop_Send, "m_isHangingFromLedge"))
		return true;
	return false;
}

// 只挑"还能当靶子"的生还者：活着、没被控住、没倒地、没挂边。
// 被控的（舌头/扑/骑/扛/捶）和倒地、挂边的人一律跳过 —— 他们没法躲，
// AI 继续把他们当最近目标就会锁着打，Tank 尤其明显（转身、挥拳、丢石都对着倒地的人）。
int GetClosestSurvivor(float pos[3], int excludeSurvivor = -1)
{
	int closest = -1;
	float closestDistance = -1.0;
	float targetPos[3], delta[3];

	for (int client = 1; client <= MaxClients; client++)
	{
		if (client == excludeSurvivor || !IsSurvivor(client) || !IsPlayerAlive(client) || IsPinned(client))
			continue;
		if (IsDownedSurvivor(client))
			continue;

		GetClientAbsOrigin(client, targetPos);
		SubtractVectors(pos, targetPos, delta);
		float distance = GetVectorLength(delta, true);
		if (closest == -1 || distance < closestDistance)
		{
			closest = client;
			closestDistance = distance;
		}
	}
	return closest;
}

void DelayStart(int client, int no)
{
	g_fDelay[client][no] = GetGameTime();
}

bool DelayExpired(int client, int no, float delay)
{
	return GetGameTime() - g_fDelay[client][no] > delay;
}

void SetState(int client, int no, int value)
{
	g_iState[client][no] = value;
}

int GetState(int client, int no)
{
	return g_iState[client][no];
}

void InitStatus()
{
	float time = GetGameTime();
	for (int i = 0; i < MAXPLAYERS + 1; i++)
	{
		for (int j = 0; j < 8; j++)
		{
			g_fDelay[i][j] = time;
			g_iState[i][j] = 0;
		}
	}
}

void ResetInfectedAbility(int client, float time)
{
	int ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
	if (ability > 0)
	{
		SetEntPropFloat(ability, Prop_Send, "m_duration", time);
		SetEntPropFloat(ability, Prop_Send, "m_timestamp", GetGameTime() + time);
	}
}

bool Do_Bhop(int client, int &buttons, float vec[3])
{
	if ((buttons & IN_FORWARD) || (buttons & IN_BACK) || (buttons & IN_MOVELEFT) || (buttons & IN_MOVERIGHT))
		return ClientPush(client, vec);
	return false;
}

bool ClientPush(int client, float vec[3])
{
	float velocity[3];
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", velocity);
	AddVectors(velocity, vec, velocity);
	if (GetVectorLength(velocity) <= 250.0)
	{
		NormalizeVector(velocity, velocity);
		ScaleVector(velocity, 251.0);
	}
	TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, velocity);
	return true;
}

float[] CalculateVel(float selfPos[3], float targetPos[3], float force)
{
	float velocity[3];
	SubtractVectors(targetPos, selfPos, velocity);
	NormalizeVector(velocity, velocity);
	ScaleVector(velocity, force);
	return velocity;
}

bool IsValidSurvivor(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && GetClientTeam(client) == 2;
}

public void OnPluginStart() 
{
	g_hAssaultReminderInterval = CreateConVar( "ai_assault_reminder_interval", "0.3", "Frequency(sec) at which the 'nb_assault' command is fired to make SI attack" );
	g_hShoveControlCooldown = CreateConVar("ai_si_shove_cooldown", "1.5", "Time after a shove before a Hunter or Jockey can pin a survivor again", FCVAR_NOTIFY, true, 0.0);

	g_hTankRockAim = CreateConVar("ai_tank_rock_aim", "1", "AI Tank 投石时按弹道解算瞄准生还者胸口，0=关闭", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockAimMinDist = CreateConVar("ai_tank_rock_aim_min_dist", "200.0", "出手优先选择的最小水平距离，范围内无目标时放开限制", FCVAR_NOTIFY, true, 0.0, true, 5000.0);
	g_hTankRockAimMaxDist = CreateConVar("ai_tank_rock_aim_max_dist", "500.0", "出手优先选择的最大水平距离，范围内无目标时放开限制", FCVAR_NOTIFY, true, 0.0, true, 5000.0);
	g_hTankRockAimAdjust = CreateConVar("ai_tank_rock_aim_adjust", "1", "1=出手时在可视生还者里选最近的；0=只打当前追击目标", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockAimLead = CreateConVar("ai_tank_rock_aim_lead", "1", "是否按飞行时间给移动中的生还者算水平提前量", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockAimDebug = CreateConVar("ai_tank_rock_aim_debug", "0", "1=每次投石在服务端控制台打印瞄准参数（目标/距离/速度/重力/仰角），排查用", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockGravity = CreateConVar("ai_tank_rock_gravity", "0.0", "投石弹道用的重力，0=自动（sv_gravity * 石头 m_flGravity）。石头总是打短就调大，总是打过就调小", FCVAR_NOTIFY, true, 0.0, true, 5000.0);
	
	HookEvent("round_start", Event_RoundEnd);
	HookEvent("player_spawn", InitialiseSpecialInfected);
	HookEvent("ability_use", OnAbilityUse);
	Hunter_OnModuleStart2();
	Hunter_OnModuleStart();
	Jockey_OnModuleStart();
	Tank_OnModuleStart();

}

public void OnPluginEnd() 
{
	Hunter_OnModuleEnd2();
	Hunter_OnModuleEnd();
	Jockey_OnModuleEnd();
	Tank_OnModuleEnd();
}

/***********************************************************************************************************************************************************************************

																	KEEP SI AGGRESSIVE
																	
***********************************************************************************************************************************************************************************/
public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
	if (g_hTimer != INVALID_HANDLE)
	{
		//PrintToChatAll("删除计时器");
		KillTimer(g_hTimer);
		g_hTimer = INVALID_HANDLE;
	}
}

public Action L4D_OnFirstSurvivorLeftSafeArea()
{
	InitStatus();
	
	
	if(g_hTimer == INVALID_HANDLE)
	{
		g_hTimer = CreateTimer(g_hAssaultReminderInterval.FloatValue, Timer_ForceInfectedAssault, _, TIMER_REPEAT);
	}
	
	
}

public Action Timer_ForceInfectedAssault(Handle timer)
{
	CheatCommand("nb_assault");
	return Plugin_Continue;
}


/***********************************************************************************************************************************************************************************

																		SI MOVEMENT
																	
***********************************************************************************************************************************************************************************/
public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon) 
{
	if (!IsBotInfected(client) || !IsPlayerAlive(client))
		return Plugin_Continue;

	if(!IsPinningASurvivor(client))
	{
		if(IsShoveControlCooldownActive(client))
		{
			buttons &= ~IN_ATTACK;
			return Plugin_Changed;
		}

		switch(GetInfectedClass(client)) 
		{
			case L4D2Infected_Hunter:
			{
				Hunter_OnPlayerRunCmd2(client, buttons, impulse, vel, angles, weapon);
				Hunter_OnPlayerRunCmd(client, buttons, impulse, vel, angles, weapon);
			}
			case L4D2Infected_Jockey:
			{
				Jockey_OnPlayerRunCmd(client, buttons, impulse, vel, angles, weapon);
			}
			case L4D2Infected_Tank:
			{
				return Tank_OnPlayerRunCmd(client, buttons);
			}
			default :
			{
				
			}
		}
	}
	return Plugin_Continue;
}

/***********************************************************************************************************************************************************************************

																		EVENT HOOKS

***********************************************************************************************************************************************************************************/
public Action InitialiseSpecialInfected(Event event, const char[] name, bool dontBroadcast) 
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	g_fShoveControlCooldownEnd[client] = 0.0;
	if(IsAiHunter(client)) 
	{
		g_bHasQueuedLunge[client] = false;
	}
	return Plugin_Continue;
}

public Action OnAbilityUse(Event event, const char[] name, bool dontBroadcast) 
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if(IsAiHunter(client)) 
	{
		static char sAbilityName[32];
		sAbilityName[0] = 0;
		event.GetString("ability", sAbilityName, sizeof(sAbilityName));
		//if(strcmp(sAbilityName, "ability_charge") == 0) 
			//Charger_OnCharge(client);
		if (strcmp(sAbilityName, "ability_lunge") == 0 && !IsShoveControlCooldownActive(client))
			Hunter_OnPounce(client);
	}
	return Plugin_Continue;
}

public Action L4D_OnShovedBySurvivor(int client, int victim, const float vecDir[3])
{
	if(IsAiHunter(victim) && GetEntPropEnt(victim, Prop_Send, "m_pounceVictim") <= 0 && !(GetEntityFlags(victim) & FL_ONGROUND))
		return Plugin_Handled;
	return Plugin_Continue;
}

public void L4D_OnShovedBySurvivor_Post(int client, int victim, const float vecDir[3])
{
	if(IsAiHunter(victim) || IsAiJockey(victim))
		StartShoveControlCooldown(victim);
}

public Action L4D_ActivateAbility_Hunter(int client, int ability)
{
	if(IsAiHunter(client) && IsShoveControlCooldownActive(client))
		return Plugin_Handled;
	return Plugin_Continue;
}

public Action L4D2_ActivateAbility_Jockey(int client, int ability)
{
	if(IsAiJockey(client) && IsShoveControlCooldownActive(client))
		return Plugin_Handled;
	return Plugin_Continue;
}

public Action L4D2_OnChooseVictim(int specialInfected, int &curTarget)
{
	if(!IsBotInfected(specialInfected) || IsPinningASurvivor(specialInfected))
		return Plugin_Continue;

	switch(GetInfectedClass(specialInfected))
	{
		case L4D2Infected_Smoker, L4D2Infected_Jockey:
		{
			// 当前目标已经被别的特感控住，换一个没被控的，别叠控
			if(!IsSurvivor(curTarget) || !IsPlayerAlive(curTarget) || !IsPinned(curTarget))
				return Plugin_Continue;
		}
		case L4D2Infected_Hunter:
		{
			// Hunter：目标被控（Charger 扛/捶、舌头拉）或已倒地/挂边都要换，
			// 否则它会把视线一直锁在那人身上，突袭方向朝过去，落地才被拦掉
			if(!IsSurvivor(curTarget) || !IsPlayerAlive(curTarget)
				|| (!IsPinned(curTarget) && !IsDownedSurvivor(curTarget)))
				return Plugin_Continue;
		}
		case L4D2Infected_Tank:
		{
			// Tank 不再把倒地 / 挂边的生还者当追击目标：
			// 否则它会站在倒地的人旁边反复丢石，石头就"锁"到倒地生还者身上
			if(g_hTankSkipDownedTarget == null || !g_hTankSkipDownedTarget.BoolValue)
				return Plugin_Continue;
			if(!IsSurvivor(curTarget) || !IsPlayerAlive(curTarget) || !IsDownedSurvivor(curTarget))
				return Plugin_Continue;
		}
		default:
			return Plugin_Continue;
	}

	float origin[3];
	GetClientAbsOrigin(specialInfected, origin);
	int newTarget = GetClosestSurvivor(origin);
	if(newTarget == -1)
		return Plugin_Handled;

	curTarget = newTarget;
	return Plugin_Changed;
}

public Action L4D_OnPouncedOnSurvivor(int victim, int attacker)
{
	if(IsBotInfected(attacker) && IsPinnedByOtherInfected(victim, attacker))
	{
		ResetBlockedInfectedAbility(attacker);
		return Plugin_Handled;
	}
	if(IsAiHunter(attacker) && IsShoveControlCooldownActive(attacker))
	{
		ResetBlockedInfectedAbility(attacker);
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

public Action L4D_OnGrabWithTongue(int victim, int attacker)
{
	if(IsBotInfected(attacker) && IsPinnedByOtherInfected(victim, attacker))
	{
		ResetBlockedInfectedAbility(attacker);
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

public Action L4D2_OnJockeyRide(int victim, int attacker)
{
	if(IsBotInfected(attacker) && IsPinnedByOtherInfected(victim, attacker))
	{
		ResetBlockedInfectedAbility(attacker);
		return Plugin_Handled;
	}
	if(IsAiJockey(attacker) && IsShoveControlCooldownActive(attacker))
	{
		ResetBlockedInfectedAbility(attacker);
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

bool IsShoveControlCooldownActive(int client)
{
	return GetGameTime() < g_fShoveControlCooldownEnd[client];
}

void StartShoveControlCooldown(int client)
{
	g_fShoveControlCooldownEnd[client] = GetGameTime() + g_hShoveControlCooldown.FloatValue;
}

/***********************************************************************************************************************************************************************************

																	TRACKING SURVIVORS' AIM

***********************************************************************************************************************************************************************************/



bool IsTargetWatchingAttacker(int attacker, int offsetThreshold) 
{
	static bool isWatching;
	isWatching = true;
	if(IsBotInfected(attacker) && IsPlayerAlive(attacker)) 
	{
		int target = GetClientAimTarget(attacker);
		if(IsSurvivor(target) && IsPlayerAlive(target)) 
		{
			int aimOffset = RoundToNearest(GetPlayerAimOffset(target, attacker));
			if(aimOffset <= offsetThreshold) 
				isWatching = true;
			else 
				isWatching = false;
		} 
	}	
	return isWatching;
}


float GetPlayerAimOffset(int attacker, int target) 
{
	if(!IsClientInGame(attacker) || !IsPlayerAlive(attacker))
		ThrowError("Client is not Alive."); 
	if(!IsClientInGame(target) || !IsPlayerAlive(target))
		ThrowError("Target is not Alive.");
		
	static float attackerPos[3], targetPos[3];
	static float aimVector[3], directVector[3];

	// Get the unit vector representing the attacker's aim
	GetClientEyeAngles(attacker, aimVector);
	aimVector[0] = aimVector[2] = 0.0; // Restrict pitch and roll, consider yaw only (angles on horizontal plane)
	GetAngleVectors(aimVector, aimVector, NULL_VECTOR, NULL_VECTOR); // extract the forward vector[3]
	NormalizeVector(aimVector, aimVector); // convert into unit vector
	
	// Get the unit vector representing the vector between target and attacker
	GetClientAbsOrigin(target, targetPos); 
	GetClientAbsOrigin(attacker, attackerPos);
	attackerPos[2] = targetPos[2] = 0.0; // Restrict to XY coordinates
	MakeVectorFromPoints(attackerPos, targetPos, directVector);
	NormalizeVector(directVector, directVector);
	
	// Calculate the angle between the two unit vectors
	return RadToDeg(ArcCosine(GetVectorDotProduct(aimVector, directVector)));
}

float NearestUnpinnedSurvivorDistance(int client)
{
	float self[3], target[3], delta[3];
	GetClientAbsOrigin(client, self);
	float nearest = 999999.0;

	for(int i = 1; i <= MaxClients; i++)
	{
		if(IsSurvivor(i) && IsPlayerAlive(i) && !IsPinned(i) && !IsDownedSurvivor(i))
		{
			GetClientAbsOrigin(i, target);
			SubtractVectors(self, target, delta);
			float distance = GetVectorLength(delta, true);
			if(distance < nearest)
				nearest = distance;
		}
	}
	return nearest == 999999.0 ? nearest : SquareRoot(nearest);
}

void ResetBlockedInfectedAbility(int attacker)
{
	ResetInfectedAbility(attacker, 0.0);
	RequestFrame(ResetBlockedInfectedAbilityNextFrame, GetClientUserId(attacker));
}

void ResetBlockedInfectedAbilityNextFrame(int userid)
{
	int attacker = GetClientOfUserId(userid);
	if(IsBotInfected(attacker) && IsPlayerAlive(attacker))
		ResetInfectedAbility(attacker, 0.0);
}

bool IsPinnedByOtherInfected(int victim, int attacker)
{
	if(!IsSurvivor(victim))
		return false;

	int infected = GetEntPropEnt(victim, Prop_Send, "m_pummelAttacker");
	if(infected > 0 && infected != attacker)
		return true;
	infected = GetEntPropEnt(victim, Prop_Send, "m_carryAttacker");
	if(infected > 0 && infected != attacker)
		return true;
	infected = GetEntPropEnt(victim, Prop_Send, "m_pounceAttacker");
	if(infected > 0 && infected != attacker)
		return true;
	infected = GetEntPropEnt(victim, Prop_Send, "m_jockeyAttacker");
	if(infected > 0 && infected != attacker)
		return true;
	infected = GetEntPropEnt(victim, Prop_Send, "m_tongueOwner");
	if(infected > 0 && infected != attacker)
		return true;
	return false;
}

bool IsPinningASurvivor(int client) 
{
	bool isPinning = false;
	if( IsBotInfected(client) && IsPlayerAlive(client) ) 
	{
		if( GetEntPropEnt(client, Prop_Send, "m_tongueVictim") > 0 ) isPinning = true; // smoker
		if( GetEntPropEnt(client, Prop_Send, "m_pounceVictim") > 0 ) isPinning = true; // hunter
		if( GetEntPropEnt(client, Prop_Send, "m_carryVictim") > 0 ) isPinning = true; // charger carrying
		if( GetEntPropEnt(client, Prop_Send, "m_pummelVictim") > 0 ) isPinning = true; // charger pounding
		if( GetEntPropEnt(client, Prop_Send, "m_jockeyVictim") > 0 ) isPinning = true; // jockey
	}
	return isPinning;
}

/***********************************************************************************************************************************************************************************

																	TANK ROCK AIM

	投石瞄准：石头离手时用抛物线解算改写初速度，让 AI Tank 的石头飞向生还者胸口。
	- 目标：可视、活着、没倒地、没挂边、没被控；优先 [min_dist, max_dist] 内最近的一个，没有就放开距离限制
	- 逐级放宽：区间内可视 → 可视 → 任意距离（隔墙也算）→ 连被控的也算
	- 倒地 / 挂边的生还者永远不当靶子：一个能打的都没有时走兜底，让石头从他们头顶飞过去
	- 仰角：按 z_tank_throw_force 与 sv_gravity * 石头 m_flGravity 解低抛解
	- 提前量：用解出的水平速度反推飞行时间，预测目标位置后再解一次仰角
	调用点：modules/AI_Tank.sp 的 L4D_TankRock_OnRelease

***********************************************************************************************************************************************************************************/

#define TANK_ROCK_CHEST_HEIGHT      52.0
#define TANK_ROCK_DEFAULT_FORCE     800.0
#define TANK_ROCK_DEFAULT_GRAVITY   800.0
#define TANK_ROCK_SAFE_MISS_EXTRA   600.0

// 水平距离，忽略 Z 轴
float TankRock_Distance2D(const float from[3], const float to[3])
{
	float delta[3];
	SubtractVectors(to, from, delta);
	delta[2] = 0.0;
	return GetVectorLength(delta);
}

// 石头能砸的目标：活着、没倒地、没挂边（被控住的仍然算，本来就好打）
bool TankRock_CanHit(int survivor)
{
	if (!IsSurvivor(survivor) || !IsPlayerAlive(survivor))
		return false;
	return !IsDownedSurvivor(survivor);
}

// 优先打的目标：活着、没倒地、没挂边、没被控
bool TankRock_IsValidTarget(int survivor)
{
	return TankRock_CanHit(survivor) && !IsPinned(survivor);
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
// ignoreVisibility=true 时不要求直视（兜底用，宁可隔墙丢也别丢给倒地的人）
// allowPinned=true 时把被控住的生还者也纳入（最后一档，别白白浪费石头）
int TankRock_SelectTarget(int tank, bool limitDistance, bool ignoreVisibility = false, bool allowPinned = false)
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
		if (allowPinned ? !TankRock_CanHit(survivor) : !TankRock_IsValidTarget(survivor))
			continue;
		if (!ignoreVisibility && !TankRock_IsVisible(tank, survivor))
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
stock void RockAimDebug(const char[] fmt, any ...)
{
	if (g_hTankRockAimDebug == null || !g_hTankRockAimDebug.BoolValue)
		return;

	char buffer[256];
	VFormat(buffer, sizeof(buffer), fmt, 2);
	PrintToServer("[AI_Tank][rock] %s", buffer);
}

// 兜底：附近一个能打的站立目标都没有（只剩倒地/挂边），石头也不能砸到他们身上。
// 做法是朝最近的那个、再往他们身后多飞一段，让石头从头顶过去、落在身后。
Action TankRock_SafeMiss(const float launch[3], float throwSpeed, float gravity, float vecVel[3])
{
	int avoid = -1;
	float avoidDist = 0.0;
	float origin[3];

	for (int survivor = 1; survivor <= MaxClients; survivor++)
	{
		if (!IsSurvivor(survivor) || !IsPlayerAlive(survivor))
			continue;
		GetClientAbsOrigin(survivor, origin);
		float dist = TankRock_Distance2D(launch, origin);
		if (avoid == -1 || dist < avoidDist)
		{
			avoid = survivor;
			avoidDist = dist;
		}
	}

	if (avoid == -1)
		return Plugin_Continue;

	float over[3], dir[3];
	GetClientAbsOrigin(avoid, over);
	over[2] += TANK_ROCK_CHEST_HEIGHT;

	MakeVectorFromPoints(launch, over, dir);
	dir[2] = 0.0;
	if (NormalizeVector(dir, dir) <= 0.0)
		return Plugin_Continue;

	for (int axis = 0; axis < 2; axis++)
		over[axis] += dir[axis] * TANK_ROCK_SAFE_MISS_EXTRA;

	float pitch;
	if (!TankRock_SolvePitch(launch, over, throwSpeed, gravity, pitch))
		pitch = 45.0;

	float aimAngles[3], direction[3];
	aimAngles[0] = -pitch;
	aimAngles[1] = RadToDeg(ArcTangent2(over[1] - launch[1], over[0] - launch[0]));
	aimAngles[2] = 0.0;
	GetAngleVectors(aimAngles, direction, NULL_VECTOR, NULL_VECTOR);
	NormalizeVector(direction, direction);
	ScaleVector(direction, throwSpeed);
	vecVel = direction;

	RockAimDebug("兜底：没有可打的站立目标，从#%d 上空飞过（距离=%.0f 仰角=%.1f）", avoid, avoidDist, pitch);
	return Plugin_Changed;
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

	// 目标逐级放宽：区间内可视 → 可视 → 可见但被控住 → 隔墙也打 → 隔墙+被控
	// 倒地 / 挂边的生还者永远不在候选里，实在没人可打就走兜底，别把石头砸到倒地的人身上
	int aimTarget = TankRock_SelectTarget(tank, true);
	if (aimTarget <= 0)
		aimTarget = TankRock_SelectTarget(tank, false);
	if (aimTarget <= 0)
		aimTarget = TankRock_SelectTarget(tank, false, false, true);
	if (aimTarget <= 0)
		aimTarget = TankRock_SelectTarget(tank, false, true);
	if (aimTarget <= 0)
		aimTarget = TankRock_SelectTarget(tank, false, true, true);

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

	// 出手点：vecPos 按文档就是石头位置，直接信它；
	// 只有它明显无效（零向量）时才退回石头实体自己的坐标
	float launch[3], rockPos[3];
	launch = vecPos;
	GetEntPropVector(rock, Prop_Send, "m_vecOrigin", rockPos);
	if (GetVectorLength(launch) < 1.0 && GetVectorLength(rockPos) > 1.0)
		launch = rockPos;

	// 一个能打的站立目标都没有：石头别往倒地/挂边的人身上砸，从他们头上飞过去
	if (aimTarget <= 0)
		return TankRock_SafeMiss(launch, throwSpeed, gravity, vecVel);

	// 命中点取 origin → eye 的 72% 处（约胸口），蹲下、站台阶上都能跟着变
	float origin[3], eye[3], targetPos[3], targetVelocity[3];
	GetClientAbsOrigin(aimTarget, origin);
	GetClientEyePosition(aimTarget, eye);
	for (int axis = 0; axis < 3; axis++)
		targetPos[axis] = origin[axis] + (eye[axis] - origin[axis]) * 0.72;
	GetEntPropVector(aimTarget, Prop_Data, "m_vecAbsVelocity", targetVelocity);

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