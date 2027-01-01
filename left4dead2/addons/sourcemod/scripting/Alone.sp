#pragma semicolon 1
#pragma tabsize 0
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <left4dhooks>

#define CVAR_FLAG FCVAR_NOTIFY
#define TEAM_SURVIVOR 2
#define TEAM_INFECTED 3
#define MAX_CLIENTS (MAXPLAYERS + 1)
#define GAMEDATA "spawn_infected_nolimit"
#define ENTITY_LIMIT 28
#define NAV_RANGE 250.0
#define MIN_POS_DIST 100.0

#define Z_SMOKER 1
#define Z_BOOMER 2
#define Z_HUNTER 3
#define Z_SPITTER 4
#define Z_JOCKEY 5
#define Z_CHARGER 6
#define Z_COUNT 7

// 刷点与巡检参数
const float SURV_DIST = 400.0;      // 非领头生还者附近收集导航区的距离
const float STUCK_MOVE = 100.0;     // 位移小于该值视为可能卡死
const int STUCK_STEP = 5;           // 每次疑似卡死增加的计数
const float DIST_DEFAULT = 700.0;   // 每轮找点的初始距离
const float DIST_STEP = 100.0;      // 找不到足够刷点时扩大的步长
const float Z_OFFSET = 45.0;        // 可见性检测的射线高度
const float RESPAWN_MULT = 1.5;     // 复活间隔基础倍率
const float KICK_DELAY = 0.2;       // 死亡后延迟踢 Bot
const int DOOR_TICKS = 2;           // 每两次巡检破坏一次门
const float DOOR_DIST = 120.0;      // 破坏门的搜索半径
const float DOOR_DMG = 1200.0;      // 破坏门的伤害
#define DOOR_DMG_TYPE (1 << 1)

static const char zNames[][] = {"", "smoker", "boomer", "hunter", "spitter", "jockey", "charger"};
static const char zBotNames[][] = {"", "Smoker", "Boomer", "Hunter", "Spitter", "Jockey", "Charger"};
static const char zModels[][] = {"", "models/infected/smoker.mdl", "models/infected/boomer.mdl",
    "models/infected/hunter.mdl", "models/infected/spitter.mdl", "models/infected/jockey.mdl",
    "models/infected/charger.mdl"};

public Plugin myinfo = {
    name = "Direct InfectedSpawn",
    author = "Caibiii",
    description = "特感刷新控制，传送落后特感",
    version = "2026.12.08",
    url = "https://github.com/Caibiii/AnneServer"
};

// ===== 状态 =====
static Handle hConf, hAttack, hCreateBot[Z_COUNT];
ConVar cLimit, cInterval, cMinDist, cAlone, cHunter, cBack, cBlood, cHud, cProc, cScan, cStuck, cDistMax;

static ArrayList hNear, hPool, hAreas, hValid;

static bool g_bTask, g_bFinding, g_bLate;
static int g_iValidIdx, g_iAreaIdx, g_iRetry, g_iLimit, g_iMaxSpawn, g_iRequeue, g_iStuck[MAX_CLIENTS], g_iTick;
static int g_iProc = 30, g_iScan = 1000, g_iStuckMax = 50;
static float g_fDistMax = 1000.0, g_fDist, g_fInterval, g_fMinDist, g_fNextSpawn = -1.0;
static float g_fLastPos[MAX_CLIENTS][3], g_fOrigin[MAX_CLIENTS][3];
static bool g_bAlive[MAX_CLIENTS];

// ===== 生命周期 =====
public void OnPluginStart() {
    hNear = new ArrayList(); hPool = new ArrayList(); hAreas = new ArrayList();
    hValid = new ArrayList(3);
    GetGamedata(); RegisterConVars(); HookGameEvents(); LoadCvars();
}

public void OnPluginEnd() {
    delete hNear; delete hPool; delete hAreas; delete hValid;
    for (int z = Z_SMOKER; z <= Z_CHARGER; z++) delete hCreateBot[z];
    delete hAttack; delete hConf;
}

