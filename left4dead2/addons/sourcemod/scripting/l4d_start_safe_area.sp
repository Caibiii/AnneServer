#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <dhooks>

#define PLUGIN_VERSION  "1.2"
#define GAMEDATA        "l4d2_start_safe_area"
#define LIST_MAXLEN     1024
#define TOKEN_MAXLEN    64

ConVar g_cvMaps;
ConVar g_cvRadius;
ConVar g_cvTimeout;
ConVar g_cvClean;
ConVar g_cvDebug;

DynamicDetour g_hLeaveDetour;

Handle g_hWatch;
bool   g_bMapEnabled;
bool   g_bGateClosed;
bool   g_bArmed;
float  g_fCenter[3];
float  g_fArmTime;
int    g_iHits;

public Plugin myinfo =
{
	name        = "Start Safe Area",
	author      = "洛琪",
	description = "强制游戏将开局出生点周围区域判定为安全区,以保证玩家安全(仅在 safe_area_map 指定的地图生效)",
	version     = PLUGIN_VERSION,
	url         = "https://steamcommunity.com/profiles/76561198812009299/"
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	if (GetEngineVersion() != Engine_Left4Dead2)
	{
		strcopy(error, err_max, "Plugin only supports Left 4 Dead 2.");
		return APLRes_SilentFailure;
	}
	return APLRes_Success;
}

public void OnPluginStart()
{
	char path[PLATFORM_MAX_PATH];
	BuildPath(Path_SM, path, sizeof path, "gamedata/%s.txt", GAMEDATA);
	if (!FileExists(path))
		SetFailState("Missing required file: \"%s\".", path);

	Handle conf = LoadGameConfigFile(GAMEDATA);
	if (conf == null)
		SetFailState("Failed to load \"%s.txt\" gamedata.", GAMEDATA);

	g_hLeaveDetour = DynamicDetour.FromConf(conf, "CheckForSurvivorsLeavingSafeArea");
	if (g_hLeaveDetour == null)
		SetFailState("Failed to setup detour for CheckForSurvivorsLeavingSafeArea");

	if (!g_hLeaveDetour.Enable(Hook_Pre, Detour_CheckLeave))
		SetFailState("Failed to detour for CheckForSurvivorsLeavingSafeArea");

	delete conf;

	g_cvMaps    = CreateConVar("safe_area_map", "", "启用插件的地图白名单,留空=不启用任何地图;逗号/空格分隔,支持通配符*和?,也可只写前缀(如 c1m1);!前缀用于剔除(如 *,!c1m1_hotel)", FCVAR_NOTIFY);
	g_cvRadius  = CreateConVar("safe_area", "800.0", "出生点周围半径(单位), 超出即认为已离开安全区", FCVAR_NOTIFY, true, 100.0, true, 4000.0);
	g_cvTimeout = CreateConVar("safe_timeout", "45.0", "最长封锁时间(秒), 防止判定异常导致卡关; 0=不限制", FCVAR_NOTIFY, true, 0.0, true, 600.0);
	g_cvClean   = CreateConVar("safe_clean", "1", "封锁期间是否清掉安全区内的普通感染者", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_cvDebug   = CreateConVar("safe_debug", "1", "是否把状态写入 sourcemod/logs 便于排查", FCVAR_NOTIFY, true, 0.0, true, 1.0);

	HookConVarChange(g_cvMaps, OnMapsChanged);
	RegAdminCmd("sm_safe_area_map", Cmd_SafeAreaMap, ADMFLAG_GENERIC,
		"查看或设置启用插件的地图列表(留空=不启用); 用法: sm_safe_area_map <地图1,地图2,...> | clear");

	HookEvent("round_start",  Event_RoundStart,  EventHookMode_PostNoCopy);
	HookEvent("player_spawn", Event_PlayerSpawn, EventHookMode_Post);
}

public void OnMapStart()
{
	g_bMapEnabled = IsMapEnabled();

	if (g_bMapEnabled)
	{
		CloseGate("地图加载");
	}
	else
	{
		ResetState();
		if (g_cvDebug.BoolValue)
		{
			char map[64];
			char list[LIST_MAXLEN];
			GetCurrentMap(map, sizeof map);
			g_cvMaps.GetString(list, sizeof list);
			if (list[0] == '\0')
				LogMessage("[StartSafeArea] safe_area_map 为空, 本插件不启用");
			else
				LogMessage("[StartSafeArea] 当前地图 \"%s\" 不在 safe_area_map 列表中, 本图不启用", map);
		}
	}
}

public void OnMapEnd()
{
	ResetState();
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	if (!g_bMapEnabled)
		return;

	CloseGate("回合开始");
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
	if (!g_bMapEnabled || !g_bGateClosed || g_bArmed)
		return;

	int client = GetClientOfUserId(event.GetInt("userid"));
	if (!IsUsableSurvivor(client))
		return;

	float pos[3];
	GetClientAbsOrigin(client, pos);
	if (!IsValidPos(pos))
		return;

	ArmGate(pos, client);
}

public void OnMapsChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
	g_bMapEnabled = IsMapEnabled();

	if (g_bMapEnabled)
	{
		// 当前地图被加入列表: 地图/回合若已开始, 立即开始封锁
		if (!g_bGateClosed)
			CloseGate("safe_area_map 变更");
	}
	else if (g_bGateClosed)
	{
		OpenGate("当前地图已被排除出 safe_area_map");
		ResetState();
	}
}

