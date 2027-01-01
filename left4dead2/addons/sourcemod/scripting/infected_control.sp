#pragma semicolon 1
#pragma tabsize 0
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <left4dhooks>

// ============================================================================
//  特感刷新控制器（Linux 专用服）
//
//  核心职责是接管特感刷新：
//    由插件自己决定“什么时候、在哪儿、刷几只特感”；
//    刷点终审调用引擎 CDirectorTacticalServices::IsVisibleToTeam（生还者可见即拒点），
//    刷点位置由本插件的距离 / 空间（两条体对角线）规则决定。
//  附带：特感每帧主动攻击、特感激进查询覆盖、巡检拆门与卡死补位、HUD 复活倒计时、杀特回血 2HP。
//
//  一次“波次”的完整流水线：
//    StartWave       算名额（上限 − 场上存活）、重建职业池
//    ScanAreas       分帧遍历全图导航区，把生还者附近的区域收进 hNear
//    BeginFilter     清空候选、游标归零，进入逐帧筛点
//    OnGameFrame     每帧处理若干个候选点：太近/被看见/目标倒地丢掉，合格就建路径（高处点位额外补偿预算），通得进 hValid
//    DoSpawn         从 hValid 按同波间距 / 高度 / 近期点位加权抽点：
//                    引擎终审 → 两条体对角线空间判定 → 建人传送
//    ExpandAndRetry  名额没发完就把搜索半径 +100 再来一轮；到顶则名额不动、半径回 DIST_DEFAULT，
//                    这一拍先停，交给 Timer_Tick 的 0.5 秒兜底再整轮重扫（本波寻路失败缓存仍有效）
//
//  节奏由 Timer_Tick（0.5 秒一次）推进：名额发完或满员清零 → 起复活倒计时 → 到点开下一波。
// ============================================================================

#define CVAR_FLAG FCVAR_NOTIFY
#define ENGINE_SCREEN_VIS_Z 33.0        // 筛点阶段可见性取样高度：候选位置 +33（约特感胸腔）
#define ENGINE_SPAWN_VIS_Z  58.0        // 最终选点可见性取样高度：候选取点位置 +58
#define TEAM_SURVIVOR 2
#define TEAM_INFECTED 3
#define MAX_CLIENTS (MAXPLAYERS + 1)
#define GAMEDATA "spawn_infected_nolimit"
#define NAV_RANGE 250.0                 // 寻路预算的模糊区间，避免点位在临界值上反复被判死
#define MIN_SPAWN_POS_DISTANCE 100.0    // 同批候选刷点之间的最小间距

// 特感职业编号，和引擎 ZombieClassType 一致（Z_TANK 仅作枚举对照，本插件不发 Tank）
#define Z_SMOKER 1
#define Z_BOOMER 2
#define Z_HUNTER 3
#define Z_SPITTER 4
#define Z_JOCKEY 5
#define Z_CHARGER 6
#define Z_TANK 8
#define Z_COUNT 7                       // 数组大小：下标 0..6，0 留空

// ---- 刷点与巡检参数 ----
const float SURV_DIST = 400.0;          // 非领头生还者周围收集导航区的半径
const float STUCK_MOVE = 100.0;         // 离出生点位移小于该值，视为可能卡死
const int   STUCK_STEP = 5;             // 每巡检一次（0.5 秒）累加的疑似卡死计数
const float DIST_DEFAULT = 500.0;       // 每轮找点的起始搜索半径（到顶后也回到这个值）
const float DIST_STEP = 100.0;          // 找不到点时的半径步长
const float HIGH_MULT = 1.3;            // 高差折算成寻路预算的倍率
const float HIGH_MAX = 600.0;           // 高处补偿上限（屋顶绕下来真实路径常 1200+，太低会把高处点位全否掉）
const float HIGH_VIS_HEIGHT = 100.0;    // 高差超过该值时，终审失败后再用 +33 低取样复核一次
const float BATCH_SPAWN_SEPARATION = 400.0; // 同波点位间距：优先选离本波已刷点至少这么远的候选
const int   RECENT_SPAWN_MAX = 24;          // 跨波保留的近期刷点数量
const float RECENT_SPAWN_RADIUS = 350.0;    // 距近期刷点小于该值视为重复点位
const float RECENT_SPAWN_WEIGHT = 0.05;     // 重复点位的抽中权重倍率
const float LOW_SPAWN_HEIGHT = -80.0;       // 低于最近生还者该高度开始降权
const float LOW_SPAWN_WEIGHT = 0.20;        // 低于 -80 时的抽中权重
const float VERY_LOW_SPAWN_HEIGHT = -250.0; // 低于最近生还者该高度重降权
const float VERY_LOW_SPAWN_WEIGHT = 0.05;   // 低于 -250 时的抽中权重
const float RESPAWN_MULT = 1.5;         // 复活间隔基准倍率（6 特时）
const float KICK_DELAY = 0.2;           // 特感死亡后延迟多久踢掉尸体客户端
const float DOOR_DIST = 120.0;          // 巡检时顺手拆门的搜索半径
const float DOOR_DMG = 1200.0;          // 拆门伤害
const float DOOR_HIT_COOLDOWN = 2.0;    // 同一只特感两次拆门的最小间隔
const int   SPAWN_TRY_PER_FRAME = 8;    // DoSpawn 每帧最多尝试抽点的次数（含被拒的），超出留到下一帧
const float EMPTY_RETRY_WAIT = 0.5;     // 满半径整轮空手后的起步重扫间隔（秒），连续空手逐轮递增
const float EMPTY_RETRY_MAX = 3.0;      // 空手重扫间隔上限（秒）

#define DOOR_DMG_TYPE (1 << 1)          // DMG_BLAST

// 职业名 / Bot 模板名 / 模型路径，下标即职业编号
static const char zNames[][] = {"", "smoker", "boomer", "hunter", "spitter", "jockey", "charger"};
static const char zBotNames[][] = {"", "Smoker", "Boomer", "Hunter", "Spitter", "Jockey", "Charger"};
static const char zModels[][] = {"", "models/infected/smoker.mdl", "models/infected/boomer.mdl",
    "models/infected/hunter.mdl", "models/infected/spitter.mdl", "models/infected/jockey.mdl",
    "models/infected/charger.mdl"};

public Plugin myinfo = {
    name = "Direct InfectedSpawn",
    author = "Caibiii",
    description = "特感刷新控制，传送落后特感",
    version = "2026.12.13",
    url = "https://github.com/Caibiii/AnneServer"
};

// ============================================================================
//  全局状态
// ============================================================================

// ---- gamedata 句柄与 SDKCall ----
static Handle hConf;                    // 本插件的 gamedata 配置
static Handle hCreateBot[Z_COUNT];      // NextBotCreatePlayerBot<职业>，下标即职业编号
static Handle hVisTeam;                 // CDirectorTacticalServices::IsVisibleToTeam
static Handle hAttack;                  // Infected::AttackSurvivorTeam

// ---- cvar 句柄 ----
ConVar cLimit, cInterval, cMinDist, cAlone, cHunter, cBlood, cHud;
ConVar cProc, cScan, cPath, cStuck, cDistMax, cWeak, cPressure, cCritical, cRecover, cRecoverDelay,
       cEngineCheck;

// ---- 导航区与候选池 ----
static ArrayList hNear;                 // 本波扫描命中的导航区（Address）
static ArrayList hAllAreas;             // 全图导航区（OnMapStart 后填充，并滤掉不可刷的区域）
static ArrayList hValid;                // 已通过筛点的候选刷点坐标（三个 float 一组）
static ArrayList hPool;                 // 职业袋子：某个职业场上已有几只，就少放几个进来
static ArrayList hBatch;                // 本波已刷出的特感坐标（同波间距判断用）
static ArrayList hRecent;               // 近期已刷点坐标（跨波去重，最多 RECENT_SPAWN_MAX 个）
static StringMap hPathFail;             // 寻路失败缓存："起点区:终点区" -> 已失败过的最大寻路预算

// ---- 波次状态 ----
static bool g_bReady;                   // 导航区就绪，允许所有刷点逻辑
static bool g_bTask;                    // 正在分帧扫描导航区
static bool g_bFinding;                 // 正在逐帧筛候选点
static bool g_bLate;                    // 本波刚结束，等 Timer_Tick 起倒计时
static bool g_bWaveActive;              // 本波还在跑（名额没减到 0）
static int  g_iMaxSpawn;                // 本波剩余名额：StartWave 赋值，刷出一只减 1，别处不改
static int  g_iRequeue;                 // 卡死踢出后允许补刷的名额（不占 g_iMaxSpawn）
static float g_fDist;                   // 本轮搜索半径
static float g_fDistMax = 1250.0;       // 搜索半径上限（spawn_dist_max）

// ---- 巡检与刷出顺序 ----
static int g_iStuck[MAX_CLIENTS];       // 每只特感的疑似卡死计数
static int g_iStuckMax = 50;            // 超过该值就踢掉重刷（stuck_max_count）
static int g_iSpawnSeq[MAX_CLIENTS];    // 刷出顺序，超额回收时用来挑最早刷的那只
static int g_iSeq;                      // 刷出序号计数器
static float g_fNextDoorHit[MAX_CLIENTS]; // 下次允许拆门的时间（拆门冷却）

