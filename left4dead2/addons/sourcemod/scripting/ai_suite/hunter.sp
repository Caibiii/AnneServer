/**
 * hunter.sp —— Hunter AI（原 modules/AI_Hunter2.sp + modules/AI_Hunter.sp）
 *
 * 负责：
 *   - Hunter_OnPlayerRunCmd2：突袭距离判断、起跳排队、瞄准跟踪、梯子屏蔽跳跃；
 *   - Hunter_OnPlayerRunCmd ：连扑 / 空中转向 / 突袭角度的状态机；
 *   - Hunter_OnPounce       ：ability_lunge 触发时加入角度随机量并限制垂直角度（防高空飞）。
 *
 * 合并改动：
 *   - 删除与 core.sp 重复的 IsAiHunter / AimType / HunterComputeAimAngles；
 *   - 保留原 Hunter 专属的 GetHunterAimOffset（对倒地目标返回 -1 的语义与通用版不同）。
 */

// 固定参数（原 ConVar 默认值，不再通过 ConVar 配置）
#define HUNTER_FAST_POUNCE_DISTANCE 2000.0		// 距离目标多近开始快速突袭
#define HUNTER_POUNCE_VERTICAL_ANGLE 1			// 突袭的垂直角度限制（度）
#define HUNTER_POUNCE_ANGLE_MEAN 5			// 突袭平均角度
#define HUNTER_POUNCE_ANGLE_STD 10			// 突袭角度偏差
#define HUNTER_STRAIGHT_POUNCE_DISTANCE 200.0		// 距离生还者多近允许直扑
#define HUNTER_AIM_OFFSET 1				// 目标与 Hunter 夹角在此范围内不直扑

// Bools（g_bHasQueuedLunge 声明在 core.sp：HardSI 的刷出生效重置也要用）
bool g_bCanLunge[MAXPLAYERS + 1];

#define POSITIVE 0
#define NEGETIVE 1
#define X 0
#define Y 1
#define Z 2
#define e 2.71828 // 替换const float为宏定义，解决编译问题

#define HUNTERATTACKTIME 10.0
#define HUNTERREPEATSPEED 4
#define HUNTERONGTOUNDSTATE 1
#define HUNTERFLYSTATE 2
#define HUNTERCOOLDOWNTIME 0.0
#define VEM_MAX 200.0
// 落地后只做短间隔重试，不再从落地时刻重新等一整段 z_lunge_interval
#define HUNTER_RELUNGE_RETRY_DELAY 0.25

void Hunter_OnPluginStart()
{
	SetConVarInt(FindConVar("z_pounce_crouch_delay"), 0);
}

// =========================================================================
// 快速突袭（原 AI_Hunter2.sp）
// =========================================================================
Action Hunter_OnPlayerRunCmd2(int hunter, int &buttons, int &impulse, int &weapon)
{
	bool bChanged = false;
	if (IsAiHunter(hunter) && GetEntityMoveType(hunter) != MOVETYPE_LADDER)
	{
		int iFlags = GetEntityFlags(hunter);
		float fTargetAngles[3];
		int iTarget = GetSITarget(hunter);
		if (!HunterIsTargetAllowed(hunter, iTarget))
			iTarget = 0;
		bool bHasSight = view_as<bool>(GetEntProp(hunter, Prop_Send, "m_hasVisibleThreats"));

		// 起跳方向与距离判定：目标必须仍是可追击的生还者（未被其他特感控制，尤其不能被 Charger 拎着/捶地）
		int iLungeTarget = (iTarget > 0) ? iTarget : -1;
		float fLungeDistance = (iLungeTarget > 0) ? HunterDistanceToSurvivor(hunter, iLungeTarget) : 999999.0;
		if (iTarget > 0)
		{
			if (bHasSight)
			{
				ComputeAimAngles(hunter, iTarget, fTargetAngles, AimEye);
				fTargetAngles[2] = 0.0;
				TeleportEntity(hunter, NULL_VECTOR, fTargetAngles, NULL_VECTOR);
			}
		}
		if ((iFlags & FL_DUCKING) && (iFlags & FL_ONGROUND))
		{
			if (bHasSight)
			{
				if (iLungeTarget > 0 && fLungeDistance < HUNTER_FAST_POUNCE_DISTANCE)
				{
					if (buttons & IN_ATTACK)
					{
						buttons &= ~IN_ATTACK;
						bChanged = true;
					}
					if (!g_bHasQueuedLunge[hunter])
					{
						g_bCanLunge[hunter] = false;
						g_bHasQueuedLunge[hunter] = true;
						CreateTimer(HUNTER_RELUNGE_RETRY_DELAY, Timer_LungeInterval, hunter, TIMER_FLAG_NO_MAPCHANGE);
					}
					else if (g_bCanLunge[hunter])
					{
						if (!(buttons & IN_ATTACK))
						{
							buttons |= IN_ATTACK;
							bChanged = true;
						}
						g_bHasQueuedLunge[hunter] = false;
					}
				}
			}
		}
	}
	return bChanged ? Plugin_Changed : Plugin_Continue;
}

