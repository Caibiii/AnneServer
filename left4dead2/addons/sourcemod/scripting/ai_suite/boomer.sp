/**
 * boomer.sp —— Boomer AI（原 ai_boomer_new.sp）
 *
 * 负责：
 *   - 喷吐：面向目标、上抬视角、准星夹角内强制喷吐（BOOMER_FORCE_BILE_DEGREE）、
 *           喷吐后按目标角度轮转补喷（BOOMER_TURN_INTERVAL / ai_BoomerAutoFrame）；
 *   - 目标统一读取 l4d_target_override；
 *   - ForceBile 上升沿强喷（ai_BoomerForceBile）；
 *   - 连跳与主动逼近（ai_BoomerBhop / CHASE_PUSH_SPEED）。
 *
 * 合并改动：
 *   - 删除与 treeutil / core.sp 重复的 IsValidClient / IsValidSurvivor / IsClientIncapped /
 *     CopyVectors / IsSurvivorPinned / CalculateVel / Do_Bhop / ClientPush / ComputeAimAngles / IsBoomer。
 */

#define EYE_ANGLE_UP_HEIGHT 15.0
#define NAV_MESH_HEIGHT 20.0
#define FALL_DETECT_HEIGHT 120.0
#define COMMAND_INTERVAL 1.0
#define TURN_ANGLE_DIVIDE 6.0
#define FORCE_BILE_DELAY_TICKS 4
#define BILE_WINDOW_EXTRA 1.5
#define CHASE_PUSH_SPEED 150.0
#define DEBUG_ALL 0
#define BOOMER_BHOP_SPEED 150.0			// 连跳速度
#define BOOMER_TURN_INTERVAL 15			// 自动帧数关闭时旋转视角切换目标的帧数间隔
#define BOOMER_FORCE_BILE_DEGREE 30.0		// 准星夹角内强制喷吐的角度阈值
#define BOOMER_AGGRO_STOP_DIST 55.0			// 进攻追击贴近到该距离后不再往前推，原地喷吐/推击
#define BOOMER_CHASE_REFRESH 0.25			// 强制追击命令下发间隔
#define BOOMER_DRIVE_STUCK_TIME 0.35		// 追击距离持续未缩短多久后用 usercmd/速度兜底直接驱动
#define BOOMER_DRIVE_PROGRESS 15.0			// 追击距离缩短超过该值算有进展
#define BOOMER_DRIVE_HOLD 0.35				// 每次直接驱动保持时长
#define BOOMER_MELEE_SHOVE_DIST 85.0		// 冷却时靠近生还者用右键推击输出距离
#define BOOMER_MELEE_SHOVE_INTERVAL 0.6		// 两次右键推击最小间隔
#define BOOMER_MELEE_SHOVE_HOLD 0.12		// 每次右键按下保持时长

ConVar
	g_hAllowBhop,
	g_hUpVision,
	g_hTurnVision,
	g_hForceBile,
	g_hVomitRange,
	g_hVomitDuration,
	g_hVomitInterval,
	g_hVomitBlindTime,
	g_hAllowAutoFrame,
	g_hBoomerAntiRetreat;

bool
	can_bile[MAXPLAYERS + 1],
	in_bile_interval[MAXPLAYERS + 1] = { false },
	isInBileState[MAXPLAYERS + 1] = { false },
	g_bForceBileFired[MAXPLAYERS + 1] = { false },
	g_bBoomerChaseForced[MAXPLAYERS + 1] = { false };

int
	bile_frame[MAXPLAYERS + 1][2],
	secondCheckFrame[MAXPLAYERS + 1];

float
	g_flBoomerLastChaseCmd[MAXPLAYERS + 1],
	g_flBoomerChaseDist[MAXPLAYERS + 1],
	g_flBoomerChaseDistTime[MAXPLAYERS + 1],
	g_flBoomerDriveUntil[MAXPLAYERS + 1],
	g_flBoomerLastShoveTime[MAXPLAYERS + 1];

ArrayList targetList[MAXPLAYERS + 1] = { null };

void Boomer_OnPluginStart()
{
	for (int i = 0; i < MAXPLAYERS + 1; i++) { can_bile[i] = true; }

	g_hAllowBhop = CreateConVar("ai_BoomerBhop", "1", "是否开启 Boomer 连跳", CVAR_FLAGS, true, 0.0, true, 1.0);
	g_hUpVision = CreateConVar("ai_BoomerUpVision", "1", "Boomer 喷吐时是否上抬视角", CVAR_FLAGS, true, 0.0, true, 1.0);
	g_hTurnVision = CreateConVar("ai_BoomerTurnVision", "1", "Boomer 喷吐时是否旋转视角", CVAR_FLAGS, true, 0.0, true, 1.0);
	g_hForceBile = CreateConVar("ai_BoomerForceBile", "0", "是否开启生还者到 Boomer 喷吐范围内强制被喷", CVAR_FLAGS, true, 0.0, true, 1.0);
	g_hAllowAutoFrame = CreateConVar("ai_BoomerAutoFrame", "1", "是否允许 Boomer 根据目标的角度自动计算视野在下一个目标的帧数", CVAR_FLAGS, true, 0.0, true, 1.0);
	g_hBoomerAntiRetreat = CreateConVar("ai_BoomerAntiRetreat", "1", "是否防止 Boomer 无技能/冷却时逃跑，改为持续进攻追击生还者", CVAR_FLAGS, true, 0.0, true, 1.0);

	g_hVomitRange = FindConVar("z_vomit_range");
	g_hVomitDuration = FindConVar("z_vomit_duration");
	g_hVomitInterval = FindConVar("z_vomit_interval");
	g_hVomitBlindTime = FindConVar("sb_vomit_blind_time");

	SetConVarFloat(FindConVar("boomer_exposed_time_tolerance"), 10000.0);
	SetConVarFloat(FindConVar("boomer_vomit_delay"), 0.1);
}

