#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <left4dhooks>

#define TEAM_SURVIVOR 2
#define TEAM_INFECTED 3
#define MAX_CLIENTS (MAXPLAYERS + 1)

#define Z_SMOKER 1
#define Z_BOOMER 2
#define Z_HUNTER 3
#define Z_SPITTER 4
#define Z_JOCKEY 5
#define Z_CHARGER 6
#define Z_TANK 8

#define PLUGIN_VERSION "1.8.1"

#define JUMP_LIFT_SPEED 270.0
#define CHECK_TIMER_INTERVAL 0.1

// Tank 投石动画序列（下勾 / 单手举过头顶 / 低抛 / 双手举过头顶）
#define TANK_SEQ_THROW_UNDERCUT 48
#define TANK_SEQ_THROW_ONEHAND 49
#define TANK_SEQ_THROW_UNDERHAND 50
#define TANK_SEQ_THROW_TWOHAND 51

enum UnstuckState
{
	STATE_IDLE = 0,
	STATE_JUMP
};

ConVar g_cvEnable;
ConVar g_cvDebug;
ConVar g_cvCheckInterval;
ConVar g_cvStuckTime;
ConVar g_cvMoveDist;
ConVar g_cvJumpHold;
ConVar g_cvIncludeTank;
ConVar g_cvRetryDelay;
ConVar g_cvJumpSpeed;

float g_fLastPoll = 0.0;

UnstuckState g_eState[MAX_CLIENTS];

// 卡住采样（纯坐标判定）
bool g_bTrackSet[MAX_CLIENTS];
float g_fAnchor[MAX_CLIENTS][3];
float g_fStillSince[MAX_CLIENTS];
float g_fNextCycleAt[MAX_CLIENTS];
int g_iFailedCycles[MAX_CLIENTS];
float g_fActionDeadline[MAX_CLIENTS];
float g_fTankThrowBusyUntil[MAX_CLIENTS];
float g_fSmokerTongueBusyUntil[MAX_CLIENTS];

// 连跳式大跳
float g_fJumpStartAt[MAX_CLIENTS];
float g_fJumpUntil[MAX_CLIENTS];
float g_fJumpYaw[MAX_CLIENTS];
float g_fJumpSpeed[MAX_CLIENTS];
int g_iJumpLiftTry[MAX_CLIENTS];

public Plugin myinfo =
{
	name = "[L4D2] SI Unstuck",
	author = "L4D2-Plugins",
	description = "特感 Bot 卡住时像连跳一样大跳一下脱困",
	version = PLUGIN_VERSION,
	url = ""
};