// ---- 复活节奏 ----
static float g_fInterval;               // 基础复活间隔
static float g_fNextSpawn = -1.0;       // 下一波开波时刻（-1 表示不排队）
static float g_fRetryAt = 0.0;          // 空手退避：下次允许启动整轮重扫的时刻
static int   g_iEmptySweeps = 0;        // 连续“满半径整轮一个都没刷出”的轮数（退避用，刷出一只就清零）

// ---- 生还者快照（每次用到前 RefreshSurvs 刷新）----
static bool  g_bAlive[MAX_CLIENTS];     // 该槽位是否是在场存活生还者
static float g_fOrigin[MAX_CLIENTS][3]; // 脚下坐标
static float g_fLastPos[MAX_CLIENTS][3];// 特感出生点（卡死判定用）

// ---- 性能降载 ----
static int   g_iProc = 40, g_iScan = 1200, g_iPath = 30;   // 配置值
static int   g_iDynPath = 30, g_iDynScan = 1200, g_iDynProc = 40;   // 当前实际生效值（压力大时下调）
static float g_fPressure = 10.53, g_fCritical = 11.11, g_fRecover = 10.53, g_fRecoverDelay = 0.5;
static float g_fLastFrame, g_fSmooth, g_fRecoverStart;      // 帧间隔采样 / 平滑值 / 恢复计时起点
static float g_fMinDist;                                   // spawn_min_dist
static int   g_iLimit;                                     // 特感上限
static int   g_iWeakLimit = 4;                             // 少于该数量时不发 Boomer/Spitter

// ---- 筛点游标 ----
static int g_iValidIdx;                 // hNear 里已处理到的位置
static int g_iAreaIdx;                  // hAllAreas 里已扫描到的位置
static int g_iRetry;                    // 首波“等生还者出安全区”的重试计数
static int g_iAreaRetry;                // 导航区列表为空的初始化重试计数

// ---- 实体类名缓存（射线过滤器用；实体销毁即失效）----
// 只缓存“是不是 env_physics_blocker”，避免每条射线都查一次类名。
#define MAX_ENTITY_INDEX 2048
enum { ENT_UNKNOWN = 0, ENT_PLAIN, ENT_BLOCKER }
static int g_iEntType[MAX_ENTITY_INDEX];

// ============================================================================
//  生命周期
// ============================================================================

public void OnPluginStart() {
    hNear = new ArrayList(); hPool = new ArrayList(); hAllAreas = new ArrayList();
    hValid = new ArrayList(3);
    hBatch = new ArrayList(3); hRecent = new ArrayList(3);
    hPathFail = new StringMap();
    GetGamedata(); RegisterConVars(); HookGameEvents(); LoadCvars();
}

