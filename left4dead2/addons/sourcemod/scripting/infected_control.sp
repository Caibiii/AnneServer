#pragma semicolon 1
#pragma tabsize 0
#pragma newdecls required
#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <left4dhooks>
#undef REQUIRE_PLUGIN
#define CVAR_FLAG FCVAR_NOTIFY
#define TEAM_SURVIVOR 2
#define TEAM_INFECTED 3
#define NAV_SEARCH_RANGE 250.0
#define MIN_SPAWN_POS_DISTANCE 100.0
#define MAX_CLIENTS MAXPLAYERS + 1
#define TOTAL_ENTITY_LIMIT 28
#define GAMEDATA "spawn_infected_nolimit"

#define MODEL_SMOKER "models/infected/smoker.mdl"
#define MODEL_BOOMER "models/infected/boomer.mdl"
#define MODEL_HUNTER "models/infected/hunter.mdl"
#define MODEL_SPITTER "models/infected/spitter.mdl"
#define MODEL_JOCKEY "models/infected/jockey.mdl"
#define MODEL_CHARGER "models/infected/charger.mdl"

// ===== 刷点距离、卡死检测与位置筛选参数 =====
const float SURVIVOR_DIST_THRESHOLD = 400.0; // 非领头生还者附近收集导航区的距离。
const float STUCK_MOVE_THRESHOLD = 100.0; // 两次检测间位移小于该值，视为可能卡死。
const int STUCK_COUNT_STEP = 5;            // 每次疑似卡死增加的计数。
const float SPAWN_DIST_DEFAULT = 500.0;    // 每轮寻找刷点的初始距离。
const float SPAWN_Z_OFFSET = 45.0;         // 站立状态可见性检测的射线高度偏移。
const float CROUCH_SPAWN_Z_OFFSET = 25.0;  // 高处的备选检测使用更低的蹲姿射线高度。
const float HIGH_SPAWN_HEIGHT = 100.0;     // 刷点高出最近生还者该高度时启用高处补偿。
const float HIGH_PATH_COMPENSATION_MULT = 2.0; // 高差折算为寻路距离上限的倍率。
const float HIGH_PATH_COMPENSATION_MAX = 400.0;  // 高处寻路补偿的最大值。
const float LOW_SPAWN_WEIGHT = 0.10;       // 明显低于生还者的候选点权重。
const float VERY_LOW_SPAWN_WEIGHT = 0.05;  // 极低处候选点权重，降低不可达位置的优先级。

const float SPAWN_DIST_STEP = 100.0;       // 找不到足够刷点时，每次扩大搜索距离。
const float RESPAWN_DELAY_MULT = 1.5;      // 计算复活间隔时使用的基础倍率。
const float KICK_BOT_DELAY = 0.2;          // 特感死亡后延迟清理 Bot，避开死亡事件处理过程。
// 自动破坏特感附近的门，减少被门阻挡造成的卡死。
const float DOOR_DAMAGE_DIST = 120.0;
const float DOOR_DAMAGE = 1200.0;
#define DOOR_DMG_TYPE (1 << 1)

#define BOT_SOLID_FLAGS 16
#define BOT_MOVETYPE_WALK 2

#define NAME_CreateSmoker "NextBotCreatePlayerBot<Smoker>"
#define NAME_CreateBoomer "NextBotCreatePlayerBot<Boomer>"
#define NAME_CreateHunter "NextBotCreatePlayerBot<Hunter>"
#define NAME_CreateSpitter "NextBotCreatePlayerBot<Spitter>"
#define NAME_CreateJockey "NextBotCreatePlayerBot<Jockey>"
#define NAME_CreateCharger "NextBotCreatePlayerBot<Charger>"
#define NAME_InfectedAttackSurvivorTeam "Infected::AttackSurvivorTeam"

public Plugin myinfo = {
    name = "Direct InfectedSpawn",
    author = "Caibiii",
    description = "特感刷新控制，传送落后特感（换图崩溃加固版）",
    version = "2026.11.29",
    url = "https://github.com/Caibiii/AnneServer"
};

// ===== Gamedata 与引擎函数句柄 =====
Handle hConf = null; // spawn_infected_nolimit.txt 游戏配置文件。
static Handle hCreateSmoker = null, hCreateBoomer = null, hCreateHunter = null;
static Handle hCreateSpitter = null, hCreateJockey = null, hCreateCharger = null; // 六类特感的 NextBot 创建函数。
static Handle hInfectedAttackSurvivorTeam = null; // 调用特感主动进攻生还者的引擎函数。

// ===== 插件配置 =====
ConVar h_Cvar_SiLimit, h_Cvar_SiInterval, h_Cvar_SpawnMinDist, h_Cvar_Alone, h_Cvar_Hunter, ReturnBlood, Hud_Text;
ConVar h_Cvar_MaxProcessPerFrame, h_Cvar_NavAreaScanPerFrame, h_Cvar_PathBuildPerFrame, h_Cvar_StuckMaxCount, h_Cvar_SpawnDistMax;
ConVar h_Cvar_WeakSiThreshold; // l4d_infected_limit 低于该值时禁止生成 Boomer/Spitter。
ConVar h_Cvar_SvPressureMs, h_Cvar_SvCriticalMs, h_Cvar_SvRecoverMs, h_Cvar_SvRecoverDelay; // 服务器帧耗时压力与恢复阈值。

// ===== 刷点缓存与任务队列 =====
ArrayList h_ArrayList_NearAreas, h_ArrayList_AvailableInfectedClasses, h_ArrayList_AllNavAreas; // 附近导航区、可抽特感类型、全图有效导航区。
ArrayList h_ArrayList_ValidSpawnPositions;       // 已通过可见性、距离及寻路验证的候选点。
StringMap h_Map_PathFailCache;                   // 记录失败寻路，避免反复计算同一对导航区。
float g_f_NextRespawnTime = -1.0;                // 下一批特感的游戏时间，负数表示未安排。

// ===== 分帧任务与性能控制状态 =====
static bool g_b_FrameTaskLock = false;           // 防止重复启动附近导航区扫描任务。
static int g_i_ValidAreaScanIdx = 0;             // 候选刷点筛选的处理进度。
static bool g_b_IsFindingSpawnArea = false;      // OnGameFrame 是否正在分帧筛选刷点。
int g_i_SiLimit = 0, g_i_InfectedStuckCount[MAX_CLIENTS] = {0}, g_i_TeleportQueueIndex = 0, g_i_MaxSpawnCount = 0; // 特感上限、各 Bot 卡死计数、待重刷数、待新生成数。
int g_i_NearAreaScanIdx = 0;                     // 全图导航区扫描的处理进度。
int g_i_FirstSpawnRetry = 0;                     // 首次刷特等待游戏状态就绪的重试次数。
int g_i_MaxProcessPerFrame = 15, g_i_NavAreaScanPerFrame = 400, g_i_PathBuildPerFrame = 20, g_i_StuckMaxCount = 50; // 配置中的每帧工作量及卡死上限。
int g_i_WeakSiThreshold = 4; // l4d_infected_limit 低于该值时不上 Boomer/Spitter，0 表示关闭该限制。
int g_i_DynamicPathBuildPerFrame = 20, g_i_DynamicNavAreaScanPerFrame = 800; // 根据服务器负载动态调整后的每帧工作量。
float g_f_SvPressureMs = 10.53, g_f_SvCriticalMs = 11.11, g_f_SvRecoverMs = 10.53, g_f_SvRecoverDelay = 1.0;
float g_f_LastGameFrameTime = 0.0, g_f_SmoothedFrameMs = 0.0, g_f_SvRecoveryStartTime = 0.0; // 上帧时间、平滑帧耗时、开始恢复性能的时间。
float g_f_SpawnDistMax = 1250.0;
float g_f_SpawnDistance = 0.0, g_f_SpawnInterval = 0.0, g_f_SpawnMinDistance = 0.0; // 当前搜索半径、基础复活间隔、最小刷点距离。
float g_f_InfectedLastPos[MAX_CLIENTS][3];       // 各特感上次检测时的位置，用于判断位移。
bool g_b_IsLateSpawn = false;                    // 本批生成结束后是否开始安排下一次复活。

// 地图就绪标记：只有导航区地址有效时才允许刷点 / 寻路 / 调引擎函数
static bool g_bMapReady = false;
static int g_i_NavInitRetry = 0;

char g_sz_InfectedNames[][] = {"", "smoker", "boomer", "hunter", "spitter", "jockey", "charger"};

// 插件加载：创建全部缓存，初始化引擎函数、配置项、事件监听和运行时参数。
public void OnPluginStart() {
    h_ArrayList_NearAreas = new ArrayList();
    h_ArrayList_AvailableInfectedClasses = new ArrayList();
    h_ArrayList_AllNavAreas = new ArrayList();
    h_ArrayList_ValidSpawnPositions = new ArrayList(3);
    h_Map_PathFailCache = new StringMap();
    GetGamedata();
    RegisterConVars();
    HookGameEvents();
    LoadConVarValues();
}

// 插件卸载：释放动态容器与 Gamedata 句柄，避免残留资源。
public void OnPluginEnd()
{
    delete h_ArrayList_NearAreas;
    delete h_ArrayList_AvailableInfectedClasses;
    delete h_ArrayList_AllNavAreas;
    delete h_ArrayList_ValidSpawnPositions;
    delete h_Map_PathFailCache;
	delete hConf;
}

