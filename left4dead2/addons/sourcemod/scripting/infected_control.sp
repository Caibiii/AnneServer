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
//  职责只有两件事：
//    1) 由插件自己决定“什么时候、在哪儿、刷几只特感”，引擎导演那套刷特被关掉；
//    2) 把引擎 CanZombieSpawnHere 里除“生还者看得见且没雾化”以外的拒点条件全部放开，
//       让刷点位置完全由本插件的距离 / 视线 / 空间规则决定。
//
//  一次“波次”的完整流水线：
//    StartWave     算名额（上限 − 场上存活）、重建职业池
//    ScanAreas     分帧遍历全图导航区，把生还者附近的区域收进 hNear
//    BeginFilter   清空候选、游标归零，进入逐帧筛点
//    OnGameFrame   每帧处理若干个候选点：距离/视线不合格丢掉，合格就建路径，通得进 hValid
//    DoSpawn       从 hValid 按高度权重抽点：四条射线 → 引擎终审 → 建人传送
//    ExpandAndRetry 名额没发完就把搜索半径加 100 再来一轮；到顶则名额不动、半径回 500、
//                   隔 1 秒再整轮重扫（连着重扫整张图会明显掉帧）
//
//  节奏由 Timer_Tick（0.5 秒一次）推进：名额发完或满员清零 → 起复活倒计时 → 到点开下一波。
// ============================================================================

// 引擎视线掩码：墙体 / 可移动物 / 挡视线笔刷 / 怪物，不含 CONTENTS_HITBOX，
// 所以生还者和特感本体不会挡住彼此的视线，只有世界几何、门、道具会挡。
#if !defined CONTENTS_BLOCKLOS
#define CONTENTS_BLOCKLOS 0x40
#endif
#define ENGINE_VISIBLE_MASK (CONTENTS_SOLID|CONTENTS_MOVEABLE|CONTENTS_BLOCKLOS|CONTENTS_MONSTER|CONTENTS_IGNORE_NODRAW_OPAQUE)

#define CVAR_FLAG FCVAR_NOTIFY
#define TEAM_SURVIVOR 2
#define TEAM_INFECTED 3
#define MAX_CLIENTS (MAXPLAYERS + 1)
#define GAMEDATA "spawn_infected_nolimit"
#define NAV_RANGE 250.0          // 寻路预算的模糊区间，避免点位在临界值上反复被判死

// 特感职业编号，和引擎 ZombieClassType 一致
#define Z_SMOKER 1
#define Z_BOOMER 2
#define Z_HUNTER 3
#define Z_SPITTER 4
#define Z_JOCKEY 5
#define Z_CHARGER 6
#define Z_COUNT 7

// ---- 刷点与巡检参数 ----
const float SURV_DIST = 500.0;      // 非领头生还者周围收集导航区的半径
const float STUCK_MOVE = 100.0;     // 离出生点位移小于该值，视为可能卡死
const int   STUCK_STEP = 5;         // 每巡检一次（0.5 秒）累加的疑似卡死计数
const float DIST_DEFAULT = 700.0;   // 每轮找点的起始搜索半径（到顶后也回到这个值）
const float DIST_STEP = 100.0;      // 找不到点时的半径步长
const float HIGH_MULT = 1.3;        // 高差折算成寻路预算的倍率
const float HIGH_MAX = 600.0;       // 高处补偿上限（屋顶绕下来真实路径常 1200+，太低会把高处点位全否掉）
const float W_LOW = 0.10;           // 明显低于生还者的点位权重
const float W_VERY_LOW = 0.05;      // 极低处点位的权重
const float RESPAWN_MULT = 1.5;     // 复活间隔基准倍率（6 特时）
const float KICK_DELAY = 0.2;       // 特感死亡后延迟多久踢掉尸体客户端
const float FILL_RETRY_DELAY = 1.0; // 半径到顶后隔多久从 DIST_DEFAULT 重扫一轮
const float DOOR_DIST = 120.0;      // 顺手拆门的搜索半径
const float DOOR_DMG = 1200.0;      // 拆门伤害

#define DOOR_DMG_TYPE (1 << 1)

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
static Handle hCanSpawn;                // ZombieManager::CanZombieSpawnHere

// ---- cvar 句柄 ----
ConVar cLimit, cInterval, cMinDist, cAlone, cHunter, cBlood, cHud;
ConVar cProc, cScan, cPath, cStuck, cDistMax, cWeak, cPressure, cCritical, cRecover, cRecoverDelay,
       cUseRay, cRayHalf, cRayTop, cRayLow, cEngineCheck, cStopDirector, cAggr, cRetreat, cHurry, cGapDist;
static ConVar cDirNoSpecials;           // 引擎的 director_no_specials（可能不存在）

// ---- 导航区与候选池 ----
static ArrayList hNear;                 // 本帧扫描命中的导航区
static ArrayList hAllAreas;             // 全图导航区（OnMapStart 后填充，并滤掉不可刷的区域）
static ArrayList hValid;                // 已通过筛点的候选刷点坐标（三个 float 一组）
static ArrayList hPool;                 // 职业袋子：某个职业场上已有几只，就少放几个进来
static ArrayList hWavePos;              // 本波已经用过的复活坐标（用于 spawn_gap_dist 间距）
static StringMap hPathFail;             // 寻路失败缓存：区域对 → 已失败的距离上限

// ---- 波次状态 ----
static bool g_bReady;                   // 导航区就绪，允许所有刷点逻辑
static bool g_bTask;                    // 正在分帧扫描导航区
static bool g_bFinding;                 // 正在逐帧筛候选点
static bool g_bLate;                    // 本波刚结束，等 Timer_Tick 起倒计时
static bool g_bWaveActive;              // 本波还在跑（名额没减到 0）
static int  g_iMaxSpawn;                // 本波剩余名额：StartWave 赋值，刷出一只减 1，别处不改
static int  g_iRequeue;                 // 卡死踢出后允许补刷的名额（不占 g_iMaxSpawn）
static float g_fFillAt = -1.0;          // 半径到顶后，下一次整轮重扫的时刻（-1 表示没在等）
static float g_fDist;                   // 本轮搜索半径
static float g_fDistMax = 1250.0;       // 搜索半径上限（spawn_dist_max）

// ---- 巡检与刷出顺序 ----
static int g_iStuck[MAX_CLIENTS];       // 每只特感的疑似卡死计数
static int g_iStuckMax = 50;            // 超过该值就踢掉重刷（stuck_max_count）
static int g_iSpawnSeq[MAX_CLIENTS];    // 刷出顺序，超额回收时用来挑最早刷的那只
static int g_iSeq;

// ---- 复活节奏 ----
static float g_fInterval;               // 基础复活间隔
static float g_fNextSpawn = -1.0;       // 下一波开波时刻（-1 表示不排队）

// ---- 生还者快照（每次用到前 RefreshSurvs 刷新）----
static bool  g_bAlive[MAX_CLIENTS];
static float g_fOrigin[MAX_CLIENTS][3]; // 脚下坐标
static float g_fEye[MAX_CLIENTS][3];    // 眼睛坐标（射线起点）
static float g_fLastPos[MAX_CLIENTS][3];// 特感出生点（卡死判定与间距判定用）

// ---- 性能降载 ----
static int   g_iProc = 40, g_iScan = 1200, g_iPath = 24;   // 配置值
static int   g_iDynPath = 24, g_iDynScan = 1200;           // 当前实际生效值（压力大时下调）
static float g_fPressure = 10.53, g_fCritical = 11.11, g_fRecover = 10.53, g_fRecoverDelay = 1.0;
static float g_fLastFrame, g_fSmooth, g_fRecoverStart;
static float g_fMinDist;                                   // spawn_min_dist
static int   g_iLimit;                                     // 特感上限
static int   g_iWeakLimit = 4;                             // 少于该数量时不发 Boomer/Spitter

// ---- 筛点游标 ----
static int g_iValidIdx;                 // hNear 里已处理到的位置
static int g_iAreaIdx;                  // hAllAreas 里已扫描到的位置
static int g_iRetry;                    // 导航区/开波的重试计数

// ---- 复活位间距 ----
static float g_fGapDist = 400.0;        // spawn_gap_dist：新点离已用过的点至少这么远

// ---- 四条射线参数（spawn_use_ray / spawn_ray_*）----
static bool  g_bUseRay = true;
static float g_fRayHalf = 20.0, g_fRayTop = 70.0, g_fRayLow = 10.0;

// ---- 引擎对象 ----
static Address g_pZM;                   // ZombieManager*，gamedata 解析失败时留 0 也能调用

// ---- 实体类名缓存（射线过滤器用；实体销毁即失效）----
#define MAX_ENTITY_INDEX 2048
enum { ENT_UNKNOWN = 0, ENT_PLAIN, ENT_BLOCKER }
static int g_iEntType[MAX_ENTITY_INDEX];

// ============================================================================
//  内存补丁：地址 / 原始字节 / 状态
//  刷点相关补丁全部常驻（没有开关）；只有 si_aggressive_specials / si_no_retreat
//  两个决策补丁带开关，关掉写回原字节。卸载或换图时统一写回原字节。
// ============================================================================

// 体积 hull：CanZombieSpawnHere 里 28 字节整段抹成 nop
static Address g_aHullAddr;
static int  g_iHullOrig[28];
static bool g_bHullReady, g_bHullOff;

// 导航区封锁（CNavArea::IsBlocked）：那条 jne 抹成 nop，func_nav_blocker 实体保留
static Address g_aBlockAddr;
static int  g_iBlockOrig[6];
static bool g_bBlockReady, g_bBlockOff;

// 引擎安全距离（z_spawn_safety_range）：那条 ja 抹成 nop
static Address g_aSafeAddr;
static int  g_iSafeOrig[6];
static bool g_bSafeReady, g_bSafeOff;

// 遮挡区（nav_obscure_range）：那条 ja 抹成 nop
static Address g_aVisAddr;
static int  g_iVisOrig[6];
static bool g_bVisReady, g_bVisOff;

