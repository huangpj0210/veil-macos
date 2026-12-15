# Veil 浏览器智能体控制层设计

> 状态：v0.2（2026-12-10）
> 配套文档：[需求设计](./01-requirements.md)、[技术架构设计](./02-architecture.md)。本文展开架构 §8.6、§10.3、§10.4、§10.9 里与浏览器有关的部分；两处不一致时以架构文档为准，并应回头修正本文。
> v0.2 对照参考：ChatGPT macOS v26.1201.41126（In-App Browser `iab` 与 bundled browser 插件 `api.json` / `browser-service.mjs`），见 §7。

## 目录

1. 概述与设计原则
2. 接管与完成
3. 动效
4. 元素解析
5. 智能体数据交互
6. M0 验证项与待决问题
7. v0.2 能力补齐：ChatGPT In-App Browser 对照与 Veil 增强

---

## 1. 概述与设计原则

Veil 内嵌 CEF（Chromium Embedded Framework），并在宿主侧用 Swift 实现一层面向智能体的控制层（`VeilSurfaces`，架构 ADR-13）。内核进程 `veil-browser` 只负责渲染、原生合成层输出、输入注入与内部 CDP 转发，不含业务逻辑；所有任务空间管理、语义快照、定位解析、动作校验、回执与人机交接策略都在宿主控制层内完成。

核心设计分成四个部分：

1. **接管与完成（§2）。** 以线程任务空间为单位管理控制权，支持隐式操作、显式接管、智能体发起交接、硬停止、交还续跑与显式完成。接管不立即中断回合，因为 Veil 的智能体在浏览器之外还有工作；宿主保证不空转、能续上。
2. **动效（§3）。** 叠加层属于查看器，不向被测页面注入任何元素，也不绘入视频帧。光标位置、动作说明与控制状态作为随流元数据下发，各端自己渲染；外观在"智能体控制"与"人控制"两套参数之间插值，显示类调用永不阻塞动作本身。
3. **元素解析（§4）。** 基于无障碍树与布局快照合并生成"带引用的缩进文本树"（同时覆盖控件状态、取值与由标签得到的名称），引用绑定文档身份并在文档替换后失效，不做模糊回退。
4. **智能体数据交互（§5）。** 采用 MCP 工具加声明式批量动作，不开放原始 CDP 通道，不做反自动化检测，也不引入在宿主执行的自由脚本运行时。错误码是稳定契约，非硬停止错误直接附带下一步所需的快照或候选列表。

## 2. 接管与完成

### 2.1 前提上的设计

- **任务空间绑定直接可知。** 每次浏览器工具调用都携带线程凭据，宿主直接知道哪个线程在使用哪个任务空间（架构 §8.6），无需从 shell 命令文本猜测或轮询状态。
- **编码智能体在浏览器之外还有工作。** 浏览器只是验证手段之一；人接管画面时，智能体可以继续完成代码、文档或测试等不依赖浏览器的部分。
- **多窗口观看与接管。** 接管者可以是 Mac 主窗口面板或独立浮动浏览器窗口中的人，因此需要追踪当前控制窗口与交接状态。
- **控制权由宿主裁决。** 内核只负责渲染与输入，是否放行智能体调用由宿主控制层裁决。

**使用闸门（SRF-08）。** 智能体能不能使用浏览器与设备由宿主设置决定，默认是"先询问"。项目可以在仓库的 `.veil/project.json` 里把这个默认收紧，例如 `"browser": { "access": "deny" }` 或 `"ask"`；项目配置随仓库分发，也可以被智能体修改，所以它永远不能放宽宿主设置、也不能免去首次确认。宿主设为允许而项目未收紧时不再询问；设为询问时，处于"完全访问"模式的线程直接放行（且不替低权限模式记忆授权），其他模式下每个项目第一次调用画面工具会产生一条 `surfaceAccess` 运行时请求，工具调用在原地等待，允许后把同意按项目记在这台宿主上，拒绝不记忆、下次仍会询问；显式设为"永不"时在任何模式下都直接拒绝。设备画面落地时复用同一闸门与 `device` 设置。

### 2.2 控制单位与状态

- **浏览器以任务空间为控制单位。** 一个线程的任务空间里所有页面共用一个控制者和一个 `epoch`。人接管其中一个页面，就是接管整个任务：登录、授权这类流程常常跨页面，按页面分别控制会让人和智能体在同一个会话里互相踩。
- **设备以单个画面为控制单位**，不变。
- 用户自己打开、不属于任何任务空间的页面没有智能体控制者，始终由人直接操作。

```swift
enum ControlHolder: Sendable, Equatable {
    case none
    case agent(ThreadID)
    case human(DeviceID?, hold: HumanHold)   // 交接刚发起、还没有设备动手时 DeviceID 为空
}

enum HumanHold: Sendable, Equatable {
    case implicit                     // 没有控制者时人直接操作，静默后自动释放
    case takeover                     // 人点了"接管"
    case handoff(RuntimeRequestID)    // 智能体或宿主请人完成一步
}

struct ControlState: Sendable {
    var holder: ControlHolder
    var epoch: UInt64                 // 每次进入或离开"人在控制"时加一
    var since: Date
}

enum SpaceLifecycle: Sendable { case active, ended(by: ControlActor) }
```

`epoch` 的含义是"智能体上次看过之后，画面可能被别人动过"。它在画面进入或离开"人在控制"、以及任务结束时加一。智能体自己在回合结束时释放、下个回合再取回，不加。这比"每次易主加一"更窄，省掉每个回合开头一次无谓的重新快照。

### 2.3 迁移

| # | 当前 | 事件 | 之后 | 说明 |
| --- | --- | --- | --- | --- |
| T1 | `none` | 智能体调用操作类工具 | `agent(T)` | |
| T2 | `none` | 人输入 | `human(D, implicit)` | 输入立即生效；`epoch` 加一 |
| T3 | `human(D, implicit)` | 人停止输入满 2 秒 | `none` | `epoch` 加一 |
| T4 | `human(D, implicit)` | 智能体调用操作类工具 | 等到 T3 发生再按 T1 处理 | 等待不超过本次调用的时限。`epoch` 已变，所以这次调用得到 `stale_snapshot` 和一份新快照；时限内人仍在操作则返回 `human_active`，可重试 |
| T5 | `agent(T)` | 人点"接管"（设备 D） | `human(D, takeover)` | `epoch` 加一；进行中的动作按 §2.4 收尾 |
| T6 | `agent(T)` | 智能体调用 `veil_browser_handoff` | `human(nil, handoff(R))` | 产生运行时请求 R，走注意力路由；`epoch` 加一 |
| T7 | `agent(T)` 或 `none` | 页面出现必须由人挑选或输入的界面（§2.9） | `human(nil, handoff(R))` | 宿主发起的交接，原因由宿主填写 |
| T8 | `human(_, takeover)` 或 `human(_, handoff)` | 智能体调用任何浏览器工具 | 不变 | 拒绝，返回 `control_taken`（硬停止）。只读工具同样被拒绝，见 §2.5 |
| T9 | `human(_, takeover)` 或 `human(_, handoff)` | 人点"交还" | `none` | `epoch` 加一；交接的运行时请求随之了结；按 §2.6 判定是否续跑 |
| T10 | `human(D, takeover)` | 查看器关闭，或设备 D 断开 | `none` | `epoch` 加一；不自动续跑 |
| T11 | `human(D1, _)` | 另一窗口 D2 上的人点"接管" | `human(D2, takeover)` | 原窗口显示"由其他窗口控制" |
| T12 | `agent(T)` | 线程 T 的回合结束（完成、中断或失败） | `none` | `epoch` 不变 |
| T13 | 任意 | 智能体调用 `veil_browser_finish`，或人点"结束任务" | `none`，生命周期变为 `ended` | `epoch` 加一，见 §2.7 |

- 智能体在控制时，人的输入不生效，查看器显示"由某某控制中"与"接管"按钮（需求 §5.5）。
- 交接状态下，任何有"完全"范围的设备都可以直接操作，谁先动手就记谁。交接不会因为查看器关闭而结束，只有"交还"或人明确表示不处理才结束；后一种情况下智能体被告知这一步没有完成。
- 静默 2 秒是初值，在可用性测试里调整。
- 设备画面可能被多个线程用到。另一线程的智能体正在控制时返回 `surface_busy`（可重试），不属于硬停止。

