/**
 * hardsi.sp —— 通用特感增强层（原 AI_HardSI_new.sp 主文件）
 *
 * 与具体特感无关、或同时服务多个特感的功能：
 *   1. KEEP SI AGGRESSIVE：生还者离开安全区后按间隔执行 nb_assault，保持特感进攻欲望
 *   2. 被推冷却：Hunter / Jockey 被生还者推开后短时间内不能再次控制
 *   3. 起身无敌强控补正：Hunter / Jockey 命中正在起身 / 起身无敌中的生还者时清无敌并强制建立控制
 *
 * 各特感专属逻辑：Tank 投石瞄准在 tank_rock.sp、Hunter/Jockey 的移动逻辑在各自模块。
 */

#define FORCE_PIN_RETRY_MAX 3
#define ASSAULT_REMINDER_INTERVAL 0.1	// 生还者离开安全区后 nb_assault 的触发间隔(秒)
#define SHOVE_CONTROL_COOLDOWN 1.5		// 被推后 Hunter / Jockey 禁止再次控制的时间(秒)

float g_fShoveControlCooldownEnd[MAXPLAYERS + 1];
float g_fPendingAbilityCooldown[MAXPLAYERS + 1];

// 起身无敌时强制控制（Hunter / Jockey）
int g_iForcePinGuard[MAXPLAYERS + 1];   // attacker -> victim：正在由 Force* 强制建立控制，放行本次 forward
int g_iForcePinPending[MAXPLAYERS + 1]; // attacker -> victim：本次命中已处理过起身无敌，等 Post 检查结果
int g_iForcePinVictim[MAXPLAYERS + 1];  // attacker -> victim：下一帧要强制控制的目标
int g_iForcePinRetry[MAXPLAYERS + 1];   // attacker：强制控制重试次数

Handle g_hAssaultTimer = null;

// =========================================================================
// 生命周期
// =========================================================================
void HardSI_StopAssaultTimer()
{
	if (g_hAssaultTimer != null)
	{
		delete g_hAssaultTimer;
		g_hAssaultTimer = null;
	}
}

void HardSI_OnPluginEnd()
{
	HardSI_StopAssaultTimer();
}

// =========================================================================
// KEEP SI AGGRESSIVE
// =========================================================================
void HardSI_OnEventRoundStart()
{
	HardSI_StopAssaultTimer();
}

void HardSI_OnMapEnd()
{
	// 换图时显式停掉重复计时器，避免句柄残留到下一张图/下次 OnPluginEnd 二次释放
	HardSI_StopAssaultTimer();
}

public Action L4D_OnFirstSurvivorLeftSafeArea()
{
	// 新回合开始：重置延迟/状态槽与强控记录
	InitStatus();
	for (int i = 0; i < MAXPLAYERS + 1; i++)
	{
		g_iForcePinGuard[i] = 0;
		g_iForcePinPending[i] = 0;
		g_iForcePinVictim[i] = 0;
		g_iForcePinRetry[i] = 0;
	}

	HardSI_StopAssaultTimer();
	g_hAssaultTimer = CreateTimer(ASSAULT_REMINDER_INTERVAL, Timer_ForceInfectedAssault, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
	return Plugin_Continue;
}

public Action Timer_ForceInfectedAssault(Handle timer)
{
	CheatCommand("nb_assault");
	return Plugin_Continue;
}

// =========================================================================
// 事件：刷出 / 使用技能
// =========================================================================
void HardSI_OnEventPlayerSpawn(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client <= 0 || client > MaxClients)
		return;

	g_fShoveControlCooldownEnd[client] = 0.0;
	g_fPendingAbilityCooldown[client] = 0.0;
	g_iForcePinGuard[client] = 0;
	g_iForcePinPending[client] = 0;
	g_iForcePinVictim[client] = 0;
	g_iForcePinRetry[client] = 0;
	if (IsAiHunter(client))
		g_bHasQueuedLunge[client] = false;
}

