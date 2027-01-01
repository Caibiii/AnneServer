/**
 * core.sp —— 公共层
 *
 * 合并后各特感模块共用的常量、枚举、特感类判定与工具函数。
 * 约定：
 *   - 只放跨模块复用的东西，单一模块专用的 helper 放回各自模块文件；
 *   - 新增共用 helper 前先搜一遍，避免再出现以前“每个插件各抄一份”的情况。
 */

#if defined _l4d2_si_ai_suite_core_included
    #endinput
#endif
#define _l4d2_si_ai_suite_core_included

#define CVAR_FLAGS          FCVAR_NOTIFY
#define PLAYER_HEIGHT       72.0
#define OBSTACLE_HEIGHT     18.0

// 特感类型（与 m_zombieClass 一致；匿名 enum：常量可直接与 GetInfectedClass() 的 int 比较，不会产生 tag mismatch）
enum
{
	L4D2Infected_Smoker = 1,
	L4D2Infected_Boomer,
	L4D2Infected_Hunter,
	L4D2Infected_Spitter,
	L4D2Infected_Jockey,
	L4D2Infected_Charger,
	L4D2Infected_Witch,
	L4D2Infected_Tank
};

// 瞄准点类型（Tank / Boomer / Hunter 共用）
enum AimType
{
	AimEye,
	AimBody,
	AimChest
};

// 通用延迟 / 状态槽：DelayStart / DelayExpired + SetState / GetState
float g_fDelay[MAXPLAYERS + 1][8];
int   g_iState[MAXPLAYERS + 1][8];

// 插件是否在服务器启动后才加载（main 的 AskPluginLoad2 写入，各模块初始化时读取）
bool g_bLateLoad;

// 跨模块共享的 SDKCall：CTerrorPlayer::GetRunTopSpeed（Smoker 与 Charger 共用，只加载一次）
Handle g_hSdkGetRunTopSpeed;

// 统一 gamedata 文件：gamedata/ai_suite.txt（Smoker / Charger / 目标选择 共用的全部签名、偏移、构造器、detour）
#define GAMEDATA "ai_suite"
GameData g_hSuiteGameData;

// 由 main 的 OnAllPluginsLoaded 调用一次，各模块直接使用 g_hSuiteGameData
stock void Core_LoadGameData()
{
	char path[PLATFORM_MAX_PATH];
	BuildPath(Path_SM, path, sizeof(path), "gamedata/%s.txt", GAMEDATA);
	if (!FileExists(path))
		SetFailState("Missing required gamedata file: %s", path);

	g_hSuiteGameData = new GameData(GAMEDATA);
	if (g_hSuiteGameData == null)
		SetFailState("Failed to load gamedata file: %s", path);
}

// Hunter 起跳排队标记（hunter.sp 写入，hardsi.sp 在刷出时重置）
bool g_bHasQueuedLunge[MAXPLAYERS + 1];

// =========================================================================
// 特感类判定：有效、存活、bot、非 ghost、非倒地
// =========================================================================
stock bool IsAiInfectedClass(int client, int zombieClass)
{
	return IsValidInfected(client)
		&& IsFakeClient(client)
		&& IsPlayerAlive(client)
		&& GetInfectedClass(client) == zombieClass
		&& !IsClientIncapped(client)
		&& !IsInGhostState(client);
}

stock bool IsAiSmoker(int client)  { return IsAiInfectedClass(client, ZC_SMOKER); }
stock bool IsAiBoomer(int client)  { return IsAiInfectedClass(client, ZC_BOOMER); }
stock bool IsAiHunter(int client)  { return IsAiInfectedClass(client, ZC_HUNTER); }
stock bool IsAiSpitter(int client) { return IsAiInfectedClass(client, ZC_SPITTER); }
stock bool IsAiJockey(int client)  { return IsAiInfectedClass(client, ZC_JOCKEY); }
stock bool IsAiCharger(int client) { return IsAiInfectedClass(client, ZC_CHARGER); }
stock bool IsAiTank(int client)    { return IsAiInfectedClass(client, ZC_TANK); }

// =========================================================================
// 生还者通用判定
// =========================================================================
stock bool IsSurvivor(int client)
{
	return IsValidClient(client) && GetClientTeam(client) == TEAM_SURVIVOR;
}

stock bool IsIncapped(int client)
{
	if (!IsValidClient(client) || !IsPlayerAlive(client))
		return false;
	return view_as<bool>(GetEntProp(client, Prop_Send, "m_isIncapacitated"));
}

// 生还者正被任意特感控制（舌 / 扑 / 拎 / 捶 / 骑）
stock bool IsSurvivorPinned(int client)
{
	if (!IsValidClient(client) || !IsPlayerAlive(client))
		return false;
	return GetEntPropEnt(client, Prop_Send, "m_tongueOwner") > 0
		|| GetEntPropEnt(client, Prop_Send, "m_pounceAttacker") > 0
		|| GetEntPropEnt(client, Prop_Send, "m_carryAttacker") > 0
		|| GetEntPropEnt(client, Prop_Send, "m_pummelAttacker") > 0
		|| GetEntPropEnt(client, Prop_Send, "m_jockeyAttacker") > 0;
}

// =========================================================================
// 基础工具
// =========================================================================
// 水平速度（避免每帧调用 Pow 的额外开销）
stock float GetHorizontalSpeed(const float velocity[3])
{
	return SquareRoot(velocity[0] * velocity[0] + velocity[1] * velocity[1]);
}

stock float GetHorizontalDistance(const float a[3], const float b[3])
{
	float dx = a[0] - b[0];
	float dy = a[1] - b[1];
	return SquareRoot(dx * dx + dy * dy);
}

