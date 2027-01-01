/*
*	Target Override
*	Copyright (C) 2021 Silvers
*
*	This program is free software: you can redistribute it and/or modify
*	it under the terms of the GNU General Public License as published by
*	the Free Software Foundation, either version 3 of the License, or
*	(at your option) any later version.
*
*	This program is distributed in the hope that it will be useful,
*	but WITHOUT ANY WARRANTY; without even the implied warranty of
*	MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
*	GNU General Public License for more details.
*
*	You should have received a copy of the GNU General Public License
*	along with this program.  If not, see <https://www.gnu.org/licenses/>.
*/



#define PLUGIN_VERSION 		"2.16"
#define DEBUG_BENCHMARK		0			// 0=Off. 1=Benchmark only (for command). 2=Benchmark (displays on server). 3=PrintToServer various data.

/*======================================================================================
	Plugin Info:

*	Name	:	[L4D & L4D2] Target Override
*	Author	:	SilverShot
*	Descrp	:	Overrides Special Infected targeting of Survivors.
*	Link	:	https://forums.alliedmods.net/showthread.php?t=322311
*	Plugins	:	https://sourcemod.net/plugins.php?exact=exact&sortby=title&search=1&author=Silvers

========================================================================================
	Change Log:

2.16 (09-Sep-2021)
	- Fixed not reading the entire data configs "order" value when the string was longer than 15 characters.

2.15a (09-Jul-2021)
	- L4D2: Fixed GameData file from the "2.2.2.0" game update.

2.15 (06-Jul-2021)
	- Limited the patch from last update to L4D2 only.

2.14 (03-Jul-2021)
	- L4D2: Fixed plugin not ignoring players using a minigun. Thanks to "ProjectSky" for reporting.
	- L4D2: GameData .txt file updated.

2.13 (04-Jun-2021)
	- Fixed the plugin not working without the optional "Left 4 DHooks Direct" plugin being installed. Thanks to "spaghettipastaman" for reporting.

2.12 (20-Apr-2021)
	- Changed cvar "l4d_target_override_type" adding type "3" to order range by nav flow distance.
	- This requires the "Left4DHooks" plugin and used only when the plugin is detected. Maybe unreliable due to unreachable flow areas.

	- Fixed "Highest Health" and "Highest Health" orders not validating the clients correctly, Thanks to "larrybrains" for reporting.
	- Fixed "Highest Health" and "Highest Health" config orders description being flipped.

2.11 (12-Apr-2021)
	- Added priority order option "11" to target players using a Mini Gun.

2.10 (15-Feb-2021)
	- Added option "safe" to control if Survivors can be attacked when in a saferoom. Requested by "axelnieves2012".

2.9 (18-Sep-2020)
	- Added option "range" to set how near a Survivor must be to target. Defaults to 0.0 for no range check.
	- Added option "voms2" to control if Survivors can be attacked when incapacitated and vomited.
	- Data config "data/l4d_target_override.cfg" updated to reflect changes.
	- Thanks to "XDglory" for requesting and testing.

2.8 (17-May-2020)
	- Fixed "normal" order test affecting ledge hanging players. Thanks to "tRololo312312" for reporting.
	- Optimized the order test loop by exiting when order is 0, unavailable.

2.7 (15-May-2020)
	- Fixed not resetting variables on clients spawning causing issues e.g. thinking someone's ledge hanging.
	- Thanks to "tRololo312312" for reporting.

2.6 (10-May-2020)
	- Added option "8" to "order" to choose targeting the survivor with highest health.
	- Added option "9" to "order" to choose targeting the survivor with lowest health.
	- Added option "10" to "order" to choose targeting a survivor being Pummelled by the Charger (L4D2 only).
	- Extra checks to prevent "IsAllowedGameMode" throwing errors.
	- Fixed "incap" option not working correctly. Thanks to "login101" for reporting.
	- Fixed not resetting the last attacker on special infected spawning.
	- Gamedata changed to wildcard first few bytes due to Left4DHooks using as a detour.

2.5 (07-Apr-2020)
	- Added cvar "l4d_target_override_type" to select which method to search for survivors.
	- Fixed "Invalid index 0" when no valid targets are available. Thanks to "tRololo312312".

2.4 (01-Apr-2020)
	- Fixed "IsAllowedGameMode" from throwing errors when the "_tog" cvar was changed before MapStart.

2.3 (26-Mar-2020)
	- Added option "last" to the config to enable targeting the last attacker using order value 7.
	- Added option "7" to "order" to choose targeting the last attacker.
	- This option won't change target if one is already very close (250 units).
	- Thanks to "xZk" for requesting.

2.2 (24-Mar-2020)
	- Fixed memory leak. Thanks to "sorallll" for reporting. Thanks to "Lux" for adding the fix.

2.1 (23-Mar-2020)
	- Fixed only using the first 5 priority order values and never checking the 6th when the first 5 fail.

2.0 (23-Mar-2020)
	- Initial Release.

	- Combined L4D1 and L4D2 versions into 1 plugin.
	- Major changes to how the plugin works. 
	- Now has a data config to choose preferences for each Special Infected.

	- Renamed plugin (delete the old .smx - added check to prevent duplicate plugins).
	- Removed cvar "l4d2_target_patch_special", now part part of data config settings.
	- Removed cvar "l4d2_target_patch_targets", now part part of data config settings.
	- Removed cvar "l4d2_target_patch_wait", now part part of data config settings.
	- Removed cvar "l4d2_target_patch_incap", now part part of data config settings.
	- Removed cvar "l4d_target_patch_incap", now part part of data config settings.

1.5 (17-Jan-2020)
	- Added cvar "l4d2_target_patch_incap" to control the following:
	1. Only target vomited and incapacitated players. - Requested by "ReCreator".
	2. Only target incapacitated when everyone is incapacitated. - Requested by "Mr. Man".

1.4 (14-Jan-2020)
	- Fixed not actually using the GetClientsInRange array. Thanks to "Peace-Maker" for reporting.

1.3 (14-Jan-2020)
	- Added cvar "l4d2_target_patch_wait" to delay between switching targets unless current target is invalid.
	- Now using "GetClientsInRange" to select potentially visible clients. Thanks to "Peace-Maker" for recommending.

1.2 (13-Jan-2020)
	- Added cvar "l4d2_target_patch_targets" to control which Special Infected cannot target incapped survivors.
	- If used, this will change those specific Special Infected to target the nearest non-incapped survivor.

1.1 (13-Jan-2020)
	- Fixed mistake causing error with "m_isHangingFromLedge".

1.0 (13-Jan-2020)
	- Initial release.

=========================
*	L4D1 - Target Patch:
=========================

1.2 (16-Jan-2020)
	- Added cvar "l4d_target_patch_incap" to control the following:
	1. Only target vomited and incapacitated players. - Requested by "ReCreator".
	2. Only target incapacitated when everyone is incapacitated. - Requested by "Mr. Man".

1.1 (14-Jan-2020)
	- Fixed invalid entity. Thanks to "Venom1777" for reporting.

1.0 (13-Jan-2020)
	- Initial release.

======================================================================================*/

