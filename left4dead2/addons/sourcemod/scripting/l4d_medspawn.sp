#pragma semicolon 1
#pragma newdecls required
// 导航分析会用到若干按导航区数量 n 大小的动态数组；现在已把各阶段拆开、用完即释放，
// 但在“起点/终点最短路”阶段仍会同时持有几组 n 数组与按邻接边数分配的邻接表。
// c14m1_junkyard 这种合并大地图有 1.8 万+ 导航区（不是几百），默认 Stack/heap 会在
// new int[n] 时报 "Not enough space on the heap"。这里预留 4MB（1048576 cell）兜底。
#pragma dynamic 1048576

#include <sourcemod>
#include <sdktools>
#include <left4dhooks>

#define PLUGIN_VERSION "1.4.6"

// 救援关（终局）地图专用：路程百分比 >= 这个值的地图自带药不清也不计数，原样保留
#define FINALE_SKIP_FLOW_PERCENT 90.0

#define MODEL_MEDKIT      "models/w_models/weapons/w_eq_medkit.mdl"
#define MODEL_PILLS       "models/w_models/weapons/w_eq_painpills.mdl"
#define MODEL_ADRENALINE  "models/w_models/weapons/w_eq_adrenaline.mdl"

#define MAX_STARTS        8
#define MAX_SPAWN_COUNT   16
#define MAX_CHOSEN_FLOWS  32

// 生还者靠走/跳能爬上的最大高度差（导航区高度差超过它就算单向跌落，不能从低处走回高处）
// 普通楼梯相邻导航区高度差通常只有十几到几十；屋顶/高台和地面之间一般 100+，会被挡掉
#define SURVIVOR_MAX_CLIMB_UP 64.0

// 两瓶药之间的最小空间距离（单位），参考 AnneHappy ItemTracking 的 PF_NearExistingPill(128)
#define MIN_ITEM_DISTANCE 128.0

// mapinfo.txt：ItemLimits.pain_pills 刷药数量
#define MAPINFO_FILE      "cfg/cfgogl/AnneHappy/mapinfo.txt"
#define MAX_STACK_DEPTH   8

// mapinfo.txt 里当前地图的 ItemLimits -> pain_pills（和 AnneHappy ItemTracking 共用同一个字段）
bool g_bMapInfoCountSet;
int  g_iMapInfoCount;

ConVar g_cvEnable;
ConVar g_cvCount;
ConVar g_cvFinaleCount;
ConVar g_cvType;
ConVar g_cvMinPercent;
ConVar g_cvMaxPercent;
ConVar g_cvMinGap;
ConVar g_cvKeepMapItems;
ConVar g_cvVsBossBuffer;   // 引擎 cvar versus_boss_buffer：对抗模式路程百分比偏移

// ============================================================================
//  导航分析结果（每张地图只算一次：必经区判定 + 各区域 flow 距离）
// ============================================================================

bool    g_bAnalyzed;
int     g_iNavCount;
ArrayList g_aAreaId;      // 导航区 ID
ArrayList g_aAreaFlow;    // 导航区 flow 距离（float 位模式存 cell，离起点越远越大）
ArrayList g_aMandatory;   // 1 = 生还者从起点到终点无论怎么走都必须经过的导航区（割点）
ArrayList g_aEligible;    // bit0 = 能作为刷药候选（生还者能到且能回到终点、非电梯、没被禁、非 AVOID）；bit1 = 同时带 NAV_SPAWN_ESCAPE_ROUTE
bool    g_bUseEscapeRoute; // 本图存在 ESCAPE_ROUTE 候选：只在这些逃生主路线区里选点；整张图没有标记才用旧可达候选
float   g_fMapMaxFlow;    // 地图最大 flow 距离（用来把 flow 换算成百分比）

// 导航主路线判定（纯插件自己算图的最短路，不调用引擎寻路 SDKCall，避免炸服）：
// 绕路距离 = 起点→候选 + 候选→终点 - 起点→终点（按导航区中心点距离加权）
ArrayList g_aAreaDetour;  // 每个导航区的绕路距离（float 位模式存 cell；999999 = 到不了）
float   g_fMainRouteSlack; // 主路线允许的最大绕路距离，< 0 表示算不了就不限制主路线

// 本插件刷出来的药品实体（回合重置 / 管理员重刷时清掉）
ArrayList g_aSpawned;

// 本次刷药以保留药/已刷药的坐标（每项 3 个 float），用于保证空间间距 >= MIN_ITEM_DISTANCE
ArrayList g_aChosenPos;

// 本图所有门/旋转门的禁区（每项 5 个 float：x, y, bottom, top, radius^2），刷药点不能落在门口
ArrayList g_aDoorZones;

// Left4DHooks 导航 native 可用性（旧版 Left4DHooks 缺少部分 native 时优雅降级）
bool g_bNavNativesOk;
bool g_bLadderElevatorOk;
bool g_bFinaleCheckOk;
bool g_bHasNavBlockedNative;
bool g_bHasNavAttrNative;
bool g_bHasSpawnAttrNative;
bool g_bHasMapMaxFlowNative;
bool g_bHasFindRandomSpotNative;
bool g_bHasNavCenterNative;

// 单次刷药的临时状态（避免给函数传一长串出入参）
ArrayList g_aUsed;                            // 本次刷药里已选过（或取点失败废弃）的区域，1 = 不再用
float   g_fChosenFlows[MAX_CHOSEN_FLOWS];     // 已保留的地图药 + 已刷出的药的 flow（算间距用）
int     g_iChosenCount;

// SpawnOneItem 成功后回填的结果
float   g_fLastFlow;

Handle g_hSpawnTimer;
int    g_iRetry;

public Plugin myinfo =
{
    name        = "[L4D2] Map Med Spawn",
    author      = "洛琪",
    description = "按随机地图流程百分比，在生还者必经之路上刷药，数量由 mapinfo.txt ItemLimits.pain_pills 或 cvar 控制",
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
    g_cvEnable     = CreateConVar("l4d_medspawn_enable", "1", "是否启用地图刷药", FCVAR_NOTIFY, true, 0.0, true, 1.0);
    g_cvCount      = CreateConVar("l4d_medspawn_count", "2", "每张地图刷多少个药（按随机流程百分比选点）；本图 mapinfo.txt 的 ItemLimits.pain_pills 有配置时以 mapinfo 为准", FCVAR_NOTIFY, true, 0.0, true, 16.0);
    g_cvFinaleCount = CreateConVar("l4d_medspawn_finale_count", "0", "救援关（终局）刷药数量：0=救援关默认不处理不刷；>0 时救援关按这个数量清药/补药（仍遵守 ≥90% 路程不清不计数）；本图 mapinfo.txt 的 ItemLimits.pain_pills 有配置时以 mapinfo 为准", FCVAR_NOTIFY, true, 0.0, true, 16.0);
    g_cvType       = CreateConVar("l4d_medspawn_type", "0", "刷什么药：0=医疗包，1=止痛药，2=肾上腺素", FCVAR_NOTIFY, true, 0.0, true, 2.0);
    g_cvMinPercent = CreateConVar("l4d_medspawn_min_percent", "20.0", "随机百分比下限（地图流程百分比，避开开局安全区）", FCVAR_NOTIFY, true, 1.0, true, 95.0);
    g_cvMaxPercent = CreateConVar("l4d_medspawn_max_percent", "85.0", "随机百分比上限（地图流程百分比，避开终点救援区）", FCVAR_NOTIFY, true, 1.0, true, 99.0);
    g_cvMinGap     = CreateConVar("l4d_medspawn_min_gap", "5.0", "两次刷药之间至少间隔的流程百分比（0=不限制）", FCVAR_NOTIFY, true, 0.0, true, 50.0);
    g_cvKeepMapItems = CreateConVar("l4d_medspawn_keep_map_items", "1", "是否整理地图自带的同类药品：只保留医疗箱（prop_health_cabinet）里的并计入总数，其他位置的全部删掉，再由插件补足数量", FCVAR_NOTIFY, true, 0.0, true, 1.0);

    CreateConVar("l4d_medspawn_version", PLUGIN_VERSION, "插件版本", FCVAR_NOTIFY | FCVAR_DONTRECORD);

    g_cvVsBossBuffer = FindConVar("versus_boss_buffer");

    HookEvent("round_start", Event_RoundStart, EventHookMode_PostNoCopy);
    RegAdminCmd("sm_medspawn", Cmd_MedSpawn, ADMFLAG_GENERIC, "清掉本插件上次刷的药，并按当前设置立即重新随机刷一遍");

    g_aSpawned = new ArrayList();
    g_aUsed = new ArrayList();
    g_aChosenPos = new ArrayList(3);
    g_aDoorZones = new ArrayList(5);

    g_aAreaId = new ArrayList();
    g_aAreaFlow = new ArrayList();
    g_aMandatory = new ArrayList();
    g_aEligible = new ArrayList();
    g_aAreaDetour = new ArrayList();

    CheckNavNatives();
    AutoExecConfig(true, "l4d_medspawn");
}

bool IsNativeAvailable(const char[] name)
{
    return GetFeatureStatus(FeatureType_Native, name) == FeatureStatus_Available;
}

