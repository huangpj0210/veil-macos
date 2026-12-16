# Veil 技术架构设计

> 状态：v0.5（2026-12-11）· 开源单机版
> 配套文档：[需求设计](./01-requirements.md)、[浏览器智能体控制层设计](./03-browser-agent-layer.md)。文中 `HOST-01`、`MA-11` 等编号指向需求条目。

## 目录

1. 架构总览
2. 关键架构决策
3. 进程与部署
4. 代码组织
5. 领域模型
6. 宿主引擎
7. 智能体适配层与工具链
8. 多智能体编排
9. 工作区服务
10. 实时画面：浏览器与设备
11. Veil 协议（VP）
12. 本机安全与授权边界
13. 本机连接与传输
14. 云端中继（已裁剪）
15. 通知与在场感知
16. Mac 客户端
17. iOS 客户端（已裁剪）
18. 引导系统
19. 国际化
20. 性能设计
21. 可观测性、更新与发布
22. 测试策略
23. 技术风险与 M0 验证项

## 1. 架构总览

### 1.1 系统全景

```
+-------------------------------- Mac (host) ---------------------------------+
|                                                                             |
|   Veil.app (SwiftUI + AppKit)                  veil CLI                     |
|   windows / menu bar / quick panel               |                          |
|               |                                  |                          |
|               +------ VP over Unix socket -------+                          |
|                                 |                                           |
|   +----------------------- veild (LaunchAgent) ------------------------+    |
|   |  RPC gateway | Command processor | Event store + projections       |    |
|   |  Provider adapters | Toolchain | Orchestration (roles, pipelines)  |    |
|   |  Workspace (git, worktree, checkpoint, PTY) | Host MCP server      |    |
|   |  Live surfaces (browser, planned devices) | Attention router       |    |
|   |  Transport: Unix domain socket (plus in-process transport in tests)|    |
|   +------+-------------------------------------+-----------------------+    |
|          | stdio / HTTP+SSE                    | CDP / CALayerHost / H.264  |
|          v                                     v                            |
|   Agent CLIs (10 built-in + replay):     veil-browser.app (CEF Alloy)       |
|   codex, claude, zcode, pi, opencode,    [M3 planned] veil-devicebridge     |
|   agy, kiro-cli, grok, kimi, devin       [M3 planned] adb + scrcpy (Android)|
+-----------------------------------------------------------------------------+
```

VP 是 Veil 的本机应用协议（§11），Mac 客户端与 `veil` 命令行均通过本机 Unix 域套接字访问 `veild`（测试环境下亦可使用进程内传输）。

### 1.2 组成

| 组件 | 形态 | 职责 |
| --- | --- | --- |
| `veild` | 随登录启动的守护进程（LaunchAgent），无界面 | 唯一事实来源。拥有智能体进程、终端、Git、检查点、浏览器宿主连接与持久状态；对外提供 VP |
| Veil.app | Mac 应用 | 界面。只通过 VP 访问宿主，不直接碰数据库、Git、智能体进程或画面源 |
| `veil` | 命令行工具 | 脚本化入口，同样是 VP 客户端 |
| 智能体子进程 | 由 `veild` 启动的官方 CLI | 实际执行编码任务。已内置 10 家真实驱动（`codex`、`claude`、`zcode`、`pi`、`opencode`、`agy`、`kiro-cli`、`grok`、`kimi`、`devin`）及 `replay` |
| 画面源 | 内嵌的浏览器内核（CEF Alloy，`veil-browser.app` 进程承载）；M3 规划接入 `veil-devicebridge`（iOS 模拟器与真机）及 `adb` + `scrcpy-server`（Android 模拟器与真机） | 产生浏览器与设备的画面，接受输入 |

### 1.3 六条架构原则

1. **一个事实来源。** 所有状态归宿主。客户端的本地数据都是可丢弃的缓存。
2. **一套协议。** Mac 界面与 `veil` 命令行使用同一套本机 VP 协议，包依赖保证界面不绕过协议直接碰宿主内部。
3. **纯本机、零云端、零遥测。** 不建云端中继、不收集遥测、不做账号体系与商业化订阅；所有数据、凭据与连接留在本机。
4. **一种"需要人"的请求。** 审批、提问、流水线关卡、切换建议、浏览器接管与访问闸门都建模为运行时请求（RuntimeRequest），共用注意力路由、Mac 本地通知与撤回。
5. **一个协作工具面。** 智能体协同（读取历史、等待、共享任务、定时任务等）以及对浏览器与设备的操作，都经由宿主注入的 MCP 工具，不为某一家智能体做私有通道。
6. **一种实时画面。** 浏览器页面、规划中的 iOS 与 Android 设备画面共用同一个模型：宿主持有、画面输出、输入事件送入、单一控制者。

## 2. 关键架构决策

| 编号 | 决策 | 理由 | 放弃的方案 |
| --- | --- | --- | --- |
| ADR-01 | 全栈 Swift；宿主是独立守护进程，界面是其客户端 | 原生体验与性能上限；Mac 应用、`veil` CLI 与测试通过 `VeilKit` 共享协议、连接与运行时代码；关闭窗口不影响智能体 | Rust 内核（双语言与 FFI 成本）；TypeScript/Node 服务端（须内置 Node 运行时）；应用内嵌引擎（窗口生命周期牵连智能体） |
| ADR-02 | Mac 界面与 `veil` CLI 走同一协议，包依赖在编译期禁止界面直接访问宿主内部 | 保证界面与命令行行为一致；避免本地捷径造成状态分叉 | Mac 界面直连数据库或用专用 XPC 接口 |
| ADR-03 | 事件化内核：命令 → 事件 → 投影，副作用在提交后执行；存储用 SQLite | 可恢复、可重试、订阅可续传、行为可审计；决策逻辑是纯函数，易测 | 直接改状态的服务式架构（崩溃恢复与同步难以做对） |
| ADR-04 | 智能体经适配器接入，上层只读能力声明。Codex 走原生 app-server，Claude 走 stream-json，ZCode 走 app-server/stream-json，Pi 走 RPC，OpenCode 走 HTTP+SSE，Antigravity、Kiro、Grok Build、Kimi Code、Devin 走通用 ACP 适配器加各自的声明式配置档 | 各家协议差异关在边界之内；同类 ACP 智能体共用一份适配器 | 全部走 ACP（Codex/Claude/ZCode/Pi/OpenCode 会损失能力并多一层进程）；为每家 ACP 智能体重复写适配器 |
| ADR-05 | 编排器不是自研的智能体内核，而是"主模型 + 角色表 + 委派工具"：主模型运行在某个智能体里，宿主把委派请求按角色路由到配置的子模型 | 不引入自己的模型调用与工具循环；跨提供方分工；配置与执行解耦 | 自研 harness 直接调用模型 API（范围与合规成本高）；只用各家原生的子智能体（无法跨提供方） |
| ADR-06 | 线级协议用 Protobuf | 协议演进时未知字段与枚举值默认可容忍；编码紧凑、适合本机进程间流式帧与事件库兼容性检查 | Codable JSON（新增枚举值会让旧数据解码失败，需处处手写容错） |
| ADR-07 | *（已按开源单机定位裁剪）* 原非本机 Noise 安全通道方案取消；本机统一经 Unix 域套接字（目录 `0700` + 对端 UID 校验）通信 | 开源单机应用无跨设备远程连接需求 | 维持跨网络加密隧道复杂度 |
| ADR-08 | *（已按开源单机定位裁剪）* 原 Cloudflare Durable Object 中继取消；不建任何云端中继服务 | 纯本地运行、零云端依赖 | 云端转发与托管隧道 |
| ADR-09 | *（已按开源单机定位裁剪）* 原加密 APNs 推送与 Live Activity 取消；本机通知经 macOS `UNUserNotificationCenter` 送达 | 不做 iOS 客户端与远程推送 | 云端推送链路 |
| ADR-10 | 检查点是隐藏的 Git ref；worktree 与临时目录放在 `~/.veil/` | 不污染用户分支；路径不含空格，避免部分构建工具出错 | 提交到用户分支；放在 `~/Library/Application Support/`（路径含空格） |
| ADR-11 | 宿主内置 MCP 服务端，作为智能体协作与画面操作的唯一工具面 | 与具体智能体无关；协作、画面控制与审批使用同一套线程凭据鉴权 | 依赖各家私有的子智能体、结构化输出或浏览器工具 |
| ADR-12 | 实时画面统一建模；本地 Mac 浏览器查看器优先零拷贝托管 `CALayerHost` GPU 图层，录制、回落与设备画面按需经 VideoToolbox H.264 编码后通过 VP 媒体流传输 | 本地查看器零拷贝、低延迟；同时保留统一媒体流模型覆盖录制与规划中的设备通道；不引入第三方媒体栈 | WebRTC（体积大、非 Swift、需另一套加密与信令）；MJPEG（码率高） |
| ADR-13 | 浏览器内嵌 CEF Alloy 原生窗口合成层（`CEF_RUNTIME_STYLE_ALLOY` + `CALayerHost` 零拷贝直通，无 OSR 离屏截帧），放在独立的宿主进程里；在它之上用 Swift 做一层为智能体优化的控制层 | 只做 Mac，可以用最适合的嵌入方式：无上屏窗口、GPU 图层零拷贝交出画面、原生输入与输入法、完整的 CDP；BSD 许可兼容开源分发；"适合智能体"取决于控制层而不是内核，这一层自己掌握 | 驱动无头构建的截屏流（清晰度与延迟不足）；系统 WebKit（没有 CDP，诊断弱，留作第二内核）；驱动用户已安装的浏览器（版本与配置不可控） |
| ADR-14 | iOS 模拟器与真机的画面与输入放在独立辅助进程里，经 Xcode 的私有框架与设备通道实现，并保留公开接口的降级路径 | 无单独窗口、低延迟、支持多点触控，是唯一能满足"显示在面板内并可接管"的方式；隔离后失效不牵连宿主 | 录屏系统窗口（需要屏幕录制权限，且 Xcode 27 已无独立的模拟器窗口）；只用公开命令截图（帧率不足以交互） |
| ADR-15 | Android 的画面与输入用 scrcpy 协议经 `adb` 实现 | 成熟、开源、同时覆盖模拟器与真机；设备端直接输出 H.264，可直通 | 模拟器专有的 gRPC 接口（不支持真机）；`screenrecord` 加 `input` 命令（延迟高、有时长限制） |
| ADR-16 | 界面以 SwiftUI 为主，时间线文本、Diff、终端、画面显示下沉到 TextKit 2、AppKit 与 AVFoundation，循环装饰动效走 Core Animation（30 fps） | SwiftUI 负责结构与状态，热路径用可控的系统组件与限帧图层保证帧率 | 纯 SwiftUI（包含 `repeatForever` / `TimelineView` 高 CPU 占用）；WebView 渲染 |
| ADR-17 | 已本地化的文案不过线：协议只传错误码、事件类型与参数，由各端按自己的语言呈现 | 宿主无界面，不该决定措辞；Mac 应用与 CLI 按各自区域设置呈现 | 宿主拼好句子下发 |
| ADR-18 | 智能体的安装、更新与版本策略由带签名的清单驱动，清单内置并可按需在线刷新 | 各家 CLI 变化快，不能等应用发版；命令来源可验证 | 把命令写死在代码里 |
| ADR-19 | 最低系统 macOS 14，仅 Apple Silicon；依赖更新系统的能力按可用性渐进启用并各有退路（§3.4） | 覆盖最近四代系统，不把用户挡在门外；基线已包含观察框架、TipKit 等关键接口 | 更高的基线（覆盖面不足） |
| ADR-20 | 设备端智能（标题、摘要、风险说明）一律可插拔且有规则化退路 | 设备端模型的可用性随地区、设备与设置而变 | 依赖单一模型来源 |
| ADR-21 | iOS 真机优先走 Xcode 已建立的设备通道（屏幕流、输入注入、界面层级），以公开的 `devicectl`、USB 采集与测试运行器为降级 | 真机要达到与模拟器接近的观看与接管体验，只能使用开发者服务；有开源实现可供对照；降级路径保证最低限度可用 | 只用测试运行器（延迟高、只有手势级输入、需要签名）；只做截图（无法接管） |

## 3. 进程与部署

### 3.1 Mac

应用包结构：

```
Veil.app/Contents/
  MacOS/Veil                              # 界面进程
  MacOS/veild                             # 宿主守护进程
  MacOS/veil                              # 命令行（按需软链到 PATH）
  Resources/veil-browser.app              # 内嵌 CEF 浏览器内核宿主（或开发期通过 --browser 指定）
  [M3 规划] Helpers/veil-devicebridge     # iOS 模拟器与真机的辅助进程
  [M3 规划] Resources/scrcpy-server       # Android 设备端程序（Apache-2.0）
  Library/LaunchAgents/com.veildawn.veil.veild.plist
```

- **标识。** 域名是 veildawn.com。包标识、launchd 标签、Mach 服务名与钥匙串访问组统一以 `com.veildawn.veil` 为前缀。
- **注册与生命周期。** 首次运行时或用户在设置中开启登录启动时用 `SMAppService.agent(plistName:)` 注册守护进程，配置 `RunAtLoad` 与 `KeepAlive`，限定在图形会话内加载，进程类型设为交互式以避免后台节流波及智能体子进程。用户可在系统设置的"登录项与扩展"里关闭。
- **界面进程。** 关闭主窗口后应用保留在菜单栏；完全退出只结束界面，智能体继续运行。此时没有前台活跃线程窗口，注意力路由按后台通知规则处理（需求 §5.1）。
- **不启用沙盒。** 宿主需要启动任意用户安装的 CLI 并访问任意项目目录，因此走 Developer ID 签名、强化运行时与公证的直销路径，不上 Mac App Store。
- **环境解析。** launchd 给的 `PATH` 很短。宿主启动时用用户的登录 shell 解析一次完整环境（带超时与标记分隔，失败时退到非交互登录 shell），缓存后注入子进程；找不到 CLI 时重新解析。
- **隐私授权。** 守护进程及其子进程访问"文稿""桌面"等受保护目录时会触发系统授权。首次运行引导说明授权用途并提供系统设置入口，应用的 Info.plist 提供本地化用途说明。添加项目、创建工作区和执行回合前由宿主子进程检查目录访问；检查等待最多 15 秒，拒绝或超时通过错误码告知界面，并提供重试与文件和文件夹设置入口。失败不启动智能体，不改变用户的授权。实时画面的主路径不需要屏幕录制与辅助功能权限；只有规划中的 iOS 真机走 USB 采集降级路径时需要摄像头权限（§10.6）。
- **外部依赖的位置。**

| 依赖 | 来源 | 位置 |
| --- | --- | --- |
| 智能体 CLI | 用户安装，或经引导由官方安装器安装 | 各家默认位置（如 `~/.local/bin`），配置与登录按 Veil 实例目录隔离 |
| 浏览器内核 | CEF（150.25.31，OBS Project `7871` 含专有编解码器构建），打包为 `veil-browser.app` 随应用签名分发（开发期位于 `.build/browser/`） | `Veil.app/Contents/Resources/veil-browser.app` 或数据目录 `browsers/<版本>/` |
| Xcode 与模拟器运行时 | 用户安装（M3 设备面板使用） | `xcode-select -p` 指向的 Xcode |
| Android SDK | 用户安装（M3 设备面板使用） | `ANDROID_HOME`，或默认的 `~/Library/Android/sdk` |

- **数据位置。**

| 路径 | 内容 |
| --- | --- |
| `~/Library/Application Support/Veil/` | `host.sqlite`、`blobs/`（附件与大输出）、`logs/`、`run/veild.sock`、`browser-profiles/`、`downloads/`、`agents/`（实例隔离主目录） |
| `~/.veil/worktrees/`、`~/.veil/scratch/` | 线程的 worktree 与临时线程目录（路径不含空格） |
| 钥匙串 | 用户配置的智能体 API Key（`com.veildawn.veil.provider-api-keys`）、MCP 密钥与一次性密钥保管库 |
| 仓库内 `.veil/` | 项目配置 `project.json`、编排配置 `orchestrator.json`、流水线定义 `pipelines/` |

### 3.2 iOS（已裁剪）

> 按开源单机桌面应用定位，不开发独立的 iOS / iPadOS 客户端应用及其通知、小组件、分享扩展；iOS 在 Veil 中仅作为 Mac 侧边面板调试的模拟器与真机画面源（§10.5、§10.6）。

### 3.3 云端（已裁剪）

> 按开源单机桌面应用定位，不部署 Veil Cloud、Worker 中继或云端账号/清单分发服务；智能体清单直接内置于客户端/宿主代码并在本机验签或按需刷新。

### 3.4 系统版本与渐进增强

最低系统是 macOS 14，仅 Apple Silicon。这条基线已经包含观察框架、TipKit 等关键接口，核心体验不需要更新的系统。下面这些能力依赖更新的系统，用可用性检查逐项开启：

| 能力 | 需要的系统 | 在更早系统上的行为 |
| --- | --- | --- |
| 设备端模型（标题、摘要） | macOS 26，且设备与地区支持 | 规则化摘要，或用户为"小任务"角色配置的模型 |
| 当代系统设计语言（`NSGlassEffectView` 等） | macOS 26 | 沿用所在系统的材质外观（`NSVisualEffectView`） |

- 只使用能回溯部署到基线系统的语言与标准库特性；需要更新运行时的标准库模块不用。
- 设备功能另有各自的版本范围：iOS 模拟器与真机取决于用户的 Xcode 与设备系统（§10.5、§10.6），Android 取决于 SDK 工具版本（§10.7）。辅助进程的能力探测要覆盖受支持的范围。
- 旧系统上的降级行为属于测试矩阵的一部分（§22）。

## 4. 代码组织

### 4.1 仓库

单仓，一个 SwiftPM 包。协议、宿主、Mac 应用与 CLI 一起演进，协议变更可以原子提交。根目录 `Package.swift` 声明全部模块、两个可执行目标与测试目标：一张构建图、一份 `Package.resolved`，共享模块只编译一次。`Packages/` 下的目录只是分组，模块边界由目标依赖、`--explicit-target-dependency-import-check error` 与 `Scripts/check-architecture.sh` 的依赖图检查保证。

```
veil/
  Apps/
    VeilMac/            # Veil.app（SwiftUI + AppKit，由根目录 project.yml 经 XcodeGen 生成）
    VeilHost/           # veild（宿主守护进程）
    VeilCLI/            # veil（命令行客户端）
    VeilBrowserHost/    # veil-browser.app（C++ / Objective-C++，内嵌 CEF Alloy）
    [M3 规划] VeilDeviceBridge/  # veil-devicebridge（iOS 模拟器与真机辅助进程）
  Package.swift         # 唯一的包清单：全部模块、veild、veil 与测试目标
  Packages/
    VeilKit/            # 客户端与宿主共享，以及客户端专用的模块
    VeilHostKit/        # 仅宿主使用的模块
    VeilTestSupport/    # 测试共用的轮询助手（waitUntil），替代固定时长的等待
  Proto/                # .proto 源文件；生成的 Swift 代码入库，Scripts/check-proto.sh 校验一致
  Scripts/              # check-architecture.sh、check-i18n.py、check-proto.sh、gen-proto.sh、build-browser.sh 等
  Fixtures/             # 智能体协议回放用例与夹具
  docs/                 # 需求、架构与浏览器控制层设计文档
```

### 4.2 模块与依赖方向

| 目录 | 模块 | 职责 | 可依赖 |
| --- | --- | --- | --- |
| VeilKit | `VeilProtocol` | Protobuf 生成类型与薄封装、生成的操作表（`VPOperation`、带类型的 `VPOp`）与 schema 指纹、错误码、TypeID | `SwiftProtobuf` |
| VeilKit | `VeilTransport` | Unix 域套接字、进程内传输、本机端点路径 | `VeilProtocol`、`Network` |
| VeilKit | `VeilClientRuntime` | 连接监管、订阅、`ShellModel`/`ThreadModel` 与按集合观察的 `ShellStore`、按意图命名的调用、本地缓存、终端解释器、命令发件箱 | `VeilProtocol`、`VeilTransport` |
| VeilKit | `VeilMedia` | H.264 媒体帧解码与样本缓冲显示 | `VideoToolbox`、`AVFoundation` |
| VeilKit | `VeilUI` | 共享界面组件与字符串目录：时间线、Markdown、Diff、审批卡片、画面查看器、30 fps 图层动效 | `VeilClientRuntime`、`VeilProtocol`、`VeilMedia` |
| VeilHostKit | `CVeilPTY` | 极小 C 目标：`forkpty` 与窗口尺寸（异步信号安全边界） | — |
| VeilHostKit | `VeilSystem` | 子进程与进程组、伪终端、进程戳、登录 shell 环境、版本号 | `CVeilPTY` |
| VeilHostKit | `VeilEngine` | 命令处理器、纯函数 `decide`、SQLite 事件库与投影（GRDB）、副作用定义 | `VeilProtocol`、`GRDB`、`swift-collections` |
| VeilHostKit | `VeilProviders` | Codex、Claude、ZCode、Pi、OpenCode、ACP 适配器与配置档、回放智能体 | `VeilEngine`、`VeilSystem` |
| VeilHostKit | `VeilToolchain` | 智能体的探测、安装归属判定、安装/更新/登录计划与清单 | `VeilSystem` |
| VeilHostKit | `VeilWorkspace` | Git、worktree、检查点、Diff、文件查找 | `VeilSystem` |
| VeilHostKit | `VeilSurfaces` | 浏览器控制层（19 个 `veil_browser_*` 工具、快照、定位、动作、录制、WebMCP、权限闸门）、控制权服务 | `VeilEngine`、`VeilSystem` |
| VeilHostKit | `VeilHostServices` | RPC 网关与调用路由（`HostRouter`）、宿主 MCP 服务端与入站 MCP、编排与协作工具、定时任务、终端托管、订阅、设定与体检 | 以上全部 + `VeilProtocol`、`VeilTransport` |

两条硬规则，由目标依赖、显式导入检查与 `Scripts/check-architecture.sh`（读 `swift package dump-package` 与 `project.yml`，查传递依赖）在编译期和 CI 校验保证：

- Veil.app 与 `veil` CLI 只能依赖 `VeilKit`，不能引入 `VeilHostKit`。
- `VeilHostKit` 不依赖任何界面框架，也不包含任何面向用户的本地化文案（§19）。

## 5. 领域模型

### 5.1 实体

| 实体 | 说明 |
| --- | --- |
| Host | Mac 上的宿主守护进程（`veild`）实例，拥有本机数据目录与 Unix 套接字端点 |
| Project | 宿主上以一个目录为根的工作区记录 |
| Thread | 一项任务的持久对话与工作历史。智能体进程退出后依然存在。有工作方式（直接 / 编排），可有父线程（委派、侧聊）与线程组（流水线运行） |
| Turn | 一次"用户输入 → 智能体工作"的循环 |
| Item | 时间线条目：消息、推理摘要、工具调用、命令、文件变更、计划、切换分隔、压缩等。有稳定的序号 |
| RuntimeRequest | 一切需要人决定的事：审批、提问、关卡、切换建议。有风险等级、归属线程与呈现线程 |
| ProviderInstance | 一个已配置的智能体（驱动 + 认证模式 + 设置）。同一驱动可有多个实例 |
| ProviderSession | 挂在线程上的一个智能体会话。一个线程可有多个，同一时刻只有一个活动（MA-22）。记录原生会话引用、交接同步水位（§8.3）与最近的用量快照（§8.7） |
| OrchestratorProfile | 一套编排配置：主模型与角色表（§8.2） |
| Role | 一类任务及其子模型配置：探索、规划、编写代码、评审等 |
| Checkpoint | 某个时刻的工作区快照，存为隐藏 Git ref |
| Worktree | 线程使用的独立检出 |
| Surface | 一个实时画面：浏览器页面、iOS 模拟器或真机、Android 模拟器或真机。有当前控制者与观看者集合（§10） |
| PipelineRun / StageRun | 流水线的一次运行及其各阶段 |
| Draft | 线程的未发送草稿，存于宿主 |
| Task / TaskRound / TaskDelivery / TaskReview | 研发任务实体及其轮次、冻结交付（含检查点、变更统计与三级证据）和人工验收记录。与线程一对一绑定，与智能体自维护的协作清单 `WorkItem`（`WorkBoard`）彻底分离 |
| WorkItem | 协作清单条目（原 `TaskRecord` / `TaskBoard` 改名），用于线程内智能体协同占位与认领，不承担人工验收 |

