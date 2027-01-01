#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <colors>
#include <left4dhooks>
#include <treeutil>
#define L4D2UTIL_STOCKS_ONLY
#include <l4d2util_rounds>
#undef REQUIRE_PLUGIN
//#include <readyup>
#include <l4d2_boss_percents>
#include <witch_and_tankifier>

#define PLUGIN_VERSION "3.2.6"

public Plugin myinfo =
{
	name = "[L4D2] Vote Boss",
	author = "Spoon, Forgetest",
	version = PLUGIN_VERSION,
	description = "Votin for boss change.",
	url = "https://github.com/spoon-l4d2"
};

ConVar
	g_hCvarBossVoting,
	g_hCvarVoteDuration;

Handle
	g_forwardUpdateBosses,
	g_hVoteTimer;

Menu
	g_hVoteMenu;

bool
	bv_bTank,
	bv_bWitch,
	g_bTankOnly,
	g_bWitchOnly,
	g_bVoteActive,
	g_bVoteTank,
	g_bVoteWitch,
	g_bVoted[MAXPLAYERS + 1];

int
	bv_iTank,
	bv_iWitch,
	bv_iLangClient = LANG_SERVER,
	g_iVoteInitiator,
	g_iVoteLang = LANG_SERVER,
	g_iVoteTankPct = -1,
	g_iVoteWitchPct = -1,
	g_iVoteYes,
	g_iVoteNo,
	g_iVoteEligible,
	g_iVoteCounted;

char
	g_sVoteTitle[128];

public void OnPluginStart()
{
	LoadTranslations("l4d_boss_vote.phrases");
	g_forwardUpdateBosses = CreateGlobalForward("OnUpdateBosses", ET_Ignore, Param_Cell, Param_Cell);
	
	g_hCvarBossVoting = CreateConVar("l4d_boss_vote", "1", "Enable boss voting", FCVAR_NONE, true, 0.0, true, 1.0); // Sets if boss voting is enabled or disabled
	g_hCvarVoteDuration = CreateConVar("l4d_boss_vote_duration", "20", "Boss vote duration in seconds", FCVAR_NONE, true, 5.0, true, 120.0);

	RegConsoleCmd("sm_voteboss", VoteBossCmd); // Allows players to vote for custom boss spawns
	RegConsoleCmd("sm_bossvote", VoteBossCmd); // Allows players to vote for custom boss spawns
	RegConsoleCmd("sm_boss", VoteBossCmd); // 简写：!boss <tank> <witch>
	RegConsoleCmd("sm_tank", TankVoteCmd); // 简写：!tank <pct>，只改 Tank
	RegConsoleCmd("sm_witch", WitchVoteCmd); // 简写：!witch <pct>，只改 Witch
	RegConsoleCmd("sm_yes", YesCmd); // 聊天里投赞成
	RegConsoleCmd("sm_voteyes", YesCmd);
	RegConsoleCmd("sm_no", NoCmd); // 聊天里投反对
	RegConsoleCmd("sm_voteno", NoCmd);
	
	RegAdminCmd("sm_ftank", ForceTankCommand, ADMFLAG_BAN);
	RegAdminCmd("sm_fwitch", ForceWitchCommand, ADMFLAG_BAN);
}

public void OnAllPluginsLoaded()
{
	if (!IsWitchTankifierAvailable())
	{
		LogError("[VoteBoss] 未加载 witch_and_tankifier.smx，Boss 百分比无法写入，boss 投票不会生效");
	}
	else if (!IsBossPercentAvailable())
	{
		LogMessage("[VoteBoss] 未加载 l4d_boss_percent.smx，已降级运行（禁用标记 / 进度显示更新 / Carni 判定 一并跳过）");
	}
}

// l4d_boss_percent.smx 的 native 在本插件里被标记为 optional，
// 该插件没加载时直接调用会抛 "Native is not bound"，所以每次调用前都要判断。
bool IsBossPercentAvailable()
{
	return LibraryExists("l4d_boss_percent");
}

// witch_and_tankifier.smx 提供真正写入百分比的 native，缺了它整个功能无意义。
bool IsWitchTankifierAvailable()
{
	return LibraryExists("witch_and_tankifier");
}

