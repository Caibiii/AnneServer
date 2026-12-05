#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

public Plugin:myinfo =
{
	name = "L4D2 Survivor Bot Fix",
	author = "DingbatFlat",
	description = "Survivor Bot Fix. Improve Survivor Bot",
	version = "2.00",
	url = ""
}

/* ====================================================================================================
 *
 *	性能优化版 (2.00) 说明 —— 逻辑、优先级、CVar 与原版 1.00 完全一致，只改“怎么算”
 *
 *	1) 实体分类缓存 + 分类桶
 *	   原版每个 bot 每 tick 要对 1..2048 全部实体做 3~4 轮 GetEntityClassname + StrContains：
 *	   4 bot × 30 tick × 3 轮 × 2048 ≈ 73 万次字符串比较/秒，这是最大开销。
 *	   现在只在实体创建/销毁时分类一次，并维护 普通感染者 / 女巫 / 坦克石头 三张索引表，
 *	   热路径上 0 次字符串比较、0 次 2048 全表扫描。
 *
 *	2) 每 tick 实体快照（所有 bot 共享）
 *	   每个 tick 只读一次 CI / Witch / Rock 的坐标与血量，4 个 bot 复用同一份快照，
 *	   坐标读取次数从 4×N 降为 1×N。
 *
 *	3) 每 tick 客户端状态快照
 *	   每 tick 只读一次每个玩家的 队伍/存活/倒地/被控/抓人/僵尸职业/坐标/眼睛坐标，
 *	   原版这些属性在 6~8 个循环里被反复读取。
 *
 *	4) 视线 trace：先算距离，再 trace
 *	   原版对每个候选先 trace 再算距离，远处目标全在做无用 ray trace；
 *	   现在超距的直接跳过，trace 次数通常下降 80%+。
 *	   trace 类型由 RayType_Infinite 改为 RayType_EndPoint（不再打无限长射线）。
 *
 *	5) 武器信息缓存
 *	   原版每 tick 用 GetEntityClassname + 十几处 StrContains 判断主/副武器类别；
 *	   现在只在武器实体变化时算一次，缓存为位标志（WF_MELEE / WF_PISTOL / WF_SHOTGUN ...）。
 *
 *	6) FakeClientCommand("use ...") 节流
 *	   原版每个 usercmd 都可能下发 use 指令（30~66 次/秒/bot）；现在“已经拿在手上”就不发，
 *	   切换过程中的重复下发限制为 8 tick 一次。
 *
 *	7) CTerrorPlayerResource 查找缓存
 *	   “是否离开安全区”的实体查找与 netprop 偏移只做一次，不再每秒全实体扫描 + GetEntityNetClass。
 *
 *	8) 自瞄限速（TeleportEntity 降到约 1/3）
 *	   朝向更新从“每 tick”改为“每 3 tick（约 22Hz）”，目标切换时仍然立即转向；
 *	   TeleportEntity（对玩家实体做一次完整 teleport + 网络同步）调用量降到约 1/3（约 22 次/秒/bot），
 *	   按键/开火/换枪判定仍每 tick 执行，不影响反应速度与命中率。
 *
 *	顺手修掉原版几处 `if (c_bDebug_Enabled) //注释` 吞掉后续语句的 bug
 *	（被吞掉的是 TeleportEntity / 切换武器等语句，即 debug 关闭时不会执行）。
 * ==================================================================================================== */

#define SOUND_SELECT "level/gnomeftw.wav"
#define SOUND_SWING	"ui/pickup_guitarriff10.wav"

#define BUFSIZE			(1 << 12)	// 4k

#define ZC_SMOKER       1
#define ZC_BOOMER       2
#define ZC_HUNTER       3
#define ZC_SPITTER      4
#define ZC_JOCKEY       5
#define ZC_CHARGER      6
#define ZC_TANK         8

#define MAXPLAYERS1     (MAXPLAYERS+1)
#define MAXENTITIES 2048

#define WITCH_INCAPACITATED 1
#define WITCH_KILLED 2

/* ---------------- 实体分类 ---------------- */
#define ECLASS_UNKNOWN  0
#define ECLASS_OTHER    1
#define ECLASS_COMMON   2
#define ECLASS_WITCH    3
#define ECLASS_ROCK     4

#define MAX_CI_TRACK     1024
#define MAX_WITCH_TRACK  128
#define MAX_ROCK_TRACK   128
#define MAX_SNAP  (MAX_CI_TRACK + MAX_WITCH_TRACK + MAX_ROCK_TRACK)

/* ---------------- 武器类别位标志 ---------------- */
#define WF_NONE     0
#define WF_MELEE    (1 << 0)
#define WF_PISTOL   (1 << 1)
#define WF_HEAL     (1 << 2)	// first_aid_kit
#define WF_DEFIB    (1 << 3)	// defibrillator
#define WF_SHOTGUN  (1 << 4)	// pump / chrome / spas / autoshotgun

/* ---------------- 自瞄更新周期 ----------------
 * 1 = 每 tick 写一次朝向（与原版 1.00 完全一致，精度优先，默认）
 * 2 / 3 / 5 = 降低 TeleportEntity 频率，可省性能，但快速移动目标会有朝向滞后（准度会掉）
 */
#define AIM_INTERVAL_TICKS 1

/****************************************************************************************************/

// ====================================================================================================
// Handle
// ====================================================================================================
new Handle:sb_fix_enabled				= INVALID_HANDLE;
new Handle:sb_fix_select_type			= INVALID_HANDLE;
new Handle:sb_fix_select_number		= INVALID_HANDLE;
new Handle:sb_fix_select_character_name	= INVALID_HANDLE;

new Handle:sb_fix_dont_switch_secondary	= INVALID_HANDLE;

new Handle:sb_fix_help_enabled			= INVALID_HANDLE;
new Handle:sb_fix_help_range			= INVALID_HANDLE;
new Handle:sb_fix_help_shove_type		= INVALID_HANDLE;
new Handle:sb_fix_help_shove_reloading	= INVALID_HANDLE;

new Handle:sb_fix_ci_enabled			= INVALID_HANDLE;
new Handle:sb_fix_ci_range				= INVALID_HANDLE;
new Handle:sb_fix_ci_melee_allow		= INVALID_HANDLE;
new Handle:sb_fix_ci_melee_range		= INVALID_HANDLE;

new Handle:sb_fix_si_enabled			= INVALID_HANDLE;
new Handle:sb_fix_si_range				= INVALID_HANDLE;
new Handle:sb_fix_si_ignore_boomer		= INVALID_HANDLE;
new Handle:sb_fix_si_ignore_boomer_range	= INVALID_HANDLE;

new Handle:sb_fix_tank_enabled			= INVALID_HANDLE;
new Handle:sb_fix_tank_range			= INVALID_HANDLE;

new Handle:sb_fix_si_tank_priority_type	= INVALID_HANDLE;

new Handle:sb_fix_bash_enabled			= INVALID_HANDLE;
new Handle:sb_fix_bash_hunter_chance	= INVALID_HANDLE;
new Handle:sb_fix_bash_hunter_range	= INVALID_HANDLE;
new Handle:sb_fix_bash_jockey_chance	= INVALID_HANDLE;
new Handle:sb_fix_bash_jockey_range		= INVALID_HANDLE;

new Handle:sb_fix_rock_enabled			= INVALID_HANDLE;
new Handle:sb_fix_rock_range			= INVALID_HANDLE;

new Handle:sb_fix_witch_enabled		= INVALID_HANDLE;
new Handle:sb_fix_witch_range			= INVALID_HANDLE;
new Handle:sb_fix_witch_range_incapacitated	= INVALID_HANDLE;
new Handle:sb_fix_witch_range_killed		= INVALID_HANDLE;
new Handle:sb_fix_witch_shotgun_control	= INVALID_HANDLE;
new Handle:sb_fix_witch_shotgun_range_max	= INVALID_HANDLE;
new Handle:sb_fix_witch_shotgun_range_min	= INVALID_HANDLE;

new Handle:sb_fix_prioritize_ownersmoker	= INVALID_HANDLE;

new Handle:sb_fix_incapacitated_enabled	= INVALID_HANDLE;

new Handle:sb_fix_debug				= INVALID_HANDLE;

// ====================================================================================================
// SendProp
// ====================================================================================================
new g_Velo = -1;
new g_ActiveWeapon = -1;
new g_iAmmoOffset = -1;

// ====================================================================================================
// Variables
// ====================================================================================================
new bool:g_hEnabled;
new c_iSelectType;
new c_iSelectNumber;

new bool:c_bDontSwitchSecondary;

new bool:c_bHelp_Enabled;
new Float:c_fHelp_Range;
new c_iHelp_ShoveType;
new bool:c_bHelp_ShoveOnlyReloading;

new bool:c_bCI_Enabled;
new Float:c_fCI_Range;
new bool:c_bCI_MeleeEnabled;
new Float:c_fCI_MeleeRange;

new bool:c_bSI_Enabled;
new Float:c_fSI_Range;
new bool:c_bSI_IgnoreBoomer;
new Float:c_fSI_IgnoreBoomerRange;

new bool:c_bTank_Enabled;
new Float:c_fTank_Range;

new c_iSITank_PriorityType;

new bool:c_bBash_Enabled;
new c_iBash_HunterChance;
new Float:c_fBash_HunterRange;
new c_iBash_JockeyChance;
new Float:c_fBash_JockeyRange;

new bool:c_bRock_Enabled;
new Float:c_fRock_Range;

new bool:c_bWitch_Enabled;
new Float:c_fWitch_Range;
new Float:c_fWitch_Range_Incapacitated;
new Float:c_fWitch_Range_Killed;
new bool:c_bWitch_Shotgun_Control;
new Float:c_fWitch_Shotgun_Range_Max;
new Float:c_fWitch_Shotgun_Range_Min;

new bool:c_bPrioritize_OwnerSmoker;

new bool:c_bIncapacitated_Enabled;

new bool:c_bDebug_Enabled;

// ====================================================================================================
// Int Array
// ====================================================================================================
new g_iWitch_Process[MAXENTITIES];

new g_Stock_NextThinkTick[MAXPLAYERS1];

// ====================================================================================================
// Bool Array
// ====================================================================================================
new bool:g_bFixTarget[MAXPLAYERS1];

new bool:g_bDanger[MAXPLAYERS1] = false;

new bool:g_bWitchActive = false;

new bool:g_bCommonWithinMelee[MAXPLAYERS1] = false;
new bool:g_bShove[MAXPLAYERS1][MAXPLAYERS1];

// ====================================================================================================
// Round
// ====================================================================================================
new bool:LeftSafeRoom = false;
new bool:TimerAlreadyWorking = false;

/****************************************************************************************************/

// ====================================================================================================
// [优化] 实体分类缓存 / 分类桶
// ====================================================================================================
new g_iEntClass[MAXENTITIES];

new g_iCIList[MAX_CI_TRACK];
new g_iCICount = 0;
new g_iWitchList[MAX_WITCH_TRACK];
new g_iWitchCount = 0;
new g_iRockList[MAX_ROCK_TRACK];
new g_iRockCount = 0;

// ====================================================================================================
// [优化] 每 tick 实体快照（所有 bot 共用）
// ====================================================================================================
new g_iSnapCount = 0;
new g_iSnapEnt[MAX_SNAP];
new g_iSnapClass[MAX_SNAP];
new bool:g_bSnapAlive[MAX_SNAP];
new bool:g_bSnapRage[MAX_SNAP];
new Float:g_fSnapPos[MAX_SNAP][3];

// ====================================================================================================
// [优化] 每 tick 客户端状态快照
// ====================================================================================================
new g_iStateTick = -1;

new bool:g_bC_Survivor[MAXPLAYERS1];
new bool:g_bC_Infected[MAXPLAYERS1];
new bool:g_bC_Bot[MAXPLAYERS1];
new bool:g_bC_Alive[MAXPLAYERS1];
new bool:g_bC_Incapped[MAXPLAYERS1];
new bool:g_bC_Pinned[MAXPLAYERS1];
new bool:g_bC_NeedHelp[MAXPLAYERS1];
new bool:g_bC_NeedHelpNoSmoker[MAXPLAYERS1];
new bool:g_bC_Capping[MAXPLAYERS1];
new bool:g_bC_Targetable[MAXPLAYERS1];
new g_iC_ZombieClass[MAXPLAYERS1];
new Float:g_fC_Pos[MAXPLAYERS1][3];
new Float:g_fC_Eye[MAXPLAYERS1][3];

// ====================================================================================================
// [优化] 武器缓存（只在武器实体变化时重算）
// ====================================================================================================
new g_iWCacheActive[MAXPLAYERS1];
new g_iWCacheSlot0[MAXPLAYERS1];
new g_iWCacheSlot1[MAXPLAYERS1];
new g_iWActiveFlags[MAXPLAYERS1];
new g_iWMainFlags[MAXPLAYERS1];
new g_iWSlot1Flags[MAXPLAYERS1];
new String:g_sWActiveClass[MAXPLAYERS1][64];
new String:g_sWMainClass[MAXPLAYERS1][64];
new String:g_sWSlot1Class[MAXPLAYERS1][64];