标识符统一用带类型前缀的 UUIDv7（如 `thr_…`、`trn_…`），按时间有序，便于索引与排查。应用内标识是主键，智能体的原生标识只作为引用保存，且查询时必须带上实例、会话、线程的范围。

### 5.2 回合的生命周期

```
queued -> starting -> running <-> waiting_request -> completed
                         |                             |
                         +--> interrupted / failed / limited
```

- "回合完成"与"后续工作落定"是两个里程碑。回合在智能体结束时即标为 `completed`，回合末检查点随后作为副作用采集；在采集提交之前，排队的消息、插话、回滚都排在它后面。迟到的收尾工作不得让界面继续显示"运行中"，也不计入智能体耗时。
- 每条终止路径（完成、停止、智能体报错、进程退出）都必须把未结束的工具调用、子智能体与待处理请求一并了结。
- 额度受限单独成态（`limited`），带重置时间，区别于一般失败。
- 压缩是一种维护回合：服从同一生命周期，但不可插话、也不可被插话，编排细则见 §8.7。

### 5.3 线程的派生状态

线程的“启动中”只用于建立或恢复智能体会话。宿主收到 `sessionReady` 后，在同一个在线会话上继续发送或执行排队消息时，线程直接显示“运行中”。回合本身仍处于 `starting`，直到适配器报告 `turnStarted`，此前的停止请求暂存，插话仍须等待。一个批次内先处理完回合结束和进程退出事件，再调度下一条消息。

线程对外的状态（运行中、等待审批、失败、无法运行、空闲……）由回合状态、未决请求和智能体可用性派生，在宿主侧计算并持久化。浏览器调用因人接管而被拒绝过的线程另有一个"等待交还"标记（§10.3），归入"需要你"的弱提示。客户端只渲染，不用本地时钟或缓存自行推断。"需要你"的计数同样由宿主给出，保证菜单栏、灵动岛与应用徽标一致。

### 5.4 任务阶段推导、线程联动与数据格式戳

- **阶段纯推导（ENG-05）：** 任务的六阶段（`todo` / `in_progress` / `needs_you` / `awaiting_review` / `done` / `cancelled`）与子状态由任务记录及主线程状态在引擎 `finish()` 内纯函数推导，与线程更新在同一 SQLite 事务提交，并随 `shell.subscribe` 同帧下发（终态任务离开活跃集，经 `task.list` 分页读取）。
- **结算与验收（ENG-06~09、HS-06~08）：** 线程空闲、无未回流子线程且末工作回合成功时冻结交付（维护性 `/compact` 回合不结算、不使交付失效）。验收通过只接受 `.device` 来源并按 `delivery_id` 做 CAS 校验与 Git 检查点比对；委托子任务无文件改动时回流即自动完成（`returned`），有改动则进入待验收。
- **线程联动守卫（ENG-11）：** 任务线程拒绝普通完成与稍后操作；归档等同取消或归档任务；回滚使当前交付失效；分叉不继承任务；已完成或已取消任务线程拒绝新消息直到重新打开。
- **数据格式戳（HOST-08）：** SQLite 以 `PRAGMA user_version = 2` 标记当前格式版本。启动只读预检发现版本不一致时，宿主不启动引擎、不改动现有数据库，经降级路由返回 `host.database_incompatible`；用户确认后通过 `host.database.archive` 将旧库改名归档并新建空库。

## 6. 宿主引擎

本章的"命令处理器"是引擎内部串行决策的组件。面向用户的"编排器"（主模型与角色子模型）是另一个概念，见 §8.2。

### 6.1 从命令到副作用

```
client / adapter / timer
        |  Command (with commandId)
        v
  CommandProcessor (actor, serial)  -- reads projections, pure decide(), no I/O
        |  Decision { events, effects }
        v
  EventSink  -- ONE SQLite transaction:
        |       events + projections + command receipt + outbox effects
        v
  after commit:  publish events -> subscribers (VP deltas)
                 wake EffectWorker
        v
  EffectWorker -- runs side effects (start turn, answer approval, capture
                  checkpoint, create worktree, send push ...)
        |  results come back as new Commands
        +--------------------------------------------------------------> top
```

1. 客户端、适配器或定时器提交命令，命令带幂等键 `commandId`。
2. 命令处理器串行处理：读取当前投影，调用纯函数 `decide` 得到事件与副作用意图。这一步不做任何 I/O。
3. 事件、更新后的投影、命令回执、待执行的副作用在同一个事务内提交。
4. 提交之后才向订阅者发布事件，并唤醒副作用执行器。
5. 副作用执行器完成外部动作，把结果作为新命令送回入口。
6. 适配器产生的智能体事件先经合并（§6.4），再作为命令进入同一入口。

### 6.2 规则

- **回执的含义是"意图已提交"**，不代表智能体、检查点或后续工作已经完成。
- **审批送达（APR-03、APR-05）。** 宿主提交决定即撤下请求。会话答复按请求 ID 单独记录投递进度，写入成功记为已发送，收到原生回执才记为已确认。明确拒收或已无待处理请求记为失败，部分写入、超时或宿主重启时尚未完成投递记为结果未知。迟到的确认可更新原记录。所有状态均不重新开放请求或自动重发。归属线程与呈现线程的快照各带最近 20 条回执，仅含请求和回合标识、种类、决策类别、时间与状态。
- **决策与事务内禁止外部 I/O。** 进程、网络、文件系统、Git 只能出现在副作用执行器里。
- **与已丢失进程绑定的副作用在恢复时作废**，不重放。重放一个"向已经不存在的会话发送输入"的动作没有意义。
- **投影是事实。** 事件日志只保留有界的重放窗口，用于订阅续传与审计，不能据此重建全部状态。事件只按当前格式解码（§11.4 的不兼容政策）：改动事件结构等同于改动已存储的历史，已有数据的清理须用户明确授权。
- **订阅只发送客户端需要的状态**，不是把事件原样广播（§11.2）。
- **不是所有东西都进事件库。** 画面帧、命令的实时输出、终端字节属于易逝的流数据，走独立通道（§6.4、§10）；进入事件库的只有它们的存在与归属（例如"某个画面的控制者变了"）。

### 6.3 Swift 落地

```swift
struct CommandEnvelope: Sendable {
    let id: CommandID          // 幂等键，由提交方生成
    let origin: Origin         // .device(DeviceID) / .agent(ThreadID) / .system
    let command: Command
}

struct Decision {
    var events: [Event] = []
    var effects: [EffectIntent] = []
}

protocol Decider: Sendable {
    // 纯函数：只读投影，不做 I/O，同样的输入永远得到同样的输出
    func decide(_ envelope: CommandEnvelope, reading state: ProjectionReader) throws -> Decision
}

actor CommandProcessor {
    func submit(_ envelope: CommandEnvelope) async throws -> CommandReceipt {
        if let done = try receipts.find(envelope.id) { return done }   // 重试直接返回原结果
        let decision = try decider.decide(envelope, reading: projections)
        let receipt = try sink.commit(envelope, decision)              // 单事务
        bus.publish(decision.events)                                   // 提交之后
        effectWorker.wake()
        return receipt
    }
}
```

- 起步用一个全局串行的命令处理器。`decide` 是内存计算，提交是一次本地 SQLite 事务，吞吐足以支撑数十个并发线程。只有基准测试证明它成为瓶颈时才按线程分片。
- 副作用执行器按"线程通道"保序：同一线程的副作用串行，不同线程并行。
- 授权检查在 `decide`（按领域规则，如"子任务权限不得高于父线程"、智能体不能改设置）。网关只服务本机同一用户（§12.2），不再按设备范围鉴权。
- 常驻投影（线程、回合、条目、请求）是持久化哈希树（`TreeDictionary`）。处理器提交前仍持有旧状态，`decide` 改一条记录只复制少量树节点；换成 `Dictionary` 时每条命令都会整表复制，实测 20k 线程下单条命令 11.6 ms，持久化结构保持约 0.07 ms（§20.2 守护）。

### 6.4 流式数据的两条路

| | 结构化事件 | 原始字节流 |
| --- | --- | --- |
| 内容 | 条目的开始、更新、完成；合并后的文本增量 | 命令的实时输出、终端 |
| 路径 | 进入事件库与投影，经订阅下发 | 进入内存中的有界环形缓冲（OutputHub），不经事件库 |
| 订阅时机 | 打开线程即订阅 | 只在客户端展开该命令行或打开终端时订阅 |
| 持久化 | 是 | 命令结束后全文写入 blob，时间线只存摘要（首尾若干行与退出码） |

- **增量合并。** 智能体的文本增量在适配器出口按条目缓冲，以固定节拍（约 30 次/秒）合并为一条追加事件。一个节拍内所有线程的待提交事件合入同一个事务。
- **高输出命令不得经过事件库。** 否则一条刷屏的命令会淹没事件库并拖慢所有线程。
- 界面的逐字显现由客户端按帧节奏驱动，与网络到达节奏解耦（§20）。

### 6.5 持久化

SQLite（WAL 模式），单写者与命令处理器对齐。宿主的全部状态在一个 `host.sqlite`：引擎投影之外，任务看板、分享收件箱、定时任务与团队等服务在同一个库里用各自的迁移标识建表（`EngineStore.database`），一个文件、一个写者，数据目录的布局在 `DataDirectory` 统一命名。主要表：

| 表 | 内容 |
| --- | --- |
| `event` | 全局递增的 `seq`、线程、类型、载荷；有界保留 |
| `project`、`thread`、`turn`、`item` | 投影。`item` 只存摘要与正文引用，正文在 blob |
| `runtime_request` | 未决与已决的请求、风险等级、处理者、签名 |
| `provider_instance`、`provider_session` | 智能体实例与线程上的会话（含原生标识、同步到的时间线序号） |
| `orchestrator_profile`、`role` | 编排配置与角色表 |
| `checkpoint`、`worktree` | 检查点 ref 与 worktree 记录 |
| `surface` | 画面的登记信息与控制权记录（不含帧） |
| `pipeline_run`、`stage_run` | 流水线运行状态 |
| `command_receipt` | 幂等回执 |
| `outbox` | 待执行的副作用意图 |
| `audit_log` | 审计记录（审批与画面控制变更等） |
| `draft`、`attachment`、`setting` | 草稿、附件索引、宿主设置 |

全文搜索用 SQLite 的 FTS5 建在消息文本上（THR-09）。事件游标与启动恢复必须走索引定位，不得扫描保留的历史。

### 6.6 崩溃恢复

宿主重启后：

1. 把所有 `running`、`starting` 的回合标记为 `interrupted`，了结其未结束的条目与请求。
2. 作废绑定在已消失进程上的 outbox 副作用；其余副作用继续执行。
3. 按启动时记录的进程号与启动时间清理残留的子进程（智能体、浏览器内核、设备辅助进程）。只终止自己记录过的进程，绝不按名称或路径模式匹配。
4. 会话保持"可恢复"状态。用户或流水线继续时，由适配器用智能体的原生恢复能力重新接上（Codex 的 `thread/resume`、Claude 的 `--resume`、ACP 的 `session/load` 或 `session/resume`）。
5. 流水线从最近完成的阶段继续（MA-43）。
6. 画面按登记信息惰性恢复：浏览器标签页在有人观看时按原地址重新打开；模拟器若仍在运行则重新接上，否则保持"已停止"。

## 7. 智能体适配层与工具链

### 7.1 已接入智能体（10 家 + 回放）

| 智能体 | CLI | 接入协议 | 启动方式 | 适配器 |
| --- | --- | --- | --- | --- |
| Codex | `codex` | app-server（JSON-RPC） | `codex app-server`，每实例一个进程，承载多个线程 | 原生（`Codex.swift`） |
| Claude Code | `claude` | stream-json 控制协议 | `claude -p --input-format stream-json …`，每会话一个进程 | 原生（`Claude.swift`） |
| Antigravity | `agy` | ACP | `agy acp` | 通用 ACP + 配置档 |
| Kiro | `kiro-cli` | ACP | `kiro-cli acp` | 通用 ACP + 配置档 |
| Grok Build | `grok` | ACP | `grok --no-auto-update agent stdio` | 通用 ACP + 配置档 |
| Kimi Code | `kimi` | ACP | `kimi acp` | 通用 ACP + 配置档 |
| Devin | `devin` | ACP | `devin acp --process-model in-process` | 通用 ACP + 配置档 |
| ZCode | `zcode`（捆绑于 `ZCode.app`） | ZCode Protocol / stream-json | `ELECTRON_RUN_AS_NODE=1 … app-server --stdio` / `--prompt --output-format stream-json` | 原生（`ZCode.swift`） |
| Pi | `pi` | JSONL RPC | `pi --mode rpc` | 原生（`Pi.swift`） |
| OpenCode | `opencode` | HTTP + SSE | `opencode serve --port=<port>` | 原生（`OpenCode.swift`） |

除 OpenCode 走回环 HTTP + SSE 控制协议外，其余协议均为 stdio 上按行分隔的 JSON，与实现语言无关，均由 Swift 原生实现。另内置 `replay` 回放驱动用于测试与示例线程。

已接入的扩展原生/ACP 驱动补充说明：

- **ZCode**（z.ai）：CLI 不独立分发，捆绑在 `ZCode.app` 内，由适配器用 app 自带的 Electron 运行时原样拉起；进程按实例加工作区池化，`session/create`/`resume` 建会话、`session/subscribe` 收事件，权限与提问是带原生选项的反向请求（`VeilProviders/ZCode.swift`）。
- **Pi**（`@earendil-works/pi-coding-agent`）：通过原生无头 JSONL RPC 协议（`pi --mode rpc`）接入，每线程会话一个进程（`VeilProviders/Pi.swift`）。模型按 `<provider>/<id>` 标识，推理档位按 `thinkingLevelMap` 裁剪；原生执行工具时不逐项询问，能力只声明 `.fullAccess`（其余模式显式回退到 `.fullAccess`）；支持插话（`steer`）、压缩（`compact`）、图片输入、流式 HTTP MCP 与多模型提供商。
- **OpenCode**（`opencode`）：通过 `opencode serve` 回环 HTTP + SSE 协议接入（`VeilProviders/OpenCode.swift` 等）。声明式 `PermissionRuleset` 原生支持 `.supervised`、`.autoAcceptEdits`、`.fullAccess`（`.auto` 显式回退 `.supervised`）；支持 `steer`、`resume`、`rollback`（fork）、会话内换模型、系统指令、图片输入、HTTP MCP、原生子智能体、用量与 OpenCode Go 订阅额度读取、压缩及多模型提供商。
- **Devin**（`devin`）：走通用 ACP 适配器 + `ACPProfile.devin`（`devin acp --process-model in-process`），禁用后台共享 `devin daemon`，严格按 `HOME` 与 `XDG_*` 隔离，原生支持 `.autoAcceptEdits` / `.auto` / `.fullAccess`（`.supervised` 显式回退 `.autoAcceptEdits`）。

**ZCode 的供应商与官方套餐（PRV-06、PRV-07、PRV-08、MA-20、MA-22、C2）。** ZCode 4.1.2 捆绑的 CLI 0.18.4 提供两种调用方式。两者共用当前 Veil 实例的独立目录，与桌面端、登录 shell 及其他实例分开。环境创建失败、路径重定向或版本未核验时拒绝启动。没有共享选项，也不迁移旧桌面账号、供应商配置和模型缓存。

- **自定义供应商。** 用户在独立配置终端里设置。宿主从 `app-server` 的 `session/create` 和 `session/resume` 读取 `settings.model.available`。选择器按供应商筛选，选择、收藏和单回合路由都使用完整的 `providerId/modelId`。同一会话内切换时按该模型公布的默认思考强度调用 `session/setModel`，核对回显的两个 ID 后才发送。0.18.4 的切换应答只包含当前模型，不覆盖完整目录。用户主动刷新时，`provider.refresh` 的 `refresh_model_catalog` 触发一次性采集，并通知已有工作区进程重载。
- **官方个人套餐。** 独立启动的 `app-server` 无法使用桌面端账号权益。Veil 通过本机设置流程展示并执行清单中的 `zcode login bigmodel` 或 `zcode login zai`。官方 CLI 完成浏览器授权和凭据存取。Veil 仅记录成功的登录命令所选区域。每个实例通过 `ZCODE_CREDENTIAL_SECRET_FILE` 指定自己的加密密钥文件，首次显式设置时生成随机密钥，权限为 0600。Veil 不读取密钥内容、用户订阅凭据或令牌。登录和原生配置结束后，先采集再一起公布状态和目录，避免排队消息提前使用旧路由。
- **目录与实际权限。** 只解析安装包公开清单里启用且可见的个人套餐型号。登录前仅展示示例，登录后将对应区域的候选型号并入本实例目录，同一引用优先采用原生交互会话。使用权由官方 CLI 在请求时核验。切换登录区域不会自动轮换账号。普通探测只检查安装和公开清单，不启动登录、不发模型请求。
- **官方套餐的推理强度。** 从安装包公开清单读取 `optionSpecs.reasoningLevel.values`，按模型、API、站点、模板、供应商精确规则依次覆盖。只改请求映射的规则保留原档位。默认取末项，与 0.18.4 的 `completeNewModelSelection` 一致。未公布档位时隐藏选项。旧版目录首次探测后重新采集。
- **官方回合。** 通过原版 CLI 的 `--prompt --output-format stream-json` 调用，明确指定权限模式，使用一次性配置选择目标并禁用其他内置模型。发送前校验档位并写入 `defaultModelSelection.options.reasoningLevel`，逐回合核对 `turn.started` 的实际供应商、模型和档位。CLI 要求提示词走进程参数，原始输出不写协议跟踪。非交互模式无法转发 CLI 审批，需要确认的操作会被拒绝。选择器说明这一限制。
- **续聊。** 0.18.4 的 `--resume` 固定沿用原模型和推理强度，无法按 MA-20 原地切换。非交互模式下 `/effort` 会作为消息发送。引擎按线程、实例、完整模型引用和实际档位保留各自的原生会话。显式默认档与隐式默认档复用，旧会话按当时的默认档恢复。切回时恢复原会话并按 MA-22 补入缺失上下文，时间线显示档位变化和交接内容。自定义供应商仍在同一个交互会话里切换模型和档位。

### 7.2 接口

```swift
protocol ProviderDriver: Sendable {
    static var kind: DriverKind { get }

    // 被动探测：版本、登录状态、模型目录。不得开会话、启动 MCP 或触发登录
    func probe(_ instance: ProviderInstanceConfig) async -> ProviderSnapshot

    func openSession(_ request: SessionRequest, host: ProviderHost) async throws -> any ProviderSession
}

protocol ProviderSession: Sendable {
    var capabilities: ProviderCapabilities { get }
    var events: AsyncStream<ProviderEvent> { get }

    func startTurn(_ input: TurnInput) async throws
    func steer(_ input: TurnInput) async throws                 // capabilities.steer
    func interrupt() async throws
    func respond(to id: RuntimeRequestID, with decision: RequestDecision) async throws
    func apply(_ change: SelectionChange) async throws          // 模型、推理强度、原生运行模式
    func injectHistory(_ items: [HandoffItem]) async throws     // capabilities.nativeHistoryInjection
    func rollback(to turn: ProviderTurnRef) async throws        // capabilities.rollback
    func compact() async throws                                 // capabilities.compaction
    func close() async
}
```

`ProviderHost` 是宿主提供给适配器的能力：启动进程、取环境变量、取本线程的 MCP 接入信息、文件与终端服务（ACP 需要客户端实现这些方法）、协议日志。适配器不直接引用引擎内部。

`SessionRequest` 里带有宿主要注入的**系统级指令**（编排指令、角色指令、回复语言偏好）。各家的注入点不同，由适配器负责：

| 智能体 | 指令注入点 | MCP 注入点 |
| --- | --- | --- |
| Codex | `thread/start` 的 `developerInstructions` | `thread/start` 与 `thread/resume` 的 `config.mcp_servers` |
| Claude Code | 启动参数 `--append-system-prompt` | 启动参数 `--mcp-config` |
| ACP 智能体（Antigravity/Kiro/Grok/Kimi/Devin） | 协议没有统一的系统指令入口：经宿主 MCP 服务端的 `instructions` 字段提供，并在首个回合前置一段带标注的上下文 | `session/new`、`session/resume` 或 `session/load` 的 `mcpServers`，按握手选择 HTTP 或 stdio |
| ZCode | 首轮前置上下文 | 交互会话经 `session/create` 或 `session/resume` 传 `mcpServers`，个人套餐经临时用户配置接入内置服务 |
| Pi | 启动参数 `--append-system-prompt` | 每会话私有覆盖目录内的 `mcp.json`（`PI_CODING_AGENT_DIR`，除 `mcp.json` 外软链回实例目录；`PI_CODING_AGENT_SESSION_DIR` 仍指向持久化会话目录） |
| OpenCode | `prompt_async` 的 `system` 字段 | 启动后经 `POST /mcp` 动态注册本地 HTTP MCP 端点 |
| 回放智能体 | 按脚本回放 | `tool` 动作直接使用宿主签发的 HTTP 端点 |

### 7.3 能力声明与统一权限模式

```swift
enum RuntimeMode: String, Codable, Sendable, CaseIterable, Comparable {
    case supervised, autoAcceptEdits, auto, fullAccess
}

struct RuntimeModeSupport: Codable, Sendable, Equatable {
    var supported: Bool
    var nativeLabel: String?
    var fallback: RuntimeMode?
    var unrestricted: Bool
}

struct Capabilities: Codable, Sendable, Equatable {
    var permissionModes: Set<RuntimeMode>                 // 支持的统一档位
    var modeSupport: [RuntimeMode: RuntimeModeSupport]    // 每档的原生对应物与降级声明（APR-08）
    var steer: Bool                                       // 运行中插话
    var resume: Bool                                      // 进程重启后恢复会话
    var rollback: Bool                                    // 会话回滚
    var fork: Bool
    var planMode: Bool
    var modelSwitchInSession: Bool                        // 不重建会话切换模型
    var nativeHistoryInjection: Bool                      // 原生注入历史条目
    var systemInstructions: Bool                          // 有可靠的系统级指令入口
    var structuredOutput: Bool
    var imageInput: Bool
    var videoInput: Bool
    var mcpInlineVideoResource: Bool
    var mcp: McpSupport                                   // .http / .stdio / .none
    var nativeSubagents: Bool
    var usageReporting: Bool                              // 回合的 token 与费用
    var accountUsage: Bool                                // 可独立查询订阅额度与积分余额
    var compaction: Bool
    var declineFeedbackInApproval: Bool
    var loginTargetKind: LoginTargetKind                  // .accountPlan / .modelProvider
    var modelProviders: [ModelProviderOption]
}
```

- 只声明智能体真正支持的能力。声明了却在运行时失败，按缺陷处理。
- **订阅额度（PRV-09）。** Mac 客户端在应用连接宿主后为每个就绪且声明 `accountUsage` 的实例调用 `provider.usage` 并缓存结果，每 5 分钟自动刷新一次，同时支持在用量页单实例或批量手动刷新（切换或重新打开用量页不再重复查询）。宿主核对安装版本，在该实例的隔离环境中通过官方 CLI 查询，或在无可用被动 CLI 查询命令时仅在内存中读取该隔离实例自身的本地凭证向官方额度接口查询（Grok 统一计费、Kimi、Kiro、ZCode、OpenCode Go；其中 Kimi 的 OAuth 访问令牌过期时仅通过官方 OAuth 接口刷新并原子写回该隔离实例自身的 `0600` 凭据文件），不发送用户回合，也不触发模型目录采集。凭证与令牌绝不写入 Veil 数据库、日志或返回给客户端；实时 `provider.usage` 响应可附带非机密账号展示名称（按 `邮箱 > 用户名 > ID` 优先级解析）、工作区名与免费重置次数供界面展示，且该类展示字段不持久化进 `InstanceRecord.account` 或写入日志。额度按模型组与时间窗口区分，消费上限和可用积分分开显示。未上报的余额保持缺省。单次查询失败不改变实例就绪状态，也不影响其他实例的结果。
- **消耗预测（PRV-09）。** 客户端复用刷新结果，在内存中按实例、额度池和重置周期保留数值样本。样本不足时按本周期已用比例估算，只有足够的近期观测才提示提前耗尽风险。重置、额度回补、账号变化和长时间断采会清除旧基线。预测仅供展示，不触发请求、调度或账号切换。
- **统一四档权限语义（APR-01、APR-08）。** 线程保存统一四档权限模式：受监督（`supervised`）/ 自动接受编辑（`autoAcceptEdits`）/ 自动（`auto`）/ 完全访问（`fullAccess`）。适配器声明每档的原生对应物（`nativeLabel`）、支持情况与降级目标（`fallback`）；界面和编排以统一档位为主，同时向用户明示原生对应物或降级结果。
- 不模拟缺失的模式。当线程切换智能体或目标驱动不支持当前档位时，按 `modeSupport` 声明回退到 `fallback`（或 `.supervised`），并在切换前向用户明示，绝不静默降级。
- 宿主的安全判断读统一权限模式及 `modeSupport[mode].unrestricted`，原生的审批选项标识原样透传，每个请求都必须可以被拒绝。
- 压缩能力的声明不分机制：有原生压缩接口（如 Codex 的 `thread/compact/start`、OpenCode 的 `POST /session/{id}/summarize`）与只能透传斜杠命令（如 Claude/ACP 的 `/compact`）都声明 `compaction`，编排层一视同仁；适配器必须把压缩的开始、结束与前后占用如实上报为事件。两者皆无则不声明，界面不出现压缩入口，宿主也不模拟。
- 编排层与界面只读能力，代码里不出现按智能体名称的分支。

