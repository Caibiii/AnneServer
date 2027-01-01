/**
 * L4D2 SRS —— 统计与排行榜系统 v3.0（单文件整合版）
 *
 * 功能 / 实现一览：
 *  1. 统计与计分    事件回调累加 109 项统计（击杀/武器/道具/救助等）；计分 = 基础分 × 连杀倍率 × 武器倍率 × 难度倍率 × 模式倍率。
 *  2. 防作弊        全部参数硬编码；连杀倍率封顶 10 级、单次得分封顶 100、总分封顶 9999999；读档与落库双重校验，脏数据清零并回写。
 *  3. 存档队列      所有写库统一排队，每 0.4s 最多执行一条 UPDATE，避免同一帧批量写 SQLite 卡服。
 *  4. 离线认领      断线后数据暂留内存 10 秒：同 SteamID 重连直接沿用（零读写）；超时/换图后未认领的才写库并清空。
 *  5. 分数换权限    硬编码规则：srs_score_admin=2 且 B数 > 10000 时追加 ROOT，否则收回；每秒及回合开始自动校准。
 *  6. Top100 榜单   sm_top；5 条一页，60 秒缓存后台刷新，竞赛排名（同分并列），面板显示“我的排名”。
 *  7. Rank 菜单     sm_rank 打开个人数据面板：4 页分别展示概览、战斗、道具/生存/救助、时间与快捷入口；支持本局/存档切换与自动刷新。
 *  8. 购买菜单      sm_rpg / sm_buy 打开购买主菜单：枪械商店、补给商店、出门近战设置、个人排行、Top100 入口；用 B 数购买，入门四把枪每回合首次免费。
 *  9. 扩展接口      提供 SRS_GetVersion / GetMvp / GetScore / GetScoreStatus / GetRankAndScore / GetOnlinePlayRankAndScore 等 Native，
 *                   以及 OnSRSLoaded / OnSRSUnloaded 两个 Forward。
 *
 * 说明：本文件不依赖任何第三方 .inc（已合并原 pan0s.inc 与 srs_cv.inc 中实际用到的定义），仅引用 SourceMod 标准库。
 */

#include <sourcemod>
#include <sdktools>

#define PLUGIN_VERSION      "3.0"
#define DATABASE_DEFAULT    "storage-local"     // 固定使用 SourceMod 内置 SQLite
#define CVAR_FLAGS          FCVAR_NOTIFY

#define EFFECT_BALL         "mini_fireworks"
#define EFFECT_ELECTRON     "achieved"
#define COMBO_LEVEL_SOUND   "./level/bell_impact.wav"
#define JOIN_SOUND          "./ambient/tones/elev1.wav"

#pragma tabsize 0

// ====================================================================================================
// 一、硬编码配置区（除分数换权限的两个 cvar 外，所有参数均写死，运行期不可改）
// ====================================================================================================
#define SRS_FRAME_MOVE_TIME          0.1     // 主循环周期(秒)
#define SRS_REFRESH_SETTINGS_TIME    5.0     // 难度/模式刷新间隔(秒)
#define SRS_PANEL_REFRESH_TIME       1.0     // 个人面板自动刷新间隔(秒)
#define SRS_PANEL_PAGE_MAX           3       // Rank 面板最后一页下标（0..3 共 4 页）
#define SRS_SAVE_TICK                0.4     // 存档队列每多少秒落一条 SQL
#define SRS_SOUND_JOIN               1       // 进服提示音：1=开 0=关

// 连杀系统：每 5 连击升 1 级，每级倍率 ×1.05，窗口随等级缩短（有下限）
#define SRS_COMBO_SOUND              0       // 连杀升级音效：1=开 0=关
#define SRS_COMBO_EFFECT             0       // 连杀升级粒子：1=开 0=关
#define SRS_COMBO_TIME               2.0
#define SRS_COMBO_TIME_MIN           2.5
#define SRS_COMBO_TIME_DECREASE      0.4
#define SRS_COMBO_LEVEL_STEP         5
#define SRS_COMBO_LEVEL_MULTIPLY     1.05

#define SRS_INFINITE_AMMO_MODE       0       // 无限子弹：0=关 1=不含 M60/榴弹 2=全部

// 防作弊硬上限：连杀 10 级封顶（1.05^10 ≈ 1.63 倍，50 连杀达到）；单次得分 ≤100；总分 ≤9999999（与上榜上限一致）
#define SRS_COMBO_LEVEL_MAX          10
#define SRS_SCORE_GAIN_MAX           100.0
#define SRS_SCORE_MAX                9999999.0
#define SRS_SCORE_ADMIN_THRESHOLD    10000.0  // 分数换管理员硬编码门槛：B数必须大于 10000

// Top100 排行榜
#define SRS_TOP_RANK_MAX             100
#define SRS_TOP_PAGE_SIZE            5
#define SRS_TOP_CACHE_TTL            60      // 榜单缓存 TTL(秒)，过期后打开榜单时后台刷新
#define SRS_TOP_MIN_SCORE            10000.0 // 上榜最低分（严格大于）
#define SRS_TOP_MAX_SCORE            9999999.0 // 上榜最高分（小于等于）

// 计分倍率表：顺序与 g_sDifficulties / g_sGamemodes 一一对应
static const float SRS_DIFFICULTY_SCORE_MULT[] = { 1.0, 1.0, 1.0, 1.0 };                    // Easy / Normal / Hard / Impossible（统一 1.0）
static const float SRS_GAMEMODE_SCORE_MULT[]   = { 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0 };    // Survival / Coop / Scavenge / Realism / Versus / Teamscavenge / Teamversus

// 读库延迟与数据库重试
#define SRS_JOIN_LOAD_DELAY          1.5
#define SRS_DB_RETRY_MAX             6
#define SRS_DB_RETRY_DELAY           15.0

// 单条存档 SQL 缓冲（109 列 UPDATE 约 3.2KB）与队列上限
#define SRS_MAX_SQL                  6144
#define SRS_DB_FIELD_COUNT           (9 + SRS_CODE_SIZE + 1)

// ====================================================================================================
// 二、基础定义（原 pan0s.inc / srs_cv.inc 合并精简）
// ====================================================================================================
#define TEAM_SPECTATOR    1
#define TEAM_SURVIVOR     2
#define TEAM_INFECTED     3

// 仅用到的伤害类型标志（原来自 sdkhooks.inc）
#define DMG_BURN                    (1 << 3)
#define DMG_CLUB                    (1 << 7)
#define DMG_PREVENT_PHYSICS_FORCE   (1 << 11)
#define DMG_BLAST_SURFACE           (1 << 27)
#define DMG_DIRECT                  (1 << 28)

// 统计项编号：同时作为数据库列顺序（g_sSRSCode）与内存数组下标，数值不可随意改动
enum
{
	// 普通击杀 0..8
	SRS_S_K_CI = 0, SRS_S_K_SK, SRS_S_K_B, SRS_S_K_H, SRS_S_K_ST, SRS_S_K_J, SRS_S_K_C, SRS_S_K_W, SRS_S_K_T,
	// 爆头击杀 9..17
	SRS_S_K_CI_HS, SRS_S_K_SK_HS, SRS_S_K_B_HS, SRS_S_K_H_HS, SRS_S_K_ST_HS, SRS_S_K_J_HS, SRS_S_K_C_HS, SRS_S_K_W_HS, SRS_S_K_T_HS,
	// 单发击杀 Witch 18
	SRS_S_K_W_OS,
	// 枪械击杀 19..37
	SRS_S_K_SMG, SRS_S_K_SILENCED, SRS_S_K_MP5, SRS_S_K_M16, SRS_S_K_DESERT, SRS_S_K_AK47, SRS_S_K_SG552, SRS_S_K_M60,
	SRS_S_K_HUNTING, SRS_S_K_MILITARY, SRS_S_K_AWP, SRS_S_K_SCOUT, SRS_S_K_PUMP, SRS_S_K_CHROME, SRS_S_K_AUTO, SRS_S_K_SPAS,
	SRS_S_K_PISTOL, SRS_S_K_MAGNUM, SRS_S_K_GL,
	// 近战击杀 38..51
	SRS_S_K_KATANA, SRS_S_K_AXE, SRS_S_K_MACHATE, SRS_S_K_KNIFE, SRS_S_K_SAW, SRS_S_K_PITCHFORK, SRS_S_K_SHOVEL, SRS_S_K_GOLF,
	SRS_S_K_GUITAR, SRS_S_K_TONFA, SRS_S_K_BASEBALL, SRS_S_K_CRICKET, SRS_S_K_PAN, SRS_S_K_CROWBAR,
	// 投掷物/无武器 52..54，射击/命中/伤害 55..57
	SRS_S_K_PIPE, SRS_S_K_MOLO, SRS_S_K_NONE, SRS_S_SHOT, SRS_S_HIT, SRS_S_DMG,
	// 道具使用与治疗 58..65
	SRS_S_PILLS, SRS_S_ADRENALINE, SRS_S_MEDKIT, SRS_S_HEALED, SRS_S_SELF_HEALED, SRS_S_HEAL, SRS_S_DEFIBRILLATE, SRS_S_DEFIBRILLATED,
	// 投掷物使用 66..68
	SRS_S_TH_MOLO, SRS_S_TH_PIPE, SRS_S_TH_VOMITJAR,
	// 幸存者事件 69..85
	SRS_S_RESCUE, SRS_S_RESCUED, SRS_S_REVIVE, SRS_S_REVIVED, SRS_S_INCAPACITATED, SRS_S_PROTECTED, SRS_S_PROTECT,
	SRS_S_DEATH, SRS_S_TEAMKILL, SRS_S_J_RIDE, SRS_S_C_CARRY, SRS_S_C_PUMMEL, SRS_S_SK_POUNCE, SRS_S_H_PUNCHED,
	SRS_S_ST_DMG, SRS_S_B_NOW_IT, SRS_S_HURT,
	// 感染者事件 86..107
	SRS_I_J_RIDE, SRS_I_C_CARRY, SRS_I_C_PUMMEL, SRS_I_SK_POUNCE, SRS_I_H_PUNCHED, SRS_I_ST_DMG, SRS_I_B_NOW_IT,
	SRS_I_J_RIDE_HIT, SRS_I_C_CARRY_HIT, SRS_I_C_PUMMEL_HIT, SRS_I_SK_POUNCE_HIT, SRS_I_H_PUNCHED_HIT, SRS_I_ST_DMG_HIT,
	SRS_I_B_NOW_IT_HIT, SRS_I_T_DMG_STONE, SRS_I_T_DMG_CROW, SRS_I_T_DMG_CAR, SRS_I_HURT, SRS_I_DMG, SRS_I_KILL,
	SRS_I_INCAPACITATE, SRS_I_DEATH,
	// 历史最高连击 108
	SRS_H_MX_CB,
	SRS_CODE_SIZE
}

// 数据生命周期类型：BOT 与真人各占一组（MVP=本局，DB=持久化/存档）
enum
{
	SRS_TYPE_MVP_BOT = 0,
	SRS_TYPE_DB_BOT,
	SRS_TYPE_MVP,
	SRS_TYPE_DB,
	SRS_TYPE_SIZE
}

// 数据库操作类型
enum SRS_DBA
{
	DBA_CREATE,
	DBA_TOP10,
	DBA_LOAD,
	DBA_RANK,
	DBA_INSERT
}

// 面板页码槽位
enum
{
	PG_PANEL = 0, PG_TOP10, PG_MVP, PG_SIZE
}

// 面板查看对象类型
enum
{
	PT_ME = 0, PT_TOP10, PT_MVP, PT_SIZE
}

// 商店菜单项 ID（沿用原插件编号）
enum
{
	ARMS = 1, PROPS = 3,
	ITEM_PISTOL = 10, ITEM_MAGNUM, ITEM_SMG, ITEM_SMGSILENCED, ITEM_PUMPSHOTGUN1, ITEM_PUMPSHOTGUN2,
	ITEM_AUTOSHOTGUN1, ITEM_AUTOSHOTGUN2, ITEM_HUNTING1, ITEM_HUNTING2, ITEM_M16, ITEM_AK47, ITEM_SCAR,
	ITEM_AWP, ITEM_GL, ITEM_SCOUT, ITEM_M60,
	ITEM_ADRENALINE = 50, ITEM_PAINPILLS, ITEM_FIRSTAIDKIT, ITEM_GASCAN, ITEM_DEFIBRILLATOR
}

// 武器事件 weapon_id -> 类名（下标即事件里的 weapon_id）
static const char g_sWeaponNames[][] =
{
	"weapon_none", "weapon_pistol", "weapon_smg", "weapon_pumpshotgun", "weapon_autoshotgun", "weapon_rifle",
	"weapon_hunting_rifle", "weapon_smg_silenced", "weapon_shotgun_chrome", "weapon_rifle_desert", "weapon_sniper_military",
	"weapon_shotgun_spas", "weapon_first_aid_kit", "weapon_molotov", "weapon_pipe_bomb", "weapon_pain_pills", "weapon_gascan",
	"weapon_propanetank", "weapon_oxygentank", "weapon_melee", "weapon_chainsaw", "weapon_grenade_launcher", "weapon_ammo_pack",
	"weapon_adrenaline", "weapon_defibrillator", "weapon_vomitjar", "weapon_rifle_ak47", "weapon_gnome", "weapon_cola_bottles",
	"weapon_fireworkcrate", "weapon_upgradepack_incendiary", "weapon_upgradepack_explosive", "weapon_pistol_magnum", "weapon_smg_mp5",
	"weapon_rifle_sg552", "weapon_sniper_awp", "weapon_sniper_scout", "weapon_rifle_m60", "weapon_tank_claw", "weapon_hunter_claw",
	"weapon_charger_claw", "weapon_boomer_claw", "weapon_smoker_claw", "weapon_spitter_claw", "weapon_jockey_claw", "weapon_machinegun",
	"vomit", "splat", "pounce", "lounge", "pull", "choke", "rock", "physics", "ammo", "upgrade_item"
};

// 武器名 -> 统计列（两个数组下标一一对应）
static const char g_sWeapons[][] =
{
	"smg", "smg_silenced", "smg_mp5", "rifle", "rifle_desert", "rifle_ak47", "rifle_sg552", "rifle_m60", "hunting_rifle",
	"sniper_military", "sniper_awp", "sniper_scout", "pumpshotgun", "shotgun_chrome", "autoshotgun", "shotgun_spas", "pistol",
	"pistol_magnum", "grenade_launcher", "katana", "fireaxe", "machete", "knife", "chainsaw", "pitchfork", "shovel", "golfclub",
	"electric_guitar", "tonfa", "baseball_bat", "cricket_bat", "frying_pan", "crowbar", "pipe_bomb", "molotov", "none",
	"dual_pistols", "player", "entityflame", "inferno", "grenade_launcher_projectile"
};
static const int g_iSRSWeaponCodes[] =
{
	SRS_S_K_SMG, SRS_S_K_SILENCED, SRS_S_K_MP5, SRS_S_K_M16, SRS_S_K_DESERT, SRS_S_K_AK47, SRS_S_K_SG552, SRS_S_K_M60, SRS_S_K_HUNTING,
	SRS_S_K_MILITARY, SRS_S_K_AWP, SRS_S_K_SCOUT, SRS_S_K_PUMP, SRS_S_K_CHROME, SRS_S_K_AUTO, SRS_S_K_SPAS, SRS_S_K_PISTOL,
	SRS_S_K_MAGNUM, SRS_S_K_GL, SRS_S_K_KATANA, SRS_S_K_AXE, SRS_S_K_MACHATE, SRS_S_K_KNIFE, SRS_S_K_SAW, SRS_S_K_PITCHFORK,
	SRS_S_K_SHOVEL, SRS_S_K_GOLF, SRS_S_K_GUITAR, SRS_S_K_TONFA, SRS_S_K_BASEBALL, SRS_S_K_CRICKET, SRS_S_K_PAN, SRS_S_K_CROWBAR,
	SRS_S_K_PIPE, SRS_S_K_MOLO, SRS_S_K_NONE, SRS_S_K_PISTOL, SRS_S_K_NONE, SRS_S_K_MOLO, SRS_S_K_MOLO, SRS_S_K_GL
};

static const char g_sGuns[][] =
{
	"smg", "smg_silenced", "smg_mp5", "rifle", "rifle_desert", "rifle_ak47", "rifle_sg552", "rifle_m60", "hunting_rifle",
	"sniper_military", "sniper_awp", "sniper_scout", "pumpshotgun", "shotgun_chrome", "autoshotgun", "shotgun_spas",
	"pistol", "pistol_magnum", "grenade_launcher"
};
static const char g_sMelees[][] =
{
	"katana", "fireaxe", "machete", "flamethrower", "knife", "chainsaw", "pitchfork", "shovel", "golfclub",
	"electric_guitar", "tonfa", "baseball_bat", "cricket_bat", "frying_pan", "crowbar"
};
static const char g_sDifficulties[][] = { "Easy", "Normal", "Hard", "Impossible" };
static const char g_sGamemodes[][]    = { "Survival", "Coop", "Scavenge", "Realism", "Versus", "Teamscavenge", "Teamversus" };

