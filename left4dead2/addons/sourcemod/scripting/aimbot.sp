#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <left4dhooks>
#include <l4d_target_override>
#include "treeutil.sp"
#pragma newdecls required
#pragma semicolon 1

// Jockey 瞄准点高度偏移：在生还者眼睛高度基础上再抬高 20 单位（仅 Jockey 生效）
#define JOCKEY_AIM_HEIGHT_OFFSET 20.0

public void OnPluginStart()
{
    // 目标由 l4d_target_override 实时提供，不可用时回退 GetClientAimTarget；保留 ConVar 仅为兼容旧配置
    CreateConVar(
        "sm_aimbot_distance", 
        "250.0", 
        "Aimbot activation distance (no longer used: target comes from l4d_target_override / GetClientAimTarget)",
        FCVAR_NOTIFY | FCVAR_DONTRECORD,
        true, 1.0, true, 9999.0
    );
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

    // 优先取 l4d_target_override 实时选定的目标，取不到再退回当前瞄准目标
    int iClosestTarget = 0;
    if (GetFeatureStatus(FeatureType_Native, "L4D_TargetOverride_GetVictim") == FeatureStatus_Available)
        iClosestTarget = L4D_TargetOverride_GetVictim(iClient);
    if (iClosestTarget <= 0 || !IsValidTargetSurvivor(iClosestTarget))
        iClosestTarget = GetClientAimTarget(iClient, true);
    if (iClosestTarget <= 0 || !IsValidTargetSurvivor(iClosestTarget))
    {
        return Plugin_Continue;
    }

    float f_SpawnPos[3];
    GetClientEyePosition(iClient, f_SpawnPos);
    // 视线校验
    if(!L4D2_IsVisibleToPlayer(iClosestTarget, 2, 3, 0, f_SpawnPos))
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

// 校验：是否为有效幸存者（只做基础有效性；起身/倒地/被控等目标筛选统一交给 l4d_target_override）
stock bool IsValidTargetSurvivor(int client)
{
    if (client < 1 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client))
    {
        return false;
    }
    return GetClientTeam(client) == 2;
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

    // 仅 Jockey（m_zombieClass == 5）把瞄准点抬高 20 单位；Smoker / Hunter 保持原样
    if (GetEntProp(iShooter, Prop_Send, "m_zombieClass") == 5)
    {
        fTargetEye[2] += JOCKEY_AIM_HEIGHT_OFFSET;
    }

    // 计算方向向量并转换为角度
    // 修复：原来起点终点都写成 fShooterEye 得到零向量，算出的角度恒定，瞄准高度调整也不会生效
    MakeVectorFromPoints(fShooterEye, fTargetEye, fDirVec);
    GetVectorAngles(fDirVec, outAngles);
    
    // 角度限制
    outAngles[0] = CustomClampFloat(outAngles[0], -89.0, 89.0);
    outAngles[1] = NormalizeAngle(outAngles[1]);
    outAngles[2] = 0.0;
}