// 区域禁刷 / TankRun / 职业特判 / 转场 / 僵尸边界 / 区域 +0x54 / 空指针：共 11 个点
enum { AREA_ATTR = 0, AREA_AVOID, AREA_CLASS_NONE, AREA_CLASS_ALL,
       TRANS_EDI, TRANS_JMP, BORDER_EDI, BORDER_JMP, AREA_FLAG54,
       NULL_VIS, NULL_SCAN, AREA_NUM }
static Address g_aArAddr[AREA_NUM];
static int     g_iArOrig[AREA_NUM][6];
static int     g_iArNew[AREA_NUM][6];
static int     g_iArLen[AREA_NUM];
static bool    g_bArReady, g_bArOff;

// 特感侵略性（CDirectorChallengeMode::AggresiveSpecials）：有开关，关掉要能原样还原
static Address g_aAggrAddr;
static int  g_iAggrOrig[3];
static bool g_bAggrReady, g_bAggrOn;

// 特感撤退（CDirectorChallengeMode::SpecialsShouldRetreatToCover）：有开关，关掉要能原样还原
static Address g_aRetreatAddr;
static int  g_iRetreatOrig[3];
static bool g_bRetreatReady, g_bRetreatOn;

// 引擎导演刷特抑制：director_no_specials 的原值（-1 表示还没采集）
static int g_iDirNoSpecialsOrig = -1;

// ============================================================================
//  生命周期
// ============================================================================
public void OnPluginStart() {
    hNear = new ArrayList(); hPool = new ArrayList(); hAllAreas = new ArrayList();
    hValid = new ArrayList(3); hPathFail = new StringMap();
    hWavePos = new ArrayList(3);
    GetGamedata(); RegisterConVars(); HookGameEvents(); LoadCvars(); CacheSafetyCvars();
    ApplyMemoryPatches();   // gamedata 解析完之后统一落位内存补丁
}