void Boomer_OnPluginEnd()
{
	FindConVar("boomer_exposed_time_tolerance").RestoreDefault();
	FindConVar("boomer_vomit_delay").RestoreDefault();
	for (int i = 0; i < MAXPLAYERS + 1; i++)
	{
		delete targetList[i];
		targetList[i] = null;
	}
}

void Boomer_OnEventRoundStart()
{
	for (int i = 0; i < MAXPLAYERS + 1; i++)
	{
		secondCheckFrame[i] = 0;
		resetBoomerChaseCommand(i);
		Boomer_ResetChaseState(i);
	}
}

void Boomer_OnEventPlayerShoved(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (!IsAiBoomer(client)) { return; }
	in_bile_interval[client] = true;
	if (targetList[client] != null) { targetList[client].Clear(); }
	bile_frame[client][0] = bile_frame[client][1] = 0;

	CreateTimer(1.5, Timer_ResetAbility, GetClientUserId(client));
}

void Boomer_OnClientDisconnect(int client)
{
	isInBileState[client] = false;
	in_bile_interval[client] = false;
	secondCheckFrame[client] = 0;
	bile_frame[client][0] = bile_frame[client][1] = 0;
	// 断线即释放目标列表，避免客户端索引复用前句柄一直保留到插件卸载
	if (targetList[client] != null)
	{
		delete targetList[client];
		targetList[client] = null;
	}
	Boomer_ResetChaseState(client);
}

void Boomer_OnEventPlayerSpawn(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (!IsAiBoomer(client)) { return; }
	resetBoomerChaseCommand(client);
	Boomer_ResetChaseState(client);
	can_bile[client] = true;
	in_bile_interval[client] = false;
	bile_frame[client][0] = bile_frame[client][1] = 0;

	if (targetList[client] != null) { targetList[client].Clear(); }
	else { targetList[client] = new ArrayList(2); }
}

void Boomer_OnEventPlayerNowIt(Event event)
{
	int attacker = GetClientOfUserId(event.GetInt("attacker")), victim = GetClientOfUserId(event.GetInt("userid"));
	if (!IsAiBoomer(attacker) || !IsPlayerAlive(attacker) || !IsValidSurvivor(victim) || !IsPlayerAlive(victim)) { return; }
	isInBileState[victim] = true;

	float blindTime = (g_hVomitBlindTime != null) ? g_hVomitBlindTime.FloatValue : 2.0;
	CreateTimer(blindTime, resetBileStateHandler, GetClientUserId(victim));
}

public Action resetBileStateHandler(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client > 0)
	{
		isInBileState[client] = false;
		secondCheckFrame[client] = 0;
	}
	return Plugin_Continue;
}