void HardSI_OnEventAbilityUse(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (IsAiHunter(client))
	{
		char sAbilityName[32];
		sAbilityName[0] = 0;
		event.GetString("ability", sAbilityName, sizeof(sAbilityName));
		if (strcmp(sAbilityName, "ability_lunge") == 0 && !IsShoveControlCooldownActive(client))
			Hunter_OnPounce(client);
	}
}

// =========================================================================
// 被推冷却（Hunter / Jockey）
// =========================================================================
bool IsShoveControlCooldownActive(int client)
{
	return GetGameTime() < g_fShoveControlCooldownEnd[client];
}

void StartShoveControlCooldown(int client)
{
	g_fShoveControlCooldownEnd[client] = GetGameTime() + SHOVE_CONTROL_COOLDOWN;
}

// =========================================================================
// 生还者瞄准跟踪（Jockey 判断目标是否在看自己等用）
// =========================================================================
bool IsTargetWatchingAttacker(int attacker, int offsetThreshold)
{
	bool isWatching = true;
	if (IsBotInfected(attacker) && IsPlayerAlive(attacker))
	{
		int target = GetSITarget(attacker);
		if (IsSurvivor(target) && IsPlayerAlive(target))
		{
			int aimOffset = RoundToNearest(GetPlayerAimOffset(target, attacker));
			isWatching = aimOffset <= offsetThreshold;
		}
	}
	return isWatching;
}

// 生还者 target 的视角方向与「target -> attacker」方向的水平夹角（度）
float GetPlayerAimOffset(int attacker, int target)
{
	if (!IsClientInGame(attacker) || !IsPlayerAlive(attacker))
		ThrowError("Client is not Alive.");
	if (!IsClientInGame(target) || !IsPlayerAlive(target))
		ThrowError("Target is not Alive.");

	float attackerPos[3], targetPos[3];
	float aimVector[3], directVector[3];

	GetClientEyeAngles(attacker, aimVector);
	aimVector[0] = aimVector[2] = 0.0;
	GetAngleVectors(aimVector, aimVector, NULL_VECTOR, NULL_VECTOR);
	NormalizeVector(aimVector, aimVector);

	GetClientAbsOrigin(target, targetPos);
	GetClientAbsOrigin(attacker, attackerPos);
	attackerPos[2] = targetPos[2] = 0.0;
	MakeVectorFromPoints(attackerPos, targetPos, directVector);
	NormalizeVector(directVector, directVector);

	return RadToDeg(ArcCosine(GetClampDot(aimVector, directVector)));
}

stock float GetClampDot(const float a[3], const float b[3])
{
	float dot = GetVectorDotProduct(a, b);
	if (dot > 1.0) dot = 1.0;
	else if (dot < -1.0) dot = -1.0;
	return dot;
}

// =========================================================================
// 技能冷却重置 / 被抢控后的原控制者补偿
// =========================================================================
void ResetInfectedAbilityWithRetry(int client, float cooldown = 0.0)
{
	if (client <= 0 || client > MaxClients)
		return;
	g_fPendingAbilityCooldown[client] = cooldown;
	ResetInfectedAbility(client, cooldown);
	RequestFrame(ResetInfectedAbilityWithRetryNextFrame, GetClientUserId(client));
}

void ResetInfectedAbilityWithRetryNextFrame(int userid)
{
	int client = GetClientOfUserId(userid);
	if (client > 0 && client <= MaxClients && IsClientInGame(client) && IsPlayerAlive(client) && GetClientTeam(client) == TEAM_INFECTED)
		ResetInfectedAbility(client, g_fPendingAbilityCooldown[client]);
}

// 找到当前正在控住 victim 的其他特感（排除 attacker），重置它的技能/拉人 CD
void ResetStolenInfectedAbility(int victim, int attacker)
{
	int stolen = GetPinningInfected(victim, attacker);
	if (stolen > 0)
	{
		float cooldown = (GetInfectedClass(stolen) == L4D2Infected_Hunter) ? 0.0 : 2.0;
		ResetInfectedAbilityWithRetry(stolen, cooldown);
		LogMessage("[L4D2 SI AI] Charger #%d 抢控生还者 #%d，已重置原控制者 #%d(%d) 的 CD（%.1f 秒）",
			attacker, victim, stolen, GetInfectedClass(stolen), cooldown);
	}
}