#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <dhooks>
// #include <left4dhooks>

// Left4DHooks natives - optional - (added here to avoid requiring Left4DHooks include)
native float L4D2Direct_GetFlowDistance(int client);
native Address L4D2Direct_GetTerrorNavArea(float pos[3], float beneathLimit = 120.0);
native float L4D2Direct_GetTerrorNavAreaFlow(Address pTerrorNavArea);



#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
#include <profiler>
Handle g_Prof;
float g_fBenchMin;
float g_fBenchMax;
float g_fBenchAvg;
float g_iBenchTicks;
#endif


#define CVAR_FLAGS			FCVAR_NOTIFY
#define GAMEDATA			"l4d_target_override"
#define CONFIG_DATA			"data/l4d_target_override.cfg"

ConVar g_hCvarAllow, g_hCvarMPGameMode, g_hCvarModes, g_hCvarModesOff, g_hCvarModesTog, g_hCvarSpecials, g_hCvarType, g_hCvarNoTargetDelay, g_hDecayDecay;
bool g_bCvarAllow, g_bMapStarted, g_bLeft4Dead2, g_bLeft4DHooks;
int g_iCvarSpecials, g_iCvarType;
float g_fDecayDecay, g_fCvarNoTargetDelay;
Handle g_hDetour;

ArrayList g_BytesSaved;
Address g_iFixOffset;
int g_iFixCount, g_iFixMatch;



#define MAX_ORDERS		10
int g_iOrderTank[MAX_ORDERS];
int g_iOrderSmoker[MAX_ORDERS];
int g_iOrderBoomer[MAX_ORDERS];
int g_iOrderHunter[MAX_ORDERS];
int g_iOrderSpitter[MAX_ORDERS];
int g_iOrderJockeys[MAX_ORDERS];
int g_iOrderCharger[MAX_ORDERS];

#define MAX_SPECIAL		7
int g_iOptionPinned[MAX_SPECIAL];
int g_iOptionIncap[MAX_SPECIAL];
int g_iOptionVoms[MAX_SPECIAL];
int g_iOptionVoms2[MAX_SPECIAL];
int g_iOptionSafe[MAX_SPECIAL];
int g_iOptionAvoidGetUp[MAX_SPECIAL];
float g_fOptionRange[MAX_SPECIAL];
float g_fOptionWait[MAX_SPECIAL];

#define MAX_PLAY		MAXPLAYERS+1
float g_fLastSwitch[MAX_PLAY];
float g_fNoTargetUntil[MAX_PLAY];
int g_iLastOrders[MAX_PLAY];
int g_iLastVictim[MAX_PLAY];
bool g_bPinBoomer[MAX_PLAY];
bool g_bCheckpoint[MAXPLAYERS+1];

// =========================
// 实时状态检测（直接读取 netprop，避免事件钩子漏事件/延迟导致状态不同步）
// =========================
stock bool IsIncappedLive(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && GetEntProp(client, Prop_Send, "m_isIncapacitated", 1) == 1;
}

stock bool IsLedgeGrabLive(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && GetEntProp(client, Prop_Send, "m_isHangingFromLedge", 1) == 1;
}

stock bool IsPinnedBySmoker(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && GetEntPropEnt(client, Prop_Send, "m_tongueOwner") > 0;
}

stock bool IsPinnedByHunter(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && GetEntPropEnt(client, Prop_Send, "m_pounceAttacker") > 0;
}

stock bool IsPinnedByJockey(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && GetEntPropEnt(client, Prop_Send, "m_jockeyAttacker") > 0;
}

stock bool IsPinnedByCharger(int client)
{
	if( client <= 0 || client > MaxClients || !IsClientInGame(client) )
		return false;

	return GetEntPropEnt(client, Prop_Send, "m_pummelAttacker") > 0 || GetEntPropEnt(client, Prop_Send, "m_carryAttacker") > 0;
}

stock bool IsPummelledByCharger(int client)
{
	return client > 0 && client <= MaxClients && IsClientInGame(client) && GetEntPropEnt(client, Prop_Send, "m_pummelAttacker") > 0;
}

enum
{
	INDEX_TANK		= 0,
	INDEX_SMOKER	= 1,
	INDEX_BOOMER	= 2,
	INDEX_HUNTER	= 3,
	INDEX_SPITTER	= 4,
	INDEX_JOCKEY	= 5,
	INDEX_CHARGER	= 6
}



// ====================================================================================================
//					PLUGIN INFO / START / END
// ====================================================================================================
public Plugin myinfo =
{
	name = "[L4D & L4D2] Target Override",
	author = "SilverShot",
	description = "Overrides Special Infected targeting of Survivors.",
	version = PLUGIN_VERSION,
	url = "https://forums.alliedmods.net/showthread.php?t=322311"
}

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	EngineVersion test = GetEngineVersion();

	if( test == Engine_Left4Dead ) g_bLeft4Dead2 = false;
	else if( test == Engine_Left4Dead2 ) g_bLeft4Dead2 = true;
	else
	{
		strcopy(error, err_max, "Plugin only supports Left 4 Dead 1 & 2.");
		return APLRes_SilentFailure;
	}

	MarkNativeAsOptional("L4D2Direct_GetFlowDistance");
	MarkNativeAsOptional("L4D2Direct_GetTerrorNavArea");
	MarkNativeAsOptional("L4D2Direct_GetTerrorNavAreaFlow");

	// 向其它插件实时提供当前选定的目标
	RegPluginLibrary("l4d_target_override");
	CreateNative("L4D_TargetOverride_GetVictim", Native_GetVictim);

	return APLRes_Success;
}

// 返回该特感当前由本插件选定的目标（g_iLastVictim 在 ChooseVictim 每次选出目标时实时更新）
// 返回前校验存活/阵营，避免把已死亡、已断线、自身（全被控时用于防攻击的占位值）等失效目标传给其它插件
public int Native_GetVictim(Handle plugin, int numParams)
{
	int attacker = GetNativeCell(1);
	if( attacker < 1 || attacker > MaxClients || !IsClientInGame(attacker) || !IsPlayerAlive(attacker) )
		return 0;

	int victim = g_iLastVictim[attacker];
	if( victim < 1 || victim > MaxClients || victim == attacker || !IsClientInGame(victim) || !IsPlayerAlive(victim) || GetClientTeam(victim) != 2 )
		return 0;

	return victim;
}

public void OnLibraryAdded(const char[] sName)
{
	if( strcmp(sName, "left4dhooks") == 0 )
		g_bLeft4DHooks = true;
}

public void OnLibraryRemoved(const char[] sName)
{
	if( strcmp(sName, "left4dhooks") == 0 )
		g_bLeft4DHooks = false;
}