public void OnMapStart() {
    ResetAll(true);
    hAreas.Clear();
    L4D_GetAllNavAreas(hAreas);
    PrecacheModels();
    CreateTimer(3.0, Timer_FilterAreas, _, TIMER_FLAG_NO_MAPCHANGE);
    CreateTimer(0.5, Timer_Tick, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public void OnRoundStart(Event e, const char[] n, bool b) {
    ResetAll();
    cBack.FloatValue = GetRandomFloat(0.25, 0.5);
    LogMessage("[Alone] 回合开始: %d特, 实际复活间隔%.2f秒 (基础%.2f秒)", g_iLimit, RespawnDelay(), g_fInterval);
    CreateTimer(1.0, Timer_ResetRoom, _, TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_ResetRoom(Handle t) { ResetAll(true); return Plugin_Stop; }
public void OnRoundEnd(Event e, const char[] n, bool b) { ResetAll(); }

public void OnPlayerDeath(Event e, const char[] n, bool b) {
    int v = GetClientOfUserId(GetEventInt(e, "userid"));
    int k = GetClientOfUserId(GetEventInt(e, "attacker"));
    if (!IsInfBot(v)) return;
    g_iStuck[v] = -1000;
    if (GetEntProp(v, Prop_Send, "m_zombieClass") != Z_SPITTER) {
        CreateTimer(KICK_DELAY, Timer_KickBot, GetClientUserId(v));
    }
    if (!IsSurvivor(k) || !cBlood.BoolValue) return;
    int max = GetEntProp(k, Prop_Data, "m_iMaxHealth");
    int hp = GetEntProp(k, Prop_Send, "m_iHealth") + 2;
    if (hp > max) hp = max;
    if (!L4D_IsPlayerIncapacitated(k)) SetEntProp(k, Prop_Send, "m_iHealth", hp);
}

public Action Timer_KickBot(Handle t, int uid) {
    int c = GetClientOfUserId(uid);
    if (c > 0 && IsClientInGame(c) && !IsClientInKickQueue(c) && IsFakeClient(c)) {
        g_iStuck[c] = -1000;
        KickClient(c);
    }
    return Plugin_Continue;
}

// Alone 模式下，生还者打舌头特感只造成 1/5 伤害
public void Event_PlayerHurt(Event e, const char[] n, bool b) {
    if (!cAlone.BoolValue) return;
    int victim = GetClientOfUserId(GetEventInt(e, "userid"));
    int attacker = GetClientOfUserId(GetEventInt(e, "attacker"));
    if (!IsSurvivor(attacker) || !IsInfBot(victim)) return;
    if (GetEntProp(victim, Prop_Send, "m_zombieClass") != Z_SMOKER) return;
    if (GetEntPropEnt(victim, Prop_Send, "m_tongueVictim") <= 0) return;
    int health = GetEventInt(e, "health") - GetEventInt(e, "dmg_health") * 5;
    SetEntityHealth(victim, health < 1 ? 0 : health);
}

// ===== 配置 =====
void RegisterConVars() {
    cHud = CreateConVar("Hud_Text", "0", "是否开启HUD", CVAR_FLAG, true, 0.0, true, 1.0);
    cBlood = CreateConVar("ReturnBlood", "0", "是否开启杀特回血2HP", CVAR_FLAG, true, 0.0, true, 1.0);
    cAlone = CreateConVar("AloneMode", "0", "是否开启单人装逼模式", CVAR_FLAG, true, 0.0, true, 1.0);
    cHunter = CreateConVar("HunterMode", "0", "是否开启Hunter模式", CVAR_FLAG, true, 0.0, true, 1.0);
    cBack = CreateConVar("spawn_back_chance", "0.25", "正常模式地图流程后方刷特概率，每局随机0.3-0.8；单人/Hunter模式固定0.25", CVAR_FLAG, true, 0.0, true, 1.0);
    cLimit = CreateConVar("l4d_infected_limit", "6", "一次刷出多少特感", CVAR_FLAG, true, 0.0);
    cInterval = CreateConVar("versus_special_respawn_interval", "16.0", "对抗模式下刷特基础时间；以4特×1.5为基准，每增减1特倍率增减0.1", CVAR_FLAG, true, 0.0);
    cMinDist = CreateConVar("spawn_min_dist", "250.0", "刷特最近距离设定", CVAR_FLAG, true, 0.0);
    cProc = CreateConVar("max_process_per_frame", "30", "每帧处理候选刷点数量上限(性能)", CVAR_FLAG, true, 1.0, true, 100.0);
    cScan = CreateConVar("nav_area_scan_per_frame", "1000", "每帧扫描附近导航区域数量上限(性能)", CVAR_FLAG, true, 1.0, true, 2000.0);
    cStuck = CreateConVar("stuck_max_count", "50", "特感卡住计数上限，超过后传送重刷", CVAR_FLAG, true, 1.0, true, 500.0);
    cDistMax = CreateConVar("spawn_dist_max", "1000.0", "刷特距离上限，超过后重置为默认距离", CVAR_FLAG, true, 100.0, true, 5000.0);

    cInterval.AddChangeHook(OnIntervalChanged);
    cLimit.AddChangeHook(OnLimitChanged);
    cMinDist.AddChangeHook(OnMinDistChanged);
    cProc.AddChangeHook(OnPerfChanged); cScan.AddChangeHook(OnPerfChanged);
    cStuck.AddChangeHook(OnPerfChanged); cDistMax.AddChangeHook(OnPerfChanged);
}

void HookGameEvents() {
    HookEvent("player_death", OnPlayerDeath, EventHookMode_PostNoCopy);
    HookEvent("round_start", OnRoundStart, EventHookMode_PostNoCopy);
    HookEvent("finale_win", OnRoundEnd, EventHookMode_PostNoCopy);
    HookEvent("map_transition", OnRoundEnd, EventHookMode_PostNoCopy);
    HookEvent("mission_lost", OnRoundEnd, EventHookMode_PostNoCopy);
    HookEvent("player_hurt", Event_PlayerHurt, EventHookMode_PostNoCopy);
}

void OnIntervalChanged(ConVar c, const char[] o, const char[] n) {
    float old = g_fInterval;
    LoadCvars();
    if (old != g_fInterval) LogMessage("[Alone] 特感复活时间变更: 基础%.2f秒 -> %.2f秒; 当前%d特, 实际复活间隔%.2f秒", old, g_fInterval, g_iLimit, RespawnDelay());
}

void OnLimitChanged(ConVar c, const char[] o, const char[] n) {
    int old = g_iLimit;
    g_iLimit = cLimit.IntValue;
    if (old != g_iLimit) LogMessage("[Alone] 特感数量变更: %d特 -> %d特; 当前实际复活间隔%.2f秒", old, g_iLimit, RespawnDelay());
}

void OnMinDistChanged(ConVar c, const char[] o, const char[] n) { g_fMinDist = cMinDist.FloatValue; }
void OnPerfChanged(ConVar c, const char[] o, const char[] n) { LoadCvars(); }

void LoadCvars() {
    g_fInterval = cInterval.FloatValue; g_iLimit = cLimit.IntValue; g_fMinDist = cMinDist.FloatValue;
    g_iProc = cProc.IntValue; g_iScan = cScan.IntValue;
    g_iStuckMax = cStuck.IntValue; g_fDistMax = cDistMax.FloatValue;
}

// ===== 导航区 =====
// 剔除避让区；检查点区按原版保留（未启用）
public Action Timer_FilterAreas(Handle t) {
    for (int i = hAreas.Length - 1; i >= 0; i--) {
        Address area = hAreas.Get(i);
        if (area == Address_Null || (L4D_GetNavArea_AttributeFlags(area) & NAV_BASE_AVOID)) hAreas.Erase(i);
    }
    return Plugin_Stop;
}

// ===== 刷点流水线 =====
public Action L4D_OnFirstSurvivorLeftSafeArea(int client) {
    g_fNextSpawn = -1.0;
    if (CountdownRunning()) CountdownStop();
    g_iRetry = 0;
    CreateTimer(0.0, Timer_FirstSpawn, _, TIMER_FLAG_NO_MAPCHANGE);
    return Plugin_Continue;
}

public Action Timer_FirstSpawn(Handle t) {
    if (!L4D_HasAnySurvivorLeftSafeArea()) {
        if (++g_iRetry <= 10) CreateTimer(0.1, Timer_FirstSpawn, _, TIMER_FLAG_NO_MAPCHANGE);
        else g_fNextSpawn = GetGameTime();
        return Plugin_Stop;
    }
    g_iRetry = 0;
    StartWave();
    return Plugin_Stop;
}

void StartWave() {
    if (!L4D_HasAnySurvivorLeftSafeArea()) { g_bLate = false; return; }

    g_iRequeue = 0; g_bLate = true;
    int cur = 0;
    for (int i = 1; i <= MaxClients; i++) if (IsInfBot(i) && IsPlayerAlive(i)) cur++;
    g_iMaxSpawn = g_iLimit - cur;
    g_fDist = DIST_DEFAULT;
    BuildPool();

    int surv = 0, bots = 0;
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsClientInGame(i)) continue;
        if (IsSurvivor(i)) surv++;
        else if (IsInfBot(i)) bots++;
    }
    int total = surv + bots + g_iMaxSpawn;
    if (total > ENTITY_LIMIT) g_iMaxSpawn -= total - ENTITY_LIMIT;

    if (g_iMaxSpawn > 0 || g_iRequeue > 0) {
        hValid.Clear();
        if (!g_bTask) { g_bTask = true; RequestFrame(ScanAreas); }
    }
    if (CountdownRunning()) CountdownStop();
}

// 全图导航区分帧扫描：收集领头生还者搜索半径内、其他生还者附近的区域
stock void ScanAreas() {
    if (!g_iAreaIdx) hNear.Clear();
    RefreshSurvs();

    int target = LeadSurvivor();
    int surv[MAX_CLIENTS], n = 0;
    for (int i = 1; i <= MaxClients; i++) {
        if (g_bAlive[i] && !IsPinned(i)) surv[n++] = i;
    }

    int processed = 0;
    float pos[3];
    while (g_iAreaIdx < hAreas.Length && processed < g_iScan) {
        Address area = hAreas.Get(g_iAreaIdx);
        if (area == Address_Null) { g_iAreaIdx++; processed++; continue; }
        L4D_FindRandomSpot(area, pos);
        for (int k = 0; k < n; k++) {
            int s = surv[k];
            float limit = (s == target) ? g_fDist : SURV_DIST;
            if (GetVectorDistance(pos, g_fOrigin[s]) < limit) { hNear.Push(area); break; }
        }
        g_iAreaIdx++; processed++;
    }

    if (g_iAreaIdx >= hAreas.Length) { g_iAreaIdx = 0; g_bTask = false; RequestFrame(BeginFilter); }
    else RequestFrame(ScanAreas);
}

void BeginFilter() { g_iValidIdx = 0; g_bFinding = true; hValid.Clear(); }
void StopFilter() { g_bFinding = false; g_iValidIdx = 0; hValid.Clear(); }

public void OnGameFrame() {
    if (!g_bFinding) return;
    RefreshSurvs();

    int processed = 0, len = hNear.Length;
    float pos[3];
    float base = g_fDist + NAV_RANGE;

    while (g_iValidIdx < len && processed < g_iProc) {
        Address area = hNear.Get(g_iValidIdx);
        if (area == Address_Null) { g_iValidIdx++; processed++; continue; }
        L4D_FindRandomSpot(area, pos);

        int closest; float cdist;
        if (!TooClose(pos) && !IsVisible(pos, area, closest, cdist, true) && closest != -1) {
            Address sarea = L4D_GetLastKnownArea(closest);
            if (L4D2_NavAreaBuildPath(area, sarea, base, TEAM_INFECTED, false) && !IsStuckPos(pos)) {
                hValid.PushArray(pos, 3);
            }
        }
        g_iValidIdx++; processed++;
    }

    if (g_iValidIdx >= len) {
        if (g_iMaxSpawn > 0 || g_iRequeue > 0) RequestFrame(DoSpawn);
        g_bFinding = false;
    }
}

public void DoSpawn() {
    if (g_iMaxSpawn + g_iRequeue <= 0) return;
    RefreshSurvs();

    while (hValid.Length > 0 && g_iMaxSpawn + g_iRequeue > 0) {
        float pos[3];
        if (!TakePos(pos)) break;

        Address area = L4D_GetNearestNavArea(pos, NAV_RANGE, false, false, false, TEAM_INFECTED);
        int dc; float dd;
        if (IsVisible(pos, area, dc, dd, true)) continue;

        // Tank 在场时允许流程后方刷特；特感上限 ≤2 时全模式禁止，否则按模式概率放行
        if (!L4D2_IsTankInPlay() && IsBehindFlow(area)) {
            if (g_iLimit <= 2) continue;
            float chance = (cAlone.BoolValue || cHunter.BoolValue) ? 0.25 : cBack.FloatValue;
            if (chance <= 0.0 || GetRandomFloat(0.0, 1.0) > chance) continue;
        }

        int bot = CreateInfected(cHunter.BoolValue ? Z_HUNTER : PickClass());
        if (bot == -1 || !IsClientInGame(bot)) continue;

        if (g_iRequeue > 0) g_iRequeue--;
        else if (g_iMaxSpawn > 0) g_iMaxSpawn--;

        g_fLastPos[bot] = pos;
        TeleportEntity(bot, pos, NULL_VECTOR, NULL_VECTOR);
        L4D_WarpToValidPositionIfStuck(bot);
        g_iStuck[bot] = 0;
    }

    if (g_iMaxSpawn + g_iRequeue > 0) ExpandAndRetry();
}

void ExpandAndRetry() {
    StopFilter();
    if (g_fDist >= g_fDistMax) g_fDist = DIST_DEFAULT;
    else { g_fDist += DIST_STEP; BeginFilter(); }
    if (!g_bTask) { g_bTask = true; RequestFrame(ScanAreas); }
}

// 随机取点，取出即删
static bool TakePos(float pos[3]) {
    int len = hValid.Length;
    if (!len) return false;
    int idx = GetRandomInt(0, len - 1);
    hValid.GetArray(idx, pos, 3);
    hValid.Erase(idx);
    return true;
}

// ===== 类型池与创建 =====
stock void BuildPool() {
    hPool.Clear();
    bool alone = cAlone.BoolValue;

    int counts[Z_COUNT] = {0, 0, 0, 0, 0, 0, 0};
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsClientInGame(i) || GetClientTeam(i) != TEAM_INFECTED) continue;
        int z = GetEntProp(i, Prop_Send, "m_zombieClass");
        if (z >= Z_SMOKER && z <= Z_CHARGER) counts[z]++;
    }

    for (int z = Z_SMOKER; z <= Z_CHARGER; z++) {
        if (alone && (z == Z_BOOMER || z == Z_SPITTER)) continue;  // Alone 模式硬禁
        int n = ClassLimit(z) - counts[z];
        for (int a = 0; a < n; a++) hPool.Push(z);
    }
}

