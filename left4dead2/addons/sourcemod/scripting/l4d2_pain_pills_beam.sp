#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

#define PLUGIN_VERSION "1.1.1"
#define MAXENTITIES 2048
#define WEPID_PAIN_PILLS 15
#define MODEL_HALO_SPRITE "sprites/light_glow02_add_noz.vmt"
#define MODEL_BEAM_SPRITE "sprites/glow_test02.vmt"

ConVar g_hEnabled;
ConVar g_hRandomColor;
ConVar g_hColor;
ConVar g_hLength;
ConVar g_hWidth;
ConVar g_hHdrScale;
ConVar g_hHalo;
ConVar g_hEdictLimit;

bool g_bEnabled;
bool g_bRoundEnding;
bool g_bEquipHooked[MAXPLAYERS + 1];
bool g_bUseHooked[MAXENTITIES + 1];
bool g_bPhysicsHooked[MAXENTITIES + 1];
int g_iHaloIndex = -1;
int g_iBeamRef[MAXENTITIES + 1] = { INVALID_ENT_REFERENCE, ... };
int g_iParentRef[MAXENTITIES + 1] = { INVALID_ENT_REFERENCE, ... };
int g_iRoundGeneration;
Handle g_hRetryTimer;

float g_vBeamAngles[3] = { 270.0, 0.0, 0.0 };

public Plugin myinfo =
{
	name = "[L4D2] Pain Pills Beam",
	author = "Mart, Anne",
	description = "Standalone random-color spotlights and through-wall halos for pain pills",
	version = PLUGIN_VERSION,
	url = "https://github.com/fantasylidong/CompetitiveWithAnne"
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	if (GetEngineVersion() != Engine_Left4Dead2)
	{
		strcopy(error, err_max, "This plugin only supports Left 4 Dead 2");
		return APLRes_SilentFailure;
	}
	return APLRes_Success;
}

public void OnPluginStart()
{
	CreateConVar("l4d2_pain_pills_beam_version", PLUGIN_VERSION, "Pain Pills Beam version", FCVAR_NOTIFY | FCVAR_DONTRECORD);
	g_hEnabled = CreateConVar("l4d2_pain_pills_beam_enable", "1", "Enable pain pill beams", FCVAR_NONE, true, 0.0, true, 1.0);
	g_hRandomColor = CreateConVar("l4d2_pain_pills_beam_random_color", "1", "Give each pain pill a random beam color", FCVAR_NONE, true, 0.0, true, 1.0);
	g_hColor = CreateConVar("l4d2_pain_pills_beam_color", "0 255 0", "Fixed beam color when random colors are disabled: R G B", FCVAR_NONE);
	g_hLength = CreateConVar("l4d2_pain_pills_beam_length", "100", "Beam length", FCVAR_NONE, true, 0.0);
	g_hWidth = CreateConVar("l4d2_pain_pills_beam_width", "10", "Beam width", FCVAR_NONE, true, 0.0, true, 102.3);
	g_hHdrScale = CreateConVar("l4d2_pain_pills_beam_hdr_scale", "3.0", "HDR color scale", FCVAR_NONE, true, 0.0);
	g_hHalo = CreateConVar("l4d2_pain_pills_beam_halo", "1", "Show a halo through walls", FCVAR_NONE, true, 0.0, true, 1.0);
	g_hEdictLimit = CreateConVar("l4d2_pain_pills_beam_edict_limit", "1800", "Stop creating beams above this occupied edict count", FCVAR_NONE, true, 128.0, true, 1900.0);
	AutoExecConfig(true, "l4d2_pain_pills_beam");

	HookEvent("weapon_drop", Event_WeaponDrop);
	HookEvent("round_start", Event_RoundStart);
	HookEvent("round_end", Event_RoundEnd);
	HookEvent("mission_lost", Event_RoundEnd);
	HookEvent("map_transition", Event_RoundEnd);
	CreateTimer(0.5, ValidateBeams, _, TIMER_REPEAT);

	HookConVarChange(g_hEnabled, Event_CvarChanged);
	HookConVarChange(g_hRandomColor, Event_CvarChanged);
	HookConVarChange(g_hColor, Event_CvarChanged);
	HookConVarChange(g_hLength, Event_CvarChanged);
	HookConVarChange(g_hWidth, Event_CvarChanged);
	HookConVarChange(g_hHdrScale, Event_CvarChanged);
	HookConVarChange(g_hHalo, Event_CvarChanged);
	HookConVarChange(g_hEdictLimit, Event_CvarChanged);
}

