> 🌐 Language: [English](./streaming-command-interpreter-architecture.en.md) | [简体中文](./streaming-command-interpreter-architecture.md)

# 流式命令解析与边吐边执行引擎架构（Streaming Command Interpreter）

> **文档范围与事实基准**：本文拆解 Copilot Skydive 最核心的实时执行引擎——**Streaming Command Interpreter**（流式行协议解析与边吐边执行引擎）。文中所有架构图、文件路径、Swift 类型/方法名、常量阈值、状态转移与遥测事件名均已基于 `main`（`c097ef9`）逐行核对。关于语音打断、HTTP/2 `RST_STREAM` 取消与上下文回滚的完整链路，请参阅姐妹篇 [`docs/barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md)。

---

## 一句话看懂：为什么它是整个 Copilot Skydive 的心脏

> **传统 Tool-Calling Agent 是「写完一整份 JSON 剧本再开机」，而 Copilot Skydive 是「边收 SSE 字节流、边换行执行、甚至未换行先上屏」的流式命令解释器——把 LLM 的解码时间与 macOS 输入注入、桌面液态渲染彻底流水线重叠。**

在传统多模态桌面 Agent 中，模型必须通过 JSON Tool-Calling 吐出完整的 `{"name": "...", "arguments": {...}}`（甚至多个 tool call 数组），客户端才能反序列化并开始执行第 1 个动作。一次包含 4–6 个动作和一句反馈的响应，光等 JSON 闭合就会白白浪费 **1–3 秒死等时间**，还要每轮缴纳沉重的 JSON Tool Schema 提示词与结构化输出 token 税。

Copilot Skydive 彻底跳出了 Tool-Calling 范式，设计了一套**面向行的极简 31 原语 DSL + 四层流式命令解释器**：

```text
传统 JSON Tool-Calling Agent（串行阻塞）：
LLM 生成: [====== 思考 ======][=== 输出整段 JSON Tool Calls (1.2s~3.0s) ===]
OS / UI :                                                                    [第1个动作][渲染反馈]
          |<------------------- 用户全程干等 ------------------->|

Copilot Skydive Streaming Command Interpreter（全流水线重叠）：
SSE 流  : [首字][旁白增量...][\n][hotkey spotlight][\n][sleep 250][\n][text Notes][\n][ink text1 ...:正文...][\n]
视觉层  :       [底部旁白首字即显!]                                                    [冒号即启动265ms胶囊入场+逐字流式显现!]
OS 动作 :                        [立即执行Cmd+Space]  [开始250ms等待]  [Spotlight锁确认→输入Notes]
记忆旁路:                                     (同一条流里若夹杂 *** Begin Patch，异步写入 VFS，零阻塞动作队列)
```

| 维度 | 传统 JSON Tool-Calling Agent | Copilot Skydive Streaming Command Interpreter |
|---|---|---|
| **协议载体** | 嵌套 JSON + 冗长 JSON Schema 工具定义 | 纯文本面向行 `reply` DSL（31 条极简原语，**0 JSON Schema token 税**；同步兼容 `skydive_v1` JSON） |
| **首动作延迟** | 必须等待整个 JSON 对象 / 工具调用块闭合 | 收到**第一条完整命令的 `\n`** 立即入队执行（`protocol.ab_timing` `first_command_dispatch`） |
| **首视觉延迟** | 等完整回复生成后再一次性弹出气泡 | **Sub-line 流式先行**：自然语言旁白首词/首字即流进底部胶囊；`ink text1` 收到 `:` 即触发 **265ms** 胶囊入场动效与 token 生成并行重叠 |
| **混合能力** | 工具调用、自然语言、记忆读写往往需拆分多轮或复杂多 tool 编排 | **单条文本流四通道分流**：OS 动作、视觉标注/旁白、VFS 长期记忆补丁（`*** Begin Patch`）同流混排、互不阻塞 |
| **实时刹停** | 粗粒度取消整个请求，常遗留按住的修饰键或睡死的 timer | `TurnEpochCoordinator` 单调纪元刹车，**`<5 ms`** 唤醒一切 `sleep`（含 `sleep hard`），原子逆序释放全部按住键鼠 |

---

## 代码里它到底叫什么？（真实模块命名速查）

很多同学第一次看仓库会问：**「我们代码里并没有一个叫 `StreamingCommandInterpreter.swift` 的单文件，这个引擎到底长在哪？」**

它由**四层职责清晰、强解耦的原生 Swift 组件**共同构成（零第三方依赖）：

| 层级 | 真实代码符号 | 所在路径 | 核心职责 |
|---|---|---|---|
| **L0 · 字节级 SSE 帧解码器** | `TerraSSEParser` | `swift/Sources/CopilotSkydive/Transport/TerraResponsesClient.swift` | 缓冲原始 TCP/HTTP2 UTF-8 字节至换行边界，安全解码跨包中文/Emoji，产出 `.assistantTextDelta` / `.responseCompleted` |
| **L1 · 增量行/块词法与语法解析器** | `DesktopCommandSyntax.ReplyStreamParser`<br/>`parseReplyLine` / `classifyPartialLine` / `parsePartialInkText1` / `splitInlineProseAndCommand` | `swift/Sources/CopilotSkydive/DesktopControl/DesktopCommandSyntax.swift` | 增量消费 `delta`：按 `\n` 吐出 `.command` / `.proseLine` / `.patchBlock` / `.error`；并在 `\n` 到达**之前**对未完成行做安全分类，驱动零等待视觉流式预览 |
| **L2 · 四通道调度与执行守卫** | `DesktopSession`（`consumeAssistantDelta` / `drainPendingCommands` / `applyVFSPatchBlock`）<br/>`TurnEpochCoordinator` / `EarlyExitWaitDetector`（`AdaptiveWaitController.swift`）<br/>`RapidPressBurstWatchdog` / `SessionCaptureCoordinator`（Spotlight 锁） | `swift/Sources/CopilotSkydive/Skydive/DesktopSession.swift`<br/>`AdaptiveWaitController.swift`<br/>`RapidPressBurstWatchdog.swift`<br/>`SessionCaptureCoordinator.swift` | 维护单消费者 FIFO 动作队列、离主线程节奏调度、智能提前退出 `sleep`、macOS 27.3 `com.apple.campo` Spotlight 焦点锁、投机连按看门狗、Fail-Fast 熔断与 `turnEpoch` 刹停 |
| **L3 · 原子执行与单向投影渲染** | `CommandExecutor`（`DesktopInput.swift`）<br/>`PointerController`（`DesktopAction.swift`）<br/>`ClickPacing` / `ClickStateTracker`（`ClickPacing.swift`）<br/>`InkLayer`（`InkTracking.swift`） / `InkTextPillTiming`（`InkTextPillAnimation.swift`） / `DesktopOverlayProjector`<br/>`ApplyPatchProcessor`（`ApplyPatchProcessor.swift`） | `swift/Sources/CopilotSkydive/DesktopControl/`<br/>`swift/Sources/CopilotSkydive/Memory/`<br/>`swift/Sources/CopilotSkydive/Skydive/DesktopOverlayProjector.swift` | 真正向 macOS 注入 `CGEvent`（全程 `VirtualInput.performOffMain`）、渲染 11 工具 Ink 与 10 类矢量/液态玻璃标注、沙箱化读写 `memory.md` / `preferences.md` |

---

## 1. 端到端全链路架构

从 Azure `/openai/v1/responses` 的 HTTP/2 SSE 字节流进入客户端，到鼠标落下、液态胶囊成型、长期记忆落盘，数据沿着一条**单向、分流、可毫秒级刹停**的流水线推进：

```mermaid
flowchart LR
    SSE["HTTP/2 SSE 字节流<br/>response.output_text.delta"] --> L0["L0: TerraSSEParser<br/>(byteBuffer 跨包 UTF-8 拼帧)"]
    L0 -->|".assistantTextDelta(delta)"| Entry["DesktopSession<br/>.consumeAssistantDelta()"]
    Entry --> L1["L1: ReplyStreamParser<br/>.feed(delta) + currentPartialPreview()"]

    L1 -->|"通道 A: .command(cmd)<br/>(按 \n 立即派发)"| Queue["pendingCommands<br/>单消费者 FIFO 队列"]
    Queue --> Drain["drainPendingCommands()<br/>Pacing · Spotlight锁 · Watchdog · Fail-Fast"]
    Drain --> Exec["L3: CommandExecutor<br/>(VirtualInput.performOffMain)<br/>+ DesktopDrawingOverlay / InkLayer"]

    L1 -->|"通道 B: PartialLinePreview<br/>(无需等待 \n)"| Subline["updatePartialLineStreamingPreview()"]
    Subline -->|".inkText1(preview)<br/>(经 FIFO 屏障检查)"| InkStream["InkLayer.beginOrUpdateStreamingText1<br/>(同 UUID 重叠 265ms 胶囊入场)"]
    Subline -->|".prose(safeProse)<br/>(扣留尾部命令前缀)"| Narration["AppState.publishProseNarration<br/>→ NarrationCapsulePanel"]

    L1 -->|"通道 C: .patchBlock(block)<br/>(*** Begin/End Patch)"| Patch["applyVFSPatchBlock()<br/>pendingVFSPatchTasks 异步并发"]
    Patch --> VFS["ApplyPatchProcessor.apply()<br/>→ VFSMemoryStore (notes/memory/preferences)"]

    L1 -->|"通道 D: .error / .responseDone"| Final["finalizeCurrentResponse()<br/>parser.finish() → 等待队列 & Patch<br/>→ shouldContinueAfterResponse()"]
    Final -->|"需续跑 (动作/错误)"| Cont["sendContinuationTurn()<br/>(后置稳帧截屏 + Tier-2 Header)"]
    Final -->|"已收尾 (stop/纯视觉回答)"| Done["completeActiveTurn()<br/>(落盘 Trajectory + 触发 MemoryConsolidator)"]

    Brake(("TurnEpochCoordinator<br/>.advance() (<5ms)")) -.->|"随时掐断"| Drain
    Brake -.->|"取消流式预览"| InkStream
    Brake -.->|"纪元围栏丢弃陈旧结果"| Patch
    Brake -.->|"终止续跑"| Final
```

### 一轮典型多动作交互的并发时序

以用户说「打开备忘录」为例，模型在同一轮输出旁白、快捷键、等待、输入与回车时，四层组件如何真正**并发重叠**：

```mermaid
sequenceDiagram
    autonumber
    participant SSE as TerraSSEParser<br/>(HTTP/2 SSE)
    participant Parser as ReplyStreamParser<br/>(DesktopCommandSyntax)
    participant Session as DesktopSession<br/>(FIFO + Epoch)
    participant UI as Narration / InkLayer<br/>(Liquid Glass HUD)
    participant OS as CommandExecutor<br/>(Off-Main CGEvent)

    SSE-->>Session: delta: "正在打开"
    Session->>Parser: feed("正在打开") -> []
    Session->>Parser: currentPartialPreview() -> .prose("正在打开")
    Session->>UI: publishProseNarration("正在打开", isStreaming: true)<br/>[记录 turn.ttf_meaningful]

    SSE-->>Session: delta: "备忘录。\nhotkey spotlight\nsleep"
    Session->>Parser: feed(...) -> [.proseLine("正在打开备忘录。"), .command(hotkey spotlight)]
    Note over Parser: "sleep" 留在 lineBuffer（无 \n），<br/>classifyPartialLine 识别为潜在命令 → .none（绝不泄漏进 UI）
    Session->>OS: [立即启动 drainPendingCommands]<br/>拍 preHotkeySpotlightSnapshot → 发送 Cmd+Space<br/>[记录 turn.ttf_action]，置 awaitingSpotlightVerification = true

    SSE-->>Session: delta: " 250\ntext Notes\npress enter\n"
    Session->>Parser: feed(...) -> [.command(sleep 250), .command(text Notes), .command(press enter)]
    Session->>OS: 1. 执行 sleep 250 (<500ms 走严格 sleepCheckingEpoch)
    Session->>Session: 2. 执行 text Notes 前触发 Spotlight Guard 2 校验<br/>(轮询 WindowServer <=350ms 确认 com.apple.campo 新窗口居中可见)
    Session->>OS: 3. 校验通过 → 离主线程注入 Unicode "Notes" → 30ms pacing → press enter

    SSE-->>Session: response.completed -> .responseDone
    Session->>Session: finalizeCurrentResponse(): await runner + pendingVFSPatchTasks
    Note over Session: 未见 stop 且执行了外部 OS 动作 → 自动截新图并进入下一轮观测
```

---

## 2. 31 条极简原语 DSL：为什么放弃 Tool-Calling JSON

Skydive 的命令集定义在 `SkydiveAppEvent.Command.Kind`（`swift/Sources/CopilotSkydive/Skydive/SkydiveAppEvent.swift:10–52`），严格收敛为 **6 大类、共 31 条原语**（并显式封禁了 27 个历史遗留动词 `retiredLegacyVerbs` 如 `say` / `done` / `open_app` / `type_text` / `vfs_write`）：

| 类别 | 数量 | 完整原语清单（`SkydiveAppEvent.Command.Kind`） | 关键设计特点 |
|---|---|---|---|
| **Pointer / Mouse** | 4 | `move`, `click`, `scroll`, `angle` | `click` 故意不接受坐标（强制先 `move X,Y` 再 `click`，天然对齐物理鼠标模型）；支持 `+`/`-` 相对坐标、紧凑前缀 `moveX,Y` / `scrollDY[,DX]`；普通左键单击自动消除命中标注 |
| **Keyboard / Text** | 5 | `press`, `hold`, `release`, `text`, `hotkey` | `text` 支持最高 `4096` UTF-16 码元 Unicode 直接注入（绕过输入法乱码）；`hotkey` 内置 34 个 macOS Symbolic HotKey；严格执行 **`release`-first** 护栏 |
| **Timing / Review / Control** | 6 | `sleep`, `confirm`, `confirm.cancel`, `inspect`, `stop`, `hangup` | `sleep [MS] [hard]`（支持紧凑写法 `sleep250`）；`inspect` 触发 AX 树增量快照；**无 `stop` 自动续跑，有 `stop` 结束本轮** |
| **Vector & Glass Annotations** | 10 | `box`, `rect`, `fill`, `line`, `circle`, `arc`, `polyline`, `platter`, `label`, `annotations.clear`（别名 `clear`） | 全部尺寸使用截图**图片像素单位**（与点击坐标统一，经 `DesktopOverlayProjector` 统一乘 `ptScale` 映射到屏幕点）；支持 `id` 复用与 `canvas` 路由 |
| **Canvas & Ink** | 3 | `canvas`, `canvas.list`, `ink` | `ink` 聚合 **11 个状态化画笔工具**（`pen`, `pen2..pen7`, `bg`, `eraser`, `selection`, `text1`），既可写 `ink text1 ...` 也可直写 `text1 ...`；`ink text1` 是默认视觉回复载体 |
| **Task Lifecycle** | 3 | `task.activate`, `task.dismiss`, `task.finish` | 与 `task<N>/notes.md` 任务上下文及多任务面板联动 |

### 为什么面向行纯文本协议在实时桌面场景完胜 JSON Tool-Calling？

1. **零 JSON Schema token 税**：无需在每个请求里塞入数十个工具的嵌套 JSON Schema，整个 31 原语协议与坐标/渲染规范压缩在稳定不变的 Tier-1 System Prompt 中（直接享受 Azure Prompt Cache 高命中率）。
2. **换行即执行边界（Line-Oriented Delimiting）**：JSON 必须等最外层 `}` 闭合或写复杂的 partial-JSON 状态机，而面向行协议以单个 `\n` 作为天然原子命令边界——第 1 行刚吐完，第 2 行还在生成时，第 1 条命令已经在 macOS 上执行了。
3. **极低的输出 token 密度**：`move 640,90\nclick\ntext quarterly report\npress enter` 仅占十几个 token，比等价的 4 个 JSON tool call 节省 60%–75% 生成 token，直接压缩端到端耗时。
4. **双格式同引擎兜底**：`DesktopCommandSyntax` 同时实现了 `parseAppActionObject`（`skydive_v1` JSON），即使在 `reply` 流里模型偶发吐出单行 `{"command":"click"}`，`ReplyStreamParser` 也能无缝识别并路由到同一条执行流水线。

---

## 3. 核心设计拆解（五大硬核机制）

### 3.1 字节流 → 词法与行级流式状态机

流式解析最怕四件事：**TCP 任意字节拆包、自然语言与命令撞词、低推理模型加 Markdown 装饰、以及流中途截断执行半行命令**。Skydive 用两层状态机把这四个问题逐个击破。

#### L0：字节精确的 `TerraSSEParser`（`TerraResponsesClient.swift:456–626`）

- 维护原始字节缓冲 `byteBuffer: [UInt8]`，**绝不在收到任意 `Data` chunk 时直接 `String(data:encoding:.utf8)`**——而是按字节扫描 `0x0A`（`\n`）与 `0x0D`（`\r`，配合 `pendingCR` 将 `\r\n` 合并为单个换行），只在完整行边界调用 `String(decoding: byteBuffer, as: UTF8.self)`。
- 由此保证：**一个 3 字节汉字或 4 字节 Emoji 哪怕被 TCP 拆到两个包里，也绝不会解码成 `U+FFFD` 替换乱码**；流开头被拆包的 3 字节 UTF-8 BOM（`\u{FEFF}`）也会在首行自动剥离。
- 对 `data:` 字段做 `JSONSerialization` 校验：任何网络截断导致的残缺 JSON 帧会静默跳过，不会向 L1 注入脏字符。

#### L1：增量状态机 `ReplyStreamParser`（`DesktopCommandSyntax.swift:2079–2251`）

`ReplyStreamParser` 仅持有 4 个核心状态字段：`lineBuffer: String`、`insidePatch: Bool`、`patchLines: [String]`、`insideCodeFence: Bool`。每次 `feed(_ delta:)` 仅在检测到 `\n` 时切出完整行交由 `processCompletedLine` 处理，未遇 `\n` 的半行严格停留在 `lineBuffer` 中：

1. **块级模式切换（优先级最高）**：
   - 遇到 `` ``` `` 行：翻转 `insideCodeFence` 并丢弃围栏本身（即便模型违背提示词包了代码块，也不阻断命令执行）。
   - 遇到 `*** Begin Patch`：进入 `insidePatch = true`，后续所有行原样收集进 `patchLines`，直到 `*** End Patch` 一次性发射 `.patchBlock(block)`。