// 数据库 109 个统计列名，顺序与上面的枚举严格一致
static const char g_sSRSCode[][] =
{
	"SRS_S_K_CI", "SRS_S_K_SK", "SRS_S_K_B", "SRS_S_K_H", "SRS_S_K_ST", "SRS_S_K_J", "SRS_S_K_C", "SRS_S_K_W", "SRS_S_K_T",
	"SRS_S_K_CI_HS", "SRS_S_K_SK_HS", "SRS_S_K_B_HS", "SRS_S_K_H_HS", "SRS_S_K_ST_HS", "SRS_S_K_J_HS", "SRS_S_K_C_HS", "SRS_S_K_W_HS", "SRS_S_K_T_HS",
	"SRS_S_K_W_OS", "SRS_S_K_SMG", "SRS_S_K_SILENCED", "SRS_S_K_MP5", "SRS_S_K_M16", "SRS_S_K_DESERT", "SRS_S_K_AK47", "SRS_S_K_SG552",
	"SRS_S_K_M60", "SRS_S_K_HUNTING", "SRS_S_K_MILITARY", "SRS_S_K_AWP", "SRS_S_K_SCOUT", "SRS_S_K_PUMP", "SRS_S_K_CHROME",
	"SRS_S_K_AUTO", "SRS_S_K_SPAS", "SRS_S_K_PISTOL", "SRS_S_K_MAGNUM", "SRS_S_K_GL", "SRS_S_K_KATANA", "SRS_S_K_AXE", "SRS_S_K_MACHATE",
	"SRS_S_K_KNIFE", "SRS_S_K_SAW", "SRS_S_K_PITCHFORK", "SRS_S_K_SHOVEL", "SRS_S_K_GOLF", "SRS_S_K_GUITAR", "SRS_S_K_TONFA",
	"SRS_S_K_BASEBALL", "SRS_S_K_CRICKET", "SRS_S_K_PAN", "SRS_S_K_CROWBAR", "SRS_S_K_PIPE", "SRS_S_K_MOLO", "SRS_S_K_NONE",
	"SRS_S_SHOT", "SRS_S_HIT", "SRS_S_DMG", "SRS_S_PILLS", "SRS_S_ADRENALINE", "SRS_S_MEDKIT", "SRS_S_HEALED", "SRS_S_SELF_HEALED",
	"SRS_S_HEAL", "SRS_S_DEFIBRILLATE", "SRS_S_DEFIBRILLATED", "SRS_S_TH_MOLO", "SRS_S_TH_PIPE", "SRS_S_TH_VOMITJAR", "SRS_S_RESCUE",
	"SRS_S_RESCUED", "SRS_S_REVIVE", "SRS_S_REVIVED", "SRS_S_INCAPACITATED", "SRS_S_PROTECTED", "SRS_S_PROTECT", "SRS_S_DEATH",
	"SRS_S_TEAMKILL", "SRS_S_J_RIDE", "SRS_S_C_CARRY", "SRS_S_C_PUMMEL", "SRS_S_SK_POUNCE", "SRS_S_H_PUNCHED", "SRS_S_ST_DMG",
	"SRS_S_B_NOW_IT", "SRS_S_HURT", "SRS_I_J_RIDE", "SRS_I_C_CARRY", "SRS_I_C_PUMMEL", "SRS_I_SK_POUNCE", "SRS_I_H_PUNCHED",
	"SRS_I_ST_DMG", "SRS_I_B_NOW_IT", "SRS_I_J_RIDE_HIT", "SRS_I_C_CARRY_HIT", "SRS_I_C_PUMMEL_HIT", "SRS_I_SK_POUNCE_HIT",
	"SRS_I_H_PUNCHED_HIT", "SRS_I_ST_DMG_HIT", "SRS_I_B_NOW_IT_HIT", "SRS_I_T_DMG_STONE", "SRS_I_T_DMG_CROW", "SRS_I_T_DMG_CAR",
	"SRS_I_HURT", "SRS_I_DMG", "SRS_I_KILL", "SRS_I_INCAPACITATE", "SRS_I_DEATH", "SRS_H_MX_CB"
};

// ---------- 运行期数据结构 ----------
enum struct Combo
{
	int iCount;
	float fTime;
	float fPercentage;
	bool bEff;
	bool bSound;
}

// 武器信息：name=事件/当前武器，activeName=手持武器（由 FrameMove 或开火事件刷新）
enum struct Weapon
{
	int id;
	int client;
	char name[32];
	char activeName[32];

	bool IsGun(bool active = false)
	{
		if (active)
		{
			for (int i = 0; i < sizeof(g_sGuns); i++)
				if (StrEqual(this.activeName, g_sGuns[i], false)) return true;
		}
		else
		{
			for (int i = 0; i < sizeof(g_sGuns); i++)
				if (StrEqual(this.name, g_sGuns[i], false)) return true;
		}
		return false;
	}

	bool IsMelee(bool active = false)
	{
		if (active)
		{
			if (StrEqual(this.activeName, "weapon_melee", false) || StrEqual(this.activeName, "melee", false)) return true;
			for (int i = 0; i < sizeof(g_sMelees); i++)
				if (StrEqual(this.activeName, g_sMelees[i], false)) return true;
		}
		else
		{
			if (StrEqual(this.name, "weapon_melee", false) || StrEqual(this.name, "melee", false)) return true;
			for (int i = 0; i < sizeof(g_sMelees); i++)
				if (StrEqual(this.name, g_sMelees[i], false)) return true;
		}
		return false;
	}

	bool IsGunOrMelee(bool active = false)
	{
		return this.IsGun(active) || this.IsMelee(active);
	}

	// 从手持武器实体读取类名（如 weapon_rifle -> rifle）
	void UpdateActiveName()
	{
		int ent = GetEntPropEnt(this.client, Prop_Data, "m_hActiveWeapon", 0);
		if (ent == -1) return;
		GetEdictClassname(ent, this.activeName, 32);
		this.SetActiveNameToPure();
	}

	// 根据事件 weapon_id 更新武器名
	void UpdateName()
	{
		if (this.id < 0 || this.id >= sizeof(g_sWeaponNames)) this.id = 0;
		Format(this.name, 32, "%s", g_sWeaponNames[this.id]);
		this.SetNameToPure();
	}

	void SetActiveNameToPure()
	{
		if (StrEqual(this.activeName, "weapon_melee", false) || StrEqual(this.activeName, "melee", false))
		{
			int ent = GetPlayerWeaponSlot(this.client, 1);
			if (ent > 0 && IsValidEntity(ent) && HasEntProp(ent, Prop_Data, "m_strMapSetScriptName"))
				GetEntPropString(ent, Prop_Data, "m_strMapSetScriptName", this.activeName, 32);
		}
		else ReplaceString(this.activeName, 32, "weapon_", "", false);
	}

	void SetNameToPure()
	{
		if (StrEqual(this.name, "weapon_melee", false) || StrEqual(this.name, "melee", false))
		{
			int ent = GetPlayerWeaponSlot(this.client, 1);
			if (ent > 0 && IsValidEntity(ent) && HasEntProp(ent, Prop_Data, "m_strMapSetScriptName"))
				GetEntPropString(ent, Prop_Data, "m_strMapSetScriptName", this.name, 32);
		}
		else ReplaceString(this.name, 32, "weapon_", "", false);
	}
}

enum struct Player
{
	int id;
	int rank[SRS_TYPE_SIZE];
	int iPanelSRSType;
	int iPanelTarget;
	int iPanelPage[PG_SIZE];
	int iPanelType;
	bool bPanel;
	bool bFired;
	int bAutoOpen;
	char name[MAX_NAME_LENGTH];
	char steamId[32];
	char sCreatedDate[64];
	char sUpdatedDate[64];
	float fPlayedTime[SRS_TYPE_SIZE];
	float fScore[SRS_TYPE_SIZE];
	float fPanelRefreshTime;
	float fLastScore;
	float fExScore;
	float fMaxScore;
	Weapon weapon;
	Combo combo;
}

// 全局状态
Handle g_hForwards[2];
Handle g_tUpdateInterval;
Handle g_tSavePump;
Handle g_tLoadDelay[MAXPLAYERS + 1];
// 离线认领计时器改用“令牌”而不是句柄：换图时 NO_MAPCHANGE 计时器会被引擎自动关闭，
// 若继续保存句柄再 delete 就会抛 "Handle is invalid"；令牌过期后回调直接忽略即可。
int g_iPendingToken[MAXPLAYERS + 1];
Database g_db;

int g_iSRSs[MAXPLAYERS + 1][SRS_TYPE_SIZE][SRS_CODE_SIZE];
Player g_players[MAXPLAYERS + 1];

// Top100 缓存（下标 1..100）
Player g_pTop100[SRS_TOP_RANK_MAX + 1];
int g_iTop100SRSs[SRS_TOP_RANK_MAX + 1][SRS_TYPE_SIZE][SRS_CODE_SIZE];
bool g_bTop100Loaded;
bool g_bTop100Loading;
int g_iTop100Count;
int g_iTop100LoadedAt;
int g_iTop100OpenRetry[MAXPLAYERS + 1];

// MVP 排序缓存
int g_iClients[MAXPLAYERS + 1];
float g_fScores[MAXPLAYERS + 1];

// 游戏设置与难度/模式下标
char g_sDifficulty[24];
char g_sGamemode[24];
float g_iRefreshTime;
int g_iDifficultyIdx = 1;
int g_iGamemodeIdx = 1;

// 存档队列
ArrayList g_aSaveQueue;
bool g_bSaveQueued[MAXPLAYERS + 1];
int g_iLoadRetries[MAXPLAYERS + 1];
int g_iDBRetryCount;

// 分数换管理员权限：记录本插件追加过的权限位，撤销时只摘自己加的部分
ConVar g_hCvar_score_admin;
ConVar g_hCvar_score_admin_score;
int g_iGrantedAdmin[MAXPLAYERS + 1];

bool g_bIsBot[MAXPLAYERS + 1];
bool g_bHardMapChange;      // map 命令触发的换图：先落库，断开即清空不认领
bool g_bMapChanging;
bool g_bPendingSave[MAXPLAYERS + 1];

int BuyCount[MAXPLAYERS + 1];   // 商店首次免费计数（每回合清零）

// ====================================================================================================
// 三、基础工具函数
// ====================================================================================================
stock bool IsValidClient(int client)
{
	return 1 <= client <= MaxClients && IsClientInGame(client);
}

stock bool IsValidClientAndHuman(int client)
{
	return IsValidClient(client) && !IsFakeClient(client);
}

stock bool IsInfected(int client)
{
	return IsValidClient(client) && GetClientTeam(client) == TEAM_INFECTED;
}

stock bool IsSurvivor(int client)
{
	return IsValidClient(client) && GetClientTeam(client) == TEAM_SURVIVOR;
}

stock int GetEventClient(Event event, const char[] key)
{
	return GetClientOfUserId(event.GetInt(key));
}

stock int CompareDesc(float a, float b)
{
	return a > b ? -1 : (a == b ? 0 : 1);
}

// 聊天输出：支持翻译与 pan0s 风格的 {颜色} 标签（替换为引擎颜色码后交给 PrintToChat）
stock void CPrintToChat(int client, const char[] fmt, any ...)
{
	if (!IsValidClient(client)) return;

	char buffer[256];
	VFormat(buffer, sizeof(buffer), fmt, 3);
	ReplaceString(buffer, sizeof(buffer), "{DEFAULT}", "\x01", false);
	ReplaceString(buffer, sizeof(buffer), "{ORANGE}", "\x04", false);
	ReplaceString(buffer, sizeof(buffer), "{CYAN}", "\x03", false);
	ReplaceString(buffer, sizeof(buffer), "{RED}", "\x03", false);
	ReplaceString(buffer, sizeof(buffer), "{BLUE}", "\x03", false);
	ReplaceString(buffer, sizeof(buffer), "{GREEN}", "\x05", false);
	PrintToChat(client, "%s", buffer);
}

stock void GetTimeStamp(char[] buffer, int size)
{
	FormatTime(buffer, size, "%Y-%m-%d %H:%M:%S", GetTime());
}

// ====================================================================================================
// 四、插件生命周期与命令注册
// ====================================================================================================

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	char game[128];
	GetGameFolderName(game, sizeof(game));
	if (!StrEqual(game, "left4dead2", false))
		SetFailState("This plugin only supports Left 4 Dead 2.");

	// 对外 Native：读取版本、MVP 列表、分数、倍率状态、排名与在线分数
	CreateNative("SRS_GetVersion", Native_GetVersion);
	CreateNative("SRS_GetMvp", Native_GetMvp);
	CreateNative("SRS_GetScore", Native_GetScore);
	CreateNative("SRS_GetScoreStatus", Native_GetScoreStatus);
	CreateNative("SRS_GetRankAndScore", Native_GetRankAndScore);
	CreateNative("SRS_GetOnlinePlayRankAndScore", Native_GetOnlinePlayRankAndScore);

	g_hForwards[0] = CreateGlobalForward("OnSRSLoaded", ET_Ignore);
	g_hForwards[1] = CreateGlobalForward("OnSRSUnloaded", ET_Ignore);
	RegPluginLibrary("l4d2_srs");
	return APLRes_Success;
}

public void OnPluginStart()
{
	// 标准翻译加载位置：core.phrases 负责 SourceMod 内置菜单文案，common.phrases 负责通用提示
	LoadTranslations("core.phrases");
	LoadTranslations("common.phrases");
	LoadTranslations("l4d2_srs.phrases");
	LoadTranslations("l4d2_weapons.phrases");
	LoadTranslations("l4d2_tags.phrases");

	// 玩家命令
	RegConsoleCmd("sm_rank", Cmd_SRS);   // 个人数据面板
	RegConsoleCmd("sm_rpg", Cmd_Buy);    // 购买主菜单（sm_buy 同义）
	RegConsoleCmd("sm_top", Cmd_Top100);
	RegConsoleCmd("sm_buy", Cmd_Buy);
	RegAdminCmd("sm_srsave", Cmd_SaveAll, ADMFLAG_GENERIC, "立即保存所有在线玩家数据");
	AddCommandListener(OnMapCommand, "map");

	// 分数换管理员权限（仅保留的两个可调 cvar）
	// 0=关闭(默认)；1=追加 ADMFLAG_GENERIC；2=追加 ADMFLAG_ROOT(危险)
	g_hCvar_score_admin = CreateConVar("srs_score_admin", "0",
		"Grant admin flags by score.\n0=Off, 1=ADMFLAG_GENERIC, 2=ADMFLAG_ROOT", CVAR_FLAGS, true, 0.0, true, 2.0);
	g_hCvar_score_admin_score = CreateConVar("srs_score_admin_score", "10000.0",
		"Score threshold for srs_score_admin.", CVAR_FLAGS);
	HookConVarChange(g_hCvar_score_admin, OnScoreAdminCvarChanged);
	HookConVarChange(g_hCvar_score_admin_score, OnScoreAdminCvarChanged);

	// 幸存者事件
	HookEvent("weapon_fire", Ev_WeaponFire);
	HookEvent("infected_hurt", Ev_InfectedHurt);
	HookEvent("infected_death", Ev_InfectedDeath);
	HookEvent("witch_killed", Ev_WitchKilled);
	HookEvent("player_incapacitated", Ev_PlayerIncapacitated);
	HookEvent("survivor_rescued", Ev_SurvivorRescued);
	HookEvent("revive_success", Ev_ReviveSuccess);
	HookEvent("defibrillator_used", Ev_DefibrillatorUsed);
	HookEvent("award_earned", Ev_AwardEarned);
	HookEvent("heal_success", Ev_HealSuccess);
	HookEvent("pills_used", Ev_PillsUsed);
	HookEvent("adrenaline_used", Ev_AdrenalineUsed);
	// 双方与通用事件
	HookEvent("player_death", Ev_PlayerDeath);
	HookEvent("player_hurt", Ev_PlayerHurt);
	HookEvent("round_start", Ev_RoundStart);
	// 加入/离开广播拦截与改名同步
	HookEvent("player_changename", Ev_PlayerChangename, EventHookMode_Pre);
	HookEvent("player_connect", Ev_BlockBroadcast, EventHookMode_Pre);
	HookEvent("player_disconnect", Ev_BlockBroadcast, EventHookMode_Pre);

	// 主循环：OnMapStart 会检查句柄为空再重建，避免换图后跑两条
	g_tUpdateInterval = CreateTimer(SRS_FRAME_MOVE_TIME, FrameMove, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);

	g_aSaveQueue = new ArrayList(ByteCountToCells(SRS_MAX_SQL));

	// 先设安全默认值再读当前设置（mutation/custom 等未知模式保持默认）
	g_iGamemodeIdx = 1;
	g_iDifficultyIdx = 1;
	RefreshGameSetting();

	Database.Connect(OnConnectDB, DATABASE_DEFAULT);
	RegisterWhiteListCmds();

	// 允许 nb_update_frequency 在非作弊状态下调整
	ConVar cvNb = FindConVar("nb_update_frequency");
	if (cvNb != null) cvNb.Flags &= ~FCVAR_CHEAT;
}

