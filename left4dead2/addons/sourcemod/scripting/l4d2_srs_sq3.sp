/**************************************************************************
 *                                                                        *
 *                L4D2 Statistaic and Ranking System (SRS) 		     	  *
 *                            Author: pan0s                               *
 *                          Version: v2.5(LTS)                            *
 *                                                                        *
 **************************************************************************/

 /*
if(g_players[Client].fScore[SRS_TYPE_DB] > 10000.0)
{
	SetUserFlagBits(Client, ADMFLAG_GENERIC);
}									Update LOG
====================================================================================================
v2.5 (17 March 2022)
	-Fixed page bugs.

v2.4 (17 March 2022)
	-Using [--] instead of N/A country name tag

v2.3 (15 March 2022)
	-Fixed SRS Panel pressing 0 can not close.
	
v2.2 (8 March 2022)
	-Fixed cheat command
	
v2.1 (23 June 2021)
	-Initial project
====================================================================================================
*/

#include <sdktools>
#include <sourcemod>
#include <adminmenu>
#include <sdkhooks>
#include <pan0s>

// pan0s 与 srs_cv 均定义 TEAM_INFECTED；由 srs_cv 统一定义，避免重复宏警告。
#if defined TEAM_INFECTED
	#undef TEAM_INFECTED
#endif
#include <srs_cv>

#define PLUGIN_VERSION 	"2.6"
#define DATABASE_DEFAULT	"storage-local"    // 默认 SourceMod 内置 SQLite；可用 cvar srs_database 换成独立库


// #define EFFECT_BALL				"electrical_arc_01_cp0" // Combo Level Up effect
// #define EFFECT_ELECTRON			"electrical_arc_01_system" // Combo Level Up effect
#define EFFECT_BALL				"mini_fireworks" // Combo Level Up effect
#define EFFECT_ELECTRON			"achieved" // Combo Level Up effect
#define COMBO_LEVEL_SOUND		"./level/bell_impact.wav" // Combo Level Up Sound
#define JOIN_SOUND				"./ambient/tones/elev1.wav"

#define CVAR_FLAGS FCVAR_NOTIFY
#pragma tabsize 0

Handle g_hFowards[2];
Handle g_tUpdateInterval;

// SRS core entity
int g_iSRSs[MAXPLAYERS + 1][SRS_TYPE_SIZE][SRS_CODE_SIZE];
Player g_players[MAXPLAYERS + 1];

int g_iTop10SRSs[11][SRS_TYPE_SIZE][SRS_CODE_SIZE];
Player g_pTop10[11];

// Golbal MVP list
int g_iClients[MAXPLAYERS + 1];
float g_fScores[MAXPLAYERS + 1];

//Panel
ConVar g_hCvar_panel_refresh_time;

ConVar g_hCvar_scores[SRS_CODE_SIZE];
// Combo
ConVar g_hCvar_combo_time, g_hCvar_combo_time_min, g_hCvar_combo_time_decrease, g_hCvar_combo_level, g_hCvar_combo_level_multiply_score;
ConVar g_hCvar_difficulties[sizeof(g_sDifficulties)];
ConVar g_hCvar_gamemodes[sizeof(g_sGamemodes)];
ConVar g_hCvar_combo_level_sound_on;
ConVar g_hCvar_combo_level_effect_on;

ConVar g_hCvar_infinite_ammo_on;
ConVar g_hCvar_extra_ci_spawn_time;

ConVar g_hCvar_sound_join;
ConVar g_hCvar_rank_tag;

float g_iCISpawnTime;

bool g_bReady; // Check it is ready to spawn CI
bool g_bTag; // used for handle printing change name message

// current game setting variables
ConVar g_hCvar_refresh_game_settings_time;
ConVar g_hCvar_frame_move_time;
float g_iRefreshTime; // To store next remaining refresh time.
GameSetting g_gameSetting;
ConVar g_cvDifficulty; // To store current difficulty ConVar
ConVar g_cvGamemode;  // To store current gamemode ConVar
// Database variables
Database g_db;
int g_iLoadRetries[MAXPLAYERS + 1];

// 进服读库节流：连接/进服瞬间不查库，延迟 SRS_JOIN_LOAD_DELAY 秒再读。
// 进服那一两秒服务器正在做资源与网络同步，此时再去打一条重查询最容易让全体玩家掉帧。
#define SRS_JOIN_LOAD_DELAY 1.5
Handle g_tLoadDelay[MAXPLAYERS + 1];

// ======================================================================
// 存档队列（关键：不允许同一帧向数据库提交多条 UPDATE）
// ----------------------------------------------------------------------
// 一局里会发生：回合开始全员存档、map 命令全员存档、换图结算、玩家退出……
// 如果这些动作都在同一帧发出 N 条 109 列的 UPDATE，SQLite 写线程会被打满，
// 同库的其它插件一旦做同步查询就会卡在文件锁上，随后整个服务器一起卡。
// 这里统一改成排队：每 srs_save_tick 秒最多落一条，峰值写压力从 "N 条/帧" 变成 "2 条/秒"。
// ======================================================================
#define SRS_MAX_SQL			6144	// 单条存档 SQL 最大长度（109 列 UPDATE 实测约 3.2KB）
ConVar g_hCvar_save_tick;

ArrayList g_aSaveQueue;							// 已离线玩家：SQL 已生成，排队等待执行
bool g_bSaveQueued[MAXPLAYERS + 1];				// 在线玩家：只排队，执行时再生成 SQL（自动去重）
Handle g_tSavePump;								// 队列消化定时器

// 数据库连接失败后的重试
int g_iDBRetryCount;
#define SRS_DB_RETRY_MAX	6
#define SRS_DB_RETRY_DELAY	15.0

// 日志开关（默认关：每次存档都写日志会持续拖慢磁盘）
ConVar g_hCvar_debug_log;

// 分数换权限开关（默认关，避免把权限发给普通玩家 / 误清掉管理员原有权限）
ConVar g_hCvar_score_admin;
ConVar g_hCvar_score_admin_score;

// 记录"本插件真正追加给某个玩家的权限位"。
// 回收时只摘这几位，绝不碰玩家自己的管理员权限（否则等于帮人降权）。
int g_iGrantedAdmin[MAXPLAYERS + 1];
bool g_bIsBot[MAXPLAYERS + 1];

ConVar g_hCvar_database;

// 排行榜按需加载的等待重试
int g_iTop10OpenRetry[MAXPLAYERS + 1];

ConVar g_hCvar_command_white_list;


int g_iHumanNo;
bool g_bTop10Loaded;   // 排行榜按需加载：整个会话只查一次库
bool g_bTop10Loading;  // 已有一条 TOP10 查询在飞，避免多人同时点排行榜时并发打库

// map 命令（投票新战役/手动换战役）标志：此场景要求"先落库再读取"，不走内存认领
bool g_bHardMapChange;
bool g_bMapChanging;

// 延迟保存：断开时不立即写库，数据留内存标记 pending；
// 重连同 steamId 认领沿用（零读写），超时/换图完成后未认领的才结算写库
bool g_bPendingSave[MAXPLAYERS + 1];
Handle g_tPendingSave[MAXPLAYERS + 1];

public Plugin Info =
{
	name = "L4D2 Statistaic And Ranking System",
	description = "Record almost all l4d2 game data, and use them to make a SRS.",
	author = "pan0s",
	version = PLUGIN_VERSION,
	url = ""
};