public void OnMapStart()
{
	g_iRoundGeneration++;
	g_bRoundEnding = false;
	g_iHaloIndex = PrecacheModel(MODEL_HALO_SPRITE, true);
	PrecacheModel(MODEL_BEAM_SPRITE, true);
}

public void OnMapEnd()
{
	StopRound();
}

public void OnPluginEnd()
{
	RemoveAllBeams();
}

public void OnConfigsExecuted()
{
	g_bEnabled = g_hEnabled.BoolValue;
	LateLoad();
}

void Event_CvarChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
	g_bEnabled = g_hEnabled.BoolValue;
	delete g_hRetryTimer;
	RemoveAllBeams();
	LateLoad();
}

void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	g_iRoundGeneration++;
	delete g_hRetryTimer;
	RequestFrame(ResumeRound, g_iRoundGeneration);
}

void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
	StopRound();
}

void StopRound()
{
	g_iRoundGeneration++;
	delete g_hRetryTimer;
	g_bRoundEnding = true;
	RemoveAllBeams();
}

void ResumeRound(any generation)
{
	if (generation != g_iRoundGeneration)
		return;

	g_bRoundEnding = false;
	LateLoad();
}

void LateLoad()
{
	if (!g_bEnabled || g_bRoundEnding)
		return;

	for (int client = 1; client <= MaxClients; client++)
	{
		if (IsClientInGame(client))
			OnClientPutInServer(client);
	}

	static const char classes[][] = { "weapon_pain_pills", "weapon_pain_pills_spawn", "weapon_spawn" };
	for (int i = 0; i < sizeof(classes); i++)
	{
		int entity = -1;
		while ((entity = FindEntityByClassname(entity, classes[i])) != -1)
			RequestFrame(CreateBeamNextFrame, EntIndexToEntRef(entity));
	}
}