public void OnMapStart() {
    CountdownStop();
    g_bReady = false; g_iRetry = 0; g_iAreaRetry = 0;
    ResetAll(true);
    hAllAreas.Clear(); PrecacheModels();
    // 导航区必须在 OnMapStart 之后至少一帧才能安全读取
    CreateTimer(0.2, Timer_InitAreas, _, TIMER_FLAG_NO_MAPCHANGE);
    CreateTimer(0.5, Timer_Tick, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public void OnMapEnd() {
    g_bReady = false;
    ResetAll();
}

// 实体槽位复用后类名可能变，销毁即让缓存失效
public void OnEntityDestroyed(int entity) {
    if (entity >= 0 && entity < MAX_ENTITY_INDEX) g_iEntType[entity] = ENT_UNKNOWN;
}

public void OnPluginEnd() {
    delete hNear; delete hPool; delete hAllAreas; delete hValid;
    delete hBatch; delete hRecent; delete hPathFail;
    for (int z = Z_SMOKER; z <= Z_CHARGER; z++) delete hCreateBot[z];
    delete hAttack;
    delete hVisTeam;
    delete hConf;
}

// 引擎查询 cm_* 脚本值时强制返回 1：
//   cm_ShouldHurry          → 特感不磨蹭
//   cm_AggressiveSpecials   → 特感激进模式

public Action L4D_OnGetScriptValueInt(const char[] s_Key, int &i_RetVal) {
    if ((strcmp(s_Key, "cm_ShouldHurry", false) == 0 || strcmp(s_Key, "cm_AggressiveSpecials", false) == 0) && i_RetVal != 1) {
        i_RetVal = 1;
        return Plugin_Handled;
    }
    return Plugin_Continue;
}

// ============================================================================
//  回合事件
// ============================================================================
public void OnRoundStart(Event e, const char[] n, bool b) {
    ResetAll();
    CreateTimer(1.0, Timer_ResetRoom, _, TIMER_FLAG_NO_MAPCHANGE);
}

// 开回合一秒后再清一次：这时导演自己的刷特已经跑过一轮，一起收掉
public Action Timer_ResetRoom(Handle t) { ResetAll(true); return Plugin_Stop; }

public void OnRoundEnd(Event e, const char[] n, bool b) { ResetAll(); }

// 特感死亡：延迟踢掉尸体客户端（Spitter 尸体有特殊用途，不踢）；
// ReturnBlood 开着时给击杀的生还者回 2 点血。
public void OnPlayerDeath(Event e, const char[] n, bool b) {
    int v = GetClientOfUserId(GetEventInt(e, "userid"));
    int k = GetClientOfUserId(GetEventInt(e, "attacker"));
    if (!IsInfBot(v)) return;
    g_iStuck[v] = -1000;   // 标记已处理，巡检时跳过
    if (GetEntProp(v, Prop_Send, "m_zombieClass") != Z_SPITTER) {
        CreateTimer(KICK_DELAY, Timer_KickBot, GetClientUserId(v), TIMER_FLAG_NO_MAPCHANGE);
    }
    if (!IsSurvivor(k) || !cBlood.BoolValue) return;
    int max = GetEntProp(k, Prop_Data, "m_iMaxHealth");
    int hp = GetEntProp(k, Prop_Send, "m_iHealth") + 2;
    if (hp > max) hp = max;
    if (!L4D_IsPlayerIncapacitated(k)) SetEntProp(k, Prop_Send, "m_iHealth", hp);
}

// 延迟踢掉已死亡的特感 Bot 客户端（只踢 Bot，且确认还在游戏里 / 不在踢出队列）
public Action Timer_KickBot(Handle t, int uid) {
    if (!g_bReady) return Plugin_Stop;
    int c = GetClientOfUserId(uid);
    if (c > 0 && IsClientInGame(c) && !IsClientInKickQueue(c) && IsFakeClient(c)) {
        g_iStuck[c] = -1000;
        KickClient(c);
    }
    return Plugin_Stop;
}

// ============================================================================
//  配置
// ============================================================================
static void RegisterConVars() {
    // ---- 行为开关 ----
    cHud = CreateConVar("Hud_Text", "0", "是否开启HUD复活倒计时", CVAR_FLAG, true, 0.0, true, 1.0);
    cBlood = CreateConVar("ReturnBlood", "0", "是否开启杀特回血2HP", CVAR_FLAG, true, 0.0, true, 1.0);
    cAlone = CreateConVar("AloneMode", "0", "是否开启单人模式（不发 Boomer/Spitter）", CVAR_FLAG, true, 0.0, true, 1.0);
    cHunter = CreateConVar("HunterMode", "0", "是否开启 Hunter 模式（只刷 Hunter）", CVAR_FLAG, true, 0.0, true, 1.0);

    // ---- 刷特节奏 ----
    cLimit = CreateConVar("l4d_infected_limit", "6", "同时存在的特感数量上限", CVAR_FLAG, true, 0.0);
    cInterval = CreateConVar("versus_special_respawn_interval", "16.0", "刷特基础间隔；6 特时 ×1.5，每少 1 只倍率减 0.1", CVAR_FLAG, true, 0.0);

    // ---- 刷点距离 ----
    cMinDist = CreateConVar("spawn_min_dist", "250.0", "刷特最近距离（离任何生还者比这还近就不刷）", CVAR_FLAG, true, 0.0);
    cDistMax = CreateConVar("spawn_dist_max", "1250.0", "搜索半径上限；到顶后半径回到默认 500 并立即整轮重扫", CVAR_FLAG, true, 100.0, true, 5000.0);

    // ---- 性能 ----
    cProc = CreateConVar("max_process_per_frame", "40", "每帧处理候选刷点数量上限", CVAR_FLAG, true, 1.0, true, 100.0);
    cScan = CreateConVar("nav_area_scan_per_frame", "1200", "每帧扫描导航区数量上限", CVAR_FLAG, true, 1.0, true, 2000.0);
    cPath = CreateConVar("path_build_per_frame", "30", "每帧导航寻路次数上限", CVAR_FLAG, true, 1.0, true, 100.0);
    cPressure = CreateConVar("spawn_sv_pressure_ms", "10.53", "帧耗时超过该值（约 <95FPS）时每帧扫描降到 800 个区、寻路降到 9 次", CVAR_FLAG, true, 1.0, true, 200.0);
    cCritical = CreateConVar("spawn_sv_critical_ms", "11.11", "帧耗时超过该值（约 <90FPS）时每帧扫描降到 600 个区、寻路降到 3 次", CVAR_FLAG, true, 1.0, true, 200.0);
    cRecover = CreateConVar("spawn_sv_recover_ms", "10.53", "帧耗时低于该值时开始恢复寻路次数", CVAR_FLAG, true, 1.0, true, 200.0);
    cRecoverDelay = CreateConVar("spawn_sv_recover_delay", "0.5", "持续低耗时多少秒后恢复配置值", CVAR_FLAG, true, 0.0, true, 60.0);

    // ---- 巡检与职业 ----
    cStuck = CreateConVar("stuck_max_count", "50", "特感卡住计数上限，超过就踢掉重刷（每次巡检 +5）", CVAR_FLAG, true, 1.0, true, 500.0);
    cWeak = CreateConVar("si_weak_spawn_threshold", "4", "特感上限低于该值时不刷 Boomer/Spitter（0 = 关闭）", CVAR_FLAG, true, 0.0, true, 16.0);

    // ---- 引擎侧 ----
    cEngineCheck = CreateConVar("spawn_engine_check", "1", "是否用引擎 IsVisibleToTeam 做可见性判定（生还者可见即拒点）；0 = 跳过引擎可见性判定，只保留距离与空间射线检查", CVAR_FLAG, true, 0.0, true, 1.0);

    // 改了就重读配置
    cInterval.AddChangeHook(OnIntervalChanged);
    cLimit.AddChangeHook(OnLimitChanged);
    cMinDist.AddChangeHook(OnMinDistChanged);
    cProc.AddChangeHook(OnPerfChanged); cScan.AddChangeHook(OnPerfChanged); cPath.AddChangeHook(OnPerfChanged);
    cPressure.AddChangeHook(OnPerfChanged); cCritical.AddChangeHook(OnPerfChanged);
    cRecover.AddChangeHook(OnPerfChanged); cRecoverDelay.AddChangeHook(OnPerfChanged);
    cStuck.AddChangeHook(OnPerfChanged); cDistMax.AddChangeHook(OnPerfChanged); cWeak.AddChangeHook(OnPerfChanged);
}

static void HookGameEvents() {
    HookEvent("player_death", OnPlayerDeath, EventHookMode_PostNoCopy);
    HookEvent("round_start", OnRoundStart, EventHookMode_PostNoCopy);
    HookEvent("finale_win", OnRoundEnd, EventHookMode_PostNoCopy);
    HookEvent("map_transition", OnRoundEnd, EventHookMode_PostNoCopy);
    HookEvent("mission_lost", OnRoundEnd, EventHookMode_PostNoCopy);
}

static void OnIntervalChanged(ConVar c, const char[] o, const char[] n) {
    float old = g_fInterval;
    LoadCvars();
    if (old != g_fInterval) {
        LogMessage("[InfectedControl] 复活时间变更: 基础%.2f -> %.2f 秒; 当前 %d 特, 实际间隔 %.2f 秒",
                   old, g_fInterval, g_iLimit, RespawnDelay());
    }
}

static void OnLimitChanged(ConVar c, const char[] o, const char[] n) {
    int old = g_iLimit;
    g_iLimit = cLimit.IntValue;
    if (old != g_iLimit) {
        LogMessage("[InfectedControl] 特感数量变更: %d -> %d 特; 实际间隔 %.2f 秒",
                   old, g_iLimit, RespawnDelay());
    }
}

static void OnMinDistChanged(ConVar c, const char[] o, const char[] n) { g_fMinDist = cMinDist.FloatValue; }
static void OnPerfChanged(ConVar c, const char[] o, const char[] n) { LoadCvars(); }

// 把所有 cvar 读进全局变量（性能相关的同时重置降载基准）
static void LoadCvars() {
    g_fInterval = cInterval.FloatValue; g_iLimit = cLimit.IntValue; g_fMinDist = cMinDist.FloatValue;
    g_iProc = cProc.IntValue; g_iScan = cScan.IntValue; g_iPath = cPath.IntValue;
    g_iDynPath = g_iPath; g_iDynScan = g_iScan; g_iDynProc = g_iProc;
    g_fPressure = cPressure.FloatValue; g_fCritical = cCritical.FloatValue;
    g_fRecover = cRecover.FloatValue; g_fRecoverDelay = cRecoverDelay.FloatValue;
    g_fRecoverStart = 0.0;
    g_iStuckMax = cStuck.IntValue; g_fDistMax = cDistMax.FloatValue; g_iWeakLimit = cWeak.IntValue;
}

// ============================================================================
//  导航区收集
// ============================================================================

// 等导航区可用（最多重试 3 次），拿到后再等 2 秒过滤掉不可刷区域
public Action Timer_InitAreas(Handle t) {
    hAllAreas.Clear();
    L4D_GetAllNavAreas(hAllAreas);
    if (!hAllAreas.Length) {
        if (++g_iAreaRetry <= 3) CreateTimer(1.0, Timer_InitAreas, _, TIMER_FLAG_NO_MAPCHANGE);
        else LogError("[InfectedControl] 导航区列表为空，本图特感刷点不可用");
        return Plugin_Stop;
    }
    g_bReady = true; g_iAreaRetry = 0;
    CreateTimer(2.0, Timer_FilterAreas, _, TIMER_FLAG_NO_MAPCHANGE);
    return Plugin_Stop;
}

// 过滤不可刷的导航区：空指针 / AVOID 属性 / 检查点禁刷 / 电梯区
public Action Timer_FilterAreas(Handle t) {
    if (!g_bReady) return Plugin_Stop;
    for (int i = hAllAreas.Length - 1; i >= 0; i--) {
        Address area = hAllAreas.Get(i);
        if (area == Address_Null
            || (L4D_GetNavArea_AttributeFlags(area) & NAV_BASE_AVOID)
            || (L4D_GetNavArea_SpawnAttributes(area) & NAV_SPAWN_CHECKPOINT)
            || L4D_NavArea_GetElevator(area) > 0) hAllAreas.Erase(i);
    }
    return Plugin_Stop;
}

// ============================================================================
//  刷点流水线
// ============================================================================

// 第一个生还者离开安全区：立刻准备开第一波
public Action L4D_OnFirstSurvivorLeftSafeArea(int client) {
    g_fNextSpawn = -1.0;
    CountdownStop();
    g_iRetry = 0;
    CreateTimer(0.0, Timer_FirstSpawn, _, TIMER_FLAG_NO_MAPCHANGE);
    return Plugin_Continue;
}

// 等“确实有生还者在安全区外”（最多等 1 秒），然后开第一波
public Action Timer_FirstSpawn(Handle t) {
    if (!g_bReady) return Plugin_Stop;
    if (!L4D_HasAnySurvivorLeftSafeArea()) {
        if (++g_iRetry <= 10) CreateTimer(0.1, Timer_FirstSpawn, _, TIMER_FLAG_NO_MAPCHANGE);
        else g_fNextSpawn = GetGameTime();
        return Plugin_Stop;
    }
    g_iRetry = 0;
    // 这一拍开不起来（上一波还在收尾）就挂给 Timer_Tick 一秒后重试，别把第一波丢掉
    if (!StartWave()) g_fNextSpawn = GetGameTime() + 1.0;
    return Plugin_Stop;
}

// 开一波：算名额、重建职业池，然后开始全图收集候选区域。
// 名额 = 上限 − 场上存活，只在开波这一刻算一次；之后只由“刷出一只”减 1。
// 返回值：true = 这一拍已经处理掉了（开起波 / 场上已满转进倒计时）；
//         false = 这一拍被上一波或安全区挡回来了，调用方必须稍后重试，不能把排程丢掉。
static bool StartWave() {
    if (!g_bReady) return false;
    // 本波还在跑 / 还在扫点 / 还在筛点：这一拍开不了新波
    if (g_bWaveActive || g_bFinding || g_bTask) return false;
    if (!L4D_HasAnySurvivorLeftSafeArea()) { g_bLate = false; return false; }

    g_bLate = false;
    g_iRequeue = 0;
    g_iMaxSpawn = g_iLimit - CountSpecials();
    g_fDist = DIST_DEFAULT;
    g_iEmptySweeps = 0; g_fRetryAt = 0.0;
    hBatch.Clear();       // 新的一波重新计算同波间距
    hPathFail.Clear();    // 新的一波重新试寻路
    BuildPool();

    if (g_iMaxSpawn > 0) {
        g_bWaveActive = true;
        hValid.Clear();
        if (!g_bTask) { g_bTask = true; RequestFrame(ScanAreas); }
    } else {
        g_bLate = true;   // 开波时场上已经满了：本波没名额，直接进下一波倒计时
    }
    CountdownStop();      // 倒计时面板必须无条件收掉，不然到点跑完的 0 会一直挂在屏幕上
    return true;
}

// 全图分帧扫描：把“领头生还者 g_fDist 内 / 其他生还者 SURV_DIST 内”的区域收进 hNear。
// 每帧最多处理 g_iDynScan 个区域，扫完把游标归零后交给 BeginFilter。
void ScanAreas() {
    if (!g_bReady) { g_bTask = false; g_bFinding = false; return; }
    if (!g_bTask) return;   // 已被重置/取消（ResetAll 会把 g_bTask 置 false），别再白扫一轮
    RefreshSurvs();
    if (!g_iAreaIdx) hNear.Clear();   // 新一轮扫描的第一帧才清空，后续帧往同一个列表里续

    int target = LeadSurvivor();
    int surv[MAX_CLIENTS], n = 0;
    for (int i = 1; i <= MaxClients; i++) {
        // 被控 / 倒地 / 挂边的生还者都接不了点（和 OnGameFrame 的丢点规则一致），不参与收集
        if (g_bAlive[i] && !IsPinned(i)
            && !L4D_IsPlayerIncapacitated(i)
            && !L4D_IsPlayerHangingFromLedge(i)) surv[n++] = i;
    }

    // 没有可参与收集的生还者（全员被控 / 倒地 / 挂边 / 阵亡）：本轮没有任何候选可收，
    // 直接中止，不要空转遍历全图导航区；交给 Timer_Tick 的兜底每 0.5 秒重试，
    // 有人脱离控制后下一拍就能重新开扫。
    if (n == 0) {
        hNear.Clear(); g_iAreaIdx = 0; g_iValidIdx = 0;
        g_bTask = false; g_bFinding = false;
        return;
    }

    int processed = 0;
    float pos[3];
    while (g_iAreaIdx < hAllAreas.Length && processed < g_iDynScan) {
        Address area = hAllAreas.Get(g_iAreaIdx);
        if (area == Address_Null) { g_iAreaIdx++; processed++; continue; }
        L4D_FindRandomSpot(area, pos);
        for (int k = 0; k < n; k++) {
            int s = surv[k];
            float limit = (s == target) ? g_fDist : SURV_DIST;
            if (GetVectorDistance(pos, g_fOrigin[s]) < limit) { hNear.Push(area); break; }
        }
        g_iAreaIdx++; processed++;
    }

    if (g_iAreaIdx >= hAllAreas.Length) { g_iAreaIdx = 0; g_bTask = false; RequestFrame(BeginFilter); }
    else RequestFrame(ScanAreas);
}

// 进入筛点阶段：候选清空、游标归零，由 OnGameFrame 逐帧处理 hNear
void BeginFilter() {
    if (!g_bReady) return;
    g_iValidIdx = 0; g_bFinding = true; hValid.Clear();
}

// 停止筛点：游标归零并丢掉候选（下一轮重新扫）
static void StopFilter() { g_bFinding = false; g_iValidIdx = 0; hValid.Clear(); }

// 每帧筛点：在 hNear 里给区域取随机点，太近 / 被看见 / 目标状态不对的丢掉，
// 剩下的建寻路，寻路通得才压进 hValid。每帧受 g_iDynProc（候选数）和 g_iDynPath（寻路次数）限制。
public void OnGameFrame() {
    if (!g_bReady) return;
    UpdatePressure();
    //SpecialsAttack();       // 在场特感每帧主动压向生还者
    if (!g_bFinding) return;
    RefreshSurvs();

    int processed = 0, paths = 0, len = hNear.Length;
    float pos[3];
    // 每帧随机二选一寻路预算：搜索半径上限 g_fDistMax，或 当前搜索半径 + 模糊区间。
    // 上限档给绕路点位更多通过机会，近档保留原有的距离约束。
    // float base = (GetRandomInt(1, 2) == 1) ? g_fDist : (g_fDist + NAV_RANGE);
	float base = g_fDist + NAV_RANGE;
    while (g_iValidIdx < len && processed < g_iDynProc) {
        // 本帧寻路配额用完就停（游标不推进），下一帧继续筛这些候选，不能把点直接丢掉
        if (paths >= g_iDynPath) break;
        Address area = hNear.Get(g_iValidIdx);
        L4D_FindRandomSpot(area, pos);
        int closest; float cdist;
        bool vis = IsSpawnVisible(pos, closest, cdist);
        // 丢点：会被看到（含贴脸）/ 找不到最近生还者 / 生还者挂边或倒地或被控
        if (vis || closest == -1
            || L4D_IsPlayerHangingFromLedge(closest)
            || L4D_IsPlayerIncapacitated(closest)
            || IsPinned(closest)) {
            g_iValidIdx++; processed++;
            continue;
        }

        // 高处点位绕路更长：按高差额外放宽寻路预算
        float pathDist = PathDist(pos, closest, base);
        // paths 只统计真正调用了 NavAreaBuildPath 的次数，命中失败缓存不占本帧寻路配额
        bool found = IsPathReachable(area, g_fOrigin[closest], pathDist, paths);
        // 寻路通过后再做候选间距过滤，进缓存的点才足够分散
        if (found && !IsTooCloseToExistingPositions(pos))
            hValid.PushArray(pos, 3);

        g_iValidIdx++; processed++;
    }

    if (g_iValidIdx >= len) {
        if (g_iMaxSpawn > 0 || g_iRequeue > 0) RequestFrame(DoSpawn);
        g_bFinding = false;
    }
}

// 刷特：从 hValid 加权随机抽点（见 TakePos），先过引擎终审、再过两条体对角线空间判定，通过就建人传送。
// 名额（g_iMaxSpawn）由“刷出一只”减 1；补位名额（g_iRequeue）优先消耗，不占名额。
public void DoSpawn() {
    if (!g_bReady || g_iMaxSpawn + g_iRequeue <= 0) return;
    RefreshSurvs();
    bool capBlocked = false;
    // 开场数一次场上人数，之后用“基数 + 本次已建数”判满员。
    // 不能每圈重新 CountSpecials()：同一帧里刚建出来的 bot 常常还没被算进去，
    // 那样会一圈一圈判“没满”，把攒下的补位名额一口气全倒出去。
    int baseCount = CountSpecials();
    int spawnedNow = 0;
    int tries = 0;
    bool budgetOut = false;

    while (hValid.Length > 0 && g_iMaxSpawn + g_iRequeue > 0) {
        // 每帧最多尝试 SPAWN_TRY_PER_FRAME 个候选（含被终审/空间判定拒绝的），
        // 剩下的下一帧接着抽，避免 hValid 很大或拒绝很多时单帧卡出一个尖峰
        if (tries >= SPAWN_TRY_PER_FRAME) { budgetOut = true; break; }
        tries++;

        // 硬顶：场上是满的就一个都不刷，名额和补位一起清零，本波收工
        if (baseCount + spawnedNow >= g_iLimit) {
            capBlocked = true;
            break;
        }
        float pos[3];
        if (!TakePos(pos)) break;   // 候选点用完
        int z = cHunter.BoolValue ? Z_HUNTER : PickClass();

        // 引擎终审：IsVisibleToTeam，被生还者看见就扔掉
        if (!CanSpawnAt(pos)) {
            // 高处补偿：候选点比最近存活生还者高 > HIGH_VIS_HEIGHT 时，
            // 允许再用 +33 低取样终审一次（被矮掩体挡住就放行）
            if (!(HeightAboveClosestSurvivor(pos) > HIGH_VIS_HEIGHT && CanSpawnAt(pos, ENGINE_SCREEN_VIS_Z))) {
                if (!cHunter.BoolValue) hPool.Push(z);   // 职业退回袋子，别把名额吃掉
                continue;
            }
        }
        // 两条体对角线空间判定：放不下特感（卡进几何 / 屋顶太矮）就扔掉
        if (IsStuckPos(pos)) {
            if (!cHunter.BoolValue) hPool.Push(z);
            continue;
        }
        int bot = CreateInfected(z);
        if (bot == -1 || !IsClientInGame(bot)) {
            if (!cHunter.BoolValue) hPool.Push(z);   // 建人失败也别吃掉这个职业
            continue;
        }

        if (g_iRequeue > 0) g_iRequeue--;
        else if (g_iMaxSpawn > 0) g_iMaxSpawn--;

        g_fLastPos[bot] = pos;                             // 记录出生点，巡检判定卡死用
        TeleportEntity(bot, pos, NULL_VECTOR, NULL_VECTOR);
        L4D_WarpToValidPositionIfStuck(bot);               // 落地后若卡在几何里，引擎会挪到合法位置
		//SDKCall(hAttack, bot);
        g_iStuck[bot] = 0;
        g_iSpawnSeq[bot] = ++g_iSeq;                       // 记刷出顺序，超额回收从最早的开始踢
        RememberSpawnPosition(pos);                        // 记入本波已刷点与近期历史
        spawnedNow++;
        g_iEmptySweeps = 0; g_fRetryAt = 0.0;              // 刷出来了就不算空手，退避清零
    }

    if (budgetOut) {
        // 本帧尝试次数用完，名额和候选都还在：下一帧继续
        RequestFrame(DoSpawn);
        return;
    }

    if (g_iMaxSpawn + g_iRequeue > 0) {
        if (capBlocked) {
            // 满员：待复活数量全部归 0，本波收工，进下波倒计时
            g_iMaxSpawn = 0; g_iRequeue = 0;
            g_bWaveActive = false;
            g_bLate = true;
        } else {
            ExpandAndRetry();   // 名额没刷完：扩大半径继续找
        }
    } else {
        g_bWaveActive = false;   // 名额减到 0：本波结束
        g_bLate = true;          // Timer_Tick 看到这个标记才起下一波倒计时
    }
}

// 名额没刷完：半径 +DIST_STEP 再扫一轮；到顶则名额一个不动、半径回 DIST_DEFAULT，
// 但这一拍先停，交给 Timer_Tick 的 0.5 秒兜底重扫（避免一直刷不出时每帧空转占满帧时间）。
// 满半径整轮都没刷出一只时，连续空手就逐轮拉长重扫间隔（0.5 → 1.0 → … 封顶 3 秒），
// 刷出任何一只就清零，正常刷特不受影响。
static void ExpandAndRetry() {
    StopFilter();
    if (g_fDist >= g_fDistMax) {
        g_fDist = DIST_DEFAULT;
        g_iEmptySweeps++;
        float wait = EMPTY_RETRY_WAIT * float(g_iEmptySweeps);
        if (wait > EMPTY_RETRY_MAX) wait = EMPTY_RETRY_MAX;
        g_fRetryAt = GetGameTime() + wait;
        return;
    }
    g_fDist += DIST_STEP;
    // 不要在这里提前 BeginFilter：那样扫描期间 OnGameFrame 会拿没扫完的 hNear 筛点，
    // 扫完 ScanAreas 又会调度 BeginFilter 把结果清掉，纯属重复劳动。
    // 扫描结束后 ScanAreas 自己会 RequestFrame(BeginFilter)。
    if (!g_bTask) { g_bTask = true; RequestFrame(ScanAreas); }
}

// 整轮重扫的公共入口：有候选点直接刷，没有就从 DIST_DEFAULT 重新扫全图；
// 还在空手退避窗口内就先不扫，等 Timer_Tick 下一拍再来。
static void RetryFillScan() {
    if (g_iMaxSpawn + g_iRequeue > 0 && !g_bTask && !g_bFinding) {
        if (hValid.Length > 0) RequestFrame(DoSpawn);
        else if (GetGameTime() >= g_fRetryAt) {
            g_fDist = DIST_DEFAULT;
            g_bTask = true; RequestFrame(ScanAreas);
        }
    }
}

// 候选点相对最近存活生还者的高度差；没有存活生还者时返回 0
static float HeightAboveClosestSurvivor(const float pos[3]) {
    float bestDist = 999999.0, diff = 0.0;
    for (int i = 1; i <= MaxClients; i++) {
        if (!g_bAlive[i]) continue;
        float d = GetVectorDistance(pos, g_fOrigin[i]);
        if (d < bestDist) {
            bestDist = d;
            diff = pos[2] - g_fOrigin[i][2];
        }
    }
    return diff;
}

// 取点：同波优先分散 + 近期/高度加权随机抽一个候选点，抽中后立刻移出列表
static bool TakePos(float pos[3]) {
    int len = hValid.Length;
    if (!len) return false;

    float weights[] = new float[len];
    bool allowed[] = new bool[len];
    float p[3];

    // 第一遍：判断每个候选是否离本波已刷点足够远（顺便缓存，后面不再重复算）。
    // 只要还有满足间距的候选，就只在它们里面抽；全都不满足时退回全量候选。
    bool requireSeparation = false;
    for (int i = 0; i < len; i++) {
        hValid.GetArray(i, p, 3);
        allowed[i] = IsAwayFromCurrentBatch(p);
        if (allowed[i]) requireSeparation = true;
    }

    // 第二遍：每个候选的权重只算一次，同时累加总权重
    float totalWeight = 0.0;
    for (int i = 0; i < len; i++) {
        if (requireSeparation && !allowed[i]) { weights[i] = 0.0; continue; }
        hValid.GetArray(i, p, 3);
        weights[i] = SpawnWeight(p);
        totalWeight += weights[i];
    }
    if (totalWeight <= 0.0) return false;

    // 按权重随机抽：随机值依次减去每个候选点的权重，先减到 <=0 的即中选（纯权重数组，无需再读 hValid）
    float r = GetRandomFloat(0.0, totalWeight);
    int idx = -1, lastAllowed = -1;
    for (int i = 0; i < len; i++) {
        if (weights[i] <= 0.0) continue;
        lastAllowed = i;
        r -= weights[i];
        if (r <= 0.0) { idx = i; break; }
    }
    if (idx == -1) idx = lastAllowed;   // 浮点误差兜底
    if (idx == -1) return false;

    hValid.GetArray(idx, pos, 3);
    hValid.Erase(idx);
    return true;
}

// 该候选点是否离本波已刷出的特感都有足够间距
static bool IsAwayFromCurrentBatch(const float pos[3]) {
    int len = hBatch.Length;
    float spawned[3];
    for (int i = 0; i < len; i++) {
        hBatch.GetArray(i, spawned, 3);
        if (GetVectorDistance(pos, spawned) < BATCH_SPAWN_SEPARATION) return false;
    }
    return true;
}

// 候选点权重：距离最近生还者越低越降权（避免总刷到低层/地下），
// 离近期刷点小于 RECENT_SPAWN_RADIUS 的点位也降权（避免反复刷同一片位置）。
static float SpawnWeight(const float pos[3]) {
    float weight = 1.0;

    // 高度权重：以距离最近的在世生还者为参照，越低权重越小
    float closestDist = 999999.0, closestZ = pos[2];
    for (int i = 1; i <= MaxClients; i++) {
        if (!g_bAlive[i]) continue;
        float d = GetVectorDistance(pos, g_fOrigin[i]);
        if (d < closestDist) { closestDist = d; closestZ = g_fOrigin[i][2]; }
    }
    float heightDiff = pos[2] - closestZ;
    if (heightDiff < VERY_LOW_SPAWN_HEIGHT) weight = VERY_LOW_SPAWN_WEIGHT;
    else if (heightDiff < LOW_SPAWN_HEIGHT) weight = LOW_SPAWN_WEIGHT;

    // 近期刷点权重：靠近任一近期刷点就乘一个很小的倍率
    int len = hRecent.Length;
    float recent[3];
    for (int i = 0; i < len; i++) {
        hRecent.GetArray(i, recent, 3);
        if (GetVectorDistance(pos, recent) < RECENT_SPAWN_RADIUS) {
            weight *= RECENT_SPAWN_WEIGHT;
            break;
        }
    }
    return weight;
}

// 记录一个成功刷出的点位：进入本波列表，同时进入近期历史（超长丢掉最旧的）
static void RememberSpawnPosition(const float pos[3]) {
    hBatch.PushArray(pos, 3);
    hRecent.PushArray(pos, 3);
    if (hRecent.Length > RECENT_SPAWN_MAX) hRecent.Erase(0);
}

// ============================================================================
//  职业袋与建人
// ============================================================================

// 按各职业 z_*_limit 装袋子：场上已有几只就少放几个。
// AloneMode 或特感上限低于 si_weak_spawn_threshold 时不放 Boomer/Spitter。
static void BuildPool() {
    hPool.Clear();
    bool alone = cAlone.BoolValue;
    bool blockWeak = (g_iWeakLimit > 0 && g_iLimit < g_iWeakLimit);

    // 统计场上各职业已有数量（真人特感与 Bot 都算）
    int counts[Z_COUNT] = {0, 0, 0, 0, 0, 0, 0};
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsClientInGame(i) || GetClientTeam(i) != TEAM_INFECTED) continue;
        int z = GetEntProp(i, Prop_Send, "m_zombieClass");
        if (z >= Z_SMOKER && z <= Z_CHARGER) counts[z]++;
    }

    for (int z = Z_SMOKER; z <= Z_CHARGER; z++) {
        if ((z == Z_BOOMER || z == Z_SPITTER) && (alone || blockWeak)) continue;
        int n = ClassLimit(z) - counts[z];
        for (int a = 0; a < n; a++) hPool.Push(z);
    }
}