// 统一获取非 Tank 特感当前目标：由 target.sp（原 l4d_target_override 精简版）的
// BossZombiePlayerBot::ChooseVictim detour 维护，这里直接读内部状态，不再依赖外部插件。
// Tank 不走这里（tank_ai.sp 的 TankAI_OnChooseVictim 负责）。
stock int GetSITarget(int client)
{
	if (!IsValidClient(client))
		return 0;

	int target = Target_GetVictim(client);
	if (!IsValidSurvivor(target) || !IsPlayerAlive(target))
		return 0;
	return target;
}

stock int GetAnyValidClient()
{
	for (int client = 1; client <= MaxClients; client++)
	{
		if (IsClientConnected(client) && IsClientInGame(client))
			return client;
	}
	return -1;
}

stock void CheatCommand(const char[] command, const char[] argument1 = "", const char[] argument2 = "")
{
	if (GetCommandFlags(command) == INVALID_FCVAR_FLAGS)
		return;

	// 只使用已连接且在游戏中的客户端执行；没有就直接跳过。
	// 不能回退到 CreateFakeClient 后立刻 SetUserFlagBits：新 fake client 下一帧才连上，
	// 会抛 "Client X is not connected"，且异常会跳过 KickClient 留下僵尸客户端。
	int dummy = GetAnyValidClient();
	if (dummy == -1 || !IsClientConnected(dummy))
		return;

	int adminFlags = GetUserFlagBits(dummy);
	int commandFlags = GetCommandFlags(command);
	SetUserFlagBits(dummy, ADMFLAG_ROOT);
	SetCommandFlags(command, commandFlags & ~FCVAR_CHEAT);
	FakeClientCommand(dummy, "%s %s %s", command, argument1, argument2);
	SetCommandFlags(command, commandFlags);
	// FakeClientCommand 期间客户端可能正好断开，恢复权限前再确认一次连接状态
	if (IsClientConnected(dummy))
		SetUserFlagBits(dummy, adminFlags);
}

// =========================================================================
// 延迟 / 状态槽
// =========================================================================
stock void DelayStart(int client, int no)
{
	g_fDelay[client][no] = GetGameTime();
}

stock bool DelayExpired(int client, int no, float delay)
{
	return GetGameTime() - g_fDelay[client][no] > delay;
}

stock void SetState(int client, int no, int value)
{
	g_iState[client][no] = value;
}

stock int GetState(int client, int no)
{
	return g_iState[client][no];
}

stock void InitStatus()
{
	float time = GetGameTime();
	for (int i = 0; i < MAXPLAYERS + 1; i++)
	{
		for (int j = 0; j < 8; j++)
		{
			g_fDelay[i][j] = time;
			g_iState[i][j] = 0;
		}
	}
}

// 把特感技能时间戳重置为 time 秒后（time=0 立即就绪）
stock void ResetInfectedAbility(int client, float time)
{
	int ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
	if (ability > 0)
	{
		SetEntPropFloat(ability, Prop_Send, "m_duration", time);
		SetEntPropFloat(ability, Prop_Send, "m_timestamp", GetGameTime() + time);
	}
}

// =========================================================================
// 连跳 / 推速 / 瞄准角
// =========================================================================

// 通用连跳：按方向键决定是否沿 vec 方向给特感补速（HardSI / Jockey 使用）
stock bool Do_Bhop(int client, int &buttons, float vec[3])
{
	if ((buttons & IN_FORWARD) || (buttons & IN_BACK) || (buttons & IN_MOVELEFT) || (buttons & IN_MOVERIGHT))
		return ClientPush(client, vec);
	return false;
}

stock bool ClientPush(int client, float vec[3])
{
	float velocity[3];
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", velocity);
	AddVectors(velocity, vec, velocity);
	if (GetVectorLength(velocity) <= 250.0)
	{
		NormalizeVector(velocity, velocity);
		ScaleVector(velocity, 251.0);
	}
	TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, velocity);
	return true;
}

// 从 selfPos 指向 targetPos 的单位方向向量 × force
stock float[] CalculateVel(float selfPos[3], float targetPos[3], float force)
{
	float velocity[3];
	SubtractVectors(targetPos, selfPos, velocity);
	NormalizeVector(velocity, velocity);
	ScaleVector(velocity, force);
	return velocity;
}

stock void ComputeAimAngles(int client, int target, float angles[3], AimType type = AimEye)
{
	float selfpos[3], targetpos[3], lookat[3];
	GetClientEyePosition(client, selfpos);
	switch (type)
	{
		case AimEye:   GetClientEyePosition(target, targetpos);
		case AimBody:  GetClientAbsOrigin(target, targetpos);
		case AimChest:
		{
			GetClientAbsOrigin(target, targetpos);
			targetpos[2] += 45.0;
		}
	}
	MakeVectorFromPoints(selfpos, targetpos, lookat);
	GetVectorAngles(lookat, angles);
}

// =========================================================================
// 向量 / 角度小工具
// =========================================================================

// 角度归一化到 [-180, 180]
stock float angleNormalize(float angle)
{
	while (angle > 180.0) angle -= 360.0;
	while (angle < -180.0) angle += 360.0;
	return angle;
}

stock bool vectorsEqual(const float vec1[3], const float vec2[3])
{
	return vec1[0] == vec2[0] && vec1[1] == vec2[1] && vec1[2] == vec2[2];
}

stock bool floatIsNan(float val)
{
	return (view_as<int>(val) & 0x7FFFFFFF) > 0x7F800000;
}