### 2.4 进行中的动作怎么收尾

每个任务空间的操作由一个 actor 串行执行，批量调用里的步骤逐个进入。接管命令提交后，执行器依次做三件事：

1. 标记"已撤销"。批量里尚未开始的步骤不再执行。
2. 让正在执行的那个**原子步骤**跑完，最多等 1.5 秒。原子步骤指一次完整的手势（移动、按下、抬起）、一次填写、一次组合键。动作不会停在"按下还没抬起"。
3. 关闭智能体的输入闸门，打开人的。这之前人的输入排队等候，不丢弃。

被截断的批量调用返回已执行步骤的回执，外加 `stopped: { code: "control_taken", step: n }`，不附快照。

### 2.5 给智能体的返回

硬停止码有两个：`control_taken`（人在控制）与 `space_ended`（任务已结束）。

```json
{ "ok": false,
  "error": { "code": "control_taken", "hold": "takeover", "since": "2026-12-08T13:20:11Z" } }
```

同时附一段面向模型的说明。它是提示词，不是界面文案，按架构 §19.3 用带版本号的英文模板：

```
A person has taken control of this browser task. This is a hard stop: do not retry, and do not
use another browser or tool to get around it. Finish any work that does not need the browser,
then end your turn. You will be resumed automatically when control is returned.
```

规则：

- **硬停止的结果里只有这些。** 不带快照，不带页面内容，不带此前步骤之外的任何输出，避免模型顺着残留业务输出继续执行。
- **人显式控制期间，智能体什么都读不到。** 快照、截图、控制台、页面列表在 T8 状态下一律返回 `control_taken`。人接管往往是为了输入密码或验证码，这时让智能体继续读页面等于把这些内容交给模型。架构 §10.3 "只读工具不需要控制权"相应收窄为：在 `none`、`agent`、`human(implicit)` 下不需要。
- **人显式控制期间产生的控制台与网络记录不返回给智能体。** 交还之后的诊断从交还那一刻重新计起。
- `human_active`、`stale_snapshot`、`surface_busy` 不是硬停止，智能体可以按提示重试或重新规划（§5）。

### 2.6 线程一侧：不空转、能续上

接管**不立即中断回合**。智能体可以把手头不需要浏览器的工作做完。宿主保证两件事（BRW-17）。

**不空转。**

- 智能体的浏览器调用第一次被硬停止拒绝时，时间线记一条不打扰的条目（种类 `surface.agent_waiting`，即需求 §5.5 的"智能体在等待浏览器"）。
- 同一回合内被硬停止拒绝满 3 次，宿主中断这个回合，原因记为 `surface_control`，防止模型反复重试或绕行。

**能续上。**

- 只要本回合有浏览器调用被硬停止拒绝过，线程就记下"等待交还"。它是线程的派生状态，显示在"需要你"分组里，属于弱提示。
- 人点"交还"时：
  - 线程空闲且处于"等待交还"：宿主发起一条续跑回合。它走普通的发送路径，来源标记为 `surface_return`，在时间线上可见，计入审计。
  - 回合仍在进行，且适配器支持插话（`capabilities.steer`）：插入一句"浏览器已交还"。
  - 其余情况不做任何事，智能体下一次调用自然成功。
- T10（关闭查看器或断开连接）只释放控制权，不续跑。线程上的"等待交还"变成一个"继续"按钮，由人点。

续跑回合的消息模板：

```
[Browser control returned] The person has handed the browser task back. Page {label} was active
when they finished; look at it first, since they may have signed in, passed a check, or
navigated. Take a fresh snapshot, then continue the original task without repeating steps that
are already done.
```

`{label}` 是交还那一刻处于活动状态的页面。

**交接的有界等待。** `veil_browser_handoff` 不无限期挂起，因为各家智能体的 MCP 客户端对单次工具调用都有超时。

- 调用最多就地等 120 秒（可配置，须小于智能体一侧的工具超时）。期间人交还，工具返回 `{ returned: true, activePage, epoch }`，智能体接着干。
- 超时则返回 `{ returned: false }`，并说明"结束这个回合，交还后会被续跑"。线程同时记下"等待交还"。
- 交接本身是一条运行时请求，推送、跨设备撤回、审计都沿用现成的机制（BRW-12）。

### 2.7 完成

`veil_browser_finish({ keep })`，`keep` 是一组页面标签或 `"all"`，默认为空（BRW-16）。

1. 校验 `keep` 里的标签都存在。
2. 在 `agent` 打开且人未操作过的页面中，只留 `keep` 指明的页面。未标记的保留页标为 `deliverable`，避免后续自动导航覆盖。要保留已标记的交付或交接页，也要把标签写入 `keep`。人打开或操作过的页面一律保留。
3. 任务空间的生命周期变为 `ended`，控制权回到 `none`，叠加层淡出。
4. 留下的页面仍挂在线程的检查器里，人可以直接操作。
5. 返回回执：`{ closed: ["p1"], kept: ["p2"], preserved: 1 }`。

配套规则：

- **完成是这个回合里浏览器工作的终点。** 同一回合内再调用任何浏览器工具，返回 `space_ended`，促使模型确认任务确实完成后再收尾。
- **之后的回合可以重新开始。** 新回合开始、用户在当前回合插入新消息（steer），或人通过"交还"/"接管"显式重启时，任务空间回到 `active`（或首次调用任意浏览器工具时按新回合重新激活）。上次留下的页面里，人没有碰过的保持原归属与标签；人操作过的页面保留在线程与检查器中并保留标签，归属升格为 `user`（同时清除 `ephemeral`），智能体可继续查看和操作但不能自动关闭。
- **人点"结束任务"** 等价于由人发起的 `finish({ keep: "all" })`。智能体在当前回合随后的调用得到 `space_ended`，适用 §2.6 的不空转规则；若回合仍在进行，人仍可在工具栏点击"交还"（或通过插入新消息 / 新回合）重新交回控制权。
- **智能体没有调用完成时**，回合结束释放控制权，空间仍可继续使用（T12）。成功回合自动整理本回合新开的工作页，细则见 §5.8。人接管、正在输入或等待交还时跳过整理。
- **空闲回收。** 无人观看且 30 分钟没有操作的页面被冻结：释放渲染进程，保留地址，下次使用时重新加载。这是初值。
- 需要标记失败时，智能体在 `finish` 里带上 `outcome: "failed"` 与一句说明，供时间线与线程状态使用。

### 2.8 页面归属

| 来源 | 判定 | 智能体可以 | 完成时 |
| --- | --- | --- | --- |
| `agent` | 本线程的智能体用工具打开的页面，以及它的动作弹出的页面 | 操作、关闭 | 不在 `keep` 里就关闭 |
| `user` | 人在这个任务空间里打开的；人显式控制期间出现的；人交给这个线程的 | 操作，不能关闭 | 保留 |

- **判定从严。** 拿不准、来历不明的页面一律算作 `user`，确保不被智能体自动关闭。
- **人把页面交给线程。** 查看器里的"交给智能体"把页面移入该线程的任务空间，来源记为 `user`（BRW-10）。
- **用户自己的页面对智能体不可见。** 不属于本线程任务空间的页面不出现在 `veil_browser_pages` 里，标题与地址不进入任何工具结果（BRW-19）。

### 2.9 浏览器自己的提示

| 类别 | 例子 | 处理 |
| --- | --- | --- |
| 可以批准或拒绝的权限 | 通知、定位、摄像头、麦克风、剪贴板、本地网络、存储访问、窗口管理、本地字体、MIDI | 项目配置里声明过的按声明处理；否则产生一条运行时请求（批准或拒绝）。不转移控制权。触发它的动作在回执里注明 `permissionRequest`，智能体可以继续，也可以等结果 |
| 必须由人挑选或输入的 | 蓝牙、USB、串口、HID 的设备选择器；HTTP 认证；客户端证书 | 宿主发起交接（T7） |
| JavaScript 对话框 | `alert`、`confirm`、`prompt`、离开页面的确认 | 作为回执交给当前的控制者：智能体在控制就由它接受或取消，人在控制就显示给人 |