// 逐个试探 1-100，把合法进度压缩成 "10-35, 45, 60-80" 这样的区间串
void BuildPercentRange(char[] buffer, int maxlen, bool bTank, bool ignoreBlock)
{
	buffer[0] = '\0';
	char sPart[16];
	int iStart = 0;
	
	for (int i = 1; i <= 101; i++)
	{
		bool bValid = (i <= 100) && (bTank ? IsTankPercentValid(i) : IsWitchPercentValid(i, ignoreBlock));
		
		if (bValid)
		{
			if (iStart == 0)
			{
				iStart = i;
			}
			continue;
		}
		
		if (iStart != 0)
		{
			if (buffer[0] != '\0')
			{
				StrCat(buffer, maxlen, ", ");
			}
			
			if (iStart == i - 1)
			{
				Format(sPart, sizeof(sPart), "%d", iStart);
			}
			else
			{
				Format(sPart, sizeof(sPart), "%d-%d", iStart, i - 1);
			}
			StrCat(buffer, maxlen, sPart);
			iStart = 0;
		}
	}
}

void ReplyAllowedPercents(int client, bool bTank, bool ignoreBlock)
{
	char sRange[256];
	BuildPercentRange(sRange, sizeof(sRange), bTank, ignoreBlock);
	
	if (sRange[0] == '\0')
	{
		CReplyToCommand(client, "%t %t", "Tag", "NoPercentAvailable");
		return;
	}
	
	if (bTank)
	{
		CReplyToCommand(client, "%t %t", "Tag", "AllowedTank", sRange);
	}
	else
	{
		CReplyToCommand(client, "%t %t", "Tag", "AllowedWitch", sRange);
	}
}

bool RunVoteChecks(int client)
{
	if (!IsWitchTankifierAvailable())
	{
		CPrintToChat(client, "%t", "MissingDep");
		return false;
	}
	if (g_bVoteActive)
	{
		CPrintToChat(client, "%t %t", "Tag", "CannotBeCalled");
		return false;
	}
	if (IsBossPercentAvailable() && IsDarkCarniRemix())
	{
		CPrintToChat(client, "%t %t", "Tag", "NotAvailable");
		return false;
	}
	//if (!IsInReady())
	//{
		//CPrintToChat(client, "%t %t", "Tag", "Available");
		//return false;
	//}
	if (InSecondHalfOfRound())
	{
		CPrintToChat(client, "%t %t", "Tag", "FirstRound");
		return false;
	}
	if (GetClientTeam(client) == 1)
	{
		CPrintToChat(client, "%t %t", "Tag", "NotAvailableForSpec");
		return false;
	}
	return true;
}

