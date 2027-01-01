/**
 * spitter.sp —— Spitter AI（原 ai_spitter_new.sp）
 *
 * 负责：
 *   - 按攻击键后延迟起跳（SPITTER_JUMP_DELAY）；
 *   - 连跳加速（ai_SpitterBhop / SPITTER_BHOP_SPEED）；
 *   - 吐痰后延迟处死（ai_SpiiterDieAfterSpit）。
 *
 * 合并改动：
 *   - 删除每 1 秒空转的 checkPinnedTimer 与它的整条死代码链
 *     （getTargetByPriority / getCrowdTarget / sortByDistanceAsc 等，原 OnChooseVictim 已注释掉、
 *       计算结果从未被读取，纯浪费 CPU）；原 ai_SpitterTarget / ai_SpitterPinnedPr 兼容 cvar 已移除；
 *   - 延迟/状态槽改用 core.sp 的 DelayStart / DelayExpired；
 *   - 处死计时器改传 userid，避免 10 秒内玩家断线重连后误杀新客户端。
 */

#define SPITTER_JUMP_DELAY 1.0
#define SPITTER_KILL_DELAY 10.0
#define SPITTER_BHOP_SPEED 60.0
#define SPITTER_DEFAULT_RANGE 850.0		// z_spitter_range 默认值
#define SPITTER_ATTACK_RANGE_SCALE 0.9		// 进入吐痰距离 90% 且可见时停下交给吐痰
#define SPITTER_AGGRO_STOP_DIST 60.0		// 冷却时贴近到该距离站住用爪子输出
#define SPITTER_CHASE_REFRESH 0.25			// 强制追击命令下发间隔
#define SPITTER_DRIVE_STUCK_TIME 0.35		// 追击距离持续未缩短多久后直接驱动
#define SPITTER_DRIVE_PROGRESS 15.0			// 追击距离缩短超过该值算有进展
#define SPITTER_DRIVE_HOLD 0.35				// 每次直接驱动保持时长
#define SPITTER_MELEE_SHOVE_DIST 90.0		// 冷却时靠近生还者用右键爪击输出距离
#define SPITTER_MELEE_SHOVE_INTERVAL 0.75	// 两次右键爪击最小间隔
#define SPITTER_MELEE_SHOVE_HOLD 0.12		// 每次右键按下保持时长

ConVar
	g_hSpitterBhop,
	g_hKilledAfterSpit,
	g_hSpitterAntiRetreat,
	g_hSpitterRange;

bool
	g_bSpitterChaseForced[MAXPLAYERS + 1] = { false };

float
	g_flSpitterLastChaseCmd[MAXPLAYERS + 1],
	g_flSpitterChaseDist[MAXPLAYERS + 1],
	g_flSpitterChaseDistTime[MAXPLAYERS + 1],
	g_flSpitterDriveUntil[MAXPLAYERS + 1],
	g_flSpitterLastShoveTime[MAXPLAYERS + 1];

void Spitter_OnPluginStart()
{
	g_hSpitterBhop = CreateConVar("ai_SpitterBhop", "1", "是否开启 Spitter 连跳功能", CVAR_FLAGS, true, 0.0, true, 1.0);
	g_hKilledAfterSpit = CreateConVar("ai_SpiiterDieAfterSpit", "0", "是否开启 Spitter 吐完痰后处死功能", CVAR_FLAGS, true, 0.0, true, 1.0);
	g_hSpitterAntiRetreat = CreateConVar("ai_SpitterAntiRetreat", "1", "是否防止 Spitter 冷却/埋伏时逃跑，改为持续进攻生还者", CVAR_FLAGS, true, 0.0, true, 1.0);
	g_hSpitterRange = FindConVar("z_spitter_range");
}

void Spitter_OnEventRoundStart()
{
	for (int i = 0; i < MAXPLAYERS + 1; i++)
	{
		resetSpitterChaseCommand(i);
		Spitter_ResetChaseState(i);
	}
}

