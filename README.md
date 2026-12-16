# Codex Harbor

<p align="center">
  <img src="Resources/AppIcon-1024.png" width="96" height="96" alt="Codex Harbor 白底蓝青渐变应用图标"><br>
  <strong>原生 macOS AI 开发控制中心</strong><br>
  管理 Codex 连接，让 ChatGPT 安全接入本地项目，并把修改、测试、构建与打包串成可验证的 Coding Task。
</p>

<p align="center">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-111111?logo=apple&logoColor=white">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white">
  <img alt="MCP" src="https://img.shields.io/badge/MCP-2026--07--28-2563EB">
  <img alt="License MIT" src="https://img.shields.io/badge/license-MIT-22C55E">
</p>

---

Codex Harbor 是一个面向 macOS 开发者的原生桌面应用。它把原本分散的 **Codex 账户/API 切换、ChatGPT MCP 接入、本地项目权限、文件修改、命令执行、测试构建、诊断与使用统计** 统一到一个控制面中。

它不是简单编辑 `~/.codex/config.toml` 的配置工具：Codex Harbor 会读取真实运行状态，以事务方式切换连接，对敏感配置和历史任务做保护，并通过独立的 `HarborChatGPTAgent` 将经过授权的本地开发能力暴露给 ChatGPT。

> Codex Harbor 是独立开源项目，不是 OpenAI 或 Cloudflare 的官方产品。

## 下载安装