第一类权限通过宿主的运行时请求与注意力路由处理，批准权限无需将控制权整页移交给人。

### 2.10 在引擎里的落点

| 命令 | 来源 | 产生的事件 | 提交后的副作用 |
| --- | --- | --- | --- |
| `surface.control.takeover` | 查看器 | `SurfaceControlChanged` | 按 §2.4 收尾并切换输入闸门；通知所有观看端 |
| `surface.control.return` | 查看器 | `SurfaceControlChanged`；必要时 `ThreadResumeRequested` | 打开智能体的闸门；发起续跑回合或插话 |
| `surface.control.end` | 查看器 | `BrowserSpaceEnded`、`SurfaceControlChanged` | 关闭叠加层；更新线程状态 |
| 工具调用 `veil_browser_handoff` | 智能体 | `RuntimeRequestOpened`、`SurfaceControlChanged` | 注意力路由；启动有界等待 |
| 工具调用 `veil_browser_finish` | 智能体 | `BrowserPageClosed`（若干）、`BrowserSpaceEnded`、`SurfaceControlChanged` | 关闭页面 |
| 操作类工具被硬停止拒绝 | 智能体 | `SurfaceAgentRefused`（带本回合的累计次数） | 第一次时写时间线条目；达到上限时中断回合 |

- `decide` 仍然是纯函数：它只读投影里的控制状态、线程是否在运行、是否处于"等待交还"，然后给出事件与副作用意图。静默计时、动作收尾、闸门切换、关页面都在副作用执行器里。
- 控制状态的每次变化是事件，进审计日志（APR-05）。帧与单个输入事件不是事件。隐式控制的进入与离开各记一条，受 2 秒静默期约束，不会刷屏。
- 界面文案不过线：时间线条目只带种类与参数（谁、哪台设备、哪个画面），由各端本地化。

### 2.11 边界情形

| 情形 | 行为 |
| --- | --- |
| 宿主重启 | 控制状态从事件重建。未了结的交接请求仍在，状态恢复为交接；其余回到 `none`。所有引用失效 |
| 浏览器内核崩溃 | 按地址恢复页面，`epoch` 加一。智能体下一次调用得到 `engine_restarted`，需重新快照 |
| 人在接管期间打开了新页面 | 页面留在任务空间里，来源 `user`。交还后智能体可以操作它，不能关闭它 |
| 人在接管期间关掉了智能体的页面 | 允许。智能体交还后用旧标签调用会得到 `page_closed` |
| 会话内切换智能体（MA-20） | 任务空间属于线程，不属于会话。新会话沿用页面与标签，须先重新快照 |
| 委派的子线程、流水线阶段线程 | 各有自己的任务空间。父线程不能操作子线程的页面 |
| 线程回滚（`thread.rewind`） | 不回滚浏览器状态。任务空间的 `epoch` 加一，提示智能体重新观察 |
| 两台设备或两个窗口几乎同时点"接管" | 命令处理器串行处理，后到者按 T11 抢占先到者 |

## 3. 动效

### 3.1 原则

1. **叠加层属于查看器。** 不往被测页面里注入任何元素（BRW-11），也不画进视频帧。理由有四条：智能体的快照与截图不被污染；遵循显示器刷新率（如 Mac 上 120 Hz）；无论视频回落码率如何，光标始终锐利；本机可独立开关动效。
2. **动效只是提示，绝不拖慢动作。** 光标与说明的下发不阻塞动作，丢了也不重发。
3. **状态真实。** 光标只在真实的指针动作发生时移动；光晕只反映真实的控制状态（需求 §5.12）。
4. **尊重系统设置。** 减弱动态效果、降低透明度、低电量模式都要生效。
5. **独立视觉设计。** 控制状态用环境效果表达，外观在两套预设之间插值，光标旁带操作说明，视觉样式由 Veil 自行设计。

叠加层对浏览器与设备画面通用：智能体在模拟器上的点按与滑动同样产生光标与反馈。对应的需求是 BRW-11 与 BRW-18。

### 3.2 下发什么

控制层在执行动作时已经算出了动作点，把它连同控制状态作为**随流元数据**下发。它与画面帧走同一条媒体流、同一条时间轴，但不是视频数据。

```proto
message SurfaceOverlay {
  uint64 epoch          = 1;
  Controller controller = 2;   // NONE / AGENT / HUMAN
  string agent_ref      = 3;   // 智能体实例标识：客户端据此取名称与身份色
  string device_ref     = 4;   // 人在控制时的设备标识
  Hold   hold           = 5;   // IMPLICIT / TAKEOVER / HANDOFF
  Phase  phase          = 6;   // ACTING / IDLE / WAITING_HUMAN / ENDED

  oneof update {
    CursorTarget cursor = 10;  // 光标移向一个点
    Pulse        pulse  = 11;  // 一次性反馈：点击、滚动、按键
    ActionLabel  label  = 12;  // 这个动作在做什么
  }
}

message CursorTarget { string page = 1; float x = 2; float y = 3; ActionKind kind = 4; }
message Pulse        { string page = 1; float x = 2; float y = 3; ActionKind kind = 4; }
message ActionLabel  { ActionKind kind = 1; string text = 2; string target_role = 3; string target_name = 4; }
```

- 坐标是页面视口内 0 到 1 的归一化坐标，与输入坐标的约定一致（架构 §10.1）。
- 状态字段只在变化时下发；`cursor`、`pulse`、`label` 是事件，每个动作至多各一条。静止的画面不产生任何元数据。
- 新加入的观看端先收到一份当前状态，再收增量。
- **文案不过线。** 宿主只发动作种类（`ActionKind`：点击、填写、滚动、拖拽……）。智能体随动作给的 `label` 是内容，原样放在 `text` 里。没给时，客户端用自己的字符串目录按种类拼出默认说明，比如"点击"加上目标名称。
- **`text`、`target_name` 是不可信内容。** 它们来自模型和被测页面。客户端按纯文本显示，单行，截断到 40 个字符，不解析任何标记。

### 3.3 画什么

| 层 | 智能体在控制 | 人在控制 | 无人控制或已结束 |
| --- | --- | --- | --- |
| 边缘光晕 | 智能体的身份色，沿画面边缘缓慢流动 | 中性色，更细，静止 | 无 |
| 光标 | 显示，旁边是动作说明 | 隐藏。人用的是自己的指针或手指 | 隐藏 |
| 点击反馈 | 动作点上一圈向外扩散的环 | 无 | 无 |
| 状态胶囊 | "由某某控制中"与"接管" | "你正在控制"与"交还""结束任务"；其他窗口在控制时显示"由其他窗口控制中"与"接管" | 隐藏 |
| 环境点阵（P2） | 只在边缘一圈，很淡；光标经过处略亮 | 淡出 | 无 |

- 控制者变化时，各层参数在两套预设之间做约 400 ms 的缓入缓出过渡，而不是硬切：接管的那一瞬间，画面的"气氛"变了，人不用读字就知道现在归谁。
- 多个智能体并行时，每个智能体的光晕与光标取自己的身份色。人看一眼颜色就知道这块画面是谁在动。
- 环境点阵只铺在边缘，中间留空。被测页面的可读性优先于装饰。
- 侧栏线程行与检查器标签上的任务圆环沿用线程状态（需求 §5.11），不另造一套状态。

### 3.4 光标怎么动

- 收到 `CursorTarget` 后，光标从当前位置沿一条略带弧度的路径移到目标点。时长按距离取 `clamp(120 + 0.4 × 距离, 120, 480)` 毫秒，距离以查看器上的点为单位，曲线缓出。到达时播放点击反馈，约 280 ms。
- 智能体持有控制权但超过 1.5 秒没有新动作时，光标做幅度 2 点、周期约 2.4 秒的上下浮动，表示"还在控制，只是停着"。智能体不在控制时不浮动。
- 光标的位置只由动作驱动，不做预测，不补间到下一个尚未发生的目标。
- 以上数值是初值，随可用性测试调整。

### 3.5 与画面对齐

元数据比视频帧到得早：它不经过编码与解码。为了让光标"到达"与画面上"按钮被按下"对上：