void Spitter_OnEventPlayerSpawn(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (!IsAiSpitter(client))
		return;
	resetSpitterChaseCommand(client);
	Spitter_ResetChaseState(client);
}

void Spitter_OnClientDisconnect(int client)
{
	Spitter_ResetChaseState(client);
}

void Spitter_OnEventAbilityUse(Event event)
{
	if (!g_hKilledAfterSpit.BoolValue) { return; }
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (IsAiSpitter(client) && IsPlayerAlive(client))
		CreateTimer(SPITTER_KILL_DELAY, killSpitterHandler, GetClientUserId(client));
}

public Action killSpitterHandler(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client <= 0 || !IsAiSpitter(client) || !IsPlayerAlive(client))
		return Plugin_Continue;
	ForcePlayerSuicide(client);
	return Plugin_Continue;
}

Action Spitter_OnPlayerRunCmd(int spitter, int &buttons, int &impulse, float vel[3], float angles[3])
{
	if (!IsAiSpitter(spitter)) { return Plugin_Continue; }

	bool changed = false;
	if (GetEntityMoveType(spitter) == MOVETYPE_LADDER)
	{
		buttons &= ~IN_JUMP;
		buttons &= ~IN_DUCK;
		changed = true;
	}
	if ((buttons & IN_ATTACK) && DelayExpired(spitter, 0, SPITTER_JUMP_DELAY))
	{
		DelayStart(spitter, 0);
		buttons |= IN_JUMP;
		return Plugin_Changed;
	}

	// 反逃跑/持续进攻: 冷却时主动追到生还者附近，能用痰攻击或贴脸时停下交给攻击/爪击
	if (g_hSpitterAntiRetreat.BoolValue)
	{
		static int target;
		if (Spitter_ResolveTarget(spitter, target))
		{
			static float spitterPos[3], targetPos[3], targetEyePos[3], dist;
			GetClientAbsOrigin(spitter, spitterPos);
			GetClientAbsOrigin(target, targetPos);
			GetClientEyePosition(target, targetEyePos);
			dist = GetVectorDistance(spitterPos, targetPos);
			bool hasLos = L4D2_IsVisibleToPlayer(spitter, TEAM_INFECTED, 0, 0, targetEyePos);
			bool ready = Spitter_IsAbilityReady(spitter);
			bool canAttackNow = ready && hasLos && dist <= Spitter_GetRange() * SPITTER_ATTACK_RANGE_SCALE;

			Spitter_TickChase(spitter, target, dist, canAttackNow);
			if (Spitter_DriveTowardTarget(spitter, target, dist, hasLos, canAttackNow, buttons, vel, angles))
				changed = true;
			if (Spitter_TryMeleeShove(spitter, target, dist, hasLos, ready, buttons, angles))
				changed = true;
		}
		else
		{
			resetSpitterChaseCommand(spitter);
		}
	}

	// 连跳: 保留原有逻辑，但不再因为不满足连跳条件就提前 return 掉反逃跑移动
	if (g_hSpitterBhop.BoolValue && (GetEntityFlags(spitter) & FL_ONGROUND))
	{
		float velVec[3];
		GetEntPropVector(spitter, Prop_Data, "m_vecVelocity", velVec);
		if (GetHorizontalSpeed(velVec) > 150.0)
		{
			int target = GetSITarget(spitter);
			if (target > 0)
			{
				float spitterPos[3], targetPos[3];
				GetClientAbsOrigin(spitter, spitterPos);
				GetClientAbsOrigin(target, targetPos);
				if (GetVectorDistance(spitterPos, targetPos) < 1000.0)
				{
					float eyeAngle[3];
					GetClientEyeAngles(spitter, eyeAngle);
					buttons |= IN_JUMP;
					buttons |= IN_DUCK;
					spitterDoBhop(spitter, buttons, eyeAngle);
					changed = true;
				}
			}
		}
	}

	return changed ? Plugin_Changed : Plugin_Continue;
}