Action Timer_Watch(Handle timer)
{
	if (!g_bMapEnabled)
	{
		OpenGate("当前地图不在 safe_area_map 列表中");
		return Plugin_Stop;
	}

	if (!g_bArmed)
	{
		int client = FindAliveSurvivor();
		if (client == 0)
			return Plugin_Continue;

		float pos[3];
		GetClientAbsOrigin(client, pos);
		if (!IsValidPos(pos))
			return Plugin_Continue;

		ArmGate(pos, client);
		return Plugin_Continue;
	}

	if (AnySurvivorEscaped())
	{
		OpenGate("有生还者离开安全区");
		return Plugin_Stop;
	}

	if (g_cvClean.BoolValue)
		CleanCommons();

	if (g_cvTimeout.FloatValue > 0.0 && (GetGameTime() - g_fArmTime) > g_cvTimeout.FloatValue)
	{
		OpenGate("超过最长封锁时间");
		return Plugin_Stop;
	}

	return Plugin_Continue;
}

public MRESReturn Detour_CheckLeave(DHookReturn hReturn)
{
	if (!g_bMapEnabled || !g_bGateClosed)
		return MRES_Ignored;

	g_iHits++;
	hReturn.Value = 0;
	return MRES_Supercede;
}

public Action Cmd_SafeAreaMap(int client, int args)
{
	if (args == 0)
	{
		char list[LIST_MAXLEN];
		g_cvMaps.GetString(list, sizeof list);

		if (list[0] == '\0')
		{
			ReplyToCommand(client, "[StartSafeArea] safe_area_map 为空: 所有地图都不启用 (当前地图%s)", g_bMapEnabled ? "已启用" : "未启用");
		}
		else
		{
			ReplyToCommand(client, "[StartSafeArea] safe_area_map = \"%s\" (当前地图%s)", list, g_bMapEnabled ? "已启用" : "未启用");
		}
		return Plugin_Handled;
	}

	char buffer[LIST_MAXLEN];
	char arg[TOKEN_MAXLEN];
	buffer[0] = '\0';

	for (int i = 1; i <= args; i++)
	{
		GetCmdArg(i, arg, sizeof arg);
		TrimString(arg);
		if (arg[0] == '\0')
			continue;

		if (buffer[0] != '\0')
			StrCat(buffer, sizeof buffer, ",");
		StrCat(buffer, sizeof buffer, arg);
	}

	if (StrEqual(buffer, "clear", false) || StrEqual(buffer, "reset", false) || StrEqual(buffer, "off", false))
		buffer[0] = '\0';

	g_cvMaps.SetString(buffer);

	if (buffer[0] == '\0')
	{
		ReplyToCommand(client, "[StartSafeArea] safe_area_map 已清空: 所有地图都不启用");
	}
	else
	{
		ReplyToCommand(client, "[StartSafeArea] safe_area_map 已更新为 \"%s\"", buffer);
	}
	return Plugin_Handled;
}

void CloseGate(const char[] reason)
{
	KillWatch();
	g_bGateClosed = true;
	g_bArmed      = false;
	g_fArmTime    = 0.0;
	g_iHits       = 0;
	ResetCenter();

	g_hWatch = CreateTimer(0.2, Timer_Watch, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);

	if (g_cvDebug.BoolValue)
		LogMessage("[StartSafeArea] 开始封锁(%s)", reason);
}

void OpenGate(const char[] reason)
{
	if (g_cvDebug.BoolValue)
		LogMessage("[StartSafeArea] 解除封锁: %s (武装=%d, 封锁期间拦下导演判定 %d 次)", reason, g_bArmed, g_iHits);

	g_bGateClosed = false;
	KillWatch();
}

void ResetState()
{
	KillWatch();
	g_bGateClosed = false;
	g_bArmed      = false;
	g_fArmTime    = 0.0;
	g_iHits       = 0;
	ResetCenter();
}

void ArmGate(const float pos[3], int client)
{
	g_fCenter[0] = pos[0];
	g_fCenter[1] = pos[1];
	g_fCenter[2] = pos[2];
	g_bArmed     = true;
	g_fArmTime   = GetGameTime();

	if (g_cvDebug.BoolValue)
		LogMessage("[StartSafeArea] 锁定出生点 %.0f %.0f %.0f (来自玩家 %N)", pos[0], pos[1], pos[2], client);
}

void KillWatch()
{
	if (g_hWatch != null)
	{
		KillTimer(g_hWatch);
		g_hWatch = null;
	}
}

void ResetCenter()
{
	g_fCenter[0] = 0.0;
	g_fCenter[1] = 0.0;
	g_fCenter[2] = 0.0;
}