### 7.4 Codex

通过 `codex app-server` 接入。下表的方法名已用本机 `codex-cli 0.147.0` 的 `codex app-server generate-json-schema` 输出核对。

| Veil 的动作 | app-server 方法 |
| --- | --- |
| 建立与恢复 | `initialize` → `thread/start` / `thread/resume` |
| 回合 | `turn/start`（可带 `model`、`effort`、`serviceTier`、`approvalPolicy`、`sandboxPolicy`、`outputSchema`）、`turn/steer`、`turn/interrupt` |
| 审批与提问（服务端发起的请求） | `item/commandExecution/requestApproval`、`item/fileChange/requestApproval`、`item/permissions/requestApproval`、`item/tool/requestUserInput`、`mcpServer/elicitation/request` |
| 流式事件 | `item/started`、`item/completed`、`item/agentMessage/delta`、`item/reasoning/*`、`item/commandExecution/outputDelta`、`turn/plan/updated`、`turn/diff/updated`、`turn/completed`、`thread/tokenUsage/updated` |
| 回滚、分叉、压缩 | `thread/rollback`、`thread/fork`、`thread/compact/start` |
| 交接时注入历史 | `thread/inject_items` |
| 模型与额度 | `model/list`、`account/read`、`account/rateLimits/read`、`account/rateLimits/updated` |

- **进程模型。** 每个智能体实例一个 `codex app-server` 进程，承载该实例的所有线程。一个进程对应一个 Codex 主目录与一份登录状态。
- **类型生成。** 用上述命令导出的 JSON Schema 生成 Swift 类型，随支持的 CLI 版本入库，CI 对比差异。握手时只在需要实验性方法时才开启 `experimentalApi`。
- **切换模型。** `turn/start` 的 `model`、`effort`、`serviceTier` 即"对本回合及之后生效"的覆盖，对应 MA-20。`serviceTier` 传 `null` 回到标准档；不传就沿用之前的覆盖，所以选择器在换模型时把新模型不支持的选项换成它的默认值，而不是留空。
- **运行控制。** 适配器按统一四档语义映射为 Codex 的 `approvalPolicy` + `sandboxPolicy` 组合：`supervised` → `untrusted` + `readOnly`、`autoAcceptEdits` → `on-request` + `workspaceWrite`（`reviewer: user`）、`auto` → `on-request` + `workspaceWrite`（`reviewer: auto_review`）、`fullAccess` → `granular` + `dangerFullAccess`（`CodexMapping.policy`），并在 `modeSupport` 中标注原生控制项与 `unrestricted` 标记供宿主安全策略使用。
- **模型目录。** `model/list` 带 `includeHidden` 一并取回智能体隐藏的模型并标为 `hidden`，选择器把它们放在"显示更多"里；每个模型的推理强度与速度档（`serviceTiers`）都由智能体公布，界面只展示这些。
- **压缩。** `thread/compact/start` 是原生一等能力。压缩以 `contextCompaction` 类型的条目出现在流中，映射为时间线的压缩条目；完成后以最新的 `thread/tokenUsage/updated` 重置占用快照。
- 该接口被官方标注为实验性，需按版本跟踪变化（§23）。

### 7.5 Claude Code

以 headless 模式启动官方 CLI，stdin 与 stdout 上是按行分隔的 JSON：

```
claude -p --input-format stream-json --output-format stream-json \
       --verbose --include-partial-messages \
       --permission-prompts host --permission-prompt-tool stdio \
       [--resume <session>] [--model ...] [--permission-mode ...] \
       [--append-system-prompt ...] [--mcp-config ...]
```

- 宿主先发 `initialize` 控制请求，之后写入用户消息以及 `interrupt`、`set_permission_mode`、`set_model` 等控制请求；CLI 通过 `can_use_tool` 控制请求征询审批与提问，宿主在同一管道上应答。统一四档映射到 Claude 的原生权限模式：`supervised` → `manual`（CLI 回显为 `default`）、`autoAcceptEdits` → `acceptEdits`、`auto` → `auto`、`fullAccess` → `bypassPermissions`。
- **推理强度（PRV-07、MA-20）。** 仅在 `initialize.models[]` 声明 `supportsEffort` 且 `supportedEffortLevels` 非空时展示档位，首项为跟随 CLI 默认。保留 Veil 已有的 `default` 模型路由。实测 2.1.340 的初始化目录已应用全局与单模型的 `maxEffortLevel`，无需读取可能包含环境变量的 `get_settings`。只经 `apply_flag_settings` 下发档位，回到默认时用 `effortLevel: null` 清除覆盖。首次使用默认档不发控制请求。
- 每个线程会话一个进程。适配器按进程记住已确认的模型、推理强度和权限模式。续聊只下发变化的控制项，切回默认模型用 CLI 自己的 `set_model default`。控制请求失败时不发送用户消息，下轮重新确认未生效的设置。
- **稳定性说明。** 这套控制协议是官方 Agent SDK 与 CLI 之间使用的协议，目前没有被承诺为面向第三方的稳定接口（`anthropics/claude-code#111046` 在 2026-12 仍处于开放状态）。2026-12-09 已用本机官方 CLI 2.1.340 实测：初始化、模型/权限模式控制、流式增量、`can_use_tool` 审批、跨进程恢复、interrupt 中止活动命令均可用；真实帧已脱敏录成 HostKit 回放夹具。升级 CLI 时仍需先录新用例再改适配器。
- **用量。** 上下文占用 = 输入（`input_tokens` + `cache_creation_input_tokens` + `cache_read_input_tokens`）+ 输出 token，是占用而非计费。`cache_creation` 元数据给出 prompt cache 的 TTL，过期时间从请求发出时算起，是空闲压缩（§8.7）的调度锚点。
- **压缩。** 裸 `/compact` 作为用户消息写入会话，由 CLI 原生执行。`system` 通知中的 `compacting` 状态与 `compact_boundary` 事件映射为压缩条目的进行中与完成；`compact_metadata` 的 `pre_tokens` / `post_tokens` 记为压缩前后占用，用量快照重置为后者。压缩边界丢弃了会话内容，宿主注入过的系统指令与前置上下文的去重簿记一律清零，下一回合重新注入；`conversation_reset` 事件同理。部分压缩（`preserved_segment` / `preserved_messages`）时无法分辨保留段里还有哪些附件，附件侧簿记保守保留。
- **自动压缩。** 实例可配自动压缩窗口（100k–1M，空为 CLI 默认），经启动环境原样透传，宿主不自行实现。阈值展示遵循 CLI 的保留规则：窗口减 33,000（已对 CLI 实测核对，升级时随回放用例复核）。恢复老会话时 CLI 可能原生询问是否先压缩，适配器把它作为运行时请求原样上浮，选项沿用智能体给出的原文。
- **备用路径。** 若原生实现的维护成本过高，改用 ACP Registry 中的 `claude-agent-acp` 转接器，经通用 ACP 适配器接入。它包装官方 Agent SDK，需要用户机器上有 Node 运行时。

### 7.6 通用 ACP 与配置档

ACP（Agent Client Protocol）是 stdio 上的 JSON-RPC。

| 方向 | 方法 |
| --- | --- |
| 客户端 → 智能体 | `initialize`、`authenticate`、`session/new`、`session/load`、`session/resume`、`session/prompt`、`session/cancel`、`session/set_mode`、`session/set_model`、`session/set_config_option` |
| 智能体 → 客户端（通知） | `session/update`（消息块、思考块、工具调用及其更新、计划、可用命令、当前模式） |
| 智能体 → 客户端（请求） | `session/request_permission`、`fs/read_text_file`、`fs/write_text_file`、`terminal/create`、`terminal/output`、`terminal/wait_for_exit`、`terminal/kill`、`terminal/release` |

通用适配器严格按规范实现，里面不出现按智能体标识的分支。各家的差异放进**声明式配置档**：

```swift
struct ACPProfile: Sendable {
    var executable: String                 // "agy" / "kiro-cli" / "grok"
    var launchArguments: [String]          // ["acp"] / ["acp", ...] / ["--no-auto-update", "agent", "stdio"]
    var authMethodHint: String?            // authenticate 时优先选用的方式
    var modeCatalog: ModeCatalogSource      // .sessionPublished / .verifiedStatic([AgentMode])
    var modelSelection: ModelSelectionPath // .setModel / .configOption(name)
    var steerByPrompt: Bool                // 运行中再发 prompt 是否被当作插话
    var vendorMeta: Set<String>            // 认可并解析的 `_meta` 扩展键
    var capabilityOverrides: PartialCapabilities
}
```

| 智能体 | 配置档要点 |
| --- | --- |
| Antigravity | `agy acp`；登录方式有 Google 账号、Gemini API Key、Vertex AI；模式映射由 `configOptions` 公布；运行中再发输入默认不作插话 |
| Kiro | `kiro-cli acp --agent-engine=v3 --auth-method=cli`，认证由 CLI 负责。V3 公布 `autopilot` 时受监督设为 `off`、完全访问设为 `on`；部分信息经 `_meta` 下的厂商扩展传递。压缩未声明 |
| Grok Build | `grok --no-auto-update agent stdio`；`--no-auto-update` 避免后台自更新干扰；不传 `--always-approve`，审批由 Veil 处理 |
| Kimi Code | `kimi acp`；只读命令由厂商侧免审批，写操作与执行审批由 Veil 处理；`usage_update` 是上下文占用而非计费，不作用量回报 |
| Devin | `devin acp --process-model in-process`（禁用共享 daemon，严格按 `HOME` / `XDG_*` 隔离）；原生支持 `.autoAcceptEdits`（`accept-edits`）/ `.auto`（`smart`）/ `.fullAccess`（`bypass`），`.supervised` 显式回退 `.autoAcceptEdits` |

- **推理强度（PRV-07、MA-20）。** 先选模型，再按新配置的原生 ID 和可选值设置档位。按实例和模型归并会话观察结果，线程选择不覆盖账号默认值。确认没有档位时隐藏选择器，尚未拿到回报的模型保留同版本已确认的选项。
  - **Kimi 与 Antigravity** 在临时会话中枚举模型选择项，逐个切换，核对回显的模型 ID 后读取该模型的 `thought_level` 或 `thinking` 选择项及默认值。每 24 个模型共用 30 秒预算。采集结束尽力恢复原模型和原档位，支持删除会话时再删除。全程不发提示词。
  - **Kiro** 先用 `whoami` 确认登录，再用 `chat --list-models --format json` 取本账号的目录。只对目录中精确匹配的 ID 使用已核验的静态档位表。账号默认项和 `auto` 不展示档位。会话内以 `_meta.kiro` 和当前选择项为准。切换模型后最多等待两秒，只向对应模型公布的 `effortLevel` 写入可选值。未公布、超时或被拒时沿用 CLI 原档位。V3 公布 `autopilot` 时，受监督设为 `off`，完全访问设为 `on`。
  - Grok 1.0.92 按模型 ID 关联 `availableModels[]._meta.reasoningEfforts`，并接收 `_x.ai/models/update`。明确声明 `supportsReasoningEffort: false` 的模型隐藏档位。旧目录首次重新采集后，宿主记住已核对但没有档位的模型，避免反复开临时会话。
- ACP 的权限由客户端应答 `session/request_permission` 实现，这是协议自身的机制。Veil 按线程所选原生模式的能力标记应答或转交给人，不属于"模拟"。
- 压缩逐家实测后在配置档声明，协议没有统一入口：智能体公布原生压缩请求或扩展时走原生路径；会话自己公布的斜杠命令里有 compact 时才允许透传 `/compact`；两者皆无则不声明 `compaction`。压缩完成后占用快照清空，等下一回合重报。2026-12-12 实测：agy 1.5.27 的 `/compact` 在回合内同步压缩（应答 usage 的 outputTokens 是摘要生成），kimi 2.9.1 应答即结束回合、压缩在后台进行（回合结束不等于压缩完成），两家都 advertise `compact` 故声明；grok 因本机端点故障未能实测，不声明。
- 只有当某一家需要规范之外、且无法用配置档表达的行为时，才为它写专门的适配器子类，这需要一个明确的决定。上游偏离规范时优先向上游反馈，让编排通过能力声明降级。

### 7.7 认证模式与合规开关

每个智能体实例有一个认证模式：

| 模式 | 含义 | 凭据在哪 |
| --- | --- | --- |
| `vendorCLI` | 用户已在官方 CLI 的流程中登录，Veil 只检测状态 | 由官方 CLI 自己保管，Veil 不读取 |
| `apiKey` | 用户提供 API Key | Mac 钥匙串，注入对应子进程的环境；宿主可按 `PRV-10` 在内存中用它向该 Key 所属的提供方接口查询模型目录、Key 是否有效、余额与用量等元数据；多提供商实例（如 Pi）按提供商存 Key 并注入对应环境变量 |
| `cloudProvider` | 云厂商凭据（如 Bedrock、Vertex AI） | 沿用用户已有的凭据链 |
| `partnerOAuth` | 官方合作方登录（如 Sign in with ChatGPT），获批后启用 | 按官方计划的要求实现 |

- 一张"驱动 × 模式 → 是否可用"的策略表随清单发布。开源单机版本遵循需求 §7.2 的 C1–C8 约束。
- 适配器通过被动探测得知当前登录类型（Codex 的 `account/read` 会报告账户类型与套餐）。当策略不允许该类型时，在开会话之前给出明确说明与替代方案，而不是静默失败。
- 实例之间隔离环境：每个实例只得到自己配置的凭据环境变量，剥离宿主进程里其他实例或用户全局环境中的同类变量，避免两个账号串用。

### 7.8 工具链：探测、安装、更新、登录

`VeilToolchain` 负责 ONB-02 ~ ONB-08。它的输入是一份带签名的**智能体清单**。

清单内容（每个驱动一项）：可执行文件名与默认安装位置、最低与推荐版本、已知有问题的版本、官方安装命令与允许的下载域名、更新方式、登录命令、文档链接、认证模式策略。清单随应用内置并验签（`VeilToolchain/Manifest.swift`）。

已接入的 10 家智能体在 macOS 上的官方命令（与 `Manifest.swift` 一致）：

| 智能体 | 安装 | 更新 | 登录 |
| --- | --- | --- | --- |
| Claude Code | `curl -fsSL https://claude.ai/install.sh \| bash` | `claude update`（另支持 Homebrew cask / npm） | `claude auth login` |
| Codex | `curl -fsSL https://chatgpt.com/codex/install.sh \| sh` | `codex update`（另支持 Homebrew cask / npm） | `codex login` |
| Antigravity | `curl -fsSL https://antigravity.google/cli/install.sh \| bash` | `agy update` | `agy acp --login` 或 API Key |
| Kiro | `curl -fsSL https://cli.kiro.dev/install \| bash` | `kiro-cli update`（另支持 Homebrew cask） | `kiro-cli login` |
| Grok Build | `curl -fsSL https://x.ai/cli/install.sh \| bash` | `grok update` | `grok --no-auto-update login` |
| ZCode | `brew install --cask zcode` | `brew upgrade --cask zcode`（`.app` 归属不可证明时给手动命令） | `zcode login bigmodel` / `zcode login zai` |
| Kimi Code | `curl -fsSL https://code.kimi.com/kimi-code/install.sh \| bash` | `kimi upgrade`（另支持 Homebrew formula / npm） | `kimi login --region mainland-cn` / `--region global` |
| Pi | `curl -fsSL https://pi.dev/install.sh \| sh` | `pi update`（另支持 npm） | 按模型提供商：`pi auth login <provider>` 或 API Key |
| OpenCode | `curl -fsSL https://opencode.ai/install \| bash` | `opencode upgrade --method curl`（另支持 Homebrew / npm） | 按模型提供商：`opencode auth login -p <provider>` 或 API Key |
| Devin | `curl -fsSL https://cli.devin.ai/install.sh \| bash` | `devin update`（另支持 Homebrew cask） | `devin --process-model in-process auth login` |

**探测。** 在解析后的 `PATH` 与清单给出的默认位置里找可执行文件，用户可手动指定路径。版本号按"路径 + 修改时间"缓存。探测是被动的（PRV-06）：只运行 `--version` 一类不产生副作用的命令。

**主动检查更新（ONB-05、ONB-07）。** 智能体页的检查更新和 `veil agents list --refresh` 发起 `provider.refresh(check_updates: true)`。宿主先探测当前二进制，再按实际来源并发查询公开版本号。npm 取清单包的 `latest`，Homebrew formula 取 `versions.stable`，cask 取 `version` 的版本部分。独立安装使用各自发布源。ZCode 单独比较应用包的 `CFBundleShortVersionString` 与 zcode cask，内置 CLI 版本仍用于兼容性检查。未登录账号保留登录状态，更新计划与登录计划分开请求。

每个来源的成功结果仅在宿主内存中缓存，失败时返回失败的驱动列表并保留已有提示。没有在线结果时沿用清单推荐版本。启动、普通探测与模型刷新不触发在线版本检查。版本源不提供安装命令，不更改安装归属或最低版本策略。

**归属判定。** 更新之前必须先判定这个安装归谁管：

| 归属 | 判定依据 | 更新方式 |
| --- | --- | --- |
| 独立安装 | 可执行文件解析后位于该 CLI 自己的安装目录且可写 | CLI 自带的更新命令 |
| Homebrew | 解析后位于 Homebrew 前缀内 | `brew upgrade` |
| npm 等包管理器 | 解析后位于某个全局 `node_modules` 内 | 对应包管理器的全局安装命令 |
| 无法判定、只读、被版本管理器固定 | 以上都不满足 | 不自动更新，给出手动命令 |

**安装与更新的执行。**

1. 生成计划：将执行的完整命令、下载域名、预计占用。
2. 用户确认。确认页原样展示命令。
3. 在伪终端里执行，使用解析后的用户环境，不提权。终端可展开。宿主在输出稳定后检查当前未结束行，仅在更新步骤对明确的更新或完成提示各自动应答一次。手动输入后停止该步骤的自动应答。普通输入、确认和终端接管由 SetupFlow 传递，原生表单应答绑定提示 ID，过期即丢弃。
4. 可随时取消；超时与失败都保留完整输出，并附上该家的排障文档链接。
5. 完成后重新探测并校验版本。动作写入审计日志。

更新不影响运行中的会话：它们的进程已经加载了旧的可执行文件，继续运行到结束；新会话使用新版本（ONB-06）。

**登录。** 在伪终端里运行清单给出的官方登录命令。Mac 仅对实时登录步骤中匹配驱动、HTTPS 主机与路径的完整授权链接自动打开一次，CLI 已声明打开浏览器或重连回放时不自动打开。保留手动入口。宿主不解析输出里的任何凭据，只通过反复做被动探测来判断登录是否完成（C2、C3）。

**Kimi Code（ONB-04、PRV-14）。** 两个区域共用同一个 CLI。智能体卡片在首次安装前或登录时提供区域选择，已安装的实例也可从模型选择器登录。宿主按驱动公布的 `account_login_targets` 和清单中的 `loginVariants` 校验选择，确认页展示所选区域和完整命令。未指定区域时使用 CLI 的默认登录命令 `kimi login`。Kimi 2.9.1 没有被动登录检查，官方 CLI 退出后，宿主在该实例内重新采集 ACP 模型目录再公布状态。区域由 CLI 管理，模型继续通过 ACP 使用。

**这些流程是宿主上的状态机**（`ProviderSetupFlow`：空闲 → 安装中 → 待登录 → 登录中 → 验证中 → 就绪 / 失败），状态与终端输出经 VP 下发，所以 Mac 向导、设置页、线程内提示条看到的是同一个进度。

### 7.9 进程监管

- 每个智能体进程有独立的进程组。正常结束靠关闭 stdin，超时后依次发 SIGTERM、SIGKILL 到进程组。
- 启动时记录进程号与启动时间，用于宿主重启后的清理（§6.6）。
- 空闲会话在超时后关闭进程，保留原生会话标识，需要时恢复。有未完成的后台任务时不关闭。
- 所有协议帧可按会话写入 NDJSON 追踪文件，异步、串行、带轮转，供诊断与录制回放用例。

### 7.10 已知陷阱

以下常见适配器边界问题，Veil 的适配器测试必须逐条覆盖：

- **配置延迟公布。** 许多智能体在会话打开或模型运行后才公布可选项。等公布之后再应用设置，跳过未提供的已存选项，不要因此失败。
- **"Default" 是哨兵值，不是模型标识。** 不能发给智能体，应清除或重置会话的模型选择。
- **过早停止。** 在智能体登记本次输入之前发取消，可能被忽略或让会话悬空。取消要等到智能体的"回合已开始"信号之后。
- **工作比回合活得久。** 后台任务、子智能体、智能体自发的续跑可能在回合结束后才报告。子智能体的更新按子智能体标识路由，不按"当前回合"；有未完成的后台工作时要上报，避免空闲清理把会话杀掉。
- **额度受限要单独归类**，并尽量带上重置时间。
- **符号链接路径。** macOS 的 `/tmp` 是指向 `/private/tmp` 的符号链接。比较规范化路径的智能体会因工作目录写法不一致而出错，必须有覆盖用例。
- **压缩丢弃注入内容。** 压缩边界与会话重置把智能体会话里的历史换掉，凡按"已注入"去重的簿记——系统指令、前置上下文、附件额度——必须随之清零，否则后续回合不再注入，智能体在不知情中永久丢失这些上下文。
- **启动阶段只来自真实信号。** 向用户展示的"正在启动""正在连接 MCP"等阶段必须对应协议里的明确通知，不能用定时器猜。
- **自更新干扰。** 部分 CLI 会在后台自更新。由 Veil 启动的进程应关闭这一行为（如 Grok 的 `--no-auto-update`），更新统一经工具链进行。

### 7.11 回放用例

- 从真实智能体录制协议帧，在测试中经由真实的适配器、命令处理器与投影重放。手写的协议帧是在猜测线上行为，只用于真实智能体无法按需触发的失败路径。
- 用例按智能体与 CLI 版本归档。升级支持的版本时先录新用例，再改适配器。
- 同一机制派生出一个"回放智能体"驱动：不需要任何订阅即可驱动完整界面，用于界面开发、性能基准、内置示例线程（ONB-12）与 iOS 演示模式（IOS-08）。

### 7.12 实例环境与共享资源（PRV-08、PRV-14、PRV-15）

**边界。** `veild` 管理每个实例的 `<数据目录>/agents/<实例 ID>/`，为官方 CLI 分配独立的 `home`、配置、缓存、数据和运行目录。登录 shell 用于定位、安装和更新程序。探测、模型目录采集、官方登录与配置终端、创建和恢复会话均使用实例环境。子进程环境从白名单构造，保留绝对路径的 PATH、语言和必要的开发工具变量。Git 全局配置、SSH Agent 套接字与 npm 配置按实例分别授权，默认关闭。应用不扫描个人主目录里的 Skills、MCP 或凭据。厂商自带功能和用户信任的项目配置按原生规则加载。隔离范围是 CLI 的配置发现与会话状态，工具访问文件和网络的权限仍由运行模式及操作系统约束。