public void OnAllPluginsLoaded()
{
	// =========================
	// PREVENT OLD PLUGIN
	// =========================
	if( FindConVar(g_bLeft4Dead2 ? "l4d2_target_patch_version" : "l4d_target_patch_version") != null )
		SetFailState("Error: Old plugin \"%s\" detected. This plugin supersedes the old version, delete it and restart server.", g_bLeft4Dead2 ? "l4d2_target_patch" : "l4d_target_patch");
}

public void OnPluginStart()
{
	// =========================
	// GAMEDATA
	// =========================
	char sPath[PLATFORM_MAX_PATH];
	BuildPath(Path_SM, sPath, sizeof(sPath), "gamedata/%s.txt", GAMEDATA);
	if( FileExists(sPath) == false ) SetFailState("\n==========\nMissing required file: \"%s\".\nRead installation instructions again.\n==========", sPath);

	Handle hGameData = LoadGameConfigFile(GAMEDATA);
	if( hGameData == null ) SetFailState("Failed to load \"%s.txt\" gamedata.", GAMEDATA);

	// Detour
	g_hDetour = DHookCreateFromConf(hGameData, "BossZombiePlayerBot::ChooseVictim");

	if( !g_hDetour ) SetFailState("Failed to find \"BossZombiePlayerBot::ChooseVictim\" signature.");



	// =========================
	// PATCH
	// =========================
	if( g_bLeft4Dead2 )
	{
		g_iFixOffset = GameConfGetAddress(hGameData, "TankAttack::Update");
		int offs = GameConfGetOffset(hGameData, "TankAttack__Update_Offset");
		int count = GameConfGetOffset(hGameData, "TankAttack__Update_Count");
		int match = GameConfGetOffset(hGameData, "TankAttack__Update_Match");

		// 所有特感重选逻辑并不依赖 TankAttack::Update 补丁(仅用于让 Tank 忽略机枪目标)，
		// gamedata 缺少该签名/偏移时不再 SetFailState 让整个插件加载失败，只禁用该补丁并记录错误。
		if( !g_iFixOffset || offs == -1 || count == -1 || match == -1 )
		{
			LogError("TankAttack::Update gamedata missing or incomplete; Tank minigun target patch disabled. Update gamedata/l4d_target_override.txt.");
			g_iFixOffset = Address_Null;
			g_iFixCount = 0;
		}
		else
		{
			g_iFixOffset += view_as<Address>(offs);
			g_iFixCount = count;
			g_iFixMatch = match;
			g_BytesSaved = new ArrayList();

			for( int i = 0; i < g_iFixCount; i++ )
			{
				g_BytesSaved.Push(LoadFromAddress(g_iFixOffset + view_as<Address>(i), NumberType_Int8));
			}

			if( g_BytesSaved.Get(0) != g_iFixMatch )
			{
				LogError("TankAttack::Update byte mis-match @ %d (0x%02X != 0x%02X); Tank minigun target patch disabled.", offs, g_BytesSaved.Get(0), g_iFixMatch);
				delete g_BytesSaved;
				g_BytesSaved = null;
				g_iFixOffset = Address_Null;
				g_iFixCount = 0;
			}
		}
	}

	delete hGameData;



	// =========================
	// CVARS
	// =========================
	g_hCvarAllow =			CreateConVar(	"l4d_target_override_allow",			"1",				"0=Plugin off, 1=Plugin on.", CVAR_FLAGS );
	g_hCvarModes =			CreateConVar(	"l4d_target_override_modes",			"",					"Turn on the plugin in these game modes, separate by commas (no spaces). (Empty = all).", CVAR_FLAGS );
	g_hCvarModesOff =		CreateConVar(	"l4d_target_override_modes_off",		"",					"Turn off the plugin in these game modes, separate by commas (no spaces). (Empty = none).", CVAR_FLAGS );
	g_hCvarModesTog =		CreateConVar(	"l4d_target_override_modes_tog",		"0",				"Turn on the plugin in these game modes. 0=All, 1=Coop, 2=Survival, 4=Versus, 8=Scavenge. Add numbers together.", CVAR_FLAGS );
	if( g_bLeft4Dead2 )
		g_hCvarSpecials =	CreateConVar(	"l4d_target_override_specials",			"127",				"Override these Specials target function: 1=Smoker, 2=Boomer, 4=Hunter, 8=Spitter, 16=Jockey, 32=Charger, 64=Tank. 127=All. Add numbers together.", CVAR_FLAGS );
	else
		g_hCvarSpecials =	CreateConVar(	"l4d_target_override_specials",			"15",				"Override these Specials target function: 1=Smoker, 2=Boomer, 4=Hunter, 8=Tank. 15=All. Add numbers together.", CVAR_FLAGS );
	g_hCvarType =			CreateConVar(	"l4d_target_override_type",				"1",				"How should the plugin search through Survivors. 1=Nearest visible (defaults to games method on fail). 2=All Survivors from the nearest. 3=Nearest by flow distance (requires Left4DHooks plugin, defaults to type 2).", CVAR_FLAGS );
	g_hCvarNoTargetDelay =	CreateConVar(	"l4d_target_override_no_target_delay",	"0.5",				"全员被控/无可用目标后的等待秒数，期间不再重复搜索目标，0=禁用.", CVAR_FLAGS, true, 0.0, true, 5.0 );
	CreateConVar(							"l4d_target_override_version",			PLUGIN_VERSION,		"Target Override plugin version.", FCVAR_NOTIFY|FCVAR_DONTRECORD);

	g_hDecayDecay = FindConVar("pain_pills_decay_rate");
	g_hCvarMPGameMode = FindConVar("mp_gamemode");
	g_hCvarMPGameMode.AddChangeHook(ConVarChanged_Allow);
	g_hCvarModes.AddChangeHook(ConVarChanged_Allow);
	g_hCvarModesOff.AddChangeHook(ConVarChanged_Allow);
	g_hCvarModesTog.AddChangeHook(ConVarChanged_Allow);
	g_hCvarAllow.AddChangeHook(ConVarChanged_Allow);
	g_hDecayDecay.AddChangeHook(ConVarChanged_Cvars);
	g_hCvarSpecials.AddChangeHook(ConVarChanged_Cvars);
	g_hCvarType.AddChangeHook(ConVarChanged_Cvars);
	g_hCvarNoTargetDelay.AddChangeHook(ConVarChanged_Cvars);



	// =========================
	// COMMANDS
	// =========================
	RegAdminCmd("sm_to_reload",		CmdReload,	ADMFLAG_ROOT, "Reloads the data config.");

	#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
	RegAdminCmd("sm_to_stats",		CmdStats,	ADMFLAG_ROOT, "Displays benchmarking stats (min/avg/max).");
	#endif



	// LATELOAD: 被控/倒地/挂边改为实时 netprop 查询，无需初始化状态缓存

	#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
	g_Prof = CreateProfiler();
	#endif
}

public void OnPluginEnd()
{
	DetourAddress(false);
	PatchAddress(false);
}



// ====================================================================================================
//					LOAD DATA CONFIG
// ====================================================================================================
#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
public Action CmdStats(int client, int args)
{
	ReplyToCommand(client, "Target Override: Stats: Min %f. Avg %f. Max %f", g_fBenchMin, g_fBenchAvg / g_iBenchTicks, g_fBenchMax);
	return Plugin_Handled;
}
#endif