public void OnAllPluginsLoaded()
{
	if (g_hForwards[0] != null)
	{
		Call_StartForward(g_hForwards[0]);
		Call_Finish();
	}
}

public void OnPluginEnd()
{
	// 卸载/重载前先把队列里的存档全部发出
	FlushSaveQueue();
	if (g_hForwards[1] != null)
	{
		Call_StartForward(g_hForwards[1]);
		Call_Finish();
	}
}

public void OnMapStart()
{
	g_bMapChanging = false;
	g_bHardMapChange = false;

	if (g_tUpdateInterval == null)
		g_tUpdateInterval = CreateTimer(SRS_FRAME_MOVE_TIME, FrameMove, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);

	// 换图 10 秒后仍未认领的 pending 槽位视为真退出，统一结算写库
	CreateTimer(10.0, Timer_MapStartSettle, _, TIMER_FLAG_NO_MAPCHANGE);

	#if SRS_SOUND_JOIN
	PrecacheSound(JOIN_SOUND, false);
#endif
#if SRS_COMBO_SOUND
	PrecacheSound(COMBO_LEVEL_SOUND, false);
#endif
#if SRS_COMBO_EFFECT
	PrecacheParticle(EFFECT_BALL);
	PrecacheParticle(EFFECT_ELECTRON);
#endif

	}

public void OnMapEnd()
{
	g_bMapChanging = true;
	g_tUpdateInterval = null;   // 定时器带 NO_MAPCHANGE，会随换图自动销毁
}

// 命令白名单：玩家打开其它菜单时自动关闭 SRS 面板，避免两个面板互相顶掉
stock const char SRS_CMD_WHITE_LIST[][] =
{
	"sm_top", "sm_ji", "sm_top10", "sm_top100", "sm_ivoteblock", "sm_menu", "sm_ivote", "sm_ihud", "sm_csm",
	"sm_lightmenu", "sm_hat", "sm_hats", "sm_shop", "sm_admin", "sm_team", "sm_teams", "sm_buy",
	"sm_market", "sm_item", "sm_items", "sm_usepoint", "sm_usepoints", "sm_buy_confirm", "sm_kill", "sm_suicide"
};

void RegisterWhiteListCmds()
{
	for (int i = 0; i < sizeof(SRS_CMD_WHITE_LIST); i++)
		AddCommandListener(OnWhiteListCommand, SRS_CMD_WHITE_LIST[i]);
}

public Action OnWhiteListCommand(int client, const char[] command, int argc)
{
	if (client > 0 && client <= MaxClients && g_players[client].bPanel)
		CloseSRSPanel(g_players[client]);
	return Plugin_Continue;
}

// map 命令监听：换图前先保存全员数据（保存后再读取），并打上“硬换图”标记
public Action OnMapCommand(int client, const char[] command, int argc)
{
	g_bHardMapChange = true;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && g_players[i].steamId[0] != '\0'
			&& g_players[i].fPlayedTime[SRS_TYPE_DB] > 50.0 && g_players[i].fScore[SRS_TYPE_DB] > 30.0)
			QueueSave(i);
	}
	FlushSaveQueue();

	// 若 map 命令失败没真正换图，2 分钟后自动复位标记，避免后续断线被误判为换图
	CreateTimer(120.0, Timer_ClearHardMapFlag, _, TIMER_FLAG_NO_MAPCHANGE);
	return Plugin_Continue;
}

public Action Timer_ClearHardMapFlag(Handle timer)
{
	g_bHardMapChange = false;
	return Plugin_Stop;
}

public Action Cmd_SaveAll(int client, int args)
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

// ====================================================================================================
// 五、数据库访问（全部异步）
//   - CallDBAgent 负责按操作类型拼接 SQL 并异步查询
//   - 回调中统一通过 userid 反查客户端，玩家中途离开则直接丢弃结果
// ====================================================================================================
public void OnConnectDB(Database db, const char[] error, any data)
{
	if (db == null)
	{
		LogError("[SRS] 数据库连接失败 \"%s\": \"%s\" (重试 %d/%d，%.0fs 后)",
			DATABASE_DEFAULT, error, g_iDBRetryCount + 1, SRS_DB_RETRY_MAX, SRS_DB_RETRY_DELAY);
		if (g_iDBRetryCount < SRS_DB_RETRY_MAX)
		{
			g_iDBRetryCount++;
			CreateTimer(SRS_DB_RETRY_DELAY, Timer_ReconnectDB, _, TIMER_FLAG_NO_MAPCHANGE);
		}
		return;
	}

	g_iDBRetryCount = 0;

	char driver[16];
	db.Driver.GetIdentifier(driver, sizeof(driver));
	bool bMySQL  = StrEqual(driver, "mysql", false);
	bool bSQLite = StrEqual(driver, "sqlite", false);
	if (bMySQL) SQL_SetCharset(db, "utf8mb4");

	g_db = db;
	EnsureSavePump();

	if (bSQLite)
	{
		// WAL 让读写互不阻塞；NORMAL 降低 fsync；busy_timeout 避免其它插件写库时立即 SQLITE_BUSY
		db.Query(OnPragmaDone, "PRAGMA journal_mode=WAL");
		db.Query(OnPragmaDone, "PRAGMA synchronous=NORMAL");
		db.Query(OnPragmaDone, "PRAGMA busy_timeout=3000");
	}

	CallDBAgent(DBA_CREATE, 0);

	// 插件热重载：给已在线玩家错峰补读档
	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i) && !IsFakeClient(i)) ScheduleLoad(i);
}

public Action Timer_ReconnectDB(Handle timer)
{
	if (g_db == null) Database.Connect(OnConnectDB, DATABASE_DEFAULT);
	return Plugin_Stop;
}

public void OnPragmaDone(Database db, DBResultSet rs, const char[] error, any data)
{
	if (!rs) LogError("[SRS] PRAGMA 执行失败: \"%s\"", error);
}

public void CallDBAgent(SRS_DBA action, int client)
{
	if (g_db == null) return;

	char steamId[32], name[MAX_NAME_LENGTH];
	steamId[0] = '\0';
	name[0] = '\0';
	if (IsValidClient(client))
	{
		GetClientAuthId(client, AuthId_Steam2, steamId, sizeof(steamId));
		GetClientName(client, name, sizeof(name));
		strcopy(g_players[client].steamId, sizeof(g_players[client].steamId), steamId);
		strcopy(g_players[client].name, sizeof(g_players[client].name), name);
	}
	// 用户名中的单引号必须转义，避免破坏 SQL 语法
	ReplaceString(name, sizeof(name), "'", "''", false);

	switch (action)
	{
		case DBA_CREATE:
		{
			// 建表：用 StrCat 逐段追加并检查长度，避免 Format 自拼接污染内存
			char sql[8194], piece[64];
			Format(sql, sizeof(sql),
				"CREATE TABLE IF NOT EXISTS SRS(CreatedDate DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,LastUpdatedDate DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,SteamId VARCHAR(255) NOT NULL,Name VARCHAR(255) NOT NULL,Score REAL DEFAULT 0.0,MaxScore REAL DEFAULT 0.0,PlayedTime REAL DEFAULT 0.0,ComboSound INTEGER DEFAULT 1,ComboEffect INTEGER DEFAULT 1");
			bool ok = true;
			for (int i = 0; i < sizeof(g_sSRSCode); i++)
			{
				Format(piece, sizeof(piece), ",%s INTEGER DEFAULT 0", g_sSRSCode[i]);
				if (StrCat(sql, sizeof(sql), piece) <= 0) { ok = false; break; }
			}
			if (ok && StrCat(sql, sizeof(sql), ",Auto_Open INTEGER DEFAULT 0") <= 0) ok = false;
			if (ok && StrCat(sql, sizeof(sql), ",PRIMARY KEY (steamId))") <= 0) ok = false;
			if (!ok)
			{
				LogError("[SRS] CREATE TABLE 语句超长，建表跳过");
				return;
			}
			g_db.Query(OnCreateTable, sql);
			g_db.Query(OnCreateTable, "CREATE INDEX IF NOT EXISTS SRS_ScoreIndex ON SRS(Score)");
		}
		case DBA_TOP10:
		{
			// 只收录有效成绩（SRS_TOP_MIN_SCORE < Score <= SRS_TOP_MAX_SCORE），同分按 SteamId 升序保证顺序稳定
			char query[256];
			Format(query, sizeof(query),
				"SELECT * FROM SRS WHERE Score > %.0f AND Score <= %.0f ORDER BY Score DESC, SteamId ASC LIMIT %d",
				SRS_TOP_MIN_SCORE, SRS_TOP_MAX_SCORE, SRS_TOP_RANK_MAX);
			g_db.Query(OnSelectTop100Row, query, client);
		}
		case DBA_LOAD:
		{
			if (steamId[0] == '\0') return;
			char query[192];
			Format(query, sizeof(query), "SELECT * FROM SRS WHERE SteamId='%s' LIMIT 1", steamId);
			g_db.Query(OnSelectRow, query, GetClientUserId(client));
		}
		case DBA_RANK:
		{
			if (steamId[0] == '\0') return;
			// 竞赛排名：严格高于自己分数的人数 + 1；仅统计上榜区间内的成绩，与 Top100 同口径
			char query[320];
			Format(query, sizeof(query),
				"SELECT COUNT(*) FROM SRS WHERE Score > %.0f AND Score > IFNULL((SELECT Score FROM SRS WHERE SteamId='%s' LIMIT 1), 0) AND Score <= %.0f",
				SRS_TOP_MIN_SCORE, steamId, SRS_TOP_MAX_SCORE);
			g_db.Query(OnSelectRank, query, GetClientUserId(client));
		}
		case DBA_INSERT:
		{
			if (steamId[0] == '\0' || StrEqual(steamId, "STEAM_ID_STOP_IGNORING_RETVALS", false)) return;
			char query[512];
			Format(query, sizeof(query),
			"INSERT INTO SRS(CreatedDate, LastUpdatedDate, steamId, name) VALUES(datetime('now','+8 hours'), datetime('now','+8 hours'), '%s', '%s')", steamId, name);
			g_db.Query(OnInsertRow, query, GetClientUserId(client));
		}
	}
}

public void OnCreateTable(Database db, DBResultSet rs, const char[] error, any data)
{
	if (!rs) LogError("[CREATE]: 建表/建索引失败: \"%s\"", error);
}

public void OnUpdateRow(Database db, DBResultSet rs, const char[] error, any data)
{
	if (!rs) LogError("[UPDATE]: 写库失败: \"%s\"", error);
}

// 从 SELECT * 结果读取一个玩家（列顺序见 SRS_DB_FIELD_COUNT）
// 返回 true = 读到了非法分数并已就地清零，调用方需要回写数据库
bool SetPlayerinfo(DBResultSet rs, Player p, int[][][] srsEntity)
{
	if (rs.FieldCount < SRS_DB_FIELD_COUNT)
	{
		LogError("[SRS] 表结构不匹配：期望至少 %d 列，实际 %d 列", SRS_DB_FIELD_COUNT, rs.FieldCount);
		return false;
	}

	int read = 0;
	rs.FetchString(read++, p.sCreatedDate, 64);
	rs.FetchString(read++, p.sUpdatedDate, 64);
	rs.FetchString(read++, p.steamId, 32);
	rs.FetchString(read++, p.name, MAX_NAME_LENGTH);

	float score      = rs.FetchFloat(read++);
	float maxScore   = rs.FetchFloat(read++);
	float playedTime = rs.FetchFloat(read++);

	// 防作弊：NaN 用 !(x >= 0.0) 拦截，同时限制负数与超过硬上限的分数
	bool dirty = false;
	if (!(score >= 0.0) || score > SRS_SCORE_MAX)
	{
		LogError("[SRS][防作弊] \"%s\"(%s) 存档分数非法(%.3f)，已清零", p.name, p.steamId, score);
		score = 0.0;
		dirty = true;
	}
	if (!(maxScore >= 0.0) || maxScore > SRS_SCORE_GAIN_MAX)
	{
		maxScore = 0.0;
		dirty = true;
	}
	if (!(playedTime >= 0.0)) playedTime = 0.0;

	p.fScore[SRS_TYPE_DB]      = score;
	p.fMaxScore                = maxScore;
	p.fPlayedTime[SRS_TYPE_DB] = playedTime;
	p.combo.bSound             = rs.FetchInt(read++) == 1;
	p.combo.bEff               = rs.FetchInt(read++) == 1;

	for (int i = 0; i < SRS_CODE_SIZE; i++)
		srsEntity[p.id][SRS_TYPE_DB][i] = rs.FetchInt(read++);

	// 出门近战选择存档在 Auto_Open 列，取值 0~5；脏数据一律回落为 0（不自动发放）
	p.bAutoOpen = rs.FetchInt(read++);
	if (p.bAutoOpen < 0 || p.bAutoOpen > 5) p.bAutoOpen = 0;
	return dirty;
}

public void OnSelectTop100Row(Database db, DBResultSet rs, const char[] error, any data)
{
	g_bTop100Loading = false;
	if (!rs)
	{
		LogError("[SRS] 加载 TOP100 失败: \"%s\"", error);
		return;
	}

	// 清掉旧缓存，避免旧名字/名次残留
	for (int i = 0; i < sizeof(g_pTop100); i++)
	{
		g_pTop100[i].name[0] = '\0';
		g_pTop100[i].steamId[0] = '\0';
		g_pTop100[i].rank[SRS_TYPE_DB] = 0;
		g_pTop100[i].fScore[SRS_TYPE_DB] = 0.0;
	}
	g_iTop100Count = 0;

	int i = 1;
	while (i < sizeof(g_pTop100) && rs.FetchRow())
	{
		g_pTop100[i].id = i;
		g_pTop100[i].iPanelSRSType = SRS_TYPE_DB;
		SetPlayerinfo(rs, g_pTop100[i], g_iTop100SRSs);

		// 竞赛排名（1,1,3）：同分并列沿用上一名名次
		if (i > 1 && g_pTop100[i].fScore[SRS_TYPE_DB] == g_pTop100[i - 1].fScore[SRS_TYPE_DB])
			g_pTop100[i].rank[SRS_TYPE_DB] = g_pTop100[i - 1].rank[SRS_TYPE_DB];
		else
			g_pTop100[i].rank[SRS_TYPE_DB] = i;
		i++;
	}

	g_iTop100Count = i - 1;
	g_iTop100LoadedAt = GetTime();
	g_bTop100Loaded = true;

	// 查询期间正开着榜单列表页的玩家，原地重画
	for (int c = 1; c <= MaxClients; c++)
	{
		if (IsValidClientAndHuman(c) && g_players[c].bPanel
			&& g_players[c].iPanelType == PT_TOP10 && g_players[c].iPanelTarget == 0)
			OpenTop100ListPanel(g_players[c]);
	}
}

public void OnInsertRow(Database db, DBResultSet rs, const char[] error, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClientAndHuman(client)) return;

	if (!rs)
	{
		LogError("[INSERT]: 新建玩家失败 \"%L\": \"%s\"", client, error);
		return;
	}

	// 新号分数为 0：名次 = 已有上榜玩家数 + 1
	char query[160];
	Format(query, sizeof(query), "SELECT COUNT(*) FROM SRS WHERE Score > %.0f AND Score <= %.0f",
		SRS_TOP_MIN_SCORE, SRS_TOP_MAX_SCORE);
	db.Query(OnSelectCount, query, userid);
}

public void OnSelectCount(Database db, DBResultSet rs, const char[] error, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClientAndHuman(client)) return;

	if (!rs)
	{
		LogError("[SELECT]: 查询新玩家名次失败 \"%L\": \"%s\"", client, error);
		return;
	}
	if (rs.FetchRow()) g_players[client].rank[SRS_TYPE_DB] = rs.FetchInt(0) + 1;
}

public Action Timer_RetryLoad(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (IsValidClientAndHuman(client)) CallDBAgent(DBA_LOAD, client);
	return Plugin_Stop;
}

public void OnSelectRow(Database db, DBResultSet rs, const char[] error, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClientAndHuman(client)) return;

	if (!rs)
	{
		if (g_iLoadRetries[client] < 3)
		{
			g_iLoadRetries[client]++;
			LogError("[LOAD]: 读档失败 \"%L\": \"%s\"（第 %d/3 次，2 秒后重试）", client, error, g_iLoadRetries[client]);
			CreateTimer(2.0, Timer_RetryLoad, userid);
			return;
		}
		LogError("[LOAD]: 读档失败 \"%L\"，已放弃: \"%s\"", client, error);
		return;
	}

	g_iLoadRetries[client] = 0;
	if (!rs.FetchRow())
	{
		CallDBAgent(DBA_INSERT, client);
		return;
	}

	g_players[client].id = client;
	bool dirty = SetPlayerinfo(rs, g_players[client], g_iSRSs);

	// 读档发现脏分数：已清零，立即回写数据库覆盖旧值
	if (dirty) QueueSave(client);

	ApplyScoreAdmin(client);
	CallDBAgent(DBA_RANK, client);
}

