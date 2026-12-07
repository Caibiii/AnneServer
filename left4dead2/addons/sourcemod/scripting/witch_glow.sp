#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <left4dhooks>

#define WITCH_GLOW_RANGE 3000
#define WITCH_GLOW_COLOR 0xFFFFFF

public Plugin myinfo = {
	name = "wicth_glow",
	author = "Caibiii",
	description = "女巫生成时加描边发光",
	version = "2026.12.05",
	url = "https://github.com/Caibiii/AnneServer"
};

public void OnPluginStart()
{
	HookEvent("witch_spawn", EventWitchSpawn);
	//HookEvent("witch_harasser_set", EventWitchHarasserSet);
}

public void EventWitchSpawn(Event event, const char[] name, bool dontBroadcast)
{
	int witch = GetEventInt(event, "witchid");
	if (witch <= 0 || !IsValidEntity(witch))
	{
		return;
	}

	char classname[32];
	GetEntityClassname(witch, classname, sizeof(classname));
	if (!StrEqual(classname, "witch", false))
	{
		return;
	}

	ApplyWitchGlow(witch);
}

void ApplyWitchGlow(int witch)
{
	SetEntProp(witch, Prop_Send, "m_iGlowType", 3);
	SetEntProp(witch, Prop_Send, "m_nGlowRange", WITCH_GLOW_RANGE);
	SetEntProp(witch, Prop_Send, "m_nGlowRangeMin", 0);
	SetEntProp(witch, Prop_Send, "m_glowColorOverride", WITCH_GLOW_COLOR);
	AcceptEntityInput(witch, "StartGlowing");
}

public Action L4D_OnGetScriptValueInt(const char[] key, int &retVal)
{
	if (StrEqual(key, "ProhibitBosses", false) || StrEqual(key, "DisallowThreatType", false))
	{
		retVal = 0;
		return Plugin_Handled;
	}

	return Plugin_Continue;
}