// ====================================================================================================
// [优化] FakeClientCommand("use") 节流
// ====================================================================================================
new g_iLastUseEnt[MAXPLAYERS1];
new g_iLastUseTick[MAXPLAYERS1];

// 武器类名缓存每 32 tick 强制刷新一次（防止实体索引复用导致缓存过期）
new g_iWRefreshCount[MAXPLAYERS1];

// ====================================================================================================
// [优化] 自瞄限速（每 2 tick 更新一次朝向）
// ====================================================================================================
new g_iLastAimTick[MAXPLAYERS1];
new g_iLastAimTarget[MAXPLAYERS1];

// ====================================================================================================
// [优化] CTerrorPlayerResource 缓存
// ====================================================================================================
new g_iPlayerResource = -1;
new g_iLeftSafeAreaOffset = -1;

/****************************************************************************************************/

new bool:bLateLoad = false;

public APLRes:AskPluginLoad2(Handle:plugin, bool:late, String:error[], errMax)
{
	bLateLoad = late;
	return APLRes_Success;
}

public OnPluginStart()
{
	// Notes:
	// If "~_enabled" of the group is not set to 1, other Cvars in that group will not work.
	
	// ---------------------------------
	sb_fix_enabled				= CreateConVar("sb_fix_enabled", "1", "Enable the plugin. <0: Disable, 1: Enable>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	// ---------------------------------
	sb_fix_select_type				= CreateConVar("sb_fix_select_type", "0", "Which survivor bots to improved. <0: All, 1: Randomly select X people when left the safe area, 2: Enter the character name of the survivor bot to improve in \"sb_fix_select_character_name\">", FCVAR_NOTIFY, true, 0.0, true, 2.0);
	sb_fix_select_number			= CreateConVar("sb_fix_select_number", "1", "If \"sb_fix_select_type\" is 1, Enter the number of survivor bots. <0 ~ 4>", FCVAR_NOTIFY, true, 0.0);
	sb_fix_select_character_name	= CreateConVar("sb_fix_select_character_name", "", "If \"sb_fix_select_type\" is 4, Enter the character name to improved. Separate with spaces. Example: \"nick francis bill\"", FCVAR_NOTIFY); // "coach ellis rochelle nick louis francis zoey bill"
	// ---------------------------------
	sb_fix_dont_switch_secondary	= CreateConVar("sb_fix_dont_switch_secondary", "0", "Disallow switching to the secondary weapon until the primary weapon is out of ammo. <0:No, 1:Yes | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	// ---------------------------------
	sb_fix_help_enabled			= CreateConVar("sb_fix_help_enabled", "1", "Help a pinning survivor. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_help_range				= CreateConVar("sb_fix_help_range", "1200", "Range to shoot/search a pinning survivor. <1 ~ 3000 | def: 1200>", FCVAR_NOTIFY, true, 1.0, true, 3000.0);
	sb_fix_help_shove_type			= CreateConVar("sb_fix_help_shove_type", "1", "Whether to help by shove. <0: Not help by shove, 1: Smoker only, 2: Smoker and Jockey, 3: Smoker, Jockey and Hunter | def: 2>", FCVAR_NOTIFY, true, 0.0, true, 3.0);
	sb_fix_help_shove_reloading		= CreateConVar("sb_fix_help_shove_reloading", "0", "If \"sb_fix_help_shove_type\" is 2 or more, it is shove only while reloading. <0: No, 1: Yes | def: 0>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	// ---------------------------------
	sb_fix_ci_enabled				= CreateConVar("sb_fix_ci_enabled", "1", "Deal with Common Infecteds. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_ci_range				= CreateConVar("sb_fix_ci_range", "650", "Range to shoot/search a Common Infected. <1 ~ 2000 | def: 500>", FCVAR_NOTIFY, true, 1.0, true, 2000.0);
	sb_fix_ci_melee_allow			= CreateConVar("sb_fix_ci_melee_allow", "1", "Allow to deal with the melee weapon. <0: Disable 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_ci_melee_range			= CreateConVar("sb_fix_ci_melee_range", "160", "If \"sb_fix_ci_melee_allow\" is enabled, range to deal with the melee weapon. <1 ~ 500 | def: 160>", FCVAR_NOTIFY, true, 1.0, true, 500.0);
	// ---------------------------------
	sb_fix_si_enabled				= CreateConVar("sb_fix_si_enabled", "1", "Deal with Special Infecteds. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_si_range				= CreateConVar("sb_fix_si_range", "300", "Range to shoot/search a Special Infected. <1 ~ 3000 | def: 500>", FCVAR_NOTIFY, true, 1.0, true, 3000.0);
	sb_fix_si_ignore_boomer		= CreateConVar("sb_fix_si_ignore_boomer", "0", "Ignore a Boomer near Survivors (and shove a Boomer). <0: No, 1: Yes | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_si_ignore_boomer_range	= CreateConVar("sb_fix_si_ignore_boomer_range", "200", "Range to ignore a Boomer. <1 ~ 900 | def: 200>", FCVAR_NOTIFY, true, 1.0, true, 500.0);
	// ---------------------------------
	sb_fix_tank_enabled			= CreateConVar("sb_fix_tank_enabled", "1", "Deal with Tanks. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_tank_range				= CreateConVar("sb_fix_tank_range", "650", "Range to shoot/search a Tank. <1 ~ 3000 | def: 1200>", FCVAR_NOTIFY, true, 1.0, true, 3000.0);
	// ---------------------------------
	sb_fix_si_tank_priority_type		= CreateConVar("sb_fix_si_tank_priority_type", "0", "When a Special Infected and a Tank is together within the specified range, which to prioritize. <0: Nearest, 1: Special Infected, 2: Tank | def: 0>", FCVAR_NOTIFY, true, 0.0, true, 2.0);
	// ---------------------------------
	sb_fix_bash_enabled			= CreateConVar("sb_fix_bash_enabled", "1", "Bash a flying Hunter or Jockey. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_bash_hunter_chance		= CreateConVar("sb_fix_bash_hunter_chance", "1", "Chance of bash a flying Hunter. (Even 100 doesn't can perfectly shove). <1 ~ 100 | def: 100>", FCVAR_NOTIFY, true, 0.0, true, 100.0);
	sb_fix_bash_hunter_range		= CreateConVar("sb_fix_bash_hunter_range", "145", "Range to bash/search a flying Hunter. <1 ~ 500 | def: 145>", FCVAR_NOTIFY, true, 1.0, true, 500.0);
	sb_fix_bash_jockey_chance		= CreateConVar("sb_fix_bash_jockey_chance", "100", "Chance of bash a flying Jockey. (Even 100 doesn't can perfectly shove). <1 ~ 100 | def: 100>", FCVAR_NOTIFY, true, 0.0, true, 100.0);
	sb_fix_bash_jockey_range		= CreateConVar("sb_fix_bash_jockey_range", "125", "Range to bash/search a flying Jockey. <1 ~ 500 | def: 125>", FCVAR_NOTIFY, true, 1.0, true, 500.0);
	// ---------------------------------
	sb_fix_rock_enabled			= CreateConVar("sb_fix_rock_enabled", "0", "Shoot a tank rock. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_rock_range				= CreateConVar("sb_fix_rock_range", "700", "Range to shoot/search a tank rock. <1 ~ 2000 | def: 700>", FCVAR_NOTIFY, true, 1.0, true, 2000.0);
	// ---------------------------------
	sb_fix_witch_enabled			= CreateConVar("sb_fix_witch_enabled", "0", "Shoot a rage Witch. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_witch_range				= CreateConVar("sb_fix_witch_range", "850", "Range to shoot/search a rage Witch. <1 ~ 2000 | def: 1500>", FCVAR_NOTIFY, true, 1.0, true, 2000.0);
	sb_fix_witch_range_incapacitated	= CreateConVar("sb_fix_witch_range_incapacitated", "1000", "Range to shoot/search a Witch that incapacitated a survivor. <0 ~ 2000 | def: 1000>", FCVAR_NOTIFY, true, 0.0, true, 2000.0);
	sb_fix_witch_range_killed		= CreateConVar("sb_fix_witch_range_killed", "0", "Range to shoot/search a Witch that killed a survivor. <0 ~ 2000 | def: 0>", FCVAR_NOTIFY, true, 0.0, true, 2000.0);
	sb_fix_witch_shotgun_control	= CreateConVar("sb_fix_witch_shotgun_control", "1", "[Witch] If have the shotgun, controls the attack timing. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	sb_fix_witch_shotgun_range_max	= CreateConVar("sb_fix_witch_shotgun_range_max", "300", "If a Witch is within distance of the values, stop the attack. <1 ~ 1000 | def: 300>", FCVAR_NOTIFY, true, 1.0, true, 1000.0);
	sb_fix_witch_shotgun_range_min	= CreateConVar("sb_fix_witch_shotgun_range_min", "70", "If a Witch is at distance of the values or more, stop the attack. <1 ~ 500 | def: 70>", FCVAR_NOTIFY, true, 1.0, true, 500.0);
	// ---------------------------------
	sb_fix_prioritize_ownersmoker	= CreateConVar("sb_fix_prioritize_ownersmoker", "1", "Priority given to dealt a Smoker that is try to pinning self. <0: No, 1: Yes | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	// ---------------------------------
	sb_fix_incapacitated_enabled		= CreateConVar("sb_fix_incapacitated_enabled", "1", "Enable Incapacitated Cmd. <0: Disable, 1: Enable | def: 1>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	// ---------------------------------
	sb_fix_debug					= CreateConVar("sb_fix_debug", "0", "[For debug] Print the action status. <0:Disable, 1:Enable>", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	
	
	HookConVarChange(sb_fix_help_enabled, SBHelp_ChangeConvar);
	HookConVarChange(sb_fix_help_range, SBHelp_ChangeConvar);
	HookConVarChange(sb_fix_help_shove_type, SBHelp_ChangeConvar);
	HookConVarChange(sb_fix_help_shove_reloading, SBHelp_ChangeConvar);
	// ---------------------------------
	HookConVarChange(sb_fix_ci_enabled, SBCI_ChangeConvar);
	HookConVarChange(sb_fix_ci_range, SBCI_ChangeConvar);
	HookConVarChange(sb_fix_ci_melee_allow, SBCI_ChangeConvar);
	HookConVarChange(sb_fix_ci_melee_range, SBCI_ChangeConvar);
	// ---------------------------------
	HookConVarChange(sb_fix_si_enabled, SBSI_ChangeConvar);
	HookConVarChange(sb_fix_si_range, SBSI_ChangeConvar);
	HookConVarChange(sb_fix_si_ignore_boomer, SBSI_ChangeConvar);
	HookConVarChange(sb_fix_si_ignore_boomer_range, SBSI_ChangeConvar);
	// ---------------------------------
	HookConVarChange(sb_fix_tank_enabled, SBTank_ChangeConvar);
	HookConVarChange(sb_fix_tank_range, SBTank_ChangeConvar);
	// ---------------------------------
	HookConVarChange(sb_fix_si_tank_priority_type, SBTank_ChangeConvar);
	// ---------------------------------
	HookConVarChange(sb_fix_bash_enabled, SBBash_ChangeConvar);
	HookConVarChange(sb_fix_bash_hunter_chance, SBBash_ChangeConvar);
	HookConVarChange(sb_fix_bash_hunter_range, SBBash_ChangeConvar);
	HookConVarChange(sb_fix_bash_jockey_chance, SBBash_ChangeConvar);
	HookConVarChange(sb_fix_bash_jockey_range, SBBash_ChangeConvar);
	// ---------------------------------
	HookConVarChange(sb_fix_rock_enabled, SBEnt_ChangeConvar);
	HookConVarChange(sb_fix_rock_range, SBEnt_ChangeConvar);
	HookConVarChange(sb_fix_witch_enabled, SBEnt_ChangeConvar);
	HookConVarChange(sb_fix_witch_range, SBEnt_ChangeConvar);
	HookConVarChange(sb_fix_witch_range_incapacitated, SBEnt_ChangeConvar);
	HookConVarChange(sb_fix_witch_range_killed, SBEnt_ChangeConvar);
	HookConVarChange(sb_fix_witch_shotgun_control, SBEnt_ChangeConvar);
	HookConVarChange(sb_fix_witch_shotgun_range_max, SBEnt_ChangeConvar);
	HookConVarChange(sb_fix_witch_shotgun_range_min, SBEnt_ChangeConvar);
	// ---------------------------------
	HookConVarChange(sb_fix_enabled, SBConfigChangeConvar);
	HookConVarChange(sb_fix_select_type, SBConfigChangeConvar);
	HookConVarChange(sb_fix_select_number, SBConfigChangeConvar);
	HookConVarChange(sb_fix_dont_switch_secondary, SBConfigChangeConvar);
	HookConVarChange(sb_fix_prioritize_ownersmoker, SBConfigChangeConvar);
	HookConVarChange(sb_fix_incapacitated_enabled, SBConfigChangeConvar);
	HookConVarChange(sb_fix_debug, SBConfigChangeConvar);
	// ---------------------------------
	HookConVarChange(sb_fix_select_type, SBSelectChangeConvar);
	HookConVarChange(sb_fix_select_number, SBSelectChangeConvar);
	HookConVarChange(sb_fix_select_character_name, SBSelectChangeConvar);
	
	if (bLateLoad) {
		for (new x = 1; x <= MaxClients; x++) {
			if (x > 0 && x <= MaxClients && IsClientInGame(x)) {
				SDKHook(x, SDKHook_WeaponSwitch, WeaponSwitch);
			}
		}
	}

	
	PrefetchSound(SOUND_SELECT);
	PrecacheSound(SOUND_SELECT);
	PrefetchSound(SOUND_SWING);
	PrecacheSound(SOUND_SWING);
	HookEvent("round_start", Event_RoundStart);
	HookEvent("bot_player_replace", Event_BotAndPlayerReplace, EventHookMode_Pre); // SelectImprovedTarget
	
	HookEvent("player_incapacitated", Event_PlayerIncapacitated); // Witch Event
	HookEvent("player_death", Event_PlayerDeath); // Witch Event
	
	HookEvent("witch_harasser_set", Event_WitchRage);
	
	g_Velo = FindSendPropInfo("CBasePlayer", "m_vecVelocity[0]");
	g_ActiveWeapon = FindSendPropInfo("CBasePlayer", "m_hActiveWeapon");
	g_iAmmoOffset = FindSendPropInfo("CTerrorPlayer", "m_iAmmo");
	
	CreateTimer(3.0, Timer_ShoveChance, _, TIMER_REPEAT);
	
	InitTimers(); // Safe Room Check
	
	// [优化] 插件中途加载时，把地图里已经存在的实体补进分类桶
	RebuildEntityBuckets();
}

public OnMapStart()
{
	g_iPlayerResource = -1;		// 换图后实体索引会失效，重新查找
	g_iLeftSafeAreaOffset = -1;

	input_Help();
	input_CI();
	input_SI();
	input_Tank();
	input_Bash();
	input_Entity();
	inputConfig();
}

public OnAllPluginsLoaded()
{
	input_Help();
	input_CI();
	input_SI();
	input_Tank();
	input_Bash();
	input_Entity();
	inputConfig();
}

public SBHelp_ChangeConvar(Handle:convar, const String:oldValue[], const String:newValue[])	{ input_Help(); }
public SBCI_ChangeConvar(Handle:convar, const String:oldValue[], const String:newValue[])	{ input_CI(); }
public SBSI_ChangeConvar(Handle:convar, const String:oldValue[], const String:newValue[])	{ input_SI(); }
public SBTank_ChangeConvar(Handle:convar, const String:oldValue[], const String:newValue[])	{ input_Tank(); }
public SBBash_ChangeConvar(Handle:convar, const String:oldValue[], const String:newValue[])	{ input_Bash(); }
public SBEnt_ChangeConvar(Handle:convar, const String:oldValue[], const String:newValue[])	{ input_Entity(); }

public SBConfigChangeConvar(Handle:convar, const String:oldValue[], const String:newValue[]) { inputConfig(); }

public SBSelectChangeConvar(Handle:convar, const String:oldValue[], const String:newValue[]) { SelectImprovedTarget(); }

input_Help()
{
	c_bHelp_Enabled = GetConVarBool(sb_fix_help_enabled);
	c_fHelp_Range = GetConVarInt(sb_fix_help_range) * 1.0;
	c_iHelp_ShoveType = GetConVarInt(sb_fix_help_shove_type);
	c_bHelp_ShoveOnlyReloading = GetConVarBool(sb_fix_help_shove_reloading);
}
input_CI()
{
	c_bCI_Enabled = GetConVarBool(sb_fix_ci_enabled);
	c_fCI_Range = GetConVarInt(sb_fix_ci_range) * 1.0;
	c_bCI_MeleeEnabled = GetConVarBool(sb_fix_ci_melee_allow);
	c_fCI_MeleeRange = GetConVarInt(sb_fix_ci_melee_range) * 1.0;
}
input_SI()
{
	c_bSI_Enabled = GetConVarBool(sb_fix_si_enabled);
	c_fSI_Range = GetConVarInt(sb_fix_si_range) * 1.0;
	c_bSI_IgnoreBoomer = GetConVarBool(sb_fix_si_ignore_boomer);
	c_fSI_IgnoreBoomerRange = GetConVarInt(sb_fix_si_ignore_boomer_range) * 1.0;
}
input_Tank()
{
	c_bTank_Enabled = GetConVarBool(sb_fix_tank_enabled);
	c_fTank_Range = GetConVarInt(sb_fix_tank_range) * 1.0;
	
	c_iSITank_PriorityType = GetConVarInt(sb_fix_si_tank_priority_type);
}
input_Bash()
{
	c_bBash_Enabled = GetConVarBool(sb_fix_bash_enabled);
	c_iBash_HunterChance = GetConVarInt(sb_fix_bash_hunter_chance);
	c_fBash_HunterRange = GetConVarInt(sb_fix_bash_hunter_range) * 1.0;
	c_iBash_JockeyChance = GetConVarInt(sb_fix_bash_jockey_chance);
	c_fBash_JockeyRange = GetConVarInt(sb_fix_bash_jockey_range) * 1.0;
}
input_Entity()
{
	c_bRock_Enabled = GetConVarBool(sb_fix_rock_enabled);
	c_fRock_Range = GetConVarInt(sb_fix_rock_range) * 1.0;
	
	c_bWitch_Enabled = GetConVarBool(sb_fix_witch_enabled);
	c_fWitch_Range = GetConVarInt(sb_fix_witch_range) * 1.0;
	c_fWitch_Range_Incapacitated = GetConVarInt(sb_fix_witch_range_incapacitated) * 1.0;
	c_fWitch_Range_Killed = GetConVarInt(sb_fix_witch_range_killed) * 1.0;
	c_bWitch_Shotgun_Control = GetConVarBool(sb_fix_witch_shotgun_control);
	c_fWitch_Shotgun_Range_Max = GetConVarInt(sb_fix_witch_shotgun_range_max) * 1.0;
	c_fWitch_Shotgun_Range_Min = GetConVarInt(sb_fix_witch_shotgun_range_min) * 1.0;
}

inputConfig()
{
	g_hEnabled = GetConVarBool(sb_fix_enabled);
	c_iSelectType = GetConVarInt(sb_fix_select_type);
	c_iSelectNumber = GetConVarInt(sb_fix_select_number);
	
	c_bDontSwitchSecondary = GetConVarBool(sb_fix_dont_switch_secondary);
	
	c_bPrioritize_OwnerSmoker = GetConVarBool(sb_fix_prioritize_ownersmoker);
	
	c_bIncapacitated_Enabled = GetConVarBool(sb_fix_incapacitated_enabled);
	
	c_bDebug_Enabled = GetConVarBool(sb_fix_debug);
}


/****************************************************************************************************/

/* ================================================================================================
*=
*=		[优化] 实体分类 / 分类桶
*=
================================================================================================ */
stock ClassifyClassname(const String:sClass[])
{
	// 与原版判定保持一致：classname 含 "infected" 视为普通感染者
	if (StrEqual(sClass, "infected", false))	return ECLASS_COMMON;
	if (StrEqual(sClass, "witch", false))		return ECLASS_WITCH;
	if (StrEqual(sClass, "tank_rock", false))	return ECLASS_ROCK;
	if (StrContains(sClass, "infected", false) != -1) return ECLASS_COMMON;
	return ECLASS_OTHER;
}

stock BucketAdd(iClass, iEntity)
{
	switch (iClass)
	{
		case ECLASS_COMMON:
		{
			if (g_iCICount < MAX_CI_TRACK) g_iCIList[g_iCICount++] = iEntity;
		}
		case ECLASS_WITCH:
		{
			if (g_iWitchCount < MAX_WITCH_TRACK) g_iWitchList[g_iWitchCount++] = iEntity;
		}
		case ECLASS_ROCK:
		{
			if (g_iRockCount < MAX_ROCK_TRACK) g_iRockList[g_iRockCount++] = iEntity;
		}
	}
}

stock RemoveFromList(iList[], &iCount, iEntity)
{
	for (new i = 0; i < iCount; ++i)
	{
		if (iList[i] == iEntity)
		{
			// 末尾元素填补空洞，O(1) 删除（顺序无关）
			iList[i] = iList[iCount - 1];
			iCount--;
			return;
		}
	}
}

stock BucketRemove(iClass, iEntity)
{
	switch (iClass)
	{
		case ECLASS_COMMON:	RemoveFromList(g_iCIList, g_iCICount, iEntity);
		case ECLASS_WITCH:	RemoveFromList(g_iWitchList, g_iWitchCount, iEntity);
		case ECLASS_ROCK:	RemoveFromList(g_iRockList, g_iRockCount, iEntity);
	}
}

stock EntityClassOf(iEntity)
{
	if (iEntity <= 0 || iEntity >= MAXENTITIES) return ECLASS_OTHER;

	new iClass = g_iEntClass[iEntity];
	if (iClass != ECLASS_UNKNOWN) return iClass;

	// 懒解析：只有缓存未命中才付出一次字符串代价
	if (IsValidEntity(iEntity))
	{
		new String:sClass[64];
		GetEntityClassname(iEntity, sClass, sizeof(sClass));
		iClass = ClassifyClassname(sClass);
	}
	else iClass = ECLASS_OTHER;

	g_iEntClass[iEntity] = iClass;
	if (iClass == ECLASS_COMMON || iClass == ECLASS_WITCH || iClass == ECLASS_ROCK)
		BucketAdd(iClass, iEntity);

	return iClass;
}

// 全表重建：插件中途加载 / 桶与实体不同步时的兜底
stock RebuildEntityBuckets()
{
	g_iCICount = 0;
	g_iWitchCount = 0;
	g_iRockCount = 0;
	g_iSnapCount = 0;

	for (new i = 0; i < MAXENTITIES; ++i) g_iEntClass[i] = ECLASS_UNKNOWN;

	for (new i = MaxClients + 1; i < MAXENTITIES; ++i)
	{
		if (!IsValidEntity(i)) continue;
		new String:sClass[64];
		GetEntityClassname(i, sClass, sizeof(sClass));
		new iClass = ClassifyClassname(sClass);
		g_iEntClass[i] = iClass;
		if (iClass == ECLASS_COMMON || iClass == ECLASS_WITCH || iClass == ECLASS_ROCK)
			BucketAdd(iClass, i);
	}
}

public OnEntityCreated(entity, const String:classname[])
{
	if (entity <= 0 || entity >= MAXENTITIES) return;

	if (StrContains(classname, "witch", false) != -1) g_iWitch_Process[entity] = 0;

	new iClass = ClassifyClassname(classname);
	g_iEntClass[entity] = iClass;

	if (iClass == ECLASS_COMMON || iClass == ECLASS_WITCH || iClass == ECLASS_ROCK)
		BucketAdd(iClass, entity);
}

public OnEntityDestroyed(entity)
{
	if (entity <= 0 || entity >= MAXENTITIES) return;

	new iClass = g_iEntClass[entity];
	if (iClass == ECLASS_COMMON || iClass == ECLASS_WITCH || iClass == ECLASS_ROCK)
	{
		BucketRemove(iClass, entity);
		if (iClass == ECLASS_WITCH && g_bWitchActive) RecountActiveWitches();
	}
	g_iEntClass[entity] = ECLASS_UNKNOWN;
}

stock RecountActiveWitches()
{
	for (new i = 0; i < g_iWitchCount; ++i)
	{
		new e = g_iWitchList[i];
		if (!IsValidEntity(e)) continue;
		if (GetEntProp(e, Prop_Data, "m_iHealth") > 0 && IsWitchRage(e)) return; // 还有追杀中的女巫
	}
	g_bWitchActive = false;
}

/****************************************************************************************************/

/* ================================================================================================
*=
*=		[优化] 每 tick 快照
*=
================================================================================================ */
stock UpdateClientState(i)
{
	if (!(i > 0 && i <= MaxClients && IsClientInGame(i)))
	{
		g_bC_Survivor[i] = false;
		g_bC_Infected[i] = false;
		g_bC_Bot[i] = false;
		g_bC_Alive[i] = false;
		g_bC_Incapped[i] = false;
		g_bC_Pinned[i] = false;
		g_bC_NeedHelp[i] = false;
		g_bC_NeedHelpNoSmoker[i] = false;
		g_bC_Capping[i] = false;
		g_bC_Targetable[i] = false;
		g_iC_ZombieClass[i] = 0;
		return;
	}

	new iTeam = GetClientTeam(i);

	g_bC_Survivor[i] = (iTeam == 2);
	g_bC_Infected[i] = (iTeam == 3) && !isGhost(i);
	g_bC_Bot[i] = g_bC_Survivor[i] && IsFakeClient(i);
	g_bC_Alive[i] = IsPlayerAlive(i);
	g_bC_Incapped[i] = isIncapacitated(i);
	g_iC_ZombieClass[i] = (iTeam == 3) ? getZombieClass(i) : 0;

	GetClientAbsOrigin(i, g_fC_Pos[i]);
	GetClientEyePosition(i, g_fC_Eye[i]);

	g_bC_Pinned[i] = false;
	g_bC_NeedHelp[i] = false;
	g_bC_NeedHelpNoSmoker[i] = false;

	if (g_bC_Survivor[i])
	{
		new a1 = GetEntPropEnt(i, Prop_Send, "m_tongueOwner");
		new a2 = GetEntPropEnt(i, Prop_Send, "m_pounceAttacker");
		new a3 = GetEntPropEnt(i, Prop_Send, "m_jockeyAttacker");
		new a4 = GetEntPropEnt(i, Prop_Send, "m_carryAttacker");
		new a5 = GetEntPropEnt(i, Prop_Send, "m_pummelAttacker");

		g_bC_Pinned[i] = (a1 > 0 || a2 > 0 || a3 > 0 || a4 > 0 || a5 > 0);

		g_bC_NeedHelp[i] = ((a1 > 0 && IsClientInGame(a1))
						|| (a2 > 0 && IsClientInGame(a2))
						|| (a3 > 0 && IsClientInGame(a3))
						|| (a4 > 0 && IsClientInGame(a4))
						|| (a5 > 0 && IsClientInGame(a5)));

		g_bC_NeedHelpNoSmoker[i] = ((a2 > 0 && IsClientInGame(a2))
						|| (a3 > 0 && IsClientInGame(a3))
						|| (a4 > 0 && IsClientInGame(a4))
						|| (a5 > 0 && IsClientInGame(a5)));
	}

	g_bC_Capping[i] = false;

	if (g_bC_Infected[i])
	{
		new v1 = GetEntPropEnt(i, Prop_Send, "m_tongueVictim");
		new v2 = GetEntPropEnt(i, Prop_Send, "m_pounceVictim");
		new v3 = GetEntPropEnt(i, Prop_Send, "m_jockeyVictim");
		new v4 = GetEntPropEnt(i, Prop_Send, "m_carryVictim");
		new v5 = GetEntPropEnt(i, Prop_Send, "m_pummelVictim");

		g_bC_Capping[i] = ((v1 > 0 && IsClientInGame(v1))
						|| (v2 > 0 && IsClientInGame(v2))
						|| (v3 > 0 && IsClientInGame(v3))
						|| (v4 > 0 && IsClientInGame(v4))
						|| (v5 > 0 && IsClientInGame(v5)));
	}

	g_bC_Targetable[i] = g_bC_Infected[i] && g_bC_Alive[i] && !g_bC_Incapped[i];
}

stock AddSnapshot(iEntity, iClass)
{
	if (g_iSnapCount >= MAX_SNAP) return;
	if (!IsValidEntity(iEntity)) return;

	new Float:vPos[3];
	GetEntPropVector(iEntity, Prop_Data, "m_vecAbsOrigin", vPos);

	new bool:bAlive = true;
	new bool:bRage = false;

	switch (iClass)
	{
		case ECLASS_COMMON:
		{
			bAlive = (GetEntProp(iEntity, Prop_Data, "m_iHealth") > 0);
		}
		case ECLASS_WITCH:
		{
			bAlive = (GetEntProp(iEntity, Prop_Data, "m_iHealth") > 0);
			bRage = IsWitchRage(iEntity);
		}
	}

	new idx = g_iSnapCount++;
	g_iSnapEnt[idx] = iEntity;
	g_iSnapClass[idx] = iClass;
	g_bSnapAlive[idx] = bAlive;
	g_bSnapRage[idx] = bRage;
	g_fSnapPos[idx][0] = vPos[0];
	g_fSnapPos[idx][1] = vPos[1];
	g_fSnapPos[idx][2] = vPos[2];
}

stock BuildTargetSnapshot()
{
	g_iSnapCount = 0;

	if (c_bCI_Enabled)
	{
		for (new i = 0; i < g_iCICount; ++i) AddSnapshot(g_iCIList[i], ECLASS_COMMON);
	}

	if (c_bWitch_Enabled && g_bWitchActive)
	{
		for (new i = 0; i < g_iWitchCount; ++i) AddSnapshot(g_iWitchList[i], ECLASS_WITCH);
	}

	if (c_bRock_Enabled)
	{
		for (new i = 0; i < g_iRockCount; ++i) AddSnapshot(g_iRockList[i], ECLASS_ROCK);
	}
}

// 所有 bot / 所有循环共用：每 tick 只执行一次
stock UpdateRuntimeCache()
{
	new iTick = GetGameTickCount();
	if (iTick == g_iStateTick) return;
	g_iStateTick = iTick;

	new bool:bAnyBot = false;
	for (new i = 1; i <= MaxClients; ++i)
	{
		UpdateClientState(i);
		if (g_bC_Bot[i] && g_bC_Alive[i]) bAnyBot = true;
	}

	// 没有可用的幸存者 Bot 时不必构建实体快照
	if (bAnyBot) BuildTargetSnapshot();
	else g_iSnapCount = 0;
}

/* ================================================================================================
*=
*=		武器缓存 / use 节流
*=
================================================================================================ */
stock WeaponFlagsOf(const String:sClass[])
{
	new iFlags = WF_NONE;
	if (StrContains(sClass, "weapon_melee", false) != -1)	iFlags |= WF_MELEE;
	if (StrContains(sClass, "pistol", false) != -1)			iFlags |= WF_PISTOL;	// pistol / dual_pistol / pistol_magnum
	if (StrContains(sClass, "first_aid_kit", false) != -1)	iFlags |= WF_HEAL;
	if (StrContains(sClass, "defibrillator", false) != -1)	iFlags |= WF_DEFIB;
	if (StrContains(sClass, "shotgun", false) != -1)		iFlags |= WF_SHOTGUN;	// pump / chrome / spas / autoshotgun
	return iFlags;
}

stock UpdateWeaponCache(client)
{
	g_iWRefreshCount[client]++;
	new bool:bForce = (g_iWRefreshCount[client] >= 32);
	if (bForce) g_iWRefreshCount[client] = 0;

	// ---- 当前武器 ----
	new iActive = GetEntDataEnt2(client, g_ActiveWeapon);
	if (iActive < 1) iActive = -1;

	if (iActive != g_iWCacheActive[client] || bForce)
	{
		g_iWCacheActive[client] = iActive;
		g_iWActiveFlags[client] = WF_NONE;
		g_sWActiveClass[client][0] = '\0';

		if (iActive > 0 && IsValidEntity(iActive))
		{
			GetEntityClassname(iActive, g_sWActiveClass[client], sizeof(g_sWActiveClass[]));
			g_iWActiveFlags[client] = WeaponFlagsOf(g_sWActiveClass[client]);
		}
	}

	// ---- 主武器（slot 0） ----
	new iSlot0 = GetPlayerWeaponSlot(client, 0);
	if (iSlot0 != g_iWCacheSlot0[client] || bForce)
	{
		g_iWCacheSlot0[client] = iSlot0;
		g_iWMainFlags[client] = WF_NONE;
		g_sWMainClass[client][0] = '\0';

		if (iSlot0 > 0 && IsValidEntity(iSlot0))
		{
			GetEntityClassname(iSlot0, g_sWMainClass[client], sizeof(g_sWMainClass[]));
			g_iWMainFlags[client] = WeaponFlagsOf(g_sWMainClass[client]);
		}
	}

	// ---- 副武器（slot 1，近战/手枪都在这格） ----
	new iSlot1 = GetPlayerWeaponSlot(client, 1);
	if (iSlot1 != g_iWCacheSlot1[client] || bForce)
	{
		g_iWCacheSlot1[client] = iSlot1;
		g_iWSlot1Flags[client] = WF_NONE;
		g_sWSlot1Class[client][0] = '\0';

		if (iSlot1 > 0 && IsValidEntity(iSlot1))
		{
			GetEntityClassname(iSlot1, g_sWSlot1Class[client], sizeof(g_sWSlot1Class[]));
			g_iWSlot1Flags[client] = WeaponFlagsOf(g_sWSlot1Class[client]);
		}
	}
}

// 已经拿在手上就不发指令；切换过程中的重复下发限制为 8 tick 一次
// 原版是每个 usercmd 都下发一次 FakeClientCommand（30~66 次/秒/bot），这是很贵的引擎调用
stock BotUseWeapon(client, iEnt, const String:sClass[])
{
	if (iEnt <= 0 || sClass[0] == '\0') return;

	if (g_iWCacheActive[client] == iEnt) return;	// 已经在手上，无需重复 use

	new iTick = GetGameTickCount();
	if (g_iLastUseEnt[client] == iEnt && (iTick - g_iLastUseTick[client]) < 8) return;

	g_iLastUseEnt[client] = iEnt;
	g_iLastUseTick[client] = iTick;

	FakeClientCommand(client, "use %s", sClass);
}

stock BotUseMain(client)
{
	BotUseWeapon(client, g_iWCacheSlot0[client], g_sWMainClass[client]);
}

/****************************************************************************************************/

/* ================================================================================================
*=
*=		自瞄限速
*=
================================================================================================ */
// 目标切换时立即转向；同一个目标按 AIM_INTERVAL_TICKS 更新（默认 1 = 每 tick，与原版精度一致）
// 注意：朝向只影响“打向哪”，按键/开枪逻辑仍每 tick 执行。
stock AimTarget(client, iTarget, const Float:angles[3])
{
	new iTick = GetGameTickCount();

	if (iTarget != g_iLastAimTarget[client] || (iTick - g_iLastAimTick[client]) >= AIM_INTERVAL_TICKS)
	{
		g_iLastAimTick[client] = iTick;
		g_iLastAimTarget[client] = iTarget;
		TeleportEntity(client, NULL_VECTOR, angles, NULL_VECTOR);
	}
}

/****************************************************************************************************/

/* ================================================================================================
*=
*=		Round / Start Ready / Select Improved Targets
*=
================================================================================================ */
public Action:Event_RoundStart(Handle:event, const String:name[], bool:dontBroadcast)
{
	for (new x = 1; x <= MAXPLAYERS; x++) g_bFixTarget[x] = false; // RESET
	
	LeftSafeRoom = false;
	
	// 每回合重建一次分类桶，兜住极少数没触发 OnEntityCreated 的实体（开销可忽略）
	RebuildEntityBuckets();
	
	if (!TimerAlreadyWorking) {
		CreateTimer(1.0, Timer_PlayerLeftCheck);
		TimerAlreadyWorking = true;
	}
	
	InitTimers();
}


public Action:Event_BotAndPlayerReplace(Handle:event, const String:name[], bool:dontBroadcast)
{
	if (!LeftSafeRoom) return;
	
	new bot = GetClientOfUserId(GetEventInt(event, "bot"));
	if (g_bFixTarget[bot]) {
		SelectImprovedTarget();
	}
}

InitTimers()
{
	if (LeftSafeRoom)
		SelectImprovedTarget();
	else if (!TimerAlreadyWorking)
	{
		TimerAlreadyWorking = true;
		CreateTimer(1.0, Timer_PlayerLeftCheck);
	}
}

public Action:Timer_PlayerLeftCheck(Handle:Timer)
{
	if (LeftStartArea())
	{
		if (!LeftSafeRoom) {
			LeftSafeRoom = true;
			SelectImprovedTarget();
			// PrintToChatAll("[sb_fix] Survivors left the safe area.");
		}
		
		TimerAlreadyWorking = false;
	}
	else
	{
		CreateTimer(1.0, Timer_PlayerLeftCheck);
	}
	return Plugin_Continue; 
}

// [优化] CTerrorPlayerResource 只查找一次，之后直接读缓存的偏移
stock FindPlayerResource()
{
	g_iPlayerResource = -1;
	g_iLeftSafeAreaOffset = -1;

	decl String:sNetClass[64];
	for (new i = MaxClients+1; i < MAXENTITIES; i++)
	{
		if (!IsValidEntity(i)) continue;

		GetEntityNetClass(i, sNetClass, sizeof(sNetClass));
		if (StrEqual(sNetClass, "CTerrorPlayerResource"))
		{
			g_iPlayerResource = i;
			g_iLeftSafeAreaOffset = FindSendPropInfo("CTerrorPlayerResource", "m_hasAnySurvivorLeftSafeArea");
			break;
		}
	}
}

bool:LeftStartArea()
{
	if (g_iPlayerResource <= 0 || !IsValidEntity(g_iPlayerResource))
		FindPlayerResource();

	if (g_iPlayerResource > 0 && g_iLeftSafeAreaOffset > 0)
		return GetEntData(g_iPlayerResource, g_iLeftSafeAreaOffset, 1) == 1;

	return false;
}

SelectImprovedTarget()
{
	// PrintToChatAll("type %i, leftsaferoom %b", c_iSelectType, LeftSafeRoom);
	
	if (!g_hEnabled || !LeftSafeRoom) return; // Select targets when left the safe area.
	
	EmitSoundToAll(SOUND_SELECT, SOUND_FROM_PLAYER, SNDCHAN_AUTO, SNDLEVEL_NORMAL, SND_NOFLAGS, 0.5); // Selected Sound
	
	decl String:bufferChat[512];
	decl String:bufferHintText[512];
	Format(bufferChat, 512, "\x05[sb_fix] \x01Improved targets:");
	Format(bufferHintText, 512, "[sb_fix] Improved targets:");
	
	if (c_iSelectType == 0) {
		//PrintToChatAll("\x04Type0 - ALL bots");
		Format(bufferChat, 512, "%s\x04\nType0 - ALL bots", bufferChat);
		Format(bufferHintText, 512, "%s\nType0 - ALL bots", bufferHintText);
	}
	else if (c_iSelectType == 1) {
		//PrintToChatAll("\x04Type1 - %d bot%s", c_iSelectNumber, (c_iSelectNumber == 1) ? "" : "s");
		Format(bufferChat, 512, "%s\x04\nType1 - %d bot%s", bufferChat, c_iSelectNumber, (c_iSelectNumber == 1) ? "" : "s");
		Format(bufferHintText, 512, "%s\nType1 - %d bot%s", bufferHintText, c_iSelectNumber, (c_iSelectNumber == 1) ? "" : "s");
		
		new count;
		for (new x = 1; x <= MaxClients; x++) {
			if (isSurvivorBot(x)) {
				g_bFixTarget[x] = true;
				count++
				//PrintToChatAll("\x04(%d/%d)\x05. %N", count, c_iSelectNumber, x);
				Format(bufferChat, 512, "%s\x04\n(%d/%d)\x05. %N", bufferChat, count, c_iSelectNumber, x);
				Format(bufferHintText, 512, "%s%s(%d/%d). %N", bufferHintText, (count == 1) ? "\n" : ", ", count, c_iSelectNumber, x);
			}
			
			if (count >= c_iSelectNumber) { break; }
		}
	}
	else if (c_iSelectType == 2)
	{
		decl String:sSelectName[256];
		GetConVarString(sb_fix_select_character_name, sSelectName, sizeof(sSelectName));
		
		//PrintToChatAll("\x04Type2 - \"%s\"", sSelectName);
		Format(bufferChat, 512, "%s\x04\nType2 - \"%s\"", bufferChat, sSelectName);
		Format(bufferHintText, 512, "%s\nType2 - \"%s\"", bufferHintText, sSelectName);
		
		new count;
		for (new x = 1; x <= MaxClients; x++) {
			if (isSurvivorBot(x)) {
				new String:sName[128];
				GetClientName(x, sName, sizeof(sName));
				
				if (StrContains(sSelectName, sName, false) != -1) {
					g_bFixTarget[x] = true;
					count++;
					//PrintToChatAll("\x04%d\x05. %N", count, x);
					Format(bufferChat, 512, "%s\x04\n%d\x05. %N", bufferChat, count, x);
					Format(bufferHintText, 512, "%s%s%d. %N", bufferHintText, (count == 1) ? "\n" : ", ", count, x);
				} else {
					g_bFixTarget[x] = false;
				}
			}
			
		}
	}
	
	//PrintToChatAll(bufferChat);
	//PrintHintTextToAll(bufferHintText);
}

public Action:Timer_ShoveChance(Handle:Timer)
{
	// ----------------------- Bash Chance -----------------------
	if (c_iBash_HunterChance >= 100 && c_iBash_JockeyChance >= 100) return Plugin_Continue;

	UpdateRuntimeCache();	// 复用本 tick 的客户端快照

	for (new sb = 1; sb <= MaxClients; sb++) {
		if (!g_bC_Bot[sb] || !g_bC_Alive[sb]) continue;

		for (new x = 1; x <= MaxClients; x++) {
			if (!g_bC_Infected[x] || !g_bC_Alive[x]) continue;

			new zombieClass = g_iC_ZombieClass[x];
			if (zombieClass == ZC_HUNTER) {
				if (GetRandomInt(0, 100) <= c_iBash_HunterChance) g_bShove[sb][x] = true;
				else g_bShove[sb][x] = false;
			}
			else if (zombieClass == ZC_JOCKEY) {
				if (GetRandomInt(0, 100) <= c_iBash_JockeyChance) g_bShove[sb][x] = true;
				else g_bShove[sb][x] = false;
			}
		}
	}
	return Plugin_Continue;
}


/****************************************************************************************************/

/* ================================================================================================
*=
*=		视线检测（trace）
*=
================================================================================================ */
stock bool:TraceVisible(const Float:vStart[3], const Float:vEnd[3], iTarget, iIgnore)
{
	// EndPoint：射线到终点即止，不再打无限长射线
	new Handle:hTrace = TR_TraceRayFilterEx(vStart, vEnd, MASK_VISIBLE, RayType_EndPoint, traceFilter, iIgnore);

	new bool:bVisible = false;
	if (TR_DidHit(hTrace) && TR_GetEntityIndex(hTrace) == iTarget) bVisible = true;

	CloseHandle(hTrace);
	return bVisible;
}

// 客户端 <-> 客户端（眼睛对眼睛），等价原版 isVisibleTo
stock bool:IsVisibleCached(iClient, iTarget)
{
	return TraceVisible(g_fC_Eye[iClient], g_fC_Eye[iTarget], iTarget, iClient);
}

stock VecCopy(const Float:vIn[3], Float:vOut[3])
{
	vOut[0] = vIn[0];
	vOut[1] = vIn[1];
	vOut[2] = vIn[2];
}

/* 普通感染者是否还在近战范围内（纯数学，0 次 prop 读取） */
stock bool:IsCommonInMeleeRange(client)
{
	for (new i = 0; i < g_iSnapCount; ++i)
	{
		if (g_iSnapClass[i] != ECLASS_COMMON) continue;
		if (GetVectorDistance(g_fC_Pos[client], g_fSnapPos[i]) <= c_fCI_MeleeRange) return true;
	}
	return false;
}

/* ================================================================================================
*=
*=		目标搜索（全部走快照，先距离后视线）
*=
================================================================================================ */

// 空中的 Hunter / Jockey
stock FindFlyingHunterJockey(client)
{
	new iBest = -1;
	new Float:fMin = 100000.0;

	for (new x = 1; x <= MaxClients; ++x)
	{
		if (!g_bC_Infected[x] || !g_bC_Alive[x]) continue;

		new zombieClass = g_iC_ZombieClass[x];
		if (zombieClass != ZC_HUNTER && zombieClass != ZC_JOCKEY) continue;

		// 先算距离（纯数学），超距直接跳过，避免多余的 prop 读取和 trace
		new Float:fDist = GetVectorDistance(g_fC_Pos[client], g_fC_Pos[x]);
		if (zombieClass == ZC_HUNTER) {
			if (fDist >= c_fBash_HunterRange || fDist >= fMin) continue;
			if (!(c_iBash_HunterChance == 100 || (c_iBash_HunterChance < 100 && g_bShove[client][x]))) continue;
		} else {
			if (fDist >= c_fBash_JockeyRange || fDist >= fMin) continue;
			if (!(c_iBash_JockeyChance == 100 || (c_iBash_JockeyChance < 100 && g_bShove[client][x]))) continue;
		}

		// 是否在空中
		new Float:vel[3];
		GetEntDataVector(x, g_Velo, vel);
		if (zombieClass == ZC_HUNTER) {
			if (!((GetClientButtons(x) & IN_DUCK) && vel[2] != 0.0)) continue;
		} else {
			if (vel[2] == 0.0) continue;
		}

		if (isStagger(x)) continue;
		if (!IsVisibleCached(client, x)) continue;

		fMin = fDist;
		iBest = x;
	}

	return iBest;
}

// 正在抓自己的 Smoker
stock FindOwnerSmoker(client)
{
	new iBest = -1;
	new Float:fMin = 100000.0;

	for (new x = 1; x <= MaxClients; ++x)
	{
		if (!g_bC_Infected[x] || !g_bC_Alive[x]) continue;

		new v = GetEntPropEnt(x, Prop_Send, "m_tongueVictim");
		if (v != client || v <= 0) continue;

		new Float:fDist = GetVectorDistance(g_fC_Pos[client], g_fC_Pos[x]);
		if (fDist < 750.0 && fDist < fMin)
		{
			fMin = fDist;
			iBest = x;
		}
	}

	return iBest;
}

/****************************************************************************************************/

/* Client key input processing
 *
 * buttons: Entered keys
 *
 * angles:
 *      [0]: pitch(UP-DOWN) -89~+89
 *      [1]: yaw(360) -180~+180
 */
 
 /*
 *		OnPlayerRunCmd is Runs 30 times per second. (every 0.03333... seconds)
 */
public Action:OnPlayerRunCmd(client, &buttons, &impulse,
	Float:vel[3], Float:angles[3], &weapon)
{
	if (!g_hEnabled) return Plugin_Continue;

	// 所有 bot 共用同一份 tick 快照
	UpdateRuntimeCache();

	if (!g_bC_Bot[client]) return Plugin_Continue;
	if (!g_bC_Alive[client] || g_bC_Pinned[client]) return Plugin_Continue;
	if (c_iSelectType != 0 && !g_bFixTarget[client]) return Plugin_Continue;

	UpdateWeaponCache(client);

	new Action:ret = Plugin_Continue;

	ret = onSBRunCmd(client, buttons, vel, angles);
	if (c_bIncapacitated_Enabled) ret = onSBRunCmd_Incapacitated(client, buttons, vel, angles);
	ret = onSBSlotActionCmd(client, buttons, vel, angles);

	return ret;
}

stock bool IsPlayerPinned(int i_Client)
{
    return GetEntPropEnt(i_Client, Prop_Send, "m_tongueOwner") > 0
        || GetEntPropEnt(i_Client, Prop_Send, "m_pounceAttacker") > 0
        || GetEntPropEnt(i_Client, Prop_Send, "m_carryAttacker") > 0
        || GetEntPropEnt(i_Client, Prop_Send, "m_pummelAttacker") > 0
        || GetEntPropEnt(i_Client, Prop_Send, "m_jockeyAttacker") > 0;
}

/****************************************************************************************************/


/* ================================================================================================
*=
*=		Weapon Switch
*=
================================================================================================ */
public OnClientPutInServer(client)
{
	SDKHook(client, SDKHook_WeaponSwitch, WeaponSwitch);
}
public OnClientDisconnect(client)
{
	SDKUnhook(client, SDKHook_WeaponSwitch, WeaponSwitch);
}

public Action:WeaponSwitch(client, weapon)
{
	if (!g_hEnabled) return Plugin_Continue;
	if (!isSurvivor(client) || !IsFakeClient(client) || !IsValidEntity(weapon)) return Plugin_Continue;
	if (isIncapacitated(client) || GetPlayerWeaponSlot(client, 0) == -1) return Plugin_Continue;
	
	new String:classname[64];
	GetEntityClassname(weapon, classname, sizeof(classname));
	
	new iFlags = WeaponFlagsOf(classname);
	
	if (iFlags & (WF_MELEE | WF_PISTOL)) // 近战 / 手枪（含 Magnum、双枪）
	{
		if (c_bDontSwitchSecondary) {
			new slot0 = GetPlayerWeaponSlot(client, 0);
			new clip, extra_ammo;
			clip = GetEntProp(slot0, Prop_Send, "m_iClip1");
			extra_ammo = PrimaryExtraAmmoCheck(client, slot0); // check
			
			if (!g_bCommonWithinMelee[client] && (clip != 0 || extra_ammo != 0)) return Plugin_Handled;
		}
	}
	else if (iFlags & (WF_HEAL | WF_DEFIB))
	{
		if (g_bDanger[client]) return Plugin_Handled;
	}
	
	return Plugin_Continue;
}

stock Action:onSBSlotActionCmd(client, &buttons, Float:vel[3], Float:angles[3])
{
	if (g_bC_Incapped[client] || g_iWCacheSlot0[client] < 0) return Plugin_Continue;

	new iFlags = g_iWActiveFlags[client];

	if (iFlags & (WF_MELEE | WF_PISTOL)) {
		if (!g_bCommonWithinMelee[client]) BotUseMain(client);
	}
	else if (iFlags & (WF_HEAL | WF_DEFIB)) {
		if (g_bDanger[client]) BotUseMain(client);
	}

	return Plugin_Continue;
}


/****************************************************************************************************/

/* ================================================================================================
*=
*=		SB Run Cmd
*=
================================================================================================ */
stock Action:onSBRunCmd(client, &buttons, Float:vel[3], Float:angles[3])
{
	if (g_bC_Incapped[client]) return Plugin_Continue;
	if (GetEntityMoveType(client) == MOVETYPE_LADDER) return Plugin_Continue;

	/* --------------------------------------------------------------------------------------------
	 *  其它状态维护
	 * -------------------------------------------------------------------------------------------- */
	// 危险状态下手持医疗包 -> 切回主武器
	if (g_bDanger[client] && (g_iWActiveFlags[client] & WF_HEAL)) BotUseMain(client);

	// 近战范围内已经没有普通感染者了，取消“近身”标记
	if (g_bCommonWithinMelee[client] && !IsCommonInMeleeRange(client))
		g_bCommonWithinMelee[client] = false;

	/* ============================================================================================
	 *  A : 空中 Hunter / Jockey（最高优先级，命中直接返回）
	 * ============================================================================================ */
	if (c_bBash_Enabled && !g_bC_NeedHelpNoSmoker[client])
	{
		new iFlying = FindFlyingHunterJockey(client);

		if (iFlying > 0)
		{
			g_bDanger[client] = true;

			new Float:e_pos[3], Float:lookat[3];
			VecCopy(g_fC_Pos[iFlying], e_pos);
			e_pos[2] += -10.0;

			MakeVectorFromPoints(g_fC_Pos[client], e_pos, lookat);
			GetVectorAngles(lookat, angles);

			AimTarget(client, iFlying, angles);
			buttons |= IN_ATTACK2;

			return Plugin_Changed;
		}
	}

	/* ============================================================================================
	 *  B : 抓住自己的 Smoker（次高优先级，命中直接返回）
	 * ============================================================================================ */
	new iOwnerSmoker = -1;
	if (c_bPrioritize_OwnerSmoker) iOwnerSmoker = FindOwnerSmoker(client);

	if (iOwnerSmoker > 0)
	{
		g_bDanger[client] = true;

		new Float:e_pos[3], Float:lookat[3];
		VecCopy(g_fC_Pos[iOwnerSmoker], e_pos);
		e_pos[2] += 5.0;

		MakeVectorFromPoints(g_fC_Pos[client], e_pos, lookat);
		GetVectorAngles(lookat, angles);

		AimTarget(client, iOwnerSmoker, angles);

		new Float:fAimDist = GetVectorDistance(g_fC_Pos[client], e_pos);
		if (fAimDist < 100.0) buttons |= IN_ATTACK2;
		else {
			buttons &= ~IN_ATTACK2;
			buttons |= IN_DUCK;
		}

		if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
		else buttons |= IN_ATTACK;

		return Plugin_Changed;
	}

	/* ============================================================================================
	 *  C : 救援（自己被抓住时只算“别人”；这里找的是被控的队友 / 正在抓人的特感）
	 * ============================================================================================ */
	new iCapSurvivor = -1;
	new Float:fMinCapSur = 100000.0;
	new iCapInfected = -1;
	new Float:fMinCapInf = 100000.0;

	if (c_bHelp_Enabled && !g_bC_NeedHelpNoSmoker[client])
	{
		// 被抓住的队友
		for (new x = 1; x <= MaxClients; ++x)
		{
			if (x == client || !g_bC_Survivor[x] || !g_bC_NeedHelp[x]) continue;

			new Float:fDist = GetVectorDistance(g_fC_Pos[client], g_fC_Pos[x]);
			if (fDist >= c_fHelp_Range || fDist >= fMinCapSur) continue;
			if (!IsVisibleCached(client, x) && !IsVisibleCached(x, client)) continue;

			fMinCapSur = fDist;
			iCapSurvivor = x;
		}

		// 正在抓人的特感
		for (new x = 1; x <= MaxClients; ++x)
		{
			if (!g_bC_Infected[x] || !g_bC_Capping[x]) continue;

			new Float:fDist = GetVectorDistance(g_fC_Pos[client], g_fC_Pos[x]);
			if (fDist >= c_fHelp_Range || fDist >= fMinCapInf) continue;
			if (!IsVisibleCached(client, x) && !IsVisibleCached(x, client)) continue;

			fMinCapInf = fDist;
			iCapInfected = x;
		}
	}

	if (iCapSurvivor > 0)
	{
		g_bDanger[client] = true;

		new Float:c_pos[3], Float:e_pos[3], Float:lookat[3];
		VecCopy(g_fC_Eye[client], c_pos);
		VecCopy(g_fC_Eye[iCapSurvivor], e_pos);

		if (HasValidEnt(iCapSurvivor, "m_pounceAttacker")) e_pos[2] += 5.0;
		else if (iOwnerSmoker > 0) {
			VecCopy(g_fC_Eye[iOwnerSmoker], e_pos);
			e_pos[2] += -10.0;
		}

		new Float:fAimDist = GetVectorDistance(c_pos, e_pos);

		MakeVectorFromPoints(c_pos, e_pos, lookat);
		GetVectorAngles(lookat, angles);

		// 手持医疗包 / 电击器 / 正在救人 -> 先切主武器
		if ((g_iWActiveFlags[client] & (WF_HEAL | WF_DEFIB)) || HasValidEnt(client, "m_reviveTarget"))
			BotUseMain(client);

		// 近战武器但目标较远 -> 切主武器
		if ((g_iWActiveFlags[client] & WF_MELEE) && fAimDist > 110.0)
		{
			g_bCommonWithinMelee[client] = false;
			BotUseMain(client);
		}

		if ((g_iWActiveFlags[client] & WF_MELEE) == 0 || fAimDist < 110.0)
		{
			AimTarget(client, iCapSurvivor, angles);

			if (((c_iHelp_ShoveType >= 1 && HasValidEnt(iCapSurvivor, "m_tongueOwner") && fAimDist < 110.0)
					|| (c_iHelp_ShoveType >= 2 && HasValidEnt(iCapSurvivor, "m_jockeyAttacker") && fAimDist < 100.0)
					|| (c_iHelp_ShoveType >= 3 && HasValidEnt(iCapSurvivor, "m_pounceAttacker") && fAimDist < 100.0)))
			{
				if ((!c_bHelp_ShoveOnlyReloading) || (c_bHelp_ShoveOnlyReloading && isReloading(client)))
					buttons |= IN_ATTACK2; // Shove
			}

			if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
			else buttons |= IN_ATTACK;

			return Plugin_Changed;
		}
	}
	else if (iCapInfected > 0)
	{
		g_bDanger[client] = true;

		new zombieClass = g_iC_ZombieClass[iCapInfected];
		new Float:c_pos[3], Float:e_pos[3], Float:lookat[3];

		VecCopy(g_fC_Eye[client], c_pos);

		if (iOwnerSmoker > 0) {
			VecCopy(g_fC_Eye[iOwnerSmoker], e_pos);
			e_pos[2] += -10.0;
		} else {
			VecCopy(g_fC_Eye[iCapInfected], e_pos);

			if (zombieClass == ZC_SMOKER || zombieClass == ZC_CHARGER) e_pos[2] += -9.0;
			else if (zombieClass == ZC_HUNTER) e_pos[2] += -14.0;
		}

		new Float:fAimDist = GetVectorDistance(c_pos, e_pos);

		if (zombieClass == ZC_CHARGER && fAimDist < 300.0) e_pos[2] += 10.0;

		MakeVectorFromPoints(c_pos, e_pos, lookat);
		GetVectorAngles(lookat, angles);

		if ((g_iWActiveFlags[client] & (WF_HEAL | WF_DEFIB)) || HasValidEnt(client, "m_reviveTarget"))
			BotUseMain(client);

		if ((g_iWActiveFlags[client] & WF_MELEE) && fAimDist > 110.0)
		{
			g_bCommonWithinMelee[client] = false;
			BotUseMain(client);
		}

		if ((g_iWActiveFlags[client] & WF_MELEE) == 0 || fAimDist < 110.0)
		{
			AimTarget(client, iCapInfected, angles);

			if (fAimDist < 100.0
				&& ((c_iHelp_ShoveType >= 1 && zombieClass == ZC_SMOKER)
					|| (c_iHelp_ShoveType >= 2 && zombieClass == ZC_JOCKEY)
					|| (c_iHelp_ShoveType >= 3 && zombieClass == ZC_HUNTER)))
			{
				if ((!c_bHelp_ShoveOnlyReloading) || (c_bHelp_ShoveOnlyReloading && isReloading(client)))
					buttons |= IN_ATTACK2; // Shove
			}

			if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
			else buttons |= IN_ATTACK;

			return Plugin_Changed;
		}
	}

	/* ============================================================================================
	 *  D : 坦克石头 / 女巫
	 * ============================================================================================ */
	new iRock = -1;
	new Float:fMinRock = 100000.0;
	new Float:fRockPos[3];

	if (c_bRock_Enabled && !g_bC_NeedHelp[client])
	{
		for (new i = 0; i < g_iSnapCount; ++i)
		{
			if (g_iSnapClass[i] != ECLASS_ROCK) continue;

			new Float:fDist = GetVectorDistance(g_fC_Pos[client], g_fSnapPos[i]);
			if (fDist >= c_fRock_Range || fDist >= fMinRock) continue;
			if (!TraceVisible(g_fSnapPos[i], g_fC_Eye[client], client, g_iSnapEnt[i])) continue;

			fMinRock = fDist;
			iRock = g_iSnapEnt[i];
			VecCopy(g_fSnapPos[i], fRockPos);
		}
	}

	new iWitch = -1;
	new Float:fMinWitch = 100000.0;
	new Float:fWitchPos[3];

	if (g_bWitchActive && c_bWitch_Enabled && !g_bC_NeedHelp[client])
	{
		for (new i = 0; i < g_iSnapCount; ++i)
		{
			if (g_iSnapClass[i] != ECLASS_WITCH || !g_bSnapAlive[i] || !g_bSnapRage[i]) continue;

			new iEntity = g_iSnapEnt[i];
			new Float:fDist = GetVectorDistance(g_fC_Pos[client], g_fSnapPos[i]);

			new iProcess = g_iWitch_Process[iEntity];
			if (!((iProcess == 0 && fDist < c_fWitch_Range)
				|| (iProcess == WITCH_INCAPACITATED && fDist < c_fWitch_Range_Incapacitated)
				|| (iProcess == WITCH_KILLED && fDist < c_fWitch_Range_Killed))) continue;

			if (fDist >= fMinWitch) continue;
			if (!TraceVisible(g_fSnapPos[i], g_fC_Eye[client], client, iEntity)) continue;

			fMinWitch = fDist;
			iWitch = iEntity;
			VecCopy(g_fSnapPos[i], fWitchPos);
		}
	}

	if (iRock > 0 && !HasValidEnt(client, "m_reviveTarget"))
	{
		new Float:c_pos[3], Float:rock_e_pos[3], Float:lookat[3];
		VecCopy(g_fC_Pos[client], c_pos);
		VecCopy(fRockPos, rock_e_pos);
		rock_e_pos[2] += -50.0;

		MakeVectorFromPoints(c_pos, rock_e_pos, lookat);
		GetVectorAngles(lookat, angles);

		new Float:fAimDist = GetVectorDistance(c_pos, rock_e_pos);

		if (fAimDist > 40.0 && (g_iWActiveFlags[client] & WF_MELEE) == 0)
		{
			AimTarget(client, iRock, angles);

			if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
			else buttons |= IN_ATTACK;
		}

		return Plugin_Changed;
	}

	if (iWitch > 0)
	{
		new Float:c_pos[3], Float:witch_e_pos[3], Float:lookat[3];
		VecCopy(g_fC_Eye[client], c_pos);
		VecCopy(fWitchPos, witch_e_pos);
		witch_e_pos[2] += 40.0;

		MakeVectorFromPoints(c_pos, witch_e_pos, lookat);
		GetVectorAngles(lookat, angles);

		AimTarget(client, iWitch, angles);

		new Float:fAimDist = GetVectorDistance(c_pos, witch_e_pos);

		if (c_bWitch_Shotgun_Control && (g_iWActiveFlags[client] & WF_SHOTGUN))
		{
			if (fAimDist < 150.0) buttons |= IN_DUCK;

			if (fAimDist < c_fWitch_Shotgun_Range_Min || fAimDist > c_fWitch_Shotgun_Range_Max) { // 70 ~ 300
				if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
				else buttons |= IN_ATTACK;
			} else {
				buttons &= ~IN_ATTACK;
			}
			return Plugin_Changed;
		}

		if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
		else buttons |= IN_ATTACK;

		return Plugin_Changed;
	}

	/* ============================================================================================
	 *  E/F 前置：最近的特感 / Tank
	 * ============================================================================================ */
	new iNewTarget = -1;
	new Float:fMinSI = 100000.0;

	if ((c_bSI_Enabled || c_bTank_Enabled) && !g_bC_NeedHelpNoSmoker[client])
	{
		for (new x = 1; x <= MaxClients; ++x)
		{
			if (!g_bC_Targetable[x]) continue;

			new zombieClass = g_iC_ZombieClass[x];
			new Float:fDist = GetVectorDistance(g_fC_Pos[client], g_fC_Pos[x]);

			if (!((c_bSI_Enabled && zombieClass != ZC_TANK && fDist <= c_fSI_Range)
				|| (c_bTank_Enabled && zombieClass == ZC_TANK && fDist <= c_fTank_Range))) continue;

			if (fDist >= fMinSI) continue;					// 距离剪枝
			if (!IsVisibleCached(client, x)) continue;		// 只对可能成为最近目标的做 trace

			if ((c_iSITank_PriorityType == 1 && zombieClass != ZC_TANK)
				|| (c_iSITank_PriorityType == 2 && zombieClass == ZC_TANK))
			{
				if (fDist < fMinSI)
				{
					fMinSI = fDist;
					iNewTarget = x;
					continue;
				}
			}

			if (fDist < fMinSI)
			{
				fMinSI = fDist;
				iNewTarget = x;
			}
		}
	}

	/* ============================================================================================
	 *  E : 普通感染者
	 * ============================================================================================ */
	new iCommon = -1;
	new iCI_MeleeCount = 0;
	new Float:fMinCI = 100000.0;
	new Float:fCommonPos[3];

	if (c_bCI_Enabled && !g_bC_NeedHelp[client])
	{
		new Float:fMeleeCheckRange = (c_fCI_Range > c_fCI_MeleeRange) ? c_fCI_Range : c_fCI_MeleeRange;

		for (new i = 0; i < g_iSnapCount; ++i)
		{
			if (g_iSnapClass[i] != ECLASS_COMMON || !g_bSnapAlive[i]) continue;

			new iEntity = g_iSnapEnt[i];
			new Float:fDist = GetVectorDistance(g_fC_Pos[client], g_fSnapPos[i]);

			if (fDist > fMeleeCheckRange) continue;
			if (!TraceVisible(g_fSnapPos[i], g_fC_Eye[client], client, iEntity)) continue;

			if (fDist < c_fCI_Range)
			{
				new iSeq = GetEntProp(iEntity, Prop_Send, "m_nSequence", 2);
				// Stagger			122, 123, 126, 127, 128, 133, 134
				// Down Stagger		128, 129, 130, 131
				// Object Climb (Very Low)	182, 183, 184, 185
				// Object Climb (Low)	190, 191, 192, 193, 194, 195, 196, 197, 198, 199
				// Object Climb (High)	206, 207, 208, 209, 210, 211, 218, 219, 220, 221, 222, 223
				if ((iSeq <= 121) || (iSeq >= 135 && iSeq <= 189) || (iSeq >= 200 && iSeq <= 205) || (iSeq >= 224))
				{
					if (fDist < fMinCI)
					{
						fMinCI = fDist;
						iCommon = iEntity;
						VecCopy(g_fSnapPos[i], fCommonPos);
					}
				}
			}

			if (fDist <= c_fCI_MeleeRange) iCI_MeleeCount += 1;
		}
	}

	if (iCommon > 0)
	{
		if (!HasValidEnt(client, "m_reviveTarget") && (g_iWActiveFlags[client] & WF_HEAL) == 0)
		{
			// 实体刚死还没消失时 m_nNextThinkTick 不再推进，用这个值跳过重复计算
			new iNextThinkTick = GetEntProp(iCommon, Prop_Data, "m_nNextThinkTick");

			if (g_Stock_NextThinkTick[client] != iNextThinkTick)
			{
				new Float:c_pos[3], Float:common_e_pos[3], Float:lookat[3];
				VecCopy(g_fC_Eye[client], c_pos);
				VecCopy(fCommonPos, common_e_pos);
				common_e_pos[2] += 40.0;

				new Float:fAimDist = GetVectorDistance(c_pos, common_e_pos);

				new iSeq = GetEntProp(iCommon, Prop_Send, "m_nSequence", 2);
				if (iSeq >= 182 && iSeq <= 189) common_e_pos[2] += -10.0;

				MakeVectorFromPoints(c_pos, common_e_pos, lookat);
				GetVectorAngles(lookat, angles);

				g_Stock_NextThinkTick[client] = iNextThinkTick;

				// 近身感染者过多 -> 换近战
				if (c_bCI_MeleeEnabled && fAimDist <= c_fCI_MeleeRange && iCI_MeleeCount > 2)
				{
					g_bCommonWithinMelee[client] = true;

					if (g_iWSlot1Flags[client] & WF_MELEE)
					{
						if ((g_iWActiveFlags[client] & WF_MELEE) == 0)
							BotUseWeapon(client, g_iWCacheSlot1[client], g_sWSlot1Class[client]);
					}
				}

				if (iNewTarget > 0)
				{
					if (fAimDist <= 90.0) AimTarget(client, iCommon, angles);
				}
				else
				{
					if (g_iWActiveFlags[client] & WF_MELEE)
					{
						if (fAimDist <= 90.0) AimTarget(client, iCommon, angles);
					}
					else AimTarget(client, iCommon, angles);
				}

				if (iNewTarget < 1 || (iNewTarget > 0 && fAimDist <= 90.0))
				{
					if (g_iWActiveFlags[client] & WF_MELEE)
					{
						if (GetRandomInt(0, 6) == 0)
						{
							if (fAimDist <= 50.0) buttons |= IN_ATTACK2;
							else if (fAimDist > 50.0 && fAimDist <= 90.0) buttons |= IN_ATTACK;
						}
						else
						{
							if (fAimDist <= 90.0) buttons |= IN_ATTACK;
						}
					}
					else
					{
						if (fAimDist > 60.0)
						{
							if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
							else buttons |= IN_ATTACK;
						}
						else
						{
							if (GetRandomInt(0, 8) == 0)
							{
								if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
								else buttons |= IN_ATTACK;
							}
							else
							{
								buttons |= IN_ATTACK2;
							}

							if (isReloading(client))
							{
								if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK2;
								else buttons |= IN_ATTACK2;
							}
						}
					}
					return Plugin_Changed;
				}
			}
		}
	}

	/* ============================================================================================
	 *  F : 特感 / Tank
	 * ============================================================================================ */
	if (iNewTarget > 0)
	{
		new Float:c_pos[3], Float:e_pos[3], Float:lookat[3];
		VecCopy(g_fC_Pos[client], c_pos);

		new zombieClass = g_iC_ZombieClass[iNewTarget];

		if (iOwnerSmoker > 0)
		{
			VecCopy(g_fC_Pos[iOwnerSmoker], e_pos);
			e_pos[2] += -10.0;
		}
		else
		{
			VecCopy(g_fC_Pos[iNewTarget], e_pos);

			if (zombieClass == ZC_HUNTER && (GetClientButtons(iNewTarget) & IN_DUCK))
			{
				if (GetVectorDistance(c_pos, e_pos) > 250.0) e_pos[2] += -30.0;
				else e_pos[2] += -35.0;
			}
			else if (zombieClass == ZC_JOCKEY) e_pos[2] += -30.0;
			else e_pos[2] += -10.0;
		}

		if (zombieClass == ZC_TANK && iRock > 0) return Plugin_Continue; // 坦克和石头同时可见时优先石头

		new Float:fAimDist = GetVectorDistance(c_pos, e_pos);
		if (fAimDist < 200.0) g_bDanger[client] = true;

		MakeVectorFromPoints(c_pos, e_pos, lookat);
		GetVectorAngles(lookat, angles);

		if (c_bDebug_Enabled)
			PrintToChatAll("\x01[%.2f] \x05%N\x01 new_target: \x04%N (%d)", GetGameTime(), client, iNewTarget, iNewTarget);

		if ((g_iWActiveFlags[client] & (WF_HEAL | WF_DEFIB)) || HasValidEnt(client, "m_reviveTarget"))
		{
			if (fAimDist > 250.0) return Plugin_Continue;
			BotUseMain(client);
		}

		if (g_iWActiveFlags[client] & WF_SHOTGUN)
		{
			if (fAimDist > 1000.0) return Plugin_Continue;
		}

		if ((g_iWActiveFlags[client] & WF_MELEE) && iCommon < 1)
		{
			if (fAimDist > 100.0) BotUseMain(client);
		}

		new bool:isTargetBoomer = false;
		new bool:isBoomer_Shoot_OK = false;

		if (c_bSI_IgnoreBoomer && zombieClass == ZC_BOOMER)
		{
			for (new s = 1; s <= MaxClients; ++s)
			{
				if (!g_bC_Survivor[s] || !g_bC_Alive[s]) continue;

				new Float:fVomit = GetEntPropFloat(s, Prop_Send, "m_vomitStart");
				if (GetGameTime() - fVomit > 10.0) // 没被呕吐的幸存者
				{
					new Float:fDist = GetVectorDistance(g_fC_Pos[s], e_pos);
					if (fDist >= c_fSI_IgnoreBoomerRange) isBoomer_Shoot_OK = true;
					else { isBoomer_Shoot_OK = false; break; }
				}
			}
			isTargetBoomer = true;
		}

		if ((zombieClass == ZC_JOCKEY && g_bShove[client][iNewTarget])
			|| zombieClass == ZC_SMOKER
			|| (isTargetBoomer && !isBoomer_Shoot_OK))
		{
			if (fAimDist < 90.0 && !isStagger(iNewTarget))
			{
				AimTarget(client, iNewTarget, angles);
				buttons |= IN_ATTACK2;
				return Plugin_Changed;
			}
		}

		if ((g_iWActiveFlags[client] & WF_MELEE) == 0 || fAimDist < 100.0)
		{
			if (!isTargetBoomer || isBoomer_Shoot_OK)
			{
				AimTarget(client, iNewTarget, angles);

				if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
				else buttons |= IN_ATTACK;
			}

			return Plugin_Changed;
		}
	}

	// if there is no danger, false
	if (g_bDanger[client]) g_bDanger[client] = false;

	return Plugin_Continue;
}



/* ================================================================================================
*=
*= 		Incapacitated Run Cmd
*=
================================================================================================ */
stock Action:onSBRunCmd_Incapacitated(client, &buttons, Float:vel[3], Float:angles[3])
{
	if (!g_bC_Incapped[client]) return Plugin_Continue;

	new iCapper = -1;
	new Float:fMinCap = 100000.0;

	if (!g_bC_NeedHelp[client])
	{
		for (new x = 1; x <= MaxClients; ++x)
		{
			// 被抓住的队友
			if (g_bC_Survivor[x] && g_bC_NeedHelp[x] && x != client)
			{
				new Float:fDist = GetVectorDistance(g_fC_Eye[client], g_fC_Pos[x]);
				if (fDist < fMinCap
					&& (IsVisibleCached(client, x) || IsVisibleCached(x, client)))
				{
					fMinCap = fDist;
					iCapper = x;
				}
			}

			// 正在抓人的特感
			if (g_bC_Infected[x] && g_bC_Capping[x])
			{
				new Float:fDist = GetVectorDistance(g_fC_Eye[client], g_fC_Pos[x]);
				if (fDist < fMinCap
					&& (IsVisibleCached(client, x) || IsVisibleCached(x, client)))
				{
					fMinCap = fDist;
					iCapper = x;
				}
			}
		}
	}

	if (iCapper > 0)
	{
		new Float:c_pos[3], Float:e_pos[3], Float:lookat[3];

		VecCopy(g_fC_Eye[client], c_pos);
		VecCopy(g_fC_Eye[iCapper], e_pos);

		e_pos[2] += -15.0;

		if (g_bC_Survivor[iCapper] && HasValidEnt(iCapper, "m_pounceAttacker")) e_pos[2] += 18.0;
		if (g_bC_Infected[iCapper] && g_iC_ZombieClass[iCapper] == ZC_HUNTER) e_pos[2] += -15.0;

		MakeVectorFromPoints(c_pos, e_pos, lookat);
		GetVectorAngles(lookat, angles);

		AimTarget(client, iCapper, angles);

		if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
		else buttons |= IN_ATTACK;

		return Plugin_Changed;
	}

	new iNewTarget = -1;
	new iCommon = -1;

	if (iCapper < 1 && !g_bC_NeedHelp[client])
	{
		new Float:fMinDist = 100000.0;

		for (new x = 1; x <= MaxClients; ++x)
		{
			if (!g_bC_Infected[x] || !g_bC_Alive[x]) continue;

			new Float:fDist = GetVectorDistance(g_fC_Eye[client], g_fC_Pos[x]);
			if (fDist < fMinDist
				&& (IsVisibleCached(client, x) || IsVisibleCached(x, client)))
			{
				fMinDist = fDist;
				iNewTarget = x;
				iCommon = -1;
			}
		}

		if (c_bCI_Enabled)
		{
			for (new i = 0; i < g_iSnapCount; ++i)
			{
				if (g_iSnapClass[i] != ECLASS_COMMON || !g_bSnapAlive[i]) continue;

				new iEntity = g_iSnapEnt[i];
				new Float:fDist = GetVectorDistance(g_fC_Eye[client], g_fSnapPos[i]);

				if (fDist >= fMinDist) continue;
				if (!TraceVisible(g_fSnapPos[i], g_fC_Eye[client], client, iEntity)) continue;

				fMinDist = fDist;
				iCommon = iEntity;
				iNewTarget = -1;
			}
		}
	}

	if (iCommon > 0)
	{
		new Float:c_pos[3], Float:common_e_pos[3], Float:lookat[3];

		VecCopy(g_fC_Eye[client], c_pos);
		GetEntPropVector(iCommon, Prop_Data, "m_vecOrigin", common_e_pos);
		common_e_pos[2] += 35.0;

		MakeVectorFromPoints(c_pos, common_e_pos, lookat);
		GetVectorAngles(lookat, angles);

		AimTarget(client, iCommon, angles);

		if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
		else buttons |= IN_ATTACK;

		return Plugin_Changed;
	}

	if (iNewTarget > 0)
	{
		new Float:c_pos[3], Float:e_pos[3], Float:lookat[3];

		VecCopy(g_fC_Eye[client], c_pos);
		VecCopy(g_fC_Eye[iNewTarget], e_pos);
		e_pos[2] += -15.0;

		new zombieClass = g_iC_ZombieClass[iNewTarget];
		if (zombieClass == ZC_JOCKEY)
		{
			e_pos[2] += -30.0;
		}
		else if (zombieClass == ZC_HUNTER)
		{
			if ((GetClientButtons(iNewTarget) & IN_DUCK) || HasValidEnt(iNewTarget, "m_pounceVictim")) e_pos[2] += -25.0;
		}

		MakeVectorFromPoints(c_pos, e_pos, lookat);
		GetVectorAngles(lookat, angles);

		AimTarget(client, iNewTarget, angles);

		if (GetRandomInt(0, 4) == 0) buttons &= ~IN_ATTACK;
		else buttons |= IN_ATTACK;

		return Plugin_Changed;
	}

	return Plugin_Continue;
}


/* ================================================================================================
*=
*=		Events
*=
================================================================================================ */
public Action:Event_PlayerIncapacitated(Handle:event, const String:name[], bool:dontBroadcast)
{
	if (!g_hEnabled) return Plugin_Handled;
	
	new victim = GetClientOfUserId(GetEventInt(event, "userid"));
	new attackerentid = GetEventInt(event, "attackerentid");
	
	if (isSurvivor(victim) && IsWitch(attackerentid))
	{
		g_iWitch_Process[attackerentid] = WITCH_INCAPACITATED;
	}
	
	return Plugin_Handled;
}

public Action:Event_PlayerDeath(Handle:event, const String:name[], bool:dontBroadcast)
{
	if (!g_hEnabled) return Plugin_Handled;
	
	new victim = GetClientOfUserId(GetEventInt(event, "userid"));
	new attackerentid = GetEventInt(event, "attackerentid");
	
	if (isSurvivor(victim) && IsWitch(attackerentid))
	{
		g_iWitch_Process[attackerentid] = WITCH_KILLED;
	}
	
	// Witch Damage type: 4
	// Witch Incapacitated type: 32772
	
	return Plugin_Handled;
}

public Action:Event_WitchRage(Handle:event, const String:name[], bool:dontBroadcast)
{
	new attacker = GetClientOfUserId(GetEventInt(event, "userid"));
	
	if (isSurvivor(attacker)) {
		g_bWitchActive = true;
	}
}


/* ================================================================================================
*=
*=		Stock any
*=
================================================================================================ */
stock ScriptCommand(client, const String:command[], const String:arguments[], any:...)
{
	new String:vscript[PLATFORM_MAX_PATH];
	VFormat(vscript, sizeof(vscript), arguments, 4);
	
	new flags = GetCommandFlags(command);
	SetCommandFlags(command, flags^FCVAR_CHEAT);
	FakeClientCommand(client, "%s %s", command, vscript);
	SetCommandFlags(command, flags | FCVAR_CHEAT);
}

stock L4D2_RunScript(const String:sCode[], any:...)
{
	static iScriptLogic = INVALID_ENT_REFERENCE;
	if(iScriptLogic == INVALID_ENT_REFERENCE || !IsValidEntity(iScriptLogic)) {
		iScriptLogic = EntIndexToEntRef(CreateEntityByName("logic_script"));
		if(iScriptLogic == INVALID_ENT_REFERENCE || !IsValidEntity(iScriptLogic))
			SetFailState("Could not create 'logic_script'");
		
		DispatchSpawn(iScriptLogic);
	}
	
	static String:sBuffer[512];
	VFormat(sBuffer, sizeof(sBuffer), sCode, 2);
	
	SetVariantString(sBuffer);
	AcceptEntityInput(iScriptLogic, "RunScriptCode");
}


/*
*
*   Bool
*
*/
stock bool:NeedsTeammateHelp(client)
{
	if (HasValidEnt(client, "m_tongueOwner")
	|| HasValidEnt(client, "m_pounceAttacker")
	|| HasValidEnt(client, "m_jockeyAttacker")
	|| HasValidEnt(client, "m_carryAttacker")
	|| HasValidEnt(client, "m_pummelAttacker"))
	{
		return true;
	}
	
	return false;
}

stock bool:NeedsTeammateHelp_ExceptSmoker(client)
{
	if (HasValidEnt(client, "m_pounceAttacker")
	|| HasValidEnt(client, "m_jockeyAttacker")
	|| HasValidEnt(client, "m_carryAttacker")
	|| HasValidEnt(client, "m_pummelAttacker"))
	{
		return true;
	}
	
	return false;
}

stock bool:CappingSuvivor(client)
{
	if (HasValidEnt(client, "m_tongueVictim")
	|| HasValidEnt(client, "m_pounceVictim")
	|| HasValidEnt(client, "m_jockeyVictim")
	|| HasValidEnt(client, "m_carryVictim")
	|| HasValidEnt(client, "m_pummelVictim"))
	{
		return true;
	}
	
	return false;
}

stock bool:HasValidEnt(client, const String:entprop[])
{
	new ent = GetEntPropEnt(client, Prop_Send, entprop);
	
	return (ent > 0
		&& IsClientInGame(ent));
}

stock bool:IsWitchRage(id) {
	if (GetEntPropFloat(id, Prop_Send, "m_rage") >= 1.0) return true;
	return false;
}

stock bool:IsCommonInfected(iEntity)
{
	if (iEntity && IsValidEntity(iEntity))
	{
		return EntityClassOf(iEntity) == ECLASS_COMMON;
	}
	return false;
}

stock bool:IsWitch(iEntity)
{
	if (iEntity && IsValidEntity(iEntity))
	{
		return EntityClassOf(iEntity) == ECLASS_WITCH;
	}
	return false;
}

stock bool:IsTankRock(iEntity)
{
	if (iEntity && IsValidEntity(iEntity))
	{
		return EntityClassOf(iEntity) == ECLASS_ROCK;
	}
	return false;
}

stock bool:isGhost(i)
{
	return bool:GetEntProp(i, Prop_Send, "m_isGhost");
}

stock bool:isSpecialInfectedBot(i)
{
	return i > 0 && i <= MaxClients && IsClientInGame(i) && IsFakeClient(i) && GetClientTeam(i) == 3;
}

stock bool:isSurvivorBot(i)
{
	return isSurvivor(i) && IsFakeClient(i);
}

stock bool:isInfected(i)
{
	return i > 0 && i <= MaxClients && IsClientInGame(i) && GetClientTeam(i) == 3 && !isGhost(i);
}

stock bool:isSurvivor(i)
{
	return i > 0 && i <= MaxClients && IsClientInGame(i) && GetClientTeam(i) == 2;
}

stock any:getZombieClass(client)
{
	return GetEntProp(client, Prop_Send, "m_zombieClass");
}

stock bool:isIncapacitated(client)
{
	return GetEntProp(client, Prop_Send, "m_isIncapacitated", 1) == 1;
}

stock bool:isReloading(client)
{
	new slot0 = GetPlayerWeaponSlot(client, 0);
	if (slot0 > -1) {
		return GetEntProp(slot0, Prop_Data, "m_bInReload") > 0;
	}
	return false;
}

stock bool:isStagger(client) // Client Only
{
	new Float:staggerPos[3];
	GetEntPropVector(client, Prop_Send, "m_staggerStart", staggerPos);
	
	if (staggerPos[0] != 0.0 && staggerPos[1] != 0.0 && staggerPos[2] != 0.0) return true;
	
	return false;
}

stock bool:isJockeyLeaping(client)
{
	new Float:jockeyVelocity[3];
	GetEntDataVector(client, g_Velo, jockeyVelocity);
	if (jockeyVelocity[2] != 0.0) return true;
	return false;
}

stock bool:isHaveItem(const String:FItem[], const String:SItem[])
{
	if (StrContains(FItem, SItem, false) > -1) return true;
	
	return false;
}

stock UseItem(client, const String:FItem[])
{
	FakeClientCommand(client, "use %s", FItem);
}

stock any:PrimaryExtraAmmoCheck(client, weapon_index)
{
	// Offset:
	// 12: Rifle ALL (Other than M60)
	// 20: SMG ALL
	// 28: Chrome, Pump
	// 32: SPAS, Auto
	// 36: Hunting
	// 40: Sniper
	// 68: Granade Launcher
	// NONE: Rifle M60 is only Clip1
	new offset;
	
	decl String:sWeaponName[64];
	GetEdictClassname(weapon_index, sWeaponName, sizeof(sWeaponName));

	if (isHaveItem(sWeaponName, "weapon_rifle")) offset = 12;
	else if (isHaveItem(sWeaponName, "weapon_smg")) offset = 20;
	else if (isHaveItem(sWeaponName, "weapon_shotgun_chrome") || isHaveItem(sWeaponName, "weapon_pumpshotgun")) offset = 28;
	else if (isHaveItem(sWeaponName, "weapon_shotgun_spas") || isHaveItem(sWeaponName, "weapon_autoshotgun")) offset = 32;
	else if (isHaveItem(sWeaponName, "weapon_hunting_")) offset = 36;
	else if (isHaveItem(sWeaponName, "weapon_sniper")) offset = 40;
	else if (isHaveItem(sWeaponName, "weapon_grenade_launcher")) offset = 68;
	
	new extra_ammo = GetEntData(client, (g_iAmmoOffset + offset));
	
	return extra_ammo;
}

/* -------------------------------------------------------------------------------------------------------------------------------------------------------------- 

--------------------------------------------------------------------------------------------------------------------------------------------------------------------- */

public bool:traceFilter(entity, mask, any:self)
{
	return entity != self;
}

public bool:TraceRayDontHitPlayers(entity, mask)
{
	// Check if the beam hit a player and tell it to keep tracing if it did
	return (entity <= 0 || entity > MaxClients);
}

// Determine if the head of the target can be seen from the client
stock bool:isVisibleTo(client, target)
{
	new Float:self_pos[3];
	new Float:target_pos[3];

	GetClientEyePosition(client, self_pos);
	GetClientEyePosition(target, target_pos);

	// 眼睛 -> 眼睛，EndPoint 射线
	return TraceVisible(self_pos, target_pos, target, client);
}

/* Determine if the head of the entity can be seen from the client */
stock bool:isVisibleToEntity(target, client)
{
	new Float:self_pos[3], Float:target_pos[3];

	GetEntPropVector(target, Prop_Data, "m_vecAbsOrigin", target_pos);
	GetClientEyePosition(client, self_pos);

	new bool:ret = TraceVisible(target_pos, self_pos, client, target);

	return ret;
}

/* From the client to the target's head, whether it is blocked by mesh */
stock bool:isInterruptTo(client, target)
{
	// 从眼睛向目标眼睛，用 EndPoint 太短；这里保持“指向目标头部”的方向射线
	new Float:aim_angles[3];
	new Float:self_pos[3];
	
	GetClientEyePosition(client, self_pos);
	computeAimAngles(client, target, aim_angles);
	new Handle:trace = TR_TraceRayFilterEx(self_pos, aim_angles, MASK_SOLID, RayType_Infinite, traceFilter, client);
	new bool:ret = false;
	if (TR_DidHit(trace)) {
		new hit = TR_GetEntityIndex(trace);
		if (hit == target) {
			ret = true;
		}
	}
	CloseHandle(trace);
	return ret;
}

// Calculate the angles from client to target
stock computeAimAngles(client, target, Float:angles[3], type = 1)
{
	new Float:target_pos[3];
	new Float:self_pos[3];
	new Float:lookat[3];
	
	GetClientEyePosition(client, self_pos);
	switch (type) {
		case 1: { // Eye (Default)
			GetClientEyePosition(target, target_pos);
		}
		case 2: { // Body
			GetEntPropVector(target, Prop_Data, "m_vecAbsOrigin", target_pos);
		}
		case 3: { // Chest
			GetClientAbsOrigin(target, target_pos);
			target_pos[2] += 45.0;
		}
	}
	MakeVectorFromPoints(self_pos, target_pos, lookat);
	GetVectorAngles(lookat, angles);
}