public void OnSelectRank(Database db, DBResultSet rs, const char[] error, int userid)
{
	int client = GetClientOfUserId(userid);
	if (!IsValidClientAndHuman(client)) return;

	if (!rs)
	{
		LogError("[LOAD]: 查询 \"%L\" 名次失败: \"%s\"", client, error);
		return;
	}

	if (rs.FetchRow()) g_players[client].rank[SRS_TYPE_DB] = rs.FetchInt(0) + 1;

	// 正开着榜单列表页时立即重画，刷新“我的排名”
	if (g_players[client].bPanel && g_players[client].iPanelType == PT_TOP10 && g_players[client].iPanelTarget == 0)
		OpenTop100ListPanel(g_players[client]);
}

// ====================================================================================================
// 六、存档队列（写库节流核心）
//   在线玩家只标记 g_bSaveQueued，由 Timer_SavePump 每 tick 取一个生成 SQL 执行；
//   离线玩家内存数据马上要清空，因此先 BuildSaveQuery 固化成字符串进入 g_aSaveQueue。
// ====================================================================================================
bool BuildSaveQuery(int client, char[] buffer, int size)
{
	char name[MAX_NAME_LENGTH * 2];
	strcopy(name, sizeof(name), g_players[client].name);
	ReplaceString(name, sizeof(name), "'", "''", false);

	// 落库前最后一道防作弊校验
	float score = g_players[client].fScore[SRS_TYPE_DB];
	float maxScore = g_players[client].fMaxScore;
	if (!(score >= 0.0) || score > SRS_SCORE_MAX) score = 0.0;
	if (!(maxScore >= 0.0) || maxScore > SRS_SCORE_GAIN_MAX) maxScore = 0.0;

	Format(buffer, size,
		"UPDATE SRS SET Name='%s',Score=%.3f,MaxScore=%.3f,PlayedTime=%.1f,LastUpdatedDate=datetime('now','+8 hours'),ComboSound=%d,ComboEffect=%d,Auto_Open=%d",
		name, score, maxScore, g_players[client].fPlayedTime[SRS_TYPE_DB],
		g_players[client].combo.bSound ? 1 : 0, g_players[client].combo.bEff ? 1 : 0, g_players[client].bAutoOpen);

	if (strlen(buffer) >= size - 64) return false;

	char piece[64], tail[64];
	bool ok = true;
	for (int i = 0; i < sizeof(g_sSRSCode); i++)
	{
		Format(piece, sizeof(piece), ",%s=%d", g_sSRSCode[i], g_iSRSs[client][SRS_TYPE_DB][i]);
		if (StrCat(buffer, size, piece) <= 0) { ok = false; break; }
	}
	Format(tail, sizeof(tail), " WHERE steamId='%s'", g_players[client].steamId);
	return ok && StrCat(buffer, size, tail) > 0;
}

void ExecuteSaveClient(int client)
{
	if (g_db == null) return;
	if (!IsValidClientAndHuman(client) || g_players[client].steamId[0] == '\0') return;

	char sql[SRS_MAX_SQL];
	if (!BuildSaveQuery(client, sql, sizeof(sql)))
	{
		LogError("[SRS] 存档 SQL 超长，跳过 \"%L\"", client);
		return;
	}
	g_db.Query(OnUpdateRow, sql);
}

void EnsureSavePump()
{
	if (g_tSavePump == null)
		g_tSavePump = CreateTimer(SRS_SAVE_TICK, Timer_SavePump, _, TIMER_REPEAT);
}

void QueueSave(int client)
{
	if (client < 1 || client > MaxClients) return;
	g_bSaveQueued[client] = true;   // 同一玩家多次请求合并为一次
	EnsureSavePump();
}

void QueueSaveSQL(const char[] sql)
{
	if (g_aSaveQueue == null) return;
	g_aSaveQueue.PushString(sql);
	while (g_aSaveQueue.Length > 64) g_aSaveQueue.Erase(0);   // 防止数据库长期不可用时无限膨胀
	EnsureSavePump();
}

public Action Timer_SavePump(Handle timer)
{
	if (g_db == null)
	{
		g_tSavePump = null;   // 等连接恢复后由 OnConnectDB 重新拉起
		return Plugin_Stop;
	}

	char sql[SRS_MAX_SQL];
	// 离线玩家 SQL 优先（内存数据已清空，只剩这份字符串）
	if (g_aSaveQueue != null && g_aSaveQueue.Length > 0)
	{
		g_aSaveQueue.GetString(0, sql, sizeof(sql));
		g_aSaveQueue.Erase(0);
		g_db.Query(OnUpdateRow, sql);
		return Plugin_Continue;
	}

	// 在线玩家每 tick 最多写一个，天然限流
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!g_bSaveQueued[i]) continue;
		g_bSaveQueued[i] = false;
		if (IsValidClientAndHuman(i))
		{
			ExecuteSaveClient(i);
			return Plugin_Continue;
		}
	}

	g_tSavePump = null;
	return Plugin_Stop;
}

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
		if (IsValidClientAndHuman(i)) ExecuteSaveClient(i);
	}
	if (g_tSavePump != null)
	{
		delete g_tSavePump;
		g_tSavePump = null;
	}
}

void Save(int client)
{
	if (IsValidClientAndHuman(client) && g_players[client].steamId[0] != '\0'
		&& g_players[client].fPlayedTime[SRS_TYPE_DB] > 50.0 && g_players[client].fScore[SRS_TYPE_DB] > 30.0)
		QueueSave(client);
}

// ====================================================================================================
// 七、玩家进服 / 离开 / 数据认领
// ====================================================================================================
public void OnClientConnected(int client)
{
	g_bIsBot[client] = IsFakeClient(client);
	g_iLoadRetries[client] = 0;
	g_tLoadDelay[client] = null;
	g_iGrantedAdmin[client] = 0;

	// 真人进服：提示音 + 全服连接广播
	if (client && !IsFakeClient(client))
	{
#if SRS_SOUND_JOIN
		EmitSoundToAll(JOIN_SOUND, -2, 0, 75, 0, 1.0, 100, -1, NULL_VECTOR, NULL_VECTOR, true, 0.0);
#endif
		for (int i = 1; i <= MaxClients; i++)
			if (IsValidClient(i)) CPrintToChat(i, "%T%T", "TAG_ANNOUNCE", i, "CONNECTING", i, client);
	}

	g_players[client].id = client;
	// 有 pending 数据（换图重连）时保留内存数据等认领；否则初始化槽位
	if (!g_bPendingSave[client]) Reset(g_players[client], false);
}

public void OnClientDisconnect(int client)
{
	if (client < 1 || client > MaxClients) return;

	// 会话结束，本插件追加过的权限记录清掉，防止槽位复用后误摘新玩家权限
	g_iGrantedAdmin[client] = 0;

	bool human = !g_bIsBot[client] && g_players[client].steamId[0] != '\0'
		&& !StrEqual(g_players[client].steamId, "BOT", false);

	if (human)
	{
		char name[MAX_NAME_LENGTH];
		strcopy(name, sizeof(name), g_players[client].name);
		if (name[0] == '\0' && IsClientConnected(client)) GetClientName(client, name, sizeof(name));

		char time[32];
		GetTimeStamp(time, sizeof(time));
		LogMessage("[离开记录] 玩家 %s (SteamID: %s) 于 %s 离开服务器", name, g_players[client].steamId, time);

		for (int i = 1; i <= MaxClients; i++)
			if (IsValidClient(i)) CPrintToChat(i, "%T%T", "TAG_ANNOUNCE", i, "LEFT", i, client);

		// 队里还挂着的在线存档已在等待执行：先在 Reset 清空分数前固化成 SQL
		if (g_bSaveQueued[client])
		{
			g_bSaveQueued[client] = false;
			char sql[SRS_MAX_SQL];
			if (BuildSaveQuery(client, sql, sizeof(sql))) QueueSaveSQL(sql);
		}

		if (g_bHardMapChange)
		{
			// map 命令换图：此前已统一落库，断开即清空
			g_iPendingToken[client]++;   // 作废旧计时器
			g_bPendingSave[client] = false;
			Reset(g_players[client], false);
		}
		else
		{
			// 普通断线/过关换图：内存保留 10 秒等同 SteamID 重连认领
			g_bPendingSave[client] = true;
			g_iPendingToken[client]++;
			CreateTimer(10.0, Timer_PendingSave, (g_iPendingToken[client] << 8) | client, TIMER_FLAG_NO_MAPCHANGE);
		}
	}
	else Reset(g_players[client], false);
}

public void OnClientPostAdminCheck(int client)
{
	if (!IsValidClient(client)) return;

	g_players[client].combo.bEff = true;
	g_players[client].combo.bSound = true;
	g_players[client].iPanelSRSType = SRS_TYPE_DB;
	if (IsFakeClient(client)) return;

	EnsureExitKeyBound(client);

	if (g_bPendingSave[client])
	{
		char steamId[32];
		GetClientAuthId(client, AuthId_Steam2, steamId, sizeof(steamId));
		if (StrEqual(g_players[client].steamId, steamId, false))
		{
			// 同一玩家重连/换图认领：沿用内存数据，不读库
			// 换图时 SourceMod 会重建管理员缓存并清掉临时标志位，延迟半秒等缓存稳定后再补权限
			g_bPendingSave[client] = false;
			g_iPendingToken[client]++;   // 作废旧计时器
			CreateTimer(0.5, Timer_ApplyScoreAdmin, GetClientUserId(client), TIMER_FLAG_NO_MAPCHANGE);
			return;
		}
		// 槽位被另一名玩家占用：先结算旧玩家数据
		CommitPendingSave(client);
	}
	ScheduleLoad(client);
}

// 进服读库错峰：延迟 1.5 秒再查，避免进服高峰并发砸库
void ScheduleLoad(int client)
{
	if (client < 1 || client > MaxClients) return;
	if (g_tLoadDelay[client] != null) return;
	g_tLoadDelay[client] = CreateTimer(SRS_JOIN_LOAD_DELAY, Timer_DelayLoad, GetClientUserId(client), TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_DelayLoad(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client > 0 && client <= MaxClients && timer == g_tLoadDelay[client])
		g_tLoadDelay[client] = null;

	if (IsValidClientAndHuman(client)) CallDBAgent(DBA_LOAD, client);
	return Plugin_Stop;
}

// 结算 pending 槽位：用缓存构造 SQL 进队列（不要求数据库在线），然后清空内存
void CommitPendingSave(int client)
{
	if (!g_bPendingSave[client]) return;
	g_bPendingSave[client] = false;
	g_iPendingToken[client]++;

	if (g_players[client].steamId[0] != '\0'
		&& g_players[client].fPlayedTime[SRS_TYPE_DB] > 50.0 && g_players[client].fScore[SRS_TYPE_DB] > 30.0)
	{
		char sql[SRS_MAX_SQL];
		if (BuildSaveQuery(client, sql, sizeof(sql))) QueueSaveSQL(sql);
		else LogError("[SRS] 离线存档 SQL 超长，跳过 SteamID=%s", g_players[client].steamId);
	}
	Reset(g_players[client], false);
}

public Action Timer_PendingSave(Handle timer, any data)
{
	// data 低 8 位存客户端下标，高位存令牌
	int client = data & 0xFF;
	int token = data >> 8;
	if (client < 1 || client > MaxClients) return Plugin_Stop;
	if (token != g_iPendingToken[client]) return Plugin_Stop;   // 过期计时器，忽略
	CommitPendingSave(client);
	return Plugin_Stop;
}

public Action Timer_MapStartSettle(Handle timer)
{
	for (int i = 1; i <= MaxClients; i++)
		if (g_bPendingSave[i]) CommitPendingSave(i);
	return Plugin_Stop;
}

// ====================================================================================================
// 八、分数换管理员权限（硬编码：srs_score_admin=2 且 B数 > 10000 时给 ROOT，否则收回）
// ====================================================================================================
int GetTargetScoreAdminFlag(int client)
{
	// 硬编码规则：srs_score_admin=2 且 B数 > 10000 给 ROOT，其余情况不授予（由 ApplyScoreAdmin 收回）
	if (g_hCvar_score_admin == null || g_hCvar_score_admin.IntValue != 2) return 0;
	if (g_players[client].fScore[SRS_TYPE_DB] <= SRS_SCORE_ADMIN_THRESHOLD) return 0;
	return ADMFLAG_ROOT;
}

// 增量同步分数权限：只撤销不再需要的位、只补缺失的位；目标未变化时直接返回，避免“先撤后加”把 ROOT 撤掉
void ApplyScoreAdmin(int client)
{
	if (client < 1 || client > MaxClients || !IsClientInGame(client) || IsFakeClient(client)) return;

	int want = GetTargetScoreAdminFlag(client);
	int cur = GetUserFlagBits(client);
	int have = g_iGrantedAdmin[client] & cur; // 只认仍然实际持有的授权位
	g_iGrantedAdmin[client] = have;

	if (want == have) return;

	// 撤销本插件追加、但当前不再需要的权限位
	int remove = have & ~want;
	if (remove != 0)
	{
		int next = cur & ~remove;
		SetUserFlagBits(client, next);
		cur = next;
		g_iGrantedAdmin[client] &= ~remove;
		if (want == 0) CPrintToChat(client, "\x05[SRS] 分数权限已收回。");
	}

	// 追加缺少的权限位
	int add = want & ~g_iGrantedAdmin[client];
	if (add == 0) return;
	if (cur & ADMFLAG_ROOT) return;  // 玩家本身就是 ROOT，不碰他的权限
	if (cur & add) return;           // 玩家原本已有该权限，不记成本插件追加

	SetUserFlagBits(client, cur | add);
	g_iGrantedAdmin[client] |= add;
	CPrintToChat(client, "\x05[SRS] B数已达 \x04%.0f\x05，已追加权限。", g_hCvar_score_admin_score.FloatValue);
}

public void OnScoreAdminCvarChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i) && !IsFakeClient(i)) ApplyScoreAdmin(i);
}

public Action Timer_ApplyScoreAdmin(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (IsValidClientAndHuman(client)) ApplyScoreAdmin(client);
	return Plugin_Stop;
}

// ====================================================================================================
// 九、计分与连杀系统
//   得分 = 基础分(统计项) × 连杀倍率(1.05^等级，等级≤50) × 武器倍率 × 难度倍率 × 模式倍率，最后夹到 100 分
// ====================================================================================================
float GetScore(const Player p, const int srsType)
{
	return p.fScore[srsType];
}

int GetComboLevel(const Player p)
{
	int step = SRS_COMBO_LEVEL_STEP;
	if (step < 1) step = 1;
	return p.combo.iCount / step;
}

// 真正参与计分的连杀等级（受 SRS_COMBO_LEVEL_MAX 封顶）
int GetComboLevelForScore(const Player p)
{
	int level = GetComboLevel(p);
	if (level < 0) return 0;
	if (level > SRS_COMBO_LEVEL_MAX) level = SRS_COMBO_LEVEL_MAX;
	return level;
}

float MultiplyComboScore(Player p, float score)
{
	int level = GetComboLevelForScore(p);
	float mult = 1.0;
	for (int i = 0; i < level; i++)
	{
		mult *= SRS_COMBO_LEVEL_MULTIPLY;
		score *= SRS_COMBO_LEVEL_MULTIPLY;
	}
	p.combo.fPercentage = level > 0 ? mult : 0.0;
	return score;
}

// 基础分表：击杀/武器/投掷物/射击统计共用一张 switch
stock float GetSRSBaseScore(const int srsCode)
{
	switch (srsCode)
	{
		case SRS_S_K_CI, SRS_S_K_CI_HS: return 0.5;
		case SRS_S_K_SK, SRS_S_K_SK_HS: return 2.8;
		case SRS_S_K_B,  SRS_S_K_B_HS:  return 1.8;
		case SRS_S_K_H,  SRS_S_K_H_HS:  return 2.8;
		case SRS_S_K_ST, SRS_S_K_ST_HS: return 1.8;
		case SRS_S_K_J,  SRS_S_K_J_HS:  return 2.8;
		case SRS_S_K_C,  SRS_S_K_C_HS:  return 2.8;
		case SRS_S_K_W,  SRS_S_K_W_HS:  return 5.0;
		case SRS_S_K_T,  SRS_S_K_T_HS:  return 5.0;
		case SRS_S_K_W_OS:              return 5.0;

		case SRS_S_K_SMG, SRS_S_K_SILENCED, SRS_S_K_MP5, SRS_S_K_AK47, SRS_S_K_SG552,
		     SRS_S_K_PUMP, SRS_S_K_CHROME, SRS_S_K_PISTOL, SRS_S_K_MAGNUM: return 1.2;
		case SRS_S_K_GL: return 0.5;
		case SRS_S_K_MOLO, SRS_S_K_PIPE, SRS_S_K_NONE: return 0.1;
		case SRS_S_K_M16, SRS_S_K_DESERT, SRS_S_K_M60, SRS_S_K_HUNTING, SRS_S_K_MILITARY, SRS_S_K_SCOUT, SRS_S_K_AWP,
		     SRS_S_K_AUTO, SRS_S_K_SPAS, SRS_S_K_KATANA, SRS_S_K_AXE, SRS_S_K_MACHATE, SRS_S_K_KNIFE, SRS_S_K_SAW,
		     SRS_S_K_PITCHFORK, SRS_S_K_SHOVEL, SRS_S_K_GOLF, SRS_S_K_GUITAR, SRS_S_K_TONFA, SRS_S_K_BASEBALL,
		     SRS_S_K_CRICKET, SRS_S_K_PAN, SRS_S_K_CROWBAR, SRS_S_SHOT: return 1.0;
	}
	return 1.0;
}