// 检查 Left4DHooks 的 native 是否可用。
// 注意：Left4DHooks 是用 CreateNative 在它自己的 AskPluginLoad2 里注册 native 的，
// 而 SourceMod 加载插件的顺序不保证（按目录读取顺序，l4d_medspawn 很可能排在 left4dhooks 前面），
// 所以不能只在 OnPluginStart 里查一次：插件刚加载时 native 可能还没注册上来，
// 等 OnAllPluginsLoaded / OnLibraryAdded 或真正要用的时候再查一次即可。
bool CheckNavNatives()
{
    char core[7][32] = {
        "L4D_GetAllNavAreas",
        "L4D_GetNavAreaID",
        "L4D_GetNavAreaByID",
        "L4D_NavArea_GetAdjacentAreas",
        "L4D_GetNearestNavArea",
        "L4D2Direct_GetTerrorNavArea",
        "L4D2Direct_GetTerrorNavAreaFlow"
    };

    g_bNavNativesOk = true;
    for (int i = 0; i < 7; i++)
    {
        if (!IsNativeAvailable(core[i]))
            g_bNavNativesOk = false;
    }

    // 以下 native 缺失时只降级对应功能，不影响主流程
    g_bHasNavBlockedNative     = IsNativeAvailable("L4D_NavArea_IsBlocked");
    g_bHasNavAttrNative        = IsNativeAvailable("L4D_GetNavArea_AttributeFlags");
    g_bHasSpawnAttrNative      = IsNativeAvailable("L4D_GetNavArea_SpawnAttributes");
    g_bHasMapMaxFlowNative     = IsNativeAvailable("L4D2Direct_GetMapMaxFlowDistance");
    g_bHasFindRandomSpotNative = IsNativeAvailable("L4D_FindRandomSpot");
    g_bHasNavCenterNative      = IsNativeAvailable("L4D_GetNavAreaCenter");

    g_bLadderElevatorOk = IsNativeAvailable("L4D_NavArea_GetLadder")
        && IsNativeAvailable("L4D_NavArea_GetElevator");

    g_bFinaleCheckOk = IsNativeAvailable("L4D_IsMissionFinalMap");

    return g_bNavNativesOk;
}

public void OnAllPluginsLoaded()
{
    // 可选 native（SpawnAttributes 等）也要重查：left4dhooks 可能比本插件晚加载
    CheckNavNatives();
}

public void OnLibraryAdded(const char[] name)
{
    if (StrEqual(name, "left4dhooks"))
        CheckNavNatives();
}

public void OnMapStart()
{
    PrecacheModel(MODEL_MEDKIT, true);
    PrecacheModel(MODEL_PILLS, true);
    PrecacheModel(MODEL_ADRENALINE, true);
    ResetMapState();
    LoadMapInfoConfig();
}

public void OnMapEnd()
{
    ResetMapState();
}

void ResetMapState()
{
    g_bAnalyzed   = false;
    g_bUseEscapeRoute = false;
    g_iNavCount   = 0;
    g_fMapMaxFlow = 0.0;
    g_fMainRouteSlack = -1.0;
    g_iRetry      = 0;
    g_hSpawnTimer = null;

    if (g_aSpawned != null)
        g_aSpawned.Clear();

    if (g_aAreaDetour != null)
        g_aAreaDetour.Clear();

    if (g_aAreaId != null)
    {
        g_aAreaId.Clear();
        g_aAreaFlow.Clear();
        g_aMandatory.Clear();
        g_aEligible.Clear();
    }

    if (g_aUsed != null)
        g_aUsed.Clear();

    if (g_aChosenPos != null)
        g_aChosenPos.Clear();

    if (g_aDoorZones != null)
        g_aDoorZones.Clear();

    g_iChosenCount = 0;
    g_bMapInfoCountSet = false;
    g_iMapInfoCount = 0;
}

// ============================================================================
//  回合流程
// ============================================================================

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
    if (!g_cvEnable.BoolValue)
        return;

    CheckNavNatives();
    if (!g_bNavNativesOk)
        return;

    g_iRetry = 0;
    KillSpawnTimer();
    // 等 3 秒：让导航网格、玩家出生、地图自带物品、Director 都稳定下来
    g_hSpawnTimer = CreateTimer(3.0, Timer_RoundSpawn, _, TIMER_FLAG_NO_MAPCHANGE);
}

void KillSpawnTimer()
{
    if (g_hSpawnTimer != null)
    {
        KillTimer(g_hSpawnTimer);
        g_hSpawnTimer = null;
    }
}

public Action Timer_RoundSpawn(Handle timer)
{
    g_hSpawnTimer = null;

    if (!g_cvEnable.BoolValue)
        return Plugin_Stop;

    if (!g_bAnalyzed && !BuildNavAnalysis())
    {
        if (++g_iRetry <= 5)
            g_hSpawnTimer = CreateTimer(1.0, Timer_RoundSpawn, _, TIMER_FLAG_NO_MAPCHANGE);
        return Plugin_Stop;
    }

    RunMedSpawn();
    return Plugin_Stop;
}

public Action Cmd_MedSpawn(int client, int args)
{
    if (!g_bNavNativesOk && !CheckNavNatives())
        return Plugin_Handled;

    if (!g_bAnalyzed || g_iNavCount <= 0)
    {
        if (!BuildNavAnalysis())
            return Plugin_Handled;
    }

    RunMedSpawn();
    return Plugin_Handled;
}

// ============================================================================
//  导航分析
//
//  把整张图的导航区当成无向图，从终点（flow 最大的区域）做 DFS：
//    - 起点集合 S：生还者开局所在区域（拿不到就用 flow 最小的一批区域兜底）
//    - 对每个区域 p，如果删掉它以后，所有起点都无法到达终点，那 p 就是"必经区"
//  用 Tarjan 的 low-link 在一次 DFS 里求出全部必经区：
//    必要条件 1：所有起点都在 p 的 DFS 子树里（subS[p] == 起点总数）
//    必要条件 2：p 的子树里没有任何起点能通过 back-edge 绕过 p 回到终点侧
//                （不存在子节点 v 满足 low[v] < tin[p] 且 v 的子树含起点）
// ============================================================================

// 在导航区有向图上跑 Dijkstra（多源，带索引二叉堆，复杂度 O((V+E) log V)）。
// 边权 = 两区域中心点 3D 距离，缺中心点时用 1.0。
// 只用插件自己的图数据，不调用 L4D2_NavAreaBuildPath / L4D2_NavAreaTravelDistance 等引擎寻路 SDKCall。
// 注意：不要退回 O(n²) 逐个扫描取最小值的写法——c14m1_junkyard 这种合并大地图有 1.8 万+ 导航区，
// 两次 O(n²) 扫描约 7 亿次循环，会直接卡死/超时。
void DijkstraNav(int n, int[] offset, int[] adj, int[] sources, int sourceCount, float[] dist,
    float[] cx, float[] cy, float[] cz, bool hasCenters)
{
    int[] heap = new int[n];   // 二叉堆里存的导航区下标
    int[] pos = new int[n];    // 节点在堆中的位置：-1 未入堆，-2 已确定最短路
    for (int i = 0; i < n; i++)
    {
        dist[i] = 99999999.0;
        pos[i] = -1;
    }

    int heapSize = 0;
    for (int s = 0; s < sourceCount; s++)
    {
        int idx = sources[s];
        if (idx < 0 || idx >= n || pos[idx] != -1)
            continue;
        dist[idx] = 0.0;
        heap[heapSize] = idx;
        pos[idx] = heapSize;
        heapSize++;
    }

    while (heapSize > 0)
    {
        int v = heap[0];
        pos[v] = -2;
        heapSize--;

        // 弹出堆顶：把最后一个节点放到根上再下沉
        if (heapSize > 0)
        {
            heap[0] = heap[heapSize];
            pos[heap[0]] = 0;
            int k = 0;
            for (;;)
            {
                int l = k * 2 + 1;
                if (l >= heapSize)
                    break;
                int r = l + 1;
                int m = l;
                if (r < heapSize && dist[heap[r]] < dist[heap[l]])
                    m = r;
                if (dist[heap[k]] <= dist[heap[m]])
                    break;
                int tmp = heap[k];
                heap[k] = heap[m];
                heap[m] = tmp;
                pos[heap[k]] = k;
                pos[heap[m]] = m;
                k = m;
            }
        }

        float best = dist[v];
        for (int p = offset[v]; p < offset[v + 1]; p++)
        {
            int u = adj[p];
            if (pos[u] == -2)
                continue;

            float w = 1.0;
            if (hasCenters)
            {
                float dx = cx[v] - cx[u];
                float dy = cy[v] - cy[u];
                float dz = cz[v] - cz[u];
                w = SquareRoot(dx * dx + dy * dy + dz * dz);
                if (w < 1.0)
                    w = 1.0;
            }

            float nd = best + w;
            if (nd < dist[u])
            {
                dist[u] = nd;
                int k = pos[u];
                if (k == -1)
                {
                    k = heapSize;
                    heapSize++;
                    heap[k] = u;
                    pos[u] = k;
                }
                // 键值变小，向上调整（decrease-key）
                while (k > 0)
                {
                    int pidx = (k - 1) / 2;
                    if (dist[heap[pidx]] <= dist[heap[k]])
                        break;
                    int tmp = heap[pidx];
                    heap[pidx] = heap[k];
                    heap[k] = tmp;
                    pos[heap[pidx]] = pidx;
                    pos[heap[k]] = k;
                    k = pidx;
                }
            }
        }
    }
}

// 按“生还者能不能从 a 走到 b”的高度过滤规则构图，并跑一次 Dijkstra。
// reverse = false：正向图（边 a -> b，普通边只保留往下 / 高度差不超过 SURVIVOR_MAX_CLIMB_UP 的方向；
//                  梯子/电梯边双向保留），用来算“起点到各区域”的最短路；
// reverse = true ：反向图（同一条可行边反过来存 b -> a），用来算“各区域到终点”的最短路。
// offset/adj/cursor 等临时数组只在本函数内存在，返回时自动释放，避免和别的阶段叠在一起爆插件堆。
void RunDirectedDijkstra(int n, ArrayList edgeA, ArrayList edgeB, ArrayList edgeSpecial,
    float[] cx, float[] cy, float[] cz, bool hasCenters,
    int[] sources, int sourceCount, bool reverse, float[] dist)
{
    int[] offset = new int[n + 1];
    int edgeTotal = edgeA.Length;

    for (int e = 0; e < edgeTotal; e++)
    {
        int a = edgeA.Get(e);
        int b = edgeB.Get(e);
        if (a == b)
            continue;

        bool special = (edgeSpecial.Get(e) != 0);
        if (!special && hasCenters && (cz[b] - cz[a]) > SURVIVOR_MAX_CLIMB_UP)
            continue;

        int from = reverse ? b : a;
        offset[from + 1]++;
    }

    for (int i = 0; i < n; i++)
        offset[i + 1] += offset[i];

    int adjLen = offset[n];
    int[] adj = new int[adjLen > 0 ? adjLen : 1];
    int[] cursor = new int[n];
    for (int i = 0; i < n; i++)
        cursor[i] = offset[i];

    for (int e = 0; e < edgeTotal; e++)
    {
        int a = edgeA.Get(e);
        int b = edgeB.Get(e);
        if (a == b)
            continue;

        bool special = (edgeSpecial.Get(e) != 0);
        if (!special && hasCenters && (cz[b] - cz[a]) > SURVIVOR_MAX_CLIMB_UP)
            continue;

        int from = reverse ? b : a;
        int to = reverse ? a : b;
        adj[cursor[from]++] = to;
    }

    DijkstraNav(n, offset, adj, sources, sourceCount, dist, cx, cy, cz, hasCenters);
}