2. **紧凑前缀与标准动词分派（`parseReplyLine`）**：
   - 先检查无空格紧凑形式：`moveX,Y`、`scrollDY[,DX]`、`sleepMS`。
   - 再拆首词 `splitFirstToken` 并匹配 31 原语 + 11 个直写 Ink 工具；若命中 27 个 `retiredLegacyVerbs` 或未注册的点号命名空间（如 `foo.bar`，但豁免编号列表 `1. Done`），直接抛出 `DesktopControlError.unsupportedCommand`。
3. **引号感知参数解析**：
   - `label` 和 `canvas` 使用 `findUnquotedColon` 与 `tokenizeRespectingQuotes`，确保 `label 100,200 font "SF Pro" : Status: OK` 既不会把带空格字体名拆断，也不会把正文中的冒号误当作头部分隔符；未闭合引号直接抛 `.invalidFontName`。
4. **自然语言与命令的精细消歧（实战踩坑后的三道保险）**：
   - **Title-Case 英文句豁免**（`isCapitalizedEnglishWord`）：像 `"Click the button below."`、`"Press enter to continue."`、`"Text me later."` 这类首字母大写的英文自然语言句子，识别为 `.prose` 而非命令报错。
   - **轻度 Markdown 装饰剥离**（`unwrapDecoratedCommandCandidate`）：低推理模型偶尔会吐出 `` `hotkey spotlight` ``、`- move 500,300` 或 `1. press enter`。解析器先按 `.prose` 兜底，仅当剥离列表前缀/成对反引号后**能严格通过 `parseReplyLine` 解析成合法规范命令**时，才提拔为 `.command`。
   - **粘连旁白+命令安全拆行**（`splitInlineProseAndCommand`）：遇到 `我先打开应用。hotkey spotlight` 或 `Opening now. move 400,200` 这种漏掉换行的输出，仅在句末标点（`。！？：.!?`）、分句标点或中文后空格处切分，且**严格要求后缀首词为纯小写 ASCII 规范动词**，并对高歧义动词加额外门禁（如 `stop`/`hangup`/`inspect`/`release` 仅限中文句末标点后才拆，`text` 仅限明确句末标点后才拆，杜绝把 `"正在检查 text 输入框。"` 误切）。

