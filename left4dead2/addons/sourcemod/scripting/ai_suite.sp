/**
 * l4d2_si_ai_suite.sp —— 统一特感 AI 插件主入口
 *
 * 原 6 个独立插件合并为一个插件（单 translation unit，按文件拆分模块）：
 *   - ai_tank_new.sp      -> ai_suite/tank_ai.sp     Tank 基础 AI（目标选择 / 连跳 / 绕树 / 投石判定）
 *                            ai_suite/tank_throw.sp  Tank 跳砖与投石动作（原 modules/AI_Tank.sp）
 *                            ai_suite/tank_rock.sp   Tank 投石弹道瞄准（原 AI_HardSI_new.sp 内）
 *   - AI_HardSI_new.sp    -> ai_suite/hardsi.sp      通用特感增强（集火 / 被推冷却 / 起身无敌强控补正）
 *                            + Hunter/Jockey 的 Left4DHooks 控制回调
 *   - AI_Hunter modules   -> ai_suite/hunter.sp      Hunter（原 modules/AI_Hunter2.sp + modules/AI_Hunter.sp）
 *   - modules/AI_Jockey   -> ai_suite/jockey.sp      Jockey
 *   - ai_boomer_new.sp    -> ai_suite/boomer.sp      Boomer
 *   - ai_spitter_new.sp   -> ai_suite/spitter.sp     Spitter
 *   - ai_smoker3.sp       -> ai_suite/smoker.sp      Smoker
 *   - ai_charger3.sp      -> ai_suite/charger.sp     Charger
 *   - stocks_smoker.sp    -> 拆解：通用函数并入 ai_suite/core.sp，Smoker 专用过滤器留在 smoker.sp
 *
 * 公共层 core.sp：常量 / 枚举 / 特感类判定 / 延迟与状态槽 / 连跳与瞄准工具 / 共享 SDKCall 句柄。
 *
 * 本文件只做三件事：
 *   1. 统一 include 与插件元信息；
 *   2. 统一生命周期（OnPluginStart / OnAllPluginsLoaded / OnConfigsExecuted / OnMapStart /
 *      OnMapEnd / OnPluginEnd / OnClientDisconnect），逐个转发给各模块的 Xxx_ 函数；
 *   3. 统一挂了多份的引擎回调（事件、OnPlayerRunCmd、OnActionCreated 及 Tank 的 L4D2_OnChooseVictim），
 *      按特感职业分发并合并返回值；非 Tank 特感目标由内置 target.sp 精简选择器（原 l4d_target_override）选择。
 *
 * ConVar 说明：
 *   - 只保留 0/1 开关型 ConVar（名称、默认值与原插件一致），旧 cfg 中的开关配置继续生效；
 *   - 原数值 / 模式 / 日志类 ConVar 已移除，其默认值硬编码为各模块内的 #define 常量（详见 README）；
 *   - 旧 cfg 中若仍写有已移除的数值类 ConVar，SourceMod 会提示 Unknown command，删掉对应行即可。
 *
 * 兼容性：
 *   - 独立插件中不会冲突的 Left4DHooks forward（如 L4D_TankRock_OnRelease_Post、L4D_OnVomitedUpon、
 *     L4D_OnShovedBySurvivor 等）仍以 public 函数形式留在各模块，由 SourceMod 直接回调。
 */

#pragma semicolon 1
#pragma newdecls required

// ---- 基础库 ----
#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <dhooks>
#include <left4dhooks>
#include <colors>
#include <treeutil>
#include <logger2>
#include <actions>
#include <vector_show>

// ---- 模块（顺序：公共层 -> 通用层 -> 各特感）----
#include "ai_suite/core.sp"
#include "ai_suite/hardsi.sp"
#include "ai_suite/target.sp"
#include "ai_suite/hunter.sp"
#include "ai_suite/jockey.sp"
#include "ai_suite/tank_ai.sp"
#include "ai_suite/tank_throw.sp"
#include "ai_suite/tank_rock.sp"
#include "ai_suite/boomer.sp"
#include "ai_suite/spitter.sp"
#include "ai_suite/smoker.sp"
#include "ai_suite/charger.sp"