// ============================================================
// 反逃跑 / 持续进攻（Spitter）
// ============================================================

stock float Spitter_GetRange()
{
	return g_hSpitterRange != null ? g_hSpitterRange.FloatValue : SPITTER_DEFAULT_RANGE;
}

stock void Spitter_ResetChaseState(int client)
{
	if (client < 0 || client > MaxClients)
		return;
	g_bSpitterChaseForced[client] = false;
	g_flSpitterLastChaseCmd[client] = 0.0;
	g_flSpitterChaseDist[client] = 0.0;
	g_flSpitterChaseDistTime[client] = 0.0;
	g_flSpitterDriveUntil[client] = 0.0;
	g_flSpitterLastShoveTime[client] = 0.0;
}

stock void resetSpitterChaseCommand(int client)
{
	if (client < 1 || client > MaxClients || !g_bSpitterChaseForced[client])
		return;
	if (IsClientInGame(client) && IsPlayerAlive(client))
		L4D2_CommandABot(client, 0, BOT_CMD_RESET);
	g_bSpitterChaseForced[client] = false;
}

stock bool Spitter_IsUsableTarget(int target)
{
	return IsValidSurvivor(target) && IsPlayerAlive(target);
}

stock int Spitter_FindClosestTarget(int client)
{
	static float pos[3], targetPos[3], dist, bestDist;
	static int best;
	best = 0;
	bestDist = 0.0;
	GetClientAbsOrigin(client, pos);

	for (int pass = 0; pass < 2; pass++)
	{
		for (int i = 1; i <= MaxClients; i++)
		{
			if (i == client || !Spitter_IsUsableTarget(i))
				continue;
			if (pass == 0 && (IsClientIncapped(i) || IsClientHanging(i) || IsSurvivorPinned(i)))
				continue;
			GetClientAbsOrigin(i, targetPos);
			dist = GetVectorDistance(pos, targetPos, true);
			if (best == 0 || dist < bestDist)
			{
				best = i;
				bestDist = dist;
			}
		}
		if (best)
			return best;
	}
	return 0;
}

stock bool Spitter_ResolveTarget(int client, int &target)
{
	target = GetSITarget(client);
	if (Spitter_IsUsableTarget(target))
		return true;
	target = Spitter_FindClosestTarget(client);
	if (!Spitter_IsUsableTarget(target))
	{
		target = 0;
		return false;
	}
	return true;
}

stock bool Spitter_IsAbilityReady(int client)
{
	int ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
	if (ability <= 0)
		return false;
	return GetGameTime() >= GetEntPropFloat(ability, Prop_Send, "m_timestamp");
}

stock void Spitter_ComputeChaseGoal(int client, int target, float goalPos[3])
{
	static float selfPos[3], vDir[3], dist, standoff;
	GetClientAbsOrigin(target, goalPos);
	GetClientAbsOrigin(client, selfPos);
	MakeVectorFromPoints(goalPos, selfPos, vDir);
	vDir[2] = 0.0;
	dist = GetVectorLength(vDir);
	if (dist <= 1.0)
		return;
	ScaleVector(vDir, 1.0 / dist);
	standoff = dist * 0.5;
	if (standoff > SPITTER_AGGRO_STOP_DIST)
		standoff = SPITTER_AGGRO_STOP_DIST;
	goalPos[0] += vDir[0] * standoff;
	goalPos[1] += vDir[1] * standoff;
	goalPos[2] = selfPos[2];
}

stock bool Spitter_IssueChaseCommand(int client, float goalPos[3])
{
	static float selfPos[3], vDir[3], fallbackPos[3], len;
	if (L4D2_CommandABot(client, 0, BOT_CMD_MOVE, goalPos))
		return true;

	GetClientAbsOrigin(client, selfPos);
	MakeVectorFromPoints(goalPos, selfPos, vDir);
	vDir[2] = 0.0;
	len = GetVectorLength(vDir);
	if (len > 1.0)
	{
		ScaleVector(vDir, 1.0 / len);
		fallbackPos[0] = goalPos[0] + vDir[0] * 120.0;
		fallbackPos[1] = goalPos[1] + vDir[1] * 120.0;
		fallbackPos[2] = goalPos[2];
		if (L4D2_CommandABot(client, 0, BOT_CMD_MOVE, fallbackPos))
			return true;
	}
	return false;
}