#### `response.incomplete` 与半截行截断保护

当上游因 `max_output_tokens` 或超时返回 `response.incomplete` 时，系统通过三道联动机制保护桌面和对话链状态：

1. **Prompt 链断链保护（`TerraResponsesClient.swift:605, 2685–2699`）**：`TerraSSEParser` 置 `lastResponseWasIncomplete = true`，`TerraResponsesClient` 明确**不推进** `lastServerResponseID` 与 `syncedItemCount`，而是调用 `resetServerChain()`，确保下一轮不会挂在一条残缺服务端响应的 `previous_response_id` 上。
2. **已完成命令不受影响**：截断前所有已经以 `\n` 结尾的合法命令，早就在流式到达时入队并按序执行，无需重来。
3. **尾部半截行与半截补丁的 Fail-Closed 防护**：
   - `finalizeCurrentResponse()` 调用 `replyState.parser.finish()` 冲刷残留的 `lineBuffer`：任何被腰斩的命令（如 `move 400,`、`box 100,200,`、`ink text1 white 20 400,`、`press `）都会在 `parseReplyLine` 的强参数校验中抛出 `DesktopControlError`，转为 `.error(line:error:)`——**绝不执行**，同时立即撤销残留的流式 `ink text1` 预览（`cancelActiveStreamingInkTextPreviewIfAny()`），并将 Tier-3 `"Use ..."` 错误诊断压入 `replyState.errorDiagnostics`，自动触发下一轮续跑自愈。
   - 若截断发生在 `*** Begin Patch` 内部，`finish()` 吐出的未闭合补丁块在 `ApplyPatchProcessor.parse()` 中因缺少 `*** End Patch` 直接抛出 `PatchError.malformedEnvelope`，**绝不对 VFS 文件做半截写入**。