// 地图开始：清空旧回合状态、预载模型，并启动导航初始化和周期卡死检测。
public void OnMapStart()
{
	if (SpawnCountdown_IsRunning())
	{
		SpawnCountdown_Stop();
	} 
    g_bMapReady = false;
    g_i_NavInitRetry = 0;
    ResetPluginStatus(true);
	h_ArrayList_AllNavAreas.Clear();
	// 关键修复：导航区不能在 OnMapStart 内直接抓取（官方要求 OnMapStart 之后至少 1 帧），
	// 旧写法拿到的 NavArea 地址无效，之后一读属性就随机崩服。
    PrecacheInfectedModels();
	CreateTimer(0.2, Timer_InitNavAreas, _, TIMER_FLAG_NO_MAPCHANGE);
	CreateTimer(0.5, Timer_CheckInfectedStuck, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

// 导航区收集：等地图真正跑起来再取，拿到的才是有效地址
public Action Timer_InitNavAreas(Handle h_Timer)
{
    h_ArrayList_AllNavAreas.Clear();
    L4D_GetAllNavAreas(h_ArrayList_AllNavAreas);

    if (h_ArrayList_AllNavAreas.Length == 0)
    {
        if (++g_i_NavInitRetry <= 3)
        {
            CreateTimer(1.0, Timer_InitNavAreas, _, TIMER_FLAG_NO_MAPCHANGE);
        }
        else
        {
            LogError("[InfectedControl] 导航区列表为空，本图特感刷点不可用");
        }
        return Plugin_Stop;
    }

    g_bMapReady = true;
    g_i_NavInitRetry = 0;

    // 剔除避让区 / 检查点区 / 电梯区，必须在导航区就绪之后做
    CreateTimer(2.0, Timer_ProcessSafeAreaNavAreas, _, TIMER_FLAG_NO_MAPCHANGE);
    return Plugin_Stop;
}

// 换图瞬间就关掉所有刷点 / 寻路入口，避免旧地图 NavArea 地址被继续解引用
public void OnMapEnd()
{
    g_bMapReady = false;
    ResetPluginStatus();
}

// 注册所有 ConVar；AddChangeHook 用于修改配置后立即同步到运行变量。
void RegisterConVars()
{
	Hud_Text = CreateConVar("Hud_Text", "0", "是否开启HUD", CVAR_FLAG, true, 0.0, true, 1.0);
	ReturnBlood = CreateConVar("ReturnBlood", "0", "是否开启杀特回血2HP", CVAR_FLAG, true, 0.0, true, 1.0);
	h_Cvar_Alone = CreateConVar("AloneMode", "0", "是否开启单人装逼模式", CVAR_FLAG, true, 0.0, true, 1.0);
	h_Cvar_Hunter = CreateConVar("HunterMode", "0", "是否开启Hunter模式", CVAR_FLAG, true, 0.0, true, 1.0);
    h_Cvar_SiLimit = CreateConVar("l4d_infected_limit", "6", "一次刷出多少特感", CVAR_FLAG, true, 0.0);
    h_Cvar_SiInterval = CreateConVar("versus_special_respawn_interval", "16.0", "对抗模式下刷特基础时间；以6特×1.5为基准，每增减1特倍率增减0.1", CVAR_FLAG, true, 0.0);
    h_Cvar_SpawnMinDist = CreateConVar("spawn_min_dist", "250.0", "刷特最近距离设定", CVAR_FLAG, true, 0.0);
    h_Cvar_SiInterval.AddChangeHook(OnSpawnIntervalChanged);
    h_Cvar_SiLimit.AddChangeHook(OnSiLimitChanged);
    h_Cvar_SpawnMinDist.AddChangeHook(OnSpawnMinDistChanged);
    h_Cvar_MaxProcessPerFrame = CreateConVar("max_process_per_frame", "20", "每帧处理候选刷点数量上限(性能)", CVAR_FLAG, true, 1.0, true, 100.0);
    h_Cvar_NavAreaScanPerFrame = CreateConVar("nav_area_scan_per_frame", "800", "每帧扫描附近导航区域数量上限(性能)", CVAR_FLAG, true, 1.0, true, 2000.0);
    h_Cvar_PathBuildPerFrame = CreateConVar("path_build_per_frame", "20", "每帧导航路径计算次数上限", CVAR_FLAG, true, 1.0, true, 100.0);
    h_Cvar_SvPressureMs = CreateConVar("spawn_sv_pressure_ms", "10.53", "服务器低于95FPS时每帧寻路固定降至5次(帧耗时毫秒)", CVAR_FLAG, true, 1.0, true, 200.0);
    h_Cvar_SvCriticalMs = CreateConVar("spawn_sv_critical_ms", "11.11", "服务器低于90FPS时每帧寻路固定降至1次(帧耗时毫秒)", CVAR_FLAG, true, 1.0, true, 200.0);
    h_Cvar_SvRecoverMs = CreateConVar("spawn_sv_recover_ms", "10.53", "服务器高于95FPS时恢复正常寻路次数(帧耗时毫秒)", CVAR_FLAG, true, 1.0, true, 200.0);
    h_Cvar_SvRecoverDelay = CreateConVar("spawn_sv_recover_delay", "0.5", "FPS持续高于95多少秒后恢复正常找位压力", CVAR_FLAG, true, 0.0, true, 60.0);
    h_Cvar_StuckMaxCount = CreateConVar("stuck_max_count", "50", "特感卡住计数上限，超过后传送重刷", CVAR_FLAG, true, 1.0, true, 500.0);
    h_Cvar_SpawnDistMax = CreateConVar("spawn_dist_max", "1250.0", "刷特距离上限，超过后重置为默认距离", CVAR_FLAG, true, 100.0, true, 5000.0);
    h_Cvar_WeakSiThreshold = CreateConVar("si_weak_spawn_threshold", "4", "l4d_infected_limit 低于该值时不再生成 Boomer/Spitter，0 = 关闭该限制", CVAR_FLAG, true, 0.0, true, 16.0);
    h_Cvar_MaxProcessPerFrame.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_NavAreaScanPerFrame.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_PathBuildPerFrame.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_SvPressureMs.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_SvCriticalMs.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_SvRecoverMs.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_SvRecoverDelay.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_StuckMaxCount.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_SpawnDistMax.AddChangeHook(OnPerfCvarsChanged);
    h_Cvar_WeakSiThreshold.AddChangeHook(OnPerfCvarsChanged);
}

// 监听死亡和回合事件，分别负责 Bot 清理、开局重置及回合结束停刷。
void HookGameEvents() {
    HookEvent("player_death", OnPlayerDeath, EventHookMode_PostNoCopy);
    HookEvent("round_start", OnRoundStart, EventHookMode_PostNoCopy);
    HookEvent("finale_win", OnRoundEnd, EventHookMode_PostNoCopy);
    HookEvent("map_transition", OnRoundEnd, EventHookMode_PostNoCopy);
    HookEvent("mission_lost", OnRoundEnd, EventHookMode_PostNoCopy);
}

// 首位生还者离开安全区的回调：停止旧倒计时，并安排立即首刷。
public Action L4D_OnFirstSurvivorLeftSafeArea(int client)
{
	g_f_NextRespawnTime = -1.0;
	if (SpawnCountdown_IsRunning())
	{
		SpawnCountdown_Stop();
	}
	// 离开安全区立即首刷，不经过 0.5 秒计时器粒度
	g_i_FirstSpawnRetry = 0;
	CreateTimer(0.0, Timer_InstantFirstSpawn, _, TIMER_FLAG_NO_MAPCHANGE);
	return Plugin_Continue;
}

// 离开安全区后尽快触发首刷；若游戏尚未标记离开状态则短暂重试，
// 多次失败后回退到原来的 0.5 秒计时器逻辑，保证不会漏刷。
public Action Timer_InstantFirstSpawn(Handle h_Timer)
{
	if (!g_bMapReady)
	{
		return Plugin_Stop;
	}
	if (!L4D_HasAnySurvivorLeftSafeArea())
	{
		if (++g_i_FirstSpawnRetry <= 10)
		{
			CreateTimer(0.1, Timer_InstantFirstSpawn, _, TIMER_FLAG_NO_MAPCHANGE);
		}
		else
		{
			g_f_NextRespawnTime = GetGameTime();
		}
		return Plugin_Stop;
	}
	g_i_FirstSpawnRetry = 0;
	TriggerNewInfectedSpawn();
	return Plugin_Stop;
}

// 清理全图导航区缓存：移除无效地址，以及避让区、检查点和电梯区域。
public Action Timer_ProcessSafeAreaNavAreas(Handle h_Timer) {
    if (!g_bMapReady)
    {
        return Plugin_Stop;
    }
    for (int i = h_ArrayList_AllNavAreas.Length - 1; i >= 0; i--)
	{
        Address h_NavArea = h_ArrayList_AllNavAreas.Get(i);
        if (h_NavArea == Address_Null)
		{
			h_ArrayList_AllNavAreas.Erase(i);
			continue;
		}
        if ((L4D_GetNavArea_AttributeFlags(h_NavArea) & NAV_BASE_AVOID) || L4D_GetNavArea_SpawnAttributes(h_NavArea) & NAV_SPAWN_CHECKPOINT || L4D_NavArea_GetElevator(h_NavArea) > 0)
		{
            h_ArrayList_AllNavAreas.Erase(i);
			
        }
    }
    return Plugin_Stop;
}

// 第一阶段：分帧扫描全图导航区，收集领头生还者搜索半径内、其他生还者附近的区域。
// 每帧只处理限定数量，处理完后进入候选刷点精细筛选。
stock void FindSurvivorNearNavAreas()
{
    if (!g_bMapReady)
    {
        g_b_FrameTaskLock = false;
        g_b_IsFindingSpawnArea = false;
        return;
    }
    if (g_i_NearAreaScanIdx == 0)
	{
        h_ArrayList_NearAreas.Clear();
    }
    int i_ProcessedCount = 0;
    float f_SpawnPos[3];
    int i_TargetSurvivor = GetFirstValidSurvivor();
    int i_Survivors[MAX_CLIENTS], i_SurvivorCount = 0;
    float f_SurvivorPositions[MAX_CLIENTS][3];
    for (int i_Survivor = 1; i_Survivor <= MaxClients; i_Survivor++)
	{
		if (!IsValidSurvivor(i_Survivor) || !IsPlayerAlive(i_Survivor) || IsSurvivorPinned(i_Survivor)) continue;
		i_Survivors[i_SurvivorCount] = i_Survivor;
		GetClientAbsOrigin(i_Survivor, f_SurvivorPositions[i_SurvivorCount]);
		i_SurvivorCount++;
	}
    while (g_i_NearAreaScanIdx < h_ArrayList_AllNavAreas.Length && i_ProcessedCount < g_i_DynamicNavAreaScanPerFrame)
    {
        Address h_NavArea = h_ArrayList_AllNavAreas.Get(g_i_NearAreaScanIdx);
        if (h_NavArea == Address_Null)
		{
			g_i_NearAreaScanIdx++;
			i_ProcessedCount++;
			continue;
		}
		L4D_FindRandomSpot(h_NavArea, f_SpawnPos);
        for (int i_SurvivorIdx = 0; i_SurvivorIdx < i_SurvivorCount; i_SurvivorIdx++)
		{
            int i_Survivor = i_Survivors[i_SurvivorIdx];
            float f_DistThreshold = (i_Survivor == i_TargetSurvivor) ? g_f_SpawnDistance : SURVIVOR_DIST_THRESHOLD;
            if (GetVectorDistance(f_SpawnPos, f_SurvivorPositions[i_SurvivorIdx]) < f_DistThreshold)
            {
                h_ArrayList_NearAreas.Push(h_NavArea);
                break;
            }
        }
        g_i_NearAreaScanIdx++;
        i_ProcessedCount++;
    }
    if (g_i_NearAreaScanIdx >= h_ArrayList_AllNavAreas.Length)
	{
        g_i_NearAreaScanIdx = 0;
        g_b_FrameTaskLock = false;
        RequestFrame(StartFrameBasedSpawnAreaFilter);
    }
	else
	{
        RequestFrame(FindSurvivorNearNavAreas);
    }
}
// 校验：幸存者是否被控制（舌头/扑击/骑乘等）
stock bool IsSurvivorPinned(int client)
{
    return (GetEntPropEnt(client, Prop_Send, "m_tongueOwner") > 0) ||
           (GetEntPropEnt(client, Prop_Send, "m_pounceAttacker") > 0) ||
           (GetEntPropEnt(client, Prop_Send, "m_carryAttacker") > 0) ||
           (GetEntPropEnt(client, Prop_Send, "m_pummelAttacker") > 0) ||
           (GetEntPropEnt(client, Prop_Send, "m_jockeyAttacker") > 0);
}
// 开启第二阶段刷点筛选，重置处理进度并丢弃上一轮候选点。
void StartFrameBasedSpawnAreaFilter() {
    if (!g_bMapReady)
    {
        return;
    }
    g_i_ValidAreaScanIdx = 0;
    g_b_IsFindingSpawnArea = true;
    h_ArrayList_ValidSpawnPositions.Clear();
}

// 停止刷点筛选并清空缓存，用于重试或扩大搜索距离前重置任务。
void StopFrameBasedSpawnAreaFilter() {
    g_b_IsFindingSpawnArea = false;
    g_i_ValidAreaScanIdx = 0;
    h_ArrayList_ValidSpawnPositions.Clear();
}

// 强制特感激进模式
public Action L4D_OnGetScriptValueInt(const char[] s_Key, int &i_RetVal) {
    if ((strcmp(s_Key, "cm_ShouldHurry", false) == 0 || strcmp(s_Key, "cm_AggressiveSpecials", false) == 0) && i_RetVal != 1) {
        i_RetVal = 1;
        return Plugin_Handled;
    }
    return Plugin_Continue;
}

// 查询两个导航区是否曾在同等或更大寻路距离下失败；命中则跳过本次昂贵计算。
bool IsCachedPathFailure(Address h_NavArea, Address h_SurvivorNavArea, float f_PathDist)
{
	char s_PathKey[32];
	Format(s_PathKey, sizeof(s_PathKey), "%d:%d", view_as<int>(h_NavArea), view_as<int>(h_SurvivorNavArea));
	float f_CachedFailDist;
	return h_Map_PathFailCache.GetValue(s_PathKey, f_CachedFailDist) && f_CachedFailDist >= f_PathDist;
}

// 缓存寻路失败时的最大距离，供后续候选点快速排除。
void RememberPathFailure(Address h_NavArea, Address h_SurvivorNavArea, float f_PathDist)
{
	char s_PathKey[32];
	Format(s_PathKey, sizeof(s_PathKey), "%d:%d", view_as<int>(h_NavArea), view_as<int>(h_SurvivorNavArea));
	float f_CachedFailDist;
	if (!h_Map_PathFailCache.GetValue(s_PathKey, f_CachedFailDist) || f_PathDist > f_CachedFailDist)
	{
		h_Map_PathFailCache.SetValue(s_PathKey, f_PathDist);
	}
}

// 根据平滑后的服务器帧耗时动态降载：高压减少寻路和导航扫描，持续恢复后再回到配置值。
void UpdateAdaptivePathPressure()
{
	float f_Now = GetEngineTime();
	if (g_f_LastGameFrameTime > 0.0)
	{
		float f_FrameMs = (f_Now - g_f_LastGameFrameTime) * 1000.0;
		if (f_FrameMs > 0.0 && f_FrameMs < 250.0)
		{
			g_f_SmoothedFrameMs = (g_f_SmoothedFrameMs <= 0.0) ? f_FrameMs : g_f_SmoothedFrameMs * 0.8 + f_FrameMs * 0.2;
			if (g_f_SmoothedFrameMs > g_f_SvCriticalMs)
			{
				g_f_SvRecoveryStartTime = 0.0;
				g_i_DynamicNavAreaScanPerFrame = 400;
				if (g_i_DynamicPathBuildPerFrame != 1)
				{
					g_i_DynamicPathBuildPerFrame = 1;
				}
			}
			else if (g_f_SmoothedFrameMs > g_f_SvPressureMs)
			{
				g_f_SvRecoveryStartTime = 0.0;
				g_i_DynamicNavAreaScanPerFrame = 400;
				if (g_i_DynamicPathBuildPerFrame != 5)
				{
					g_i_DynamicPathBuildPerFrame = 5;
				}
			}
			else if (g_f_SmoothedFrameMs < g_f_SvRecoverMs)
			{
				if (g_i_DynamicPathBuildPerFrame != g_i_PathBuildPerFrame || g_i_DynamicNavAreaScanPerFrame != g_i_NavAreaScanPerFrame)
				{
					if (g_f_SvRecoveryStartTime <= 0.0)
					{
						g_f_SvRecoveryStartTime = f_Now;
					}
					else if (f_Now - g_f_SvRecoveryStartTime >= g_f_SvRecoverDelay)
					{
						g_i_DynamicPathBuildPerFrame = g_i_PathBuildPerFrame;
						g_i_DynamicNavAreaScanPerFrame = g_i_NavAreaScanPerFrame;
						g_f_SvRecoveryStartTime = 0.0;
					}
				}
				else
				{
					g_f_SvRecoveryStartTime = 0.0;
				}
			}
			else
			{
				g_f_SvRecoveryStartTime = 0.0;
			}
		}
	}
	g_f_LastGameFrameTime = f_Now;
}

// 每帧主任务：无刷点任务时督促特感进攻；有任务时筛选不可见、距离合适且可寻路的候选点。
// 可见性、最小距离和寻路检查都在这里完成，扫描结束后交给 ProcessInfectedSpawn 正式生成。
public void OnGameFrame()
{
	if (!g_bMapReady)
	{
		return;
	}
	UpdateAdaptivePathPressure();
	if (!g_b_IsFindingSpawnArea)
	{
		return;
	}
    int i_ProcessedCount = 0;
    int i_PathBuildCount = 0;
    int i_NearAreasLen = h_ArrayList_NearAreas.Length;
	float f_SpawnPos[3];
	Address h_NavArea;
	float f_BaseSpawnDist;
	switch (GetRandomInt(1, 2))
	{
		case 2:
		{
			f_BaseSpawnDist = g_f_SpawnDistance + NAV_SEARCH_RANGE;
		}
		default:
		{
			f_BaseSpawnDist = g_f_SpawnDistance;
		}
	}
    while (g_i_ValidAreaScanIdx < i_NearAreasLen && i_ProcessedCount < g_i_MaxProcessPerFrame)
    {
        h_NavArea = h_ArrayList_NearAreas.Get(g_i_ValidAreaScanIdx);
        if (h_NavArea == Address_Null)
		{
			g_i_ValidAreaScanIdx++;
			i_ProcessedCount++;
			continue;
		}
		L4D_FindRandomSpot(h_NavArea, f_SpawnPos);
		if(!IsTooCloseToExistingPositions(f_SpawnPos))
		{
			int i_ClosestSurvivor;
			float f_ClosestDist;
			if(!IsSpawnPositionVisible(f_SpawnPos, h_NavArea, i_ClosestSurvivor, f_ClosestDist) && i_ClosestSurvivor != -1)
			{
				if (!L4D_IsPlayerHangingFromLedge(i_ClosestSurvivor) && !L4D_IsPlayerIncapacitated(i_ClosestSurvivor) && !IsSurvivorPinned(i_ClosestSurvivor)
					&& i_PathBuildCount < g_i_DynamicPathBuildPerFrame)
				{
					//Address h_SurvivorNavArea = L4D_GetLastKnownArea(i_ClosestSurvivor);
					float vecPos[3];
					GetClientAbsOrigin(i_ClosestSurvivor, vecPos);
					Address h_SurvivorNavArea = L4D_GetNearestNavArea(vecPos, 300.0, false, false, false, 3);
					float f_PathDist = GetSpawnPathDistance(f_SpawnPos, i_ClosestSurvivor, f_BaseSpawnDist);
					bool b_PathFound = false;
					if (h_SurvivorNavArea != Address_Null && !IsCachedPathFailure(h_NavArea, h_SurvivorNavArea, f_PathDist))
					{
						b_PathFound = L4D2_NavAreaBuildPath(h_NavArea, h_SurvivorNavArea, f_PathDist, TEAM_INFECTED, false);
						i_PathBuildCount++;
						if (!b_PathFound)
						{
							RememberPathFailure(h_NavArea, h_SurvivorNavArea, f_PathDist);
						}
					}
					if (b_PathFound)
					{
						h_ArrayList_ValidSpawnPositions.PushArray(f_SpawnPos, 3);
					}
				}
			}
		}
		g_i_ValidAreaScanIdx++;
		i_ProcessedCount++;
    }
    if (g_i_ValidAreaScanIdx >= i_NearAreasLen)
	{
        if (g_i_MaxSpawnCount > 0 || g_i_TeleportQueueIndex > 0)
		{
            RequestFrame(ProcessInfectedSpawn);
        }
        g_b_IsFindingSpawnArea = false;
    }
}

// 正式生成特感：加权抽取候选点，再次检查可见性和卡住风险，然后创建并传送 Bot。
// 优先处理卡死特感的重刷队列，再处理正常新增队列；数量不足时扩大范围重试。
public void ProcessInfectedSpawn()
{
    if (!g_bMapReady)
    {
        return;
    }
    if (g_i_MaxSpawnCount + g_i_TeleportQueueIndex <= 0) {
        return;
    }
    while (h_ArrayList_ValidSpawnPositions.Length > 0 && (g_i_MaxSpawnCount + g_i_TeleportQueueIndex) > 0)
    {
        float f_SpawnPos[3];
        if (!GetRandomValidPositionFromCache(f_SpawnPos)) {
            break;
        }
        Address NavArea = L4D_GetNearestNavArea(f_SpawnPos, NAV_SEARCH_RANGE, false, false, false, TEAM_INFECTED);
		int i_DummyClient;
		float f_DummyDist;
        if (IsSpawnPositionVisible(f_SpawnPos, NavArea, i_DummyClient, f_DummyDist) || IsPositionStuck(f_SpawnPos))
		{
            continue;
        }
		int i_InfectedType;
		if(h_Cvar_Hunter.BoolValue)
		{
			i_InfectedType = 3;
		}
		else
		{
			i_InfectedType = SelectRandomInfectedType();
		}
        int i_SpawnedClient = CreateInfected(g_sz_InfectedNames[i_InfectedType]);
        if (i_SpawnedClient == -1 || !IsClientInGame(i_SpawnedClient)) {
            continue;
        }
        if (g_i_TeleportQueueIndex > 0) {
            g_i_TeleportQueueIndex--;
        } else if (g_i_MaxSpawnCount > 0) {
            g_i_MaxSpawnCount--;
        }
        InitInfectedSpawnState(i_SpawnedClient, f_SpawnPos);
    }
    if ((g_i_MaxSpawnCount + g_i_TeleportQueueIndex) > 0) {
        AdjustSpawnDistanceAndRetry();
    }
}

// 候选点不足时逐步扩大搜索距离；达到上限后回到默认距离重新寻找。
void AdjustSpawnDistanceAndRetry()
{
    StopFrameBasedSpawnAreaFilter();
    if (g_f_SpawnDistance >= g_f_SpawnDistMax)
    {
        g_f_SpawnDistance = SPAWN_DIST_DEFAULT;
        if(!g_b_FrameTaskLock)
        {
            g_b_FrameTaskLock = true;
            RequestFrame(FindSurvivorNearNavAreas);
        }
    }
    else
    {
        g_f_SpawnDistance += SPAWN_DIST_STEP;
        StartFrameBasedSpawnAreaFilter();
        if(!g_b_FrameTaskLock)
        {
            g_b_FrameTaskLock = true;
            RequestFrame(FindSurvivorNearNavAreas);
        }
    }
}

// 从候选缓存中按高度权重随机取点，不再检查近期历史或同批刷点间距。
// 成功取出的点会立即从缓存删除，防止同一次处理重复使用。
static bool GetRandomValidPositionFromCache(float f_SpawnPos[3])
{
    int i_ArrayLen = h_ArrayList_ValidSpawnPositions.Length;
    if (i_ArrayLen == 0) return false;

    float f_CandidatePos[3];
    float f_TotalWeight = 0.0;
    for (int i = 0; i < i_ArrayLen; i++)
    {
        h_ArrayList_ValidSpawnPositions.GetArray(i, f_CandidatePos, 3);
        f_TotalWeight += GetSpawnPositionWeight(f_CandidatePos);
    }

    float f_RandomWeight = GetRandomFloat(0.0, f_TotalWeight);
    int i_RandomIdx = i_ArrayLen - 1;
    for (int i = 0; i < i_ArrayLen; i++)
    {
        h_ArrayList_ValidSpawnPositions.GetArray(i, f_CandidatePos, 3);
        f_RandomWeight -= GetSpawnPositionWeight(f_CandidatePos);
        if (f_RandomWeight <= 0.0)
        {
            i_RandomIdx = i;
            break;
        }
    }

    h_ArrayList_ValidSpawnPositions.GetArray(i_RandomIdx, f_SpawnPos, 3);
    h_ArrayList_ValidSpawnPositions.Erase(i_RandomIdx);
    return true;
}

// 计算候选点权重：默认 1.0，仅降低明显低于生还者的位置权重。
static float GetSpawnPositionWeight(const float f_SpawnPos[3])
{
    float f_Weight = 1.0;
    float f_SurvivorPos[3];
    float f_ClosestDist = 999999.0;
    float f_ClosestSurvivorZ = f_SpawnPos[2];
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsValidSurvivor(i) || !IsPlayerAlive(i)) continue;
        GetClientAbsOrigin(i, f_SurvivorPos);
        float f_Dist = GetVectorDistance(f_SpawnPos, f_SurvivorPos);
        if (f_Dist < f_ClosestDist)
        {
            f_ClosestDist = f_Dist;
            f_ClosestSurvivorZ = f_SurvivorPos[2];
        }
    }

    float f_HeightDiff = f_SpawnPos[2] - f_ClosestSurvivorZ;
    if (f_HeightDiff < -250.0)
        f_Weight = VERY_LOW_SPAWN_WEIGHT;
    else if (f_HeightDiff < -80.0)
        f_Weight = LOW_SPAWN_WEIGHT;

    return f_Weight;
}