public void OnPluginStart()
{
	LoadTranslations("l4d2_srs.phrases");
	LoadTranslations("l4d2_weapons.phrases");
	LoadTranslations("l4d2_tags.phrases");

	//RegAdminCmd("sm_score", HandleCmdScore, ADMFLAG_ROOT);
	//RegAdminCmd("sm_rebuildsrs", HandleCmdRebuildSRS, ADMFLAG_ROOT);
	//RegAdminCmd("sm_updatesrs", HandleCmdUpdateSRS, ADMFLAG_ROOT);
	//RegAdminCmd("sm_t2", HandleCmdT2, ADMFLAG_ROOT);
	RegConsoleCmd("sm_rpg", HandleCmdSRS);
	RegConsoleCmd("sm_rank", HandleCmdSRS);
	RegConsoleCmd("sm_top10", HandleCmdTop10);
	RegConsoleCmd("sm_top", HandleCmdTop10);

	// 监听 map 命令：投票新战役/手动换战役时先全员落库（保存后再读取）
	AddCommandListener(CmdListener_Map, "map");

	// 管理员指令：立即全员存档
	RegAdminCmd("sm_srsave", HandleCmdSaveAll, ADMFLAG_GENERIC, "立即将所有在线玩家数据保存到数据库");

	// Command White list
	g_hCvar_command_white_list = CreateConVar("srs_command_white_list", "sm_top,sm_ji,sm_top10,sm_ivoteblock,sm_menu,sm_ivote,sm_ihud,sm_csm,sm_lightmenu,sm_hat,sm_hats,sm_shop,sm_admin,sm_team,sm_teams,sm_buy,sm_market,sm_item,sm_items,sm_usepoint,sm_usepoints,sm_buy_confirm,sm_kill,sm_suicide", "Add your server commands that open a menu/panel to here so that the panel will not block menu.\nUse ',' to split commands.", CVAR_FLAGS);

	// Combo ConVar
	g_hCvar_combo_level_sound_on = CreateConVar("srs_combo_level_sound_on", "0", "Combo Level Up sound.\n0=OFF, 1=ON", CVAR_FLAGS);
	g_hCvar_combo_level_effect_on = CreateConVar("srs_combo_level_effect_on", "0", "Combo Level Up effect.\n0=OFF, 1=ON", CVAR_FLAGS);
	g_hCvar_combo_time = CreateConVar("srs_combo_time", "2.0", "0=off\nCombo time", CVAR_FLAGS);
	g_hCvar_combo_time_min = CreateConVar("srs_combo_time_min", "2.5", "Minimun combo time after decreasing by combo level", CVAR_FLAGS);
	g_hCvar_combo_time_decrease = CreateConVar("srs_combo_time_decrease", "0.4", "How many seconds to decrease for each level?", CVAR_FLAGS);
	g_hCvar_combo_level = CreateConVar("srs_combo_level", "5", "How many Combo for each level?", CVAR_FLAGS);
	g_hCvar_combo_level_multiply_score = CreateConVar("srs_combo_level_multiply_score", "1.05", "How many value for each level to multiply the score?", CVAR_FLAGS);

	// 面板刷新间隔（秒）：面板每刷新一次就是一次 20 行字符串拼装 + 一次网络发送。
	// 原默认 0.1 表示每秒重建 10 次，开面板的玩家一多就是持续刷屏级别的开销，这里降到 1.0。
	g_hCvar_panel_refresh_time = CreateConVar("srs_combo_level_refresh_time", "1.0", "How many second for each refreshing the panel data?", CVAR_FLAGS, true, 0.2, true, 10.0);

	g_hCvar_sound_join = CreateConVar("srs_sound_join", "1", "Join sound?\n0=Off, 1=On", CVAR_FLAGS);
	CreateConVar("srs_country_tag", "0", "Add [--] country tag before the name?\n0=Off, 1=On", CVAR_FLAGS);
	g_hCvar_rank_tag = CreateConVar("srs_rank_tag", "0", "Add [Rank.X] tag before the name?\n0=Off, 1=On", CVAR_FLAGS);

	// ---- 本版新增：数据库 / 存档节流 ----
	// 存档队列的消化速度：每 N 秒最多向数据库提交 1 条 UPDATE。
	// 0.2 更跟手，1.0 更省磁盘；SQLite 单文件库建议 0.4~0.6。
	g_hCvar_save_tick = CreateConVar("srs_save_tick", "0.4", "Seconds between two queued DB saves.\nLower = more frequent writes, higher = gentler on disk.", CVAR_FLAGS, true, 0.1, true, 5.0);
	// 存档/读库的详细日志，默认关（每写一次库就写一行日志会一直拖磁盘）
	g_hCvar_debug_log = CreateConVar("srs_debug_log", "0", "Print verbose DB log (save/load).\n0=Off, 1=On", CVAR_FLAGS, true, 0.0, true, 1.0);
	// 分数换权限：0=完全关闭（默认）；1=只追加 ADMFLAG_GENERIC；2=追加 ADMFLAG_ROOT（危险）
	// 注意：原来无条件 SetUserFlagBits(ADMFLAG_ROOT) 等于把服务器管理权送给任何刷分玩家，
	// 而且分数不够时还会把玩家原有的管理员权限覆盖掉，这里改成可选 + 只追加不覆盖。
	g_hCvar_score_admin = CreateConVar("srs_score_admin", "0", "Grant admin flags by score > srs_score_admin_score.\n0=Off, 1=ADMFLAG_GENERIC, 2=ADMFLAG_ROOT (dangerous)", CVAR_FLAGS, true, 0.0, true, 2.0);
	g_hCvar_score_admin_score = CreateConVar("srs_score_admin_score", "10000.0", "Score threshold for srs_score_admin.", CVAR_FLAGS);
	// 数据库名：默认 storage-local（与其它插件共用 local.sq3）。改成自己独立的库能彻底躲开文件锁竞争。
	// 用独立库需要在 addons/sourcemod/configs/databases.cfg 里加一段 "srs" 配置。
	g_hCvar_database = CreateConVar("srs_database", DATABASE_DEFAULT, "Database config name (databases.cfg).\nUse a dedicated sqlite entry to avoid lock contention with other plugins.", CVAR_FLAGS);

	// 这两个 cvar 一改值，就要对在线玩家立即生效（开启=给、关闭=收、ROOT→GENERIC=换）
	HookConVarChange(g_hCvar_score_admin,       OnScoreAdminCvarChanged);
	HookConVarChange(g_hCvar_score_admin_score, OnScoreAdminCvarChanged);

	g_hCvar_difficulties[0] = CreateConVar("srs_difficulty_easy", "0.5", "How many score multiply/divide in easy difficulty?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_difficulties[1] = CreateConVar("srs_difficulty_normal", "1.0", "How many score multiply/divide in normal difficulty?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_difficulties[2] = CreateConVar("srs_difficulty_hard", "1.0", "How many score multiply/divide in hard difficulty?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_difficulties[3] = CreateConVar("srs_difficulty_impossible", "1.0", "How many score multiply/divide in impossible difficulty?\n1.0=No Multiply/Divide", CVAR_FLAGS);

	g_hCvar_gamemodes[0] = CreateConVar("srs_gamemode_survival", "1.0", "How many score multiply/divide in survival gamemod?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_gamemodes[1] = CreateConVar("srs_gamemode_coop", "1.0", "How many score multiply/divide in coop gamemod?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_gamemodes[2] = CreateConVar("srs_gamemode_scavenge", "1.0", "How many score multiply/divide in scavenge gamemod?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_gamemodes[3] = CreateConVar("srs_gamemode_realism", "1.0", "How many score multiply/divide in realism gamemod?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_gamemodes[4] = CreateConVar("srs_gamemode_versus", "1.0", "How many score multiply/divide in versus gamemod?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_gamemodes[5] = CreateConVar("srs_gamemode_teamscavenge", "1.0", "How many score multiply/divide in teamscavenge gamemod?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_gamemodes[6] = CreateConVar("srs_gamemode_teamversus", "1.0", "How many score multiply/divide in teamversus gamemod?\n1.0=No Multiply/Divide", CVAR_FLAGS);

	g_hCvar_refresh_game_settings_time = CreateConVar("srs_refresh_game_settings_time", "5.0", "How many seconds for refreshing game settings once?", CVAR_FLAGS);

	g_hCvar_frame_move_time = CreateConVar("srs_frame_move_time", "0.1", "How many seconds for frame move once? (Affect all timer)", CVAR_FLAGS);

	g_hCvar_infinite_ammo_on = CreateConVar("srs_infinite_ammo_on", "0", "Infinite ammo?\n0=OFF, 1=ON but not M60/GL, 2=ON", CVAR_FLAGS, true, 0.0, true, 2.0);
	g_hCvar_extra_ci_spawn_time = CreateConVar("srs_extra_ci_spawn_time", "60.0", "Extra common intected spawn time.\n-1=OFF,0=Depends on amount of players (60 - (survivors*3), min=30.0)", CVAR_FLAGS);

	g_hCvar_scores[SRS_S_K_CI] = CreateConVar("srs_s_k_ci_score", "0.5", "How many score for killing a common infected? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_SK] = CreateConVar("srs_s_k_sk_score", "2.8", "How many score for killing a Smoker? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_B] = CreateConVar("srs_s_k_b_score", "1.8", "How many score for killing a Boomer? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_H] = CreateConVar("srs_s_k_h_score", "2.8", "How many score for killing a Hunter? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_ST] = CreateConVar("srs_s_k_st_score", "1.8", "How many score for killing a Spitter? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_J] = CreateConVar("srs_s_k_j_score", "2.8", "How many score for killing a Jockey? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_C] = CreateConVar("srs_s_k_c_score", "2.8", "How many score for killing a Changer? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_W] = CreateConVar("srs_s_k_w_score", "5.0", "How many score for killing a Witch? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_T] = CreateConVar("srs_s_k_t_score", "5.0", "How many score for killing a Tank? (Survivor)", CVAR_FLAGS);

	g_hCvar_scores[SRS_S_K_CI_HS] = CreateConVar("srs_s_k_ci_hs_score", "0.5", "How many score for killing a common infected by headshot? (Survivor)", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_SK_HS] = CreateConVar("srs_s_k_sk_hs_score", "2.8", "How many score for killing a Smoker? (Survivor) by headshot", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_B_HS] = CreateConVar("srs_s_k_b_hs_score", "1.8", "How many score for killing a Boomer? (Survivor) by headshot", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_H_HS] = CreateConVar("srs_s_k_h_hs_score", "2.8", "How many score for killing a Hunter? (Survivor) by headshot", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_ST_HS] = CreateConVar("srs_s_k_st_hs_score", "1.8", "How many score for killing a Spitter? (Survivor) by headshot", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_J_HS] = CreateConVar("srs_s_k_j_hs_score", "2.8", "How many score for killing a Jockey? (Survivor) by headshot", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_C_HS] = CreateConVar("srs_s_k_c_hs_score", "2.8", "How many score for killing a Changer? (Survivor) by headshot", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_W_HS] = CreateConVar("srs_s_k_w_hs_score", "5.0", "How many score for killing a Witch? (Survivor) by headshot", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_T_HS] = CreateConVar("srs_s_k_t_hs_score", "5.0", "How many score for killing a Tank? (Survivor) by headshot", CVAR_FLAGS);

	g_hCvar_scores[SRS_S_K_W_OS] = CreateConVar("srs_s_k_w_os_score", "5.0", "How many score for killing a Witch in one shot? (Survivor)", CVAR_FLAGS);

	g_hCvar_scores[SRS_S_K_SMG] = CreateConVar("srs_s_k_smg", "1.2", "How many score multiply/divide for killing a ci/si by smg?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_SILENCED] = CreateConVar("srs_s_k_silenced", "1.2", "How many score multiply/divide for killing a ci/si by SMG silenced?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_MP5] = CreateConVar("srs_s_k_mp5", "1.2", "How many score multiply/divide for killing a ci/si by mp5?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_M16] = CreateConVar("srs_s_k_m16", "1.0", "How many score multiply/divide for killing a ci/si by m16?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_DESERT] = CreateConVar("srs_s_k_desert", "1.0", "How many score multiply/divide for killing a ci/si by Desert?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_AK47] = CreateConVar("srs_s_k_ak47", "1.2", "How many score multiply/divide for killing a ci/si by ak47?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_SG552] = CreateConVar("srs_s_k_sg552", "1.2", "How many score multiply/divide for killing a ci/si by Sg552?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_M60] = CreateConVar("srs_s_k_m60", "1.0", "How many score multiply/divide for killing a ci/si by m60?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_HUNTING] = CreateConVar("srs_s_k_hunting", "1.0", "How many score multiply/divide for killing a ci/si by Hunting?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_MILITARY] = CreateConVar("srs_s_k_military", "1.0", "How many score multiply/divide for killing a ci/si by Military?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_SCOUT] = CreateConVar("srs_s_k_scout", "1.0", "How many score multiply/divide for killing a ci/si by Scout?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_AWP] = CreateConVar("srs_s_k_awp", "1.0", "How many score multiply/divide for killing a ci/si by Awp?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_PUMP] = CreateConVar("srs_s_k_pump", "1.2", "How many score multiply/divide for killing a ci/si by pump?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_CHROME] = CreateConVar("srs_s_k_chrome", "1.2", "How many score multiply/divide for killing a ci/si by chrome?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_AUTO] = CreateConVar("srs_s_k_auto", "1.0", "How many score multiply/divide for killing a ci/si by auto?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_SPAS] = CreateConVar("srs_s_k_spas", "1.0", "How many score multiply/divide for killing a ci/si by spas?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_PISTOL] = CreateConVar("srs_s_k_pistol", "1.2", "How many score multiply/divide for killing a ci/si by pistol?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_MAGNUM] = CreateConVar("srs_s_k_magnum", "1.2", "How many score multiply/divide for killing a ci/si by magnum?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_GL] = CreateConVar("srs_s_k_gl", "0.5", "How many score multiply/divide for killing a ci/si by Grenade Launcher?\n1.0=No Multiply/Divide", CVAR_FLAGS);

	g_hCvar_scores[SRS_S_K_KATANA] = CreateConVar("srs_s_k_katana", "1.0", "How many score multiply/divide for killing a ci/si by katana?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_AXE] = CreateConVar("srs_s_k_axe", "1.0", "How many score multiply/divide for killing a ci/si by AXE?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_MACHATE] = CreateConVar("srs_s_k_machate", "1.0", "How many score multiply/divide for killing a ci/si by machate?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_KNIFE] = CreateConVar("srs_s_k_knife", "1.0", "How many score multiply/divide for killing a ci/si by knife?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_SAW] = CreateConVar("srs_s_k_saw", "1.0", "How many score multiply/divide for killing a ci/si by saw?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_PITCHFORK] = CreateConVar("srs_s_k_pitchfork", "1.0", "How many score multiply/divide for killing a ci/si by pitchfork?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_SHOVEL] = CreateConVar("srs_s_k_shovel", "1.0", "How many score multiply/divide for killing a ci/si by shovel?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_GOLF] = CreateConVar("srs_s_k_golf", "1.0", "How many score multiply/divide for killing a ci/si by golf?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_GUITAR] = CreateConVar("srs_s_k_guitar", "1.0", "How many score multiply/divide for killing a ci/si by guitar?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_TONFA] = CreateConVar("srs_s_k_tonfa", "1.0", "How many score multiply/divide for killing a ci/si by tonfa?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	// 修复：原 Cvar 名与 srs_s_k_tonfa 重复，CreateConVar 会直接返回已有句柄，导致棒球棍倍率被音叉倍率顶掉
	g_hCvar_scores[SRS_S_K_BASEBALL] = CreateConVar("srs_s_k_baseball", "1.0", "How many score multiply/divide for killing a ci/si by baseballc?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_CRICKET] = CreateConVar("srs_s_k_cricket", "1.0", "How many score multiply/divide for killing a ci/si by cricket?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_PAN] = CreateConVar("srs_s_k_pan", "1.0", "How many score multiply/divide for killing a ci/si by Pan?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_CROWBAR] = CreateConVar("srs_s_k_crowbar", "1.0", "How many score multiply/divide for killing a ci/si by crowbar?\n1.0=No Multiply/Divide", CVAR_FLAGS);

	g_hCvar_scores[SRS_S_K_MOLO] = CreateConVar("srs_s_k_molo", "0.1", "How many score multiply/divide for killing a ci/si by molotov?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_PIPE] = CreateConVar("srs_s_k_pipe", "0.1", "How many score multiply/divide for killing a ci/si by pipe bomb?\n1.0=No Multiply/Divide", CVAR_FLAGS);
	g_hCvar_scores[SRS_S_K_NONE] = CreateConVar("srs_s_k_none", "0.1", "How many score multiply/divide for killing a ci/si by none weapon?\n1.0=No Multiply/Divide", CVAR_FLAGS);

	// 修复：原 Cvar 名与 srs_s_k_pipe 重复（命中率/开枪数的倍率被读成燃烧瓶的 0.1）
	g_hCvar_scores[SRS_S_SHOT] = CreateConVar("srs_s_k_shot", "1.0", "How many score multiply/divide of shot statistic?\n1.0=No Multiply/Divide", CVAR_FLAGS);

	// Survivor Hook
	HookEvent("weapon_fire", Event_WeaponFire);
	HookEvent("infected_hurt", Event_InfectedHurt);
	HookEvent("infected_death", Event_InfectedDeath);
	HookEvent("witch_killed", Event_WitchKilled);
	HookEvent("tank_killed", Event_TankKilled);
	HookEvent("player_incapacitated", Event_PlayerIncapacitated);
	HookEvent("survivor_rescued", Event_SurvivorRescued);
	HookEvent("revive_success", Event_ReviveSuccess);
	HookEvent("defibrillator_used", Event_DefibrillatorUsed);
	HookEvent("award_earned", Event_AwardEarned);
	HookEvent("heal_success", Event_HealSuccess);
	HookEvent("pills_used", Event_PillsUsed);
	HookEvent("adrenaline_used", Event_AdrenalineUsed);

	// Special Infected Hook
	HookEvent("player_now_it", Event_BoomerVomit);
	HookEvent("lunge_pounce", Event_LungePounce);
	HookEvent("tongue_grab", Event_TongueGrab);
	HookEvent("jockey_ride", Event_JockeyRide);
	HookEvent("charger_impact", Event_ChargerImpact);
	HookEvent("charger_pummel_start", Event_ChargerPummel);
	HookEvent("zombie_ignited", Event_SIBurned);

	// Survivor/Special Infected Hook
	HookEvent("player_death", Event_PlayerDeath);
	HookEvent("player_hurt", Event_PlayerHurt);

	// Common Hook
	// HookEvent("map_transition", Event_RoundEnd, EventHookMode_Pre);
	HookEvent("round_end", Event_RoundEnd, EventHookMode_Pre);
	HookEvent("finale_win", Event_RoundEnd, EventHookMode_Pre);
	HookEvent("player_left_start_area", Event_PlayLeftCheckpoint);
	HookEvent("round_start", Event_RoundStart);
	HookEvent("door_open", Event_PlayLeftCheckpoint);

	//Join Hook
	HookEvent("player_changename", Event_PlayerChangename, EventHookMode_Pre);
	HookEvent("player_connect", Event_BlockBroadcast, EventHookMode_Pre);
	HookEvent("player_disconnect", Event_BlockBroadcast, EventHookMode_Pre);
	HookEvent("player_team", Event_PlayerTeam, EventHookMode_Pre);

	HookUserMessage(GetUserMessageId("SayText2"), Hook_SayText2, true);

	//Timers —— 只创建一次；OnMapStart 里判断句柄为空才重建，避免同时跑两条 FrameMove
	g_tUpdateInterval = null;
	g_tUpdateInterval = CreateTimer(g_hCvar_frame_move_time.FloatValue, FrameMove, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);

	// 存档队列容器：必须按字符串长度分配 cell，否则 PushString 会写越界
	g_aSaveQueue = new ArrayList(ByteCountToCells(SRS_MAX_SQL));

	// 先给游戏设置一个安全默认值。
	// mp_gamemode 出现列表外的值（mutation/custom 等）时，原代码会让 g_cvGamemode 一直是 null，
	// 之后 CountScore()/FrameMove 一取 .FloatValue 就抛 Invalid Handle，整段计分逻辑直接中断。
	g_cvGamemode = g_hCvar_gamemodes[1];     // coop
	g_cvDifficulty = g_hCvar_difficulties[1]; // normal
	RefreshGameSetting();

	//Connect to database（数据库名可在 databases.cfg 里换成独立库，避开与其它插件的文件锁竞争）
	char dbName[64];
	g_hCvar_database.GetString(dbName, sizeof(dbName));
	Database.Connect(OnConnectDB, dbName);

	RegWhiteListCmd();

	// nb_update_frequency 是 cvar 而不是命令：原来 SetCommandFlags("nb_update_frequency 0", ...) 实际什么也没做
	ConVar cvNbUpdate = FindConVar("nb_update_frequency");
	if (cvNbUpdate != null)
		cvNbUpdate.Flags = cvNbUpdate.Flags & ~FCVAR_CHEAT;

	//原RPG插件
	RegConsoleCmd("sm_buy",			Menu_RPG);
}


// 原来的实现有两个问题：
// 1) 只在遇到 ',' 时注册，最后一项永远注册不到；
// 2) 用 RegConsoleCmd 去注册别的插件的命令，会直接冲突（日志刷 "command already exists"，且不生效）。
// 改成 AddCommandListener：不抢占命令，只是在这些菜单命令被执行时顺手把 SRS 面板关掉。
public void RegWhiteListCmd()
{
	char cmds[512];
	g_hCvar_command_white_list.GetString(cmds, sizeof(cmds));

	char cmd[32];
	int index = 0;
	for (int i = 0; i <= sizeof(cmds); i++)
	{
		if (cmds[i] == '\0' || cmds[i] == ',')
		{
			if (index > 0)
			{
				cmd[index] = '\0';
				AddCommandListener(Listener_WhiteListCommand, cmd);
				index = 0;
			}
			if (cmds[i] == '\0') break;
			continue;
		}

		// 去掉空格，并且防越界（原代码对超长项会写出 cmd 缓冲区）
		if (cmds[i] == ' ') continue;
		if (index < sizeof(cmd) - 1) cmd[index++] = cmds[i];
	}
}

// 玩家执行菜单类命令时关闭 SRS 面板，免得两个菜单互相顶掉
public Action Listener_WhiteListCommand(int client, const char[] command, int argc)
{
	if (client > 0 && client <= MaxClients && g_players[client].bPanel)
	{
		CloseSRSPanel(g_players[client]);
	}
	return Plugin_Continue;
}

// ====================================================================================================
//					pan0s | Database functions (Async)
// ====================================================================================================
// 表字段总数（不含 TOP10 的名次列）：9 个基础列 + 109 个统计列 + Auto_Open
#define SRS_DB_FIELD_COUNT	(9 + SRS_CODE_SIZE + 1)

public void OnConnectDB(Database db, const char[] error, any data)
{
	if (db == null)
	{
		char dbName[64];
		g_hCvar_database.GetString(dbName, sizeof(dbName));
		LogError("[SRS] Failed to connect database \"%s\": \"%s\" (retry %d/%d in %.0fs)",
			dbName, error, g_iDBRetryCount + 1, SRS_DB_RETRY_MAX, SRS_DB_RETRY_DELAY);
		// 连不上库时不能直接躺平：存档会全部丢，换图/退出就是白玩。
		if (g_iDBRetryCount < SRS_DB_RETRY_MAX)
		{
			g_iDBRetryCount++;
			CreateTimer(SRS_DB_RETRY_DELAY, Timer_ReconnectDB, _, TIMER_FLAG_NO_MAPCHANGE);
		}
		return;
	}

	g_iDBRetryCount = 0;

	// SQL_SetCharset / PRAGMA 是不同驱动的语法，按驱动分别处理，避免每条都报一次错
	char sDriver[16];
	db.Driver.GetIdentifier(sDriver, sizeof(sDriver));
	bool bMySQL  = StrEqual(sDriver, "mysql", false);
	bool bSQLite = StrEqual(sDriver, "sqlite", false);

	if (bMySQL)
		SQL_SetCharset(db, "utf8mb4");

	g_db = db;

	// 连接刚恢复：队列里可能还压着断线期间攒下的存档，重新拉起泵把它们落掉
	EnsureSavePump();

	if (bSQLite)
	{
		// SQLite 写放大治理（只在连接时执行一次）：
		// journal_mode=WAL —— 读不再被写阻塞（rollback 日志模式下，一条存档就能让排名查询排队）
		// synchronous=NORMAL —— 大幅减少每次提交的 fsync；断电最多丢最后一次未提交事务
		db.Query(OnPragmaDone, "PRAGMA journal_mode=WAL");
		db.Query(OnPragmaDone, "PRAGMA synchronous=NORMAL");
		// busy_timeout：别的连接（其它插件）正在写时，最多等 3 秒再报 SQLITE_BUSY，而不是立刻失败
		db.Query(OnPragmaDone, "PRAGMA busy_timeout=3000");
	}

	CallDBAgent(DBA_CREATE, 0);

	// 插件重载后：为已在线玩家补 LOAD。这里走 ScheduleLoad 错峰，避免重载瞬间并发 N 条查询。
	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i) && !IsFakeClient(i))
			ScheduleLoad(i);
}

public Action Timer_ReconnectDB(Handle timer)
{
	if (g_db != null) return Plugin_Stop;

	char dbName[64];
	g_hCvar_database.GetString(dbName, sizeof(dbName));
	Database.Connect(OnConnectDB, dbName);
	return Plugin_Stop;
}

// PRAGMA 结果回调：只做错误记录（异步结果集由 SM 自动释放，不要 delete）
public void OnPragmaDone(Database db, DBResultSet rs, const char[] error, any data)
{
	if (!rs) LogError("[SRS] PRAGMA execute failed: \"%s\"", error);
}



public void CallDBAgent(SRS_DBA action, int client)
{
	if (g_db == null) return;

	char steamId[32];
	char name[MAX_NAME_LENGTH];
	char query[SRS_MAX_SQL];

	if (IsValidClient(client))
	{
		GetClientAuthId(client, AuthId_Steam2, steamId, sizeof(steamId));
		GetClientName(client, name, sizeof(name));
		Format(g_players[client].steamId, sizeof(g_players[client].steamId), "%s", steamId);
		Format(g_players[client].name, sizeof(g_players[client].name), "%s", name);
	}

	// 姓名里的单引号必须转义，否则一条带 ' 的名字就能把整条 SQL 拆散（轻则写错数据，重则语法错误）
	ReplaceString(name, sizeof(name), "'", "''", false);

	switch (action)
	{
		case DBA_CREATE:
		{
			// 原代码反复用 Format(buf, size, "%s,...", buf) 自拼接，源和目标同一块内存是未定义行为，
			// 109 次拼接里只要溢出一次就是内存踩踏。这里统一用 StrCat，并逐步检查长度。
			char longQuery[8194];
			Format(longQuery, sizeof(longQuery), "CREATE TABLE IF NOT EXISTS SRS(CreatedDate DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,LastUpdatedDate DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,SteamId VARCHAR(255) NOT NULL,Name VARCHAR(255) NOT NULL,Score REAL DEFAULT 0.0,MaxScore REAL DEFAULT 0.0,PlayedTime REAL DEFAULT 0.0,ComboSound INTEGER DEFAULT 1,ComboEffect INTEGER DEFAULT 1");

			bool bOK = true;
			char piece[64];
			for (int i = 0; i < sizeof(g_sSRSCode); i++)
			{
				Format(piece, sizeof(piece), ",%s INTEGER DEFAULT 0", g_sSRSCode[i]);
				if (StrCat(longQuery, sizeof(longQuery), piece) <= 0) { bOK = false; break; }
			}
			if (bOK && StrCat(longQuery, sizeof(longQuery), ",Auto_Open INTEGER DEFAULT 0") <= 0) bOK = false;
			if (bOK && StrCat(longQuery, sizeof(longQuery), ",PRIMARY KEY (steamId))") <= 0) bOK = false;

			if (!bOK)
			{
				LogError("[SRS] CREATE TABLE 语句超长，建表被跳过（请把 SRS_MAX_SQL 调大）");
				return;
			}

			g_db.Query(OnCreateTable, longQuery);
			// 排行榜/名次只按 Score 比较，建索引后不必为了比分数再扫 109 列全表
			g_db.Query(OnCreateTable, "CREATE INDEX IF NOT EXISTS SRS_ScoreIndex ON SRS(Score)");
		}
		case DBA_DROP:
		{
			g_db.Query(OnUpdateRow, "DROP TABLE SRS");
			CallDBAgent(DBA_CREATE, 0);
			if (IsValidClient(client)) CPrintToChat(client, "SRS has been rebuilt successfully.");
		}
		case DBA_ALTER:
		{
			g_db.Query(OnUpdateRow, "ALTER TABLE SRS ADD COLUMN Auto_Open INTEGER DEFAULT 0");
			if (IsValidClient(client)) CPrintToChat(client, "[SRS] Updated.");
		}
		case DBA_TOP10:
		{
			// 只按 Score 索引顺序取前 10 行，名次直接用"第几行"。
			// 原写法 (SELECT COUNT(*) FROM SRS s2 WHERE s2.Score > s1.Score) 会对前 10 名各扫一遍索引区间，
			// 第 1 名那次等于把整张表数一遍，比窗口函数还慢 —— 这正是排行榜一开就卡的来源。
			Format(query, sizeof(query), "SELECT * FROM SRS ORDER BY Score DESC LIMIT 10");
			g_db.Query(OnSelectTop10Row, query, client);
		}
		case DBA_LOAD:
		{
			// Steam 认证失败时 steamId 是空串：查不到东西还会继续走 INSERT 塞一条垃圾行，先挡掉
			if (steamId[0] == '\0') return;

			// 只按 SteamId 主键取自己那一行（走 PRIMARY KEY 索引，O(log n)），
			// 不再为了算名次把整表 109 列 × N 行做 GROUP BY + 窗口排序。
			Format(query, sizeof(query), "SELECT * FROM SRS WHERE SteamId='%s' LIMIT 1", steamId);
			g_db.Query(OnSelectRow, query, GetClientUserId(client));
		}
		case DBA_RANK:
		{
			if (steamId[0] == '\0') return;

			// 名次查询：只比 Score 一列（配合 SRS_ScoreIndex，等于一次索引区间计数），
			// 与 LOAD 解耦、延后执行，不参与进服那一下的资源同步高峰。
			Format(query, sizeof(query), "SELECT COUNT(*) FROM SRS WHERE Score > (SELECT Score FROM SRS WHERE SteamId='%s' LIMIT 1)", steamId);
			g_db.Query(OnSelectRank, query, GetClientUserId(client));
		}
		case DBA_SAVE:
		{
			// 直接落库（正常路径都走存档队列，这里只做兜底/手动调用）
			ExecuteSaveClient(client);
		}
		case DBA_INSERT:
		{
			if (steamId[0] == '\0') return;
			if (strcmp("STEAM_ID_STOP_IGNORING_RETVALS", steamId, false) == 0) return;
			Format(query, sizeof(query), "INSERT INTO SRS(steamId, name) VALUES('%s', '%s')", steamId, name);
			g_db.Query(OnInsertRow, query, GetClientUserId(client));
		}
	}
}


// ====================================================================================================
//					SRS | 存档队列（所有写库都从这里走，杜绝同一帧批量 UPDATE）
// ====================================================================================================

// 真正执行一次 UPDATE（只对当前在线的玩家）
void ExecuteSaveClient(int client)
{
	if (g_db == null) return;
	if (!IsValidClient(client) || IsFakeClient(client) || g_players[client].steamId[0] == '\0') return;

	char sql[SRS_MAX_SQL];
	if (!BuildSaveQuery(client, sql, sizeof(sql)))
	{
		LogError("[SRS] 存档 SQL 超长，跳过 \"%L\"（把 SRS_MAX_SQL 调大即可）", client);
		return;
	}

	g_db.Query(OnUpdateRow, sql);

	if (g_hCvar_debug_log.BoolValue)
		LogMessage("[SRS] saved \"%L\" score=%.1f", client, g_players[client].fScore[SRS_TYPE_DB]);
}

void EnsureSavePump()
{
	if (g_tSavePump == null)
		g_tSavePump = CreateTimer(g_hCvar_save_tick.FloatValue, Timer_SavePump, _, TIMER_REPEAT);
}

// 在线玩家：只登记（同一玩家重复请求会被合并成一次写库）
void QueueSave(int client)
{
	if (client < 1 || client > MaxClients) return;

	// 连接暂时不可用也照样登记：ExecuteSaveClient 里会再判断一次，
	// 连接恢复后由泵补写，避免"库里没连上就整局不存档"。
	g_bSaveQueued[client] = true;
	EnsureSavePump();
}

// 离线玩家：内存数据马上就要 Reset，必须先把 SQL 固化下来再排队
// 注意：这里不判断 g_db 是否为空 —— 断线重连/换图时连接可能正好在重建，
// SQL 先留在队列里，等连接恢复后由泵继续落库，比直接丢掉安全。
void QueueSaveSQL(const char[] sql)
{
	if (g_aSaveQueue == null) return;

	g_aSaveQueue.PushString(sql);

	// 硬上限，防止数据库长时间不可用时队列无限膨胀（每项 6KB）
	while (g_aSaveQueue.Length > 64)
		g_aSaveQueue.Erase(0);

	EnsureSavePump();
}

public Action Timer_SavePump(Handle timer)
{
	if (g_db == null)
	{
		// 连接还没好：保留队列内容，等 OnConnectDB 成功后重新拉起泵
		g_tSavePump = null;
		return Plugin_Stop;
	}

	char sql[SRS_MAX_SQL];

	// 离线玩家的 SQL 优先：内存数据已经清掉了，只有这份字符串
	if (g_aSaveQueue != null && g_aSaveQueue.Length > 0)
	{
		g_aSaveQueue.GetString(0, sql, sizeof(sql));
		g_aSaveQueue.Erase(0);
		g_db.Query(OnUpdateRow, sql);
		return Plugin_Continue;
	}

	// 在线玩家：每个 tick 只落一个，天然限流
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!g_bSaveQueued[i]) continue;
		g_bSaveQueued[i] = false;

		if (IsValidClient(i) && !IsFakeClient(i))
		{
			ExecuteSaveClient(i);
			return Plugin_Continue;
		}
	}

	g_tSavePump = null;
	return Plugin_Stop;
}

// 换图前 / 全员存档 / 插件卸载：把队列一次排空（换图是天然空档，集中落库不影响游戏手感）
void FlushSaveQueue()
{
	if (g_db == null) return;

	char sql[SRS_MAX_SQL];
	if (g_aSaveQueue != null)
	{
		while (g_aSaveQueue.Length > 0)
		{
			g_aSaveQueue.GetString(0, sql, sizeof(sql));
			g_aSaveQueue.Erase(0);
			g_db.Query(OnUpdateRow, sql);
		}
	}

	for (int i = 1; i <= MaxClients; i++)
	{
		if (!g_bSaveQueued[i]) continue;
		g_bSaveQueued[i] = false;
		if (IsValidClient(i) && !IsFakeClient(i)) ExecuteSaveClient(i);
	}

	if (g_tSavePump != null)
	{
		delete g_tSavePump;
		g_tSavePump = null;
	}
}

public void OnCreateTable(Database db, DBResultSet rs, const char[] error, int client)
{
	if (!rs) LogError("[CREATE]: Failed to Create SRS table: \"%s\"", error);
	else
	{
		if (rs.RowCount > 0) LogMessage("[CREATE]: Created SRS table successfully.");
		else PrintToServer("[CREATE]: DB function of SRS is running successfully.");
	}
}

public void OnUpdateRow(Database db, DBResultSet rs, const char[] error, int client)
{
	// pack.Reset();
	// float score = pack.ReadCell();
	// char name[64];
	// char steamId[32];
	// char logName[sizeof(name)+sizeof(steamId)];
	// pack.ReadString(steamId, sizeof(steamId));
	// pack.ReadString(name, sizeof(name));

	// Format(logName, sizeof(logName), "%s<%s><>", name, steamId);

	// PrintToServer("(2)============================");
	// if(!rs) LogError("[UPDATE]: Failed to update \"%\" Score %.1f: \"%s\"", logName, score, error);
	// else
	// {
	// 	LogMessage("[UPDATE]: \"%s\" saved. Score: %.1f", logName, score);
	// }
	// CloseHandle(pack)
	// 异步写库后唯一的用途就是记录失败（存档、DROP、ALTER 都走这里）
	if (!rs) LogError("[UPDATE]: Failed to execute update: \"%s\"", error);
}

public void OnInsertRow(Database db, DBResultSet rs, const char[] error, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClient(client) || IsFakeClient(client)) return;

	if (!rs) LogError("[INSERT]: Failed to insert \"%L\": \"%s\"", client, error);
	else
	{
		LogMessage("[INSERT]: \"%L\" is a new user!!!", client);

		// Get & Set rank for the new user.
		char query[64];
		Format(query, sizeof(query), "SELECT COUNT(*) as Total FROM SRS");
		db.Query(OnSelectCount, query, userid);
		//OpenPanel(g_players[client]);
	}
}

public void OnSelectCount(Database db, DBResultSet rs, const char[] error, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClient(client) || IsFakeClient(client)) return;

	if (!rs) LogError("[SELECT]: Failed to select count * for \"%L\": \"%s\"", client, error);
	else
	{
		if (rs.FetchRow())
		{
			g_players[client].rank[SRS_TYPE_DB] = rs.FetchInt(0);    // last rank
			CreateTimer(0.8, HandleShowJoinTimer, userid);
			LogMessage("[LOAD]: New user \"%L\" loaded rank.", client, g_players[client].rank[SRS_TYPE_DB]);
		}
	}
}

public void SetPlayerinfo(DBResultSet rs, Player p, int[][][] srsEntity, bool isTop10, bool bWithRank)
{
	// 列数校验：老库/被改过表的库列数不对时，宁可整条丢弃并报错，
	// 也不要按错位的列去填分数（错位一次，全服玩家的分数就全乱了）
	int need = SRS_DB_FIELD_COUNT + (bWithRank ? 1 : 0);
	if (rs.FieldCount < need)
	{
		LogError("[SRS] 表结构与插件不匹配：期望至少 %d 列，实际 %d 列（请删表重建或补齐字段）", need, rs.FieldCount);
		return;
	}

	// 0=rank（只有带名次的查询才有这一列）
	//  1,2=date
	//  3=steamid
	//  4=name
	//  5=score
	//  6=max score
	//  7=playedTimer
	//  8=sound
	//  9=eff
	//  10+ SRS entity
	//  n= aftger SRS entity
	int read            = 0;
	if (bWithRank) p.rank[SRS_TYPE_DB] = rs.FetchInt(read++);                 // 0
	rs.FetchString(read++, p.sCreatedDate, 64);                              // 1
	rs.FetchString(read++, p.sUpdatedDate, 64);                              // 2
	rs.FetchString(read++, p.steamId, 32);                                   // 3
	rs.FetchString(read++, p.name, MAX_NAME_LENGTH);                         // 4
	p.fScore[SRS_TYPE_DB]      = rs.FetchFloat(read++);                      // 5
	p.fMaxScore                = rs.FetchFloat(read++);                      // 6
	p.fPlayedTime[SRS_TYPE_DB] = rs.FetchFloat(read++);                      // 7
	p.combo.bSound             = rs.FetchInt(read++) == 1 ? true : false;    // 8
	p.combo.bEff               = rs.FetchInt(read++) == 1 ? true : false;    // 9

	for (int i = 0; i < SRS_CODE_SIZE; i++)
	{
		srsEntity[p.id][SRS_TYPE_DB][i] = rs.FetchInt(read++);
		// if(isTop10) LogAction(-1,-1,"[SRS] Loaded Top10- %s: %d: %d==============", p.name, read+i, srsEntity[p.id][SRS_TYPE_DB][i]);
	}

	p.bAutoOpen = rs.FetchInt(read++);    // n+0
															  // if(!isTop10) PrintToServer("%s: %b, %b, %b", p.name, p.combo.bSound , p.combo.bEff, p.bAutoOpen);
}

public void OnSelectTop10Row(Database db, DBResultSet rs, const char[] error, int client)
{
	g_bTop10Loading = false;   // 无论成败，这条查询都已经结束了

	if (!rs)
	{
		LogError("[SRS] Failed to load TOP10: \"%s\"", error);
		g_bTop10Loaded = false;   // 允许下次再查，而不是永久空白
		return;
	}

	// 先清掉上一次缓存，避免旧名字/旧分数残留在列表里
	for (int k = 0; k < sizeof(g_pTop10); k++)
	{
		g_pTop10[k].name[0] = '\0';
		g_pTop10[k].rank[SRS_TYPE_DB] = 0;
		g_pTop10[k].fScore[SRS_TYPE_DB] = 0.0;
	}

	int i = 1;
	while (i < sizeof(g_pTop10) && rs.FetchRow())
	{
		g_pTop10[i].id               = i;
		g_pTop10[i].iPanelSRSType    = SRS_TYPE_DB;
		g_pTop10[i].rank[SRS_TYPE_DB] = i;   // 名次就是排行榜里的位置（同分按排序先后）

		SetPlayerinfo(rs, g_pTop10[i], g_iTop10SRSs, true, false);
		i++;
	}

	g_bTop10Loaded = true;   // 只有真正拿到结果才算加载完成
}

public Action RetryLoadPlayer(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (IsValidClient(client) && !IsFakeClient(client))
		CallDBAgent(DBA_LOAD, client);
	return Plugin_Stop;
}

public void OnSelectRow(Database db, DBResultSet rs, const char[] error, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClient(client) || IsFakeClient(client)) return;

	if (!rs)
	{
		if (IsValidClient(client) && g_iLoadRetries[client] < 3)
		{
			g_iLoadRetries[client]++;
			LogError("[LOAD]: Failed to load \"%L\": \"%s\" (retry %d/3 in 2 seconds)", client, error, g_iLoadRetries[client]);
			CreateTimer(2.0, RetryLoadPlayer, userid);
			return;
		}
		LogError("[LOAD]: Failed to load client %d after retries: \"%s\"", client, error);
		return;
	}

	g_iLoadRetries[client] = 0;
	if (rs.FetchRow())
	{
		g_players[client].id = client;
		SetPlayerinfo(rs, g_players[client], g_iSRSs, false, false);

		if (g_hCvar_debug_log.BoolValue)
			LogMessage("[SRS] loaded \"%L\" score=%.1f", client, g_players[client].fScore[SRS_TYPE_DB]);

		CreateTimer(0.8, HandleShowJoinTimer, userid);
		ApplyScoreAdmin(client);

		// 名次单独补一次轻查询（只比 Score，走索引），查不出来也不影响游戏，面板显示 0 而已
		CallDBAgent(DBA_RANK, client);
	}
	else CallDBAgent(DBA_INSERT, client);
}

public void OnSelectRank(Database db, DBResultSet rs, const char[] error, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClient(client) || IsFakeClient(client)) return;

	if (!rs)
	{
		LogError("[LOAD]: Failed to load rank of client %d: \"%s\"", client, error);
		return;
	}

	if (rs.FetchRow()) g_players[client].rank[SRS_TYPE_DB] = rs.FetchInt(0) + 1;
}