> **工程细节注记**：当前 `RealtimeEvent.responseDone` 未向上层透传 `lastResponseWasIncomplete` 布尔值，因此在极端情况下若截断恰好落在某条语法合法的前缀处（例如 `text Hello` 被截断在 ` world` 之前），`finish()` 仍会按单行处理；但所有带不完整坐标/参数/冒号/补丁头的残缺行都会被严格校验拦死。

---

### 3.2 零等待视觉先行（Sub-line Streaming，PR #50 TTFT-3）

对用户而言，真正决定「像不像真人副驾」的往往不是后台跑多快，而是**屏幕上的第一帧视觉反馈何时出现**（`turn.ttf_meaningful`）。

常规流式解析器都要等 `\n` 才行动；Skydive 在 `consumeAssistantDelta` 里多走了一步——每喂入一个 `delta`，处理完已换行条目后，立刻调用 `updatePartialLineStreamingPreview()` 查询 `replyState.parser.currentPartialPreview()`，对**尚未换行的 `lineBuffer`** 进行 Sub-line 分类：

#### 1. 安全分类器：`classifyPartialLine`（`DesktopCommandSyntax.swift:1880–2030`）

把未完成行提前上屏的最大风险是**「命令源码闪烁」**（比如屏幕底部先闪出 `hot`，一瞬间变成 `hotkey spotlight` 又消失）。Skydive 通过**保守白名单 + 尾部扣留**把闪烁压到零：