public Action VoteBossCmd(int client, int args)
{
	if (!GetConVarBool(g_hCvarBossVoting)) {
		return Plugin_Handled;
	}
	
	if (!RunVoteChecks(client)) {
		return Plugin_Handled;
	}

	// Get Requested Boss Percents
	char bv_sTank[8];
	char bv_sWitch[8];

	if (g_bTankOnly)
	{
		// !tank <pct> 等价于 !voteboss <pct> -1，Witch 保持不变
		if (args != 1)
		{
			CReplyToCommand(client, "%t", "UsageTank");

			if (!IsStaticTankMap())
			{
				ReplyAllowedPercents(client, true, false);
			}
			return Plugin_Handled;
		}

		GetCmdArg(1, bv_sTank, sizeof(bv_sTank));
		strcopy(bv_sWitch, sizeof(bv_sWitch), "-1");
	}
	else if (g_bWitchOnly)
	{
		// !witch <pct> 等价于 !voteboss -1 <pct>，Tank 保持不变
		if (args != 1)
		{
			CReplyToCommand(client, "%t", "UsageWitch");

			if (!IsStaticWitchMap())
			{
				ReplyAllowedPercents(client, false, true);
			}
			return Plugin_Handled;
		}

		strcopy(bv_sTank, sizeof(bv_sTank), "-1");
		GetCmdArg(1, bv_sWitch, sizeof(bv_sWitch));
	}
	else
	{
		if (args != 2)
		{
			CReplyToCommand(client, "%t", "Usage");
			CReplyToCommand(client, "%t", "Usage2");

			if (!IsStaticTankMap())
			{
				ReplyAllowedPercents(client, true, false);
			}
			if (!IsStaticWitchMap())
			{
				ReplyAllowedPercents(client, false, true);
			}
			return Plugin_Handled;
		}

		GetCmdArg(1, bv_sTank, sizeof(bv_sTank));
		GetCmdArg(2, bv_sWitch, sizeof(bv_sWitch));
	}
	
	bv_iTank = -1;
	bv_iWitch = -1;
	bv_iLangClient = (client > 0 && client <= MaxClients && IsClientInGame(client)) ? client : LANG_SERVER;
	
	// Make sure the args are actual numbers
	if (!IsInteger(bv_sTank) || !IsInteger(bv_sWitch))
	{
		CReplyToCommand(client, "%t %t", "Tag", "Invalid");
		return Plugin_Handled;
	}

	if ((StringToInt(bv_sTank) == 0 || StringToInt(bv_sWitch) == 0) && !CanDisableBosses(client))
	{
		CReplyToCommand(client, "%t %t", "Tag", "DisableBossesRestricted");
		return Plugin_Handled;
	}

	// Make sure witch enable mode can't disable witch
	if(FindConVar("sm_witch_can_spawn") != null)
	{
		if(GetConVarInt(FindConVar("sm_witch_can_spawn")) == 1 && StringToInt(bv_sWitch) == 0)
		{
			CReplyToCommand(client, "%t %t", "Tag", "Invalid");
			return Plugin_Handled;
		}
	}
	
	// Check to make sure static bosses don't get changed
	if (!IsStaticTankMap())
	{
		bv_bTank = (bv_iTank = StringToInt(bv_sTank)) > 0;
	}
	else
	{
		bv_bTank = false;
		if (StringToInt(bv_sTank) != -1)
		{
			CReplyToCommand(client, "%t %t", "Tag", "TankStatic");
		}
	}
	
	if (!IsStaticWitchMap())
	{
		bv_bWitch = (bv_iWitch = StringToInt(bv_sWitch)) > 0;
	}
	else
	{
		bv_bWitch = false;
		if (StringToInt(bv_sWitch) != -1)
		{
			CReplyToCommand(client, "%t %t", "Tag", "WitchStatic");
		}
	}
	
	// Check if percent is within limits
	if (bv_bTank && !IsTankPercentValid(bv_iTank))
	{
		bv_bTank = false;
		bv_iTank = -1;
		CReplyToCommand(client, "%t %t", "Tag", "TankBanned");
		ReplyAllowedPercents(client, true, false);
	}
	
	if (bv_bWitch && !IsWitchPercentValid(bv_iWitch, true))
	{
		bv_bWitch = false;
		bv_iWitch = -1;
		CReplyToCommand(client, "%t %t", "Tag", "WitchBanned");
		ReplyAllowedPercents(client, false, true);
	}
	
	char bv_voteTitle[64];
	
	// Set vote title
	if (bv_bTank && bv_bWitch)	// Both Tank and Witch can be changed 
	{
		Format(bv_voteTitle, 64, "%T", "SetBosses", bv_iLangClient, bv_sTank, bv_sWitch);
	}
	else if (bv_bTank)	// Only Tank can be changed
	{
		if (bv_iWitch == 0)
		{
			Format(bv_voteTitle, 64, "%T", "SetTank", bv_iLangClient, bv_sTank);
		}
		else
		{
			Format(bv_voteTitle, 64, "%T", "SetOnlyTank", bv_iLangClient, bv_sTank);
		}
	}
	else if (bv_bWitch) // Only Witch can be changed
	{
		if (bv_iTank == 0)
		{
			Format(bv_voteTitle, 64, "%T", "SetWitch", bv_iLangClient, bv_sWitch);
		}
		else
		{
			Format(bv_voteTitle, 64, "%T", "SetOnlyWitch", bv_iLangClient, bv_sWitch);
		}
	}
	else // Neither can be changed... ok...
	{
		if (bv_iTank == 0 && bv_iWitch == 0)
		{
			Format(bv_voteTitle, 64, "%T", "SetBossesDisabled", bv_iLangClient);
		}
		else if (bv_iTank == 0)
		{
			Format(bv_voteTitle, 64, "%T", "SetTankDisabled", bv_iLangClient);
		}
		else if (bv_iWitch == 0)
		{
			Format(bv_voteTitle, 64, "%T", "SetWitchDisabled", bv_iLangClient);
		}
		else // Probably not.
		{
			return Plugin_Handled;
		}
	}
	
	StartBossVote(client, bv_voteTitle);
	return Plugin_Handled;
}

/* ---------------- 自建投票（不再依赖 builtinvotes） ---------------- */