// Native
// Database ConnectDB()
// {
// 	char error[255];
// 	Database db = SQL_Connect(DATABASE, true, error, sizeof(error));

// 	if (db == null)
// 	{
// 	    LogError("[ERROR]: Could not connect: \"%s\"", error);
// 		return null;
// 	}
// 	else
// 	{
// 		return db;
// 	}
// }
// Show loaded message
public Action HandleShowJoinTimer(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClient(client)) return Plugin_Stop;

	//PrintJoinMsgToAll(g_players[client]);
	//AddCountryTag(g_players[client]);

	char msg[255];
	Format(msg, sizeof(msg), "%T%T", "SYSTEM", client, "LOADED", client, g_players[client].fScore[SRS_TYPE_DB]);
	//if (IsValidClient(client)) CPrintToChat(client, msg);
	return Plugin_Stop;
}

// ====================================================================================================
//					pan0s | Override functions
// ====================================================================================================
public void OnMapStart()
{
	g_bMapChanging = false;
	// 复位硬换图标志（map 命令流程结束）
	g_bHardMapChange = false;

	// 只在没有计时器时创建：OnPluginStart 已经建过一条，这里无条件再建会变成两条 FrameMove 同时跑，
	// 结果是游玩时间/连杀/面板刷新全部按双倍速度走。
	if (g_tUpdateInterval == null)
		g_tUpdateInterval = CreateTimer(g_hCvar_frame_move_time.FloatValue, FrameMove, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);

	// 换图完成 10 秒后结算未认领的 pending（没重连回来的 = 真退出，补写库）
	CreateTimer(10.0, Timer_MapStartSettle, _, TIMER_FLAG_NO_MAPCHANGE);

	PrecacheSound(COMBO_LEVEL_SOUND, false);

	PrecacheParticle(EFFECT_BALL);
	PrecacheParticle(EFFECT_ELECTRON);

	PrecacheSound(JOIN_SOUND, false);

	// sm_buy 的"首次免费"计数：原来这张表整局都不复位，换图后新玩家上号也永远没有那次免费
	for (int i = 0; i < sizeof(BuyCount); i++)
		BuyCount[i] = 0;
}

public void OnMapEnd()
{
	g_bMapChanging = true;
	g_bReady = false;
	g_iCISpawnTime = 0.0;
	g_tUpdateInterval = null;
}

public void PrecacheParticle(const char[] particlename)
{
	/* Precache particle */
	int particle = CreateEntityByName("info_particle_system");
	if (IsValidEdict(particle))
	{
		DispatchKeyValue(particle, "effect_name", particlename);
		DispatchKeyValue(particle, "targetname", "particle");
		DispatchSpawn(particle);
		ActivateEntity(particle);
		AcceptEntityInput(particle, "start");
		CreateTimer(0.01, DeleteParticles, EntIndexToEntRef(particle), TIMER_FLAG_NO_MAPCHANGE);
	}
}

public void ShowParticle(const float pos[3] , const char[] particlename, float time)
{
	/* Show particle effect you like */
	int particle = CreateEntityByName("info_particle_system");
	if (IsValidEdict(particle))
	{
		TeleportEntity(particle, pos, NULL_VECTOR, NULL_VECTOR);
		DispatchKeyValue(particle, "effect_name", particlename);
		DispatchKeyValue(particle, "targetname", "particle");
		DispatchSpawn(particle);
		ActivateEntity(particle);
		AcceptEntityInput(particle, "start");
		CreateTimer(time, DeleteParticles, EntIndexToEntRef(particle), TIMER_FLAG_NO_MAPCHANGE);
	}
}

public Action DeleteParticles(Handle timer, any reference)
{
	int particle = EntRefToEntIndex(reference);
	if (particle != INVALID_ENT_REFERENCE && IsValidEntity(particle))
	{
		char classname[64];
		GetEdictClassname(particle, classname, sizeof(classname));
		if (StrEqual(classname, "info_particle_system", false))
            		AcceptEntityInput(particle, "Kill");
	}

	return Plugin_Stop;
}

public void OnAllPluginsLoaded()
{
	//forward
	Call_StartForward(g_hFowards[0]);
	Call_Finish();
}

public void OnPluginEnd()
{
	// 卸载/重载前把排队中的存档全部发出去：
	// 原来这里只发 forward 不落库，但注释写着"已同步落库"，重载插件就会丢掉最后一段进度。
	FlushSaveQueue();

	Call_StartForward(g_hFowards[1]);
	Call_Finish();
}

// 拼接单个玩家的存档 UPDATE 语句（返回 false = 缓冲区不够，调用方应跳过而不是写坏数据）
bool BuildSaveQuery(int client, char[] buffer, int size)
{
	char name[MAX_NAME_LENGTH * 2];
	strcopy(name, sizeof(name), g_players[client].name);
	ReplaceString(name, sizeof(name), "'", "''", false);

	Format(buffer, size, "UPDATE SRS SET Name='%s',Score=%.3f,MaxScore=%.3f,PlayedTime=%.1f,LastUpdatedDate=CURRENT_TIMESTAMP,ComboSound=%d,ComboEffect=%d,Auto_Open=%d",
		name, g_players[client].fScore[SRS_TYPE_DB], g_players[client].fMaxScore,
		g_players[client].fPlayedTime[SRS_TYPE_DB], g_players[client].combo.bSound ? 1 : 0,
		g_players[client].combo.bEff ? 1 : 0, g_players[client].bAutoOpen);

	// 预留 64 字节给 WHERE 子句，避免拼到一半发现越界
	if (strlen(buffer) >= size - 64)
		return false;

	char piece[64];
	bool  bOK = true;
	for (int i = 0; i < sizeof(g_sSRSCode); i++)
	{
		Format(piece, sizeof(piece), ",%s=%d", g_sSRSCode[i], g_iSRSs[client][SRS_TYPE_DB][i]);
		if (StrCat(buffer, size, piece) <= 0) { bOK = false; break; }
	}

	char tail[64];
	Format(tail, sizeof(tail), " WHERE steamId='%s'", g_players[client].steamId);
	return bOK && StrCat(buffer, size, tail) > 0;
}

// map 命令监听：投票新战役/手动换战役 → 全员先落库（保存后再读取）
public Action CmdListener_Map(int client, const char[] command, int argc)
{
	g_bHardMapChange = true;

	// 先登记到队列（此时只生成 SQL，不写库），再一次性排空：
	// 顺序仍然有序——同一数据库连接是 FIFO，换图后的 LOAD 一定排在这些 UPDATE 之后。
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && g_players[i].steamId[0] != '\0'
			&& g_players[i].fPlayedTime[SRS_TYPE_DB] > 50.0 && g_players[i].fScore[SRS_TYPE_DB] > 30.0)
		{
			QueueSave(i);
		}
	}
	FlushSaveQueue();

	// 兜底：map 命令如果因为权限/地图名错误根本没成功换图，OnMapStart 就不会来，
	// g_bHardMapChange 会一直为 true —— 之后所有玩家断线都会被当成"换图重连"直接 Reset，
	// 内存里的进度就白丢了。两分钟后自动复位。
	CreateTimer(120.0, Timer_ClearHardMapFlag, _, TIMER_FLAG_NO_MAPCHANGE);

	return Plugin_Continue;
}

public Action Timer_ClearHardMapFlag(Handle timer)
{
	g_bHardMapChange = false;
	return Plugin_Stop;
}

// 管理员指令：立即全员存档（走同一套队列，不会一次性怼 N 条 UPDATE 给数据库）
public Action HandleCmdSaveAll(int client, int args)
{
	int saved = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && g_players[i].steamId[0] != '\0')
		{
			Save(i);
			saved++;
		}
	}
	FlushSaveQueue();
	LogMessage("[SRS] 管理员 %L 执行全员存档，在线 %d 人已落库", client, saved);
	ReplyToCommand(client, "[SRS] 全员存档完成，%d 人已落库", saved);
	return Plugin_Handled;
}

public void OnClientConnected(int client)
{
	g_bIsBot[client] = IsFakeClient(client);
	g_iLoadRetries[client] = 0;
	g_tLoadDelay[client] = null;   // 槽位被新人复用：清掉上一位玩家可能残留的排队标记
	g_iGrantedAdmin[client] = 0;    // 同理：上一位玩家由本插件追加的权限位记录也要清掉
	if(client && !IsFakeClient(client))
	{

		if(g_hCvar_sound_join.BoolValue) 
			EmitSoundToAll(JOIN_SOUND, -2, 0, 75, 0, 1.0, 100, -1, NULL_VECTOR, NULL_VECTOR, true, 0.0);
		
		for(int i=1; i<=MaxClients; i++) if(IsValidClient(i))
			CPrintToChat(i, "%T%T", "TAG_ANNOUNCE", i, "CONNECTING", i, client);
		
	}

	g_players[client].id = client;
	// 有待认领数据（换图重连）则保留，不重置
	if (!g_bPendingSave[client])
	{
		Reset(g_players[client], false);
	}
}