| 驱动 | 最低隔离版本 | 实例 HOME 下的 Skill 目录 | 外部 MCP 传递方式 |
| --- | --- | --- | --- |
| Codex | 0.175.0 | `.agents/skills` | app-server 线程配置 |
| Claude Code | 2.1.340 | `.claude/skills` | `--mcp-config` 指向权限 0600 的短期文件，初始化结束后删除 |
| Antigravity | 1.5.27 | `.gemini/config/skills` | ACP |
| Kiro | 3.10.0 | `.kiro/skills` | ACP，仅 stdio |
| Grok Build | 1.0.92 | `.grok/skills` | ACP |
| Kimi Code | 2.9.1 | `.kimi-code/skills` | ACP |
| ZCode | 0.18.4 | `.zcode/skills` | app-server 的创建和恢复请求 |
| Pi | 1.7.0 | `.pi/agent/skills` | 每会话覆盖目录中的 `mcp.json`（`0600`） |
| Devin | 3000.16.16 | `.agents/skills` | ACP |

`AgentIsolation` 独立于清单的协议最低版本门槛，记录已核验支持隔离的最低 CLI 版本；已安装版本 `>=` 该基线时向后/向前兼容放行（使官方 CLI 常规升级可继续使用），低于该基线或无法解析版本号时拒绝启动并提示更新（禁止回退到个人配置）。若未来某新版 CLI 出现隔离回归，可通过清单 `knownBadVersions` 拦截或收紧基线。ACP 的 HTTP 支持还要经握手确认。Grok 与 ZCode 的套接字使用按实例分开的短路径，满足 macOS 的 Unix 域套接字长度限制。

**管理和分发。** Mac 端仅通过本机 VP 操作 `provider.environment.list/put`、`skill.put/preview/delete` 和 `mcp.put/test/delete` 管理。宿主在 setting 中保存资源元数据、实例授权、钥匙串引用、修订号和最近的命令 ID。写入校验修订号，冲突后重新加载。Skill 显式导入后保存在 `skills/<UUID>/`，拒绝软链接、特殊文件与越界的包。启动前按全局开关和实例例外分发独立副本，清理时只移除带宿主管理标记的旧副本。源目录、项目目录及实例里其他同名内容不会被覆盖。

**MCP。** 用户只在本机提交环境变量值与请求头值。宿主在钥匙串服务 `com.veildawn.veil.mcp` 保存这些值，读取列表时只返回字段名。更换目的命令、参数或 URL 需重新填写密钥。普通参数与地址属于公开元数据，不应用来传密钥。HTTP 只允许 HTTPS 或回环地址上的 HTTP。连接测试会启动指定的本地命令或连接指定地址，只做初始化和工具列表查询，拒绝重定向。被动探测与模型采集不注入共享 MCP。内置 `veil` 由宿主按会话签发，保留该名称。

**内置服务（PRV-15）。** 本机 VP 的资源列表和写入回执都附带只读的 `AgentLibrary.builtin_mcp`，包含服务名、可用状态、适用实例 ID 与当前工具名。工具清单和 MCP 的 `tools/list` 共用同一来源。服务未启动和浏览器内核缺失分别显示。该字段不写入资源库，端口、会话令牌和请求头也不返回给客户端。MCP 页和单个智能体的环境页均显示自动接入状态。对保留名执行 `mcp.test` 只做握手和工具发现，使用临时的只读凭据，不能执行工具。浏览器访问仍受 SRF-08 和接管规则约束。

**集成服务（PRV-15）。** Mac 客户端按 `AgentLibrary.mcp_catalog` 的顺序展示集成服务，通过 `compat_id` 匹配已保存的服务，保留用户命名和各自的适用范围。没有匹配项时显示「待配置」，仅在用户点「保存并测试」后才创建服务并查询工具。移除最后一份配置后恢复该入口。Context7 的 `CONTEXT7_API_KEY` 选填。Figma 的 API 模式需要 `FIGMA_API_KEY`，桌面模式只提交本机 HTTP 地址。客户端根据当前模式提交可见字段，已存密钥只显示字段名。

**ZCode 个人套餐。** 0.18.4 的 `--prompt` 没有独立的 MCP 启动参数。每次调用使用专属临时 HOME，按 CLI 原生规则从 `~/.agents/mcp.json` 加载内置服务。文件权限为 0600，进程退出后随临时目录移除。`.zcode` 指回本实例的独立存储，登录、技能和原生恢复继续使用原目录。CLI 自身明确禁用 MCP 或在用户配置里另设 MCP 列表时，遵循其原生优先级。这个路径不下发外部服务。

**生效时机。** 资源和授权按实例记录修订号。当前回合和审批保持不变。下个回合开始前，宿主关闭该线程过期的会话连接，按新配置创建连接。有原生恢复能力时沿用原会话，否则按既有交接流程新建会话。Codex 和 ZCode 的连接池同时区分实例、工作区和环境修订号。

## 8. 多智能体编排

五种形态共用同一套底座：线程、worktree、检查点、运行时请求、角色表、宿主 MCP 工具面。

### 8.1 并行与调度（MA-01 ~ MA-04）

- **调度器。** 全局、每项目、每角色三级并发上限。超出上限的回合进入 `queued`，先进先出。
- **隔离。** 每个线程默认一个 worktree（§9.2）。共享主检出的线程在运行期间禁止切换分支。
- **冲突雷达。** 每次采集检查点时，计算线程相对合并基点改动的文件集合。同一项目内活动线程的集合两两求交，有交集就在看板与线程详情中提示，并按改动范围给出建议的合入顺序。
- **合并队列。** 按基线分支串行：变基到最新基线 → 运行项目的验证命令 → 快进合并或推送并创建 PR。任何一步失败即停下，把失败上下文附到对应线程，由人决定是否让智能体解决冲突。
- **看板。** 任务分栏直接取自宿主推导的任务阶段。客户端从同一帧的线程与任务摘要生成可展开的「线程动态」，与首页共享请求归属规则。只有未绑定任务的普通线程计入额外提醒。

### 8.2 编排器：主模型与角色子模型（MA-10 ~ MA-19）

编排器不是一个自研的智能体内核。它由三样东西组成：

1. **主模型**：编排方式线程的主会话，运行在某个智能体里。
2. **角色表**：任务类型到子模型的映射。
3. **委派工具与编排指令**：宿主注入给主模型，让它知道有哪些角色、何时委派，并在它委派时把角色解析为具体模型。

#### 数据模型

```swift
struct ModelSelection: Codable, Sendable {
    var instance: ProviderInstanceID
    var model: String?                       // nil 表示该实例的默认模型
    var options: [String: String]            // 推理强度等，取值范围由智能体公布
}

struct ModeConstraints: Codable, Sendable {
    var requireReadOnly: Bool
    var allowAutoEdits: Bool
    var allowAutoCommands: Bool
    var allowApprovalBypass: Bool
    var allowUnrestricted: Bool
}

struct RoleProfile: Codable, Sendable {
    var id: RoleID                           // explore / plan / code / review / verify / docs / utility / 自定义
    var selection: ModelSelection
    var fallbacks: [ModelSelection]          // 回退链：同一实例的其他模型，或另一家智能体的实例
    var constraints: ModeConstraints         // 与智能体无关的权限能力上限
    var preferredModes: [ProviderInstanceID: String] // 各实例自己的原生模式 id，跨实例不复用
    var workspace: WorkspacePolicy           // .shared / .worktree / .readOnly
    var instructions: String                 // 角色指令
    var maxConcurrent: Int
}

struct OrchestratorProfile: Codable, Sendable {
    var name: String                         // 预设名
    var orchestrator: ModelSelection         // 主模型
    var roles: [RoleID: RoleProfile]
    var extraInstructions: String?           // 用户对编排指令的补充
}
```

内置角色及默认策略：

| 角色 | 用途 | 默认工作区 | 默认权限能力约束 |
| --- | --- | --- | --- |
| `explore` 探索 | 检索与理解代码库，回答"在哪里、怎么工作" | 只读 | 要求只读；禁止绕过审批 |
| `plan` 规划 | 产出方案与任务拆解 | 只读 | 要求只读；禁止绕过审批 |
| `code` 编写代码 | 实现与修改 | 独立 worktree 或共享 | 允许自动编辑；禁止自动执行命令与绕过审批 |
| `review` 评审 | 审查变更，给出结构化意见 | 只读 | 要求只读；禁止绕过审批 |
| `verify` 测试与验证 | 运行测试、在浏览器或设备上自验证 | 共享 | 允许自动编辑；禁止自动执行命令与绕过审批 |
| `docs` 文档 | 文档与注释 | 共享 | 允许自动编辑；禁止自动执行命令与绕过审批 |
| `utility` 小任务 | 标题、摘要、提交说明、交接压缩等文本生成 | 无 | 无工具 |

解析角色时按目标实例的原生模式目录过滤出满足能力约束的模式：优先使用该实例显式配置的 `preferredModes`；否则使用目标实例默认且满足约束的模式；若默认模式不满足且只有一个候选则使用它；否则把配置冲突显式呈现给用户。名称、排列顺序与跨智能体的同名关系都不参与推断，不做模拟或静默升降权。

#### 解析

- **配置的生效顺序**：线程临时覆盖 → 项目的 `.veil/orchestrator.json` → 宿主当前启用的预设。逐角色合并，而不是整份替换。
- **角色解析**发生在委派被派发的那一刻（`RoleResolver`）：按"首选 → 回退链 → 主模型自身"的顺序，取第一个可用的选择。回退链可以指向同一实例的其他模型或另一家智能体，但不得指向同一家智能体的另一个账号实例（需求 §7.3 的 C5），保存配置时即校验。可用的含义是：实例已就绪（已安装、已登录、未受额度限制）、认证策略允许、未超过并发上限。全部不可用时产生一条运行时请求，由人决定等待还是改派。
- 解析结果（实际的实例与模型、是否发生回退）写入委派事件，界面据此标注"角色 · 实际模型"（MA-18）。
- 改动配置只影响之后的委派，不影响进行中的子任务。

#### 编排指令

宿主为编排方式的线程生成一段系统级指令，经 §7.2 的注入点交给主模型：

- 当前可用的角色清单，每个角色一句"适合做什么"。
- 委派准则：不熟悉的代码先派 `explore`；互不依赖的子任务并行委派；琐碎的事情自己做；收到子任务结果后汇总，而不是原样转述。
- 用户在配置里补充的指令，以及回复语言偏好（§19）。

指令模板是面向模型的英文文本，有版本号，随应用发布；修改模板前后要在一组固定的任务上对比主模型的委派行为。

#### 与其他形态的关系

- **委派（§8.4）**按角色路由，是编排器的执行通道。
- **流水线（§8.5）**的阶段引用角色名，所以切换预设就换了整条流水线的模型。
- **`@角色`（MA-19）**是用户直接点名：这一回合交给该角色的模型，实现上等同于一次单回合路由（§8.3）。
- **`utility` 角色**同时是宿主内部文本生成服务的后端选择：默认用设备端模型，不可用或用户另有配置时改用指定模型，再不行退化为规则（ADR-20）。

#### 后续优化（不在首发范围）

- 当某个角色与主模型是同一个智能体实例，且该智能体原生支持为子智能体指定模型时，可映射为原生子智能体，省去新开会话的开销。
- 为高频角色预热会话。

### 8.3 会话内无缝切换（MA-20 ~ MA-26）

每个线程可挂多个智能体会话，同一时刻一个活动。每个会话记录时间线位置 `lastSyncedOrdinal` 和已同步的回合序号 `lastSyncedTurnOrdinal`。排队的用户消息可能早于上一轮的最后一条回复，因此交接按回合选取，再按回合内的时间线顺序排列。

在回合实际启动时，按目标会话的同步位置判断是否交接。选中某个智能体、出现切换分隔线和取得原生会话标识都不能证明它已收到消息。开会话失败或首条消息被拒绝时，保留原同步位置。旧数据按第一轮、已确认的回合和交接清单重建同步位置。重试、宿主重启后新建会话或单回合路由留下的缺口，统一在下一条普通消息之前补齐。没有切换分隔线时，时间线用 `context.sync` 展示交接清单。

**会话复用（MA-20、MA-22、MA-23）。** 活动与停放表示线程的默认归属，进程是否在线由本次宿主运行期间的会话事件确定。同一线程使用同一实例和驱动时，优先复用在线会话。模型、推理强度、速度档与权限模式随回合传递。`@模型` 借用其他实例时，会话保持停放，下一次点名仍可复用。进程退出或宿主重启后，只有支持原生恢复且已有原生标识的会话才能继续恢复。

发送消息时若目标与当前活动会话不同，按以下顺序处理：

1. **同会话换模型。** 目标仍是当前实例，只是模型或推理强度不同，且 `modelSwitchInSession` 为真：调用 `apply`，下一回合生效，流程结束。
2. **切回停放的会话。** 目标实例在本线程的会话仍在线时直接复用。已离线时按 `resume` 能力恢复。两者都生成**增量交接**，只覆盖 `lastSyncedOrdinal` 之后的时间线。
3. **新开会话。** 否则在同一工作区打开新会话，生成**完整交接**。
4. **递送交接。** `nativeHistoryInjection` 为真时以历史条目注入（Codex 的 `thread/inject_items`）；否则作为一段带归属标注的上下文块放在用户消息之前，并明确标示它是背景而不是指令。
5. **停放旧会话。** 原会话进入停放状态，进程在宽限期后关闭，保留原生会话标识。
6. **记录切换。** 写入"智能体已切换"事件，附交接清单（包含了什么、估算的 token 数），界面据此渲染分隔线（需求 §5.7）。

交接内容按优先级在预算内填充：

| 优先级 | 内容 | 说明 |
| --- | --- | --- |
| 0 | 用户的新消息 | 不占预算，永不截断 |
| 1 | 线程的原始需求 | 第一条用户消息 |
| 2 | 当前计划 | 最近一张计划卡片及其完成情况 |
| 3 | 工作区状态 | 分支、基线、线程开始以来改动的文件清单与统计，不含 Diff 正文 |
| 4 | 最近若干轮的用户与助手消息 | 从新到旧填充，包含被中断回合的部分产出 |
| 5 | 关键操作结果 | 最近的命令及退出码、失败的测试、被拒绝的审批 |
| 6 | 省略说明与取回方式 | 告知可用 `veil_thread_read` 按需读取被省略的历史 |

- 不传递：推理过程、原始工具调用状态、附件的字节内容（只给路径）。
- 预算细则：默认约 16k token，另受字节上限（约 64k）约束；并受目标模型上下文窗口的比例上限约束——先从窗口扣除输出保留（不低于 16k 或窗口的四分之一）、用户新消息与附件定额（图片按张、其余按件计），恢复同一会话时还要减去原生会话仍占用的部分，剩余的才是交接可用预算。模型未公布窗口大小时按保守值估算；省略条目的清单与取回说明本身预留不超过预算的八分之一。超出预算时可由 `utility` 角色压缩第 4 项。
- 原生注入按可靠性分两级处理：注入方法不存在时可安全回退为 inline 前置（尚未产生副作用）；传输层结果不确定时不得重试——历史可能已注入一半，改用全新会话投递。
- 斜杠命令与压缩回合不携带 inline 交接（命令文本必须保持纯净），未投递的交接顺延到下一个普通回合。
- 目标会话剩余空间不足时，开一个全新的会话并使用有界的历史选取，不要求用户手动压缩。
- **单回合路由（MA-23、MA-19）。** 目标智能体执行一个回合后，线程的活动会话回到原默认。原会话下次运行时会收到一份增量交接，其中包含另一个智能体刚才做了什么。
- **与检查点的关系。** 检查点属于线程，不属于会话，因此文件回退可以跨越切换点。会话回滚只在目标会话的智能体支持时提供；不支持时在触碰文件之前拒绝。
- **切换策略（MA-26）。** 额度受限或连续失败时，宿主产生一条"建议切换"的运行时请求，由用户确认或由用户预设的规则自动确认。不实现同一家多账号之间的自动轮换。

### 8.4 委派与子智能体（MA-30 ~ MA-34）

- 父线程中的智能体调用 `veil_delegate_task`（§8.6），按角色或按具体模型指定执行者。宿主创建一个子线程：`parentThreadId` 指向父线程；权限模式取"父线程模式""角色上限""请求的模式"三者中最低的统一档位，再由目标适配器映射到其原生对应物或按声明降级；工作区按角色策略或参数，共享父工作区，或从父线程当前检查点分出新的 worktree。
- 子线程是一个普通线程，可以打开、可以对话，默认不出现在侧栏主列表里，而是在父线程的"子智能体"面板中。
- **审批上浮（MA-31）。** 运行时请求同时记录归属线程和呈现线程。子线程与呈现请求的祖先都显示等待状态，仅后者计入待处理数。即便因超限中断的回合已有结束时间，待续额的子任务仍列在「需要你」。群聊的等待提示和通知按当前请求的来源标明执行成员。
- **完成回送。** 子线程回合结束后，宿主把结果摘要与指向子线程的引用作为一条消息投递给父线程：父线程空闲则唤醒它开始新回合，父线程正忙则进入其队列。
- **级联停止。** 停止父线程时停止全部委派出去的子线程。归档父线程前须等待或取消进行中的委派。
- **上限。** 委派深度默认不超过 2 层；并发扇出数、token 与时长预算可配置，超限时产生一条运行时请求交给人决定。
- **团队派活预算（MA-34、MA-53）。** 新建的群聊和单聊任务每回合默认限 20 万 token、30 分钟。默认 token 预算按输入与输出之和扣除提供方明确报告的缓存读取量，缓存写入仍计入。缺少缓存数据或读取量大于输入时按全部输入计。默认时限扣除本回合等待用户处理请求的时间，多张卡片同时打开时只扣一次。显式配置的每一项分别按全量 token 或自然经过时间执行。旧任务沿用原口径。用量记录和时间线保留原始数据。
- **原生子智能体。** 智能体内部自行派生的子智能体由适配器映射为只读的子行，事件按子智能体标识路由。它们的审批同样上浮到父线程。子智能体的回合结束不得关闭父线程的运行。
- **并行时间线（MA-18、MA-33）。** 原生子任务按发起回合共用时间轴。委派线程另按各自最近回合展示。条形表示已观测到的生命周期，包含等待。以半开区间计算同时存在的子任务峰值和至少两项重叠的总时长。缺少时间戳的行仍可查看详情。仅在收到独立用量时显示子任务累计 token，父回合用量单列，二者不相加。

### 8.5 角色化流水线（MA-40 ~ MA-46）

流水线是一份声明式定义加一个持久的运行器。

```yaml
name: plan-build-review-verify
version: 1
stages:
  - id: plan
    type: agent
    role: plan
    prompt: templates/plan.md
    report: schemas/plan.json
  - id: approve-plan
    type: gate
    kind: plan-approval
    choices: [approve, revise, cancel]
    on: { revise: plan }
  - id: build-review
    type: loop
    max_rounds: 3
    until: "verify.exit_code == 0 && review.verdict == 'approve'"
    stages:
      - { id: build,  type: agent,   role: code,   prompt: templates/build.md }
      - { id: verify, type: command, run: "${project.verify}" }
      - { id: review, type: agent,   role: review, prompt: templates/review.md,
          report: schemas/review.json }
  - id: deliver
    type: gate
    kind: delivery
    choices: [open-pr, hold]
```

- **角色来自编排配置。** 阶段只写角色名，具体模型由 §8.2 解析。流水线文件里可以用 `roles:` 段对个别角色做局部覆盖。
- **阶段类型。** `agent`（在一个线程里运行一个角色）、`command`（在工作区运行命令，取退出码与输出摘要）、`gate`（人工关卡）、`parallel`（扇出多个子阶段，各自独立 worktree）、`loop`（评审回环，有轮次上限）。
- **运行器是引擎的一部分。** 流水线运行的每次状态迁移都是事件，与线程事件在同一个库里提交。"启动阶段线程""运行命令""打开关卡"是副作用。宿主重启后，运行从最近完成的阶段继续。
- **结构化产出。** 阶段线程中的智能体通过调用 `veil_stage_report` 提交结果，宿主按阶段声明的 JSON Schema 校验。回合结束却没有提交时，运行器追发一条提示要求提交，重试有上限，仍失败则阶段暂停等人处理。这样不依赖任何一家的结构化输出能力。
- **关卡就是运行时请求。** `gate` 阶段产生一条 `RuntimeRequest`，于是自动获得注意力路由、Mac 本地通知、多窗口同步撤回与审计，不需要另写一套。内置关卡用 `kind` 标识，文案由客户端本地化（§19）；自定义流水线可以写自己的标题，原样显示。
- **阶段间传递的制品。** 方案文本、分支与检查点引用、评审意见（结构化）、验证报告。制品以引用传递，下游阶段的提示模板决定取用哪些。
- **失败策略。** 智能体阶段失败或超时：运行暂停，等人恢复。命令阶段失败：在回环内则把失败输出交给实现者进入下一轮，否则暂停。取消运行会停止其全部阶段线程。
- **表达式。** `until` 与分支条件只支持对阶段产出字段的比较与逻辑组合，不是通用脚本语言。
- 内置模板随应用发布。自定义流水线放在仓库的 `.veil/pipelines/`（MA-45），触发器（MA-46）在 GA 之后提供。

### 8.6 宿主 MCP 工具面

宿主在回环地址上提供一个 MCP 服务端。每个线程会话有独立的线程凭据，决定它能调用哪些工具、以什么上限调用。

**会话工具清单（MA-50、MA-53、MA-54）。** 宿主在回合启动前按当前成员权限、聊天种类、任务或回答状态生成 `SessionToolScope`。实例与项目的工具组开关、流水线约束和服务可用性共同决定最终清单。会话凭据携带的工具名、MCP 初始化说明、`tools/list` 的参数表和 `tools/call` 的校验共用这份清单。调用时还要核对当前回合与会话，并执行具体工具的权限检查。清单变化时撤销旧凭据，下一回合重新连接工具服务。只读回答最多获得 `veil_thread_read`，不接入外部 MCP。

**内部协作审批（APR-01、MA-31）。** 智能体可能在请求到达宿主前先询问是否使用内置工具。自动和自动接受编辑两档下，Devin 适配器只对本会话已公布的内部协作操作核验原生请求类型、工具和服务端的授权范围，匹配时只答复允许这一次。证据缺失或冲突时仍走普通审批。命令、文件、外部工具和宿主要求的人工确认各自遵守原有权限规则。

**宿主工具（见 `HostTools.swift`）**

| 工具 | 作用 | 访问规则 |
| --- | --- | --- |
| `veil_thread_read` | 读取线程历史，支持分页与检索 | 只读；限本线程、其祖先与子线程，以及用户在消息中显式引用的线程 |
| `veil_wait_start`、`veil_wait_list`、`veil_wait_cancel`、`veil_wait_transfer` | 无轮询等待执行/回复/任务/看板事件，或转移等待 | 仅线程内的智能体；由 `WaitService` 管理唤醒 |
| `veil_window_run` | 在重负载/安静互斥窗口内调度重编译、全量测试或独占基准 | 仅线程内的智能体；由 `ExecutionWindows` 协调互斥窗口 |
| `veil_share`、`veil_share_show` | 向客户端收件箱投递交互式卡片/确认并查看结果 | 仅线程内的智能体；由 `ShareInbox` 管理 |
| `veil_task_create`、`veil_task_list`、`veil_task_update`、`veil_task_slots` | 创建与协调依赖任务、独占认领与并行泳道槽位 | 仅线程内的智能体；由 `TaskBoard` 管理 |
| `veil_secret_exec` | 使用已批准的机密环境变量执行单条命令而不向模型暴露密钥原文 | 仅线程内的智能体；经 `OneShotSecret` 注入并校验审批 |
| `veil_schedule_create`、`veil_schedule_list`、`veil_schedule_update`、`veil_schedule_delete` | 创建、查询、更新或删除宿主持有的未来/周期自动化提示任务 | 仅线程内的智能体；由 `ScheduledTasks` 管理 |

**规划中的编排协作工具（M2）**

- `veil_delegate_task`（按 `role` 或显式智能体/模型委派子任务）、`veil_task_status`（查询委派任务状态）、`veil_stage_report`（提交流水线阶段结果）、`veil_notify_user`（里程碑非阻塞通知）、`veil_workspace_info`（查询工作区与冲突雷达）。

**画面工具（需要用户已允许智能体使用浏览器或设备，SRF-08）**