stock void Spitter_TickChase(int client, int target, float dist, bool canAttackNow)
{
	if (!g_hSpitterAntiRetreat.BoolValue)
		return;

	if (canAttackNow || !IsAiSpitter(client) || !Spitter_IsUsableTarget(target)
		|| L4D_IsPlayerStaggering(client)
		|| GetEntityMoveType(client) == MOVETYPE_LADDER
		|| GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1)
	{
		resetSpitterChaseCommand(client);
		g_flSpitterChaseDist[client] = dist;
		g_flSpitterChaseDistTime[client] = GetGameTime();
		return;
	}

	static float now;
	now = GetEngineTime();
	if (now - g_flSpitterLastChaseCmd[client] < SPITTER_CHASE_REFRESH)
		return;

	static float goalPos[3];
	Spitter_ComputeChaseGoal(client, target, goalPos);
	g_flSpitterLastChaseCmd[client] = now;
	if (Spitter_IssueChaseCommand(client, goalPos))
		g_bSpitterChaseForced[client] = true;
}

stock bool Spitter_DriveTowardTarget(int client, int target, float dist, bool hasLos, bool canAttackNow,
	int &buttons, float vel[3], float angles[3])
{
	if (!g_hSpitterAntiRetreat.BoolValue || canAttackNow)
		return false;
	if (!IsAiSpitter(client) || !Spitter_IsUsableTarget(target))
		return false;
	if (L4D_IsPlayerStaggering(client) || GetEntityMoveType(client) != MOVETYPE_WALK)
		return false;
	if (GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1)
		return false;
	// 冷却时已经贴到生还者身边: 站住交给爪击输出
	if (hasLos && dist <= SPITTER_AGGRO_STOP_DIST)
		return false;

	static float selfPos[3], targetPos[3], vDir[3], vAng[3], len, now;
	GetClientAbsOrigin(client, selfPos);
	GetClientAbsOrigin(target, targetPos);
	MakeVectorFromPoints(selfPos, targetPos, vDir);
	vDir[2] = 0.0;
	len = GetVectorLength(vDir);
	if (len < 1.0)
		return false;

	now = GetGameTime();
	if (now >= g_flSpitterDriveUntil[client])
	{
		if (g_flSpitterChaseDistTime[client] <= 0.0)
		{
			g_flSpitterChaseDist[client] = dist;
			g_flSpitterChaseDistTime[client] = now;
			return false;
		}
		if (dist < g_flSpitterChaseDist[client] - SPITTER_DRIVE_PROGRESS)
		{
			g_flSpitterChaseDist[client] = dist;
			g_flSpitterChaseDistTime[client] = now;
			return false;
		}
		if (dist <= g_flSpitterChaseDist[client] + SPITTER_DRIVE_PROGRESS
			&& now - g_flSpitterChaseDistTime[client] < SPITTER_DRIVE_STUCK_TIME)
			return false;
		g_flSpitterChaseDist[client] = dist;
		g_flSpitterChaseDistTime[client] = now;
		g_flSpitterDriveUntil[client] = now + SPITTER_DRIVE_HOLD;
	}

	static float pushVel[3], curVel[3];
	pushVel = vDir;
	ScaleVector(pushVel, 300.0 / len);
	if (!Dont_HitWallOrFallCheck(client, pushVel))
		return false;
	GetVectorAngles(vDir, vAng);
	angles[0] = 0.0;
	angles[1] = vAng[1];
	angles[2] = 0.0;
	buttons &= ~(IN_BACK | IN_MOVELEFT | IN_MOVERIGHT | IN_DUCK);
	buttons |= IN_FORWARD;
	vel[0] = 450.0;
	vel[1] = 0.0;
	vel[2] = 0.0;
	GetEntPropVector(client, Prop_Data, "m_vecVelocity", curVel);
	pushVel[2] = curVel[2];
	if (pushVel[2] > 300.0)
		pushVel[2] = 300.0;
	TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, pushVel);
	return true;
}