stock float GetDifficultyMultiplier()
{
	return SRS_DIFFICULTY_SCORE_MULT[g_iDifficultyIdx];
}

stock float GetGamemodeMultiplier()
{
	return SRS_GAMEMODE_SCORE_MULT[g_iGamemodeIdx];
}

float CountScore(Player p, const int srsCode, const int srsWeapon)
{
	float score = GetSRSBaseScore(srsCode);
	score = MultiplyComboScore(p, score);
	score *= GetSRSBaseScore(srsWeapon);
	score *= GetGamemodeMultiplier();
	score *= GetDifficultyMultiplier();

	// 只接受有限正数，单次再夹到上限
	if (!(score > 0.0)) return 0.0;
	if (score > SRS_SCORE_GAIN_MAX) score = SRS_SCORE_GAIN_MAX;
	return score;
}

#if SRS_COMBO_SOUND || SRS_COMBO_EFFECT
void PlayLevelEffect(const Player p)
{
#if SRS_COMBO_SOUND
	if (p.combo.bSound)
	{
		EmitSoundToClient(p.id, COMBO_LEVEL_SOUND, -2, 0, 100, 0, 1.0, 100, -1, NULL_VECTOR, NULL_VECTOR, true, 0.0);
		EmitSoundToClient(p.id, COMBO_LEVEL_SOUND, -2, 0, 150, 0, 1.0, 100, -1, NULL_VECTOR, NULL_VECTOR, true, 0.0);
	}
#endif
#if SRS_COMBO_EFFECT
	if (p.combo.bEff)
	{
		float pos[3];
		GetClientAbsOrigin(p.id, pos);
		pos[2] += 50.0;
		ShowParticle(pos, EFFECT_ELECTRON, 5.0);
		ShowParticle(pos, EFFECT_BALL, 5.0);
	}
#endif
}
#endif

void UpdateCombo(Player p)
{
	if (!IsValidClient(p.id)) return;

	// 窗口随等级缩短，但不低于下限；连杀计数 +1 并刷新窗口
	float window = SRS_COMBO_TIME - GetComboLevelForScore(p) * SRS_COMBO_TIME_DECREASE;
	p.combo.fTime = window >= SRS_COMBO_TIME_MIN ? window : SRS_COMBO_TIME_MIN;
	p.combo.iCount++;

	int step = SRS_COMBO_LEVEL_STEP;
	if (step < 1) step = 1;
#if SRS_COMBO_SOUND || SRS_COMBO_EFFECT
	if (p.combo.iCount % step == 0) PlayLevelEffect(p);
#endif

	int srsType = IsFakeClient(p.id) ? SRS_TYPE_DB_BOT : SRS_TYPE_DB;
	if (p.combo.iCount > g_iSRSs[p.id][srsType][SRS_H_MX_CB])
		CallUpdateAgent(p, SRS_H_MX_CB, p.combo.iCount, true);
}


// 击杀计分：幸存者才计分；写入本局/存档两组统计并累加分数
void UpdateScore(Player p, const int srsCodeK, const int srsCodeHS, const bool bHeadshot)
{
	if (!IsValidClient(p.id) || !IsSurvivor(p.id)) return;
	if (srsCodeK < 0 || srsCodeK >= SRS_CODE_SIZE || srsCodeHS < 0 || srsCodeHS >= SRS_CODE_SIZE) return;

	int srcCode = bHeadshot ? srsCodeHS : srsCodeK;
	UpdateCombo(p);

	int weaponCode = GetSRSWeaponId(p, false);
	float score = CountScore(p, srcCode, weaponCode);
	if (score > p.fMaxScore) p.fMaxScore = score;
	p.fLastScore = score;

	int start = IsFakeClient(p.id) ? SRS_TYPE_MVP_BOT : SRS_TYPE_MVP;
	int end   = IsFakeClient(p.id) ? SRS_TYPE_DB_BOT  : SRS_TYPE_DB;
	for (int i = start; i <= end; i++)
	{
		if (bHeadshot) g_iSRSs[p.id][i][srsCodeHS]++;
		g_iSRSs[p.id][i][srsCodeK]++;
		g_iSRSs[p.id][i][weaponCode]++;
		g_players[p.id].fScore[i] += score;
		if (g_players[p.id].fScore[i] > SRS_SCORE_MAX) g_players[p.id].fScore[i] = SRS_SCORE_MAX;
	}
}

// 统计入口：命中只认一次开火（bFired 由 SRS_S_SHOT 置位、SRS_S_HIT 消费）
void CallUpdateAgent(const Player p, const int srsCode, const int value, const bool isSet)
{
	if (srsCode == SRS_S_HIT)
	{
		if (!p.bFired) return;
		p.bFired = false;
	}
	if (srsCode == SRS_S_SHOT) p.bFired = true;
	UpdateSRSData(p.id, srsCode, value, isSet);
}

void UpdateSRSData(const int client, const int srsCode, const int value, const bool isSet)
{
	if (!IsValidClient(client)) return;
	if (srsCode < 0 || srsCode >= SRS_CODE_SIZE) return;

	if (IsFakeClient(client))
	{
		for (int i = SRS_TYPE_MVP_BOT; i <= SRS_TYPE_DB_BOT; i++)
		{
			if (isSet) g_iSRSs[client][i][srsCode] = value;
			else g_iSRSs[client][i][srsCode] += value;
		}
	}
	else
	{
		for (int i = SRS_TYPE_MVP; i <= SRS_TYPE_DB; i++)
		{
			if (isSet) g_iSRSs[client][i][srsCode] = value;
			else g_iSRSs[client][i][srsCode] += value;
		}
	}
}

#if SRS_INFINITE_AMMO_MODE > 0
// 无限子弹补弹：查当前武器弹匣上限并补满（+1 与原版一致）
void GiveAmmoBack(const Player p)
{
	int slot = -1, clips = 0;
	GetSlotAndClips(p.id, p.weapon.name, slot, clips, SRS_INFINITE_AMMO_MODE > 1);
	if (slot == 0 || slot == 1)
	{
		int ent = GetPlayerWeaponSlot(p.id, slot);
		if (ent > 0 && IsValidEntity(ent)) SetEntProp(ent, Prop_Send, "m_iClip1", clips + 1);
	}
}
#endif

// 根据武器名查统计列（bActive=true 用手持武器 activeName，否则用事件武器 name）
int GetSRSWeaponId(const Player p, bool bActive)
{
	if (!IsSurvivor(p.id)) return SRS_S_K_NONE;

	if (bActive)
	{
		if (!p.weapon.IsGunOrMelee(true)) return SRS_S_K_NONE;
		for (int i = 0; i < sizeof(g_iSRSWeaponCodes); i++)
			if (StrEqual(p.weapon.activeName, g_sWeapons[i], false)) return g_iSRSWeaponCodes[i];
		}
	else if (p.weapon.IsGunOrMelee())
	{
		for (int i = 0; i < sizeof(g_iSRSWeaponCodes); i++)
			if (StrEqual(p.weapon.name, g_sWeapons[i], false)) return g_iSRSWeaponCodes[i];
	}
	return SRS_S_K_NONE;
}

// 各武器的弹匣上限（仅无限子弹模式启用时参与编译）
#if SRS_INFINITE_AMMO_MODE > 0
stock void GetSlotAndClips(const int client, const char[] weapon, int& slot, int& clips, bool bHeavyIncluded)
{
	if (StrEqual(weapon, "grenade_launcher") || StrEqual(weapon, "rifle_m60"))
	{
		if (!bHeavyIncluded) return;
		slot = 0;
		clips = StrEqual(weapon, "grenade_launcher") ? 1 : 150;
	}
	else if (StrEqual(weapon, "pumpshotgun") || StrEqual(weapon, "shotgun_chrome")) { slot = 0; clips = 8; }
	else if (StrEqual(weapon, "autoshotgun") || StrEqual(weapon, "shotgun_spas")) { slot = 0; clips = 10; }
	else if (StrEqual(weapon, "hunting_rifle") || StrEqual(weapon, "sniper_scout")) { slot = 0; clips = 15; }
	else if (StrEqual(weapon, "sniper_awp")) { slot = 0; clips = 20; }
	else if (StrEqual(weapon, "sniper_military")) { slot = 0; clips = 30; }
	else if (StrEqual(weapon, "rifle_ak47")) { slot = 0; clips = 40; }
	else if (StrEqual(weapon, "smg") || StrEqual(weapon, "smg_silenced") || StrEqual(weapon, "smg_mp5")
		|| StrEqual(weapon, "rifle") || StrEqual(weapon, "rifle_sg552")) { slot = 0; clips = 50; }
	else if (StrEqual(weapon, "rifle_desert")) { slot = 0; clips = 60; }
	else if (StrEqual(weapon, "pistol"))
	{
		slot = 1;
		clips = GetEntProp(GetPlayerWeaponSlot(client, 1), Prop_Send, "m_isDualWielding") > 0 ? 30 : 15;
	}
	else if (StrEqual(weapon, "pistol_magnum")) { slot = 1; clips = 8; }
	else if (StrEqual(weapon, "chainsaw")) { slot = 1; clips = 30; }
}
#endif

// ====================================================================================================
// 十、粒子特效（连杀升级特效，仅 SRS_COMBO_EFFECT=1 时参与编译）
// ====================================================================================================
#if SRS_COMBO_EFFECT
void PrecacheParticle(const char[] name)
{
	int ent = CreateEntityByName("info_particle_system");
	if (!IsValidEdict(ent)) return;
	DispatchKeyValue(ent, "effect_name", name);
	DispatchKeyValue(ent, "targetname", "particle");
	DispatchSpawn(ent);
	ActivateEntity(ent);
	AcceptEntityInput(ent, "start");
	CreateTimer(0.01, Timer_DeleteParticle, EntIndexToEntRef(ent), TIMER_FLAG_NO_MAPCHANGE);
}

void ShowParticle(const float pos[3], const char[] name, float time)
{
	int ent = CreateEntityByName("info_particle_system");
	if (!IsValidEdict(ent)) return;
	TeleportEntity(ent, pos, NULL_VECTOR, NULL_VECTOR);
	DispatchKeyValue(ent, "effect_name", name);
	DispatchKeyValue(ent, "targetname", "particle");
	DispatchSpawn(ent);
	ActivateEntity(ent);
	AcceptEntityInput(ent, "start");
	CreateTimer(time, Timer_DeleteParticle, EntIndexToEntRef(ent), TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_DeleteParticle(Handle timer, any ref)
{
	int ent = EntRefToEntIndex(ref);
	if (ent != INVALID_ENT_REFERENCE && IsValidEntity(ent))
	{
		char cls[64];
		GetEdictClassname(ent, cls, sizeof(cls));
		if (StrEqual(cls, "info_particle_system", false)) AcceptEntityInput(ent, "Kill");
	}
	return Plugin_Stop;
}
#endif

// ====================================================================================================
// 十一、游戏事件回调
// ====================================================================================================
public Action Ev_PlayerChangename(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	if (client < 1 || client > MaxClients) return Plugin_Continue;
	event.GetString("newname", g_players[client].name, sizeof(g_players[client].name));
	return Plugin_Continue;
}

public Action Ev_BlockBroadcast(Event event, const char[] name, bool dontBroadcast)
{
	if (!event.GetBool("silent")) event.BroadcastDisabled = true;
	return Plugin_Handled;
}

public Action Ev_WeaponFire(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	if (client < 1 || client > MaxClients) return Plugin_Continue;

	g_players[client].weapon.client = client;
	event.GetString("weapon", g_players[client].weapon.name, 32);
	g_players[client].weapon.SetNameToPure();

	if (g_players[client].weapon.IsGunOrMelee()) CallUpdateAgent(g_players[client], SRS_S_SHOT, 1, false);
	else if (StrEqual(g_players[client].weapon.name, "molotov", false)) CallUpdateAgent(g_players[client], SRS_S_TH_MOLO, 1, false);
	else if (StrEqual(g_players[client].weapon.name, "pipe_bomb", false)) CallUpdateAgent(g_players[client], SRS_S_TH_PIPE, 1, false);
	else if (StrEqual(g_players[client].weapon.name, "vomitjar", false)) CallUpdateAgent(g_players[client], SRS_S_TH_VOMITJAR, 1, false);

	#if SRS_INFINITE_AMMO_MODE > 0
	GiveAmmoBack(g_players[client]);
#endif
	return Plugin_Continue;
}

public Action Ev_InfectedHurt(Event event, const char[] name, bool dontBroadcast)
{
	int attacker = GetEventClient(event, "attacker");
	if (!IsSurvivor(attacker)) return Plugin_Continue;

	int damage = event.GetInt("amount");
	if (damage <= 0) return Plugin_Continue;

	// 近战/火焰/爆炸溅射不重复计命中，其余统计命中次数
	int dmgType = event.GetInt("type");
	switch (dmgType)
	{
		case DMG_CLUB, DMG_BURN, DMG_PREVENT_PHYSICS_FORCE + DMG_BURN, DMG_DIRECT + DMG_BURN, DMG_BLAST_SURFACE: {}
		default: CallUpdateAgent(g_players[attacker], SRS_S_HIT, 1, false);
	}
	CallUpdateAgent(g_players[attacker], SRS_S_DMG, damage, false);
	return Plugin_Continue;
}

public Action Ev_InfectedDeath(Event event, const char[] name, bool dontBroadcast)
{
	int killer = GetEventClient(event, "attacker");
	if (!IsValidClient(killer) || !IsSurvivor(killer)) return Plugin_Continue;

	int weaponId = event.GetInt("weapon_id");
	if (weaponId < 0 || weaponId >= sizeof(g_sWeaponNames)) weaponId = 0;

	g_players[killer].weapon.id = weaponId;
	g_players[killer].weapon.client = killer;
	g_players[killer].weapon.UpdateName();
	UpdateScore(g_players[killer], SRS_S_K_CI, SRS_S_K_CI_HS, event.GetBool("headshot"));
	return Plugin_Continue;
}

public Action Ev_WitchKilled(Event event, const char[] name, bool dontBroadcast)
{
	int killer = GetEventClient(event, "userid");
	if (!IsSurvivor(killer)) return Plugin_Continue;

	// 保留最近一次开火武器名作为 Witch 击杀的武器统计
	Format(g_players[killer].weapon.name, 32, "%s", g_players[killer].weapon.activeName);
	UpdateScore(g_players[killer], SRS_S_K_W, SRS_S_K_W_HS, event.GetBool("oneshot"));
	return Plugin_Continue;
}

public Action Ev_PlayerIncapacitated(Event event, const char[] name, bool dontBroadcast)
{
	int attacker = GetEventClient(event, "attacker");
	int client = GetEventClient(event, "userid");

	if (IsInfected(attacker)) CallUpdateAgent(g_players[attacker], SRS_I_INCAPACITATE, 1, false);
	if (IsSurvivor(client)) CallUpdateAgent(g_players[client], SRS_S_INCAPACITATED, 1, false);
	return Plugin_Continue;
}

public Action Ev_SurvivorRescued(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "rescuer");
	int target = GetEventClient(event, "victim");
	if (!IsValidClient(client) || !IsValidClient(target) || IsInfected(client) || IsInfected(target) || client == target)
		return Plugin_Continue;

	CallUpdateAgent(g_players[client], SRS_S_RESCUE, 1, false);
	CallUpdateAgent(g_players[target], SRS_S_RESCUED, 1, false);
	return Plugin_Continue;
}

public Action Ev_ReviveSuccess(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	int target = GetEventClient(event, "subject");
	if (!IsValidClient(client) || !IsValidClient(target) || IsInfected(client) || IsInfected(target) || client == target)
		return Plugin_Continue;

	CallUpdateAgent(g_players[client], SRS_S_REVIVE, 1, false);
	CallUpdateAgent(g_players[target], SRS_S_REVIVED, 1, false);
	return Plugin_Continue;
}

public Action Ev_DefibrillatorUsed(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	int target = GetEventClient(event, "subject");
	if (!IsValidClient(client) || !IsValidClient(target) || IsInfected(client) || IsInfected(target))
		return Plugin_Continue;

	CallUpdateAgent(g_players[client], SRS_S_DEFIBRILLATE, 1, false);
	CallUpdateAgent(g_players[target], SRS_S_DEFIBRILLATED, 1, false);
	return Plugin_Continue;
}

public Action Ev_AwardEarned(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	if (IsSurvivor(client) && event.GetInt("award") == 67)   // 保护队友奖励
		CallUpdateAgent(g_players[client], SRS_S_PROTECT, 1, false);
	return Plugin_Continue;
}

public Action Ev_HealSuccess(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	int target = GetEventClient(event, "subject");
	if (!IsValidClient(client) || !IsValidClient(target)) return Plugin_Continue;

	CallUpdateAgent(g_players[client], SRS_S_MEDKIT, 1, false);
	if (client != target)
	{
		CallUpdateAgent(g_players[target], SRS_S_HEALED, 1, false);
		CallUpdateAgent(g_players[client], SRS_S_HEAL, 1, false);
	}
	else CallUpdateAgent(g_players[client], SRS_S_SELF_HEALED, 1, false);
	return Plugin_Continue;
}

public Action Ev_PillsUsed(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	if (IsValidClient(client)) CallUpdateAgent(g_players[client], SRS_S_PILLS, 1, false);
	return Plugin_Continue;
}

public Action Ev_AdrenalineUsed(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetEventClient(event, "userid");
	if (IsValidClient(client)) CallUpdateAgent(g_players[client], SRS_S_ADRENALINE, 1, false);
	return Plugin_Continue;
}

public Action Ev_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	int victim = GetEventClient(event, "userid");
	int killer = GetEventClient(event, "attacker");
	if (!IsValidClient(victim)) return Plugin_Continue;

	if (IsInfected(victim)) CallUpdateAgent(g_players[victim], SRS_I_DEATH, 1, false);
	else CallUpdateAgent(g_players[victim], SRS_S_DEATH, 1, false);

	if (killer == victim) return Plugin_Continue;   // 自杀/自爆不计击杀
	if (IsSurvivor(victim) && IsSurvivor(killer))
		CallUpdateAgent(g_players[victim], SRS_S_TEAMKILL, 1, false);

	if (IsSurvivor(killer) && IsInfected(victim))
	{
		event.GetString("weapon", g_players[killer].weapon.name, 32);
		g_players[killer].weapon.client = killer;
		g_players[killer].weapon.SetNameToPure();

		// 特感类型 1..7 对应 SRS_S_K_SK..SRS_S_K_T；Witch(8)/异常值夹到合法范围
		int zClass = IsValidClient(victim) ? GetEntProp(victim, Prop_Send, "m_zombieClass") : 1;
		if (zClass < 1) zClass = 1;
		if (zClass > 7) zClass = 7;
		UpdateScore(g_players[killer], SRS_S_K_SK + zClass - 1, SRS_S_K_SK_HS + zClass - 1, event.GetBool("headshot"));
	}
	else if (IsInfected(killer) && IsSurvivor(victim))
		CallUpdateAgent(g_players[killer], SRS_I_KILL, 1, false);

	return Plugin_Continue;
}

