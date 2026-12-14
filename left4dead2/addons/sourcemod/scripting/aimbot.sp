#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <left4dhooks>
#include "treeutil.sp"
#pragma newdecls required
#pragma semicolon 1

// 全局变量：缓存距离ConVar，避免每帧重复获取
ConVar g_cvAimbotDistance;
float g_fAimbotDistance; // 缓存ConVar数值，提升性能

public void OnPluginStart()
{
    // 移除废弃的 FCVAR_PLUGIN 标志，仅保留有效标志
    g_cvAimbotDistance = CreateConVar(
        "sm_aimbot_distance", 
        "2000.0", 
        "Aimbot activation distance (set to 1.0 to disable distance limit)",
        FCVAR_NOTIFY | FCVAR_DONTRECORD,
        true, 1.0, true, 9999.0
    );
    
    // 缓存初始ConVar值
    g_fAimbotDistance = g_cvAimbotDistance.FloatValue;
    
    // 监听ConVar变化，实时更新缓存
    HookConVarChange(g_cvAimbotDistance, OnConVarChange);
}

public void OnConVarChange(ConVar convar, const char[] oldValue, const char[] newValue)
{
    float flTemp = StringToFloat(newValue);
    // 限制数值区间，防止非法数值
    g_fAimbotDistance = CustomClampFloat(flTemp, 1.0, 9999.0);
}

bool IsAiJockey(int iClient)
{
    if (!IsValidEntity(iClient)) return false;
    return (GetEntProp(iClient, Prop_Send, "m_zombieClass") == 5 || GetEntProp(iClient, Prop_Send, "m_zombieClass") == 1);
}

bool IsAiHunter(int iClient)
{
    if (!IsValidEntity(iClient)) return false;
    return (GetEntProp(iClient, Prop_Send, "m_zombieClass") == 3);
}

public Action OnPlayerRunCmd(int iClient, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon)
{
    // ========== 梯子禁止自瞄 核心修改 ==========
    if (GetEntityMoveType(iClient) & MOVETYPE_LADDER)
    {
        return Plugin_Continue;
    }

    // 先判断有效特感AI
    if (!IsValidInfectedAI(iClient))
    {
        return Plugin_Continue;
    }
    if (!IsAiHunter(iClient) && !IsAiJockey(iClient))
    {
        return Plugin_Continue;
    }

    int iClosestTarget = GetClosestValidSurvivor(iClient);
    if (iClosestTarget <= 0)
    {
        return Plugin_Continue;
    }

    float f_SpawnPos[3];
    GetClientEyePosition(iClient, f_SpawnPos);
    // 视线校验
    if(L4D2_IsVisibleToPlayer(iClosestTarget, 2, 3, 0, f_SpawnPos))
    {
        // 修正：仅修改视角时返回Plugin_Changed
        LookAtClient(iClient, iClosestTarget, angles);
        return Plugin_Changed;
    }
    return Plugin_Continue;
}

// 重写LookAtClient：不再使用TeleportEntity，直接修改RunCmd传入的angles实现瞄准
stock void LookAtClient(int iClient, int iTarget, float outAngles[3])
{
    float targetAim[3];
    CalculateAimAngles(iClient, iTarget, targetAim);
    
    // 简易平滑插值，消除瞬间锁死僵硬问题
    float smoothFactor = 0.12;
    outAngles[0] += (targetAim[0] - outAngles[0]) * smoothFactor;
    outAngles[1] += NormalizeAngle(targetAim[1] - outAngles[1]) * smoothFactor;
    outAngles[2] = 0.0;

    // 角度钳制防止视角异常
    outAngles[0] = CustomClampFloat(outAngles[0], -89.0, 89.0);
    outAngles[1] = NormalizeAngle(outAngles[1]);
}

stock void AddInFrontOf(float fVecOrigin[3], float fVecAngle[3], float fUnits, float fOutPut[3])
{
    float fVecView[3]; 
    GetViewVector(fVecAngle, fVecView);
	
	fOutPut[0] = fVecView[0] * fUnits + fVecOrigin[0];
	fOutPut[1] = fVecView[1] * fUnits + fVecOrigin[1];
	fOutPut[2] = fVecView[2] * fUnits + fVecOrigin[2];
}

// 修复俯仰角颠倒问题
stock void GetViewVector(float fVecAngle[3], float fOutPut[3])
{
    float flYawRad = fVecAngle[1] * FLOAT_PI / 180.0;
    float flPitchRad = fVecAngle[0] * FLOAT_PI / 180.0;

    fOutPut[0] = Cosine(flPitchRad) * Cosine(flYawRad);
    fOutPut[1] = Cosine(flPitchRad) * Sine(flYawRad);
    fOutPut[2] = -Sine(flPitchRad);
}

// 判断目标是否处于正在起身或正在倒地状态
bool Is_InGetUp_Or_Incapped(int client)
{
	int character_index = IdentifySurvivor(client);
	if (character_index != view_as<int>(SC_INVALID))
	{
		int sequence = GetEntProp(client, Prop_Send, "m_nSequence");
		if (sequence == GetUpAnimations[character_index][ID_HUNTER] || sequence == GetUpAnimations[character_index][ID_CHARGER] || sequence == GetUpAnimations[character_index][ID_CHARGER_WALL] || sequence == GetUpAnimations[character_index][ID_CHARGER_GROUND])
		{
			return true;
		}
		else if (sequence == IncappAnimations[character_index][ID_SINGLE_PISTOL] || sequence == IncappAnimations[character_index][ID_DUAL_PISTOLS])
		{
			return true;
		}
		return false;
	}
	return false;
}