// 从袋子里摸一个职业：摸到 Boomer/Spitter 再摸一次（相当于降低这两种出现率）；袋子空就退回 Hunter
static int PickClass() {
    int len = hPool.Length;
    if (len <= 0) return Z_HUNTER;
    int idx = GetRandomInt(0, len - 1);
    int z = hPool.Get(idx);
    if (z == Z_BOOMER || z == Z_SPITTER) {
        idx = GetRandomInt(0, len - 1);
        z = hPool.Get(idx);
    }
    hPool.Erase(idx);
    return z;
}

// z_<职业>_limit 的当前值（引擎 cvar，取不到按 0 算）；句柄缓存，只 Find 一次
static int ClassLimit(int z) {
    static ConVar limit[Z_COUNT];
    if (!limit[z]) {
        char name[24];
        Format(name, sizeof name, "z_%s_limit", zNames[z]);
        limit[z] = FindConVar(name);
    }
    return limit[z] ? limit[z].IntValue : 0;
}

// 建一只特感 Bot：先调引擎的 NextBotCreatePlayerBot<职业> 建出客户端，再把模型 / 阵营 / 状态摆正
int CreateInfected(int z) {
    if (!g_bReady || !L4D_HasAnySurvivorLeftSafeArea() || z < Z_SMOKER || z > Z_CHARGER || !hCreateBot[z]) return -1;

    int bot = SDKCall(hCreateBot[z], zBotNames[z]);
    if (bot <= 0 || bot > MaxClients || !IsClientInGame(bot)) return bot;

    // 模型 / 阵营
    SetEntityModel(bot, zModels[z]);
    ChangeClientTeam(bot, TEAM_INFECTED);
    // 碰撞 / 移动类型 / 死亡状态 / 观察者与玩家状态 / 特感状态：全部复位成“活着的可操作 bot”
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

// 预缓存六种特感模型（已缓存则跳过）
static void PrecacheModels() {
    for (int z = Z_SMOKER; z <= Z_CHARGER; z++) {
        if (!IsModelPrecached(zModels[z])) PrecacheModel(zModels[z], true);
    }
}

// ============================================================================
//  巡检：复活节奏 + 卡死处理
// ============================================================================

// 每 0.5 秒一次，做四件事：
//   1) 场上有超上限的特感就回收最旧的；
//   2) 本波结束 / 倒计时到点 → 起倒计时或开下一波；
//   3) 逐只特感巡检：顺手拆门；看不见或长时间没挪窝就累加卡死计数，超限就踢掉并补位；
//   4) 流水线静默兜底：任何一环掉线都重新接上，避免整局不再刷特感。
public Action Timer_Tick(Handle t) {
    if (!g_bReady) return Plugin_Continue;
    RefreshSurvs();
    EnforceSpecialCap();

    // 本波结束：名额发完了才起倒计时；名额还挂着说明本波没跑完，撤掉标记继续扫
    if (g_bLate && g_fNextSpawn < 0.0) {
        if (g_iMaxSpawn > 0) {
            g_bLate = false;
        } else {
            hPool.Clear();
            CountdownStop();
            float wait = RespawnDelay();
            if (cHud.BoolValue) CountdownStart(wait);
            g_fNextSpawn = GetGameTime() + wait;
            g_bLate = false;
        }
    }

    // 逐只特感巡检
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsInfBot(i) || !IsPlayerAlive(i) || IsPinning(i)) { g_iStuck[i] = 0; continue; }

        float pos[3];
        GetClientAbsOrigin(i, pos);

        // 生还者看不见它，或离出生点位移还不到 STUCK_MOVE：都算“疑似卡死”
        if (!IsSeenByTeam(pos) || GetVectorDistance(g_fLastPos[i], pos) < STUCK_MOVE) {
            // 疑似卡住时才顺手拆挡路的门（减少“刷出来就卡在门后”），
            // 同一只特感每隔 DOOR_HIT_COOLDOWN 秒最多拆一次，避免每拍都朝同一扇门灌 1200 伤害
            if (GetGameTime() >= g_fNextDoorHit[i]) {
                int door = L4D_FindEntityByClassnameNearest("prop_door_rotating", pos, DOOR_DIST);
                if (door > 0) {
                    SDKHooks_TakeDamage(door, i, i, DOOR_DMG, DOOR_DMG_TYPE, _, pos);
                    g_fNextDoorHit[i] = GetGameTime() + DOOR_HIT_COOLDOWN;
                }
            }
            HandleStuck(i);
            L4D_WarpToValidPositionIfStuck(i);
        } else {
            g_iStuck[i] = 0;
        }
    }

    // 倒计时到点：开下一波。StartWave 有可能被“上一波还在扫点/筛点”挡回来，
    // 这时必须挂回去一秒后重试；以前这里把队列直接丢掉，就再没人排下一波，HUD 也永远停在 0。
    if (g_fNextSpawn >= 0.0 && GetGameTime() >= g_fNextSpawn) {
        g_fNextSpawn = -1.0;
        if (!StartWave()) g_fNextSpawn = GetGameTime() + 1.0;
    }

    // 兜底：流水线彻底静默（没扫点、没筛点、没排队开波、没在等倒计时）时把它重新接上，
    // 免得任何一拍被占用错过之后，整局变成“永远刷不出特感”。
    if (!g_bTask && !g_bFinding && g_fNextSpawn < 0.0 && !g_bLate) {
        if (g_iMaxSpawn + g_iRequeue <= 0) g_bWaveActive = false;   // 名额都发完了，本波就该算结束
        if (L4D_HasAnySurvivorLeftSafeArea()) {
            if (g_iMaxSpawn + g_iRequeue > 0) RetryFillScan();   // 名额没发完：立即重扫
            else g_bLate = true;                                  // 本波收工：重新起倒计时
        }
    }
    return Plugin_Continue;
}