public void OnPluginStart()
{
	g_cvEnable = CreateConVar("si_unstuck_enable", "1", "启用特感防卡死（0=关闭，1=开启）", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_cvDebug = CreateConVar("si_unstuck_debug", "0", "在服务端控制台输出调试信息（0=关闭，1=开启）", FCVAR_NONE, true, 0.0, true, 1.0);
	g_cvCheckInterval = CreateConVar("si_unstuck_check_interval", "0.2", "卡住检测间隔（秒）", FCVAR_NONE, true, 0.05, true, 1.0);
	g_cvStuckTime = CreateConVar("si_unstuck_stuck_time", "1.0", "特感原地不动多久后判定为卡住（秒）", FCVAR_NONE, true, 0.2, true, 15.0);
	g_cvMoveDist = CreateConVar("si_unstuck_move_dist", "30.0", "水平位移超过多少算已恢复移动（游戏单位）", FCVAR_NONE, true, 8.0, true, 128.0);
	g_cvJumpHold = CreateConVar("si_unstuck_jump_hold", "0.16", "大跳时按住前跳的时长（秒）", FCVAR_NONE, true, 0.05, true, 0.5);
	g_cvIncludeTank = CreateConVar("si_unstuck_include_tank", "1", "是否也处理 Tank Bot（默认 1=包含 Tank，0=只处理六种常规特感）", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_cvRetryDelay = CreateConVar("si_unstuck_retry_delay", "0.5", "一次大跳仍失败后的重试等待（秒），连续失败会逐步延长", FCVAR_NONE, true, 0.5, true, 10.0);
	g_cvJumpSpeed = CreateConVar("si_unstuck_jump_speed", "150.0", "连跳式大跳的水平初速度（单位/秒）", FCVAR_NONE, true, 150.0, true, 800.0);

	//AutoExecConfig(true, "l4d_si_unstuck");

	HookEvent("player_death", Event_PlayerDeath);
	HookEvent("player_spawn", Event_PlayerSpawn);
	HookEvent("round_start", Event_RoundStart);
	HookEvent("round_end", Event_RoundEnd);

	RegAdminCmd("sm_siunstuck", Command_SIUnstuck, ADMFLAG_GENERIC, "让指定 AI 特感立即执行一次脱困；不填参数查看状态");

	CreateTimer(CHECK_TIMER_INTERVAL, Timer_Think, 0, TIMER_REPEAT);
}

public void OnPluginEnd()
{
	CancelAllActions();
}

public void OnMapEnd()
{
	CancelAllActions();
	ResetAllClients();
}

public void OnMapStart()
{
	ResetAllClients();
}

public void OnClientDisconnect(int client)
{
	ResetClient(client);
}

// ============================================================================
// 卡住检测与状态机
// ============================================================================

public Action Timer_Think(Handle timer)
{
	if (!g_cvEnable.BoolValue)
		return Plugin_Continue;

	float now = GetGameTime();
	float interval = g_cvCheckInterval.FloatValue;
	if (now - g_fLastPoll < interval)
		return Plugin_Continue;
	g_fLastPoll = now;

	for (int client = 1; client <= MaxClients; client++)
	{
		if (!IsClientInGame(client))
			continue;

		UnstuckState state = g_eState[client];

		// 大跳进行中由 OnPlayerRunCmd 逐帧推进；这里只做异常兜底
		if (state == STATE_JUMP)
		{
			if (now > g_fActionDeadline[client] + 0.5)
			{
				if (!IsBaseEligible(client))
					CancelAction(client);
				else
					FinishJump(client);
			}
			continue;
		}

		if (!CanSampleClient(client))
		{
			ResetTracking(client, now);
			continue;
		}

		float pos[3];
		GetClientAbsOrigin(client, pos);

		// STATE_IDLE：持续采样位置
		if (!g_bTrackSet[client])
			SetAnchor(client, pos, now);

		float moved = HorizontalDistance(pos, g_fAnchor[client]);
		if (moved >= g_cvMoveDist.FloatValue)
		{
			SetAnchor(client, pos, now);
			g_iFailedCycles[client] = 0;
			g_fNextCycleAt[client] = 0.0;
		}

		if (now - g_fStillSince[client] < g_cvStuckTime.FloatValue)
			continue;

		if (now < g_fNextCycleAt[client])
			continue;

		// Jockey/Hunter 撞障碍物会反复起跳：空中仍累计静止时间，但只在落地帧确认并出手，
		// 避免把正常的飞扑/位移跳跃当成卡住，也避免因 FL_ONGROUND 导致采样计时被不断清零。
		if (!(GetEntityFlags(client) & FL_ONGROUND))
			continue;

		// 纯坐标判定：水平位移超过阈值会重置锚点；持续原地不动达到时间即判定卡住，不使用 trace / 速度判定
		DebugMsg("client %d stuck (stationary=%.2fs) -> big jump", client, now - g_fStillSince[client]);
		if (!BeginJump(client, pos))
		{
			DebugMsg("client %d big jump failed to start", client);
			g_iFailedCycles[client]++;
			ScheduleRetry(client, now, pos);
		}
	}

	return Plugin_Continue;
}

static void SetAnchor(int client, const float pos[3], float now)
{
	g_bTrackSet[client] = true;
	g_fAnchor[client][0] = pos[0];
	g_fAnchor[client][1] = pos[1];
	g_fAnchor[client][2] = pos[2];
	g_fStillSince[client] = now;
}

static void ResetTracking(int client, float now)
{
	g_bTrackSet[client] = false;
	g_fStillSince[client] = now;
	g_fAnchor[client][0] = 0.0;
	g_fAnchor[client][1] = 0.0;
	g_fAnchor[client][2] = 0.0;
}

static void ScheduleRetry(int client, float now, const float pos[3])
{
	g_eState[client] = STATE_IDLE;
	SetAnchor(client, pos, now);

	int cappedFails = (g_iFailedCycles[client] > 4 ? 4 : g_iFailedCycles[client]);
	float delay = g_cvRetryDelay.FloatValue * (1.0 + 0.4 * float(cappedFails));
	g_fNextCycleAt[client] = now + delay;

	float stuckTime = g_cvStuckTime.FloatValue;
	g_fStillSince[client] = now - stuckTime + delay;
	if (g_fStillSince[client] > now)
		g_fStillSince[client] = now;
}

// ============================================================================
// 连跳式大跳：参考连跳做法，只给水平初速度 + 真实 IN_JUMP/IN_DUCK，不改位置
// ============================================================================

static bool BeginJump(int client, const float pos[3])
{
	if (g_eState[client] != STATE_IDLE)
		return false;

	if (!CanTrackClient(client))
		return false;

	float yaw = GetPreferredYaw(client, pos);
	g_fJumpYaw[client] = yaw;
	g_fJumpSpeed[client] = g_cvJumpSpeed.FloatValue;

	float now = GetGameTime();
	g_fJumpStartAt[client] = now;
	g_fJumpUntil[client] = now + g_cvJumpHold.FloatValue;
	g_fActionDeadline[client] = g_fJumpUntil[client];
	g_iJumpLiftTry[client] = 0;
	g_eState[client] = STATE_JUMP;

	float ang[3];
	ang[0] = 0.0;
	ang[1] = yaw;
	ang[2] = 0.0;

	float rad = DegToRad(yaw);
	float velocity[3];
	velocity[0] = Cosine(rad) * g_fJumpSpeed[client];
	velocity[1] = Sine(rad) * g_fJumpSpeed[client];
	velocity[2] = 0.0;
	// 只写入速度和朝向，不移动坐标；真正的起跳由 OnPlayerRunCmd 的 IN_JUMP 交给引擎物理
	TeleportEntity(client, NULL_VECTOR, ang, velocity);

	DebugMsg("client %d big jump: yaw=%.0f speed=%.0f", client, yaw, g_fJumpSpeed[client]);
	return true;
}

static void FinishJump(int client)
{
	if (g_eState[client] != STATE_JUMP)
		return;

	g_eState[client] = STATE_IDLE;
	g_fActionDeadline[client] = 0.0;
	ResetTracking(client, GetGameTime());
}

// ============================================================================
// OnPlayerRunCmd：把连跳式输入和水平速度交给引擎物理
// ============================================================================

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon)
{
	if (client <= 0 || client > MaxClients)
		return Plugin_Continue;

	UnstuckState state = g_eState[client];
	if (state == STATE_JUMP)
		return TickJump(client, buttons, vel, angles);

	return Plugin_Continue;
}

static Action TickJump(int client, int &buttons, float vel[3], float angles[3])
{
	float now = GetGameTime();

	if (!IsBaseEligible(client) || IsBusySI(client))
	{
		CancelAction(client);
		return Plugin_Continue;
	}

	if (now > g_fJumpUntil[client])
	{
		FinishJump(client);
		return Plugin_Continue;
	}

	float yaw = g_fJumpYaw[client];
	angles[0] = 0.0;
	angles[1] = yaw;
	angles[2] = 0.0;

	// 连跳式输入：前 + 跳 + 蹲，配合水平速度打出一记大跳
	buttons &= ~(IN_BACK | IN_MOVELEFT | IN_MOVERIGHT | IN_ATTACK | IN_ATTACK2);
	buttons |= IN_FORWARD | IN_JUMP | IN_DUCK;
	vel[0] = g_fJumpSpeed[client];
	vel[1] = 0.0;

	float rad = DegToRad(yaw);
	float targetX = Cosine(rad) * g_fJumpSpeed[client];
	float targetY = Sine(rad) * g_fJumpSpeed[client];

	float absVel[3];
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", absVel);
	absVel[0] = targetX;
	absVel[1] = targetY;

	float elapsed = now - g_fJumpStartAt[client];
	// 正常按跳没离地时兜底：先直接推竖直速度，再不行用 base velocity
	if ((GetEntityFlags(client) & FL_ONGROUND) && elapsed >= 0.07)
	{
		if (g_iJumpLiftTry[client] == 0)
		{
			absVel[2] = JUMP_LIFT_SPEED;
			TeleportEntity(client, NULL_VECTOR, angles, absVel);
			g_iJumpLiftTry[client] = 1;
		}
		else if (g_iJumpLiftTry[client] == 1)
		{
			float baseVel[3] = {0.0, 0.0, JUMP_LIFT_SPEED};
			SetEntPropVector(client, Prop_Data, "m_vecBaseVelocity", baseVel);
			g_iJumpLiftTry[client] = 2;
		}
	}
	else
	{
		// 只保持水平初速度，不平移坐标，竖直方向完全交给引擎跳跃/重力
		TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, absVel);
	}

	return Plugin_Changed;
}