// 每 0.5 秒执行：安排下一批复活、检查特感可见性与位移、处理近处的门，并在到点时触发刷特。
// 正在控制生还者的特感跳过卡死检查，避免正常攻击被误判。
public Action Timer_CheckInfectedStuck(Handle h_Timer)
{
    if (!g_bMapReady)
    {
        return Plugin_Continue;
    }
    if (g_b_IsLateSpawn && g_i_MaxSpawnCount <= 0 && g_f_NextRespawnTime < 0.0)
    {
		h_ArrayList_AvailableInfectedClasses.Clear();
		if (SpawnCountdown_IsRunning())
		{
			SpawnCountdown_Stop();
		}

		float totalWait = GetRespawnInterval();
		if(Hud_Text.BoolValue)
		{
			SpawnCountdown_Start(totalWait);
		}
		g_f_NextRespawnTime = GetGameTime() + totalWait;

		g_b_IsLateSpawn = false;
    }
    for (int i_Client = 1; i_Client <= MaxClients; i_Client++)
    {
        if (!IsValidInfectedBot(i_Client) || !IsPlayerAlive(i_Client) || IsInfectedPinningSomeone(i_Client))
        {
            g_i_InfectedStuckCount[i_Client] = 0;
            continue;
        }
        float f_CurrentPos[3];
        GetClientAbsOrigin(i_Client, f_CurrentPos);
		int i_DoorEnt = L4D_FindEntityByClassnameNearest("prop_door_rotating", f_CurrentPos, DOOR_DAMAGE_DIST);
		if (i_DoorEnt > 0)
		{
			SDKHooks_TakeDamage(i_DoorEnt, i_Client, i_Client, DOOR_DAMAGE, DOOR_DMG_TYPE, _, f_CurrentPos);
		}
        //Address h_SpawnArea = L4D_GetLastKnownArea(i_Client);
		Address h_SpawnArea = L4D_GetNearestNavArea(f_CurrentPos, 300.0, false, false, false, 3);
        bool b_IsStuck = (!IsInfectedVisible(f_CurrentPos, h_SpawnArea))
                      || GetVectorDistance(g_f_InfectedLastPos[i_Client], f_CurrentPos) < STUCK_MOVE_THRESHOLD;
        if (b_IsStuck)
		{           
			ProcessInfectedStuck(i_Client);
			L4D_WarpToValidPositionIfStuck(i_Client);
		}
        else
		{
            g_i_InfectedStuckCount[i_Client] = 0;
		}
    }
	if (g_f_NextRespawnTime >= 0.0 && GetGameTime() >= g_f_NextRespawnTime)
	{
		g_f_NextRespawnTime = -1.0;
		TriggerNewInfectedSpawn();
	}
    return Plugin_Continue;
}

