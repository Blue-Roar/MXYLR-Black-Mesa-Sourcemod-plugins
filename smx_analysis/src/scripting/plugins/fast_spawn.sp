#pragma semicolon 1

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

public Plugin myinfo =
{
	name = "fastspawn for players",
	author = "Alienmario",
	description = "Enables player respawn [sm_fastspawn_time] seconds after death",
	version = "1.0.0",
	url = "https://forums.alliedmods.net/"
};

ConVar g_hEnabled;
ConVar g_hRespawnTime;
ConVar g_hBatch;

float g_fDeathTime[MAXPLAYERS + 1];
int g_iBatchTick = -1;
int g_iBatchCount;

// 当前地图是不是单人战役: -1 = 还没判定, 0 = 不是, 1 = 是。见 FS_Campaign()。
int g_iMapCampaign = -1;

public void OnPluginStart()
{
	g_hEnabled = CreateConVar("sm_fastspawn", "1", "Enables player respawn [sm_fastspawn_time] seconds after death", FCVAR_NOTIFY);
	g_hRespawnTime = CreateConVar("sm_fastspawn_time", "0.0", "Sets how long to wait until player can respawn (0 = instant)", FCVAR_NOTIFY);
	g_hBatch = CreateConVar("sm_fastspawn_batch", "4", "Max players respawned per game tick (stagger burst respawns; lower = smoother but slower)", FCVAR_NOTIFY);

	HookEvent("player_death", Event_Death);
	HookEvent("player_spawn", Event_PlayerSpawn);

	AutoExecConfig(true, "fastspawn");
	LoadTranslations("fast_spawn.phrases");
	// NOTE: the console command is "fastspawn" (not sm_fastspawn) - the engine
	// refuses to link a cfg-set ConVar whose name is also a ConCommand
	// ("unable to link sm_fastspawn and sm_fastspawn because one or more is a
	// ConCommand"), which made server.cfg settings for the cvar unreliable.
	RegConsoleCmd("fastspawn", Cmd_FastSpawn, "Query or toggle fast spawn (admins)");
	RegConsoleCmd("sm_fs", Cmd_FastSpawn, "Query or toggle fast spawn (admins)");
}

public void OnConfigsExecuted()
{
	// 强制零秒重生:任何 cfg 的执行顺序/内容都无法把它改回非零。
	g_hRespawnTime.SetFloat(0.0);
}

// --------------------------------------------------------------- 单人战役判定
//
// 这套插件原本只为死亡竞赛写, 但同一个 SourceMod 装在两个环境里跑
// (单人战役 listen server + 死亡服), 而 fast_spawn 的每条行为都只在 DM 下成立:
//
//   * 单人战役里死亡 = 读档, 不是重生。零秒重生会把玩家从刚读的档里拽出来,
//     剥武器更会直接毁掉手上的装备。
//   * 死亡时的武器处理(FS_OnTakeDamageAlivePost)是为 DM 的武器掉落问题写的。
//     它必须挂在伤害**结算之后**并按血量判断真死。早期版本挂在结算前的
//     OnTakeDamage 里、用「原始 damage >= 血量」预测致死 —— 只要场上有别的插件
//     做伤害减免(例如把跌落伤害封顶), 原始伤害会被误判成致死, 武器提前剥光,
//     而玩家其实还活着: 「受到高伤害后身上的武器消失」。这正是该 bug 的根因,
//     现已改为 Post + GetClientHealth() <= 0。
//     回调按 SDKHook() 注册顺序 = 插件加载顺序执行, 结算前拿到的必然是未减免的
//     原始值 —— 所以这不是"挑个好顺序"能解决的问题, 只能换判定点。
//
// 判据: 战役地图全部形如 bm_c<数字>*(bm_c0a0a … bm_c5a1a); DM 侧地图是
// dm_*/de_*/bm_bunnyrace_beta2, **没有任何地图以 bm_c<数字> 开头**, 所以前缀
// 匹配安全。判定写错时默认偏向 DM(即保留本插件原有行为)。
bool FS_Campaign()
{
	if (g_iMapCampaign == -1)
	{
		char sMap[PLATFORM_MAX_PATH];
		GetCurrentMap(sMap, sizeof(sMap));

		g_iMapCampaign = (strncmp(sMap, "bm_c", 4) == 0
			&& sMap[4] >= '0' && sMap[4] <= '9') ? 1 : 0;

		LogMessage("[fast_spawn] map \"%s\" -> %s", sMap, g_iMapCampaign
			? "singleplayer campaign: fast spawn disabled"
			: "deathmatch: fast spawn enabled");
	}

	return g_iMapCampaign == 1;
}

