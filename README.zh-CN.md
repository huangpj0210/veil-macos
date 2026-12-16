<div align="center">
  <img src="./Apps/VeilMac/Resources/Team.xcassets/HomeThread.imageset/HomeThread@2x.png" width="180" alt="">
  <h1>Veil</h1>
  <p><strong>为编程智能体打造的原生 Mac 工作台</strong><br>
  让多个智能体并行开发，需要时接手，完成后并排审阅。</p>
  <p><a href="https://github.com/veildawn/veil-macos/releases/latest"><strong>下载 macOS 版</strong></a> &nbsp; · &nbsp; <a href="#从源码构建">从源码构建</a> &nbsp; · &nbsp; <a href="./README.md">English</a></p>
  <sub>macOS 14+ &nbsp; / &nbsp; Apple Silicon 与 Intel &nbsp; / &nbsp; <a href="./LICENSE">Apache 2.0</a></sub>
</div>

## 一个仓库，两条线程

假设搜索页一刷新就丢失筛选条件。你可以请 **Codex** 修复 URL 处理逻辑，同时让 **Claude Code** 补上回归测试。为两条线程分别创建 Git 工作树，两个智能体就能在同一个仓库里并行修改，彼此不会覆盖对方的工作。

| 开发进展 | 你在 Veil 里可以做什么 |
| --- | --- |
| 智能体请求执行命令 | 在首页的「需要你」里批准或拒绝，然后回到另一条线程。 |
| 修复完成，等待验证 | 在该线程的 Chromium 浏览器里刷新页面。遇到登录步骤，点「接管」暂停智能体访问，登录后再点「交还」。 |
| 两边都可以审阅了 | 并排打开两段对话，分别查看代码差异。合并改动后，在内置终端运行新测试。 |

任何一段对话都能转为任务，在**看板**上跟踪。原有记录和工作区会一起保留，需要返工时，在原对话里提出修改就好。

## 开始使用

1. **安装 Veil。** 打开[最新发布页](https://github.com/veildawn/veil-macos/releases/latest)，Apple Silicon 选 `arm64`，Intel 选 `x86_64`。打开 DMG，将 Veil 拖入「应用程序」。
2. **连接智能体。** Veil 会检测已安装的命令行工具，并展示安装和登录命令。使用你已有的服务商账号或 API 密钥即可。
3. **打开项目。** 添加 Git 仓库，从首页新建线程。需要同时处理几项独立改动时，为每条线程选择单独的工作树。

已经在用 Claude Code 或 Codex？当前主分支支持预览本地对话，按需选择要导入的记录。

<details>
<summary><strong>支持的智能体与命令</strong></summary>

| 接入方式 | 智能体与可执行文件 |
| --- | --- |
| 原生协议 | Claude Code（`claude`）、Codex（`codex`）、ZCode（`zcode`）、Pi（`pi`）、OpenCode（`opencode`） |
| Agent Client Protocol | Antigravity（`agy`）、Kiro（`kiro-cli`）、Grok Build（`grok`）、Kimi Code（`kimi`）、Devin（`devin`） |

模型选项、权限和工具取决于各自的 CLI。在线程内切换智能体时，Veil 会交接上下文，保留原工作树。离线演示和测试可以使用内置的 Replay 驱动。

</details>

## 哪些数据留在 Mac 上

[桌面应用](./Apps/VeilMac)和[命令行客户端](./Apps/VeilCLI)通过 Unix 套接字连接到同一个本地服务 [`veild`](./Apps/VeilHost)。对话历史和任务状态保存在本机的 SQLite 数据库里。开启「登录时启动」，退出应用后智能体仍可继续运行。

Veil 直接调用服务商的 CLI。这些工具可能根据账号设置，将提示词、代码和工具输出发送给服务商。每条线程都有独立的[浏览器](./Apps/VeilBrowserHost)会话，与你日常使用的浏览器分开。

## 从源码构建

准备好支持 Swift 6 的 Xcode 和 Homebrew。在仓库根目录依次运行以下命令，构建 Swift 目标、运行测试与检查，最后打包 Mac 应用。

```sh
brew install xcodegen cmake ninja protobuf
make build
make test
make check
make app
```

首次运行 `make app` 会下载指定版本的 Chromium 框架、构建浏览器并生成 Xcode 工程。运行 `open .build/xcode/Build/Products/Debug/Veil.app` 打开调试版。

<details>
<summary><strong>启动独立的开发服务</strong></summary>

完成 `make build` 后，在一个终端运行 `make run-host`。数据存放在 `/tmp/veil-dev`，套接字位于 `/tmp/veil-dev.sock`。另开一个终端，进入仓库根目录后运行以下命令。

```sh
eval "$(make cli-dev)"
.build/debug/veil status
.build/debug/veil agents list --refresh
```

客户端代码在 [VeilKit](./Packages/VeilKit)，本地服务在 [VeilHostKit](./Packages/VeilHostKit)。修改[协议定义](./Proto)后，依次运行 `make proto` 和 `make check`。

</details>

<details>
<summary><strong>打包与发布</strong></summary>

分别为两种架构运行 [package-dmg.sh](./Scripts/package-dmg.sh)，传入架构名（`arm64` 或 `x86_64`）和不带 `v` 的版本号。两个架构共用暂存目录，请依次构建。

CI 产物采用临时签名。正式发布时，在具备 Developer ID 权限的 Mac 上设置 `VEIL_TEAM_ID`，用相同参数运行 [distribute.sh](./Scripts/distribute.sh)。两个应用都通过公证后，将版本号传给 [prepare-release.sh](./Scripts/prepare-release.sh)。上传全部产物后再发布。维护自己的分支发行版时，请配置独立的 Sparkle 密钥对、`SUPublicEDKey` 和 `GITHUB_REPOSITORY`。

</details>