// 疑似卡死就累加计数；超过 stuck_max_count 就踢掉，并把该职业退回袋子、补位名额 +1，
// 同时把搜索半径重置回默认值，下一轮从近距离重新找点。
static void HandleStuck(int i) {
    if (g_iStuck[i] > g_iStuckMax) {
        g_fDist = DIST_DEFAULT;
        g_iStuck[i] = -1000;   // 标记已处理，避免被重复踢
        g_iRequeue++;
        hPool.Push(GetEntProp(i, Prop_Send, "m_zombieClass"));
        if (g_bReady) KickClient(i);
        RetryFillScan();   // 走正常补位流程：有缓存候选就直接刷，没有就重扫；不直接 BeginFilter 拿旧 hNear 筛
    } else {
        g_iStuck[i] += STUCK_STEP;
    }
}

// 清空全部波次状态；kick = true 时顺手踢掉场上所有特感 Bot、并把安全区里的生还者复活
void ResetAll(bool kick = false) {
    g_bTask = false; g_bFinding = false; g_bLate = false; g_bWaveActive = false;
    g_iValidIdx = 0; g_iAreaIdx = 0; g_iMaxSpawn = 0; g_iRequeue = 0; g_iRetry = 0; g_iAreaRetry = 0;
    g_iSeq = 0;
    for (int s = 0; s < MAX_CLIENTS; s++) { g_iSpawnSeq[s] = 0; g_fNextDoorHit[s] = 0.0; }
    g_fNextSpawn = -1.0;
    g_fRetryAt = 0.0; g_iEmptySweeps = 0;
    hNear.Clear(); hPool.Clear(); hValid.Clear();
    hBatch.Clear(); hRecent.Clear();
    if (hPathFail != null) hPathFail.Clear();
    CountdownStop();
    if (!kick) return;

    for (int i = 1; i <= MaxClients; i++) {
        if (IsInfBot(i)) {
            g_iStuck[i] = 0;
            if (g_bReady && IsClientInGame(i) && !IsClientInKickQueue(i)) KickClient(i);
        }
        if (!L4D_HasAnySurvivorLeftSafeArea() && IsSurvivor(i) && !IsPlayerAlive(i)) L4D_RespawnPlayer(i);
    }
}

