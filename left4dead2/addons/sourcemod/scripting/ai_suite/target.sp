/**
 * target.sp —— 内建精简版目标选择（原 l4d_target_override 精简并入）
 *
 * 负责：非 Tank 特感（Smoker / Boomer / Hunter / Spitter / Jockey / Charger）的
 * BossZombiePlayerBot::ChooseVictim 目标覆盖；Tank 的绕树 / 目标选择仍归 tank_ai.sp
 * （TankAI_OnChooseVictim，经 Left4DHooks L4D2_OnChooseVictim），本模块对 Tank 直接放行。
 *
 * 保留的能力（与原 l4d_target_override 行为一致的精简部分）：
 *   - type 1：GetClientsInRange(eyePos, RangeType_Visibility) PVS 潜在可见候选，按
 *     眼位→生还者原点平方距离升序（不做真实视线射线遮挡判定，隔墙也可能被选中）；
 *   - data/l4d_target_override.cfg 里每个特感的 order / pinned / incap / wait：
 *       order : 1=普通站立(含被喷) 2=同 1、3=倒地(!挂边)、4=被控、5=挂边、7=起身中
 *               （3 之后的 6=被喷特感等旧语义精简版不支持，遇到直接跳过）
 *       pinned: 掩码 1=Smoker 2=Hunter 4=Jockey 8=Charger，被这些控制中的生还者不选；
 *               若全部存活生还者都在掩码内，则目标设为特感自己（避免攻击被控者）
 *       incap : 0=不选倒地、1=允许、2=仅被喷的倒地、3=全员倒地时才选最近
 *       wait  : 切换目标后的锁定时长（期间旧目标仍然满足 order 就沿用）
 *   - 已经控制住生还者的特感（舌 / 扑 / 骑 / 搬运 / 锤击）直接放行游戏原逻辑，不再选目标；
 *   - 注册 native L4D_TargetOverride_GetVictim（与旧插件同名，供 aimbot 等外部插件兼容读取）。
 *
 * 依赖：gamedata/ai_suite.txt 中的 BossZombiePlayerBot::ChooseVictim
 *       Functions + Signatures（已并入统一 gamedata）；data/l4d_target_override.cfg。
 * 丢弃：type 2/3、voms、last attacker、targeted/range/dist/safe/avoidgetup/minigun/bombed、
 *       L4D_TargetOverride_GetValue/GetOption/SetOption、L4D_OnTargetOverride forward、
 *       TankAttack::Update 补丁（Tank 归 ai_suite）。
 */

#define TARGET_MAX_ORDERS		18
#define TARGET_CONFIG_DATA		"l4d_target_override.cfg"
#define SIG_TARGET_CHOOSE_VICTIM	"BossZombiePlayerBot::ChooseVictim"

// 配置 / 状态数组下标（与 m_zombieClass 的 1~6 对应，Tank 不在其中）
enum
{
	TargetClass_Smoker = 0,
	TargetClass_Boomer,
	TargetClass_Hunter,
	TargetClass_Spitter,
	TargetClass_Jockey,
	TargetClass_Charger,
	TargetClass_Count
};

// 每职业配置（data/l4d_target_override.cfg）
int   g_iTargetOrder[TargetClass_Count][TARGET_MAX_ORDERS];
int   g_iTargetPinned[TargetClass_Count];	// 被控掩码：1=Smoker 2=Hunter 4=Jockey 8=Charger
int   g_iTargetIncap[TargetClass_Count];	// 0=不打倒地 1=允许 2=仅被喷 3=全员倒地才打
float g_fTargetWait[TargetClass_Count];		// 切换目标后的锁定时间

// 每特感的选目标状态
int   g_iTargetVictim[MAXPLAYERS + 1];		// 当前选中的目标（0=无；全员被屏蔽时为自身占位）
int   g_iTargetOrderLast[MAXPLAYERS + 1];	// 当前目标对应的 order
float g_fTargetSwitch[MAXPLAYERS + 1];		// 在此之前不切换目标

Handle g_hTargetChooseVictim;

// =========================================================================
// 生命周期（由主入口转发）
// =========================================================================

void Target_OnAllPluginsLoaded()
{
	Target_LoadConfig();

	// 统一 gamedata（g_hSuiteGameData）由主入口 Core_LoadGameData() 在之前加载
	g_hTargetChooseVictim = DHookCreateFromConf(g_hSuiteGameData, SIG_TARGET_CHOOSE_VICTIM);
	if (!g_hTargetChooseVictim)
		SetFailState("Failed to create detour for signature: %s in gamedata file: %s.", SIG_TARGET_CHOOSE_VICTIM, GAMEDATA);

	if (!DHookEnableDetour(g_hTargetChooseVictim, false, Target_ChooseVictim))
		SetFailState("Failed to enable detour for signature: %s in gamedata file: %s.", SIG_TARGET_CHOOSE_VICTIM, GAMEDATA);
}