public Action CmdReload(int client, int args)
{
	OnMapStart();
	ReplyToCommand(client, "Target Override: Data config reloaded.");
	return Plugin_Handled;
}

public void OnMapEnd()
{
	g_bMapStarted = false;
}

public void OnMapStart()
{
	g_bMapStarted = true;

	char sPath[PLATFORM_MAX_PATH];
	BuildPath(Path_SM, sPath, sizeof(sPath), CONFIG_DATA);
	if( FileExists(sPath) == false ) SetFailState("\n==========\nMissing required file: \"%s\".\nRead installation instructions again.\n==========", sPath);

	// Load config
	KeyValues hFile = new KeyValues("target_patch");
	if( !hFile.ImportFromFile(sPath) )
	{
		SetFailState("Error loading file: \"%s\". Try replacing the file with the original.", sPath);
	}

	ExplodeToArray("tank",			hFile,	INDEX_TANK,		g_iOrderTank);
	ExplodeToArray("smoker",		hFile,	INDEX_SMOKER,	g_iOrderSmoker);
	ExplodeToArray("boomer",		hFile,	INDEX_BOOMER,	g_iOrderBoomer);
	ExplodeToArray("hunter",		hFile,	INDEX_HUNTER,	g_iOrderHunter);
	if( g_bLeft4Dead2 )
	{
		ExplodeToArray("spitter",	hFile,	INDEX_SPITTER,	g_iOrderSpitter);
		ExplodeToArray("jockey",	hFile,	INDEX_JOCKEY,	g_iOrderJockeys);
		ExplodeToArray("charger",	hFile,	INDEX_CHARGER,	g_iOrderCharger);
	}

	delete hFile;
}

void ExplodeToArray(char[] key, KeyValues hFile, int index, int arr[MAX_ORDERS])
{
	if( hFile.JumpToKey(key) )
	{
		char buffer[32];
		char buffers[MAX_ORDERS][3];

		hFile.GetString("order", buffer, sizeof(buffer), "0,0,0,0,0,0,0,0,0,0");
		ExplodeString(buffer, ",", buffers, MAX_ORDERS, sizeof(buffers[]));

		for( int i = 0; i < MAX_ORDERS; i++ )
		{
			arr[i] = StringToInt(buffers[i]);
		}

		g_iOptionPinned[index] = hFile.GetNum("pinned");
		g_iOptionIncap[index] = hFile.GetNum("incap");
		g_iOptionVoms[index] = hFile.GetNum("voms");
		g_iOptionVoms2[index] = hFile.GetNum("voms2");
		g_fOptionRange[index] = hFile.GetFloat("range");
		g_fOptionWait[index] = hFile.GetFloat("wait");
		g_iOptionSafe[index] = hFile.GetNum("safe");
		// 是否避开“正在起身”的生还者: 1=只要还有正常行动的生还者可选就不选正在起身的, 0=不特殊处理
		// Smoker 和 Boomer 默认关闭(配置里没有 avoidgetup 时), 其余特感默认开启
		g_iOptionAvoidGetUp[index] = hFile.GetNum("avoidgetup", (index == INDEX_SMOKER || index == INDEX_BOOMER) ? 0 : 1);
		hFile.Rewind();
	}
}



// ====================================================================================================
//					CVARS
// ====================================================================================================
public void OnConfigsExecuted()
{
	IsAllowed();
}

public void ConVarChanged_Allow(Handle convar, const char[] oldValue, const char[] newValue)
{
	IsAllowed();
}

public void ConVarChanged_Cvars(Handle convar, const char[] oldValue, const char[] newValue)
{
	GetCvars();
}

void GetCvars()
{
	g_fDecayDecay =		g_hDecayDecay.FloatValue;
	g_iCvarSpecials =	g_hCvarSpecials.IntValue;
	g_iCvarType =		g_hCvarType.IntValue;
	g_fCvarNoTargetDelay =	g_hCvarNoTargetDelay.FloatValue;
}

void IsAllowed()
{
	bool bCvarAllow = g_hCvarAllow.BoolValue;
	bool bAllowMode = IsAllowedGameMode();
	GetCvars();

	if( g_bCvarAllow == false && bCvarAllow == true && bAllowMode == true )
	{
		HookEvent("player_spawn",						Event_PlayerSpawn);
		HookEvent("round_start",						Event_RoundStart);
		HookEvent("player_now_it",						Event_BoomerStart);		// Boomer
		HookEvent("player_no_longer_it",				Event_BoomerEnd);
		HookEvent("player_left_checkpoint",				Event_LeftCheckpoint);
		HookEvent("player_entered_checkpoint",			Event_EnteredCheckpoint);

		if( g_bLeft4Dead2 )
		{
			HookEvent("player_entered_start_area",		Event_EnteredCheckpoint);
		}

		DetourAddress(true);
		PatchAddress(true);
		g_bCvarAllow = true;
	}

	else if( g_bCvarAllow == true && (bCvarAllow == false || bAllowMode == false) )
	{
		UnhookEvent("player_spawn",						Event_PlayerSpawn);
		UnhookEvent("round_start",						Event_RoundStart);
		UnhookEvent("player_now_it",					Event_BoomerStart);		// Boomer
		UnhookEvent("player_no_longer_it",				Event_BoomerEnd);
		UnhookEvent("player_left_checkpoint",			Event_LeftCheckpoint);
		UnhookEvent("player_entered_checkpoint",		Event_EnteredCheckpoint);

		if( g_bLeft4Dead2 )
		{
			UnhookEvent("player_entered_start_area",	Event_EnteredCheckpoint);
		}

		DetourAddress(false);
		PatchAddress(false);
		g_bCvarAllow = false;
	}
}

int g_iCurrentMode;
bool IsAllowedGameMode()
{
	if( g_hCvarMPGameMode == null )
		return false;

	int iCvarModesTog = g_hCvarModesTog.IntValue;
	if( iCvarModesTog != 0 )
	{
		if( g_bMapStarted == false )
			return false;

		g_iCurrentMode = 0;

		int entity = CreateEntityByName("info_gamemode");
		if( IsValidEntity(entity) )
		{
			DispatchSpawn(entity);
			HookSingleEntityOutput(entity, "OnCoop", OnGamemode, true);
			HookSingleEntityOutput(entity, "OnSurvival", OnGamemode, true);
			HookSingleEntityOutput(entity, "OnVersus", OnGamemode, true);
			HookSingleEntityOutput(entity, "OnScavenge", OnGamemode, true);
			ActivateEntity(entity);
			AcceptEntityInput(entity, "PostSpawnActivate");
			if( IsValidEntity(entity) ) // Because sometimes "PostSpawnActivate" seems to kill the ent.
				RemoveEdict(entity); // Because multiple plugins creating at once, avoid too many duplicate ents in the same frame
		}

		if( g_iCurrentMode == 0 )
			return false;

		if( !(iCvarModesTog & g_iCurrentMode) )
			return false;
	}

	char sGameModes[64], sGameMode[64];
	g_hCvarMPGameMode.GetString(sGameMode, sizeof(sGameMode));
	Format(sGameMode, sizeof(sGameMode), ",%s,", sGameMode);

	g_hCvarModes.GetString(sGameModes, sizeof(sGameModes));
	if( sGameModes[0] )
	{
		Format(sGameModes, sizeof(sGameModes), ",%s,", sGameModes);
		if( StrContains(sGameModes, sGameMode, false) == -1 )
			return false;
	}

	g_hCvarModesOff.GetString(sGameModes, sizeof(sGameModes));
	if( sGameModes[0] )
	{
		Format(sGameModes, sizeof(sGameModes), ",%s,", sGameModes);
		if( StrContains(sGameModes, sGameMode, false) != -1 )
			return false;
	}

	return true;
}