// 所有 fast_spawn 行为的统一闸门: cvar 开着 **且** 不在战役地图里。
bool FS_Active()
{
	return g_hEnabled.BoolValue && !FS_Campaign();
}

public Action Cmd_FastSpawn(int client, int args)
{
	if (client < 1 || client > MaxClients || !IsClientInGame(client))
	{
		return Plugin_Handled;
	}

	char sArg[16];
	if (args >= 1)
	{
		GetCmdArg(1, sArg, sizeof(sArg));
	}

	// bare command: report current state to anyone
	if (!strlen(sArg))
	{
		if (g_hEnabled.BoolValue)
		{
			PrintToChat(client, "%t", "fs_status_on", g_hRespawnTime.FloatValue);
		}
		else
		{
			PrintToChat(client, "%t", "fs_status_off");
		}
		PrintToChat(client, "%t", "fs_usage");
		return Plugin_Handled;
	}

	if (!CheckCommandAccess(client, "fastspawn", ADMFLAG_GENERIC, true))
	{
		PrintToChat(client, "%t", "fs_no_admin");
		return Plugin_Handled;
	}

	bool bNew;
	if (StrEqual(sArg, "on", false) || StrEqual(sArg, "1", false) || StrEqual(sArg, "enable", false))
	{
		bNew = true;
	}
	else if (StrEqual(sArg, "off", false) || StrEqual(sArg, "0", false) || StrEqual(sArg, "disable", false))
	{
		bNew = false;
	}
	else if (StrEqual(sArg, "toggle", false))
	{
		bNew = !g_hEnabled.BoolValue;
	}
	else
	{
		PrintToChat(client, "%t", "fs_usage");
		return Plugin_Handled;
	}

	if (bNew == g_hEnabled.BoolValue)
	{
		if (g_hEnabled.BoolValue)
		{
			PrintToChat(client, "%t", "fs_status_on", g_hRespawnTime.FloatValue);
		}
		else
		{
			PrintToChat(client, "%t", "fs_status_off");
		}
		return Plugin_Handled;
	}

	g_hEnabled.SetInt(bNew ? 1 : 0);

	char sName[MAX_NAME_LENGTH];
	GetClientName(client, sName, sizeof(sName));
	PrintToChatAll("%t", bNew ? "fs_changed_on" : "fs_changed_off", sName);

	return Plugin_Handled;
}

public void OnClientPutInServer(int client)
{
	g_fDeathTime[client] = 0.0;
	// 判定点必须是 OnTakeDamageAlive 的 **Post**, 不能是 OnTakeDamage:
	// OnTakeDamage 在伤害结算**之前**跑, 里面的 damage 是未经其他回调处理的
	// 原始值。若有别的插件做伤害减免(或将来加护甲), 原始伤害 >= 血量会被
	// 误判成致死 → 武器被提前剥光, 而玩家其实还活着。Post 里血量已经是最终值,
	// GetClientHealth() <= 0 就是"真的死了"。
	if (!SDKHookEx(client, SDKHook_OnTakeDamageAlivePost, FS_OnTakeDamageAlivePost))
	{
		LogError("[fast_spawn] SDKHook_OnTakeDamageAlivePost failed on client %d", client);
	}
}

public void OnClientDisconnect(int client)
{
	g_fDeathTime[client] = 0.0;
}