// 取出下一个逗号分隔项(分隔符已规范化), 自动去掉首尾空白
bool NextToken(const char[] list, int &pos, char[] out, int maxlen)
{
	int len = strlen(list);

	while (pos < len && list[pos] == ',')
		pos++;

	if (pos >= len)
		return false;

	int start = pos;
	while (pos < len && list[pos] != ',')
		pos++;

	int n = pos - start;
	if (n > maxlen - 1)
		n = maxlen - 1;

	for (int i = 0; i < n; i++)
		out[i] = list[start + i];
	out[n] = '\0';
	TrimString(out);

	return true;
}

bool IsMapEnabled()
{
	char list[LIST_MAXLEN];
	g_cvMaps.GetString(list, sizeof list);

	// 统一分隔符: 逗号 / 分号 / 竖线 / 制表符 / 空格 一律视为逗号
	for (int i = 0; list[i] != '\0'; i++)
	{
		switch (list[i])
		{
			case ';', '|', '\t', ' ':
				list[i] = ',';
		}
	}

	// safe_area_map 留空(或只有分隔符) = 不启用任何地图
	bool hasContent = false;
	for (int i = 0; list[i] != '\0'; i++)
	{
		if (list[i] != ',')
		{
			hasContent = true;
			break;
		}
	}
	if (!hasContent)
		return false;

	bool included = false;
	bool excluded = false;

	int pos = 0;
	char pattern[TOKEN_MAXLEN];
	while (NextToken(list, pos, pattern, sizeof pattern))
	{
		bool negate = false;
		if (pattern[0] == '!')
		{
			char trimmed[TOKEN_MAXLEN];
			strcopy(trimmed, sizeof trimmed, pattern[1]);
			TrimString(trimmed);
			strcopy(pattern, sizeof pattern, trimmed);
			negate = true;
		}
		if (pattern[0] == '\0')
			continue;

		if (!MapMatches(pattern))
			continue;

		if (negate)
			excluded = true;
		else
			included = true;
	}

	// 白名单: 必须在列表里命中且没被 ! 排除
	if (excluded)
		return false;

	return included;
}

bool MapMatches(const char[] pattern)
{
	char map[64];
	GetCurrentMap(map, sizeof map);
	if (map[0] == '\0')
		return false;

	if (StrContains(pattern, "*") == -1 && StrContains(pattern, "?") == -1)
	{
		if (StrEqual(map, pattern, false))
			return true;

		// 允许只写地图前缀, 例如 c1m1 匹配 c1m1_hotel
		int len = strlen(pattern);
		if (strlen(map) > len && map[len] == '_' && StartsWith(map, pattern))
			return true;

		return false;
	}

	return WildMatch(pattern, map);
}

bool StartsWith(const char[] str, const char[] prefix)
{
	int len = strlen(prefix);
	if (strlen(str) <= len)
		return false;

	for (int i = 0; i < len; i++)
	{
		if (Lower(str[i]) != Lower(prefix[i]))
			return false;
	}
	return true;
}

// 支持 * 和 ? 的通配符匹配, 忽略大小写
bool WildMatch(const char[] pattern, const char[] text)
{
	int p = 0, t = 0;
	int star = -1, mark = 0;
	int plen = strlen(pattern);
	int tlen = strlen(text);

	while (t < tlen)
	{
		if (p < plen && (pattern[p] == '?' || Lower(pattern[p]) == Lower(text[t])))
		{
			p++;
			t++;
		}
		else if (p < plen && pattern[p] == '*')
		{
			star = p++;
			mark = t;
		}
		else if (star != -1)
		{
			p = star + 1;
			t   = ++mark;
		}
		else
		{
			return false;
		}
	}

	while (p < plen && pattern[p] == '*')
		p++;

	return (p == plen);
}

stock char Lower(char c)
{
	return (c >= 'A' && c <= 'Z') ? (c + 32) : c;
}

bool IsUsableSurvivor(int client)
{
	return (client > 0 && client <= MaxClients && IsClientInGame(client) && GetClientTeam(client) == 2 && IsPlayerAlive(client));
}

bool IsValidPos(const float pos[3])
{
	return !(pos[0] == 0.0 && pos[1] == 0.0 && pos[2] == 0.0);
}

int FindAliveSurvivor()
{
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsUsableSurvivor(i))
			return i;
	}
	return 0;
}

bool AnySurvivorEscaped()
{
	float radius = g_cvRadius.FloatValue;
	float limit  = radius * radius;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsUsableSurvivor(i))
			continue;

		// 处于观察者视角的单位不作为判定依据
		if (GetEntPropEnt(i, Prop_Send, "m_hViewEntity") != -1)
			continue;

		float pos[3];
		GetClientAbsOrigin(i, pos);
		if (GetVectorDistance(pos, g_fCenter, true) > limit)
			return true;
	}
	return false;
}

void CleanCommons()
{
	float radius = g_cvRadius.FloatValue;
	float limit  = radius * radius;

	int entity = -1;
	while ((entity = FindEntityByClassname(entity, "infected")) != -1)
	{
		float pos[3];
		GetEntPropVector(entity, Prop_Send, "m_vecOrigin", pos);
		if (GetVectorDistance(pos, g_fCenter, true) <= limit)
			AcceptEntityInput(entity, "Kill");
	}
}