Action Boomer_OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3])
{
	if (client < 1 || client > MaxClients || !IsFakeClient(client))
		return Plugin_Continue;
	if (!IsAiBoomer(client)) { return Plugin_Continue; }
	// 兜底：插件 late load 或事件缺失时列表可能未创建，懒创建避免 Invalid Handle
	if (targetList[client] == null) { targetList[client] = new ArrayList(2); }

	float self_pos[3], targetPos[3], vec_speed[3], aim_angles[3], vel_buffer[3], targetDist, cur_speed, height, engage_dist;
	int flags, target, ability, isAbilityUsing, i;
	bool has_sight, hasLos, onGround, wasSpraying, canAttackNow, driven;
	flags = GetEntityFlags(client);
	// 目标统一由 l4d_target_override 选择，不再自行挑选或替换
	target = GetSITarget(client);
	if (target <= 0)
		target = Boomer_FindClosestTarget(client);

	if (target <= 0)
	{
		resetBoomerChaseCommand(client);
		return Plugin_Continue;
	}
	ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
	if (!IsValidEntity(ability)) { return Plugin_Continue; }
	has_sight = view_as<bool>(GetEntProp(client, Prop_Send, "m_hasVisibleThreats"));
	isAbilityUsing = GetEntProp(ability, Prop_Send, "m_isSpraying");
	wasSpraying = (isAbilityUsing != 0);
	onGround = ((flags & FL_ONGROUND) != 0);
	GetClientAbsOrigin(client, self_pos);
	GetEntPropVector(target, Prop_Send, "m_vecOrigin", targetPos);
	targetDist = GetVectorDistance(self_pos, targetPos);
	engage_dist = g_hVomitRange.FloatValue * 0.95;
	hasLos = IsVisibleTarget(client, target);
	// 这一帧可以直接喷吐/开火: 停掉强制进攻命令, 把控制权交回瞄准/开火逻辑
	canAttackNow = onGround && hasLos && targetDist <= engage_dist && !in_bile_interval[client] && can_bile[client];

	// 反逃跑看门狗: 技能冷却/远离目标时持续压上去, 不再让原生 AI 跑回掩体
	Boomer_TickChase(client, target, targetDist, canAttackNow, wasSpraying);

	Action react = Plugin_Continue;
	// 每 tick 转向主目标，为开火与强喷做准备
	if (has_sight && IsValidSurvivor(target) && !in_bile_interval[client] && targetList[client].Length < 1)
	{
		height = self_pos[2] - targetPos[2];
		if (targetDist <= g_hVomitRange.FloatValue)
		{
			ComputeAimAngles(client, target, aim_angles, AimEye);
			if (g_hUpVision.BoolValue)
			{
				if (height == 0.0 || height < 0.0) { aim_angles[0] -= targetDist / (PLAYER_HEIGHT * 0.8); }
				else if (height > 0.0) { aim_angles[0] -= targetDist / (PLAYER_HEIGHT * 1.5); }
			}
			TeleportEntity(client, NULL_VECTOR, aim_angles, NULL_VECTOR);

			if (BOOMER_FORCE_BILE_DEGREE > 0.0 && isInAimOffset(client, target, BOOMER_FORCE_BILE_DEGREE) && !isInBileState[target] && isAbilityUsing)
			{
				if (secondCheckFrame[target] < FORCE_BILE_DELAY_TICKS && !isInBileState[target]) { secondCheckFrame[target]++; }
				else if (!isInBileState[target] && secondCheck(client, target))
				{
					L4D_CTerrorPlayer_OnVomitedUpon(target, client);
					isInBileState[target] = true;
					secondCheckFrame[target] = 0;
				}
			}
		}
	}
	// 旋转补喷：本轮已喷（can_bile=false）且还有待补目标；窗口 = 开火到 z_vomit_interval
	if (targetList[client].Length >= 1 && !can_bile[client] && g_hTurnVision.BoolValue)
	{
		if (bile_frame[client][0] < targetList[client].Length)
		{
			int turnTarget, targetFrame;
			float turnAngle, turnDist;
			turnTarget = targetList[client].Get(bile_frame[client][0], 1);
			turnAngle = targetList[client].Get(bile_frame[client][0], 0);
			if (GetClientAbsOrigin(turnTarget, targetPos) && IsValidSurvivor(turnTarget) && IsPlayerAlive(turnTarget))
			{
				height = self_pos[2] - targetPos[2];
				turnDist = GetVectorDistance(self_pos, targetPos);

				ComputeAimAngles(client, turnTarget, aim_angles, AimEye);
				if (g_hUpVision.BoolValue)
				{
					if (height == 0.0 || height < 0.0) { aim_angles[0] -= turnDist / (PLAYER_HEIGHT * 0.8); }
					else if (height > 0.0) { aim_angles[0] -= turnDist / (PLAYER_HEIGHT * 1.5); }
				}
				TeleportEntity(client, NULL_VECTOR, aim_angles, NULL_VECTOR);

				targetFrame = g_hAllowAutoFrame.BoolValue ? RoundToNearest(turnAngle / TURN_ANGLE_DIVIDE) : BOOMER_TURN_INTERVAL;

				if (BOOMER_FORCE_BILE_DEGREE > 0.0 && g_hAllowAutoFrame.BoolValue && targetFrame == 0)
				{
					L4D_CTerrorPlayer_OnVomitedUpon(turnTarget, client);
					isInBileState[turnTarget] = true;
					secondCheckFrame[turnTarget] = 0;
					bile_frame[client][0] += 1;
					return Plugin_Continue;
				}
				if (bile_frame[client][1] < targetFrame)
				{
					if (BOOMER_FORCE_BILE_DEGREE > 0.0)
					{
						if (secondCheckFrame[turnTarget] < targetFrame && !isInBileState[turnTarget])
						{
							secondCheckFrame[turnTarget]++;
						}
						else if (!isInBileState[turnTarget] && secondCheck(client, turnTarget))
						{
							L4D_CTerrorPlayer_OnVomitedUpon(turnTarget, client);
							isInBileState[turnTarget] = true;
							secondCheckFrame[turnTarget] = 0;
							bile_frame[client][1] = targetFrame;
						}
						else if (isInBileState[turnTarget])
						{
							bile_frame[client][1] = secondCheckFrame[turnTarget] = 0;
							bile_frame[client][0] += 1;
							return Plugin_Continue;
						}
					}
					bile_frame[client][1] += 1;
				}
				else if (bile_frame[client][0] >= targetList[client].Length)
				{
					targetList[client].Clear();
					bile_frame[client][0] = bile_frame[client][1] = 0;
				}
				else
				{
					bile_frame[client][0] += 1;
					bile_frame[client][1] = 0;
				}
			}
			else
			{
				// 目标已死/失效，跳到下一个
				bile_frame[client][0] += 1;
				bile_frame[client][1] = 0;
			}
		}
	}

	// 主动开火：trace 视线判定替代 has_sight，距离放宽到 0.95 倍喷吐距离
	if (canAttackNow)
	{
		buttons |= IN_FORWARD;
		buttons |= IN_ATTACK;
		react = Plugin_Changed;

		// 新一轮：清旧补喷列表与轮转帧，立即进入本轮状态
		if (targetList[client] != null) { targetList[client].Clear(); }
		bile_frame[client][0] = bile_frame[client][1] = 0;
		can_bile[client] = false;
		in_bile_interval[client] = true;

		CreateTimer(g_hVomitInterval.FloatValue, Timer_ResetAbility, GetClientUserId(client));
		CreateTimer(g_hVomitDuration.FloatValue + BILE_WINDOW_EXTRA, Timer_EndBileWindow, GetClientUserId(client));
	}

	// 冷却/无法喷吐时贴近生还者用右键推击输出；被控/倒地的目标保持原有近距离推击逻辑
	bool needShove = (IsClientIncapped(target) || IsSurvivorPinned(target))
		|| (!can_bile[client] || in_bile_interval[client] || wasSpraying);
	if (IsValidSurvivor(target) && needShove && targetDist <= BOOMER_MELEE_SHOVE_DIST && !wasSpraying
		&& FloatAbs(self_pos[2] - targetPos[2]) <= PLAYER_HEIGHT)
	{
		bool shoveVisible = hasLos;
		if (!shoveVisible)
		{
			float target_eye_pos[3];
			GetClientEyePosition(target, target_eye_pos);
			shoveVisible = L4D2_IsVisibleToPlayer(client, TEAM_SURVIVOR, TEAM_INFECTED, 0, target_eye_pos);
		}
		if (shoveVisible)
		{
			static float shoveNow;
			shoveNow = GetGameTime();
			if (g_flBoomerLastShoveTime[client] <= 0.0
				|| shoveNow - g_flBoomerLastShoveTime[client] >= BOOMER_MELEE_SHOVE_INTERVAL)
				g_flBoomerLastShoveTime[client] = shoveNow;
			if (shoveNow - g_flBoomerLastShoveTime[client] <= BOOMER_MELEE_SHOVE_HOLD)
			{
				buttons |= IN_ATTACK2;
				react = Plugin_Changed;
			}
		}
	}

	// ForceBile： Boomer 喷吐上升沿触发一次，范围内可见生还全部强喷；不再依赖 buttons & IN_ATTACK，避免 CD 状态竞争
	if (g_hForceBile.BoolValue && isAbilityUsing && !g_bForceBileFired[client])
	{
		float self_eye_pos[3];
		GetClientEyePosition(client, self_eye_pos);
		g_bForceBileFired[client] = true;
		for (i = 1; i <= MaxClients; i++)
		{
			if (!IsClientInGame(i) || GetClientTeam(i) != TEAM_SURVIVOR || !IsPlayerAlive(i) || isInBileState[i]) { continue; }
			float target_eye_pos[3];
			GetClientEyePosition(i, target_eye_pos);
			if (GetVectorDistance(self_eye_pos, target_eye_pos) > g_hVomitRange.FloatValue) { continue; }
			Handle trace = TR_TraceRayFilterEx(self_eye_pos, target_eye_pos, MASK_VISIBLE, RayType_EndPoint, TR_VomitClientFilter, client);
			if (!TR_DidHit(trace) || TR_GetEntityIndex(trace) == i)
			{
				L4D_CTerrorPlayer_OnVomitedUpon(i, client);
				isInBileState[i] = true;
			}
			delete trace;
		}
	}
	else if (!isAbilityUsing)
	{
		g_bForceBileFired[client] = false;
	}

	if (g_hAllowBhop.BoolValue && has_sight && onGround && ((0.5 * g_hVomitRange.FloatValue) < targetDist && targetDist < 1000.0) && IsValidSurvivor(target))
	{
		GetEntPropVector(client, Prop_Data, "m_vecVelocity", vec_speed);
		cur_speed = GetHorizontalSpeed(vec_speed);
		if (cur_speed > 100.0)
		{
			vel_buffer = CalculateVel(self_pos, targetPos, BOOMER_BHOP_SPEED);
			buttons |= IN_JUMP;
			buttons |= IN_DUCK;
			if (Boomer_DoBhop(client, buttons, vel_buffer))
				react = Plugin_Changed;
		}
	}

	// 反逃跑: 技能冷却/无法开火时直接朝目标方向推进; 冷却贴身时继续压上去并右键输出
	if (g_hBoomerAntiRetreat.BoolValue)
	{
		driven = Boomer_DriveTowardTarget(client, target, targetDist, hasLos, canAttackNow, wasSpraying, buttons, vel, angles);
		if (driven)
			react = Plugin_Changed;
	}
	else if (IsValidSurvivor(target) && targetDist > engage_dist && hasLos)
	{
		// 原有主动逼近（关闭反逃跑时保留）: 超出开火距离且视线通畅时推送移动速度
		vel_buffer = CalculateVel(self_pos, targetPos, CHASE_PUSH_SPEED);
		if (Dont_HitWall_Or_Fall(client, vel_buffer))
		{
			AddVectors(vel, vel_buffer, vel);
			buttons |= IN_FORWARD;
			react = Plugin_Changed;
		}
	}

	if (GetEntityMoveType(client) == MOVETYPE_LADDER)
	{
		buttons &= ~IN_ATTACK;
		buttons &= ~IN_ATTACK2;
		buttons &= ~IN_JUMP;
		buttons &= ~IN_DUCK;
		react = Plugin_Changed;
	}
	return react;
}