// 必经区判定（无向图迭代 DFS + Tarjan low-link）。
// uA/uB 是去重后的无向边；返回起点数量并写入 startOut[0..返回值-1]，
// mandatoryOut 按导航区下标写入 1/0（必经区 = 删掉后所有起点都到不了终点）。
// 图数据、DFS 数组全长只在本函数里存活，返回后自动释放；deg/cursor/stack/iterPos 都复用，
// 峰值约为“7 个 n 数组 + 2P 条邻接边”，比原来十来个数组同时存活小得多。
int AnalyzeMandatoryAreas(int n, ArrayList uA, ArrayList uB, ArrayList flowList,
    StringMap idMap, int endIdx, int[] startOut, ArrayList mandatoryOut)
{
    // 1) 建 CSR 邻接表：tin 先借来统计度数，low 先借来当写入游标
    int[] tin = new int[n];
    int edgeCount = uA.Length;
    for (int e = 0; e < edgeCount; e++)
    {
        int a = uA.Get(e);
        int b = uB.Get(e);
        if (a == b)
            continue;
        tin[a]++;
        tin[b]++;
    }

    int[] offset = new int[n + 1];
    offset[0] = 0;
    for (int i = 0; i < n; i++)
        offset[i + 1] = offset[i] + tin[i];

    int adjLen = offset[n];
    int[] adj = new int[adjLen > 0 ? adjLen : 1];
    int[] low = new int[n];
    for (int i = 0; i < n; i++)
        low[i] = offset[i];

    for (int e = 0; e < edgeCount; e++)
    {
        int a = uA.Get(e);
        int b = uB.Get(e);
        if (a == b)
            continue;
        adj[low[a]++] = b;
        adj[low[b]++] = a;
    }

    // 2) 迭代 DFS（Tarjan low-link，避免递归爆栈）
    int[] parent = new int[n];
    int[] iterPos = new int[n];
    int[] postOrder = new int[n];
    int[] stack = new int[n];

    for (int i = 0; i < n; i++)
    {
        tin[i] = -1;
        parent[i] = -1;
    }

    int postCount = 0;
    int timer = 0;
    int top = 0;

    tin[endIdx] = timer;
    low[endIdx] = timer;
    timer++;
    iterPos[endIdx] = offset[endIdx];
    stack[top++] = endIdx;

    while (top > 0)
    {
        int v = stack[top - 1];
        if (iterPos[v] < offset[v + 1])
        {
            int u = adj[iterPos[v]];
            iterPos[v]++;

            if (tin[u] == -1)
            {
                parent[u] = v;
                tin[u] = timer;
                low[u] = timer;
                timer++;
                iterPos[u] = offset[u];
                stack[top++] = u;
            }
            else if (u != parent[v])
            {
                if (tin[u] < low[v])
                    low[v] = tin[u];
            }
        }
        else
        {
            top--;
            postOrder[postCount++] = v;

            int p = parent[v];
            if (p != -1 && low[v] < low[p])
                low[p] = low[v];
        }
    }

    // 3) 起点集合：优先取生还者开局所在区域
    int startCount = 0;
    char key[16];

    for (int c = 1; c <= MaxClients && startCount < MAX_STARTS; c++)
    {
        if (!IsClientInGame(c) || GetClientTeam(c) != 2 || !IsPlayerAlive(c))
            continue;

        float pos[3];
        GetClientAbsOrigin(c, pos);

        Address startArea = L4D2Direct_GetTerrorNavArea(pos);
        if (startArea == Address_Null)
            startArea = L4D_GetNearestNavArea(pos, 400.0, true, false, false, 2);
        if (startArea == Address_Null)
            continue;

        int startId = L4D_GetNavAreaID(startArea);
        IntToString(startId, key, sizeof(key));
        int si;
        if (!idMap.GetValue(key, si))
            continue;
        if (tin[si] == -1 || si == endIdx)
            continue;

        bool dup = false;
        for (int j = 0; j < startCount; j++)
        {
            if (startOut[j] == si)
            {
                dup = true;
                break;
            }
        }
        if (!dup)
            startOut[startCount++] = si;
    }

    // 空服/没拿到生还者位置：用 flow 最小的一批可达区域兜底
    if (startCount == 0)
    {
        float minFlow = -1.0;
        for (int i = 0; i < n; i++)
        {
            if (tin[i] == -1)
                continue;
            float f = view_as<float>(flowList.Get(i));
            if (minFlow < 0.0 || f < minFlow)
                minFlow = f;
        }

        if (minFlow >= 0.0)
        {
            for (int i = 0; i < n && startCount < MAX_STARTS; i++)
            {
                if (tin[i] != -1 && i != endIdx && view_as<float>(flowList.Get(i)) <= minFlow + 0.5)
                    startOut[startCount++] = i;
            }
        }
    }

    // 4) 后序统计子树里的起点数 & 坏子节点（DFS 结束后 stack/iterPos 已不用，直接复用省内存）
    for (int i = 0; i < n; i++)
    {
        stack[i] = 0;       // subS
        iterPos[i] = 0;     // badChildren
    }
    for (int j = 0; j < startCount; j++)
        stack[startOut[j]] = 1;

    for (int k = 0; k < postCount; k++)
    {
        int v = postOrder[k];
        int p = parent[v];
        if (p == -1)
            continue;

        if (low[v] < tin[p] && stack[v] > 0)
            iterPos[p]++;

        stack[p] += stack[v];
    }

    // 5) 按导航区下标写入必经标记
    for (int i = 0; i < n; i++)
    {
        bool mandatory = false;
        if (tin[i] != -1 && startCount > 0 && i != endIdx)
        {
            bool isStart = false;
            for (int j = 0; j < startCount; j++)
            {
                if (startOut[j] == i)
                {
                    isStart = true;
                    break;
                }
            }
            if (!isStart && stack[i] == startCount && iterPos[i] == 0)
                mandatory = true;
        }
        mandatoryOut.Push(mandatory ? 1 : 0);
    }

    return startCount;
}