stock int PickClass() {
    int len = hPool.Length;
    if (len <= 0) return Z_HUNTER;
    int idx = GetRandomInt(0, len - 1);
    int z = hPool.Get(idx);
    if (z == Z_BOOMER || z == Z_SPITTER) {  // Boomer/Spitter 二次重抽，降低出现率
        idx = GetRandomInt(0, len - 1);
        z = hPool.Get(idx);
    }
    hPool.Erase(idx);
    return z;
}

static int ClassLimit(int z) {
    static ConVar limit[Z_COUNT];
    if (!limit[z]) {
        char name[16];
        Format(name, sizeof name, "z_%s_limit", zNames[z]);
        limit[z] = FindConVar(name);
        if (!limit[z]) return 0;  // 找不到时下次重试，不缓存空结果
    }
    return limit[z].IntValue;
}

int CreateInfected(int z) {
    int bot = SDKCall(hCreateBot[z], zBotNames[z]);
    if (bot <= 0 || bot > MaxClients || !IsClientInGame(bot)) return bot;

    SetEntityModel(bot, zModels[z]);
    ChangeClientTeam(bot, TEAM_INFECTED);
    SetEntProp(bot, Prop_Send, "m_usSolidFlags", 16);
    SetEntProp(bot, Prop_Send, "movetype", 2);
    SetEntProp(bot, Prop_Send, "deadflag", 0);
    SetEntProp(bot, Prop_Send, "m_lifeState", 1);
    SetEntProp(bot, Prop_Send, "m_iObserverMode", 0);
    SetEntProp(bot, Prop_Send, "m_iPlayerState", 0);
    SetEntProp(bot, Prop_Send, "m_zombieState", 0);
    DispatchSpawn(bot);
    ActivateEntity(bot);
    return bot;
}