public void OnGamemode(const char[] output, int caller, int activator, float delay)
{
	if( strcmp(output, "OnCoop") == 0 )
		g_iCurrentMode = 1;
	else if( strcmp(output, "OnSurvival") == 0 )
		g_iCurrentMode = 2;
	else if( strcmp(output, "OnVersus") == 0 )
		g_iCurrentMode = 4;
	else if( strcmp(output, "OnScavenge") == 0 )
		g_iCurrentMode = 8;
}



// ====================================================================================================
//					EVENTS
// ====================================================================================================
public void OnClientDisconnect(int client)
{
	// Remove disconnected client from being targeted
	for( int i = 1; i <= MaxClients; i++ )
	{
		if( g_iLastVictim[i] == client )
		{
			g_iLastVictim[i] = 0;
		}
	}
}

public void Event_EnteredCheckpoint(Event event, const char[] name, bool dontBroadcast)
{
	g_bCheckpoint[GetClientOfUserId(event.GetInt("userid"))] = true;
}

public void Event_LeftCheckpoint(Event event, const char[] name, bool dontBroadcast)
{
	g_bCheckpoint[GetClientOfUserId(event.GetInt("userid"))] = false;
}

void ResetVars(int client)
{
	g_iLastOrders[client] = 0;
	g_iLastVictim[client] = 0;
	g_fLastSwitch[client] = 0.0;
	g_fNoTargetUntil[client] = 0.0;
	g_bPinBoomer[client] = false;
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	for( int i = 0; i <= MaxClients; i++ )
	{
		ResetVars(i);

		if( i && IsClientInGame(i) && GetClientTeam(i) == 2 )
			g_bCheckpoint[i] = true;
		else
			g_bCheckpoint[i] = false;
	}
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	ResetVars(client);
}

public void Event_BoomerStart(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	g_bPinBoomer[client] = true;
}

public void Event_BoomerEnd(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	g_bPinBoomer[client] = false;
}



// ====================================================================================================
//					PATCH + DETOUR
// ====================================================================================================
void PatchAddress(bool patch)
{
	if( !g_bLeft4Dead2 ) return;

	static bool patched;

	if( !patched && patch )
	{
		patched = true;	

		for( int i = 0; i < g_iFixCount; i++ )
		{
			StoreToAddress(g_iFixOffset + view_as<Address>(i), 0x90, NumberType_Int8);
		}
	}
	else if( patched && !patch )
	{
		patched = false;

		for( int i = 0; i < g_iFixCount; i++ )
		{
			StoreToAddress(g_iFixOffset + view_as<Address>(i), g_BytesSaved.Get(i), NumberType_Int8);
		}
	}
}

void DetourAddress(bool patch)
{
	static bool patched;

	if( !patched && patch )
	{
		if( !DHookEnableDetour(g_hDetour, false, ChooseVictim) )
			SetFailState("Failed to detour \"BossZombiePlayerBot::ChooseVictim\".");

		patched = true;
	}
	else if( patched && !patch )
	{
		if( !DHookDisableDetour(g_hDetour, false, ChooseVictim) )
			SetFailState("Failed to disable detour \"BossZombiePlayerBot::ChooseVictim\".");

		patched = false;
	}
}