int GetPinningInfected(int victim, int exclude)
{
	if (!IsSurvivor(victim))
		return 0;

	int infected = GetEntPropEnt(victim, Prop_Send, "m_pummelAttacker");
	if (infected > 0 && infected != exclude)
		return infected;
	infected = GetEntPropEnt(victim, Prop_Send, "m_carryAttacker");
	if (infected > 0 && infected != exclude)
		return infected;
	infected = GetEntPropEnt(victim, Prop_Send, "m_pounceAttacker");
	if (infected > 0 && infected != exclude)
		return infected;
	infected = GetEntPropEnt(victim, Prop_Send, "m_jockeyAttacker");
	if (infected > 0 && infected != exclude)
		return infected;
	infected = GetEntPropEnt(victim, Prop_Send, "m_tongueOwner");
	if (infected > 0 && infected != exclude)
		return infected;
	return 0;
}

bool IsPinnedByOtherInfected(int victim, int attacker)
{
	return GetPinningInfected(victim, attacker) > 0;
}

bool IsPinningASurvivorClass(int client, int zombieClass)
{
	switch (zombieClass)
	{
		case ZC_SMOKER:  return GetEntPropEnt(client, Prop_Send, "m_tongueVictim") > 0;
		case ZC_HUNTER:  return GetEntPropEnt(client, Prop_Send, "m_pounceVictim") > 0;
		case ZC_JOCKEY:  return GetEntPropEnt(client, Prop_Send, "m_jockeyVictim") > 0;
		case ZC_CHARGER: return GetEntPropEnt(client, Prop_Send, "m_carryVictim") > 0
							|| GetEntPropEnt(client, Prop_Send, "m_pummelVictim") > 0;
	}
	return false;
}

// =========================================================================
// FORCE CONTROL AFTER HIT
//
// Hunter / Jockey 技能命中处于起身 / 起身无敌(god frames)的生还者时：
//   1. 跳过起身动画并作废无敌计时器，让引擎愿意立刻接受控制；
//   2. 原流程若仍没挂上控制（引擎因起身状态拒绝），下一帧用 ForceHunterVictim / ForceJockeyVictim 强制建立控制；
//   3. Force* 会重入 OnPouncedOnSurvivor / OnLeptOnSurvivor，用 g_iForcePinGuard 放行重入调用，避免递归拦截。
// =========================================================================

// 生还者模型对应的起身动画序列（直接复用 treeutil 的 SurvivorModels / GetUpAnimations 表）
bool IsSurvivorGettingUp(int client)
{
	char sModel[42];
	GetClientModel(client, sModel, sizeof(sModel));

	for (int i = 0; i < view_as<int>(SC_SIZE_SPACE); i++)
	{
		if (strcmp(sModel, SurvivorModels[i], false) != 0)
			continue;

		int sequence = GetEntProp(client, Prop_Send, "m_nSequence");
		for (int j = 0; j < ID_PINNED_GETUPANIM_SIZE_SPACE; j++)
		{
			if (sequence == GetUpAnimations[i][j])
				return true;
		}
		return false;
	}
	return false;
}

// god frames（无敌帧）是否还没结束
bool IsSurvivorInvulnerable(int client)
{
	CountdownTimer timer = L4D2Direct_GetInvulnerabilityTimer(client);
	if (timer == CTimer_Null)
		return false;
	return CTimer_HasStarted(timer) && !CTimer_IsElapsed(timer);
}

bool IsInGetUpInvulnerability(int client)
{
	return IsSurvivorGettingUp(client) || IsSurvivorInvulnerable(client);
}