bool BuildNavAnalysis()
{
    if (!g_bNavNativesOk && !CheckNavNatives())
        return false;

    ArrayList raw = new ArrayList();
    L4D_GetAllNavAreas(raw);
    int rawCount = raw.Length;
    if (rawCount == 0)
    {
        delete raw;
        return false;
    }

    // 结果缓存提前清空；导航区 ID / flow 在枚举时直接写入缓存，不再另开 int[n]/float[n] 数组
    g_aAreaId.Clear();
    g_aAreaFlow.Clear();
    g_aMandatory.Clear();
    g_aEligible.Clear();
    g_aAreaDetour.Clear();

    ArrayList addrs = new ArrayList();
    ArrayList isElevators = new ArrayList();   // 1 = 电梯区域，不作为刷药候选
    StringMap idMap = new StringMap();
    char key[16];
    int n = 0;

    for (int i = 0; i < rawCount; i++)
    {
        Address addr = raw.Get(i);
        if (addr == Address_Null)
            continue;

        int id = L4D_GetNavAreaID(addr);
        IntToString(id, key, sizeof(key));
        if (idMap.ContainsKey(key))
            continue;

        idMap.SetValue(key, n);
        g_aAreaId.Push(id);
        addrs.Push(addr);
        n++;
    }
    delete raw;

    if (n == 0)
    {
        delete addrs;
        delete isElevators;
        delete idMap;
        return false;
    }

    ArrayList edgeA = new ArrayList();
    ArrayList edgeB = new ArrayList();
    ArrayList edgeSpecial = new ArrayList();  // 1 = 梯子/电梯边（双向可走，不按高度差过滤），0 = 普通相邻边
    ArrayList tmp = new ArrayList();
    ArrayList ladders = new ArrayList();
    ArrayList ladderEnts = new ArrayList();
    ArrayList ladderReps = new ArrayList();
    ArrayList elevatorEnts = new ArrayList();
    ArrayList elevatorReps = new ArrayList();

    for (int i = 0; i < n; i++)
    {
        Address addr = addrs.Get(i);
        g_aAreaFlow.Push(view_as<any>(L4D2Direct_GetTerrorNavAreaFlow(addr)));
        isElevators.Push(0);

        // 4 个方向的普通相邻连接
        for (int dir = 0; dir < 4; dir++)
        {
            tmp.Clear();
            L4D_NavArea_GetAdjacentAreas(addr, dir, tmp);
            int cnt = tmp.Length;
            for (int j = 0; j < cnt; j++)
            {
                Address nb = tmp.Get(j);
                if (nb == Address_Null)
                    continue;

                int nbId = L4D_GetNavAreaID(nb);
                IntToString(nbId, key, sizeof(key));
                int k;
                if (!idMap.GetValue(key, k) || k == i)
                    continue;

                edgeA.Push(i);
                edgeB.Push(k);
                edgeSpecial.Push(0);
            }
        }

        // 梯子：同一架梯子连接的区域互相连通（普通相邻连接里不包含梯子）
        if (g_bLadderElevatorOk)
        {
            ladders.Clear();
            L4D_NavArea_GetLadder(addr, ladders);
            int ladderCount = ladders.Length;
            for (int j = 0; j < ladderCount; j++)
            {
                int ladderEnt = ladders.Get(j);
                if (ladderEnt == 0)
                    continue;

                int g = -1;
                for (int x = 0; x < ladderEnts.Length; x++)
                {
                    if (ladderEnts.Get(x) == ladderEnt)
                    {
                        g = x;
                        break;
                    }
                }

                if (g == -1)
                {
                    ladderEnts.Push(ladderEnt);
                    ladderReps.Push(i);
                }
                else
                {
                    int rep = ladderReps.Get(g);
                    if (rep != i)
                    {
                        // 梯子生还者可以上下，双向连通
                        edgeA.Push(i);
                        edgeB.Push(rep);
                        edgeA.Push(rep);
                        edgeB.Push(i);
                        edgeSpecial.Push(1);
                        edgeSpecial.Push(1);
                    }
                }
            }

            // 电梯：同一部电梯的区域视为连通，但电梯区域本身不作为刷药候选
            int elevatorEnt = L4D_NavArea_GetElevator(addr);
            if (elevatorEnt > 0)
            {
                isElevators.Set(i, 1);

                int g = -1;
                for (int x = 0; x < elevatorEnts.Length; x++)
                {
                    if (elevatorEnts.Get(x) == elevatorEnt)
                    {
                        g = x;
                        break;
                    }
                }

                if (g == -1)
                {
                    elevatorEnts.Push(elevatorEnt);
                    elevatorReps.Push(i);
                }
                else
                {
                    int rep = elevatorReps.Get(g);
                    if (rep != i)
                    {
                        // 电梯双向连通
                        edgeA.Push(i);
                        edgeB.Push(rep);
                        edgeA.Push(rep);
                        edgeB.Push(i);
                        edgeSpecial.Push(1);
                        edgeSpecial.Push(1);
                    }
                }
            }
        }
    }

    // 终点：flow 最大的区域；百分比统一按地图最大 flow 距离换算
    int endIdx = 0;
    float maxAreaFlow = -1.0;
    for (int i = 0; i < n; i++)
    {
        float f = view_as<float>(g_aAreaFlow.Get(i));
        if (f > maxAreaFlow)
        {
            maxAreaFlow = f;
            endIdx = i;
        }
    }

    float mapMaxFlow = g_bHasMapMaxFlowNative ? L4D2Direct_GetMapMaxFlowDistance() : maxAreaFlow;
    if (mapMaxFlow < maxAreaFlow)
        mapMaxFlow = maxAreaFlow;
    if (mapMaxFlow <= 1.0)
    {
        delete addrs;
        delete isElevators;
        delete idMap;
        delete edgeA;
        delete edgeB;
        delete edgeSpecial;
        delete tmp;
        delete ladders;
        delete ladderEnts;
        delete ladderReps;
        delete elevatorEnts;
        delete elevatorReps;
        return false;
    }

    // 无向图（必经区判定用）去重：同一对相邻区只保留一条边。
    // 原实现把 i->k 和 k->i 都当独立边，再在建 CSR 时又双向各加一次，邻接表会膨胀到 4 倍；
    // 去重后必经区/连通性结果完全一致，邻接表内存降到 1/4 左右。
    ArrayList undirA = new ArrayList();
    ArrayList undirB = new ArrayList();
    StringMap pairSeen = new StringMap();
    char pairKey[24];
    int edgeTotal = edgeA.Length;
    for (int e = 0; e < edgeTotal; e++)
    {
        int a = edgeA.Get(e);
        int b = edgeB.Get(e);
        if (a == b)
            continue;

        int lo = a < b ? a : b;
        int hi = a < b ? b : a;
        FormatEx(pairKey, sizeof(pairKey), "%d_%d", lo, hi);
        if (pairSeen.ContainsKey(pairKey))
            continue;
        pairSeen.SetValue(pairKey, 1);
        undirA.Push(a);
        undirB.Push(b);
    }
    delete pairSeen;

    // 必经区判定 + 起点集合（临时数组都在这个函数里，返回后即释放）
    int[] startIdx = new int[MAX_STARTS];
    int startCount = AnalyzeMandatoryAreas(n, undirA, undirB, g_aAreaFlow, idMap,
        endIdx, startIdx, g_aMandatory);
    delete undirA;
    delete undirB;

    // 导航区中心点（算边权和高度差用）
    float[] cx = new float[n];
    float[] cy = new float[n];
    float[] cz = new float[n];
    bool hasCenters = g_bHasNavCenterNative;
    if (hasCenters)
    {
        for (int i = 0; i < n; i++)
        {
            float ctr[3];
            Address areaAddr = addrs.Get(i);
            L4D_GetNavAreaCenter(areaAddr, ctr);
            cx[i] = ctr[0];
            cy[i] = ctr[1];
            cz[i] = ctr[2];
        }
    }

    // 起点到各区域的最短路、各区域到终点的最短路（插件自己算）；
    // 每次调用的 CSR 邻接表和堆都在 RunDirectedDijkstra 内部，返回即释放，不会两次叠加。
    float[] distFromStart = new float[n];
    float[] distToEnd = new float[n];
    int[] singleSource = new int[1];
    singleSource[0] = endIdx;
    RunDirectedDijkstra(n, edgeA, edgeB, edgeSpecial, cx, cy, cz, hasCenters,
        startIdx, startCount, false, distFromStart);
    RunDirectedDijkstra(n, edgeA, edgeB, edgeSpecial, cx, cy, cz, hasCenters,
        singleSource, 1, true, distToEnd);

    float directDist = distFromStart[endIdx];
    bool mainRouteOk = hasCenters && startCount > 0 && directDist < 9000000.0;
    g_fMainRouteSlack = mainRouteOk ? (200.0 + directDist * 0.02) : -1.0;

    int totalEligibleCount = 0;
    int escapeEligibleCount = 0;
    for (int i = 0; i < n; i++)
    {
        Address addr = addrs.Get(i);

        // 有 ESCAPE_ROUTE 标记的导航区直接作为候选（和 ItemTracking pillflow_fill 一致）：
        // 只排除出生点 / 检查点 / 救援载具 / 救援壁橱；不再要求插件自己的有向图可达/绕路判定，
        // 那些只是没有逃生标记时的旧规则兜底，避免把正常主路线区域过滤掉。
        bool escapeOk = false;
        if (g_bHasSpawnAttrNative)
        {
            int sattr = L4D_GetNavArea_SpawnAttributes(addr);
            int excluded = sattr & (NAV_SPAWN_PLAYER_START | NAV_SPAWN_CHECKPOINT
                | NAV_SPAWN_RESCUE_VEHICLE | NAV_SPAWN_RESCUE_CLOSET);
            if ((sattr & NAV_SPAWN_ESCAPE_ROUTE) != 0 && excluded == 0)
            {
                escapeOk = true;
                escapeEligibleCount++;
            }
        }

        bool reachableOk = distFromStart[i] < 9000000.0 && distToEnd[i] < 9000000.0;
        bool eligible = false;
        if (isElevators.Get(i) == 0 && reachableOk)
        {
            bool blocked = g_bHasNavBlockedNative && L4D_NavArea_IsBlocked(addr, 2, true);
            bool avoid = g_bHasNavAttrNative && ((L4D_GetNavArea_AttributeFlags(addr) & NAV_BASE_AVOID) != 0);
            if (!blocked && !avoid)
            {
                eligible = true;
                totalEligibleCount++;
            }
        }

        float detour = 999999.0;
        if (mainRouteOk && reachableOk)
        {
            detour = distFromStart[i] + distToEnd[i] - directDist;
            if (detour < 0.0)
                detour = 0.0;
        }

        int eligBits = (eligible ? 1 : 0);
        if (escapeOk)
            eligBits |= 2;
        g_aEligible.Push(eligBits);
        g_aAreaDetour.Push(view_as<any>(detour));
    }

    // 本图有带 ESCAPE_ROUTE 标记的候选区时，只在这些逃生主路线候选里选点（和 ItemTracking 补药一致）；
    // 不回退到全部可达候选；只有整张图一个带标记的候选都没有时才用旧规则。
    g_bUseEscapeRoute = g_bHasSpawnAttrNative && escapeEligibleCount > 0;

    g_iNavCount = n;
    g_fMapMaxFlow = mapMaxFlow;
    g_bAnalyzed = true;

    delete addrs;
    delete isElevators;
    delete idMap;
    delete edgeA;
    delete edgeB;
    delete edgeSpecial;
    delete tmp;
    delete ladders;
    delete ladderEnts;
    delete ladderReps;
    delete elevatorEnts;
    delete elevatorReps;

    return true;
}

// ============================================================================
//  mapinfo.txt 读取（AnneHappy）
//
//  文件路径固定为 cfg/cfgogl/AnneHappy/mapinfo.txt（相对 left4dead2/）。
//  只读取当前地图块里的 ItemLimits -> pain_pills，和 AnneHappy ItemTracking
//  共用同一个字段，决定这张图刷多少个药；tank_ban_flow 不再限制刷药。
// ============================================================================

void LoadMapInfoConfig()
{
    g_bMapInfoCountSet = false;
    g_iMapInfoCount = 0;

    File f = OpenFile(MAPINFO_FILE, "r");
    if (f == null)
        return;

    char map[64];
    GetCurrentMap(map, sizeof(map));

    // 去掉可能带上的目录前缀（有的环境下会拿到 xxx/yyy 形式）
    int lastSlash = -1;
    for (int i = 0; map[i] != '\0'; i++)
    {
        if (map[i] == '/' || map[i] == '\\')
            lastSlash = i;
    }
    if (lastSlash != -1)
    {
        char baseMap[64];
        strcopy(baseMap, sizeof(baseMap), map[lastSlash + 1]);
        strcopy(map, sizeof(map), baseMap);
    }

    char stackKeys[MAX_STACK_DEPTH][64];
    int depth = 0;
    char pendingKey[64];
    bool hasPending = false;

    char line[512];
    while (f.ReadLine(line, sizeof(line)))
    {
        int len = strlen(line);
        int pos = 0;
        char tok[128];
        while (NextKvToken(line, len, pos, tok, sizeof(tok)))
        {
            if (StrEqual(tok, "{"))
            {
                if (depth < MAX_STACK_DEPTH)
                    strcopy(stackKeys[depth], sizeof(stackKeys[]), hasPending ? pendingKey : "");
                depth++;
                hasPending = false;
            }
            else if (StrEqual(tok, "}"))
            {
                if (depth > 0)
                    depth--;
                hasPending = false;
            }
            else if (!hasPending)
            {
                strcopy(pendingKey, sizeof(pendingKey), tok);
                hasPending = true;
            }
            else
            {
                // 当前是一个 "键" "值" 对，所在块 = stackKeys[depth-1]
                if (depth >= 3 && StrEqual(stackKeys[1], map)
                    && StrEqual(stackKeys[2], "ItemLimits") && StrEqual(pendingKey, "pain_pills"))
                {
                    // mapinfo.txt 的 ItemLimits -> pain_pills，和 AnneHappy ItemTracking 共用同一个字段：
                    // 决定这张图刷多少个药（没写这个字段时回退到 l4d_medspawn_count / l4d_medspawn_finale_count）
                    g_iMapInfoCount = StringToInt(tok);
                    g_bMapInfoCountSet = true;
                }
                hasPending = false;
            }
        }
    }

    delete f;
}

