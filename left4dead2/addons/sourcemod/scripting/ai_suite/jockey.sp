/**
 * jockey.sp —— Jockey AI（原 modules/AI_Jockey.sp）
 *
 * 负责：跳扑节奏（HOPS: ALTERNATING LEAP AND JUMP）、被推冷却期间的连跳补位、
 *       以及启动时调整 z_jockey_leap_* / z_leap_* 等 ConVar（插件卸载时还原）。
 */

#define JockeyBoostForward 80.0 // Bhop
#define JOCKEY_HOP_ACTIVATION_PROXIMITY 800.0 // 靠近生还者多近时开始跳扑

ConVar g_hJockeyLeapRange;
ConVar g_hJockeyLeapAgain;
float g_fJockeyLeapAgain;

void Jockey_OnPluginStart()
{
	g_hJockeyLeapRange = FindConVar("z_jockey_leap_range");
	g_hJockeyLeapRange.SetInt(1000);
	g_hJockeyLeapAgain = FindConVar("z_jockey_leap_again_timer");
	g_hJockeyLeapAgain.SetFloat(0.1);
	g_fJockeyLeapAgain = g_hJockeyLeapAgain.FloatValue;
	g_hJockeyLeapAgain.AddChangeHook(JockeyConVarChanged);
	FindConVar("z_leap_attach_distance").SetFloat(250.0);
	FindConVar("z_leap_force_attach_distance").SetFloat(250.0);
	FindConVar("z_leap_far_attach_delay").SetFloat(0.0);
	FindConVar("z_leap_max_distance").SetFloat(600.0);
	FindConVar("z_leap_power").SetFloat(450.0);
}

void JockeyConVarChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
	g_fJockeyLeapAgain = g_hJockeyLeapAgain.FloatValue;
}

void Jockey_OnPluginEnd()
{
	if (g_hJockeyLeapAgain != null)
		g_hJockeyLeapAgain.RemoveChangeHook(JockeyConVarChanged);
	g_hJockeyLeapRange.RestoreDefault();
	g_hJockeyLeapAgain.RestoreDefault();
	FindConVar("z_leap_attach_distance").RestoreDefault();
	FindConVar("z_leap_force_attach_distance").RestoreDefault();
	FindConVar("z_leap_far_attach_delay").RestoreDefault();
	FindConVar("z_leap_max_distance").RestoreDefault();
	FindConVar("z_leap_power").RestoreDefault();
}

// =========================================================================
// HOPS: ALTERNATING LEAP AND JUMP
// =========================================================================
Action Jockey_OnPlayerRunCmd(int jockey, int &buttons, int &impulse, float angles[3], int &weapon)
{
	static float LeftGroundMaxSpeed[MAXPLAYERS + 1];

	int flags = GetEntityFlags(jockey);
	if (flags & FL_ONGROUND)
	{
	}
	else if (LeftGroundMaxSpeed[jockey] == -1.0)
	{
		LeftGroundMaxSpeed[jockey] = GetEntPropFloat(jockey, Prop_Data, "m_flMaxspeed");
	}

	if (GetEntProp(jockey, Prop_Send, "m_hasVisibleThreats") == 0)
		return Plugin_Continue;

	float Velocity[3];
	GetEntPropVector(jockey, Prop_Data, "m_vecVelocity", Velocity);
	float currentspeed = GetHorizontalSpeed(Velocity);

	if (currentspeed > 130.0)
	{
		int target = GetSITarget(jockey);
		if (!JockeyIsTargetAllowed(jockey, target))
			target = 0;
		float dist = (target > 0) ? HunterDistanceToSurvivor(jockey, target) : 999999.0;
		if (dist < JOCKEY_HOP_ACTIVATION_PROXIMITY)
		{
			if (flags & FL_ONGROUND)
			{
				if (dist < 250.0 && DelayExpired(jockey, 0, g_fJockeyLeapAgain))
				{
					if (LeftGroundMaxSpeed[jockey] != -1.0 && currentspeed > 250.0)
					{
						float CurVelVec[3];
						GetEntPropVector(jockey, Prop_Data, "m_vecAbsVelocity", CurVelVec);
						if (GetVectorLength(CurVelVec) > LeftGroundMaxSpeed[jockey])
						{
							NormalizeVector(CurVelVec, CurVelVec);
							ScaleVector(CurVelVec, LeftGroundMaxSpeed[jockey]);
							TeleportEntity(jockey, NULL_VECTOR, NULL_VECTOR, CurVelVec);
						}
						LeftGroundMaxSpeed[jockey] = -1.0;
					}

					if (GetState(jockey, 0) == IN_JUMP)
					{
						bool IsWatchingJockey = IsTargetWatchingAttacker(jockey, 20);
						if (angles[2] == 0.0 && IsWatchingJockey)
						{
							angles[0] = GetRandomFloat(-20.0, 0.0);
							TeleportEntity(jockey, NULL_VECTOR, angles, NULL_VECTOR);
						}

						buttons |= IN_ATTACK;
						SetState(jockey, 0, IN_ATTACK);
					}
					else
					{
						if (angles[2] == 0.0)
						{
							angles[0] = GetRandomFloat(20.0, 0.0);
							TeleportEntity(jockey, NULL_VECTOR, angles, NULL_VECTOR);
						}

						buttons |= IN_JUMP;
						switch (GetRandomInt(0, 2))
						{
							case 0:
								buttons |= IN_DUCK;
							case 1:
								buttons |= IN_ATTACK2;
						}
						SetState(jockey, 0, IN_JUMP);
					}
				}
				else
				{
					if (target > 0)
					{
						float target_pos[3] = {0.0}, vel_buffer[3] = {0.0};
						GetClientAbsOrigin(target, target_pos);
						vel_buffer = CalculateVel(Velocity, target_pos, 90.0);
						buttons |= IN_ATTACK;
						if (Do_Bhop(jockey, buttons, vel_buffer))
						{
							return Plugin_Changed;
						}
					}
				}
			}

			if (GetEntityMoveType(jockey) == MOVETYPE_LADDER)
			{
				buttons &= ~IN_JUMP;
				buttons &= ~IN_DUCK;
			}
		}
	}

	return Plugin_Continue;
}

// Jockey 可用目标：存活生还者，且不能正在被其他特感控制
// （Charger 冲锋拎起/捶地、Smoker 拉舌、Hunter 扑倒、另一只 Jockey 骑乘等）
bool JockeyIsTargetAllowed(int jockey, int target)
{
	if (target <= 0 || !IsSurvivor(target) || !IsPlayerAlive(target))
		return false;
	if (GetPinningInfected(target, jockey) > 0)
		return false;
	return true;
}