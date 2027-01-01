/**
 * tank_ai.sp —— Tank 基础 AI（原 ai_tank_new.sp）
 *
 * 负责：
 *   - 连跳 / 空中转向修正 / 近战攻击 / 自动灭火 / 梯子屏蔽跳跃；
 *   - L4D2_OnChooseVictim 目标选择（固定最近目标 TANK_TARGET_MODE=1）与绕树（秦王绕柱）检测。
 *
 * 合并改动：
 *   - 修复 UpdatePosition 返回局部定长数组（SourcePawn 不允许）导致的编译失败，改为出参写回；
 *   - 修复 `a < x < b` 链式比较恒为真的逻辑错误；
 *   - 重写 GetClosestSurvivor（原来拿随机生还者当初始候选、且循环漏掉 MaxClients）。
 */

// 固定参数（原 ConVar 默认值）
#define TANK_BHOP_SPEED 60.0			// 连跳速度
#define TANK_TARGET_MODE 1			// 目标选择：1=最近，2=血量最少，3=血量最多
#define TANK_TREE_NEW_TARGET_DISTANCE 300.0	// 距新目标多近重置绕树记录
#define TANK_AIR_ANGLES 60.0			// 空中速度与目标方向夹角超过此值停止连跳
#define TANK_BHOP_HIT_WALL_DISTANCE 100.0	// 视角前多近有障碍物停止连跳

// ConVars（仅开关）
ConVar g_hTankBhop;
// 引擎 ConVar
ConVar g_hTankAttackRange;
// Ints
int g_iTreePlayer[MAXPLAYERS + 1];
// Bools
bool g_bTankBhop;
bool g_bCanTankAttack[MAXPLAYERS + 1];
// Floats
float g_fTankAttackRange, g_fTreePlayerOriginPos[3];

#define FL_JUMPING 65922