// 从一行里切出下一个 token（"字符串" / { / }），pos 会推进到 token 之后
bool NextKvToken(const char[] line, int len, int &pos, char[] tok, int maxlen)
{
    while (pos < len && line[pos] <= ' ')
        pos++;

    if (pos >= len)
        return false;

    // 行尾注释
    if (line[pos] == '/' && pos + 1 < len && line[pos + 1] == '/')
        return false;

    if (line[pos] == '{' || line[pos] == '}')
    {
        tok[0] = line[pos];
        tok[1] = '\0';
        pos++;
        return true;
    }

    int out = 0;
    if (line[pos] == '"')
    {
        pos++;
        while (pos < len && line[pos] != '"')
        {
            if (line[pos] == '\\' && pos + 1 < len)
                pos++;
            if (out < maxlen - 1)
                tok[out++] = line[pos];
            pos++;
        }
        if (pos < len)
            pos++; // 跳过右引号
    }
    else
    {
        while (pos < len && line[pos] > ' ' && line[pos] != '{' && line[pos] != '}')
        {
            if (out < maxlen - 1)
                tok[out++] = line[pos];
            pos++;
        }
    }

    tok[out] = '\0';
    return true;
}


// ============================================================================
//  随机选点 + 刷药
// ============================================================================

// 一次完整的刷药流程（严格按顺序）：
//   1. 清掉上回合 / 上一次插件刷出来的药
//   2. 清掉地图自带同类药里不在医疗箱（prop_health_cabinet）里的
//   3. 统计医疗箱里保留下来多少个
//   4. 保留数 >= 目标数量 → 不再刷；否则按随机流程百分比补 (目标 - 保留) 个
int RunMedSpawn()
{
    int spawned = 0;

    if (!g_bAnalyzed || g_iNavCount <= 0)
        return 0;

    // 目标数量来源优先级：
//   1. mapinfo.txt -> 当前地图 -> "ItemLimits" -> "pain_pills"（和 AnneHappy ItemTracking 共用字段），写了就用它
//   2. 没写时：普通图用 l4d_medspawn_count，救援关用 l4d_medspawn_finale_count（默认 0=不刷）
// 目标 <= 0 时：只清掉上回合插件自己刷的药，不动地图原有药，也不清药/不计数。
    bool finale = IsFinaleMap();
    bool fromMapInfo = g_bMapInfoCountSet;
    int target;
    if (fromMapInfo)
        target = g_iMapInfoCount;
    else
        target = finale ? g_cvFinaleCount.IntValue : g_cvCount.IntValue;

    if (target <= 0)
    {
        ClearSpawnedItems();
        return 0;
    }

    if (target > MAX_SPAWN_COUNT)
        target = MAX_SPAWN_COUNT;

    g_aUsed.Clear();
    for (int i = 0; i < g_iNavCount; i++)
        g_aUsed.Push(0);
    g_aChosenPos.Clear();
    g_aDoorZones.Clear();
    g_iChosenCount = 0;

    // 第 1 步：清掉上回合插件刷的药
    ClearSpawnedItems();

    int type = g_cvType.IntValue;
    int kept = 0;
    int deleted = 0;

    // 第 2、3 步：清掉不在医疗箱里的地图自带药，并统计医疗箱里保留了几个
    if (g_cvKeepMapItems.BoolValue)
        kept = CleanupAndCountMapMedicines(type, deleted);

    // 第 4 步：数量够了就不刷，不够才补
    int remaining = target - kept;
    if (remaining > 0)
        spawned = SpawnMedicines(remaining, type);

    return spawned;
}

// 取实体世界坐标：parented 实体的 m_vecOrigin 可能是相对父实体的局部坐标，
// 统一优先用 Prop_Data 的 m_vecAbsOrigin（绝对世界坐标）
void GetEntityWorldOrigin(int ent, float out[3])
{
    if (HasEntProp(ent, Prop_Data, "m_vecAbsOrigin"))
    {
        GetEntPropVector(ent, Prop_Data, "m_vecAbsOrigin", out);
        return;
    }
    if (HasEntProp(ent, Prop_Send, "m_vecOrigin"))
    {
        GetEntPropVector(ent, Prop_Send, "m_vecOrigin", out);
        return;
    }
    if (HasEntProp(ent, Prop_Data, "m_vecOrigin"))
    {
        GetEntPropVector(ent, Prop_Data, "m_vecOrigin", out);
        return;
    }
    out[0] = 0.0;
    out[1] = 0.0;
    out[2] = 0.0;
}

// 取实体父实体：L4D2 实体的父子关系在数据属性 m_pParent 里（Prop_Data），
// 部分实体也会同步到网络属性 moveparent（Prop_Send），这里全部兼容
int GetParentEntity(int ent)
{
    static const char dataProps[][] = { "m_pParent", "m_hMoveParent", "m_hParent" };
    for (int i = 0; i < sizeof(dataProps); i++)
    {
        if (!HasEntProp(ent, Prop_Data, dataProps[i]))
            continue;
        int p = GetEntPropEnt(ent, Prop_Data, dataProps[i]);
        if (p > 0)
            return p;
    }

    static const char sendProps[][] = { "moveparent", "m_hMoveParent", "m_hParent" };
    for (int i = 0; i < sizeof(sendProps); i++)
    {
        if (!HasEntProp(ent, Prop_Send, sendProps[i]))
            continue;
        int p = GetEntPropEnt(ent, Prop_Send, sendProps[i]);
        if (p > 0)
            return p;
    }

    return -1;
}

// 位置是否落在某个医疗箱内（按医疗箱包围盒 / 原点范围判断，兜底用）
bool IsPosInCabinetBounds(int cab, const float pos[3])
{
    float cpos[3];
    GetEntityWorldOrigin(cab, cpos);

    float mins[3], maxs[3];
    bool haveBounds = false;
    if (HasEntProp(cab, Prop_Send, "m_vecMins") && HasEntProp(cab, Prop_Send, "m_vecMaxs"))
    {
        GetEntPropVector(cab, Prop_Send, "m_vecMins", mins);
        GetEntPropVector(cab, Prop_Send, "m_vecMaxs", maxs);
        haveBounds = true;
    }
    else if (HasEntProp(cab, Prop_Data, "m_vecMins") && HasEntProp(cab, Prop_Data, "m_vecMaxs"))
    {
        GetEntPropVector(cab, Prop_Data, "m_vecMins", mins);
        GetEntPropVector(cab, Prop_Data, "m_vecMaxs", maxs);
        haveBounds = true;
    }

    if (haveBounds)
    {
        float rx = FloatAbs(mins[0]) > FloatAbs(maxs[0]) ? FloatAbs(mins[0]) : FloatAbs(maxs[0]);
        float ry = FloatAbs(mins[1]) > FloatAbs(maxs[1]) ? FloatAbs(mins[1]) : FloatAbs(maxs[1]);
        float r = rx > ry ? rx : ry;
        r += 32.0;

        float dx = pos[0] - cpos[0];
        float dy = pos[1] - cpos[1];
        if (dx > -r && dx < r && dy > -r && dy < r)
        {
            float zLow = cpos[2] + mins[2] - 24.0;
            float zHigh = cpos[2] + maxs[2] + 24.0;
            if (pos[2] >= zLow && pos[2] <= zHigh)
                return true;
        }
    }

    // 包围盒不可用或物品略超出模型包围盒时的兜底：离医疗箱原点 128 单位以内
    float dx = pos[0] - cpos[0];
    float dy = pos[1] - cpos[1];
    float dz = pos[2] - cpos[2];
    return (dx * dx + dy * dy + dz * dz <= 128.0 * 128.0);
}

// 判断药是不是在医疗箱（prop_health_cabinet）里面：
//   1. 沿父实体链（m_pParent / moveparent 等）往上找，遇到 classname 为 prop_health_cabinet 的父实体就算在箱子里
//   2. 父链找不到时（或物品没挂父实体，只摆在箱子里）按世界坐标与医疗箱包围盒/原点判断
//   是的话 cabinetOut 回填医疗箱实体索引。
bool IsInHealthCabinet(int ent, int &cabinetOut)
{
    cabinetOut = -1;

    // 1. 父实体链（医疗箱里的药通常是 SetParent 到医疗箱 / item1~item4 挂点的）
    int cur = ent;
    for (int depth = 0; depth < 8; depth++)
    {
        int parent = GetParentEntity(cur);
        if (parent <= 0 || parent == cur || !IsValidEntity(parent))
            break;

        char cls[32];
        if (GetEntityClassname(parent, cls, sizeof(cls)) && StrEqual(cls, "prop_health_cabinet"))
        {
            cabinetOut = parent;
            return true;
        }
        cur = parent;
    }

    // 2. 位置兜底：用世界坐标（m_vecAbsOrigin）判断是否在医疗箱包围盒内
    float pos[3];
    GetEntityWorldOrigin(ent, pos);

    int cab = -1;
    while ((cab = FindEntityByClassname(cab, "prop_health_cabinet")) != -1)
    {
        if (IsPosInCabinetBounds(cab, pos))
        {
            cabinetOut = cab;
            return true;
        }
    }

    return false;
}

