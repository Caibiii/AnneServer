#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <collisionhook>

#define PLUGIN_VERSION "1.0"

public Plugin myinfo =
{
	name = "[L4D & 2] SI No Collision (Phys)",
	author = "Forgetest",
	description = "Physical-only build: remove vphysics collision between special infected, no trace hook.",
	version = PLUGIN_VERSION,
	url = "https://github.com/Target5150/MoYu_Server_Stupid_Plugins"
};

ConVar
	g_cvEnable,
	g_cvTank;

bool
	g_bEnable,
	g_bTank;

bool g_bInfected[MAXPLAYERS + 1];
bool g_bTankClient[MAXPLAYERS + 1];
int  g_iInfectedCount;

int g_iTankClass = 8;

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	switch (GetEngineVersion())
	{
		case Engine_Left4Dead: { g_iTankClass = 5; }
		case Engine_Left4Dead2: { g_iTankClass = 8; }
		default:
		{
			strcopy(error, err_max, "Plugin supports Left 4 Dead & 2 only.");
			return APLRes_SilentFailure;
		}
	}
	return APLRes_Success;
}

public void OnPluginStart()
{
	g_cvEnable = CreateConVar("si_nocollision_enable",
							"1",
							"Whether special infected ignore each other on vphysics.\n"
						...	"0 = Disabled, 1 = Enabled",
							FCVAR_NONE, true, 0.0, true, 1.0);
	g_cvTank = CreateConVar("si_nocollision_include_tank",
							"0",
							"Whether Tank takes part in the no-collision rule.\n"
						...	"0 = Tank keeps colliding with infected, 1 = Tank ignores infected too",
							FCVAR_NONE, true, 0.0, true, 1.0);

	AutoExecConfig(true, "l4d_si_no_collision_phys");

	g_cvEnable.AddChangeHook(OnCvarChanged);
	g_cvTank.AddChangeHook(OnCvarChanged);

	HookEvent("player_spawn", Event_Refresh, EventHookMode_PostNoCopy);
	HookEvent("player_team", Event_Refresh, EventHookMode_PostNoCopy);

	for (int i = 1; i <= MaxClients; ++i)
	{
		if (IsClientInGame(i))
			RefreshClient(i);
	}

	CacheCvars();
}

void OnCvarChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
	CacheCvars();
}

void CacheCvars()
{
	g_bEnable = g_cvEnable.BoolValue;
	g_bTank = g_cvTank.BoolValue;
}

void Event_Refresh(Event event, const char[] name, bool dontBroadcast)
{
	for (int i = 1; i <= MaxClients; ++i)
	{
		if (IsClientInGame(i))
			RefreshClient(i);
	}
}

public void OnClientPutInServer(int client)
{
	g_bInfected[client] = false;
	g_bTankClient[client] = false;
}

public void OnClientDisconnect(int client)
{
	if (g_bInfected[client])
	{
		g_bInfected[client] = false;
		--g_iInfectedCount;
	}
	g_bTankClient[client] = false;
}

void RefreshClient(int client)
{
	bool bWasInfected = g_bInfected[client];
	bool bIsInfected = GetClientTeam(client) == 3;

	if (bIsInfected != bWasInfected)
	{
		g_iInfectedCount += bIsInfected ? 1 : -1;
		g_bInfected[client] = bIsInfected;
	}

	g_bTankClient[client] = bIsInfected
		&& GetEntProp(client, Prop_Send, "m_zombieClass") == g_iTankClass;
}

// vphysics collision between entities (push / bodyblock)
public Action CH_ShouldCollide(int ent1, int ent2, bool &result)
{
	if (!g_bEnable || g_iInfectedCount < 2)
		return Plugin_Continue;

	if (ent1 < 1 || ent1 > MaxClients || !g_bInfected[ent1])
		return Plugin_Continue;

	if (ent2 < 1 || ent2 > MaxClients || !g_bInfected[ent2])
		return Plugin_Continue;

	if (!g_bTank && (g_bTankClient[ent1] || g_bTankClient[ent2]))
		return Plugin_Continue;

	result = false;
	return Plugin_Handled;
}