// ============================================================================
// 资格判定与方向选择
// ============================================================================

static bool IsBaseEligible(int client)
{
	if (client <= 0 || client > MaxClients)
		return false;
	if (!IsClientInGame(client) || !IsPlayerAlive(client) || !IsFakeClient(client))
		return false;
	if (GetClientTeam(client) != TEAM_INFECTED)
		return false;

	int zClass = GetEntProp(client, Prop_Send, "m_zombieClass");
	if (zClass >= Z_SMOKER && zClass <= Z_CHARGER)
	{
		// 六种常规特感
	}
	else if (zClass == Z_TANK && g_cvIncludeTank.BoolValue)
	{
		// 可选 Tank
	}
	else
	{
		return false;
	}

	if (GetEntProp(client, Prop_Send, "m_isGhost", 1) != 0)
		return false;

	return true;
}

static bool IsBusySI(int client)
{
	if (GetEntPropEnt(client, Prop_Send, "m_tongueVictim") > 0)
		return true;
	if (GetEntPropEnt(client, Prop_Send, "m_jockeyVictim") > 0)
		return true;
	if (GetEntPropEnt(client, Prop_Send, "m_pounceVictim") > 0)
		return true;
	if (GetEntPropEnt(client, Prop_Send, "m_pummelVictim") > 0)
		return true;
	if (GetEntPropEnt(client, Prop_Send, "m_carryVictim") > 0)
		return true;

	// 被拍飞/硬直期间不要抢动作
	if (GetEntPropFloat(client, Prop_Send, "m_staggerTimer", 1) > GetGameTime())
		return true;

	// Charger 冲撞途中不打断
	if (GetEntProp(client, Prop_Send, "m_zombieClass") == Z_CHARGER)
	{
		int ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
		if (ability > 0 && IsValidEntity(ability))
		{
			char cls[32];
			if (GetEntityClassname(ability, cls, sizeof(cls)) && StrEqual(cls, "ability_charge"))
			{
				if (view_as<bool>(GetEntProp(ability, Prop_Send, "m_isCharging")))
					return true;
			}
		}
	}

	// Smoker 吐舌全程（出舌飞行 / 拉人 / 断舌回收）不打断，也不参与卡住判定
	if (GetEntProp(client, Prop_Send, "m_zombieClass") == Z_SMOKER)
	{
		if (GetGameTime() < g_fSmokerTongueBusyUntil[client])
			return true;

		int ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
		if (ability > 0 && IsValidEntity(ability))
		{
			char cls[32];
			if (GetEntityClassname(ability, cls, sizeof(cls)) && StrEqual(cls, "ability_tongue"))
			{
				// m_tongueState: 0=未使用, 1=空放, 2=舌头飞行中, 3=拉人中, 4=舌头被打断/回收
				int tongueState = 0;
				if (HasEntProp(ability, Prop_Send, "m_tongueState"))
					tongueState = GetEntProp(ability, Prop_Send, "m_tongueState");
				else if (HasEntProp(ability, Prop_Data, "m_tongueState"))
					tongueState = GetEntProp(ability, Prop_Data, "m_tongueState");

				if (tongueState > 0)
					return true;
			}
		}
	}

	// Tank 投石期间跳过检测
	if (GetEntProp(client, Prop_Send, "m_zombieClass") == Z_TANK)
	{
		if (GetGameTime() < g_fTankThrowBusyUntil[client])
			return true;

		int seq = GetEntProp(client, Prop_Send, "m_nSequence");
		if (seq >= TANK_SEQ_THROW_UNDERCUT && seq <= TANK_SEQ_THROW_TWOHAND)
			return true;
	}

	return false;
}

