/*
	SourcePawn is Copyright (C) 2006-2008 AlliedModders LLC.  All rights reserved.
	SourceMod is Copyright (C) 2006-2008 AlliedModders LLC.  All rights reserved.
	Pawn and SMALL is Copyright (C) 2002-2004 ITB CompuPhase.  All rights reserved.
	Source is Copyright (C) Valve Corporation.  All rights reserved.
	All trademarks are property of their respective owners.

	This program is free software: you can redistribute it and/or modify it
	under the terms of the GNU General Public License as published by the
	Free Software Foundation, either version 3 of the License, or
	(at your option) any later version.

	This program is distributed in the hope that it will be useful,
	but WITHOUT ANY WARRANTY; without even the implied warranty of
	MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
	GNU General Public License for more details.

	You should have received a copy of the GNU General Public License along
	with this program.  If not, see <http://www.gnu.org/licenses/>.
*/

#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <left4dhooks>
#include <colors>

#define CONTROL_DAMAGE 10.0
#define L4D2Team_Survivor 2
#define L4D2Team_Infected 3
#define L4D2Infected_Smoker 1
#define L4D2Infected_Hunter 3
#define L4D2Infected_Jockey 5
#define L4D2Infected_Charger 6

stock const char L4D2_InfectedNames[10][] =
{
	"Common", "Smoker", "Boomer", "Hunter", "Spitter",
	"Jockey", "Charger", "Witch", "Tank", "Survivor"
};

bool g_bControlPending[MAXPLAYERS + 1];
bool g_bApplyingControlDamage[MAXPLAYERS + 1];
int g_iPendingVictim[MAXPLAYERS + 1];

public Plugin myinfo =
{
	name = "1v1_getup_skipped",
	author = "红豆、Caibiii",
	description = "单人模式快速起身、拦截特感控制效果",
	version = "1.3",
	url = "https://github.com/Caibiii/AnneServer"
};

public void OnPluginStart()
{
	for (int client = 1; client <= MaxClients; client++)
	{
		if (IsClientInGame(client))
		{
			HookClient(client);
		}
	}
}

public Action L4D_OnPouncedOnSurvivor(int victim, int attacker)
{
	return BlockImmediateControl(victim, attacker);
}

public Action L4D2_OnJockeyRide(int victim, int attacker)
{
	return BlockImmediateControl(victim, attacker);
}

public Action L4D_OnGrabWithTongue(int victim, int attacker)
{
	if (!IsValidControl(victim, attacker) || g_bControlPending[attacker])
	{
		return Plugin_Continue;
	}

	SetControlPending(victim, attacker);
	DataPack pack = new DataPack();
	pack.WriteCell(GetClientUserId(victim));
	pack.WriteCell(GetClientUserId(attacker));
	CreateTimer(1.0, Timer_SmokerControl, pack, TIMER_FLAG_NO_MAPCHANGE | TIMER_DATA_HNDL_CLOSE);
	return Plugin_Continue;
}

public Action L4D2_OnStartCarryingVictim(int victim, int attacker)
{
	if (IsValidControl(victim, attacker))
	{
		SetControlPending(victim, attacker);
	}
	return Plugin_Continue;
}

public void L4D2_OnStartCarryingVictim_Post(int victim, int attacker)
{
	if (IsValidControl(victim, attacker)
		&& (GetEntPropEnt(victim, Prop_Send, "m_carryAttacker") == attacker
			|| GetEntPropEnt(attacker, Prop_Send, "m_carryVictim") == victim))
	{
		ApplyControlDamage(victim, attacker);
	}
	ClearControlPending(attacker);
}

public void L4D2_OnStartCarryingVictim_PostHandled(int victim, int attacker)
{
	ClearControlPending(attacker);
}

Action BlockImmediateControl(int victim, int attacker)
{
	if (!IsValidControl(victim, attacker))
	{
		return Plugin_Continue;
	}

	ApplyControlDamage(victim, attacker);
	return Plugin_Handled;
}

Action Timer_SmokerControl(Handle timer, DataPack pack)
{
	pack.Reset();
	int victim = GetClientOfUserId(pack.ReadCell());
	int attacker = GetClientOfUserId(pack.ReadCell());
	if (attacker > 0)
	{
		ClearControlPending(attacker);
	}

	if (IsValidControl(victim, attacker)
		&& (GetEntPropEnt(victim, Prop_Send, "m_tongueOwner") == attacker
			|| GetEntPropEnt(attacker, Prop_Send, "m_tongueVictim") == victim))
	{
		ApplyControlDamage(victim, attacker);
	}
	return Plugin_Stop;
}

void SetControlPending(int victim, int attacker)
{
	g_bControlPending[attacker] = true;
	g_iPendingVictim[attacker] = GetClientUserId(victim);
}

void ClearControlPending(int attacker)
{
	if (attacker < 1 || attacker > MaxClients)
	{
		return;
	}
	g_bControlPending[attacker] = false;
	g_iPendingVictim[attacker] = 0;
}