// 对抗模式的路程偏移（versus_boss_buffer），和服务端 HUD 的进度百分比口径一致
float GetVsBossBuffer()
{
    if (g_cvVsBossBuffer == null)
        return 0.0;
    return g_cvVsBossBuffer.FloatValue;
}

// 原始 flow 距离 → 对抗模式流程百分比（0~100，含 versus_boss_buffer 偏移）
// 与 l4d2_scripted_hud / AnneHappy 一致：(flow + versus_boss_buffer) / 最大 flow * 100
float FlowToPercent(float flow)
{
    if (g_fMapMaxFlow <= 0.0)
        return -1.0;

    float pct = (flow + GetVsBossBuffer()) / g_fMapMaxFlow * 100.0;
    if (pct < 0.0)
        pct = 0.0;
    if (pct > 100.0)
        pct = 100.0;
    return pct;
}

// 对抗模式流程百分比 → 原始 flow 距离（用于区间选点，和 FlowToPercent 互逆）
float PercentToFlow(float pct)
{
    float flow = g_fMapMaxFlow * pct / 100.0 - GetVsBossBuffer();
    if (flow < 0.0)
        flow = 0.0;
    if (flow > g_fMapMaxFlow)
        flow = g_fMapMaxFlow;
    return flow;
}

// 取某个坐标所在导航区的流程百分比（0~100，对抗模式口径），取不到返回 -1.0
float GetFlowPercentAt(float pos[3])
{
    if (g_fMapMaxFlow <= 0.0)
        return -1.0;

    Address area = L4D2Direct_GetTerrorNavArea(pos);
    if (area == Address_Null)
        area = L4D_GetNearestNavArea(pos, 300.0, true, false, false, 2);
    if (area == Address_Null)
        return -1.0;

    return FlowToPercent(L4D2Direct_GetTerrorNavAreaFlow(area));
}

// 当前地图是不是救援关（终局）
bool IsFinaleMap()
{
    if (!g_bFinaleCheckOk)
        return false;

    return L4D_IsMissionFinalMap();
}

// 救援关里路程 >= 90% 的位置：地图自带药不清也不计数（原样保留）
// 返回 true 时 pctOut 回填该位置的流程百分比；取不到流程时返回 false，按普通规则处理
bool IsFinaleSkipPos(float pos[3], float &pctOut)
{
    pctOut = -1.0;
    if (!IsFinaleMap())
        return false;

    float pct = GetFlowPercentAt(pos);
    if (pct < 0.0)
        return false;

    pctOut = pct;
    return pct >= FINALE_SKIP_FLOW_PERCENT - 0.001;
}

// 整理地图自带的同类药：
//   地图自带的药有两类实体：
//     1. pickup 类：weapon_first_aid_kit / weapon_pain_pills / weapon_adrenaline
//     2. 生成点类：weapon_*_spawn、weapon_spawn / weapon_item_spawn（按 m_weaponID 区分）
//   救援关（终局）特例：路程 >= 90% 的地图药不清也不计数，原样保留
//   医疗箱里的 pickup 保留并计数（记录医疗箱所在导航区的 flow 参与间距计算）
//   医疗箱外的 pickup 和所有生成点类都删除
//   返回保留数量（医疗箱里的药）
int CleanupAndCountMapMedicines(int type, int &deleted)
{
    deleted = 0;

    char cls[32];
    GetMedClassname(type, cls, sizeof(cls));

    char spawnCls[32];
    GetMedSpawnerClassname(type, spawnCls, sizeof(spawnCls));

    int weaponId = GetMedWeaponID(type);

    bool finale = IsFinaleMap();

    ArrayList toKill = new ArrayList();
    int kept = 0;

    // 第 1 步：扫描 pickup 类地图药：医疗箱外删除，医疗箱内保留并计数
    int ent = -1;
    while ((ent = FindEntityByClassname(ent, cls)) != -1)
    {
        if (!IsValidEntity(ent))
            continue;

        // 已经被玩家捡走拿在手上的不算地图里的药，也不能删
        if (HasEntProp(ent, Prop_Send, "m_hOwnerEntity")
            && GetEntPropEnt(ent, Prop_Send, "m_hOwnerEntity") != -1)
        {
            continue;
        }

        int cab = -1;
        bool inCab = IsInHealthCabinet(ent, cab);

        // 药是挂在医疗箱上的，坐标用医疗箱的坐标；否则用药品自己的坐标
        float pos[3];
        if (inCab)
            GetEntityWorldOrigin(cab, pos);
        else
            GetEntityWorldOrigin(ent, pos);

        float pct = -1.0;
        if (finale && IsFinaleSkipPos(pos, pct))
            continue;

        if (!inCab)
        {
            toKill.Push(ent);
            continue;
        }

        // 医疗箱里的保留并计数
        kept++;
        g_aChosenPos.PushArray(pos, 3);

        Address area = L4D2Direct_GetTerrorNavArea(pos);
        if (area == Address_Null)
            area = L4D_GetNearestNavArea(pos, 300.0, true, false, false, 2);
        if (area != Address_Null && g_fMapMaxFlow > 0.0)
        {
            float keptFlow = L4D2Direct_GetTerrorNavAreaFlow(area);
            if (g_iChosenCount < MAX_CHOSEN_FLOWS)
                g_fChosenFlows[g_iChosenCount++] = keptFlow;
        }
    }

    // 第 2 步：扫描地图生成点类实体（地图上的药很多是这类，不删就会一直留着）
    for (int ci = 0; ci < 3; ci++)
    {
        char scls[32];
        bool generic = false;

        if (ci == 0)
        {
            strcopy(scls, sizeof(scls), spawnCls);
        }
        else if (ci == 1)
        {
            strcopy(scls, sizeof(scls), "weapon_spawn");
            generic = true;
        }
        else
        {
            strcopy(scls, sizeof(scls), "weapon_item_spawn");
            generic = true;
        }

        ent = -1;
        while ((ent = FindEntityByClassname(ent, scls)) != -1)
        {
            if (!IsValidEntity(ent))
                continue;

            // weapon_spawn / weapon_item_spawn 可以生成任何物品，按 m_weaponID 筛选同类药
            if (generic)
            {
                if (!HasEntProp(ent, Prop_Send, "m_weaponID"))
                    continue;
                if (GetEntProp(ent, Prop_Send, "m_weaponID") != weaponId)
                    continue;
            }

            float pos[3];
            GetEntityWorldOrigin(ent, pos);

            float pct = -1.0;
            if (finale && IsFinaleSkipPos(pos, pct))
                continue;

            // 挂/摆在医疗箱里的生成点也保留并计数（正常地图很少见，防止把医疗箱的药删掉）
            int spawnCab = -1;
            if (IsInHealthCabinet(ent, spawnCab))
            {
                int cnt = 1;
                if (HasEntProp(ent, Prop_Data, "m_itemCount"))
                {
                    int itemCnt = GetEntProp(ent, Prop_Data, "m_itemCount");
                    if (itemCnt > 0)
                        cnt = itemCnt;
                }
                kept += cnt;

                float cabPos[3];
                GetEntityWorldOrigin(spawnCab, cabPos);
                g_aChosenPos.PushArray(cabPos, 3);
                Address cabArea = L4D2Direct_GetTerrorNavArea(cabPos);
                if (cabArea == Address_Null)
                    cabArea = L4D_GetNearestNavArea(cabPos, 300.0, true, false, false, 2);
                if (cabArea != Address_Null && g_iChosenCount < MAX_CHOSEN_FLOWS)
                    g_fChosenFlows[g_iChosenCount++] = L4D2Direct_GetTerrorNavAreaFlow(cabArea);
                continue;
            }

            toKill.Push(ent);
        }
    }

    // 第 3 步：统一删除
    deleted = toKill.Length;
    for (int i = 0; i < toKill.Length; i++)
    {
        int e = toKill.Get(i);
        if (IsValidEntity(e))
            AcceptEntityInput(e, "Kill");
    }
    delete toKill;

    return kept;
}

// 有 ESCAPE_ROUTE 标记的地图：直接从全部筛选后的逃生主路线候选里挑——
// 只要求 flow 在随机区间内、没被用过、离随机目标最近，然后过落脚点校验；
// 不再要求必经区、主路线绕路、flow 间距或有向图可达性（那些是没标记地图的旧规则）。
int SpawnOneFilteredItem(float target, float rangeMin, float rangeMax, int type)
{
    for (;;)
    {
        int best = -1;
        float bestDist = 0.0;

        for (int i = 0; i < g_iNavCount; i++)
        {
            int used = g_aUsed.Get(i);
            int elig = g_aEligible.Get(i);
            if ((used & 1) != 0 || (elig & 2) == 0)
                continue;

            float f = view_as<float>(g_aAreaFlow.Get(i));
            if (f < rangeMin || f > rangeMax)
                continue;

            float d = FloatAbs(f - target);
            if (best == -1 || d < bestDist)
            {
                best = i;
                bestDist = d;
            }
        }

        if (best == -1)
            return 0;

        g_aUsed.Set(best, g_aUsed.Get(best) | 1);

        float spot[3];
        if (!FindSpawnSpot(best, spot))
            continue;

        int item = SpawnItemEntity(type, spot);
        if (item <= 0)
            continue;

        g_fLastFlow = view_as<float>(g_aAreaFlow.Get(best));
        g_aChosenPos.PushArray(spot, 3);
        return item;
    }
}

// 在指定 flow 区间 / 间距内，按主路线容差 3 档依次尝试刷一个药（仅无 ESCAPE_ROUTE 标记的地图走这里）
int TrySpawnInRange(float target, float rangeMin, float rangeMax, float minGap, int type, bool escapeOnly)
{
    int ent = 0;
    float routeMuls[3] = { 1.0, 3.0, 0.0 };
    for (int pass = 0; pass < 3 && ent <= 0; pass++)
    {
        if (pass > 0)
            ClearRouteSkips();
        ent = SpawnOneItem(target, rangeMin, rangeMax, minGap, true, type, routeMuls[pass], escapeOnly);
        if (ent <= 0)
            ent = SpawnOneItem(target, rangeMin, rangeMax, minGap, false, type, routeMuls[pass], escapeOnly);
    }
    return ent;
}