void Target_OnMapStart()
{
	Target_LoadConfig();
	Target_ResetAll();
}

void Target_OnMapEnd()
{
	Target_ResetAll();
}

void Target_OnPluginEnd()
{
	// g_hSuiteGameData 由主入口 OnPluginEnd 统一释放
	delete g_hTargetChooseVictim;
}

void Target_OnEventRoundStart()
{
	Target_ResetAll();
}

void Target_OnEventPlayerDeath(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client <= 0 || client > MaxClients)
		return;

	Target_ResetClient(client);

	// 死亡玩家不再作为其它特感的旧目标
	for (int i = 1; i <= MaxClients; i++)
	{
		if (g_iTargetVictim[i] == client)
			g_iTargetVictim[i] = 0;
	}
}

void Target_OnEventPlayerSpawn(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client <= 0 || client > MaxClients)
		return;

	// 与原 l4d_target_override 的 Event_PlayerSpawn 一致：重生 / 新刷出的特感清空自己的选目标缓存
	Target_ResetClient(client);
}

void Target_OnClientDisconnect(int client)
{
	Target_ResetClient(client);

	for (int i = 1; i <= MaxClients; i++)
	{
		if (g_iTargetVictim[i] == client)
			g_iTargetVictim[i] = 0;
	}
}

void Target_ResetAll()
{
	for (int i = 0; i <= MaxClients; i++)
		Target_ResetClient(i);
}

void Target_ResetClient(int client)
{
	if (client < 0 || client > MaxClients)
		return;

	g_iTargetVictim[client] = 0;
	g_iTargetOrderLast[client] = 0;
	g_fTargetSwitch[client] = 0.0;
}

// =========================================================================
// 对外读取（core.GetSITarget / native L4D_TargetOverride_GetVictim）
// =========================================================================

int Target_GetVictim(int client)
{
	if (client < 1 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client))
		return 0;

	int victim = g_iTargetVictim[client];
	if (victim < 1 || victim > MaxClients || victim == client || !IsClientInGame(victim) || !IsPlayerAlive(victim) || GetClientTeam(victim) != 2)
		return 0;

	return victim;
}

int Native_TargetGetVictim(Handle plugin, int numParams)
{
	return Target_GetVictim(GetNativeCell(1));
}

// =========================================================================
// 配置加载：data/l4d_target_override.cfg（KeyValues 根 "target_patch"）
// =========================================================================

void Target_LoadConfig()
{
	char sPath[PLATFORM_MAX_PATH];
	BuildPath(Path_SM, sPath, sizeof(sPath), "data/%s", TARGET_CONFIG_DATA);

	if (!FileExists(sPath))
	{
		LogError("[AI Suite] 目标选择配置不存在: %s（精简版目标选择不生效，沿用游戏原生目标）", sPath);
		return;
	}

	KeyValues hFile = new KeyValues("target_patch");
	if (!hFile.ImportFromFile(sPath))
	{
		delete hFile;
		LogError("[AI Suite] 目标选择配置解析失败: %s", sPath);
		return;
	}

	Target_LoadClassConfig(hFile, "smoker",  TargetClass_Smoker);
	Target_LoadClassConfig(hFile, "boomer",  TargetClass_Boomer);
	Target_LoadClassConfig(hFile, "hunter",  TargetClass_Hunter);
	Target_LoadClassConfig(hFile, "spitter", TargetClass_Spitter);
	Target_LoadClassConfig(hFile, "jockey",  TargetClass_Jockey);
	Target_LoadClassConfig(hFile, "charger", TargetClass_Charger);

	delete hFile;
}