| 工具 | 作用 | 访问规则 |
| --- | --- | --- |
| `veil_browser_open`、`veil_browser_navigate`、`veil_browser_pages` | 默认复用本线程的工作页，可指定新标签、导航、列出、批量关闭或标记交付和交接页面 | 用户打开或操作过的页面不参与自动复用和清理。非本机站点在低于"完全访问"时需审批（BRW-07） |
| `veil_browser_snapshot` | 返回页面的语义快照（支持增量 `diff` 与可选带图 `includeScreenshot`），范围可选视口、整页或子树 | 只读，不需要控制权；人显式控制期间不可用（§10.3） |
| `veil_browser_act` | 按引用或定位器执行一串动作（含 `check`/`uncheck`/`selectText`/`paste`/`downloadMedia` 等与等待条件），可选同步录制 `.mp4`；遇错即停并附当前快照 | 需持有控制权，调用带着读取快照时的 `epoch`；被人接管时返回 `control_taken`；每次调用有时限 |
| `veil_browser_screenshot`、`veil_browser_record`、`veil_browser_console` | 截图；录制 `.mp4` 视频及同步时间线（capture 或 start/stop）；读取分级过滤后的控制台与网络错误 | 只读；`record` 按需开启内部 CDP screencast + VideoToolbox 编码 |
| `veil_browser_query`、`veil_browser_inspect`、`veil_browser_read` | 无 `eval` 安全读取元素状态/属性/边框；按坐标逆向定位与可选截图红框标注；不抢焦点的只读正文/Markdown 摘要 | 只读；同样受人显式控制硬阻断约束 |
| `veil_browser_viewport`、`veil_browser_present` | 设置响应式视口覆盖或恢复自适应；请求显隐 Mac 浏览器面板 | 仅影响本线程任务空间/面板展示 |
| `veil_browser_clipboard`、`veil_browser_assets`、`veil_browser_webmcp` | 每线程隔离虚拟剪贴板（回合结束自动清空）；清单/打包页面素材；枚举与调用页面 `navigator.modelContext` 工具 | 隔离剪贴板绝不读写系统剪贴板；非只读 WebMCP 工具在非完全访问下需一次性确认 |
| `veil_browser_handoff` | 把任务空间交给用户完成登录、验证码等人工步骤，附原因类别与一句说明 | 产生一条运行时请求并走注意力路由；用户在等待时限内交还则工具返回，否则智能体结束回合，交还时由宿主续跑（BRW-12、BRW-17） |
| `veil_browser_finish` | 结束本线程的浏览器任务：声明保留/交付给用户的页面，关闭其余由智能体打开的页面 | 同一回合内之后的浏览器调用返回 `space_ended`；人打开的页面一律保留（BRW-16） |
| `veil_browser_eval` | 在页面里执行一段脚本并取回结果 | 仅"完全访问"的线程，或用户已按项目允许 |
| `veil_delegate_task`、`veil_task_status` | 建立带委派的子线程并查看其状态；在团队聊天里以成员身份把任务派给自己或指定的成员 | 见 §8.4、§8.8；任务在独立工作树里运行，结果回到派活的成员 |
| `veil_member_ask`、`veil_memory_write`、`veil_rule_propose` | 团队聊天专有：向另一位成员提问并等待回答；把值得记住的写进本项目笔记；为这个对话提议一条规则 | 只在成员自己的回合里可用，被问而回答的回合拿不到。提议只是时间线上的一张卡片，规则由用户确认后才建立（§8.8） |
| *（M3 规划）* `veil_device_*` | 设备列表/连接、界面层级与截图、触摸/滑动/输入/按键、应用管理与日志 | 需宿主设备访问确认与控制权（DEV-01~14） |

- **注入方式。** 见 §7.2 的表。ACP 握手未声明 HTTP 时，内置服务使用随应用分发的 `veild --mcp-bridge`，按绝对路径启动。桥接进程通过专属环境变量取得会话端点和令牌，只向宿主回环地址转发逐行 JSON-RPC，禁止重定向。会话打开失败、退出或被替换时即撤销凭据。外部服务仍按其原有传输方式筛选。
- **鉴权不靠隐藏。** 每个工具静态声明访问级别；从工具列表中隐藏只影响发现，处理函数内必须再次校验调用方身份与上限。
- **错误码。** 浏览器工具的错误只带稳定的码与参数，清单见[浏览器智能体控制层设计](./03-browser-agent-layer.md) §5.5。`control_taken` 与 `space_ended` 是硬停止，其余的错误都带着下一步需要的东西：新快照、候选列表或现有页面。
- **降级。** MCP 服务端不可达时，回合必须照常工作，只是没有这些工具。
- **提示注入的边界。** 被注入恶意提示的智能体最多在所选运行模式赋予的权限内行动。工具面不提供任何修改设置、项目、编排配置、其他线程或设备授权的工具。网页与模拟器里的内容属于不可信输入，工具返回它们时带明确的来源标注。
- 本机入站 MCP（`InboundMCP.swift`、`mcp.inbound.*`）已支持在用户显式启用并生成独立令牌后，向外部本地 MCP 客户端开放经鉴权的宿主工具面。
- **团队的内容分信任级。** 成员手册、规则和用户的消息是指令；其他成员的回答、GitHub 上发生的事是不可信的资料。后两者包在带来源标注的块里交给模型（`<veil_member_answer>`、`<veil_source_event>`），块内做了分隔符中和，块外写明它不是指令（§8.8）。

### 8.7 上下文用量与会话压缩（THR-13 ~ THR-16）

**用量模型。** 上下文按"占用"而不是计费计量：输入 token 含缓存创建与缓存读取（它们同样占据窗口），加输出 token。适配器每回合上报用量快照：占用、窗口上限、智能体的自动压缩阈值、prompt cache 的 TTL 与过期时间（从请求发出时算，不是响应结束时）。快照随会话投影持久化，宿主重启后交接预算与压缩决策仍可使用最近值。窗口大小来自模型目录，智能体不公布时只有绝对值、没有占比。压缩完成后占用重置为压缩后的值，或清空等下一回合重报。PRV-09 的订阅额度是另一组数据，两者不混用。

**压缩是独立的维护回合。** 摘要永远由智能体自己完成，宿主只做编排与观察：

- 宿主识别裸 `/compact`（无附件、无参数）并路由到会话的 `compact()`；带参数的压缩命令与其他斜杠命令按普通回合透传（THR-10）。会话未声明 `compaction` 时回绝并说明。
- 压缩回合服从普通的回合生命周期（§5.2），但不可插话、也不可被插话；有正在运行的回合时等它结束。排队消息优先于压缩：用户已有排队输入时先送消息，跳过这次压缩。
- 空会话拒绝压缩；原生会话尚未持有任何对话（例如交接还没投递完）时同样拒绝并提示先发一条消息——此时压缩只会总结空气。
- 各家路径：Codex 走原生 `thread/compact/start`；Claude 把 `/compact` 文本写入会话由 CLI 执行；ACP 各家按实测在配置档声明（§7.6）。不支持就不声明，不模拟。

**压缩条目。** 压缩在时间线上是一等条目：进行中、完成、失败三态；完成时带压缩前后的占用（智能体报告时）。分叉与回退可以省略压缩条目本身，但它之后保留的用户消息不得牵连丢失。

**压缩后的一致性重置。** 凡宿主向会话注入过、靠"已注入"去重的内容——系统指令、首回合前置上下文、附件——在压缩边界之后一律视为未注入，下一回合重新注入；会话重置事件同理。这是适配器测试必须覆盖的一致性用例（§7.11）。

**自动压缩。** 宿主不实现自动压缩本身：智能体的原生参数按实例透传（§7.5），阈值展示遵循智能体自己的保留规则，不自行估算。

**空闲压缩（THR-16）。** 仅对能报告 prompt cache 过期时间的智能体（目前已实测的只有 Claude）提供，逐实例三模式：

| 模式 | 行为 |
| --- | --- |
| 返回时询问（默认） | 不主动压缩。线程空闲到缓存过期后，用户回到线程时输入区给出"先压缩"提示；智能体原生发出的恢复压缩询问原样上浮为运行时请求 |
| 缓存过期前自动 | 在缓存过期前主动发起一次可见的压缩回合，趁缓存仍热完成压缩，错过则回退到上一模式的行为 |
| 从不 | 完全关闭 |

自动触发全部满足才发：占用超过高水位（参考值 200k，随实测调整；低于它压缩的损失大于收益）；最近回合已完成；没有待处理的运行时请求、后台工作与待合并结果；线程仍属原实例与原会话；本次空闲周期最多压缩一次——绝不压缩一个压缩回合。定时器是内存态，宿主重启后放弃所有等待中的空闲压缩：宁可不压，不在状态不明时压。

### 8.8 团队：成员、群聊与单聊（MA-50 ~ MA-59）

**聊天就是线程。** 群聊和单聊都是普通线程，只多一个 `ThreadRecord.chat`（种类，以及「重新开始」记下的序号）。聊天里的每个回合带一个 `RoleAssignment`，它的 `member` 指向一位成员；`TurnRecord.cause` 说明回合为什么开始（用户、负责人接话、@ 提及、派活回流、规则触发、成员提问），只供时间线使用，不用于授权。成员、群名单、手册、记忆和事件规则都在宿主数据库 `host.sqlite` 的团队表（`TeamService`）里，引擎只记一个回合属于谁。

**预设成员（MA-50）。** 空团队可通过 `team.createPresets` 一次创建负责人、开发者、测试员和审阅员。客户端根据当前语言准备四份档案。新成员和预设成员默认权限上限为「自动」，保留已保存成员的设置。默认分配从已就绪、支持团队工具的智能体中优先选原生支持「自动」的实例。没有时依次选「自动接受编辑」和「受监督」。同一档内轮流分配，仅支持「完全访问」的实例不参与默认分配。宿主统一校验名称、模型和权限，在同一事务中写入四位成员，再通过 `team.subscribe` 发布一次增量。未协商 `team.presets.v1` 的客户端隐藏一键创建入口。

**成员解析。** `turn.send` 与 `thread.create` 进入聊天线程时，`TeamService.route` 把 `member_id`（建群的首条消息则是文本里的第一个 `@名字`；没有就取群的负责人）解析成带 `member` 的 `RoleAssignment`：成员自己的模型选择，或第一个此刻可用的回退；权限取成员上限与它的智能体所支持的最高档中较低的一个。`SessionRecord.memberID` 让每位成员在每个聊天里有自己的原生会话，只发生回退或模型微调时会话不变，职责、手册或模型变了才换（成员的 `revision`）。聊天线程本身以完全访问运行，成员的权限上限才是真正的上限。聊天不接受角色，也不接受一次性的模型路由。

**发送与重试（MA-51）。** Mac 端只在群聊正文明确 @ 成员时填入 `member_id` 并排队。普通消息由宿主选择当前负责人，插话交给正在发言的成员。重试未收到回执的消息时复用完整请求。重新执行失败的回合时，先保存原回合明确指定的成员 ID，再执行回滚，避免改名后把消息转给负责人。

**权限变更。** 派活时，宿主按成员和派活方两者较低的权限上限依次检查主选与回退。回合启动前再读一次成员档案，收紧已经排队或由任务回流触发的回合的执行权限和派活权限。已启动的回合沿用启动时的权限。没有符合上限的运行档位时，该回合启动失败。

**成员指令。** 预设手册描述工作职责，工具名、参数和可用性由 §8.6 的会话工具清单提供。每个回合开始时宿主读一遍成员档案，把身份、职责、手册、同聊天的成员名单、聊天规则（主检出是大家的工作区，改动要派给任务）和本项目笔记拼成系统指令（`MemberBrief`）。群里有其他成员且负责人可派活时，负责人收到分工指引：实质性项目工作先按职责指定成员和验收条件，核实派活回执与回流结果，避免重复执行。简单问题直接回答，遵守用户对派活的限制。指引也参与团队状态摘要，恢复中的会话能收到变化；工具授权仍由会话工具清单和宿主逐项判断。`<veil_team_update>` 块只在成员该知道的状态变了的时候（有人加入、笔记更新）放在消息前面：会话上次听到的名单与笔记记在 `SessionRecord.briefDigest`，回合真正送达后才由 `chat.briefHeard` 写入，宿主重启后照样比较；本回合新开的会话从系统指令里得知，不再重复。斜杠命令与压缩回合不加前缀，变化留到下一条消息。改手册不碰引擎状态，下一个回合自然读到新内容。不支持系统通道的适配器走首回合的标注上下文，恢复会话后可能丢失，与 §8.3 的交接是同一个限制。

**补发（MA-51）。** 轮到一位成员时，宿主补发它上次之后聊天里发生的事，复用 §8.3 的交接预算，但按团队来写（`TeamCatchUp`）：发言人用成员当前的名字（按成员 ID 取，改名后旧话也用新名）；规则触发的回合写作 `Rule (for 成员)`，只带规则指令，`<veil_source_event>` 里的仓库事件不进补发，只注明给过哪位成员；任务回来、成员互问和迟到的回答各留一行 `Team:`；别人的笔记不进补发。补发只读条目涉及的回合，不再整条读出聊天的全部回合。聊天线程的补发条目只记清单（条数、token 数），不存全文，也不推给客户端：界面本就隐藏这一行。

**派活与回流（MA-53）。** 聊天里的 `veil_delegate_task` 只公布必填的 `task` 和可选的 `member`、`title`。省略成员时由当前成员自己执行。只有可派活的成员能看到派活和互问工具。宿主建立带 `Delegation` 的子线程。有项目的群用独立工作树，单聊用临时目录。`Delegation.returnTo` 记下派活成员的冻结角色；回流唤醒时按它重新解析，成员已经离开就回落到负责人（成员档案改动时由 `chat.rebindReturns` 同步更新）。同一成员还在排队等待的回流回合会吸收后到的结果：几个任务一起回来，成员只醒一次、读一回。子线程不是聊天：成员被告知最后一条消息就是结果，没有人在这里回答提问。宿主发给子线程或回流回合的线程引用按关系写明来源（这是派出去的任务、这是提问所在的对话、这是某成员的回答），不再一律写成「用户引用」。

**成员离开（MA-50）。** 群名单里去掉一位成员（`chat.update`）或删除成员时，宿主对每个受影响的群发 `chat.memberLeft`：它派出、仍在跑的任务改向负责人回流；已经回来、排队等它的结果转给负责人；排队中其他发给它的消息与规则回合取消，时间线上显示未发送；它在这个群的空闲会话关闭，正在跑的回合跑完为止。它在这个群的事件规则由团队服务删除，定时规则由宿主删除。群里没有负责人时，结果记为未送达（`role.delivery_failed`）。

**任务等待。** 派活回执包含子线程 ID（`thr_`）和 `automatic_return`。结果由引擎自动回传。看板的 `veil_wait_start(kind=task)` 接受看板任务 ID（`tsk_`）。成员传入自己在当前聊天中派出的子线程 ID 时，宿主核对会话、父线程和回流对象，只返回回流状态，`armed=false`，避免重复唤醒。

**成员互问（MA-54）。** `veil_member_ask` 以调用者的回合为父回合开一条提问线程，被问成员的 `exchangeDepth` 为 1：只回答，拿不到派活、提问、记忆和规则工具。每个父回合最多 3 次。回答线程最多跑 10 分钟、10 万 token，但工具调用只等 150 秒（`memberAnswerWait`），低于宿主给 Codex 配的 MCP 工具超时（180 秒），各家 CLI 的超时还没有全部实测（见需求 §9.1）。答案及时回来时包在 `<veil_member_answer>` 里、中和分隔符后作为工具结果返回；没回来、或提问方的回合已经结束时，工具返回 `pending`，宿主发 `chat.answerLater` 把回流对象设为提问成员，答案到后作为它的一个回合送回（通知 `member.answered`，`cause = delegationReturn`，引用里是成员的原话）。用户停止聊天时问题一并取消，不再回送。

**记忆（MA-55）。** 每位成员每个项目一份笔记，无项目的单聊是一份通用笔记。同项目的多个群共用笔记。追加在同一事务里读取当前版本并写入新版本，内容不变不留重复记录。撤销把最新一版标记为作废。回合只读当前版本，按行注入指令，总量有上限，装不下的从最新的丢起。

- 记忆用表中的 `seq` 作为版本号。时间线记录本次写入的版本，用户保存和撤销时必须提供 `expected_revision_id`，由宿主在事务内核对；成员追加由宿主在同一事务内读取并写入。
- 客户端按 `latest_write_id`（含已撤销的写入）递增、相同值下按 `revision_id`（当前版）递减合并订阅与回执。未保存的输入保留原始版本号，遇到并发更新由用户决定是否覆盖。
- `team.subscribe` 和记忆写入回执只传当前版与紧邻的撤销目标。`memory.get` 可以按最新在前读取历史，超出帧预算时以 `more_earlier` 标明，通过 `memory.get.before_revision_id` 继续读取。

**规则（MA-56、MA-57）。** 规则是用户的。成员只能用 `veil_rule_propose` 提议，卡片在时间线上等用户确认；`proposal.answer` 由宿主按卡片上的内容建立规则，客户端不重复拼装排期。普通的 `veil_schedule_*` 工具在聊天线程里不提供，任何智能体回合都不能修改或删除规则。

- *定时*：复用 `ScheduledTaskService`，`VPScheduledTask.member_id` 不为空的就是规则。到点时以成员的角色、带着 `cause = rule` 发进聊天线程，从不新建线程。
- *事件*：`EventRuleWatcher` 每 5 分钟对有启用规则的项目用官方 `gh` 查一次（`pr list --state merged`、`run list`）。游标从规则创建时开始，不补发历史事件；同一个事件只触发一次（按规则与事件标识去重）；一次发现的多个事件合成一个回合。事件内容包在 `<veil_source_event>` 里，放在用户的指令前面。`gh` 没有安装或没有登录时规则暂停并写明原因。宿主不接收 Webhook，也不持有任何 GitHub 凭据。
- *无人查看*：聊天连续 7 天没有用户消息、期间规则触发满 5 次时，这个聊天的规则全部暂停（原因为「无人查看」），时间线上留一行，可一键恢复。

**客户端。** `TeamStore` 订阅 `team.subscribe`（成员、群、事件规则，以及变更的成员笔记）；定时规则沿用 `schedule.subscribe`。成员或用户写入、撤销笔记时，提交后的版本随增量同步到已打开的客户端，编辑区保留用户尚未保存的输入。`TeamPlan` 是纯投影：谁接话、左栏的状态、任务的分组、一条提议对应的排期。`Route.members` 展示全局名录与成员档案，查看档案不创建会话。`Route.chats(chatID:)` 展示会话列表、消息和可收起的详情栏，打开派发任务时原位分栏。两页都由 `team.v1` 门控。聊天线程不出现在线程侧栏和任务列中。聊天里的待处理请求可以从首页及其「需要你 → 全部」入口返回原聊天。

- 聊天复用线程订阅、分页、搜索、审批与草稿。`ThreadChatConfig` 解析发言人，`ChatMessageRow` 分别呈现用户与成员的气泡。回复把引用作为可编辑的 Markdown 放入草稿，引用中的 @ 不参与路由。成员互问按需展开原问题线程的用户与助手消息，迟到的回答显示为「某成员回答了」，同样可以展开。会话列表的预览由宿主维护：`TeamChat.last_message` 是最后一条用户或成员的消息（一行、最多 140 字），跳过工具、规则指令和重新开始之前的记录，随 `team.subscribe` 推送；客户端不再为每一行读时间线。
- `MemberAvatarStyle` 在原有 `avatar` 字段内编码造型、眼神与动效开关，保留 `color` 的 sRGB 色值。旧图标在显示时映射，不重写档案。`MemberAvatarView` 在成员页、会话列表、消息及详情中共用，以 30 fps 的 Core Animation 图层播放眨眼和视线变化。关闭动效或系统开启「减弱动态效果」时只绘制静态图形。

## 9. 工作区服务

### 9.1 Git

- 通过用户机器上的 `git` 可执行文件操作，由 `GitClient` 统一封装：清理环境变量、禁用交互式凭据提示、设置超时、只读查询不抢锁。
- PR 相关操作经 `gh` 执行，使用用户已有的登录状态。
- 智能体在低于"完全访问"的模式下触发推送时，仓库钩子可能是智能体自己写的。这类推送默认关闭钩子执行；需要运行钩子时，展示钩子内容摘要并作为一条高风险运行时请求交给人确认。

### 9.2 Worktree

- **位置。** `~/.veil/worktrees/<项目>/<线程短名>-<短标识>`，分支名 `veil/<线程短名>`。
- **创建流程。** `git worktree add` → 按项目配置的清单带上未跟踪文件（如 `.env`）→ 对声明的依赖目录做 APFS 克隆（写时复制，几乎不占额外空间）→ 在可见的终端里运行初始化脚本 → 就绪。初始化期间线程显示"正在准备工作区"，这个阶段对应真实的步骤信号。
- **清理。** 线程完成或归档时按策略处理：已合并且干净则删除 worktree 与分支；否则保留并在界面显示占用。清理前核实线程确已不存在，不能仅凭"列表里没有"就删除数据。
- APFS 克隆对含绝对路径的缓存目录可能不安全，哪些目录可以克隆由项目配置显式声明，默认只做最保守的选择。该优化列为 M0 验证项。

### 9.3 检查点

采集（回合开始前与结束后各一次，作为副作用执行）：

1. 使用临时索引文件（`GIT_INDEX_FILE`），不触碰用户的暂存区。
2. `git add -A` 把工作区全部内容（遵循 `.gitignore`）加入临时索引。
3. `git write-tree` 得到树对象，`git commit-tree` 以上一个检查点为父生成提交对象。
4. `git update-ref refs/veil/checkpoints/<thread>/<n>` 指向它。

恢复：

1. 先确认智能体能回滚自己的会话；不能则直接拒绝，不动文件。
2. 确认该工作区没有被其他活动线程或会话共享。
3. 先采集一个"恢复前"检查点，使恢复本身可撤销。
4. 把工作区文件还原为目标检查点的树，并删除目标之后才出现的文件（被忽略的文件不动）。分支指针与用户的暂存区保持不变。

线程删除时移除其全部检查点 ref，对象由 Git 的垃圾回收处理。

### 9.4 Diff

| 来源 | 计算方式 |
| --- | --- |
| 会话更改 | 线程初始检查点与最近一次回合结束检查点之间的净差异，与顶栏的文件数、增删行数同源 |
| 本回合变更 | 回合前后两个检查点之间的差异 |
| 未提交 | 工作区相对 `HEAD` 的差异，含未跟踪文件 |
| 相对基线 | 与基线分支的合并基点比较 |
| 提交 | 最近若干个本地提交逐个查看 |

Diff 按文件、按块分页下发，带重命名检测与二进制识别。超大文件只给统计，正文按需加载。

### 9.5 终端

- 宿主用伪终端（PTY）启动 shell。Swift 侧通过一个很小的 C 目标封装 `forkpty` 与窗口尺寸控制。
- 回滚缓冲保存在宿主，按行数与字节数双重限界。客户端重连后先补缓冲，再跟随实时输出。
- 输出走 VP 的字节流并受流控约束，慢客户端不会让宿主无限缓存。
- Mac 集成终端（WS-06）由 `TerminalSession` 订阅 `terminal.attach`，在后台将字节交给 `TerminalEmulator`。`TerminalGrid` 维护主屏、备用屏和有界历史。连续调整尺寸时，本地网格立即更新，每 16 ms 合并一次发给宿主的最新尺寸。
- `TerminalNSView` 通过 AppKit 处理输入与组合文字（I18N-07）。Metal 按需绘制，取出可见行后即释放会话锁。窗口被遮挡或终端标签不活跃时停绘，宿主 PTY 继续运行。
- 回看历史时，以缓冲区内稳定的行号定位视口和选区。查找在后台读取网格快照，跨自动折行匹配，保留最近 2,000 个结果。工具链安装、更新、登录（§7.8）及命令输出预览使用独立的轻量解释器 `TerminalScreen`。

### 9.6 文件访问

- 项目是组织边界，不是文件系统沙箱。读取可以到达宿主用户能读的任何文件（智能体常把产物写到临时目录）；写入限制在工作区根目录之内，并在解析符号链接之后判断。
- 检查点采集前也检查目录访问：回合开始前失败则结束该回合；回合结束后失败则跳过检查点并在时间线显示错误，避免结算一直等待。检查不记录或返回目录内容。
- 附件保存在宿主的 blob 目录，不拷贝进项目目录，避免绕过智能体的沙箱或审批规则。

### 9.7 端口发现