void StartBossVote(int client, const char[] title)
{
	g_iVoteTankPct = bv_iTank;
	g_iVoteWitchPct = bv_iWitch;
	g_bVoteTank = bv_bTank;
	g_bVoteWitch = bv_bWitch;
	g_iVoteLang = bv_iLangClient;
	g_iVoteInitiator = client;
	strcopy(g_sVoteTitle, sizeof(g_sVoteTitle), title);

	g_iVoteYes = 0;
	g_iVoteNo = 0;
	g_iVoteCounted = 0;
	g_iVoteEligible = 0;

	for (int i = 1; i <= MaxClients; i++)
	{
		g_bVoted[i] = false;
		if (IsClientInGame(i) && !IsFakeClient(i) && GetClientTeam(i) != 1)
		{
			g_iVoteEligible++;
		}
	}

	g_bVoteActive = true;

	delete g_hVoteMenu;
	g_hVoteMenu = new Menu(MenuHandler_BossVote);
	g_hVoteMenu.SetTitle(title);
	char sYes[32];
	char sNo[32];
	FormatEx(sYes, sizeof(sYes), "%T", "VoteYes", LANG_SERVER);
	FormatEx(sNo, sizeof(sNo), "%T", "VoteNo", LANG_SERVER);
	g_hVoteMenu.AddItem("yes", sYes);
	g_hVoteMenu.AddItem("no", sNo);
	g_hVoteMenu.ExitButton = false;
	g_hVoteMenu.ExitBackButton = false;

	int iDuration = g_hCvarVoteDuration.IntValue;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && GetClientTeam(i) != 1)
		{
			g_hVoteMenu.Display(i, iDuration);
		}
	}

	CPrintToChatAll("%t", "VoteStarted", title, iDuration);
	LogMessage("[VoteBoss] 投票开始：%s（可投票 %d 人，%d 秒）", title, g_iVoteEligible, iDuration);

	delete g_hVoteTimer;
	g_hVoteTimer = CreateTimer(float(iDuration), Timer_BossVoteEnd, _, TIMER_FLAG_NO_MAPCHANGE);
}

public int MenuHandler_BossVote(Menu menu, MenuAction action, int param1, int param2)
{
	if (action == MenuAction_Select)
	{
		CastBossVote(param1, param2 == 0);
	}
	return 0;
}

public Action YesCmd(int client, int args)
{
	if (client == 0 || !g_bVoteActive)
	{
		return Plugin_Handled;
	}

	if (g_bVoted[client])
	{
		CReplyToCommand(client, "%t %t", "Tag", "AlreadyVoted");
		return Plugin_Handled;
	}

	CastBossVote(client, true);
	return Plugin_Handled;
}

public Action NoCmd(int client, int args)
{
	if (client == 0 || !g_bVoteActive)
	{
		return Plugin_Handled;
	}

	if (g_bVoted[client])
	{
		CReplyToCommand(client, "%t %t", "Tag", "AlreadyVoted");
		return Plugin_Handled;
	}

	CastBossVote(client, false);
	return Plugin_Handled;
}

void CastBossVote(int client, bool bYes, bool bSilent = false)
{
	if (!g_bVoteActive || client < 1 || client > MaxClients || g_bVoted[client])
	{
		return;
	}

	g_bVoted[client] = true;
	g_iVoteCounted++;

	if (bYes)
	{
		g_iVoteYes++;
	}
	else
	{
		g_iVoteNo++;
	}

	if (!bSilent)
	{
		char sName[MAX_NAME_LENGTH];
		char sSide[32];
		GetClientName(client, sName, sizeof(sName));
		FormatEx(sSide, sizeof(sSide), "%T", bYes ? "VoteYes" : "VoteNo", g_iVoteLang);
		CPrintToChatAll("%t", "VoteUpdate", sName, sSide, g_iVoteYes, g_iVoteNo);
	}

	LogMessage("[VoteBoss] %N 投了%s，当前 赞成=%d 反对=%d 已投=%d/%d", client, bYes ? "赞成" : "反对", g_iVoteYes, g_iVoteNo, g_iVoteCounted, g_iVoteEligible);

	if (g_iVoteCounted >= g_iVoteEligible)
	{
		delete g_hVoteTimer;
		g_hVoteTimer = null;
		FinishBossVote();
	}
}

public Action Timer_BossVoteEnd(Handle timer)
{
	g_hVoteTimer = null;

	if (g_bVoteActive)
	{
		FinishBossVote();
	}

	return Plugin_Stop;
}