// 排除与已缓存候选点距离过近的新点，避免同一批刷点堆在一起
static bool IsTooCloseToExistingPositions(const float pos[3]) {
    int n = hValid.Length;
    if (n == 0) return false;
    float existing[3];
    for (int i = 0; i < n; i++) {
        hValid.GetArray(i, existing, 3);
        if (GetVectorDistance(pos, existing) < MIN_SPAWN_POS_DISTANCE) return true;
    }
    return false;
}

// ============================================================================
//  可见性判定
// ============================================================================

// 任意一名生还者看得见这个点就算“被看见”。
// 直接用引擎终审 CanSpawnAt 代替插件射线：CanSpawnAt 返回 true 表示没被看见。
static bool IsSeenByTeam(const float pos[3]) {
    float check[3];
    check = pos;
    return !CanSpawnAt(check, ENGINE_SCREEN_VIS_Z);
}

// 返回 true 表示这个点不该刷（贴脸或会被看见），顺带给出最近生还者及其距离。
// “贴脸”只看 spawn_min_dist；其余交给 CanSpawnAt（引擎 IsVisibleToTeam）。
static bool IsSpawnVisible(const float pos[3], int &closest, float &cdist) {
    closest = -1; cdist = 999999.0;
    for (int i = 1; i <= MaxClients; i++) {
        if (!g_bAlive[i]) continue;
        float d = GetVectorDistance(pos, g_fOrigin[i]);
        if (d < cdist) { cdist = d; closest = i; }
    }
    if (closest != -1 && cdist < g_fMinDist) return true;   // 贴脸了，不刷
    return IsSeenByTeam(pos);
}

// 高处补偿：点比该生还者高多少，就按 HIGH_MULT 折算成额外寻路预算。
// 用连续函数，避免“98 单位高差没补偿、102 单位突然多 200 预算”的断点；封顶 HIGH_MAX。
static float PathDist(const float pos[3], int survivor, float base) {
    float diff = pos[2] - g_fOrigin[survivor][2];
    if (diff <= 0.0) return base;
    float comp = diff * HIGH_MULT;
    if (comp > HIGH_MAX) comp = HIGH_MAX;
    return base + comp;
}