void TankAI_OnPluginStart()
{
	// 数组默认值（-1 / true）：原数组声明处的标量初始化已弃用，改在此处填充
	for (int i = 0; i <= MAXPLAYERS; i++)
	{
		g_iTreePlayer[i] = -1;
		g_bCanTankAttack[i] = true;
	}

	g_hTankBhop = CreateConVar("ai_tank_bhop", "1", "是否开启Tank连跳功能：0=关闭，1=开启", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	// 这两个开关保留给旧 cfg 兼容，当前逻辑不读取其值
	CreateConVar("ai_Tank_Throw", "0", "是否允许Tank投掷石块：0=关闭，1=开启", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	CreateConVar("ai_TankDebugMod", "0", "是否开启调试输出", FCVAR_NOTIFY, true, 0.0, true, 1.0);
	g_hTankAttackRange = FindConVar("tank_attack_range");

	// AddChangeHook：只挂实际被 TankAI_GetCvars() 读取的两个
	g_hTankBhop.AddChangeHook(TankAI_ConVarChanged_Cvars);
	g_hTankAttackRange.AddChangeHook(TankAI_ConVarChanged_Cvars);
	TankAI_GetCvars();
}

void TankAI_OnPluginEnd()
{
	if (g_hTankBhop != null)
		g_hTankBhop.RemoveChangeHook(TankAI_ConVarChanged_Cvars);
	if (g_hTankAttackRange != null)
		g_hTankAttackRange.RemoveChangeHook(TankAI_ConVarChanged_Cvars);
}

void TankAI_ConVarChanged_Cvars(ConVar convar, const char[] oldValue, const char[] newValue)
{
	TankAI_GetCvars();
}

void TankAI_GetCvars()
{
	g_bTankBhop = g_hTankBhop.BoolValue;
	g_fTankAttackRange = g_hTankAttackRange.FloatValue;
}

// **************
//		主要
// **************
Action TankAI_OnPlayerRunCmd(int tank, int &buttons, int &impulse)
{
	if (!IsAiTank(tank))
		return Plugin_Continue;

	float fTankPos[3];
	GetClientAbsOrigin(tank, fTankPos);
	int iTarget = GetClientAimTarget(tank, true);
	int iSurvivorDistance = GetSurvivorDistance(fTankPos);
	int iFlags = GetEntityFlags(tank);

	float fSpeed[3], fCurrentSpeed;
	GetEntPropVector(tank, Prop_Data, "m_vecVelocity", fSpeed);
	fCurrentSpeed = GetHorizontalSpeed(fSpeed);
	bool bHasSight = view_as<bool>(GetEntProp(tank, Prop_Send, "m_hasVisibleThreats"));

	if (iTarget > 0 && g_bTankBhop
		&& iSurvivorDistance > g_fTankAttackRange + 50.0 && iSurvivorDistance < 2000
		&& fCurrentSpeed > 190.0)
	{
		float fTargetPos[3];
		GetClientAbsOrigin(iTarget, fTargetPos);
		// 连跳操作
		if (iFlags & FL_ONGROUND)
		{
			if (!BhopWillHitWall(tank, TANK_BHOP_HIT_WALL_DISTANCE))
			{
				float fBuffer[3] = {0.0, 0.0, 0.0};
				if (buttons & (IN_FORWARD | IN_BACK | IN_MOVELEFT | IN_MOVERIGHT))
					TankAI_UpdatePosition(tank, iTarget, TANK_BHOP_SPEED, fBuffer);
				buttons |= IN_JUMP;
				buttons |= IN_DUCK;
				if (TankAI_DoBhop(tank, buttons, fBuffer))
				{
					return Plugin_Changed;
				}
			}
		}
		else if (iFlags == FL_JUMPING)
		{
			if (iSurvivorDistance > g_fTankAttackRange)
			{
				float fAnglesPost[3], fAngles[3];
				GetVectorAngles(fSpeed, fAngles);
				fAnglesPost = fAngles;
				fAngles[0] = fAngles[2] = 0.0;
				GetAngleVectors(fAngles, fAngles, NULL_VECTOR, NULL_VECTOR);
				NormalizeVector(fAngles, fAngles);

				// 保存当前位置
				static float fDirection[2][3];
				fDirection[0] = fTankPos;
				fDirection[1] = fTargetPos;
				fTankPos[2] = fTargetPos[2] = 0.0;
				MakeVectorFromPoints(fTankPos, fTargetPos, fTankPos);
				NormalizeVector(fTankPos, fTankPos);
				if (RadToDeg(ArcCosine(GetClampDot(fAngles, fTankPos))) < TANK_AIR_ANGLES)
				{
					return Plugin_Continue;
				}

				// 重新设置速度方向，太快了，转方向的时候默认不加速
				float fNewVelocity[3];
				MakeVectorFromPoints(fDirection[0], fDirection[1], fNewVelocity);
				NormalizeVector(fNewVelocity, fNewVelocity);
				ScaleVector(fNewVelocity, fCurrentSpeed * 0.9);
				TeleportEntity(tank, NULL_VECTOR, fAnglesPost, fNewVelocity);
			}
		}
	}
	if (bHasSight && iSurvivorDistance < 75 && IsSurvivor(iTarget) && !IsIncapped(iTarget))
	{
		buttons |= IN_ATTACK;
		return Plugin_Changed;
	}
	// 着火时，自动灭火
	if (GetEntProp(tank, Prop_Data, "m_fFlags") & FL_ONFIRE)
	{
		ExtinguishEntity(tank);
	}
	// 梯子上，阻止跳跃和蹲下
	if (GetEntityMoveType(tank) == MOVETYPE_LADDER)
	{
		buttons &= ~IN_JUMP;
		buttons &= ~IN_DUCK;
	}
	return Plugin_Continue;
}

// 选择目标时
Action TankAI_OnChooseVictim(int specialInfected, int &curTarget)
{
	if (!IsAiTank(specialInfected))
		return Plugin_Continue;

	int newtarget = -1;
	// 有目标的情况
	if (IsSurvivor(curTarget))
	{
		float fTankPos[3];
		GetClientAbsOrigin(specialInfected, fTankPos);
		// 如果目标正在被控或倒地，则选择新目标
		if (IsSurvivorPinned(curTarget) || IsIncapped(curTarget))
		{
			newtarget = TargetChoose(TANK_TARGET_MODE, specialInfected, curTarget);
			if (IsSurvivor(newtarget))
			{
				curTarget = newtarget;
				return Plugin_Changed;
			}
			return Plugin_Continue;
		}
		if (GetSurvivorDistance(fTankPos, curTarget) < 170)
		{
			// 秦王绕柱：可见时换一个目标，不可见时记录绕树生还者并选新目标（原 ai_Tank_TreeDetect=1 行为）
			if (TankAI_IsVisible(specialInfected, curTarget))
			{
				newtarget = TargetChoose(TANK_TARGET_MODE, specialInfected);
			}
			else
			{
				// 记录绕树生还者并选择新目标
				g_iTreePlayer[specialInfected] = curTarget;
				GetClientAbsOrigin(curTarget, g_fTreePlayerOriginPos);
				newtarget = TargetChoose(TANK_TARGET_MODE, specialInfected, g_iTreePlayer[specialInfected]);
			}
			if (IsSurvivor(newtarget))
			{
				curTarget = newtarget;
				return Plugin_Changed;
			}
			return Plugin_Continue;
		}
		else
		{
			// 绕树生还突然跑出来接近坦克，如果有绕树情况，则选择treeTarget，不执行此段；
			// 坦克选择新目标后，绕树生还突然追坦克，清空绕树保存目标重新选择
			if (IsSurvivor(g_iTreePlayer[specialInfected]))
			{
				float fTreePlayerNewPos[3];
				GetClientAbsOrigin(g_iTreePlayer[specialInfected], fTreePlayerNewPos);
				if (!bHasLeftRoundPoint(g_fTreePlayerOriginPos, fTreePlayerNewPos, 225))
				{
					// 还在绕树啊？
					newtarget = TargetChoose(TANK_TARGET_MODE, specialInfected, g_iTreePlayer[specialInfected]);
					if (IsSurvivor(newtarget))
					{
						curTarget = newtarget;
						return Plugin_Changed;
					}
					return Plugin_Continue;
				}
				else if (GetSurvivorDistance(fTankPos, g_iTreePlayer[specialInfected]) < TANK_TREE_NEW_TARGET_DISTANCE)
				{
					// 绕树目标终于出来了：清空记录并重新选目标
					g_iTreePlayer[specialInfected] = -1;
					for (int i = 0; i < 3; i++)
						g_fTreePlayerOriginPos[i] = 0.0;

					newtarget = TargetChoose(TANK_TARGET_MODE, specialInfected);
					if (IsSurvivor(newtarget))
					{
						curTarget = newtarget;
						return Plugin_Changed;
					}
					return Plugin_Continue;
				}
			}
			// 绕树保存目标为-1时的情况，没有人绕树，选择新目标，Tank刷新初始目标
			else
			{
				newtarget = TargetChoose(TANK_TARGET_MODE, specialInfected);
				if (IsSurvivor(newtarget))
				{
					curTarget = newtarget;
					return Plugin_Changed;
				}
			}
		}
		// 坦克距离新目标小于 TANK_TREE_NEW_TARGET_DISTANCE 的距离时，重置绕树目标
		if (curTarget != g_iTreePlayer[specialInfected] && GetSurvivorDistance(fTankPos, curTarget) < TANK_TREE_NEW_TARGET_DISTANCE)
		{
			g_iTreePlayer[specialInfected] = -1;
		}
	}
	return Plugin_Continue;
}

bool BhopWillHitWall(int client, float fDistance)
{
	float fTankEyePos[3], fTankEyeAngles[3];
	GetClientEyePosition(client, fTankEyePos);
	GetClientEyeAngles(client, fTankEyeAngles);
	bool bHit = false;
	Handle hTrace = TR_TraceRayFilterEx(fTankEyePos, fTankEyeAngles, MASK_SOLID, RayType_Infinite, Tank_TraceFilter, client);
	if (TR_DidHit(hTrace))
	{
		float fHitPos[3];
		TR_GetEndPosition(fHitPos, hTrace);
		float fCollisonDistance = GetVectorDistance(fTankEyePos, fHitPos);
		int hit = TR_GetEntityIndex(hTrace);
		char sClassname[16];
		GetEntityClassname(hit, sClassname, sizeof(sClassname));
		if ((sClassname[0] == 'w') && fCollisonDistance <= fDistance)
		{
			bHit = true;
		}
	}
	delete hTrace;
	return bHit;
}

// **************
//		事件
// *************
void TankAI_OnEventPlayerSpawn(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (IsAiTank(client))
		TankInitialization(client);
}

void TankAI_OnEventPlayerDeath(Event event)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client <= 0 || client > MaxClients)
		return;
	// 死亡时 IsAiTank（要求存活）已为 false，这里只按队伍与职业判断，保证清理逻辑真正执行
	if (IsValidInfected(client) && GetInfectedClass(client) == ZC_TANK)
		TankInitialization(client);
}

