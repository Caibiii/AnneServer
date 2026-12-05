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

int GetClosestSurvivor(float pos[3], int excludeSurvivor = -1)
{
	int closest = -1;
	float closestDistance = -1.0;
	float targetPos[3], delta[3];

	for (int client = 1; client <= MaxClients; client++)
	{
		if (client == excludeSurvivor || !IsSurvivor(client) || !IsPlayerAlive(client) || IsPinned(client))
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
	g_hAssaultReminderInterval = CreateConVar( "ai_assault_reminder_interval", "0.1", "Frequency(sec) at which the 'nb_assault' command is fired to make SI attack" );
	g_hShoveControlCooldown = CreateConVar("ai_si_shove_cooldown", "1.5", "Time after a shove before a Hunter or Jockey can pin a survivor again", FCVAR_NOTIFY, true, 0.0);
	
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
		case L4D2Infected_Smoker, L4D2Infected_Hunter, L4D2Infected_Jockey:
		{
		}
		default:
			return Plugin_Continue;
	}

	if(!IsSurvivor(curTarget) || !IsPlayerAlive(curTarget) || !IsPinned(curTarget))
		return Plugin_Continue;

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
		if(IsSurvivor(i) && IsPlayerAlive(i) && !IsPinned(i))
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