public void OnClientDisconnect(int client)
{
	// 断线后该客户端的权限位随会话失效，这里的"已追加"记录必须清掉，
	// 否则槽位复用后会拿上一任的记录去摘新玩家的权限。
	if (client > 0 && client <= MaxClients)
		g_iGrantedAdmin[client] = 0;

	// BOT 身份在连接时缓存，断线后不打印离开聊天提示和日志。
	if (client > 0 && client <= MaxClients && !g_bIsBot[client] && g_players[client].steamId[0] != '\0'
		&& !StrEqual(g_players[client].steamId, "BOT", false))
	{
		char sName[MAX_NAME_LENGTH];
		strcopy(sName, sizeof(sName), g_players[client].name);
		if (sName[0] == '\0' && IsClientConnected(client))
			GetClientName(client, sName, sizeof(sName));

		char sTime[32];
		GetTimeStamp(sTime, sizeof(sTime));
		LogMessage("[离开记录] 玩家 %s (SteamID: %s) 于 %s 离开服务器",
			sName, g_players[client].steamId, sTime);

		for (int i = 1; i <= MaxClients; i++)
			if (IsValidClient(i))
				CPrintToChat(i, "%T%T", "TAG_ANNOUNCE", i, "LEFT", i, client);

		// 存档队列里还挂着这个人的一次保存：玩家一走，这一项就永远等不到在线检查通过，
		// 直接在这里把 SQL 固化下来，避免最后一回合的数据白丢。
		// 注意必须放在 Reset() 之前 —— Reset 会把分数清零，放在后面等于往库里写一堆 0。
		if (g_bSaveQueued[client])
		{
			g_bSaveQueued[client] = false;
			char pendingSql[SRS_MAX_SQL];
			if (BuildSaveQuery(client, pendingSql, sizeof(pendingSql)))
				QueueSaveSQL(pendingSql);
		}

		if (g_bHardMapChange)
		{
			// map 命令已在换图前提交存档，重连后重新读取。
			if (g_tPendingSave[client] != null) { delete g_tPendingSave[client]; g_tPendingSave[client] = null; }
			g_bPendingSave[client] = false;
			Reset(g_players[client], false);
		}
		else
		{
			// 过关换图也会触发断连：这里不得访问数据库或清空缓存。
			// 同 SteamID 重连后直接认领；真正离线的玩家由计时器延迟异步存档。
			g_bPendingSave[client] = true;
			if (g_tPendingSave[client] != null)
			{
				// 同一槽位重复断连时先杀掉上一支计时器，否则旧计时器会把新人数据当成旧人的写进去
				delete g_tPendingSave[client];
				g_tPendingSave[client] = null;
			}
			g_tPendingSave[client] = CreateTimer(10.0, Timer_PendingSave, client, TIMER_FLAG_NO_MAPCHANGE);
		}
	}
	else if (client > 0 && client <= MaxClients)
	{
		Reset(g_players[client], false);
	}
}
// 原实现 char[] GetTimeStamp() 返回的是局部数组（栈地址），调用方拿到的是随时会被覆盖的野指针，
// 再交给 Format 打印时等于让引擎去读一段不确定的内存 —— 这类未定义行为是典型的崩溃来源。
void GetTimeStamp(char[] sBuffer, int size)
{
	FormatTime(sBuffer, size, "%Y-%m-%d %H:%M:%S", GetTime());
}

public void OnClientPostAdminCheck(int client)
{
	if(IsValidClient(client))
	{
		g_players[client].combo.bEff = true;
		g_players[client].combo.bSound = true;
		g_players[client].iPanelSRSType = SRS_TYPE_DB;
		if(!IsFakeClient(client))
		{
			if (g_bPendingSave[client])
			{
				char steamId[32];
				GetClientAuthId(client, AuthId_Steam2, steamId, sizeof(steamId));
				if (StrEqual(g_players[client].steamId, steamId, false))
				{
					// 换图重连：同一人认领，沿用内存数据，不读库
					g_bPendingSave[client] = false;
					g_tPendingSave[client] = null;
					ApplyScoreAdmin(client);   // 认领路径跳过了 LOAD，管理员权限在这里补
					return;
				}
				// 槽位被新人占用：先结算旧人数据，再走正常加载
				CommitPendingSave(client);
			}
			ScheduleLoad(client);
		}
	}
}

// 进服读库排队：进服瞬间只登记一个延迟定时器，1.5 秒后再真正查库。
// 这样即使同时进 3~4 个人，也不会在进服那一瞬间并发打出一串查询，
// 而是错开、落在玩家资源同步高峰之后。
void ScheduleLoad(int client)
{
	if (client < 1 || client > MaxClients) return;
	if (g_tLoadDelay[client] != null) return;   // 已经在排队，避免重复登记

	g_tLoadDelay[client] = CreateTimer(SRS_JOIN_LOAD_DELAY, Timer_DelayLoad, GetClientUserId(client), TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_DelayLoad(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client > 0 && client <= MaxClients && timer == g_tLoadDelay[client])
		g_tLoadDelay[client] = null;

	if (IsValidClient(client) && !IsFakeClient(client))
		CallDBAgent(DBA_LOAD, client);

	return Plugin_Stop;
}

// 分数换权限：默认关闭（srs_score_admin=0）。
// 原实现无条件 SetUserFlagBits(ADMFLAG_ROOT)，等于把整台服务器交给任何刷到 10000 分的玩家；
// 分数不够时还会把玩家原有的管理员权限直接覆盖成 GENERIC，把人降权。
// 现在：可选开启 + 只追加权限位 + 记录追加了什么（配置改回 0/降级时能原样撤销）。
int GetTargetScoreAdminFlag(int client)
{
	if (g_hCvar_score_admin == null || g_hCvar_score_admin.IntValue <= 0) return 0;
	if (g_hCvar_score_admin_score == null) return 0;

	// 分数没到门槛就先不给
	if (g_players[client].fScore[SRS_TYPE_DB] < g_hCvar_score_admin_score.FloatValue) return 0;

	return (g_hCvar_score_admin.IntValue >= 2) ? ADMFLAG_ROOT : ADMFLAG_GENERIC;
}

// 按当前配置重新计算"该不该有这个玩家的权限"：该给就给，不该给就把我们自己加的那几位摘掉。
void ApplyScoreAdmin(int client)
{
	if (client < 1 || client > MaxClients) return;
	if (!IsClientInGame(client) || IsFakeClient(client)) return;

	int want = GetTargetScoreAdminFlag(client);
	int have = g_iGrantedAdmin[client];

	// 先撤销：改成 0（关闭）、从 ROOT 降到 GENERIC、或分数掉到门槛以下都要先摘干净
	if (have != 0)
	{
		int cur = GetUserFlagBits(client);
		int now = cur & ~have;
		if (now != cur)
		{
			SetUserFlagBits(client, now);
			CPrintToChat(client, "\x05[SRS] 分数权限已收回。");
		}
		g_iGrantedAdmin[client] = 0;
	}

	if (want == 0) return;

	int cur = GetUserFlagBits(client);
	// 本来就是管理员（或已有 ROOT）就不用再发权限
	if (cur & ADMFLAG_ROOT) return;
	if (cur & want) return;

	SetUserFlagBits(client, cur | want);
	g_iGrantedAdmin[client] |= want;

	CPrintToChat(client, "\x05[SRS] B数已达 \x04%.0f\x05，已追加权限。", g_hCvar_score_admin_score.FloatValue);
}

// srs_score_admin / srs_score_admin_score 改值后立刻对所有在线玩家生效（给或收）
public void OnScoreAdminCvarChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i))
			ApplyScoreAdmin(i);
	}
}

// 结算 pending 槽位：玩家已经离线，直接使用缓存构造查询，不能走 Save 的在线检查。
void CommitPendingSave(int client)
{
	if (!g_bPendingSave[client]) return;
	g_bPendingSave[client] = false;
	g_tPendingSave[client] = null;

	// 注意这里不再要求 g_db != null：队列会先把 SQL 固化下来，等连接恢复后再落库
	if (g_players[client].steamId[0] != '\0'
		&& g_players[client].fPlayedTime[SRS_TYPE_DB] > 50.0 && g_players[client].fScore[SRS_TYPE_DB] > 30.0)
	{
		// 离线玩家的内存数据马上要被 Reset 清掉，先把 SQL 固化进队列，由队列慢慢落库。
		// 换图时一次会结算好几个人，这里如果直接 Query 就是又一轮批量 UPDATE。
		char query[SRS_MAX_SQL];
		if (BuildSaveQuery(client, query, sizeof(query)))
			QueueSaveSQL(query);
		else
			LogError("[SRS] 离线存档 SQL 超长，跳过 SteamID=%s", g_players[client].steamId);
	}
	Reset(g_players[client], false);
}

// 真退出兜底：断开 10 秒后结算（换图时此 timer 被 NO_MAPCHANGE 杀掉，改由 Timer_MapStartSettle 接手）
public Action Timer_PendingSave(Handle timer, int client)
{
	// 仅当自己是当前登记的 timer 时才清理引用（可能已被认领/结算置空）
	if (timer == g_tPendingSave[client])
	{
		g_tPendingSave[client] = null;
	}
	CommitPendingSave(client);
	return Plugin_Stop;
}

// 换图完成后结算未认领的槽位（没回来的 = 真退出或弃游）
public Action Timer_MapStartSettle(Handle timer)
{
	for (int i = 1; i <= MaxClients; i++)
		if (g_bPendingSave[i]) CommitPendingSave(i);
	return Plugin_Stop;
}

// ====================================================================================================
//					pan0s | Native registion
// ====================================================================================================
public APLRes AskPluginLoad2(Handle myself, bool isLate, char[] error, int err_max)
{
	char game_name[128];
	GetGameFolderName(game_name, sizeof(game_name));
	LoadTranslations("core.phrases");
	LoadTranslations("common.phrases");
	LoadTranslations("l4d2_srs.phrases");
	if(!StrEqual(game_name, "left4dead2", false))
	{
		SetFailState("%T", "Game Check Fail", LANG_SERVER);
	}
	// Native function
	CreateNative("SRS_GetVersion", SRS_GetVersion);
	CreateNative("SRS_GetMvp", SRS_GetMvp);
	CreateNative("SRS_GetScore", SRS_GetScore);
	CreateNative("SRS_GetScoreStatus", SRS_GetScoreStatus);
	CreateNative("SRS_GetRankAndScore", SRS_GetRankAndScore);
	CreateNative("SRS_GetOnlinePlayRankAndScore", SRS_GetOnlinePlayRankAndScore);

	g_hFowards[0] = CreateGlobalForward("OnSRSLoaded", ET_Ignore);
	g_hFowards[1] = CreateGlobalForward("OnSRSUnloaded", ET_Ignore);
	RegPluginLibrary("l4d2_srs");
	return APLRes_Success;
}

// ====================================================================================================
//					pan0s | Library functions override
// ====================================================================================================
public any SRS_GetVersion(Handle plugin, int numParams)
{
	SetNativeString(1, PLUGIN_VERSION, 10, false);
	return true;
}

public any SRS_GetMvp(Handle plugin, int numParams)
{
	SetNativeArray(1, g_iClients, 4);
	SetNativeArray(2, g_fScores, 4);
	return true;
}

public any SRS_GetScore(Handle plugin, int numParams)
{
	int client  = GetNativeCell(1);   // 原代码这里写成 GetNativeCell(2)，把 srsType 当成了 client
	int srsType = GetNativeCell(2);

	// 越界保护：srsType 超出 SRS_TYPE_SIZE 会读到结构体外的内存，返回垃圾分数
	if (client < 1 || client > MaxClients) return 0.0;
	if (srsType < 0 || srsType >= SRS_TYPE_SIZE) return 0.0;

	return GetScore(g_players[client], srsType);
}

public any SRS_GetScoreStatus(Handle plugin, int numParams)
{
	int size = GetNativeCell(2);
	char buffer[64];

	// 原实现直接拿调用方给的 size 往 64 字节的局部数组里写，调用方传 128 就是栈溢出
	if (size > sizeof(buffer)) size = sizeof(buffer);
	if (size < 1) return false;

	GetScoreStatus(buffer, size);
	SetNativeString(1, buffer, size);
	return true;
}

public any SRS_GetRankAndScore(Handle plugin, int numParams)
{
	// 中途零 DB 读取：只在当前在线玩家中按 steamId 匹配内存数据，不在线则返回 0
	char steamId[32];
	GetNativeString(1, steamId, sizeof(steamId));

	int rank = 0;
	float score = 0.0;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsValidClient(i) && !IsFakeClient(i) && StrEqual(g_players[i].steamId, steamId, false))
		{
			rank = g_players[i].rank[SRS_TYPE_DB];
			score = g_players[i].fScore[SRS_TYPE_DB];
			break;
		}
	}

	SetNativeCellRef(2, rank);
	SetNativeCellRef(3, score);
	return true;
}

public any SRS_GetOnlinePlayRankAndScore(Handle plugin, int numParams)
{
	int client = GetNativeCell(1);

	// 越界保护：client 为 0/负数/超过 MaxClients 时直接用 g_players[client] 会读到数组外的内存
	if (client < 1 || client > MaxClients)
	{
		SetNativeCellRef(2, 0);
		SetNativeCellRef(3, 0.0);
		return true;
	}

	SetNativeCellRef(2, g_players[client].rank[SRS_TYPE_DB]);
	SetNativeCellRef(3, g_players[client].fScore[SRS_TYPE_DB]);
	return true;
}

// ====================================================================================================
//					pan0s | Helper functions
// ====================================================================================================
public void GetMvp(int[] buffer1, float[] buffer2, int size)
{
	int tempPlayers[MAXPLAYERS+1];
	for(int i=0; i<sizeof(tempPlayers); i++)
	{
		tempPlayers[i] = i;
	}

	SortCustom1D(tempPlayers, sizeof(tempPlayers), SortByScoreDesc);

	for(int i=0; i<size; i++)
	{
		int client = tempPlayers[i];
		if(IsValidClient(client))
		{
			int srsType = IsFakeClient(client)? SRS_TYPE_MVP_BOT: SRS_TYPE_MVP;
			buffer1[i] = client; // Client ID
			buffer2[i] = GetScore(g_players[client], srsType); // Score
		}
	}
}
public int SortByScoreDesc(const int client1, const int client2, const int[] array, Handle hndl)
{
	// Dont sort SI BOT
	if(!IsValidClient(client1) || (GetClientTeam(client1) == TEAM_INFECTED && IsFakeClient(client1))) return 1;
	if(!IsValidClient(client2) || (GetClientTeam(client2) == TEAM_INFECTED && IsFakeClient(client2))) return -1;

	int srsTypes[2];
	srsTypes[0] = IsFakeClient(client1)? SRS_TYPE_MVP_BOT: SRS_TYPE_MVP;
	srsTypes[1] = IsFakeClient(client2)? SRS_TYPE_MVP_BOT: SRS_TYPE_MVP;

	return CompareDesc(g_players[client1].fScore[srsTypes[0]], g_players[client2].fScore[srsTypes[1]]);

}
/*
public void PrintJoinMsgToAll(Player p)
{
	if(IsValidClientAndHuman(p.id))
	{
		char ip[16];
		char city[32];
		char country[100];
		GetClientIPEx(p.id, ip, 16);
		GeoR_CityEx( ip, city, 32 );
		if(GeoR_CountryEx( ip, country, 100 ))
			for(int i=1; i<=MaxClients; i++)
				if(IsValidClientAndHuman(i))
				{
					//CPrintToChat(i, "%T", "JOIN_MESSAGE", i, p.id, country, city, p.rank[SRS_TYPE_DB], p.fScore[SRS_TYPE_DB]);
				}
	}
}
*/
public bool HasTag(char[] name, char[] tag)
{
	if(IndexOf(name, 6, tag, 6) == 0) return true; // Find tag index to prevent adding tag twice.
	return false;
}
/*
public bool AddCountryTag(Player p)
{
	if(!IsValidClientAndHuman(p.id)) return false;

	char tag[6];
	Format(tag, sizeof(tag), "%N", p.id);


	char ip[16];
	GetClientIPEx(p.id, ip, 16);
	if(g_hCvar_country_tag.BoolValue)
	{
		if(GeoR_CodeEx(ip, p.tag, 6)) Format( p.tag, 6, "[%2s]", p.tag );
		else
			Format(p.tag, 6, "[--]" );
		if(HasTag(tag, p.tag)) return false;
		g_bTag = true;
		Format(p.name, MAX_NAME_LENGTH, "%s%N", p.tag, p.id);
		SetClientName(p.id, p.name);
	}
	return true;
}
*/
/*
bool GeoR_CityEx(const char[] ip, char[] buffer, int size)
{
	GeoR_City( ip, buffer, size );
	return IndexOf(buffer, size, "/", 1) == -1;
}

stock bool GeoR_CodeEx(char[] IP, char[] Code, int size)
{
	GeoR_Code(IP, Code, size);
	return IndexOf(Code, size, "/", 1) == -1;
}

stock bool GeoR_CountryEx(const char[] ip, char[] buffer, int size)
{
	GeoR_Country(ip, buffer, size);
	return IndexOf(buffer, size, "/", 1) == -1;
}
*/
// ====================================================================================================
//					pan0s | Score + Combo System
// ====================================================================================================
public float GetScore(const Player p, const int srsType)
{
	return p.fScore[srsType];
}

public int GetComboLevel(const Player p)
{
	// 除数保护：srs_combo_level 被设成 0 时，原来这里会直接除零把插件打断
	int step = g_hCvar_combo_level.IntValue;
	if (step < 1) step = 1;
	return p.combo.iCount / step;
}

public float MultiplyComboScore(const Player p, float fScore)
{
	int level = GetComboLevel(p);
	float exBasic = g_hCvar_combo_level_multiply_score.FloatValue;
	float percentage = 1.0;

	for(int i=0; i<level; i++)
	{
		percentage *= exBasic;
		fScore *= exBasic;
	}
	p.combo.fPercentage = level > 0? percentage : 0.0;

	return fScore;
}

public float CountScore(const Player p, const int srsCode, const int srsWeapon)
{
	float score = g_hCvar_scores[srsCode].FloatValue;

	score = MultiplyComboScore(p, score);
	score *= g_hCvar_scores[srsWeapon].FloatValue;

	// 这两个 ConVar 句柄在 RefreshGameSetting 里保证不会为 null，
	// 但这里再兜一层：一旦为 null 取 .FloatValue 会抛 Invalid Handle 并中断整段计分。
	float gameMode   = g_cvGamemode != null? g_cvGamemode.FloatValue: 1.0;
	float difficulty = g_cvDifficulty != null? g_cvDifficulty.FloatValue: 1.0;

	score *= gameMode;
	score *= difficulty;
	return score;
}

public void PlayLevelEffect(const Player p)
{
	if(g_hCvar_combo_level_sound_on.BoolValue)
	{
		if(p.combo.bSound)
		{
			EmitSoundToClient(p.id, COMBO_LEVEL_SOUND, -2, 0, 100, 0, 1.0, 100, -1, NULL_VECTOR, NULL_VECTOR, true, 0.0);
			EmitSoundToClient(p.id, COMBO_LEVEL_SOUND, -2, 0, 150, 0, 1.0, 100, -1, NULL_VECTOR, NULL_VECTOR, true, 0.0);
		}
	}

	if(g_hCvar_combo_level_effect_on.BoolValue)
	{
		if(p.combo.bEff)
		{
			float pos[3];
			GetClientAbsOrigin(p.id, pos);
			pos[2] += 50.0;
			ShowParticle(pos, EFFECT_ELECTRON, 5.0);
			ShowParticle(pos, EFFECT_BALL, 5.0);
		}
	}
}

public void UpdateCombo(const Player p)
{
	if (!IsValidClient(p.id)) return;

	int level = GetComboLevel(p);
	float decrease = g_hCvar_combo_time_decrease.FloatValue;
	float basicTime = g_hCvar_combo_time.FloatValue - (level * decrease);
	float minTime = g_hCvar_combo_time_min.FloatValue;
	minTime = basicTime >= minTime? basicTime: minTime;

	p.combo.fTime = minTime;
	p.combo.iCount++;

	// 除数为 0 会直接抛除零异常；顺便把连杀等级 cvar 限制在 >=1
	int comboLevelStep = g_hCvar_combo_level.IntValue;
	if (comboLevelStep < 1) comboLevelStep = 1;
	if(p.combo.iCount % comboLevelStep == 0) PlayLevelEffect(p);
	int srsType = IsFakeClient(p.id)? SRS_TYPE_DB_BOT: SRS_TYPE_DB;
	if(p.combo.iCount > g_iSRSs[p.id][srsType][SRS_H_MX_CB])
	{
		CallUpdateAgent(p, SRS_H_MX_CB, p.combo.iCount, true);
	}
}

