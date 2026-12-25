> 🌐 Language: [English](./event-stream-multiplexing-and-rendering-architecture.en.md) | [简体中文](./event-stream-multiplexing-and-rendering-architecture.md)

# 单流多路复用事件流、流式解析与四端解复用呈现架构（Event Stream Multiplexing & 4-Surface Rendering）

> **文档范围与事实基准**：本文综合五方圆桌共识（Copilot + Claude + Codex + Gemini + Grok），系统阐述 Copilot Skydive 如何将 Azure Foundry `/openai/v1/responses` 的单路纯文本 `response.output_text.delta` SSE 字符流多路复用为 5 类语义负载，经由代际隔离、两级增量解析、FIFO 执行屏障与 8 级纯函数续轮仲裁，最终精准解复用至客户端四个独立视觉/听觉呈现面。
>
> 文中所有 Swift 文件路径（除特别注明外，均相对于 `swift/Sources/CopilotSkydive/`）、类型与方法符号、常量阈值、窗口层级及行号均已基于 `ZhaoChaoqun/Copilot-Skydive` `origin/main`（**`cad38b8`**，完整包含 PR #59 / #61 / #62 / #65 / #66）逐行核验；端到端实测时序取自真机归档会话 **`5f1ef3af`**（`events.jsonl`）。
>
> 同系列深度架构文档：[`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) · [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) · [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md) · [`multi-agent-roundtable-ai-best-practices.md`](./multi-agent-roundtable-ai-best-practices.md)

---

## 一句话看懂：核心设计哲学与三个必须对齐的边界事实

> **Copilot Skydive 的架构精髓，在于将「计算权、预览权、执行权、持久化权、任务完成判定权」彻底解耦：模型只在一条裸文本 SSE 字符流里连续吐出操作意图、过程解释、屏幕答案与记忆补丁；客户端掌控何时亚行预览、何时入队执行、何时并发落盘、何时截新图续跑，以及何时彻底收口。**

在展开细节前，先校准三个容易被误解的架构边界：

1. **“单流多路复用”指单次正式模型响应的输出流复用**：物理传输层存在 Voice Live v1 ASR WebSocket（`AzureTranscriptionClient`）与 Responses HTTP/2 SSE（`TerraResponsesClient`）两条连接；本文聚焦后者中**单条 `response.output_text.delta` 纯文本流**如何承载 5 类异构语义。
2. **5 类输出语义并不等于 5 种 `StreamItem`，且 `response.done` 不等于用户任务完成**：解析器 `DesktopCommandSyntax.StreamItem` 只有 4 个枚举分支（`.command` / `.proseLine` / `.patchBlock` / `.error`），正式屏幕视觉答案（`ink text1`、`platter` + `label`）是 `.command` 的语义子集；当网络侧 `response.completed` 抵达时，客户端 FIFO 队列与异步 VFS Patch 往往仍在执行。
3. **“四端呈现”是四种互不侵占的职责面，而非四条模型流，也非恰好四个 `NSPanel`**：每个表面按点击穿透与交互职责细分为多个非激活 `NSPanel` 与叶子可观测模型，彼此严格数据隔离、层级分层，绝不抢占同一视觉区域。

---

## 1. 为什么用「单路纯文本 SSE 流」多路复用？三层 Prompt 如何控流？

### 1.1 传输契约与协议三层模型

Copilot Skydive 通过 Azure Foundry Responses API（`POST /openai/v1/responses`）发起多模态推理。`Transport/TerraResponsesClient.swift:1638–1658` 构造的正式请求骨架如下：

```json
{
  "model": "gpt-6.1-terra",
  "instructions": "<Tier-1 静态会话契约>",
  "input": "<Tier-2 动态帧头 + 用户语音/文本 + 截图>",
  "stream": true,
  "store": true,
  "prompt_cache_key": "<conversation-key>",
  "previous_response_id": "<健康已提交前缀 ID>",
  "reasoning": { "effort": "none" },
  "max_output_tokens": 1024
}
```

整条链路必须区分三个协议层：

| 协议层次 | 编码载体 | 职责边界 |
|---|---|---|
| **HTTP/2 传输层** | SSE 字节流 | 复用长连接持续推送网络分片，支持单流 `RST_STREAM` 瞬时取消 |
| **SSE 事件层** | JSON 帧 | 封装 `response.created`、`response.output_text.delta`、`response.output_text.done`、`response.completed`、`response.incomplete`、`response.failed` |
| **模型内容层** | 面向行纯文本 DSL（`reply`） | 混编过程旁白、31 原语命令、屏幕视觉答案、VFS 记忆补丁 |

```text
data: {"type":"response.output_text.delta","delta":"我来打开"}

data: {"type":"response.output_text.delta","delta":" Teams。\nhotkey spot"}

data: {"type":"response.output_text.delta","delta":"light\nsleep 250\ntext Microsoft Teams\npress enter\n"}
```

**SSE 网络分片边界、LLM Token 边界、UTF-8 多字节字符边界与 DSL 行边界彼此完全独立**——客户端不得对任意分片做截断假设。

### 1.2 为什么放弃多工具 JSON Function Calling？

| 比较维度 | 传统 JSON Tool-Calling（31 个 Function Tools） | 单路纯文本行协议（`CommandFormat.reply`） |
|---|---|---|
| **首视觉 / 首动作延迟** | 需等待整段嵌套 JSON 参数闭合才能反序列化执行 | **亚行级预览**（首字旁白 / `ink text1` 冒号落字即渲染）+ **首 `\n` 即派发 `CGEvent`** |
| **Token 密度与缓存** | 每轮需承载 31 个工具 JSON Schema 及冗长键名 / `tool_call_id` | 31 原语完整 Tier-1 协议仅 `~8,723 chars`；单步 `move 508,527\nclick` 仅 ~12 output tokens，稳态 Prompt Cache 命中 **90%+** |
| **高频微批动作** | 容易退化为 1-tool-per-turn 或受限于工具批处理封装 | 天然支持连续微批（如 `hotkey spotlight` → `sleep 250` → `text` → `press enter` 或连续方向键） |
| **跨语义自然交错** | 需在 `content` 与 `tool_calls` 多通道间来回切分 | **单流零缝混编**：旁白、OS 控制、桌面标注、VFS 记忆补丁共享同一输出流 |
| **结构校验与兼容** | Schema 提供服务端强约束 | 客户端承担严格语法校验与 Tier-3 纠偏；同时源码保留 `.appAction` / `skydive_v1` JSON 双格式兼容（`SkydiveSystemPrompt.swift:68–72, 210–217`、`DesktopCommandSyntax.swift:2205–2217`），即使在 `reply` 流中单行合法 JSON 也可被解析为同一内部 `Command` |

### 1.3 三层 Prompt 控流体系（`Skydive/SkydiveSystemPrompt.swift`）

**Prompt 负责约束模型“应该产出什么”，客户端负责裁决“哪些内容可以预览、执行与收口”。**

| 层级 | 源码入口与行号 | 生命周期与缓存属性 | 核心控流内容 |
|---|---|---|---|
| **Tier-1 静态会话契约** | `buildSessionPrompt(_:)`<br/>`SkydiveSystemPrompt.swift:153–334` | 会话级稳定前缀（仅显示器几何、光标速度预设、用户指令或冷启动 `<user_memory>` 快照变更时重装；**routine 切图绝不调用 `setInstructions`**，锁定 Azure Prompt Cache 90%+） | 定义 31 条规范原语、`Output contract (reply)`（`:195–208`）、100% 统一截图像素坐标系与 `display_points_per_pixel` 字号换算、批处理 + 边界让渡原则（无硬编码 App 名与魔数步数）、`stop`/`hangup` 显式终结契约、以及 `*** Begin Patch` VFS 补丁语法 |
| **Tier-2 每轮动态帧头** | `buildTurnHeader(_:)`<br/>`SkydiveSystemPrompt.swift:338–429`<br/>`DesktopSession.swift:4350` | 每次用户请求 / 续轮动态拼装进 `input`，零污染 Tier-1 静态前缀 | 注入 `Date` / `Time` / `Monotonic time` / `Frame time`、`Input: voice \| text`、`Picture` 尺寸、`Composer rect`、`Round-trip time`、`Held inputs`、`Interrupted prior turn executed`、`Confirmed commands`、`[Memory updated]` 增量通知、`Focused UI` AX 摘要；**PR #66 新增（`:391–394`）**：`Active canvases (hidden from screenshot; draw inside bounds)` 与显式 `canvas <id>` 绑定提示 |
| **Tier-3 错误触发纠偏** | `errorUsageHint(for:)`<br/>`SkydiveSystemPrompt.swift:433–435`<br/>`DesktopSession.swift:3266–3273, 4431–4435` | **零常态 Token 税**：仅解析或执行失败时按需追加 `Command errors:` | 将 `DesktopControlError.errorDescription`（精确 `"Use ..."` 用法提示）打包进下一轮输入，让模型精准自愈而非在静态提示词里堆砌报错手册 |

> **为什么 Tier-2 必须动态回传 `Composer rect` 与 `Active canvases`？**
> `Capture/ScreenCapture.swift:871–873` 在构造 ScreenCaptureKit 内容过滤器时会排除 Copilot Skydive 自身窗口，避免 HUD/画布污染模型视觉感知。正因模型输入截图中看不见这些覆盖物，客户端必须通过 Tier-2 帧头显式告知活跃画布的 ID、标题、焦点与像素边界，并提示模型对矢量形状、`platter` 和 `label` 显式携带 `canvas <id>`（`SkydiveSystemPrompt.swift:391–394`，PR #66）。

---

## 2. LLM 在同一条 SSE 流中可混发的 5 类负载

`DesktopControl/DesktopCommandSyntax.swift:2088–2093` 定义了换行提交后的 4 种正式 `StreamItem`，加上换行前的 `PartialLinePreview`（`:1833–1837`），共同承接 LLM 在单路文本流中混发的 **5 类语义负载**：

```swift
public enum PartialLinePreview: Equatable, Sendable {
    case none
    case inkText1(PartialInkText1Preview)
    case prose(String)
}

public enum StreamItem: Equatable, Sendable {
    case command(SkydiveAppEvent.Command)
    case proseLine(String)
    case patchBlock(String)
    case error(line: String, error: DesktopControlError)
}
```

### 2.1 五类语义负载全景对照表

| # | 语义类别 | 线格式示例 | 解析产出（`DesktopCommandSyntax.swift`） | 下游路由与终态语义 |
|---|---|---|---|---|
| **1** | **可执行 Command（31 条规范原语）** | `move 640,90`<br/>`click`<br/>`hotkey spotlight`<br/>`canvas open title "一朵花" 270,80,790,530`<br/>`stop` / `hangup` | 换行后产出 `StreamItem.command(Command)`（`:2089, 2224`）；支持紧凑形式 `moveX,Y` / `scrollDY` / `sleepMS`、别名 `clear`（`annotations.clear`）与 11 个直写 Ink 工具动词 | 压入 `pendingCommands` 单消费者 FIFO 队列执行；驱动真实 OS 输入、桌面矢量/画布操作或控制回合终结 |
| **2** | **过程自然语言旁白（Prose Narration）** | `我来打开 Teams 并给你自己发消息。`<br/>`Checking the window.` | 换行前产出 `PartialLinePreview.prose(String)`（`:1836, 1962`）；换行后产出 `StreamItem.proseLine(String)`（`:2090, 2243`） | **仅路由至表面 2（底部自动淡出旁白胶囊）**；PR #65 后**严禁**写入表面 1 顶部状态胶囊；**不构成正式任务完成证据**（PR #66） |
| **3** | **正式屏幕视觉答案（Formal Visual Answers）** | `ink text1 white 10 600,560:已给你自己发送“晚上好”。`<br/>或 `platter` + `label` 多项卡片 | `ink text1` 冒号落字即产 `PartialLinePreview.inkText1`（`:1835, 1858–1893`）；换行后沿用同一 `UUID` 固化为 `StreamItem.command(.ink)`；`platter`/`label` 同样为 `.command` | 路由至**表面 3（桌面墨水/玻璃底托层）**；非空 `ink text1` 或 `label` 计入 `visualReplyTexts` 并置 `currentTurnHasFormalVisualAnswer = true`（`platter` 单独出现不产 `visualReplyTexts`） |
| **4** | **VFS 长时记忆补丁块（Memory Patch）** | `*** Begin Patch`<br/>`*** Add File: preferences.md`<br/>`+...`<br/>`*** End Patch` | 状态机整块聚合为 `StreamItem.patchBlock(String)`（`:2091, 2182–2201`），绝不进入命令 FIFO 或旁白胶囊 | 路由至异步 `applyVFSPatchBlock`（`DesktopSession.swift:3324–3362`）→ `ApplyPatchProcessor.validateVFSPath`（`Memory/ApplyPatchProcessor.swift:78–99`）沙箱落盘，在 `finalizeCurrentResponse` 屏障汇合 |
| **5** | **内联粘连容错 & 解析错误行** | 粘连：`给你画一朵花。canvas open title "一朵花" 270,80,790,530`<br/>装饰：`` `hotkey spotlight` `` / `- move 500,300`<br/>错误：`click 500,300` | `unwrapDecoratedCommandCandidate`（`:2229, 2255`）去壳；`splitInlineProseAndCommand`（`:236–295, 2237`）无损拆出 `[.proseLine, .command]`；非法命令产出 `StreamItem.error`（`:2092, 2246`） | 粘连行实现双路零丢失分流；错误行写入 `errorDiagnostics` 与 `wire.parse_error`，自动触发续轮与 Tier-3 纠偏 |

### 2.2 完整 31 条规范原语速查（`Skydive/SkydiveAppEvent.swift:10–52`）

| 分类 | 数量 | 规范命令（`SkydiveAppEvent.Command.Kind`） |
|---|---:|---|
| Pointer / Mouse | 4 | `move`、`click`、`scroll`、`angle` |
| Keyboard / Text | 5 | `press`、`hold`、`release`、`text`、`hotkey`（支持 34 个 macOS Symbolic HotKeys） |
| Timing / Review / Control | 6 | `sleep`（支持 `hard`）、`confirm`、`confirm.cancel`、`inspect`、`stop`、`hangup` |
| Vector & Glass Annotations | 10 | `box`、`rect`、`fill`、`line`、`circle`、`arc`、`polyline`、`platter`、`label`、`annotations.clear`（别名 `clear`） |
| Canvas & Ink | 3 | `canvas`（7 种操作：`open`/`close`/`focus`/`clear`/`move`/`resize`/`rename`）、`canvas.list`、`ink`（11 工具：`pen`..`pen7`/`bg`/`eraser`/`selection`/`text1`） |
| Task Lifecycle | 3 | `task.activate`、`task.dismiss`、`task.finish` |
| **合计** | **31** | 27 个历史/复合动词列入 `retiredLegacyVerbs` 显式拒绝；Title Case 英文句（如 `"Click the button below."`）保持 `.prose` |

### 2.3 五类语义同流混编与 VFS 沙箱规则

一次响应可合法同时包含旁白、记忆补丁、矢量图形、视觉答案与终止符：

```text
我会记住这个偏好，并在屏幕上标出来。
*** Begin Patch
*** Add File: preferences.md
+- 用户偏好：重要结论使用简体中文。
*** End Patch
circle 530,305,75 cyan width 4
ink text1 white 12 460,410:已记住你的偏好。
stop
```

- **解析解复用**：依次产出 `.proseLine`（→ 表面 2）→ `.patchBlock`（→ 独立异步 `pendingVFSPatchTasks`）→ `.command(.circle)`（→ FIFO → 表面 3）→ `.command(.ink)`（→ 冒号预览受前序 FIFO 屏障保护，完成后流式渲染至表面 3）→ `.command(.stop)`（→ 入队即锁）。
- **VFS 路径白名单**（`Memory/ApplyPatchProcessor.swift:78–99`）：仅允许 `notes.md`、`memory.md`、`preferences.md` 与 `task<N>/notes.md`，严格拦截绝对路径、`/`、`~`、`..` 与 `\`。
- **并发与事务边界**：VFS Patch 与桌面命令 FIFO **并发执行、不共用同一队列**，但 `finalizeCurrentResponse`（`DesktopSession.swift:3883–3891`）会同时等待 `commandRunnerTask` 与 `pendingVFSPatchTasks` 全部完成后才执行续轮仲裁。

---

## 3. 传输层与代际隔离（零串台、零乱序、毫秒级急停）

### 3.1 从底层字节流到解复用会话的完整拓扑

```mermaid
flowchart TD
    ASR_WS["Azure Voice Live v1 ASR<br/>(WebSocket)"] --> AZ["AzureTranscriptionClient"]
    LLM_SSE["Azure Foundry Responses API<br/>(HTTP/2 SSE)"] --> SSE["L0: TerraSSEParser<br/>(byteBuffer 跨包 UTF-8 拼帧)"]
    SSE --> TRC["TerraResponsesClient (actor)<br/>activeStreamGeneration · Speculative · 429 护链"]
    AZ --> VDT["TerraVoiceDirectTransport<br/>AsyncStream&lt;ChildEvent&gt; 单泵汇流"]
    TRC --> VDT
    VDT -->|"(RealtimeEvent, responseGeneration: UInt64?)"| DS["DesktopSession (@MainActor)<br/>handleRealtimeEvent(:responseGeneration:)"]
    DS --> GATE{"代际门 &amp; 投机重放门<br/>gen == activeResponseGeneration?"}
    GATE -->|"旧代际响应事件"| DROP["静默丢弃"]
    GATE -->|"投机转正重放期"| DEF["暂存 deferredPostPromoteEvents<br/>重放完按序冲刷"]
    GATE -->|"当前正式响应 / 语音事件"| PARSER["L1: ReplyStreamParser<br/>feed(delta) + currentPartialPreview()"]
    PARSER -->|"换行前预览"| PRE["PartialLinePreview<br/>.prose / .inkText1"]
    PARSER -->|"换行后提交"| ITEM["StreamItem<br/>.command / .proseLine / .patchBlock / .error"]
    ITEM -->|"command"| FIFO["pendingCommands FIFO<br/>+ terminationQueued 锁"]
    ITEM -->|"patchBlock"| VFS["pendingVFSPatchTasks<br/>(ApplyPatchProcessor 异步并发)"]
    ITEM -->|"error"| DIAG["errorDiagnostics → Tier-3"]
    FIFO --> FIN["finalizeCurrentResponse 汇合屏障"]
    VFS --> FIN
    DIAG --> FIN
    FIN --> CONT{"8 级 shouldContinueAfterResponse()"}
    CONT -->|"true"| NEXT["截新图 + Tier-2 帧头 → 续跑"]
    CONT -->|"false"| END["completeActiveTurn() 收口"]
```

### 3.2 字节级 UTF-8 拼帧与事件映射防重

1. **跨包 UTF-8 零乱码拼帧**（`Transport/TerraResponsesClient.swift:469–541`）：`TerraSSEParser` 维护原始 `[UInt8]` `byteBuffer`，逐字节扫描 LF / CR / CRLF，仅在完整行边界执行 UTF-8 解码，自动剥离首行 UTF-8 BOM 并忽略 `:` 心跳注释，确保被 TCP 拆包的 3 字节中文或 4 字节 Emoji 绝不出现 `U+FFFD`。
2. **统一事件泵**（`Transport/RealtimeTransport.swift:61–85`、`Transport/TerraVoiceDirectTransport.swift:13, 837, 947`）：`TerraVoiceDirectTransport` 通过单个 `AsyncStream<ChildEvent>` 消费 ASR 与 LLM 两源事件；ASR 内部用 `confirmedPrefix + provisionalSuffix` 双缓冲处理 `delta`/`intermediate`/`completed`，而 LLM 事件原样透传 `responseGeneration: UInt64?`。
3. **两条关键防重/防假成功规则**：
   - **防二次执行**（`DesktopSession.swift:2971–2999`）：只要收到过任意 `.assistantTextDelta`，即置 `replyState.receivedTextDelta = true`；随后的 `.assistantTextDone(fullText)` 仅用于记录完整文本，**绝不再喂给 `ReplyStreamParser`**（仅无 delta 时作为兜底）。
   - **`[DONE]` 不等于业务成功**（`TerraResponsesClient.swift:2784, 3294, 3461–3525`）：流式读取维护 `turnReceivedTerminalEvent`；若未收到 `response.completed` / `response.incomplete` / `response.failed` 即遇 `[DONE]` 或 EOF，直接判异常中断，防止残缺流被误判为任务完成。

### 3.3 五道并发安全与代际隔离防线

#### 防线 1：四重所有权标识 + 单调 `responseGeneration` 围栏
客户端按粒度分层维护 4 个独立所有权标识（外加 `commandRunnerTaskID` / `finalizeResponseTaskID` 防止旧 Task 的 `defer` 误清活跃 Task）：

| 所有权标识 | 作用域 | 隔离目标 |
|---|---|---|
| `turnEpoch` | 整个用户语音/文本任务 | Barge-in / Esc 打断后立刻让旧执行的 `sleep`、截屏与续轮失效 |
| `responseGeneration`（`UInt64`） | 单次 `/openai/v1/responses` 请求 | 杜绝旧 HTTP/2 SSE 迟到事件污染新响应 |
| `utteranceID` / `itemID` | 单句 ASR 语音 | 阻止被取消/已停止旧句的迟到 Partial/Final 串句 |
| `streamingInkTextID`（`UUID`） | 单条流式 `ink text1` 胶囊 | 保证冒号预览到换行固化期间原地接管、绝不重启入场动画 |

`TerraResponsesClient.reserveResponseGeneration()`（`TerraResponsesClient.swift:1717`）在发包前申请严格单调递增的 `UInt64`，写入 `activeStreamGeneration`（`:1086, 2386, 2956`）与 `DesktopSession.activeResponseGeneration`（`DesktopSession.swift:1622–1623`）。`DesktopSession.handleRealtimeEvent(_:responseGeneration:)`（`:2614–2652`）对 6 类响应事件（`.responseCreated` / `.assistantTextDelta` / `.assistantTextDone` / `.responseDone` / `.responseIncomplete` / `.error`）执行硬门控：

```swift
guard hasActiveTurn, gen == activeResponseGeneration else { return }
```

- **ASR 后台错误零误杀（PR #65）**：来自 `TerraVoiceDirectTransport` 的转录错误不携带 `responseGeneration`（`nil`）且带 `Transcription error:` 前缀（`RealtimeTransport.swift:75`），路由至独立 `handleTranscriptionError(_:)`（`DesktopSession.swift:3022`），绝不中断正在执行的活跃 LLM / 桌面回合。
- **边界说明**：`responseGeneration` 解决的是**跨响应归属隔离**；同一代际内的到达顺序由传输层单消费者事件泵保障，源码未在 `@MainActor` 入口额外设立逐 delta 序列号重排缓冲。

#### 防线 2：TTFT-4 投机缓冲 → 原子转正 → `deferredPostPromoteEvents` 保序补放

用户句尾短暂停顿（Partial 稳定 ≥160ms 且无活跃任务）时，客户端在隔离的 `TerraConversationWindow` 值拷贝上提前发起投机推理——**模型可提前获得计算时间，但绝不提前获得桌面执行权**。

```mermaid
sequenceDiagram
    participant ASR as MAI Transcribe 2
    participant DS as DesktopSession
    participant TRC as TerraResponsesClient
    participant PARSER as ReplyStreamParser

    ASR->>DS: stablePartialTranscript
    DS->>TRC: startSpeculativeResponse (值拷贝 conversationWindow)
    Note over TRC: 隔离缓冲 bufferedDeltas，0 副作用、不改正式 chain
    ASR->>DS: userTranscript (Final)
    alt 严格门禁全通过 (PID / WindowID / DisplayID / memoryRev / strictKey / stateVersion)
        DS->>DS: isReplayingPromotedSpeculative = true
        DS->>TRC: promoteSpeculativeResponse(id:)
        Note over DS: 期间到达的实时 SSE 事件暂存进 deferredPostPromoteEvents
        TRC-->>DS: SpeculativePromotionSnapshot (分配正式 generation)
        DS->>PARSER: 按序重放 responseCreated + bufferedDeltas (+ 终态)
        DS->>DS: isReplayingPromotedSpeculative = false，按序冲刷 deferredPostPromoteEvents
        TRC-->>DS: 后续实时 delta 直通解析
    else 门禁失配 (如 text_mismatch)
        DS->>TRC: discardSpeculativeResponse(id:) (RST_STREAM, 0 污染)
        DS->>TRC: 发起正式 Final 请求 (新 generation)
    end
```

关键实现位置：`DesktopSession.swift:377–378, 2439–2455, 2597–2623`、`TerraResponsesClient.swift:2506–2649`。若转正途中被新语音打断，取消动作通过 `cancelPromotedSpeculativeResponse(id:)`（`TerraResponsesClient.swift:2642`）严格按 `UUID` 作用域执行，绝不误杀刚接棒的新回合。

#### 防线 3：PR #66 `.stop` / `.hangup` 入队即封锁（`terminationQueued` 双阶段锁）

`DesktopSession.swift:515–520` 定义了双阶段终止状态：

```swift
var stoppedByControlCommand = false
var hungUpByControlCommand = false
var terminationQueued = false
var hasTerminatedByControlCommand: Bool {
    stoppedByControlCommand || hungUpByControlCommand
}
var isLockedAgainstFurtherStreamItems: Bool {
    hasTerminatedByControlCommand || terminationQueued
}
```

| 阶段 | 触发位置 | 是否接受新 `StreamItem` / `PartialPreview` | 是否继续执行 FIFO 中已有命令 |
|---|---|---|---|
| **正常运行** | 默认 | 是 | 是 |
| **Phase 1 · 入队即锁** (`terminationQueued = true`) | `enqueueParsedCommand`（`DesktopSession.swift:3377–3379`）把 `.stop`/`.hangup` 刚压入队列 | **否**——立即封杀同 delta 及后续 delta 的一切尾随命令、`.patchBlock`、`.proseLine`、`.error` 与流式预览（`:3097–3100, 3207–3274`） | **是**——保证排在 `.stop` 之前的合法前序命令（如 `move` → `click` → `ink text1`）完整跑完 |
| **Phase 2 · 执行落锁** (`stoppedByControlCommand` / `hungUpByControlCommand = true`) | `drainPendingCommands`（`:3597–3608`）实际执行到 `.stop`/`.hangup` | **否** | **否**——立即清空队列并退出 runner |

> **区分三种“停止”语义**：模型 `stop` 表示当前任务完成并保持语音监听；模型 `hangup` 表示结束任务并关闭语音会话；用户点击顶部状态胶囊 **Stop** 触发 `stopAll()`（`DesktopSession.swift:1384`），取消在途任务、停止录音并回到 Idle 胶囊。另外，模型发出 `stop` 不强行撕断 SSE 连接，客户端仍正常接收网络终态与 `terra.usage` 记账，但绝不再消费其后的任何可执行内容。

#### 防线 4：`response.incomplete` 截断尾行安全丢弃

当响应因 `max_output_tokens`（默认 `1024`）或网络异常以 `response.incomplete` 收尾时，`finalizeCurrentResponse(incomplete: true)`（`DesktopSession.swift:3847–3857`）**不会**调用 `parser.finish()`，而是：
1. 立即取消任何正在流式展开的 `ink text1` 预览（`cancelActiveStreamingInkTextPreviewIfAny()`）；
2. 调用 `replyState.parser.discardIncompleteTrailingBuffer()`（`DesktopCommandSyntax.swift:2160–2177`）直接清空未换行的 `lineBuffer` 与未闭合的 `patchLines`——杜绝被腰斩的 `click right` 被当成 `click` 误执行；
3. 按 `telemetry.keepText` 脱敏策略写入 `response.incomplete_trailing_discarded` 审计日志，此前已完成换行的完整命令仍安全保留执行。

#### 防线 5：429 护链回滚（PR #62）与 `turnEpoch` 急停

- **429 / `rate_limit_exceeded` 护链**（`Transport/TerraRateLimitGate.swift:3–22`、`TerraResponsesClient.swift:1142, 1538–1558`）：触发限流时暂停投机/预热/记忆整理（35–120s），并通过 `prePrunePrefix` 还原仅回滚失败的 in-flight 输入项，完整保住健康 `lastServerResponseID` 与 Azure Prompt Cache 前缀。
- **毫秒级急停**（`DesktopSession.swift:1384–1488`）：推进 `turnEpoch`（`<5 ms` 唤醒所有 `sleep` / `sleep hard`）、逆序原子释放所有按住的键鼠与修饰键、调用 `cancelResponse()` 推进 `activeStreamGeneration` 并下发 HTTP/2 `RST_STREAM`。需如实明确：**取消只能阻止未发生的动作，已投递给 macOS 的真实点击/键入无法自动撤销**，后续通过 `Interrupted prior turn executed` 注入 Tier-2 告知模型现场真相。

---

## 4. 两级流式解析与执行管线（预览权与执行权分离）

每收到一个非空 SSE `delta`，`DesktopSession.consumeAssistantDelta(_:)`（`DesktopSession.swift:3068–3073`）连续驱动两级解析：

```swift
private func consumeAssistantDelta(_ delta: String) {
    guard !delta.isEmpty else { return }
    let items = replyState.parser.feed(delta)       // Level 2：遇 \n 固化提交 StreamItem
    handleParsedStreamItems(items)
    updatePartialLineStreamingPreview()              // Level 1：换行前零副作用安全预览
}
```

### 4.1 Level 1 · 换行前子行预览（`currentPartialPreview()` → `classifyPartialLine()`）

源码位于 `DesktopCommandSyntax.swift:1833–1963, 2115`。换行之前仅允许两种 **100% 确定无歧义** 的视觉内容提前上屏，其余全部静默缓冲（`.none`），彻底避免把原始指令代码闪现进用户界面：

| 未换行 `lineBuffer` 示例 | `PartialLinePreview` 结果 | 判定规则与安全理由 |
|---|---|---|
| `mo` / `sl` / `ink` / `Opening` | `.none` | ASCII 首词尚未遇空白消歧，暂缓展示 |
| `move 500,` / `sleep 1000` / `ink pen down` | `.none` | 首词命中 `allNonProseFirstTokens`（31 规范动词 + `clear` + 11 ink 动词 + 27 退役动词）或紧凑前缀/点分命名空间 |
| `*** Begin Pat` / `` ``` `` / `{"command":` / `- move` / `1. press` | `.none` | 首字符为 `*` / `` ` `` / `{` / `-` / `•` / ASCII 数字，防 Patch/围栏/JSON/列表指令闪烁 |
| `我来打开` / `Opening Teams` | `.prose(...)` | CJK/全角首字确定为旁白；或已消歧的非动词 ASCII 句子 |
| `给你画一朵花。canv` | `.prose("给你画一朵花。")` | `stripTrailingAmbiguousInlineCommand`（`:1992–2041`）保守扣留行尾可能粘连的命令前缀或未闭合引号 |
| `ink text1 white 10 600,560` | `.none` | 尚未遇到冒号 `:`，锚点/参数头尚未定型 |
| `ink text1 white 10 600,560:` | `.inkText1`（空正文） | `parsePartialInkText1`（`:1858–1893`）校验色值/字号/坐标合法且冒号已落字，立即分配 `UUID` 启动 **265ms 入场动画**，与后续 SSE 文本生成并行重叠 |
| `ink text1 white 10 600,560:已给你` | `.inkText1`（增量正文） | 复用同一 `streamingInkTextID` 原地增量更新正文，绝不重启入场动画 |

**身份连续性与取消恢复**：`DesktopSession.swift:3105–3135, 3232–3259` 配合 `DesktopControl/InkTracking.swift:817–883` 保证：（1）流式预览启动时暂存与其几何重叠的旧正式标签，若预览被中断或截断则自动恢复旧标签；（2）换行定稿时 `handleParsedStreamItems` 将同一个 `matchedStreamingID` 交接给正式 `.ink` 命令无缝定型；（3）若用户在流式展开中途主动关闭胶囊，置位 `dismissedStreamingText1 = true`（`:3233–3237`），抑制随后到达的正式命令行把已关闭胶囊重新复活。

### 4.2 Level 2 · 换行后固化提交与内联粘连拆流（`feed(_:)`）

`ReplyStreamParser.processCompletedLine(_:)`（`DesktopCommandSyntax.swift:2178–2255`）按严格优先级处理每个完整行：

1. **Markdown 代码围栏**：遇 `` ``` `` 翻转 `insideCodeFence` 并丢弃围栏行；
2. **VFS Patch 状态机**：`*** Begin Patch` 开启采集，`*** End Patch` 聚合发射 `.patchBlock`；
3. **单行 JSON `appAction` 兼容**（`:2205–2217`）：行首 `{`、行尾 `}` 且含 `"command"`/`"kind"`/`"type"` 时走 `parseAppActionObject`；
4. **标准 31 原语解析**（`parseReplyLine`）：成功直接发射 `.command`；
5. **低推理模型装饰脱壳**（`unwrapDecoratedCommandCandidate`, `:2229, 2255`）：仅当剥离列表前缀（`- ` / `1. `）或行内反引号（`` `...` ``）后能严格解析为合法命令时才转 `.command`；
6. **内联粘连拆流**（`splitInlineProseAndCommand`, `:236–295, 2237`）：针对模型未换行把旁白与命令粘在同一行的真实高频退化（如 Issue #64：`"给你画一朵花。canvas open title \"一朵花\" 270,80,790,530"`），按 CJK/ASCII 句末标点、从句标点或 CJK 后空白扫描候选分界点，**仅当后缀以小写 ASCII 合法动词开头且整段通过 `parseCommandLine` 校验**（并对 `text` / `stop` / `canvas` 施加额外语法约束防误切正常英文句）时，无损拆成 `[.proseLine, .command]` 双路发射；
7. **兜底**：其余合法非动词行产出 `.proseLine`，非法参数命令产出 `.error(line:error:)`。

### 4.3 为什么必须存在 `canStreamInkText1PreviewNow()` FIFO 执行屏障？

假设模型在同一次响应里连续输出：

```text
clear
ink text1 white 12 400,200:这是新的答案
```

若 `clear` 刚入队尚未执行完，客户端就抢跑把第二行 `ink text1` 提前画到屏幕上，下一毫秒 `clear` 执行便会把刚流出来的答案当场抹掉；同理，若前序有 `click` 或 `canvas open` 正在改变前台窗口或画布坐标，提前渲染也会导致文字落错位置或绑定到错误 PID。

因此 `DesktopSession.canStreamInkText1PreviewNow()`（`DesktopSession.swift:3081–3095`）设立了严格的 **FIFO 预览屏障**：
- 若 `abortedBatchOnError` 或 `isLockedAgainstFurtherStreamItems` 为真，禁止预览；
- 若当前正在执行（`replyState.executingCommandKind`）或 `pendingCommands` 队列中存在任何 **`.ink` / `.annotationsClear` / `.canvas` / `.stop` / `.hangup` 或 12 条 `observationRequiringCommands`**，暂缓 `ink text1` 预览；
- 一旦队列排空，`drainPendingCommands` 末尾（`DesktopSession.swift:3686–3695`）自动清空 `executingCommandKind = nil` 并立即重调 `updatePartialLineStreamingPreview()`，让被屏障拦住的 `ink text1` 在严格顺序下瞬间展开。

### 4.4 单消费者 FIFO、Fail-Fast 与 `RapidPressBurstWatchdog`

- **单消费者串行队列**（`DesktopSession.swift:3364–3465`）：`enqueueParsedCommand` 追加 `(rawLine, command, streamingInkTextID)` 到 `pendingCommands`，由唯一 `commandRunnerTask` 按序消费；受 `defaultMaxCommandsPerBatch = 100`（`:111`）和 `defaultMaxContinuationTurns = 60`（`:110`，`0` 不限）保护；每次外部 OS 键盘命令执行前释放 Composer 焦点，Spotlight 热键后执行 `com.apple.campo` 窗口居中校验。
- **Fail-Fast 与错误分类**（`DesktopSession.swift:3261–3274, 3671–3681`）：
  - **执行错误**：任一命令抛出错误即置 `abortedBatchOnError = true`，立即丢弃队列剩余命令、取消流式 `ink text1` 预览，并将诊断写入 `errorDiagnostics`（防止在未知 UI 状态上盲目连点；但**不会**回滚已独立并发启动的 VFS Patch）。
  - **解析错误**：单行语法错误记入 `.error` 与 `errorDiagnostics`，驱动下一轮 Tier-3 纠偏，但不必然中止同批中已合法入队的前序命令。
- **`RapidPressBurstWatchdog`**（`Skydive/RapidPressBurstWatchdog.swift:11–21`、`DesktopSession.swift:3439–3447`）：针对连续 `>= 3` 步无修饰键 `press`（如高速方向键操作），提供两级本地熔断——**Tier 1**：前台应用 PID 变化立即中止；**Tier 2**：32×20 亮度缩略图 4×4 分块最大 MAD 连续 `2` 次低于 `3.5`（含 `95ms` `SCStream` 无新 `sequence` 判定，容忍 60 Hz 5-vsync `83.3ms` 帧抖动）即触发 `rapid_press_burst.aborted`，清空剩余按键并把诊断交给下一轮重新观测。

### 4.5 PR #66 · 8 级纯函数续轮仲裁 `shouldContinueAfterResponse()`

当 SSE 收到 `response.completed` 或 `response.incomplete` 后，`finalizeCurrentResponse`（`DesktopSession.swift:3847–3925`）按序执行：**收尾或丢弃 Parser 尾行 → 落盘 `assistant.raw_wire` / `assistant.reply` → `await commandRunnerTask` → `await pendingVFSPatchTasks` → 校验 `turnEpoch` → 调用纯函数 `shouldContinueAfterResponse(...)`**。

源码 `DesktopSession.swift:3950–4027` 按严格优先级自顶向下短路返回：

| 优先级 | 源码判断条件（`DesktopSession.swift:3959–3989`） | 返回值 | 工程语义 |
|---:|---|:---:|---|
| **1** | `stoppedByControlCommand \|\| hungUpByControlCommand` | **`false`** | 模型已显式终结回合，立即收口 |
| **2** | `!errorDiagnostics.isEmpty` | **`true`** | 存在解析/执行错误或看门狗熔断，带 Tier-3 诊断续跑自愈 |
| **3** | 含任意 `observationRequiringCommands`（12 条外部观测/输入原语：`move`/`click`/`scroll`/`press`/`hold`/`release`/`text`/`hotkey`/`sleep`/`confirm`/`inspect`/`canvas.list`，`:131–133`） | **`true`** | 桌面外部状态可能已变，必须截新图反馈（注：纯 `sleep` 批次若应用/窗口/几何未变且分块 MAD `< 2.0`，可降级为纯文本 `[Screen unchanged after sleep]` 省去冗余截图） |
| **4** | `executedCommands.isEmpty`（0 条命令） | **`false`** | 纯自然语言文字回复，无需续跑 |
| **5** | 含 `.taskFinish` | **`hasActiveTask`** | 任务栈还有自动激活的下一子任务则续跑，否则结束 |
| **6** | `hasActiveInkTool \|\| hasUnclosedInkGesture`（`down`/`hold`/`move` 未配 `up`/`lift`）→ **`true`**；若全部命令均为 `canvas close` → **`false`** | **`true` / `false`** | 未落笔结束的墨水手势必须续跑收笔；纯关画布清理直接收口 |
| **7** | `!visualReplyTexts.isEmpty`（存在非空 `ink text1` 或 `label` 正式视觉答案） | **尾部是否有准备态命令** | 仅当**最后一个正式视觉答案之后**仍跟着 `isNonTerminalPrepCommand`（`canvas open/clear/focus/move/resize/rename`、`annotations.clear`、`task.activate/dismiss`、`angle`、`confirm.cancel`、`ink bg/eraser/selection` 或未闭合 `pen`）时返回 `true`；否则 `false` 免除多余 RTT |
| **8** | 其余未以 `stop` 收口的本地/画布/绘图命令（fallback `return true`） | **`true`** | **PR #66 核心修复**：彻底剔除“只要有 prose 就视为任务完成”的隐式假设——诸如 `给你画一朵花。canvas open ...` 或单独 `platter` / `clear` 即使伴随旁白也强制续跑下一轮继续作画 |

**典型决策对照矩阵**：

| 本轮实际输出 | 命中规则 | 是否续跑 |
|---|---|:---:|
| 纯旁白（0 命令） | 规则 4 | 否 |
| `旁白 + canvas open`（Issue #64 真实案例） | **规则 8（PR #66 修复）** | **是** |
| `canvas close` | 规则 6 | 否 |
| `旁白 + clear` / 单独 `platter` | 规则 8 | 是 |
| `ink text1 ...:答案` / `platter + label` | 规则 7（无尾部准备命令） | 否 |
| `ink text1 ...:答案` + `canvas open` | 规则 7（尾部含准备命令） | 是 |
| `click` + `ink text1`（无 `stop`） | 规则 3 | 是 |
| `click` + `ink text1` + `stop` | 规则 1 | 否 |

---

## 5. 客户端「四端解复用呈现」架构（PR #65 + PR #66 最新形态）

解复用发生在 `DesktopSession` 与 `DesktopOverlayProjector` 的状态投影层，而非窗口合成层。四个呈现面各自订阅严格隔离的数据模型与独立的 AppKit 窗口层级：

```mermaid
flowchart TB
    SSE["单路 SSE 文本流<br/>(ReplyStreamParser)"] --> DS["DesktopSession<br/>(唯一事件仲裁器)"]
    AUDIO["Silero VAD / Smart-Turn<br/>MAI ASR / AudioMeterModel"] --> DS

    DS -->|"SkydiveHUDMode · isMuted<br/>blossomStatus.taskTitle (仅命令动词)<br/>AudioMeterModel (60Hz 叶子隔离)"| S1["表面 1 · 顶部 6 瓣 Metal 花瓣 + 极简状态胶囊<br/>ComposerPanel (.floating · .stationary)<br/>绝不消费 prose 旁白"]
    DS -->|"publishProseNarration<br/>streamingAnswerIsProse · Revision · InterruptNonce"| S2["表面 2 · 底部自动淡出旁白胶囊<br/>NarrationCapsulePanel (.floating · 永久穿透)<br/>仅消费过程旁白 · 67ms/220ms 双模退场"]
    DS -->|"InkLayer · DesktopDrawingOverlay<br/>DesktopCanvasWindows → DesktopOverlayProjector"| S3["表面 3 · 桌面墨水 / 矢量 / 玻璃底托 / 独立画布<br/>InkOverlayPanel · Canvas (.floating-1) · Platter (.floating-2)<br/>正式视觉答案 · 跨屏迁移 · PID 显隐"]
    DS -->|"agentCursor* · clickRipples<br/>语音启停/中断边界"| S4["表面 4 · 独立 Agent 光标 + Aurora 光圈 + 提示音<br/>AgentCursorPanel (.screenSaver)<br/>Aurora (画于 InkOverlay) · VoiceCueSoundPlayer (WAV)"]

    S1 -->|"Stop / Unmute 点击"| DS
    S3 -->|"UI 拖动 / 清空 / 关闭回调<br/>(先改规范模型再单向投影)"| CANON["Canonical Models<br/>(DrawingOverlay / InkLayer / CanvasWindows)"]
    CANON --> S3

    DS -->|"patchBlock"| VFS["VFSMemoryStore (无可见面)"]
    DS -->|"VirtualInput.performOffMain"| OS["macOS HID / CGEvent"]
```

### 四端职责、数据源与防干扰总表

| 呈现面 | 核心模块与源码位置 | 窗口层级（`NSWindow.Level`）与 Exposé 策略 | 唯一消费的数据源 | 严禁越界的内容 |
|---|---|---|---|---|
| **表面 1 · 顶部 6 瓣花瓣 + 状态胶囊** | `UI/ComposerPanel.swift`<br/>`UI/BlossomStatusPillModel.swift`<br/>`UI/BlossomMetalSurface.swift`<br/>`UI/ComposerFlightController.swift` | 主面板 / 状态面板 / 按钮面板均为 `.floating`，飞行载体 `.statusBar`；**全部配置 `.stationary`**（免疫 Show Desktop）；`XCTest` 下由 `resolveOverlayWindowLevel` 压至 `desktopWindow - 1` | `SkydiveHUDMode`、`isMuted`、`AudioMeterModel`（叶子隔离）、`BlossomStatusPillModel.setCommandTaskTitle` | **严禁读 `streamingAnswer` / `prose` 旁白**（PR #65 彻底解耦）与 `statusText` 中文调试串 |
| **表面 2 · 底部自动淡出旁白胶囊** | `UI/NarrationCapsulePanel.swift`<br/>`DesktopControl/NarrationCapsuleController.swift`<br/>`Skydive/DesktopOverlayProjector.swift:509–514` | 主面板 `.floating` + 永久 `ignoresMouseEvents = true`；hover 关闭钮独立 `24×24pt` 面板 `.floating + 1`；配置 `.stationary` | **仅消费** `state.streamingAnswerIsProse && !trimmed.isEmpty` + `streamingAnswerRevision` + `narrationInterruptEvent` | 严禁显示命令行源码或正式 `ink text1` 视觉答案镜像 |
| **表面 3 · 桌面墨水 / 矢量 / 玻璃底托 / 独立画布** | `Skydive/DesktopOverlayProjector.swift`<br/>`UI/DesktopCanvasPanel.swift`<br/>`DesktopControl/InkTextPillAnimation.swift`<br/>`DesktopControl/InkTracking.swift` | `InkOverlayPanel`（`.floating` 全屏穿透）、独立画布 `.floating - 1`（`:98`）、玻璃底托 `.floating - 2`（`:462`）；全带 `.stationary` | `DesktopDrawingOverlay`、`DesktopCanvasWindows`、`InkLayer`（经 `DesktopOverlayProjector` 单向投影） | 不承载持续系统听写态或底部过程旁白 |
| **表面 4 · Agent 光标 + Aurora 光圈 + 提示音** | `Skydive/AgentCursorView.swift`<br/>`UI/AuroraClickEffectView.swift`<br/>`UI/InkOverlayViews.swift:41–56`<br/>`Audio/VoiceCueSoundPlayer.swift` | `AgentCursorPanel` 位于最高 `.screenSaver` 层级（`:174`）+ 永久穿透 + `.stationary`；Aurora 光圈绘制于 `InkOverlayPanel` 上；提示音无窗口 | `agentCursorTarget` / `Angle` / `ClickPulse`、`clickRipples`、语音启停/中断边界 | 不参与文本流解析或键盘焦点抢占 |

---

### 5.1 表面 1：顶部 6 瓣 Metal 花瓣 + 极简状态胶囊（PR #65 核心硬化）

1. **4 态融合与按需 0 FPS 停帧**（`ComposerPanel.swift:472–490`、`BlossomMetalSurface.swift:233, 1106–1129`）：
   - `Idle`（`248×44pt`）与多行自适应 `Composing` 采用原生 `NSGlassEffectView`（0 FPS）；
   - `Listening`（青色）与 `Working`（蓝紫）切换为 `68pt` 连续 6 瓣 Metal 花瓣（轮廓公式 `0.5 + 0.5 * cos(6 * angle)`），静默时自动暂停 `CVDisplayLink` 降至 0 FPS，并由独立叶子对象 `AudioMeterModel`（`AppState.swift:109`）驱动音量律动，绝不向顶层 `AppState` 扇出 `objectWillChange`。
2. **双浮层极简状态胶囊 + 常驻 Stop**（`ComposerPanel.swift:815–900`、`BlossomStatusPillModel.swift:43–101`）：
   - 玻璃态文案主面板 `BlossomStatusPillFloatingPanel` 永久 `ignoresMouseEvents = true`（`:867`）；交互控件 `BlossomStatusControlsFloatingPanel` 采用紧贴零边距圆形命中区，仅承载 **Stop**（以及 Muted 态的 **Unmute**，`:898–900`）。
   - `BlossomStatusPillPresentation.resolve` 仅输出 `hidden` / `Listening` / `Muted` / `Working`（含命令短词），且当 `hasError == true` 时主面板向下展开 `errorMicroPill`（`288×28pt`），状态胶囊顺排于其下 `8pt`，**Stop 与 Unmute 在任何报错状态下始终可见可点**。
3. **PR #65 彻底切断顶部旁白复读**：
   - `DesktopOverlayProjector.publishProseNarrationWithBackdropContrast`（`:509–514`）只写 `state.publishProseNarration(...)`，生产路径**不再调用** `blossomStatus.setProseTaskTitle`（该方法仅留于单测）。
   - 顶部文案仅由 `drainPendingCommands`（`DesktopSession.swift:3457`）经 `setCommandTaskTitle(for:)`（`BlossomStatusPillModel.swift:143–178, 200–209`）更新为简洁客观动词（如 `Opening Spotlight` / `Moving pointer` / `Clicking` / `Typing` / `Annotating`；`sleep` / `stop` / `hangup` 返回 `nil` 不覆盖），并在每次 `.responseCreated` 调用 `beginResponseTurn()` 清零旧标题。
4. **PR #65 同步 `StatusPillStateSnapshot` 消除 Combine `willSet` 滞后**（`ComposerPanel.swift:702–709, 1375–1396, 1511–1518, 1681–1735`）：
   - SwiftUI `@Published` 的 Combine Publisher 在 **`willSet`** 阶段（新值尚未写回存储属性前）即同步触发 `.sink`。若在主线程 `.sink` 内直接回读 `state.phase` / `state.isVoiceActive` / `state.isMuted`，读到的是**上一帧旧状态**，会导致状态胶囊漏显、错位或慢一拍。
   - PR #65 引入不可变值快照 `StatusPillStateSnapshot`（打包 `phase`/`isVoiceActive`/`isMuted`/`isTextComposing`/`hasError`/`hotkeyLabel`），由 `combineLatest` 构造后同步传入 `syncStatusPillPanels(stateSnapshot: snapshot)`（配合 `taskTitleDidChange` 传入 `taskTitleOverride`），彻底消除 Combine `willSet` 竞态。
5. **PR #65 `.speechStopped` 保持青色 Listening + `.stationary` 与 XCTest 零侵入**：
   - `DesktopSession.swift:2730–2756` 在收到 `.speechStopped` 时不再立刻将花瓣切紫，而是保持青色 `Listening` 并启动 5s Final 看门狗，直到真实非空 Final 或投机转正才进入 `.thinking`，根治咳嗽/按键声引发的紫青闪烁。
   - 主面板、状态胶囊、交互按钮与飞行载体全部配置 `.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]`（`ComposerPanel.swift:816, 866, 899`、`ComposerFlightController.swift:457`）抵御 Exposé / Show Desktop；所有面板层级经 `resolveOverlayWindowLevel`（`UI/GlassPrimitives.swift:705–711`）在 `XCTest` 下压至 `CGWindowLevelForKey(.desktopWindow) - 1`（壁纸层下），让后台跑单测对真机桌面 0 像素打扰。

---

### 5.2 表面 2：底部自动淡出旁白胶囊（`NarrationCapsulePanel` + `NarrationCapsuleController`）

1. **严格数据隔离与单行原地替换**（`AppState.swift:65–100`、`NarrationCapsulePanel.swift:606–659`）：
   - 仅消费 `state.streamingAnswerIsProse && !trimmed.isEmpty`，通过单调递增 `streamingAnswerRevision` 区分连续两轮相同文案，通过单调 `narrationInterruptEvent.nonce` 接收即时打断信号；多句旁白原地替换，绝不堆叠成聊天记录。
2. **背景亮度自适应黑白对比**（`InkTracking.swift:1474–1492`、`NarrationCapsulePanel.swift:163–184`）：
   - `BackdropContrastResolver.resolveNarrationUsesLightPill` 在最新背景截屏归一化锚点 `(0.46, 0.82)`（对应底边距 Dock 上方 `68pt` 处）采样相对亮度：`luma < 0.35` 渲染纯白 `#FFFFFF` 底 + 黑字；`luma >= 0.35` 或无有效截图渲染纯黑 `#000000` 底 + 白字。
3. **永久点穿 + 情境驻留 + 双模退场**（`NarrationCapsulePanel.swift:430–465`、`NarrationCapsuleController.swift:4–120`）：
   - 主胶囊永久 `ignoresMouseEvents = true`，仅悬停时在 `floating + 1` 浮出 `24×24pt` 关闭按钮。
   - **驻留策略**：流式输出中常亮；本轮已有正式视觉答案驻留 **`~2.20s`**（`1.40s` 尾部圆点动效 + `0.80s` 宽限）；普通动作完成按 `clamp(2.50 + chars × 0.04, 2.50, 4.50)s` 自适应；多步任务未发新旁白硬顶 `4.50s`；鼠标离开悬停给予 `0.80s` 宽限。
   - **双模退场**：自然超时走 **`.naturalTimeout`（`220ms` 淡出 + `4pt` 高斯模糊 + 缩至 `0.96`）**；被新语音、新任务、双击 Esc、`clear` 或手动关闭打断走 **`.activeInterrupt`（复用 `LeftToRightWipeMask` 的 `67ms` 左向右擦除）**。

---

### 5.3 表面 3：桌面墨水、矢量图形、玻璃底托与独立画布

1. **规范模型单向投影与反向回写**（`DesktopOverlayProjector.swift`、`DesktopCanvasPanel.swift`）：
   - `DesktopDrawingOverlay`（矢量/Label/Platter）、`DesktopCanvasWindows`（独立画布）与 `InkLayer`（手绘/选择/墨水文字）是唯一权威数据源，经 `DesktopOverlayProjector` 单向投影至 `AppState`。
   - UI 侧所有用户操作（拖动/清空/关闭浮动画布、拖动/关闭玻璃底托、关闭标签）必须先变更规范模型再重新投影（PR #66 补全原生画布 Clear/Move/Close 同步，防止换屏或下次同步复活已删元素）。
2. **`InkTextPillAnimation` 完整生命周期**（`DesktopControl/InkTextPillAnimation.swift:15–95`）：
   文件头概括为 6 阶段，代码枚举精确拆分为 **7 个动态相位 + `.settled` 静止停帧态**：

   | 相位（`InkTextPillPhase`） | 默认时长 | 视觉编舞与性能特征 |
   |---|---:|---|
   | `dotToRing` → `ringHold` → `ringToMiniPill` | `133 + 65 + 67 = 265 ms` | 模糊圆点→空心环→右置白点迷你胶囊；**真实流式模式下与冒号后的 SSE 生成并行重叠** |
   | `streaming` | `120–1150 ms`（`52 字/s`） | 左向右展开正文；只要 `isStreaming == true` 保持在流式态不提前脱点 |
   | `metaballDetach` → `detachedDotHold` → `detachedDotFadeOut` | `150 + 1100 + 150 = 1400 ms` | 白点右移拉出 G1 凹面液态 metaball 颈部脱离为独立圆点，驻留 `1.10s` 后缩小模糊淡出 |
   | `settled` | 持续静止 | 暂停 `TimelineView`（**0% 闲置 GPU/CPU 占用**），待下轮语音或左键单击按 `67ms` 擦除 |

3. **`windowAtAttachment` PID 级显隐与跨屏 `displayID` 迁移**：
   - `AppState.isAttachmentVisible(attachedAppPID:activeExternalAppPID:)`（`AppState.swift:337–343`）：绑定外部 App PID 的桌面覆盖物仅在该 App 为前台时可见，未绑定覆盖物全局可见（属于**外部应用 PID 级显隐过滤**，非逐窗口 `windowID` 物理跟随）。
   - **跨显示器同步与画布墨水迁移**（`SessionCaptureCoordinator.swift:864–879`、`DesktopOverlayProjector.swift:87–151`、`InkTracking.swift:596–670`）：当用户把独立画布拖到另一块显示器时，`onFloatingCanvasMoved` 实时定位目标显示器并重算其 `DisplayCoordinateSpace`，更新画布 `displayID` 与像素矩形，同时调用 `inkLayer.migrateCanvasInk(...)` 按归一化坐标将该画布上的全部墨水笔迹与文字整体迁移过去。

---

### 5.4 表面 4：独立 Agent 光标、Aurora 点击光圈与非阻塞提示音

1. **独立 Agent 光标**（`Skydive/AgentCursorView.swift:37–61, 167–183`、`DesktopSession.swift:898–935`）：
   - 独立 `.screenSaver` 最高层 `AgentCursorPanel`（永久点穿、非激活、`.stationary`），支持 600pt 对数速度曲线移动与 `angle` 旋转；点击时触发按压脉冲（缩放至 `0.82`，保持 `35ms`，以 `response = 0.13s` 弹簧回弹）。
2. **Aurora 点击光圈**（`UI/AuroraClickEffectView.swift:95–187, 403`、`UI/InkOverlayViews.swift:41–56`、`UI/OverlayModels.swift:21–52`）：
   - **关键架构区分**：Agent 光标是独立面板，而 Aurora / Spark（默认 `1.05s`）与 Classic（`0.85s`）点击光圈由 `AuroraClickEffectOverlayView` **绘制在全屏穿透的 `InkOverlayPanel` 上**；两者共享 `onCursorClicked` 事件源，光圈根据目标窗口明暗自适应调色板并附带窗口边缘流光。
3. **非阻塞拟触感提示音**（`Audio/VoiceCueSoundPlayer.swift:34–82`、`DesktopSession.swift:864–893, 1322, 1413–1418`）：
   - 纯内存算法合成 PCM16 WAV，经后台串行队列以 `NSSound(data:)` 单次非阻塞播放（零 `AVAudioEngine` 卡顿），定义三条边界音效：`startListening`（`80ms` 上行双音）、`stopListening`（`150ms` 下行双音）、`interrupt`（`110ms` 闷响双脉冲）；`stopAll()` 严格保证至多播放一次音效。
   - **首字零丢失护栏**：提示音播放窗口内（`visualMeterGuardSeconds`：`90ms / 120ms / 160ms`）仅抑制顶部 Blossom 视觉音量表防视觉自激，**绝不丢弃上行原始 PCM16 音频帧**，避免刚开麦时吞掉“上”“左”等短语音指令。（注：该模块为听觉/视觉拟触感反馈，当前未调用硬件 Taptic Engine 震动 API。）

---

## 6. 端到端毫秒级真实事件序列（真机实录 `5f1ef3af` Turn 1 + Turn 2 对照）

以下数据全部逐行核对自真机归档 `copilot-auto-5f1ef3af-20261224-214343/events.jsonl`（第 1–134 行）。

> **采集基线说明**：该归档录制于 PR #65 / #66 合入前。文中所有耗时数字、Token 统计与模型线格式原文均为**真实历史实测值**；下方对 `cad38b8` 行为的标注明确区分“历史运行实况”与“现行 `cad38b8` 新规”。

### 6.1 主案例 · Turn 1（“打开 Teams 给自己发一条消息说晚上好”）

全任务共经历 **9 轮模型响应、22 条原子命令、总耗时 `22,660.4 ms`**，最终轮 Prompt Cache 命中率爬升至 **`92.0%`**（`10,307 / 11,203` input tokens，全程 9 张图 `< 12` 阈值 0 次清缓存）。

```mermaid
sequenceDiagram
    autonumber
    participant Mic as Silero + Smart-Turn
    participant ASR as MAI Transcribe 2
    participant SSE as Terra Responses SSE
    participant DS as DesktopSession + Parser
    participant S12 as 表面 1 (Blossom) / 表面 2 (Narration)
    participant S34 as 表面 3 (Ink) / 表面 4 (Cursor + OS)

    Mic->>ASR: 语音 5520ms + 240ms 尾静音<br/>Smart-Turn infer=4.06ms, prob=0.9854 (早提交, endpoint=244.1ms)
    ASR-->>DS: Final (commit→Final=380ms; 投机因 text_mismatch 丢弃)
    DS->>S12: turn.start (ack=0.8ms / speech_stop后 397.5ms)<br/>表面 1 切 Working，表面 2 擦除旧旁白
    DS->>SSE: POST /responses (1056×594 JPEG + Tier-2 头 736 chars)
    SSE-->>DS: delta "我" (first_token=1524.3ms)
    DS->>S12: 仅 +18.6ms (1542.9ms) → 表面 2 流式亮起中文旁白<br/>(cad38b8 下表面 1 保持极简 Working，绝不复读)
    SSE-->>DS: 粘连行 "...发消息。hotkey spotlight\nsleep 250\ntext Microsoft Teams\npress enter"
    DS->>DS: splitInlineProseAndCommand 拆出 [.proseLine, .command(hotkey)]
    DS->>S34: first_command_dispatch=2051.8ms → FIFO 立即执行 hotkey spotlight
    SSE-->>DS: response.done (input=3489, cached=2340=67%, output=51)
    Note over DS,S34: SSE 已结束，FIFO 仍继续执行 step 1..4<br/>first_external_action=2315.8ms (hotkey 246.4ms → sleep 250 → text 112.2ms → enter 60ms)
    loop Response 2 .. Response 8 (7 轮视觉闭环续跑)
        DS->>SSE: 截新图 + Tier-2 增量续跑 (cache 升至 90%+)
        SSE-->>DS: move / click / text / press 微批
        DS->>S34: 表面 4 光标轨迹 + Aurora 光圈；表面 1 切换 Clicking / Typing
    end
    DS->>SSE: Response 9 请求
    SSE-->>DS: "ink" (1824.4ms) → "ink text1 white 10 600,560:已给你自己发送“晚上好”。\nstop"
    DS->>S34: 冒号通过 FIFO 屏障 → 表面 3 展开胶囊 (step 21: 2.6ms)
    DS->>DS: "stop" 入队置 terminationQueued=true → 执行 step 22 (0.9ms)
    DS->>S12: shouldContinueAfterResponse 命中规则 1 → false<br/>turn.end (22660.4ms, cached=10307/11203=92.0%) → 恢复 Listening
```

#### Turn 1 毫秒级原始证据与严格计时口径对照

| 日志行 | 遥测事件名 | 实测数值 | 计时原点（严格区分） |
|---:|---|---:|---|
| 5 | `smart_turn.probe` | `trailing_silence=240ms`, `infer=4.06ms`, `prob=0.9854` | 本地 CoreML 判停（`early_stepped_commit=true`） |
| 6 | `vad.utterance_metrics` | `duration=5520ms`, `endpoint_latency=244.1ms` | 语音尾静音到 VAD 判停 |
| 7–8 | `voice.partial_shadow_eval` / `speculative.outcome` | `commit_to_final=380ms`, `last_voiced_to_final=587.3ms`, `text_mismatch` | 投机未命中，0 污染丢弃 |
| 11 | `turn.ttf_acknowledge` | `ms_since_turn_start = 0.8ms`（`ms_since_speech_stop = 397.5ms`） | `turn.start` / `speechStopped` |
| 14–15 | `assistant.first_token` / `protocol.ab_timing` | `preview="我"`, **`first_token_ms = 1,524.3ms`** | 正式 Responses 请求发出（`turnPromptSentAt`） |
| 16 | `turn.ttf_meaningful` | `kind="prose"`, `streamed=true`, **`first_visible_glyph_ms = 1,542.9ms`** | `turn.start` → 客户端发布首字旁白（非 GPU 上屏时刻） |
| 17 | `protocol.ab_timing` | `tool="hotkey"`, **`first_command_dispatch_ms = 2,051.8ms`** | `turnPromptSentAt` → 首条完整命令调度 |
| 18–21 | `terra.usage` / `response.done` / `assistant.raw_wire` | `input=3489 (cached=2340)`, `output=51`, `chars=79` | **网络响应结束早于桌面执行完成** |
| 22–27 | `turn.ttf_action` / `tool.call` (step 1..4) | **`first_external_action_ms = 2,315.8ms`**（`hotkey` 246.4ms / `sleep` 290.9ms / `text` 112.2ms / `press` 60.0ms） | `turn.start` → 首外部动作执行成功 |
| 104–109 | Response 9 终态（`ink text1` + `stop`） | `first_token=1,824.4ms`, `first_command_dispatch=2,017.3ms`, `ink=2.6ms`, `stop=0.9ms`, **`cached=10,307 / 11,203 (92.0%)`** | 第 9 轮请求发出；仅耗时 `27 output tokens` |
| 113 | `turn.end` | `status="completed"`, **`elapsed_ms = 22,660.4ms`** | 完整用户任务端到端耗时 |

按同一计时原点严格作差可得两个关键流水线重叠指标：
- **首文本 → 首命令调度**：`2,051.8 - 1,524.3 = 527.5 ms`（模型仍在吐后续三行命令时，首条 `hotkey spotlight` 已入队开跑）；
- **首个有意义旁白发布 → 首外部动作完成**：`2,315.8 - 1,542.9 = 772.9 ms`（用户在首个桌面动作完成前近 0.8 秒即已在表面 2 看到中文进度反馈）。

### 6.2 黄金对照 · Turn 2（Issue #64 → PR #66 根治“旁白 + 空画布早停”）

紧接着在 `13:44:14Z`（`events.jsonl` 第 114–134 行），用户说：“请帮我画一个很漂亮的花儿好吗？”：

1. **VAD 与投机**：240ms 静音时 Smart-Turn `hold`（`prob=0.6836`），360ms 静音时 `commit`（`prob=0.8525`，`endpoint_latency=364.3ms`）；投机领先 `544.4ms` 但 `text_mismatch` 回退正式请求。
2. **单行无换行粘连实录**（第 125–133 行）：模型整段输出仅 **45 字符、零换行**：
   ```text
   给你画一朵花。canvas open title "一朵花" 270,80,790,530
   ```
   - `first_token_ms = 1,860.5 ms`（首字 `"给"`），`turn.ttf_meaningful = 1,880.2 ms`（表面 2 流式显示旁白且预扣尾部粘连命令）；
   - `splitInlineProseAndCommand` 无损拆分为 `.proseLine("给你画一朵花。")`（进表面 2）与 `.command(canvas open ...)`（`first_command_dispatch = 2,377.8 ms`，执行 `23.9 ms` 在表面 3 打开浮动画布）。
3. **历史行为 vs `cad38b8`（PR #66）行为对比**：
   - **历史二进制**（日志第 134 行）：因存在 `prose` 且 `canvas` 属本地命令，旧规则误判任务完成，在 `2,498.5 ms` 发出 `turn.end (status=completed)`，留给用户一块空白画布。
   - **现行 `cad38b8`**：无 `stop` 且无正式视觉文字答案 → 命中 `shouldContinueAfterResponse` **规则 8 返回 `true`** → 自动截新图并在 Tier-2 帧头注入 `Active canvases: canvas_1 [focused] "一朵花" (270,80,790,530)` 与 `canvas <id>` 绑定提示 → 模型进入下一轮正式落笔画花。

对应全量自动化回归测试位于 `swift/Tests/CopilotSkydiveTests/Issue64CanvasContinuationAndClearTests.swift`（`:381` 旁白 + `canvas open` 续跑、`:615` 定向 `canvas clear` 隔离、`:739` `stop` 后迟到命令拦截、`:790` 同 delta 中 `stop` 后 Patch 拦截、`:859` 跨画布剪贴归属、`:900` 多显示器画布归属、`:958` 原生画布 UI 同步、`:1092` 极端坐标校验、`:1145` 被打断的未闭合 `ink pen` 不泄漏至下一轮）。

---

## 7. 架构设计不变量总表（12 条工程红线）

任何后续改动或代码审查（`adversarial-review`）都必须守住以下 12 条架构不变量：

| # | 架构不变量 | 权威实现位置 | 失守后果 |
|---:|---|---|---|
| **1** | **未转正投机绝不得获得桌面执行权** | `TerraResponsesClient.swift:2506–2649`、`DesktopSession.swift:2439–2623` | 语音未说完整即误点桌面、污染主 Prompt Cache 链 |
| **2** | **旧代际响应事件绝不得污染当前回合** | `DesktopSession.swift:2614–2652`（`responseGeneration` + `turnEpoch`） | Barge-in 或快速连问后旧 SSE 幽灵命令突然执行 |
| **3** | **未换行普通命令绝不得提前执行** | `DesktopCommandSyntax.swift:1901–1963, 2124–2136` | 半截指令泄露进旁白或被错解为错误动作 |
| **4** | **`ink text1` 流式预览绝不得越过前序执行屏障** | `DesktopSession.swift:3081–3095, 3686–3695`（`canStreamInkText1PreviewNow`） | 新流式答案被尚未跑完的 `clear` 当场抹除或落错画布 |
| **5** | **同一条流式 `ink text1` 从冒号到定稿必须保持唯一 `UUID`** | `DesktopSession.swift:3105–3135, 3232–3259`、`InkTracking.swift:817–883` | 换行瞬间重启 265ms 入场动画闪屏，或被用户关掉后复活 |
| **6** | **`.stop`/`.hangup` 入队瞬间即封锁后续一切负载** | `DesktopSession.swift:515–520, 3207–3274, 3377–3379`（`terminationQueued`） | 同 delta 或晚到 delta 中紧跟 `stop` 后的尾随命令/Patch 偷跑 |
| **7** | **`response.incomplete` 必须丢弃未闭合尾行与半截 Patch** | `DesktopSession.swift:3847–3857`、`DesktopCommandSyntax.swift:2160–2177` | `max_output_tokens` 截断把 `click right` 误执行成左键 `click` |
| **8** | **响应收口必须等待命令 FIFO 与异步 VFS Patch 全部汇合** | `DesktopSession.swift:3883–3891` | 动作尚未跑完就过早截屏续跑或提前结束回合 |
| **9** | **过程旁白绝不能独立证明任务完成** | `DesktopSession.swift:3950–4027`（8 级 `shouldContinueAfterResponse`） | `prose + canvas open` 等本地准备动作留下空画布提前收口 |
| **10** | **表面 1 顶部状态胶囊与表面 2 底部旁白严格解耦** | `DesktopOverlayProjector.swift:509–514`、`ComposerPanel.swift:702–709, 1375–1396` | 顶底双份复读旁白、或 Combine `willSet` 滞后导致状态胶囊闪烁 |
| **11** | **桌面覆盖物 UI 交互必须先写规范模型再单向投影** | `DesktopOverlayProjector.swift:87–151`、`DesktopCanvasPanel.swift` | 换屏或下次同步时已关闭/已清空的画布、标签或墨水复活 |
| **12** | **后台 ASR 错误与提示音绝不得误杀活跃任务或丢首字** | `DesktopSession.swift:864–893, 2730–2756, 3022`、`VoiceCueSoundPlayer.swift:34–82` | 咳嗽/网络瞬断掐断桌面任务，或开麦提示音吞掉首字指令 |