public Action Timer_LungeInterval(Handle timer, int client)
{
	g_bCanLunge[client] = true;
	return Plugin_Stop;
}

Action Hunter_OnPounce(int hunter)
{
	float fLungeVector[3];
	int iEntLunge = GetEntPropEnt(hunter, Prop_Send, "m_customAbility");
	GetEntPropVector(iEntLunge, Prop_Send, "m_queuedLunge", fLungeVector);
	int iTarget = HunterGetAimSurvivor(hunter);
	float fDistance = (iTarget > 0) ? HunterDistanceToSurvivor(hunter, iTarget) : 999999.0;
	if (iTarget > 0 && IsHunterWatchingAttacker(hunter, HUNTER_AIM_OFFSET) && fDistance > HUNTER_STRAIGHT_POUNCE_DISTANCE)
	{
		float fPounceAngle = GaussianRNG(float(HUNTER_POUNCE_ANGLE_MEAN), float(HUNTER_POUNCE_ANGLE_STD));
		AngleLunge(iEntLunge, fPounceAngle);
		LimitLungeVerticality(iEntLunge); // 核心修复的垂直角度限制
		return Plugin_Changed;
	}
	return Plugin_Continue;
}

void AngleLunge(int LungeEntity, float turnAngle)
{
	float LungeVector[3];
	GetEntPropVector(LungeEntity, Prop_Send, "m_queuedLunge", LungeVector);
	float x = LungeVector[X];
	float y = LungeVector[Y];
	float z = LungeVector[Z];
	turnAngle = DegToRad(turnAngle);
	float fForceLunge[3];
	// 仅处理水平方向（X/Y）的转向，不修改Z轴
	fForceLunge[X] = x * Cosine(turnAngle) - y * Sine(turnAngle);
	fForceLunge[Y] = x * Sine(turnAngle) + y * Cosine(turnAngle);
	fForceLunge[Z] = z;
	SetEntPropVector(LungeEntity, Prop_Send, "m_queuedLunge", fForceLunge);
}

// 【核心修复】重新实现垂直角度限制（解决高空飞），修复Clamp编译问题
void LimitLungeVerticality(int LungeEntity)
{
	float maxVertAngle = float(HUNTER_POUNCE_VERTICAL_ANGLE);
	if (maxVertAngle <= 0.0) return;

	float LungeVector[3];
	GetEntPropVector(LungeEntity, Prop_Send, "m_queuedLunge", LungeVector);

	// 计算水平平面长度
	float horizontalLength = SquareRoot(LungeVector[X] * LungeVector[X] + LungeVector[Y] * LungeVector[Y]);
	if (horizontalLength <= 0.0) return;

	// 计算当前垂直角度，修复Clamp标签问题
	float currentVertAngle = RadToDeg(ArcTangent(LungeVector[Z] / horizontalLength));
	// 显式指定float类型，解决标签不匹配
	float clampedVertAngle = ClampFloat(currentVertAngle, -maxVertAngle, maxVertAngle);

	// 重新计算Z轴
	float clampedVertRad = DegToRad(clampedVertAngle);
	float newZ = horizontalLength * Tangent(clampedVertRad);

	LungeVector[Z] = newZ;
	SetEntPropVector(LungeEntity, Prop_Send, "m_queuedLunge", LungeVector);
}