public void GetLevelSymbol(const Player p, char[] buffer, const int size)
{
	// 原实现没清空 buffer 就 "%s↑" 自拼接：buffer 是调用方的栈数组，
	// 里面本来是垃圾数据，结果整个符号串是"垃圾 + ↑↑↑"。同时自拼接本身也是未定义行为。
	buffer[0] = '\0';

	int level = GetComboLevel(p);
	char symbol[8] = "↑";
	for(int i=0; i< level; i++)
	{
		if(!StrCat(buffer, size, symbol)) break;
	}
}
/*
public void PrintCombo(const Player p, const char[] text, const float score)
{
	char symbol[128];
	GetLevelSymbol(p, symbol, sizeof(symbol));
	char s  = p.combo.iCount > 1? 's' :' ';
	PrintCenterText(p.id, "%T！ +%.2f (Combo%c %d)%s", text, p.id, score, s, p.combo.iCount, symbol);
}
*/
public void UpdateScore(const Player p, const int srsCodeK, const int srsCodeHS, const bool bHeadshot)
{
	if (!IsValidClient(p.id)) return;

	int srcCode = bHeadshot? srsCodeHS: srsCodeK;

	UpdateCombo(p);
	int srsWeapon = GetSRSWeaponId(p, false);
	float score = CountScore(p, srcCode, srsWeapon);
	if(score > p.fMaxScore) p.fMaxScore = score;
	p.fLastScore = score;
	int start = 0;
	int end = 0;
	if(IsFakeClient(p.id))
	{
		start = SRS_TYPE_MVP_BOT;
		end = SRS_TYPE_DB_BOT;
	}
	else
	{
		start = SRS_TYPE_MVP;
		end = SRS_TYPE_DB;
	}
	for(int i=start; i<=end; i++)
	{
		/*
		if(i >= SRS_TYPE_MVP) // if client is not fake
		{
			if(bHeadshot) //PrintCombo(p, "HEADSHOT", score);
			else //PrintCombo(p, "KILL", score);
		}
		*/
		if(bHeadshot) g_iSRSs[p.id][i][srsCodeHS]++;
		g_iSRSs[p.id][i][srsCodeK]++;
		g_iSRSs[p.id][i][srsWeapon]++;
		g_players[p.id].fScore[i] += score;
	}
}

// ====================================================================================================
//					pan0s | Useful Functions
// ====================================================================================================
public void CallUpdateAgent(const Player p, const int srsCode, const int value, const bool isSet)
{
	if(srsCode == SRS_S_HIT)
	{
		if(!p.bFired) return; // Do nothing to prevent add hit twice times by one hit.
		p.bFired = false;
	}
	if(srsCode == SRS_S_SHOT) p.bFired = true;
	UpdateSRSData(p.id, srsCode, value, isSet);

}

public void UpdateSRSData(const int client, const int srsCode, const int value, const bool isSet)
{
	if(IsValidClient(client))
	{
		if(IsFakeClient(client))
		{
			for(int i=SRS_TYPE_MVP_BOT; i<=SRS_TYPE_DB_BOT; i++)
				if(isSet) g_iSRSs[client][i][srsCode] = value;
				else g_iSRSs[client][i][srsCode] += value;
		}
		else
		{
			for(int i=SRS_TYPE_MVP; i<=SRS_TYPE_DB; i++)
				if(isSet) g_iSRSs[client][i][srsCode] = value;
				else g_iSRSs[client][i][srsCode] += value;
		}
	}
}

public void SpawnCI()
{
	if (g_bMapChanging || g_hCvar_extra_ci_spawn_time.FloatValue < 0.0) return;

	// 原实现每次都 new 一个 ArrayList 收集存活玩家，再随机取一个 —— 结果什么也没做（z_spawn 被注释掉了）。
	// 这里去掉堆分配，等真正要刷尸潮时在下面直接补 CheatCommand 即可。
	int clients[MAXPLAYERS];
	int count = 0;
	for(int i=1; i<=MaxClients; i++)
		if(IsSurvivorAlive(i) && !IsFakeClient(i)) clients[count++] = i;

	if(count == 0) return;

	int rand = clients[GetRandomInt(0, count - 1)];
	if(IsValidClient(rand))
	{
		//CheatCommand(rand, "z_spawn", "mob");
	}
}


public void GiveAmmoBack(const Player p)
{
	int slot = -1;
	int clips;

	GetSlotAndClips(p.id, p.weapon.name, slot, clips, g_hCvar_infinite_ammo_on.IntValue > 1);

	if (slot == 0 || slot == 1)
	{
		int weaponEnt = GetPlayerWeaponSlot(p.id, slot);
		if (weaponEnt > 0 && IsValidEntity(weaponEnt))
			SetEntProp(weaponEnt, Prop_Send, "m_iClip1", clips+1);
	}
}

public void PrintJoin(const int client, const char[] team)
{
	for(int i=1; i<=MaxClients; i++) if(IsValidClientAndHuman(i))
	{
		char translatedTeam[32];
		Format(translatedTeam, sizeof(translatedTeam), "%T", team, i);
		//CPrintToChat(i, "%T%T", "TAG_ANNOUNCE", i, "JOIN", i, client, translatedTeam);
	}
}

// ====================================================================================================
//					pan0s | Hook event
// ====================================================================================================
public Action Hook_SayText2(UserMsg msg_id, Handle msg, const int[] players, int playersNum, bool reliable, bool init)
{
	char[] sMessage = new char[24];

	if(GetUserMessageType() == UM_Protobuf)
	{
		Protobuf pbmsg = view_as<Protobuf>(msg);
		pbmsg.ReadString("msg_name", sMessage, 24);
	}

	else
	{
		BfRead bfmsg = view_as<BfRead>(msg);
		bfmsg.ReadByte();
		bfmsg.ReadByte();
		bfmsg.ReadString(sMessage, 24, false);
	}

	if(StrEqual(sMessage, "#Cstrike_Name_Change") && playersNum >= 1 && g_bTag)
	{
		g_bTag = false;
		return Plugin_Handled;
	}

	return Plugin_Continue;
}

public Action Event_PlayerChangename(Event event, const char[] name, bool broadcast)
{
	int client = GetEventClient(event, "userid");
	char newName[MAX_NAME_LENGTH];
	GetEventString( event, "newname", newName, MAX_NAME_LENGTH );
	Format(g_players[client].name, sizeof(newName), newName);
	bool bTag = HasTag(newName, g_players[client].tag);
	if(!bTag)
	{
		g_players[client].tTag = CreateTimer(0.01, HandleAddTagTimer, client);
	}

	return Plugin_Continue;
}

public Action HandleAddTagTimer(Handle timer, int client)
{
	//AddCountryTag(g_players[client]);
	g_players[client].tTag = null;
	return Plugin_Stop;
}

public Action Event_BlockBroadcast(Event event, const char[] name, bool broadcast)
{
    if(!event.GetBool("silent"))
        event.BroadcastDisabled = true;
	return Plugin_Handled;
}

public Action Event_PlayerTeam(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	if (IsValidClient(client) && !IsFakeClient(client))
	{
		g_players[client].tJoin = null;
		//g_players[client].tJoin = CreateTimer(0.3, HandleTeamTimer, client);
	}
	return Plugin_Continue;
}

public Action HandleTeamTimer(Handle timer, int client)
{
	if (IsValidClient(client))
	{
		int team = GetClientTeam(client);
		switch (team)
		{
			case 1: PrintJoin(client, "SPECTATE");
			case 2: PrintJoin(client, "SURVIVOR");
			case 3: PrintJoin(client, "INFECTED");
		}
	}

	g_players[client].tJoin = null;
	return Plugin_Stop;
}

// Survivor Hook ------------------------------------------------------------>
public Action Event_WeaponFire(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	if (client < 1 || client > MaxClients) return Plugin_Continue;

	g_players[client].weapon.client = client;   // 首次开火可能早于 FrameMove，先把归属补上
	event.GetString("weapon", g_players[client].weapon.name, 32);
	// PrintToChat(client, "%s", g_players[client].weapon.name);
	g_players[client].weapon.SetNameToPure();
	// PrintToChat(client, "%s", g_players[client].weapon.name);
	if(g_players[client].weapon.IsGunOrMelee()) CallUpdateAgent(g_players[client], SRS_S_SHOT, 1, false);
	else if(StrEqual(g_players[client].weapon.name, "molotov", false)) CallUpdateAgent(g_players[client], SRS_S_TH_MOLO, 1, false);
	else if(StrEqual(g_players[client].weapon.name, "pipe_bomb", false)) CallUpdateAgent(g_players[client], SRS_S_TH_PIPE, 1, false);
	else if(StrEqual(g_players[client].weapon.name, "vomitjar", false)) CallUpdateAgent(g_players[client], SRS_S_TH_VOMITJAR, 1, false);

	if(g_hCvar_infinite_ammo_on.IntValue > 0) GiveAmmoBack(g_players[client]);

	return Plugin_Continue;
}

public Action Event_InfectedHurt(Event event, char[] event_name, bool dontBroadcast)
{
	int attacker = GetEventClient(event, "attacker");
	int damage = event.GetInt("amount");
	int damageType = event.GetInt("type");

	// Add hit
	switch(damageType)
	{
		case DMG_CLUB, DMG_BURN, DMG_PREVENT_PHYSICS_FORCE + DMG_BURN, DMG_DIRECT + DMG_BURN, DMG_BLAST_SURFACE: {} // Do nothing
		default: CallUpdateAgent(g_players[attacker], SRS_S_HIT, 1, false);
	}

	CallUpdateAgent(g_players[attacker], SRS_S_DMG, damage, false);

	return Plugin_Continue;
}

public Action Event_InfectedDeath(Event event, char[] event_name, bool dontBroadcast)
{
	int killer = GetEventClient(event, "attacker");
	int weaponId = event.GetInt("weapon_id");
	bool bHeadshot = event.GetBool("headshot");

	if (!IsValidClient(killer) || !IsSurvivor(killer)) return Plugin_Continue;

	// weapon_id 可能是 0~55 以外的值（特殊武器/载具/环境伤害），直接拿去索引武器名数组会读越界内存
	if (weaponId < 0 || weaponId >= sizeof(g_sWeaponNames))
		weaponId = 0;

	g_players[killer].weapon.id = weaponId;
	g_players[killer].weapon.UpdateName();
	g_players[killer].weapon.SetNameToPure();

	UpdateScore(g_players[killer], SRS_S_K_CI, SRS_S_K_CI_HS, bHeadshot);

	return Plugin_Continue;
}

public Action Event_WitchKilled(Event event, char[] event_name, bool dontBroadcast)
{
	int killer = GetEventClient(event, "userid");
	bool bHeadshot = event.GetBool("oneshot");

	if (!IsSurvivor(killer)) return Plugin_Continue;

	Format(g_players[killer].weapon.name, 32, g_players[killer].weapon.activeName);

	UpdateScore(g_players[killer], SRS_S_K_W, SRS_S_K_W_HS, bHeadshot);

	return Plugin_Continue;
}

public Action Event_TankKilled(Event event, char[] event_name, bool dontBroadcast)
{
	// int attacker = GetEventClient(event, "attacker");
	// int client = GetEventClient(event, "userid");

	return Plugin_Continue;
}

public Action Event_PlayerIncapacitated(Event event, char[] event_name, bool dontBroadcast)
{
	int attacker = GetEventClient(event, "attacker");
	int client = GetEventClient(event, "userid");

	if(IsInfected(attacker) && IsValidClient(attacker)) CallUpdateAgent(g_players[attacker], SRS_I_INCAPACITATE, 1, false);
	if(IsSurvivor(client) && IsValidClient(client)) CallUpdateAgent(g_players[client], SRS_S_INCAPACITATED, 1, false);

	return Plugin_Continue;
}

public Action Event_SurvivorRescued(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "rescuer");
	int target = GetEventClient(event, "victim");

	if(IsInfected(client) || IsInfected(target) || client == target) return Plugin_Continue;

	CallUpdateAgent(g_players[client], SRS_S_RESCUE, 1, false);
	CallUpdateAgent(g_players[target], SRS_S_RESCUED, 1, false);


	return Plugin_Continue;
}

public Action Event_ReviveSuccess(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	int target = GetEventClient(event, "subject");

	if(IsInfected(client) || IsInfected(target) || client == target) return Plugin_Continue;

	CallUpdateAgent(g_players[client], SRS_S_REVIVE, 1, false);
	CallUpdateAgent(g_players[target], SRS_S_REVIVED, 1, false);

	return Plugin_Continue;
}

public Action Event_DefibrillatorUsed(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	int target = GetEventClient(event, "subject");

	if(IsInfected(client) || IsInfected(target)) return Plugin_Continue;

	CallUpdateAgent(g_players[client], SRS_S_DEFIBRILLATE, 1, false);
	CallUpdateAgent(g_players[target], SRS_S_DEFIBRILLATED, 1, false);

	return Plugin_Continue;
}

public Action Event_AwardEarned(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	int award = event.GetInt("award");
	if (IsSurvivor(client))
	{
		if(award == 67) //Protect someone
		{
			CallUpdateAgent(g_players[client], SRS_S_PROTECT, 1, false);
		}
	}
	return Plugin_Continue;
}
// <------------------------------------------------------------ Survivor Hook
public Action Event_HealSuccess(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	int target = GetEventClient(event, "subject");

	CallUpdateAgent(g_players[client], SRS_S_MEDKIT, 1, false);

	if(client != target)
	{
		CallUpdateAgent(g_players[target], SRS_S_HEALED, 1, false);
		CallUpdateAgent(g_players[client], SRS_S_HEAL, 1, false);
	}

	if(client == target)
	{
		CallUpdateAgent(g_players[client], SRS_S_SELF_HEALED, 1, false);
	}


	return Plugin_Continue;
}

public Action Event_PillsUsed(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	CallUpdateAgent(g_players[client], SRS_S_PILLS, 1, false);

	return Plugin_Continue;
}

public Action Event_AdrenalineUsed(Event event, char[] event_name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	CallUpdateAgent(g_players[client], SRS_S_ADRENALINE, 1, false);

	return Plugin_Continue;
}

// Special Infected Hook ------------------------------------------------------------>
public Action Event_BoomerVomit(Event event, char[] event_name, bool dontBroadcast)
{
	// TODO: uipdate SRS data

	return Plugin_Continue;
}

public Action Event_LungePounce(Event event, char[] event_name, bool dontBroadcast)
{
	// TODO: uipdate SRS data

	return Plugin_Continue;
}

public Action Event_TongueGrab(Event event, char[] event_name, bool dontBroadcast)
{
	// TODO: uipdate SRS data

	return Plugin_Continue;
}

public Action Event_JockeyRide(Event event, char[] event_name, bool dontBroadcast)
{
	// TODO: uipdate SRS data

	return Plugin_Continue;
}

public Action Event_ChargerImpact(Event event, char[] event_name, bool dontBroadcast)
{
	// TODO: uipdate SRS data

	return Plugin_Continue;
}

public Action Event_ChargerPummel(Event event, char[] event_name, bool dontBroadcast)
{
	// TODO: uipdate SRS data

	return Plugin_Continue;
}

public Action Event_SIBurned(Event event, char[] event_name, bool dontBroadcast)
{
	// TODO: uipdate SRS data

	return Plugin_Continue;
}
// <------------------------------------------------------------ Special Infected Hook

// Survivor/Special Infected Hook ------------------------------------------------------------>
public Action Event_PlayerDeath(Event event, char[] event_name, bool dontBroadcast)
{
	int victim = GetEventClient(event, "userid");
	int killer = GetEventClient(event, "attacker");
	if(IsInfected(victim))
	{
		CallUpdateAgent(g_players[victim], SRS_I_DEATH, 1, false);
	}
	else
	{
		CallUpdateAgent(g_players[victim], SRS_S_DEATH, 1, false);
	}
	if(IsSurvivor(victim) && IsSurvivor(killer)) CallUpdateAgent(g_players[victim], SRS_S_TEAMKILL, 1, false);

	if (IsSurvivor(killer) && IsInfected(victim))
	{
		bool bHeadshot = event.GetBool("headshot");

		event.GetString("weapon", g_players[killer].weapon.name, 32);
		g_players[killer].weapon.SetNameToPure();

		// m_zombieClass: 1=smoker ... 7=tank，8=witch。
		// 原代码直接用 zClass-1 做下标，遇到失效实体(zClass=0) 或 witch(8) 会算到 SRS_S_K_SK-1 / SRS_S_K_T+1，
		// 也就是把分数写进相邻的统计项里。这里夹到 1..7。
		int zClass = IsValidClient(victim)? GetEntProp(victim, Prop_Send, "m_zombieClass"): 1;
		if (zClass < 1) zClass = 1;
		if (zClass > 7) zClass = 7;

		UpdateScore(g_players[killer], SRS_S_K_SK + zClass-1, SRS_S_K_SK_HS + zClass-1, bHeadshot);
	}
	else if(IsInfected(killer) && IsSurvivor(victim))
	{
		CallUpdateAgent(g_players[victim], SRS_I_KILL, 1, false);
	}
	return Plugin_Continue;
}

public Action Event_PlayerHurt(Event event, char[] event_name, bool dontBroadcast)
{
	int attacker = GetEventClient(event, "attacker");
	int victim = GetEventClient(event, "userid");
	int damage = event.GetInt("dmg_health");

	event.GetString("weapon", g_players[attacker].weapon.name, 32);
	g_players[attacker].weapon.SetNameToPure();

	// CPrintToChat(attacker, "%s", g_players[attacker].weapon.name);

	CallUpdateAgent(g_players[victim], SRS_S_HURT, damage, false);

	if(IsSurvivor(attacker) && IsInfected(victim))
	{
		if(g_players[attacker].weapon.IsGunOrMelee()) CallUpdateAgent(g_players[attacker], SRS_S_HIT, 1, false);
		CallUpdateAgent(g_players[attacker], SRS_S_DMG, damage, false);
	}
	return Plugin_Continue;
}
// <------------------------------------------------------------ Survivor/Special Infected Hook

// Common Hook ------------------------------------------------------------>
public Action Event_RoundEnd(Event event, char[] event_name, bool dontBroadcast)
{
	g_iCISpawnTime = 0.0;
	g_bReady = false;
	// 不做任何数据库操作：数据只在玩家退出服务器时保存（OnClientDisconnect）
	return Plugin_Continue;
}

public Action Event_RoundStart(Event event, char[] event_name, bool dontBroadcast)
{
	//ClearAll();
	/*
	for(int i=1; i<=MaxClients ; i++)
	{
		if(IsValidClient(i) && !IsFakeClient(i)) CallDBAgent(DBA_LOAD, i); // Refresh the ranking.
	}
	// LoadTop10
	CallDBAgent(DBA_TOP10, 0);
	*/

	// 开局存档：回合开始时把在线玩家登记进存档队列，形成新存档点。
	// 注意这里是"排队"而不是立刻 Query —— 8 个人就是 8 条 109 列 UPDATE，同一帧砸下去会直接把写线程打满。
	int savedCount = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && g_players[i].steamId[0] != '\0')
		{
			Save(i);
			// 上回合刷到的分数可能刚好过门槛：每回合开头按当前配置再判一次（给 / 收都由它统一处理）
			//ApplyScoreAdmin(i);
			savedCount++;
		}
	}

	if (g_hCvar_debug_log.BoolValue && savedCount > 0)
		LogMessage("[SRS] 开局存档：%d 人已进入存档队列", savedCount);

	return Plugin_Continue;
}

public Action Event_PlayLeftCheckpoint(Event event, char[] event_name, bool dontBroadcast)
{
	if(!g_bReady)
	{
		int client = GetEventClient(event, "userid");
		if(IsSurvivor(client))
		{
			g_bReady = true;
			SpawnCI();
		}
	}
	return Plugin_Continue;
}
// <------------------------------------------------------------ Common Hook

public void SaveAll()
{
	for(int i=1; i<=MaxClients ; i++)
		Save(i);
}