void ApplyControlDamage(int victim, int attacker)
{
	if (g_bApplyingControlDamage[victim])
	{
		return;
	}

	g_bApplyingControlDamage[victim] = true;
	int newHealth = GetClientHealth(victim) - RoundToNearest(CONTROL_DAMAGE);
	if (newHealth > 0)
	{
		SetEntProp(victim, Prop_Send, "m_iHealth", newHealth);
	}
	else
	{
		int takeDamage = GetEntProp(victim, Prop_Data, "m_takedamage");
		SetEntProp(victim, Prop_Data, "m_takedamage", 2);
		SDKHooks_TakeDamage(victim, attacker, attacker, CONTROL_DAMAGE, DMG_GENERIC);
		SetEntProp(victim, Prop_Data, "m_takedamage", takeDamage);
	}
	g_bApplyingControlDamage[victim] = false;

	ExecuteAttacker(attacker);
}

void ExecuteAttacker(int attacker)
{
	if (!IsClientAndInGame(attacker) || GetClientTeam(attacker) != L4D2Team_Infected || !IsPlayerAlive(attacker))
	{
		return;
	}

	int zclass = GetEntProp(attacker, Prop_Send, "m_zombieClass");
	if (zclass != L4D2Infected_Smoker && zclass != L4D2Infected_Hunter
		&& zclass != L4D2Infected_Jockey && zclass != L4D2Infected_Charger)
	{
		return;
	}

	CPrintToChatAll("[{olive}Anne{default}] {green}%s{default} had {olive}%d{default} health remaining!",
		L4D2_InfectedNames[zclass], GetClientHealth(attacker));
	ForcePlayerSuicide(attacker);
}

public Action OnTakeDamage(int victim, int &attacker, int &inflictor, float &damage, int &damagetype)
{
	if (g_bApplyingControlDamage[victim])
	{
		return Plugin_Continue;
	}
	if (!IsClientAndInGame(victim) || GetClientTeam(victim) != L4D2Team_Survivor
		|| !IsClientAndInGame(attacker) || GetClientTeam(attacker) != L4D2Team_Infected)
	{
		return Plugin_Continue;
	}

	int zclass = GetEntProp(attacker, Prop_Send, "m_zombieClass");
	switch (zclass)
	{
		case L4D2Infected_Smoker:
		{
			if (IsPendingControlVictim(victim, attacker)
				|| GetEntPropEnt(victim, Prop_Send, "m_tongueOwner") == attacker)
			{
				return Plugin_Handled;
			}
		}
		case L4D2Infected_Hunter:
		{
			if (GetEntPropEnt(victim, Prop_Send, "m_pounceAttacker") == attacker)
			{
				return Plugin_Handled;
			}
		}
		case L4D2Infected_Jockey:
		{
			if (GetEntPropEnt(victim, Prop_Send, "m_jockeyAttacker") == attacker)
			{
				return Plugin_Handled;
			}
		}
		case L4D2Infected_Charger:
		{
			if (IsPendingControlVictim(victim, attacker)
				|| GetEntPropEnt(victim, Prop_Send, "m_carryAttacker") == attacker
				|| GetEntPropEnt(victim, Prop_Send, "m_pummelAttacker") == attacker)
			{
				return Plugin_Handled;
			}
		}
	}
	return Plugin_Continue;
}

bool IsPendingControlVictim(int victim, int attacker)
{
	return g_bControlPending[attacker] && g_iPendingVictim[attacker] == GetClientUserId(victim);
}

bool IsValidControl(int victim, int attacker)
{
	return IsClientAndInGame(victim) && GetClientTeam(victim) == L4D2Team_Survivor && IsPlayerAlive(victim)
		&& IsClientAndInGame(attacker) && GetClientTeam(attacker) == L4D2Team_Infected && IsPlayerAlive(attacker);
}

public void OnClientPutInServer(int client)
{
	HookClient(client);
}

void HookClient(int client)
{
	SDKHook(client, SDKHook_OnTakeDamage, OnTakeDamage);
	SDKHook(client, SDKHook_PostThinkPost, CancelGetup);
}

public void OnClientDisconnect(int client)
{
	ClearControlPending(client);
	g_bApplyingControlDamage[client] = false;

	int userid = GetClientUserId(client);
	for (int attacker = 1; attacker <= MaxClients; attacker++)
	{
		if (g_bControlPending[attacker] && g_iPendingVictim[attacker] == userid)
		{
			ClearControlPending(attacker);
		}
	}
}

public void OnMapEnd()
{
	for (int client = 1; client <= MaxClients; client++)
	{
		ClearControlPending(client);
		g_bApplyingControlDamage[client] = false;
	}
}

public Action CancelGetup(int client)
{
	if (IsClientAndInGame(client) && GetClientTeam(client) == L4D2Team_Survivor)
	{
		SetEntPropFloat(client, Prop_Send, "m_flCycle", 9999.9, 0);
	}
	return Plugin_Continue;
}

stock bool IsClientAndInGame(int iClient)
{
	return (iClient > 0 && iClient <= MaxClients && IsClientInGame(iClient));
}