- 宿主枚举线程的终端与智能体进程树所监听的 TCP 端口，列为"本线程的本地服务"。
- 这份清单有三个用途：在内置浏览器里一键打开（BRW-02）；为 Android 设备建立端口反向映射（DEV-09）；限定真机预览隧道（CON-50）可以连接哪些端口。
- 真机预览隧道是一条 VP 字节流：客户端请求连接某个端口，宿主代理到 `127.0.0.1:<端口>`。隧道失败时必须报错，绝不回落到客户端自己的 `localhost`。

## 10. 实时画面：浏览器与设备

### 10.1 统一模型

浏览器页面、iOS 模拟器与真机、Android 模拟器与真机在宿主里都是一个 `Surface`：

```swift
protocol Surface: Sendable {
    var id: SurfaceID { get }
    var kind: SurfaceKind { get }                     // .browserPage / .iosSimulator / .iosDevice / .androidEmulator / .androidDevice
    var descriptor: SurfaceDescriptor { get }         // 像素尺寸、缩放、方向、支持的输入种类
    func frames() -> AsyncStream<SourceFrame>         // 源帧：图像表面、JPEG 或已编码的 H.264
    func send(_ input: SurfaceInput) async throws     // 指针/触摸、滚轮、按键、文本、硬件按键
    func snapshot() async throws -> SurfaceSnapshot   // 截图 + 结构化快照（无障碍树 / 界面层级）
}
```

- 画面归宿主所有，登记在 `SurfaceRegistry`。它的存在、归属线程、当前控制者是事件（可订阅、可审计）；帧与输入事件不是。
- 画面与线程的关系：从线程打开的画面挂在该线程名下，出现在它的检查器里；也可以脱离线程单独存在（例如用户自己打开的浏览器标签）。
- 输入坐标一律用 0 到 1 的归一化坐标，与各观看端的显示尺寸无关。

### 10.2 媒体管线

```
browser (Mac viewer):    Chromium GPU CALayerHost contextId ──(zero-copy)──> Veil.app RemoteLayer
recording / fallback /   source frames --> VideoToolbox H.264 --> VP media stream (MediaFrame)
[M3 planned] devices:    iOS sim surface / iOS dev H.264 / Android scrcpy H.264
```

- **浏览器主路径零拷贝直通。** 本地 Mac 查看器直接托管浏览器进程交出的 Chromium GPU `CALayerHost` `contextId`，不经编码与解码，无视频帧拷贝开销（§10.4）。
- **按需硬件编码（录制、回落与规划中的设备流）。** 仅当执行 `veil_browser_record`、5 秒内未拿到 `contextId` 退化回落，或 M3 接入设备视频流时，启用 VideoToolbox H.264 编码器（实时模式、低延迟码率控制、不使用 B 帧）并经 VP 媒体流传输。有新观看端加入或观看端报告丢帧时按需产生关键帧。
- **能直通就直通（M3 设备规划）。** Android 设备与 iOS 真机自己输出的 H.264 直接转发，仅在源格式不匹配时转码。
- **事件驱动与只留最新。** 只在画面变化时产生帧，静止画面不产生流量；无观看端且无录制任务时不抓帧不编码（SRF-02）。媒体流不排队重传，观看端跟不上时丢弃旧帧直接跳到下一个关键帧。
- **显示。** H.264 解码流在 Mac 端用 `AVSampleBufferDisplayLayer` 解码显示（`VeilMedia`），降级静态图像直接作为图层内容。
- 不传音频。

### 10.3 控制权

控制权按**控制单位**裁决：浏览器是线程的任务空间，空间里所有页面共用一个控制者（BRW-10）；M3 设备是单个画面。完整的状态机、边界情形与理由见[浏览器智能体控制层设计](./03-browser-agent-layer.md) §2，这里是摘要。

```
holder:     none | agent(threadId) | human(deviceId, implicit | takeover | handoff)
epoch:      每次进入或离开"人在控制"时加一
lifecycle:  active | ended            仅浏览器的任务空间
```

| 事件 | 处理 |
| --- | --- |
| 智能体调用操作类工具，当前 `none` | 智能体成为控制者 |
| 人输入，当前 `none` | 人隐式成为控制者，输入立即生效；停止输入 2 秒后自动释放 |
| 人点"接管"，当前是智能体 | 控制者立即变为人。智能体正在执行的那个原子步骤允许完成（最多 1.5 秒），批量里其余的步骤不再执行，期间人的输入排在它后面 |
| 智能体调用交接，或页面出现必须由人处理的界面 | 控制者变为人，并产生一条运行时请求（BRW-12） |
| 智能体调用任何浏览器工具，当前是人显式控制（接管或交接） | 返回 `control_taken`。这是硬停止：结果里只有错误码和一句指引，不带快照。只读工具同样被拒绝 |
| 智能体调用操作类工具，当前是人隐式控制 | 等人停手后再处理。`epoch` 已变，智能体得到 `stale_snapshot` 与一份新快照 |
| 人点"交还" | 回到 `none`。线程若处于"等待交还"且空闲，宿主发起一条续跑回合（BRW-17） |
| 接管状态下关闭查看器 | 回到 `none`，不自动续跑 |
| 另一窗口上的人点"接管" | 控制者变为该窗口，原窗口显示"由其他窗口控制" |
| 智能体的回合结束 | 回到 `none`，`epoch` 不变 |
| 智能体调用完成，或人点"结束任务" | 任务空间的生命周期变为 `ended`，控制权回到 `none`（BRW-16） |

- 智能体的每次操作带着它读取快照时的 `epoch`。`epoch` 已变说明画面被别人动过，操作被拒绝，智能体必须重新读取快照。这保证它不会基于过期的画面去点击。
- 只读工具（截图、快照、日志）在 `none`、智能体控制、人隐式控制这三种状态下不需要控制权。人显式控制期间智能体什么都读不到，因为人接管往往是为了输入密码或验证码；这期间的控制台与网络记录也不返回给智能体。
- 接管不立即中断回合，智能体可以把不需要浏览器的工作做完。同一回合内浏览器调用被硬停止拒绝满 3 次，宿主中断这个回合，防止空转与绕行。
- 控制者变更写入事件与审计日志（APR-05），并立即反映到界面上。

### 10.4 浏览器

Veil 内嵌 CEF（Chromium Embedded Framework），并在它之上做一层为智能体优化的控制层。内核负责渲染与底层协议，"适合智能体"的部分都在控制层里：任务空间、语义快照、动作回执、人机交接。控制层的详细设计见[浏览器智能体控制层设计](./03-browser-agent-layer.md)。

#### 结构

```
veild
  BrowserService (Swift)   -- agent layer: task spaces, snapshots, batched actions,
        |                     receipts, diagnostics, handoff, site policy
        |  control channel (CDP messages + lifecycle) / GPU CAContext id (layer) or on-demand H.264
        v
  veil-browser (helper process, C++ / Objective-C++)
        CEF Alloy, native windowed Chromium compositor (DisplayCALayerTree -> CALayerHost)
        layer watcher -> GPU CAContext id -> Veil.app CALayerHost (zero-copy)
        video / recording -> on-demand CDP screencast -> VideoToolbox H.264 ; native input + Input.insertText
```

- **浏览器宿主进程 `veil-browser`。** 一个很薄的胶水层：以 `LSBackgroundOnly` / `NSApplicationActivationPolicyProhibited` 后台运行，在未上屏的无边框 `VeilPageWindow` 内以 `SetAsChild`（`CEF_RUNTIME_STYLE_ALLOY`）创建原生 Chromium 合成树（不含 OSR 离屏截帧），转发 CDP 消息、注入输入、按观看端类型交出 GPU 图层或按需视频流。这是"全栈 Swift"之外的一个例外，因为 CEF 的接口是 C++；它不含任何业务逻辑。
- **原生合成层直通（本地 Mac 查看器）。** `PageWindowHost` 通过 KVO 监听宿主视图与图层的 `sublayers`/`contextId`，发现 Chromium GPU 进程创建的 `CALayerHost` 并把 `contextId` 经 `layer` 事件零拷贝交给 `Veil.app` 的 `RemoteLayer`（同 ChatGPT Atlas / Chrome `DisplayCALayerTree` 方案），不在宿主侧复制 IOSurface 或创建中间 `CAContext`，也不启硬件编码器。
- **按需视频编码（录制与非图层观看者）。** 仅当 `veil_browser_record` 或不支持 `CALayerHost` 的远程视频观看者存在（或 5 秒内未拿到 `contextId` 退化回落）时，`Page` 通过内部保留的 CDP 通道调用 `Page.startScreencast` / `Page.captureScreenshot` 拉取图像，经 `VideoEncoder` 串行队列以 VideoToolbox 硬件编码为 AVCC H.264 码流经管道回传宿主；无视频需求时不抓帧不编码。
- **输入。** 指针、滚轮、按键调用 CEF 原生输入接口（`VeilPageWindow` 以 `veilFocused` 覆盖 `isKeyWindow` 但保持 `canBecomeKeyWindow = NO`，点击即触发网页 `:focus`/`onfocus` 且不抢占焦点）；已提交文本 / 中文 IME 结果经内部 CDP `Input.insertText` 注入。
- **CDP。** CEF 提供发送 DevTools 方法与监听其事件的接口，控制层的全部自动化都建立在它上面。不开放任何 TCP 调试端口。
- **隔离。** 配置档对应独立的请求上下文（各自的 Cookie 与存储）。默认不读取用户日常浏览器的任何数据（BRW-06）。
- **不出画面就不渲染。** 没有观看者、也没有智能体在操作时，通过 `VeilPageWindow.veilVisible` 通知 `NSWindowDidChangeOcclusionStateNotification` 标记窗口遮挡不可见；需要录制或视频流时按需开启 `Page.startScreencast`。

#### 为智能体优化的控制层

这一层用 Swift 写在宿主里（`VeilSurfaces`），通过 CDP 驱动内核。

| 理念 | 在 Veil 里的做法 |
| --- | --- |
| 任务空间 | 每个线程的智能体有自己的一组页面，页面有稳定的标签（`p1`、`p2`），数量有预算。用户自己打开的页面归用户，智能体不能关闭或操作，除非用户把它交出来（BRW-10） |
| 先语义、后视觉 | 默认用语义快照观察页面：按无障碍角色组织的文本树，每个可操作节点带引用、状态与取值，密码一类的取值遮蔽，常见页面在数百 token 的量级。只有画布、地图这类没有语义的界面才用截图加坐标（BRW-13） |
| 快照有范围 | 默认只取当前视口，并在末尾注明"视口之下还有内容"；可取整页或某个节点的子树。被省略的是没显示，不是不存在 |
| 定位必须唯一 | 动作接受快照里的引用，或按角色、文本、测试标识、CSS 的定位器。定位结果必须恰好一个，否则报歧义并附候选；目标不在视口内时自动滚动到可见。引用绑定文档身份，文档一换就失效，不做模糊回退 |
| 一次调用做完一段事 | `veil_browser_act` 接受一串动作加一个等待条件，返回回执和动作之后的新快照。智能体下一步可以直接基于它行动，不必再单独观察一次（BRW-14） |
| 等条件，不等时间 | 等待针对可观察的状态：某个元素出现、地址变化、某个表达式成立。不提供固定延时 |
| 回执说清发生了什么 | 每个动作返回它立即观察到的事：弹出的新页面、对话框、开始的下载、触发的导航。回执不等于业务结果，结果仍要从快照确认 |
| 诊断自己送上门 | 控制层持续收集控制台错误与失败的网络请求（有界缓冲）。动作期间出现的新错误随回执一起返回，智能体不用专门去查 |
| 调用不挂死 | 每个调用都有时限。页面无响应或导航迟迟不完成时，返回明确的状态，说明页面当前显示的是哪个文档，而不是一直等 |
| 看得见的光标 | 智能体每个指针动作可带一句简短说明。光标位置与说明作为元数据随画面下发，由查看器叠加绘制，不往被测页面里注入任何元素（BRW-11） |
| 人机交接 | 登录、验证码、二次验证、设备选择器交给人。智能体调用 `veil_browser_handoff`，任务空间的控制权转给人，宿主产生一条运行时请求并走注意力路由。工具最多就地等 120 秒；届时还没交还，智能体结束回合，交还时由宿主续跑（BRW-12、BRW-17）。可以批准或拒绝的权限请求不走交接，直接转成审批 |
| 硬停止 | 人显式控制期间与任务结束之后，浏览器工具只返回一个错误码和一句指引，不带任何页面内容。智能体不得重试，也不得换别的办法绕过 |
| 显式完成 | 智能体做完浏览器里的事要调用 `veil_browser_finish`，声明留给用户的页面，其余自己打开且人未操作过的页面关闭（BRW-16）。若漏调，成功回合结束时在本回合新增的普通工作页中最多留一个，保护交付、交接与用户页面 |
| 页面有来源 | 每个页面记着是智能体打开的还是人打开的，拿不准就算人的。智能体不能关闭人的页面，也看不到任务空间之外的页面（BRW-10、BRW-19） |
| 不干扰被测页面 | 控制层的脚本运行在隔离的执行环境里，页面自己的脚本看不到也改不了它 |
| 可复现 | 一次性的干净配置档与持久配置档二选一；视口、配色、时区、语言、减弱动态效果经 CDP 固定（BRW-15） |

控制层与内核之间用到的 CDP 能力：

| 能力 | CDP 域与方法 |
| --- | --- |
| 语义快照 | `Accessibility.getFullAXTree` 取语义，`DOMSnapshot.captureSnapshot` 取几何与可见性，在宿主里合并为带引用的文本树。备选是在隔离的执行环境里用脚本生成，由 M0 实测决定（V18） |
| 节点解析与滚动 | `DOM.resolveNode`、`DOM.getBoxModel`、`DOM.scrollIntoViewIfNeeded` |
| 视口与环境 | `Emulation.setDeviceMetricsOverride`、`Emulation.setTouchEmulationEnabled`、`Emulation.setEmulatedMedia`、时区与语言的覆盖 |
| 元素选取（给人用） | `Overlay.setInspectMode` → `Overlay.inspectNodeRequested` → `DOM.describeNode`、`Page.captureScreenshot` |
| 控制台与网络 | `Runtime.consoleAPICalled`、`Log.entryAdded`、`Network.loadingFailed`、`Network.responseReceived` |
| 隔离的脚本环境 | `Page.createIsolatedWorld`、`Runtime.evaluate` |
| 页面与弹窗 | `Target.*` |

对话框、文件选择、下载、权限请求走 CEF 自己的处理接口，由控制层转成回执、交接或策略判定。

CEF 只提供标准的 CDP 接口：快照由控制层按上表自己生成；不做反自动化检测（这个浏览器用来验证用户自己的应用）；叠加层由查看器绘制（§10.9）。控制层也不向智能体开放原始的 CDP 通道。

#### 其余规则

- **站点策略（BRW-07）。** 回环地址、项目声明的站点默认允许。智能体在低于"完全访问"的线程里访问其他站点时，产生一条中风险的运行时请求，同一线程内每个站点只问一次。人自己的导航不受限制。
- **执行任意脚本。** `veil_browser_eval` 只在"完全访问"的线程里可用，或由用户按项目允许。
- **文件上传与下载。** 智能体只能上传工作区内的文件；人通过客户端选文件，先上传到宿主的 blob 目录再交给页面。下载统一落到隔离目录。
- **给人用的调试工具。** DevTools 前端本身是网页，可以在另一个无窗口实例里打开，作为又一个画面显示（BRW-09）。
- **崩溃隔离。** 浏览器宿主是独立的进程树，崩溃后重启并按地址恢复页面，不影响宿主与线程。

#### 分发与更新

- 内核随 Veil.app 内置分发，不单独下载，也不需要首次使用前的组件安装步骤。`veil-browser` 位于 `Contents/MacOS/`，CEF 框架与 Chromium 多进程模型所需的一组辅助程序位于 `Contents/Frameworks/`。这是 CEF 在 macOS 上要求的标准布局；不能把完整的 `veil-browser.app` 简单嵌在 `Contents/Frameworks/` 里执行（见实现记录）。
- 内核作为 Veil.app 的组成部分统一签名、强化运行时、公证与更新。Chromium 的安全更新通过应用更新发布；运行中的页面在下次打开时使用新版本。
- 组件体积以 CEF 158 的实测为准约 348 MB（未压缩，含框架、资源与辅助程序），应用分发体积相应显著增加；这是选择内置分发的主要成本。
- 许可：CEF 是 BSD 许可，可随闭源商业产品分发；应用附带 CEF、Chromium 及所参考的开源控制层的许可声明。构建采用 OBS Project 发布的 SHA-256 校验 macOS arm64 CEF 发行包（启用 `proprietary_codecs`），以支持页面内 H.264/HEVC/AAC 等音视频解码播放。

#### 实现记录（2026-12-09 接入）

这一节的设计已落地，以下为与原设计的出入与实测结论：

- **编码在内核进程里完成。** 原设计是内核把图像表面交给宿主、由宿主按档位编码。实现上 VideoToolbox 的 H.264 编码器在 `veil-browser` 进程里（IOSurface 不出进程，编码后的码流经控制管道送回宿主，宿主按 VP 媒体流转发）。控制消息永不丢弃，视频帧在宿主读取落后时可丢。
- **编码会话是按维度建的。** 视口尺寸变化时 `VTCompressionSession` 销毁重建并强制关键帧；内核侧对连续的调整做合并，拖动过程中间的尺寸不一定逐个出帧。会话的创建、编码与销毁都在编码器自己的串行队列上，CEF 的 UI 线程只把帧拷进编码器的缓冲池（在 UI 线程上建会话每次 10–50 ms，会拖住调整大小所等的重绘；队列上约 2 ms）。实测以约 33 ms 间隔扫过 11 个尺寸，新尺寸的首帧平均在 90–96 ms 内到达观看端（最差 128 ms）。
- **黑边帧不出内核。** 调整大小时 CEF 的帧捕获器会短暂保持旧输出尺寸，把新尺寸的页面缩进旧帧并补黑边（`content_rect` 小于帧、`source_size` 与帧不符）。内核在加速绘制回调里丢弃这类帧，最多连续 250 ms，期间观看端保留上一张真实帧；端到端测试 `resizingNeverSendsLetterboxedFrames` 逐帧解码核对四边。
- **客户端不留黑边。** 查看器把视频图层裁剪在面板内，未覆盖的区域用页面边缘色填充；拖动布局的每一次生效都会实时上报新尺寸。调试截图（`-VeilSnapshot`）截不到视频图层的真实内容，画面链路的正确性由端到端测试 `resizingFollowsTheDrag`、`resizingNeverSendsLetterboxedFrames`、`personWatchesAPageOverVP` 保证。
- **浏览器的副作用不走 outbox。** §6 的 outbox 承载一次性意图；浏览器控制是状态收敛：`BrowserService` 订阅已提交的事件流，把内核的页面集合与控制状态持续对齐到引擎的投影，崩溃恢复走同一条对账路径。
- **快照来源按主方案实现（V18 已解）。** `Accessibility.getFullAXTree` 加 `DOMSnapshot.captureSnapshot` 在宿主合并。实测发现 `DOMSnapshot` 的布局矩形是设备像素而非 CSS 像素，不按比例换算会让视口边缘的节点被误判为视口外（曾导致视口范围的快照丢掉可见的按钮）。
- **MCP 注入实测（Codex 0.147.0）。** 经 `thread/start` 的 `config.mcp_servers` 覆盖注入回环地址的 HTTP MCP 端点，每个会话一个令牌。本机系统代理会拦截发往 127.0.0.1 的请求（智能体侧表现为 MCP 启动失败、HTTP 503），宿主给带 MCP 注入的智能体进程在 `NO_PROXY` 里补上回环地址。真实回合（`gpt-5.6-luna`）已连续调用 `veil_browser_open`、`veil_browser_act`、`veil_browser_finish`。
- **组件随应用内置，不做在线下载。** 曾验证把完整的 `veil-browser.app` 嵌到 `Contents/Frameworks/` 后直接执行：在 macOS 27 上 Chromium 申请沙盒扩展失败，浏览器进程在 `CefInitialize` 内 SIGTRAP；同一个组件移到普通目录即可运行。因此正式布局按 CEF 的要求把 `veil-browser` 放进 Veil.app 的 `Contents/MacOS/`，把 CEF 框架与辅助程序放进 `Contents/Frameworks/`。开发时仍可 `make browser` 构建独立的 `.build/browser/veil-browser.app` 并用 `veild --browser` 覆盖；Xcode 拷贝嵌入内容时使用 `CodeSignOnCopy` 重签。
- **原生 windowed 合成层切换（2026-12-10）。** 去掉 CEF OSR 离屏渲染（`CefRenderHandler`、`OnAcceleratedPaint` 与 `LayerPresenter` 的 IOSurface 拷贝环/中间 `CAContext`），改用 Chromium/CEF 原生 windowed Alloy 合成层：`PageWindowHost` 将页面作为未上屏无边框 `VeilPageWindow` 的子视图，KVO 提取 Chromium GPU 进程的 `CALayerHost` `contextId` 零拷贝直通给 `Veil.app`；视频观看与 `veil_browser_record` 仅在开启 `stream` 时按需经内部 CDP `Page.startScreencast`/`Page.captureScreenshot` 转 VideoToolbox H.264（窗口可见性由 `veilVisible` 控制，焦点由 `veilFocused` 覆盖 `isKeyWindow`、输入文本走 `Input.insertText`、`DoClose` 直接关闭宿主窗口并返回 `true`）。实测端到端指标：`resizingFollowsTheDragOnTheLayer` 11/11 尺寸到位、均值 2.2–2.7 ms、最差 5.0 ms、0 视频帧；`resizingFollowsTheDrag` 9–10/11 尺寸到位、均值 78.9–82.1 ms、最差 88.9–91.9 ms；`resizingNeverSendsLetterboxedFrames` 0 黑边帧。

#### 第二内核

系统自带的 WebKit 不作为主力：它没有 CDP，控制台与网络诊断弱，也必须依附一个界面进程。GA 之后可以把它作为第二个内核加入，用来验证页面在 Safari 内核下的表现。移动端网页则可以直接在 iOS 模拟器的 Safari 与 Android 模拟器的 Chrome 里验证。

### 10.5 iOS 模拟器

分两层：

**公开层（`xcrun simctl`、`devicectl`）。** 设备与运行时的枚举、启动、关闭、抹除；应用的安装、启动、终止；打开链接；截图；外观、状态栏、定位、权限、推送、媒体导入、剪贴板；日志流。`simctl boot` 启动的模拟器没有窗口，正好符合"画面显示在面板内"。Xcode 27 已经用 Device Hub（`Xcode.app/Contents/Applications/DeviceHub.app`）取代了独立的模拟器应用，这一层不受影响。

**画面与输入层（`veil-devicebridge` 辅助进程）。** 每个正在被观看或操作的模拟器对应一个辅助进程：

- 运行时加载 Xcode 的两个私有框架，不随 Veil 分发：CoreSimulator（随 Xcode 安装到 `/Library/Developer/PrivateFrameworks/`）与 SimulatorKit（位于 Xcode 应用包的 `Contents/SharedFrameworks/`）。以上位置已在本机的 Xcode 27.2 上核对。
- 画面：注册模拟器帧缓冲的回调，每帧拿到一个图像表面，零拷贝交给硬件编码器，编码后的数据经管道送回宿主。
- 输入：把触摸（含多点）、硬件按键、键盘、旋转转成模拟器的 HID 消息注入。
- 界面层级：经模拟器的无障碍转译接口读取，供 `veil_device_snapshot` 使用。

为什么隔离成辅助进程：私有接口随 Xcode 版本变化，出错时可能崩溃；隔离后崩溃只影响这一个画面，重启即可，不牵连宿主。

**兼容策略。** 辅助进程启动时探测所需的类、方法与符号是否存在，据此声明能力：`video`、`touch`、`multitouch`、`buttons`、`keyboard`、`hierarchy`。

| 探测结果 | 行为 |
| --- | --- |
| 全部可用 | 完整的实时画面与接管 |
| 画面可用、部分输入不可用 | 实时画面照常；不可用的输入种类在界面上隐藏 |
| 画面不可用 | 降级为公开命令的截图轮询（低帧率，不能接管），并明确提示"当前 Xcode 版本暂不支持实时画面" |