public void OnClientPutInServer(int client)
{
	if (g_bEquipHooked[client])
		return;

	g_bEquipHooked[client] = true;
	SDKHook(client, SDKHook_WeaponEquipPost, OnWeaponEquipPost);
	OnWeaponEquipPost(client, GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon"));
}

public void OnClientDisconnect(int client)
{
	g_bEquipHooked[client] = false;
}

void OnWeaponEquipPost(int client, int weapon)
{
	if (!IsValidEntity(weapon) || weapon >= MAXENTITIES)
		return;

	RemoveBeam(weapon);
}

void Event_WeaponDrop(Event event, const char[] name, bool dontBroadcast)
{
	if (!g_bEnabled || g_bRoundEnding)
		return;

	int entity = event.GetInt("propid");
	if (entity > MaxClients && IsValidEntity(entity))
		RequestFrame(CreateBeamNextFrame, EntIndexToEntRef(entity));
}

public void OnEntityCreated(int entity, const char[] classname)
{
	if (!g_bEnabled || g_bRoundEnding || entity <= MaxClients || entity >= MAXENTITIES)
		return;

	if (StrEqual(classname, "weapon_pain_pills") || StrEqual(classname, "weapon_pain_pills_spawn") || StrEqual(classname, "weapon_spawn"))
		RequestFrame(CreateBeamNextFrame, EntIndexToEntRef(entity));
}

public void OnEntityDestroyed(int entity)
{
	if (entity < 0 || entity >= MAXENTITIES)
		return;

	g_bUseHooked[entity] = false;
	g_bPhysicsHooked[entity] = false;

	if (g_iParentRef[entity] != INVALID_ENT_REFERENCE)
	{
		int parent = EntRefToEntIndex(g_iParentRef[entity]);
		if (parent != INVALID_ENT_REFERENCE && parent < MAXENTITIES)
			g_iBeamRef[parent] = INVALID_ENT_REFERENCE;
	}
	g_iParentRef[entity] = INVALID_ENT_REFERENCE;

	if (g_iBeamRef[entity] != INVALID_ENT_REFERENCE)
	{
		int beam = EntRefToEntIndex(g_iBeamRef[entity]);
		if (beam != INVALID_ENT_REFERENCE)
			AcceptEntityInput(beam, "Kill");
	}
	g_iBeamRef[entity] = INVALID_ENT_REFERENCE;
}

void CreateBeamNextFrame(int entityRef)
{
	int target = EntRefToEntIndex(entityRef);
	if (!g_bEnabled || g_bRoundEnding || target <= MaxClients || target >= MAXENTITIES || !IsValidEntity(target))
		return;

	if (g_iBeamRef[target] != INVALID_ENT_REFERENCE || !IsPainPill(target))
		return;

	if (HasEntProp(target, Prop_Send, "m_hOwnerEntity") && GetEntPropEnt(target, Prop_Send, "m_hOwnerEntity") != -1)
		return;

	if (HasEntProp(target, Prop_Data, "m_itemCount") && !g_bUseHooked[target])
	{
		g_bUseHooked[target] = true;
		SDKHook(target, SDKHook_UsePost, OnUsePostSpawner);
	}

	CreateBeam(target);
}

bool IsPainPill(int entity)
{
	char classname[32];
	GetEntityClassname(entity, classname, sizeof(classname));
	if (StrEqual(classname, "weapon_pain_pills") || StrEqual(classname, "weapon_pain_pills_spawn"))
		return true;

	return StrEqual(classname, "weapon_spawn") && GetEntProp(entity, Prop_Data, "m_weaponID") == WEPID_PAIN_PILLS;
}

bool CreateBeam(int target)
{
	if (CountEdicts() + 3 > g_hEdictLimit.IntValue)
	{
		QueueRetry();
		return false;
	}

	float origin[3];
	GetEntPropVector(target, Prop_Data, "m_vecAbsOrigin", origin);
	origin[2] += 0.25;

	int beam = CreateEntityByName("beam_spotlight");
	if (beam == -1)
		return false;
	if (beam >= MAXENTITIES)
	{
		RemoveEntity(beam);
		return false;
	}

	char color[32];
	if (g_hRandomColor.BoolValue)
		FormatEx(color, sizeof(color), "%d %d %d", GetRandomInt(0, 255), GetRandomInt(0, 255), GetRandomInt(0, 255));
	else
		g_hColor.GetString(color, sizeof(color));
	DispatchKeyValue(beam, "targetname", "l4d2_pain_pills_beam");
	DispatchKeyValue(beam, "spawnflags", "3");
	DispatchKeyValue(beam, "rendercolor", color);
	DispatchKeyValueFloat(beam, "SpotlightLength", g_hLength.FloatValue);
	DispatchKeyValueFloat(beam, "SpotlightWidth", g_hWidth.FloatValue);
	DispatchKeyValueFloat(beam, "HDRColorScale", g_hHdrScale.FloatValue);
	DispatchKeyValueVector(beam, "origin", origin);
	DispatchKeyValueVector(beam, "angles", g_vBeamAngles);
	DispatchSpawn(beam);
	SetEntProp(beam, Prop_Send, "m_nHaloIndex", g_hHalo.BoolValue ? g_iHaloIndex : -1);

	g_iParentRef[beam] = EntIndexToEntRef(target);
	g_iBeamRef[target] = EntIndexToEntRef(beam);

	if (!g_bPhysicsHooked[target])
	{
		g_bPhysicsHooked[target] = true;
		SDKHook(target, SDKHook_VPhysicsUpdatePost, OnPhysicsUpdatePost);
	}
	return true;
}

void OnPhysicsUpdatePost(int entity)
{
	int beam = EntRefToEntIndex(g_iBeamRef[entity]);
	if (beam == INVALID_ENT_REFERENCE)
	{
		g_iBeamRef[entity] = INVALID_ENT_REFERENCE;
		return;
	}

	float origin[3];
	GetEntPropVector(entity, Prop_Data, "m_vecAbsOrigin", origin);
	origin[2] += 0.25;
	TeleportEntity(beam, origin, g_vBeamAngles, NULL_VECTOR);
}

void OnUsePostSpawner(int entity, int activator, int caller, UseType type, float value)
{
	if (GetEntProp(entity, Prop_Data, "m_itemCount") == 0)
		AcceptEntityInput(entity, "Kill");
}

int CountEdicts()
{
	int count;
	int maxEntities = GetMaxEntities();
	for (int entity = 0; entity < maxEntities; entity++)
	{
		if (IsValidEdict(entity))
			count++;
	}
	return count;
}

void QueueRetry()
{
	if (g_hRetryTimer == null)
		g_hRetryTimer = CreateTimer(2.0, RetryBeams, g_iRoundGeneration, TIMER_FLAG_NO_MAPCHANGE);
}

Action RetryBeams(Handle timer, any generation)
{
	g_hRetryTimer = null;
	if (generation == g_iRoundGeneration && g_bEnabled && !g_bRoundEnding)
		LateLoad();
	return Plugin_Stop;
}

Action ValidateBeams(Handle timer)
{
	if (!g_bEnabled || g_bRoundEnding)
		return Plugin_Continue;

	for (int target = MaxClients + 1; target < MAXENTITIES; target++)
	{
		if (g_iBeamRef[target] == INVALID_ENT_REFERENCE)
			continue;

		int beam = EntRefToEntIndex(g_iBeamRef[target]);
		if (beam == INVALID_ENT_REFERENCE)
		{
			g_iBeamRef[target] = INVALID_ENT_REFERENCE;
			continue;
		}

		if (!IsValidEntity(target) || !IsPainPill(target))
		{
			RemoveBeam(target);
			continue;
		}

		if (HasEntProp(target, Prop_Send, "m_hOwnerEntity") && GetEntPropEnt(target, Prop_Send, "m_hOwnerEntity") != -1)
			RemoveBeam(target);
		else if (HasEntProp(target, Prop_Data, "m_itemCount") && GetEntProp(target, Prop_Data, "m_itemCount") <= 0)
			RemoveBeam(target);
	}
	return Plugin_Continue;
}

void RemoveBeam(int target)
{
	if (target < 0 || target >= MAXENTITIES || g_iBeamRef[target] == INVALID_ENT_REFERENCE)
		return;

	int beam = EntRefToEntIndex(g_iBeamRef[target]);
	g_iBeamRef[target] = INVALID_ENT_REFERENCE;
	if (beam != INVALID_ENT_REFERENCE)
		AcceptEntityInput(beam, "Kill");
}

void RemoveAllBeams()
{
	int maxEntities = GetMaxEntities();
	if (maxEntities > MAXENTITIES)
		maxEntities = MAXENTITIES;

	for (int beam = MaxClients + 1; beam < maxEntities; beam++)
	{
		if (g_iParentRef[beam] == INVALID_ENT_REFERENCE)
			continue;

		g_iParentRef[beam] = INVALID_ENT_REFERENCE;
		if (IsValidEntity(beam))
			AcceptEntityInput(beam, "Kill");
	}

	for (int target = MaxClients + 1; target < MAXENTITIES; target++)
		g_iBeamRef[target] = INVALID_ENT_REFERENCE;
}