// 累计卡死计数；超限后保留原特感类型，踢掉旧 Bot 并加入重刷队列。
void ProcessInfectedStuck(int i_Client)
{
    if (g_i_InfectedStuckCount[i_Client] > g_i_StuckMaxCount)
	{
        g_f_SpawnDistance = SPAWN_DIST_DEFAULT;
        g_i_InfectedStuckCount[i_Client] = -1000;
        g_i_TeleportQueueIndex++;
        h_ArrayList_AvailableInfectedClasses.Push(GetEntProp(i_Client, Prop_Send, "m_zombieClass"));
		if (g_bMapReady)
		{
			KickClient(i_Client);
		}
        RequestFrame(StartFrameBasedSpawnAreaFilter);
    }
	else
	{
        g_i_InfectedStuckCount[i_Client] += STUCK_COUNT_STEP;
    }
}

// 重置刷点、复活和队列状态；b_KickInfectedBots 为真时同时清理特感 Bot 并复活安全区内死亡生还者。
void ResetPluginStatus(bool b_KickInfectedBots = false)
{
    g_b_FrameTaskLock = false;
	g_b_IsFindingSpawnArea = false;
    g_i_ValidAreaScanIdx = 0;
	g_i_NearAreaScanIdx = 0;
	g_i_MaxSpawnCount = 0;
    g_i_TeleportQueueIndex = 0;
	g_b_IsLateSpawn = false;
	g_f_NextRespawnTime = -1.0;
	g_i_FirstSpawnRetry = 0;
    h_ArrayList_NearAreas.Clear();
    h_ArrayList_AvailableInfectedClasses.Clear();
    h_ArrayList_ValidSpawnPositions.Clear();
    h_Map_PathFailCache.Clear();
	if (SpawnCountdown_IsRunning())
	{
		SpawnCountdown_Stop();
	}
	if (!b_KickInfectedBots)
		return;
    for (int i_Client = 1; i_Client <= MaxClients; i_Client++)
	{
        if (IsValidInfectedBot(i_Client))
		{
            g_i_InfectedStuckCount[i_Client] = 0;
            if (g_bMapReady && IsClientInGame(i_Client) && !IsClientInKickQueue(i_Client)) {
                KickClient(i_Client);
            }
        }
        if (!L4D_HasAnySurvivorLeftSafeArea() && IsValidSurvivor(i_Client) && !IsPlayerAlive(i_Client))
		{
            L4D_RespawnPlayer(i_Client);
        }
    }
}

