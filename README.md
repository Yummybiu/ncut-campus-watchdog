# NCUT Campus Watchdog

适用于 Windows 的校园网连接监测工具。它在检测到连续连接失败后核对本人账号的会话状态，按规则尝试恢复连接，并在失败后延长重试间隔。支持本机启用 TUN 的环境。

[![tests](https://github.com/Yummybiu/ncut-campus-watchdog/actions/workflows/tests.yml/badge.svg)](https://github.com/Yummybiu/ncut-campus-watchdog/actions/workflows/tests.yml)
![Windows](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?logo=windows&logoColor=white)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE?logo=powershell&logoColor=white)
![Node.js](https://img.shields.io/badge/Node.js-%E2%89%A518-339933?logo=nodedotjs&logoColor=white)
![Dependencies](https://img.shields.io/badge/runtime_dependencies-0-2ea44f)

> [!IMPORTANT]
> 本工具只适用于本人校园网账号的连接恢复，不会增加流量或绕过学校计费规则。请遵守学校网络管理规定。

## 先运行本地测试

如只想了解程序如何处理断线和重试，可以在安装 Node.js 22 的电脑上运行下面的命令。测试使用本地模拟服务，无需校园网账号或管理员权限，也不会安装计划任务。

```powershell
git clone https://github.com/Yummybiu/ncut-campus-watchdog.git
cd ncut-campus-watchdog
npm.cmd run check
npm.cmd test
```

如果当前 Node.js 进程启用了环境代理，测试域名 `portal.test` 可能被转发到代理服务。可在独立 PowerShell 窗口中先运行 `$env:NODE_USE_ENV_PROXY="0"`，再运行上述测试。

[状态判断](src/watchdog.js) · [门户响应处理](src/portal.js) · [重试和限流测试](tests/watchdog.test.js)

## 功能概览

| 功能 | 说明 |
| --- | --- |
| 保持 V2rayN 开启 | 固定解析校园网门户，并仅为门户地址维护精确的物理 `/32` 路由 |
| 自动恢复认证 | 门户离线时登录；明确报告流量耗尽时执行退出、确认离线、重新登录 |
| 保守防误触 | 连续失败阈值、账号匹配、冷却时间、每小时上限和指数退避 |
| 安全保存密码 | 使用当前 Windows 账号的 DPAPI CurrentUser 加密，不写入命令行或日志 |
| 最小权限运行 | 主监控以普通用户运行，只有受保护的路由助手使用 SYSTEM 权限 |
| 安装失败回滚 | 诊断、任务注册或启动失败时恢复旧目录、配置、凭据、路由和任务定义 |

## 为什么需要它

仅设置 `NO_PROXY` 或关闭 `10808` 系统代理，不能解决 sing-box TUN 的 Fake-IP 和路由接管问题。在目前已验证的 NCUT 网络环境中，默认配置将：

- 门户域名固定解析到校内地址 `10.0.0.250`；
- 为该地址维护一条物理网卡 `/32` 路由；
- 不修改系统 `hosts`、V2rayN 配置或其他公网路由。

`10.0.0.250` 来自当前校园网络实测，学校后续可能调整地址或拓扑。首次安装必须以现场诊断结果为准。

## 环境要求

- 北方工业大学校园网环境；
- Windows 10 或 Windows 11；
- Windows PowerShell 5.1；
- [Node.js](https://nodejs.org/) 18 或更高版本；
- 当前 Windows 账号属于本机 `Administrators` 组；
- 安装时当前 Windows 用户已经登录。

Microsoft Edge 仅在使用“手动访问门户”功能时需要。

不要在 UAC 窗口中切换到另一个管理员账号。安装器会核对提权前后的用户 SID，避免 DPAPI 凭据绑定到错误用户。

## 快速开始

### 1. 获取项目

```powershell
git clone https://github.com/Yummybiu/ncut-campus-watchdog.git
cd ncut-campus-watchdog
node --version
```

### 2. 分阶段安装

在普通 PowerShell 窗口中执行：

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\install.ps1 -DoNotStart
```

安装器会请求一次 UAC 权限，并提示输入校园网账号和密码。此阶段会：

1. 创建受保护的门户路由助手；
2. 读取门户状态并调用只读 challenge 接口；
3. 注册并启动 SYSTEM 路由任务，创建门户 `/32` 路由；
4. 注册主监控任务，但暂不启动它。

诊断结果中应满足：

- `portal.discovery.adapter` 为 `srun`；
- `portal.status.reachable` 不为 `false`；
- `portal.status.state` 为 `online` 或 `offline`；
- `portal.challenge.clientIpPresent` 为 `true`。

### 3. 无认证操作测试

```powershell
& "$env:LOCALAPPDATA\NCUTCampusWatchdog\app\watchdog.ps1" -Once -DryRun
```

`-DryRun` 不会登录或退出账号，但仍会访问探针和门户，并写入监控日志与连续失败状态。

### 4. 选择运行策略

保守模式不会在配额未知时退出账号：

```powershell
Start-ScheduledTask -TaskPath '\' -TaskName 'NCUT Campus Watchdog'
```

若要在月流量耗尽且门户没有明确配额字段时刷新备用包，可显式启用回退策略：

```powershell
.\install.ps1 -AllowFallbackRelogin
```

该参数会把安装配置中的回退开关写为 `true`，重新执行诊断、任务安装并启动主监控。以后不带此参数重装不会自动把开关改回 `false`；如需关闭，请编辑已安装的 `config.json` 后重新运行安装器。

> [!WARNING]
> Srun 的 `remain_bytes=0` 可能表示“不限量”，也可能表示“已经用尽”，因此不会单独触发退出。回退策略也无法完全区分流量耗尽、校园网出口故障和 V2rayN 节点故障，所以默认关闭；启用后仍受冷却、小时上限和账号匹配保护。

## 工作流程

```mermaid
flowchart TD
    A["每 30 秒访问两个 required 公网端点"] --> B{"任意一个成功?"}
    B -- "是" --> C["网络正常，不操作认证"]
    B -- "否，连续 3 次" --> D{"门户状态"}
    D -- "不可达或未知" --> E["不操作认证"]
    D -- "离线" --> F["登录"]
    D -- "在线" --> G{"账号匹配?"}
    G -- "否" --> E
    G -- "是" --> H{"明确耗尽或已启用回退?"}
    H -- "否" --> E
    H -- "是" --> I["退出 -> 确认离线 -> 登录"]
    F --> J["验证门户状态和公网连接"]
    I --> J
```

判定规则：

| 门户状态 | 动作 |
| --- | --- |
| 不可达或无法识别 | 不提交认证请求 |
| 离线 | 登录 |
| 在线，且明确报告流量耗尽 | 退出后重新登录 |
| 在线，但配额未知 | 默认不动作；仅在启用回退策略时重登 |
| 在线账号与配置账号不同 | 不动作，绝不退出其他账号 |

Cloudflare 和 AliDNS 是两个 required 探针端点，任意一个成功都表示网络可用。它们并非两条独立网络路径，通常共享同一个 TUN、代理节点和校园出口。Microsoft NCSI 只用于辅助诊断，不参与“网络健康”判定。

退出成功但登录失败时，工具会持久化“待登录”状态。为了优先恢复已经退出的会话，后续离线登录会绕过普通冷却和每小时次数限制，但仍受指数退避保护。

## V2rayN 开启时手动访问门户

```powershell
& "$env:LOCALAPPDATA\NCUTCampusWatchdog\app\open-portal.ps1"
```

该命令会打开独立的 Edge 配置目录、禁用浏览器代理，并把 `ip.ncut.edu.cn` 固定解析到 `10.0.0.250`，不会修改系统 `hosts`。

## 配置与运行文件

| 内容 | 路径或名称 |
| --- | --- |
| 配置 | `%LOCALAPPDATA%\NCUTCampusWatchdog\config.json` |
| DPAPI 加密凭据 | `%LOCALAPPDATA%\NCUTCampusWatchdog\credentials.json` |
| 主日志 | `%LOCALAPPDATA%\NCUTCampusWatchdog\data\watchdog.log` |
| 主监控任务 | `NCUT Campus Watchdog` |
| SYSTEM 路由任务 | `NCUT Campus Route Helper` |
| 受保护路由助手 | `%ProgramData%\NCUTCampusWatchdog` |

默认安全参数位于 [`config.example.json`](config.example.json)：

| 参数 | 默认值 | 作用 |
| --- | ---: | --- |
| `monitor.intervalSeconds` | `30` | 检查间隔 |
| `monitor.failureThreshold` | `3` | 连续失败阈值 |
| `monitor.cooldownMinutes` | `15` | 普通认证动作冷却时间 |
| `monitor.maxActionsPerHour` | `3` | 每小时普通认证动作上限 |
| `monitor.fallbackReloginWhenQuotaUnknown` | `false` | 配额未知时是否允许重登 |

修改 `portal.address` 后必须重新运行安装器，以同步受保护的路由白名单。

## 安全与隐私

- `%ProgramData%` 中的路由助手只允许 SYSTEM 和 Administrators 写入，普通 Users 只有读取和执行权限。
- DPAPI 是同一 Windows 账号/用户配置文件下的可逆加密；以同一账号运行的恶意程序仍可能解密凭据。执行登录时，明文密码会短暂存在于 PowerShell 和 Node.js 进程内存中。
- 不要提交或分享实际 `config.json`、`credentials.json`、`data/`、`portal-browser/`。仓库的 `.gitignore` 已默认排除主要运行数据。
- `-Diagnose` 输出可能包含校园网账号和客户端 IP；分享前请脱敏。日志不设计为记录密码、challenge token 或 cookie，但会包含时间、网络状态和错误信息。
- 每 30 秒会向 Cloudflare、AliDNS 和 Microsoft NCSI 发起探测，对方能够看到你的出口 IP。
- 手动门户使用独立 Edge 配置目录 `%LOCALAPPDATA%\NCUTCampusWatchdog\portal-browser`，其中可能持久化 cookie 和缓存。
- 保持 `portal.allowInsecureHttp=false` 和 `portal.ignoreTlsErrors=false`。开启它们会削弱认证材料的传输保护。

## 诊断与排查

```powershell
# 只读诊断
& "$env:LOCALAPPDATA\NCUTCampusWatchdog\app\watchdog.ps1" -Diagnose

# 查看计划任务
Get-ScheduledTask -TaskPath '\' -TaskName 'NCUT Campus Watchdog','NCUT Campus Route Helper'

# 查看门户物理路由
Get-NetRoute -DestinationPrefix '10.0.0.250/32'

# 查看最近日志
Get-Content "$env:LOCALAPPDATA\NCUTCampusWatchdog\data\watchdog.log" -Tail 50
```

安装后若只想手动执行一次检查：

```powershell
& "$env:LOCALAPPDATA\NCUTCampusWatchdog\app\watchdog.ps1" -Once
```

## 卸载

```powershell
& "$env:LOCALAPPDATA\NCUTCampusWatchdog\app\uninstall.ps1"
```

卸载器只删除身份完全匹配的计划任务、本工具记录的门户 `/32` 路由以及安装目录。保留整个 `%LOCALAPPDATA%\NCUTCampusWatchdog` 目录（包括应用副本、配置、加密凭据、日志和独立 Edge 配置）：

```powershell
& "$env:LOCALAPPDATA\NCUTCampusWatchdog\app\uninstall.ps1" -KeepData
```

## 开发与测试

项目运行时只使用 Node.js 标准库，没有第三方运行依赖。

```powershell
npm test
npm run test:wrapper
npm run check
```

测试覆盖 Srun 加密参数、JSONP 解析、登录/退出适配器、跨域重定向保护、决策表、限流恢复、PowerShell 凭据包装、路由白名单、junction 安全删除和计划任务身份匹配。

## 已知限制

- 凭据绑定到当前 Windows 用户；电脑重启后，需要该用户先登录，监控任务才会启动。
- 锁屏或仅断开远程桌面通常不会停止任务，但注销 Windows 用户会停止任务。
- 公网探针沿当前网络路径访问，包括 V2rayN TUN；代理节点故障可能触发显式回退策略。
- 存在多个物理默认路由时，助手会选择有效 metric 最低的硬件接口，复杂多网卡环境需要现场确认。
- 首次诊断只验证门户状态、challenge 和客户端 IP，不执行真实登录/退出；`n=200`、`type=1`、`encVer=srun_bx1` 的兼容性仍需在首次实际认证时观察。
- `10.0.0.250`、接口选择和其他校园网拓扑参数未来可能变化，不应脱离现场诊断直接套用。

## 协议依据

NCUT 校方公开资料中的门户地址为 `ip.ncut.edu.cn/srun_portal_pc?ac_id=1&theme=pro`，可确认门户属于深澜 Srun 且 `ac_id=1`。本项目使用该门户族的标准 `rad_user_info`、`get_challenge` 和 `srun_portal` 接口。

- [NCUT 校方 FAQ](https://cic.ncut.edu.cn/content.jsp?urltype=news.NewsContentUrl&wbtreeid=1031&wbnewsid=2080)
- [校方截图中的 Srun 地址](https://cic.ncut.edu.cn/__local/8/42/BA/DCA4332D1FE0FB7410E23585D26_0538C98A_864E9.png)
- [2025 新生网信指南](https://cic.ncut.edu.cn/info/1041/3277.htm)