public Plugin myinfo =
{
	name = "L4D2 SI AI Suite",
	author = "夜羽真白 (merged by l4d2_si_ai_suite)",
	description = "统一特感 AI：Tank / Hunter / Jockey / Boomer / Smoker / Spitter / Charger + HardSI 通用增强",
	version = "1.0.0",
	url = "https://steamcommunity.com/id/saku_ra/"
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	if (GetEngineVersion() != Engine_Left4Dead2)
	{
		strcopy(error, err_max, "Plugin only supports Left 4 Dead 2.");
		return APLRes_SilentFailure;
	}

	// 兼容外部插件（如 aimbot）：与旧 l4d_target_override 同名，读取内置 target.sp 当前选定目标
	CreateNative("L4D_TargetOverride_GetVictim", Native_TargetGetVictim);

	g_bLateLoad = late;
	return APLRes_Success;
}

// =========================================================================
// 生命周期
// =========================================================================
public void OnPluginStart()
{
	// Ticket: 各模块初始化自己的 ConVar / Hook / 状态
	TankAI_OnPluginStart();
	TankThrow_OnPluginStart();
	TankRock_OnPluginStart();
	Hunter_OnPluginStart();
	Jockey_OnPluginStart();
	Boomer_OnPluginStart();
	Spitter_OnPluginStart();
	Smoker_OnPluginStart();
	Charger_OnPluginStart();

	// Ticket: 统一事件挂载（原来由各插件自行 HookEvent）
	HookEvent("round_start", Event_RoundStart);
	HookEvent("player_spawn", Event_PlayerSpawn_Pre, EventHookMode_Pre);
	HookEvent("player_spawn", Event_PlayerSpawn_Post);
	HookEvent("tank_spawn", Event_TankSpawn);
	HookEvent("player_death", Event_PlayerDeath);
	HookEvent("player_shoved", Event_PlayerShoved);
	HookEvent("player_now_it", Event_PlayerNowIt);
	HookEvent("ability_use", Event_AbilityUse);
}

public void OnAllPluginsLoaded()
{
	// 统一加载唯一的 gamedata（gamedata/ai_suite.txt），之后 Smoker / Charger / 目标选择共用 g_hSuiteGameData
	Core_LoadGameData();
	Target_OnAllPluginsLoaded();
	Smoker_OnAllPluginsLoaded();
	Charger_OnAllPluginsLoaded();
}

public void OnConfigsExecuted()
{
	Smoker_OnConfigsExecuted();
	Charger_OnConfigsExecuted();
}

public void OnMapStart()
{
	Target_OnMapStart();
	Charger_OnMapStart();
}

public void OnMapEnd()
{
	HardSI_OnMapEnd();
	Target_OnMapEnd();
	Charger_OnMapEnd();
}

public void OnPluginEnd()
{
	Target_OnPluginEnd();
	TankAI_OnPluginEnd();
	TankThrow_OnPluginEnd();
	Boomer_OnPluginEnd();
	Jockey_OnPluginEnd();
	HardSI_OnPluginEnd();
	Smoker_OnPluginEnd();
	Charger_OnPluginEnd();

	// 共享句柄由主入口统一释放（Smoker / Charger 各模块只释放自己的句柄）
	delete g_hSdkGetRunTopSpeed;
	delete g_hSuiteGameData;
}

public void OnClientDisconnect(int client)
{
	Target_OnClientDisconnect(client);
	Boomer_OnClientDisconnect(client);
	Spitter_OnClientDisconnect(client);
}

// =========================================================================
// 引擎事件分发
// =========================================================================
public Action Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	HardSI_OnEventRoundStart();
	Target_OnEventRoundStart();
	Boomer_OnEventRoundStart();
	Spitter_OnEventRoundStart();
	return Plugin_Continue;
}

// player_spawn Pre：Charger 原插件以 Pre 模式挂载，需要先于其它模块重置状态
public Action Event_PlayerSpawn_Pre(Event event, const char[] name, bool dontBroadcast)
{
	Charger_OnEventPlayerSpawn(event);
	return Plugin_Continue;
}

public Action Event_PlayerSpawn_Post(Event event, const char[] name, bool dontBroadcast)
{
	HardSI_OnEventPlayerSpawn(event);
	TankAI_OnEventPlayerSpawn(event);
	Target_OnEventPlayerSpawn(event);
	Boomer_OnEventPlayerSpawn(event);
	Spitter_OnEventPlayerSpawn(event);
	Smoker_OnEventPlayerSpawn(event);
	return Plugin_Continue;
}

public Action Event_TankSpawn(Event event, const char[] name, bool dontBroadcast)
{
	TankThrow_OnEventTankSpawn(event);
	return Plugin_Continue;
}

public Action Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	TankAI_OnEventPlayerDeath(event);
	Target_OnEventPlayerDeath(event);
	return Plugin_Continue;
}