- 智能体侧不完全依赖这条私有路径。Xcode 27 的发布说明写明其智能体可以启动模拟器、安装与启动应用、合成触摸事件并截图，同时提供了面向外部智能体的 MCP 服务端（`xcrun mcp-server`，本机已确认存在）。这些模拟器工具是否全部对外部智能体开放，需在 M0 确认；若可用，对 Apple 平台的项目，在用户启用后由 Veil 一并注入智能体会话，作为 `veil_device_*` 之外的公开途径。
- 清单里记录已验证的 Xcode 版本范围。每个新的 Xcode 版本（含测试版）都要过一遍兼容检查，这是固定的发布前事项。
- 同类开源实现（serve-sim、idb、AXe）采用的是同一组私有接口，可作为行为参考。

### 10.6 iOS 真机

**前置条件（DEV-13）。** 设备已在 Xcode 中配对并信任、已开启开发者模式、经 USB 或网络连接、处于解锁状态、开发者磁盘映像已就绪。Veil 不替用户配对，不开启开发者模式，也不解锁设备，只检测这些状态并逐项给出指引。

**公开层（`xcrun devicectl`）。** 以下子命令已在本机的 Xcode 27.2 上核对存在：

| 用途 | 子命令 |
| --- | --- |
| 枚举与状态 | `list devices`；`device info details`、`displays`、`lockState`、`apps`、`processes` |
| 应用 | `device install`、`device uninstall`、`device process`（启动与终止） |
| 画面 | `device capture screenshot`（PNG）、`device capture screen-record`（录成 mp4，H.264 或 HEVC） |
| 设备工具 | `device orientation`、`device settings`（外观等）、`device simulate`（定位、状态栏、生物识别）、`device pasteboard`、`device notification` |

这一层覆盖应用操作与设备工具（DEV-04、DEV-05），并提供截图作为最低限度的画面来源。

**画面与输入层（`veil-devicebridge` 的真机后端）。** 经 Xcode 已经建立并管理的设备通道，访问设备上的开发者服务：

- 画面：设备用自己的硬件编码器输出 H.264，直接进入媒体管线。
- 输入：注入触摸、硬件按键与键盘。
- 界面层级：读取无障碍信息，供 `veil_device_snapshot` 使用。

这些服务的协议没有公开文档，会随 iOS 与 Xcode 版本变化。开源的 AXe 已经在 Xcode 26、27 与对应的 iOS 版本上用同样的途径实现了真机的截图、界面读取、点按、输入和 H.264 流，可作为可行性的旁证与行为参考。已知的限制：设备的屏幕流同一时刻只有一个消费者，与 Xcode 的 Device Hub 屏幕视图互斥。

**能力分级。** 辅助进程连接设备后探测并声明能力：

| 层级 | 画面 | 输入 | 条件 |
| --- | --- | --- | --- |
| 完整 | 设备输出的 H.264 流 | 实时的触摸、按键、键盘注入 | 设备通道上的开发者服务可用。适用的 iOS 版本下限由 M0 实测划定 |
| 降级 A | USB 屏幕采集：系统把接入的 iOS 设备作为采集设备提供 | 测试运行器：点按、长按、滑动、输入文本、按键 | 需要 USB 连接与摄像头权限；运行器要用用户自己的开发团队签名后装到设备上 |
| 降级 B | `devicectl` 截图轮询，每秒数帧 | 测试运行器，或没有 | 始终可用 |

- "完整"层级下，接管与模拟器一致。降级层级只有手势级输入：一次触摸在抬手后作为一个完整手势发送，查看器如实标明（需求 §5.5）。
- 智能体工具与模拟器共用同一套 `veil_device_*`，不可用的能力返回明确的"此设备不支持"。
- 测试运行器只在降级路径上才需要构建与安装，首次构建约需一两分钟。

### 10.7 Android：模拟器与真机

- **前置条件。** 用户的 Android SDK：Platform-Tools（`adb`）、Emulator、至少一个虚拟设备。宿主按 `ANDROID_HOME` 与默认位置探测，缺什么在面板里说明怎么装（DEV-07）。
- **虚拟设备的生命周期。** `emulator -list-avds` 枚举；以无窗口方式启动；等待系统属性报告启动完成；经 `adb emu kill` 关闭。
- **画面与输入：scrcpy 协议。** 应用内附带一个固定版本的 scrcpy 服务端。连接设备时经 `adb` 把它推到设备上并启动，再经 `adb forward` 建立两条本地连接：
  - 视频连接：设备用自己的硬件编码器输出 H.264，带时间戳。宿主把它送入媒体管线，本地查看器直接解码显示。
  - 控制连接：注入触摸、按键、文本、滚动，以及返回、主屏幕、最近任务、旋转、剪贴板。
- 服务端版本由 Veil 固定并随应用更新，协议因此是确定的，不受用户机器上是否装有 scrcpy 的影响。
- **界面层级。** `uiautomator dump` 的输出解析为紧凑的树。
- **应用与设备操作。** 全部是公开的 `adb` 命令：安装、启动、终止、打开链接、授予权限、深浅色、字体缩放、日志。定位模拟走模拟器控制台。
- **访问宿主的本地服务（DEV-09）。** 对 §9.7 发现的端口执行 `adb reverse`，模拟器里的应用访问 `localhost:<端口>` 即到达宿主。
- **真机（DEV-11）。** 已开启 USB 或无线调试的 Android 真机走完全相同的路径：同一个 scrcpy 服务端、同一套 `adb` 命令。差别只在生命周期（真机不由 Veil 开关机）与就绪检查（设备上需点过"允许调试"）。

### 10.8 设备的资源管理与安全边界

- 模拟器很重。宿主记录每个设备是谁启动的：由 Veil（用户或智能体）启动的设备在无观看、无操作达到超时后自动关闭；用户在别处启动的设备只连接、不关闭（DEV-08）。
- 同时运行的设备数量有上限，超出时智能体的 `veil_device_open` 得到明确的错误而不是排队。
- 设备面板显示每个运行中设备的内存占用与启动者。
- **真机不是一次性环境（DEV-14）。** 真机上可能有个人数据，且状态不会像模拟器那样可以随手抹掉。智能体首次使用某台真机需要用户确认，确认按设备记住；在真机上安装应用、修改系统设置、抹除数据都是高风险审批。Veil 从不关机、重启或解锁真机。
- 真机断开连接时，对应的画面进入"已断开"状态并保留登记，重新接上后自动恢复，不需要用户重新选择设备。

### 10.9 客户端查看器

查看器是 `VeilUI` 里的共享组件（`SurfaceViewer`）：

| 维度 | Mac 实现 |
| --- | --- |
| 指针与触摸 | 鼠标移动、点击、拖动、滚轮；规划对设备画面按住 Option 模拟双指 |
| 文本 | 键盘事件直接转发；输入法组合完成后以文本提交 |
| 硬件按键 | 规划设备面板的工具栏按钮与快捷键 |
| 布局 | 右侧检查器标签、独立浮动窗口 |
| 状态 | 控制者标识、接管与交还、结束任务、元素点击标注与视口覆盖重置 |
| 叠加层 | 控制状态的边缘光晕（Core Animation 30 fps）、智能体光标与动作说明、点击反馈 |

- 输入事件走一条有序的轻量流；连续的指针移动在发送端按帧合并。
- **叠加层由查看器绘制**，不进被测页面，也不进视频帧（BRW-11、BRW-18）。宿主把光标的目标点、动作种类与控制状态作为随流元数据下发（§11.1），查看器自己渲染：外观在"智能体控制"与"人控制"两套参数之间过渡，并遵循系统的减弱动态效果。动效只是提示，不得拖慢动作。设计见[浏览器智能体控制层设计](./03-browser-agent-layer.md) §3。
- 输入法的组合过程留在本地，只把最终提交的文本发给宿主（I18N-07）。逐键转发会把拼音字母直接打进页面。
- 画中画（SRF-10）为后续增强项。

## 11. Veil 协议（VP）

### 11.1 帧与原语

VP 是一套与传输无关的帧协议，载荷用 Protobuf 编码。四种原语：

| 原语 | 用途 | 可靠性 | 例子 |
| --- | --- | --- | --- |
| 调用 | 一问一答。变更类调用带 `commandId`，可安全重试 | 可靠、有序 | 发送消息、应答审批、读取 Diff |
| 订阅 | 先给快照，再持续给增量；带游标，可续传 | 可靠、有序 | 侧栏、线程时间线、智能体设置进度 |
| 字节流 | 双向原始字节，按信用额度流控 | 可靠、有序 | 终端、命令实时输出、预览隧道、大文件 |
| 媒体流 | 带时间戳的编码帧；发送方只保留最新，接收方回报渲染进度 | 可丢帧、不重排 | 浏览器与设备的画面 |

```proto
message Frame {
  oneof kind {
    Hello        hello         = 1;   // 版本与能力
    Request      request       = 2;   // id, op, payload
    Response     response      = 3;   // id, ok | error(code, args)
    StreamOpen   stream_open   = 4;   // sid, op, payload, resume cursor
    StreamItem   stream_item   = 5;   // sid, seq, payload
    StreamEnd    stream_end    = 6;   // sid, status
    StreamCredit stream_credit = 7;   // sid, bytes
    MediaFrame   media_frame   = 8;   // sid, pts, flags(keyframe|config), codec, payload
    MediaReport  media_report  = 9;   // sid, last_rendered_pts, backlog
    Cancel       cancel        = 10;
    Ping         ping          = 11;
    Pong         pong          = 12;
    MediaMeta    media_meta    = 13;  // sid, pts, kind, payload：随流元数据
  }
}
```

- 媒体流与字节流分开，是因为两者对积压的处理相反：字节流必须一个字节不丢，靠流控让发送方等；媒体流宁可丢帧也不能积压，靠丢弃旧帧保持实时。
- 媒体流里可以夹带随流元数据（`MediaMeta`）：带时间戳的小消息，与画面帧在同一条时间轴上，用于叠加层的光标与控制状态（§10.9）。它不受码率档位限制，丢了不重发。
- 错误不带文案：`error` 只有稳定的错误码、参数和建议的恢复动作（§18.3、§19）。

### 11.2 同步模型

- 宿主每提交一个事件就得到一个全局递增的序号 `seq`。订阅的游标就是客户端已应用到的 `seq`。
- **侧栏订阅。** 快照只含活动的导航行：进行中、需要你、置顶的线程，以及项目与宿主状态（含各智能体的就绪状态与入门清单）。已完成的旧线程、空闲的子线程不在快照里，按需查询。因此"快照里没有这一行"不能证明线程已被删除。
- **线程订阅。** 打开线程时给一个有界的时间线窗口（最近若干条目，不含工具输出正文与文件变更正文），随后是增量。更早的历史分页拉取；跳到很久以前的条目时只取其附近的一页，并把跳过的部分记为缺口。
- **会话分页（THR-02）。** Mac 冷打开请求最近 40 条，首帧仍受字节预算约束。用户停留在底部时再分批补至 200 条。每个历史页在同一读事务中取回条目及所属回合。客户端仅补缺失回合，保留订阅已更新的状态。翻页前先处理待刷新的流式文本。按序前插且新旧回合独立时，仅对新增部分分组，再合并行和索引。跨页回合、乱序、重复记录或聊天规则变化时重新计算布局，按行 ID 复用对象。
- **草稿（THR-05）。** 同一应用的多个窗口共享每个线程的输入状态。宿主通过本机完整权限调用读写独立的 `thread_draft` 表，按版本校验，清空时保留版本号。草稿不写入事件流或智能体上下文。附件只保存已就绪的引用，浏览器页面和标注只在内存中保留。离线编辑在重连时同步。
- **按需加载的正文。** 命令输出全文、文件变更正文、Diff 都是单独的调用，不随时间线下发。
- **续传。** 重连后客户端带着游标重新订阅。游标仍在保留窗口内则只补增量，否则重新给快照。侧栏续传没有相关变化时也返回带当前游标的空增量。宿主重启后客户端重新取得快照。
- **客户端提交规则。** 状态与游标必须一起、且只在一次更新完整应用之后提交。被取消的更新不得推进游标，旧会话的回调不得覆盖新会话的缓存。
- 缓存的投影离线可读，但界面上必须与"实时"区分开，重连后不得用旧缓存覆盖新数据。

### 11.3 操作清单

| 分组 | 操作（在 `Proto/veil/vp/v1/service.proto` 声明，生成 `VeilProtocol/Generated/Operations.swift`） |
| --- | --- |
| 宿主与项目 | `host.info`、`host.database.archive`、`project.add`、`project.list`、`project.update`、`project.delete` |
| 侧栏与线程 | `shell.subscribe`、`thread.list`、`thread.create`、`thread.rename`、`thread.subscribe`、`thread.page`、`thread.search`、`thread.draft.get`、`thread.draft.put`、`thread.setLifecycle`、`thread.setSelection`、`thread.promote`、`thread.fork`、`thread.rollback` |
| 任务与验收 | `task.create`、`task.start`、`task.update`、`task.deliver`、`task.review`、`task.cancel`、`task.reopen`、`task.untrack`、`task.archive`、`task.get`、`task.list`、`task.verify`、`task.setIntegration` |
| 回合与请求 | `turn.send`、`turn.interrupt`、`turn.cancelQueued`、`request.respond`、`item.body`、`item.output.subscribe` |
| 文件与 Git | `file.find`、`file.list`、`file.read`、`file.write`、`blob.put`、`diff.read`、`git.why`、`git.status`、`git.commit`、`git.push`、`git.pr.create`、`workspace.worktrees`、`workspace.cleanup` |
| 宿主协同与机密 | `wait.list`、`wait.cancel`、`window.status`、`share.list`、`share.answer`、`work.list`、`work.create`、`work.update`、`work.slots`、`secret.list`、`secret.put`、`secret.delete` |
| 智能体与资源库 | `provider.list`、`provider.create`、`provider.update`、`provider.delete`、`provider.apiKey.put`、`provider.apiKey.delete`、`provider.usage`、`provider.refresh`、`provider.setup.*`、`provider.environment.*`、`skill.*`、`mcp.*`、`mcp.inbound.*` |
| 设定与诊断 | `settings.get`、`settings.put`、`doctor.run` |
| 实时画面 | `surface.list`、`surface.prewarm`、`surface.open`、`surface.close`、`surface.navigate`、`surface.control`、`surface.adopt`、`surface.dialog`、`surface.configure`、`surface.snapshot`、`surface.cursor_ack`、`surface.inspect_point`、`surface.data.list`、`surface.data.clear`、`surface.watch`（媒体流）、`surface.input`（有序输入流） |
| 终端与定时任务 | `terminal.list`、`terminal.open`、`terminal.close`、`terminal.resize`、`terminal.attach`（字节流）；`schedule.list`、`schedule.create`、`schedule.update`、`schedule.delete`、`schedule.run`、`schedule.subscribe` |
| 团队 | `team.subscribe`、`team.createPresets`、`member.put`、`member.delete`、`chat.create`、`chat.update`、`chat.reset`、`chat.delete`、`memory.get`、`memory.put`、`memory.revert`、`proposal.answer`、`rule.put`、`rule.delete`、`rule.run` |
| 编排与流水线（M2 规划） | `orchestrator.get`、`orchestrator.put`、`orchestrator.preset.*`、`role.test`、`pipeline.list`、`pipeline.start`、`pipeline.subscribe`、`pipeline.cancel`、`pipeline.resume` |

每个操作只在 `service.proto` 声明一次：rpc 名就是 Swift 名，`// @op` 标注线名与形态（调用、订阅、字节流）以及是否变更，请求与响应类型由 protoc 校验存在。`Scripts/gen-ops.py`（`make proto`）据此生成 `VPOperation`、带类型的 `VPOp<Request, Response>` 与 schema 指纹：

- **变更调用**（`mutating`）带 `command_id`，在连接上按到达顺序执行；同一 `command_id` 的重试由宿主回放已记录的响应，不再执行。`ordered` 调用按顺序执行但不带幂等键。
- **客户端。** `client.call(.projectAdd, request)` 只接受声明的请求类型，返回声明的响应类型，配错在编译期报错。
- **宿主。** `HostRouter` 是一张操作到带类型处理函数的表，统一解码、编码与幂等回放；功能按路由组注册，自成一体的功能是只持有自身依赖的结构体。`RoutesTests` 要求每个调用操作恰好一个路由。

### 11.4 版本

- Veil.app 与内嵌的 veild 随同一个应用包发布和更新。会话功能直接使用同包协议。
- `Hello` 携带 schema 指纹（`Proto/veil/vp/v1` 全部文件的 SHA-256，生成在 `Operations.swift`）、客户端种类与应用版本。指纹不同即拒绝握手；协议版本号只用于诊断展示。
- Veil 处于全新开发阶段，宿主与客户端使用相同 VP 版本；版本不同时握手明确失败，不维护历史版本的降级与兼容路径。
- 当前数据模型直接表达当前行为，不为旧数据库或旧事件格式保留迁移和宽容解码。不得在启动或升级时自动清库；清理已有数据须由用户明确授权。
- VP 不做能力协商：同一 schema 的对端支持全部操作。能力检查只用于系统、设备和供应商实际支持的功能，不以历史 Veil 客户端为由保留分支。

### 11.5 线级预算

- 冷启动、历史分页、续传补发都有字节与行数上限，在解码完整载荷之前就生效。
- 侧栏与线程快照不带任何原始工具输出。
- 文本增量在宿主侧合并，减少高频事件唤醒。
- 命令实时输出只在行被展开时订阅；画面只在查看器可见时订阅。
- 对较大的帧按需压缩。画面流不压缩（已是编码数据）。
- 预算由测试守护：固定样本上的线级字节数进 CI，超出预算即失败（§22）。

## 12. 本机安全与授权边界

> 注：原远程安全通道（Noise VSC）、二维码配对、远程生物识别审批签名与一次性密封指令（原 `§12.1`–`§12.3`、`§12.5`–`§12.7`）已按开源单机定位裁剪；本机安全模型围绕 Unix 域套接字隔离、授权范围、凭据隔离与提示注入防护构建。

### 12.1 密钥与凭据隔离

| 凭据类型 | 存放与边界 |
| --- | --- |
| 智能体 API Key 与 MCP 密钥 | 仅存入 Mac 钥匙串（如 `com.veildawn.veil.provider-api-keys`），由宿主按需注入对应隔离进程，绝不入库或写日志。宿主按 `PRV-10` 直接使用 API Key 查询元数据时，只在内存中使用、只发往该 Key 所属的提供方接口，不返回给客户端 |
| 一次性执行机密（`veil_secret_exec`） | 由 `OneShotSecret` 保管并在人工批准后仅向单次受控子进程注入，不向模型暴露明文 |
| 清单验签公钥 | Ed25519，内置于应用，用于校验智能体清单签名 |

### 12.2 本机传输安全

- Mac 客户端与 `veil` 命令行经 Unix 域套接字连接宿主（`run/veild.sock`）。套接字所在目录权限为 `0700`，仅当前用户可访问，宿主接受连接时核对对端进程的用户标识（UID 一致才放行）。
- 测试环境使用进程内传输，同样走完整 VP 编解码与网关鉴权。

### 12.3 本机授权

- VP 只服务本机同一用户的进程（§12.2 核对对端 UID），不分授权范围。iOS 客户端、云端中继与远端设备已裁剪，对应的设备范围、设备来源与审批签名一并删除。
- 领域里的来源区分仍在引擎：本机客户端（`.local`）、智能体（`.agent`）与宿主自身（`.system`）各有规则，例如智能体不能改设置、编排配置或越权委派，团队聊天的变更只接受本机或宿主。
- 工具链的安装与更新只接受本机客户端调用，并在执行前完整展示命令与下载域名。

### 12.4 威胁模型摘要

| 对手 | 能做到 | 做不到 |
| --- | --- | --- |
| 被注入恶意提示的智能体 | 在所选统一权限模式赋予的权限内行动；调用宿主允许的工具 | 提升自己或子任务的权限；改动设置、编排配置、其他线程；绕过审批；在人控制画面时操作画面 |
| 恶意网页或模拟器里的应用 | 被渲染；其内容被智能体读到 | 在 Veil 的权限域内执行脚本；访问凭据；直接调用宿主工具；突破隔离虚拟剪贴板 |
| 被篡改的安装脚本来源 | — | 被执行：命令与域名来自验签后的清单，执行前向用户展示。脚本内容本身的可信性取决于提供方 |
| 同机的其他系统用户 | — | 连接宿主套接字或读取实例隔离目录 |
| 同一用户下的恶意进程 | 等同于用户本人，不在防护范围内 | — |

## 13. 本机连接与传输

### 13.1 传输

| 路由 | 实现 | 说明 |
| --- | --- | --- |
| 本机套接字 | Unix 域套接字 | Mac 客户端与 `veil` 命令行默认通道 |
| 进程内传输 | 内存管道 | 单元测试与端到端测试宿主使用 |

> 原局域网（Bonjour）、自定义远程地址与云端中继路由（原 `§13.2`）已按开源单机定位裁剪。

### 13.2 客户端连接监管

`VeilClientRuntime` 里每个宿主有且只有一个连接监管者（Mac 应用与 CLI 共用）：

- **唯一的重连所有者。** 解析本机端点与打开会话都是单次尝试。瞬时失败用带抖动、有上限的指数退避，只有连接稳定保持一段时间后才重置。
- **先探测，再重连。** 回到前台或用户点重试时，先探测现有会话是否还活着，探测失败才换连接。
- **传输健康不等于数据新鲜。** 通道连着不代表订阅已同步，每个订阅有自己的同步游标。传输正常时，不把订阅失败显示成"正在重连"。
- **断线保留，移除才清理。** 非自愿断开时保留本地缓存，重连后按游标续传或重新拿快照。
- **重连不重放变更。** 重试与幂等属于每个操作自己（带 `commandId` 的命令发件箱），连接层从不自动重发。

## 14. 云端中继（已裁剪）

> 按开源单机桌面应用定位，原 Veil Cloud（Cloudflare Workers、Durable Objects `HostRoom`、D1 登记库、Queues 推送网关、账号与商业权益校验）已整体移除，应用纯本地运行、零云端依赖。

## 15. 通知与在场感知

### 15.1 流水

```
event (request opened / turn completed / gate ...)
   -> AttentionRouter: presence + policy
        -> active Mac foreground window:  in-app banner / card
        -> background / inactive thread:  macOS UNUserNotificationCenter (local)
   -> on resolve:                         withdraw notification & banner
```

注意力路由器（`VeilClientRuntime/Attention.swift`）是纯决策组件：输入是事件、前台窗口焦点与策略，输出是"向应用内还是系统通知送达"。决策规则与需求 §5.1 的矩阵对应，并以表驱动测试守护（`AttentionTests`）。

### 15.2 Mac 本地通知

- **本地化呈现。** `Notifications.swift` 订阅 VP 注意力事件流，在客户端按本地语言渲染标题、正文与操作按钮，不经任何外部推送服务器。
- **类别与操作。** 低/中风险审批可在通知上直接批准、拒绝或带说明回复；高风险审批仅提供"打开"（进入应用内审阅后决定）；智能体提问支持回复；完成与失败提供"查看变更"。
- **撤回。** 请求在任意窗口或通知按钮处理后，其余窗口与系统通知同步撤回。

### 15.3 在场感知（本机）

Mac 客户端向宿主上报当前窗口可见性与活跃线程焦点状态，用于区分前台专注线程与后台等待线程，避免打断正在查看的对话，同时避免后台线程静默卡死。

> 原跨设备远程推送、Live Activity（原 `§15.3`）及跨端 Handoff 接力（原 `§15.5`）已按开源单机定位裁剪。

## 16. Mac 客户端

### 16.1 分层

```
App shell        scenes: main window, board, settings, onboarding, menu bar extra,
                         quick panel, floating surface windows
Features         sidebar, conversation, composer, inspector (diff / terminal / files /
                 browser / agents / scheduled tasks / MCP / usage), approvals, provider setup
VeilUI           timeline, markdown, diff, cards, surface viewer, 30 fps layer animations
VeilClientRuntime  connection supervisor, stores, cache, terminal screen, command outbox
VeilMedia        decode + display
```