public Action Ev_PlayerHurt(Event event, const char[] name, bool dontBroadcast)
{
	int attacker = GetEventClient(event, "attacker");
	int victim = GetEventClient(event, "userid");
	int damage = event.GetInt("dmg_health");
	if (damage <= 0) return Plugin_Continue;

	// 任何被伤害的有效玩家都记录承伤
	if (IsValidClient(victim)) CallUpdateAgent(g_players[victim], SRS_S_HURT, damage, false);

	// 只有幸存者打感染者才统计命中/伤害
	if (IsSurvivor(attacker) && IsInfected(victim) && attacker != victim)
	{
		event.GetString("weapon", g_players[attacker].weapon.name, 32);
		g_players[attacker].weapon.client = attacker;
		g_players[attacker].weapon.SetNameToPure();
		if (g_players[attacker].weapon.IsGunOrMelee()) CallUpdateAgent(g_players[attacker], SRS_S_HIT, 1, false);
		CallUpdateAgent(g_players[attacker], SRS_S_DMG, damage, false);
	}
	return Plugin_Continue;
}

public Action Ev_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	// 每回合重置商店首次免费机会
		for (int j = 0; j < sizeof(BuyCount); j++) BuyCount[j] = 0;
		// 回合开始形成存档点：只登记队列，由 Timer_SavePump 限速写库
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && g_players[i].steamId[0] != '\0') Save(i);
		if (IsValidClientAndHuman(i)) ApplyScoreAdmin(i); // 回合开始兜底校准分数权限
	}
	return Plugin_Continue;
}

// ====================================================================================================
// 十二、对外 Native
// ====================================================================================================
public any Native_GetVersion(Handle plugin, int numParams)
{
	SetNativeString(1, PLUGIN_VERSION, 10, false);
	return true;
}

public any Native_GetMvp(Handle plugin, int numParams)
{
	SetNativeArray(1, g_iClients, sizeof(g_iClients));
	SetNativeArray(2, g_fScores, sizeof(g_fScores));
	return true;
}

public any Native_GetScore(Handle plugin, int numParams)
{
	int client = GetNativeCell(1);
	int srsType = GetNativeCell(2);
	if (client < 1 || client > MaxClients) return 0.0;
	if (srsType < 0 || srsType >= SRS_TYPE_SIZE) return 0.0;
	return GetScore(g_players[client], srsType);
}

public any Native_GetScoreStatus(Handle plugin, int numParams)
{
	int size = GetNativeCell(2);
	char buffer[64];
	if (size > sizeof(buffer)) size = sizeof(buffer);
	if (size < 1) return false;

	GetScoreStatus(buffer, size);
	SetNativeString(1, buffer, size);
	return true;
}

public any Native_GetRankAndScore(Handle plugin, int numParams)
{
	// 只读内存：按 SteamID 匹配当前在线玩家，不在线返回 0
	char steamId[32];
	GetNativeString(1, steamId, sizeof(steamId));

	int rank = 0;
	float score = 0.0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsValidClientAndHuman(i) && StrEqual(g_players[i].steamId, steamId, false))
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

public any Native_GetOnlinePlayRankAndScore(Handle plugin, int numParams)
{
	int client = GetNativeCell(1);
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
// 十三、状态刷新与主循环
// ====================================================================================================
// 读取当前地图难度/模式；未知值保持默认下标（1=Coop/Normal）
void RefreshGameSetting()
{
	ConVar cv = FindConVar("mp_gamemode");
	if (cv != null) cv.GetString(g_sGamemode, sizeof(g_sGamemode));
	cv = FindConVar("z_difficulty");
	if (cv != null) cv.GetString(g_sDifficulty, sizeof(g_sDifficulty));

	for (int i = 0; i < sizeof(g_sGamemodes); i++)
		if (StrEqual(g_sGamemode, g_sGamemodes[i], false)) { g_iGamemodeIdx = i; break; }
	for (int i = 0; i < sizeof(g_sDifficulties); i++)
		if (StrEqual(g_sDifficulty, g_sDifficulties[i], false)) { g_iDifficultyIdx = i; break; }

	if (g_iGamemodeIdx < 0 || g_iGamemodeIdx >= sizeof(SRS_GAMEMODE_SCORE_MULT)) g_iGamemodeIdx = 1;
	if (g_iDifficultyIdx < 0 || g_iDifficultyIdx >= sizeof(SRS_DIFFICULTY_SCORE_MULT)) g_iDifficultyIdx = 1;
}

void GetScoreStatus(char[] buffer, int size)
{
	char diff[32];
	strcopy(diff, sizeof(diff), g_sDifficulty);
	if (diff[0] == '\0') strcopy(diff, sizeof(diff), "normal");
	diff[0] = CharToUpper(diff[0]);
	Format(buffer, size, "%s: %.1fx Score", diff, GetDifficultyMultiplier() * GetGamemodeMultiplier());
}

// 重置一个玩家槽位；bBot=true 时只清 BOT 类型数据
void Reset(Player p, bool bBot)
{
	if (p.id < 1 || p.id > MaxClients) return;

	p.iPanelTarget = 0;
	p.iPanelSRSType = SRS_TYPE_MVP;
	p.iPanelType = PT_ME;
	p.bPanel = false;
	p.bFired = false;
	p.bAutoOpen = 0;
	p.fPanelRefreshTime = 0.0;
	p.fLastScore = 0.0;
	p.fExScore = 0.0;
	p.fMaxScore = 0.0;
	p.sCreatedDate[0] = '\0';
	p.sUpdatedDate[0] = '\0';
	p.combo.iCount = 0;
	p.combo.fTime = 0.0;
	p.combo.fPercentage = 0.0;
	p.weapon.id = 0;
	p.weapon.client = p.id;
	p.weapon.name[0] = '\0';
	p.weapon.activeName[0] = '\0';

	if (IsValidClient(p.id))
	{
		GetClientName(p.id, p.name, MAX_NAME_LENGTH);
		GetClientAuthId(p.id, AuthId_Steam2, p.steamId, 32);
	}
	else
	{
		p.name[0] = '\0';
		p.steamId[0] = '\0';
	}

	for (int i = 0; i < PG_SIZE; i++) p.iPanelPage[i] = 0;

	int start = bBot ? SRS_TYPE_MVP_BOT : SRS_TYPE_MVP;
	for (int i = start; i < SRS_TYPE_SIZE; i++)
	{
		p.fScore[i] = 0.0;
		p.rank[i] = 0;
		p.fPlayedTime[i] = 0.0;
		for (int j = 0; j < SRS_CODE_SIZE; j++) g_iSRSs[p.id][i][j] = 0;
	}
}

// 每秒重排一次 MVP（避免每 0.1s 做 65 元素排序）
void GetMvp(int[] buffer1, float[] buffer2, int size)
{
	int temp[MAXPLAYERS + 1];
	for (int i = 0; i < sizeof(temp); i++)
	{
		temp[i] = i;
		g_iClients[i] = 0;
		g_fScores[i] = 0.0;
	}
	SortCustom1D(temp, sizeof(temp), SortByScoreDesc);

	for (int i = 0; i < size; i++)
	{
		int client = temp[i];
		if (!IsValidClient(client)) continue;
		int srsType = IsFakeClient(client) ? SRS_TYPE_MVP_BOT : SRS_TYPE_MVP;
		buffer1[i] = client;
		buffer2[i] = GetScore(g_players[client], srsType);
	}
}

public int SortByScoreDesc(const int client1, const int client2, const int[] array, Handle hndl)
{
	bool v1 = IsValidClient(client1) && !(GetClientTeam(client1) == TEAM_INFECTED && IsFakeClient(client1));
	bool v2 = IsValidClient(client2) && !(GetClientTeam(client2) == TEAM_INFECTED && IsFakeClient(client2));
	if (!v1 || !v2) return v1 ? -1 : (v2 ? 1 : 0);

	int t1 = IsFakeClient(client1) ? SRS_TYPE_MVP_BOT : SRS_TYPE_MVP;
	int t2 = IsFakeClient(client2) ? SRS_TYPE_MVP_BOT : SRS_TYPE_MVP;
	return CompareDesc(g_players[client1].fScore[t1], g_players[client2].fScore[t2]);
}

public Action FrameMove(Handle timer)
{
	if (g_bMapChanging) return Plugin_Continue;

	const float dt = SRS_FRAME_MOVE_TIME;

	// 每 5 秒刷新一次难度/模式
	if (g_iRefreshTime > 0.0) g_iRefreshTime -= dt;
	else
	{
		g_iRefreshTime = SRS_REFRESH_SETTINGS_TIME;
		RefreshGameSetting();
	}

	// MVP 排名每秒刷新一次
	static float mvpTimer = 0.0;
	mvpTimer += dt;
	bool refreshMvp = mvpTimer >= 1.0;
	if (refreshMvp)
	{
		mvpTimer = 0.0;
		GetMvp(g_iClients, g_fScores, MaxClients + 1);
	}

	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsValidClient(i)) continue;

		if (refreshMvp)
		{
			for (int x = 0; x < MaxClients; x++)
			{
				if (g_iClients[x] != i) continue;
				if (IsFakeClient(i)) g_players[i].rank[SRS_TYPE_MVP_BOT] = x + 1;
				else g_players[i].rank[SRS_TYPE_MVP] = x + 1;
				break;
			}
			// 每秒校准一次分数管理员权限，防止 SourceMod 重建管理员缓存后临时权限被清掉
			if (!IsFakeClient(i)) ApplyScoreAdmin(i);
		}

		// 非观察者累计游玩时间（本局 + 存档）
		if (GetClientTeam(i) != TEAM_SPECTATOR)
			for (int x = SRS_TYPE_MVP; x <= SRS_TYPE_DB; x++) g_players[i].fPlayedTime[x] += dt;

		g_players[i].id = i;
		g_players[i].weapon.client = i;

		// 连杀窗口倒计时，到期清零
		if (g_players[i].combo.fTime > 0.0) g_players[i].combo.fTime -= dt;
		else
		{
			g_players[i].combo.iCount = 0;
			g_players[i].combo.fPercentage = 0.0;
		}

		// 只有正看着自己面板的玩家才需要计算武器加成（不再定时重画面板）
		if (!g_players[i].bPanel || g_players[i].iPanelType != PT_ME) continue;

		g_players[i].weapon.UpdateActiveName();
		float fp = g_players[i].combo.fPercentage > 0.0 ? g_players[i].combo.fPercentage : 1.0;
		int weaponCode = GetSRSWeaponId(g_players[i], true);
		float weaponScore = IsSurvivor(i) ? GetSRSBaseScore(weaponCode) : 1.0;
		g_players[i].fExScore = (fp * GetGamemodeMultiplier() * GetDifficultyMultiplier() * weaponScore - 1.0) * 100.0;
	}
	return Plugin_Continue;
}

// ====================================================================================================
// 十四、个人统计面板与 Top100 排行榜 UI
// ====================================================================================================
stock void EnsureExitKeyBound(int client)
{
	if (!IsValidClientAndHuman(client)) return;
	// 尝试让客户端把菜单用到的 7/8/9 键绑定到对应 slot（客户端禁止服务端命令时会被忽略）
	ClientCommand(client, "bind 7 slot7");
	ClientCommand(client, "bind 8 slot8");
	ClientCommand(client, "bind 9 slot9");
}

void OpenPanel(Player p)
{
	EnsureExitKeyBound(p.id);
	OpenSRSPanel(p, p, g_iSRSs);
}

public Action Cmd_Buy(int client, int args)
{
	if (!IsValidClientAndHuman(client)) return Plugin_Handled;
	CloseSRSPanel(g_players[client]);
	OpenMainMenu(client);
	return Plugin_Handled;
}

public Action Cmd_SRS(int client, int args)
{
	if (!IsValidClientAndHuman(client)) return Plugin_Handled;
	CloseSRSPanel(g_players[client]);
	g_players[client].iPanelType = PT_ME;
	OpenPanel(g_players[client]);
	return Plugin_Handled;
}

public Action Cmd_Top100(int client, int args)
{
	if (!IsValidClientAndHuman(client)) return Plugin_Handled;

	// 刷新“我的排名”（走 Score 索引，代价很小），结果回来由 OnSelectRank 重画列表
	CallDBAgent(DBA_RANK, client);

	if (!g_bTop100Loaded)
	{
		if (!g_bTop100Loading)
		{
			if (g_db == null)
			{
				PrintToChat(client, "\x05[SRS] 数据库还没连上，稍后再试。");
				return Plugin_Handled;
			}
			g_bTop100Loading = true;
			CallDBAgent(DBA_TOP10, 0);
		}
		PrintToChat(client, "\x05[SRS] 排行榜加载中，请稍候...");
		g_iTop100OpenRetry[client] = 0;
		CreateTimer(0.5, Timer_OpenTop100, GetClientUserId(client));
		return Plugin_Handled;
	}

	RefreshTop100IfStale();
	g_players[client].iPanelTarget = 0;
	g_players[client].iPanelPage[PG_TOP10] = 0;
	g_players[client].iPanelPage[PG_PANEL] = 0;
	g_players[client].iPanelType = PT_TOP10;
	OpenTop100ListPanel(g_players[client]);
	return Plugin_Handled;
}

// 缓存过期则后台刷新，不阻塞当前榜单显示
void RefreshTop100IfStale()
{
	if (!g_bTop100Loaded || g_bTop100Loading || g_db == null) return;
	if (GetTime() - g_iTop100LoadedAt < SRS_TOP_CACHE_TTL) return;
	g_bTop100Loading = true;
	CallDBAgent(DBA_TOP10, 0);
}

public Action Timer_OpenTop100(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client <= 0 || !IsClientInGame(client)) return Plugin_Stop;

	if (!g_bTop100Loaded)
	{
		// 首次查库未返回：每 0.5 秒重试，最多约 10 秒
		if (g_iTop100OpenRetry[client]++ < 20)
		{
			CreateTimer(0.5, Timer_OpenTop100, userid);
			return Plugin_Stop;
		}
		PrintToChat(client, "\x05[SRS] 排行榜读取超时，请稍后再试。");
		g_iTop100OpenRetry[client] = 0;
		g_bTop100Loading = false;   // 释放锁，允许下次重新查询
		return Plugin_Stop;
	}

	g_players[client].iPanelTarget = 0;
	g_players[client].iPanelPage[PG_TOP10] = 0;
	g_players[client].iPanelPage[PG_PANEL] = 0;
	g_players[client].iPanelType = PT_TOP10;
	OpenTop100ListPanel(g_players[client]);
	return Plugin_Stop;
}

