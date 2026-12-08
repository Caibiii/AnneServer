/*
	SourcePawn is Copyright (C) 2006-2008 AlliedModders LLC.  All rights reserved.
	SourceMod is Copyright (C) 2006-2008 AlliedModders LLC.  All rights reserved.
	Pawn and SMALL is Copyright (C) 2002-2004 ITB CompuPhase, RIGHTS RESERVED.

	Source is Copyright (C) Valve Corporation. All rights reserved.
	All trademarks are property of their respective owners.

	This program is free software: you can redistribute it and/or modify
	it under the terms of the GNU General Public License as published by
	the Free Software Foundation, either version 3 of the License, or
	(at your option) any later version.

	This program is distributed in the hope that it will be useful,
	but WITHOUT ANY WARRANTY; without even the implied warranty of
	MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
	GNU General Public License for more details.

	You should have received a copy of the GNU General Public License
	along with this program.  If not, see <http://www.gnu.org/licenses/>.
*/

#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <left4dhooks>
#include <colors>

#define CONTROL_DAMAGE 10.0
#define WATCH_INTERVAL 0.25
#define KILL_VERIFY_DELAY 0.25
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

bool g_bControlPending[MAXPLAYERS + 1];			// 已收到控制事件，等待结算
bool g_bApplyingControlDamage[MAXPLAYERS + 1];	// 正在给该生还者扣血（防递归）
bool g_bControlResolved[MAXPLAYERS + 1];		// 本次控制已经结算过（防重复扣血/重复处死）
int g_iPendingVictim[MAXPLAYERS + 1];