static void PrecacheModels() {
    for (int z = Z_SMOKER; z <= Z_CHARGER; z++) {
        if (!IsModelPrecached(zModels[z])) PrecacheModel(zModels[z], true);
    }
}

// ===== 卡死巡检与重置 =====
public Action Timer_Tick(Handle t) {
    RefreshSurvs();

    if (g_bLate && g_iMaxSpawn <= 0 && g_fNextSpawn < 0.0) {
        hPool.Clear();
        if (CountdownRunning()) CountdownStop();
        float wait = RespawnDelay();
        if (cHud.BoolValue) CountdownStart(wait);
        g_fNextSpawn = GetGameTime() + wait;
        g_bLate = false;
    }

    g_iTick++;
    bool checkDoors = (g_iTick % DOOR_TICKS == 0);
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsInfBot(i) || !IsPlayerAlive(i) || IsPinning(i)) { g_iStuck[i] = 0; continue; }

        float pos[3];
        GetClientAbsOrigin(i, pos);

        if (checkDoors) {
            int door = L4D_FindEntityByClassnameNearest("prop_door_rotating", pos, DOOR_DIST);
            if (door > 0) SDKHooks_TakeDamage(door, i, i, DOOR_DMG, DOOR_DMG_TYPE, _, pos);
        }

        Address area = L4D_GetNearestNavArea(pos, 300.0, false, false, false, 3);
        int dc; float dd;
        if (!IsVisible(pos, area, dc, dd, false) || GetVectorDistance(g_fLastPos[i], pos) < STUCK_MOVE) {
            HandleStuck(i);
            L4D_WarpToValidPositionIfStuck(i);
        } else g_iStuck[i] = 0;
    }

    if (g_fNextSpawn >= 0.0 && GetGameTime() >= g_fNextSpawn) {
        g_fNextSpawn = -1.0;
        StartWave();
    }
    return Plugin_Continue;
}