// ============================================================================
//  空间判定：两条体对角线从脚向头打 NPC 固体笔刷
//  取样盒按引擎特感 hull 定：32×32×72（mins ±16/±16/0，maxs ±16/±16/72）。
//  当前固定用水平 ±15、脚底 +10、头顶 +70 这组实测值：
//  两条线都打不到笔刷才算放得下；任一命中即视为卡点。
//  只认世界笔刷几何：玩家不挡；env_physics_blocker 一律不参与判定（不论 m_nBlockType 是什么值都直接过滤）。
// ============================================================================

// 射线过滤器：决定哪些实体参与“卡点”射线检测
static bool TraceFilter(int e, int mask) {
    if (e == 0) return true;             // world 实体编号为 0，必须放行，否则墙/地面不挡射线
    if (e <= MaxClients) return false;   // 过滤玩家，避免射线被自己/其他角色挡住
    if (!IsValidEntity(e)) return false; // 无效实体不参与

    // 按槽位缓存“是不是 env_physics_blocker”，避免每条射线都查一次类名
    int type = (e >= 0 && e < MAX_ENTITY_INDEX) ? g_iEntType[e] : ENT_UNKNOWN;
    if (!type) {
        char cls[32];
        GetEntityClassname(e, cls, sizeof cls);
        type = StrEqual(cls, "env_physics_blocker") ? ENT_BLOCKER : ENT_PLAIN;
        if (e >= 0 && e < MAX_ENTITY_INDEX) g_iEntType[e] = type;
    }
    // env_physics_blocker 一律过滤：m_nBlockType 返回任何值都不算挡路
    if (type == ENT_BLOCKER) return false;
    return true;
}

// 执行一次只针对 NPC 固体笔刷的射线检测，并返回是否命中
static bool TraceRayForStuck(const float f_Start[3], const float f_End[3]) {
    TR_TraceRayFilter(f_Start, f_End, MASK_NPCSOLID_BRUSHONLY, RayType_EndPoint, TraceFilter);
    return TR_DidHit();
}

// 检测位置是否卡点：左上→右下、左下→右上两条体对角线，任一命中笔刷即返回 true（不能刷）
static bool IsStuckPos(const float pos[3]) {
    float f_RayStart1[3], f_RayEnd1[3];
    f_RayStart1[0] = pos[0] - 15.0; f_RayStart1[1] = pos[1] + 15.0; f_RayStart1[2] = pos[2] + 50.0;
    f_RayEnd1[0] = pos[0] + 15.0; f_RayEnd1[1] = pos[1] - 15.0; f_RayEnd1[2] = pos[2] + 10.0;
    if (TraceRayForStuck(f_RayStart1, f_RayEnd1)) return true;

    float f_RayStart2[3], f_RayEnd2[3];
    f_RayStart2[0] = pos[0] - 15.0; f_RayStart2[1] = pos[1] - 15.0; f_RayStart2[2] = pos[2] + 10.0;
    f_RayEnd2[0] = pos[0] + 15.0; f_RayEnd2[1] = pos[1] + 15.0; f_RayEnd2[2] = pos[2] + 50.0;
    return TraceRayForStuck(f_RayStart2, f_RayEnd2);
}

// ============================================================================
//  引擎终审：CDirectorTacticalServices::IsVisibleToTeam
// ============================================================================

// bool CDirectorTacticalServices::IsVisibleToTeam(const Vector&, int team, int flags,
//     float maxDist, TerrorNavArea*, const CBaseEntity*) const
// 引擎自带的“生还者全队可见”判定：遍历所有存活生还者，用引擎视线掩码 0x2006041 打视线。
// 插件固定以 team=2（生还者）、flags=5（bit0 跳过 PVS 预判 | bit2 跳过导航区禁视检查）、
// maxDist=0、area=0、ignore=0 调用；
// this 从不被读，用 SDKCall_Static 显式压 0。
// 返回 true = 被生还者看见 → 拒点；返回 false = 不可见 → 可以刷。
#define VIS_FLAG_SKIP_PVS  (1 << 0)
#define VIS_FLAG_SKIP_NAV  (1 << 2)
static bool IsVisibleToTeam(const float pos[3]) {
    if (hVisTeam == null) return true;   // 签名没准备好时保守拒点
    return SDKCall(hVisTeam, 0, pos, TEAM_SURVIVOR, VIS_FLAG_SKIP_PVS | VIS_FLAG_SKIP_NAV, 0.0, 0, 0);
}

// 终审入口：在 pos 基础上抬高 zOffset 取样，没被生还者看见返回 true（可刷）。
// spawn_engine_check 0：跳过引擎可见性判定，直接放行。
static bool CanSpawnAt(const float pos[3], float zOffset = ENGINE_SPAWN_VIS_Z) {
    if (!cEngineCheck.BoolValue) return true;
    float check[3];
    check = pos;
    check[2] += zOffset;
    return !IsVisibleToTeam(check);
}

// ============================================================================
//  寻路与性能降载
// ============================================================================

// 建路判定：直接使用 Left4DHooks 的 L4D2_NavAreaBuildPath
// （走引擎 NavAreaBuildPath<ShortestPathCost>，不再经过 VScript 包装）
// 起点直接用候选点所属的导航区，终点取生还者脚下最近导航区。
// 同一对导航区在不超过已知失败预算时直接命中失败缓存，避免反复做注定失败的寻路；
// builds 只统计真正调用引擎寻路的次数（缓存命中不算），用于每帧寻路配额。
static bool IsPathReachable(Address startArea, const float endPos[3], float maxLen, int &builds) {
    Address endArea = view_as<Address>(L4D_GetNearestNavArea(endPos, 300.0, false, false, false, TEAM_INFECTED));
    char key[32];
    Format(key, sizeof key, "%d:%d", view_as<int>(startArea), view_as<int>(endArea));
    float failedDist;
    if (hPathFail != null && hPathFail.GetValue(key, failedDist) && failedDist >= maxLen) return false;

    bool found = L4D2_NavAreaBuildPath(startArea, endArea, maxLen, TEAM_INFECTED, false);
    builds++;
    if (!found && hPathFail != null) {
        // 记录失败过的最大预算：以后只有预算比它更大时才值得再试一次
        if (!hPathFail.GetValue(key, failedDist) || maxLen > failedDist) hPathFail.SetValue(key, maxLen);
    }
    return found;
}

// 按平滑帧耗时降载：高压少扫描 / 少寻路，持续恢复后回到配置值
static void UpdatePressure() {
    float now = GetEngineTime();
    if (g_fLastFrame > 0.0) {
        float ms = (now - g_fLastFrame) * 1000.0;
        if (ms > 0.0 && ms < 250.0) {   // 忽略卡顿 / 切图造成的异常大间隔
            g_fSmooth = (g_fSmooth <= 0.0) ? ms : g_fSmooth * 0.8 + ms * 0.2;
            if (g_fSmooth > g_fCritical) {
                g_fRecoverStart = 0.0; g_iDynScan = 600; g_iDynPath = 3; g_iDynProc = 6;
            } else if (g_fSmooth > g_fPressure) {
                g_fRecoverStart = 0.0; g_iDynScan = 800; g_iDynPath = 9; g_iDynProc = 12;
            } else if (g_fSmooth < g_fRecover) {
                if (g_iDynPath != g_iPath || g_iDynScan != g_iScan || g_iDynProc != g_iProc) {
                    if (g_fRecoverStart <= 0.0) g_fRecoverStart = now;
                    else if (now - g_fRecoverStart >= g_fRecoverDelay) {
                        g_iDynPath = g_iPath; g_iDynScan = g_iScan; g_iDynProc = g_iProc; g_fRecoverStart = 0.0;
                    }
                } else {
                    g_fRecoverStart = 0.0;
                }
            } else {
                g_fRecoverStart = 0.0;
            }
        }
    }
    g_fLastFrame = now;
}

// ============================================================================
//  查询工具
// ============================================================================

// 刷新生还者快照（是否存活 / 脚下坐标）
static void RefreshSurvs() {
    for (int i = 1; i <= MaxClients; i++) {
        g_bAlive[i] = IsSurvivor(i) && IsPlayerAlive(i);
        if (g_bAlive[i]) GetClientAbsOrigin(i, g_fOrigin[i]);
    }
}

// 领头生还者：流程距离最远、且没倒地 / 没挂边 / 没被控的那一个
// （和 ScanAreas 收集 surv 的过滤完全一致，保证 target 一定在 surv 里，g_fDist 半径才生效）
static int LeadSurvivor() {
    int best = -1;
    float bestFlow = -1.0;
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsSurvivor(i) || !IsPlayerAlive(i)) continue;
        if (L4D_IsPlayerIncapacitated(i) || L4D_IsPlayerHangingFromLedge(i) || IsPinned(i)) continue;
        float flow = L4D2Direct_GetFlowDistance(i);
        if (flow > bestFlow) { bestFlow = flow; best = i; }
    }
    return best;
}