stock int GetTop100LastPage()
{
	if (g_iTop100Count <= 0) return 0;
	return (g_iTop100Count - 1) / SRS_TOP_PAGE_SIZE;
}

void OpenTop100ListPanel(Player p)
{
	if (!IsValidClient(p.id)) return;
	EnsureExitKeyBound(p.id);

	p.bPanel = true;
	p.iPanelType = PT_TOP10;
	p.iPanelTarget = 0;
	p.fPanelRefreshTime = 0.0;

	int lastPage = GetTop100LastPage();
	if (p.iPanelPage[PG_TOP10] < 0) p.iPanelPage[PG_TOP10] = 0;
	if (p.iPanelPage[PG_TOP10] > lastPage) p.iPanelPage[PG_TOP10] = lastPage;
	int page = p.iPanelPage[PG_TOP10];

	char line[160];
	Panel panel = new Panel();
	// 显式启用 1~10 全部按键位，确保数字 0 能关闭面板
	panel.SetKeys(1023);
	panel.SetTitle("             -= Top100 =-             ");

	// 每页 5 条：选中行键 1..5，翻页键 7/8，退出键 9
	int start = page * SRS_TOP_PAGE_SIZE + 1;
	int end = start + SRS_TOP_PAGE_SIZE - 1;
	if (end > g_iTop100Count) end = g_iTop100Count;
	for (int i = start; i <= end; i++)
	{
		if (g_pTop100[i].name[0] == '\0') break;
		panel.DrawItem(g_pTop100[i].name);
		Format(line, sizeof(line), "└ %T.%d  %T: %.1f", "RANK", p.id, g_pTop100[i].rank[SRS_TYPE_DB], "SCORE", p.id, g_pTop100[i].fScore[SRS_TYPE_DB]);
		panel.DrawText(line);
	}

	int myRank = g_players[p.id].rank[SRS_TYPE_DB];
	if (myRank > 0) Format(line, sizeof(line), " 我的排名: #%d    第 %d/%d 页", myRank, page + 1, lastPage + 1);
	else Format(line, sizeof(line), " 我的排名: 获取中...    第 %d/%d 页", page + 1, lastPage + 1);
	panel.DrawText(line);

	// 按按键递增顺序绘制：玩家列表 1..5，上一页 7，下一页 8，退出 9
	if (page > 0) DrawPrev(panel, false);
	if (page < lastPage) DrawNext(panel);
	DrawClose(panel, 9);

	panel.Send(p.id, HandlePanelTop100Selected, MENU_TIME_FOREVER);
	delete panel;
}

void OpenTop100SRSPanel(Player p)
{
	int target = p.iPanelTarget;
	if (target < 1 || target >= sizeof(g_pTop100) || g_pTop100[target].name[0] == '\0')
	{
		OpenTop100ListPanel(p);
		return;
	}
	OpenSRSPanel(p, g_pTop100[target], g_iTop100SRSs);
}

public int HandlePanelTop100Selected(Menu menu, MenuAction action, int client, int selectedIndex)
{
	if (client < 1 || client > MaxClients) return 0;

	if (action == MenuAction_Select)
	{
		switch (selectedIndex)
		{
			case 1, 2, 3, 4, 5:
			{
				int target = g_players[client].iPanelPage[PG_TOP10] * SRS_TOP_PAGE_SIZE + selectedIndex;
				if (target < 1 || target > g_iTop100Count || target >= sizeof(g_pTop100) || g_pTop100[target].name[0] == '\0')
				{
					CloseSRSPanel(g_players[client]);
					return 0;
				}

				g_players[client].iPanelPage[PG_PANEL] = 0;
				g_players[client].iPanelSRSType = SRS_TYPE_DB;
				g_players[client].iPanelTarget = target;
				g_players[client].iPanelType = PT_TOP10;
				OpenTop100SRSPanel(g_players[client]);
			}
			case 7:
			{
				int page = g_players[client].iPanelPage[PG_TOP10];
				if (page <= 0)
				{
					CloseSRSPanel(g_players[client]);
					return 0;
				}
				g_players[client].iPanelPage[PG_TOP10] = page - 1;
				g_players[client].iPanelTarget = 0;
				OpenTop100ListPanel(g_players[client]);
			}
			case 8:
			{
				int page = g_players[client].iPanelPage[PG_TOP10];
				if (page >= GetTop100LastPage())
				{
					CloseSRSPanel(g_players[client]);
					return 0;
				}
				g_players[client].iPanelPage[PG_TOP10] = page + 1;
				g_players[client].iPanelTarget = 0;
				OpenTop100ListPanel(g_players[client]);
			}
			case 9, 10, 0:
			{
				CloseSRSPanel(g_players[client]);
			}
			default:
			{
				CloseSRSPanel(g_players[client]);
			}
		}
	}
	else if (action == MenuAction_Cancel)
	{
		// 自己被重画顶掉（Interrupted）时保持面板状态；ESC/断线才彻底关闭
		if (selectedIndex != MenuCancel_Interrupted) CloseSRSPanel(g_players[client]);
	}
	return 0;
}