public void OnMapStart() {
    CountdownStop();
    g_bReady = false; g_iRetry = 0;
    ResetAll(true);
    hAllAreas.Clear(); PrecacheModels();
    CacheSafetyCvars();
    // 导航区必须在 OnMapStart 之后至少一帧才能安全读取
    CreateTimer(0.2, Timer_InitAreas, _, TIMER_FLAG_NO_MAPCHANGE);
    CreateTimer(0.5, Timer_Tick, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public void OnMapEnd() {
    g_bReady = false;
    HullBypassOff();   // 换图时写回原字节，新图 Timer_InitAreas 里再重新落位
    BlockBypassOff();
    SafeBypassOff();
    if (g_bAggrReady && g_bAggrOn) ApplyAggr(false);
    if (g_bRetreatReady && g_bRetreatOn) ApplyRetreat(false);
    VisionBypassOff();
    AreaBypassOff();
    ResetAll();
}

// cfg_ 可能在插件启动后才执行，重采一次引擎安全半径的原值
public void OnConfigsExecuted() { CacheSafetyCvars(); }

// 实体槽位复用后类名可能变，销毁即让缓存失效
public void OnEntityDestroyed(int entity) {
    if (entity >= 0 && entity < MAX_ENTITY_INDEX) g_iEntType[entity] = ENT_UNKNOWN;
}

// 落位内存补丁（幂等）：解析到就常驻，卸载 / 换图时由 On*End 写回原字节
static void ApplyMemoryPatches() {
    if (g_bHullReady && !g_bHullOff) {
        HullBypassOn();
        LogMessage("[InfectedControl] 体积 hull 已放开（CanZombieSpawnHere 里的 hull 判定已 nop）");
    }
    if (g_bBlockReady && !g_bBlockOff) {
        BlockBypassOn();
        LogMessage("[InfectedControl] 导航区封锁已放开（IsBlocked 判定已 nop，实体保留）");
    }
    if (g_bSafeReady && !g_bSafeOff) {
        SafeBypassOn();
        LogMessage("[InfectedControl] 引擎安全距离已放开（z_spawn_safety_range 那条 ja 已 nop）");
    }
    if (g_bAggrReady) ApplyAggr(cAggr.BoolValue);
    if (g_bRetreatReady) ApplyRetreat(cRetreat.BoolValue);
    if (g_bVisReady && !g_bVisOff) {
        VisionBypassOn();
        LogMessage("[InfectedControl] 遮挡区拒点已放开（nav_obscure_range 那条 ja 已 nop）");
    }
    if (g_bArReady && !g_bArOff) {
        AreaBypassOn();
        LogMessage("[InfectedControl] 引擎终审已放开：区域禁刷 / TankRun / 职业特判 / 转场 / 僵尸边界 / 区域+0x54 / 空指针");
    }
    ApplyDirectorSuppress();
}

// 引擎导演也在自己补特感，和本插件的名额叠加就会超上限：
// 插件运行期间把 director_no_specials 置 1，特感只由本插件发；卸载 / 关开关时还原原值。
static void ApplyDirectorSuppress() {
    if (cDirNoSpecials == null) return;
    if (cStopDirector.BoolValue) {
        if (g_iDirNoSpecialsOrig < 0) g_iDirNoSpecialsOrig = cDirNoSpecials.IntValue;
        if (cDirNoSpecials.IntValue != 1) cDirNoSpecials.IntValue = 1;
    } else if (g_iDirNoSpecialsOrig >= 0 && cDirNoSpecials.IntValue != g_iDirNoSpecialsOrig) {
        cDirNoSpecials.IntValue = g_iDirNoSpecialsOrig;
    }
}

public void OnPatchCvarChanged(ConVar c, const char[] o, const char[] n) { ApplyMemoryPatches(); }

public void OnPluginEnd() {
    HullBypassOff();    // 卸载时保证代码原样
    BlockBypassOff();
    SafeBypassOff();
    if (g_bAggrReady && g_bAggrOn) ApplyAggr(false);
    if (g_bRetreatReady && g_bRetreatOn) ApplyRetreat(false);
    VisionBypassOff();
    AreaBypassOff();
    if (cDirNoSpecials != null && g_iDirNoSpecialsOrig >= 0 && cDirNoSpecials.IntValue != g_iDirNoSpecialsOrig) {
        cDirNoSpecials.IntValue = g_iDirNoSpecialsOrig;
    }
    delete hNear; delete hPool; delete hAllAreas; delete hValid; delete hPathFail;
    delete hWavePos;
    for (int z = 1; z <= 6; z++) delete hCreateBot[z];
    delete hConf;
}

// ============================================================================
//  回合事件
// ============================================================================
public void OnRoundStart(Event e, const char[] n, bool b) {
    ResetAll();
    LogMessage("[InfectedControl] 回合开始: %d特, 实际复活间隔%.2f秒 (基础%.2f秒)", g_iLimit, RespawnDelay(), g_fInterval);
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
    g_iStuck[v] = -1000;
    if (GetEntProp(v, Prop_Send, "m_zombieClass") != Z_SPITTER) {
        CreateTimer(KICK_DELAY, Timer_KickBot, GetClientUserId(v), TIMER_FLAG_NO_MAPCHANGE);
    }
    if (!IsSurvivor(k) || !cBlood.BoolValue) return;
    int max = GetEntProp(k, Prop_Data, "m_iMaxHealth");
    int hp = GetEntProp(k, Prop_Send, "m_iHealth") + 2;
    if (hp > max) hp = max;
    if (!L4D_IsPlayerIncapacitated(k)) SetEntProp(k, Prop_Send, "m_iHealth", hp);
}

public Action Timer_KickBot(Handle t, int uid) {
    if (!g_bReady) return Plugin_Stop;
    int c = GetClientOfUserId(uid);
    if (c > 0 && IsClientInGame(c) && !IsClientInKickQueue(c) && IsFakeClient(c)) {
        g_iStuck[c] = -1000;
        KickClient(c);
    }
    return Plugin_Continue;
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
    cDistMax = CreateConVar("spawn_dist_max", "1250.0", "搜索半径上限，到顶后回到 spawn_dist_max 起点每 1 秒重扫", CVAR_FLAG, true, 100.0, true, 5000.0);
    cGapDist = CreateConVar("spawn_gap_dist", "400.0", "复活位之间最小间距：新点优先挑离本波已用坐标和场上活特感刷点都 >= 该值的点（0 = 关闭）", CVAR_FLAG, true, 0.0, true, 3000.0);

    // ---- 性能 ----
    cProc = CreateConVar("max_process_per_frame", "40", "每帧处理候选刷点数量上限", CVAR_FLAG, true, 1.0, true, 100.0);
    cScan = CreateConVar("nav_area_scan_per_frame", "1200", "每帧扫描导航区数量上限", CVAR_FLAG, true, 1.0, true, 2000.0);
    cPath = CreateConVar("path_build_per_frame", "30", "每帧导航寻路次数上限", CVAR_FLAG, true, 1.0, true, 100.0);
    cPressure = CreateConVar("spawn_sv_pressure_ms", "10.53", "帧耗时超过该值（约 <95FPS）时每帧寻路降到 8 次", CVAR_FLAG, true, 1.0, true, 200.0);
    cCritical = CreateConVar("spawn_sv_critical_ms", "11.11", "帧耗时超过该值（约 <90FPS）时每帧寻路降到 2 次", CVAR_FLAG, true, 1.0, true, 200.0);
    cRecover = CreateConVar("spawn_sv_recover_ms", "10.53", "帧耗时低于该值时开始恢复寻路次数", CVAR_FLAG, true, 1.0, true, 200.0);
    cRecoverDelay = CreateConVar("spawn_sv_recover_delay", "0.5", "持续低耗时多少秒后恢复配置值", CVAR_FLAG, true, 0.0, true, 60.0);

    // ---- 巡检与职业 ----
    cStuck = CreateConVar("stuck_max_count", "50", "特感卡住计数上限，超过就踢掉重刷（每次巡检 +5）", CVAR_FLAG, true, 1.0, true, 500.0);
    cWeak = CreateConVar("si_weak_spawn_threshold", "4", "特感上限低于该值时不刷 Boomer/Spitter（0 = 关闭）", CVAR_FLAG, true, 0.0, true, 16.0);

    // ---- 空间射线 ----
    cUseRay = CreateConVar("spawn_use_ray", "1", "是否用四条交叉射线判空间（0 = 完全交给引擎终审）", CVAR_FLAG, true, 0.0, true, 1.0);
    cRayHalf = CreateConVar("spawn_ray_half", "20.0", "四条射线的水平半幅（特感 hull 是 16）", CVAR_FLAG, true, 4.0, true, 20.0);
    cRayLow = CreateConVar("spawn_ray_low", "10.0", "四条射线的脚底起点高度（太低会命中地板 brush）", CVAR_FLAG, true, 0.0, true, 40.0);
    cRayTop = CreateConVar("spawn_ray_top", "70.0", "四条射线的头顶高度（特感 hull 是 72）", CVAR_FLAG, true, 40.0, true, 80.0);

    // ---- 引擎侧 ----
    cEngineCheck = CreateConVar("spawn_engine_check", "1", "是否用引擎 CanZombieSpawnHere 做终审；0 = 只留插件自己的距离/视线判定（用来二分定位引擎拒点）", CVAR_FLAG, true, 0.0, true, 1.0);
    cStopDirector = CreateConVar("spawn_stop_director_specials", "1", "关掉引擎导演自己那套刷特：1 = 运行期间把 director_no_specials 置 1", CVAR_FLAG, true, 0.0, true, 1.0);
    cAggr = CreateConVar("si_aggressive_specials", "0", "特感侵略性：1 = AggresiveSpecials 函数体改成恒 true；0 = 还原引擎原函数", CVAR_FLAG, true, 0.0, true, 1.0);
    cHurry = CreateConVar("si_should_hurry", "1", "特感不磨蹭：1 = cm_ShouldHurry 恒返回 1；0 = 交回引擎原值", CVAR_FLAG, true, 0.0, true, 1.0);
    cRetreat = CreateConVar("si_no_retreat", "0", "禁止特感撤退：1 = SpecialsShouldRetreatToCover 恒 false（打不过也不后撤躲掩体）；0 = 还原引擎原函数", CVAR_FLAG, true, 0.0, true, 1.0);

    // 改了就重读配置 / 重新落位补丁
    cInterval.AddChangeHook(OnIntervalChanged);
    cLimit.AddChangeHook(OnLimitChanged);
    cMinDist.AddChangeHook(OnMinDistChanged);
    cProc.AddChangeHook(OnPerfChanged); cScan.AddChangeHook(OnPerfChanged); cPath.AddChangeHook(OnPerfChanged);
    cPressure.AddChangeHook(OnPerfChanged); cCritical.AddChangeHook(OnPerfChanged);
    cRecover.AddChangeHook(OnPerfChanged); cRecoverDelay.AddChangeHook(OnPerfChanged);
    cStuck.AddChangeHook(OnPerfChanged); cDistMax.AddChangeHook(OnPerfChanged); cWeak.AddChangeHook(OnPerfChanged);
    cGapDist.AddChangeHook(OnPerfChanged);
    cUseRay.AddChangeHook(OnPerfChanged); cRayHalf.AddChangeHook(OnPerfChanged);
    cRayTop.AddChangeHook(OnPerfChanged); cRayLow.AddChangeHook(OnPerfChanged);
    cAggr.AddChangeHook(OnPatchCvarChanged);
    cRetreat.AddChangeHook(OnPatchCvarChanged);
    cStopDirector.AddChangeHook(OnPatchCvarChanged);

    cDirNoSpecials = FindConVar("director_no_specials");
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
    g_iDynPath = g_iPath; g_iDynScan = g_iScan;
    g_fPressure = cPressure.FloatValue; g_fCritical = cCritical.FloatValue;
    g_fRecover = cRecover.FloatValue; g_fRecoverDelay = cRecoverDelay.FloatValue;
    g_fRecoverStart = 0.0;
    g_iStuckMax = cStuck.IntValue; g_fDistMax = cDistMax.FloatValue; g_iWeakLimit = cWeak.IntValue;
    g_fGapDist = cGapDist.FloatValue;
    g_bUseRay = cUseRay.BoolValue;
    g_fRayHalf = cRayHalf.FloatValue; g_fRayTop = cRayTop.FloatValue; g_fRayLow = cRayLow.FloatValue;
}

// 三个脚本值开关，跟着 cvar 走（内存补丁失败时也能生效）：
//   si_should_hurry        → cm_ShouldHurry 恒 1
//   si_aggressive_specials → cm_AggressiveSpecials 恒 1
//   si_no_retreat          → cm_SpecialsRetreatToCover 恒 0
public Action L4D_OnGetScriptValueInt(const char[] s_Key, int &i_RetVal) {
    if (cHurry != null && cHurry.BoolValue && strcmp(s_Key, "cm_ShouldHurry", false) == 0 && i_RetVal != 1) {
        i_RetVal = 1;
        return Plugin_Handled;
    }
    if (cAggr != null && cAggr.BoolValue && strcmp(s_Key, "cm_AggressiveSpecials", false) == 0 && i_RetVal != 1) {
        i_RetVal = 1;
        return Plugin_Handled;
    }
    if (cRetreat != null && cRetreat.BoolValue && strcmp(s_Key, "cm_SpecialsRetreatToCover", false) == 0 && i_RetVal != 0) {
        i_RetVal = 0;
        return Plugin_Handled;
    }
    return Plugin_Continue;
}

// ============================================================================
//  导航区收集
// ============================================================================

// 等导航区可用（最多重试 3 次），拿到后落位补丁、再花 2 秒过滤掉不可刷区域
public Action Timer_InitAreas(Handle t) {
    hAllAreas.Clear();
    L4D_GetAllNavAreas(hAllAreas);
    if (!hAllAreas.Length) {
        if (++g_iRetry <= 3) CreateTimer(1.0, Timer_InitAreas, _, TIMER_FLAG_NO_MAPCHANGE);
        else LogError("[InfectedControl] 导航区列表为空，本图特感刷点不可用");
        return Plugin_Stop;
    }
    g_bReady = true; g_iRetry = 0;
    ApplyMemoryPatches();   // 换图时 OnMapEnd 写回过，新图重新落位
    CreateTimer(2.0, Timer_FilterAreas, _, TIMER_FLAG_NO_MAPCHANGE);
    return Plugin_Stop;
}

// 过滤不可刷的导航区：AVOID 属性 / 检查点禁刷 / 电梯区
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
    // 终审补丁每波开始前确认一次都在位（幂等，已经 nop 过就是空操作）
    HullBypassOn();
    BlockBypassOn();
    SafeBypassOn();
    VisionBypassOn();
    AreaBypassOn();
    if (!L4D_HasAnySurvivorLeftSafeArea()) { g_bLate = false; return false; }

    hPathFail.Clear(); g_bLate = false;
	g_iMaxSpawn = 0;
    g_iRequeue = 0;
    g_fFillAt = -1.0;
    hWavePos.Clear();      // 新的一波，复活位间距重新开始算
    g_iMaxSpawn = g_iLimit - CountSpecials();
    g_fDist = DIST_DEFAULT;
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
    RefreshSurvs();
    if (!g_iAreaIdx) hNear.Clear();

    int target = LeadSurvivor();
    int surv[MAX_CLIENTS], n = 0;
    for (int i = 1; i <= MaxClients; i++) {
        if (g_bAlive[i] && !IsPinned(i)) surv[n++] = i;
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
// 剩下的建寻路，寻路通得才压进 hValid。每帧受 g_iProc（候选数）和 g_iDynPath（寻路次数）限制。
public void OnGameFrame() {
    if (!g_bReady) return;
    UpdatePressure();
    if (!g_bFinding) return;
    RefreshSurvs();

    int processed = 0, paths = 0, len = hNear.Length;
    float pos[3];
    // 寻路预算带一点随机浮动，避免临界距离上的点每帧一样地被判死或判活
    float base = (GetRandomInt(1, 2) == 2) ? g_fDist + NAV_RANGE : g_fDist;

    while (g_iValidIdx < len && processed < g_iProc) {
        Address area = hNear.Get(g_iValidIdx);
        if (area == Address_Null) { g_iValidIdx++; processed++; continue; }
        L4D_FindRandomSpot(area, pos);

        int closest; float cdist;
        bool vis = IsSpawnVisible(pos, closest, cdist);
        // 丢点：会被看到（含贴脸）/ 找不到最近生还者 / 生还者正被控或倒地 / 本帧寻路配额用完
        if (vis || closest == -1
            || L4D_IsPlayerHangingFromLedge(closest)
            || L4D_IsPlayerIncapacitated(closest)
            || IsPinned(closest)
            || paths >= g_iDynPath) {
            g_iValidIdx++; processed++;
            continue;
        }

        Address sarea = L4D_GetNearestNavArea(g_fOrigin[closest], 300.0, false, false, false, 3);
        if (sarea == Address_Null) { g_iValidIdx++; processed++; continue; }
        float dist = PathDist(pos, closest, base);
        if (CachedFail(area, sarea, dist)) { g_iValidIdx++; processed++; continue; }

        bool found = L4D2_NavAreaBuildPath(area, sarea, dist, TEAM_INFECTED, true);
        paths++;
        if (found) hValid.PushArray(pos, 3);
        else RememberFail(area, sarea, dist);

        g_iValidIdx++; processed++;
    }

    if (g_iValidIdx >= len) {
        if (g_iMaxSpawn > 0 || g_iRequeue > 0) RequestFrame(DoSpawn);
        g_bFinding = false;
    }
}

// 刷特：从 hValid 里按高度权重抽点，先过四条射线、再过引擎终审，通过就建人传送。
// 名额（g_iMaxSpawn）由“刷出一只”减 1；补位名额（g_iRequeue）优先消耗，不占名额。
public void DoSpawn() {
    if (!g_bReady || g_iMaxSpawn + g_iRequeue <= 0) return;
    RefreshSurvs();
    SetSafety(g_fMinDist);   // 整批只在开头设一次，循环里不再动 cvar
    bool capBlocked = false;
    // 开场数一次场上人数，之后用“基数 + 本次已建数”判满员。
    // 不能每圈重新 CountSpecials()：同一帧里刚建出来的 bot 常常还没被算进去，
    // 那样会一圈一圈判“没满”，把攒下的补位名额一口气全倒出去。
    int baseCount = CountSpecials();
    int spawnedNow = 0;

    while (hValid.Length > 0 && g_iMaxSpawn + g_iRequeue > 0) {
        // 硬顶：场上是满的就一个都不刷，名额和补位一起清零，本波收工
        if (baseCount + spawnedNow >= g_iLimit) {
            capBlocked = true;
            break;
        }
        float pos[3];
        if (!TakePos(pos)) break;   // 候选点用完
        int z = cHunter.BoolValue ? Z_HUNTER : PickClass();
        Address area = L4D_GetNearestNavArea(pos);

        // 先做便宜且无副作用的四条射线，再进引擎终审：
        // 终审通过会给该导航区 MarkAreaCleared，被射线否掉的点不该白占这一次标记
        if (IsStuckPos(pos)) {
            if (!cHunter.BoolValue) hPool.Push(z);   // 职业退回袋子，别把名额吃掉
            continue;
        }
        // 引擎终审（转场 / 区域禁刷 / 体积 / 边界 / 圆柱距离 / 可见性 / 雾化，多数已被补丁放开）
        if (!CanSpawnAt(pos, area, z)) {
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

        g_fLastPos[bot] = pos;
        hWavePos.PushArray(pos, 3);   // 记下本波用过的复活位，后面的点要和它保持 spawn_gap_dist
        TeleportEntity(bot, pos, NULL_VECTOR, NULL_VECTOR);
        g_iStuck[bot] = 0;
        g_iSpawnSeq[bot] = ++g_iSeq;  // 记刷出顺序，超额回收从最早的开始踢
        spawnedNow++;
    }

    RestoreSafety();   // 这一批判完，把安全 cvar 还原给引擎自己用
    if (g_iMaxSpawn + g_iRequeue > 0) {
        if (capBlocked) {
            // 满员：待复活数量全部归 0，本波收工，进下波倒计时
            g_iMaxSpawn = 0; g_iRequeue = 0;
            g_fFillAt = -1.0;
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

// 名额没刷完：半径 +100 再扫一轮；到顶则名额一个不动，半径回 DIST_DEFAULT，
// 隔 FILL_RETRY_DELAY 秒由 Timer_Tick 整轮重扫（不隔开就是每帧重扫全图，服务器会卡）。
static void ExpandAndRetry() {
    StopFilter();
    if (g_fDist >= g_fDistMax) {
        g_fDist = DIST_DEFAULT;
        g_fFillAt = GetGameTime() + FILL_RETRY_DELAY;
        return;
    }
    g_fDist += DIST_STEP;
    BeginFilter();
    if (!g_bTask) { g_bTask = true; RequestFrame(ScanAreas); }
}

// 取点规则（链式保留坐标）：
//   1) 先看候选里哪些离“本波保留过的所有复活坐标 + 场上活特感的刷点”都 >= spawn_gap_dist；
//   2) 有合格的，只在合格里按高度权重随机抽一个；
//   3) 一个合格的都没有，就全量随机抽（宁可挤也不空波）；
//   4) 抽中的坐标都会被保留进 hWavePos，下一只继续按第 1 步筛。
static bool TakePos(float pos[3]) {
    int len = hValid.Length;
    if (!len) return false;

    float p[3], total = 0.0;
    int far = 0;
    if (g_fGapDist > 0.0) {
        for (int i = 0; i < len; i++) {
            hValid.GetArray(i, p, 3);
            if (!FarFromUsed(p)) continue;
            total += PosWeight(p); far++;
        }
    }

    int idx = -1;
    if (far > 0) {
        float r = GetRandomFloat(0.0, total);
        for (int i = 0; i < len; i++) {
            hValid.GetArray(i, p, 3);
            if (!FarFromUsed(p)) continue;
            r -= PosWeight(p);
            if (r <= 0.0) { idx = i; break; }
        }
        if (idx < 0) {   // 浮点误差兜底：取第一个够远的
            for (int i = 0; i < len; i++) {
                hValid.GetArray(i, p, 3);
                if (FarFromUsed(p)) { idx = i; break; }
            }
        }
    } else {
        total = 0.0;
        for (int i = 0; i < len; i++) { hValid.GetArray(i, p, 3); total += PosWeight(p); }
        float r = GetRandomFloat(0.0, total);
        idx = len - 1;
        for (int i = 0; i < len; i++) {
            hValid.GetArray(i, p, 3);
            r -= PosWeight(p);
            if (r <= 0.0) { idx = i; break; }
        }
    }

    hValid.GetArray(idx, pos, 3);
    hValid.Erase(idx);
    return true;
}

// 这个点离“本波已用过的复活位”和“场上活特感的刷点”是否都够远
static bool FarFromUsed(const float pos[3]) {
    if (g_fGapDist <= 0.0) return true;
    float p[3];
    for (int i = 0; i < hWavePos.Length; i++) {
        hWavePos.GetArray(i, p, 3);
        if (GetVectorDistance(pos, p) < g_fGapDist) return false;
    }
    for (int i = 1; i <= MaxClients; i++) {
        if (g_iSpawnSeq[i] <= 0 || !IsInfBot(i) || !IsPlayerAlive(i)) continue;
        if (GetVectorDistance(pos, g_fLastPos[i]) < g_fGapDist) return false;
    }
    return true;
}

// 高度权重：明显低于最近生还者的点降权，让刷点更倾向同层或高处
static float PosWeight(const float pos[3]) {
    float nearest = 999999.0, nearZ = pos[2];
    for (int i = 1; i <= MaxClients; i++) {
        if (!g_bAlive[i]) continue;
        float d = GetVectorDistance(pos, g_fOrigin[i]);
        if (d < nearest) { nearest = d; nearZ = g_fOrigin[i][2]; }
    }
    float diff = pos[2] - nearZ;
    if (diff < -250.0) return W_VERY_LOW;
    if (diff < -80.0) return W_LOW;
    return 1.0;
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

    int counts[Z_COUNT] = {0, 0, 0, 0, 0, 0, 0};
    for (int i = 1; i <= MaxClients; i++) {
        if (!IsClientInGame(i) || GetClientTeam(i) != TEAM_INFECTED) continue;
        int z = GetEntProp(i, Prop_Send, "m_zombieClass");
        if (z >= Z_SMOKER && z <= Z_CHARGER) counts[z]++;
    }

    for (int z = 1; z <= 6; z++) {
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

// z_<职业>_limit 的当前值（引擎 cvar，取不到按 0 算）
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

// ============================================================================
//  巡检：复活节奏 + 卡死处理
// ============================================================================

// 每 0.5 秒一次，做四件事：
//   1) 场上有超上限的特感就回收最旧的；
//   2) 半径到顶的等待到点 → 继续刷；
//   3) 本波结束且名额已发完 → 起复活倒计时；
//   4) 逐只特感巡检：顺手拆门；判定卡死就计数，超限就踢掉并补位。
public Action Timer_Tick(Handle t) {
    if (!g_bReady) return Plugin_Continue;
    RefreshSurvs();
    EnforceSpecialCap();

    // 名额没发完：隔 FILL_RETRY_DELAY 秒接着刷。
    // 候选点还在就直接接着刷，不做整轮重扫；整轮重扫必须隔 1 秒，否则很卡。
    // 这里不再要求 g_bWaveActive：卡死补位的名额（g_iRequeue）本来就可能在没有活波的时候欠着。
    if (g_fFillAt >= 0.0 && GetGameTime() >= g_fFillAt) {
        g_fFillAt = -1.0;
        if (g_iMaxSpawn + g_iRequeue > 0 && !g_bTask && !g_bFinding) {
            if (hValid.Length > 0) RequestFrame(DoSpawn);
            else {
                g_fDist = DIST_DEFAULT;
                g_bTask = true; RequestFrame(ScanAreas);
            }
        }
    }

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

        // 顺手把挡路的门拆掉，减少“刷出来就卡在门后”的情况
        int door = L4D_FindEntityByClassnameNearest("prop_door_rotating", pos, DOOR_DIST);
        if (door > 0) SDKHooks_TakeDamage(door, i, i, DOOR_DMG, DOOR_DMG_TYPE, _, pos);

        if (!IsSeenByTeam(pos) || GetVectorDistance(g_fLastPos[i], pos) < STUCK_MOVE) {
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

    // 兜底：流水线彻底静默（没扫点、没筛点、没等重扫、没排队开波、没在等倒计时）时把它重新接上，
    // 免得任何一拍被占用错过之后，整局变成“永远刷不出特感”。
    if (!g_bTask && !g_bFinding && g_fFillAt < 0.0 && g_fNextSpawn < 0.0 && !g_bLate) {
        if (g_iMaxSpawn + g_iRequeue <= 0) g_bWaveActive = false;   // 名额都发完了，本波就该算结束
        if (L4D_HasAnySurvivorLeftSafeArea()) {
            if (g_iMaxSpawn + g_iRequeue > 0) g_fFillAt = GetGameTime();   // 名额没发完：下一拍重扫
            else g_bLate = true;                                          // 本波收工：重新起倒计时
        }
    }
    return Plugin_Continue;
}

// 疑似卡死就累加计数，超过 stuck_max_count 就踢掉并把职业退回袋子、补位名额 +1
static void HandleStuck(int i) {
    if (g_iStuck[i] > g_iStuckMax) {
        g_fDist = DIST_DEFAULT;
        g_iStuck[i] = -1000;
        g_iRequeue++;
        hPool.Push(GetEntProp(i, Prop_Send, "m_zombieClass"));
        if (g_bReady) KickClient(i);
        RequestFrame(BeginFilter);
    } else {
        g_iStuck[i] += STUCK_STEP;
    }
}

// 清空全部波次状态；kick = true 时顺手踢掉场上所有特感 Bot、并把安全区里的生还者复活
void ResetAll(bool kick = false) {
    g_bTask = false; g_bFinding = false; g_bLate = false; g_bWaveActive = false;
    g_iValidIdx = 0; g_iAreaIdx = 0; g_iMaxSpawn = 0; g_iRequeue = 0; g_iRetry = 0;
    g_fFillAt = -1.0;
    g_iSeq = 0;
    for (int s = 0; s < MAX_CLIENTS; s++) g_iSpawnSeq[s] = 0;
    g_fNextSpawn = -1.0;
    hNear.Clear(); hPool.Clear(); hValid.Clear(); hPathFail.Clear();
    hWavePos.Clear();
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

// ============================================================================
//  可见性判定
// ============================================================================

// 取样点高度：脚下 +35，大约特感胸腔位置
static const float VISION_SAMPLE_Z = 35.0;

// 只让世界几何挡视线：客户端（生还者 / 特感本体）一律不参与
static bool TraceFilterWorldOnly(int e, int mask) { return e > MaxClients; }

// 从某生还者眼睛到目标点打一条射线；中间被墙 / 门 / 道具挡住就算看不见
static bool PointVisible(int survivor, const float target[3]) {
    TR_TraceRayFilter(g_fEye[survivor], target, ENGINE_VISIBLE_MASK, RayType_EndPoint, TraceFilterWorldOnly);
    return !TR_DidHit();   // 有任何命中都算被挡（含“点本身埋在几何里”这种极端情况）
}

// 任意一名生还者看得见这个点就算“被看见”
static bool IsSeenByTeam(const float pos[3]) {
    float target[3];
    target = pos;
    target[2] += VISION_SAMPLE_Z;
    for (int i = 1; i <= MaxClients; i++) {
        if (!g_bAlive[i]) continue;
        if (PointVisible(i, target)) return true;
    }
    return false;
}
/*
// 平面距离（不算高度差）：楼上楼下时不会被高度放大
static float FlatDist(const float a[3], const float b[3]) {
    float dx = a[0] - b[0], dy = a[1] - b[1];
    return SquareRoot(dx * dx + dy * dy);
}
*/
// 返回 true 表示这个点不该刷（贴脸或会被看见），顺带给出最近生还者及其平面距离。
// “贴脸”只看 spawn_min_dist；其余交给射线视线。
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
//  空间判定：四条体对角线从脚向头打 NPC 固体笔刷
//  取样盒按引擎特感 hull 定：32×32×72（mins ±16/±16/0，maxs ±16/±16/72）。
//  默认 20 / 10 / 70 是实测能刷出屋顶特感的一组，越往 hull 收越严。
//  只认真实 world/brush 几何：玩家、env_physics_blocker、非实体笔刷都不算。
// ============================================================================

// 按实体槽位缓存类名判定：env_physics_blocker 且阻挡类型是 1/2 才视为挡路
static bool TraceFilter(int e, int mask) {
    if (e <= MaxClients) return false;

    int type = (e >= 0 && e < MAX_ENTITY_INDEX) ? g_iEntType[e] : ENT_UNKNOWN;
    if (!type) {
        if (!IsValidEntity(e)) return false;
        char cls[32];
        GetEntityClassname(e, cls, sizeof cls);
        type = StrEqual(cls, "env_physics_blocker") ? ENT_BLOCKER : ENT_PLAIN;
        if (e >= 0 && e < MAX_ENTITY_INDEX) g_iEntType[e] = type;
    }
    if (type == ENT_BLOCKER) {
        int bt = GetEntProp(e, Prop_Data, "m_nBlockType");
        return !(bt == 1 || bt == 2);
    }
    return true;
}

// 四条体对角线（角点贴 hull 四棱）从脚扫到头，命中任何笔刷都算这个点放不下特感
static bool IsStuckPos(float pos[3]) {
    if (!g_bUseRay) return false;
    for (int i = 0; i < 4; i++) {
        float sx = (i & 1) ? 1.0 : -1.0;
        float sy = (i & 2) ? 1.0 : -1.0;
        float a[3], b[3];
        a[0] = pos[0] + sx * g_fRayHalf; b[0] = pos[0] - sx * g_fRayHalf;
        a[1] = pos[1] + sy * g_fRayHalf; b[1] = pos[1] - sy * g_fRayHalf;
        a[2] = pos[2] + g_fRayLow;       b[2] = pos[2] + g_fRayTop;
        TR_TraceRayFilter(a, b, MASK_NPCSOLID_BRUSHONLY, RayType_EndPoint, TraceFilter);
        if (TR_DidHit()) return true;
    }
    return false;
}

// ============================================================================
//  引擎安全半径跟随 spawn_min_dist
//  CanZombieSpawnHere 内部按 z_*_spawn_safety_range 做圆柱距离判定，会和 spawn_min_dist 打架。
//  引擎是实时读 ConVar 浮点值的，所以只在“我们自己这批刷点”期间临时改成 spawn_min_dist，
//  判完立刻还原：导演自己刷普通僵尸 / 尸潮仍用原生值。
// ============================================================================
static const char kSafetyCvars[][] = {
    "z_spawn_safety_range",
    "z_finale_spawn_safety_range",
    "z_finale_spawn_tank_safety_range",
    "z_finale_spawn_mob_safety_range",
    "z_cooldown_spawn_safety_range",
    "z_finale_spawn_safety_range_override"
};
static ConVar g_cvSafety[sizeof(kSafetyCvars)];
static float g_fSafetySave[sizeof(kSafetyCvars)];

// 缓存原始值（cfg 可能在插件启动后改写，OnMapStart / OnConfigsExecuted 都重采一次）
static void CacheSafetyCvars() {
    for (int i = 0; i < sizeof(kSafetyCvars); i++) {
        if (g_cvSafety[i] == null) g_cvSafety[i] = FindConVar(kSafetyCvars[i]);
        g_fSafetySave[i] = g_cvSafety[i] ? g_cvSafety[i].FloatValue : 0.0;
    }
}

static void SetSafety(float v) {
    for (int i = 0; i < sizeof(kSafetyCvars); i++) {
        if (g_cvSafety[i] != null && g_cvSafety[i].FloatValue != v) g_cvSafety[i].SetFloat(v);
    }
}

// 还原这批安全 cvar（一次刷点批次结束时调一次，不要每个点调）
static void RestoreSafety() {
    for (int i = 0; i < sizeof(kSafetyCvars); i++) {
        if (g_cvSafety[i] != null && g_cvSafety[i].FloatValue != g_fSafetySave[i]) g_cvSafety[i].SetFloat(g_fSafetySave[i]);
    }
}

// ============================================================================
//  内存补丁之一：体积 hull（CanZombieSpawnHere +0x256 起，28 字节整段 nop）
//  抹掉后引擎不再因为“这个体型放不下”拒点。
// ============================================================================
static void InitHullBypass() {
    g_bHullReady = false;
    g_aHullAddr = GameConfGetAddress(hConf, "ZombieManager::CanZombieSpawnHere::HullCheck");
    if (g_aHullAddr == Address_Null) {
        LogError("[InfectedControl] 未解析到 HullCheck 地址，空间仍由引擎原生 hull 判定");
        return;
    }
    for (int i = 0; i < 28; i++) {
        g_iHullOrig[i] = LoadFromAddress(g_aHullAddr + view_as<Address>(i), NumberType_Int8) & 0xFF;
    }
    if (g_iHullOrig[0] != 0x80 || g_iHullOrig[1] != 0x7D) {   // 版本不符就别动内存
        LogError("[InfectedControl] HullCheck 字节为 %02X %02X（应为 80 7D），放弃绕过", g_iHullOrig[0], g_iHullOrig[1]);
        return;
    }
    g_bHullReady = true;
    LogMessage("[InfectedControl] HullCheck 已就绪(%02X %02X)", g_iHullOrig[0], g_iHullOrig[1]);
    // 这里不能读 cvar：GetGamedata() 在 RegisterConVars() 之前执行，句柄还是 0。
    // 落位由 OnPluginStart 末尾的 ApplyMemoryPatches() 和 Timer_InitAreas 负责。
}

static void HullBypassOn() {
    if (!g_bHullReady) return;
    for (int i = 0; i < 28; i++) StoreToAddress(g_aHullAddr + view_as<Address>(i), 0x90, NumberType_Int8);
    g_bHullOff = true;
}

static void HullBypassOff() {
    if (!g_bHullOff) return;
    for (int i = 0; i < 28; i++) StoreToAddress(g_aHullAddr + view_as<Address>(i), g_iHullOrig[i], NumberType_Int8);
    g_bHullOff = false;
}

// ============================================================================
//  内存补丁之二：导航区封锁（CNavArea::IsBlocked）全局放开
//  CanZombieSpawnHere 里：
//    +0x461  call CNavArea::IsBlocked(area, TEAM_INFECTED, false)
//    +0x46B  test al, al
//    +0x46D  jne Spot blocked            ← 补丁点（6 字节 → nop）
//  只改刷点这一处：func_nav_blocker 实体保留，地图封锁对寻路等其它逻辑仍然有效。
//  写之前校验现场（-7 处 E8、-2/-1 处 84 C0、0/1 处 0F 85），对不上就是别的构建，直接放弃。
// ============================================================================
static void InitBlockBypass() {
    g_bBlockReady = false; g_bBlockOff = false;
    g_aBlockAddr = GameConfGetAddress(hConf, "ZombieManager::CanZombieSpawnHere::IsBlocked");
    if (g_aBlockAddr == Address_Null) {
        LogError("[InfectedControl] 未解析到 IsBlocked 补丁点，导航区封锁仍按引擎原样");
        return;
    }
    int callOp = LoadFromAddress(g_aBlockAddr + view_as<Address>(-7), NumberType_Int8) & 0xFF;
    int testOp = LoadFromAddress(g_aBlockAddr + view_as<Address>(-2), NumberType_Int8) & 0xFF;
    int testAl = LoadFromAddress(g_aBlockAddr + view_as<Address>(-1), NumberType_Int8) & 0xFF;
    int j0 = LoadFromAddress(g_aBlockAddr, NumberType_Int8) & 0xFF;
    int j1 = LoadFromAddress(g_aBlockAddr + view_as<Address>(1), NumberType_Int8) & 0xFF;
    if (callOp != 0xE8 || testOp != 0x84 || testAl != 0xC0 || j0 != 0x0F || j1 != 0x85) {
        LogError("[InfectedControl] IsBlocked 补丁点字节 %02X %02X / 前导 %02X %02X %02X（应为 0F 85 / E8 84 C0），放弃补丁",
                 j0, j1, callOp, testOp, testAl);
        return;
    }
    for (int i = 0; i < 6; i++) g_iBlockOrig[i] = LoadFromAddress(g_aBlockAddr + view_as<Address>(i), NumberType_Int8) & 0xFF;
    g_bBlockReady = true;
    LogMessage("[InfectedControl] IsBlocked 补丁点已就绪（CanZombieSpawnHere +1133）");
}

static void BlockBypassOn() {
    if (!g_bBlockReady || g_bBlockOff) return;
    for (int i = 0; i < 6; i++) StoreToAddress(g_aBlockAddr + view_as<Address>(i), 0x90, NumberType_Int8);
    g_bBlockOff = true;
}

static void BlockBypassOff() {
    if (!g_bBlockOff) return;
    for (int i = 0; i < 6; i++) StoreToAddress(g_aBlockAddr + view_as<Address>(i), g_iBlockOrig[i], NumberType_Int8);
    g_bBlockOff = false;
}

// ============================================================================
//  内存补丁之三：引擎安全距离（z_spawn_safety_range）全局放开
//  CanZombieSpawnHere 里拿最近生还者，把 z_spawn_safety_range 减掉竖直差当阈值，
//  和生还者到刷点的平方距离比，超阈值就返回 false：
//    +0x70B  comiss xmm3, xmm0             ; 0F 2F D8
//    +0x6EE  ja  0xa4a748（返回 false）      ; 0F 87 74 FC FF FF  ← 补丁点（6 字节 → nop）
//  抹掉后距离完全由插件的 spawn_min_dist / spawn_dist_max 决定。
// ============================================================================
static void InitSafeBypass() {
    g_bSafeReady = false; g_bSafeOff = false;
    g_aSafeAddr = GameConfGetAddress(hConf, "ZombieManager::CanZombieSpawnHere::SafetyDist");
    if (g_aSafeAddr == Address_Null) {
        LogError("[InfectedControl] 未解析到安全距离补丁点，生还者距离仍由引擎判定");
        return;
    }
    int cmp0 = LoadFromAddress(g_aSafeAddr + view_as<Address>(-3), NumberType_Int8) & 0xFF;
    int cmp1 = LoadFromAddress(g_aSafeAddr + view_as<Address>(-2), NumberType_Int8) & 0xFF;
    int cmp2 = LoadFromAddress(g_aSafeAddr + view_as<Address>(-1), NumberType_Int8) & 0xFF;
    int j0 = LoadFromAddress(g_aSafeAddr, NumberType_Int8) & 0xFF;
    int j1 = LoadFromAddress(g_aSafeAddr + view_as<Address>(1), NumberType_Int8) & 0xFF;
    if (cmp0 != 0x0F || cmp1 != 0x2F || cmp2 != 0xD8 || j0 != 0x0F || j1 != 0x87) {
        LogError("[InfectedControl] 安全距离补丁点字节 %02X %02X / 前导 %02X %02X %02X（应为 0F 87 / 0F 2F D8），放弃补丁",
                 j0, j1, cmp0, cmp1, cmp2);
        return;
    }
    for (int i = 0; i < 6; i++) g_iSafeOrig[i] = LoadFromAddress(g_aSafeAddr + view_as<Address>(i), NumberType_Int8) & 0xFF;
    g_bSafeReady = true;
    LogMessage("[InfectedControl] 安全距离补丁点已就绪（CanZombieSpawnHere +1774）");
}

static void SafeBypassOn() {
    if (!g_bSafeReady || g_bSafeOff) return;
    for (int i = 0; i < 6; i++) StoreToAddress(g_aSafeAddr + view_as<Address>(i), 0x90, NumberType_Int8);
    g_bSafeOff = true;
}

static void SafeBypassOff() {
    if (!g_bSafeOff) return;
    for (int i = 0; i < 6; i++) StoreToAddress(g_aSafeAddr + view_as<Address>(i), g_iSafeOrig[i], NumberType_Int8);
    g_bSafeOff = false;
}

// ============================================================================
//  内存补丁之四：遮挡区（nav_obscure_range）
//  CanZombieSpawnHere 里 IsBlocked / 僵尸边界之后的一小段：
//    +0x48E  test byte [area+0x12D], 0x10   ; 区域带“视线被遮挡”标记才进这段
//    +0x4CA  comiss xmm0, [dist]            ; 0F 2F 85 38 FF FF FF
//    +0x4D1  ja   0xA4A74A（返回 false）      ; 生还者比这个范围还近就拒   ← 补丁点（6 字节 → nop）
//  真正的“看见就拒”是后面三段 IsVisibleToTeam 探针，那三段按引擎原样保留，一条不改。
// ============================================================================
static void InitVisionBypass() {
    g_bVisReady = false; g_bVisOff = false;
    g_aVisAddr = GameConfGetAddress(hConf, "ZombieManager::CanZombieSpawnHere::ObscureRange");
    if (g_aVisAddr == Address_Null) {
        LogError("[InfectedControl] 未解析到视线判定补丁点，遮挡区仍按 nav_obscure_range 拒点");
        return;
    }
    int c0 = LoadFromAddress(g_aVisAddr + view_as<Address>(-7), NumberType_Int8) & 0xFF;
    int c1 = LoadFromAddress(g_aVisAddr + view_as<Address>(-6), NumberType_Int8) & 0xFF;
    int j0 = LoadFromAddress(g_aVisAddr, NumberType_Int8) & 0xFF;
    int j1 = LoadFromAddress(g_aVisAddr + view_as<Address>(1), NumberType_Int8) & 0xFF;
    if (c0 != 0x0F || c1 != 0x2F || j0 != 0x0F || j1 != 0x87) {
        LogError("[InfectedControl] 视线判定补丁点字节 %02X %02X / 前导 %02X %02X（应为 0F 87 / 0F 2F），放弃补丁",
                 j0, j1, c0, c1);
        return;
    }
    for (int i = 0; i < 6; i++) g_iVisOrig[i] = LoadFromAddress(g_aVisAddr + view_as<Address>(i), NumberType_Int8) & 0xFF;
    g_bVisReady = true;
    LogMessage("[InfectedControl] 视线判定补丁点已就绪（CanZombieSpawnHere +1233）");
}

static void VisionBypassOn() {
    if (!g_bVisReady || g_bVisOff) return;
    for (int i = 0; i < 6; i++) StoreToAddress(g_aVisAddr + view_as<Address>(i), 0x90, NumberType_Int8);
    g_bVisOff = true;
}

static void VisionBypassOff() {
    if (!g_bVisOff) return;
    for (int i = 0; i < 6; i++) StoreToAddress(g_aVisAddr + view_as<Address>(i), g_iVisOrig[i], NumberType_Int8);
    g_bVisOff = false;
}

// ============================================================================
//  内存补丁之五：区域禁刷 / TankRun / 职业特判 / 转场 / 僵尸边界 / 区域 +0x54 / 空指针
//
//  [1] 区域带 NO_HOSTAGES(0x800)：生还者没出安全区就不许刷
//      +0x343  74 23              je 0xA4A748            ← 补丁点（2 字节 → nop）
//  [2] 区域带 AVOID(0x80)：TankRun 没开就拒
//      +0x35C  0F 85 EE 00 00 00  jne 0xA4A830（TankRun 才放行）  ← 补丁点
//      改成 E9 EF 00 00 00 90 = 无条件跳到 0xA4A830
//  [3] 职业特判：z == 9（ZC_NONE）直接拒
//      +0x2AF  0F 84 B3 00 00 00  je 0xA4A748            ← 补丁点（6 字节 → nop）
//  [4] 职业特判总管：非 Witch(7) 一律跳到 0xA4A6F8 放行
//      +0x2D1  83 F8 07 75 42     cmp eax,7 / jne 0xA4A6F8  ← 补丁点
//      改成 E9 42 00 00 00 = 无条件跳 0xA4A6F8
//  [5] 转场：CDirector::IsInTransition() 为真就整点拒
//      +0x27   89 C7              mov edi,eax（edi 兼作返回值，先清 0） ← 2 字节 → 31 FF
//      +0x29   0F 85 39 03 00 00  jne 0xA4A748            ← 6 字节 → nop
//  [6] 僵尸边界：CZombieBorder::IsBehindZombieBorder(area+0x2C) 为真就拒
//      +0x483  89 C7              mov edi,eax             ← 2 字节 → 31 FF
//      +0x485  0F 85 DD FE FF FF  jne 0xA4A748            ← 6 字节 → nop
//  [7] 区域结构 +0x54 的 bit0（和 CNavArea::IsBlocked 读同一个 dword，它看 bit31）
//      +0x34   0F 85 46 03 00 00  jne 0xA4A760            ← 6 字节 → nop
//  [8] 结构性空指针：这是防御代码，正常走不到，只能把“拒”改成“跳过去继续”，
//      必须保持条件跳，nop 或改成无条件跳都会连带影响后面的正常路径
//      +0x5D1  0F 84 91 FD FF FF  je 0xA4A748（可见路径里 area == NULL）
//              → 0F 84 C8 FC FF FF = 只有 area 为 NULL 才跳到 0xA4A67F 继续
//      +0x670  0F 84 F2 FC FF FF  je 0xA4A748（安全距离段最近生还者所在区为 NULL）
//              → 0F 84 7E 00 00 00 = 只有 NULL 才跳到 0xA4AAD4 放行
// ============================================================================
static bool PrepAr(int idx, const char[] key, int len, const int expect[6], const int repl[6]) {
    g_iArLen[idx] = 0;
    Address a = GameConfGetAddress(hConf, key);
    if (a == Address_Null) {
        LogError("[InfectedControl] 未解析到补丁点 %s，该判定保持引擎原样", key);
        return false;
    }
    for (int i = 0; i < len; i++) {
        int b = LoadFromAddress(a + view_as<Address>(i), NumberType_Int8) & 0xFF;
        if (b != expect[i]) {
            LogError("[InfectedControl] 补丁点 %s 第 %d 字节是 %02X（应为 %02X），放弃该点", key, i, b, expect[i]);
            return false;
        }
        g_iArOrig[idx][i] = b;
        g_iArNew[idx][i] = repl[i];
    }
    g_aArAddr[idx] = a;
    g_iArLen[idx] = len;
    return true;
}

static void InitAreaBypass() {
    g_bArReady = false; g_bArOff = false;
    int e1[6] = {0x74, 0x23};
    int r1[6] = {0x90, 0x90};
    int e2[6] = {0x0F, 0x85, 0xEE, 0x00, 0x00, 0x00};
    int r2[6] = {0xE9, 0xEF, 0x00, 0x00, 0x00, 0x90};
    int e3[6] = {0x0F, 0x84, 0xB3, 0x00, 0x00, 0x00};
    int r3[6] = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90};
    int e4[6] = {0x83, 0xF8, 0x07, 0x75, 0x42};
    int r4[6] = {0xE9, 0x42, 0x00, 0x00, 0x00};
    int e5[6] = {0x89, 0xC7};
    int r5[6] = {0x31, 0xFF};
    int e6[6] = {0x0F, 0x85, 0x39, 0x03, 0x00, 0x00};
    int r6[6] = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90};
    int e7[6] = {0x0F, 0x85, 0xDD, 0xFE, 0xFF, 0xFF};
    int r7[6] = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90};
    int e8[6] = {0x0F, 0x85, 0x46, 0x03, 0x00, 0x00};
    int r8[6] = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90};
    int e9[6] = {0x0F, 0x84, 0x91, 0xFD, 0xFF, 0xFF};
    int r9[6] = {0x0F, 0x84, 0xC8, 0xFC, 0xFF, 0xFF};
    int e10[6] = {0x0F, 0x84, 0xF2, 0xFC, 0xFF, 0xFF};
    int r10[6] = {0x0F, 0x84, 0x7E, 0x00, 0x00, 0x00};

    int n = 0;
    if (PrepAr(AREA_ATTR, "ZombieManager::CanZombieSpawnHere::AreaAttrSafe", 2, e1, r1)) n++;
    if (PrepAr(AREA_AVOID, "ZombieManager::CanZombieSpawnHere::AreaAvoid", 6, e2, r2)) n++;
    if (PrepAr(AREA_CLASS_NONE, "ZombieManager::CanZombieSpawnHere::ClassNone", 6, e3, r3)) n++;
    if (PrepAr(AREA_CLASS_ALL, "ZombieManager::CanZombieSpawnHere::ClassBypass", 5, e4, r4)) n++;
    if (PrepAr(TRANS_EDI, "ZombieManager::CanZombieSpawnHere::TransEDI", 2, e5, r5)) n++;
    if (PrepAr(TRANS_JMP, "ZombieManager::CanZombieSpawnHere::TransJmp", 6, e6, r6)) n++;
    if (PrepAr(BORDER_EDI, "ZombieManager::CanZombieSpawnHere::BorderEDI", 2, e5, r5)) n++;
    if (PrepAr(BORDER_JMP, "ZombieManager::CanZombieSpawnHere::BorderJmp", 6, e7, r7)) n++;
    if (PrepAr(AREA_FLAG54, "ZombieManager::CanZombieSpawnHere::AreaFlag54", 6, e8, r8)) n++;
    if (PrepAr(NULL_VIS, "ZombieManager::CanZombieSpawnHere::NullVis", 6, e9, r9)) n++;
    if (PrepAr(NULL_SCAN, "ZombieManager::CanZombieSpawnHere::NullScan", 6, e10, r10)) n++;
    g_bArReady = n > 0;
    if (g_bArReady) {
        LogMessage("[InfectedControl] 引擎终审放开：区域禁刷 / TankRun / 职业特判 / 转场 / 僵尸边界 / 区域+0x54 / 空指针 %d/11 处就绪", n);
    }
}

static void AreaBypassOn() {
    if (!g_bArReady || g_bArOff) return;
    for (int k = 0; k < AREA_NUM; k++) {
        for (int i = 0; i < g_iArLen[k]; i++) {
            StoreToAddress(g_aArAddr[k] + view_as<Address>(i), g_iArNew[k][i], NumberType_Int8);
        }
    }
    g_bArOff = true;
}

static void AreaBypassOff() {
    if (!g_bArOff) return;
    for (int k = 0; k < AREA_NUM; k++) {
        for (int i = 0; i < g_iArLen[k]; i++) {
            StoreToAddress(g_aArAddr[k] + view_as<Address>(i), g_iArOrig[k][i], NumberType_Int8);
        }
    }
    g_bArOff = false;
}

// ============================================================================
//  内存补丁之六：特感决策（SpecialsShouldAssault）
//  const bool 函数体就是读一个 cm_* 脚本值再返回，
//  把开头 3 字节改成 “mov al,立即数; ret”(B0 xx C3) 就等于钉死返回值。
//  这一条常驻、没有开关；撤退（SpecialsShouldRetreatToCover）单独做成
//  si_no_retreat 开关，见“内存补丁之八”。
// ============================================================================
static void PatchSpecialDecision() {
    PatchBool("SpecialsShouldAssault", true);           // 主动压上去打，而不是蹲点埋伏
}

static void PatchBool(const char[] name, bool value) {
    Address addr = GameConfGetAddress(hConf, name);
    if (addr == Address_Null) {
        LogMessage("[InfectedControl] 未解析到 %s 地址，跳过该决策补丁", name);
        return;
    }

    int imm = value ? 0x01 : 0x00;
    int b0 = LoadFromAddress(addr, NumberType_Int8) & 0xFF;
    int b1 = LoadFromAddress(addr + view_as<Address>(1), NumberType_Int8) & 0xFF;
    int b2 = LoadFromAddress(addr + view_as<Address>(2), NumberType_Int8) & 0xFF;
    if (b0 == 0xB0 && b1 == imm && b2 == 0xC3) return;   // 已经打过，避免重复写入

    StoreToAddress(addr, 0xB0, NumberType_Int8);
    StoreToAddress(addr + view_as<Address>(1), imm, NumberType_Int8);
    StoreToAddress(addr + view_as<Address>(2), 0xC3, NumberType_Int8);
    LogMessage("[InfectedControl] %s 已补丁为恒返回 %s", name, value ? "true" : "false");
}

// ============================================================================
//  内存补丁之七：特感侵略性（AggresiveSpecials），有开关，关掉要能原样还原
//  函数体首三字节是 55 89 E5（push ebp; mov ebp,esp），改成 B0 01 C3 即恒返回 true。
// ============================================================================
static void InitAggrPatch() {
    g_bAggrReady = false; g_bAggrOn = false;
    g_aAggrAddr = GameConfGetAddress(hConf, "AggresiveSpecials");
    if (g_aAggrAddr == Address_Null) {
        LogError("[InfectedControl] 未解析到 AggresiveSpecials 地址，侵略性开关不可用");
        return;
    }
    for (int i = 0; i < 3; i++) g_iAggrOrig[i] = LoadFromAddress(g_aAggrAddr + view_as<Address>(i), NumberType_Int8) & 0xFF;
    if (g_iAggrOrig[0] != 0x55 || g_iAggrOrig[1] != 0x89 || g_iAggrOrig[2] != 0xE5) {
        // 已经是 B0 xx C3（上一版插件留下的）也认，还原用的原始字节按函数序言补回去
        if (g_iAggrOrig[0] == 0xB0 && g_iAggrOrig[2] == 0xC3) {
            g_iAggrOrig[0] = 0x55; g_iAggrOrig[1] = 0x89; g_iAggrOrig[2] = 0xE5;
            g_bAggrOn = true;
        } else {
            LogError("[InfectedControl] AggresiveSpecials 函数首字节为 %02X %02X %02X（应为 55 89 E5），放弃侵略性补丁",
                     g_iAggrOrig[0], g_iAggrOrig[1], g_iAggrOrig[2]);
            return;
        }
    }
    g_bAggrReady = true;
    LogMessage("[InfectedControl] AggresiveSpecials 补丁点已就绪（si_aggressive_specials 控制）");
}

static void ApplyAggr(bool on) {
    if (!g_bAggrReady) return;
    if (on) {
        if (g_bAggrOn) return;
        StoreToAddress(g_aAggrAddr, 0xB0, NumberType_Int8);
        StoreToAddress(g_aAggrAddr + view_as<Address>(1), 0x01, NumberType_Int8);
        StoreToAddress(g_aAggrAddr + view_as<Address>(2), 0xC3, NumberType_Int8);
        g_bAggrOn = true;
        LogMessage("[InfectedControl] 特感侵略性已打开（AggresiveSpecials 恒 true）");
    } else {
        if (!g_bAggrOn) return;
        for (int i = 0; i < 3; i++) StoreToAddress(g_aAggrAddr + view_as<Address>(i), g_iAggrOrig[i], NumberType_Int8);
        g_bAggrOn = false;
        LogMessage("[InfectedControl] 特感侵略性已还原成引擎原函数");
    }
}

// ============================================================================
//  内存补丁之八：不允许特感撤退（SpecialsShouldRetreatToCover），有开关
//  形状和 AggresiveSpecials 一样：首三字节 55 89 E5（push ebp; mov ebp,esp），
//  改成 B0 00 C3 即恒返回 false —— 打不过也不后撤躲掩体。
//  开关 si_no_retreat：1 = 落位补丁；0 = 写回原字节，交回引擎原函数。
// ============================================================================
static void InitRetreatPatch() {
    g_bRetreatReady = false; g_bRetreatOn = false;
    g_aRetreatAddr = GameConfGetAddress(hConf, "SpecialsShouldRetreatToCover");
    if (g_aRetreatAddr == Address_Null) {
        LogError("[InfectedControl] 未解析到 SpecialsShouldRetreatToCover 地址，撤退开关不可用");
        return;
    }
    for (int i = 0; i < 3; i++) g_iRetreatOrig[i] = LoadFromAddress(g_aRetreatAddr + view_as<Address>(i), NumberType_Int8) & 0xFF;
    if (g_iRetreatOrig[0] != 0x55 || g_iRetreatOrig[1] != 0x89 || g_iRetreatOrig[2] != 0xE5) {
        // 旧版插件是无开关常驻补丁，服务器上留下的可能已经是 B0 00 C3：
        // 原始字节按函数序言补回去，顺手先写回干净状态，之后由 ApplyMemoryPatches
        // 按 si_no_retreat 重新落位（避免把上一版留下的立即数当成现状）
        if (g_iRetreatOrig[0] == 0xB0 && g_iRetreatOrig[2] == 0xC3) {
            g_iRetreatOrig[0] = 0x55; g_iRetreatOrig[1] = 0x89; g_iRetreatOrig[2] = 0xE5;
            for (int i = 0; i < 3; i++) StoreToAddress(g_aRetreatAddr + view_as<Address>(i), g_iRetreatOrig[i], NumberType_Int8);
        } else {
            LogError("[InfectedControl] SpecialsShouldRetreatToCover 函数首字节为 %02X %02X %02X（应为 55 89 E5），放弃撤退补丁",
                     g_iRetreatOrig[0], g_iRetreatOrig[1], g_iRetreatOrig[2]);
            return;
        }
    }
    g_bRetreatReady = true;
    LogMessage("[InfectedControl] SpecialsShouldRetreatToCover 补丁点已就绪（si_no_retreat 控制）");
}

static void ApplyRetreat(bool on) {
    if (!g_bRetreatReady) return;
    if (on) {
        if (g_bRetreatOn) return;
        StoreToAddress(g_aRetreatAddr, 0xB0, NumberType_Int8);
        StoreToAddress(g_aRetreatAddr + view_as<Address>(1), 0x00, NumberType_Int8);
        StoreToAddress(g_aRetreatAddr + view_as<Address>(2), 0xC3, NumberType_Int8);
        g_bRetreatOn = true;
        LogMessage("[InfectedControl] 特感撤退已禁止（SpecialsShouldRetreatToCover 恒 false）");
    } else {
        if (!g_bRetreatOn) return;
        for (int i = 0; i < 3; i++) StoreToAddress(g_aRetreatAddr + view_as<Address>(i), g_iRetreatOrig[i], NumberType_Int8);
        g_bRetreatOn = false;
        LogMessage("[InfectedControl] 特感撤退已还原成引擎原函数");
    }
}

// ============================================================================
//  引擎终审
// ============================================================================

// bool ZombieManager::CanZombieSpawnHere(const Vector&, TerrorNavArea*, ZombieClassType,
//                                       bool, CBaseCombatCharacter*) const  @0xA4A3E0
// 引擎的单点终审：转场 / 区域可用性 / 体积 hull / TankRun / 类别特判 / IsBlocked / 僵尸边界 /
// 生还者距离 / 生还者可见性 / 雾化，任一项不过就 false。
// 本插件把除“生还者看得见且没雾化”以外的判定都补丁放开了，只剩三段 IsVisibleToTeam 探针保留。
// 副作用：通过时会给该导航区 MarkAreaCleared，等于告诉导演“这块刚清过”。
static bool CanZombieSpawnHere(const float pos[3], Address area, int z) {
    if (hCanSpawn == null) return false;
    // 安全 cvar 由 DoSpawn 在整批开始前统一设好，这里不再逐点改写 / 还原：
    // 每个点来回改 6 个 convar 是刷点时最贵的一笔开销
    return SDKCall(hCanSpawn, view_as<int>(g_pZM), pos, view_as<int>(area), z, true, 0);
}

// 引擎终审只做一次：不做“抬高 18 单位再验一次”的补偿（一次判定翻倍开销，刷点明显掉帧）
static bool CanSpawnAt(float pos[3], Address area, int z) {
    // spawn_engine_check 0：整段跳过引擎终审，只留插件自己的“别贴脸 / 别被看到”。
    // 用来二分：关掉终审就能刷满，说明点位是被引擎那套判定否的。
    if (!cEngineCheck.BoolValue) {
        int c0; float d0;
        return !IsSpawnVisible(pos, c0, d0);
    }
    return CanZombieSpawnHere(pos, area, z);
}

// 寻路失败缓存：同一对区域、同样的预算内已经失败过就不再重复寻路
static bool CachedFail(Address a, Address b, float dist) {
    char key[32];
    Format(key, sizeof key, "%d:%d", view_as<int>(a), view_as<int>(b));
    float failed;
    return hPathFail.GetValue(key, failed) && failed >= dist;
}

static void RememberFail(Address a, Address b, float dist) {
    char key[32];
    Format(key, sizeof key, "%d:%d", view_as<int>(a), view_as<int>(b));
    float failed;
    if (!hPathFail.GetValue(key, failed) || dist > failed) hPathFail.SetValue(key, dist);
}

// 按平滑帧耗时降载：高压少扫描 / 少寻路，持续恢复后回到配置值
static void UpdatePressure() {
    float now = GetEngineTime();
    if (g_fLastFrame > 0.0) {
        float ms = (now - g_fLastFrame) * 1000.0;
        if (ms > 0.0 && ms < 250.0) {
            g_fSmooth = (g_fSmooth <= 0.0) ? ms : g_fSmooth * 0.8 + ms * 0.2;
            if (g_fSmooth > g_fCritical) {
                g_fRecoverStart = 0.0; g_iDynScan = 400; g_iDynPath = 2;
            } else if (g_fSmooth > g_fPressure) {
                g_fRecoverStart = 0.0; g_iDynScan = 600; g_iDynPath = 8;
            } else if (g_fSmooth < g_fRecover) {
                if (g_iDynPath != g_iPath || g_iDynScan != g_iScan) {
                    if (g_fRecoverStart <= 0.0) g_fRecoverStart = now;
                    else if (now - g_fRecoverStart >= g_fRecoverDelay) {
                        g_iDynPath = g_iPath; g_iDynScan = g_iScan; g_fRecoverStart = 0.0;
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

// 刷新生还者快照（存活 / 脚下坐标 / 眼睛坐标）
static void RefreshSurvs() {
    for (int i = 1; i <= MaxClients; i++) {
        g_bAlive[i] = IsSurvivor(i) && IsPlayerAlive(i);
        if (g_bAlive[i]) {
            GetClientAbsOrigin(i, g_fOrigin[i]);
            GetClientEyePosition(i, g_fEye[i]);
        }
    }
}

// 领头生还者：流程距离最远、且没倒地 / 没挂边的那一个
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

// 生还者是否正被控（被舌头 / 扑击 / 拖拽 / 重击 / 骑乘）
static bool IsPinned(int c) {
    return GetEntPropEnt(c, Prop_Send, "m_tongueOwner") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pounceAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_carryAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pummelAttacker") > 0
        || GetEntPropEnt(c, Prop_Send, "m_jockeyAttacker") > 0;
}

// 特感是否正在控人
static bool IsPinning(int c) {
    return GetEntPropEnt(c, Prop_Send, "m_tongueVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_jockeyVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pounceVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_pummelVictim") > 0
        || GetEntPropEnt(c, Prop_Send, "m_carryVictim") > 0;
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
        g_iStuck[victim] = -1000;
        KickClient(victim);
    }
}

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

// 签名版本：NextBotCreatePlayerBot<Smoker> 等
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

    // ZombieManager 空间检测：this 当第一个参数显式压栈（GCC i386 下成员函数就是 cdecl + this 首参）
    CacheZombieManager();
    hCanSpawn = PrepZMCheck("ZombieManager::CanZombieSpawnHere");
    if (!hCanSpawn) SetFailState("Cannot initialize ZombieManager::CanZombieSpawnHere SDKCall (gamedata 只提供 linux 签名).");

    PatchSpecialDecision();
    InitAggrPatch();
    InitRetreatPatch();
    InitHullBypass();
    InitBlockBypass();
    InitSafeBypass();
    InitVisionBypass();
    InitAreaBypass();
}

// ZombieManager *TheZombieManager：解一次引用拿对象地址，失败就传 0（函数内部并不读 this）
static void CacheZombieManager() {
    g_pZM = Address_Null;
    Address p = GameConfGetAddress(hConf, "TheZombieManager");
    if (p == Address_Null) return;
    Address obj = view_as<Address>(LoadFromAddress(p, NumberType_Int32));
    if (obj != Address_Null) g_pZM = obj;
}

// 两者都是常量成员函数，GCC i386 下就是 cdecl + this 首参；这里显式把 this 压进去
static Handle PrepZMCheck(const char[] sig) {
    StartPrepSDKCall(SDKCall_Static);
    if (!PrepSDKCall_SetFromConf(hConf, SDKConf_Signature, sig)) return null;
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // this
    PrepSDKCall_AddParameter(SDKType_Vector, SDKPass_Pointer);       // const Vector&
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // TerrorNavArea*
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // ZombieClassType
    PrepSDKCall_AddParameter(SDKType_Bool, SDKPass_Plain);           // bool
    PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // CBaseCombatCharacter*
    PrepSDKCall_SetReturnInfo(SDKType_Bool, SDKPass_Plain);
    return EndPrepSDKCall();
}

// ============================================================================
//  HUD 复活倒计时（借用 scavenge 回合准备计时器，配合 ready_countdown 面板）
// ============================================================================
static CountdownTimer Countdown() { return L4D2Direct_GetScavengeRoundSetupTimer(); }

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