// 生还者是否正被控（被舌头 / 扑击 / 拖拽 / 重击 / 骑乘）
static bool IsPinned(int c) {
    return GetEntPropEnt(c, Prop_Send, "m_tongueOwner") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pounceAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_carryAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pummelAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_jockeyAttacker") > 0;
}

// 特感是否正在控人（对应上面五个属性在特感身上的 victim 版本）
static bool IsPinning(int c) {
    return GetEntPropEnt(c, Prop_Send, "m_tongueVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_jockeyVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pounceVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pummelVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_carryVictim") > 0;
}

// 每帧让在场的特感调用一次 Infected::AttackSurvivorTeam，持续主动追打生还者；
// 六种特感和 Tank 都算（IsInfBot 仍只管 Smoker..Charger，避免影响名额/上限等其他逻辑）；
// 正在爬梯子的跳过，避免打断引擎自己的爬梯移动。
static void SpecialsAttack() {
    if (hAttack == null) return;
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsAttackBot(i) || !IsPlayerAlive(i)) continue;
        if (GetEntityMoveType(i) & MOVETYPE_LADDER) continue;
        SDKCall(hAttack, i);
    }
}

// AttackSurvivorTeam 的调用对象：Smoker..Charger 的 Bot，外加 Tank Bot
static bool IsAttackBot(int c) {
    if (c <= 0 || c > MaxClients || !IsClientInGame(c) || !IsFakeClient(c)) return false;
    if (GetClientTeam(c) != TEAM_INFECTED) return false;
    int z = GetEntProp(c, Prop_Send, "m_zombieClass");
    return (z >= Z_SMOKER && z <= Z_CHARGER) || z == Z_TANK;
}

// 是否是本服的特感 Bot（阵营正确且职业在 Smoker..Charger）
static bool IsInfBot(int c) {
    if (c <= 0 || c > MaxClients || !IsClientInGame(c) || !IsFakeClient(c)) return false;
    int z = GetEntProp(c, Prop_Send, "m_zombieClass");
    return GetClientTeam(c) == TEAM_INFECTED && z >= Z_SMOKER && z <= Z_CHARGER;
}

// 场上真实特感数（Smoker..Charger）：真人特感和 Bot 都算，正在被踢的不算（下一帧就没了）
static int CountSpecials() {
    int n = 0;
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsClientInGame(i) || IsClientInKickQueue(i)) continue;
        if (GetClientTeam(i) != TEAM_INFECTED || !IsPlayerAlive(i)) continue;
        int z = GetEntProp(i, Prop_Send, "m_zombieClass");
        if (z >= Z_SMOKER && z <= Z_CHARGER) n++;
    }
    return n;
}

// 硬上限兜底：超过上限就把多出来的踢掉。只踢 Bot（真人超了是玩家自己换的特感，踢人会炸服），
// 优先踢最早刷的（g_iSpawnSeq 为 0 的多半是引擎导演自己补的，最先回收）。
static void EnforceSpecialCap() {
    if (g_iLimit <= 0) return;
    int over = CountSpecials() - g_iLimit;
    if (over <= 0) return;
    while (over-- > 0) {
        int victim = 0, oldest = 0x7FFFFFFF;
        for (int i = 1; i <= MaxClients; i++) {
            if (!IsInfBot(i) || !IsPlayerAlive(i) || IsClientInKickQueue(i)) continue;
            if (g_iSpawnSeq[i] < oldest) { oldest = g_iSpawnSeq[i]; victim = i; }
        }
        if (!victim) return;                 // 剩下的都是真人特感：不动
        g_iSpawnSeq[victim] = 0x7FFFFFFF;    // 标记已选中，避免同一只被反复挑中
        g_iStuck[victim] = -1000;            // 同样标记，巡检不再处理它
        KickClient(victim);
    }
}

// 该客户端是否是在场生还者（含 Bot / 真人）
static bool IsSurvivor(int c) {
    return c > 0 && c <= MaxClients && IsClientInGame(c) && GetClientTeam(c) == TEAM_SURVIVOR;
}

// 复活间隔 = 基础间隔 × 倍率。倍率以“6 特 = 1.5”为基准，每少 1 只减 0.1；
// 上限做了 clamp，所以特感数 >6 时倍率恒为 1.5。最短 1 秒。
static float RespawnDelay() {
    float mult = RESPAWN_MULT + float(g_iLimit - 6) * 0.1;
    if (mult > RESPAWN_MULT) mult = RESPAWN_MULT;
    float v = g_fInterval * mult;
    return v < 1.0 ? 1.0 : v;
}

// ============================================================================
//  gamedata 与 SDKCall 准备
// ============================================================================
static void GetGamedata() {
    char path[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, path, sizeof path, "gamedata/%s.txt", GAMEDATA);
    if (FileExists(path)) hConf = LoadGameConfigFile(GAMEDATA);
    PrepSDKCall();
}

// 签名版本：NextBotCreatePlayerBot<Smoker> 等；入参职业名，返回新客户端实体
static Handle PrepSigCall(int z) {
    char sig[64];
    Format(sig, sizeof sig, "NextBotCreatePlayerBot<%s>", zBotNames[z]);
    StartPrepSDKCall(SDKCall_Static);
    if (!PrepSDKCall_SetFromConf(hConf, SDKConf_Signature, sig)) {
        SetFailState("Unable to find %s signature in gamedata file.", sig);
    }
    PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);
    PrepSDKCall_SetReturnInfo(SDKType_CBasePlayer, SDKPass_Pointer);
    return EndPrepSDKCall();
}

static void PrepSDKCall() {
    if (!hConf) SetFailState("Unable to find %s.txt gamedata.", GAMEDATA);

    // 六个职业的建人函数全部走签名解析
    for (int z = Z_SMOKER; z <= Z_CHARGER; z++) {
        hCreateBot[z] = PrepSigCall(z);
        if (!hCreateBot[z]) SetFailState("Cannot initialize NextBotCreatePlayerBot<%s> SDKCall.", zBotNames[z]);
    }

    // CDirectorTacticalServices::IsVisibleToTeam：this 显式压 0（函数从不读 this）
    StartPrepSDKCall(SDKCall_Static);
    if (!PrepSDKCall_SetFromConf(hConf, SDKConf_Signature, "CDirectorTacticalServices::IsVisibleToTeam")) {
        SetFailState("Cannot find CDirectorTacticalServices::IsVisibleToTeam signature in gamedata (gamedata 只提供 linux 签名).");
    }
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // this
    PrepSDKCall_AddParameter(SDKType_Vector, SDKPass_Pointer);       // const Vector&
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // int team
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // int flags
    PrepSDKCall_AddParameter(SDKType_Float, SDKPass_Plain);          // float maxDist
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // TerrorNavArea*
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // const CBaseEntity*
    PrepSDKCall_SetReturnInfo(SDKType_Bool, SDKPass_Plain);
    hVisTeam = EndPrepSDKCall();
    if (!hVisTeam) SetFailState("Cannot initialize CDirectorTacticalServices::IsVisibleToTeam SDKCall.");

    // Infected::AttackSurvivorTeam：SDKCall_Entity，this 就是特感客户端实体
    StartPrepSDKCall(SDKCall_Entity);
    if (!PrepSDKCall_SetFromConf(hConf, SDKConf_Signature, "Infected::AttackSurvivorTeam")) {
        SetFailState("Unable to find Infected::AttackSurvivorTeam signature in gamedata file.");
    }
    hAttack = EndPrepSDKCall();
    if (!hAttack) SetFailState("Cannot initialize Infected::AttackSurvivorTeam SDKCall, signature is broken.");
}

// ============================================================================
//  HUD 复活倒计时（借用 scavenge 回合准备计时器，配合 ready_countdown 面板）
// ============================================================================
static CountdownTimer Countdown() { return L4D2Direct_GetScavengeRoundSetupTimer(); }

// 起倒计时：对真人客户端弹出 ready_countdown 面板，并把计时器起点重置到当前时刻
static void CountdownStart(float duration) {
    CountdownTimer t = Countdown();
    if (t == CTimer_Null) return;
    for (int i = 1; i <= MaxClients; i++) {
        if (IsClientInGame(i) && !IsFakeClient(i)) ShowVGUIPanel(i, "ready_countdown", _, true);
    }
    // CTimer_Start 对“已经开始过”的计时器是直接返回的（不会重新起算），
    // 必须先 Reset 把起点挪到当前时刻，否则面板会一直显示上次跑完的 0。
    CTimer_Reset(t);
    CTimer_Start(t, duration);
}

// 收倒计时：无条件 Invalidate + 关面板。
// 不能再用 CTimer_HasStarted 做门控——计时器跑完之后这个状态不一定是 false，
// 门控一旦判断错，面板就会带着一个 0 永远挂在屏幕上。
static void CountdownStop() {
    CountdownTimer t = Countdown();
    if (t != CTimer_Null) CTimer_Invalidate(t);
    for (int i = 1; i <= MaxClients; i++) {
        if (IsClientInGame(i) && !IsFakeClient(i)) ShowVGUIPanel(i, "ready_countdown", _, false);
    }
}