public void Save(int client)
{
	if(IsValidClientAndHuman(client) && g_players[client].steamId[0] != '\0'
		&& g_players[client].fPlayedTime[SRS_TYPE_DB] > 50.0 && g_players[client].fScore[SRS_TYPE_DB] > 30.0)
	{
		// 只登记排队，真正写库交给 Timer_SavePump 限速执行。
		// 回合开始/全员存档时一次会来 N 个人，直接 Query 就是 N 条 109 列 UPDATE 砸在同一帧。
		QueueSave(client);
	}
}

public void ClearAll()
{
	for(int i=1; i<=MaxClients ; i++)
	{
		Reset(g_players[i], true);
	}
}

public void Reset(Player p, bool bBot)
{
	if(!IsValidClientIndex(p.id)) return;
	p.iPanelSRSType = 0;
	p.iPanelTarget = 0;
	p.iPanelSRSType = SRS_TYPE_MVP;

	p.iPanelType = PT_ME;
	// 这一行原来被注释掉了：槽位复用后 bPanel 还是上一位玩家的 true，
	// FrameMove 会以为新玩家开着面板，一直重画/重发面板。
	p.bPanel = false;
	p.bFired = false;
	p.bMVPSelecting = true;
	p.bAutoOpen = 0;

	if(IsValidClient(p.id))
	{
		GetClientName(p.id, p.name, MAX_NAME_LENGTH);
		GetClientAuthId(p.id, AuthId_Steam2, p.steamId, 32);
	}
	else
	{
		Format(p.name, MAX_NAME_LENGTH, "");
		Format(p.steamId, 32, "");
	}

	p.sCreatedDate[0] = '\0';
	p.sUpdatedDate[0] = '\0';

	p.fPanelRefreshTime = 0.0;
	p.fLastScore = 0.0;
	p.fExScore = 0.0;
	p.fMaxScore = 0.0;

	for(int i=0; i<PG_SIZE ; i++)
	{
		p.iPanelPage[i] = 0;
	}

	for(int i=0; i<ET_SIZE ; i++)
	{
		p.bET[i] = false;
	}

	// SRS reset
	int start = bBot? SRS_TYPE_MVP_BOT: SRS_TYPE_MVP;
	for(int i= start; i<SRS_TYPE_SIZE; i++)
	{
		p.fScore[i] = 0.0;
		p.rank[i] = 0;
		p.fPlayedTime[i] = 0.0;

		for(int j=0; j<SRS_CODE_SIZE; j++) g_iSRSs[p.id][i][j] = 0;
	}
}

public void RefreshGameSetting()
{
	g_gameSetting.Refresh();

	// 列表外的模式（mutation / custom 等）匹配不到时保持上一个有效值（默认 coop），
	// 绝不把 g_cvGamemode 留成 null —— 一旦为 null，CountScore()/FrameMove 取 .FloatValue 会抛 Invalid Handle。
	for(int i=0; i< sizeof(g_sGamemodes); i++)
	{
		if(StrEqual(g_gameSetting.mode, g_sGamemodes[i], false))
		{
			g_cvGamemode = g_hCvar_gamemodes[i];
			break;
		}
	}

	for(int i=0; i<sizeof(g_sDifficulties); i++)
	{
		if(StrEqual(g_gameSetting.difficulty, g_sDifficulties[i], false))
		{
			g_cvDifficulty = g_hCvar_difficulties[i];
			break;
		}
	}

	if (g_cvGamemode == null)   g_cvGamemode = g_hCvar_gamemodes[1];
	if (g_cvDifficulty == null) g_cvDifficulty = g_hCvar_difficulties[1];
}

public void GetScoreStatus(char[] buffer, int size)
{
	// 原实现把 z_difficulty 的值直接当格式串用（Format(buffer, size, difficulty)），
	// 值里一旦出现 % 就会触发格式化越界。这里改成先 strcopy 再拼。
	char sDiff[32];
	strcopy(sDiff, sizeof(sDiff), g_gameSetting.difficulty);
	if (sDiff[0] == '\0') strcopy(sDiff, sizeof(sDiff), "normal");
	sDiff[0] = CharToUpper(sDiff[0]);

	float fDifficulty = g_cvDifficulty != null? g_cvDifficulty.FloatValue: 1.0;
	float fGamemode   = g_cvGamemode != null? g_cvGamemode.FloatValue: 1.0;

	Format(buffer, size, "%s: %.1fx Score", sDiff, fDifficulty * fGamemode);
}

public int GetSRSWeaponId(const Player p, bool bActive)
{
	if(!IsSurvivor(p.id))return SRS_S_K_NONE;

	if(bActive)
	{
		if(p.weapon.IsGunOrMelee(true))
		{
			for(int i=0; i<sizeof(g_iSRSWeaponCodes); i++)
				if(StrEqual(p.weapon.activeName, g_sWeapons[i], false)) return g_iSRSWeaponCodes[i];

			// 每次击杀/面板刷新都会调到这里，武器表里没有的自定义武器会无限刷日志，改到 debug 开关下
			if (g_hCvar_debug_log.BoolValue)
				LogError("Active Weapon \"%s\" not found. (Use none weapon to count score)", p.weapon.activeName);
		}
	}
	else if(p.weapon.IsGunOrMelee())
	{
		for(int i=0; i<sizeof(g_iSRSWeaponCodes); i++)
			if(StrEqual(p.weapon.name, g_sWeapons[i], false)) return g_iSRSWeaponCodes[i];

		if (g_hCvar_debug_log.BoolValue)
			LogError("Weapon \"%s\" not found. (Use none weapon to count score)", p.weapon.name);
	}

	return SRS_S_K_NONE;
}

public void OpenPanel(Player p)
{
	p.fPanelRefreshTime = 1.0;
	OpenSRSPanel(p, p, g_iSRSs);
}

public Action HandleCmdSRS(int client, int args)
{
	// 控制台/服务器执行时必须直接忽略：client==0 时 g_players[0] 虽然下标合法，
	// 但 panel.Send(0, ...) 会把客户端 0 当成真实玩家处理
	if (client < 1 || client > MaxClients || !IsClientInGame(client) || IsFakeClient(client))
		return Plugin_Handled;

	CloseSRSPanel(g_players[client]);
	g_players[client].iPanelType = PT_ME;
	OpenPanel(g_players[client]);
	return Plugin_Handled;
}


public Action HandleCmdTop10(int client, int args)
{
	if (client < 1 || client > MaxClients || !IsClientInGame(client) || IsFakeClient(client))
		return Plugin_Handled;

	// 按需加载：整个会话只查一次库，之后全部走内存缓存（中途零 DB 读写）
	if (!g_bTop10Loaded)
	{
		// 已经有人在查了就别再发一条同样的 SELECT（几个人同时打 sm_top10 会并发打库）
		if (!g_bTop10Loading)
		{
			if (g_db == null)
			{
				PrintToChat(client, "\x05[SRS] 数据库还没连上，稍后再试。");
				return Plugin_Handled;
			}
			g_bTop10Loading = true;
			CallDBAgent(DBA_TOP10, 0);
		}
		PrintToChat(client, "\x05[SRS] 排行榜加载中，请稍候...");
		// 原来的写法先把 g_bTop10Loaded 置 true 再查库，查询一旦失败排行榜就永久空白；
		// 这里改成"查询成功才算加载完"，并且定时器会轮询重试，不再假设 0.8 秒一定够。
		g_iTop10OpenRetry[client] = 0;
		CreateTimer(0.5, Timer_OpenTop10, GetClientUserId(client));
		return Plugin_Handled;
	}
	g_players[client].iPanelPage[PG_TOP10] = 0;
	g_players[client].iPanelType = PT_TOP10;
	OpenTop10ListPanel(g_players[client]);
	return Plugin_Handled;
}

public Action Timer_OpenTop10(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client <= 0 || !IsClientInGame(client)) return Plugin_Stop;

	if (!g_bTop10Loaded)
	{
		// 查询还没回来（首查/慢盘）：继续等，最多 10 秒
		if (g_iTop10OpenRetry[client]++ < 20)
		{
			CreateTimer(0.5, Timer_OpenTop10, userid);
			return Plugin_Stop;
		}
		PrintToChat(client, "\x05[SRS] 排行榜读取超时，请稍后再试。");
		g_iTop10OpenRetry[client] = 0;
		g_bTop10Loading = false;   // 别让"加载中"这个锁永远卡住，允许下次重新发起查询
		return Plugin_Stop;
	}

	g_players[client].iPanelPage[PG_TOP10] = 0;
	g_players[client].iPanelType = PT_TOP10;
	OpenTop10ListPanel(g_players[client]);
	return Plugin_Stop;
}


// ====================================================================================================
//					pan0s | FrameMove Timer
// ====================================================================================================
public Action FrameMove(Handle timer)
{
	if (g_bMapChanging) return Plugin_Continue;

	float frameMoveTime = g_hCvar_frame_move_time.FloatValue;
	if (frameMoveTime <= 0.0) frameMoveTime = 0.1;

	// Refresh Game settings timer
	float defaultTime = g_hCvar_refresh_game_settings_time.FloatValue;
	if(defaultTime > 0.0)
	{
		if(g_iRefreshTime > 0.0) g_iRefreshTime -= frameMoveTime;
		else
		{
			g_iRefreshTime = defaultTime;
			RefreshGameSetting();
		}
	}

	int humanNum = 0;

	// MVP 名次不必每 0.1 秒排一次：原写法每秒允许 10 次 65 元素排序，
	// 比较函数里全是 IsFakeClient/GetClientTeam 这种 native 调用，开销白白扔在主线程上。
	// 这里降到每秒 1 次。
	static float fMvpTimer = 0.0;
	fMvpTimer += frameMoveTime;
	bool bRefreshMvp = (fMvpTimer >= 1.0);
	if (bRefreshMvp)
	{
		fMvpTimer = 0.0;
		GetMvp(g_iClients, g_fScores, MaxClients+1);
	}

	for(int i=1; i<=MaxClients ; i++)
	{
		if(!IsValidClient(i)) continue;

		if(!IsFakeClient(i)) humanNum++;

		if(bRefreshMvp)
		{
			for(int x=0; x<MaxClients; x++)
			{
				if(g_iClients[x] == i)
				{
					if(IsFakeClient(i)) g_players[i].rank[SRS_TYPE_MVP_BOT] = x+1;
					else g_players[i].rank[SRS_TYPE_MVP] = x+1;
					break;
				}
			}
		}

		if(GetClientTeam(i) != TEAM_SPECTATOR)
			for(int x = SRS_TYPE_MVP; x<=SRS_TYPE_DB; x++) g_players[i].fPlayedTime[x] += frameMoveTime;

		g_players[i].id = i;
		g_players[i].weapon.client = i;

		// Combo 计时必须每 tick 走（纯内存操作，开销可忽略）
		if(g_players[i].combo.fTime > 0.0)
			g_players[i].combo.fTime -= frameMoveTime;
		else
		{
			g_players[i].combo.iCount = 0;
			g_players[i].combo.fPercentage = 0.0;
		}

		// 下面这些只有"玩家正看着自己的面板"时才有意义：
		// 取当前武器类名、再和 42 个武器名逐个 StrEqual，每 tick 对每个玩家做一遍纯属浪费。
		if(!g_players[i].bPanel || g_players[i].iPanelType != PT_ME)
			continue;

		g_players[i].weapon.UpdateActiveName();

		float fp = g_players[i].combo.fPercentage > 0.0? g_players[i].combo.fPercentage: 1.0;
		int srsWeapon = GetSRSWeaponId(g_players[i], true);
		float weaponScore = IsSurvivor(i)? g_hCvar_scores[srsWeapon].FloatValue: 1.0;
		float gameMode = g_cvGamemode != null? g_cvGamemode.FloatValue: 1.0;
		float diff     = g_cvDifficulty != null? g_cvDifficulty.FloatValue: 1.0;
		g_players[i].fExScore = (fp * gameMode * diff * weaponScore -1) * 100.0;

		// 面板自动刷新：一次刷新 = 20 行字符串拼装 + 一次网络发送，所以按 srs_combo_level_refresh_time 限速
		float interval = g_hCvar_panel_refresh_time.FloatValue;
		if (interval < 0.2) interval = 0.2;

		g_players[i].fPanelRefreshTime += frameMoveTime;
		if(g_players[i].fPanelRefreshTime >= interval)
		{
			g_players[i].fPanelRefreshTime = 0.0;
			RedrawPanel(i);
		}
	}

	if(g_bReady)
	{
		g_iCISpawnTime += frameMoveTime;

		if(g_hCvar_extra_ci_spawn_time.FloatValue == 0.0)
		{
			float time = 60.0 -(humanNum*3);
			float mTime = time <= 30.0? 10.0: time;
			if(g_iCISpawnTime >= mTime)
			{
				g_iCISpawnTime = 0.0;
				SpawnCI();
			}
		}
		else
		{
			if(g_iCISpawnTime >= g_hCvar_extra_ci_spawn_time.FloatValue)
			{
				g_iCISpawnTime = 0.0;
				SpawnCI();
			}
		}
	}
	return Plugin_Continue;
}

//
// ====================================================================================================
//					pan0s | Panel UI
// ====================================================================================================
public void GetKillSI(const Player pMe, const Player p, int[][] killSI, int[] totalKSI, int[][][] srsEntity)
{
	for(int i=SRS_S_K_SK; i<=SRS_S_K_T; i++)
	{
		if(i== SRS_S_K_W_OS) continue;
		killSI[0][i] = srsEntity[p.id][pMe.iPanelSRSType][i];
		killSI[1][i] = srsEntity[p.id][pMe.iPanelSRSType][i + SRS_S_K_SK_HS -1];
		totalKSI[0] += killSI[0][i];
		totalKSI[1] += killSI[1][i];
	}
}

public void ConvertSecondToTime(float fSeconds, char[] buffer, int size)
{
	int seconds = RoundToFloor(fSeconds)
	int hours = seconds / 3600;
	int mins = seconds / 60 % 60;
	int secs = seconds % 60;
	Format(buffer, size,  "%02d:%02d:%02d", hours, mins, secs);

}

// public float GetAccuracy(const Player p, const int[][][] srsEntity)
// {
// 	int shot = srsEntity[p.id][p.iPanelSRSType][SRS_S_SHOT];
// 	int hit = srsEntity[p.id][p.iPanelSRSType][SRS_S_HIT];
// 	return shot > 0.0? 1.0 * (hit) / (shot) * 100: 0.0;
// }

public void ConvertTimeToSymbol(float time, char[] buffer, int size)
{
	// 同样的问题：没清空 buffer + "%s|" 自拼接。改成从空串开始追加，并且加上上限防止刷屏。
	buffer[0] = '\0';
	int max = size - 1;
	int count = 0;
	while(time > 0.0 && count < max)
	{
		if(StrCat(buffer, size, "|") <= 0) break;
		time -= 0.4;
		count++;
	}
}

public void DrawPrev(Panel panel, Player p, bool bBack)
{
	char line[32];
	panel.CurrentKey = 8;
	if(bBack) Format(line, sizeof(line), "%T", "BACK", p.id);
	else Format(line, sizeof(line), "%T", "PREV_PAGE", p.id);
	panel.DrawItem(line);
}

public void DrawNext(Panel panel, Player p)
{
	char line[32];
	panel.CurrentKey = 9;
	Format(line, sizeof(line), "%T", "NEXT_PAGE", p.id);
	panel.DrawItem(line);
}