// ============================================================
// 反逃跑 / 持续进攻（Boomer）
// ============================================================

stock void Boomer_ResetChaseState(int client)
{
	if (client < 0 || client > MaxClients)
		return;
	g_bBoomerChaseForced[client] = false;
	g_flBoomerLastChaseCmd[client] = 0.0;
	g_flBoomerChaseDist[client] = 0.0;
	g_flBoomerChaseDistTime[client] = 0.0;
	g_flBoomerDriveUntil[client] = 0.0;
	g_flBoomerLastShoveTime[client] = 0.0;
}

stock void resetBoomerChaseCommand(int client)
{
	if (client < 1 || client > MaxClients || !g_bBoomerChaseForced[client])
		return;
	if (IsClientInGame(client) && IsPlayerAlive(client))
		L4D2_CommandABot(client, 0, BOT_CMD_RESET);
	g_bBoomerChaseForced[client] = false;
}

stock bool Boomer_IsUsableTarget(int target)
{
	return IsValidSurvivor(target) && IsPlayerAlive(target);
}

stock int Boomer_FindClosestTarget(int client)
{
	static float pos[3], targetPos[3], dist, bestDist;
	static int best;
	best = 0;
	bestDist = 0.0;
	GetClientAbsOrigin(client, pos);

	// 优先没被控/没倒地的可攻击目标；全都没有时退而求其次选最近的存活生还者
	for (int pass = 0; pass < 2; pass++)
	{
		for (int i = 1; i <= MaxClients; i++)
		{
			if (i == client || !Boomer_IsUsableTarget(i))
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

stock bool Boomer_ResolveTarget(int client, int &target)
{
	target = GetSITarget(client);
	if (Boomer_IsUsableTarget(target))
		return true;
	target = Boomer_FindClosestTarget(client);
	if (!Boomer_IsUsableTarget(target))
	{
		target = 0;
		return false;
	}
	return true;
}

stock void Boomer_ComputeChaseGoal(int client, int target, float goalPos[3])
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
	if (standoff > BOOMER_AGGRO_STOP_DIST)
		standoff = BOOMER_AGGRO_STOP_DIST;
	goalPos[0] += vDir[0] * standoff;
	goalPos[1] += vDir[1] * standoff;
	goalPos[2] = selfPos[2];
}

stock bool Boomer_IssueChaseCommand(int client, float goalPos[3])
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

stock void Boomer_TickChase(int client, int target, float dist, bool canAttackNow, bool wasSpraying)
{
	if (!g_hBoomerAntiRetreat.BoolValue)
		return;

	// 可以喷吐 / 正在喷吐 / 自身处于不能移动的状态: 撤销强制追击，交还原生逻辑
	if (canAttackNow || wasSpraying || !IsAiBoomer(client) || !Boomer_IsUsableTarget(target)
		|| L4D_IsPlayerStaggering(client)
		|| GetEntityMoveType(client) == MOVETYPE_LADDER
		|| GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1)
	{
		resetBoomerChaseCommand(client);
		g_flBoomerChaseDist[client] = dist;
		g_flBoomerChaseDistTime[client] = GetGameTime();
		return;
	}

	static float now;
	now = GetEngineTime();
	if (now - g_flBoomerLastChaseCmd[client] < BOOMER_CHASE_REFRESH)
		return;

	static float goalPos[3];
	Boomer_ComputeChaseGoal(client, target, goalPos);
	g_flBoomerLastChaseCmd[client] = now;
	if (Boomer_IssueChaseCommand(client, goalPos))
		g_bBoomerChaseForced[client] = true;
}

stock bool Boomer_DriveTowardTarget(int client, int target, float dist, bool hasLos, bool canAttackNow, bool wasSpraying,
	int &buttons, float vel[3], float angles[3])
{
	if (!g_hBoomerAntiRetreat.BoolValue || canAttackNow || wasSpraying)
		return false;
	if (!IsAiBoomer(client) || !Boomer_IsUsableTarget(target))
		return false;
	if (L4D_IsPlayerStaggering(client) || GetEntityMoveType(client) != MOVETYPE_WALK)
		return false;
	if (GetEntProp(client, Prop_Data, "m_nWaterLevel") > 1)
		return false;
	// 冷却时已经贴到生还者身边: 站住交给上面的右键推击输出，不再穿过目标
	if (hasLos && dist <= BOOMER_AGGRO_STOP_DIST)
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
	if (now >= g_flBoomerDriveUntil[client])
	{
		// 看 CommandABot 是否真的在缩短距离；没有进展/正在被往回带时才用 usercmd+速度兜底直接推
		if (g_flBoomerChaseDistTime[client] <= 0.0)
		{
			g_flBoomerChaseDist[client] = dist;
			g_flBoomerChaseDistTime[client] = now;
			return false;
		}
		if (dist < g_flBoomerChaseDist[client] - BOOMER_DRIVE_PROGRESS)
		{
			g_flBoomerChaseDist[client] = dist;
			g_flBoomerChaseDistTime[client] = now;
			return false;
		}
		if (dist <= g_flBoomerChaseDist[client] + BOOMER_DRIVE_PROGRESS
			&& now - g_flBoomerChaseDistTime[client] < BOOMER_DRIVE_STUCK_TIME)
			return false;
		g_flBoomerChaseDist[client] = dist;
		g_flBoomerChaseDistTime[client] = now;
		g_flBoomerDriveUntil[client] = now + BOOMER_DRIVE_HOLD;
	}

	static float pushVel[3], curVel[3];
	pushVel = vDir;
	ScaleVector(pushVel, 300.0 / len);
	if (!Dont_HitWall_Or_Fall(client, pushVel))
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

void Boomer_OnActionCreated(BehaviorAction action, int actor, const char[] name)
{
	if (!g_hBoomerAntiRetreat.BoolValue || !IsAiBoomer(actor))
		return;
	if (strcmp(name, "BoomerAssault", false) == 0)
	{
		action.OnUpdatePost = onBoomerAssaultActionPost;
	}
	else if (strcmp(name, "BoomerRetreatToCover", false) == 0 || strcmp(name, "BoomerHide", false) == 0)
	{
		// PostUpdate 才下发追击命令, 否则同帧会被原生逃跑行为下发的 CommandABot 覆盖
		action.OnUpdatePost = onBoomerRetreatActionPost;
	}
}

Action onBoomerRetreatActionPost(BehaviorAction action, int actor, float interval, ActionResult result)
{
	if (!g_hBoomerAntiRetreat.BoolValue || !IsAiBoomer(actor))
		return Plugin_Continue;

	static int target;
	if (!Boomer_ResolveTarget(actor, target))
	{
		resetBoomerChaseCommand(actor);
		return Plugin_Continue;
	}

	static float selfPos[3], targetPos[3], dist;
	static bool hasLos, onGround, wasSpraying, canAttackNow;
	GetClientAbsOrigin(actor, selfPos);
	GetClientAbsOrigin(target, targetPos);
	dist = GetVectorDistance(selfPos, targetPos);
	hasLos = IsVisibleTarget(actor, target);
	onGround = ((GetEntityFlags(actor) & FL_ONGROUND) != 0);
	int ability = GetEntPropEnt(actor, Prop_Send, "m_customAbility");
	wasSpraying = (ability > 0 && GetEntProp(ability, Prop_Send, "m_isSpraying") != 0);
	canAttackNow = onGround && hasLos && dist <= g_hVomitRange.FloatValue * 0.95
		&& !in_bile_interval[actor] && can_bile[actor];

	if (canAttackNow)
	{
		// 技能好了且已经在喷吐距离内: 结束逃跑/躲藏行为, 让攻击逻辑接管
		resetBoomerChaseCommand(actor);
		action.Done();
		return Plugin_Changed;
	}

	Boomer_TickChase(actor, target, dist, canAttackNow, wasSpraying);
	return Plugin_Continue;
}

Action onBoomerAssaultActionPost(BehaviorAction action, int actor, float interval, ActionResult result)
{
	if (!g_hBoomerAntiRetreat.BoolValue || !IsAiBoomer(actor))
		return Plugin_Continue;

	static int target;
	if (!Boomer_ResolveTarget(actor, target))
		return Plugin_Continue;

	static float selfPos[3], targetPos[3], dist;
	GetClientAbsOrigin(actor, selfPos);
	GetClientAbsOrigin(target, targetPos);
	dist = GetVectorDistance(selfPos, targetPos);
	bool hasLos = IsVisibleTarget(actor, target);
	bool onGround = ((GetEntityFlags(actor) & FL_ONGROUND) != 0);
	int ability = GetEntPropEnt(actor, Prop_Send, "m_customAbility");
	bool wasSpraying = (ability > 0 && GetEntProp(ability, Prop_Send, "m_isSpraying") != 0);
	bool canAttackNow = onGround && hasLos && dist <= g_hVomitRange.FloatValue * 0.95
		&& !in_bile_interval[actor] && can_bile[actor];

	// 能攻击时只撤销强制追击，不结束原生攻击行为；冷却时若攻击行为里想后撤则用追击命令压过去
	if (canAttackNow || wasSpraying)
		resetBoomerChaseCommand(actor);
	else
		Boomer_TickChase(actor, target, dist, canAttackNow, wasSpraying);
	return Plugin_Continue;
}

bool secondCheck(int client, int target)
{
	if (!IsAiBoomer(client) || !IsPlayerAlive(client) || !IsValidSurvivor(target) || !IsPlayerAlive(target)) { return false; }

	float selfPos[3] = {0.0}, targetPos[3] = {0.0}, dist;
	GetClientEyePosition(client, selfPos);
	GetClientEyePosition(target, targetPos);
	dist = GetVectorDistance(selfPos, targetPos);
	if (dist > g_hVomitRange.FloatValue || !isInAimOffset(client, target, BOOMER_FORCE_BILE_DEGREE) || isInBileState[target]) { return false; }
	Handle trace = TR_TraceRayFilterEx(selfPos, targetPos, MASK_VISIBLE, RayType_EndPoint, TR_VomitClientFilter, client);
	if (!TR_DidHit(trace) || TR_GetEntityIndex(trace) == target)
	{
		delete trace;
		return true;
	}
	delete trace;
	return false;
}

bool IsVisibleTarget(int client, int target)
{
	if (!IsValidClient(client) || !IsPlayerAlive(client) || !IsValidSurvivor(target) || !IsPlayerAlive(target)) { return false; }
	float self_eye_pos[3], target_eye_pos[3];
	GetClientEyePosition(client, self_eye_pos);
	GetClientEyePosition(target, target_eye_pos);
	bool visible = false;
	Handle trace = TR_TraceRayFilterEx(self_eye_pos, target_eye_pos, MASK_VISIBLE, RayType_EndPoint, TR_VomitClientFilter, client);
	if (!TR_DidHit(trace) || TR_GetEntityIndex(trace) == target) { visible = true; }
	delete trace;
	return visible;
}

bool TR_VomitClientFilter(int entity, int contentsMask, int self)
{
	if (entity > 0 && entity <= MaxClients && isInBileState[entity]) { return false; }
	return entity != self;
}

public Action Timer_ResetAbility(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client > 0 && IsAiBoomer(client) && IsPlayerAlive(client))
	{
		can_bile[client] = true;
		in_bile_interval[client] = false;
		return Plugin_Continue;
	}
	return Plugin_Stop;
}

public Action Timer_EndBileWindow(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client > 0 && IsAiBoomer(client))
	{
		// 补喷窗口结束：清空待补目标与轮转帧；喷吐 CD 由 Timer_ResetAbility 独立管理
		if (targetList[client] != null) { targetList[client].Clear(); }
		bile_frame[client][0] = bile_frame[client][1] = 0;
		return Plugin_Continue;
	}
	return Plugin_Stop;
}

public Action L4D_OnVomitedUpon(int victim, int &attacker, bool &boomerExplosion)
{
	if (victim < 1 || victim > MaxClients || attacker < 1 || attacker > MaxClients)
		return Plugin_Continue;

	isInBileState[victim] = true;

	if (targetList[attacker] == null) { targetList[attacker] = new ArrayList(2); }
	if (!IsAiBoomer(attacker) && targetList[attacker].Length > 1) { return Plugin_Continue; }

	int i;
	float eyePos[3] = {0.0}, targetEyePos[3] = {0.0}, dist, angle;
	GetClientEyePosition(attacker, eyePos);
	for (i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i) || GetClientTeam(i) != TEAM_SURVIVOR || !IsPlayerAlive(i) || isInBileState[i]) { continue; }
		GetClientEyePosition(i, targetEyePos);
		dist = GetVectorDistance(eyePos, targetEyePos);
		if (dist > g_hVomitRange.FloatValue) { continue; }
		Handle trace = TR_TraceRayFilterEx(eyePos, targetEyePos, MASK_VISIBLE, RayType_EndPoint, TR_VomitClientFilter, attacker);

		if (!TR_DidHit(trace) || TR_GetEntityIndex(trace) == i)
		{
			angle = getSelfTargetAngle(attacker, i);
			targetList[attacker].Set(targetList[attacker].Push(angle), i, 1);
		}
		delete trace;
	}
	if (targetList[attacker].Length > 1) { targetList[attacker].Sort(Sort_Ascending, Sort_Float); }
	return Plugin_Continue;
}

