/**
 * tank_rock.sp —— Tank 投石弹道瞄准（原 AI_HardSI_new.sp 的 TANK ROCK AIM 部分）
 *
 * 石头离手时用抛物线解算改写初速度，让 AI Tank 的石头飞向生还者胸口：
 *   - 目标：只锁定 Tank 视线可见、未被特感控制、未倒地/挂边的生还者，
 *           投掷起手时锁定一个（tank_throw.sp 的 UpdateThink 调用 TankRock_LockTarget），
 *           扔出前若失效则重新挑合格目标；
 *   - 仰角：按实际出手速度与 sv_gravity * 石头 m_flGravity 解低抛弹道，被地形挡住时改高抛；
 *   - 提前量：用解出的水平速度反推飞行时间，预测目标位置后再解一次仰角。
 */

// 固定参数（原 ConVar 默认值）
#define TANK_ROCK_AIM_MIN_DIST 150.0	// 目标在此距离内才按弹道解算瞄准
#define TANK_ROCK_AIM_MAX_DIST 450.0
#define TANK_ROCK_AIM_LEAD_FACTOR 1.0	// 提前量系数，1=按完整飞行时间预判
#define TANK_ROCK_GRAVITY_OVERRIDE 0.0	// 投石弹道重力，0=自动（sv_gravity * 石头 m_flGravity）

// ConVars（仅开关）
ConVar g_hTankRockAim;
ConVar g_hTankRockAimLead;
ConVar g_hTankRockAimDebug;