public MRESReturn ChooseVictim(int attacker, Handle hReturn)
{
	#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
	StartProfiling(g_Prof);
	#endif

	#if DEBUG_BENCHMARK == 3
	PrintToServer("");
	PrintToServer("");
	PrintToServer("CHOOSER %d (%N)", attacker, attacker);
	#endif



	// =========================
	// VALIDATE SPECIAL ALLOWED CHANGE TARGET
	// =========================
	// 1=Smoker, 2=Boomer, 3=Hunter, 4=Spitter, 5=Jockey, 6=Charger, 5 (L4D1) / 8 (L4D2)=Tank
	int class = GetEntProp(attacker, Prop_Send, "m_zombieClass");
	if( class == (g_bLeft4Dead2 ? 8 : 5) ) class -= 1;
	if( g_iCvarSpecials & (1 << class - 1) == 0 )
	{
		g_iLastOrders[attacker] = 0;
		g_iLastVictim[attacker] = 0;
		g_fLastSwitch[attacker] = 0.0;
		g_fNoTargetUntil[attacker] = 0.0;

		#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
		StopProfiling(g_Prof);
		float speed = GetProfilerTime(g_Prof);
		if( speed < g_fBenchMin ) g_fBenchMin = speed;
		if( speed > g_fBenchMax ) g_fBenchMax = speed;
		g_fBenchAvg += speed;
		g_iBenchTicks++;
		#endif

		#if DEBUG_BENCHMARK == 2
		PrintToServer("ChooseVictim End 1 in %f (Min %f. Avg %f. Max %f)", speed, g_fBenchMin, g_fBenchAvg / g_iBenchTicks, g_fBenchMax);
		#endif

		return MRES_Ignored;
	}

	// Change tank class for use as index
	if( class == (g_bLeft4Dead2 ? 7 : 4) )
	{
		class = 0;
	}

	// 全员被控/无可用目标后的缓一缓：冷却期间直接返回自身阻止攻击被控队友，
	// 不再每帧重复扫描/排序所有生还者，避免全员被控时持续跑目标搜索造成卡顿。
	if( g_fCvarNoTargetDelay > 0.0 && GetGameTime() < g_fNoTargetUntil[attacker] )
	{
		DHookSetReturn(hReturn, attacker);
		return MRES_Supercede;
	}



	// =========================
	// VALIDATE OLD TARGET, WAIT
	// =========================
	int newVictim;
	int lastVictim = g_iLastVictim[attacker];
	if( lastVictim )
	{
		// Player disconnected or player dead, otherwise validate last selected order still applies
		if( IsClientInGame(lastVictim) == true && IsPlayerAlive(lastVictim) )
		{
			#if DEBUG_BENCHMARK == 3
			PrintToServer("=== Test Last: Order: %d. newVictim %d (%N)", g_iLastOrders[attacker], lastVictim, lastVictim);
			#endif

			newVictim = OrderTest(attacker, lastVictim, GetClientTeam(lastVictim), g_iLastOrders[attacker]);

			// 旧目标被控/倒地等不再符合本特感的 incap / pinned 选项时，立即判定失效以重新挑选
			if( newVictim && IsTargetExcludedByOptions(class, lastVictim, GetClientTeam(lastVictim)) )
			{
				newVictim = 0;
			}

			// 开启 avoidgetup 的特感(除 Smoker、Boomer 外默认开启): 旧目标一旦开始起身就立即失效重选, 让正常行动的玩家优先
			if( newVictim && g_iOptionAvoidGetUp[class] && GetClientTeam(lastVictim) == 2 && IsGettingUp(lastVictim) )
			{
				newVictim = 0;
			}

			#if DEBUG_BENCHMARK == 3
			PrintToServer("=== Test Last: newVictim %d (%N)", lastVictim, lastVictim);
			#endif
		}

		// Not reached delay time
		if( newVictim && GetGameTime() <= g_fLastSwitch[attacker] )
		{
			// CONTINUE OVERRIDE LAST
			DHookSetReturn(hReturn, newVictim);

			#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
			StopProfiling(g_Prof);
			float speed = GetProfilerTime(g_Prof);
			if( speed < g_fBenchMin ) g_fBenchMin = speed;
			if( speed > g_fBenchMax ) g_fBenchMax = speed;
			g_fBenchAvg += speed;
			g_iBenchTicks++;
			#endif

			#if DEBUG_BENCHMARK == 2
			PrintToServer("ChooseVictim End 2 in %f (Min %f. Avg %f. Max %f)", speed, g_fBenchMin, g_fBenchAvg / g_iBenchTicks, g_fBenchMax);
			#endif

			#if DEBUG_BENCHMARK == 3
			PrintToServer("=== Test Last: wait delay.");
			#endif
			return MRES_Supercede;
		}
		else
		{
			#if DEBUG_BENCHMARK == 3
			PrintToServer("=== Test Last: wait reset.");
			#endif

			g_iLastOrders[attacker] = 0;
			g_iLastVictim[attacker] = 0;
			g_fLastSwitch[attacker] = 0.0;
		}
	}



	// =========================
	// FIND NEAREST SURVIVORS
	// =========================
	ArrayList aTargets = new ArrayList(3);
	bool allPinned = true;
	int orders;
	int len = CollectTargets(attacker, class, g_iCvarType, aTargets);

	if( len > 0 )
	{
		if( g_iOptionAvoidGetUp[class] )
		{
			// 第一轮跳过正在起身的生还者, 只有确实没有正常行动的候选时才在第二轮退回包含他们
			newVictim = PickTargetFromList(attacker, class, aTargets, newVictim, allPinned, orders, true);
			if( !newVictim )
				newVictim = PickTargetFromList(attacker, class, aTargets, newVictim, allPinned, orders, false);
		}
		else
		{
			newVictim = PickTargetFromList(attacker, class, aTargets, newVictim, allPinned, orders, false);
		}
	}

	// type1 找不到可用目标时直接交给游戏原版 ChooseVictim 处理，不再回退到 type2
	if( len == 0 )
	{
		delete aTargets;
		return MRES_Ignored;
	}

	// All pinned and not allowed to target, target self to avoid attacking pinned.
	// 注意：PickTargetFromList 在 newVictim 已由旧目标校验带进来时会立刻 break、allPinned 保持 true，
	// 所以这里必须同时要求 !newVictim，否则会把仍然有效的旧目标误覆盖成自己。
	if( allPinned && !newVictim )
	{
		newVictim = attacker;
		if( g_fCvarNoTargetDelay > 0.0 )
			g_fNoTargetUntil[attacker] = GetGameTime() + g_fCvarNoTargetDelay;
	}



	// =========================
	// NEW TARGET
	// =========================
	if( newVictim != g_iLastVictim[attacker] )
	{
		g_iLastOrders[attacker] = orders;
		g_iLastVictim[attacker] = newVictim;
		g_fLastSwitch[attacker] = GetGameTime() + g_fOptionWait[class];
		if( newVictim != attacker )
			g_fNoTargetUntil[attacker] = 0.0;
	}



	// =========================
	// OVERRIDE VICTIM
	// =========================
	if( newVictim )
	{
		DHookSetReturn(hReturn, newVictim);

		#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
		StopProfiling(g_Prof);
		float speed = GetProfilerTime(g_Prof);
		if( speed < g_fBenchMin ) g_fBenchMin = speed;
		if( speed > g_fBenchMax ) g_fBenchMax = speed;
		g_fBenchAvg += speed;
		g_iBenchTicks++;
		#endif

		#if DEBUG_BENCHMARK == 2
		PrintToServer("ChooseVictim End 5 in %f (Min %f. Avg %f. Max %f)", speed, g_fBenchMin, g_fBenchAvg / g_iBenchTicks, g_fBenchMax);
		#endif

		delete aTargets;
		return MRES_Supercede;
	}

	#if DEBUG_BENCHMARK == 1 || DEBUG_BENCHMARK == 2
	StopProfiling(g_Prof);
	float speed = GetProfilerTime(g_Prof);
	if( speed < g_fBenchMin ) g_fBenchMin = speed;
	if( speed > g_fBenchMax ) g_fBenchMax = speed;
	g_fBenchAvg += speed;
	g_iBenchTicks++;
	#endif

	#if DEBUG_BENCHMARK == 2
	PrintToServer("ChooseVictim End 6 in %f (Min %f. Avg %f. Max %f)", speed, g_fBenchMin, g_fBenchAvg / g_iBenchTicks, g_fBenchMax);
	#endif

	delete aTargets;
	return MRES_Ignored;
}

// ====================================================================================================
//					GETTING UP (Borrowed from aimbot.sp / treeutil.sp GetUpAnimations)
// ====================================================================================================
// 生还者模型对应的起身动画序列：被 Hunter 扑倒后爬起、被 Charger 冲撞/墙撞/拳击后起身
// 列顺序: ID_HUNTER, ID_CHARGER, ID_CHARGER_WALL, ID_CHARGER_GROUND
#define GETUP_MODELS		8
stock const char g_sGetUpModels[GETUP_MODELS][] =
{
	"models/survivors/survivor_gambler.mdl",	// 西装
	"models/survivors/survivor_producer.mdl",	// 女人
	"models/survivors/survivor_coach.mdl",		// 黑胖
	"models/survivors/survivor_mechanic.mdl",	// 帽子
	"models/survivors/survivor_namvet.mdl",		// 比尔
	"models/survivors/survivor_teenangst.mdl",	// 佐伊
	"models/survivors/survivor_manager.mdl",	// 路易斯
	"models/survivors/survivor_biker.mdl"		// 弗朗西斯
};
stock const int g_iGetUpAnims[GETUP_MODELS][4] =
{
	{620, 667, 671, 672},	// 西装
	{629, 674, 678, 679},	// 女人
	{621, 656, 660, 661},	// 黑胖
	{625, 671, 675, 676},	// 帽子
	{528, 759, 763, 764},	// 比尔
	{537, 819, 823, 824},	// 佐伊
	{528, 759, 763, 764},	// 路易斯
	{531, 762, 766, 767}	// 弗朗西斯
};