// 坦克初始化
void TankInitialization(int client)
{
	g_iTreePlayer[client] = -1;
	g_bCanTankAttack[client] = true;
}

// **************
//		方法
// *************
// 绕树判定：记录绕树生还原始位置向量，以原始向量为起点画圆，
// 将绕树生还后续位置与圆心距离是否大于给定半径（树宽）
bool bHasLeftRoundPoint(float originPos[3], float nowPos[3], int radius)
{
	return RoundToNearest((originPos[0] - nowPos[0]) * (originPos[0] - nowPos[0]) + (originPos[1] - nowPos[1]) * (originPos[1] - nowPos[1])) > radius * radius;
}

// 计算加速后的向量（出参写回，修复原返回局部数组的编译错误）
void TankAI_UpdatePosition(int tank, int target, float fForce, float fBuffer[3])
{
	float fTankPos[3], fTargetPos[3];
	GetClientAbsOrigin(tank, fTankPos);
	GetClientAbsOrigin(target, fTargetPos);
	SubtractVectors(fTargetPos, fTankPos, fBuffer);
	NormalizeVector(fBuffer, fBuffer);
	ScaleVector(fBuffer, fForce);
}

// 连跳操作
bool TankAI_ClientPush(int client, float fForwardVec[3])
{
	float fCurVelVec[3];
	GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", fCurVelVec);
	AddVectors(fCurVelVec, fForwardVec, fCurVelVec);
	// 判断下一帧的位置是否会坠落，再进行传送
	if (TankAI_DontFall(client, fCurVelVec))
	{
		TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, fCurVelVec);
		return true;
	}
	return false;
}