// 发起一批刷特：计算补足到数量上限所需的名额，初始化类型池并限制总实体数，然后启动分帧找点。
void TriggerNewInfectedSpawn()
{
    if (!g_bMapReady)
    {
        return;
    }
    if (!L4D_HasAnySurvivorLeftSafeArea())
	{
        g_b_IsLateSpawn = false;
        return;
    }
    g_i_TeleportQueueIndex = 0;
    h_Map_PathFailCache.Clear();
	g_b_IsLateSpawn = true;
	g_i_MaxSpawnCount = g_i_SiLimit - GetCurrentSpecialCount();
	g_f_SpawnDistance = SPAWN_DIST_DEFAULT;
	InitAvailableInfectedClasses();
	int totalCount = GetInGameSurvivorCount() + GetAllInfectedCount() + g_i_MaxSpawnCount;
	if (totalCount > TOTAL_ENTITY_LIMIT) {
		int exceed = totalCount - TOTAL_ENTITY_LIMIT;
		g_i_MaxSpawnCount = g_i_MaxSpawnCount - exceed;
	}

	if (g_i_MaxSpawnCount > 0 || g_i_TeleportQueueIndex > 0) {
		h_ArrayList_ValidSpawnPositions.Clear();
		if(!g_b_FrameTaskLock)
        {
            g_b_FrameTaskLock = true;
            RequestFrame(FindSurvivorNearNavAreas);
        }
	}
	if (SpawnCountdown_IsRunning())
	{
		SpawnCountdown_Stop();
	}
}

// 根据各类特感的 z_*_limit 与当前数量建立类型池；单人模式、或 l4d_infected_limit 低于阈值时排除 Boomer 和 Spitter。
stock void InitAvailableInfectedClasses() {
    h_ArrayList_AvailableInfectedClasses.Clear();
    bool b_Alonemode = h_Cvar_Alone.BoolValue;    // 新增：实时读
    // l4d_infected_limit 低于阈值时整局不上 Boomer/Spitter（按配置的刷特上限判断，而非当前存活数）
    bool b_BlockWeak = (g_i_WeakSiThreshold > 0 && g_i_SiLimit < g_i_WeakSiThreshold);    for (int i = 1; i <= 6; i++) {
        if (i == 2 || i == 4) {
            if (b_Alonemode)      // Alone 模式硬禁 boomer/spitter
                continue;
            if (b_BlockWeak)      // 刷特上限不足阈值时禁 boomer/spitter
                continue;
        }
        int CurrentCount = GetInfectedCurrentCount(i);
        int MaxLimit = GetInfectedMaxLimit(i);
        int ArrayLimit = MaxLimit - CurrentCount;
        if (ArrayLimit <= 0) continue;
        for (int a = 1; a <= ArrayLimit; a++) {
            h_ArrayList_AvailableInfectedClasses.Push(i);
        }
    }
}

// 设置新特感的初始位置并清空卡死计数，随后立即让其进攻生还者。
stock void InitInfectedSpawnState(int i_Client, float f_SpawnPos[3]) {
    g_f_InfectedLastPos[i_Client] = f_SpawnPos;
    TeleportEntity(i_Client, f_SpawnPos, NULL_VECTOR, NULL_VECTOR);
    //L4D_WarpToValidPositionIfStuck(i_Client);
    g_i_InfectedStuckCount[i_Client] = 0;
    //SDKCall(hInfectedAttackSurvivorTeam, i_Client);
}

// 地图加载时预载六类特感模型，防止首次创建 Bot 时才加载模型。
stock void PrecacheInfectedModels() {
    PrecacheModelIfNeed(MODEL_SMOKER);
    PrecacheModelIfNeed(MODEL_BOOMER);
    PrecacheModelIfNeed(MODEL_HUNTER);
    PrecacheModelIfNeed(MODEL_SPITTER);
    PrecacheModelIfNeed(MODEL_JOCKEY);
    PrecacheModelIfNeed(MODEL_CHARGER);
}

stock void PrecacheModelIfNeed(const char[] sModelPath) {
    if (!IsModelPrecached(sModelPath)) {
        PrecacheModel(sModelPath, true);
    }
}

// 从剩余类型池随机选特感并移除该名额。l4d_infected_limit 低于阈值时跳过 Boomer/Spitter；
// 从剩余类型池随机选特感并移除该名额；Boomer/Spitter 会额外重抽一次以降低出现率。
// 池内已无可用名额时回落到 Hunter，保证每批能补满数量。
stock int SelectRandomInfectedType() {
    int i_Len = h_ArrayList_AvailableInfectedClasses.Length;
    if (i_Len <= 0) {
        return 3;
    }

    int i_RandomIdx = GetRandomInt(0, i_Len - 1);
    int i_Type = h_ArrayList_AvailableInfectedClasses.Get(i_RandomIdx);
    if (i_Type == 2 || i_Type == 4)
	{
        i_RandomIdx = GetRandomInt(0, i_Len - 1);
        i_Type = h_ArrayList_AvailableInfectedClasses.Get(i_RandomIdx);
    }

    h_ArrayList_AvailableInfectedClasses.Erase(i_RandomIdx);
    return i_Type;
}

// 刷点可见性检查：返回 true 表示过近或可被看见，不应在此生成；高处会追加较低射线检测。
// 同时返回最近生还者及其距离，供后续寻路验证使用。
stock bool IsSpawnPositionVisible(const float f_TargetPos[3], Address h_NavArea, int &i_ClosestSurvivor, float &f_ClosestDist)
{
    if (!IsPositionVisibleToAllAliveSurvivor(f_TargetPos, h_NavArea, i_ClosestSurvivor, f_ClosestDist, true))
        return false;
    if (i_ClosestSurvivor == -1) return true;

    float f_SurvivorPos[3];
    GetClientAbsOrigin(i_ClosestSurvivor, f_SurvivorPos);
    if (f_TargetPos[2] - f_SurvivorPos[2] < HIGH_SPAWN_HEIGHT)
        return true;

    return IsPositionVisibleToAllAliveSurvivor(f_TargetPos, h_NavArea, i_ClosestSurvivor, f_ClosestDist, true, CROUCH_SPAWN_Z_OFFSET);
}