static void HandleStuck(int i) {
    if (g_iStuck[i] > g_iStuckMax) {
        g_fDist = DIST_DEFAULT;
        g_iStuck[i] = -1000;
        g_iRequeue++;
        hPool.Push(GetEntProp(i, Prop_Send, "m_zombieClass"));
        KickClient(i);
        RequestFrame(BeginFilter);
    } else g_iStuck[i] += STUCK_STEP;
}

void ResetAll(bool kick = false) {
    g_bTask = false; g_bFinding = false; g_bLate = false;
    g_iValidIdx = 0; g_iAreaIdx = 0; g_iMaxSpawn = 0; g_iRequeue = 0; g_iRetry = 0;
    g_fNextSpawn = -1.0;
    hNear.Clear(); hPool.Clear(); hValid.Clear();
    if (CountdownRunning()) CountdownStop();
    if (!kick) return;

    for (int i = 1; i <= MaxClients; i++) {
        if (IsInfBot(i)) {
            g_iStuck[i] = 0;
            if (IsClientInGame(i) && !IsClientInKickQueue(i)) KickClient(i);
        }
        if (!L4D_HasAnySurvivorLeftSafeArea() && IsSurvivor(i) && !IsPlayerAlive(i)) L4D_RespawnPlayer(i);
    }
}