- 每条元数据带着媒体时间轴上的时间戳。
- 查看器按画面的实际显示进度排程，让光标在对应那一帧显示时到达目标点，也就是提前一个移动时长出发。
- 画面静止、没有新帧可等时，最多等 100 ms 就直接播放。
- 排程失败的退路是立即播放。宁可略有错位，也不积压。

### 3.6 实现

- 叠加层是 `VeilUI` 里的共享组件，叠在视频图层之上，是独立的图层，不参与视频的合成路径。
- 光标、说明与状态胶囊是普通的 SwiftUI 视图。
- 光晕与点阵用 SwiftUI 的着色器效果实现，着色器函数用 Metal 着色语言写。这组接口在 macOS 14 及以上可用，正好匹配最低系统要求；循环边缘光晕在 `VeilUI/LayerAnimations.swift` 中以 30 fps Core Animation 实现。
- 动画时钟只在有东西要动时运行。静止状态下叠加层不重绘。

### 3.7 开关与降级

| 条件 | 行为 |
| --- | --- |
| 设置：环境动效关闭 | 光晕静止，没有点阵 |
| 设置：智能体光标关闭 | 不显示光标与说明；状态胶囊保留 |
| 设置：光标浮动关闭 | 停顿时光标静止 |
| 设置：任务圆环转动关闭 | 圆环静止，颜色仍表示状态 |
| 系统：减弱动态效果 | 光晕静止；光标不走路径，改为在目标点淡入；没有点击扩散环，改为一次短促的高亮；没有浮动 |
| 系统：降低透明度 | 光晕改为不透明的细描边 |
| 低电量模式，或查看器不可见 | 环境层停止渲染 |
| 画中画（SRF-10） | 没有叠加层。画中画只显示视频 |

以上四个设置项按设备保存。

### 3.8 预算

- 叠加层在 120 Hz 下每帧的 GPU 时间不超过 1 ms（Apple Silicon 的入门机型）。环境层的更新上限是 30 帧每秒。
- 叠加层的存在不得让视频图层掉帧。这一条进性能基准（架构 §20.2）。
- 每个动作的元数据不超过 200 字节。

### 3.9 截图与录屏

- 智能体的截图工具拿到的是内核出的画面，没有叠加层。
- 人在查看器里截图或圈选批注（SRF-07），默认也不带叠加层，交给智能体的上下文应当是页面本身。
- 录屏（SRF-10）可以选择是否把叠加层合成进去，供演示用。

## 4. 元素解析

CEF 只提供标准的 CDP，因此 Veil 的语义快照由宿主控制层自己生成。

### 4.1 数据来源

**主方案：无障碍树加布局快照。**

| 步骤 | CDP | 取什么 |
| --- | --- | --- |
| 语义 | `Accessibility.getFullAXTree`（每个 frame 一次，跨进程 iframe 走各自的会话） | 角色、名称、状态属性、取值、对应的 `backendDOMNodeId`、是否被忽略 |
| 几何与样式 | `DOMSnapshot.captureSnapshot`（带布局矩形，只要少数几个计算样式） | 每个节点的布局矩形、各文档的滚动偏移、`visibility`、`pointer-events` |
| 合并 | 在宿主里按 `backendNodeId` 连接 | 算出每个节点是否可见、是否在视口内 |

选它的理由：角色、名称与状态由内核按规范算好，不用在控制层重新实现一遍无障碍名称计算；两次调用都不在页面里执行脚本，页面感知不到。

**备选方案：在隔离的执行环境里用脚本生成。** 一次 `Runtime.evaluate` 走完 DOM，直接用 `getBoundingClientRect`、`checkVisibility` 判断可见性。往返少，但要自己实现名称计算，跨进程 iframe 得逐个执行。

两个方案输出同一种格式。选哪个由 M0 的实测决定（§6.1）：比的是 1,000 与 10,000 个节点的页面上的耗时与结果体积。

**实现记录（2026-12-09）：** 按主方案落地。实测发现 `DOMSnapshot.captureSnapshot` 的布局矩形是**设备像素**而非 CSS 像素，必须按页面缩放换算后再做视口判断，否则视口边缘的节点会被误判为视口外（曾导致视口范围的快照丢掉可见的按钮，整页范围则正常）。

### 4.2 文本格式

夹具页的目标输出：

```
[p1 "Veil probe fixture" | pages: p1*, p2 "Popup page" | epoch 7]
root
  heading "Veil probe fixture" [level=1]
  paragraph "Static page used to observe snapshot, locator and receipt behaviour."
  navigation "Primary"
    link "Home" [@1, href=/index.html]
    link "Open popup" [@2, href=/popup.html, newtab]
    link "Second page" [@3, href=/second.html]
  form "Sign in form"
    textbox "Email" [@4, value="user@example.com"]
    textbox "Password" [@5, password, value=•••]
    textbox "Note" [@6, multiline, value="hello\nworld"]
    combobox "Month" [@7, value="October"]
    checkbox "Remember me" [@8, checked]
    radio "Free" [@9, checked]
    radio "Pro" [@10]
    button "Save changes" [@11]
    button "Disabled action" [@12, disabled]
    button "Attachment" [@15, file]
  status "clicked 2"
  textbox "Rich editor" [@17, multiline, value="Edit me"]
  canvas "Chart canvas"
  heading "Shadow card" [level=3]
  button "Shadow button" [@18]
  iframe "Embedded frame" [@19]
    button "Frame clicked" [@20]
  button "Covered button" [@21]
  heading "Long list" [level=2]
  list
    listitem "Item 1"
    listitem "Item 2"
[more below: viewport 923 of 3241 px, scrollY 0. Scroll, or snapshot with scope=page]
```

这段文本是给模型看的，页头与提示用英文，带版本（架构 §19.3）。

行的文法：`角色 "名称" [@引用, 属性…]`。

- **角色**用内核给出的无障碍角色，小写。
- **名称**是无障碍名称，含由 `<label>`、`aria-labelledby` 得到的。只有一个文本子节点的元素把文本并到本行，不另起一行。
- **引用**只给可交互的节点，以及可以作为子树根的容器（iframe、表单、列表、表格、对话框）。
- **状态**是没有取值的标记：`checked`、`mixed`、`disabled`、`expanded`、`collapsed`、`selected`、`pressed`、`required`、`invalid`、`readonly`、`focused`。只在成立时出现。
- **取值**：`value="…"` 是当前值，`placeholder="…"` 是占位符，两者分开。
- **`covered`** 表示动作点被别的元素挡住，这是从布局快照的绘制顺序算出来的提示，点击时仍会实测一次。
- **链接**带 `href`，同源时写相对地址；会开新页面的带 `newtab`。
- **测试标识**：元素带 `data-testid` 时写 `testid=…`，并且可以用它定位。Veil 的浏览器主要用来验证用户自己的应用，测试标识是最稳的定位依据。

名称已经在行上，智能体可以直接写 `role=button[name="Save changes"]`，不必为每个节点额外印一遍稳定定位器。

### 4.3 节点取舍

- 被无障碍树忽略的节点、纯装饰的节点、没有名称也没有可交互后代的通用容器，不输出。
- 只有一个子节点的无名容器由子节点顶替。
- 连续的行内文本合并成一段。单段文本超过 200 个字符时截断，并注明省略了多少字符。
- 视口范围下，矩形与视口不相交的节点不输出；末行说明上方或下方还有多少像素的内容。
- 整页范围下，同类兄弟节点超过 30 个时只输出前 20 个和最后 2 个，中间写一行 `… 34 more listitem`。智能体需要中间的内容时用子树范围去取。
- 任何省略都要留下痕迹。"没显示"不等于"不存在"。

### 4.4 敏感取值

- 密码框的取值一律写成 `•••`，不论长度。
- `autocomplete` 标注为一次性验证码、信用卡号、安全码的输入框同样遮蔽。
- 遮蔽只影响快照。智能体仍然可以往这些输入框里填写它自己知道的值。
- 截图不做遮蔽，因为页面本来就不会明文显示密码。人显式控制期间智能体读不到任何东西（§2.5），这是第一道防线。

### 4.5 引用