void FinishBossVote()
{
	if (g_hVoteMenu != null)
	{
		delete g_hVoteMenu;
		g_hVoteMenu = null;
	}

	g_bVoteActive = false;

	bool bPass = (g_iVoteYes > g_iVoteNo && g_iVoteYes > 0);

	LogMessage("[VoteBoss] 投票结束：赞成=%d 反对=%d 可投=%d 结果=%s", g_iVoteYes, g_iVoteNo, g_iVoteEligible, bPass ? "通过" : "未通过");

	if (!bPass)
	{
		CPrintToChatAll("%t", "VoteFailed", g_iVoteYes, g_iVoteNo, g_iVoteEligible);
		return;
	}

	int iLang = g_iVoteLang;
	if (iLang < 1 || iLang > MaxClients || !IsClientInGame(iLang))
	{
		iLang = LANG_SERVER;
	}

	char sApplied[96];

	if (g_bVoteTank && g_bVoteWitch)
	{
		Format(sApplied, sizeof(sApplied), "%T", "SettingBoss", iLang);
	}
	else if (g_bVoteTank)
	{
		Format(sApplied, sizeof(sApplied), "%T", "SettingTank", iLang);
	}
	else if (g_bVoteWitch)
	{
		Format(sApplied, sizeof(sApplied), "%T", "SettingWitch", iLang);
	}
	else
	{
		Format(sApplied, sizeof(sApplied), "%T", "SettingBossDisabled", iLang);
	}

	CPrintToChatAll("%s", sApplied);

	// 用投票开始时记下的参数写入，避免中途被管理员命令改掉
	bv_iTank = g_iVoteTankPct;
	bv_iWitch = g_iVoteWitchPct;
	bv_bTank = g_bVoteTank;
	bv_bWitch = g_bVoteWitch;

	SettingBossPercent();
}

void SettingBossPercent()
{
	if (bv_iTank >= 0)
	{
		SetTankPercent(bv_iTank);
	}
	
	if (bv_iWitch >= 0)
	{
		SetWitchPercent(bv_iWitch);
	}
	
	// l4d_boss_percent 提供的可选 native，缺该插件时跳过
	if (IsBossPercentAvailable())
	{
		if (bv_iWitch == 0)
		{
			SetWitchDisabled(true);
		}
		
		if (bv_iTank == 0)
		{
			SetTankDisabled(true);
		}
		
		// Update our shiz yo
		UpdateBossPercents();
	}
	
	// Forward da message man :)
	Call_StartForward(g_forwardUpdateBosses);
	Call_PushCell(bv_iTank);
	Call_PushCell(bv_iWitch);
	Call_Finish();
}

/* ========================================================
// ==================== Admin Commands ====================
// ========================================================
 *
 * Where the admin commands for setting boss spawns will go
 *
 * vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv
*/

public Action ForceTankCommand(int client, int args)
{
	if (!GetConVarBool(g_hCvarBossVoting)) {
		return Plugin_Handled;
	}
	
	if (!IsWitchTankifierAvailable())
	{
		CPrintToChat(client, "%t", "MissingDep");
		return Plugin_Handled;
	}
	
	if (IsBossPercentAvailable() && IsDarkCarniRemix())
	{
		CPrintToChat(client, "%t", "CommandNotAvailable");
		return Plugin_Handled;
	}
	
	if (IsStaticTankMap())
	{
		CPrintToChat(client, "%t", "TankSpawnStatic");
		return Plugin_Handled;
	}
	
//	if (!IsInReady())
//	{
//		CPrintToChat(client, "%t", "OnlyReadyUp");
//		return Plugin_Handled;
//}
	
	// Get Requested Tank Percent
	char bv_sTank[32];
	GetCmdArg(1, bv_sTank, 32);
	
	// Make sure the cmd argument is a number
	if (!IsInteger(bv_sTank))
		return Plugin_Handled;
	
	// Convert it to in int boy
	int p_iRequestedPercent = StringToInt(bv_sTank);
	
	if (p_iRequestedPercent < 0)
	{
		CPrintToChat(client, "%t", "PercentageInvalid");
		return Plugin_Handled;
	}
	
	// Check if percent is within limits
	if (!IsTankPercentValid(p_iRequestedPercent))
	{
		CPrintToChat(client, "%t", "Percentagebanned");
		ReplyAllowedPercents(client, true, false);
		return Plugin_Handled;
	}
	
	// Set the boss
	SetTankPercent(p_iRequestedPercent);
	
	// Let everybody know
	char clientName[32];
	GetClientName(client, clientName, sizeof(clientName));
	CPrintToChatAll("%t", "TankSpawnAdmin", p_iRequestedPercent, clientName);
	
	// Update our shiz yo
	if (IsBossPercentAvailable())
	{
		UpdateBossPercents();
	}
	
	// Forward da message man :)
	Call_StartForward(g_forwardUpdateBosses);
	Call_PushCell(p_iRequestedPercent);
	Call_PushCell(-1);
	Call_Finish();

	return Plugin_Handled;
}