public Action Event_Death(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));

	if (client && IsClientInGame(client))
	{
		g_fDeathTime[client] = GetGameTime();
	}

	return Plugin_Continue;
}

// 重生刷默认装备时武器有几率掉地上的根因: GiveDefaultItems 在 player_spawn 之后
// (CHL2MP_Player::Spawn 里 BaseClass::Spawn() 返回后才调)刷武器, 走
// GiveNamedItem → DispatchSpawn → 武器 Spawn(FallInit) → Touch(this) →
// DefaultTouch → CHL2MP_Player::BumpWeapon。BumpWeapon 里有一道视线门:
//   if (!pWeapon->FVisible(this, MASK_SOLID) && !(GetFlags() & FL_NOTARGET))
//       return false;
// 当玩家被 spawn_distribute 传到静止 bot 身上(其位置占用判定刻意排除 bot, 见
// spawn_distribute.sp), 武器出生在 bot 的 bbox 里 → FVisible 从武器中心到玩家
// 眼睛的 trace 被 bot 挡住(startsolid)→ 返回 false → BumpWeapon 拒绝装备 →
// FallInit 的 FallThink 把武器掉到地上(有几率, 取决于是否恰好叠到 bot)。
// 其余门(IsAllowedToPickupWeapons/pOwner/Weapon_CanUse/CanHavePlayerItem)经
// 源码核对全部恒真, FVisible 是唯一会间歇失败的门。
// 修法: player_spawn 先于 GiveDefaultItems, 在这里给玩家挂 FL_NOTARGET, 使上面的
// 门第二项 !(FL_NOTARGET) 为 false → 整条门为 false → 绕过 FVisible 直接装备;
// 下一帧 RequestFrame 再清掉。FL_NOTARGET 只影响这一帧的视线/AI 判定, HL2MP
// 无 NPC 敌人(全是玩家), 无副作用。仅在 FS_Active() 为真时生效(与死亡时的
// FS_OnTakeDamageAlivePost 一致; 比赛期 bms_match 置 sm_fastspawn=0, 单人战役由
// FS_Campaign() 关掉, 两种情况都不干预)。
public Action Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
	if (!FS_Active())
	{
		return Plugin_Continue;
	}

	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client < 1 || client > MaxClients || !IsClientInGame(client))
	{
		return Plugin_Continue;
	}

	SetEntityFlags(client, GetEntityFlags(client) | FL_NOTARGET);
	RequestFrame(FS_ClearNoTarget, GetClientUserId(client));

	return Plugin_Continue;
}

void FS_ClearNoTarget(any iUserID)
{
	int client = GetClientOfUserId(view_as<int>(iUserID));
	if (client < 1 || client > MaxClients || !IsClientInGame(client))
	{
		return;
	}

	SetEntityFlags(client, GetEntityFlags(client) & ~FL_NOTARGET);
}

// 致命伤害结算**之后**才处理武器, 用血量判断真死。
//
// 为什么不能在 OnTakeDamage(结算前)里按原始伤害预测: 那道回调拿到的是未经其他
// 回调处理的 damage, 任何伤害减免(别的插件 / 将来的护甲)都会让 "原始伤害 >= 血量"
// 误判成致死, 结果是玩家明明没死, 身上的武器却被提前剥光了 —— 就是"受到高伤害后
// 武器消失"那个 bug。Post 里血量已是最终值, GetClientHealth() <= 0 才是真死。
//
// 死亡时的行为:
//   - 真人: 武器**掉到地上**(还能捡回来), 而不是直接销毁。
//   - bot:  只删非手持的武器; 手持那把留给原生 Event_Killed 掉落。
// 手雷/蚁狮/遥控炸弹/绊雷是捡来的消耗品, Drop() 对它们不产生可拾取实体, 留在身上。
// 只在 FS_Active() 为真时生效 —— 比赛期 bms_match 把 sm_fastspawn 置 0(保留正常
// 掉落/拾取), 单人战役由 FS_Campaign() 关掉。
public void FS_OnTakeDamageAlivePost(int victim, int attacker, int inflictor, float damage, int damagetype, int weapon, const float damageForce[3], const float damagePosition[3], int damagecustom)
{
	if (!FS_Active())
	{
		return;
	}

	if (victim < 1 || victim > MaxClients || !IsClientInGame(victim))
	{
		return;
	}

	// 还活着: 什么都不做。
	if (GetClientHealth(victim) > 0)
	{
		return;
	}

	// bot 不铺满一地武器: 只留原生掉落(Event_Killed 掉"当前手持"那一把), 其余
	// 槽位直接删掉 —— 0 秒重生在 PlayerDeathThink 之前就 Spawn() 了, 旧武器不会
	// 像原生那样被 RemoveAllItems 清掉; 重生时 GiveDefaultItems 对已拥有的武器走
	// dedup 不再补发, 偏偏 m_hActiveWeapon 已被死亡清空 → bot 两手空空。
	if (IsFakeClient(victim))
	{
		FS_RemoveNonActiveWeapons(victim);
		return;
	}

	FS_DropWeapons(victim);
}