public void DrawClose(Panel panel, Player p)
{
	char line[32];
	panel.CurrentKey = 10;
	Format(line, sizeof(line), "%T", "CLOSE", p.id);
	panel.DrawItem(line);
}
public void OpenSRSPanel(Player pMe, Player p, int[][][] srsEntity)
{
	if(!IsValidClient(pMe.id) || IsFakeClient(pMe.id)) return;
	pMe.bPanel = true;
	pMe.fPanelRefreshTime = 0.0;

	char line[512];
	int lastPage = 2;

	Panel panel = new Panel();

	char targetName[MAX_NAME_LENGTH];
	char rank[10];
	if(pMe.iPanelType == PT_MVP && IsFakeClient(p.id))
	{
		if(pMe.iPanelSRSType == SRS_TYPE_DB_BOT) Format(rank, sizeof(rank), "BOT");
		else Format(rank, sizeof(rank), "%d", p.rank[pMe.iPanelSRSType]);
		Format(targetName, sizeof(targetName), "%N", p.id);
	}
	else
	{
		Format(rank, sizeof(rank), "%d", p.rank[pMe.iPanelSRSType]);
		Format(targetName, sizeof(targetName), "%s", p.name);
	}

	Format(line, sizeof(line), "      -= #%s %s %T =-      ", rank, targetName, "INFO", pMe.id);
	panel.SetTitle(line);

	// 第 1 项：切换"本局统计 / 存档统计"。
	// 原代码在这里直接调用了 CloseSRSPanel()，等于面板刚画出来就把 bPanel、页码、折叠状态全清空，
	// 结果自动刷新和折叠按钮全部失效，还会在每帧重建面板时反复重置玩家状态。
	Format(line, sizeof(line), "本局 / 存档 数据切换");
	panel.DrawItem(line);
	panel.DrawText(" ");


	if(pMe.iPanelPage[PG_PANEL] == 0)
	{
		int shot = srsEntity[p.id][pMe.iPanelSRSType][SRS_S_SHOT];
		int hit = srsEntity[p.id][pMe.iPanelSRSType][SRS_S_HIT];
		float accuracy = shot > 0.0? 1.0 * (hit) / (shot) * 100: 0.0;

		float score = p.fScore[pMe.iPanelSRSType];

		int killCI =  srsEntity[p.id][pMe.iPanelSRSType][SRS_S_K_CI];
		int killCI_HS =  srsEntity[p.id][pMe.iPanelSRSType][SRS_S_K_CI_HS];

		int KSI[2][SRS_S_K_T+1];
		int totalKSI[2];
		GetKillSI(pMe, p, KSI, totalKSI, srsEntity);

		char timeSymbol[128];
		ConvertTimeToSymbol(p.combo.fTime, timeSymbol, 128);

		// float weaponExScore;
		// char wActiveName[32];
		// if(TranslationPhraseExists(p.weapon.activeName)) Format(wActiveName, sizeof(wActiveName), "%T", p.weapon.activeName, pMe.id);
		// else Format(wActiveName, sizeof(wActiveName), "-");

		char levelSymbol[127];
		GetLevelSymbol(p, levelSymbol, sizeof(levelSymbol));

		// if(weaponExScore>0.0) Format(line, sizeof(line), "☼ %T: %s (+%.2f%%)", "USING", pMe.id, wActiveName, pMe.id, weaponExScore);
		// else Format(line, sizeof(line), "☼ %T: %s (%.2f%%)", "USING", pMe.id, wActiveName, pMe.id, weaponExScore);
		// panel.DrawText(line);


		Format(line, sizeof(line), "☼ %T: %.2f", "SCORE", pMe.id, score);
		panel.DrawText(line);

		if(pMe.iPanelSRSType == SRS_TYPE_DB || pMe.iPanelSRSType == SRS_TYPE_DB_BOT)
		{
			Format(line, sizeof(line), "├ %T", "HIGHEST_SCORE_ADDED", pMe.id ,p.fMaxScore);
			panel.DrawText(line);

			Format(line, sizeof(line), "└ %T",  "HIGHEST_COMBO", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_H_MX_CB]);
			panel.DrawText(line);
		}
		else
		{
			Format(line, sizeof(line), "├ %s%.2f (%s%.2f%%) %s", p.fLastScore>0.0? "+": "", p.fLastScore, p.fExScore>0.0? "+": "", p.fExScore, levelSymbol);
			panel.DrawText(line);

			Format(line, sizeof(line), "└ %T",  "COMBO", pMe.id, timeSymbol, p.combo.iCount, p.combo.iCount>1? "s":"");
			panel.DrawText(line);
		}

		panel.DrawText(" ");

		Format(line, sizeof(line), "%T", "FIRE_STATISTIC", pMe.id);
		panel.DrawItem(line, ITEMDRAW_DEFAULT);

		Format(line, sizeof(line), "%s %T: %.1f%%", !pMe.bET[ET_DMG]? "└": "├", "ACCURACY", pMe.id, accuracy);
		panel.DrawText(line);

		if(pMe.bET[ET_DMG])
		{

			Format(line, sizeof(line), "├ %T: %d  %T: %d", "SRS_S_SHOT", pMe.id, shot, "SRS_S_HIT", pMe.id, hit);
			panel.DrawText(line);
			Format(line, sizeof(line), "└ %T: %d", "SRS_S_DMG", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_DMG]);
			panel.DrawText(line);
		}

		panel.DrawText(" ");

		Format(line, sizeof(line), "%T:", "KILL_STATISTIC", pMe.id);
		panel.DrawItem(line, ITEMDRAW_DEFAULT);

		Format(line, sizeof(line), "%s %T: %d/%d  %T: %d/%d", !pMe.bET[ET_KILL]?"└": "├", "SPECIAL", pMe.id, totalKSI[0], totalKSI[1], "COMMON", pMe.id, killCI, killCI_HS);
		panel.DrawText(line);

		if(pMe.bET[ET_KILL])
		{
			// 原实现用 "%s%s..." 把自己当输入反复拼接（未定义行为），而且自增计数写得很乱，
			// 这里改成"每 3 个特感一行"，用 StrCat 从空串拼。
			int si = 0;
			char row[256];
			char piece[64];

			for(int i=SRS_S_K_SK; i <= SRS_S_K_T; i++)
			{
				int off = i - SRS_S_K_SK;
				if(off % 3 == 0)
				{
					if(off + 3 > (SRS_S_K_T - SRS_S_K_SK + 1)) Format(row, sizeof(row), "└ ");
					else Format(row, sizeof(row), "├ ");
				}

				Format(piece, sizeof(piece), "%s: %d/%d  ", g_sSRSSIName[si++], KSI[0][i], KSI[1][i]);
				StrCat(row, sizeof(row), piece);

				if(off % 3 == 2 || i == SRS_S_K_T)
					panel.DrawText(row);
			}
		}

		panel.DrawText(" ");

		if(pMe.iPanelType == PT_ME)
		{
			Format(line, sizeof(line), "%s%T", !pMe.bET[ET_OPTIONS]?"其他": "其他", "OPTIONS", pMe.id);
			panel.DrawItem(line);
			if(pMe.bET[ET_OPTIONS])
			{
				//5
				Format(line, sizeof(line), "出门近战");
				panel.DrawItem(line);
				//6
				Format(line, sizeof(line), "购物商店");
				panel.DrawItem(line);
				//7
				Format(line, sizeof(line), "天梯排行");
				panel.DrawItem(line);
			}
			panel.DrawText(" ");
		}
		if(pMe.iPanelType == PT_MVP || pMe.iPanelType == PT_TOP10) DrawPrev(panel, pMe, true);
		DrawNext(panel, pMe);
	}
	else if(pMe.iPanelPage[PG_PANEL] == 1)
	{
		// 2
		Format(line, sizeof(line), "%T", "ITEMS_USED", pMe.id);
		panel.DrawItem(line);
		Format(line, sizeof(line), "%s %d %T %d %T", !pMe.bET[ET_USED] ?"└": "├", srsEntity[p.id][pMe.iPanelSRSType][SRS_S_MEDKIT], "first_aid_kit", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_PILLS], "pain_pills", pMe.id);
		panel.DrawText(line);
		if(pMe.bET[ET_USED])
		{
			Format(line, sizeof(line), "├ %d %T %d %T", srsEntity[p.id][pMe.iPanelSRSType][SRS_S_ADRENALINE], "adrenaline", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_TH_PIPE], "pipe_bomb", pMe.id);
			panel.DrawText(line);
			Format(line, sizeof(line), "└ %d %T %d %T", srsEntity[p.id][pMe.iPanelSRSType][SRS_S_TH_MOLO], "molotov", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_TH_VOMITJAR], "vomitjar", pMe.id);
			panel.DrawText(line);
		}

		// 3
		panel.DrawText(" ");
		Format(line, sizeof(line), "%T", "HEALTH_INFO", pMe.id);
		panel.DrawItem(line);
		Format(line, sizeof(line), "%s %T: %d  %T: %d", !pMe.bET[ET_HEALTH] ?"└": "├", "SRS_S_DEATH", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_DEATH], "SRS_S_INCAPACITATED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_INCAPACITATED]);
		panel.DrawText(line);
		if(pMe.bET[ET_HEALTH])
		{
			Format(line, sizeof(line), "├ %T: %d %T: %d", "SRS_S_REVIVED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_REVIVED], "SRS_S_RESCUED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_RESCUED]);
			panel.DrawText(line);
			Format(line, sizeof(line), "├ %T: %d %T: %d", "SRS_S_HEALED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_HEALED], "SRS_S_SELF_HEALED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_SELF_HEALED]);
			panel.DrawText(line);
			Format(line, sizeof(line), "└ %T: %d %T: %d", "SRS_S_DEFIBRILLATED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_DEFIBRILLATED], "SRS_S_HURT", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_HURT]);
			// Format(line, sizeof(line), "├ %T: %d %T: %d", "SRS_S_DEFIBRILLATED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_DEFIBRILLATED], "SRS_S_PROTECTED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_PROTECTED]);
			panel.DrawText(line);
			// Format(line, sizeof(line), "└ %T: %d", "SRS_S_HURT", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_HURT]);
			// panel.DrawText(line);
		}

		// 4
		panel.DrawText(" ");
		Format(line, sizeof(line), "%T", "HELP_INFO", pMe.id);
		panel.DrawItem(line);
		Format(line, sizeof(line), "%s %T: %d %T: %d", !pMe.bET[ET_HELP] ?"└": "├", "SRS_S_HEAL", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_HEAL], "SRS_S_REVIVE", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_REVIVE]);
		panel.DrawText(line);
		if(pMe.bET[ET_HELP])
		{
			Format(line, sizeof(line), "├ %T: %d %T: %d", "SRS_S_DEFIBRILLATE", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_DEFIBRILLATE], "SRS_S_RESCUE", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_RESCUE]);
			panel.DrawText(line);
			Format(line, sizeof(line), "└ %T: %d", "SRS_S_PROTECT", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_PROTECT]);
			panel.DrawText(line);
		}

		panel.DrawText(" ");

		DrawPrev(panel, pMe, false);
		DrawNext(panel, pMe);
	}
	// else if(pMe.iPanelPage[PG_PANEL] == 2)
	// {
	// 	Format(line, sizeof(line), "%T", "HURT_STATISTIC", pMe.id);
	// 	panel.DrawItem(line);
	// 	Format(line, sizeof(line), "%s %T: %d", !pMe.bET[ET_HURT] ?"└": "├", "SRS_S_HURT", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_HURT]);
	// 	panel.DrawText(line);

	// 	// if(pMe.bET[ET_HURT])
	// 	{
	// 		int otherHurt = 0;
	// 		Format(line, sizeof(line), "├ %T: %d %T: %d", "OTHER_HURT", pMe.id, otherHurt, "SRS_S_J_RIDE", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_J_RIDE]);
	// 		panel.DrawText(line);
	// 		Format(line, sizeof(line), "├ %T: %d %T: %d", "SRS_S_C_CARRY", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_C_CARRY], "SRS_S_C_PUMMEL", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_C_PUMMEL]);
	// 		panel.DrawText(line);
	// 		Format(line, sizeof(line), "├ %T: %d %T: %d", "SRS_S_SK_POUNCE", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_SK_POUNCE], "SRS_S_H_PUNCHED", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_H_PUNCHED]);
	// 		panel.DrawText(line);
	// 		Format(line, sizeof(line), "└ %T: %d %T: %d", "SRS_S_ST_DMG", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_ST_DMG], "SRS_S_B_NOW_IT", pMe.id, srsEntity[p.id][pMe.iPanelSRSType][SRS_S_B_NOW_IT]);
	// 		panel.DrawText(line);
	// 	}

	// 	DrawPrev(panel, pMe, false);
	// 	DrawNext(panel, pMe);
	// }
	else if(pMe.iPanelPage[PG_PANEL] == lastPage)
	{
		// 2
		Format(line, sizeof(line), "%T", "DATETIME_INFO", pMe.id);
		panel.DrawItem(line);
		char playedTime[32];
		ConvertSecondToTime(p.fPlayedTime[pMe.iPanelSRSType], playedTime, sizeof(playedTime));

		Format(line, sizeof(line), "%s %T: %s", pMe.bET[ET_DATE] ?"└": "├", "PLAYED_TIME", pMe.id, playedTime);
		panel.DrawText(line);
		if(!pMe.bET[ET_DATE]) // default extend
		{
			Format(line, sizeof(line), "├ %T: %s", "JOIN_DATE", pMe.id, p.sCreatedDate[0]== '\0'? "-":p.sCreatedDate);
			panel.DrawText(line);
			Format(line, sizeof(line), "└ %T: %s", "UPDATE_DATE", pMe.id, p.sUpdatedDate[0]== '\0'? "-":p.sUpdatedDate);
			panel.DrawText(line);
		}

		panel.DrawText(" ");
		panel.DrawText("===========================");
		panel.DrawText(" ");
		panel.DrawText("          Statistic Ranking System          ");
		Format(line, sizeof(line), "                Version: %s      ", PLUGIN_VERSION);
		panel.DrawText(line);
		panel.DrawText("简简单单的药役: 1.12.233.203:27015");
		panel.DrawText("猫东西和狗南北: 1.94.130.231:27015");
		panel.DrawText(" ");
		DrawPrev(panel, pMe, false);
	}
	DrawClose(panel, pMe);

	panel.Send(pMe.id, HandlePanelSelected, MENU_TIME_FOREVER);
	delete panel;
}

public void ExtendSRS(Player p, int[] etCodes)
{
	int page = p.iPanelPage[PG_PANEL];
	if(page < 0 || page >= 3) return;
	if(etCodes[page] == -1) return;

	p.bET[etCodes[page]] = !p.bET[etCodes[page]];
	// 面板重画由调用方（HandlePanelSelected → RedrawPanel）统一负责，这里不再自己弹一次，
	// 否则一次按键会连发两个面板
}

public void CloseSRSPanel(Player p)
{
	p.iPanelSRSType = SRS_TYPE_DB;
	p.iPanelPage[PG_PANEL] = 0;
	p.fPanelRefreshTime = 0.0;
	p.bPanel = false;
	for(int i =0; i<ET_SIZE; i++) p.bET[i] = false;
}

public void SwitchSRSPanelType(Player p)
{
	if(p.iPanelType == PT_MVP && IsFakeClient(p.iPanelTarget)) p.iPanelSRSType = p.iPanelSRSType  == SRS_TYPE_MVP_BOT? SRS_TYPE_DB_BOT: SRS_TYPE_MVP_BOT;
	else p.iPanelSRSType = p.iPanelSRSType  == SRS_TYPE_MVP? SRS_TYPE_DB: SRS_TYPE_MVP;
}

/**
* Menu Callback Handler for Show Player Rank panel
*/
public int HandlePanelSelected(Menu menu, MenuAction action, int client, int selectedIndex)
{
	if (client < 1 || client > MaxClients) return 0;

	switch(action)
	{
		case MenuAction_End:
		{
			// 面板句柄由 OpenSRSPanel() 负责 delete，这里再 delete 就是二次释放
			// （控制台会刷 Handle double free，严重时直接把插件崩掉）
		}
		case MenuAction_Select:
		{
			switch(selectedIndex)
			{
				case 1:
				{
					// 切换"本局统计 / 存档统计"，然后立刻重画（原来要等 FrameMove，切了像没反应）
					SwitchSRSPanelType(g_players[client]);
					RedrawPanel(client);
				}
				case 2:
				{
					int etCodes[] = {ET_DMG, ET_USED, ET_DATE,};
					ExtendSRS(g_players[client], etCodes);
					RedrawPanel(client);
				}
				case 3:
				{
					int etCodes[] = {ET_KILL, ET_HEALTH, -1};
					ExtendSRS(g_players[client], etCodes);
					RedrawPanel(client);
				}
				case 4:
				{
					int etCodes[] = {ET_OPTIONS, ET_HELP, -1};
					ExtendSRS(g_players[client], etCodes);
					RedrawPanel(client);
				}
				case 5:
				{
					CloseSRSPanel(g_players[client]);
					MenuFunc_AddStatus(client);
				}
				case 6:
				{
					CloseSRSPanel(g_players[client]);
					ShowMenu(client);
				}
				case 7:
				{
					CloseSRSPanel(g_players[client]);
					HandleCmdTop10(client, 0);
				}
				case 8:
				{
					if(g_players[client].iPanelPage[PG_PANEL] == 0)
					{
						if(g_players[client].iPanelType == PT_TOP10)
						{
							g_players[client].iPanelTarget = 0;   // 回到列表页，必须清掉选中的行
							OpenTop10ListPanel(g_players[client]);
						}
						else if(g_players[client].iPanelType == PT_MVP)
						{
							g_players[client].bMVPSelecting = true;
						}
					}
					else
					{
						if(--g_players[client].iPanelPage[PG_PANEL] < 0)
							g_players[client].iPanelPage[PG_PANEL] = 0;
						RedrawPanel(client);
					}
				}
				case 9:
				{
					if(++g_players[client].iPanelPage[PG_PANEL] > 2)
					{
						g_players[client].iPanelPage[PG_PANEL] = 2;
						return 0;
					}
					RedrawPanel(client);
				}
				case 10, 0:
				{
					// DrawClose 用的是键 10（键盘 0），必须在这里处理，否则"关闭"按钮完全没反应
					CloseSRSPanel(g_players[client]);
				}
			}
		}
		case MenuAction_Cancel:
		{
			// 原代码只把刷新计时清零、bPanel 仍为 true，于是 FrameMove 每 1 秒又把面板弹出来，
			// 玩家按 ESC 关不掉面板。这里区分一下：被别的菜单顶掉就暂时收起，真关闭/断线就彻底关闭。
			switch(selectedIndex)
			{
				case MenuCancel_Interrupted:
				{
					// 两种情况都会走到这里：
					// a) 我们自己 panel.Send 重画，把上一张面板顶掉 —— 这是自动刷新，必须保持 bPanel；
					// b) 别的插件弹菜单把面板顶掉 —— 玩家按 sm_rank 就能重新打开。
					// 所以这里不关 bPanel（关了就变成"面板再也刷不动"）。
				}
				default:
				{
					CloseSRSPanel(g_players[client]);
				}
			}
		}
	}
	return 0;
}

// 只重画面板，不改变面板状态
void RedrawPanel(int client)
{
	if (client < 1 || client > MaxClients) return;
	if (!IsValidClient(client) || IsFakeClient(client)) return;

	if (g_players[client].iPanelType == PT_TOP10)
	{
		if (g_players[client].iPanelTarget > 0 && g_players[client].iPanelTarget < sizeof(g_pTop10))
			OpenTop10SRSPanel(g_players[client]);
		else
			OpenTop10ListPanel(g_players[client]);
		return;
	}

	OpenSRSPanel(g_players[client], g_players[client], g_iSRSs);
}


/**
* Menu Callback Handler for Show Player Rank panel
*/
public int HandlePanelMVPSelected(Menu menu, MenuAction action, int client, int selectedIndex)
{
	if (client < 1 || client > MaxClients) return 0;

	switch(action)
	{
		case MenuAction_End:
		{
			// 句柄由创建方 delete，这里不再二次释放
		}
		case MenuAction_Select:
		{
			int basic = g_players[client].iPanelPage[PG_MVP] * 5;
			if(selectedIndex<6)
			{
				int target = g_iClients[selectedIndex-1+basic];
				if(IsValidClient(target))
				{
					g_players[client].iPanelSRSType = IsFakeClient(target)? SRS_TYPE_MVP_BOT: SRS_TYPE_MVP;
					g_players[client].iPanelTarget = target;
					g_players[client].iPanelType = PT_MVP;
					g_players[client].bMVPSelecting = false;
				}
				else
				{
					CPrintToChat(client, "%T%T", "SYSTEM", client, "MVP_ERROR_1", client);
				}
			}
			switch(selectedIndex)
			{
				case 8:
				{
					if(--g_players[client].iPanelPage[PG_MVP] < 0) g_players[client].iPanelPage[PG_MVP] = 0;
				}
				case 9:
				{
					int max = RoundToCeil(g_iHumanNo / 5.0)-1;
					if(++g_players[client].iPanelPage[PG_MVP] > max ) 
						g_players[client].iPanelPage[PG_MVP] = max;
				}
				case 10:
				{
					CloseSRSPanel(g_players[client]);
				}
			}
		}
		case MenuAction_Cancel:
		{
			switch(selectedIndex)
			{
				case MenuCancel_Interrupted:
				{
					// 被"自己新发的面板"顶掉也会走这里（重画面板时的正常现象），
					// 所以这里不能关 bPanel，否则自动刷新会在每次重画后停掉。
				}
				default:
				{
					CloseSRSPanel(g_players[client]);
				}
			}
		}
	}
	return 0;
}
public void OpenTop10ListPanel(Player p)
{
	if(!IsValidClient(p.id)) return;
	char line[128];

	// 页码兜底：TOP10 只有 2 页（0/1），页码越界会直接读到 g_pTop10 之外
	if (p.iPanelPage[PG_TOP10] < 0 || p.iPanelPage[PG_TOP10] > 1)
		p.iPanelPage[PG_TOP10] = 0;

	Panel panel = new Panel();
	Format(line, sizeof(line), "             -= Top10 =-             ");
	panel.SetTitle(line);

	for(int i=p.iPanelPage[PG_TOP10]*5 +1; i<=p.iPanelPage[PG_TOP10]*5+5; i++)
	{
		if(StrEqual(g_pTop10[i].name, "", false)) break;
		Format(line, sizeof(line), "%s", g_pTop10[i].name);
		panel.DrawItem(line);
		Format(line, sizeof(line), "└ %T.%d  %T: %.1f", "RANK", p.id, g_pTop10[i].rank[SRS_TYPE_DB], "SCORE", p.id, g_pTop10[i].fScore[SRS_TYPE_DB]);
		panel.DrawText(line);
	}

	panel.DrawText(" ");


	if(p.iPanelPage[PG_TOP10] == 0) DrawNext(panel, p);
	else if(p.iPanelPage[PG_TOP10] == 1)
	{
		DrawPrev(panel, p, false);
		panel.DrawText(" ");
	}

	DrawClose(panel, p);

	panel.Send(p.id, HandlePanelTop10Selected, MENU_TIME_FOREVER);
	delete panel;
}

public void OpenTop10SRSPanel(Player p)
{
	int target = p.iPanelTarget;
	OpenSRSPanel(p, g_pTop10[target] ,g_iTop10SRSs);
}

/**
* Menu Callback Handler for Show Player Rank panel
*/
public int HandlePanelTop10Selected(Menu menu, MenuAction action, int client, int selectedIndex)
{
	if (client < 1 || client > MaxClients) return 0;

	switch(action)
	{
		case MenuAction_End:
		{
			// 句柄由 OpenTop10ListPanel() 负责 delete，这里不再二次释放
		}
		case MenuAction_Select:
		{
			
			switch(selectedIndex)
			{
				case 1,2,3,4,5,6,7:
				{
					int basic = g_players[client].iPanelPage[PG_TOP10] * 5;
					int target = selectedIndex + basic;

					// 越界保护：第 2 页只有 5 个位（6..10），按到 7 就是 g_pTop10[12]，
					// 越界读出来的是别的内存，名字里只要没有 '\0' 就会一路读到非法地址
					if (target < 1 || target >= sizeof(g_pTop10) || g_pTop10[target].name[0] == '\0')
						return 0;

					g_players[client].iPanelSRSType = SRS_TYPE_DB;
					g_players[client].iPanelTarget = target;
					g_players[client].iPanelType = PT_TOP10;
					OpenTop10SRSPanel(g_players[client]);
				}
				case 8:
				{
					if(--g_players[client].iPanelPage[PG_TOP10] < 0)
					{
						g_players[client].iPanelPage[PG_TOP10] = 0;
						return 0;
					}
					g_players[client].iPanelTarget = 0;   // 回列表页：清掉选中行，否则自动刷新会跳回详情
					OpenTop10ListPanel(g_players[client]);
				}
				case 9:
				{
					if(++g_players[client].iPanelPage[PG_TOP10] > 1)
					{
						g_players[client].iPanelPage[PG_TOP10] = 1;
						return 0;
					}
					g_players[client].iPanelTarget = 0;
					OpenTop10ListPanel(g_players[client]);
				}
				default:
				{
				}
			}
		}
		case MenuAction_Cancel:
		{
			switch(selectedIndex)
			{
				case MenuCancel_ExitBack:
				{
				}
				default:
				{
					CloseSRSPanel(g_players[client]);
				}
			}
		}
	}
	return 0;
}