// 校验：是否为有效感染者AI（核心修复逻辑）
stock bool IsValidInfectedAI(int client)
{
    // 条件：有效索引 + 在游戏中 + 是机器人（AI） + 感染者阵营（Team3） + 存活
    if (client < 1 || client > MaxClients || !IsClientInGame(client) || !IsFakeClient(client))
    {
        return false;
    }
    if (GetClientTeam(client) != 3 || !IsPlayerAlive(client))
    {
        return false;
    }
    return true;
}

// 校验：是否为有效幸存者（排除AI/倒地/被控制的幸存者）
stock bool IsValidTargetSurvivor(int client)
{
    if (client < 1 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client))
    {
        return false;
    }
    // 幸存者阵营（Team2） + 非AI + 未倒地/被控制/挂边
    if (GetClientTeam(client) != 2 || L4D_IsPlayerIncapacitated(client) || L4D_IsPlayerHangingFromLedge(client))
    {
        return false;
    }
    if (IsSurvivorPinned(client) || Is_InGetUp_Or_Incapped(client))
    {
        return false;
    }
    return true;
}

// 校验：幸存者是否被控制（舌头/扑击/骑乘等）
stock bool IsSurvivorPinned(int client)
{
    return (GetEntPropEnt(client, Prop_Send, "m_tongueOwner") > 0) ||
           (GetEntPropEnt(client, Prop_Send, "m_pounceAttacker") > 0) ||
           (GetEntPropEnt(client, Prop_Send, "m_carryAttacker") > 0) ||
           (GetEntPropEnt(client, Prop_Send, "m_pummelAttacker") > 0) ||
           (GetEntPropEnt(client, Prop_Send, "m_jockeyAttacker") > 0);
}

// 获取最近的有效幸存者（优化距离判断逻辑）
stock int GetClosestValidSurvivor(int iClient)
{
    float fClientPos[3];
    GetClientAbsOrigin(iClient, fClientPos);
    
    int iClosestTarget = -1;
    float fClosestDist = 99999.0; 
    
    for (int i = 1; i <= MaxClients; i++)
    {
        // 跳过无效幸存者
        if (!IsValidTargetSurvivor(i))
        {
            continue;
        }
        
        // 计算距离
        float fTargetPos[3];
        GetClientAbsOrigin(i, fTargetPos);
        float fDistance = GetVectorDistance(fClientPos, fTargetPos);
        
        // 距离限制：仅当ConVar>1.0时生效（1.0禁用限制）
        if (g_fAimbotDistance > 1.0 && fDistance > g_fAimbotDistance)
        {
            continue;
        }
        
        // 更新最近目标
        if (fDistance < fClosestDist)
        {
            fClosestDist = fDistance;
            iClosestTarget = i;
        }
    }
    
    return iClosestTarget;
}

// 自定义浮点取模函数（替代未定义的 fmod）
stock float FloatMod666(float num, float mod)
{
    if (mod == 0.0) return 0.0;
    float result = num - (RoundToFloor(num / mod) * mod);
    return result;
}

// 自定义角度归一化函数（无 fmod 依赖）
stock float NormalizeAngle(float angle)
{
    angle = FloatMod666(angle, 360.0);
    if (angle < -180.0)
    {
        angle += 360.0;
    }
    else if (angle > 180.0)
    {
        angle -= 360.0;
    }
    return angle;
}

// 自定义浮点钳制函数（替代未定义的 ClampFloat）
stock float CustomClampFloat(float value, float min, float max)
{
    if (value < min) return min;
    if (value > max) return max;
    return value;
}

// 计算瞄准角度（修正视角逻辑，添加角度钳制）
stock void CalculateAimAngles(int iShooter, int iTarget, float outAngles[3])
{
    float fShooterEye[3], fTargetEye[3], fDirVec[3];
    
    // 获取双方眼睛位置（更精准的瞄准点）
    GetClientEyePosition(iShooter, fShooterEye);
    GetClientEyePosition(iTarget, fTargetEye);
    
    // 计算方向向量并转换为角度
    // 原来是 MakeVectorFromPoints(fShooterEye, fShooterEye, ...)，起点终点都写成自己，
    // 得到的是零向量，GetVectorAngles 解出来恒为 (0,0,0)，Hunter/Jockey 的视线会被拉到固定方向，
    // 这也是"Hunter 老是飞向某个人"的来源之一。这里改成 自己眼睛 → 目标眼睛。
    MakeVectorFromPoints(fShooterEye, fTargetEye, fDirVec);
    GetVectorAngles(fDirVec, outAngles);
    
    // 角度限制
    outAngles[0] = CustomClampFloat(outAngles[0], -89.0, 89.0);
    outAngles[1] = NormalizeAngle(outAngles[1]);
    outAngles[2] = 0.0;
}