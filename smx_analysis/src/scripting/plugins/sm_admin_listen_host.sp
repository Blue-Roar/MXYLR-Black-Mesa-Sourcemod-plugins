/**
 * sm_admin_listen_host — 让 listen server 上主机的控制台也能打开 sm_admin 菜单
 *
 * 问题
 * ----
 * listen server(本机开服)上, 主机在自己的控制台敲 sm_admin 时, 命令以
 * client 0 到达 SourceMod。官方 adminmenu.smx 只认 in-game 的客户端, 于是
 * 无论主机是否已进游戏, 都会报「Command is in-game only」。同样地, 任何
 * 通过 FakeClientCommandEx(client, "sm_admin") 转发的封装(例如团队加入限制
 * 插件里的 sm_a)在主机端也会撞上这道门。
 *
 * 专用服务器不受影响 —— 那里 client 0 本来就没人能当"主机"。
 *
 * 为什么要单独做这个模块
 * ----------------------
 * adminmenu 是 SourceMod 官方插件, 本仓库刻意**不**把它编进 BMAG(否则会与
 * 用户自装的 adminmenu.smx 重复注册 sm_admin 等命令)。所以官方那份的
 * "client 0 一律拒绝"逻辑不能直接改;这里改用命令监听在派发前截住
 * client == 0 的 sm_admin, 换成主机玩家的 client 重新派发。
 *
 * 一旦上游 adminmenu 修掉了这一点, 直接删掉本模块即可(见 README 记录)。
 *
 * 实现要点
 * --------
 * - 只在非专用服且 command 为 sm_admin 且 client == 0 时介入。
 * - 用 FakeClientCommandEx 重新派发到主机玩家: 这是**延迟**派发(下一帧),
 *   不会与当前正在处理的命令重入, 也就不会再次触发本监听(client 变成主机
 *   的 slot, 不再是 0)。
 * - 找不到主机玩家时原样放行, 让官方插件给出它自己的提示。
 * - 本模块不注册任何命令、不建 cvar, 也不依赖 adminmenu 是否已加载 ——
 *   adminmenu 不在时监听本身不产生副作用。
 */

#include <sourcemod>

public Plugin myinfo =
{
	name = "sm_admin listen-host forward",
	author = "MXYLR",
	description = "Forward console sm_admin (client 0) to the host on a listen server, where the stock adminmenu rejects it",
	version = "1.0.0",
	url = ""
};

public void OnPluginStart()
{
	// 监听必须在 adminmenu 注册 sm_admin 之后仍然生效: AddCommandListener
	// 对未注册的命令同样有效(它挂在命令分发上, 不要求命令已存在), 所以这里
	// 不必考虑加载顺序。
	AddCommandListener(Listener_SmAdmin, "sm_admin");
}

public Action Listener_SmAdmin(int iClient, const char[] sCommand, int iArgs)
{
	// 只处理"主机在自己的控制台里敲命令"这一种情况。
	if (iClient != 0 || IsDedicatedServer())
	{
		return Plugin_Continue;
	}

	int iHost = GetListenServerHost();
	if (iHost == 0)
	{
		// 主机还没进游戏(或找不到), 交给官方 adminmenu 去报它自己的错。
		return Plugin_Continue;
	}

	LogMessage("[sm_admin] console command forwarded to listen-server host (slot %d)", iHost);

	// FakeClientCommandEx 是延迟派发: 下一帧以主机的 client 身份重新执行,
	// 因此不会再以 client 0 回到本监听。
	FakeClientCommandEx(iHost, "sm_admin");
	return Plugin_Handled;
}

/**
 * 返回 listen server 的主机玩家 client, 找不到返回 0。
 *
 * 主机正常占 slot 1;这里再做一次兜底扫描, 以防某些 mod 的 slot 分配不同
 * (与上游 adminmenu 的修法保持一致)。
 */
stock int GetListenServerHost()
{
	if (IsDedicatedServer())
	{
		return 0;
	}

	if (IsClientConnected(1) && !IsFakeClient(1) && IsClientInGame(1))
	{
		return 1;
	}

	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientConnected(i) && !IsFakeClient(i) && IsClientInGame(i))
		{
			return i;
		}
	}

	return 0;
}