// ===== 可见性 / 寻路 / 射线 =====
// 返回 true 表示过近或可被看见，不应在此生成
stock bool IsVisible(const float pos[3], Address area, int &closest, float &cdist, bool checkMin) {
    closest = -1; cdist = 999999.0;
    float check[3];
    check = pos;
    check[2] += Z_OFFSET;

    for (int i = 1; i <= MaxClients; i++) {
        if (!g_bAlive[i]) continue;
        float d = GetVectorDistance(pos, g_fOrigin[i]);
        if (d < cdist) { cdist = d; closest = i; }
        if (checkMin && d < g_fMinDist) return true;
        if (L4D2_IsVisibleToPlayer(i, TEAM_SURVIVOR, TEAM_INFECTED, area, check)) return true;
        TR_TraceRayFilter(g_fOrigin[i], check, MASK_VISIBLE, RayType_EndPoint, TraceFilter, i);
        if (!TR_DidHit()) return true;
    }
    return false;
}

// 四条体对角线从脚向头打 NPC 固体笔刷
static bool IsStuckPos(float pos[3]) {
    for (int i = 0; i < 4; i++) {
        float sx = (i & 1) ? 1.0 : -1.0;
        float sy = (i & 2) ? 1.0 : -1.0;
        float a[3], b[3];
        a[0] = pos[0] + sx * 20.0; b[0] = pos[0] - sx * 20.0;
        a[1] = pos[1] + sy * 20.0; b[1] = pos[1] - sy * 20.0;
        a[2] = pos[2] + 10.0; b[2] = pos[2] + 70.0;
        TR_TraceRayFilter(a, b, MASK_NPCSOLID_BRUSHONLY, RayType_EndPoint, TraceFilter);
        if (TR_DidHit()) return true;
    }
    return false;
}