public Plugin myinfo =
{
	name = "1v1_getup_skipped",
	author = "红豆、Caibiii",
	description = "单人模式快速起身、拦截特感控制效果",
	version = "1.4",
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

	// 兜底巡检：牛撞人后被处死不再依赖某个 forward/某个 netprop 是否及时同步
	CreateTimer(WATCH_INTERVAL, Timer_ControlWatch, 0, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public Action L4D_OnPouncedOnSurvivor(int victim, int attacker)
{
	if (!IsValidControl(victim, attacker))
	{
		return Plugin_Continue;
	}

	ResolveControl(victim, attacker);
	return Plugin_Handled;
}

public Action L4D2_OnJockeyRide(int victim, int attacker)
{
	if (!IsValidControl(victim, attacker))
	{
		return Plugin_Continue;
	}

	ResolveControl(victim, attacker);
	return Plugin_Handled;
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

// 注意：这里不再依赖 m_carryAttacker / m_carryVictim 是否当帧同步好。
// 前置 forward 已经证明“这只牛确实抓起了这个生还者”，直接结算即可，
// 否则属性没同步时会被跳过 —— 表现就是牛撞人后不处死、生还者还处于无敌。
public void L4D2_OnStartCarryingVictim_Post(int victim, int attacker)
{
	ClearControlPending(attacker);
	ResolveControl(victim, attacker);
}

public void L4D2_OnStartCarryingVictim_PostHandled(int victim, int attacker)
{
	// 搬运被别人拦掉了，说明这一下没能生效，不结算
	ClearControlPending(attacker);
}

public void L4D2_OnPummelVictim_Post(int attacker, int victim)
{
	ResolveControl(victim, attacker);
}

public void L4D2_OnSlammedSurvivor_Post(int victim, int attacker, bool bWallSlam, bool bDeadlyCharge)
{
	ResolveControl(victim, attacker);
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
		ResolveControl(victim, attacker);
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

// 结算一次控制：只扣一次血，并且保证特感一定被处死
void ResolveControl(int victim, int attacker)
{
	if (g_bControlResolved[attacker])
	{
		return;
	}
	if (!IsClientAndInGame(attacker) || GetClientTeam(attacker) != L4D2Team_Infected || !IsPlayerAlive(attacker))
	{
		return;
	}
	if (!IsClientAndInGame(victim) || GetClientTeam(victim) != L4D2Team_Survivor)
	{
		return;
	}

	g_bControlResolved[attacker] = true;
	ApplyControlDamage(victim, attacker);
}

void ApplyControlDamage(int victim, int attacker)
{
	if (!IsClientAndInGame(attacker) || GetClientTeam(attacker) != L4D2Team_Infected || attacker == victim)
	{
		return;
	}

	// 生还者可能已经被撞击打死，扣血可以跳过，但特感照死不误
	if (IsValidControl(victim, attacker) && !g_bApplyingControlDamage[victim])
	{
		g_bApplyingControlDamage[victim] = true;
		int newHealth = GetClientHealth(victim) - RoundToNearest(CONTROL_DAMAGE);
		if (newHealth > 0)
		{
			SetEntProp(victim, Prop_Send, "m_iHealth", newHealth);
		}
		else
		{
			// 被控制时生还者常被引擎置为不可伤，这里临时放开再补致命伤害
			int takeDamage = GetEntProp(victim, Prop_Data, "m_takedamage");
			SetEntProp(victim, Prop_Data, "m_takedamage", 2);
			SDKHooks_TakeDamage(victim, attacker, attacker, CONTROL_DAMAGE, DMG_GENERIC);
			if (IsClientAndInGame(victim))
			{
				SetEntProp(victim, Prop_Data, "m_takedamage", takeDamage);
			}
		}
		g_bApplyingControlDamage[victim] = false;
	}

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

	int userId = GetClientUserId(attacker);
	ForcePlayerSuicide(attacker);
	// 搬运/捶打状态下引擎有时会吞掉自杀，补一刀确保真的死
	CreateTimer(KILL_VERIFY_DELAY, Timer_VerifyAttackerDeath, userId, TIMER_FLAG_NO_MAPCHANGE);
}

Action Timer_VerifyAttackerDeath(Handle timer, int userId)
{
	int attacker = GetClientOfUserId(userId);
	if (attacker <= 0 || !IsClientAndInGame(attacker)
		|| GetClientTeam(attacker) != L4D2Team_Infected || !IsPlayerAlive(attacker))
	{
		return Plugin_Stop;
	}

	int zclass = GetEntProp(attacker, Prop_Send, "m_zombieClass");
	if (zclass != L4D2Infected_Smoker && zclass != L4D2Infected_Hunter
		&& zclass != L4D2Infected_Jockey && zclass != L4D2Infected_Charger)
	{
		return Plugin_Stop;
	}

	SetEntProp(attacker, Prop_Data, "m_takedamage", 2);
	SDKHooks_TakeDamage(attacker, 0, attacker, 99999.0, DMG_GENERIC);
	return Plugin_Stop;
}

// 巡检：牛正在搬运/捶打却没结算，就直接补结算；不再控制时清掉标记
Action Timer_ControlWatch(Handle timer)
{
	for (int attacker = 1; attacker <= MaxClients; attacker++)
	{
		if (!IsClientAndInGame(attacker) || GetClientTeam(attacker) != L4D2Team_Infected || !IsPlayerAlive(attacker))
		{
			g_bControlResolved[attacker] = false;
			continue;
		}

		int victim = FindDominatedVictim(attacker);
		if (victim <= 0)
		{
			g_bControlResolved[attacker] = false;
			continue;
		}

		if (!g_bControlResolved[attacker]
			&& GetEntProp(attacker, Prop_Send, "m_zombieClass") == L4D2Infected_Charger)
		{
			ResolveControl(victim, attacker);
		}
	}
	return Plugin_Continue;
}

int FindDominatedVictim(int attacker)
{
	int zclass = GetEntProp(attacker, Prop_Send, "m_zombieClass");
	int victim;

	switch (zclass)
	{
		case L4D2Infected_Smoker:
		{
			victim = ToValidSurvivor(GetEntPropEnt(attacker, Prop_Send, "m_tongueVictim"));
			if (victim > 0)
			{
				return victim;
			}
		}
		case L4D2Infected_Hunter:
		{
			victim = ToValidSurvivor(GetEntPropEnt(attacker, Prop_Send, "m_pounceVictim"));
			if (victim > 0)
			{
				return victim;
			}
		}
		case L4D2Infected_Jockey:
		{
			victim = ToValidSurvivor(GetEntPropEnt(attacker, Prop_Send, "m_jockeyVictim"));
			if (victim > 0)
			{
				return victim;
			}
		}
		case L4D2Infected_Charger:
		{
			victim = ToValidSurvivor(GetEntPropEnt(attacker, Prop_Send, "m_carryVictim"));
			if (victim > 0)
			{
				return victim;
			}

			victim = ToValidSurvivor(GetEntPropEnt(attacker, Prop_Send, "m_pummelVictim"));
			if (victim > 0)
			{
				return victim;
			}

			// 反向再查一遍：部分情况下只在生还者身上同步 m_carryAttacker / m_pummelAttacker
			for (int client = 1; client <= MaxClients; client++)
			{
				if (!IsValidSurvivorClient(client))
				{
					continue;
				}
				if (GetEntPropEnt(client, Prop_Send, "m_carryAttacker") == attacker
					|| GetEntPropEnt(client, Prop_Send, "m_pummelAttacker") == attacker)
				{
					return client;
				}
			}
		}
	}
	return 0;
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

bool IsValidSurvivorClient(int client)
{
	return IsClientAndInGame(client) && GetClientTeam(client) == L4D2Team_Survivor;
}

int ToValidSurvivor(int client)
{
	return IsValidSurvivorClient(client) ? client : 0;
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
	g_bControlResolved[client] = false;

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
		g_bControlResolved[client] = false;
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