public Action ForceWitchCommand(int client, int args)
{
	if (!GetConVarBool(g_hCvarBossVoting)) {
		return Plugin_Handled;
	}
	
	if (!IsWitchTankifierAvailable())
	{
		CPrintToChat(client, "%t", "MissingDep");
		return Plugin_Handled;
	}
	
	if (IsBossPercentAvailable() && IsDarkCarniRemix())
	{
		CPrintToChat(client, "%t", "CommandNotAvailable");
		return Plugin_Handled;
	}
	
	if (IsStaticWitchMap())
	{
		CPrintToChat(client, "%t", "WitchSpawnStatic");
		return Plugin_Handled;
	}
	
	//if (!IsInReady())
	//{
		//CPrintToChat(client, "%t", "OnlyReadyUp");
		//return Plugin_Handled;
	//}
	
	// Get Requested Witch Percent
	char bv_sWitch[32];
	GetCmdArg(1, bv_sWitch, 32);
	
	// Make sure the cmd argument is a number
	if (!IsInteger(bv_sWitch))
		return Plugin_Handled;
	
	// Convert it to in int boy
	int p_iRequestedPercent = StringToInt(bv_sWitch);
	
	if (p_iRequestedPercent <= 0)
	{
		CPrintToChat(client, "%t", "PercentageInvalid");
		return Plugin_Handled;
	}
	
	// Check if percent is within limits
	if (!IsWitchPercentValid(p_iRequestedPercent))
	{
		CPrintToChat(client, "%t", "Percentagebanned");
		ReplyAllowedPercents(client, false, false);
		return Plugin_Handled;
	}
	
	// Set the boss
	SetWitchPercent(p_iRequestedPercent);
	
	// Let everybody know
	char clientName[32];
	GetClientName(client, clientName, sizeof(clientName));
	CPrintToChatAll("%t", "WitchSpawnAdmin", p_iRequestedPercent, clientName);
	
	// Update our shiz yo
	if (IsBossPercentAvailable())
	{
		UpdateBossPercents();
	}
	
	// Forward da message man :)
	Call_StartForward(g_forwardUpdateBosses);
	Call_PushCell(-1);
	Call_PushCell(p_iRequestedPercent);
	Call_Finish();

	return Plugin_Handled;
}
bool CanDisableBosses(int client)
{
	if (client == 0)
	{
		return true;
	}

	AdminId admin = GetUserAdmin(client);
	return admin != INVALID_ADMIN_ID && GetAdminImmunityLevel(admin) > 90;
}

public void OnMapStart()
{
	// 换图时把进行中的投票清干净，避免 g_bVoteActive 卡住后续投票
	g_bVoteActive = false;

	if (g_hVoteMenu != null)
	{
		delete g_hVoteMenu;
		g_hVoteMenu = null;
	}

	if (g_hVoteTimer != null)
	{
		delete g_hVoteTimer;
		g_hVoteTimer = null;
	}
}

// !tank <pct>：只投 Tank，Witch 保持不变（等价 !voteboss <pct> -1）
public Action TankVoteCmd(int client, int args)
{
	if (!GetConVarBool(g_hCvarBossVoting))
	{
		return Plugin_Handled;
	}

	g_bTankOnly = true;
	VoteBossCmd(client, args);
	g_bTankOnly = false;

	return Plugin_Handled;
}

// !witch <pct>：只投 Witch，Tank 保持不变（等价 !voteboss -1 <pct>）
public Action WitchVoteCmd(int client, int args)
{
	if (!GetConVarBool(g_hCvarBossVoting))
	{
		return Plugin_Handled;
	}

	g_bWitchOnly = true;
	VoteBossCmd(client, args);
	g_bWitchOnly = false;

	return Plugin_Handled;
}