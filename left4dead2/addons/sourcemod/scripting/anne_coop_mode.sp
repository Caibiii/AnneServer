#include <sourcemod>
#include <dhooks>

#pragma newdecls required
#pragma semicolon 1

#define PLUGIN_NAME		"Anne Coop Mode Settings"
#define PLUGIN_VERSION	"1.0.0"
#define GAMEDATA		"anne_coop_mode"

#define SEG_IS_VERSUS		"CTerrorGameRules::IsVersusMode"
#define SEG_IS_COOP			"CTerrorGameRules::IsCoopMode"
#define SEG_HAS_PCZ			"CTerrorGameRules::HasPlayerControlledZombies"
#define SEG_HAS_DIFFICULTY	"CTerrorGameRules::HasConfigurableDifficultySetting"
#define SEG_GET_DIFFICULTY	"GetDifficulty"
// 服务器的 left4dhooks 扩展里 L4D_IsVersusMode() 直接读 CDirector::GetGameModeBase()
// (即 gamemodes.txt 的 base 字段)，不走 CTerrorGameRules::IsVersusMode 的 detour；
// 必须把 base 也伪装成 versus，versus_coop_mode 的过关换图逻辑才会生效。
#define SEG_GET_GAME_MODE_BASE	"CDirector::GetGameModeBase"

ConVar g_cvGameMode;
bool g_bAnneCoopActive = false;

Handle g_hDetour_IsVersusMode;
Handle g_hDetour_IsCoopMode;
Handle g_hDetour_HasPCZ;
Handle g_hDetour_HasDifficulty;
Handle g_hDetour_GetDifficulty;
Handle g_hDetour_GetGameModeBase;

public Plugin myinfo =
{
	name = PLUGIN_NAME,
	author = "Anne",
	description = "以插件方式复刻 Anne.vpk gamemodes.txt 的 coop 模式设定（base versus、playercontrolledzombies、12 个 convar）",
	version = PLUGIN_VERSION,
	url = ""
};

public void OnPluginStart()
{
	g_cvGameMode = FindConVar("mp_gamemode");
	if (g_cvGameMode != null)
		HookConVarChange(g_cvGameMode, OnGameModeChanged);

	LoadDetours();
	UpdateModeState();
	RequestFrame(Frame_ApplySettings);
}

public void OnPluginEnd()
{
	delete g_hDetour_IsVersusMode;
	delete g_hDetour_IsCoopMode;
	delete g_hDetour_HasPCZ;
	delete g_hDetour_HasDifficulty;
	delete g_hDetour_GetDifficulty;
	delete g_hDetour_GetGameModeBase;
}

public void OnMapStart()
{
	UpdateModeState();
	ApplyAnneCoopSettings();
}

public void OnConfigsExecuted()
{
	UpdateModeState();
	ApplyAnneCoopSettings();
}

public void OnGameModeChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
	UpdateModeState();
	ApplyAnneCoopSettings();
}

void UpdateModeState()
{
	char mode[32] = "";
	if (g_cvGameMode != null)
		g_cvGameMode.GetString(mode, sizeof(mode));

	g_bAnneCoopActive = (strcmp(mode, "coop", false) == 0);
}

void Frame_ApplySettings()
{
	UpdateModeState();
	ApplyAnneCoopSettings();
}

void ApplyAnneCoopSettings()
{
	if (!g_bAnneCoopActive)
		return;

	// 与 Anne.vpk scripts/gamemodes.txt 的 coop -> convar 块保持一致
	SetCvarString("tongue_hit_delay", "13");
	SetCvarString("tongue_miss_delay", "3");
	SetCvarString("tongue_dropping_to_ground_time", "0.5");
	SetCvarString("tongue_los_forgiveness_time", "1.5");
	SetCvarString("tongue_no_progress_choke_early_delay", "1.0");
	SetCvarString("z_pounce_stumble_radius", "160");
	SetCvarString("z_pounce_damage_interrupt", "150");
	SetCvarString("z_max_stagger_duration", "0.9");
	SetCvarString("z_mob_spawn_min_interval_expert", "9000");
	SetCvarString("z_mob_spawn_max_interval_expert", "9999");
	SetCvarString("z_mob_spawn_min_interval_normal", "9000");
	SetCvarString("z_mob_spawn_max_interval_normal", "9999");

	// hasdifficulty=0 的对抗模式难度固定为 Normal，顺手把 cvar 也同步，避免界面/日志仍显示旧难度
	SetCvarString("z_difficulty", "Normal");
}

