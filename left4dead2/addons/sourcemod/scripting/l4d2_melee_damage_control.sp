/* @A1m`:
 * Original code from the game, function 'CTerrorMeleeWeapon::GetDamageForVictim':
 * Rewritten to sourcepawn for example :D
 * In fact, there is no problem with melee damage, the damage depends on where you hit the hitbox (head, leg or body). This plugin removes it.
 * 
 * 	float fResult = 175.0;
 * 	int iZclass = GetEntProp(iVictim, Prop_Send, "m_zombieClass", 4);
 * 	switch (iZclass)
 * 	{
 * 		case L4D2Infected_Common:
 * 		case L4D2Infected_Smoker:
 * 		case L4D2Infected_Boomer:
 * 		case L4D2Infected_Hunter:
 * 		case L4D2Infected_Spitter:
 * 		case L4D2Infected_Jockey:
 * 			fResult = GetEntProp(iVictim, Prop_Send, "m_iHealth");
 * 			break;
 * 		case L4D2Infected_Charger:
 * 			fResult = GetEntProp(client, Prop_Send, "m_iMaxHealth") * 0.64999998;
 * 			break;
 * 		case L4D2Infected_Witch:
 * 			fResult = GetEntProp(client, Prop_Send, "m_iMaxHealth") * 0.25;
 * 			break;
 * 		case L4D2Infected_Tank:
 * 			fResult = GetEntProp(client, Prop_Send, "m_iMaxHealth") * 0.050000001;
 * 			break;
 * 		default:
 * 			return CMeleeWeaponInfo->m_fDamage;
 * 	}
 * 	return fResult;
}*/

#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdkhooks>
#include <sdktools>
#include <left4dhooks>
#include <l4d2util_constants>

#define DEBUG 0

#define MAX_ENTITY_NAME 64
#define MAX_TANK_MELEE_DAMAGE 240.0

bool
	g_bMeleeDmgFixEnable = false,
	g_bLateLoad = false;

int g_iChargerLight[MAXPLAYERS + 1];
bool g_bChargerGlowing[MAXPLAYERS + 1];
int g_iGlowBackupType[MAXPLAYERS + 1];
int g_iGlowBackupRange[MAXPLAYERS + 1];
int g_iGlowBackupRangeMin[MAXPLAYERS + 1];
int g_iGlowBackupColor[MAXPLAYERS + 1];
bool g_bGlowBackupFlash[MAXPLAYERS + 1];

float
	g_fChargerMeleeDamage = -1.0,
	g_fTankMeleeDamage = -1.0;

ConVar
	g_hCvarMeleeDmgFix = null,
	g_hCvarMeleeDmgCharger = null,
	g_hCvarTankDmgMelee = null;

public Plugin myinfo =
{
	name = "L4D2 Melee Damage Fix&Control",
	description = "Fix melees weapons not applying correct damage values on infected. Allows manipulate melee damage on some infected.",
	author = "Visor, Sir, A1m`",
	version = "2.4",
	url = "https://github.com/SirPlease/L4D2-Competitive-Rework"
};

public APLRes AskPluginLoad2(Handle hMyself, bool bLate, char[] sError, int iErrMax)
{
	g_bLateLoad = bLate;
	
	return APLRes_Success;
}

public void OnPluginStart()
{
	LoadTranslations("l4d2_melee_damage_control.phrases");
	g_hCvarMeleeDmgFix = CreateConVar( \
		"l4d2_melee_damage_fix", \
		"1.0", \
		"Enable fix melees weapons not applying correct damage values on infected (damage no longer depends on hitgroup).", \
		_, true, 0.0, true, 1.0 \
	);
	
	g_hCvarTankDmgMelee = CreateConVar( \
		"l4d2_melee_damage_tank", \
		"240.0", \
		"Melee damage dealt to tank per swing (a zero or negative value disables this).", \
		_, false, 0.0, false, 0.0 \
	);
	
	g_hCvarMeleeDmgCharger = CreateConVar( \
		"l4d2_melee_damage_charger", \
		"-1.0", \
		"Melee damage dealt to сharger per swing (a zero or negative value disables this).", \
		_, false, 0.0, false, 0.0 \
	);
	
	CvarsToType();
	
	g_hCvarMeleeDmgFix.AddChangeHook(Cvars_Changed);
	g_hCvarTankDmgMelee.AddChangeHook(Cvars_Changed);
	g_hCvarMeleeDmgCharger.AddChangeHook(Cvars_Changed);
	
	HookEvent("player_hurt", Event_PlayerHurt);
	HookEvent("player_death", Event_PlayerDeath);
	HookEvent("player_spawn", Event_PlayerSpawn);
	
	if (g_bLateLoad) {
		for (int i = 1; i <= MaxClients; i++) {
			if (IsClientInGame(i)) {
				OnClientPutInServer(i);
			}
		}
	}
}