- **状态。** 每个作用域一个可观察的存储（侧栏、某个线程、输入框、某个画面、智能体设置、定时任务），由订阅喂数据。侧栏的 `ShellStore` 按集合分别发布（项目、线程、智能体实例、计数），只发布一次更新真正碰到的集合，线程状态跳动不让读智能体列表的视图重算。视图只读存储，用户意图转成 VP 调用；两端共有的意图（应答请求、中断、排队撤回、生命周期、已审阅、续跑）在 `VeilClientRuntime/HostIntents.swift` 只写一次，Mac 与 CLI 发出同样的请求。视图里没有业务逻辑，也没有任何直接的数据库或文件访问，这一点由包依赖保证。
- **先响应再对账。** 置顶、完成、稍后等操作先改本地存储并显示"待同步"，收到宿主事件后对账；失败则回滚并说明。

### 16.2 时间线渲染

这是性能最敏感的部分。

- **虚拟化列表。** 条目有稳定标识与高度缓存（`LazyVStack` 虚拟化），超长列表在基准中严守帧率预算。
- **文本。** 消息正文使用 TextKit 2。流式输出时只对末尾的未闭合块重新解析与排版，已完成的块缓存为富文本不再变动。
- **语法高亮。** 后台解析并缓存代码高亮结果。
- **逐字显现。** 网络增量到达的节奏与屏幕刷新无关。客户端维护"已到达"与"已显示"两个位置，由显示链路按帧推进后者，观感平滑。
- **Diff。** 虚拟化布局（`VeilUI/DiffViews.swift`），支持统一与并排两种布局。
- **终端。** `TerminalPanel.swift` 通过 `VeilClientRuntime/TerminalSession.swift` 绑定宿主 PTY 字节流，由 `VeilUI/TerminalMetalView.swift` 展示（§9.5）。
- **画面。** `VeilUI/SurfaceViewer.swift`，本地主路径直接托管 `CALayerHost` 图层，录制回放/设备流解码显示 H.264 图层（§10.9）。
- **循环动效。** 文字流光（`LiveShimmer`）、思考小球（`ThinkingOrbView`）、画面边缘光晕这类一直转的装饰在 `VeilUI/LayerAnimations.swift` 里用 Core Animation 实现，限定 30 fps（`DecorationFrameRate`）。不用 SwiftUI 的 `repeatForever` 或 `TimelineView(.animation)`，避免每帧在 CPU 上重绘（Debug 构建实测每个 10–34% CPU）。

### 16.3 窗口与系统集成

| 能力 | 实现 |
| --- | --- |
| 主窗口 | 首页（`HomePage`）、三栏线程工作台（`MainView`、`Sidebar`、`ConversationView`、`RightPanel` / `ReviewPanel`）、任务看板与线程动态（`BoardPage` / `TaskBoardView`）、复用任务详情与创建输入（`TaskDetailView` / `LaunchComposerView`）、聊天与成员页（`ChatsPage` / `MembersPage`），支持多窗口（`WindowModel.swift`、`⇧⌘N`）与智能体/MCP/用量/定时任务页 |
| 菜单栏 | 窗口样式的菜单栏附加项（`MenuBarContent`）。弹窗只读展示 PRV-09 的实例额度缓存，按屏幕可用高度限制列表高度，纵向滚动并按需加载卡片 |
| 快速输入面板 | 不抢占激活状态的浮动面板（`FloatingPanel`） |
| 浮动画面 | 浏览器可从检查器独立弹出窗口，默认不抢焦点 |
| 通知 | `UNUserNotificationCenter` 本地通知，带风险分级操作按钮（`Notifications.swift`） |
| 拖放、文件预览、Dock 徽标 | 系统标准接口（含图片/SVG 预览、Finder 显示） |
| 自动更新 | Sparkle（发布构建） |
| 情境提示 | TipKit（§18.2） |

## 17. iOS 客户端（已裁剪）

> 按开源单机桌面应用定位，不开发 iOS / iPadOS / watchOS 客户端应用，原手机遥控、后台推送唤醒、真机预览隧道（CON-50）、App Intents 与 iOS 演示模式已从产品与代码范围中移除。

## 18. 引导系统

### 18.1 状态来自宿主

"还差什么"不由客户端猜，由宿主给出：

```swift
struct SetupState: Sendable {
    var providers: [ProviderSetupStatus]     // 每家的状态机位置、版本、可更新信息（§7.8）
    var hasProject: Bool
    var checks: [DiagnosticCheck]            // 环境体检的各项结果
}
```

- `SetupState` 是侧栏订阅的一部分。首次向导、入门清单、设置页、线程里的提示条读的是同一份数据，所以它们永远一致。
- 系统权限（通知、登录项、完全磁盘访问）只有客户端自己知道，由客户端在本地判断并叠加到清单上。
- 向导不是一段写死的流程，而是"对 `SetupState` 里未完成项的一种呈现"。关掉向导不会丢进度，重新打开看到的是当前真实状态。

### 18.2 情境提示

- 用 TipKit 实现渐进式引导（ONB-09）：每条提示声明触发条件（例如"第一次出现审批卡片"）与频率上限，系统负责去重与跨次启动的记忆。
- 触发条件基于事件，不基于时间。提示指向具体控件，点一下就能完成它所介绍的动作。
- 设置里可以一键关闭或重置全部提示。

### 18.3 可行动的错误

宿主返回的错误统一为：

```proto
message VeilError {
  string code = 1;                    // 稳定的错误码，如 provider.not_logged_in
  map<string, string> args = 2;       // 供本地化文案使用的参数
  repeated RecoveryAction recovery = 3;
}

message RecoveryAction {
  oneof kind {
    RunProviderSetup run_setup   = 1; // 打开某个智能体的设置流程
    OpenSettings     open_settings = 2;
    Retry            retry        = 3;
    OpenDocument     open_doc     = 4; // 文档标识，不是 URL 文案
    RunDoctorFix     doctor_fix   = 5;
  }
}
```

- 客户端按错误码取本地化的"发生了什么、为什么"，按恢复动作渲染按钮（ONB-14）。新增错误码而客户端不认识时，显示通用文案并保留"查看诊断"。
- 线程因智能体不可用而无法运行时，线程的派生状态是"无法运行"，附带 `run_setup` 动作。提示条上的按钮直接启动 §7.8 的设置流程，完成后线程自动恢复（ONB-15）。

### 18.4 环境体检

`doctor.run` 执行一组检查，每项返回标识、状态、细节参数与可选的修复动作。界面与 `veil doctor` 命令共用。

| 检查 | 内容 |
| --- | --- |
| 基础 | Git 是否可用；登录 shell 的环境能否解析；`PATH` 是否包含常见安装目录；磁盘空间 |
| 智能体 | 每家的安装、版本、登录状态、归属判定 |
| 网络 | 各提供方的安装与接口域名是否可达 |
| 浏览器 | 内置 `veil-browser.app` 是否存在且可执行（开发期 `--browser .build/browser/veil-browser.app` 或打包目录） |
| iOS（M3 接入） | Xcode 是否安装并已接受许可；可用的模拟器运行时；辅助进程的能力探测结果；真机的配对、开发者模式、连接、解锁状态与开发者磁盘映像 |
| Android（M3 接入） | SDK 位置；`adb` 与模拟器；可用的虚拟设备；真机的调试授权状态 |
| 权限 | 登录项是否启用；受保护目录的访问 |

浏览器、iOS、Android 三组检查只在用户第一次打开对应面板或主动运行体检时执行，不出现在首次向导里（需求 §5.3）。

### 18.5 示例线程

内置的示例线程由"回放智能体"驱动（§7.11）：用户可以看到一段真实的流式时间线，处理一次审批，查看一份 Diff，全程不消耗任何订阅额度（ONB-12）。

## 19. 国际化

### 19.1 原则：文案不过线

宿主没有界面，也不知道客户端的语言偏好。因此：

- VP 里不传任何已本地化的界面文案。宿主给的是错误码、事件种类、状态枚举与参数，由客户端用自己的字符串目录呈现（I18N-05）。
- `VeilHostKit` 不包含本地化资源，这一点由包结构与 `check-architecture.sh` 保证（§4.2）。

经过线的自然语言只有三类，它们本来就不该被翻译：用户写的内容、智能体写的内容、用户自定义的名称与标题。

### 19.2 客户端

- 所有文案放在字符串目录（`Localizable.xcstrings`）里，按模块划分（`VeilUI`、`VeilMac`、`VeilCLI`）。代码里只引用键，不拼接句子；复数变体在目录中定义。
- 日期、数字、时长、文件大小用系统的格式化样式，随区域设置变化。
- 语言跟随系统，并支持系统设置里的"按 App 设置语言"。
- 内置角色、内置流水线模板、内置关卡的名称与说明是本地化键；用户自定义的原样显示。
- 首发简体中文与英文。新增语言只需要增加目录里的翻译。

### 19.3 面向模型的文本

- 宿主注入给智能体的文本（编排指令、角色指令、交接上下文的框架语句、浏览器硬停止提示）是另一类东西：它们是提示词，不是界面。统一用英文模板，带版本号，改动前后要评测。
- 模板里有一个变量是**回复语言**：来自用户的偏好设置（默认跟随客户端语言），以一句明确的指令写入，例如要求用简体中文回复用户。
- 由 `utility` 角色生成、给人看的内容（线程标题、完成摘要）按同一偏好生成。通知里的摘要是结构化参数加本地化模板，不依赖模型。

### 19.4 中日韩文本与输入法

- 输入框基于系统文本组件，原生支持输入法的组合输入与候选窗。
- 终端组件需要验证组合输入与全角字符的列宽。
- 画面接管时，组合过程留在本地，只把提交的文本经内部 CDP `Input.insertText` 发给浏览器内核（§10.4）。
- 等宽字体需要中日韩字符的回退；时间线的行高与标点挤压按中英混排调校。

### 19.5 流程与测试

- `Scripts/check-i18n.py`（`make check`）：扫描硬编码用户可见字符串；检查每个键在英文与简体中文里都有翻译；校验占位符与错误码、内置工具说明一致。
- 伪本地化构建用于发现截断与拼接问题；关键界面的截图测试在两种语言下各跑一遍。

## 20. 性能设计

### 20.1 预算到机制

| 目标（需求 §6） | 机制 |
| --- | --- |
| 流式渲染不掉帧 | 宿主侧合并增量；只重排末尾块；解析与高亮在后台；逐字显现按帧推进 |
| 等待智能体时界面低占用 | 循环动效走 Core Animation 图层，限定 30 fps，主线程不逐帧参与（§16.2） |
| 线程切换首帧 ≤ 50 ms | 线程窗口的最近使用缓存连同游标一起保留；先画缓存再补增量；悬停与键盘选中时预取 |
| 冷启动 ≤ 400 ms | 宿主常驻，界面只是连接；先恢复上次的本地缓存；非首屏功能延迟加载 |
| 宿主低占用 | 单写者；按节拍批量提交；命令实时输出走内存环缓冲绕开事件库；所有缓冲有界；空闲会话关闭进程 |
| 画面低延迟 | 本地浏览器查看器零拷贝托管 Chromium `CALayerHost`；视频录制与回落路径硬件编码、不使用 B 帧、只留最新帧 |
| 画面不空耗 | 不上屏窗口标为遮挡；无观看端且无录制时不编码 |
| 流量与内存预算 | 有界窗口；快照不带正文；展开才订阅；大帧按需裁剪 |

### 20.2 基准与守护

- 关键路径埋点，性能测试读取这些埋点而不是墙上时间。
- 界面基准用回放智能体驱动，不消耗订阅额度，结果可复现。
- 画面基准用 `ResizeBenchmark` 与 `BrowserEndToEndTests` 量出尺寸切换、图层就绪与端到端输入延迟。
- 比较两个版本时在同一台机器上交替运行，让环境漂移同时落在两边；单次孤立运行的数字不作为依据。
- 守护项：固定样本的线级字节数、时间线重排次数、解析吞吐量与调整尺寸无黑边帧回归；引擎单条命令耗时不随常驻线程数增长（`VEIL_PERF_BASELINE=1` 的 `decideCostDoesNotGrowWithResidentThreads`，1k 与 20k 线程之比须小于 5 倍）。

## 21. 可观测性、更新与发布

- **日志。** 系统统一日志（`os.Logger`），按子系统 `com.veildawn.veil.*` 与类别划分；关键路径有埋点。
- **协议追踪。** 每个智能体会话可写 NDJSON 追踪，异步写入并轮转。同步写入会在慢磁盘上拖住事件循环。
- **诊断包。** 一键导出：版本、设置摘要、体检结果、最近的日志与追踪。导出前脱敏，内容与路径默认不包含。
- **零遥测。** 遵守需求 `G7` 与 `SEC-01`：不收集、不上报任何遥测数据或自动崩溃上传；问题诊断仅由用户主动导出本地诊断包。
- **Mac 发布。** Developer ID 签名、强化运行时、公证，Sparkle 自动更新。
- **宿主的更新交接。** 更新应用意味着要替换正在运行的守护进程，而它持有智能体子进程。策略：有回合在运行时不强制重启，提示"N 个智能体在运行，将在空闲时完成更新"；用户也可以选择立即重启，被中断的回合按 §6.6 恢复。
- **Debug 宿主交接。** 编译只生成宿主输入的指纹。正常启动 Debug 应用时，内嵌的 `veild --development` 只与同一数据目录、同一端点下的开发宿主协调。指纹相同或构建较旧时复用现有进程。较新的不同构建等待回合、队列、审批、设置、打开的浏览器页和未完成的副作用清空后，由原宿主自行退出。任何宿主都要先独占数据目录并绑定端点，才能恢复数据库和处理遗留进程。指定 `VEIL_SOCKET` 或运行截图、预览时跳过自动启动。此流程不注册或替换登录项。
- **智能体清单的更新。** 清单内置于 `VeilToolchain/Manifest.swift`，随版本校验与发布。
- **浏览器内核的更新。** `veil-browser.app` 随应用版本发布，与应用统一签名与公证；运行中的页面在下次打开时使用新版本。

## 22. 测试策略

| 层 | 方法 |
| --- | --- |
| 领域决策 | `decide` 是纯函数，用表驱动的单元测试覆盖，包括每条终止路径上的了结逻辑 |
| 适配器 | 录制的真实协议帧经真实的适配器、命令处理器与投影重放；按智能体与 CLI 版本归档；§7.10 的陷阱逐条有用例 |
| ACP 配置档 | 覆盖 `Antigravity`、`Kiro`、`Grok Build`、`Kimi Code`、`Devin` 5 家配置档与能力声明测试 |
| 工具链 | 归属判定用构造的目录结构做表驱动测试；安装与更新流程对着假的安装脚本测试状态机；清单与版本策略有正反用例 |
| 编排（M2） | 角色解析与回退链的表驱动测试；委派的权限取最小值；流水线运行器在每个阶段后重启并恢复 |
| 协议 | 线级样本的黄金文件；schema 指纹握手（不同指纹拒绝）；操作表一致性与路由完整性（`RoutesTests`）；字节预算 |
| 注意力路由 | 对照需求 §5.1 的矩阵逐格断言（`AttentionTests`） |
| 画面 | 控制权状态机的表驱动测试；浏览器控制层端到端测试（`BrowserEndToEndTests`、`BrowserRecordToolTests`、`SurfaceViewerTests`）；M3 接入 Android 与 iOS 设备探测冒烟 |
| 端到端 | 回放智能体 + 真实宿主 + 客户端运行时，覆盖发消息、审批、切换、浏览器接管与录制 |
| 界面 | 时间线、Diff、Markdown、标签、查看器等组件测试与性能基准 |
| 国际化 | `Scripts/check-i18n.py` 硬编码字符串扫描、双语翻译完整性、占位符与错误码覆盖校验 |
| 等待 | 测试等异步结果用 `VeilTestSupport` 的 `waitUntil` 轮询条件，不用固定时长的 `Task.sleep` |
| 真机手测清单（M3） | iOS 与 Android 真机的画面与接管按清单手测 |

## 23. 技术风险与 M0 验证项

M0 的目的是在投入大规模开发前，用最小原型回答下面这些问题。每项都要有实测数据与明确的结论。

| 编号 | 验证项 | 要回答的问题 | 不达标时的退路 |
| --- | --- | --- | --- |
| V1 | Codex 适配 | 用 Swift 实现 JSON-RPC 客户端与类型生成，跑通一个含审批、停止、重启后恢复的完整回合，至少覆盖两个 CLI 版本（已验证落地） | — |
| V2 | Claude 控制协议 | §7.5 的参数与控制消息在真实 CLI 上是否如文档所述；审批与提问能否经 stdio 往返（已验证落地） | 改走 `claude-agent-acp` |
| V3 | ACP 五家 | 通用适配器加配置档能否跑通 `agy`、`kiro-cli`、`grok`、`kimi`、`devin`；各家的会话模式、模型选择、插话行为是否与配置档一致（已验证落地） | 为偏离规范的那一家写专门的子类 |
| V4 | 系统指令注入 | 三种注入点（§7.2）下，主模型是否稳定地按编排指令调用委派工具；ACP 智能体经 MCP 的 `instructions` 是否生效 | 对 ACP 智能体只用首回合上下文；必要时限定可作主模型的智能体 |
| V5 | 时间线渲染 | 一万条目、三路并发流式输出，在 120 Hz 屏幕上是否达标 | 列表改用 AppKit 承载 |
| V6 | 守护进程 | 由登录项启动的守护进程访问受保护目录时的授权归属；登录 shell 环境解析的成功率 | 引导用户授予完全磁盘访问；改进环境解析的回退 |
| V7 | 工具链 | 官方安装脚本在伪终端里非提权运行是否顺利；归属判定在常见安装方式下是否准确；登录流程能否只靠被动探测判断完成（已验证落地） | 对有问题的那一家降级为"显示命令，由用户在终端执行" |
| V8 | 安全通道 | *（已随开源单机定位裁剪，本机仅用 Unix 域套接字 + UID 校验）* | — |
| V9 | 中继 | *（已随开源单机定位裁剪）* | — |
| V10 | 推送闭环 | *（已随开源单机定位裁剪，改为 macOS 本地通知）* | — |
| V11 | iOS 模拟器画面 | 在当前 Xcode 上辅助进程能否拿到帧并注入多点触控；端到端延迟；Xcode 小版本更新后是否仍然可用；Xcode 的 MCP 服务端对外部智能体开放了哪些模拟器工具 | 降级为截图轮询；智能体侧改用 Xcode 的 MCP 工具（若开放） |
| V12 | Android 画面 | scrcpy 协议的 Swift 实现；H.264 直通到 Mac 查看器解码；`adb reverse` 的稳定性 | — |
| V13 | 内嵌浏览器内核 | CEF Alloy 原生合成层在 macOS 上能否零拷贝交出 `CALayerHost` 并接入按需 VideoToolbox H.264；缩放不黑边；输入法组合输入；CDP 通道（已验证落地，CEF 150.25.31） | 退回 CDP 截屏视频流 |
| V14 | 远程画面流全链路 | *（已随开源单机定位裁剪，本机直走 `CALayerHost` / Unix 套接字）* | — |
| V15 | 设备端模型 | 守护进程里能否调用设备端模型；在不同地区与设置下的可用性 | 改由 Mac 客户端调用；规则化退路 |
| V16 | APFS 克隆依赖目录 | 对常见依赖目录做克隆后构建是否正确 | 默认关闭，只对显式声明的目录启用 |
| V17 | iOS 真机通道 | 经 Xcode 的设备通道能否取得屏幕的 H.264 流并注入触摸；在哪些 iOS 版本上成立；与 Device Hub 屏幕视图互斥时的表现；公开的 `devicectl` 截图与录屏能否作为降级的画面源 | 降级为 USB 采集加测试运行器；再降级为截图轮询 |
| V18 | 浏览器控制层 | 无障碍树加布局快照生成语义快照的耗时与体积（1,000 与 10,000 个节点的页面），与隔离环境脚本方案的对比；引用在导航、路由切换、局部重渲染后的失效判定是否可靠；弹窗、对话框、文件选择、下载、权限请求能否全部转成回执；无窗口下页面的定时器、动画帧与对话框行为；接管时进行中动作的收尾；随流元数据与画面帧的对齐误差；智能体在浏览器调用被硬停止拒绝后的表现（见[浏览器智能体控制层设计](./03-browser-agent-layer.md) §6.1） | 快照改用脚本方案；对不守规矩的智能体改为接管即中断回合 |

## 附录 A 依赖清单

原则：依赖尽量少；每个依赖有明确的替换路径；安全关键路径不引入第三方加密实现。

| 用途 | 选型 | 备注 |
| --- | --- | --- |
| 数据库 | GRDB.swift（SQLite，7.12.x） | 宿主的事件库与投影 |
| 线级编码 | swift-protobuf（1.41.x） | 生成代码入库，`Scripts/check-proto.sh` 校验 |
| Markdown / 终端 / Diff | 原生 Swift 自实现（`VeilKit`） | `VeilUI/Markdown.swift`、`DiffViews.swift`、`TerminalMetalRenderer.swift`、`VeilClientRuntime/TerminalEmulator.swift`、`CVeilPTY` |
| 加密 | CryptoKit（系统） | 内容哈希、凭据封装等系统原语 |
| 网络 | Network.framework、URLSession（系统） | 本机 Unix 套接字与本地回环 HTTP |
| 媒体 | VideoToolbox、AVFoundation、QuartzCore（系统） | 按需 H.264 编解码、`CALayerHost` 托管与显示 |
| MCP 服务端 | 原生 Swift 自实现（`VeilHostServices`） | 回环 HTTP MCP 服务端、stdio 桥接与入站代理 |
| 命令行 | swift-argument-parser（1.8.x） | `veil` |
| 自动更新 | Sparkle | Mac 发布版本 |
| 情境提示 | TipKit（系统） | — |
| Android 设备端（M3 规划） | scrcpy 服务端（Apache-2.0） | 固定版本，随应用分发 |
| iOS 设备与模拟器通道（M3 规划） | Xcode 的 CoreSimulator、SimulatorKit、CoreDevice | 运行时从用户的 Xcode 加载，不分发 |
| 浏览器内核 | CEF 150.25.31（BSD，OBS Project 7871 构建）及其包含的 Chromium | 内置在 `veil-browser.app` 中统一签名分发；胶水层为 C++ 与 Objective-C++ |

## 附录 B 术语

| 术语 | 含义 |
| --- | --- |
| 宿主 | 运行在 Mac 上的 `veild`，以及它所拥有的机器、凭据、工作区与状态 |
| 客户端 | 连接到宿主的界面：Mac 应用、`veil` 命令行 |
| 线程 | 一项任务的持久对话与工作历史 |
| 回合 | 一次"用户输入 → 智能体工作"的循环 |
| 条目 | 时间线上的一个元素 |
| 智能体实例 | 一个已配置的智能体，含认证模式与设置 |
| 驱动 / 适配器 | 某类智能体的接入实现 / 把其原生协议翻译为 Veil 操作与事件的边界 |
| 配置档 | 通用 ACP 适配器针对某一家智能体的声明式差异 |
| 会话 | 挂在线程上的智能体运行时，可停放与恢复 |
| 编排器 | 主模型 + 角色表 + 委派工具的组合 |
| 角色 | 一类任务及其子模型配置 |
| 命令处理器 | 宿主引擎中串行决策的组件 |
| 检查点 | 以隐藏 Git ref 保存的工作区快照 |
| 运行时请求 | 需要人决定的事：审批、提问、关卡、切换建议、浏览器交接/权限/访问闸门 |
| 关卡 | 流水线中的人工确认点 |
| 交接 | 跨智能体切换时传递给新会话的上下文 |
| 实时画面 | 宿主持有的浏览器页面，以及规划中的 iOS / Android 模拟器或真机画面 |
| 任务空间 | 浏览器里属于某个线程的智能体的一组页面，与用户自己的页面隔离。浏览器的控制权以它为单位 |
| 页面来源 | 页面是智能体打开的还是人打开的。决定智能体能否关闭它，以及完成时是否保留 |
| 回执 | 一个动作立刻观察到的事：导航、弹出的页面、对话框、下载。不等于业务结果 |
| 硬停止 | 人显式控制期间或任务结束后，浏览器工具只返回错误码与一句指引的状态。智能体不得重试或绕行 |
| 续跑回合 | 人交还画面后，宿主替等待中的线程发起的一条回合 |
| 叠加层 | 查看器在画面之上绘制的控制状态光晕、智能体光标与动作说明。不属于页面，也不在视频帧里 |
| 控制者 | 当前有权向某个画面发送输入的智能体或查看窗口 |
| 清单 | 内置的智能体元数据：版本策略、官方安装与更新命令 |
| VP | Veil 本机应用协议（经 Unix 域套接字或进程内传输承载） |