bool Dont_HitWall_Or_Fall(int client, float vel[3])
{
	int down_hullray_hitent = -1;
	char down_hullray_hitent_classname[16] = {'\0'};
	float selfpos[3] = {0.0}, resultpos[3] = {0.0}, mins[3] = {0.0}, maxs[3] = {0.0}, hullray_endpos[3] = {0.0}, down_hullray_startpos[3] = {0.0}, down_hullray_endpos[3] = {0.0}, down_hullray_hitpos[3] = {0.0};
	GetClientAbsOrigin(client, selfpos);
	AddVectors(selfpos, vel, resultpos);
	GetClientMins(client, mins);
	GetClientMaxs(client, maxs);
	selfpos[2] += NAV_MESH_HEIGHT;
	resultpos[2] += NAV_MESH_HEIGHT;

	Handle hTrace = TR_TraceHullFilterEx(selfpos, resultpos, mins, maxs, MASK_NPCSOLID_BRUSHONLY, TR_EntityFilter);
	if (TR_DidHit(hTrace))
	{
		TR_GetEndPosition(hullray_endpos, hTrace);
		if (GetVectorDistance(selfpos, hullray_endpos) <= NAV_MESH_HEIGHT)
		{
			delete hTrace;
			return false;
		}
	}
	delete hTrace;
	resultpos[2] -= NAV_MESH_HEIGHT;

	down_hullray_startpos = resultpos;
	CopyVectors(down_hullray_startpos, down_hullray_endpos);
	down_hullray_endpos[2] -= 100000.0;
	Handle hDownTrace = TR_TraceHullFilterEx(down_hullray_startpos, down_hullray_endpos, mins, maxs, MASK_NPCSOLID_BRUSHONLY, TR_EntityFilter);
	if (TR_DidHit(hDownTrace))
	{
		TR_GetEndPosition(down_hullray_hitpos, hDownTrace);

		if (FloatAbs(down_hullray_startpos[2] - down_hullray_hitpos[2]) > FALL_DETECT_HEIGHT)
		{
			delete hDownTrace;
			return false;
		}
		down_hullray_hitent = TR_GetEntityIndex(hDownTrace);
		GetEdictClassname(down_hullray_hitent, down_hullray_hitent_classname, sizeof(down_hullray_hitent_classname));
		if (strcmp(down_hullray_hitent_classname, "trigger_hurt") == 0)
		{
			delete hDownTrace;
			return false;
		}
		delete hDownTrace;
		return true;
	}
	delete hDownTrace;
	return false;
}