void FS_RemoveNonActiveWeapons(int client)
{
	int iActive = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");

	for (int slot = 0; slot <= 5; slot++)
	{
		int weapon = GetPlayerWeaponSlot(client, slot);

		if (weapon == -1 || weapon == iActive)
		{
			continue;
		}

		char sClass[64];
		GetEntityClassname(weapon, sClass, sizeof(sClass));

		if (FS_IsCarriedItem(sClass))
		{
			continue;
		}

		RemovePlayerItem(client, weapon);
		RemoveEntity(weapon);
	}
}

// 手雷/蚁狮/遥控炸弹/绊雷是捡来的消耗品, 不是可以扔地上再捡回来的枪: Drop() 对
// 它们不产生可拾取的世界实体, FS_DropWeapons 会落到 RemoveEntity 分支, 等于死亡
// 时被静默删掉。DM 地图上的补给是 item_weapon_frag 这类一次性拾取物, 删了就再也
// 拿不到, 所以这些留在身上, 枪照常掉。
bool FS_IsCarriedItem(const char[] sClass)
{
	return StrEqual(sClass, "weapon_frag") || StrEqual(sClass, "weapon_snark")
		|| StrEqual(sClass, "weapon_satchel") || StrEqual(sClass, "weapon_tripmine");
}

void FS_DropWeapons(int client)
{
	for (int slot = 0; slot <= 5; slot++)
	{
		int weapon;
		while ((weapon = GetPlayerWeaponSlot(client, slot)) != -1)
		{
			char sClass[64];
			GetEntityClassname(weapon, sClass, sizeof(sClass));

			if (FS_IsCarriedItem(sClass))
			{
				break;
			}

			SDKHooks_DropWeapon(client, weapon);

			// 掉不下来的(伪武器/没有 owner 的)直接移除, 别在这里打转。
			if (GetPlayerWeaponSlot(client, slot) == weapon)
			{
				RemovePlayerItem(client, weapon);
				RemoveEntity(weapon);
			}
		}
	}
}

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon, int &subtype, int &cmdnum, int &tickcount, int &seed, int mouse[2])
{
	if (!FS_Active())
	{
		return Plugin_Continue;
	}

	if (client < 1 || client > MaxClients || !IsClientInGame(client))
	{
		return Plugin_Continue;
	}

	if (!FS_IsRespawnEligible(client))
	{
		return Plugin_Continue;
	}

	if (g_fDeathTime[client] > 0.0 && GetGameTime() - g_fDeathTime[client] >= g_hRespawnTime.FloatValue)
	{
		// Stagger burst respawns: at most sm_fastspawn_batch players respawn per
		// game tick. A kill burst (many deaths in one tick) would otherwise fire
		// N DispatchSpawn calls in a single tick and spike the server. Deferred
		// players keep their death time and retry on the next tick.
		int iTick = GetGameTickCount();
		int iBatch = g_hBatch.IntValue;

		if (iBatch <= 0)
		{
			iBatch = 1;
		}

		if (iTick != g_iBatchTick)
		{
			g_iBatchTick = iTick;
			g_iBatchCount = 0;
		}

		if (g_iBatchCount >= iBatch)
		{
			return Plugin_Continue;
		}

		g_iBatchCount++;
		g_fDeathTime[client] = 0.0;
		// Defer the real DispatchSpawn to a frame boundary. Calling Spawn()
		// re-entrantly from OnPlayerRunCmd (i.e. inside PhysicsSimulate /
		// PlayerRunCommand) makes the death->alive transition land in the same
		// client update as the death, so the client interpolates back to the
		// death origin instead of snapping to the spawn point ("respawn in
		// place"), and the whole loadout give runs mid-movement (lag / weapon
		// spawn spam). RequestFrame runs at the start of the next frame,
		// outside the movement loop.
		RequestFrame(FS_RespawnFrame, GetClientUserId(client));
	}

	return Plugin_Continue;
}