float ClampFloat(float value, float minVal, float maxVal)
{
	if (value < minVal) return minVal;
	if (value > maxVal) return maxVal;
	return value;
}

float GaussianRNG(float mean, float std)
{
	float fChanceToken = GetRandomFloat(0.0, 1.0);
	int iSignBit = (fChanceToken > 0.5) ? POSITIVE : NEGETIVE;

	float x1, x2, w;
	do
	{
		float rand1 = GetRandomFloat(0.0, 1.0);
		float rand2 = GetRandomFloat(0.0, 1.0);
		x1 = 2.0 * rand1 - 1.0;
		x2 = 2.0 * rand2 - 1.0;
		w = x1 * x1 + x2 * x2;
	} while (w >= 1.0);

	w = SquareRoot(-2.0 * (Logarithm(w, e) / w));
	float y1 = x1 * w;

	float finalAngle = y1 * std + mean;
	if (iSignBit == NEGETIVE)
		finalAngle = -finalAngle;

	return finalAngle;
}

// ***** 基础方法 *****
// Hunter 可用目标：存活生还者，且不能正在被其他特感控制
// （Charger 冲锋拎起/捶地、Smoker 拉舌、Jockey 骑乘、另一只 Hunter 扑倒等）
bool HunterIsTargetAllowed(int hunter, int target)
{
	if (target <= 0 || !IsSurvivor(target) || !IsPlayerAlive(target))
		return false;
	if (GetPinningInfected(target, hunter) > 0)
		return false;
	return true;
}

// Hunter 当前瞄准的生还者（AI 突袭方向的实际来源），拿不到或被控中返回 -1
int HunterGetAimSurvivor(int hunter)
{
	int iTarget = GetSITarget(hunter);
	if (HunterIsTargetAllowed(hunter, iTarget))
		return iTarget;
	return -1;
}

// Hunter 到指定生还者的直线距离
float HunterDistanceToSurvivor(int hunter, int survivor)
{
	float fSelf[3], fTarget[3];
	GetClientAbsOrigin(hunter, fSelf);
	GetClientAbsOrigin(survivor, fTarget);
	return GetVectorDistance(fSelf, fTarget);
}

bool IsHunterWatchingAttacker(int attacker, int offset)
{
	bool bIsWatching = true;
	if (GetClientTeam(attacker) == TEAM_INFECTED && IsPlayerAlive(attacker))
	{
		int iTarget = HunterGetAimSurvivor(attacker);
		if (iTarget > 0)
		{
			int iOffset = RoundToNearest(GetHunterAimOffset(iTarget, attacker));
			bIsWatching = (iOffset <= offset);
		}
	}
	return bIsWatching;
}

float GetHunterAimOffset(int attacker, int target)
{
	// 修正参数顺序（原attacker/target写反）
	int realAttacker = target;
	int realTarget = attacker;
	if (IsClientConnected(realAttacker) && IsClientInGame(realAttacker) && IsPlayerAlive(realAttacker) &&
		IsClientConnected(realTarget) && IsClientInGame(realTarget) && !L4D_IsPlayerIncapacitated(realTarget) && IsPlayerAlive(realTarget))
	{
		float fAttackerPos[3], fTargetPos[3], fAimVector[3], fDirectVector[3], fResultAngle;
		GetClientEyeAngles(realAttacker, fAimVector);
		fAimVector[0] = fAimVector[2] = 0.0;
		GetAngleVectors(fAimVector, fAimVector, NULL_VECTOR, NULL_VECTOR);
		NormalizeVector(fAimVector, fAimVector);

		GetClientAbsOrigin(realTarget, fTargetPos);
		GetClientAbsOrigin(realAttacker, fAttackerPos);
		fAttackerPos[2] = fTargetPos[2] = 0.0;

		MakeVectorFromPoints(fAttackerPos, fTargetPos, fDirectVector);
		NormalizeVector(fDirectVector, fDirectVector);

		float dotProduct = ClampFloat(GetVectorDotProduct(fAimVector, fDirectVector), -1.0, 1.0);
		fResultAngle = RadToDeg(ArcCosine(dotProduct));
		return fResultAngle;
	}
	return -1.0;
}