// 忽略玩家与可穿过的物理障碍；普通实体一律挡射线
stock bool TraceFilter(int e, int mask) {
    if (e <= MaxClients || !IsValidEntity(e)) return false;

    char cls[20];
    GetEntityClassname(e, cls, sizeof cls);
    if (strcmp(cls, "env_physics_blocker") == 0) {
        int bt = GetEntProp(e, Prop_Data, "m_nBlockType");
        return !(bt == 1 || bt == 2);
    }
    return true;
}

static bool TooClose(const float pos[3]) {
    float p[3];
    for (int i = 0; i < hValid.Length; i++) {
        hValid.GetArray(i, p, 3);
        if (GetVectorDistance(pos, p) < MIN_POS_DIST) return true;
    }
    return false;
}

// ===== 查询工具 =====
static void RefreshSurvs() {
    for (int i = 1; i <= MaxClients; i++) {
        g_bAlive[i] = IsSurvivor(i) && IsPlayerAlive(i);
        if (g_bAlive[i]) GetClientAbsOrigin(i, g_fOrigin[i]);
    }
}

// Flow 最高且状态有效的生还者，作为本轮搜索的主要目标
static int LeadSurvivor() {
    int best = -1;
    float bestFlow = -1.0;
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsSurvivor(i) || !IsPlayerAlive(i)) continue;
        if (L4D_IsPlayerIncapacitated(i) || L4D_IsPlayerHangingFromLedge(i)) continue;
        float flow = L4D2Direct_GetFlowDistance(i);
        if (flow > bestFlow) { bestFlow = flow; best = i; }
    }
    return best;
}

// Flow 最低的有效存活生还者，即走在队伍最后的人
static int TrailSurvivor() {
    int best = -1;
    float lowest = 999999.0;
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsSurvivor(i) || !IsPlayerAlive(i)) continue;
        if (L4D_IsPlayerIncapacitated(i) || L4D_IsPlayerHangingFromLedge(i)) continue;
        float flow = L4D2Direct_GetFlowDistance(i);
        if (flow > 0.0 && flow < lowest) { lowest = flow; best = i; }
    }
    return best;
}

static bool IsBehindFlow(Address area) {
    int trail = TrailSurvivor();
    if (trail == -1) return false;
    float spawnFlow = L4D2Direct_GetTerrorNavAreaFlow(area);
    float survFlow = L4D2Direct_GetFlowDistance(trail);
    if (spawnFlow <= 0.0 || survFlow <= 0.0) return false;  // Flow 无效时不做方向过滤
    return spawnFlow < survFlow;
}

static bool IsPinned(int c) {
    return GetEntPropEnt(c, Prop_Send, "m_tongueOwner") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pounceAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_carryAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pummelAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_jockeyAttacker") > 0;
}

static bool IsPinning(int c) {
    return GetEntPropEnt(c, Prop_Send, "m_tongueVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_jockeyVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pounceVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pummelVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_carryVictim") > 0;
}

static bool IsInfBot(int c) {
    if (c <= 0 || c > MaxClients || !IsClientInGame(c) || !IsFakeClient(c)) return false;
    int z = GetEntProp(c, Prop_Send, "m_zombieClass");
    return GetClientTeam(c) == TEAM_INFECTED && z >= Z_SMOKER && z <= Z_CHARGER;
}

static bool IsSurvivor(int c) {
    return c > 0 && c <= MaxClients && IsClientInGame(c) && GetClientTeam(c) == TEAM_SURVIVOR;
}

static float RespawnDelay() {
    float mult = RESPAWN_MULT + float(g_iLimit - 6) * 0.1;
    if (mult > RESPAWN_MULT) mult = RESPAWN_MULT;
    float v = g_fInterval * mult;
    return v < 1.0 ? 1.0 : v;
}

// 强制特感激进模式
public Action L4D_OnGetScriptValueInt(const char[] key, int &ret) {
    if ((strcmp(key, "cm_ShouldHurry", false) == 0 || strcmp(key, "cm_AggressiveSpecials", false) == 0) && ret != 1) {
        ret = 1;
        return Plugin_Handled;
    }
    return Plugin_Continue;
}

// ===== Gamedata / SDKCall =====
void GetGamedata() {
    char path[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, path, sizeof path, "gamedata/%s.txt", GAMEDATA);
    if (FileExists(path)) hConf = LoadGameConfigFile(GAMEDATA);
    PrepSDKCall();
}