bool TankAI_DoBhop(int client, int &buttons, float fForwardVec[3])
{
	bool bJumped = false;
	if (buttons & IN_FORWARD || buttons & IN_BACK || buttons & IN_MOVELEFT || buttons & IN_MOVERIGHT)
	{
		if (TankAI_ClientPush(client, fForwardVec))
			bJumped = true;
	}
	return bJumped;
}

bool TankAI_DontFall(int client, const float fVelocity[3])
{
	float vPos[3], vEnd[3];
	GetClientAbsOrigin(client, vPos);
	// 当前位置加当前速度，等于下一帧理论位置，保存在vEnd里
	AddVectors(vPos, fVelocity, vEnd);
	vPos[2] += OBSTACLE_HEIGHT;
	float vMins[3], vMaxs[3];
	GetClientMins(client, vMins);
	GetClientMaxs(client, vMaxs);
	vEnd[2] += OBSTACLE_HEIGHT;
	Handle hTrace = TR_TraceHullFilterEx(vPos, vEnd, vMins, vMaxs, MASK_PLAYERSOLID_BRUSHONLY, Tank_BhopTraceFilter);
	vEnd[2] -= OBSTACLE_HEIGHT;

	// 当前位置与射线的中止位置距离小于64.0，继续连跳可能会撞墙，返回false
	bool bHit = false;
	float vEndPos[3];
	if (TR_DidHit(hTrace))
	{
		bHit = true;
		TR_GetEndPosition(vEndPos, hTrace);
		if (GetVectorDistance(vPos, vEndPos) < 64.0)
		{
			delete hTrace;
			return false;
		}
	}
	delete hTrace;
	if (!bHit)
	{
		// 设置vEndPos为下一帧理论位置
		vEndPos = vEnd;
	}
	// 向下射线检测，将vDown的z坐标设置为下一帧理论位置向下-100000.0的位置
	float vDown[3];
	vDown[0] = vEndPos[0];
	vDown[1] = vEndPos[1];
	vDown[2] = vEndPos[2] - 100000.0;
	// 创建射线，从下一帧理论位置指向vDown的位置
	hTrace = TR_TraceHullFilterEx(vEndPos, vDown, vMins, vMaxs, MASK_PLAYERSOLID_BRUSHONLY, Tank_BhopTraceFilter);
	if (TR_DidHit(hTrace))
	{
		// 将hTrace的中止位置保存于vEnd中
		TR_GetEndPosition(vEnd, hTrace);
		// 如果下一帧的理论位置（高位）z坐标减去射线终止位置的z坐标（低位）大于120，则判定会坠落，返回false
		if (vEndPos[2] - vEnd[2] > 120.0)
		{
			delete hTrace;
			return false;
		}
		// 检测是否非玩家实体
		int iEntity = TR_GetEntityIndex(hTrace);
		if (iEntity > MaxClients)
		{
			// 判断低位的实体是否会对坦克造成伤害
			char sClassname[13];
			GetEdictClassname(iEntity, sClassname, sizeof(sClassname));
			if (strcmp(sClassname, "trigger_hurt") == 0)
			{
				delete hTrace;
				return false;
			}
		}
		delete hTrace;
		return true;
	}
	delete hTrace;
	return false;
}