// 判断生还者是否处于“正在起身”动画中
stock bool IsGettingUp(int client)
{
	char sModel[42];
	GetClientModel(client, sModel, sizeof(sModel));

	int sequence = GetEntProp(client, Prop_Send, "m_nSequence");

	for( int i = 0; i < GETUP_MODELS; i++ )
	{
		if( strcmp(sModel, g_sGetUpModels[i], false) == 0 )
		{
			if( sequence == g_iGetUpAnims[i][0] || sequence == g_iGetUpAnims[i][1] || sequence == g_iGetUpAnims[i][2] || sequence == g_iGetUpAnims[i][3] )
			{
				return true;
			}
			break;
		}
	}
	return false;
}

int OrderTest(int attacker, int victim, int team, int order)
{
	int newVictim;

	switch( order )
	{
		// 1=Normal Survivor
		// 2=Vomited Survivor (treated the same as order 1: vomited and normal survivors have equal priority)
		case 1, 2:
		{
			if( team == 2 &&
				IsLedgeGrabLive(victim) == false &&
				IsIncappedLive(victim) == false &&
				IsPinnedBySmoker(victim) == false &&
				IsPinnedByHunter(victim) == false &&
				IsPinnedByJockey(victim) == false &&
				IsPinnedByCharger(victim) == false
			)
			{
				newVictim = victim;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order %d", order);
				#endif
			}
		}

		// 3=Incapped
		case 3:
		{
			if( team == 2 && IsIncappedLive(victim) == true && IsLedgeGrabLive(victim) == false )
			{
				newVictim = victim;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 3");
				#endif
			}
		}

		// 4=Pinned
		case 4:
		{
			if( team == 2 &&
				IsPinnedBySmoker(victim) == true ||
				IsPinnedByHunter(victim) == true ||
				IsPinnedByJockey(victim) == true ||
				IsPinnedByCharger(victim) == true
			)
			{
				newVictim = victim;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 4");
				#endif
			}
		}

		// 5=Ledge
		case 5:
		{
			if( team == 2 && IsLedgeGrabLive(victim) )
			{
				newVictim = victim;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 5");
				#endif
			}
		}

		// 6=Infected Vomited
		case 6:
		{
			if( team == 3 && victim != attacker && g_bPinBoomer[victim] )
			{
				newVictim = victim;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 6");
				#endif
			}
		}

		// 7=Getting Up Survivor (replaces the removed Last Attacker)
		case 7:
		{
			if( team == 2 && IsGettingUp(victim) )
			{
				newVictim = victim;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 7");
				#endif
			}
		}

		// 8=Lowest Health Survivor
		case 8:
		{
			int target;
			int health;
			int total = 10000;

			for( int i = 1; i <= MaxClients; i++ )
			{
				if( IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) )
				{
					health = RoundFloat(GetClientHealth(i) + GetTempHealth(i));
					if( health < total )
					{
						target = i;
						total = health;
					}
				}
			}

			if( target == victim )
			{
				newVictim = target;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 8");
				#endif
			}
		}

		// 9=Highest Health Survivor
		case 9:
		{
			int target;
			int health;
			int total;

			for( int i = 1; i <= MaxClients; i++ )
			{
				if( IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) )
				{
					health = RoundFloat(GetClientHealth(i) + GetTempHealth(i));
					if( health > total )
					{
						target = i;
						total = health;
					}
				}
			}

			if( target == victim )
			{
				newVictim = target;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 9");
				#endif
			}
		}

		// 10=Pummelled Survivor
		case 10:
		{
			if( IsPummelledByCharger(victim) )
			{
				newVictim = victim;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 10");
				#endif
			}
		}

		// 11=Mounted Mini Gun
		case 11:
		{
			if( GetEntProp(victim, Prop_Send, "m_usingMountedWeapon") > 0 )
			{
				newVictim = victim;

				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break order 11");
				#endif
			}
		}
	}

	// Ignore players using a minigun if not checking for that
	if( newVictim && order != 11 && GetEntProp(newVictim, Prop_Send, "m_usingMountedWeapon") > 0 )
	{
		newVictim = 0;
	}

	return newVictim;
}

float GetTempHealth(int client)
{
	float fHealth = GetEntPropFloat(client, Prop_Send, "m_healthBuffer");
	fHealth -= (GetGameTime() - GetEntPropFloat(client, Prop_Send, "m_healthBufferTime")) * g_fDecayDecay;
	return fHealth < 0.0 ? 0.0 : fHealth;
}

// ====================================================================================================
//					TARGET SEARCH HELPERS (type1 失败时回退游戏原版)
// ====================================================================================================
// 收集候选生还者并按距离升序排序；返回候选数量（0 表示没有可用候选）
stock int CollectTargets(int attacker, int class, int searchType, ArrayList aTargets)
{
	float vPos[3];
	int targets[MAX_PLAY];
	int numClients;

	switch( searchType )
	{
		case 1:
		{
			GetClientEyePosition(attacker, vPos);
			numClients = GetClientsInRange(vPos, RangeType_Visibility, targets, MAXPLAYERS);
		}
		case 2, 3:
		{
			GetClientAbsOrigin(attacker, vPos);
			for( int i = 1; i <= MaxClients; i++ )
			{
				if( IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) )
				{
					targets[numClients++] = i;
				}
			}
		}
	}

	if( numClients == 0 )
	{
		return 0;
	}

	float vTarg[3];
	float dist;
	float flow;
	int team;
	int index;
	int victim;

	// Check range by nav flow
	int type = searchType;
	if( type == 3 && g_bLeft4DHooks )
	{
		// Attempt to get flow distance from position and nav address
		flow = L4D2Direct_GetFlowDistance(attacker);
		if( flow == 0.0 || flow == -9999.0 ) // Invalid flows
		{
			// Failing that try backup method
			Address addy = L4D2Direct_GetTerrorNavArea(vPos);
			if( addy )
			{
				flow = L4D2Direct_GetTerrorNavAreaFlow(addy);

				if( flow == 0.0 || flow == -9999.0 ) // Invalid flows
				{
					type = 2;
				}
			} else {
				type = 2;
			}
		}
	} else {
		type = 2;
	}

	for( int i = 0; i < numClients; i++ )
	{
		victim = targets[i];

		if( victim && IsPlayerAlive(victim) )
		{
			team = GetClientTeam(victim);
			// Vomited and non-vomited survivors are treated equally (no "voms2" gate)
			// Option "voms" then allow choosing team 3 when vomited
			if( team == 2 ||
				(team == 3 && g_iOptionVoms[class] == 1 && g_bPinBoomer[victim] == true) )
			{
				// Saferoom test
				if( !g_iOptionSafe[class] || !g_bCheckpoint[victim] )
				{
					if( type == 3 )
					{
						// Attempt to get flow distance from position and nav address
						dist = L4D2Direct_GetFlowDistance(victim);
						if( dist == 0.0 || dist == -9999.0 ) // Invalid flows
						{
							// Failing that try backup method
							GetClientAbsOrigin(victim, vTarg);
							Address addy = L4D2Direct_GetTerrorNavArea(vTarg);
							if( addy )
							{
								dist = L4D2Direct_GetTerrorNavAreaFlow(addy);

								if( dist == 0.0 || dist == -9999.0 ) // Invalid flows
								{
									dist = 999999.0;
								}
							} else {
								dist = 999999.0;
							}
						}

						if( dist != 999999.0 ) // Invalid flows
						{
							dist -= flow;
							if( dist < 0.0 ) dist *= -1.0;
						}
					}
					else
					{
						GetClientAbsOrigin(victim, vTarg);
						dist = GetVectorDistance(vPos, vTarg);
					}

					if( dist != 999999.0 && (dist < g_fOptionRange[class] || g_fOptionRange[class] == 0.0) )
					{
						index = aTargets.Push(dist);
						aTargets.Set(index, victim, 1);
						aTargets.Set(index, team, 2);
					}
				}
			}
		}
	}

	// Sort by nearest
	int len = aTargets.Length;
	if( len > 0 )
	{
		SortADTArray(aTargets, Sort_Ascending, Sort_Float);
	}
	return len;
}