// Rank chat
public Action CP_OnChatMessage(int& author, ArrayList recipients, char[] flagstring, char[] name, char[] message, bool& processcolors, bool& removecolors)
{
	// 原代码在 srs_rank_tag=0 时也照样执行，tag[] 没初始化就直接拼进名字里，
	// 等于把一个不确定的栈内存串当名字前缀 —— 这里不启用就原样放行。
	if(!g_hCvar_rank_tag.BoolValue) return Plugin_Continue;
	if(author < 1 || author > MaxClients) return Plugin_Continue;

	char tag[64];
	Format(tag, sizeof(tag), "{green}[{olive}Rank.%d{green}]", g_players[author].rank[SRS_TYPE_DB]);

	// 注意：Format 的源和目标是同一个 name 缓冲区属于未定义行为，先复制一份再拼
	char sName[256];
	strcopy(sName, sizeof(sName), name);
	Format(name, 128, "%s{teamcolor}%s", tag, sName);

	// message 同理：原来是 Format(message, 128, "{default}%s", message)，源=目标
	char sMsg[256];
	strcopy(sMsg, sizeof(sMsg), message);
	Format(message, 128, "{default}%s", sMsg);
	return Plugin_Changed;
}

public Action:L4D_OnFirstSurvivorLeftSafeArea() 
{
	for (new client = 1; client <= MaxClients; client++) 
	{
		if (IsSurvivor(client)) 
		{
			CreateTimer(0.5, Timer_AutoGive, client, TIMER_FLAG_NO_MAPCHANGE);
		}
	}
	return Plugin_Continue;
}

public Action:Timer_AutoGive(Handle:timer, any client) 
{
	// 0.5 秒后玩家可能已经离开/换图，先校验再用，否则 BypassAndExecuteCommand 会对无效客户端下发命令
	if(!IsValidClient(client) || IsFakeClient(client)) return Plugin_Stop;

	switch(g_players[client].bAutoOpen)
	{
		case 1: BypassAndExecuteCommand(client, "give", "machete");
		case 2: BypassAndExecuteCommand(client, "give", "fireaxe");
		case 3: BypassAndExecuteCommand(client, "give", "knife");
		case 4: BypassAndExecuteCommand(client, "give", "katana");
		case 5: BypassAndExecuteCommand(client, "give", "pistol_magnum");
	}
	return Plugin_Stop;
}

/******************************************************
*	United RPG选单
*******************************************************/
//近战技能
public Action:AddStrength(client, args) 
{
	if (args < 1)
	{
		g_players[client].bAutoOpen += 1;
		// 菜单里显示的是 (x/5)，所以有效值只有 0~5。
		// 原判断 bAutoOpen+1 > 6 会让它走到 6（对应一个菜单里不存在的空档），这里修正为 > 5 归零。
		if(g_players[client].bAutoOpen > 5)
			g_players[client].bAutoOpen = 0;
		MenuFunc_AddStatus(client);
		return Plugin_Handled;
	}
	return Plugin_Handled;
}


/******************************************************
*	United RPG选单
*******************************************************/
public Action:Menu_RPG(Client,args)
{
	MenuFunc_Xsbz(Client);
	return Plugin_Handled;
}

/* RPG面板*/
public Action:MenuFunc_Xsbz(Client)
{
	decl String:line[256];
	new Handle:menu = CreatePanel();
	Format(line, sizeof(line), "AnneHappy");			
	SetPanelTitle(menu, line);
    
	Format(line, sizeof(line), "购物商店");
	DrawPanelItem(menu, line);
	
	Format(line, sizeof(line), "出门近战");
	DrawPanelItem(menu, line);
	
	SendPanelToClient(menu, Client, MenuHandler_Xsbz, MENU_TIME_FOREVER);
	return Plugin_Handled;
}

//RPG面板执行
public MenuHandler_Xsbz(Handle:menu, MenuAction:action, Client, param)//基础菜单	
{
	if (action == MenuAction_Select) 
	{
		switch (param)
		{
			case 1: ShowMenu(Client);
			case 2: MenuFunc_AddStatus(Client);
		}
	}
	else if (action == MenuAction_End)
	{
		// 老式 Panel 必须在这里 CloseHandle，否则每打开一次就漏一个句柄
		CloseHandle(menu);
	}
}

/* 技能菜单 */
public Action:MenuFunc_AddStatus(Client)
{
	new Handle:menu = CreatePanel();
	decl String:line[256];
	Format(line, sizeof(line), "B数: %.0f", g_players[Client].fScore[SRS_TYPE_DB]);
	SetPanelTitle(menu, line);
	Format(line, sizeof(line), "出门近战 (%d/%d)", g_players[Client].bAutoOpen, 5);
	DrawPanelItem(menu, line);
	Format(line, sizeof(line), "1砍刀 2斧头 3小刀 4武士刀 5马格南");
	DrawPanelText(menu, line);
	SendPanelToClient(menu, Client, MenuHandler_AddStatus, MENU_TIME_FOREVER);
	return Plugin_Handled;
}
//技能加点
public MenuHandler_AddStatus(Handle:menu, MenuAction:action, Client, param)
{
	if(action == MenuAction_Select)
	{
		switch(param)
		{
			case 1:	AddStrength(Client, 0);
		}
	}
	else if(action == MenuAction_End)
	{
		CloseHandle(menu);
	}
}

/*-----------------------------------------方法区--------------------------------------------------*/
//这是主界面

public CharMenu(Handle:menu, MenuAction:action, param1, param2) 
{
	switch (action) 
	{
		case MenuAction_Select: 
		{
			if(param1 < 1 || param1 > MaxClients || !IsClientInGame(param1)) return;
			decl String:item[8];
			GetMenuItem(menu, param2, item, sizeof(item));
			
			switch(StringToInt(item)) 
			{
				case ARMS:		{	ShowTypeMenu(param1,ARMS);	}
				case PROPS:		{	ShowTypeMenu(param1,PROPS);	}
			}
		}
		case MenuAction_Cancel:
		{
			
		}
		case MenuAction_End: 
		{
			CloseHandle(menu);
		}
	}
}

public Action:ShowMenu(Client)
{	
	decl String:sMenuEntry[8];
	new Handle:menu = CreateMenu(CharMenu);
	SetMenuTitle(menu, "B数:%.0f",g_players[Client].fScore[SRS_TYPE_DB]);
	IntToString(ARMS, sMenuEntry, sizeof(sMenuEntry));
	AddMenuItem(menu, sMenuEntry, "购买枪械");
	IntToString(PROPS, sMenuEntry, sizeof(sMenuEntry));
	AddMenuItem(menu, sMenuEntry, "购买补给");
	SetMenuExitButton(menu, true);
	DisplayMenu(menu, Client, MENU_TIME_FOREVER);
	return Plugin_Handled;
}


public CharArmsMenu(Handle:menu, MenuAction:action, param1, param2) 
{
	switch (action) 
	{
		case MenuAction_Select: 
		{
			if(param1 < 1 || param1 > MaxClients || !IsClientInGame(param1)) return;
			decl String:item[8];
			GetMenuItem(menu, param2, item, sizeof(item));
			
			switch(StringToInt(item)) 
			{
				case PISTOL:
				{
					if(IsSurvivor(param1))
					{
						BypassAndExecuteCommand(param1, "give", "ammo");
					}
				}
				case MAGNUM:	
				{	
					if(g_players[param1].fScore[SRS_TYPE_DB] < 50.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "pistol_magnum");
						g_players[param1].fScore[SRS_TYPE_DB] -= 50.0;
						PrintToChatAll("\x04%N\x03花了50点B数购买了马格南手枪",param1);
					}
				}
				case SMG:	
				{	
					if(BuyCount[param1] == 0)
					{
						BypassAndExecuteCommand(param1, "give", "smg");
						BuyCount[param1] += 1;
					}
					else if(g_players[param1].fScore[SRS_TYPE_DB] < 50.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					}
					else
					{
						BypassAndExecuteCommand(param1, "give", "smg");
						g_players[param1].fScore[SRS_TYPE_DB] -= 50.0;
						PrintToChatAll("\x04%N\x03花了50点B数购买了UZI冲锋枪",param1);
					}
				}
				case SMGSILENCED:	
				{	
					if(BuyCount[param1] == 0)
					{
						BypassAndExecuteCommand(param1, "give", "smg_silenced");
						BuyCount[param1] += 1;
					}
					else if(g_players[param1].fScore[SRS_TYPE_DB] < 50.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					}
					else
					{
						BypassAndExecuteCommand(param1, "give", "smg_silenced");
						g_players[param1].fScore[SRS_TYPE_DB] -= 50.0;
						PrintToChatAll("\x04%N\x03花了50点B数购买了SMG冲锋枪",param1);
					}
				}
				case PUMPSHOTGUN1:
				{
					if(BuyCount[param1] == 0)
					{
						BypassAndExecuteCommand(param1, "give", "pumpshotgun");
						BuyCount[param1] += 1;
					}
					else if(g_players[param1].fScore[SRS_TYPE_DB] < 50.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					}
					else
					{
						BypassAndExecuteCommand(param1, "give", "pumpshotgun");
						g_players[param1].fScore[SRS_TYPE_DB] -= 50.0;
						PrintToChatAll("\x04%N\x03花了50点B数购买了一代单发霰弹枪",param1);
					}
				}
				case PUMPSHOTGUN2:
				{
					if(BuyCount[param1] == 0)
					{
						BypassAndExecuteCommand(param1, "give", "shotgun_chrome");
						BuyCount[param1] += 1;
					}
					else if(g_players[param1].fScore[SRS_TYPE_DB] < 50.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					}
					else
					{
						BypassAndExecuteCommand(param1, "give", "shotgun_chrome");
						g_players[param1].fScore[SRS_TYPE_DB] -= 50.0;
						PrintToChatAll("\x04%N\x03花了50点B数购买了二代单发霰弹枪",param1);
					}
				}
				case AUTOSHOTGUN1:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 200.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "autoshotgun");
						g_players[param1].fScore[SRS_TYPE_DB] -= 200.0;
						PrintToChatAll("\x04%N\x03花了200点B数购买了一代连发霰弹枪",param1);
					}
				}
				case AUTOSHOTGUN2:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 200.0)
					{
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "shotgun_spas");
						g_players[param1].fScore[SRS_TYPE_DB] -= 200.0;
						PrintToChatAll("\x04%N\x03花了200点B数购买了二代连发霰弹枪",param1);
					}
				}
				case HUNTING1:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 200.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "hunting_rifle");
						g_players[param1].fScore[SRS_TYPE_DB] -= 200.0;
						PrintToChatAll("\x04%N\x03花了200点B数购买了一代狙击枪",param1);
					}
				}
				case HUNTING2:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 200.0)
					{
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "sniper_military");
						g_players[param1].fScore[SRS_TYPE_DB] -= 200.0;
						PrintToChatAll("\x04%N\x03花了200点B数购买了二代狙击枪",param1);
					}
				}
				
				case M16:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 200.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "rifle");
						g_players[param1].fScore[SRS_TYPE_DB] -= 200.0;
						PrintToChatAll("\x04%N\x03花了200点B数购买了M16步枪",param1);
					}
				}
				case AK47:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 200.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "rifle_ak47");
						g_players[param1].fScore[SRS_TYPE_DB] -= 200.0;
						PrintToChatAll("\x04%N\x03花了200点B数购买了AK47步枪",param1);
					}
				}
				case SCAR:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 200.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "rifle_desert");
						g_players[param1].fScore[SRS_TYPE_DB] -= 200.0;
						PrintToChatAll("\x04%N\x03花了200点B数购买了SCAR步枪",param1);
					}
				}
				case AWP:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 500.0)
					{
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "sniper_awp");
						g_players[param1].fScore[SRS_TYPE_DB] -= 500.0;
						PrintToChatAll("\x04%N\x03花了500点B数购买了AWP狙击枪",param1);
					}
				}
				case grenadelauncher:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] <500.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "grenade_launcher");
						g_players[param1].fScore[SRS_TYPE_DB] -= 500.0;
						PrintToChatAll("\x04%N\x03花了500点B数购买了榴弹发射器",param1);
					}
				}
				case sniperscout:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 300.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "sniper_scout");
						g_players[param1].fScore[SRS_TYPE_DB] -= 300.0;
						PrintToChatAll("\x04%N\x03花了300点B数购买了鸟狙",param1);
					}
				}
				case m60:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 500.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else if(IsSurvivor(param1))
					{
						BypassAndExecuteCommand(param1, "give", "rifle_m60");
						g_players[param1].fScore[SRS_TYPE_DB] -= 500.0;
						PrintToChatAll("\x04%N\x03花了500点B数购买了M60",param1);
					}
				}
				case ADRENALINE:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 300.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "adrenaline");
						g_players[param1].fScore[SRS_TYPE_DB] -= 300.0;
						PrintToChatAll("\x04%N\x03花了300点B数购买了肾上腺素",param1);
					}
				}
				case PAINPILLS:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 400.0)
					{
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "pain_pills");
						g_players[param1].fScore[SRS_TYPE_DB] -= 400.0;
						PrintToChatAll("\x04%N\x03花了400点B数购买了止痛药",param1);
					}
				}
				case FIRSTAIDKIT:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 500.0)
					{ 
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "first_aid_kit");
						g_players[param1].fScore[SRS_TYPE_DB] -= 500.0;
						PrintToChatAll("\x04%N\x03花了500点B数购买了急救包",param1);
					}
				}
				case GASCAN:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 200.0)
					{
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "gascan");
						g_players[param1].fScore[SRS_TYPE_DB] -= 200.0;
						PrintToChatAll("\x04%N\x03花了200点B数购买了油桶",param1);
					}
				}
				case DEFIBRILLATOR:
				{
					if(g_players[param1].fScore[SRS_TYPE_DB] < 500.0)
					{
						PrintToChat(param1,"\x03你自己心里没有点B数吗?");
					} 
					else
					{
						BypassAndExecuteCommand(param1, "give", "defibrillator");
						g_players[param1].fScore[SRS_TYPE_DB] -= 500.0;
						PrintToChatAll("\x04%N\x03花了500点B数购买了电击器",param1);
					}
				}
			}
		}
		case MenuAction_Cancel:
		{
			
		}
		case MenuAction_End: 
		
		{
			CloseHandle(menu);
		}
	}
}

public ShowTypeMenu(Client,type)
{	
	decl String:sMenuEntry[8];
	new String:money[64];
	new Handle:menu = CreateMenu(CharArmsMenu);
	switch(type)
	{
		case ARMS:
		{
			SetMenuTitle(menu, "B数:%f", g_players[Client].fScore[SRS_TYPE_DB]);
			
			Format(money,sizeof(money),"子弹堆(%d点B数)",0);
			IntToString(PISTOL, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
					
			Format(money,sizeof(money),"马格南手枪(%d点B数)",50);
			IntToString(MAGNUM, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			if(BuyCount[Client] == 0)
			{
				Format(money,sizeof(money),"UZI冲锋枪(%d点B数)",0);
				IntToString(SMG, sMenuEntry, sizeof(sMenuEntry));
				AddMenuItem(menu, sMenuEntry, money);
				
				Format(money,sizeof(money),"SMG冲锋枪(%d点B数)",0);
				IntToString(SMGSILENCED, sMenuEntry, sizeof(sMenuEntry));
				AddMenuItem(menu, sMenuEntry, money);
			
				Format(money,sizeof(money),"一代单发霰弹枪(%d点B数)",0);
				IntToString(PUMPSHOTGUN1, sMenuEntry, sizeof(sMenuEntry));
				AddMenuItem(menu, sMenuEntry, money);
					
				Format(money,sizeof(money),"二代单发霰弹枪(%d点B数)",0);
				IntToString(PUMPSHOTGUN2, sMenuEntry, sizeof(sMenuEntry));
				AddMenuItem(menu, sMenuEntry, money);
				
				
			}
			else
			{
				Format(money,sizeof(money),"UZI冲锋枪(%d点B数)",50);
				IntToString(SMG, sMenuEntry, sizeof(sMenuEntry));
				AddMenuItem(menu, sMenuEntry, money);
				
				Format(money,sizeof(money),"SMG冲锋枪(%d点B数)",50);
				IntToString(SMGSILENCED, sMenuEntry, sizeof(sMenuEntry));
				AddMenuItem(menu, sMenuEntry, money);
					
				Format(money,sizeof(money),"一代单发霰弹枪(%d点B数)",50);
				IntToString(PUMPSHOTGUN1, sMenuEntry, sizeof(sMenuEntry));
				AddMenuItem(menu, sMenuEntry, money);
					
				Format(money,sizeof(money),"二代单发霰弹枪(%d点B数)",50);
				IntToString(PUMPSHOTGUN2, sMenuEntry, sizeof(sMenuEntry));
				AddMenuItem(menu, sMenuEntry, money);
			}
			
			Format(money,sizeof(money),"一代连发霰弹枪(%d点B数)",200);
			IntToString(AUTOSHOTGUN1, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
					
			Format(money,sizeof(money),"二代连发霰弹枪(%d点B数)",200);
			IntToString(AUTOSHOTGUN2, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
					
			Format(money,sizeof(money),"一代狙击枪(%d点B数)",200);
			IntToString(HUNTING1, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
					
			Format(money,sizeof(money),"二代狙击枪(%d点B数)",200);
			IntToString(HUNTING2, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"M16步枪(%d点B数)",200);
			IntToString(M16, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"AK47步枪(%d点B数)",200);
			IntToString(AK47, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"SCAR步枪(%d点B数)",200);
			IntToString(SCAR, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"AWP狙击枪(%d点B数)",500);
			IntToString(AWP, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"榴弹发射器(%d点B数)",500);
			IntToString(grenadelauncher, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"鸟狙(%d点B数)",300);
			IntToString(sniperscout, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"M60(%d点B数)",500);
			IntToString(m60, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
		}
		
		case PROPS:
		{
			SetMenuTitle(menu, "B数:%f",g_players[Client].fScore[SRS_TYPE_DB]);
			
			Format(money,sizeof(money),"肾上腺素(%d点B数)",300);
			IntToString(ADRENALINE, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"止痛药(%d点B数)",400);
			IntToString(PAINPILLS, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"医疗包(%d点B数)",500);
			IntToString(FIRSTAIDKIT, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"油桶(%d点B数)",200);
			IntToString(GASCAN, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
			
			Format(money,sizeof(money),"电击器(%d点B数)",500);
			IntToString(DEFIBRILLATOR, sMenuEntry, sizeof(sMenuEntry));
			AddMenuItem(menu, sMenuEntry, money);
		}
	}
	SetMenuExitButton(menu, true);
	DisplayMenu(menu, Client, MENU_TIME_FOREVER);
}

//给物品函数
stock BypassAndExecuteCommand(client, const char[] strCommand, const char[] strParam1)
{
	// 原实现没有校验客户端：玩家中途离开后 0.5 秒的延迟定时器仍会走到这里，
	// 对无效客户端 FakeClientCommand 会报错（严重时直接崩插件）
	if (client < 1 || client > MaxClients || !IsClientInGame(client)) return;

	new flags = GetCommandFlags(strCommand);
	SetCommandFlags(strCommand, flags & ~FCVAR_CHEAT);
	FakeClientCommand(client, "%s %s", strCommand, strParam1);
	SetCommandFlags(strCommand, flags);
}