static void ReadCStr(Address addr, char[] buf, int len) {
    int i = 0;
    while (i < len) {
        char v = LoadFromAddress(addr + view_as<Address>(i), NumberType_Int8);
        if (!v) { buf[i] = 0; break; }
        buf[i] = v;
        i++;
    }
    buf[len - 1] = 0;
}

// 签名版本：NextBotCreatePlayerBot<Smoker> 等
static Handle PrepSigCall(int z) {
    char sig[64];
    Format(sig, sizeof sig, "NextBotCreatePlayerBot<%s>", zBotNames[z]);
    StartPrepSDKCall(SDKCall_Static);
    if (!PrepSDKCall_SetFromConf(hConf, SDKConf_Signature, sig)) SetFailState("Unable to find %s signature in gamedata file.", sig);
    PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);
    PrepSDKCall_SetReturnInfo(SDKType_CBasePlayer, SDKPass_Pointer);
    return EndPrepSDKCall();
}

void PrepSDKCall() {
    if (!hConf) SetFailState("Unable to find %s.txt gamedata.", GAMEDATA);

    Address table = GameConfGetAddress(hConf, "NextBotCreatePlayerBot.jumptable");
    if (table != Address_Null && LoadFromAddress(table, NumberType_Int8) == 0x68) {
        // Windows 跳转表：名称 + 相对偏移
        Handle funcs = CreateTrie();
        for (int i = 0; i < 7; i++) {
            Address base = table + view_as<Address>(i * 12);
            Address nameAddr = view_as<Address>(LoadFromAddress(base + view_as<Address>(1), NumberType_Int32));
            char name[32];
            ReadCStr(nameAddr, name, sizeof name);
            Address fn = base + view_as<Address>(10)
                       + view_as<Address>(LoadFromAddress(base + view_as<Address>(6), NumberType_Int32));
            SetTrieValue(funcs, name, fn);
        }
        for (int z = Z_SMOKER; z <= Z_CHARGER; z++) {
            Address addr;
            StartPrepSDKCall(SDKCall_Static);
            if (!GetTrieValue(funcs, zBotNames[z], addr) || !PrepSDKCall_SetAddress(addr)) {
                SetFailState("Unable to find NextBotCreatePlayerBot<%s> address in memory.", zBotNames[z]);
            }
            PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);
            PrepSDKCall_SetReturnInfo(SDKType_CBasePlayer, SDKPass_Pointer);
            hCreateBot[z] = EndPrepSDKCall();
            if (!hCreateBot[z]) SetFailState("Cannot initialize NextBotCreatePlayerBot<%s> SDKCall.", zBotNames[z]);
        }
        delete funcs;
    } else {
        for (int z = Z_SMOKER; z <= Z_CHARGER; z++) {
            hCreateBot[z] = PrepSigCall(z);
            if (!hCreateBot[z]) SetFailState("Cannot initialize NextBotCreatePlayerBot<%s> SDKCall.", zBotNames[z]);
        }
    }

    StartPrepSDKCall(SDKCall_Entity);
    if (!PrepSDKCall_SetFromConf(hConf, SDKConf_Signature, "Infected::AttackSurvivorTeam")) {
        SetFailState("Unable to find Infected::AttackSurvivorTeam signature in gamedata file.");
    }
    hAttack = EndPrepSDKCall();
    if (!hAttack) SetFailState("Cannot initialize Infected::AttackSurvivorTeam SDKCall.");
}

// ===== HUD 复活倒计时 =====
static CountdownTimer Countdown() { return L4D2Direct_GetScavengeRoundSetupTimer(); }

stock bool CountdownRunning() {
    CountdownTimer t = Countdown();
    return t != CTimer_Null && CTimer_HasStarted(t);
}

stock void CountdownStart(float duration) {
    CountdownTimer t = Countdown();
    if (t == CTimer_Null) return;
    for (int i = 1; i <= MaxClients; i++) {
        if (IsClientInGame(i) && !IsFakeClient(i)) ShowVGUIPanel(i, "ready_countdown", _, true);
    }
    CTimer_Start(t, duration);
}

stock void CountdownStop() {
    CountdownTimer t = Countdown();
    if (t == CTimer_Null) return;
    CTimer_Invalidate(t);
    for (int i = 1; i <= MaxClients; i++) {
        if (IsClientInGame(i) && !IsFakeClient(i)) ShowVGUIPanel(i, "ready_countdown", _, false);
    }
}