bool Tank_BhopTraceFilter(int entity, int contentsMask)
{
	if (entity <= MaxClients)
		return false;

	char sClassname[9];
	GetEntityClassname(entity, sClassname, sizeof(sClassname));
	if (sClassname[0] == 'i' || sClassname[0] == 'w')
	{
		if (strcmp(sClassname, "infected") == 0 || strcmp(sClassname, "witch") == 0)
			return false;
	}
	return true;
}

// 坦克目标选择
int TargetChoose(int iMethod, int iTank, int iSpecificClient = -1)
{
	int iTarget = -1;
	switch (iMethod)
	{
		// 第一种情况，选择最近生还者
		case 1:
		{
			float mindistance = 100000.0, selfpos[3], targetpos[3];
			GetClientAbsOrigin(iTank, selfpos);
			for (int client = 1; client <= MaxClients; ++client)
			{
				if (IsSurvivor(client) && IsPlayerAlive(client) && client != iSpecificClient && !IsIncapped(client) && !IsSurvivorPinned(client))
				{
					GetClientAbsOrigin(client, targetpos);
					float distance = GetVectorDistance(selfpos, targetpos);
					if (distance < mindistance)
					{
						mindistance = distance;
						iTarget = client;
					}
				}
			}
		}
		// 第二种情况，选择血量最少的生还者
		case 2:
		{
			int minHealth = 100;
			for (int client = 1; client <= MaxClients; ++client)
			{
				if (IsSurvivor(client) && IsPlayerAlive(client) && client != iSpecificClient && !IsIncapped(client))
				{
					int iHealth = GetEntProp(client, Prop_Data, "m_iHealth");
					if (iHealth < minHealth)
					{
						minHealth = iHealth;
						iTarget = client;
					}
				}
			}
		}
		// 第三种情况，选择血量最多的生还者
		case 3:
		{
			int maxHealth = 0;
			for (int client = 1; client <= MaxClients; ++client)
			{
				if (IsSurvivor(client) && IsPlayerAlive(client) && client != iSpecificClient && !IsIncapped(client))
				{
					int iHealth = GetEntProp(client, Prop_Data, "m_iHealth");
					if (iHealth > maxHealth)
					{
						maxHealth = iHealth;
						iTarget = client;
					}
				}
			}
		}
	}
	return iTarget;
}

// 两者是否视线可见（只看是否直接命中目标）
bool TankAI_IsVisible(int client, int target)
{
	float selfpos[3], angles[3];
	GetClientEyePosition(client, selfpos);
	ComputeAimAngles(client, target, angles);
	Handle hTrace = TR_TraceRayFilterEx(selfpos, angles, MASK_SOLID, RayType_Infinite, Tank_TraceFilter, client);
	bool bCanSee = TR_DidHit(hTrace) && TR_GetEntityIndex(hTrace) == target;
	delete hTrace;
	return bCanSee;
}

bool Tank_TraceFilter(int entity, int mask, int self)
{
	return entity != self;
}

// 获取生还距离（SpecificSur 无效时取最近存活生还者；没有生还者时返回 99999）
int GetSurvivorDistance(const float refpos[3], int SpecificSur = -1)
{
	int TargetSur;
	float TargetSurPos[3];
	if (SpecificSur > 0 && IsSurvivor(SpecificSur))
	{
		TargetSur = SpecificSur;
	}
	else
	{
		TargetSur = Tank_GetClosestSurvivor(refpos);
	}
	if (TargetSur <= 0)
		return 99999;

	GetClientAbsOrigin(TargetSur, TargetSurPos);
	return RoundToNearest(GetVectorDistance(refpos, TargetSurPos));
}

// 有目的性选择最近生还（重写：遍历全部客户端，初始无候选而不是随机生还者）
int Tank_GetClosestSurvivor(const float refpos[3], int excludeSur = -1)
{
	float surPos[3];
	int closestSur = 0;
	float closestDist = 0.0;
	for (int client = 1; client <= MaxClients; client++)
	{
		if (!IsSurvivor(client) || !IsPlayerAlive(client) || client == excludeSur)
			continue;

		GetClientAbsOrigin(client, surPos);
		float dist = GetVectorDistance(refpos, surPos);
		if (closestSur == 0 || dist < closestDist)
		{
			closestDist = dist;
			closestSur = client;
		}
	}
	return closestSur;
}