stock bool Spitter_TryMeleeShove(int client, int target, float dist, bool hasLos, bool ready,
	int &buttons, float angles[3])
{
	if (!g_hSpitterAntiRetreat.BoolValue || ready)
		return false;
	if (!IsAiSpitter(client) || !Spitter_IsUsableTarget(target))
		return false;
	if (L4D_IsPlayerStaggering(client) || GetEntityMoveType(client) != MOVETYPE_WALK)
		return false;
	if (!hasLos || dist > SPITTER_MELEE_SHOVE_DIST)
		return false;

	static float now;
	now = GetGameTime();
	if (g_flSpitterLastShoveTime[client] <= 0.0
		|| now - g_flSpitterLastShoveTime[client] >= SPITTER_MELEE_SHOVE_INTERVAL)
		g_flSpitterLastShoveTime[client] = now;
	if (now - g_flSpitterLastShoveTime[client] > SPITTER_MELEE_SHOVE_HOLD)
		return false;

	static float pos[3], targetPos[3], vDir[3], vAng[3];
	GetClientAbsOrigin(client, pos);
	GetClientEyePosition(target, targetPos);
	MakeVectorFromPoints(pos, targetPos, vDir);
	vDir[2] = 0.0;
	GetVectorAngles(vDir, vAng);
	angles[0] = 0.0;
	angles[1] = vAng[1];
	angles[2] = 0.0;
	buttons |= IN_ATTACK2;
	return true;
}

// 水平/坠落检测: 复用 Boomer 同款思路的轻量版本，避免直接驱动把 bot 推下楼
stock bool Dont_HitWallOrFallCheck(int client, float velocity[3])
{
	static float selfPos[3], endPos[3];
	GetClientAbsOrigin(client, selfPos);
	AddVectors(selfPos, velocity, endPos);
	selfPos[2] += 18.0;
	endPos[2] += 18.0;
	Handle trace = TR_TraceHullFilterEx(selfPos, endPos, {-16.0, -16.0, 0.0}, {16.0, 16.0, 0.0}, MASK_NPCSOLID_BRUSHONLY, Spitter_TraceFilter);
	bool blocked = TR_DidHit(trace);
	delete trace;
	if (blocked)
		return false;

	// 往下探一段，前方是悬崖/深渊就不直接推
	static float downEnd[3];
	GetClientAbsOrigin(client, endPos);
	endPos[2] += 18.0;
	downEnd = endPos;
	downEnd[2] -= 120.0;
	trace = TR_TraceHullFilterEx(endPos, downEnd, {-16.0, -16.0, 0.0}, {16.0, 16.0, 0.0}, MASK_NPCSOLID_BRUSHONLY, Spitter_TraceFilter);
	bool hitGround = TR_DidHit(trace);
	delete trace;
	return hitGround;
}

stock bool Spitter_TraceFilter(int entity, int contentsMask, any data)
{
	if (entity > 0 && entity <= MaxClients)
		return false;
	static char classname[32];
	if (entity > 0)
	{
		GetEdictClassname(entity, classname, sizeof(classname));
		if (strcmp(classname, "infected") == 0 || strcmp(classname, "witch") == 0 || strcmp(classname, "prop_physics") == 0 || strcmp(classname, "tank_rock") == 0)
			return false;
	}
	return true;
}