// Deferred respawn target for human players (see OnPlayerRunCmd). Runs at a
// frame boundary, outside PlayerRunCommand/PhysicsSimulate, so Spawn() is not
// re-entrant. Re-validate eligibility: the player may have died again,
// disconnected, or been respawned by another plugin in the meantime.
void FS_RespawnFrame(any iUserID)
{
	int client = GetClientOfUserId(view_as<int>(iUserID));

	if (client < 1 || client > MaxClients || !IsClientInGame(client))
	{
		return;
	}

	if (!FS_IsRespawnEligible(client))
	{
		return;
	}

	DispatchSpawn(client);
}

public void OnMapStart()
{
	// 换图后判据要重算(缓存跨图会错判)
	g_iMapCampaign = -1;

	// Server-side bots never fire OnPlayerRunCmd (they call PlayerRunCommand
	// directly, bypassing the engine's RunPlayerMove - cf. hl2mp_bot_temp.cpp),
	// so poll them on a timer for instant respawns as well.
	CreateTimer(0.1, Timer_RespawnBots, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_RespawnBots(Handle timer)
{
	if (!FS_Active())
	{
		return Plugin_Continue;
	}

	// Batch-cap bot respawns the same way human respawns are capped, so a burst
	// of bot deaths can't all DispatchSpawn in the same timer tick either.
	int iBatch = g_hBatch.IntValue;

	if (iBatch <= 0)
	{
		iBatch = 1;
	}

	int iSpawned = 0;

	for (int i = 1; i <= MaxClients; i++)
	{
		if (iSpawned >= iBatch)
		{
			break;
		}

		if (!IsClientInGame(i) || !IsFakeClient(i) || !FS_IsRespawnEligible(i))
		{
			continue;
		}

		if (g_fDeathTime[i] > 0.0 && GetGameTime() - g_fDeathTime[i] >= g_hRespawnTime.FloatValue)
		{
			g_fDeathTime[i] = 0.0;
			DispatchSpawn(i);
			iSpawned++;
		}
	}

	return Plugin_Continue;
}

// Dead players keep their team in BM DM (hl2mp semantics: participants are
// team 0 in FFA, voluntary/forced spectators are moved to team 1 by
// ChangeTeam and never die). The original check (GetClientTeam <= 1, CS
// semantics where team 0 = unassigned/spectator) blocked every dead
// participant on team 0 - instant respawn never fired for anyone.
bool FS_IsRespawnEligible(int client)
{
	if (IsPlayerAlive(client))
	{
		return false;
	}

	if (GetClientTeam(client) == 1)
	{
		return false;
	}

	// 主动观战(FIXED=3/IN_EYE=4/CHASE=5/POI=6/ROAMING=7)不允许被零秒重生
	// 拉回比赛;死亡镜头(DEATHCAM=1/FREEZECAM=2)是临死瞬间的过渡状态,
	// 仍走零秒重生。
	if (GetEntProp(client, Prop_Send, "m_iObserverMode") >= 3)
	{
		return false;
	}

	return true;
}