void Cvars_Changed(ConVar hConVar, const char[] sOldValue, const char[] sNewValue)
{
	CvarsToType();
}

void CvarsToType()
{
	g_bMeleeDmgFixEnable = g_hCvarMeleeDmgFix.BoolValue;
	g_fChargerMeleeDamage = g_hCvarMeleeDmgCharger.FloatValue;
	g_fTankMeleeDamage = g_hCvarTankDmgMelee.FloatValue;
	
	for (int i = 1; i <= MaxClients; i++) {
		if (IsClientInGame(i)) {
			UpdateChargerMark(i);
		}
	}
}

public void OnPluginEnd()
{
	for (int i = 1; i <= MaxClients; i++) {
		RemoveChargerMark(i);
	}
}

public void OnClientPutInServer(int iClient)
{
	SDKHook(iClient, SDKHook_OnTakeDamage, Hook_OnTakeDamage);
	SDKHook(iClient, SDKHook_OnTakeDamageAlive, Hook_OnTakeDamageAlive);
}

public void OnClientDisconnect(int iClient)
{
	RemoveChargerMark(iClient);
	SDKUnhook(iClient, SDKHook_OnTakeDamage, Hook_OnTakeDamage);
	SDKUnhook(iClient, SDKHook_OnTakeDamageAlive, Hook_OnTakeDamageAlive);
}

void Event_PlayerHurt(Event hEvent, const char[] sName, bool bDontBroadcast)
{
	UpdateChargerMark(GetClientOfUserId(hEvent.GetInt("userid")));
}

void Event_PlayerDeath(Event hEvent, const char[] sName, bool bDontBroadcast)
{
	RemoveChargerMark(GetClientOfUserId(hEvent.GetInt("userid")));
}

void Event_PlayerSpawn(Event hEvent, const char[] sName, bool bDontBroadcast)
{
	UpdateChargerMark(GetClientOfUserId(hEvent.GetInt("userid")));
}

// 低血量 Charger 标记：优先用引擎 glow 画红色轮廓（与物品高亮同一套系统，可透墙描边），
// 玩家实体不支持 glow 的旧档再退回原来的 light_dynamic 红光，保证一定有可见提示。
void UpdateChargerMark(int iClient)
{
	if (iClient <= 0 || iClient > MaxClients || !IsClientInGame(iClient)) {
		return;
	}

	bool bLowHealthCharger = g_fChargerMeleeDamage > 0.0
		&& IsPlayerAlive(iClient)
		&& GetClientTeam(iClient) == L4D2Team_Infected
		&& GetEntProp(iClient, Prop_Send, "m_zombieClass", 4) == L4D2Infected_Charger
		&& GetClientHealth(iClient) < RoundToCeil(g_fChargerMeleeDamage);

	if (!bLowHealthCharger) {
		RemoveChargerMark(iClient);
		return;
	}

	if (g_bChargerGlowing[iClient] || IsValidEntRef(g_iChargerLight[iClient])) {
		return;
	}

	if (!ApplyChargerGlow(iClient)) {
		CreateChargerLight(iClient);
	}
}