// 清掉起身无敌：跳过起身动画 + 作废无敌计时器，让引擎愿意立刻接受控制
void ClearGetUpInvulnerability(int client)
{
	if (IsSurvivorGettingUp(client))
		SetEntPropFloat(client, Prop_Send, "m_flCycle", 9999.9); // 与 1v1_getup_skipped 相同：把起身动画直接推到结尾

	CountdownTimer timer = L4D2Direct_GetInvulnerabilityTimer(client);
	if (timer != CTimer_Null && CTimer_HasStarted(timer))
		CTimer_Invalidate(timer);
}

bool IsPinnedByAttacker(int victim, int attacker)
{
	return GetEntPropEnt(victim, Prop_Send, "m_pounceAttacker") == attacker
		|| GetEntPropEnt(victim, Prop_Send, "m_jockeyAttacker") == attacker
		|| GetEntPropEnt(attacker, Prop_Send, "m_pounceVictim") == victim
		|| GetEntPropEnt(attacker, Prop_Send, "m_jockeyVictim") == victim;
}

bool CanForcePin(int victim, int attacker)
{
	if (!IsSurvivor(victim) || !IsPlayerAlive(victim))
		return false;
	if (IsPinnedByOtherInfected(victim, attacker))
		return false;
	// 已经被这个攻击者控住了
	if (IsPinnedByAttacker(victim, attacker))
		return false;
	return true;
}

void RequestForcePin(int victim, int attacker)
{
	g_iForcePinRetry[attacker] = 0;
	g_iForcePinVictim[attacker] = victim;
	RequestFrame(Frame_ForcePin, attacker);
}

void Frame_ForcePin(int attacker)
{
	if (attacker <= 0 || attacker > MaxClients)
		return;

	int victim = g_iForcePinVictim[attacker];
	g_iForcePinVictim[attacker] = 0;
	if (victim <= 0 || victim > MaxClients)
		return;

	int type = IsAiHunter(attacker) ? 1 : (IsAiJockey(attacker) ? 2 : 0);
	if (type == 0)
	{
		g_iForcePinRetry[attacker] = 0;
		return;
	}
	if (!CanForcePin(victim, attacker))
	{
		g_iForcePinRetry[attacker] = 0;
		return;
	}

	ClearGetUpInvulnerability(victim);

	g_iForcePinGuard[attacker] = victim;
	if (type == 1)
		L4D_ForceHunterVictim(victim, attacker);
	else
		L4D2_ForceJockeyVictim(victim, attacker);
	g_iForcePinGuard[attacker] = 0;

	bool pinned = IsPinnedByAttacker(victim, attacker);
	if (pinned || g_iForcePinRetry[attacker] >= FORCE_PIN_RETRY_MAX)
	{
		g_iForcePinRetry[attacker] = 0;
		return;
	}

	// Force* 还没控上（起身动画尚未结束）：下一帧再试
	g_iForcePinRetry[attacker]++;
	g_iForcePinVictim[attacker] = victim;
	RequestFrame(Frame_ForcePin, attacker);
}

// =========================================================================
// Left4DHooks forwards：控制类
// =========================================================================
public Action L4D_OnShovedBySurvivor(int client, int victim, const float vecDir[3])
{
	if (IsAiHunter(victim) && GetEntPropEnt(victim, Prop_Send, "m_pounceVictim") <= 0 && !(GetEntityFlags(victim) & FL_ONGROUND))
		return Plugin_Handled;
	return Plugin_Continue;
}

public void L4D_OnShovedBySurvivor_Post(int client, int victim, const float vecDir[3])
{
	if (IsAiHunter(victim) || IsAiJockey(victim))
		StartShoveControlCooldown(victim);
}

public Action L4D_ActivateAbility_Hunter(int client, int ability)
{
	if (IsAiHunter(client) && IsShoveControlCooldownActive(client))
		return Plugin_Handled;
	return Plugin_Continue;
}

public Action L4D2_ActivateAbility_Jockey(int client, int ability)
{
	if (IsAiJockey(client) && IsShoveControlCooldownActive(client))
		return Plugin_Handled;
	return Plugin_Continue;
}