void SetCvarString(const char[] name, const char[] value)
{
	ConVar cv = FindConVar(name);
	if (cv == null)
	{
		LogError("ConVar \"%s\" not found", name);
		return;
	}

	// 部分 L4D2 cvar 带 FCVAR_CHEAT，临时去掉避免被拒绝写入
	int flags = cv.Flags;
	if (flags & FCVAR_CHEAT)
		cv.Flags = flags & ~FCVAR_CHEAT;

	cv.SetString(value, true, false);

	if (flags & FCVAR_CHEAT)
		cv.Flags = flags;
}

void LoadDetours()
{
	GameData gd = new GameData(GAMEDATA);
	if (gd == null)
	{
		LogError("Could not load gamedata file: %s.txt; rule detours disabled (convars still applied).", GAMEDATA);
		return;
	}

	g_hDetour_IsVersusMode = CreateDetour(gd, SEG_IS_VERSUS, Hook_IsVersusMode);
	g_hDetour_IsCoopMode = CreateDetour(gd, SEG_IS_COOP, Hook_IsCoopMode);
	g_hDetour_HasPCZ = CreateDetour(gd, SEG_HAS_PCZ, Hook_HasPlayerControlledZombies);
	g_hDetour_HasDifficulty = CreateDetour(gd, SEG_HAS_DIFFICULTY, Hook_HasConfigurableDifficultySetting);
	g_hDetour_GetDifficulty = CreateDetour(gd, SEG_GET_DIFFICULTY, Hook_GetDifficulty);
	g_hDetour_GetGameModeBase = CreateDetour(gd, SEG_GET_GAME_MODE_BASE, Hook_GetGameModeBase);

	delete gd;
}

Handle CreateDetour(GameData gd, const char[] name, DHookCallback callback)
{
	Handle hDetour = DHookCreateFromConf(gd, name);
	if (hDetour == null)
	{
		LogError("Missing detour setup \"%s\" in %s.txt", name, GAMEDATA);
		return null;
	}
	if (!DHookEnableDetour(hDetour, false, callback))
	{
		LogError("Failed to enable detour \"%s\"", name);
		return null;
	}
	return hDetour;
}

// Anne.vpk 把 coop 的 base 改成了 versus：IsVersusMode() 会返回 true，IsCoopMode() 返回 false
MRESReturn Hook_IsVersusMode(Address pThis, DHookReturn hReturn)
{
	if (!g_bAnneCoopActive)
		return MRES_Ignored;

	hReturn.Value = 1;
	return MRES_Override;
}

MRESReturn Hook_IsCoopMode(Address pThis, DHookReturn hReturn)
{
	if (!g_bAnneCoopActive)
		return MRES_Ignored;

	hReturn.Value = 0;
	return MRES_Override;
}

// Anne.vpk 在 coop 里设置 "playercontrolledzombies" "1"
MRESReturn Hook_HasPlayerControlledZombies(Address pThis, DHookReturn hReturn)
{
	if (!g_bAnneCoopActive)
		return MRES_Ignored;

	hReturn.Value = 1;
	return MRES_Override;
}

// 相当于 gamemodes.txt 里 coop 模式加上 "hasdifficulty" "0"：
// 关闭可配置难度，避免难度被改高后影响普通感染者伤害等难度相关数值
MRESReturn Hook_HasConfigurableDifficultySetting(Address pThis, DHookReturn hReturn)
{
	if (!g_bAnneCoopActive)
		return MRES_Ignored;

	hReturn.Value = 0;
	return MRES_Override;
}

// 对抗模式的难度固定为 Normal(1)：普通感染者(小ss)伤害等难度相关数值都按 Normal 计算
// 例如普通感染者正面抓击: Easy 1 / Normal(对抗) 2 / Advanced 5 / Expert 20
MRESReturn Hook_GetDifficulty(DHookReturn hReturn)
{
	if (!g_bAnneCoopActive)
		return MRES_Ignored;

	hReturn.Value = 1;	// DifficultyType::Normal
	return MRES_Override;
}

// 相当于 Anne.vpk 里 gamemodes.txt 的 coop 块写 "base" "versus"：
// 让 CDirector::GetGameModeBase() 返回 "versus"，这样 left4dhooks 的
// L4D_IsVersusMode()/L4D_GetGameModeType() 等也会认为当前是对抗模式，
// versus_coop_mode 的 map_transition 过关换图逻辑才不会被 if (!L4D_IsVersusMode()) 拦掉。
MRESReturn Hook_GetGameModeBase(Address pThis, DHookReturn hReturn)
{
	if (!g_bAnneCoopActive)
		return MRES_Ignored;

	hReturn.SetString("versus");
	return MRES_Supercede;
}