bool TR_EntityFilter(int entity, int mask)
{
	if (entity > 0 && entity <= MaxClients) { return false; }
	else
	{
		char classname[32] = {'\0'};
		GetEdictClassname(entity, classname, sizeof(classname));
		if (strcmp(classname, "infected") == 0 || strcmp(classname, "witch") == 0 || strcmp(classname, "prop_physics") == 0 || strcmp(classname, "tank_rock") == 0) { return false; }
	}
	return true;
}

bool Boomer_DoBhop(int client, int &buttons, float vec[3])
{
	if (buttons & IN_FORWARD || buttons & IN_MOVELEFT || buttons & IN_MOVERIGHT) { if (Boomer_ClientPush(client, vec)) { return true; } }
	return false;
}

bool Boomer_ClientPush(int client, float vec[3])
{
	float curvel[3] = {0.0};
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", curvel);
	AddVectors(curvel, vec, curvel);
	if (Dont_HitWall_Or_Fall(client, curvel))
	{
		if (GetVectorLength(curvel) <= 250.0)
		{
			NormalizeVector(curvel, curvel);
			ScaleVector(curvel, 251.0);
		}
		TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, curvel);
		return true;
	}
	return false;
}

static bool isInAimOffset(int attacker, int target, float offset)
{
	if (!IsAiBoomer(attacker) || !IsPlayerAlive(attacker) || !IsValidSurvivor(target) || !IsPlayerAlive(target)) { return false; }
	float angle = getSelfTargetAngle(attacker, target);
	return angle != -1.0 && angle <= offset;
}

static float getSelfTargetAngle(int attacker, int target)
{
	if (!IsAiBoomer(attacker) || !IsPlayerAlive(attacker) || !IsValidSurvivor(target) || !IsPlayerAlive(target)) { return -1.0; }
	float selfEyePos[3], targetEyePos[3], resultPos[3], selfEyeVector[3];

	GetClientEyePosition(attacker, selfEyePos);
	GetClientEyePosition(target, targetEyePos);
	selfEyePos[2] = targetEyePos[2] = 0.0;
	MakeVectorFromPoints(selfEyePos, targetEyePos, resultPos);
	NormalizeVector(resultPos, resultPos);

	GetClientEyeAngles(attacker, selfEyePos);
	selfEyePos[0] = selfEyePos[2] = 0.0;
	GetAngleVectors(selfEyePos, selfEyeVector, NULL_VECTOR, NULL_VECTOR);
	NormalizeVector(selfEyeVector, selfEyeVector);
	float dot = GetVectorDotProduct(selfEyeVector, resultPos);
	if (dot > 1.0) { dot = 1.0; }
	else if (dot < -1.0) { dot = -1.0; }
	return RadToDeg(ArcCosine(dot));
}