// 给低血量 Charger 套上红色轮廓。先备份原始 glow 参数，移除时原样还原，
// 不会把游戏默认轮廓或其它轮廓插件的颜色一起清掉。
bool ApplyChargerGlow(int iClient)
{
	char sNetClass[128];
	GetEntityNetClass(iClient, sNetClass, sizeof(sNetClass));
	if (FindSendPropInfo(sNetClass, "m_iGlowType") < 1) {
		return false;
	}

	g_iGlowBackupType[iClient] = GetEntProp(iClient, Prop_Send, "m_iGlowType");
	g_iGlowBackupRange[iClient] = GetEntProp(iClient, Prop_Send, "m_nGlowRange");
	g_iGlowBackupRangeMin[iClient] = GetEntProp(iClient, Prop_Send, "m_nGlowRangeMin");
	g_iGlowBackupColor[iClient] = GetEntProp(iClient, Prop_Send, "m_glowColorOverride");
	g_bGlowBackupFlash[iClient] = view_as<bool>(GetEntProp(iClient, Prop_Send, "m_bFlashing"));

	// 轮廓参数：Constant = 常亮描边；range / minRange 传 0 表示不限距离；不闪烁。
	// 想收敛一点可以换成 L4D2Glow_OnLookAt（只在看向它时才描边）。
	int iColor[3] = {255, 0, 0};
	if (!L4D2_SetEntityGlow(iClient, L4D2Glow_Constant, 0, 0, iColor, false)) {
		return false;
	}

	g_bChargerGlowing[iClient] = true;
	return true;
}

// 旧档兜底：不支持 glow 时沿用原来的红色动态光。
void CreateChargerLight(int iClient)
{
	int iLight = CreateEntityByName("light_dynamic");
	if (iLight == -1) {
		return;
	}

	float fOrigin[3];
	GetClientAbsOrigin(iClient, fOrigin);
	fOrigin[2] += 50.0;

	DispatchKeyValue(iLight, "_light", "255 0 0 255");
	DispatchKeyValue(iLight, "brightness", "2");
	DispatchKeyValue(iLight, "distance", "180");
	DispatchKeyValue(iLight, "style", "0");
	TeleportEntity(iLight, fOrigin, NULL_VECTOR, NULL_VECTOR);
	DispatchSpawn(iLight);

	SetVariantString("!activator");
	AcceptEntityInput(iLight, "SetParent", iClient, iLight);
	AcceptEntityInput(iLight, "TurnOn");
	g_iChargerLight[iClient] = EntIndexToEntRef(iLight);
}

void RemoveChargerMark(int iClient)
{
	if (iClient <= 0 || iClient > MaxClients) {
		return;
	}

	if (g_bChargerGlowing[iClient]) {
		if (IsClientInGame(iClient)) {
			SetEntProp(iClient, Prop_Send, "m_iGlowType", g_iGlowBackupType[iClient]);
			SetEntProp(iClient, Prop_Send, "m_nGlowRange", g_iGlowBackupRange[iClient]);
			SetEntProp(iClient, Prop_Send, "m_nGlowRangeMin", g_iGlowBackupRangeMin[iClient]);
			SetEntProp(iClient, Prop_Send, "m_glowColorOverride", g_iGlowBackupColor[iClient]);
			SetEntProp(iClient, Prop_Send, "m_bFlashing", view_as<int>(g_bGlowBackupFlash[iClient]));
		}
		g_bChargerGlowing[iClient] = false;
	}

	if (IsValidEntRef(g_iChargerLight[iClient])) {
		AcceptEntityInput(EntRefToEntIndex(g_iChargerLight[iClient]), "Kill");
	}
	g_iChargerLight[iClient] = 0;
}

bool IsValidEntRef(int iEntRef)
{
	return (iEntRef != 0 && EntRefToEntIndex(iEntRef) != INVALID_ENT_REFERENCE);
}