void Target_LoadClassConfig(KeyValues hFile, const char[] key, int classIdx)
{
	for (int i = 0; i < TARGET_MAX_ORDERS; i++)
		g_iTargetOrder[classIdx][i] = 0;
	g_iTargetPinned[classIdx] = 0;
	g_iTargetIncap[classIdx] = 0;
	g_fTargetWait[classIdx] = 0.0;

	if (!hFile.JumpToKey(key))
		return;

	char sBuffer[96];
	hFile.GetString("order", sBuffer, sizeof(sBuffer), "");
	if (sBuffer[0])
	{
		char sOrders[TARGET_MAX_ORDERS][4];
		int count = ExplodeString(sBuffer, ",", sOrders, TARGET_MAX_ORDERS, sizeof(sOrders[]));
		for (int i = 0; i < count; i++)
			g_iTargetOrder[classIdx][i] = StringToInt(sOrders[i]);
	}

	g_iTargetPinned[classIdx] = hFile.GetNum("pinned");
	g_iTargetIncap[classIdx] = hFile.GetNum("incap");
	g_fTargetWait[classIdx] = hFile.GetFloat("wait");

	hFile.Rewind();
}

// =========================================================================
// DHook：BossZombiePlayerBot::ChooseVictim（pre-hook，返回新目标覆盖原生选择）
// =========================================================================

MRESReturn Target_ChooseVictim(int attacker, Handle hReturn)
{
	if (attacker < 1 || attacker > MaxClients || !IsClientInGame(attacker) || !IsPlayerAlive(attacker))
		return MRES_Ignored;

	// 已经控制住生还者（Smoker 舌头拉住 / Hunter 扑倒 / Jockey 骑乘 / Charger 搬运或锤击）不需要再选目标
	if (IsPinningSurvivor(attacker))
		return MRES_Ignored;

	int classIdx = Target_ClassIndex(GetEntProp(attacker, Prop_Send, "m_zombieClass"));
	if (classIdx == -1)
		return MRES_Ignored;	// Tank 等不归本模块，交给 tank_ai.sp

	int newVictim = 0;

	// ---------- 旧目标校验 与 wait 锁定期 ----------
	int lastVictim = g_iTargetVictim[attacker];
	if (lastVictim)
	{
		if (IsClientInGame(lastVictim) && IsPlayerAlive(lastVictim))
		{
			newVictim = Target_OrderTest(lastVictim, Target_TeamOf(lastVictim), g_iTargetOrderLast[attacker]);
		}

		if (newVictim && GetGameTime() <= g_fTargetSwitch[attacker])
		{
			DHookSetReturn(hReturn, newVictim);
			return MRES_Supercede;
		}

		newVictim = 0;
		g_iTargetOrderLast[attacker] = 0;
		g_iTargetVictim[attacker] = 0;
		g_fTargetSwitch[attacker] = 0.0;
	}

	// ---------- 候选：PVS 潜在可见（RangeType_Visibility，非真实视线射线） ----------
	float vPos[3];
	GetClientEyePosition(attacker, vPos);

	int targets[MAXPLAYERS + 1];
	int numClients = GetClientsInRange(vPos, RangeType_Visibility, targets, sizeof(targets));
	if (numClients == 0)
		return MRES_Ignored;

	// 过滤存活生还者并按平方距离升序
	int victims[MAXPLAYERS + 1];
	float dists[MAXPLAYERS + 1];
	int count = 0;
	float vTarg[3];

	for (int i = 0; i < numClients; i++)
	{
		int victim = targets[i];
		if (victim < 1 || victim > MaxClients || !IsClientInGame(victim) || !IsPlayerAlive(victim))
			continue;
		if (GetClientTeam(victim) != 2)
			continue;

		GetClientAbsOrigin(victim, vTarg);
		victims[count] = victim;
		dists[count] = GetVectorDistance(vPos, vTarg, true);
		count++;
	}

	if (count == 0)
		return MRES_Ignored;

	for (int i = 1; i < count; i++)
	{
		float fKeyDist = dists[i];
		int iKeyVictim = victims[i];
		int j = i - 1;
		while (j >= 0 && dists[j] > fKeyDist)
		{
			dists[j + 1] = dists[j];
			victims[j + 1] = victims[j];
			j--;
		}
		dists[j + 1] = fKeyDist;
		victims[j + 1] = iKeyVictim;
	}

	// ---------- incap=3（全员倒地才打） / pinned 全屏蔽判定 ----------
	int incapOption = g_iTargetIncap[classIdx];
	int pinnedMask = g_iTargetPinned[classIdx];

	bool allIncap = (incapOption == 3);
	bool allPinned = (pinnedMask != 0);

	if (allIncap || allPinned)
	{
		for (int i = 1; i <= MaxClients; i++)
		{
			if (!IsClientInGame(i) || !IsPlayerAlive(i) || GetClientTeam(i) != 2)
				continue;

			if (allIncap && !IsClientIncapped(i))
				allIncap = false;

			if (allPinned && !Target_IsPinnedByMask(i, pinnedMask))
				allPinned = false;
		}
	}

	// ---------- 按配置的 order 顺位选目标 ----------
	int order = 0;

	for (int o = 0; o < TARGET_MAX_ORDERS && !newVictim; o++)
	{
		order = g_iTargetOrder[classIdx][o];
		if (order == 0)
			continue;	// 与原插件一致：空位跳过，不中断后续 order 槽位

		for (int i = 0; i < count; i++)
		{
			int victim = victims[i];

			// 全员倒地（incap=3）：直接取最近的候选，不再做 incap / pinned 过滤（与原插件一致）
			if (allIncap)
			{
				newVictim = victim;
				break;
			}

			if (IsClientIncapped(victim))
			{
				if (incapOption == 0)
					continue;
				if (incapOption == 2 && !Target_IsVomited(victim))
					continue;
			}

			if (pinnedMask && Target_IsPinnedByMask(victim, pinnedMask))
				continue;

			newVictim = Target_OrderTest(victim, 2, order);
			if (newVictim)
				break;
		}
	}

	// 所有存活生还者都在被控掩码内：目标设为自己，避免继续攻击被控制的生还者
	if (allPinned)
		newVictim = attacker;

	// ---------- 记录新目标 ----------
	if (newVictim != g_iTargetVictim[attacker])
	{
		g_iTargetOrderLast[attacker] = order;
		g_iTargetVictim[attacker] = newVictim;
		g_fTargetSwitch[attacker] = GetGameTime() + g_fTargetWait[classIdx];
	}

	if (newVictim)
	{
		DHookSetReturn(hReturn, newVictim);
		return MRES_Supercede;
	}

	return MRES_Ignored;
}