- 写法 `@21`，按页面编号，从 1 递增，不复用。
- **身份**：页面、文档（frame 及其加载器编号）、`backendNodeId`。同一节点在后续快照里保持同一个编号。
- **失效**：所在文档被替换；节点已不在文档里；内核重启。失效的引用返回 `stale_ref`，并附一句"重新读取快照"。
- **不做模糊回退。** 引用失效时直接失败，不回退到按角色和名称猜测匹配，以免悄悄点中另一个同名节点。
- **不落盘。** 登记表在宿主内存里，宿主重启后全部失效。页面与标签是事件，引用不是。
- 智能体执行任意脚本（`veil_browser_eval`）之后，该页面的引用全部失效。普通动作不使引用失效。

### 4.6 定位器

| 写法 | 含义 |
| --- | --- |
| `@21` | 快照引用 |
| `role=button[name="Save"]`、`role=button[name~="Sav"]` | 角色加名称，精确或包含 |
| `text="Saved"`、`text=saved` | 页面文本，精确或忽略大小写的包含 |
| `testid=submit` | `data-testid` |
| `css=form#login button.primary` | CSS，穿透开放的影子 DOM |
| 结尾的 `>> nth=2` | 明确选第几个。只在智能体看过候选之后使用 |

- 不写前缀的字符串按 CSS 处理的做法不采用，前缀必须写明，避免把一句话误当成选择器。
- 必须恰好命中一个可用于该动作的元素。命中多个返回 `ambiguous_match`，附数量与前三个候选（角色、名称、是否可见、是否禁用）。
- 查找顺序：先顶层文档，再同进程的 iframe，再跨进程的 iframe，确保顶层结果与歧义判断不受子 frame 干扰。

### 4.7 动作前的检查与滚动

按动作种类执行可操作性检查，并在需要时自动滚动到视口内：

| 动作 | 连在文档上 | 可见 | 未禁用 | 可编辑 | 位置稳定 | 命中测试 |
| --- | --- | --- | --- | --- | --- | --- |
| 点击、双击、悬停 | 是 | 是 | 是 | — | 重算 | 是 |
| 拖拽 | 是 | 是 | 是 | — | 严格 | 是 |
| 填写、按键 | 是 | 是 | 是 | 是 | — | 否 |
| 选择下拉项 | 是 | 是 | 是 | — | — | 否 |
| 上传文件 | 是 | — | 是 | — | — | 否 |

- 检查语义：节点仍连在文档上；具有非零可见尺寸；未禁用（原生 `disabled` 或继承 `aria-disabled="true"`）；需要时可编辑；等待两帧动画后重算位置（拖拽等严格要求稳定的动作在位置变化超过 0.25 像素时报 `unstable`）；动作点命中测试结果为目标或其后代（否则报 `covered` 并附遮挡者）。
- 失败统一返回 `not_actionable`，子原因是 `hidden`、`disabled`、`covered`（附遮挡者）、`unstable`、`readonly` 之一。
- 滚动优先用内核的滚轮输入（距离不超过 120 像素发一个滚轮事件，否则分步缓动），滚不动时退到 `DOM.scrollIntoViewIfNeeded`。
- 指针动作先移动再按下，按下前重新确认可用状态与命中目标。第一个输入事件送达之前每 50 ms 重试（默认 3 秒时限），送达之后绝不重发手势。目标缺失且页面空闲 500 ms 时提前失败（返回 `no_match`）。
- 填写聚焦并全选后用真实输入插入文本，并在 250 ms 内核对取值。

### 4.8 范围与预算

| 参数 | 取值 | 默认 |
| --- | --- | --- |
| `scope` | `viewport`、`page`、`subtree`（带一个引用） | `viewport` |
| `detail` | `full`、`interactive`（只列可交互节点，保留层级） | `full` |
| `maxChars` | 结果的字符上限 | 12,000 |

- 超过上限时从后往前省略，末行写明省略了多少个节点，并建议改用子树范围。
- 快照期间有文档被替换就重拍，最多两次。
- 快照有 5 秒的时限。超时返回 `page_unresponsive`，不返回半截结果。

### 4.9 iframe、影子 DOM 与画布

- 同进程的 iframe 内联在 `iframe` 行下。跨进程的 iframe 经自动附加的会话分别取树，再拼进去。引用里记着所在的 frame，动作时坐标换算到顶层页面。
- 开放的影子 DOM 在无障碍树里本来就是展平的。CSS 定位器由控制层的脚本负责穿透。封闭的影子 DOM 只能靠无障碍树里露出来的部分。
- 画布、地图、富文本编辑器这类没有语义的界面，退到截图加坐标：动作接受视口内的 CSS 像素坐标，同样可以带说明。

### 4.10 接口草图

```swift
struct SemanticSnapshot: Sendable {
    let page: PageLabel
    let epoch: UInt64
    let text: String                   // §4.2 的文本
    let truncated: Truncation?         // 省略了什么
}
```

struct NodeRef: Sendable, Hashable {   // 登记表的键，不出宿主
    let page: PageLabel
    let document: DocumentID           // frame 标识 + 加载器编号
    let backendNodeID: Int
}

enum Locator: Sendable {
    case ref(Int)
    case role(String, name: String, match: NameMatch)
    case text(String, exact: Bool)
    case testID(String)
    case css(String)
    indirect case nth(Locator, Int)
}

enum ActionabilityFailure: Sendable {
    case detached, hidden, disabled, readonly, unstable
    case covered(by: String)           // 遮挡者的角色与名称
}
```

## 5. 智能体数据交互

### 5.1 形态：声明式批量，不提供脚本运行时

Veil 采用 MCP 工具加声明式批量动作，不让智能体编写浏览器控制脚本，理由如下：

- **权限可判定。** 每一步是什么动作、作用在哪个页面、是否触及站点策略，宿主在执行前就能看清。一段任意脚本做不到。
- **与智能体无关。** 各家智能体都能调用 MCP 工具，不要求它们能跑 shell，也不依赖各自的沙盒设置。
- **审计清楚。** 时间线上每个动作是一条结构化的记录。
- **宿主里不放一个执行任意代码的运行时。**

需要循环与提取的场合，用 `veil_browser_eval` 在页面里执行脚本，它只对所选模式带 `unrestricted` 能力标记的线程或用户按项目放行后开放（架构 §10.4）。

一次工具调用可按顺序执行一串动作、等待一个可观察条件，并在结束后返回最新快照，减少往返轮次。

### 5.2 工具

| 工具 | 输入 | 输出 |
| --- | --- | --- |
| `veil_browser_open` | 地址（可空）、`newTab`、`lifecycle`、`incognito`、`show` | 页面标签、是否复用 `reused`、导航回执、快照 |
| `veil_browser_navigate` | 页面、地址或前进后退刷新、等待到哪个加载状态 | 导航回执、快照 |
| `veil_browser_pages` | 列表，或 `close` 标签数组、`mark` 标记、单独的 `closeOthers` 保留标签 | 本线程页面、来源、活动状态、`closable`、`reusable`、已关闭标签与页数上限 |
| `veil_browser_snapshot` | 页面、范围、详略、字符上限 | 快照文本 |
| `veil_browser_act` | 页面、`epoch`、步骤列表、动作后要不要快照 | 每步的回执、诊断、提醒、快照 |
| `veil_browser_screenshot` | 页面、整页或裁剪区域 | 图像 |
| `veil_browser_record` | 页面、模式（`capture` 或 `start`/`stop`）、投递方式 | `.mp4` 录制路径及同步动作/控制台/网络时间线（可选内联资源） |
| `veil_browser_console` | 页面、起始位置、级别/类型/过滤串 | 控制台与网络错误 |
| `veil_browser_handoff` | 原因类别、一句说明 | 是否已交还、交还时的活动页面、新的 `epoch` |
| `veil_browser_finish` | 要保留/交付的页面、结果、一句说明 | 完成回执 |
| `veil_browser_eval` | 页面、脚本、一个 JSON 参数 | 脚本的返回值 |

此外，v0.2 已新增并落地 8 个扩展工具（共 19 个 `veil_browser_*` 工具，详见 §7）：`veil_browser_query`、`veil_browser_inspect`、`veil_browser_viewport`、`veil_browser_present`、`veil_browser_clipboard`、`veil_browser_assets`、`veil_browser_read`、`veil_browser_webmcp`。相对架构 §8.6 初期列表已完整补齐录制与 v0.2 控制面。

### 5.3 批量动作

```jsonc
// 请求
{
  "page": "p1",
  "epoch": 7,
  "steps": [
    { "fill":  { "target": "@4", "text": "user@example.com" } },
    { "click": { "target": "role=button[name=\"Save changes\"]", "label": "Save the form" } },
    { "wait":  { "for": "text=\"Saved\"", "timeoutMs": 5000 } }
  ],
  "snapshot": "viewport"
}