void ConvertSecondToTime(float seconds, char[] buffer, int size)
{
	int total = RoundToFloor(seconds);
	Format(buffer, size, "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60);
}

void DrawPrev(Panel panel, bool bBack)
{
	panel.CurrentKey = 7;
	panel.DrawItem(bBack ? "返回 Top100 列表" : "上一页");
}

void DrawNext(Panel panel)
{
	panel.CurrentKey = 8;
	panel.DrawItem("下一页");
}

void DrawClose(Panel panel, int key = 9)
{
	// 统一使用第 9 键（数字 9）作为关闭键；文案直接硬编码中文，不依赖翻译文件
	panel.CurrentKey = key;
	panel.DrawItem("退出");
}

stock void GetSRSSourceName(int srsType, char[] buffer, int size)
{
	switch (srsType)
	{
		case SRS_TYPE_DB:     strcopy(buffer, size, "存档");
		case SRS_TYPE_MVP:    strcopy(buffer, size, "本局");
		case SRS_TYPE_DB_BOT: strcopy(buffer, size, "BOT存档");
		default:              strcopy(buffer, size, "BOT本局");
	}
}

// Rank 个人数据面板：总览 + 3 个可点进去看的详情子页
// 总览键 2/3/4=进入战斗/道具生存/时间详情，键 5=Top100，键 6=购买主菜单（仅本人），
// 键 1=切换本局/存档，键 7=上一页/返回列表，键 8=下一页，键 9=退出
void OpenSRSPanel(Player pMe, Player p, int[][][] srsEntity)
{
	if (!IsValidClient(pMe.id) || IsFakeClient(pMe.id)) return;

	pMe.bPanel = true;
	pMe.fPanelRefreshTime = 0.0;
	if (pMe.iPanelPage[PG_PANEL] < 0) pMe.iPanelPage[PG_PANEL] = 0;
	if (pMe.iPanelPage[PG_PANEL] > SRS_PANEL_PAGE_MAX) pMe.iPanelPage[PG_PANEL] = SRS_PANEL_PAGE_MAX;
	int page = pMe.iPanelPage[PG_PANEL];
	int srsType = pMe.iPanelSRSType;

	char line[512];
	char targetName[MAX_NAME_LENGTH];
	char rank[12];
	char source[16];
	GetSRSSourceName(srsType, source, sizeof(source));

	if (pMe.iPanelType == PT_MVP && IsFakeClient(p.id))
	{
		if (srsType == SRS_TYPE_DB_BOT) Format(rank, sizeof(rank), "BOT");
		else Format(rank, sizeof(rank), "%d", p.rank[srsType]);
		Format(targetName, sizeof(targetName), "%N", p.id);
	}
	else
	{
		Format(rank, sizeof(rank), "%d", p.rank[srsType]);
		Format(targetName, sizeof(targetName), "%s", p.name);
	}

	char pageName[16];
	switch (page)
	{
		case 0: strcopy(pageName, sizeof(pageName), "总览");
		case 1: strcopy(pageName, sizeof(pageName), "战斗统计");
		case 2: strcopy(pageName, sizeof(pageName), "道具与生存");
		default: strcopy(pageName, sizeof(pageName), "时间与版本");
	}
	Format(line, sizeof(line), "-= SRS 数据面板  #%s %s  [%s] =-", rank, targetName, pageName);
	Panel panel = new Panel();
	// 显式启用 1~10 全部按键位（bit0..bit9），确保数字 0 能被面板接收
	panel.SetKeys(1023);
	panel.SetTitle(line);

	// 注意：Panel.CurrentKey 只能递增设置，所有可选项必须按按键顺序绘制
	// 第 1 项：数据来源切换
	Format(line, sizeof(line), "【切换】数据来源：%s（本局 / 存档）", source);
	panel.CurrentKey = 1;
	panel.DrawItem(line);

	int idx = p.id;
	float score = p.fScore[srsType];
	int maxCombo = srsEntity[idx][srsType][SRS_H_MX_CB];

	if (page == 0)
	{
		// 第 1 页：总览（只保留核心概览，详细统计点进去看）
		Format(line, sizeof(line), "玩家: %s | 排名: #%s | 分数: %.2f", targetName, rank, score);
		panel.DrawText(line);
		Format(line, sizeof(line), "最高单次: %.2f | 历史最高连杀: %d | 当前连杀等级: %d",
			p.fMaxScore, maxCombo, GetComboLevelForScore(p));
		panel.DrawText(line);

		panel.CurrentKey = 2;
		panel.DrawItem("战斗统计（命中率 / 伤害 / 特感击杀）");
		panel.CurrentKey = 3;
		panel.DrawItem("道具 / 生存 / 救助统计");
		panel.CurrentKey = 4;
		panel.DrawItem("时间与版本信息");

		if (pMe.iPanelType == PT_ME)
		{
			panel.CurrentKey = 5;
			panel.DrawItem("打开 Top100 排行榜");
			panel.CurrentKey = 6;
			panel.DrawItem("打开购买主菜单（商店 / 出门近战 / 排行）");
		}
	}
	else if (page == 1)
	{
		// 第 2 页：战斗统计
		int shot = srsEntity[idx][srsType][SRS_S_SHOT];
		int hit = srsEntity[idx][srsType][SRS_S_HIT];
		int dmg = srsEntity[idx][srsType][SRS_S_DMG];
		float accuracy = shot > 0 ? (1.0 * hit / shot * 100.0) : 0.0;

		panel.DrawText("【射击统计】");
		Format(line, sizeof(line), "命中率: %.1f%% | 射击: %d | 命中: %d | 伤害: %d", accuracy, shot, hit, dmg);
		panel.DrawText(line);
		panel.DrawText("【击杀统计（击杀 / 爆头）】");
		Format(line, sizeof(line), "Smoker: %d/%d  Boomer: %d/%d  Hunter: %d/%d",
			srsEntity[idx][srsType][SRS_S_K_SK], srsEntity[idx][srsType][SRS_S_K_SK_HS],
			srsEntity[idx][srsType][SRS_S_K_B], srsEntity[idx][srsType][SRS_S_K_B_HS],
			srsEntity[idx][srsType][SRS_S_K_H], srsEntity[idx][srsType][SRS_S_K_H_HS]);
		panel.DrawText(line);
		Format(line, sizeof(line), "Spitter: %d/%d  Jockey: %d/%d  Charger: %d/%d",
			srsEntity[idx][srsType][SRS_S_K_ST], srsEntity[idx][srsType][SRS_S_K_ST_HS],
			srsEntity[idx][srsType][SRS_S_K_J], srsEntity[idx][srsType][SRS_S_K_J_HS],
			srsEntity[idx][srsType][SRS_S_K_C], srsEntity[idx][srsType][SRS_S_K_C_HS]);
		panel.DrawText(line);
		Format(line, sizeof(line), "Witch: %d/%d  Tank: %d/%d",
			srsEntity[idx][srsType][SRS_S_K_W], srsEntity[idx][srsType][SRS_S_K_W_HS],
			srsEntity[idx][srsType][SRS_S_K_T], srsEntity[idx][srsType][SRS_S_K_T_HS]);
		panel.DrawText(line);
	}
	else if (page == 2)
	{
		// 第 3 页：道具 / 生存 / 救助
		panel.DrawText("【道具使用】");
		Format(line, sizeof(line), "医疗包: %d | 止痛药: %d | 肾上腺素: %d",
			srsEntity[idx][srsType][SRS_S_MEDKIT], srsEntity[idx][srsType][SRS_S_PILLS], srsEntity[idx][srsType][SRS_S_ADRENALINE]);
		panel.DrawText(line);
		Format(line, sizeof(line), "土制炸弹: %d | 燃烧瓶: %d | 胆汁罐: %d",
			srsEntity[idx][srsType][SRS_S_TH_PIPE], srsEntity[idx][srsType][SRS_S_TH_MOLO], srsEntity[idx][srsType][SRS_S_TH_VOMITJAR]);
		panel.DrawText(line);
		panel.DrawText("【生存与救助】");
		Format(line, sizeof(line), "死亡: %d | 倒地: %d | 被救: %d | 被救起: %d",
			srsEntity[idx][srsType][SRS_S_DEATH], srsEntity[idx][srsType][SRS_S_INCAPACITATED],
			srsEntity[idx][srsType][SRS_S_RESCUED], srsEntity[idx][srsType][SRS_S_REVIVED]);
		panel.DrawText(line);
		Format(line, sizeof(line), "治疗队友: %d | 自我治疗: %d | 被治疗: %d",
			srsEntity[idx][srsType][SRS_S_HEAL], srsEntity[idx][srsType][SRS_S_SELF_HEALED], srsEntity[idx][srsType][SRS_S_HEALED]);
		panel.DrawText(line);
		Format(line, sizeof(line), "救援: %d | 救起: %d | 除颤: %d | 保护: %d | 承伤: %d",
			srsEntity[idx][srsType][SRS_S_RESCUE], srsEntity[idx][srsType][SRS_S_REVIVE],
			srsEntity[idx][srsType][SRS_S_DEFIBRILLATE], srsEntity[idx][srsType][SRS_S_PROTECT],
			srsEntity[idx][srsType][SRS_S_HURT]);
		panel.DrawText(line);
	}
	else
	{
		// 第 4 页：时间、版本与快捷入口
		char playedTime[32];
		ConvertSecondToTime(p.fPlayedTime[srsType], playedTime, sizeof(playedTime));
		Format(line, sizeof(line), "游玩时间: %s", playedTime);
		panel.DrawText(line);
		Format(line, sizeof(line), "建号时间: %s | 更新时间: %s",
			p.sCreatedDate[0] == '\0' ? "-" : p.sCreatedDate, p.sUpdatedDate[0] == '\0' ? "-" : p.sUpdatedDate);
		panel.DrawText(line);
		Format(line, sizeof(line), "版本: %s | 单次上限: %.0f | 总分上限: %.0f",
			PLUGIN_VERSION, SRS_SCORE_GAIN_MAX, SRS_SCORE_MAX);
		panel.DrawText(line);
		panel.DrawText("服务器: 1.12.233.203:27015 / 1.94.130.231:27015");
	}

	// 上一页/返回（第 7 项）
	if (page == 0)
	{
		if (pMe.iPanelType == PT_TOP10) DrawPrev(panel, true);
	}
	else DrawPrev(panel, false);

	// 下一页（第 8 项）：总览与中间详情页可用
	if (page < SRS_PANEL_PAGE_MAX) DrawNext(panel);

	// 第 9 项：退出，必须最后绘制
	DrawClose(panel, 9);

	panel.Send(pMe.id, HandlePanelSelected, MENU_TIME_FOREVER);
	delete panel;
}

void CloseSRSPanel(Player p)
{
	p.iPanelSRSType = SRS_TYPE_DB;
	p.iPanelPage[PG_PANEL] = 0;
	p.fPanelRefreshTime = 0.0;
	p.bPanel = false;
}

void SwitchSRSPanelType(Player p)
{
	if (p.iPanelType == PT_MVP && IsFakeClient(p.iPanelTarget))
		p.iPanelSRSType = p.iPanelSRSType == SRS_TYPE_MVP_BOT ? SRS_TYPE_DB_BOT : SRS_TYPE_MVP_BOT;
	else
		p.iPanelSRSType = p.iPanelSRSType == SRS_TYPE_MVP ? SRS_TYPE_DB : SRS_TYPE_MVP;
}

public int HandlePanelSelected(Menu menu, MenuAction action, int client, int selectedIndex)
{
	if (client < 1 || client > MaxClients) return 0;

	if (action == MenuAction_Select)
	{
		int page = g_players[client].iPanelPage[PG_PANEL];

		// 键 1：所有页都可用，切换本局/存档来源
		if (selectedIndex == 1)
		{
			SwitchSRSPanelType(g_players[client]);
			RedrawPanel(client);
			return 0;
		}

		// 固定键 9：退出面板（兼容 0/10）
		if (selectedIndex == 9 || selectedIndex == 10 || selectedIndex == 0)
		{
			CloseSRSPanel(g_players[client]);
			return 0;
		}

		if (page == 0)
		{
			// 总览页：2/3/4 点进详情子页
			if (selectedIndex >= 2 && selectedIndex <= 4)
			{
				g_players[client].iPanelPage[PG_PANEL] = selectedIndex - 1;
				RedrawPanel(client);
				return 0;
			}
			// 本人总览页：5=Top100，6=购买主菜单
			if (g_players[client].iPanelType == PT_ME && (selectedIndex == 5 || selectedIndex == 6))
			{
				CloseSRSPanel(g_players[client]);
				if (selectedIndex == 5) Cmd_Top100(client, 0);
				else OpenMainMenu(client);
				return 0;
			}
			// Top100 玩家面板：7=返回 Top100 列表
			if (g_players[client].iPanelType == PT_TOP10 && selectedIndex == 7)
			{
				g_players[client].iPanelTarget = 0;
				OpenTop100ListPanel(g_players[client]);
				return 0;
			}
		}
		else if (selectedIndex == 7)
		{
			// 详情子页：7=上一页
			g_players[client].iPanelPage[PG_PANEL] = page - 1;
			RedrawPanel(client);
			return 0;
		}

		// 8=下一页（所有页面通用），末页按错直接关闭面板
		if (selectedIndex == 8)
		{
			if (page < SRS_PANEL_PAGE_MAX)
			{
				g_players[client].iPanelPage[PG_PANEL] = page + 1;
				RedrawPanel(client);
			}
			else CloseSRSPanel(g_players[client]);
			return 0;
		}

		// 任何未定义/按错的按键：直接关闭面板，不再弹出
		CloseSRSPanel(g_players[client]);
	}
	else if (action == MenuAction_Cancel)
	{
		// 被自身重画打断时保持面板状态，其它取消（ESC/断线）才关闭
		if (selectedIndex != MenuCancel_Interrupted) CloseSRSPanel(g_players[client]);
	}
	return 0;
}

// 只重画面板，不改状态
void RedrawPanel(int client)
{
	if (!IsValidClientAndHuman(client)) return;

	if (g_players[client].iPanelType == PT_TOP10)
	{
		int target = g_players[client].iPanelTarget;
		if (target > 0 && target < sizeof(g_pTop100)) OpenTop100SRSPanel(g_players[client]);
		else OpenTop100ListPanel(g_players[client]);
		return;
	}
	OpenSRSPanel(g_players[client], g_players[client], g_iSRSs);
}

// ====================================================================================================
// 十五、商店系统（表驱动：物品 ID / 价格 / 实体名 / 显示名 / 首次免费）
// ====================================================================================================
static const int sShopId[] =
{
	ITEM_PISTOL, ITEM_MAGNUM, ITEM_SMG, ITEM_SMGSILENCED, ITEM_PUMPSHOTGUN1, ITEM_PUMPSHOTGUN2,
	ITEM_AUTOSHOTGUN1, ITEM_AUTOSHOTGUN2, ITEM_HUNTING1, ITEM_HUNTING2, ITEM_M16, ITEM_AK47, ITEM_SCAR,
	ITEM_AWP, ITEM_GL, ITEM_SCOUT, ITEM_M60,
	ITEM_ADRENALINE, ITEM_PAINPILLS, ITEM_FIRSTAIDKIT, ITEM_GASCAN, ITEM_DEFIBRILLATOR
};
static const float sShopCost[] =
{
	0.0, 50.0, 50.0, 50.0, 50.0, 50.0,
	200.0, 200.0, 200.0, 200.0, 200.0, 200.0, 200.0,
	500.0, 500.0, 300.0, 500.0,
	300.0, 400.0, 500.0, 200.0, 500.0
};
static const char sShopWeapon[][] =
{
	"ammo", "pistol_magnum", "smg", "smg_silenced", "pumpshotgun", "shotgun_chrome",
	"autoshotgun", "shotgun_spas", "hunting_rifle", "sniper_military", "rifle", "rifle_ak47", "rifle_desert",
	"sniper_awp", "grenade_launcher", "sniper_scout", "rifle_m60",
	"adrenaline", "pain_pills", "first_aid_kit", "gascan", "defibrillator"
};
static const char sShopLabel[][] =
{
	"子弹堆", "马格南手枪", "UZI冲锋枪", "SMG冲锋枪", "一代单发霰弹枪", "二代单发霰弹枪",
	"一代连发霰弹枪", "二代连发霰弹枪", "一代狙击枪", "二代狙击枪", "M16步枪", "AK47步枪", "SCAR步枪",
	"AWP狙击枪", "榴弹发射器", "鸟狙", "M60",
	"肾上腺素", "止痛药", "医疗包", "油桶", "电击器"
};
// 四把入门枪每回合首次购买免费（共用一次免费机会）
static const bool sShopFreeFirst[] =
{
	false, false, true, true, true, true,
	false, false, false, false, false, false, false,
	false, false, false, false,
	false, false, false, false, false
};

stock int FindShopItem(int itemId)
{
	for (int i = 0; i < sizeof(sShopId); i++)
		if (sShopId[i] == itemId) return i;
	return -1;
}

// 商店菜单分页状态（每页 5 件商品，按分类过滤）
int g_iShopPage[MAXPLAYERS + 1];
int g_iShopType[MAXPLAYERS + 1];

stock int GetShopItemCount(int type)
{
	int count = 0;
	for (int i = 0; i < sizeof(sShopId); i++)
	{
		bool isProp = sShopId[i] >= 50;
		if ((type == ARMS && isProp) || (type == PROPS && !isProp)) continue;
		count++;
	}
	return count;
}

// 返回该分类第 slot 个商品在 sShopId 表中的下标，越界返回 -1
stock int GetShopItemIndexAt(int type, int slot)
{
	int count = 0;
	for (int i = 0; i < sizeof(sShopId); i++)
	{
		bool isProp = sShopId[i] >= 50;
		if ((type == ARMS && isProp) || (type == PROPS && !isProp)) continue;
		if (count == slot) return i;
		count++;
	}
	return -1;
}

// ====================================================================================================
// 购买主菜单 / 出门近战 / 商店子菜单
// 全部使用现代 Menu：每个选项都带说明；选择后按 info 字段分发，避免依赖菜单位置
// ====================================================================================================
stock void GetMeleeChoiceName(int choice, char[] buffer, int size)
{
	switch (choice)
	{
		case 1: strcopy(buffer, size, "砍刀");
		case 2: strcopy(buffer, size, "斧头");
		case 3: strcopy(buffer, size, "小刀");
		case 4: strcopy(buffer, size, "武士刀");
		case 5: strcopy(buffer, size, "马格南");
		default: strcopy(buffer, size, "不自动发放");
	}
}

// 购买主菜单（Panel）：关闭项直接硬编码中文“退出”，不依赖 SourceMod 内置 Exit 翻译
void OpenMainMenu(int client)
{
	if (!IsValidClientAndHuman(client)) return;
	EnsureExitKeyBound(client);

	char melee[32], line[160];
	GetMeleeChoiceName(g_players[client].bAutoOpen, melee, sizeof(melee));
	g_iShopPage[client] = 0;

	Panel panel = new Panel();
	panel.SetKeys(1023);
	Format(line, sizeof(line), "购买主菜单 | B数: %.0f | 排名: #%d",
		g_players[client].fScore[SRS_TYPE_DB], g_players[client].rank[SRS_TYPE_DB]);
	panel.SetTitle(line);

	// 所有选项按 1→5 递增绘制，最后绘制 0（第 10 键）退出
	panel.CurrentKey = 1;
	panel.DrawItem("枪械商店 — 购买枪械（17 件，50~500 B数）");
	panel.CurrentKey = 2;
	panel.DrawItem("补给商店 — 购买补给（5 件，200~500 B数）");
	panel.CurrentKey = 3;
	Format(line, sizeof(line), "出门近战设置 — 当前：%s（离开安全区自动发放）", melee);
	panel.DrawItem(line);
	panel.CurrentKey = 4;
	Format(line, sizeof(line), "我的排行数据 — 当前 #%d（%.0f 分，查看全部统计）",
		g_players[client].rank[SRS_TYPE_DB], g_players[client].fScore[SRS_TYPE_DB]);
	panel.DrawItem(line);
	panel.CurrentKey = 5;
	panel.DrawItem("Top100 排行榜 — 查看服务器前 100 名");
	DrawClose(panel, 9);

	panel.Send(client, Handler_MainMenu, MENU_TIME_FOREVER);
	delete panel;
}

public int Handler_MainMenu(Menu menu, MenuAction action, int client, int key)
{
	if (action == MenuAction_Select)
	{
		if (!IsValidClientAndHuman(client)) return 0;
		switch (key)
		{
			case 1: ShowTypeMenu(client, ARMS);
			case 2: ShowTypeMenu(client, PROPS);
			case 3: OpenMeleeMenu(client);
			case 4: Cmd_SRS(client, 0);
			case 5: Cmd_Top100(client, 0);
		}
	}
	return 0;
}

// 出门近战设置（Panel）：1~6 为 0~5 选项，8 返回主菜单，9 退出
void OpenMeleeMenu(int client)
{
	if (!IsValidClientAndHuman(client)) return;
	EnsureExitKeyBound(client);

	char melee[32], text[128];
	GetMeleeChoiceName(g_players[client].bAutoOpen, melee, sizeof(melee));

	Panel panel = new Panel();
	panel.SetKeys(1023);
	Format(text, sizeof(text), "出门近战设置 | 当前: %s", melee);
	panel.SetTitle(text);

	for (int i = 0; i <= 5; i++)
	{
		GetMeleeChoiceName(i, melee, sizeof(melee));
		Format(text, sizeof(text), "%s%s", i == g_players[client].bAutoOpen ? "【当前】" : "", melee);
		panel.CurrentKey = 1 + i;
		panel.DrawItem(text);
	}
	panel.CurrentKey = 8;
	panel.DrawItem("返回购买主菜单");
	DrawClose(panel, 9);

	panel.Send(client, Handler_MeleeMenu, MENU_TIME_FOREVER);
	delete panel;
}

public int Handler_MeleeMenu(Menu menu, MenuAction action, int client, int key)
{
	if (action == MenuAction_Select)
	{
		if (!IsValidClientAndHuman(client)) return 0;
		if (key == 8)
		{
			OpenMainMenu(client);
			return 0;
		}
		if (key < 1 || key > 6) return 0;

		int choice = key - 1;
		g_players[client].bAutoOpen = choice;
		QueueSave(client);   // 立刻入存档队列，不等下个存档点，避免换服后设置丢失
		char melee[32];
		GetMeleeChoiceName(choice, melee, sizeof(melee));
		PrintToChat(client, "\x04[SRS]\x01 出门近战已设置为：%s", melee);
		OpenMeleeMenu(client);
	}
	return 0;
}

// 出门后自动发放所选近战/武器
public Action L4D_OnFirstSurvivorLeftSafeArea()
{
	for (int i = 1; i <= MaxClients; i++)
		if (IsSurvivor(i)) CreateTimer(0.5, Timer_AutoGive, i, TIMER_FLAG_NO_MAPCHANGE);
	return Plugin_Continue;
}

public Action Timer_AutoGive(Handle timer, int client)
{
	if (!IsValidClientAndHuman(client)) return Plugin_Stop;
	switch (g_players[client].bAutoOpen)
	{
		case 1: BypassAndExecuteCommand(client, "give", "machete");
		case 2: BypassAndExecuteCommand(client, "give", "fireaxe");
		case 3: BypassAndExecuteCommand(client, "give", "knife");
		case 4: BypassAndExecuteCommand(client, "give", "katana");
		case 5: BypassAndExecuteCommand(client, "give", "pistol_magnum");
	}
	return Plugin_Stop;
}

// 商店列表（Panel 手动分页）：1~5=当前页 5 件商品，6=返回，7=上一页，8=下一页，9=退出
void ShowTypeMenu(int client, int type)
{
	if (!IsValidClientAndHuman(client)) return;
	EnsureExitKeyBound(client);

	g_iShopType[client] = type;

	int count = GetShopItemCount(type);
	int lastPage = count > 0 ? (count - 1) / 5 : 0;
	if (g_iShopPage[client] < 0) g_iShopPage[client] = 0;
	if (g_iShopPage[client] > lastPage) g_iShopPage[client] = lastPage;
	int page = g_iShopPage[client];

	char text[160], title[200];
	Panel panel = new Panel();
	panel.SetKeys(1023);
	Format(title, sizeof(title), "%s | B数: %.0f | 本回合首次免费枪: %s | 第 %d/%d 页",
		type == ARMS ? "枪械商店" : "补给商店",
		g_players[client].fScore[SRS_TYPE_DB],
		BuyCount[client] == 0 ? "可用" : "已用",
		page + 1, lastPage + 1);
	panel.SetTitle(title);

	// 按按键递增顺序绘制：1~5=当前页 5 件商品
	for (int slot = 0; slot < 5; slot++)
	{
		int idx = GetShopItemIndexAt(type, page * 5 + slot);
		if (idx == -1) break;

		if (sShopId[idx] == ITEM_PISTOL)
			Format(text, sizeof(text), "%s — 免费补给", sShopLabel[idx]);
		else
		{
			float cost = (sShopFreeFirst[idx] && BuyCount[client] == 0) ? 0.0 : sShopCost[idx];
			if (sShopFreeFirst[idx] && BuyCount[client] == 0)
				Format(text, sizeof(text), "%s — 0 B数（本回合首次免费）", sShopLabel[idx]);
			else
				Format(text, sizeof(text), "%s — %.0f B数", sShopLabel[idx], cost);
		}
		panel.CurrentKey = 1 + slot;
		panel.DrawItem(text);
	}

	panel.CurrentKey = 6;
	panel.DrawItem("返回购买主菜单");

	panel.CurrentKey = 7;
	if (page > 0) panel.DrawItem("上一页");
	else panel.DrawItem("上一页（已首页）", ITEMDRAW_DISABLED);

	panel.CurrentKey = 8;
	if (page < lastPage) panel.DrawItem("下一页");
	else panel.DrawItem("下一页（已末页）", ITEMDRAW_DISABLED);

	// 最后绘制第 9 键：退出
	DrawClose(panel, 9);

	panel.Send(client, CharArmsMenu, MENU_TIME_FOREVER);
	delete panel;
}

public int CharArmsMenu(Menu menu, MenuAction action, int client, int key)
{
	if (action == MenuAction_Select)
	{
		if (!IsValidClientAndHuman(client)) return 0;

		if (key == 6)
		{
			OpenMainMenu(client);
			return 0;
		}
		if (key == 7)
		{
			if (g_iShopPage[client] > 0)
			{
				g_iShopPage[client]--;
				ShowTypeMenu(client, g_iShopType[client]);
			}
			return 0;
		}
		if (key == 8)
		{
			int count = GetShopItemCount(g_iShopType[client]);
			int lastPage = count > 0 ? (count - 1) / 5 : 0;
			if (g_iShopPage[client] < lastPage)
			{
				g_iShopPage[client]++;
				ShowTypeMenu(client, g_iShopType[client]);
			}
			return 0;
		}
		if (key < 1 || key > 5) return 0;

		int idx = GetShopItemIndexAt(g_iShopType[client], g_iShopPage[client] * 5 + (key - 1));
		if (idx == -1) return 0;

		if (!IsSurvivor(client))
		{
			PrintToChat(client, "\x03[SRS]\x01 只有幸存者可以购买物品。");
			return 0;
		}

		int type = sShopId[idx] >= 50 ? PROPS : ARMS;

		// 子弹堆免费补给，不扣分也不全服喊话
		if (sShopId[idx] == ITEM_PISTOL)
		{
			BypassAndExecuteCommand(client, "give", "ammo");
			ShowTypeMenu(client, type);
			return 0;
		}

		// 首次免费机会
		if (sShopFreeFirst[idx] && BuyCount[client] == 0)
		{
			BypassAndExecuteCommand(client, "give", sShopWeapon[idx]);
			BuyCount[client]++;
			PrintToChat(client, "\x04[SRS]\x01 本回合首次免费获得：%s", sShopLabel[idx]);
			ShowTypeMenu(client, type);
			return 0;
		}

		float cost = sShopCost[idx];
		float score = g_players[client].fScore[SRS_TYPE_DB];
		if (score < cost)
		{
			PrintToChat(client, "\x03[SRS]\x01 B数不足：当前 %.0f，需要 %.0f。", score, cost);
			ShowTypeMenu(client, type);
			return 0;
		}
		BypassAndExecuteCommand(client, "give", sShopWeapon[idx]);
		g_players[client].fScore[SRS_TYPE_DB] -= cost;
		PrintToChatAll("\x04%N\x03花了%.0f点B数购买了%s", client, cost, sShopLabel[idx]);
		ShowTypeMenu(client, type);
	}
	return 0;
}

// 绕过 FCVAR_CHEAT 以玩家身份执行 give 等命令
stock void BypassAndExecuteCommand(int client, const char[] command, const char[] arg)
{
	if (!IsValidClient(client)) return;
	int flags = GetCommandFlags(command);
	SetCommandFlags(command, flags & ~FCVAR_CHEAT);
	FakeClientCommand(client, "%s %s", command, arg);
	SetCommandFlags(command, flags);
}