- [v0.1.48 DMG · GitHub](https://github.com/ylgit1/CodexHarbor/releases/download/v0.1.48/Codex-Harbor-v0.1.48-local-arm64.dmg)
- [v0.1.48 发行版 · Gitee](https://gitee.com/yangxiaoyong01/CodexHarbor/releases/tag/v0.1.48)
- [SHA-256 校验清单](https://github.com/ylgit1/CodexHarbor/releases/download/v0.1.48/SHA256SUMS)

**v0.1.48 更新**

网络代理支持从文件导入单个 Peer 的 WireGuard 配置，包括仅使用 IPv6 的全隧道配置。导入时保留内置 WARP 和当前连接。手动导入要求跳过 TLS 证书校验的 Hysteria2 节点时，需单独确认风险，授权仅对本次导入生效。

**v0.1.47 更新**

工作台展示当前 Codex 连接的最近请求，可切换查看今天和近 7 天的请求趋势与 Token 用量。常用节点支持从收藏和最近使用中直接切换。侧栏按工作区和服务分组，去掉顶部品牌标识与侧栏分隔线。 打包部署在编译及资源准备完成后才解锁原签名钥匙串，增加私钥签名预检、阶段超时和失败后复用编译缓存。

**v0.1.46 更新**

工作台、侧栏和主要页面采用液态玻璃样式，设置集中到同一入口。「工作台」和「设置」与窗口控制按钮共用顶栏。网络代理统一订阅列表布局，精简连接区操作，支持在列表内直接搜索节点。

**v0.1.45 更新**

节点列表在同地址和端口的多份配置中优先选择 Mihomo 可加载的配置。普通订阅批量测速沿用同一份节点名单。

**v0.1.44 更新**

普通订阅的批量测速按地址和端口去重。「当前列表」测速覆盖当前筛选结果的所有分页，「全部」测速覆盖整个分组。VPN Gate 先过滤机房和不兼容配置，再按官方总分选出最多 30 个候选。点击「测速」后按实际延迟排序。

本机部署复用已核对的构建与签名包，升级只保留一份上一版应用。GitHub 和 Gitee 发行版使用同一份本机 DMG。

**v0.1.43 更新**

Mihomo 随应用启动。升级后自动清理可验证的旧代理服务和登录登记。关窗后代理继续运行，
退出应用时先恢复 Harbor 接管的系统代理，再停止内核。修复订阅目录更新取消时影响正在使用的代理的问题。

安装包适用于 macOS 14 或更新版本的 Apple 芯片 Mac，使用本地证书签名，未经 Apple 公证。
首次打开如遇系统拦截，可在核对来源和 SHA-256 后按 Apple 的指引在系统设置中确认。[在 Mac 上安全地打开 App](https://support.apple.com/zh-cn/102445)

**v0.1.42 预览版**

VPN Gate 批量测速缩短握手失败时的等待，下载测速可单独执行。修复主程序退出后的代理清理，以及应用升级后后台代理服务更新。安装包适用于 Apple 芯片 Mac，要求 macOS 14 或更新版本，使用本地证书签名，未经 Apple 公证。[GitHub 预览版](https://github.com/ylgit1/CodexHarbor/releases/tag/v0.1.42-preview) · [Gitee 预览版](https://gitee.com/yangxiaoyong01/CodexHarbor/releases/tag/v0.1.42-preview)

**v0.1.41 预览版**

网络代理的卡片和列表按地址与端口显示一条节点。活动连接优先显示，其他地址优先展示实测延迟较低的节点。[GitHub 预览版](https://github.com/ylgit1/CodexHarbor/releases/tag/v0.1.41-preview) · [Gitee 预览版](https://gitee.com/yangxiaoyong01/CodexHarbor/releases/tag/v0.1.41-preview)

**v0.1.40 预览版**

代理切换使用常驻 Mihomo。VPN Gate 重新筛选只更新志愿节点和家宽候选名单，点击测速才测试整个订阅，并按实际延迟排序。预览安装包适用于 Apple 芯片 Mac，要求 macOS 14 或更新版本，使用本机签名且未经 Apple 公证。[GitHub 预览版](https://github.com/ylgit1/CodexHarbor/releases/tag/v0.1.40-preview) · [Gitee 预览版](https://gitee.com/yangxiaoyong01/CodexHarbor/releases/tag/v0.1.40-preview)

**v0.1.39 源码更新**

网络代理由独立后台服务运行。启用恢复上次连接后，退出主窗口应用时可保留代理连接。HTTP 和 SOCKS5 使用固定入口，切换节点前分别验证两个入口。限制批量测速、出口检测及 VPN Gate 筛选的并发与等待时间，并改进取消后的资源回收和系统代理恢复。Apple Silicon 安装包通过签名和公证后发布，上方下载地址以已上线的版本为准。

**v0.1.38 更新**

修复 VPN Gate 切换时非阻塞本地端口检测误判；使用有界双端口启动等待，切换前验证独立底座，减少测速资源竞争，改进回退状态和脱敏启动诊断。保留原有端口、真实 HTTPS 验证和系统代理恢复保护。

**v0.1.37 更新**

修复 VPN Gate 家宽自动筛选回归：恢复独立 WARP 优先验证、SOCKS 入口排序和多轮重试，改进分类及测速时间预算，并保留历史测速、取消和连接回退保护。普通 CI 不再重复生成 Release 安装包；正式发布统一测试、编译、签名、生成并验证 DMG，再分发同一份安装包至 GitHub/Gitee。DMG 默认压缩级别调整为 6，并对磁盘映像资源暂忙进行有限重试。

**v0.1.36 更新**

合并本地未提交的 24 个代理可靠性改动（20 个修改文件、4 个新增文件），保留 v0.1.35 的无订阅 Cloudflare WARP 独立连接。增强网络状态持久化、连接前验证和失败回退、系统代理所有权保护、超时与取消、批量测速和出口检测，并增加针对性可靠性测试。完成 macOS CI、Release 构建及 DMG 校验后发布。

**v0.1.35 更新**

新增无订阅 Cloudflare WARP 一键连接原型，安装后可直接选择内置 WARP，无需导入订阅节点。复用独立 WARP/MASQUE 注册与 Mihomo，只有真实 WARP 标记和非 Cloudflare HTTPS 检测同时通过后才接管 macOS 系统代理，并显示出口 IP 或失败原因。此原型不保证中国大陆网络、出口国家或特定网站的可用性，需按实际运营商网络测试。

**v0.1.34 更新**

订阅节点按服务器地址和端口合并显示，同一入口可切换不同协议配置，列表增加端口列。导入和更新订阅时自动去重相同配置，并修复重复地址导致的刷新崩溃。改善出口地区刷新，VPN Gate 志愿节点支持通过独立 WARP 通道筛选网络类型。本地构建支持固定的代码签名证书。

**v0.1.33 更新**：原生刘海额度卡片升级为一体化灵动岛，紧凑态与详情态共用一个 NSPanel；展开/收回改由 AppKit 单一窗口动画控制，固定顶部锚点并稳定 SwiftUI 内容布局，增加鼠标位置检测与悬停防抖，减少跳动和闪烁。降低后台空闲检查频率及状态写盘次数，保留仅 ChatGPT 前台可见的行为。

**v0.1.32 更新**：刘海额度仅在 ChatGPT 是 macOS 当前前台应用时显示；切换 Chrome、Finder、IDEA 等其他应用时立即隐藏两侧额度和悬停详情，切回 ChatGPT 自动恢复且保留已获取额度，避免占用其他应用菜单栏。

**v0.1.31 更新**：增加完全自研的原生刘海额度卡片。ChatGPT 运行时，在刘海两侧显示 5 小时 / 周额度，百分比与重置倒计时同时展示；鼠标悬停显示详细用量和只读可用重置卡张数。无需 Node.js、CDP 或页面注入，并对临时额度读取失败保留最近一次有效数据。

**v0.1.30 更新**：修复 VPN Gate 节点自动重命名长期显示“待识别”以及点击“更新出口地区”后没有地区结果的问题。真实出口验证成功时优先显示真实出口国家；无法验证时使用 VPN Gate 订阅自带的来源国家并在界面标注“来源”，不冒充已验证的实际出口。出口查询新增备用 IP 回显服务，并允许在获得真实出口 IP 后独立查询国家信息。保留 v0.1.29 的真实测速/地区识别停止和子进程清理修复。
Gitee Raw 大文件可能要求登录，无法直接下载时可使用 GitHub 公共文件下载地址。
要求 macOS 14 或更新版本及 Apple Silicon；Mihomo、`geoip.dat`、`geosite.dat`
已内置，首次启动不需要下载代理内核。

## 核心能力

### Codex 连接管理

Codex Harbor 当前支持三类 Codex 连接：

| 类型 | 能力 |
| --- | --- |
| 账户登录 | 保存多个 Codex 登录档案、检测可用性、切换当前账户 |
| 托管密钥 | 管理多个托管连接、查询用量与有效期、检测连接状态 |
| 自定义 API | 保存多个 API Provider、模型与凭据，独立统计请求与 Token |

连接切换不是简单覆盖配置。当前实现包含：

- 读取并识别 Codex **真实生效配置**
- 多账户、多托管密钥、多自定义 API 档案
- 原子更新 `config.toml` / `auth.json`
- 配置校验与失败回滚
- 部署前备份与精确恢复
- 必要时迁移历史任务 JSONL 与 SQLite 索引
- 外部修改检测，避免用 Harbor 的旧状态覆盖真实配置
- 登录状态变化监听与自动同步

### 自研 Codex 套餐额度卡片（macOS）

进入 **Codex 连接 → Codex 套餐额度卡片**，开启「刘海用量」。这是**唯一**显示模式；旧版左侧栏、客户端顶部注入模式已移除。

原生 Swift 后台 `HarborUsageCardAgent` 使用 Codex App Server 的
`account/rateLimits/read` 获取真实 5 小时和每周额度，UI 仅使用 macOS AppKit/SwiftUI 绘制，**不使用 CDP、JavaScript 页面注入或调试端口**。

- **原生灵动岛**：只创建一个 macOS 无边框面板，贴合真实刘海左右的安全区域。折叠时是与物理刘海连为一体的黑色岛体，两侧分别显示「5小时 / 周额度」圆环、剩余百分比和简写重置倒计时；悬停约 0.1 秒后在原位自然向下展开，离开后收起，避免独立弹窗跳变。切到 ChatGPT 时出现，切到其他 App 时完整隐藏，不占用其他 App 菜单栏；无刘海屏幕以顶部居中的紧凑岛体显示。
- **展开详情**：在同一个岛体内部展示已用/剩余比例、两条进度条、重置倒计时、重置时间、套餐类型、更新时间以及只读可用重置卡张数；读取短暂失败时保留最近一次有效数据。展开与收起由 AppKit 使用同一条约 0.26 秒的窗口动画完成，顶部锚点固定；SwiftUI 详情保持稳定布局，仅随窗口边界裁切，避免双重动画、内容跳动和悬停误触发。无高频动画定时器，后台状态文件仅在状态变化或每约 30 秒写一次。
- **重置卡只读**：仅显示可用张数，不提供消耗操作，也不会向重置卡兑换接口发起请求。
- **后台管理**：注册当前用户的 `com.codexharbor.usage-card` LaunchAgent。CodexHarbor 主窗口关闭后仍运行；关闭开关会停止服务并清理面板。未安装 Node.js 或 Homebrew 也能使用。
- **兼容性**：不修改客户端安装包，对客户端 UI 更新不敏感；如 Codex App Server 协议变化则需要适配。使用旧注入版升级后，旧 DOM 卡片可能需要重启一次 ChatGPT 才会清除。
- **本地状态**：写入 `~/Library/Application Support/CodexHarbor/UsageCard/status.json`，不保存登录 Cookie 或凭据。

### ChatGPT 接入

ChatGPT 可以通过 Codex Harbor 调用本机项目能力，而无需让整个文件系统暴露给远端。

目前支持两种独立的接入方式：

| 接入方式 | 说明 |
| --- | --- |
| OpenAI 本地管道 | 使用 OpenAI tunnel-client 建立受控的 MCP 通道 |
| 公网 HTTPS | 使用固定 HTTPS 地址与 cloudflared 暴露 MCP 服务 |

两套配置互相独立，可以长期共存和切换。Codex Harbor 会负责：

- 本地 Agent 生命周期管理
- MCP Server 启停与健康检查
- 仅监听 `127.0.0.1` 的本地服务
- Allowed Roots 项目目录授权
- Tunnel / HTTPS 运行状态检测
- Runtime Key / Access Token 生命周期处理
- 本地管道代理策略：自动 / 系统代理 / 直连
- 自动检测 macOS HTTP/HTTPS/SOCKS 代理；代理不可达时可回退直连
- 本地 MCP 强制加入 localhost / 127.0.0.1 / ::1 绕过代理
- 代理与直连都失败时提示 VPN/TUN/路由类网络异常
- 工具目录版本与 ChatGPT 已发现目录的差异检测
- 连接异常后的恢复与重新连接
- 自动下载当前 Mac 架构对应的 tunnel-client / cloudflared
- 下载校验与受控安装，不要求预装 Node、npm 或 Homebrew

典型链路：

```mermaid
flowchart LR
    A[ChatGPT] --> B{接入方式}
    B -->|OpenAI 本地管道| C[Tunnel Client]
    B -->|公网 HTTPS| D[Cloudflared]
    C --> E[HarborChatGPTAgent]
    D --> E
    E --> F[MCP Server]
    F --> G[权限与 Allowed Roots]
    G --> H[Workspace / Git / Command / Coding Task]
```

### Network Proxy 3.0

网络代理使用一个常驻 Mihomo 主核心。HTTP/HTTPS 默认监听 \`127.0.0.1:18080\`，
SOCKS5 默认监听 \`127.0.0.1:18081\`。仅在断开后手动修改固定端口。普通节点使用原生
Selector 和 Provider；选择节点不等待外网验证、不重新绑定端口、不自动更换节点。
连接、后续恢复及测速只启动 Mihomo。VPN Gate 使用隔离的 Mihomo OpenVPN 通道，指定底层时
要求 Mihomo 支持对应配置。无法转换的节点保留在目录中，连接时报告不兼容。
Mihomo 随应用启动。升级时先恢复 Harbor 接管的系统代理，再关闭和清理已确认归属的旧代理服务。
默认等待手动选点。关窗隐藏界面，退出应用会恢复系统代理并停止内核。主界面的清理等待上限为 3 秒，代理助手可继续收尾。

**切换方式**：默认即时切换，仅关闭旧节点的代理连接；平滑切换保留可继续使用的旧连接，
新连接走新节点。即时切换在确认选择后后台清理旧连接。特殊辅助隧道之间切换可能中断旧连接。在线修改规则使用原生配置重载，
保留固定端口和选中节点；部分已有代理长连接可能中断，普通 Selector 切换不执行配置重载。
本地核心就绪与远端健康状态独立，外网失败不自动回退或撤销系统代理。

**系统代理与应用启动**：仅管理 Harbor 接管的 macOS HTTP/HTTPS/SOCKS 代理项，保留其他应用
设置。可配置 macOS 登录时打开主界面，以及启动时恢复上次选择的普通节点。
恢复只使用仍然存在且配置未变化的节点。手动断开后下次启动等待选点。
旧入口尚未安全释放时会提示重试启动，订阅和节点仍可查看。
不启用 TUN，不保证绕过 macOS 系统代理的应用使用该节点。

**订阅和测速**：节点、收藏、自定义名称和订阅保存在加密目录中，解密密钥由系统钥匙串管理。
支持 Clash YAML 出站列表，以及常见分享链接中的 XHTTP、HTTP Upgrade、Hysteria2、TUIC 和
HTTP/SOCKS5。普通订阅默认每 24 小时更新，支持读取订阅服务返回的流量与到期时间。
测速期间可以更新订阅，Provider 热更新保留当前节点和配置未变的测速结果。
普通节点使用可配置的 HTTPS 目标和 Mihomo 延迟接口，默认并发 12、超时 5 秒。
普通订阅批量测速按地址和端口去重，「当前列表」包含当前筛选结果的所有分页。
VPN Gate 重新筛选只更新名单和节点分类。过滤机房和当前路线不兼容的配置，按官方总分选出最多 30 个不同地址。
点击「测速」时，通过所选路线对这批候选分批测速。默认并发 2，首次请求超时可在设置中调整。
测速记录冷启动、同一隧道后续 HTTPS 请求的延迟中位数、成功样本数和失败原因。主目标异常时验证独立备用目标。
列表按所选路线最后一次测得的延迟从低到高显示，无延迟结果的地址排在后面。结果保存在本机，重新打开后仍可查看。
下载测速最多传输 4 MiB，按实际传输时间计算速度。慢线路超时前若取得至少 256 KiB，会标明部分样本。
取消或超时不应自动切换节点。不能凭本地端口就绪、入口 IP 或单一延迟值宣称远端可用。

**独立 WARP**：优先导入有效 WireGuard Profile。现有 MASQUE 账号和密钥继续保留；
缺少凭据时需明确选择创建 MASQUE 凭据，不会在连接、启动或筛选时自动注册。
WireGuard Endpoint 优选接受最多 5 个手动候选，依次隔离验证 Cloudflare WARP 标记与独立 HTTPS，
结果可在同一网络上复用 5 分钟。手动应用通过验证的 Endpoint。

**VPN Gate**：通过官方 CSV 获取候选，获取失败时保留现有目录，未变化的名单复用解析结果。
选择「直连」或固定到「当前节点」的普通出站，连接、测速、下载和出口检测使用同一条已选路径。
隔离通道会检查底层 UDP 能力。当前隔离模式支持普通出站，WARP 底层仍待验收。严格解析 OpenVPN 配置，不执行脚本、
外部文件或无法无损表示的安全参数。入口网络类型、来源国家、真实出口 IP 与出口运营商证据
分别记录；不把志愿节点默认认作家宽，不承诺美国出口、IP 纯净度或服务可用性。
使用 `python3 Scripts/proxy-vpngate-live-smoke.py <官方 CSV> --underlay-profile <专用测试节点配置>`
可在独立端口上运行应用的 VPN Gate 测速和切换检查。加 `--download` 测试同路径的实际下载。

**安装资源**：离线内置 Mihomo 及地理规则数据；仅从经过校验的安装资源修复。
安装包包含内核与地理规则数据的来源和许可证。[Mihomo 来源与构建资料](Resources/Mihomo/README.md) · [地理规则数据](Resources/GeoData/README.md)

换一台 **macOS 14+ Apple Silicon Mac** 安装 Codex Harbor 后，可以重新添加这些公开
来源，并在当地网络重新测速、核对出口；不依赖原电脑或原家宽。自定义订阅、收藏和测速
记录保存在本机，当前版本**不会跨设备自动同步**；当前发行包也不支持 Intel Mac
或 Windows。不同网络可能屏蔽公开来源或节点，因此无法保证所有网络始终可用。

**切换代理的安全前提**：如果 v2rayN 当前仍控制系统代理（例如 127.0.0.1:10808），
Harbor 拒绝覆盖；请先在 v2rayN 内清除系统代理，然后在 Harbor 内设置。设置前备份
原代理参数，清除时按所有权检查恢复，避免覆盖其他程序的网络变更。退出应用时先恢复
macOS 代理再终止代理内核；恢复失败时会保留内核，并在下次打开时继续核对。
启动时对异常退出留下的系统代理快照尝试安全恢复，并按完整进程命令验证后清理孤立内核。
忽略 macOS 系统代理的客户端需要自行配置。

### 本地 MCP 开发工具

当前版本内置 **30 个 MCP 工具**（实际数量以运行时 `tools/list` 为准），覆盖项目浏览、文件修改、Git、命令、工作流和 Coding Task。

| 类别 | 工具 |
| --- | --- |
| 工作区 | `open_workspace`, `read`, `tail_file`, `search`, `list_directory`, `workspace_tree` |
| 文件与 Git | `edit`, `patch_file`, `write`, `create_directory`, `move_path`, `trash_path`, `restore_path`, `list_trash`, `git_diff`, `git_status` |
| 命令 | `run_command`, `bash`, `start_command`, `command_status`, `command_output`, `cancel_command` |
| 工作流 | `start_workflow`, `workflow_status`, `workflow_output`, `cancel_workflow`, `run_workflow`, `repair_project` |
| 高阶任务 | `coding_task`, `list_tasks` |

MCP Catalog 会根据工具定义自动生成版本号。服务端 `/health` 会同时返回协议版本、Catalog 版本、工具数量、Host 和 Port，便于检查 ChatGPT 是否仍缓存旧工具目录。

**项目重构与恢复：**可信 Workspace 内可使用 `create_directory` 建目录、`move_path` 移动文件/目录、`trash_path` 将废弃路径移入独立的可恢复储存区，再凭 `trashId` 使用 `restore_path` 恢复。恢复不会覆盖原位置现有文件。操作拒绝 Workspace 根目录、Git 元数据、越界和符号链接路径；仍需在代码变更后运行测试并检查 Git Diff。直接 `rm -rf` 依然被拦截。

**长命令与日志：**命令最长允许 30 分钟，最多可写入 256 MiB 的 stdout/stderr 日志；大输出按偏移调用 `command_output` 分页读取，单次最多 256 KiB。大型项目日志可用 `tail_file` 查看最后 256 KiB，不需要读取整个日志文件。超过 256 MiB 仍可能终止命令，以避免无限磁盘写入。

**多聊天使用：**`list_tasks` 返回同一 Agent 中最近的命令、工作流和 Coding Task（支持按 Workspace 过滤）。不同 Workspace 可同时执行 Coding Task；同一个 Workspace 仍限制并发修改。任务发现依赖运行中的 Agent，正在运行的子进程**不能在 Agent 重启后自动恢复**；Coding Task 已增加轻量状态检查点，可以在 Agent 重启后查看历史任务和中断状态，但不会自动重放文件修改、Git 或 Shell 命令。中断任务需要先检查 Git Diff，再创建新任务继续。并发命令仍存在全局上限。

### Coding Task

`coding_task` 是 Codex Harbor 的高阶开发任务编排能力。一次任务围绕同一个 Task ID 持续执行：

```text
需求
  ↓
精准修改
  ↓
Git Diff
  ↓
测试
  ↓
构建
  ↓
打包
```

当测试或构建失败时：

```text
needsRepair
  ↓
读取结构化编译错误
  ↓
生成修复 Patch
  ↓
repair（保持同一个 Task ID）
  ↓
重新测试 / 构建 / 打包
```

支持的动作：

- `start`：创建任务并应用模型生成的精确修改
- `status`：查询当前阶段和每一步状态
- `output`：增量读取当前命令 stdout / stderr
- `repair`：在同一个 Task 上应用修复并自动重新验证
- `cancel`：停止当前命令并终止后续步骤

Harbor 负责**编排、权限、状态和验证**；代码理解与 Patch 仍由模型完成，不会让本地服务脱离上下文盲目重写源码。

项目工作流当前可自动识别：

- Swift Package
- Xcode Project
- Node.js
- Python
- Maven
- Gradle

对于无法识别验证/打包工作流的项目，Coding Task 不会先修改文件再返回“不支持”。

## 使用统计与运行状态

Codex Harbor 会聚合真实的 Codex 使用数据，而不是用 UI 操作次数代替请求量。

当前统计包括：

- 请求数
- Token
- 成功率
- 平均响应时间
- 按连接类型 / Profile 的趋势
- 今日、7 日、当月时间范围
- Relay 请求与 Token 使用
- Codex rollout Token 记录
- Codex thread/request 状态

Telemetry 使用增量游标和文件变化监听，避免持续全量扫描大型日志或 SQLite 数据库。

ChatGPT 接入侧当前记录的是 **MCP 工具调用审计、状态与诊断信息**。它不等同于整个 ChatGPT 账号的消息数、Token 使用量或订阅额度。

### 常驻运行与更新一致性

- Agent 的轻量进程巡检以 5 秒为间隔，审计活动每 15 秒最多检查一次；审计只读取最多 512 KiB 的日志尾部，不在轮询中重复解析整份日志。
- 健康检查中的远端深度检测仍由恢复状态动态调度：正常时约 5 分钟，连接恢复期间约 10 秒。没有新状态变化时，Agent 不重复写相同的 `runtime.json`。
- App 会同时核对 MCP `/health` 返回的工具目录版本和工具数量；旧 Agent 仅返回 HTTP 200 不再被判为健康。启动、恢复时由现有生命周期管理器完成版本失配处理。
- 首页 ChatGPT 接入状态区分“已连接”“恢复中”“工具待刷新”；配置启用不代表链路健康。更新 Agent 后，ChatGPT 端仍可能需要重新发现 MCP 工具。
- 上述措施旨在减少空闲时的无意义文件读取与写盘；CPU、内存改善程度需在实际空闲和断网场景下测量，不能仅凭代码改动推断具体百分比。

## 安全模型

Codex Harbor 对本地开发能力默认采用“限定范围 + 显式权限 + 可审计”的方式。

### 文件系统边界

- ChatGPT 只能打开位于 Allowed Roots 内的 Workspace
- 所有文件路径都经过标准化和越界检查
- 拒绝 `..`、符号链接逃逸等跨目录访问
- 大型生成目录在 Workspace Tree 中不会递归展开

### 修改和命令权限

修改、Shell 和 Git Push 分开控制：

- 文件修改：`allow / ask / deny`
- Shell：`allow / safeOnly / ask / deny`
- Git Push：`allow / ask / deny`

高风险命令会被额外分类。即使处于宽松模式，明确禁止的提权、递归强制删除、下载后直接执行等操作仍会被拦截。

### 可信项目开发（按目录授权）

为了减少连续开发中的重复授权，可以在「设置」开启可信项目开发，也可以在 ChatGPT 接入的「允许访问的目录」旁单独点击「信任」。新安装及旧配置均默认不启用该权限。

- 仅当 Workspace 属于受信任且仍处于 Allowed Roots 中的目录时，文件修改工具可免重复审批；移除目录将撤销信任。
- 已信任项目内的 Swift 测试/构建、Node/Python/Maven/Gradle 工作流、相对路径 Shell 脚本、Git Add/Commit 等可免重复审批；Coding Task 的修改和验证也适用。
- Git Push 仍由独立权限决定，默认需要确认；提权、破坏性命令和任意 Shell -c 不属于自动审批范围。
- 注意：可信项目脚本以当前 macOS 用户身份执行，Allowed Roots **不是**操作系统级 Shell 沙箱。不要信任来源不明的仓库、脚本或依赖。
- 同时运行命令与日志输出仍受资源限额约束。旧版「完全授权」作为单独的高风险选项保留，不建议日常开启。

### 本地凭据

Codex 与 ChatGPT Bridge 的敏感信息保存在 Harbor 自己的本地凭据库中：

- 原子写入
- 文件权限 `0600`
- 仅当前 macOS 用户可读
- MCP Access Token 使用安全随机数生成
- Runtime Key / API Key 不会在普通界面回显

独立 Agent 使用本地凭据文件而不是依赖应用进程的 Keychain 授权，避免 App 重签名或 Agent 独立启动时反复弹出系统授权框。

### 授权记忆与后台确认

- 记忆授权绑定工作区、工具、目标文件和具体操作参数；旧版全项目文件授权不会自动沿用。
- 记忆授权最多 24 小时；参数内容仅在持久化规则中保存哈希。记忆记录不再在设置页展示，亦不提供“撤销全部授权”入口。
- 独立的置顶 NSPanel 显示待审批命令，与主窗口是否打开无关，不需要系统通知权限；90 秒后自动失效。

### 真实 macOS 界面读取与操作（按需授权）

Codex Harbor 通过 macOS Accessibility 提供独立的 UI 测试工具，两种 ChatGPT 接入方式共用同一套 Agent 能力：

- `ui_apps` / `ui_open_app`：列出可交互应用名称与 Bundle ID；仅在本机单独授权后才可打开指定应用。
- `ui_windows` / `ui_inspect`：先指定已授权应用、窗口索引及**准确标题**，再读取控件树、可用性与选中状态。密码输入框及普通可编辑输入框的值不回传。
- `ui_perform`：对明确控件执行单步点击、写入或滚动，操作前校验 ID 和原标签；敏感操作、授权按钮及系统安全窗口不得自动点击。
- `ui_wait` / `ui_wait_window`：轮询真实控件或窗口出现，不依赖固定睡眠时间。
- `ui_test`：最多 8 步的结构化 UI 验收，每步必须设置 `expectContains`（实际界面文字）或 `expectWindowGone`（目标窗口关闭）；未提供可观察的成功条件时，整个测试在操作前拒绝执行。
- `ui_capture`：**独立授权后**使用 ScreenCaptureKit 获取指定窗口的一张 JPEG 帧，MCP 返回标准 image 内容，默认不截图、不录制也不保存；不提供常驻视频流。

不必提前配置应用列表。首次实际调用指定 App 的界面工具时，Codex Harbor 会弹出置顶本地授权窗口，显示从本机读取的应用名称、Bundle ID、此次申请的读取/操作/截图权限；用户明确允许后自动继续原调用，拒绝或超时则不执行。授权只针对该 App 及所需等级，后续升级权限会再次确认。后台 Agent 仍需在 macOS **系统设置 → 隐私与安全性 → 辅助功能** 获得系统权限；单帧截图由前台 Codex Harbor 主程序通过本机受限 Unix socket 执行，因此需要单独为 **Codex Harbor 主程序**开启**屏幕与系统音频录制**权限，不能由 MCP 代替用户授权。

应用授权与 Workspace Allowed Roots **完全独立**，MCP 只能申请权限，只有 Codex Harbor 本地弹窗中的用户点击才能新增授权；目标窗口变化后必须重新选择，系统授权弹窗不能通过该能力自动批准。关闭主界面时不采集任何画面，截图仅在明确调用 `ui_capture` 时执行。通用快捷键与屏幕坐标拖动暂未开放，避免绕过控件校验造成误操作；持续视频镜像和远程观看端也尚未实现。

### 日志与诊断

- stdout / stderr 和审计摘要会经过常见 Token / API Key 脱敏
- Relay 持久化请求元数据与 Usage，不保存完整请求/响应正文
- Diagnostic Bundle 默认排除 Runtime Key、API Key、Authorization Header 和 Allowed Root 绝对路径
- MCP 内部诊断调用不会伪装成 ChatGPT 的工具目录发现

## 架构

Codex Harbor 使用 SwiftUI 为主、AppKit 补充，核心业务与 UI 分层：

```mermaid
flowchart TB
    UI[CodexHarbor · SwiftUI/AppKit]

    UI --> CORE[CodexHarborCore]
    UI --> BRIDGE[ChatGPTBridgeCore]

    CORE --> CFG[Codex Configuration]
    CORE --> PROF[Profiles & Credentials]
    CORE --> TEL[Telemetry & Relay]
    CORE --> TASK[Task Migration]

    BRIDGE --> MCP[MCP Router]
    BRIDGE --> SEC[Permissions & Security]
    BRIDGE --> CMD[Command / Workflow]
    BRIDGE --> CT[Coding Task]
    BRIDGE --> TRANS[Secure Tunnel / HTTPS]

    AGENT[HarborChatGPTAgent] --> BRIDGE
```

主要 Target：

| Target | 职责 |
| --- | --- |
| `CodexHarbor` | macOS App、页面、ViewModel、交互 |
| `CodexHarborCore` | Codex 配置、连接档案、Telemetry、Relay、任务迁移 |
| `ChatGPTBridgeCore` | MCP、Workspace、权限、命令、诊断、Transport、Coding Task |
| `HarborChatGPTAgent` | 独立本地 Agent，承载 MCP Server 和接入链路 |

## 系统要求

### 运行

- macOS 14 或更高
- ChatGPT macOS 桌面版（使用 ChatGPT 接入时；不要求 Codex CLI）
- 网络连接（首次下载 tunnel-client / cloudflared 或使用公网接入时；Mihomo 无需下载）

Transport Installer 当前同时包含 Apple Silicon（arm64）与 Intel（x86_64）资源选择逻辑。

### 从源码开发

- Xcode / Swift 6 工具链
- Git
- macOS Command Line Tools

不要求 Node、npm 或 Homebrew 才能运行 ChatGPT 接入。

## GitHub / Gitee 双平台发布

在干净的 `vX.Y.Z` 标签上用现有固定证书生成一份安装包，然后从本机并行发布到 GitHub 和 Gitee：

```bash
./Scripts/build-app.sh fast --no-install
./Scripts/create-dmg.sh
./Scripts/publish-release.sh --tag vX.Y.Z
```

发布入口查找 `dist/vX.Y.Z` 和 `dist`。其他位置可用 `--assets-dir` 或 `--asset` 指定。本机文件是发布输入，缺失时会提示准备安装包。脚本从标签核对源码，复用同一 SHA-256 对应的验包记录，并核对远端附件及校验清单。同一命令可以补传缺失附件。单独补发 Gitee 时，运行 `python3 Scripts/publish-gitee-release.py --tag vX.Y.Z`。

本机证书签名的发行包使用 `Codex-Harbor-vX.Y.Z-local-arm64.dmg` 文件名，发行说明注明签名与公证状态。两个平台都使用正式版标签。

Gitee 发布令牌从本机钥匙串读取。首次配置时创建带 `projects` 权限的私人令牌，运行 `python3 Scripts/publish-gitee-release.py --configure` 并在本机密码框录入。[创建 Gitee 私人令牌](https://gitee.com/profile/personal_access_tokens)

GitHub Actions 的公证发布仍使用 `.github/workflows/publish-release.yml`。它要求 Developer ID 签名及公证凭据，并核对装订后的最终 DMG。

## 下载与安装

从上方「下载安装」下载当前版本的 DMG，双击打开后将 `Codex Harbor.app` 拖入 `Applications`。Gitee Raw 大文件可能要求登录，无法直接下载时可使用 GitHub 公共下载地址。安装前建议校验 SHA-256。安装包尚未经过 Apple 公证，其他 Mac 首次打开时可能需要在「系统设置 → 隐私与安全性」中手动允许。

本地升级包沿用已安装应用的代码签名证书。构建脚本在编译前核对证书指纹，即使显式指定了签名身份，也会拦截证书不同的原位升级包。全新构建可使用有效的 **Apple Development / Developer ID Application** 证书或本地自签名证书。

默认签名配置位于 `~/Library/Application Support/CodexHarbor/CodeSigning/profile.json`。若旧版使用其他证书，脚本会查找指纹一致的已保存配置并解锁对应的专用签名钥匙串。也可以用 `CODEX_HARBOR_SIGNING_PROFILE` 选择已保存的配置。原证书或凭据不可用时，打包会在编译前停止。

要创建一套由自己设密码的签名身份，运行 `python3 Scripts/reset-local-signing.py --prompt-password`。新专用钥匙串验证通过后才会成为默认配置，密码由本机输入。钥匙串上锁时可再次输入原密码解锁。已明确选择新证书时，可以用 `--no-install --prepare-signing-transition` 和指定的 `CODEX_HARBOR_SIGNING_PROFILE` 准备换签包。

专用签名目录中的加密 `identity.p12`、钥匙串及凭据文件只应保留在本机或安全备份中，不得提交 Git 或放入安装包。后续更新应继续使用同一证书和私钥；切换签名身份后，首次访问现有受保护条目仍可能需要重新授权。

**不付费、仅在自己的 Mac 上开发：** 打开「钥匙串访问」→ 菜单「钥匙串访问」→「证书助理」→「创建证书」，将名称设为 `Codex Harbor Local Code Signing`，身份类型选「自签名根证书」，证书类型选「代码签名」。保存到登录钥匙串并保留私钥；若系统不认可该证书的代码签名用途，需要在钥匙串里按需检查信任设置。创建后检查：

```bash
security find-identity -v -p codesigning
# 自动选择同名本地证书，也可显式指定：
CODEX_HARBOR_SIGN_IDENTITY="Codex Harbor Local Code Signing" ./Scripts/build-app.sh fast
```

另一种免费方法是登录 Xcode 的 Apple Account / Personal Team，创建适用于本机开发的 Apple Development 证书。它不等同于付费的 Developer ID 分发证书，也有个人团队开发限制。

本机没有有效证书时仍会明确警告并退回 **ad-hoc 签名**；这种签名的标识即使固定，也不能保证 macOS 的辅助功能和「屏幕与系统音频录制」授权在重新编译后保留。**真正解决更新后反复失去 TCC 授权，仍需要持续使用相同的有效证书和代码身份**。从旧的 ad-hoc 版本第一次迁移到证书签名版，仍可能需要手动授权一次。不要通过自动更改 TCC 数据库来绕过用户权限。

截图需用户另行在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」授权 Codex Harbor 主程序；后台 Agent 不直接调用截图框架，主程序只处理按需授权的单窗口截图，不通过 `screencapture` 绕过系统权限。如果 macOS 首次打开应用时提示来源未验证，可以在 Finder 中 Control 点击应用并选择“打开”。

正式 Developer ID 公证需要单独配置开发者证书和公证凭据。当前下载仍采用手动安装 DMG，不提供自动替换应用；不要把本地自签名或 ad-hoc 包标为已公证。

## 快速开始

### 1. 配置 Codex 连接

打开 **Codex 连接**：

1. 添加账户登录、托管密钥或自定义 API
2. 检测连接状态
3. 选择目标连接并切换
4. 回到“概览”确认当前真实连接

Codex Harbor 会在切换时保护原配置，不需要手工编辑 `~/.codex/config.toml`。

### 2. 配置 ChatGPT 接入

打开 **ChatGPT 接入**：

1. 添加允许访问的项目目录
2. 选择“OpenAI 本地管道”或“公网 HTTPS”
3. 完成该方式所需配置
4. 启动并检测链路
5. 使用页面中的“去 ChatGPT 配置”完成 MCP Server 配置

页面会分别显示 Agent、MCP、Transport、远端入口和 ChatGPT 调用状态，便于定位故障发生在哪一层。

### 3. 使用本地开发能力

接入后，ChatGPT 可以在授权 Workspace 中执行类似流程：

```text
打开项目
→ 搜索/读取代码
→ 精准 Patch
→ 查看 Git Diff
→ 测试
→ 构建
→ 修复失败
→ 再验证
```

对于完整的“修改并测试/构建/打包”请求，优先使用 `coding_task` 维持一个连续 Task ID。

## 从源码构建

### 运行 Debug App

```bash
swift run CodexHarbor
```

### 编译

```bash
swift build
```

### 测试

```bash
swift test
```

测试使用临时目录和隔离配置，不应修改真实的 `~/.codex`。

### 持续集成与性能验收

GitHub Actions 的 macOS 工作流会运行测试、Release 打包，并创建、校验、挂载 DMG；它会把镜像内的 App 复制到临时目录，实际运行主程序的无副作用构建信息检查及 Agent Tool Catalog，核对签名、Info.plist 与内置 Mihomo，不改 `/Applications` 或系统代理。完整的首次 GUI 启动、真实节点切换与退出后系统代理恢复仍需在隔离的 macOS 测试用户中手动验收；不要在共享 CI 主机上自动修改系统网络设置。

分别在前台静止、后台静止、连接切换等场景执行：

```bash
./Scripts/benchmark-idle.sh 30 2
```

输出位于 `dist/performance/`，包括 App、Agent、Tunnel CPU 平均值与峰值、RSS 峰值。短时采样不能代替 Instruments 或长期内存检查。

安装新版后，如需从独立终端安全重启 GUI（有等待审批的请求则拒绝重启）：

```bash
./Scripts/restart-installed-app.sh
```

### 本机部署

本机默认入口：

```bash
./Scripts/deploy-latest.sh
```

脚本先检查安装目录和签名，再复用与当前源码、工具链及输出匹配的 Release 构建。已签名应用仍匹配时直接复用。安装副本验签后原子替换 `/Applications/Codex Harbor.app`。每次成功替换后，用刚换下且通过验证的 App 更新唯一的回滚备份 `/Applications/.Codex Harbor.previous.app`，再清理较早的安装备份。当前应用和代理继续运行，退出后手动打开新版。ChatGPT 接入服务可在需要时单独验证。

安装已有签名应用可直接传入路径：

```bash
./Scripts/deploy-latest.sh "/path/to/Codex Harbor.app"
```

### 构建与打包

`./Scripts/build-app.sh fast` 使用同一套本机安装流程。`full` 选择完整优化模式。`package-only` 复用已核对的 Release 二进制，输入变化时由 `fast` 更新编译产物。

本机打包在 Release 编译、资源准备及缓存检查完成之后，才检查并解锁原签名钥匙串。随后在临时 Mach-O 文件上执行真实签名预检，再签署内核、各 Agent 和主应用。已通过签名和摘要校验的应用包可直接复用，无需重新使用私钥。签名失败时不会覆盖已安装应用或删除可复用的编译产物，也不会自动更换证书、修改钥匙串锁定时间或放宽私钥权限。

交互式解锁及各签名阶段默认最多等待 120 秒（可通过 `CODEX_HARBOR_SIGNING_TIMEOUT` 设置为 1–600 秒）。对于后台任务，可禁用 Harbor 自己的密码输入弹窗；若专用钥匙串已锁定且没有原有自动解锁配置，则明确报错退出：

```bash
CODEX_HARBOR_SIGNING_NONINTERACTIVE=1 ./Scripts/deploy-latest.sh
```

若签名失败，先在 Mac 上解锁原签名钥匙串或处理系统授权，再复用编译结果重试：

```bash
./Scripts/build-app.sh package-only
```

只验证打包流程而不替换本机应用：

```bash
./Scripts/build-app.sh package-only --no-install
```

系统自身的私钥授权仍可能要求人工确认，签名阶段超时后会停止；无人值守选项不绕过 macOS 权限策略。

仅准备应用与分发包：

```bash
./Scripts/build-app.sh fast --no-install
./Scripts/create-dmg.sh
```

制作 DMG 时会检查镜像、安装副本签名、版本、源码提交及代理助手。成品位于 `dist`。工作区有改动时，镜像名带 `dev-<提交>`。使用 `./Scripts/create-dmg.sh --print-path` 可读取包路径。

如果准备公证包，在干净且精确打上 `vX.Y.Z` 标签的提交上使用 Developer ID Application 和已配置的 `notarytool` 凭据：

```bash
CODEX_HARBOR_SIGN_IDENTITY="Developer ID Application: <名称>" ./Scripts/build-app.sh full --no-install
./Scripts/create-dmg.sh
CODEX_HARBOR_SIGN_IDENTITY="Developer ID Application: <名称>" ./Scripts/notarize-dmg.sh "$(./Scripts/create-dmg.sh --print-path)" "your-notarytool-profile"
```

公证包的发布校验以装订后 DMG 的 SHA-256 为准。证书、私钥与公证凭据应保留在本机或安全备份中。

## MCP 兼容性

当前 MCP Server：

- Server Name：`Codex Harbor Local`
- Server Version：`0.3.0`
- 现代协议：`2026-07-28`
- 保留旧协议兼容握手
- Tool Catalog 版本根据工具定义自动计算

健康端点示例：

```bash
curl http://127.0.0.1:19473/health
```

响应包含：

```json
{
  "status": "ok",
  "protocolVersion": "2026-07-28",
  "toolCatalogVersion": "3.0-23-...",
  "toolCount": 23,
  "host": "127.0.0.1",
  "port": 19473
}
```

如果 Harbor 已更新工具，而当前 ChatGPT 会话仍显示旧 Catalog，重新连接 MCP 或新建会话即可触发新的 `tools/list`。

## 数据目录

Codex 原生数据仍位于：

```text
~/.codex/
```

Codex Harbor 自己的连接、Telemetry、Profile、事务与 Relay 数据位于：

```text
~/Library/Application Support/Codex Harbor/
```

ChatGPT Bridge 的独立配置、权限、运行状态、凭据与审计数据位于：

```text
~/Library/Application Support/CodexHarbor/ChatGPTBridge/
```

> 不建议手工编辑这些运行态文件。连接与权限设置应通过 Codex Harbor UI 完成。

## 项目结构

```text
CodexHarbor/
├── Resources/
│   ├── AppIcon.icns
│   └── Info.plist
├── Scripts/
│   ├── build-app.sh
│   ├── verify-installed-app.sh
│   └── reload-and-verify-installed-app.sh
├── Sources/
│   ├── CodexHarbor/               # macOS App / SwiftUI / AppKit
│   ├── CodexHarborCore/           # Codex 配置、连接、Telemetry、Relay
│   ├── ChatGPTBridgeCore/         # MCP、权限、Workspace、Workflow、Coding Task
│   └── HarborChatGPTAgent/        # 独立 MCP Agent
├── Tests/
│   ├── CodexHarborCoreTests/
│   └── ChatGPTBridgeCoreTests/
├── Package.swift
├── DESIGN.md
├── PRODUCT.md
└── README.md
```

## 测试覆盖

测试重点覆盖：

- Codex 配置事务、切换与恢复
- 多 Profile 凭据和连接状态
- 历史任务迁移与回滚
- Relay Protocol 与 Usage
- Auth / Relay 文件变化监听
- Workspace 路径安全
- Patch / Unified Diff
- Git 状态与 Diff
- 命令超时、取消和输出流
- Workflow Session
- Coding Task 完整生命周期与 Repair
- MCP Discovery / tools/list / tool call
- Local MCP / Tunnel / HTTPS 健康检查
- Runtime Key 与 Transport 生命周期
- Diagnostic Bundle 脱敏
- 安装后 Agent / Catalog 一致性

提交改动前建议至少运行：

```bash
swift test
git diff --check
```

## 当前边界

为了避免把未实现能力写进 README，当前版本有以下明确边界：

- 仅支持 macOS
- 本机可使用固定开发证书或自签名证书；尚未配置 Developer ID 凭据，当前正式下载包不具备 Apple 公证与自动更新
- “使用统计”目前主要统计 Codex 请求、Token、延迟和成功率
- ChatGPT 接入能记录 MCP 调用审计和诊断，但不能代表整个 ChatGPT 账号的消息数、Token 或订阅额度
- OpenAI 本地管道需要相应 Tunnel 配置；公网 HTTPS 需要相应 Cloudflare/域名配置
- ChatGPT 会话可能缓存旧 MCP Tool Catalog，工具变化后可能需要重新连接或新建会话
- Coding Task 只在存在可识别的验证/打包工作流时自动进入闭环，不会在无法验证的项目里先修改再宣告成功

## 开发原则

对 Codex Harbor 的修改应尽量保持这些约束：

- **真实状态优先**：UI 不用缓存状态覆盖 Codex 实际配置
- **失败可恢复**：配置切换、安装和迁移都必须保留回滚路径
- **权限最小化**：ChatGPT 只访问明确授权的 Workspace
- **精准修改**：优先 Patch，不使用无必要的整文件重写
- **验证闭环**：修改后运行针对性测试，再执行完整验证
- **统计口径稳定**：UI 重构不得改变现有请求/Token/趋势统计定义
- **秘密不进日志**：任何 Token、Key、Authorization 信息必须脱敏

## Contributing

欢迎通过 Issue 或 Pull Request 改进项目。

建议流程：

1. Fork / 创建独立分支
2. 保持改动范围清晰
3. 为行为变化补充测试
4. 运行 `swift test`
5. 运行 `git diff --check`
6. 不要在提交中包含真实 Token、Runtime Key、账号凭据或本地绝对路径

## License

Codex Harbor 使用 [MIT License](LICENSE)。

---

如果你正在调试连接问题，优先查看应用中的 **ChatGPT 接入 → 检测**；如果是 MCP 工具数量或版本不一致，先比较运行时 `/health` 的 `toolCatalogVersion` 与 ChatGPT 当前会话发现的 Catalog。
