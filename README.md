<p align="center">
  <img src="assets/banner.svg" alt="ExitLane banner" width="100%">
</p>

<p align="center">
  <img alt="Smoke tests" src="https://img.shields.io/badge/smoke%20tests-included-22c55e?style=flat-square">
  <img alt="Platform" src="https://img.shields.io/badge/platform-Windows%2010%2F11-0ea5e9?style=flat-square">
  <img alt="PowerShell" src="https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?style=flat-square&logo=powershell&logoColor=white">
  <img alt="Tailscale" src="https://img.shields.io/badge/Tailscale-1.106.x-242424?style=flat-square&logo=tailscale&logoColor=white">
  <img alt="License" src="https://img.shields.io/badge/license-MIT-f59e0b?style=flat-square">
  <img alt="Version" src="https://img.shields.io/badge/version-1.0.0-22d3ee?style=flat-square">
</p>

<h1 align="center">ExitLane</h1>
<p align="center"><strong>开着 Tailscale 出口节点，也能让指定应用走本地直连。</strong><br>
Destination-based split tunneling for Tailscale exit nodes on Windows — one command on, one command undo.</p>

<p align="center">
  <a href="README.en.md">English</a> ·
  <a href="#-一分钟上手">快速开始</a> ·
  <a href="#-配置参考">配置</a> ·
  <a href="docs/HOW-IT-WORKS.md">原理详解</a> ·
  <a href="CHANGELOG.md">更新日志</a>
</p>

---

## 😵 要解决的问题

在 Windows 上打开 Tailscale 的**出口节点（Exit Node）** 后，所有流量都会绕到境外节点再到目标。国内的 API、网盘、内网管理后台全部被拖慢到不可用 —— 尤其是和 AI 服务的长连接，延迟高到直接超时。

网上的常规建议是「加一条更具体的路由走本地网关」。**实测没用。** 因为 Tailscale 在启用出口节点时会在 Windows 上额外拉起一个隐藏的保护进程：

```text
tailscaled.exe /firewall
```

它在 WFP（Windows Filtering Platform）的出站网卡层拦截一切非隧道流量：路由表写得再对，包也出不去（`WSAEACCES 10013`）。这就是为什么很多「分流教程」照抄了路由命令却依然不通。

**ExitLane 把这三件事一起做掉：**

1. 🛣️ **更具体的路由** → 指定前缀（域名解析出的 IP / CIDR）走物理网关
2. 📌 **hosts 钉住** → 被绕过的域名固定解析到国内/已知可用的 IP，不受出口节点 DNS 影响
3. 🔓 **解除 kill-switch** → 结束 `/firewall` 子进程，让直连的包真正能离开网卡

其余流量照常走 Tailscale 出口节点，两条路互不干扰。

```mermaid
flowchart LR
    App["应用 / 浏览器"] --> RT["Windows 路由表<br/>最长前缀匹配"]
    RT -->|"命中 bypass 前缀"| NIC["物理网卡<br/>Wi-Fi / Ethernet"]
    RT -->|"默认 0.0.0.0/0"| TS["Tailscale 隧道<br/>100.100.100.100"]
    TS --> EXIT["Exit Node<br/>海外出口"]
    FW["tailscaled /firewall<br/>kill-switch (WFP)"] -. "阻断直连" .-> NIC
    EL["ExitLane"] -->|"① 写路由"| RT
    EL -->|"② 写 hosts 钉选"| App
    EL -->|"③ 结束子进程"| FW
```

---

## ⚡ 一分钟上手

**环境要求：** Windows 10/11 · Windows PowerShell 5.1+（系统自带）· 已登录并选好 Tailscale 出口节点 · 一份按自己网络改好的 profile。

```powershell
# 1. 获取
git clone https://github.com/boming19/exitlane.git
cd exitlane

# 2. 看当前状态（只读，不需要管理员）
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 status

# 3. 一键开启分流（会弹 UAC，点"是"）
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 on -ExitNode your-exit-node

# 4. 关闭出口节点（恢复纯直连）
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 off

# 5. 彻底还原：删路由、删 hosts 钉选、关出口节点、恢复 Tailscale DNS
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 undo
```

`on` 的完整流程（幂等，可重复执行）：