// 计算允许的寻路长度；刷点明显高于生还者时按高差补偿，避免高处可绕行路线被误排除。
stock float GetSpawnPathDistance(const float f_SpawnPos[3], int i_Survivor, float f_BaseDist)
{
    float f_SurvivorPos[3];
    GetClientAbsOrigin(i_Survivor, f_SurvivorPos);
    float f_HeightDiff = f_SpawnPos[2] - f_SurvivorPos[2];
    if (f_HeightDiff < HIGH_SPAWN_HEIGHT) return f_BaseDist;

    float f_Compensation = f_HeightDiff * HIGH_PATH_COMPENSATION_MULT;
    if (f_Compensation > HIGH_PATH_COMPENSATION_MAX)
        f_Compensation = HIGH_PATH_COMPENSATION_MAX;
    return f_BaseDist + f_Compensation;
}

// 通用可见性检测：遍历存活生还者，记录最近目标，并按需检查最小距离和引擎视线。
stock bool IsPositionVisibleToAllAliveSurvivor(const float f_TargetPos[3], Address h_NavArea, int &i_ClosestSurvivor, float &f_ClosestDist, bool b_CheckMinDist, float f_ZOffset = SPAWN_Z_OFFSET)
{
	i_ClosestSurvivor = -1;
	f_ClosestDist = 999999.0;
	float f_SurvivorPos[3], f_CheckPos[3];
    f_CheckPos = f_TargetPos;
    f_CheckPos[2] += f_ZOffset;
    for (int i_Survivor = 1; i_Survivor <= MaxClients; i_Survivor++)
    {
        if (IsValidSurvivor(i_Survivor) && IsPlayerAlive(i_Survivor))
        {
            GetClientEyePosition(i_Survivor, f_SurvivorPos);
            float f_CurrDist = GetVectorDistance(f_TargetPos, f_SurvivorPos);
			if (f_CurrDist < f_ClosestDist)
			{
				f_ClosestDist = f_CurrDist;
				i_ClosestSurvivor = i_Survivor;
			}
            if (b_CheckMinDist && f_CurrDist < g_f_SpawnMinDistance)
                return true;
			if (L4D2_IsVisibleToPlayer(i_Survivor, TEAM_SURVIVOR, TEAM_INFECTED, h_NavArea, f_CheckPos))
                return true;
			TR_TraceRayFilter(f_SurvivorPos, f_CheckPos, MASK_VISIBLE, RayType_EndPoint, TraceFilter_IgnoreInvalid, i_Survivor);
			if (!TR_DidHit())
                return true;
        }
    }
	return false;
}

// 检查特感当前位置是否被任何生还者看到；卡死检测调用，不检查最小距离。
stock bool IsInfectedVisible(const float f_TargetPos[3], Address h_NavArea)
{
	int i_DummyClient;
	float f_DummyDist;
	return IsPositionVisibleToAllAliveSurvivor(f_TargetPos, h_NavArea, i_DummyClient, f_DummyDist, false);
}

stock bool IsPositionStuck(float f_Pos[3])
{
	// 四条体对角线：每个角射向对角，方向统一从脚到头
	for (int i = 0; i < 4; i++)
	{
		float fSx = (i & 1) ?  1.0 : -1.0;
		float fSy = (i & 2) ?  1.0 : -1.0;

		float fStart[3], fEnd[3];
		fStart[0] = f_Pos[0] + fSx * 20.0;  fEnd[0] = f_Pos[0] - fSx * 20.0;
		fStart[1] = f_Pos[1] + fSy * 20.0;  fEnd[1] = f_Pos[1] - fSy * 20.0;
		fStart[2] = f_Pos[2] + 10.0;         fEnd[2] = f_Pos[2] + 70.0;

		if (TraceRayForStuck(fStart, fEnd))
			return true;
	}
	return false;
}
// 执行一次只针对 NPC 固体笔刷的射线检测，并返回是否命中。
stock bool TraceRayForStuck(float f_Start[3], float f_End[3]) {
    TR_TraceRayFilter(f_Start, f_End, MASK_NPCSOLID_BRUSHONLY, RayType_EndPoint, TraceFilter_IgnoreInvalid);
    return TR_DidHit();
}

// 射线过滤器：忽略玩家、无效实体，以及被配置为不阻挡的物理障碍。
stock bool TraceFilter_IgnoreInvalid(int i_Entity, int i_ContentsMask) {
    if (i_Entity <= MaxClients || !IsValidEntity(i_Entity)) return false;

    static char s_ClassName[20];
    GetEntityClassname(i_Entity, s_ClassName, sizeof(s_ClassName));
    if (strcmp(s_ClassName, "env_physics_blocker") == 0 && !IsValidPhysicsBlocker(i_Entity)) {
        return false;
    }
    return true;
}

// 排除与已缓存候选点距离过近的新点，避免同一批刷点堆在一起。
stock bool IsTooCloseToExistingPositions(float f_NewPos[3])
{
    if (h_ArrayList_ValidSpawnPositions == null)
        return false;
    int i_ExistingCount = h_ArrayList_ValidSpawnPositions.Length;
    if (i_ExistingCount == 0)
        return false;
    float f_ExistingPos[3];
    for (int i = 0; i < i_ExistingCount; i++)
    {
        h_ArrayList_ValidSpawnPositions.GetArray(i, f_ExistingPos, 3);
        if (GetVectorDistance(f_NewPos, f_ExistingPos) < MIN_SPAWN_POS_DISTANCE)
            return true;
    }
    return false;
}

stock bool IsValidPhysicsBlocker(int i_Entity) {
    int i_BlockType = GetEntProp(i_Entity, Prop_Data, "m_nBlockType");
    return !(i_BlockType == 1 || i_BlockType == 2);
}
// 返回地图 Flow 最大且状态有效的生还者，作为本轮刷点搜索的主要目标。
static int GetFirstValidSurvivor() {
    int i_Best = -1;
    float f_BestFlow = -1.0;
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsValidSurvivor(i) || !IsPlayerAlive(i)) continue;
        if (L4D_IsPlayerIncapacitated(i) || L4D_IsPlayerHangingFromLedge(i)) continue;
        float f_Flow = L4D2Direct_GetFlowDistance(i);
        if (f_Flow > f_BestFlow) {      // Flow 无效或较低的生还者自动跳过。
            f_BestFlow = f_Flow;
            i_Best = i;
        }
    }
    return i_Best;
}

// 统计当前存活的特感 Bot，用于计算下一批需要补足的数量。
stock int GetCurrentSpecialCount() {
    int i_SpecialCount = 0;
    for (int i_Client = 1; i_Client <= MaxClients; i_Client++) {
        if (IsClientInGame(i_Client) && IsValidInfectedBot(i_Client) && IsPlayerAlive(i_Client)) {
            i_SpecialCount++;
        }
    }
    return i_SpecialCount;
}

// 统计游戏内生还者人数，参与总实体数安全检查。
stock int GetInGameSurvivorCount() {
    int count = 0;
    for (int i_Client = 1; i_Client <= MaxClients; i_Client++) {
        if (IsClientInGame(i_Client) && IsValidSurvivor(i_Client)) {
            count++;
        }
    }
    return count;
}

// 统计全部特感 Bot（含非存活状态），参与总实体数安全检查。
stock int GetAllInfectedCount() {
    int count = 0;
    for (int i_Client = 1; i_Client <= MaxClients; i_Client++) {
        if (IsClientInGame(i_Client) && IsValidInfectedBot(i_Client)) {
            count++;
        }
    }
    return count;
}

// 根据基础间隔和特感数量计算实际复活时间，最短保持 1 秒。
float GetRespawnInterval()
{
    float factor = RESPAWN_DELAY_MULT + float(g_i_SiLimit - 6) * 0.1;
    if (factor > 1.5)
        factor = 1.5;

    float f_Interval = g_f_SpawnInterval * factor;
    return f_Interval < 1.0 ? 1.0 : f_Interval;
}


// 以下四个回调负责把修改后的 ConVar 同步到运行变量；数量和间隔变化会写日志。
void OnSpawnIntervalChanged(ConVar h_Cvar, const char[] s_OldVal, const char[] s_NewVal)
{
    float f_OldInterval = g_f_SpawnInterval;
    LoadConVarValues();
    if (f_OldInterval != g_f_SpawnInterval)
    {
        LogMessage("[InfectedControl] 特感复活时间变更: 基础%.2f秒 -> %.2f秒; 当前%d特, 实际复活间隔%.2f秒", f_OldInterval, g_f_SpawnInterval, g_i_SiLimit, GetRespawnInterval());
    }
}

void OnSiLimitChanged(ConVar h_Cvar, const char[] s_OldVal, const char[] s_NewVal)
{
    int i_OldLimit = g_i_SiLimit;
    g_i_SiLimit = h_Cvar_SiLimit.IntValue;
    if (i_OldLimit != g_i_SiLimit)
    {
        LogMessage("[InfectedControl] 特感数量变更: %d特 -> %d特; 当前实际复活间隔%.2f秒", i_OldLimit, g_i_SiLimit, GetRespawnInterval());
    }
}
void OnSpawnMinDistChanged(ConVar h_Cvar, const char[] s_OldVal, const char[] s_NewVal) { g_f_SpawnMinDistance = h_Cvar_SpawnMinDist.FloatValue; }
void OnPerfCvarsChanged(ConVar h_Cvar, const char[] s_OldVal, const char[] s_NewVal) { LoadConVarValues(); }