Action Hook_OnTakeDamage(int iVictim, int &iAttacker, int &iInflictor, float &fDamage, int &iDamagetype)
{
	//DMG_SLOWBURN - works for all types of melee weapons
	if (!(iDamagetype & DMG_SLOWBURN)) {
		return Plugin_Continue;
	}
	
	if (fDamage <= 0.0 || !IsMelee(iInflictor)) {
		return Plugin_Continue;
	}
	
	if (!IsInfected(iVictim) || !IsSurvivor(iAttacker)) {
		return Plugin_Continue;
	}
	
	int iZclass = GetEntProp(iVictim, Prop_Send, "m_zombieClass", 4);
	if (iZclass <= L4D2Infected_Jockey) {
		if (g_bMeleeDmgFixEnable) {
		
			#if DEBUG
				float fHealth = float(GetClientHealth(iVictim));
				PrintToChatAll("%t", "L4D2MeleeDamageControl_MeleeDmgFixInfectedClass", \
										iVictim, iVictim, L4D2_InfectedNames[iZclass], iZclass, iAttacker, iAttacker, iInflictor, fDamage, iDamagetype, fHealth);
			#endif
			
			fDamage = float(GetClientHealth(iVictim));
			return Plugin_Changed;
		}
	} else if (iZclass == L4D2Infected_Charger) {
		if (g_fChargerMeleeDamage > 0.0) {
			float fHealth = float(GetClientHealth(iVictim));
			
			#if DEBUG
				float fNewDamage = (fHealth < g_fChargerMeleeDamage) ? fHealth : g_fChargerMeleeDamage;
				PrintToChatAll("%t", "L4D2MeleeDamageControl_MeleeDmgControlChargerAttacker", \
										iVictim, iVictim, iAttacker, iAttacker, iInflictor, fDamage, iDamagetype, fNewDamage);
			#endif
			
			// Take care of low health Chargers to prevent Overkill damage.
			fDamage = (fHealth < g_fChargerMeleeDamage) ? fHealth : g_fChargerMeleeDamage; // Deal requested Damage to Chargers.
			return Plugin_Changed;
		}
	} else if (iZclass == L4D2Infected_Tank) {
		if (g_fTankMeleeDamage > 0.0) {
			#if DEBUG
				float fNewDamage = g_fTankMeleeDamage / 0.75;
				PrintToChatAll("%t", "L4D2MeleeDamageControl_MeleeDmgControlTankAttacker", \
										iVictim, iVictim, iAttacker, iAttacker, iInflictor, fDamage, iDamagetype, fNewDamage);
			#endif
			
			// Compensate for the Tank's subsequent 0.75 melee damage multiplier.
			fDamage = g_fTankMeleeDamage / 0.75;
			return Plugin_Changed;
		}
	}
	
	return Plugin_Continue;
}

Action Hook_OnTakeDamageAlive(int iVictim, int &iAttacker, int &iInflictor, float &fDamage, int &iDamagetype)
{
	if (g_fTankMeleeDamage <= 0.0 || fDamage <= MAX_TANK_MELEE_DAMAGE) {
		return Plugin_Continue;
	}
	
	if (!(iDamagetype & DMG_SLOWBURN) || !IsMelee(iInflictor)) {
		return Plugin_Continue;
	}
	
	if (!IsInfected(iVictim) || !IsSurvivor(iAttacker)) {
		return Plugin_Continue;
	}
	
	if (GetEntProp(iVictim, Prop_Send, "m_zombieClass", 4) != L4D2Infected_Tank) {
		return Plugin_Continue;
	}
	
	fDamage = MAX_TANK_MELEE_DAMAGE;
	return Plugin_Changed;
}

bool IsMelee(int iEntity)
{
	if (iEntity > MaxClients && IsValidEntity(iEntity)) {
		char sClassName[MAX_ENTITY_NAME];
		GetEntityClassname(iEntity, sClassName, sizeof(sClassName));
		
		#if DEBUG
			PrintToChatAll("%t", "L4D2MeleeDamageControl_ClassName", sClassName, iEntity);
		#endif
		
		//weapon_ - 7
		return (strncmp(sClassName[7], "melee", 5, true) == 0);
	}
	
	return false;
}

bool IsSurvivor(int iClient)
{
	return (iClient > 0
		&& iClient <= MaxClients
		&& IsClientInGame(iClient)
		&& GetClientTeam(iClient) == L4D2Team_Survivor);
}

bool IsInfected(int iClient)
{
	return (iClient > 0
		&& iClient <= MaxClients
		&& IsClientInGame(iClient)
		&& GetClientTeam(iClient) == L4D2Team_Infected);
}