- **立刻返回 `.none`（静默缓冲）的场景**：
  - 处于 `insidePatch` 或 `insideCodeFence` 内；
  - 首字符属于 `*`（可能是 `*** Begin Patch`）、`` ` ``（代码围栏/反引号命令）、`{`（JSON `appAction`）、`-` / `•` / ASCII 数字（可能是装饰列表命令）；
  - ASCII 英文开头但**尚未出现第一个空白字符**（例如 `"sl"`、`"ink"`、`"mo"`）：必须等到空格出现，确认首词不在 `allNonProseFirstTokens`（31 规范命令 + 11 Ink 工具 + 27 废弃旧动词）、不是紧凑前缀（`move100,200` / `sleep250`）、也不是点号命名空间后，才判定为 `.prose`。
- **立刻上屏 `.prose` 的场景**：
  - 首字符为 CJK / 全角字符（如 `"正"`、`"我"`）——规范命令永远以小写 ASCII 开头，**第一个中文字到达瞬间即可 100% 确定是旁白**，零延迟推送至底部液态胶囊！
  - 通过首词校验的英文自然语言句子。
  - **尾部命令前缀扣留（`stripTrailingAmbiguousInlineCommand`）**：若旁白末尾在标点或中文空格后跟上了小写 ASCII 命令前缀（如 `"我先打开应用。hot"`），或存在未闭合的双引号 `"`（如 `canvas open title "Note. move 100,200`），实时把可疑尾部截掉暂存，只渲染安全前缀 `"我先打开应用。"`，杜绝命令泄漏进旁白胶囊。
- **立刻上屏 `.inkText1` 的场景（`parsePartialInkText1`）**：
  - 只要识别出 `ink text1 [COLOR] [SIZE] X,Y:`（或简写 `text1 ...:`）中的**冒号 `:`** 且坐标/颜色/字号全部通过 `parseInkText1Header` 校验，哪怕正文还没吐出第 1 个字符，立刻返回 `.inkText1(preview)`！

#### 2. 与 265ms 液态胶囊动效无缝重叠（`InkTextPillAnimation.swift`）

`ink text1` 的标志性入场动效有 3 个前置阶段，总耗时恰好 **`265 ms`**（`InkTextPillTiming.default`）：

```text
0 ms          133 ms      198 ms          265 ms                        \n 到达 (isStreaming: true -> false)
|── dotToRing ─|─ ringHold ─|─ ringToMiniPill ─|────── .streaming ──────|─ metaballDetach ─|─ hold ─|─ fade ─| settled
   模糊黑点→空心环   短暂停顿      拉伸成胶囊[ ●]     文字左→右流式展开(保留白点)     液态水滴分离(150ms)  1.10s    150ms  0% GPU
   |<========== 265 ms 动效完全与 SSE 正文生成并行重叠 ==========>|
```

- **过去（等 `\n` 才画）**：用户先等 LLM 花 300–600ms 吐完整行正文，再等 265ms 胶囊入场，总计 565–865ms 才看到字。
- **现在（冒号 `:` 即触发）**：
  1. 冒号到达瞬间，`projectStreamingInkText1` 以稳定 `UUID` 写入 `InkLayer`（`isStreaming: true`），动画时钟启动。
  2. 在 `elapsed < 265ms`（`timing.miniPillEnd`）期间，后续 SSE 正文 delta 到达时，`.onChange(of: text)` 只更新文本度量 `metrics` 并直接返回，**绝不重置 `animationStartTime`**——等胶囊刚舒展完成，正文 token 已经到位！
  3. 超过 `265ms` 后，增量前缀追加（`newText.hasPrefix(oldText)`）执行 **C0 连续重锚定**：先算出当前已显现字符数 `prevRevealed`，再把 `animationStartTime` 平滑平移到 `now - (miniPillEnd + (prevRevealed / newCount) * newStreamDur)`，文字流式推进绝不回跳、不闪烁。
  4. 流式期间若网络短暂停顿，`evaluate(..., isStreaming: true)` 会优雅地停留在 `.streaming` 末尾并保持右侧小白点 `●` 存活，**绝不提前断开液态水滴**。
  5. `\n` 到达时，`handleParsedStreamItems` 认领该 `UUID` 并交给队列终结器 `InkLayer.finalizeStreamingText1(id:command:canvasFrames:)`，**在原 `UUID` 上原位把 `isStreaming` 置为 `false`**；视图监听 `.onChange(of: isStreaming)` 将时钟对齐 `streamEnd`，丝滑衔接 `metaballDetach` → `settled`（归零空闲 GPU/CPU 消耗）。

#### 3. 两个防止 Sub-line 竞态的精巧护栏

- **FIFO 屏障（`canStreamInkText1PreviewNow()`，`DesktopSession.swift:1806–1820`）**：
  如果队列里还有尚未执行完的 `.ink`、`.annotationsClear`（`clear`）、`.canvas` 或任意外部观察动作（`observationRequiringCommands`），则**暂缓提前投影 `ink text1`**；等 `drainPendingCommands` 排空队列、清掉 `executingCommandKind = nil` 后，立刻主动补调一次 `updatePartialLineStreamingPreview()`。这彻底杜绝了 `clear\nink text1 ...` 时「新胶囊抢先画出来又被前面的 `clear` 一巴掌擦掉」的乱序 Bug。
- **重叠旧标签暂存回滚（`InkLayer.stashedTextsByStreamingID`，`InkTracking.swift:218, 668–795`）**：
  当流式 `ink text1` 预览与同屏已有正式胶囊位置重叠时，不会永久删除旧胶囊，而是按 `[displayID: [streamingUUID: [InkText]]]` 暂存。若该流式行在 `\n` 前被取消、打断或校验报错，`cancelStreamingText1` / `cancelAllStreamingTexts` / `finalizeStreamingText1` 异常处理会**自动恢复被暂存的正式胶囊**；只有成功转正才彻底丢弃旧副本。若用户在流式期间手动点掉胶囊，还会置 `replyState.dismissedStreamingText1 = true`，阻止 `\n` 到达时将该胶囊「复活」。

---

### 3.3 执行调度、节奏控制与安全护栏

当完整命令从 L1 涌入 `pendingCommands` 后，L2 的 `drainPendingCommands(epoch:runnerID:)` 与 L3 的 `CommandExecutor` 负责在**极速吞吐**与**零盲操安全**之间取得平衡。

#### 1. 单消费者 FIFO + 离主线程注入 + 去重分层节奏

- **严格保序**：`pendingCommands` 是元组数组 `(rawLine, command, streamingInkTextID)`，全局同一时刻至多只有一个 `commandRunnerTask` 按 FIFO 顺序消费；单批硬上限 `defaultMaxCommandsPerBatch = 100`（`SKYDIVE_MAX_COMMANDS_PER_BATCH`），超出自动截断防失控。
- **零主线程阻塞**：`CommandExecutor` 所有鼠标移动、点击、滚轮、按键、Unicode 文本、热键事件均通过 `VirtualInput.performOffMain` 派发到非主线程，确保 Liquid Glass 动画与中断监听永不掉帧。
- **精确去重 Pacing（杜绝双重睡眠）**：

| 动作场景 | 底层执行耗时（`DesktopInput` / `ClickPacing` / `DesktopAction`） | 命令间附加间隔（`interCommandSettleNs`） | 设计意图 |
|---|---|---|---|
| **连续无修饰普通按键**（方向键/字母/数字/空格，排除 `return`/`tab`/`escape`） | `PressPacing.rapidUnmodified`：`10ms down + 15ms post-up` ≈ **`25 ms/key`** | **`0 ms`** | 避免双层叠加睡眠，兼顾游戏/列表高速导航与 macOS 事件队列稳定性 |
| **修饰键组合 / 边界键**（`cmd+...`、`return`、`tab`、`escape`）或 `press ↔ text` | `PressPacing.standard`：`18ms down + 24ms post-up` ≈ **`42 ms`** | **`30 ms`**（`keyboardPacingSettleNs`） | 保护 UI 确认/弹窗切换/输入法焦点不丢键 |
| **指针链式组合**（`move → click/hold/release`、`hold → move`） | `CursorMovementPlan`：`fast` 未拖拽 **`0 ms` 瞬移**、拖拽 8 步 `48 ms`；`balanced` `1200 pt/s` / `deliberate` `650 pt/s`（600pt 对数曲线） | **`0 ms`** | 移动到位即点击，消除无意义的悬停延迟 |
| **鼠标点击** | `ClickPacing.fast`：单点 **`36 ms`**（`10+14+12ms`），双击 **`68 ms`**；`ClickStateTracker` 在 `doubleClickInterval` & `4pt` 内自动递增 `clickState 1→2→3` | 后续动作前 **`80 ms`**（`uiTriggerTransitionSettleNs`） | 给菜单展开、输入框获焦、Spotlight 弹出留足窗口切换时间 |
| **热键 `hotkey`** | `18ms down + 24ms post-up` | 后续动作前 **`80 ms`** | 同上；若是 `hotkey spotlight` 则额外挂接 Spotlight 焦点验证锁 |

- **严格 `release`-first 不变量（`DesktopInput.InputGuard`）**：只要当前有按住的键或修饰符，拒绝执行 `text`、`hotkey`、`confirm` 或重复 `press` 同一按键；有按住鼠标键时拒绝再次 `hold` 鼠标键。违者直接返回 Tier-3 `"Use release before ..."` 纠错提示。

#### 2. 双模式 `sleep [MS] [hard]` 与通用提前退出（`AdaptiveWaitController.swift`）

大模型经常在启动 App 或跳转页面后写 `sleep 2000` 保底，但窗口往往 `400ms` 就渲染好了。反过来，当用户明确说「慢一点，每秒按一次」或要精准按住某键 `1000ms` 时，又**绝对不能**提前结束睡眠。

Skydive 用同一个原语 `sleep [MS] [hard]`（上限 clamp 至 `60,000 ms`）统一解决两种需求：

- **Strict Hard 模式（`hard == true` 或 `MS < 500`）**：直接走 `sleepCheckingEpoch`，**绝不调用视觉早退检测**，严格等满目标毫秒数（但仍可在新轮次/打断时 `<5 ms` 唤醒）。
- **Adaptive Soft 模式（`hard == false` 且 `MS >= 500`）**：每 `100 ms` 轮询一次 `EarlyExitWaitDetector`（100% App 无关，只依赖两个通用信号：**前台应用 PID 变化** + **`SCStream` 15 fps 32×20 灰度缩略图 MAD**），度过 `minFloorMs = 200 ms` 且观测到宏观事件（PID 切换或 `baselineMAD >= 8.0`）后，按三条路径判定就绪即提前退出：
  1. **静态/常规界面收敛**：连续 **2 帧**帧间差异 `interFrameMAD <= 2.2`。
  2. **跨应用动态界面**（如相机预览、视频、持续动画）：前台 PID 切换 `>= 400 ms`（若无宏观视觉跳变则 `>= 600 ms`）且连续 3 次帧间差异处于有界平稳区 `<= 18.0`。
  3. **应用内动态界面**（如 Tab/Modal 内嵌动画）：宏观视觉跳变后 `>= 400 ms` 且连续 4 次帧间差异 `<= 14.0`。
- 每次睡眠结束后均记录 `sleep.executed`（含 `requested_mode`、`effective_mode`、`requested_ms`、`actual_ms`、`saved_ms`、`early_exited`、`exit_reason`），量化省下的每一毫秒。

#### 3. 批后智能稳帧与冗余截屏裁剪

- **批间冗余截屏裁剪**（`shouldSkipIntermediateCapture`）：当开启多帧调试（`batchScreenshotLimit > 1`）时，自动跳过 `move → click/hold` 以及 `外部动作 → sleep` 之间的过时截图；默认生产配置 `defaultMaxBatchScreenshots = 1` 只发批末最新一帧，保护 Prompt Cache 与视觉 token 预算。
- **批末运动稳定提前截屏**（`performPostActionSettleBeforeContinuation`）：如果整批需要观测的命令**全部是** rapid unmodified `press`，不再盲等 `100ms`（`fastPostActionSettleNs`），而是直接监听 `SCStream` 32×20 缩略图运动稳定，画面一停立刻截屏进入下一轮！

#### 4. macOS 27.3 Spotlight（`com.apple.campo`）焦点验证锁（`SessionCaptureCoordinator.swift:20–365`）

启动应用最经典的灾难是：`hotkey spotlight` 偶发没弹出（比如权限或输入法吞键），紧接着队列里的 `text Notes` + `press enter` 直接盲打进了用户当前正在写的 Slack 聊天框或代码编辑器！

更棘手的是 macOS 运行时物理特性：WindowServer 窗口属主名随系统语言本地化（中文是 `"聚焦"`），且 **macOS 27.3 将 Spotlight 搜索栏迁入了 `/System/Applications/Siri AI.app`（Bundle ID `com.apple.campo`，属主名 `"Siri"` / `"Siri AI"`）**，而且关闭时窗口并不销毁而是 `alpha = 0`，同时还可能存在右上角普通 Siri 浮窗干扰。

Skydive 的两段式 **Fail-Closed 焦点验证锁**彻底封堵了这个隐患：

1. **热键前拍基线快照（Guard 1）**：执行 `hotkey spotlight` 前，按运行中进程 Bundle ID（`com.apple.Spotlight` 与 `com.apple.campo`，无 PID 时才退回本地化名称）枚举 `CGWindowListCopyWindowInfo`，记录 `preHotkeySpotlightSnapshot`；对 `com.apple.campo` 施加严格几何/层级门禁：`alpha > 0.01`、`layer >= 20`、`width >= 480 && height >= 40`、且水平中心落在任意显示器中轴 `±120 pt` 内（直接排除右上角常规 Siri 浮窗）。
2. **后续键盘命令前校验增量（Guard 2）**：`hotkey spotlight` 执行后置 `replyState.awaitingSpotlightVerification = true`。在同批后续任何 `.text` / `.press` / `.hold`（`spotlightGuardedFollowUpCommands`）执行之前，`verifySpotlightBeforeCommandIfNeeded` 每 `25 ms` 轮询 WindowServer（最长 `350 ms`）：
   - 传统 Spotlight 只要可见即通过；
   - `com.apple.campo` **必须出现不在 `preHotkeySpotlightSnapshot` 中的新窗口 ID**（若前置快照本身查询失败则直接 Fail-Closed 返回 `false`），防止把原本开着的 Siri 窗口误判成新弹出的 Spotlight。
3. **验证失败即熔断**：超时未见新 Spotlight 浮窗，立即置 `abortedBatchOnError = true`、清空全部剩余队列、上报 `spotlight.focus_verification_failed` 并返回诊断提示，**一字不落打进误目标应用**。

#### 5. 投机连按微批看门狗（`RapidPressBurstWatchdog.swift`）

允许模型在一轮里激进批处理连续方向键/导航键（`press left` × 5）能带来极高吞吐，但如果第 2 步就撞墙或弹出模态框，继续盲按后面 3 步就会跑偏。

当同批连续 rapid unmodified `press` 达到 **`>= 3` 步**（`minimumBurstLength = 3`），`RapidPressBurstWatchdog` 自动激活两级熔断：

- **Tier 1（1 步立刻截断）**：任意一步执行前/后发现前台外部应用 PID 切换（`foregroundAppChanged`），立刻中止并丢弃全部剩余队列。
- **Tier 2（连续 2 次视觉无变化截断）**：基于 `SCStream` 32×20 灰度缩略图计算局部 `4×4` 最大分块差值（`thumbnailMaxBlockMAD`）。连续 **2 步** `< 3.5`（`defaultNoOpThreshold`）即判定撞墙/无效果，立即截断剩余按键并上报 `rapid_press_burst.aborted`！
- **适配 15 fps `SCStream` 物理特性**：
  - 按帧单调 `sequence` 去重，且忽略时间戳早于当前按键开始的滞后帧（`reading.timestamp < stepStartedAt`），不误记 no-op；
  - 当 damage-driven 的 `SCStream` 连续 `>= 95 ms`（`defaultStreamNoDamageIntervalSeconds`，容忍 60Hz 显示器 5-vsync `83.3 ms` 抖动）未产生新帧时，明确记为 1 次视觉静默 no-op。

#### 6. Fail-Fast 熔断与 Tier-3 自愈闭环

`drainPendingCommands` 的 `catch` 块坚持 **Fail-Fast**：一旦批内某条命令执行抛错，立刻回滚该失败步的外部动作记录，置 `abortedBatchOnError = true`，**清空所有尚未执行的 `pendingCommands`**（后续本轮尚未到达的流式命令在 `enqueueParsedCommand` 也会直接被丢弃），取消一切流式 `ink text1` 预览，并把 `SkydiveSystemPrompt.errorUsageHint(for:)` 生成的规范 `"Use ..."` 诊断收集进 `replyState.errorDiagnostics`。当响应结束时，`shouldContinueAfterResponse()` 检测到非空错误诊断，自动附带最新屏幕截图和报错原因进入下一轮续跑，让模型原地自我纠偏。

---

### 3.4 混合流中的 `*** Begin Patch` 长期记忆旁路

用户在交互中随口说一句「记住以后默认用深色主题，然后帮我打开设置」——传统架构要么得拆两轮调用，要么记忆写盘卡住鼠标点击。Skydive 允许模型在**同一条 `reply` 文本流**中自然夹杂 VFS 补丁块：

```text
好的，已记住你的偏好，现在帮你打开设置。
*** Begin Patch
*** Update File: preferences.md
@@
 - Always reply concisely
+- Prefer dark theme by default
*** End Patch
hotkey spotlight
sleep 250
text System Settings
press enter
```

#### 流内拦截与异步并发执行（`DesktopSession.swift:2033–2070` + `ApplyPatchProcessor.swift`）

1. **沙箱白名单校验（`ApplyPatchProcessor.validateVFSPath`）**：只放行 4 类相对 VFS 路径——`notes.md`、`memory.md`、`preferences.md` 和 `task<数字>/notes.md`；任何 `/`、`~`、`..`、`\` 或未知路径一律拒绝（`PatchError.invalidFilePath`）。
2. **长期记忆安全净化与幂等合并**：对 `memory.md` / `preferences.md` 的写入，通过 `VFSMemoryStore.transform` 原子执行，自动经过 `MemoryConsolidator.sanitizeCandidate` 过滤敏感/噪声内容、`mergeAdditiveLines` 按归一化 key 去重追加（防止误覆写已有记忆），并受 `defaultMaxEntriesPerFile` 上限裁剪，同时产出 `[Memory updated]` 增量通知供下一轮 Tier-2 Header 追加（**0% 破坏 Tier-1 Prompt Cache**）。
3. **非阻塞异步旁路**：`ReplyStreamParser` 在遇到 `*** End Patch` 时发射 `.patchBlock(block)`；`DesktopSession.applyVFSPatchBlock` 立即清除 `unactedVoiceBuffer` 并启动一个独立的 `Task` 注册进 `pendingVFSPatchTasks[patchTaskID]`，**立即返回**——完全不阻塞后续 `hotkey spotlight` 等 GUI 命令入队与执行！
4. **三重生命周期一致性保证**：
   - **轮末收口汇合**：`finalizeCurrentResponse()` 在 `await runner.value` 之后，显式 `for task in patchTasks { await task.value }`，保证在决定是否续跑或结束本轮前，所有 VFS 补丁摘要（`replyState.patchSummaries`）与界面记忆列表都已同步落盘。
   - **纪元围栏**：每个异步 Patch Task 捕获启动时的 `let epoch = turnEpoch`；写盘完成后若 `epoch != self.turnEpoch`（已被新轮次打断），绝不把陈旧的摘要/错误回写到新轮次的 `replyState` 中。
   - **清空即刻取消**：当用户在 UI 触发清空全部记忆（`state.onMemoryCleared`），`DesktopSession` 立即遍历取消所有在途 `pendingVFSPatchTasks` 并清空 `MemoryConsolidator` 缓冲，杜绝「刚点清空又被旧异步任务写回」的幽灵数据。

---

### 3.5 `turnEpoch` 毫秒级刹停机制

无论是用户在语音中中途打断、连按双 `Esc`（`DoubleEscapeDetector`），还是物理鼠标/键盘抢占（`PhysicalInputMonitor`），命令解释器必须在 **`<5 ms`** 内把正在运转的整条流水线稳稳刹住（网络层 HTTP/2 `RST_STREAM` 与语音合并细节见 [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md)）：

```mermaid
flowchart TD
    Trigger["中断源：确认语音 Barge-In / 双 Esc / 物理键鼠介入 / interrupt()"] --> Bump["epochCoordinator.advance()<br/>单调 UInt64 turnEpoch += 1"]
    Bump -->|"NSLock 外同步触发全部 waiters"| Wake["<5ms 立刻唤醒所有 sleepCheckingEpoch<br/>(soft sleep / sleep hard / 80ms·30ms pacing /<br/>Spotlight 轮询 / SCStream 稳帧等待)"]
    Bump --> CancelTasks["取消 activeTurnTask / commandRunnerTask / finalizeResponseTask<br/>清空 pendingCommands"]
    Bump --> CleanVisual["cancelAllStreamingInkTexts()<br/>(撤掉未转正流式胶囊并恢复 stashed 旧标签)<br/>+ 底部旁白 67ms 擦除退出"]
    Bump --> Release["commandExecutor.releaseAllHeldInputs()<br/>原子逆序释放：普通键 → 鼠标键 → 修饰键"]
    Bump --> Fence["异步边界围栏<br/>guard !Task.isCancelled, epoch == turnEpoch<br/>陈旧截图 / 迟到 Patch / 续跑自动自毁"]
    Release --> Handoff{"本轮是否已执行外部 OS 动作?<br/>(activeTurnExecutedExternalAction)"}
    Handoff -- "否 (0 副作用)" --> Unacted["交由 Branch A 语音片段合并或干净丢弃"]
    Handoff -- "是 (已触碰 OS)" --> Summary["截留最近 <=5 条动作摘要<br/>(activeTurnExternalActionDescriptions)<br/>→ 下一轮 Tier-2: Interrupted prior turn executed: ...<br/>+ 强制拍新图，绝不重放旧语音"]
```

核心工程亮点在于**`TurnEpochCoordinator` 与 `sleepCheckingEpoch` 的零轮询回调唤醒**（`AdaptiveWaitController.swift:10–51, 221–262`）：

- 每次进入睡眠，都会创建一个子 `sleepTask = Task { try await Task.sleep(nanoseconds:) }`，把 `{ sleepTask.cancel() }` 注册到 `TurnEpochCoordinator.waiters` 字典中。
- 一旦 `bumpTurnEpoch()` 调用 `epochCoordinator.advance()`，在锁内原子递增 `_epoch` 并取出所有回调，锁外立刻同步执行 `sleepTask.cancel()`——不需要等任何 100ms 轮询 tick，因此即使是 `sleep 10000 hard` 也能在 **`<5 ms`** 内退出！
- 紧随其后，`CommandExecutor.releaseAllHeldInputs()` 在锁内快照并清空 `_state.heldKeys` / `_state.heldButtons`，严格按**常规键（逆序）→ 鼠标按键（逆序）→ 修饰键（逆序逐位剥离 `CGEventFlags`）**发送合成松开事件，确保拖拽或组合键被半路掐断时，macOS 永不残留「卡死的 Shift / Command / 鼠标左键」。

---

## 4. 关键观测指标、工程数字与设计原则（Tech-Talk 速览）

### 4.1 延迟里程碑全链路遥测

Skydive 在 `DesktopSession` 与 `TelemetryLogger` 中为每一轮交互打下**四级单调递增延迟里程碑**，精准定位瓶颈究竟在网络 TTFT、视觉首字还是首动作执行：

| 里程碑事件（JSONL `name`） | 关键字段 | 触发时机 | 代表的用户体感 |
|---|---|---|---|
| `turn.ttf_acknowledge` | `ms_since_turn_start`, `ms_since_speech_stop`, `source` | `submitPrompt` 立即触发 | 200ms 实时听写 HUD 确认「我听到了」 |
| `assistant.first_token`<br/>`protocol.ab_timing`（`stage: "first_token"`） | `first_token_ms`, `command_protocol: "skydive_31"`, `schema_prompt_chars` | 首个非空 `response.output_text.delta` 到达 | 模型真正开始吐字（TTFT） |
| `turn.ttf_meaningful` | `first_visible_glyph_ms`, `kind`（`ink_text1`/`prose`/`label`）, `streamed`（`Bool`） | Sub-line 旁白首词/首字上屏，或 `ink text1` 冒号后首字上屏 | **屏幕上首次出现有意义的视觉信息** |
| `protocol.ab_timing`（`stage: "first_command_dispatch"`）<br/>`turn.ttf_action` | `first_command_dispatch_ms`, `first_external_action_ms`, `tool` | 首条完整命令开始分派 / 首个外部 OS 动作落地 | **电脑第一次真正动起来** |

### 4.2 核心工程数字一览

| 工程指标 | 验证数值 | 来源依据 |
|---|---|---|
| 协议原语总数 | **31** 条命令 + **11** 个 Ink 工具 + **34** 个 macOS Symbolic HotKey | `SkydiveAppEvent.Command.Kind`, `SymbolicHotKey` |
| JSON Tool Schema 税 | **0 token**（纯文本 `reply` 协议内嵌于 Tier-1 缓存前缀） | `SkydiveSystemPrompt.swift` |
| 视觉入场动效重叠 | **265 ms**（`133 + 65 + 67 ms` 与 SSE 正文流完全并行） | `InkTextPillTiming.default` |
| 连续无修饰按键节奏 | **`~25 ms/key`**（`10ms down + 15ms post-up`，命令间 `0 ms` 去重） | `DesktopInput.PressPacing.rapidUnmodified` |
| 默认鼠标点击开销 | 单击 **`~36 ms`** / 双击 **`~68 ms`**；`fast` 移动 **`0 ms`** 瞬移 | `ClickPacing.fast`, `CursorMovementPlan` |
| Soft `sleep` 早退检测 | `>= 500 ms` 启用，每 **`100 ms`** 轮询 PID + 32×20 MAD（最低 `200 ms`） | `EarlyExitWaitDetector` |
| Spotlight 焦点锁超时 | 最长 **`350 ms`**（每 `25 ms` 轮询），`com.apple.campo` 居中容差 `±120 pt` | `SessionCaptureCoordinator.swift` |
| 投机连按看门狗 | `>= 3` 步激活；PID 变化 **1 步**截断，局部 `4×4` MAD `< 3.5` **连续 2 步**截断 | `RapidPressBurstWatchdog.swift` |
| Epoch 刹停唤醒延迟 | **`<5 ms`**（覆盖 `sleep hard`、pacing、Spotlight 轮询、稳帧等待） | `TurnEpochCoordinator` + `sleepCheckingEpoch` |
| 单批命令硬上限 | **`100`** 条/轮（默认 `defaultMaxBatchScreenshots = 1`） | `DesktopSession.swift` |

### 4.3 六条可复用的实时 AI Agent 设计原则

1. **把换行符变成执行边界，而不是等整段 JSON 闭合。** 在高频、低延迟的人机协同场景里，面向行的极简 DSL 比 JSON Tool-Calling 天然少一个量级的协议开销，并原生解锁「边吐边执行」。
2. **能 Sub-line 就绝不等换行，但必须对未完成行做防闪烁白名单。** 视觉反馈（旁白与 `ink text1`）永远比完整句子更早有价值；把 265ms 动画隐藏进 LLM token 流里，等价于白赚 265ms 的主观速度提升。
3. **吞吐靠乐观批处理，安全靠廉价本地信号实时熔断。** 不要为了怕出错把每一步都变成「1 动作 + 1 截屏 + 1 次 LLM 往返」；让模型大胆批处理，但在客户端用几乎零成本的 OS 信号（前台 PID、WindowServer 窗口快照、`SCStream` 32×20 缩略图 MAD）做毫秒级看门狗与 Fail-Fast 截断。
4. **控制流与副效应旁路解耦，收口时再汇合。** GUI 动作必须严格 FIFO，但长期记忆 VFS 补丁完全可以与鼠标键盘异步并行，只在轮末 `finalizeCurrentResponse` 汇合，兼顾吞吐与一致性。
5. **取消原语必须是事件驱动的纪元广播，而不是靠轮询发现。** 用单调 `turnEpoch` + 注册式回调把所有异步等待串成一张网，任何打断都能在 `<5 ms` 内穿透最深层的 `sleep hard`，并保证陈旧协程在每个 `await` 后自动退场。
6. **宽容接收模型输出，严苛执行外部副作用。** 对无害的排版噪声（反引号、列表符、Title-Case 英文句、漏换行旁白）做保守容错；但对坐标越界、残缺参数、未闭合补丁、未释放修饰键、未弹出的 Spotlight 一律 Fail-Closed，并把精简的 `"Use ..."` 诊断立即反馈给下一轮自愈。

---

## 附录：源码模块、关键符号与遥测索引（`c097ef9`）

| 文件路径 | 核心符号 | 关键契约与常量 |
|---|---|---|
| `swift/Sources/CopilotSkydive/Transport/TerraResponsesClient.swift` | `TerraSSEParser`, `TerraResponsesClient` | 字节级 `byteBuffer: [UInt8]` 跨包 UTF-8 解码；`response.output_text.delta` / `response.completed` / `response.incomplete`；`lastResponseWasIncomplete` 触发 `resetServerChain()` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopCommandSyntax.swift` | `DesktopCommandSyntax`, `ReplyStreamParser`, `StreamItem`, `PartialLinePreview`, `PartialInkText1Preview` | 31 原语 + 11 Ink 工具双格式解析；27 个 `retiredLegacyVerbs`；`maxTextUTF16Length = 4096`；`classifyPartialLine` / `parsePartialInkText1` / `stripTrailingAmbiguousInlineCommand` / `splitInlineProseAndCommand` / `unwrapDecoratedCommandCandidate` |
| `swift/Sources/CopilotSkydive/Skydive/SkydiveAppEvent.swift` | `SkydiveAppEvent.Command.Kind`, `CursorSpeedPreset`, `Point`, `Ink` | 31 个规范命令枚举；`fast` / `balanced` (`1200 pt/s`) / `deliberate` (`650 pt/s`) 速率预设；`immediateSpeedThresholdPtPerSec = 6000.0` |
| `swift/Sources/CopilotSkydive/Skydive/DesktopSession.swift` | `ReplyTurnState`, `consumeAssistantDelta`, `updatePartialLineStreamingPreview`, `canStreamInkText1PreviewNow`, `handleParsedStreamItems`, `applyVFSPatchBlock`, `enqueueParsedCommand`, `drainPendingCommands`, `finalizeCurrentResponse`, `shouldContinueAfterResponse`, `interruptActiveTurnSilently` | 四通道分发中枢；`pendingCommands` FIFO；`pendingVFSPatchTasks` 异步旁路与清空取消；`defaultMaxCommandsPerBatch = 100`；`externalOSActionCommands` 与 `observationRequiringCommands` 集合划分；四级 TTF 里程碑遥测 |
| `swift/Sources/CopilotSkydive/Skydive/AdaptiveWaitController.swift` | `TurnEpochCoordinator`, `EarlyExitWaitDetector`, `sleepCheckingEpoch`, `performAdaptiveSleep`, `SleepExecutionOutcome`, `interCommandSettleNs`, `performPostActionSettleBeforeContinuation` | `<5 ms` 纪元唤醒；`fastPostActionSettleNs = 100ms` / `uiTriggerTransitionSettleNs = 80ms` / `keyboardPacingSettleNs = 30ms`；soft `sleep >= 500ms` 每 `100ms` 轮询 PID + 32×20 MAD 早退 |
| `swift/Sources/CopilotSkydive/Skydive/SessionCaptureCoordinator.swift` | `SpotlightWindowSnapshot`, `spotlightWindowMatch`, `isSpotlightVisibleAfterHotkey`, `verifySpotlightBeforeCommandIfNeeded`, `shouldSkipIntermediateCapture` | `com.apple.Spotlight` + macOS 27.3 `com.apple.campo` 双模焦点验证锁（`350ms` 超时 / `25ms` 轮询 / `layer >= 20` / `>= 480x40` / `±120pt` 居中 / Guard 2 新增窗口 ID 校验） |
| `swift/Sources/CopilotSkydive/Skydive/RapidPressBurstWatchdog.swift` | `RapidPressBurstWatchdog`, `ThumbnailReading`, `AbortDecision` | `minimumBurstLength = 3`；Tier 1 PID 突变 1 步截断；Tier 2 局部 `4×4` `maxBlockMAD < 3.5` 连续 2 步截断（含 `sequence` 去重与 `95ms` 静默阈值） |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopInput.swift` | `CommandExecutor`, `DesktopInput.PressPacing`, `DesktopInput.InputGuard`, `releaseAllHeldInputs` | 全量离主线程 `VirtualInput.performOffMain` 执行；`rapidUnmodified` (`25ms`) / `standard` (`42ms`) / `boundaryKeyCodes = {36, 48, 53}`；`sleep` 上限 `60,000 ms`；严格 `release`-first 与逆序原子释放 |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopAction.swift` & `ClickPacing.swift` | `CursorMovementPlan`, `PointerAccelerationProfile`, `PointerController`, `ClickPacing`, `ClickStateTracker` | 60Hz 插值与 600pt 对数曲线；拖拽 8 步 `48ms`；单点 `36ms` / 双击 `68ms`；原生 `clickState 1→2→3` 追踪（`4pt` 容差） |
| `swift/Sources/CopilotSkydive/DesktopControl/InkTracking.swift`, `InkTextPillAnimation.swift` & `Skydive/DesktopOverlayProjector.swift` | `InkLayer`, `InkTextPillTiming`, `projectStreamingInkText1`, `finalizeStreamingText1`, `cancelStreamingText1` | 11 工具逐屏隔离 Ink 状态；`265ms` 入场动效重叠 + C0 连续打字重锚定；同 `UUID` 原位转正；`stashedTextsByStreamingID` 重叠旧胶囊暂存回滚 |
| `swift/Sources/CopilotSkydive/Memory/ApplyPatchProcessor.swift` | `ApplyPatchProcessor`, `PatchSummary`, `PatchError` | `*** Begin Patch` / `*** End Patch` 解析与沙箱白名单校验（`notes.md`, `memory.md`, `preferences.md`, `task<N>/notes.md`）；长期记忆净化、去重追加与上限裁剪 |

### 关键可观测性遥测事件

- `turn.ttf_acknowledge` / `turn.ttf_meaningful` / `turn.ttf_action` — 单调递增的三级用户体感延迟里程碑。
- `assistant.first_token` / `protocol.ab_timing` — 首 token 延迟（`first_token_ms`）与首命令分派延迟（`first_command_dispatch_ms`）。
- `tool.call` / `assistant.raw_wire` / `wire.parse_error` / `command_parse_error` — 逐条命令耗时、原始线协议留痕与词法/语法拒绝诊断。
- `sleep.executed` — `requested_mode` / `effective_mode` / `requested_ms` / `actual_ms` / `saved_ms` / `early_exited` / `exit_reason`。
- `spotlight.focus_verification_failed` — Spotlight 未弹出导致的批量防盲打熔断记录。
- `rapid_press_burst.aborted` — 投机连按看门狗触发原因（`foreground_app_changed` / `consecutive_visual_no_ops`）与截断步数。
- `capture.motion_stabilized_settle` — rapid keyboard 批末 `SCStream` 运动稳定提前截屏耗时。
- `vfs_patch_applied` / `vfs_patch_error` — 流内 `*** Begin Patch` 异步落盘结果。