void TankRock_OnPluginStart()
{
	g_hTankRockAim = CreateConVar("ai_tank_rock_aim", "1", "AI Tank 投石时按弹道解算瞄准生还者胸口，0=关闭", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockAimLead = CreateConVar("ai_tank_rock_aim_lead", "1", "是否按飞行时间给移动中的生还者算水平提前量", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankRockAimDebug = CreateConVar("ai_tank_rock_aim_debug", "0", "1=每次投石在服务端控制台打印瞄准参数（目标/距离/速度/重力/仰角），排查用", FCVAR_NOTIFY, true, 0.0, true, 1.0);
}
/***********************************************************************************************************************************************************************************

																	TANK ROCK AIM

	投石瞄准：石头离手时用抛物线解算改写初速度，让 AI Tank 的石头飞向生还者胸口。
	- 目标：只锁定 Tank 视线可见、未被特感控制、未倒地/未挂边的生还者；
	        投掷起手时锁定一个，若扔出前该目标失效则重新挑最近的合格目标
	- 仰角：按 z_tank_throw_force 与 sv_gravity * 石头 m_flGravity 解低抛解
	- 提前量：用解出的水平速度反推飞行时间，预测目标位置后再解一次仰角
	调用点：modules/AI_Tank.sp 的 L4D_TankRock_OnRelease

***********************************************************************************************************************************************************************************/

#define TANK_ROCK_CHEST_HEIGHT      52.0
#define TANK_ROCK_DEFAULT_FORCE     800.0
#define TANK_ROCK_DEFAULT_GRAVITY   800.0
#define TANK_ROCK_DEFAULT_GRAVITY_SCALE 0.4	// 投掷起手预检时按 tank_rock 的正常 m_flGravity 倍率估算（实际实体在抓着石头后才存在）
#define TANK_ROCK_BLOCK_RETRY_DELAY 0.4		// 阻止投石后短时间内不重复弹道预检，避免 NextBot 每帧重试造成空转

// 水平距离，忽略 Z 轴
float TankRock_Distance2D(const float from[3], const float to[3])
{
	float delta[3];
	SubtractVectors(to, from, delta);
	delta[2] = 0.0;
	return GetVectorLength(delta);
}

// 有效目标：存活生还者，且未被特感控制、未倒地/未挂边/未掉落挂边
bool TankRock_IsValidTarget(int survivor)
{
	if (!IsSurvivor(survivor) || !IsPlayerAlive(survivor))
		return false;

	// 倒地 / 挂边 / 正在从边缘掉落
	if (L4D_IsPlayerIncapacitated(survivor) || L4D_IsPlayerHangingFromLedge(survivor))
		return false;
	if (GetEntProp(survivor, Prop_Send, "m_isFallingFromLedge", 1) != 0)
		return false;

	// 被 Smoking / Hunter / Jockey / Charger(拎起或捶地) 控制
	if (GetPinningInfected(survivor, 0) > 0)
		return false;

	return true;
}

int g_iTankRockLockedTarget[MAXPLAYERS + 1];
float g_fTankRockBlockUntil[MAXPLAYERS + 1];

public bool TankRock_TraceFilter(int entity, int contentsMask, any data)
{
	// data 传需要忽略的石头实体（预检时传 -1），玩家本体一律忽略，只让世界与道具遮挡
	if (data > 0 && entity == data)
		return false;
	if (entity > 0 && entity <= MaxClients)
		return false;
	return true;
}

bool TankRock_IsVisible(int tank, int target)
{
	float from[3], to[3];
	GetClientEyePosition(tank, from);
	GetClientEyePosition(target, to);

	Handle trace = TR_TraceRayFilterEx(from, to, MASK_VISIBLE, RayType_EndPoint, TankRock_TraceFilter, tank);
	bool visible = !TR_DidHit(trace);
	delete trace;
	return visible;
}

bool TankRock_IsUsableTarget(int tank, int target, bool requireVisible)
{
	if (!TankRock_IsValidTarget(target))
		return false;
	if (requireVisible && !TankRock_IsVisible(tank, target))
		return false;
	return true;
}

bool TankRock_InAimRange(int tank, int target)
{
	float tankPos[3], survivorPos[3];
	GetClientAbsOrigin(tank, tankPos);
	GetClientAbsOrigin(target, survivorPos);
	float dist = GetVectorDistance(tankPos, survivorPos);
	return dist >= TANK_ROCK_AIM_MIN_DIST && dist <= TANK_ROCK_AIM_MAX_DIST;
}

// 选 target：投石目标不按距离挑最近，只在合格生还者（视线可见、未被控制、未倒地/挂边）里直接随机一个；
// 当前瞄准目标仅作最低优先级兜底
int TankRock_SelectTarget(int tank, bool limitDistance, bool requireVisible = true)
{
	int candidates[MAXPLAYERS + 1];
	int count = 0;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (!TankRock_IsUsableTarget(tank, i, requireVisible))
			continue;
		if (limitDistance && !TankRock_InAimRange(tank, i))
			continue;

		candidates[count++] = i;
	}
	if (count > 0)
		return candidates[GetRandomInt(0, count - 1)];

	int target = GetClientAimTarget(tank, true);
	if (TankRock_IsUsableTarget(tank, target, requireVisible)
		&& (!limitDistance || TankRock_InAimRange(tank, target)))
		return target;

	return -1;
}

// 投掷起手时调用：锁定一个当前视线可见、未被控制、未倒地的生还者。
// 若投石预检（TankRock_CanPredictHit）已经选定可命中的目标且仍可用，则沿用该目标，
// 保证预检通过后真正出手时瞄准的就是当时验证过的目标。
void TankRock_LockTarget(int tank)
{
	int target = g_iTankRockLockedTarget[tank];
	if (!TankRock_IsUsableTarget(tank, target, true))
	{
		target = TankRock_SelectTarget(tank, true, true);
		if (target <= 0)
			target = TankRock_SelectTarget(tank, false, true);
		g_iTankRockLockedTarget[tank] = target;
	}

	if (g_hTankRockAimDebug != null && g_hTankRockAimDebug.BoolValue)
		PrintToServer("[AI_Tank][rock] 投掷起手锁定目标 #%d（%s）", target,
			target > 0 ? "合格可见" : "暂时无合格目标，扔出时重选");
}

void TankRock_ClearLockedTarget(int tank)
{
	g_iTankRockLockedTarget[tank] = 0;
}

// 高抛解：低弧被地形/掩体挡住时尝试
bool TankRock_SolvePitchHigh(const float from[3], const float to[3], float speed, float gravity, float &pitch)
{
	float dx = TankRock_Distance2D(from, to);
	float dz = to[2] - from[2];
	if (dx < 1.0 || speed <= 0.0 || gravity <= 0.0)
		return false;

	float speedSquared = speed * speed;
	float delta = speedSquared * speedSquared - gravity * (gravity * dx * dx + 2.0 * dz * speedSquared);
	if (delta < 0.0)
		return false;

	pitch = RadToDeg(ArcTangent((speedSquared + SquareRoot(delta)) / (gravity * dx)));
	return pitch > -89.0 && pitch < 89.0;
}

// 沿抛物线路径分段 trace，检查低弧会不会提前撞地形/掩体
// ignoreEntity：忽略的实体（出手时传石头本体，预检时传 -1）
bool TankRock_PathBlocked(const float from[3], const float to[3], float speed, float gravity, float pitch, int ignoreEntity)
{
	float dxTotal = TankRock_Distance2D(from, to);
	float vx = speed * Cosine(DegToRad(pitch));
	float vy = speed * Sine(DegToRad(pitch));
	if (vx <= 1.0 || dxTotal < 1.0)
		return false;

	float totalTime = dxTotal / vx;
	const int STEPS = 24;
	float prev[3];
	prev = from;

	for (int i = 1; i <= STEPS; i++)
	{
		float t = totalTime * (float(i) / float(STEPS));
		float pos[3];
		pos[0] = from[0] + (to[0] - from[0]) * (float(i) / float(STEPS));
		pos[1] = from[1] + (to[1] - from[1]) * (float(i) / float(STEPS));
		pos[2] = from[2] + vy * t - 0.5 * gravity * t * t;

		Handle trace = TR_TraceRayFilterEx(prev, pos, MASK_SOLID, RayType_EndPoint, TankRock_TraceFilter, ignoreEntity);
		bool hit = TR_DidHit(trace);
		delete trace;
		if (hit)
			return true;
		prev = pos;
	}
	return false;
}

// 保存最近一次出手的预期速度，供 Post 钩子对比引擎是否真的采纳
float g_fTankRockLastVel[MAXPLAYERS + 1][3];
int g_iTankRockLastTarget[MAXPLAYERS + 1];
float g_fTankRockLastGravity[MAXPLAYERS + 1];
float g_fTankRockLastPitch[MAXPLAYERS + 1];

// 弹道解算：给定出手点、落点、初速、重力，解出低抛仰角
bool TankRock_SolvePitch(const float from[3], const float to[3], float speed, float gravity, float &pitch)
{
	float dx = TankRock_Distance2D(from, to);
	float dz = to[2] - from[2];
	if (dx < 1.0 || speed <= 0.0 || gravity <= 0.0)
		return false;

	float speedSquared = speed * speed;
	float delta = speedSquared * speedSquared - gravity * (gravity * dx * dx + 2.0 * dz * speedSquared);
	if (delta < 0.0)
		return false;

	pitch = RadToDeg(ArcTangent((speedSquared - SquareRoot(delta)) / (gravity * dx)));
	return pitch > -89.0 && pitch < 89.0;
}

// 水平提前预测的最大速度上限：防止被撞飞/特殊状态瞬间速度把预判点甩到离谱位置
#define TANK_ROCK_MAX_LEAD_SPEED    500.0
#define TANK_ROCK_LEAD_ITERATIONS   10

// 解完整瞄准：低抛/高抛解 + 水平提前量迭代收敛。
// 只预测水平位置，不跟 Z 速度：生还者在地面时 Z 速度本来接近 0，
// 起跳/下落时把当前 Z 速度线性外推会越推越高，反而让石头从头顶飞过。
// highArc=true 时每一轮都取高抛解，保证障碍物改高抛后预判点也按高抛滞空时间重算。
bool TankRock_SolveAim(const float launch[3], const float targetPos[3], const float targetVelocity[3],
	float speed, float gravity, bool highArc, float leadFactor, float &pitch, float predicted[3])
{
	bool ok = highArc
		? TankRock_SolvePitchHigh(launch, targetPos, speed, gravity, pitch)
		: TankRock_SolvePitch(launch, targetPos, speed, gravity, pitch);
	if (!ok)
		return false;

	predicted = targetPos;
	if (leadFactor <= 0.0)
		return true;

	float vel[3];
	vel[0] = targetVelocity[0];
	vel[1] = targetVelocity[1];
	vel[2] = 0.0;
	float horizSpeed = SquareRoot(vel[0] * vel[0] + vel[1] * vel[1]);
	if (horizSpeed < 1.0)
		return true;
	if (horizSpeed > TANK_ROCK_MAX_LEAD_SPEED)
	{
		float scale = TANK_ROCK_MAX_LEAD_SPEED / horizSpeed;
		vel[0] *= scale;
		vel[1] *= scale;
	}

	for (int iter = 0; iter < TANK_ROCK_LEAD_ITERATIONS; iter++)
	{
		float horizontalSpeed = speed * Cosine(DegToRad(pitch));
		if (horizontalSpeed <= 1.0)
			break;

		float flightTime = TankRock_Distance2D(launch, predicted) / horizontalSpeed;
		float trial[3];
		trial[0] = targetPos[0] + vel[0] * flightTime * leadFactor;
		trial[1] = targetPos[1] + vel[1] * flightTime * leadFactor;
		trial[2] = targetPos[2];

		float trialPitch;
		bool trialOk = highArc
			? TankRock_SolvePitchHigh(launch, trial, speed, gravity, trialPitch)
			: TankRock_SolvePitch(launch, trial, speed, gravity, trialPitch);
		if (!trialOk)
			break;

		float shift = TankRock_Distance2D(predicted, trial);
		pitch = trialPitch;
		predicted = trial;
		if (shift < 0.1)
			break;
	}
	return true;
}

// 调试日志：ai_tank_rock_aim_debug 1 时把每次出手的真实参数打到服务端控制台
stock void RockAimDebug(const char[] fmt, any ...)
{
	if (g_hTankRockAimDebug == null || !g_hTankRockAimDebug.BoolValue)
		return;

	char buffer[256];
	VFormat(buffer, sizeof(buffer), fmt, 2);
	PrintToServer("[AI_Tank][rock] %s", buffer);
}

// 计算目标命中点（origin -> eye 的 72% 处，约胸口，蹲下/站台阶也能跟着变）与当前速度
bool TankRock_GetTargetAimPoint(int target, float targetPos[3], float targetVelocity[3])
{
	if (!TankRock_IsValidTarget(target))
		return false;

	float origin[3], eye[3];
	GetClientAbsOrigin(target, origin);
	GetClientEyePosition(target, eye);
	for (int axis = 0; axis < 3; axis++)
		targetPos[axis] = origin[axis] + (eye[axis] - origin[axis]) * 0.72;
	GetEntPropVector(target, Prop_Data, "m_vecAbsVelocity", targetVelocity);
	return true;
}

// 将石头 m_flGravity 换算成实际重力：
// 正常是倍率（tank_rock 约 0.4），乘 sv_gravity；读到绝对值（成百上千）则直接当重力用
float TankRock_ResolveGravity(float gravityScale, ConVar svGravity)
{
	if (TANK_ROCK_GRAVITY_OVERRIDE > 0.0)
		return TANK_ROCK_GRAVITY_OVERRIDE;

	float svGravityValue = (svGravity == null || svGravity.FloatValue <= 0.0) ? TANK_ROCK_DEFAULT_GRAVITY : svGravity.FloatValue;
	if (gravityScale <= 0.0)
		return svGravityValue;
	if (gravityScale <= 4.0)
		return svGravityValue * gravityScale;
	return gravityScale;
}

// 对单个目标解算可命中方案：先低抛，低抛轨迹被挡再尝试高抛。
// ignoreEntity 为需要忽略的石头实体（出手时传 rock，预检时传 -1）。成功返回 true 并输出解。
bool TankRock_SolveHit(int target, const float launch[3], float speed, float gravity,
	float leadFactor, int ignoreEntity, float &pitch, float predicted[3], bool &usedHighArc)
{
	float targetPos[3], targetVelocity[3];
	if (!TankRock_GetTargetAimPoint(target, targetPos, targetVelocity))
		return false;

	usedHighArc = false;
	if (!TankRock_SolveAim(launch, targetPos, targetVelocity, speed, gravity, false, leadFactor, pitch, predicted))
		return false;
	if (!TankRock_PathBlocked(launch, predicted, speed, gravity, pitch, ignoreEntity))
		return true;

	float highPitch, highPredicted[3];
	if (TankRock_SolveAim(launch, targetPos, targetVelocity, speed, gravity, true, leadFactor, highPitch, highPredicted)
		&& !TankRock_PathBlocked(launch, highPredicted, speed, gravity, highPitch, ignoreEntity))
	{
		pitch = highPitch;
		predicted = highPredicted;
		usedHighArc = true;
		return true;
	}
	return false;
}

// 投石瞬间预检（L4D_OnCThrowActivate 调用）：判断是否存在可以预判命中的目标。
// 与出手瞄准使用同一套弹道解算 + 路径遮挡检查：
//   1. 先按瞄准距离(150~450)找可命中目标，再尝试任意距离的可见目标；
//   2. 低抛/高抛都无解，或两条弧线都被地形/掩体挡住 → 返回 false 阻止本次投石；
//   3. 通过时把选中目标写入锁定槽，后续 TankRock_LockTarget / AimOnRelease 沿用它。
bool TankRock_CanPredictHit(int tank)
{
	if (g_hTankRockAim == null || !g_hTankRockAim.BoolValue)
		return true;
	if (tank <= 0 || tank > MaxClients || !IsClientInGame(tank) || !IsPlayerAlive(tank))
		return false;

	float now = GetGameTime();
	if (now < g_fTankRockBlockUntil[tank])
		return false;

	static ConVar svGravity;
	if (svGravity == null)
		svGravity = FindConVar("sv_gravity");

	// 出手速度统一按基准值算：不要沿用引擎传入的 vecVel 长度。
	// 单手投掷(sequence 49)的 vecVel 带挥臂/父实体速度分量，长度会比 800 大很多，
	// 直接用 GetVectorLength(vecVel) 会把整颗石头放大成“超快砖”；预检也用同一基准速度。
	float speed = TANK_ROCK_DEFAULT_FORCE;

	// 此时石头实体尚未生成，预检用 Tank 眼睛位置近似出手点；
	// 真正出手回调 AimOnRelease 会用 vecPos 实际释放位置重新复检
	float launch[3];
	GetClientEyePosition(tank, launch);

	float gravity = TankRock_ResolveGravity(TANK_ROCK_DEFAULT_GRAVITY_SCALE, svGravity);
	float leadFactor = g_hTankRockAimLead.BoolValue ? TANK_ROCK_AIM_LEAD_FACTOR : 0.0;

	// 两轮尝试：先 150~450 瞄准距离内（与 TankRock_SelectTarget 一致），再任意距离
	for (int pass = 0; pass < 2; pass++)
	{
		bool limitDist = (pass == 0);
		for (int i = 1; i <= MaxClients; i++)
		{
			if (!TankRock_IsUsableTarget(tank, i, true))
				continue;
			if (limitDist && !TankRock_InAimRange(tank, i))
				continue;
			if (!limitDist && TankRock_InAimRange(tank, i))
				continue;	// 距离内的目标上一轮已经验证过，无需重复检测

			float pitch, predicted[3];
			bool usedHighArc;
			if (TankRock_SolveHit(i, launch, speed, gravity, leadFactor, -1, pitch, predicted, usedHighArc))
			{
				g_iTankRockLockedTarget[tank] = i;
				g_fTankRockBlockUntil[tank] = 0.0;
				RockAimDebug("投石预检通过：目标#%d 距离=%.0f 速度=%.0f 重力=%.0f 仰角=%.1f%s",
					i, TankRock_Distance2D(launch, predicted), speed, gravity, pitch, usedHighArc ? "（高抛）" : "");
				return true;
			}
		}
	}

	g_fTankRockBlockUntil[tank] = now + TANK_ROCK_BLOCK_RETRY_DELAY;
	RockAimDebug("投石预检未通过：没有可预判命中的目标，阻止本次投石");
	return false;
}

// 出手时复检：按优先级挑一个在当前出手点/速度/重力下确实能命中的目标
// 1. 先验证原锁定/当前目标
// 2. 失败则扫描其他可见合格目标（先 150~450 瞄准距离内，再距离外）
// 3. 返回第一个可命中目标；没有返回 -1，由调用方走原有兜底
int TankRock_FindHittableTarget(int tank, int preferredTarget, const float launch[3], float speed, float gravity,
	float leadFactor, int rock, float &pitch, float predicted[3], bool &usedHighArc)
{
	if (preferredTarget > 0 && TankRock_IsUsableTarget(tank, preferredTarget, true)
		&& TankRock_SolveHit(preferredTarget, launch, speed, gravity, leadFactor, rock, pitch, predicted, usedHighArc))
		return preferredTarget;

	for (int pass = 0; pass < 2; pass++)
	{
		bool limitDist = (pass == 0);
		for (int i = 1; i <= MaxClients; i++)
		{
			if (i == preferredTarget || !TankRock_IsUsableTarget(tank, i, true))
				continue;
			bool inRange = TankRock_InAimRange(tank, i);
			if (limitDist && !inRange)
				continue;
			if (!limitDist && inRange)
				continue;
			if (TankRock_SolveHit(i, launch, speed, gravity, leadFactor, rock, pitch, predicted, usedHighArc))
				return i;
		}
	}
	return -1;
}

// 兜底：没有可用目标（或目标在起手期间失效）时，至少把引擎原始的单手侧向/超速 vecVel
// 归一到 Tank 当前视线朝向 + 正常力度，避免把异常速度原样放出去
void TankRock_ApplyFallbackVelocity(int tank, float vecAng[3], float vecVel[3], float speed)
{
	float angles[3], direction[3];
	GetClientEyeAngles(tank, angles);
	angles[2] = 0.0;
	GetAngleVectors(angles, direction, NULL_VECTOR, NULL_VECTOR);
	NormalizeVector(direction, direction);
	ScaleVector(direction, speed);
	vecVel = direction;
	vecAng[0] = angles[0];
	vecAng[1] = angles[1];
	vecAng[2] = 0.0;

	g_iTankRockLastTarget[tank] = 0;
	g_fTankRockLastGravity[tank] = 0.0;
	g_fTankRockLastPitch[tank] = angles[0];
	g_fTankRockLastVel[tank] = vecVel;
}

// 出手回调核心：算出 vecVel / vecAng 并返回 Plugin_Changed
Action TankRock_AimOnRelease(int tank, int rock, const float vecPos[3], float vecAng[3], float vecVel[3])
{
	if (!g_hTankRockAim.BoolValue)
		return Plugin_Continue;
	if (!IsValidEntity(rock) || !HasEntProp(rock, Prop_Data, "m_flGravity"))
	{
		RockAimDebug("放弃：石头无效或缺 m_flGravity（rock=%d）", rock);
		return Plugin_Continue;
	}

	// 目标锁定：优先使用起手时锁定的目标；若它已经不可见/被控/倒地，交给下方重新扫描
	int preferredTarget = g_iTankRockLockedTarget[tank];
	g_iTankRockLockedTarget[tank] = 0;
	if (!TankRock_IsUsableTarget(tank, preferredTarget, true))
		preferredTarget = 0;

	static ConVar svGravity;
	if (svGravity == null)
		svGravity = FindConVar("sv_gravity");

	// 出手速度固定按引擎默认投石力度算，不沿用 vecVel 长度：
	// 单手投掷(sequence 49)引擎传入的 vecVel 含挥臂/手部速度，长度会远大于 800，
	// 沿用它会让单手砖速度异常快；同时也不读 z_tank_throw_force（挥拳后会变成 500）。
	float rawSpeed = GetVectorLength(vecVel);
	float throwSpeed = TANK_ROCK_DEFAULT_FORCE;

	float gravityScale = GetEntPropFloat(rock, Prop_Data, "m_flGravity");
	float gravity = TankRock_ResolveGravity(gravityScale, svGravity);

	// 出手解算基准点使用石头实际释放位置 vecPos（单手投掷时在右肩/右手），
	// 允许从实际出手点直接斜着切向目标；只有 vecPos 明显无效（零向量）时才退回石头实体坐标。
	float launch[3], rockPos[3];
	launch = vecPos;
	GetEntPropVector(rock, Prop_Send, "m_vecOrigin", rockPos);
	if (GetVectorLength(launch) < 1.0 && GetVectorLength(rockPos) > 1.0)
		launch = rockPos;

	float leadFactor = 0.0;
	if (g_hTankRockAimLead.BoolValue)
		leadFactor = TANK_ROCK_AIM_LEAD_FACTOR;

	float pitch, predicted[3];
	bool usedHighArc = false;
	int aimTarget = TankRock_FindHittableTarget(tank, preferredTarget, launch, throwSpeed, gravity, leadFactor, rock, pitch, predicted, usedHighArc);

	float targetPos[3], targetVelocity[3];
	if (aimTarget > 0)
	{
		if (!TankRock_GetTargetAimPoint(aimTarget, targetPos, targetVelocity))
		{
			TankRock_ApplyFallbackVelocity(tank, vecAng, vecVel, throwSpeed);
			RockAimDebug("目标#%d 已不可用，按 Tank 当前朝向以 %.0f 速度投出", aimTarget, throwSpeed);
			return Plugin_Changed;
		}
		if (preferredTarget > 0 && aimTarget != preferredTarget)
			RockAimDebug("出手时复检：原目标#%d 当前弹道无法命中，切换为可命中目标#%d%s",
				preferredTarget, aimTarget, usedHighArc ? "（高抛）" : "");
		else if (usedHighArc)
			RockAimDebug("出手时复检：目标#%d 低弧被挡，采用高抛", aimTarget);
	}
	else
	{
		// 当前出手条件下没有可命中目标：保留原有兜底，避免把石头直接吞掉
		aimTarget = preferredTarget > 0 ? preferredTarget : TankRock_SelectTarget(tank, true, true);
		if (aimTarget <= 0)
			aimTarget = TankRock_SelectTarget(tank, false, true);
		if (aimTarget <= 0)
		{
			TankRock_ApplyFallbackVelocity(tank, vecAng, vecVel, throwSpeed);
			RockAimDebug("无视线可见且未被控制/未倒地的生还者，按 Tank 当前朝向以 %.0f 速度投出", throwSpeed);
			return Plugin_Changed;
		}

		if (!TankRock_GetTargetAimPoint(aimTarget, targetPos, targetVelocity))
		{
			TankRock_ApplyFallbackVelocity(tank, vecAng, vecVel, throwSpeed);
			RockAimDebug("目标#%d 已不可用，按 Tank 当前朝向以 %.0f 速度投出", aimTarget, throwSpeed);
			return Plugin_Changed;
		}

		// 解低抛弹道 + 水平提前量（迭代到落点收敛）
		if (!TankRock_SolveAim(launch, targetPos, targetVelocity, throwSpeed, gravity, false, leadFactor, pitch, predicted))
		{
			float dx = TankRock_Distance2D(launch, targetPos);

			// 贴脸（水平距离几乎为 0）时公式除零，直接瞄向目标
			if (dx < 1.0)
			{
				float direct[3], directAngles[3];
				MakeVectorFromPoints(launch, targetPos, direct);
				if (NormalizeVector(direct, direct) <= 0.0)
					return Plugin_Continue;
				GetVectorAngles(direct, directAngles);
				directAngles[2] = 0.0;
				ScaleVector(direct, throwSpeed);
				vecVel = direct;
				vecAng[0] = directAngles[0];
				vecAng[1] = directAngles[1];
				vecAng[2] = 0.0;
				g_iTankRockLastTarget[tank] = aimTarget;
				g_fTankRockLastGravity[tank] = gravity;
				g_fTankRockLastPitch[tank] = 0.0;
				g_fTankRockLastVel[tank] = vecVel;
				RockAimDebug("贴脸直瞄 目标#%d dx=%.1f 速度=%.0f(引擎=%.0f)", aimTarget, dx, throwSpeed, rawSpeed);
				return Plugin_Changed;
			}

			// 超出射程：按 45 度甩最大距离，总强于交回默认瞄准
			pitch = 45.0;
			predicted = targetPos;
			RockAimDebug("超出射程：dx=%.0f 最大约=%.0f 改按45度", dx, throwSpeed * throwSpeed / gravity);
		}

		// 低弧轨迹如果会撞地形/掩体，改解高抛；高抛必须重新算提前量，
		// 因为高抛滞空时间长得多，沿用低弧的预判点会让移动目标跑掉。
		if (TankRock_PathBlocked(launch, predicted, throwSpeed, gravity, pitch, rock))
		{
			float highPitch, highPredicted[3];
			if (TankRock_SolveAim(launch, targetPos, targetVelocity, throwSpeed, gravity, true, leadFactor, highPitch, highPredicted)
				&& !TankRock_PathBlocked(launch, highPredicted, throwSpeed, gravity, highPitch, rock))
			{
				RockAimDebug("低弧被挡，改用高抛 仰角 %.1f -> %.1f", pitch, highPitch);
				pitch = highPitch;
				predicted = highPredicted;
			}
		}
		RockAimDebug("出手时无任何可预判命中目标，兜底仍瞄准目标#%d", aimTarget);
	}

	float aimAngles[3], direction[3];
	aimAngles[0] = -pitch;
	aimAngles[1] = RadToDeg(ArcTangent2(predicted[1] - launch[1], predicted[0] - launch[0]));
	aimAngles[2] = 0.0;
	GetAngleVectors(aimAngles, direction, NULL_VECTOR, NULL_VECTOR);
	NormalizeVector(direction, direction);
	ScaleVector(direction, throwSpeed);
	vecVel = direction;
	// 同步改石头朝向，否则单手投掷会保留引擎原来的侧向/手部朝向
	vecAng[0] = aimAngles[0];
	vecAng[1] = aimAngles[1];
	vecAng[2] = 0.0;

	g_iTankRockLastTarget[tank] = aimTarget;
	g_fTankRockLastGravity[tank] = gravity;
	g_fTankRockLastPitch[tank] = pitch;
	g_fTankRockLastVel[tank] = vecVel;

	RockAimDebug("目标#%d 距离=%.0f 预测=%.0f 速度=%.0f(引擎=%.0f) 重力=%.0f(倍率=%.2f) 仰角=%.1f 偏航=%.1f vecPos与石头差=%.0f",
		aimTarget, TankRock_Distance2D(launch, targetPos), TankRock_Distance2D(launch, predicted),
		throwSpeed, rawSpeed, gravity, gravityScale, pitch, aimAngles[1], GetVectorDistance(vecPos, rockPos));

	return Plugin_Changed;
}

// 调试用：确认引擎最终是否采纳了我们改写的速度，以及重力属性实际读到的值
public void L4D_TankRock_OnRelease_Post(int tank, int rock, const float vecPos[3], const float vecAng[3], const float vecVel[3], const float vecRot[3])
{
	if (!IsAiTank(tank) || g_hTankRockAimDebug == null || !g_hTankRockAimDebug.BoolValue)
		return;

	float actualVel[3], rockPos[3];
	GetEntPropVector(rock, Prop_Data, "m_vecAbsVelocity", actualVel);
	GetEntPropVector(rock, Prop_Send, "m_vecOrigin", rockPos);
	RockAimDebug("Post 目标#%d 预期速度=%.0f 实际速度=%.0f 速度差=%.0f 预期/石头位置差=%.0f 重力=%.0f 仰角=%.1f",
		g_iTankRockLastTarget[tank], GetVectorLength(g_fTankRockLastVel[tank]), GetVectorLength(actualVel),
		GetVectorDistance(g_fTankRockLastVel[tank], actualVel),
		GetVectorDistance(vecPos, rockPos), g_fTankRockLastGravity[tank], g_fTankRockLastPitch[tank]);
}