// Smoker 舌头发射瞬间补一段忙碌窗口，兜底 m_tongueState 尚未切换的帧
public Action L4D_ActivateAbility_Smoker(int client, int ability)
{
	if (client > 0 && client <= MaxClients)
		g_fSmokerTongueBusyUntil[client] = GetGameTime() + 0.4;

	return Plugin_Continue;
}

// Tank 投石全程（抓石头 → 举起 → 扔出）不打断，也不参与卡住判定
public Action L4D_OnCThrowActivate(int ability)
{
	if (ability > 0 && IsValidEntity(ability))
	{
		int tank = GetEntPropEnt(ability, Prop_Data, "m_hOwnerEntity");
		if (tank > 0 && tank <= MaxClients)
			g_fTankThrowBusyUntil[tank] = GetGameTime() + 0.8;
	}
	return Plugin_Continue;
}

public Action L4D_TankRock_OnRelease(int tank, int rock, float vecPos[3], float vecAng[3], float vecVel[3], float vecRot[3])
{
	if (tank > 0 && tank <= MaxClients)
		g_fTankThrowBusyUntil[tank] = GetGameTime() + 1.0;

	return Plugin_Continue;
}

static bool CanSampleClient(int client)
{
	if (!IsBaseEligible(client))
		return false;
	if (IsBusySI(client))
		return false;
	if (GetEntityMoveType(client) != MOVETYPE_WALK)
		return false;
	if (FindNearestSurvivor(client) == -1)
		return false;
	return true;
}