public Action L4D_OnPouncedOnSurvivor(int victim, int attacker)
{
	// L4D_ForceHunterVictim 重入：放行，让引擎真正建立控制
	if (g_iForcePinGuard[attacker] == victim)
		return Plugin_Continue;

	if (IsBotInfected(attacker) && IsPinnedByOtherInfected(victim, attacker))
	{
		ResetInfectedAbilityWithRetry(attacker, 0.0);
		return Plugin_Handled;
	}
	if (IsAiHunter(attacker) && IsShoveControlCooldownActive(attacker))
	{
		ResetInfectedAbilityWithRetry(attacker, 0.0);
		return Plugin_Handled;
	}
	// 命中正在起身 / 处于起身无敌的生还者：清掉无敌，别让 Hunter 只能干等无敌结束
	if (IsAiHunter(attacker) && CanForcePin(victim, attacker) && IsInGetUpInvulnerability(victim))
	{
		ClearGetUpInvulnerability(victim);
		g_iForcePinPending[attacker] = victim;
	}
	return Plugin_Continue;
}

public void L4D_OnPouncedOnSurvivor_Post(int victim, int attacker)
{
	if (g_iForcePinPending[attacker] != victim)
		return;
	g_iForcePinPending[attacker] = 0;

	// 引擎已经成功建立扑倒控制，不需要兜底
	if (IsPinnedByAttacker(victim, attacker))
		return;

	// 引擎仍因起身状态拒绝：下一帧起身动画结束后用 ForceHunterVictim 强行控制
	if (IsAiHunter(attacker) && CanForcePin(victim, attacker))
		RequestForcePin(victim, attacker);
}

public Action L4D_OnGrabWithTongue(int victim, int attacker)
{
	if (IsBotInfected(attacker) && IsPinnedByOtherInfected(victim, attacker))
	{
		ResetInfectedAbilityWithRetry(attacker, 0.0);
		return Plugin_Handled;
	}
	return Plugin_Continue;
}

public Action L4D2_OnJockeyRide(int victim, int attacker)
{
	// L4D2_ForceJockeyVictim 重入：放行，让引擎真正建立控制
	if (g_iForcePinGuard[attacker] == victim)
		return Plugin_Continue;

	if (IsBotInfected(attacker) && IsPinnedByOtherInfected(victim, attacker))
	{
		ResetInfectedAbilityWithRetry(attacker, 0.0);
		return Plugin_Handled;
	}
	if (IsAiJockey(attacker) && IsShoveControlCooldownActive(attacker))
	{
		ResetInfectedAbilityWithRetry(attacker, 0.0);
		return Plugin_Handled;
	}
	// 命中正在起身 / 处于起身无敌的生还者：清掉无敌，别让 Jockey 只能干等无敌结束
	if (IsAiJockey(attacker) && CanForcePin(victim, attacker) && IsInGetUpInvulnerability(victim))
	{
		ClearGetUpInvulnerability(victim);
		g_iForcePinPending[attacker] = victim;
	}
	return Plugin_Continue;
}

public void L4D2_OnJockeyRide_Post(int victim, int attacker)
{
	if (g_iForcePinPending[attacker] != victim)
		return;
	g_iForcePinPending[attacker] = 0;

	// 引擎已经成功建立骑乘控制，不需要兜底
	if (IsPinnedByAttacker(victim, attacker))
		return;

	// 引擎仍因起身状态拒绝：下一帧起身动画结束后用 ForceJockeyVictim 强行控制
	if (IsAiJockey(attacker) && CanForcePin(victim, attacker))
		RequestForcePin(victim, attacker);
}

// 只允许 Charger 抢控：Charger 拎起/撞击正在被其他特感控的生还者时不阻止，
// 改为重置被抢特感的技能 CD（Hunter 立即 0 秒，其余特感 2 秒）
public Action L4D2_OnStartCarryingVictim(int victim, int attacker)
{
	ResetStolenInfectedAbility(victim, attacker);
	return Plugin_Continue;
}

public Action L4D2_OnPummelVictim(int attacker, int victim)
{
	ResetStolenInfectedAbility(victim, attacker);
	return Plugin_Continue;
}