// 集中读取全部配置；性能配置重载时同时恢复动态工作量并清除恢复计时。
void LoadConVarValues() {
    g_f_SpawnInterval = h_Cvar_SiInterval.FloatValue;
    g_i_SiLimit = h_Cvar_SiLimit.IntValue;
    g_f_SpawnMinDistance = h_Cvar_SpawnMinDist.FloatValue;
    g_i_MaxProcessPerFrame = h_Cvar_MaxProcessPerFrame.IntValue;
    g_i_NavAreaScanPerFrame = h_Cvar_NavAreaScanPerFrame.IntValue;
    g_i_PathBuildPerFrame = h_Cvar_PathBuildPerFrame.IntValue;
    g_i_DynamicPathBuildPerFrame = g_i_PathBuildPerFrame;
    g_i_DynamicNavAreaScanPerFrame = g_i_NavAreaScanPerFrame;
    g_f_SvPressureMs = h_Cvar_SvPressureMs.FloatValue;
    g_f_SvCriticalMs = h_Cvar_SvCriticalMs.FloatValue;
    g_f_SvRecoverMs = h_Cvar_SvRecoverMs.FloatValue;
    g_f_SvRecoverDelay = h_Cvar_SvRecoverDelay.FloatValue;
    g_f_SvRecoveryStartTime = 0.0;
    g_i_StuckMaxCount = h_Cvar_StuckMaxCount.IntValue;
    g_f_SpawnDistMax = h_Cvar_SpawnDistMax.FloatValue;
    g_i_WeakSiThreshold = h_Cvar_WeakSiThreshold.IntValue;
}

// 回合开始先清任务，1 秒后再清一次 Bot 和安全区状态，完成开局重置。
public void OnRoundStart(Event h_Event, const char[] s_Name, bool b_DontBroadcast)
{
    ResetPluginStatus();
    LogMessage("[InfectedControl] 回合开始: %d特, 实际复活间隔%.2f秒 (基础%.2f秒)", g_i_SiLimit, GetRespawnInterval(), g_f_SpawnInterval);
    CreateTimer(1.0, Timer_ResetSafeRoomState, _, TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_ResetSafeRoomState(Handle h_Timer)
{
    ResetPluginStatus(true);
    return Plugin_Stop;
}

public void OnRoundEnd(Event h_Event, const char[] s_Name, bool b_DontBroadcast)
{
    ResetPluginStatus();
}

// 特感死亡后安排 Bot 清理；若启用了 ReturnBlood，则给击杀它的生还者恢复 2 HP。
public void OnPlayerDeath(Event h_Event, const char[] s_Name, bool b_DontBroadcast)
{
	int victim = GetClientOfUserId(GetEventInt(h_Event, "userid"));
	int killer  = GetClientOfUserId(GetEventInt(h_Event, "attacker"));
	if(IsValidInfectedBot(victim))
	{
		g_i_InfectedStuckCount[victim] = -1000;
		int i_ZombieClass = GetEntProp(victim, Prop_Send, "m_zombieClass");
		if (i_ZombieClass != 4)
		{
			// 补上 NO_MAPCHANGE：换图窗口里踢 fake client 是高危操作
			CreateTimer(KICK_BOT_DELAY, Timer_KickInfectedBot, GetClientUserId(victim), TIMER_FLAG_NO_MAPCHANGE);
		}
		if(IsValidSurvivor(killer))
		{
			if(ReturnBlood.BoolValue)
			{
				int maxhp = GetEntProp(killer, Prop_Data, "m_iMaxHealth");
				int targetHealth = GetEntProp(killer, Prop_Send, "m_iHealth");
				targetHealth += 2;
				if(targetHealth > maxhp)
				{
					targetHealth = maxhp;
				}
				if(!L4D_IsPlayerIncapacitated(killer))
				{
					SetEntProp(killer, Prop_Send, "m_iHealth", targetHealth);
				}
			}
		}
	}
}

// 延迟踢除死亡特感 Bot；通过 UserId 找客户端，避免计时期间槽位复用误踢其他玩家。
public Action Timer_KickInfectedBot(Handle h_Timer, int i_UserId) {
	int i_Client = GetClientOfUserId(i_UserId);
	if (!g_bMapReady)
	{
		return Plugin_Stop;
	}
	if (i_Client > 0 && IsClientInGame(i_Client) && !IsClientInKickQueue(i_Client) && IsFakeClient(i_Client)) {
		g_i_InfectedStuckCount[i_Client] = -1000;
		KickClient(i_Client);
	}
	return Plugin_Continue;
}

// 以下函数封装特感控制状态、有效 Bot/客户端/生还者判断，以及各类特感数量查询。
stock bool IsInfectedPinningSomeone(int i_Client) {
    if (!IsValidInfectedBot(i_Client)) return false;
    return GetEntPropEnt(i_Client, Prop_Send, "m_tongueVictim") > 0
        || GetEntPropEnt(i_Client, Prop_Send, "m_jockeyVictim") > 0
        || GetEntPropEnt(i_Client, Prop_Send, "m_pounceVictim") > 0
        || GetEntPropEnt(i_Client, Prop_Send, "m_pummelVictim") > 0
        || GetEntPropEnt(i_Client, Prop_Send, "m_carryVictim") > 0;
}

stock bool IsValidInfectedBot(int i_Client) {
    if (i_Client <= 0 || i_Client > MaxClients || !IsClientInGame(i_Client) || !IsFakeClient(i_Client)) {
        return false;
    }
    int i_ZombieClass = GetEntProp(i_Client, Prop_Send, "m_zombieClass");
    return GetClientTeam(i_Client) == TEAM_INFECTED && i_ZombieClass >= 1 && i_ZombieClass <= 6;
}

stock bool IsValidClient(int i_Client, bool b_CheckReplay = false) {
    if (i_Client <= 0 || i_Client > MaxClients || !IsClientInGame(i_Client)) return false;
    return b_CheckReplay ? (!IsClientSourceTV(i_Client) && !IsClientReplay(i_Client)) : true;
}

stock int GetInfectedMaxLimit(int i_Class) {
    char s_CvarName[24];
    Format(s_CvarName, sizeof(s_CvarName), "z_%s_limit", g_sz_InfectedNames[i_Class]);
    ConVar h_Cvar = FindConVar(s_CvarName);
    return (h_Cvar != null) ? h_Cvar.IntValue : 0;
}

stock int GetInfectedCurrentCount(int i_Class) {
    int i_Count = 0;
    for (int i = 1; i <= MaxClients; i++) {
        if (IsClientConnected(i) && IsClientInGame(i) && GetClientTeam(i) == TEAM_INFECTED && GetEntProp(i, Prop_Send, "m_zombieClass") == i_Class) {
            i_Count++;
        }
    }
    return i_Count;
}

stock bool IsValidSurvivor(int i_Client) {
    return IsValidClient(i_Client) && GetClientTeam(i_Client) == TEAM_SURVIVOR;
}

// 根据类型名调用对应 NextBot 创建函数，设置模型、队伍和实体状态，再正式生成并激活。
int CreateInfected(const char[] zomb) {
    // 地图未就绪或仍在换图窗口时不要创建 bot，引擎侧创建 NextBot 很容易崩
    if (!g_bMapReady || !L4D_HasAnySurvivorLeftSafeArea())
    {
        return -1;
    }

    Handle hCreateBot = null;
    char s_BotName[16], s_Model[64];
    if (StrEqual(zomb, "smoker", false)) {
        hCreateBot = hCreateSmoker;
        strcopy(s_BotName, sizeof(s_BotName), "Smoker");
        strcopy(s_Model, sizeof(s_Model), MODEL_SMOKER);
    } else if (StrEqual(zomb, "boomer", false)) {
        hCreateBot = hCreateBoomer;
        strcopy(s_BotName, sizeof(s_BotName), "Boomer");
        strcopy(s_Model, sizeof(s_Model), MODEL_BOOMER);
    } else if (StrEqual(zomb, "hunter", false)) {
        hCreateBot = hCreateHunter;
        strcopy(s_BotName, sizeof(s_BotName), "Hunter");
        strcopy(s_Model, sizeof(s_Model), MODEL_HUNTER);
    } else if (StrEqual(zomb, "spitter", false)) {
        hCreateBot = hCreateSpitter;
        strcopy(s_BotName, sizeof(s_BotName), "Spitter");
        strcopy(s_Model, sizeof(s_Model), MODEL_SPITTER);
    } else if (StrEqual(zomb, "jockey", false)) {
        hCreateBot = hCreateJockey;
        strcopy(s_BotName, sizeof(s_BotName), "Jockey");
        strcopy(s_Model, sizeof(s_Model), MODEL_JOCKEY);
    } else if (StrEqual(zomb, "charger", false)) {
        hCreateBot = hCreateCharger;
        strcopy(s_BotName, sizeof(s_BotName), "Charger");
        strcopy(s_Model, sizeof(s_Model), MODEL_CHARGER);
    }

    if (hCreateBot == null)
    {
        return -1;
    }

    int bot = SDKCall(hCreateBot, s_BotName);
    if (!IsValidClient(bot))
    {
        return bot;
    }

    SetEntityModel(bot, s_Model);
    ChangeClientTeam(bot, TEAM_INFECTED);
    SetEntProp(bot, Prop_Send, "m_usSolidFlags", BOT_SOLID_FLAGS);
    SetEntProp(bot, Prop_Send, "movetype", BOT_MOVETYPE_WALK);
    SetEntProp(bot, Prop_Send, "deadflag", 0);
    SetEntProp(bot, Prop_Send, "m_lifeState", 1);
    SetEntProp(bot, Prop_Send, "m_iObserverMode", 0);
    SetEntProp(bot, Prop_Send, "m_iPlayerState", 0);
    SetEntProp(bot, Prop_Send, "m_zombieState", 0);
    DispatchSpawn(bot);
    ActivateEntity(bot);
    return bot;
}

// ===== 引擎 SDK 调用初始化 =====
// 加载 gamedata 文件，并准备创建六类特感及主动进攻所需的函数地址。
void GetGamedata() {
    char filePath[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, filePath, sizeof(filePath), "gamedata/%s.txt", GAMEDATA);
    if (FileExists(filePath)) {
        hConf = LoadGameConfigFile(GAMEDATA);
    }
    PrepSDKCall();
}

// 从内存地址逐字节读取以空字符结尾的字符串，供 Windows 跳转表解析特感名称。
void LoadStringFromAdddress(Address addr, char[] buffer, int maxlength) {
    int i = 0;
    while (i < maxlength) {
        char val = LoadFromAddress(addr + view_as<Address>(i), NumberType_Int8);
        if (val == 0) { buffer[i] = 0; break; }
        buffer[i] = val;
        i++;
    }
    buffer[maxlength - 1] = 0;
}

// 用已解析出的内存地址创建静态 SDKCall；参数为 Bot 名称，返回 CBasePlayer。
Handle PrepCreateBotCallFromAddress(Handle hSiFuncTrie, const char[] siName) {
    Address addr;
    StartPrepSDKCall(SDKCall_Static);
    if (!GetTrieValue(hSiFuncTrie, siName, addr) || !PrepSDKCall_SetAddress(addr)) {
        SetFailState("Unable to find NextBotCreatePlayer<%s> address in memory.", siName);
        return null;
    }
    PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);
    PrepSDKCall_SetReturnInfo(SDKType_CBasePlayer, SDKPass_Pointer);
    return EndPrepSDKCall();
}

// Windows 专用路径：解析跳转表里的名称与相对函数地址，建立六类特感创建函数。
void PrepWindowsCreateBotCalls(Address jumpTableAddr) {
    Handle hInfectedFuncs = CreateTrie();
    for (int i = 0; i < 7; i++) {
        Address caseBase = jumpTableAddr + view_as<Address>(i * 12);
        Address siStringAddr = view_as<Address>(LoadFromAddress(caseBase + view_as<Address>(1), NumberType_Int32));
        static char siName[32];
        LoadStringFromAdddress(siStringAddr, siName, sizeof(siName));

        Address funcRefAddr = caseBase + view_as<Address>(6);
        int funcRelOffset = LoadFromAddress(funcRefAddr, NumberType_Int32);
        Address callOffsetBase = caseBase + view_as<Address>(10);
        Address nextBotCreatePlayerBotTAddr = callOffsetBase + view_as<Address>(funcRelOffset);

        SetTrieValue(hInfectedFuncs, siName, nextBotCreatePlayerBotTAddr);
    }

    hCreateSmoker = PrepCreateBotCallFromAddress(hInfectedFuncs, "Smoker");
    if (hCreateSmoker == null) { SetFailState("Cannot initialize %s SDKCall, address lookup failed.", NAME_CreateSmoker); return; }
    hCreateBoomer = PrepCreateBotCallFromAddress(hInfectedFuncs, "Boomer");
    if (hCreateBoomer == null) { SetFailState("Cannot initialize %s SDKCall, address lookup failed.", NAME_CreateBoomer); return; }
    hCreateHunter = PrepCreateBotCallFromAddress(hInfectedFuncs, "Hunter");
    if (hCreateHunter == null) { SetFailState("Cannot initialize %s SDKCall, address lookup failed.", NAME_CreateHunter); return; }
    hCreateSpitter = PrepCreateBotCallFromAddress(hInfectedFuncs, "Spitter");
    if (hCreateSpitter == null) { SetFailState("Cannot initialize %s SDKCall, address lookup failed.", NAME_CreateSpitter); return; }
    hCreateJockey = PrepCreateBotCallFromAddress(hInfectedFuncs, "Jockey");
    if (hCreateJockey == null) { SetFailState("Cannot initialize %s SDKCall, address lookup failed.", NAME_CreateJockey); return; }
    hCreateCharger = PrepCreateBotCallFromAddress(hInfectedFuncs, "Charger");
    if (hCreateCharger == null) { SetFailState("Cannot initialize %s SDKCall, address lookup failed.", NAME_CreateCharger); return; }
    delete hInfectedFuncs;
}

// 非 Windows 跳转表路径：分别从 gamedata 签名准备二代及一代特感创建函数。
void PrepL4D2CreateBotCalls() {
    hCreateSpitter = PrepSDKCallForBot(NAME_CreateSpitter);
    if (hCreateSpitter == null) { SetFailState("Cannot initialize %s SDKCall, signature is broken.", NAME_CreateSpitter); return; }
    hCreateJockey = PrepSDKCallForBot(NAME_CreateJockey);
    if (hCreateJockey == null) { SetFailState("Cannot initialize %s SDKCall, signature is broken.", NAME_CreateJockey); return; }
    hCreateCharger = PrepSDKCallForBot(NAME_CreateCharger);
    if (hCreateCharger == null) { SetFailState("Cannot initialize %s SDKCall, signature is broken.", NAME_CreateCharger); return; }
}

void PrepL4D1CreateBotCalls() {
    hCreateSmoker = PrepSDKCallForBot(NAME_CreateSmoker);
    if (hCreateSmoker == null) { SetFailState("Cannot initialize %s SDKCall, signature is broken.", NAME_CreateSmoker); return; }
    hCreateBoomer = PrepSDKCallForBot(NAME_CreateBoomer);
    if (hCreateBoomer == null) { SetFailState("Cannot initialize %s SDKCall, signature is broken.", NAME_CreateBoomer); return; }
    hCreateHunter = PrepSDKCallForBot(NAME_CreateHunter);
    if (hCreateHunter == null) { SetFailState("Cannot initialize %s SDKCall, signature is broken.", NAME_CreateHunter); return; }
}

// 按 gamedata 中指定名称的签名准备一个特感创建 SDKCall。
Handle PrepSDKCallForBot(const char[] botName) {
    StartPrepSDKCall(SDKCall_Static);
    if (!PrepSDKCall_SetFromConf(hConf, SDKConf_Signature, botName)) {
        SetFailState("Unable to find %s signature in gamedata file.", botName);
        return null;
    }
    PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);
    PrepSDKCall_SetReturnInfo(SDKType_CBasePlayer, SDKPass_Pointer);
    return EndPrepSDKCall();
}