// 按随机流程百分比补充 count 个药（g_fChosenFlows 里已有保留药 / 之前刷出的药的 flow）
int SpawnMedicines(int count, int type)
{
    if (count <= 0)
        return 0;

    // 参考 ItemTracking：先把门周围清出来，落点避开门口（旋转门按门轴 + 包围盒半径 + 100）
    CollectDoorClearances();

    float minPct = g_cvMinPercent.FloatValue;
    float maxPct = g_cvMaxPercent.FloatValue;
    if (minPct > maxPct)
    {
        float swap = minPct;
        minPct = maxPct;
        maxPct = swap;
    }

    // 区间按对抗模式百分比换算回原始 flow（已扣掉 versus_boss_buffer 偏移）
    float rangeMin = PercentToFlow(minPct);
    float rangeMax = PercentToFlow(maxPct);
    float minGap = g_fMapMaxFlow * g_cvMinGap.FloatValue / 100.0;

    int spawned = 0;

    for (int k = 0; k < count; k++)
    {
        float target = GetRandomFloat(rangeMin, rangeMax);

        // 有 ESCAPE_ROUTE 标记时直接用筛选后的逃生主路线候选点；否则走旧的可达性+主路线规则。
        bool escapeOnly = g_bUseEscapeRoute;
        int ent = 0;
        if (escapeOnly)
        {
            ent = SpawnOneFilteredItem(target, rangeMin, rangeMax, type);
        }
        else
        {
            ent = TrySpawnInRange(target, rangeMin, rangeMax, minGap, type, false);
        }

        if (ent > 0)
        {
            if (g_iChosenCount < MAX_CHOSEN_FLOWS)
                g_fChosenFlows[g_iChosenCount++] = g_fLastFlow;
            spawned++;
        }
    }

    return spawned;
}

// 在候选集合（onlyMandatory = true 只看必经区，false 只看普通区）里反复挑离 target 最近、
// 没被用过、满足间距、区间和导航主路线限制的区域去刷；取点或建实体失败就把它标废，换下一个最近的。
// escapeOnly = true 时只接受带 NAV_SPAWN_ESCAPE_ROUTE 标记的候选区。
// routeSlackMul > 0：要求区域在导航主路线上（绕路距离 <= 基准允许值 * routeSlackMul）；<= 0 不限制主路线。
// 成功返回实体索引并回填 g_fLastFlow，失败返回 0。
int SpawnOneItem(float target, float rangeMin, float rangeMax, float minGap, bool onlyMandatory, int type, float routeSlackMul, bool escapeOnly)
{
    for (;;)
    {
        int best = -1;
        float bestDist = 0.0;

        for (int i = 0; i < g_iNavCount; i++)
        {
            int used = g_aUsed.Get(i);
            // bit0 = 已尝试过（成功或落脚点失败）；bit1 = 本轮主路线检查没通过（放宽后还能用）
            int elig = g_aEligible.Get(i);
            if ((used & 1) != 0 || (elig & 1) == 0)
                continue;
            if (escapeOnly && (elig & 2) == 0)
                continue;
            if (routeSlackMul > 0.0 && (used & 2) != 0)
                continue;

            bool mandatory = (g_aMandatory.Get(i) != 0);
            if (onlyMandatory != mandatory)
                continue;

            float f = view_as<float>(g_aAreaFlow.Get(i));
            if (f < rangeMin || f > rangeMax)
                continue;
            if (IsTooClose(f, minGap))
                continue;

            float d = FloatAbs(f - target);
            if (best == -1 || d < bestDist)
            {
                best = i;
                bestDist = d;
            }
        }

        if (best == -1)
            return 0;

        // 导航主路线检查：绕路距离不能超过允许值（走回头路/死胡同/分支远路会被过滤掉）
        // 绕路距离在 BuildNavAnalysis 里已经算好缓存在 g_aAreaDetour 里
        if (routeSlackMul > 0.0 && g_fMainRouteSlack >= 0.0)
        {
            float slack = g_fMainRouteSlack * routeSlackMul;
            float detour = view_as<float>(g_aAreaDetour.Get(best));
            if (detour > slack)
            {
                g_aUsed.Set(best, g_aUsed.Get(best) | 2);
                continue;
            }
        }

        // 选过的区域不再回头，即使取点失败也换下一个
        g_aUsed.Set(best, g_aUsed.Get(best) | 1);

        float spot[3];
        if (!FindSpawnSpot(best, spot))
            continue;

        int item = SpawnItemEntity(type, spot);
        if (item <= 0)
            continue;

        g_fLastFlow = view_as<float>(g_aAreaFlow.Get(best));
        g_aChosenPos.PushArray(spot, 3);
        return item;
    }
}

// 清理“本轮主路线检查没通过”的临时标记，放宽主路线限制后再用
void ClearRouteSkips()
{
    if (g_aUsed == null)
        return;

    for (int i = 0; i < g_aUsed.Length; i++)
    {
        int v = g_aUsed.Get(i);
        if ((v & 2) != 0)
            g_aUsed.Set(i, v & ~2);
    }
}

bool IsTooClose(float f, float minGap)
{
    if (minGap <= 0.0)
        return false;

    for (int i = 0; i < g_iChosenCount; i++)
    {
        if (FloatAbs(f - g_fChosenFlows[i]) < minGap)
            return true;
    }
    return false;
}

// 收集本图所有门/旋转门的禁区（参考 AnneHappy ItemTracking 的 PF_CollectDoorClearances）：
// 以门轴为圆心、门包围盒 XY 对角线 + 100 为半径，覆盖门开/关两种摆动方向，
// 高度范围是门包围盒上下各扩 16。
void CollectDoorClearances()
{
    g_aDoorZones.Clear();

    static const char classes[][] = {
        "prop_door_rotating",
        "prop_door_rotating_checkpoint",
        "func_door",
        "func_door_rotating"
    };

    for (int kind = 0; kind < sizeof(classes); kind++)
    {
        int entity = -1;
        while ((entity = FindEntityByClassname(entity, classes[kind])) != -1)
        {
            if (entity <= MaxClients || !IsValidEntity(entity))
                continue;

            float origin[3], mins[3], maxs[3];
            if (!HasEntProp(entity, Prop_Data, "m_vecAbsOrigin"))
                continue;
            GetEntPropVector(entity, Prop_Data, "m_vecAbsOrigin", origin);

            bool haveBounds = false;
            if (HasEntProp(entity, Prop_Send, "m_vecMins") && HasEntProp(entity, Prop_Send, "m_vecMaxs"))
            {
                GetEntPropVector(entity, Prop_Send, "m_vecMins", mins);
                GetEntPropVector(entity, Prop_Send, "m_vecMaxs", maxs);
                haveBounds = true;
            }
            else if (HasEntProp(entity, Prop_Data, "m_vecMins") && HasEntProp(entity, Prop_Data, "m_vecMaxs"))
            {
                GetEntPropVector(entity, Prop_Data, "m_vecMins", mins);
                GetEntPropVector(entity, Prop_Data, "m_vecMaxs", maxs);
                haveBounds = true;
            }
            if (!haveBounds)
                continue;

            float x = FloatAbs(mins[0]) > FloatAbs(maxs[0]) ? FloatAbs(mins[0]) : FloatAbs(maxs[0]);
            float y = FloatAbs(mins[1]) > FloatAbs(maxs[1]) ? FloatAbs(mins[1]) : FloatAbs(maxs[1]);
            float radius = SquareRoot(x * x + y * y) + 100.0;

            float zone[5];
            zone[0] = origin[0];
            zone[1] = origin[1];
            zone[2] = origin[2] + mins[2] - 16.0;
            zone[3] = origin[2] + maxs[2] + 16.0;
            zone[4] = radius * radius;
            g_aDoorZones.PushArray(zone, 5);
        }
    }
}

bool IsNearDoor(const float point[3])
{
    float zone[5];
    for (int i = 0; i < g_aDoorZones.Length; i++)
    {
        g_aDoorZones.GetArray(i, zone, 5);
        if (point[2] < zone[2] || point[2] > zone[3])
            continue;

        float dx = point[0] - zone[0];
        float dy = point[1] - zone[1];
        if (dx * dx + dy * dy <= zone[4])
            return true;
    }
    return false;
}

// 和已保留 / 已刷出的药距离不能太近（参考 ItemTracking 的 PF_NearExistingPill，128 单位）
bool IsNearChosenPos(const float pos[3])
{
    float other[3];
    float minDistSq = MIN_ITEM_DISTANCE * MIN_ITEM_DISTANCE;
    for (int i = 0; i < g_aChosenPos.Length; i++)
    {
        g_aChosenPos.GetArray(i, other, 3);
        float dx = pos[0] - other[0];
        float dy = pos[1] - other[1];
        float dz = pos[2] - other[2];
        if (dx * dx + dy * dy + dz * dz < minDistSq)
            return true;
    }
    return false;
}

// 在指定导航区里随机取一个可行走点并用物理检测验证（不能悬空、不能卡在墙/道具里、不能落错层）
bool FindSpawnSpot(int idx, float pos[3])
{
    Address area = L4D_GetNavAreaByID(g_aAreaId.Get(idx));
    if (area == Address_Null)
        return false;

    // 先用参考 ItemTracking 的宽松校验（地面属于选中导航区 + 避门 + 小包围盒净空）
    if (g_bHasFindRandomSpotNative)
    {
        for (int attempt = 0; attempt < 12; attempt++)
        {
            float spot[3];
            L4D_FindRandomSpot(area, spot);
            if (ValidateSpawnSpotRelaxed(idx, spot, pos) && !IsNearChosenPos(pos))
                return true;
        }
    }
    if (g_bHasNavCenterNative)
    {
        float center[3];
        L4D_GetNavAreaCenter(area, center);
        if (ValidateSpawnSpotRelaxed(idx, center, pos) && !IsNearChosenPos(pos))
            return true;
    }

    // 宽松校验仍失败时再试严格校验（坡度 + 完整生还者净空）
    if (g_bHasFindRandomSpotNative)
    {
        for (int attempt = 0; attempt < 8; attempt++)
        {
            float spot[3];
            L4D_FindRandomSpot(area, spot);
            if (ValidateSpawnSpot(idx, spot, pos) && !IsNearChosenPos(pos))
                return true;
        }
    }
    if (g_bHasNavCenterNative)
    {
        float center[3];
        L4D_GetNavAreaCenter(area, center);
        if (ValidateSpawnSpot(idx, center, pos) && !IsNearChosenPos(pos))
            return true;
    }

    return false;
}