// 目标是否被该特感的 incap / pinned 选项排除（与新目标筛选规则保持一致）
stock bool IsTargetExcludedByOptions(int class, int victim, int team)
{
	if( team == 2 && IsIncappedLive(victim) == true )
	{
		switch( g_iOptionIncap[class] )
		{
			case 0: return true;
			case 2: if( g_bPinBoomer[victim] == false ) return true;
			case 3:
			{
				// 仅在全员倒地时允许攻击倒地的生还者
				bool allIncap = true;
				for( int i = 1; i <= MaxClients; i++ )
				{
					if( IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) && IsIncappedLive(i) == false )
					{
						allIncap = false;
						break;
					}
				}
				if( !allIncap ) return true;
			}
		}
	}

	if( team == 2 )
	{
		if( g_iOptionPinned[class] & 1 && IsPinnedBySmoker(victim) ) return true;
		if( g_iOptionPinned[class] & 2 && IsPinnedByHunter(victim) ) return true;
		if( g_bLeft4Dead2 )
		{
			if( g_iOptionPinned[class] & 4 && IsPinnedByJockey(victim) ) return true;
			if( g_iOptionPinned[class] & 8 && IsPinnedByCharger(victim) ) return true;
		}
	}

	return false;
}

// 按 order 优先级循环从候选列表里选出目标；allPinned 返回是否所有候选都被 pinned 规则跳过；orders 返回命中的 order 序号
stock int PickTargetFromList(int attacker, int class, ArrayList aTargets, int newVictim, bool &allPinned, int &orders, bool skipGettingUp)
{
	int len = aTargets.Length;
	int order;
	int team;
	int victim;

	// =========================
	// ALL INCAPPED CHECK
	// OPTION: "incap" "3"
	// =========================
	// 3=Only attack incapacitated when everyone is incapacitated.
	bool allIncap;
	if( g_iOptionIncap[class] == 3 )
	{
		allIncap = true;

		for( int i = 1; i <= MaxClients; i++ )
		{
			if( IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) )
			{
				if( IsIncappedLive(i) == false )
				{
					allIncap = false;
					break;
				}
			}
		}
	}

	// =========================
	// ORDER VALIDATION
	// =========================
	// Loop through all orders progressing to the next on fail, and each time loop through all survivors from nearest to test the order preference
	allPinned = true;

	int idx;
	for( idx = 0; idx < MAX_ORDERS; idx++ )
	{
		// Found someone last order loop, exit loop
		#if DEBUG_BENCHMARK == 3
		PrintToServer("=== ORDER LOOP %d. newVictim %d (%N)", idx + 1, newVictim, newVictim);
		#endif

		if( newVictim ) break;

		// =========================
		// OPTION: "order"
		// =========================
		switch( class )
		{
			case INDEX_TANK:		order = g_iOrderTank[idx];
			case INDEX_SMOKER:		order = g_iOrderSmoker[idx];
			case INDEX_BOOMER:		order = g_iOrderBoomer[idx];
			case INDEX_HUNTER:		order = g_iOrderHunter[idx];
			case INDEX_SPITTER:		order = g_iOrderSpitter[idx];
			case INDEX_JOCKEY:		order = g_iOrderJockeys[idx];
			case INDEX_CHARGER:		order = g_iOrderCharger[idx];
		}

		// =========================
		// LOOP SURVIVORS
		// =========================
		for( int i = 0; i < len; i++ )
		{
			victim = aTargets.Get(i, 1);

			// All incapped, target nearest
			if( allIncap )
			{
				#if DEBUG_BENCHMARK == 3
				PrintToServer("Break allIncap");
				#endif

				newVictim = victim;
				break;
			}

			team = aTargets.Get(i, 2);

			// =========================
			// OPTION: "incap"
			// =========================
			// 0=Ignore incapacitated players.
			// 1=Allow attacking incapacitated players.
			// 2=Only attack incapacitated players when they are vomited.
			// 3=Only attack incapacitated when everyone is incapacitated.
			// 3 is already checked above.
			if( team == 2 && IsIncappedLive(victim) == true )
			{
				switch( g_iOptionIncap[class] )
				{
					case 0: continue;
					case 2: if( g_bPinBoomer[victim] == false ) continue;
					case 3: if( !allIncap ) continue;
				}
			}

			// =========================
			// OPTION: "pinned"
			// =========================
			// Validate pinned and allowed
			// 1=Smoker. 2=Hunter. 4=Jockey. 8=Charger.
			if( team == 2 )
			{
				if( g_iOptionPinned[class] & 1 && IsPinnedBySmoker(victim) ) continue;
				if( g_iOptionPinned[class] & 2 && IsPinnedByHunter(victim) ) continue;
				if( g_bLeft4Dead2 )
				{
					if( g_iOptionPinned[class] & 4 && IsPinnedByJockey(victim) ) continue;
					if( g_iOptionPinned[class] & 8 && IsPinnedByCharger(victim) ) continue;
				}

				allPinned = false;
			}

			// OPTION: "avoidgetup" 第一轮跳过正在起身的生还者
			if( skipGettingUp && team == 2 && IsGettingUp(victim) )
			{
				continue;
			}

			// =========================
			// OPTION: "order"
			// =========================
			newVictim = OrderTest(attacker, victim, team, order);

			#if DEBUG_BENCHMARK == 3
			PrintToServer("Order %d newVictim %d (%N)", order, newVictim, newVictim);
			#endif

			if( newVictim ) break;
			if( order == 0 ) break;
		}

		if( newVictim ) break;
		if( order == 0 ) break;
	}

	orders = idx;
	return newVictim;
}