```text
[INFO] ExitLane 1.0.0 on - profile 'deepseek-cn'
[INFO] uplink: WLAN ifIndex=8 gw=10.69.0.1
[INFO] route + 61.170.0.0/16 persistent
[INFO] ...
[INFO] tailscale prefs: accept-dns=true exit-node-allow-lan-access=true
[INFO] hosts: wrote pin block 'deepseek-cn' (2 domains)
[INFO] exit node requested: your-exit-node
[INFO] exit node active: True
[INFO] unlock: physical link usable
[INFO] probe DeepSeek API (chat)          HTTP 401  255 ms
[INFO] probe Google (via tunnel)          HTTP 200  1098 ms
[OK]   ExitLane: enabled and verified.
```

> 上面是本项目在 Windows 11 + Wi-Fi 6E + Tailscale 1.106.4 上的真实运行输出（域名换成占位）。  
> **安全保险：** 如果开启出口节点后 mandatory probe 失败，ExitLane 会自动把出口节点关掉并恢复直连，不会把你锁死在断网状态。

---

## 🧰 命令

| 命令 | 需要管理员 | 作用 |
|---|---|---|
| `status` | 否 | 出口节点状态、kill-switch 是否在运行、物理链路是否可用、路由命中数、hosts 钉选、实时探测 |
| `on` | 是（自动弹 UAC） | 安装路由与 hosts 钉选 → 设置 Tailscale prefs → 请求出口节点 → 解除 kill-switch → 探测验证，失败自动回滚 |
| `off` | 否 | 关闭出口节点；保留路由和钉选，下次 `on` 更快 |
| `undo` | 是 | 删除本 profile 写入的全部路由、hosts 块，关闭出口节点，恢复 `accept-dns=true` |
| `version` / `help` | 否 | 版本与帮助 |

通用参数：`-Profile <path>`（默认 `profiles/deepseek-cn.json`）、`-ExitNode <name>`（覆盖 profile 里的 `exitNode`）、`-TimeoutSec <n>`（探测超时）、`-NoPause`（脚本化调用时不等待按键）。

日志默认写入 `%LOCALAPPDATA%\ExitLane\exitlane.log`。

---

## ⚙️ 配置参考

Profile 是一个 JSON 文件，随项目分发的 [`profiles/deepseek-cn.json`](profiles/deepseek-cn.json) 是完整可用的示例：

```jsonc
{
  "name": "deepseek-cn",                    // 唯一名字，用于 hosts 块标记与日志
  "exitNode": "",                           // 可留空，用 -ExitNode 传入；或写死节点名/IP
  "bypassCidrs": [                          // 走物理链路的 CIDR（/16、/24、/32 都行）
    "61.164.0.0/16", "61.170.0.0/16", "183.131.0.0/16", "116.205.0.0/16"
  ],
  "hostsPin": {                             // 域名 -> 要钉住的 IPv4 列表（按顺序写入 hosts）
    "api.deepseek.com": ["61.170.82.99", "183.131.191.171"],
    "www.deepseek.com": ["61.170.82.99"]
  },
  "resolveDomains": ["api.deepseek.com", "chat.deepseek.com"],
  // ↑ 启动时用系统 DNS 解析，只接受落在 bypassCidrs 内的地址，防止 CDN 解析到海外边缘
  "tailscale": { "acceptDns": true, "exitNodeAllowLanAccess": true },
  "probes": [                               // 验证用；mustReach=true 的项失败会触发自动回滚
    { "label": "DeepSeek API (chat)", "url": "https://api.deepseek.com/", "mustReach": true,  "timeoutSec": 8 },
    { "label": "DeepSeek Chat",       "url": "https://chat.deepseek.com/", "mustReach": false, "timeoutSec": 8 },
    { "label": "Google (via tunnel)", "url": "https://www.google.com/",    "mustReach": false, "timeoutSec": 12 }
  ]
}
```

### 写自己的 profile

1. 复制 `profiles/deepseek-cn.json` 成 `profiles/myprofile.json`，改 `name`。
2. `bypassCidrs` 填目标服务所在的网段；`hostsPin` 填要钉住的域名和 IP（可用 `nslookup 域名 223.5.5.5` 之类的国内 DNS 查到）。
3. `resolveDomains` 填希望自动解析并直连的域名，脚本只会采纳落在 `bypassCidrs` 里的解析结果。
4. `probes` 里放一个「必须能通」的接口（`mustReach: true`）；它不通时脚本会自动把出口节点关掉，保证你不会断联。
5. 用 `-Profile .\profiles\myprofile.json` 运行。