void Spitter_OnActionCreated(BehaviorAction action, int actor, const char[] name)
{
	if (!g_hSpitterAntiRetreat.BoolValue || !IsAiSpitter(actor))
		return;
	if (strcmp(name, "SpitterAssault", false) == 0)
	{
		action.OnUpdatePost = onSpitterAssaultActionPost;
	}
	else if (strcmp(name, "SpitterPrepareAmbush", false) == 0
		|| strcmp(name, "SpitterWaitInAmbush", false) == 0
		|| strcmp(name, "SpitterRetreatToCover", false) == 0)
	{
		action.OnUpdatePost = onSpitterAmbushActionPost;
	}
}

Action onSpitterAmbushActionPost(BehaviorAction action, int actor, float interval, ActionResult result)
{
	if (!g_hSpitterAntiRetreat.BoolValue || !IsAiSpitter(actor))
		return Plugin_Continue;

	static int target;
	if (!Spitter_ResolveTarget(actor, target))
	{
		resetSpitterChaseCommand(actor);
		return Plugin_Continue;
	}

	static float selfPos[3], targetPos[3], targetEyePos[3], dist;
	GetClientAbsOrigin(actor, selfPos);
	GetClientAbsOrigin(target, targetPos);
	GetClientEyePosition(target, targetEyePos);
	dist = GetVectorDistance(selfPos, targetPos);
	bool hasLos = L4D2_IsVisibleToPlayer(actor, TEAM_INFECTED, 0, 0, targetEyePos);
	bool ready = Spitter_IsAbilityReady(actor);
	bool canAttackNow = ready && hasLos && dist <= Spitter_GetRange() * SPITTER_ATTACK_RANGE_SCALE;

	if (canAttackNow)
	{
		// 技能就绪且进入吐痰距离: 结束埋伏/躲藏行为，让行为树回到攻击
		resetSpitterChaseCommand(actor);
		action.Done();
		return Plugin_Changed;
	}

	Spitter_TickChase(actor, target, dist, canAttackNow);
	return Plugin_Continue;
}

Action onSpitterAssaultActionPost(BehaviorAction action, int actor, float interval, ActionResult result)
{
	if (!g_hSpitterAntiRetreat.BoolValue || !IsAiSpitter(actor))
		return Plugin_Continue;

	static int target;
	if (!Spitter_ResolveTarget(actor, target))
		return Plugin_Continue;

	static float selfPos[3], targetPos[3], targetEyePos[3], dist;
	GetClientAbsOrigin(actor, selfPos);
	GetClientAbsOrigin(target, targetPos);
	GetClientEyePosition(target, targetEyePos);
	dist = GetVectorDistance(selfPos, targetPos);
	bool hasLos = L4D2_IsVisibleToPlayer(actor, TEAM_INFECTED, 0, 0, targetEyePos);
	bool ready = Spitter_IsAbilityReady(actor);
	bool canAttackNow = ready && hasLos && dist <= Spitter_GetRange() * SPITTER_ATTACK_RANGE_SCALE;

	// 能吐痰时只撤销强制追击，让原生攻击行为控制；冷却/距离不够时持续压上去
	if (canAttackNow)
		resetSpitterChaseCommand(actor);
	else
		Spitter_TickChase(actor, target, dist, canAttackNow);
	return Plugin_Continue;
}

// 方法
void spitterDoBhop(int client, int &buttons, float eyeAngle[3])
{
	if ((buttons & IN_FORWARD) || (buttons & IN_MOVELEFT) || (buttons & IN_MOVERIGHT))
		Spitter_ClientPush(client, eyeAngle, SPITTER_BHOP_SPEED);
}

void Spitter_ClientPush(int client, float eyeAngle[3], float force)
{
	float eyeAngleVec[3], velVec[3];
	GetAngleVectors(eyeAngle, eyeAngleVec, NULL_VECTOR, NULL_VECTOR);
	NormalizeVector(eyeAngleVec, eyeAngleVec);
	ScaleVector(eyeAngleVec, force);
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", velVec);
	AddVectors(velVec, eyeAngleVec, velVec);
	TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, velVec);
}