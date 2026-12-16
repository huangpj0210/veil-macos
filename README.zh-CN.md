# Veil

[English](./README.md) | **简体中文**

**面向 macOS 的开源单机原生多智能体开发控制台。**

**0.1.0** · [Apple Silicon](https://github.com/veildawn/veil-macos/releases/download/v0.1.0/Veil-0.1.0-arm64.dmg) · [Intel](https://github.com/veildawn/veil-macos/releases/download/v0.1.0/Veil-0.1.0-x86_64.dmg) · [SHA256SUMS](https://github.com/veildawn/veil-macos/releases/download/v0.1.0/SHA256SUMS)

在 Mac 上通过常驻后台的本地守护进程（`veild`）并行驱动多个编码智能体。全栈原生 Swift（`SwiftUI` + `AppKit`）构建，纯本地运行、零云端中继、零遥测、无商业订阅与账号体系绑定。

- **运行环境**：macOS 14+ · Apple Silicon（`arm64`）和 Intel（`x86_64`）
- **技术栈**：Swift 6 · Protobuf（基于 Unix 域套接字的 `VP` 协议）· SQLite（`GRDB`）· CEF Alloy（`CALayerHost`）
- **开源协议**：[Apache-2.0](./LICENSE)

---

## 为什么做 Veil？

同时使用多家编码智能体时，常见工作流很容易失控：

- **注意力被撕碎**：多个终端和浏览器标签页分散了审批、提问与完成状态，很难一眼看清谁在等你。
- **切模型丢上下文**：想用规划能力强的模型定方案、换编码强或性价比高的模型实现，往往意味着重开会话、丢失仓库上下文。
- **验证与接管割裂**：智能体改完代码后需要人手动切到浏览器核对；智能体自己跑浏览器时，人又看不到它在点哪里，遇到登录或验证码也难以即时接手。
- **CLI 维护门槛高**：同时安装、登录、隔离多账号并维护 5–10 个官方智能体 CLI 的版本与 `PATH`，既繁琐又容易出错。

Veil 以本地守护进程 `veild` 作为唯一事实来源，通过原生桌面应用 `Veil.app`、命令行工具 `veil` 与内嵌智能体浏览器 `veil-browser.app` 形成完整的本地闭环。

---

## 核心特性

### 从对话到交付

从首页创建任务，或把已有对话转为任务，保留历史、工作区和代码改动。在看板上查看进度、处理阻塞，交付时直接查看变更、要求修改或验收。

### 内置 10 家智能体适配器（+ 回放驱动）

Veil 直接运行**未经修改的官方 CLI**（自带订阅或密钥）：支持原生控制协议的智能体走原生适配器，其余走通用 ACP 适配器加声明式配置档；智能体原生不支持的能力诚实隐藏，不以应用层模拟。

| 智能体 | CLI 可执行文件 | 接入协议 | 说明 |
| --- | --- | --- | --- |
| **Claude Code** | `claude` | 原生无头 `stream-json` | 支持审批交互、思考/模型选项与实例隔离 |
| **Codex** | `codex` | 原生 `codex app-server`（JSON-RPC） | 支持原生审批、服务档位、推理强度与额度查询 |
| **ZCode** | `zcode` | 原生 `app-server` / `stream-json` | 按实例隔离配置与登录态，支持官方套餐与自定义通道 |
| **Pi** | `pi` | 原生 `pi --mode rpc` | 支持多提供方认证与流式 RPC |
| **OpenCode** | `opencode` | 原生 `opencode serve`（HTTP + SSE） | 支持模型目录、流式事件与用量读取 |
| **Antigravity** | `agy` | ACP（`agy acp`） | 支持模型族、思考强度与动态模式 |
| **Kiro** | `kiro-cli` | ACP（`kiro-cli acp`） | 支持被动模型目录拉取与 `whoami` 状态校验 |
| **Grok Build** | `grok` | ACP（`grok agent stdio`） | 支持原生 MCP 与图片输入 |
| **Kimi Code** | `kimi` | ACP | 支持多区域登录与目录采集 |
| **Devin** | `devin` | ACP | 支持 `in-process` 执行模式 |
| **Replay** | `replay` | 内置合成驱动 | 离线确定性回放，用于测试与演示 |

### 以守护进程为中心的本地架构（`veild`）

- **守护进程独立运行**：`veild` 作为登录项（`LaunchAgent`）在后台常驻。关闭 `Veil.app` 窗口或退出应用，都不会中断正在执行的智能体线程。
- **统一本机协议（`VP`）**：`Veil.app` 与 `veil` 命令行通过本地 Unix 域套接字（目录 `0700` 权限 + 对端 UID 校验）和 Protobuf 分帧通信，行为完全一致。
- **事件溯源与可恢复状态**：命令经无 I/O 的纯函数 `decide` 决策后，将事件、读模型与待执行副作用在同一 SQLite（`GRDB`）事务中原子提交，支持崩溃恢复与订阅断点续传。

### 并行开发与注意力路由

- **每线程独立 Git worktree**：在同一项目内并行开启多个线程，各自拥有隔离的 `git worktree`；也支持无项目的临时线程（scratch），并可原地转为项目。
- **统一注意力收件箱与看板**：所有审批、提问与接管请求集中汇聚在**需要你**栏目、**看板**视图与可交互的 macOS 系统通知中；在任一入口处理，其余入口同步安静。
- **分栏对照视图**：同一窗口内并排查看并操作两个线程。
- **统一四档运行模式**：`受监督` / `自动接受编辑` / `自动` / `完全访问`，按各家原生能力真实映射并明示降级。
- **会话内无缝切换**：同一线程和 worktree 内随时切换智能体或模型，自动完成上下文交接，切回原智能体时可恢复原生会话。

### 内嵌智能体控制浏览器（`veil-browser.app`）

基于 CEF（Chromium Embedded Framework）Alloy 与 `CALayerHost` 零拷贝合成，将实时页面直接呈现在 Mac 右侧检查器面板中：

- **按线程隔离任务空间**：不导入日常个人浏览器登录态，个人隐私标签页对智能体完全不可见。
- **语义快照与元素定位**：智能体基于结构化页面快照与语义定位器操作页面，而不是脆弱的盲点坐标。
- **无侵入查看器叠加层**：智能体光标、元素高亮与控制状态光晕通过 Core Animation（`30 fps`）绘制在 Mac 查看器叠加层中，绝不向被测页面注入 DOM 元素，也不污染视频帧。
- **一键接管与交还**：遇到登录弹窗、支付或反自动化验证时，点击**接管**即可由人工操作——接管期间智能体被硬阻断，无法读取快照、截图或控制台/网络日志；完成后点击**交还**即可续跑。
- **视觉标注与录屏**：支持在画面中圈选元素直接作为上下文芯片插入输入框，并支持页面操作录制。

### 完整的原生 Mac 工作台

- **Metal 加速集成终端**：基于 `CVeilPTY` 伪终端与 Metal 着色器 / 字形图集实现的高帧率内嵌终端。
- **工作区文件、Diff 与检查点**：文件树浏览、轻量文本编辑、图片预览、内联 Diff 审阅面板以及基于隐藏 Git ref 的检查点与一键回滚。
- **MCP 工具中心**：统一管理外部 MCP 服务（stdio/HTTP、JSON 导入、兼容目录）及宿主内置协作 MCP 工具（`veil_thread_read`、`veil_wait_start`、`veil_task_*`、`veil_schedule_*`、`veil_share`、`veil_secret_exec` 与浏览器控制工具）。
- **定时任务与多账号隔离**：支持一次性或周期性自动化线程任务、同驱动多实例独立环境隔离与本地用量面板。
- **十分钟上手引导与工具链管理**：自动探测登录 shell `PATH` 中的官方 CLI，执行安装/登录/更新前完整展示命令并尊重 Homebrew/npm/版本管理器归属。
- **中英双语界面**：完整覆盖简体中文与英文（`2,400+` 条本地化词条，由检查脚本自动校验）。

---

## 架构与目录结构

```
+-------------------------------- Mac (宿主) ---------------------------------+
|                                                                             |
|   Veil.app (SwiftUI + AppKit)                  veil CLI                     |
|   窗口 · 菜单栏 · 检查器面板                   脚本化 VP 客户端             |
|               |                                  |                          |
|               +------ 基于 Unix 套接字的 VP -----+                          |
|                                 |                                           |
|   +----------------------- veild (LaunchAgent) ------------------------+    |
|   |  RPC 网关 · 命令处理器 · SQLite 事件存储 (GRDB)                    |    |
|   |  智能体适配器 · 工具链 · 工作区 (Git / Worktree / PTY)             |    |
|   |  宿主 MCP 服务 · 调度器 · 注意力路由 · 实时画面服务                |    |
|   +------+-------------------------------------+-----------------------+    |
|          | stdio / HTTP+SSE                    | 本机 IPC / CALayerHost     |
|          v                                     v                            |
|   官方智能体 CLI                         veil-browser.app (CEF Alloy)       |
|   (内置 10 家驱动 + replay)                                                 |
+-----------------------------------------------------------------------------+
```

### 目录说明

| 路径 | 说明 |
| --- | --- |
| `Apps/VeilMac` | 原生 macOS 桌面应用（`SwiftUI` + `AppKit`），仅允许依赖 `VeilKit` |
| `Apps/VeilHost` | `veild` 后台守护进程入口（`LaunchAgent`） |
| `Apps/VeilCLI` | `veil` 命令行客户端 |
| `Apps/VeilBrowserHost` | C++/Objective-C++ 编写的 CEF Alloy 浏览器内核宿主（`veil-browser.app`） |
| `Packages/VeilKit` | 客户端共享包：`VeilProtocol`、`VeilTransport`、`VeilClientRuntime`、`VeilUI`、`VeilMedia` |
| `Packages/VeilHostKit` | 宿主专用包：`VeilEngine`、`VeilProviders`、`VeilWorkspace`、`VeilToolchain`、`VeilSurfaces`、`VeilHostServices`、`VeilSystem`、`CVeilPTY` |
| `Proto/` | Veil 协议（`VP`）的 Protobuf 定义 |
| `Scripts/` | 构建与检查脚本（`build-browser.sh`、`check-architecture.sh`、`check-i18n.py`、`check-proto.sh`、`gen-proto.sh`） |
| `docs/` | 完整的[需求设计](./docs/01-requirements.md)、[技术架构](./docs/02-architecture.md)与[浏览器控制层设计](./docs/03-browser-agent-layer.md) |

---

## 安装 Veil

从 [GitHub Releases](https://github.com/veildawn/veil-macos/releases) 下载对应的 DMG。Apple Silicon 选 `arm64`，Intel 选 `x86_64`。打开镜像，把 Veil 拖入「应用程序」。

安装 0.1.0 后，通过 **Veil → 检查更新** 查找新版本。应用只在手动检查时访问 GitHub Releases。确认安装后，Sparkle 验证签名并优先下载差分包。没有适用的差分包或差分更新失败时，会下载完整 DMG。安装会重启 Veil 和已启用的后台服务，请先完成运行中的任务。

## 从源码构建

### 环境要求

- **macOS 14+**，支持 **Apple Silicon 和 Intel**
- **Xcode**（含 **Swift 6** 工具链）
- **Homebrew 构建工具**（用于生成应用工程与编译浏览器内核）：

```bash
brew install xcodegen cmake ninja
```

*(若需重新生成 `Proto/` 下的协议代码，请额外安装 `protobuf` 与 `swift-protobuf`。)*

### 常用构建与检查命令

编译 Swift 包、守护进程与命令行工具，并运行测试和架构检查：

```bash
make build   # 编译 VeilKit、VeilHostKit、veild 与 veil
make test    # 运行 VeilKit 与 VeilHostKit 单元测试
make check   # 运行架构边界、国际化词条与 Protobuf 一致性检查
```

编译内嵌 CEF 浏览器内核并构建完整的 `Veil.app`：

```bash
make browser # 拉取经 SHA-256 校验的 当前架构的 CEF 二进制并编译 .build/browser/veil-browser.app
make app     # 通过 XcodeGen 生成 Veil.xcodeproj 并构建 Veil.app
```

启动隔离的开发态守护进程（数据放在 `/tmp/veil-dev`，不触碰 `~/.veil`）：

```bash
make run-host
# 在另一个终端执行：
eval "$(make cli-dev)"
.build/debug/veil status
```

### `veil` 命令行速览

`veil` CLI 与 `Veil.app` 共用同一套本地协议（`VP`）：

```bash
veil status                                   # 查看宿主状态、运行中线程与智能体就绪情况
veil agents list --refresh                    # 探测已安装的官方 CLI、版本与可用模型
veil project add .                            # 将当前目录注册为 Veil 项目
veil thread start --worktree "修复鉴权测试"    # 在独立 worktree 中发起新线程
veil doctor                                   # 运行宿主与本机环境诊断
```

执行 `veil --help` 查看完整子命令列表（`approve`、`deny`、`git`、`workspace`、`wait`、`window`、`share`、`task`、`schedule`、`secret`）。

---

### 打包与发布

本地运行 `Scripts/package-dmg.sh arm64 0.1.0` 或 `Scripts/package-dmg.sh x86_64 0.1.0`，镜像输出到 `dist/`。两个架构共用生成的工程和浏览器目录，在同一工作区中请依次执行。

CI 只生成临时签名测试包。正式分发时，在已登录 Xcode 且有云端 Developer ID 权限的 Mac 上设置团队变量 `VEIL_TEAM_ID`。完成构建后依次执行 `Scripts/distribute.sh arm64 0.1.0` 和 `Scripts/distribute.sh x86_64 0.1.0`。如果公证仍在处理中，稍后在原命令末尾加上第三个参数 `export` 重新导出。

运行 `Scripts/prepare-release.sh 0.1.0` 校验两个架构的公证结果，生成 Sparkle 签名清单，并在有上一正式版时尝试生成差分包。把输出目录里的全部文件上传到同一个 `v0.1.0` GitHub Release，上传完成后再发布为最新版。妥善备份保存在仓库外的 `~/.config/veil-release/ed25519` 更新私钥。派生版本需要在 `project.yml` 配置自己的 `SUPublicEDKey`，并在构建时设置 `GITHUB_REPOSITORY=owner/repo`。

## 设计原则与合规边界

- **纯本地、零遥测**：对话记录、终端输出、浏览器任务空间与凭据始终保留在本机，不连接任何 Veil 云端服务。
- **仅运行官方未修改 CLI**：直接调用各厂商官方分发的 CLI，所有安装与更新命令执行前向用户完整展示。
- **不代管、不中转凭据**：不复制、不转售、不代理模型用量，也不提供跨同厂多账号的自动轮换。
- **严格的人机边界**：不向智能体开放原始 CDP 通道，不做反自动化绕过；人工接管实时画面后硬阻断智能体读取页面。

---

## 编排与设备

在工作流设置中配置主模型和角色预设。打开 Git 线程的协作菜单或流水线检查器，可运行带人工关卡的模板。审阅隔离工作树中的变更后再决定是否应用到父工作区。

设备面板提供基于 Xcode 和 Android SDK 的低帧率预览。智能体只能使用由 Veil 启动、用户明确交给当前线程的模拟器。实时视频、iOS 手势输入和真机智能体控制仍待完成。

[查看配置示例、验收方法与剩余工作](./docs/04-orchestration.md)

---

## 设计文档

- [设计文档总览](./docs/README.md)
- [01 需求设计](./docs/01-requirements.md)
- [02 技术架构设计](./docs/02-architecture.md)
- [03 浏览器智能体控制层设计](./docs/03-browser-agent-layer.md)

---

## 开源协议

本项目基于 [Apache License, Version 2.0](./LICENSE) 开源。