// 宽松落脚点校验（参考 ItemTracking PF_FindRouteSpawnSpot）：
// 向下射线找到地面 + 避开门口 + 最近导航区必须就是选中的逃生主路线区 + 小包围盒不卡墙
bool ValidateSpawnSpotRelaxed(int idx, const float cand[3], float out[3])
{
    if (cand[0] == 0.0 && cand[1] == 0.0 && cand[2] == 0.0)
        return false;

    float from[3], to[3];
    from[0] = cand[0];
    from[1] = cand[1];
    from[2] = cand[2] + 16.0;
    to[0] = cand[0];
    to[1] = cand[1];
    to[2] = cand[2] - 80.0;

    Handle tr = TR_TraceRayFilterEx(from, to, MASK_PLAYERSOLID, RayType_EndPoint, TraceFilter_WorldAndProps);
    bool hit = TR_DidHit(tr);
    bool startSolid = TR_StartSolid(tr);
    float hitPos[3];
    float normal[3];
    if (hit)
    {
        TR_GetEndPosition(hitPos, tr);
        TR_GetPlaneNormal(tr, normal);
    }
    CloseHandle(tr);

    if (!hit || startSolid)
        return false;
    if (normal[2] < 0.5)
        return false;
    if (FloatAbs(hitPos[2] - cand[2]) > 80.0)
        return false;
    if (TR_PointOutsideWorld(hitPos))
        return false;
    if (IsNearDoor(hitPos))
        return false;

    Address nearArea = L4D_GetNearestNavArea(hitPos, 80.0, true, false, true, 2);
    if (nearArea == Address_Null)
        return false;
    if (L4D_GetNavAreaID(nearArea) != g_aAreaId.Get(idx))
        return false;

    float hullPos[3];
    hullPos[0] = hitPos[0];
    hullPos[1] = hitPos[1];
    hullPos[2] = hitPos[2] + 2.0;
    float mins[3] = { -8.0, -8.0, 0.0 };
    float maxs[3] = { 8.0, 8.0, 24.0 };
    Handle htr = TR_TraceHullFilterEx(hullPos, hullPos, mins, maxs, MASK_PLAYERSOLID, TraceFilter_WorldAndProps);
    bool blocked = TR_DidHit(htr) || TR_StartSolid(htr);
    CloseHandle(htr);
    if (blocked)
        return false;

    out[0] = hitPos[0];
    out[1] = hitPos[1];
    out[2] = hitPos[2];
    return true;
}

public bool TraceFilter_WorldAndProps(int entity, int contentsMask)
{
    // 只忽略玩家自己，世界（0）和道具/墙体都参与碰撞
    return (entity == 0 || entity > MaxClients);
}

bool ValidateSpawnSpot(int idx, const float cand[3], float out[3])
{
    if (cand[0] == 0.0 && cand[1] == 0.0 && cand[2] == 0.0)
        return false;

    // 1. 从候选点往下打射线找地面：必须有可行走地面，坡度不能太陡
    float from[3], to[3];
    from[0] = cand[0];
    from[1] = cand[1];
    from[2] = cand[2] + 16.0;
    to[0] = cand[0];
    to[1] = cand[1];
    to[2] = cand[2] - 128.0;

    Handle tr = TR_TraceRayFilterEx(from, to, MASK_PLAYERSOLID, RayType_EndPoint, TraceFilter_WorldAndProps);
    bool hit = TR_DidHit(tr);
    bool startSolid = TR_StartSolid(tr);
    float hitPos[3];
    float normal[3];
    if (hit)
    {
        TR_GetEndPosition(hitPos, tr);
        TR_GetPlaneNormal(tr, normal);
    }
    CloseHandle(tr);

    if (!hit || startSolid)
        return false;
    if (normal[2] < 0.7)
        return false;
    if (FloatAbs(hitPos[2] - cand[2]) > 64.0)
        return false;
    if (TR_PointOutsideWorld(hitPos))
        return false;

    // 2. 门口/旋转门摆动范围里不放
    if (IsNearDoor(hitPos))
        return false;

    // 3. 落点脚下必须就是选中的导航区，不能是别的层（比如屋顶/地板下面）
    //    L4D2Direct_GetTerrorNavArea 和 L4D_GetNearestNavArea(80, checkGround=true, team=2) 双重确认
    float areaPos[3];
    areaPos[0] = hitPos[0];
    areaPos[1] = hitPos[1];
    areaPos[2] = hitPos[2] + 4.0;
    Address groundArea = L4D2Direct_GetTerrorNavArea(areaPos, 128.0);
    if (groundArea == Address_Null)
        return false;
    if (L4D_GetNavAreaID(groundArea) != g_aAreaId.Get(idx))
        return false;

    Address nearArea = L4D_GetNearestNavArea(hitPos, 80.0, true, false, true, 2);
    if (nearArea == Address_Null)
        return false;
    if (L4D_GetNavAreaID(nearArea) != g_aAreaId.Get(idx))
        return false;

    // 4. 生还者站立空间（约 32x32x72）不能被墙、道具、低矮天花板卡住
    float hullPos[3];
    hullPos[0] = hitPos[0];
    hullPos[1] = hitPos[1];
    hullPos[2] = hitPos[2] + 2.0;
    float mins[3] = { -16.0, -16.0, 0.0 };
    float maxs[3] = { 16.0, 16.0, 72.0 };

    Handle htr = TR_TraceHullFilterEx(hullPos, hullPos, mins, maxs, MASK_PLAYERSOLID, TraceFilter_WorldAndProps);
    bool blocked = TR_DidHit(htr) || TR_StartSolid(htr);
    CloseHandle(htr);
    if (blocked)
        return false;

    out[0] = hitPos[0];
    out[1] = hitPos[1];
    out[2] = hitPos[2];
    return true;
}

void GetMedClassname(int type, char[] cls, int maxlen)
{
    switch (type)
    {
        case 1:
            strcopy(cls, maxlen, "weapon_pain_pills");
        case 2:
            strcopy(cls, maxlen, "weapon_adrenaline");
        default:
            strcopy(cls, maxlen, "weapon_first_aid_kit");
    }
}

// 地图自带药的生成点类名（具体药品的 spawn 实体）
void GetMedSpawnerClassname(int type, char[] cls, int maxlen)
{
    switch (type)
    {
        case 1:
            strcopy(cls, maxlen, "weapon_pain_pills_spawn");
        case 2:
            strcopy(cls, maxlen, "weapon_adrenaline_spawn");
        default:
            strcopy(cls, maxlen, "weapon_first_aid_kit_spawn");
    }
}

// 地图自带药在 weapon_spawn / weapon_item_spawn 里的 m_weaponID
int GetMedWeaponID(int type)
{
    switch (type)
    {
        case 1:
            return 15;  // WEPID_PAIN_PILLS
        case 2:
            return 23;  // WEPID_ADRENALINE
        default:
            return 12;  // WEPID_FIRST_AID_KIT
    }
}

void GetMedModel(int type, char[] model, int maxlen)
{
    switch (type)
    {
        case 1:
            strcopy(model, maxlen, MODEL_PILLS);
        case 2:
            strcopy(model, maxlen, MODEL_ADRENALINE);
        default:
            strcopy(model, maxlen, MODEL_MEDKIT);
    }
}

int SpawnItemEntity(int type, const float pos[3])
{
    char classname[32];
    char model[64];
    GetMedClassname(type, classname, sizeof(classname));
    GetMedModel(type, model, sizeof(model));

    int ent = CreateEntityByName(classname);
    if (ent <= 0 || !IsValidEntity(ent))
        return -1;

    DispatchSpawn(ent);
    ActivateEntity(ent);
    SetEntityModel(ent, model);

    float spawnPos[3];
    spawnPos[0] = pos[0];
    spawnPos[1] = pos[1];
    spawnPos[2] = pos[2] + 4.0;

    // 立正：俯仰/翻滚归零、朝向正前方，并固定不动，避免东倒西歪或滚动
    float spawnAng[3] = { 0.0, 0.0, 0.0 };
    TeleportEntity(ent, spawnPos, spawnAng, NULL_VECTOR);
    SetEntityMoveType(ent, MOVETYPE_NONE);

    g_aSpawned.Push(ent);
    return ent;
}

void ClearSpawnedItems()
{
    if (g_aSpawned == null)
        return;

    for (int i = 0; i < g_aSpawned.Length; i++)
    {
        int ent = g_aSpawned.Get(i);
        if (ent <= 0 || !IsValidEntity(ent))
            continue;

        // 先确认这个实体还是药品：回合/地图重载后实体索引可能被回收给别的实体
        // （比如 instanced_scripted_scene 没有 m_hOwnerEntity，先读属性会抛异常中断整个刷药流程）
        char cls[32];
        if (!GetEntityClassname(ent, cls, sizeof(cls)))
            continue;

        if (!StrEqual(cls, "weapon_first_aid_kit")
            && !StrEqual(cls, "weapon_pain_pills")
            && !StrEqual(cls, "weapon_adrenaline"))
        {
            continue;
        }

        // 已经被玩家捡走拿在手上的不杀（重刷时不应该没收玩家身上的药）
        if (HasEntProp(ent, Prop_Send, "m_hOwnerEntity")
            && GetEntPropEnt(ent, Prop_Send, "m_hOwnerEntity") != -1)
        {
            continue;
        }

        AcceptEntityInput(ent, "Kill");
    }

    g_aSpawned.Clear();
}