> ⚠️ Profile 里的 IP 是**某个时间点的快照**，服务的 CDN 会换 IP。`status` 里 mandatory probe 变红时，先用国内 DNS 重新查 IP 并更新 `hostsPin`。

---

## 🔬 工作原理（为什么别人只写路由不行）

| 层 | Tailscale 出口节点开启时的行为 | ExitLane 的对策 |
|---|---|---|
| 路由表 | 写入 `0.0.0.0/0` 指向 `100.100.100.100`（Tailscale 网卡） | 写入更具体的 `/16`、`/32` 路由指向物理网关；Windows 最长前缀优先，命中物理网卡 |
| DNS | 接管为 `100.100.100.100`，再经出口节点解析 | 保持 `accept-dns=true`（国外域名才能正确解析），只把要直连的域名用 hosts 钉到国内 IP，hosts 优先级高于 DNS |
| 出站过滤 | 拉起 `tailscaled.exe /firewall`，在 WFP 的 `ALE_AUTH_CONNECT` 层只放行隧道/回环/局域网/53端口 | 结束这个子进程（`Stop-Process -Force`），物理链路立即恢复可用（实测 223.5.5.5:443 由 `WSAEACCES` 变 31 ms 可通） |
| 断线保护 | 出口节点重连/重启后会重新拉起 kill-switch | 重新执行一次 `on` 即可；`status` 会明确显示 `kill-switch: ACTIVE` |

完整实测数据、排错步骤与原理推导见 👉 [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md)。

---

## 🛡️ 安全与回滚

- **不修改 Tailscale 安装文件、不注入、不替换二进制**；只做路由、hosts、prefs 三件官方支持的事，以及结束一个由 Tailscale 拉起的普通子进程。
- **失败自动回滚**：`mustReach` 探测失败 → 自动 `tailscale set --exit-node=`，网络立刻回到直连。
- **一键退出**：`.\src\ExitLane.ps1 undo` 清理全部改动；`off` 只关出口节点。
- **重启后**：持久路由与 hosts 钉选仍在，但 kill-switch 会随出口节点重新出现；重新跑 `on` 即可。若想开机自动修复，可把 `on` 加进任务计划程序。
- **日志**：每一步写 `%LOCALAPPDATA%\ExitLane\exitlane.log`，出问题先看它。

---

## ⚠️ 已知限制

- **仅 IPv4**：IPv6 目的地不走本方案的 bypass 逻辑。
- **按目的地分流，不是真正的按进程分流**：ExitLane 根据目标 IP/CIDR/域名决定路径；同一进程若同时访问被 bypass 与未被 bypass 的地址，两类流量会走不同路径（这通常正是我们想要的）。
- **解除 kill-switch 会失去泄漏保护**：出口节点断线时，原本应被拦截的直连流量可能回退到本地网络。这是分流的必然取舍。
- **Tailscale 版本相关**：kill-switch 机制在 Tailscale for Windows 1.106.x 上验证；未来版本若改变进程模型或加回保护，可能需要更新（欢迎提 issue）。
- **hosts 里的 IP 是快照**：CDN 换 IP 后需更新 profile；`resolveDomains` 有 CIDR 过滤，不会把海外边缘误当直连。
- 仅在 Windows 10/11 上适用；macOS/Linux 的分流方式不同（可直接用系统/客户端能力）。

---

## 🌟 Roadmap

- [ ] 真正按进程匹配（ETW / WFP 调用方上下文）的 bypass 列表
- [ ] GUI 托盘：状态灯、一键开关、失败通知
- [ ] 自动检测 CDN 换 IP 并从国内 DNS 刷新 `hostsPin`
- [ ] 开机自启 / 出口节点重连后自动 `on`
- [ ] IPv6 支持
- [ ] Winget / Scoop 安装包

欢迎 PR！见 [CONTRIBUTING.md](CONTRIBUTING.md)。

---

## 📄 许可

[MIT](LICENSE) © 2026 ExitLane contributors

本项目与 Tailscale Inc. 无关联。Tailscale 是其各自权利人的商标。