// =========================================================================
// FAST POUNCING（原 AI_Hunter.sp）
// =========================================================================
Action Hunter_OnPlayerRunCmd(int hunter, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon)
{
	if (GetEntityMoveType(hunter) != MOVETYPE_LADDER)
	{
		Action react = Plugin_Continue;
		bool internaltrigger = false;
		if (!DelayExpired(hunter, 1, HUNTERATTACKTIME) && GetEntityMoveType(hunter) != MOVETYPE_LADDER)
		{
			buttons |= IN_DUCK;
			if (!(GetRandomInt(0, HUNTERREPEATSPEED)))
			{
				buttons |= IN_ATTACK;
				internaltrigger = true;
			}
			react = Plugin_Changed;
		}
		if (!(GetEntityFlags(hunter) & FL_ONGROUND) && GetState(hunter, HUNTERFLYSTATE) == 0)
		{
			DelayStart(hunter, 2);
			SetState(hunter, HUNTERONGTOUNDSTATE, 0);
			SetState(hunter, HUNTERFLYSTATE, 1);
		}
		else if (!(GetEntityFlags(hunter) & FL_ONGROUND))
		{
			if (GetState(hunter, 0) == IN_FORWARD)
			{
				buttons |= IN_FORWARD;
				vel[0] = VEM_MAX;
				if (GetState(hunter, HUNTERONGTOUNDSTATE) == 0 && DelayExpired(hunter, 2, 0.2))
				{
					if (angles[2] == 0.0)
					{
						angles[0] = GetRandomFloat(-10.0, 10.0);
						TeleportEntity(hunter, NULL_VECTOR, angles, NULL_VECTOR);
					}
					SetState(hunter, HUNTERONGTOUNDSTATE, 1);
				}
				react = Plugin_Changed;
			}
			else if (!(GetState(hunter, 2) == 1))
			{
				SetState(hunter, HUNTERFLYSTATE, 0);
			}
		}
		else if (GetState(hunter, HUNTERFLYSTATE) != 0)
		{
			// 落地：清掉飞行状态并立即解除技能冷却，避免再等完整 z_lunge_interval 才起飞
			SetState(hunter, HUNTERFLYSTATE, 0);
			SetState(hunter, HUNTERONGTOUNDSTATE, 0);
			g_bHasQueuedLunge[hunter] = false;
			g_bCanLunge[hunter] = false;
			ResetInfectedAbilityWithRetry(hunter, 0.0);
		}
		if (DelayExpired(hunter, 0, 0.1) && (buttons & IN_ATTACK) && (GetEntityFlags(hunter) & FL_ONGROUND))
		{
			int lungeTarget = HunterGetAimSurvivor(hunter);
			float dist = (lungeTarget > 0) ? HunterDistanceToSurvivor(hunter, lungeTarget) : 999999.0;
			DelayStart(hunter, 0);
			if (!internaltrigger && !(buttons & IN_BACK) && dist < 1000.0 && DelayExpired(hunter, 1, HUNTERATTACKTIME + HUNTERCOOLDOWNTIME))
			{
				DelayStart(hunter, 1);
			}
			if (GetRandomInt(0, 1) == 0)
			{
				if (dist < 1000.0)
				{
					if (angles[2] == 0.0)
					{
						// 4 / 5 的概率向 10 - 30 度的 x 轴角度突袭，向右， 1 / 5 的概率向 -30 -10 度的 x 轴角度突袭，向左
						if (GetRandomInt(0, 4))
						{
							angles[0] = GetRandomFloat(20.0, 10.0);
						}
						else
						{
							angles[0] = GetRandomFloat(-10.0, -20.0);
						}
						TeleportEntity(hunter, NULL_VECTOR, angles, NULL_VECTOR);
					}
					SetState(hunter, 0, IN_FORWARD);
				}
				else
				{
					SetState(hunter, 0, 0);
				}
			}
			else
			{
				SetState(hunter, 0, 0);
			}
			react = Plugin_Changed;
		}
		return react;
	}
	return Plugin_Continue;
}