// 成功
{
  "ok": true,
  "epoch": 7,
  "receipts": [
    { "step": 0, "ok": true, "ms": 118 },
    { "step": 1, "ok": true, "ms": 96, "popups": [{ "page": "p2", "url": "http://localhost:5173/help" }] },
    { "step": 2, "ok": true, "ms": 412 }
  ],
  "diagnostics": {
    "console": [{ "level": "error", "text": "Uncaught TypeError: …", "count": 2 }],
    "network": [{ "method": "POST", "url": "/api/save", "status": 500 }]
  },
  "notices": [{ "code": "page_unused", "page": "p2", "openedBy": "p1" }],
  "snapshot": "[p1 … ]\nroot\n  …"
}

// 某一步失败
{
  "ok": false,
  "epoch": 7,
  "receipts": [{ "step": 0, "ok": true, "ms": 118 }],
  "failed": {
    "step": 1,
    "code": "ambiguous_match",
    "count": 3,
    "candidates": [
      { "ref": "@11", "role": "button", "name": "Save changes", "visible": true },
      { "ref": "@31", "role": "button", "name": "Save changes", "visible": true, "disabled": true }
    ]
  },
  "snapshot": "[p1 … ]\nroot\n  …"
}
```

- **步骤种类**：`click`、`dblclick`、`hover`、`drag`、`fill`、`select`、`press`（组合键）、`type`（逐键输入）、`scroll`、`upload`、`dialog`（接受或取消）、`wait`、`pointer`（按坐标的移动、点击、按下、抬起、滚轮）。
- **遇错即停。** 某一步失败，后面的不再执行。响应里有已执行步骤的回执、失败的详情，以及失败那一刻的快照，智能体可以据此直接改正，不必再单独观察一次。
- **等待条件**：`for`（某个定位器出现、可见、隐藏或可用）、`url`（通配）、`load`（加载状态）、`expr`（页面里的表达式，受 `veil_browser_eval` 同样的限制）。不提供固定延时。
- **`label`** 只用于指针类动作，交给叠加层显示（§3.2）。
- **硬停止时的形状**见 §2.5：只有错误，没有回执之外的任何东西。

### 5.4 回执

每步的回执在 `ok` 与耗时之外，只带**立刻观察到的事**：

| 字段 | 含义 |
| --- | --- |
| `navigated` | 动作触发了主 frame 的导航：目标地址，是否已提交 |
| `popups` | 动作弹出的新页面，已编号并归入本线程的任务空间 |
| `dialog` | 动作引出的对话框：种类与文本。之后的步骤不再执行，等智能体用 `dialog` 步骤处理 |
| `download` | 开始的下载：建议文件名。文件落在隔离目录里 |
| `fileChooser` | 动作打开了文件选择。智能体随后用 `upload` 步骤给出工作区内的文件 |
| `permissionRequest` | 页面请求了一项权限，已转成运行时请求或按项目声明处理（§2.9） |

回执不等于业务结果。用法指引里写明：结果以快照为准。

批量级别的两样东西：

- **`diagnostics`**：这次调用期间新出现的控制台错误与失败的网络请求，去重计数，有界。智能体不用专门去查。
- **`notices`**：需要智能体知道、但不算错误的事。目前有两种：有新页面一直没被用过（`page_unused`）；页面数接近预算。

### 5.5 错误码

错误只带稳定的码与参数。面向模型的那句说明是带版本的英文模板，面向人的文案由客户端本地化（架构 §18.3、§19）。

| 码 | 含义 | 智能体的下一步 | 硬停止 |
| --- | --- | --- | --- |
| `control_taken` | 人已接管，或处于交接中 | 停止浏览器工作，做完别的事后结束回合 | 是 |
| `space_ended` | 任务已完成，或被人结束 | 本回合不再操作浏览器 | 是 |
| `human_active` | 人正在页面上操作，但没有显式接管 | 稍后重试 | 否 |
| `surface_busy` | 另一个线程的智能体正在控制这个设备 | 稍后重试 | 否 |
| `stale_snapshot` | `epoch` 已变 | 用响应里附的新快照重新规划 | 否 |
| `stale_ref` | 引用所在的文档已被替换，或节点已不存在 | 重新读取快照 | 否 |
| `no_match` | 定位器没有命中。附"页面已空闲多久"的判断 | 对照快照修正；元素稍后才出现时先等待 | 否 |
| `ambiguous_match` | 命中多个。附数量与前三个候选 | 改用引用或更具体的定位器 | 否 |
| `not_actionable` | 子原因：`hidden`、`disabled`、`covered`、`unstable`、`readonly` | 按子原因处理 | 否 |
| `dialog_open` | 页面上有未处理的对话框 | 先用 `dialog` 步骤处理 | 否 |
| `page_closed` | 这个标签对应的页面已被关闭 | 用 `veil_browser_pages` 查看现有页面 | 否 |
| `page_unresponsive` | 页面在时限内没有应答。附"挂起的导航是否已停止、现在显示的是哪个文档" | 重试，或换页 | 否 |
| `timeout` | 等待条件没有在时限内成立。附最后看到的地址与标题 | 重新观察 | 否 |
| `navigation_failed` | 导航出错：网络错误、证书错误、被站点策略拦截 | 按原因处理 | 否 |
| `site_not_allowed` | 站点不在放行范围内，已产生审批请求（BRW-07） | 等审批结果 | 否 |
| `surface_not_allowed` | 宿主或项目不允许智能体使用浏览器，或首次使用被拒绝 | 停止使用浏览器；是否再试由人改变设置或重新批准决定 | 否 |
| `page_budget_reached` | 任务空间的页面数到了上限。附现有页面清单 | 复用或关闭页面 | 否 |
| `engine_restarted` | 浏览器内核重启过 | 重新读取快照 | 否 |
| `invalid_argument` | 参数不合法。附期望的写法 | 改正后重试 | 否 |

报错约定：

- 智能体按码分支，不按文字。模板的措辞可以改，码不改。
- 每个非硬停止的错误都要说清下一步，并尽量把下一步需要的东西直接带上：新快照、候选列表、现有页面。
- 参数错误返回期望的写法。它与工具的参数定义出自同一份接口表。

### 5.6 `epoch` 与引用的关系

两者防的是不同的事。

- **`epoch`** 防"别人动过"：人接管过、人直接操作过、任务结束过。按任务空间计。操作类调用必须带上，过期返回 `stale_snapshot`。
- **引用**防"页面自己变了"：导航、文档替换、节点被移除。按节点计。过期返回 `stale_ref`。

由于 Veil 支持"无人控制时人可以直接点击"的隐式控制状态，因此需要 `epoch` 来独立追踪控制权边界。

### 5.7 时限与预算

| 项目 | Veil 的初值 |
| --- | --- |
| 单个动作等目标可用 | 3 秒，每 50 ms 重试 |
| 目标缺失时提前失败 | 页面空闲 500 ms |
| 导航 | 15 秒，到时停止未提交的导航 |
| 等待条件 | 10 秒，轮询 100 ms |
| 单条 CDP 命令 | 15 秒 |
| 会话准备 | 2 秒，不计入动作的时限 |
| 快照 | 5 秒 |
| 一次工具调用 | 60 秒，可延长到 120 秒 |
| 接管时进行中的步骤 | 1.5 秒宽限 |
| 交接的就地等待 | 120 秒 |
| 任务空间的页面数 | 8 |
| 快照的字符上限 | 12,000 |
| 诊断缓冲 | 每个页面 200 条 |

所有初值在 M0 与可用性测试后调整。时限由宿主强制执行，智能体可以在上限内调小或调大单步的时限。

### 5.8 页面模型

- 标签 `p1`、`p2`……按线程的任务空间编号，不复用。
- `open` 默认先找地址相同的工作页，再找空白页、当前工作页或最近打开的可复用页。地址匹配包含查询参数与井号后的路由。同地址直接返回新快照（`navigation.unchanged`），保留表单和滚动位置。人未操作过且仍在运行的交付页也可按相同地址重新查看，自动导航不会改写它。省略地址仅复用空白页。显式刷新用 `navigate({page:"p1", action:"reload"})`。只有确实需要创建标签时才检查页数上限。
- 比对两个页面用 `newTab:true`。无痕、交付和交接模式单独开页，临时页只与临时页复用。自动导航跳过人打开或操作过的页、标记页、弹窗、无痕页、录制中或有对话框的页。换页仍检查站点策略（BRW-07）。
- 活动标签由打开、定向操作或交还确定，后台标题变化和新弹窗不会抢走后续动作。用 `pages({close:["p2","p3"]})` 关闭指定页，所有标签通过校验后才执行。用 `pages({closeOthers:"p1"})` 保留指定页并清理其他未标记的智能体页，跳过人操作过的页、录制页和对话框。两种操作都不会结束任务。
- 没有显式完成时，未标记的临时页在回合结束时关闭。本回合已标记交付或交接页时关闭本回合其余新开的未标记智能体页。否则在成功回合中最多保留一个本回合新开的普通工作页，优先保留最后操作的非空白页，清理其余新开的空白页、闲置弹窗与对比页。人打开或操作过的页面不参与清理（BRW-10、BRW-16、BRW-19）。
- 页面的打开、关闭、来源变更是事件，存在宿主的事件库里，由常驻宿主统一维护，不落散磁盘台账。
- 智能体的动作弹出的页面自动归入任务空间，来源记为 `agent`，在回执里报告。人显式控制期间出现的页面来源记为 `user`（§2.8）。
- 关掉任务空间里最后一个页面不销毁空间。空间的生命周期只由完成与线程归档决定。
- 每个任务空间是一个 actor，操作在其中串行执行，不同线程的任务空间互不等待。

### 5.9 会话与内核事件

控制层与 `veil-browser` 之间的 CDP 会话管理规则：

- 每个页面一个扁平会话。跨进程 iframe 自动附加，worker 一类恢复运行后分离。
- 会话准备尽力而为，有单独的短时限，不吃动作的时限。
- 会话丢失时重新附加并重试一次。
- 对话框打开时，该页面上在途与后续的命令立刻以 `dialog_open` 失败。
- 主 frame 导航挂起且超过时限仍未提交时：停止这次导航使页面留在原文档上继续可用；其他调用撞上挂起导航时等待有界时间后报 `page_unresponsive`，并说明页面当前显示的文档与就绪状态；停止后仍不应答则判定渲染进程卡死，建议换一个新页面。

对话框、文件选择、下载与权限请求在 CEF 里各有处理接口。控制层把它们统一转成回执、运行时请求或交接，不让内核弹出自己的界面。

### 5.10 诊断的采集范围

- 回环地址与项目声明的站点：采集控制台错误、未捕获的异常与失败的网络请求。
- 其他站点：默认只采集失败的网络请求。控制台采集要开启 CDP 的运行时域，页面能探测到它，一些站点会因此触发人机验证。
- 人显式控制期间的记录不返回给智能体（§2.5）。

Veil 不做反自动化检测，此处仅避免主动触发站点风控。

### 5.11 可信度与隐私边界

- 快照、控制台文本、页面标题都是不可信内容。工具返回它们时带明确的来源标注（架构 §8.6）。
- `veil_browser_pages` 只列本线程任务空间里的页面。其他线程的页面、用户自己的页面不出现，也不能通过任何工具间接读到（BRW-19）。
- 上传只能选工作区内的文件。下载落在隔离目录。
- 粘贴不借用系统剪贴板。文本经内核的输入接口直接插入，用户的剪贴板不受影响。
- 控制层发给内核的 CDP 命令是一张白名单。智能体拿不到原始的 CDP 通道；`veil_browser_eval` 之外没有执行任意代码的途径，防止越权操作无法按任务空间隔离。

### 5.12 用法指引

- 随宿主的 MCP 服务端注入，英文，带版本。续做时先看现有页面，优先复用，及时关闭用完的对比页和弹窗。行动前先看快照，用引用或带前缀的定位器，批量操作并等待条件，以快照核实结果。硬停止时停下，做完调用完成，遇到登录与验证码调用交接。
- 细节不放在指引里，放在参数说明与错误提示里，确保智能体在调用出错时直接看到下一步提示。
- 工具的参数定义、校验、错误里的期望写法、这份指引，出自同一张接口表。

### 5.13 VP 一侧

| 操作或事件 | 用途 |
| --- | --- |
| `surface.control` | 接管、交还、结束任务 |
| `surface.watch` | 画面的媒体流，其中带随流元数据（§3.2） |
| `surface.adopt` | 人把一个页面交给某个线程的任务空间 |
| 事件 `SurfaceControlChanged` | 控制者、原因、设备、`epoch` |
| 事件 `BrowserPageOpened`、`BrowserPageClosed`、`BrowserPageOriginChanged` | 页面清单的变化 |
| 事件 `BrowserSpaceEnded` | 任务结束：由谁结束、保留与关闭了哪些页面 |

查看器订阅这些事件来画状态胶囊与页面标签栏。它们都是事件，可续传、可审计；帧与单个输入不是。

## 6. M0 验证项与待决问题

### 6.1 Veil 这一层要在 M0 验证的事

对应架构 §23 新增的 V18。

| 验证项 | 要回答的问题 |
| --- | --- |
| 快照来源 | 无障碍树加布局快照的方案，在 1,000 与 10,000 个节点的页面上耗时多少、输出多大；与隔离环境脚本方案相比如何；开启无障碍对页面自身的性能有多大影响 |
| 引用失效 | 整页导航、单页应用的路由切换、局部重渲染之后，按"文档身份加节点编号"判定失效是否可靠，会不会误杀或漏判 |
| 内核事件转回执 | 弹窗、对话框、文件选择、下载、权限请求、设备选择器在 CEF 的处理接口上能否全部拿到，并且不弹出内核自己的界面 |
| 无窗口下的页面行为 | 没有观看者时把页面标为隐藏，会不会让被测页面的定时器与动画帧被节流，从而改变它的行为；对话框在无窗口时是否照常阻塞 |
| 动作收尾 | 接管时进行中的手势能否在 1.5 秒内收尾，批量的截断是否干净，人的输入有没有丢 |
| 叠加层对齐 | 随流元数据与画面帧的错位有多大；实测本地查看器的对齐误差 |
| 叠加层开销 | 120 Hz 下每帧的 GPU 时间（预算 1 ms）；对视频图层帧率的影响 |
| 续跑 | 五家智能体各自在"浏览器调用被硬停止拒绝"之后的表现：是否停下、是否绕行、续跑消息能否把任务接上 |
| 指引的长度 | 三百 token 的用法指引加上错误提示，是否足以让五家智能体正确使用批量动作；要不要给能力弱的模型更长的版本 |

**验证状态（CEF 150.25.31 / OBS Project 7871 构建，Alloy 原生窗口合成层 + `CALayerHost` 零拷贝直通已落地）：**

- **快照来源：已按主方案落地**，见 §4.1 的实现记录；节点规模下的耗时对比未测。
- **内核事件转回执：已验证。** 弹窗、对话框、下载、权限请求、导航拦截都能经 CEF 的处理接口拿到，且不弹内核自己的界面（`BrowserToolTests` 与冒烟探测覆盖）。
- **引用失效、动作收尾：已部分验证。** 整页导航后引用失效、接管时批量截断与人的硬停止在端到端测试里通过；1.5 秒收尾时限与"会不会误杀"未逐项计时。
- **续跑：已验证一家。** Codex（`gpt-5.6-luna`）的真实回合能正确使用 `open`/`act`/`finish`；其余四家未测，"被硬停止后是否绕行"未测。
- **无窗口下的页面行为、叠加层对齐与开销、指引长度：未验证。** 叠加层与帧的时间对齐本身尚未实现（§3.5）。

### 6.2 留给可用性测试决定的

1. 接管时要不要提供"同时暂停整个回合"的选项，默认是不暂停（§2.6）。
2. 隐式控制的静默期（2 秒）与硬停止次数上限（3 次）。
3. 光标的移动时长曲线与停顿浮动。
4. 环境点阵值不值得做。它列为 P2。

## 7. v0.2 能力补齐：ChatGPT In-App Browser 对照与 Veil 增强（2026-12-10）

对照 `/Applications/ChatGPT.app`（v26.1201.41126）内置浏览器（`iab`）及其 `browser` 插件控制接口（`docs/api.json`、`scripts/browser-service.mjs`），在严格守住 Veil 架构红线（不开放原始 CDP、不代管/读取用户订阅凭据、人接管期间硬阻断读页）的前提下，补齐以下三批能力：

### 7.1 P0：核心感知、定位、调试与视口控制

1. **快照增量 Diff 与带图返回（`SnapshotDiff.swift`）**：
   - `veil_browser_snapshot` 新增 `diff`（与同页上次快照的归一化行级 Unified Diff）与 `includeScreenshot`（同批回传当前视口 PNG）；`veil_browser_act` 的 `snapshot` 支持 `"diff"` / `"both"`。
2. **扩展定位器、交互动作与无 eval 查询（`PageScript+Extras.swift`、`Actions+Extended.swift`、`Tools+Query.swift`）**：
   - 定位器新增 `label=`、`placeholder=`、`frame=... >> ...`，并支持链式后缀过滤器 `>> visible`、`>> hasText=`、`>> first`、`>> last`。
   - `veil_browser_act` 新增 `check`、`uncheck`、`setChecked`、`selectText`、`durationMs` 长按（用于 `click` / `dblclick` / `pointer` / `press`）、多点 `pointer drag`、`back`/`forward` 鼠标键以及 `scroll` 的 `direction`/`pages`（按视口高度整页滚动）。
   - 新增工具 **`veil_browser_query`**：在禁止 `veil_browser_eval`（默认策略）时安全读取元素 text / value / checked / disabled / visible / role / name / bounds / selectedText / attributes。
3. **坐标逆向检视与截图红框标注（`Inspector.swift`、VP `surface.inspect_point`）**：
   - 新增工具 **`veil_browser_inspect`**：支持 `(x, y)` 跨 Shadow DOM 与同源 iframe 递归命中最内层元素，回传归一化边框、语义角色/名称与多候选定位器；可选 `annotateScreenshot: true` 生成红框+角标 PNG。
4. **独立视口覆盖与面板显隐（`Service+Sync.swift`、`Tools+Extensions.swift`）**：
   - 新增 **`veil_browser_viewport`**（支持 preset 或自定义宽/高/DPR，或 `reset: true` 恢复自适应）与 **`veil_browser_present`**（显隐 Mac 侧边浏览器面板，并在 `veil_browser_open` 中支持 `show: false` 静默建页）。
   - Mac 面板在 `viewportOverrideWidth/Height > 0` 时展示视口覆盖徽章并支持一键重置（`VPSurfaceConfigureRequest` 传全零重置）。
   - 自适应视口实时跟随面板（BRW-03）。侧栏展开或收起、拖动分栏和调整窗口时，即使智能体正在导航或执行 `act`，宿主也立即应用新尺寸。光标与点击反馈按每次动作时的视口归一化。显式固定的视口保持指定尺寸，查看器按比例缩小画面以适应面板。
   - 新线程首开页面沿用最近一次查看器尺寸。自动模式下 ACP 智能体对 Veil 内置 `veil_*` 工具的权限请求由 Veil 以 `allow_once` 应答，宿主自身的站点、权限与交接闸门不变。
5. **完整控制台分级过滤**：
   - `veil_browser_console` 支持 `error`/`warn`/`info`/`log`/`debug` 捕获与 `levels`、`kind`（`console`/`pageerror`）、`filter`、`limit` 筛选，保留 `timestampMs` 与 `url`。

### 7.2 P1：隔离剪贴板、媒体下载、生命周期、只读摘要与 WebMCP

6. **每线程隔离虚拟剪贴板（`Clipboard.swift`）**：
   - 新增 **`veil_browser_clipboard`**（`read`/`write`/`clear`）与 `act` `paste`（`text`/`markdown`/`html`）；内存隔离在单线程 `BrowserService` 内，绝不读写系统 `NSPasteboard`，并在回合结束（`turn.status.isTerminal`）时自动清空。
7. **下载完成等待与页面素材打包（`Actions+Extended.swift`、`PageAssets.swift`）**：
   - `act` `wait` 支持 `{ "event": "download", "afterSeq": ... }` 与 `downloadMedia` 步骤；新增 **`veil_browser_assets`**（`list` 列出图片/视频/音频/SVG 资源，`bundle` 按站点策略门控下载到线程隔离目录并写入 `manifest.json`）。
8. **页面生命周期标记与回合结束清理（`Browser.swift`、`BrowserDecider.swift`）**：
   - 使用 `veil_browser_open({lifecycle:"ephemeral"})` 进行一次性检查。`PageLifecycleMark` 支持 `deliverable` 与 `handoff`，可在打开时设置或通过 `veil_browser_pages` 标记。显式完成用 `veil_browser_finish({keep:["p1"]})`。
   - 引擎 `releaseBrowser(after:)` 的回合结束清理规则见 §5.8。
9. **无控制权只读摘要与对话 `@` 引用（`Tools+Query.swift`、`ThreadDrafts.swift`、`Completion.swift`）**：
   - 新增 **`veil_browser_read`**：在页面不抢占用户视觉焦点的情况下提取干净正文/Markdown（同样受人接管硬阻断约束）。
   - Mac 输入框支持 `@` 补全引用在线标签页，右键标签页/更多菜单支持「在对话中提及」，发送时经 `BrowserContextFormatter` 以 `<veil_browser_context>` 安全转义前置给智能体。
10. **WebMCP 支持（`WebMCP.swift`）**：
    - 新增 **`veil_browser_webmcp`**（`list` / `call`）：桥接页面 `navigator.modelContext` 注册的工具并在列表变化时写入 `webmcp_changed` 提示；非 `.fullAccess` 模式下调用非 `readOnlyHint` 工具前会通过引擎 `requestPermission` 发起一次性人工确认。

### 7.3 P2：光标到达同步与查看器元素标注

11. **光标到达同步（`surface.proto`、`Service+Sync.swift`、`SurfaceViewer.swift`）**：
    - `OverlayPoint` / `SurfaceOverlay` 携带单调 `move_seq`；当面板有活跃观看者时，客户端在动效到位后通过 `surface.cursor_ack` 回执，发送端仅做有上限（220 ms）等待后再执行点击/输入，无观看者时零等待。
12. **Mac 查看器元素点击标注与裁剪附件（`BrowserAnnotation.swift`、`BrowserPanel.swift`）**：
    - 面板工具栏提供元素标注开关：用户点击渲染画面后经 `surface.inspect_point` 定位元素并截取高光裁剪 PNG，可附带文字说明与裁剪图直接插入对话输入框。
    - BRW-04 仅在用户点选本机 HTTP(S) 开发页面时读取最近的 Astro、Vue Inspector 或 Code Inspector 源码标记。主文档和目标帧都须位于回环地址。宿主校验线程工作区、路径、符号链接和文件类型，传回相对路径及标记中已有的行列号。行列由页面提供。用户可在文件面板打开文件，或将该位置随批注发送。标记缺失或无效时保留普通批注。智能体调用 `veil_browser_inspect` 时不采集该标记。

### 7.4 刻意不借鉴的能力（架构/合规红线）

- **不暴露原始 CDP（`tab.cdp`）**与反自动化逃逸；
- **不读取或同步系统/第三方浏览器 Cookie 与订阅登录凭据**；
- **不引入自由 JS REPL（坚持声明式批处理工具与无 `eval` 默认策略）**；
- **不做电商结账或第三方扩展安装管理**。