static bool CanTrackClient(int client)
{
	if (!CanSampleClient(client))
		return false;
	if (!(GetEntityFlags(client) & FL_ONGROUND))
		return false;
	return true;
}

static int FindNearestSurvivor(int client)
{
	float origin[3];
	GetClientAbsOrigin(client, origin);

	int best = -1;
	float bestDist = 0.0;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (i == client || !IsClientInGame(i) || !IsPlayerAlive(i))
			continue;
		if (GetClientTeam(i) != TEAM_SURVIVOR)
			continue;

		float pos[3];
		GetClientAbsOrigin(i, pos);
		float dx = pos[0] - origin[0];
		float dy = pos[1] - origin[1];
		float dist = dx * dx + dy * dy;

		if (best == -1 || dist < bestDist)
		{
			best = i;
			bestDist = dist;
		}
	}

	return best;
}

static bool GetNearestSurvivorYaw(int client, const float origin[3], float &yaw)
{
	int target = FindNearestSurvivor(client);
	if (target == -1)
		return false;

	float targetPos[3];
	GetClientAbsOrigin(target, targetPos);
	float dir[3];
	dir[0] = targetPos[0] - origin[0];
	dir[1] = targetPos[1] - origin[1];
	dir[2] = 0.0;

	if (dir[0] * dir[0] + dir[1] * dir[1] < 1.0)
	{
		float eye[3];
		GetClientEyeAngles(client, eye);
		yaw = eye[1];
		return true;
	}

	float ang[3];
	GetVectorAngles(dir, ang);
	yaw = FixYaw(ang[1]);
	return true;
}

static float GetPreferredYaw(int client, const float origin[3])
{
	float yaw;
	if (GetNearestSurvivorYaw(client, origin, yaw))
		return yaw;

	float eye[3];
	GetClientEyeAngles(client, eye);
	return FixYaw(eye[1]);
}

// ============================================================================
// 状态清理与管理命令
// ============================================================================

static void ResetClient(int client)
{
	g_eState[client] = STATE_IDLE;
	g_bTrackSet[client] = false;
	g_fStillSince[client] = 0.0;
	g_fNextCycleAt[client] = 0.0;
	g_iFailedCycles[client] = 0;
	g_fActionDeadline[client] = 0.0;
	g_fTankThrowBusyUntil[client] = 0.0;
	g_fSmokerTongueBusyUntil[client] = 0.0;
	g_iJumpLiftTry[client] = 0;
	g_fJumpStartAt[client] = 0.0;
	g_fJumpUntil[client] = 0.0;
	g_fJumpYaw[client] = 0.0;
	g_fJumpSpeed[client] = 0.0;
	g_fAnchor[client][0] = 0.0;
	g_fAnchor[client][1] = 0.0;
	g_fAnchor[client][2] = 0.0;
}

static void ResetAllClients()
{
	for (int i = 1; i <= MaxClients; i++)
		ResetClient(i);
	g_fLastPoll = 0.0;
}

static void CancelAction(int client)
{
	g_eState[client] = STATE_IDLE;
	g_fActionDeadline[client] = 0.0;
	g_iJumpLiftTry[client] = 0;
	ResetTracking(client, GetGameTime());
}