// =========================================================================
// 内部工具
// =========================================================================

int Target_ClassIndex(int zombieClass)
{
	switch (zombieClass)
	{
		case L4D2Infected_Smoker:  return TargetClass_Smoker;
		case L4D2Infected_Boomer:  return TargetClass_Boomer;
		case L4D2Infected_Hunter:  return TargetClass_Hunter;
		case L4D2Infected_Spitter: return TargetClass_Spitter;
		case L4D2Infected_Jockey:  return TargetClass_Jockey;
		case L4D2Infected_Charger: return TargetClass_Charger;
	}
	return -1;
}

// 精简版只把 team 2 生还者当作可攻击目标（原 l4d_target_override_team 默认值 2）
int Target_TeamOf(int client)
{
	return GetClientTeam(client) == 2 ? 2 : 0;
}

// 原 order 语义：1/2=普通站立(含被喷) 3=倒地(!挂边) 4=被控 5=挂边 7=起身中
int Target_OrderTest(int victim, int team, int order)
{
	int newVictim = 0;

	switch (order)
	{
		case 1, 2:
		{
			if (team == 2 && !IsClientHanging(victim) && !IsClientIncapped(victim) && !Target_IsPinnedByMask(victim, 15))
				newVictim = victim;
		}
		case 3:
		{
			if (team == 2 && IsClientIncapped(victim) && !IsClientHanging(victim))
				newVictim = victim;
		}
		case 4:
		{
			if (team == 2 && Target_IsPinnedByMask(victim, 15))
				newVictim = victim;
		}
		case 5:
		{
			if (team == 2 && IsClientHanging(victim))
				newVictim = victim;
		}
		case 7:
		{
			if (team == 2 && IsSurvivorGettingUp(victim))
				newVictim = victim;
		}
	}

	return newVictim;
}

// pinned 掩码：1=Smoker 2=Hunter 4=Jockey 8=Charger
bool Target_IsPinnedByMask(int victim, int mask)
{
	if ((mask & 1) && GetEntPropEnt(victim, Prop_Send, "m_tongueOwner") > 0)
		return true;
	if ((mask & 2) && GetEntPropEnt(victim, Prop_Send, "m_pounceAttacker") > 0)
		return true;
	if ((mask & 4) && GetEntPropEnt(victim, Prop_Send, "m_jockeyAttacker") > 0)
		return true;
	if ((mask & 8) && (GetEntPropEnt(victim, Prop_Send, "m_carryAttacker") > 0
		|| GetEntPropEnt(victim, Prop_Send, "m_pummelAttacker") > 0
		|| L4D2_GetQueuedPummelAttacker(victim) > 0))
		return true;

	return false;
}

// 是否被 Boomer 胆汁喷到（与原插件 IsClientGetVomit 相同判断）
bool Target_IsVomited(int victim)
{
	return GetEntPropFloat(victim, Prop_Send, "m_itTimer", 1) > GetGameTime();
}