// 自动选择 Windows 地址解析或普通签名初始化，最后准备特感进攻生还者的实体调用。
void PrepSDKCall() {
    if (hConf == null) { SetFailState("Unable to find %s.txt gamedata.", GAMEDATA); return; }

    Address replaceWithBot = GameConfGetAddress(hConf, "NextBotCreatePlayerBot.jumptable");
    if(replaceWithBot != Address_Null && LoadFromAddress(replaceWithBot, NumberType_Int8) == 0x68) {
        PrepWindowsCreateBotCalls(replaceWithBot);
    } else {
        PrepL4D2CreateBotCalls();
        PrepL4D1CreateBotCalls();
    }

    StartPrepSDKCall(SDKCall_Entity);
    if (!PrepSDKCall_SetFromConf(hConf, SDKConf_Signature, NAME_InfectedAttackSurvivorTeam)) {
        SetFailState("Unable to find %s signature in gamedata file.", NAME_InfectedAttackSurvivorTeam); return;
    }
    hInfectedAttackSurvivorTeam = EndPrepSDKCall();
    if (hInfectedAttackSurvivorTeam == null) {
        SetFailState("Cannot initialize %s SDKCall, signature is broken.", NAME_InfectedAttackSurvivorTeam); return;
    }
}

// ===== HUD 复活倒计时 =====
// 借用游戏的 Scavenge 回合计时器显示刷特倒计时；所有操作前检查空计时器。
CountdownTimer SpawnCountdownPointer()
{
    return L4D2Direct_GetScavengeRoundSetupTimer();
}

stock void SpawnCountdown_Start(float flDuration)
{
    // CTimer_Null 时直接返回，避免对空计时器做写操作把服务器搞崩
    CountdownTimer pTimer = SpawnCountdownPointer();
    if (pTimer == CTimer_Null)
    {
        return;
    }

    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && !IsFakeClient(i))
        {
            ShowVGUIPanel(i, "ready_countdown", _, true);
        }
    }
    CTimer_Start(pTimer, flDuration);
}

stock bool SpawnCountdown_IsRunning()
{
    CountdownTimer pTimer = SpawnCountdownPointer();
    return pTimer != CTimer_Null && CTimer_HasStarted(pTimer);
}

stock void SpawnCountdown_Stop()
{
    CountdownTimer pTimer = SpawnCountdownPointer();
    if (pTimer == CTimer_Null)
    {
        return;
    }

    CTimer_Invalidate(pTimer);
    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && !IsFakeClient(i))
        {
            ShowVGUIPanel(i, "ready_countdown", _, false);
        }
    }
}