static void CancelAllActions()
{
	for (int i = 1; i <= MaxClients; i++)
	{
		if (g_eState[i] == STATE_JUMP)
			CancelAction(i);
	}
}

static void ForceStartJump(int client)
{
	if (g_eState[client] == STATE_JUMP)
		return;

	g_eState[client] = STATE_IDLE;
	g_fNextCycleAt[client] = 0.0;
	g_iFailedCycles[client] = 0;

	float pos[3];
	GetClientAbsOrigin(client, pos);

	BeginJump(client, pos);
}

public Action Command_SIUnstuck(int admin, int args)
{
	if (args < 1)
	{
		int count = 0;
		for (int i = 1; i <= MaxClients; i++)
		{
			if (!IsBaseEligible(i))
				continue;
			count++;
			float stuckFor = (g_bTrackSet[i] ? GetGameTime() - g_fStillSince[i] : 0.0);
			ReplyToCommand(admin, "[SI Unstuck] #%d 职业=%d 状态=%d 静止=%.1fs 连续失败=%d",
				i, GetEntProp(i, Prop_Send, "m_zombieClass"), view_as<int>(g_eState[i]), stuckFor, g_iFailedCycles[i]);
		}
		if (count == 0)
			ReplyToCommand(admin, "[SI Unstuck] 当前没有可处理的 AI 特感。用法: sm_siunstuck <#userid|名字|@all>");
		return Plugin_Handled;
	}

	char pattern[64];
	GetCmdArg(1, pattern, sizeof(pattern));

	if (StrEqual(pattern, "@all") || StrEqual(pattern, "@bots"))
	{
		int forced = 0;
		for (int i = 1; i <= MaxClients; i++)
		{
			if (!CanTrackClient(i))
				continue;
			ForceStartJump(i);
			forced++;
		}
		ReplyToCommand(admin, "[SI Unstuck] 已强制 %d 个可处理的 AI 特感脱困。", forced);
		return Plugin_Handled;
	}

	int target = ResolveTarget(pattern);
	if (target == -1)
	{
		ReplyToCommand(admin, "[SI Unstuck] 找不到目标: %s", pattern);
		return Plugin_Handled;
	}

	if (!CanTrackClient(target))
	{
		ReplyToCommand(admin, "[SI Unstuck] 目标不是可处理的 AI 特感（须存活、非幽灵、未控制生还者且在地面）。");
		return Plugin_Handled;
	}

	if (g_eState[target] == STATE_JUMP)
	{
		ReplyToCommand(admin, "[SI Unstuck] 目标正在进行大跳。");
		return Plugin_Handled;
	}

	ForceStartJump(target);
	ReplyToCommand(admin, "[SI Unstuck] 已强制目标 #%d 执行脱困。", target);
	return Plugin_Handled;
}

static int ResolveTarget(const char[] pattern)
{
	if (pattern[0] == '#')
		return GetClientOfUserId(StringToInt(pattern[1]));

	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i))
			continue;
		char name[MAX_NAME_LENGTH];
		GetClientName(i, name, sizeof(name));
		if (StrContains(name, pattern, false) != -1)
			return i;
	}

	return -1;
}

// ============================================================================
// 事件
// ============================================================================

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client > 0 && client <= MaxClients)
		CancelAction(client);
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client > 0 && client <= MaxClients)
	{
		if (g_eState[client] != STATE_IDLE)
			CancelAction(client);
		ResetClient(client);
	}
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	CancelAllActions();
	ResetAllClients();
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
	CancelAllActions();
}

// ============================================================================
// 工具函数
// ============================================================================

static float HorizontalDistance(const float a[3], const float b[3])
{
	float dx = a[0] - b[0];
	float dy = a[1] - b[1];
	return SquareRoot(dx * dx + dy * dy);
}

static float FixYaw(float yaw)
{
	while (yaw > 180.0)
		yaw -= 360.0;
	while (yaw <= -180.0)
		yaw += 360.0;
	return yaw;
}

static void DebugMsg(const char[] fmt, any ...)
{
	if (!g_cvDebug.BoolValue)
		return;

	char buffer[256];
	VFormat(buffer, sizeof(buffer), fmt, 2);
	PrintToServer("[L4D SI Unstuck] %s", buffer);
}
