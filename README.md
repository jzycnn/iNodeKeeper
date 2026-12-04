# iNodeKeeper

iNodeKeeper 在 Windows 登录会话中监测外网连通性。持续异常时，它重启当前会话中匹配安装路径的 H3C iNode 客户端。重启后若仍有连通性问题，它尝试激活 iNode 窗口并发送 Enter。iNode 自行管理认证和保存的账号信息。

## 环境要求

- Windows 11 和系统自带的 Windows PowerShell 5.1。
- H3C iNode PC 7.3 或兼容版本。先用当前 Windows 用户在 iNode 界面手动配置并确认 Enter 能触发连接。
- 当前用户可注册交互式计划任务，并可启动和结束自己的 iNode 客户端。受组织策略管理的电脑可能限制这些操作。

## 安装和首次检查

1. 已拿到源码交付 ZIP 时，完整解压即可。也可以从 GitHub 仓库的 **Code → Download ZIP** 下载所需分支的源码。从 [发布页](https://github.com/jzycnn/iNodeKeeper/releases) 下载时，选择该版本的 `iNodeKeeper-*.zip`。如有配套的 `.sha256` 文件，可用 `Get-FileHash -LiteralPath '实际下载的 ZIP 路径' -Algorithm SHA256` 核对。
2. 用平时操作 iNode 的 Windows 账号登录，先在 iNode 中手动连接一次。如果客户端安装在自定义目录，先按下文创建 `config.json`。如果之前手动运行了旧监控脚本，先在原窗口按 Ctrl+C。
3. 在解压目录双击 `Install.cmd`。安装器会将监控脚本写入当前用户的 `%LOCALAPPDATA%\iNodeKeeper`，注册计划任务并请求启动。以后该用户登录 Windows 时，任务也会启动。
4. 打开 Windows PowerShell，运行下方的日志命令。看到新的 `iNodeKeeper started` 和探测结果即表示监控已开始。如果没有新日志，查看任务计划程序里对应任务的状态和上次运行结果，也可按下文在前台运行以查看启动错误。

```powershell
Get-Content -LiteralPath "$env:USERPROFILE\iNodeKeeper\keeper_log.txt" -Tail 10
```

命令行安装使用系统自带的 Windows PowerShell。在解压目录执行下面的命令。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Manage-iNodeKeeper.ps1 -Action Install
```

这里的执行策略参数仅作用于这次 PowerShell 进程。

## 更新、停止和卸载

- **更新**。下载并解压新版，在新版目录运行 `Install.cmd`。安装会复用该用户的任务，替换监控脚本并启动新版本。现有日志和配置会保留。
- **停止**。在解压目录执行下面的 `Stop` 命令。下次登录同一账户会再次启动。若要暂停登录自启，可在任务计划程序中禁用对应任务。
- **启动**。执行下面的 `Start` 命令。如果手动禁用了任务，先在任务计划程序中启用它。
- **卸载**。双击 `Uninstall.cmd` 或运行下面的 `Uninstall` 命令。卸载会删除该用户的计划任务和已安装的监控脚本，保留配置、日志和 iNode 客户端。解压文件可自行删除。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Manage-iNodeKeeper.ps1 -Action Stop
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Manage-iNodeKeeper.ps1 -Action Start
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Manage-iNodeKeeper.ps1 -Action Uninstall
```

计划任务名为 `iNodeKeeper-<当前用户 SID>`，以该用户的交互式会话和有限权限运行，每位用户只注册一个任务。

## 配置和日志

默认优先查找 `C:\Program Files (x86)\iNode\iNode Client\iNodeClient.exe`，随后尝试系统的其他 Program Files 目录。自定义安装时，创建 `%USERPROFILE%\iNodeKeeper\config.json`，保存为 UTF-8 并填写实际的客户端绝对路径。修改后停止并重新启动任务。

```json
{
  "ClientPath": "D:\\Applications\\iNode\\iNodeClient.exe"
}
```

可在登录桌面中前台运行一次以观察输出。请先停止计划任务，以免与当前用户的计划任务争用互斥锁。

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\AutoKeepAlive.ps1 -ClientPath 'D:\Applications\iNode\iNodeClient.exe'
```

日志位于 `%USERPROFILE%\iNodeKeeper\keeper_log.txt`。当前文件达到约 2 MiB 后轮换，保留一个 `.1` 文件。日志记录探测结果、恢复、冷却和连接尝试。响应正文、跳转目的地址及认证凭据不会写入日志。

## 运行机制

每轮检查百度 HTTPS、MIUI HTTP 204 和 Microsoft HTTP 连通性响应。不跟随跳转。Web 探测都未得到预期响应时，额外向阿里和腾讯的公共 IP 发送 ICMP 探测。轮次之间等待 15 秒，DNS 解析和请求耗时会延长实际间隔。

| 日志结果 | 含义与处理 |
| --- | --- |
| `InternetReachable` | 至少一个站点返回预期结果，且未出现优先判定的门户信号。清除故障计数。探测只能说明目标可访问，无法读取 iNode 认证状态。 |
| `PortalSuspected` | HTTPS 未通过，同时出现 HTTP 511 或两个 HTTP 探测都出现门户迹象。按可能的认证中断计数。 |
| `NetworkUnreachable` | 三项 Web 探测均遇到传输失败，两项 ICMP 均没有响应。按连通性中断计数。 |
| `WebUnreachable` | 三项 Web 探测均遇到传输失败，至少一个 ICMP 目标响应。延长确认，仍允许持续故障触发恢复。 |
| `ProbeFailure` | 可用证据不足，例如单个重定向、端点异常或 TLS 错误。记录结果并重置连续故障计数。 |

连续 3 轮门户或网络异常可触发重启。连续异常序列中一旦出现仅 ICMP 可达的轮次，需要累计 6 轮。每次重启尝试结束后有 90 秒保护期。滚动 10 分钟内最多尝试 3 次，达到限制后冷却 5 分钟。保护和冷却期间继续记录探测结果，之后重新确认故障。这些计数在监控进程重启后重新开始。

## 限制与常见问题

- **为什么任务启动后看不到窗口？** 监控任务在后台运行。查看日志，或用任务计划程序检查对应任务的状态。
- **锁屏、注销或远程桌面断开后能自动认证吗？** 认证操作依赖已登录且可用的交互桌面。若在客户端停止后才锁屏，脚本仍会尝试把客户端重新启动，并在桌面不可用时跳过发送 Enter。
- **日志显示跳过 Enter。** 确认 iNode 窗口可见、客户端以相同用户和权限运行，并检查 iNode 是否有弹窗。Windows 可能拒绝前台切换。脚本在发送前核验前台窗口和进程，但窗口焦点仍可能在核验与系统处理按键之间发生变化。
- **能 ping 通却无法访问网页。** 查看各 Web 探测日志。代理、站点故障、区域限制或门户均可能影响外网探测。部分认证失效只能由 iNode 或网络管理员确认。
- **运行安装脚本时拒绝访问。** 检查 Windows 任务计划程序和组织策略。用实际操作 iNode 的账号安装，避免以其他用户注册任务。

## 本地验证

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Verify.ps1
```

验证脚本会解析 PowerShell 文件、检查 CMD 字节格式、测试跨进程互斥，构造 Windows 计划任务定义，用本机回环 HTTP 检查响应分类，并用模拟探测和临时文件验证状态机与安装流程。验证过程不会注册任务、启动真实 iNode 或发送 Enter。