public Action Event_PlayerShoved(Event event, const char[] name, bool dontBroadcast)
{
	Boomer_OnEventPlayerShoved(event);
	return Plugin_Continue;
}

public Action Event_PlayerNowIt(Event event, const char[] name, bool dontBroadcast)
{
	Boomer_OnEventPlayerNowIt(event);
	return Plugin_Continue;
}

public Action Event_AbilityUse(Event event, const char[] name, bool dontBroadcast)
{
	HardSI_OnEventAbilityUse(event);
	Spitter_OnEventAbilityUse(event);
	return Plugin_Continue;
}

// =========================================================================
// 每帧输入分发（原 6 个插件各自的 OnPlayerRunCmd 合并到一处）
//
// 返回值合并约定：任一子模块返回 >= Plugin_Changed，最终就返回 Plugin_Changed，
// 保证 buttons / vel / angles 的修改全部生效。
// =========================================================================
public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon)
{
	if (!IsBotInfected(client) || !IsPlayerAlive(client))
		return Plugin_Continue;

	int class = GetInfectedClass(client);
	bool bPinning = IsPinningASurvivorClass(client, class);

	// 被推开后的冷却期内禁止起手（只有 Hunter / Jockey 会进入该冷却）
	if (!bPinning && (class == L4D2Infected_Hunter || class == L4D2Infected_Jockey)
		&& IsShoveControlCooldownActive(client))
	{
		buttons &= ~IN_ATTACK;
		return Plugin_Changed;
	}

	Action result = Plugin_Continue;

	if (!bPinning)
	{
		switch (class)
		{
			case L4D2Infected_Hunter:
			{
				if (Hunter_OnPlayerRunCmd2(client, buttons, impulse, weapon) >= Plugin_Changed)
					result = Plugin_Changed;
				if (Hunter_OnPlayerRunCmd(client, buttons, impulse, vel, angles, weapon) >= Plugin_Changed)
					result = Plugin_Changed;
			}
			case L4D2Infected_Jockey:
			{
				if (Jockey_OnPlayerRunCmd(client, buttons, impulse, angles, weapon) >= Plugin_Changed)
					result = Plugin_Changed;
			}
		}
	}

	// ---- 各特感模块自己的每帧逻辑 ----
	switch (class)
	{
		case L4D2Infected_Tank:
		{
			if (TankThrow_OnPlayerRunCmd(client, buttons) >= Plugin_Changed)
				result = Plugin_Changed;
			if (TankAI_OnPlayerRunCmd(client, buttons, impulse) >= Plugin_Changed)
				result = Plugin_Changed;
		}
		case L4D2Infected_Boomer:
		{
			if (Boomer_OnPlayerRunCmd(client, buttons, impulse, vel, angles) >= Plugin_Changed)
				result = Plugin_Changed;
		}
		case L4D2Infected_Spitter:
		{
			if (Spitter_OnPlayerRunCmd(client, buttons, impulse, vel, angles) >= Plugin_Changed)
				result = Plugin_Changed;
		}
		case L4D2Infected_Smoker:
		{
			if (Smoker_OnPlayerRunCmd(client, buttons, impulse, vel, angles) >= Plugin_Changed)
				result = Plugin_Changed;
		}
		case L4D2Infected_Charger:
		{
			if (Charger_OnPlayerRunCmd(client, buttons, impulse, vel, angles) >= Plugin_Changed)
				result = Plugin_Changed;
		}
	}

	return result;
}

// =========================================================================
// Left4DHooks：仅保留 Tank 原有目标选择；其他特感目标由 target.sp 的
// BossZombiePlayerBot::ChooseVictim detour（原 l4d_target_override 精简版）负责
// =========================================================================
public Action L4D2_OnChooseVictim(int client, int &curTarget)
{
	if (!IsValidInfected(client))
		return Plugin_Continue;

	if (GetInfectedClass(client) == L4D2Infected_Tank)
		return TankAI_OnChooseVictim(client, curTarget);

	return Plugin_Continue;
}

// =========================================================================
// actions.ext：行为树行为创建回调（Smoker / Charger 行为拦截）
// =========================================================================
public void OnActionCreated(BehaviorAction action, int actor, const char[] name)
{
	Boomer_OnActionCreated(action, actor, name);
	Spitter_OnActionCreated(action, actor, name);
	Smoker_OnActionCreated(action, actor, name);
	Charger_OnActionCreated(action, actor, name);
}

public void OnActionDestroyed(BehaviorAction action, int actor, const char[] name)
{
	Smoker_OnActionDestroyed(action, actor, name);
}