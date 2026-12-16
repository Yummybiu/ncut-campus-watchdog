# NCUT Campus Watchdog

[![tests](https://github.com/Yummybiu/ncut-campus-watchdog/actions/workflows/tests.yml/badge.svg)](https://github.com/Yummybiu/ncut-campus-watchdog/actions/workflows/tests.yml)

北方工业大学校园网的 Windows 断线重连脚本。电脑还连着校园网，网页却打不开时，脚本先检查外网是否可达。默认连续 3 轮都失败，才去查深澜门户的会话状态，决定是否需要重新登录。

只用于恢复本人账号的连接。流量和计费按学校规定执行。

## 安装

需要 Windows 10 或 11、Windows PowerShell 5.1 和 [Node.js](https://nodejs.org/) 18 或更高版本。脚本只用 Node.js 标准库，不用跑 `npm install`。

在校内网络下，登录平时使用的 Windows 账号。这个账号需要属于本机管理员组。打开普通 PowerShell 窗口，安装时在 UAC 弹窗里确认即可，别换成另一个账号，保存的凭据会绑定到当前用户。

```powershell
git clone https://github.com/Yummybiu/ncut-campus-watchdog.git
cd ncut-campus-watchdog
node --version
.\install.ps1 -DoNotStart
```

如果本机执行策略不允许运行脚本，可以在确认过脚本内容后，仅对当前 PowerShell 窗口执行 `Set-ExecutionPolicy -Scope Process Bypass`，再运行安装命令。

按提示输入自己的校园网账号和密码。`-DoNotStart` 只让主监控暂时停着。安装器仍会做门户诊断，注册计划任务，启动路由助手并添加门户的 `/32` 路由。诊断、任务注册或启动失败时，安装器会尝试恢复原来的目录、配置、凭据、路由和任务。

先看诊断输出。`portal.discovery.adapter` 应为 `srun`，`portal.status.state` 应为 `online` 或 `offline`，`portal.challenge.clientIpPresent` 应为 `true`。如果 `portal.status.reachable` 是 `false`，先确认门户地址和网卡。

### 先试跑一次

```powershell
$app = "$env:LOCALAPPDATA\NCUTCampusWatchdog\app"
& "$app\watchdog.ps1" -Once -DryRun
```

`-Once` 只检查一轮。加上 `-DryRun` 后仍会访问公网探针、更新本地状态，达到失败阈值时也会查询门户，但不会登录或退出。网络正常时，窗口里可能没有输出。用 `Get-Help "$app\watchdog.ps1" -Full` 可以查看参数。

确认诊断正常后，启动主监控。

```powershell
Start-ScheduledTask -TaskPath '\' -TaskName 'NCUT Campus Watchdog'
```

主监控以当前用户身份运行。重启电脑后要先登录 Windows。锁屏通常不影响运行，注销会停止任务。

## 重连规则

默认每 30 秒检查一次。Cloudflare 和 AliDNS 只要有一个能访问，就算网络正常。两个探针连续 3 轮都失败，才会按[门户状态](src/portal.js)决定下一步。Microsoft NCSI 只用于辅助诊断。

| 门户返回的状态 | 默认处理 |
| --- | --- |
| 离线 | 尝试登录 |
| 本人在线，明确报告流量耗尽 | 退出，确认离线后再登录 |
| 本人在线，配额未知或仍有剩余 | 保持当前会话 |
| 在线账号与配置不符、门户不可达或响应无法识别 | 不操作账号 |

普通认证操作至少间隔 15 分钟，每小时最多 3 次。退出成功但重新登录失败时，脚本会记下待登录状态。这类补登录不受普通冷却和小时上限约束，失败后仍会逐步拉长重试间隔。默认值见 [config.example.json](config.example.json)，判断逻辑在 [watchdog.js](src/watchdog.js)。

<details>
<summary>配额未知时重登（默认关闭）</summary>

深澜返回的 `remain_bytes=0` 可能表示不限量，也可能表示用尽，脚本不会只凭这个字段退出账号。两个探针通常共用同一条网络路径，代理节点或校园网出口故障也可能让它们同时失败。

如果确实需要在门户没有明确配额信息时重登，可以在仓库目录运行 `.\install.ps1 -AllowFallbackRelogin`。这会重新诊断、更新任务并启动监控。账号匹配、冷却和小时上限仍然生效。

这个开关会写入安装目录下的 `config.json`。想关掉它，需要先把 `monitor.fallbackReloginWhenQuotaUnknown` 改回 `false`，再运行安装器。直接省略参数重装会保留先前的值。

</details>

## 开着 TUN 时访问门户

V2rayN 开启 TUN 后，单独设置 `NO_PROXY` 可能仍然访问不到校内门户。脚本把 `ip.ncut.edu.cn` 解析到配置里的校内地址，路由助手只为这个地址维护一条经过物理网卡的路由。它不改系统 `hosts` 或 V2rayN 配置。

默认地址 `10.0.0.250` 来自当时的校园网环境，换了网络要重新确认。修改 `portal.address` 后要重跑安装器，同步路由助手的地址白名单。有多张物理网卡时，助手选择有效 metric 最低的接口。

要手动打开门户，可以运行下面的命令。它会用独立的 Edge 用户目录启动浏览器，并在这个实例中关闭代理。

```powershell
& "$env:LOCALAPPDATA\NCUTCampusWatchdog\app\open-portal.ps1"
```

## 排查问题

```powershell
$root = "$env:LOCALAPPDATA\NCUTCampusWatchdog"
& "$root\app\watchdog.ps1" -Diagnose
Get-ScheduledTask -TaskPath '\' -TaskName 'NCUT Campus Watchdog','NCUT Campus Route Helper'
Get-NetRoute -DestinationPrefix '10.0.0.250/32'
Get-Content "$root\data\watchdog.log" -Tail 50
```

`-Diagnose` 单独检查探针和门户，不会登录。`-Once` 单独使用时可能触发重连。提交问题时请先遮掉诊断里的账号和 IP。

日志每行是一条 JSON。`consecutiveFailures` 记录连续失败的轮数，`reason` 说明这一轮为什么登录或暂时跳过。登录后再测外网，`restored` 才表示这次复查有没有通过。

<details>
<summary>本地文件、权限和隐私</summary>

- 配置、凭据和日志分别在 `%LOCALAPPDATA%\NCUTCampusWatchdog` 下的 `config.json`、`credentials.json` 和 `data\watchdog.log`。`portal-browser\` 里可能有 Cookie 和缓存。请勿上传这些文件。
- 密码用当前 Windows 用户的 DPAPI 加密。同一用户下的进程仍可能解密凭据，认证时明文会短暂出现在进程内存里。
- 只有路由助手使用 SYSTEM 权限。助手位于 `%ProgramData%\NCUTCampusWatchdog`，仅 SYSTEM 和管理员有写权限。
- 保持 `portal.allowInsecureHttp` 和 `portal.ignoreTlsErrors` 为 `false`。定期探测的服务会看到你的出口 IP。

</details>

## 卸载

```powershell
& "$env:LOCALAPPDATA\NCUTCampusWatchdog\app\uninstall.ps1"
```

卸载器核对任务身份后，移除对应任务、记录的路由和安装目录。想保留当前用户目录下的应用副本、配置、凭据、日志和 Edge 数据，在命令末尾加 `-KeepData`。

## 开发

在 Windows PowerShell 5.1 里切到仓库根目录运行测试。测试用的是本地模拟服务，不用连接校园网或安装计划任务。CI 使用 Node.js 22。

```powershell
npm.cmd run check
npm.cmd test
npm.cmd run test:wrapper
```

如果 `portal.test` 被环境代理转发，可在单独的 PowerShell 窗口里设置 `$env:NODE_USE_ENV_PROXY="0"` 后再跑。重试和限流的用例在 [watchdog.test.js](tests/watchdog.test.js)。

### 校方资料

- [NCUT 校方 FAQ](https://cic.ncut.edu.cn/content.jsp?urltype=news.NewsContentUrl&wbtreeid=1031&wbnewsid=2080)
- [校方截图中的 Srun 地址](https://cic.ncut.edu.cn/__local/8/42/BA/DCA4332D1FE0FB7410E23585D26_0538C98A_864E9.png)
- [2025 新生网信指南](https://cic.ncut.edu.cn/info/1041/3277.htm)
