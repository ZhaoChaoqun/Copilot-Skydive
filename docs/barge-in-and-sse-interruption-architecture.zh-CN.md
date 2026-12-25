> 🌐 Language: [English](./barge-in-and-sse-interruption-architecture.md) | **简体中文**

# 语音抢话打断、HTTP/2 SSE 取消与上下文恢复架构

> **范围与事实基准**：本文阐述 Copilot Skydive 如何在流式 ASR、HTTP/2 SSE 多模态推理、本地桌面操控执行以及长期记忆管道之间处理实时语音打断（barge-in）。文中所有文件路径、符号名、常量与控制流均已针对 `main`（`03d81f1`）逐一核验。

---

## 执行摘要（Executive Summary）

打断一个由语音驱动的桌面视觉 Agent，从本质上比打断语音聊天机器人困难得多。桌面 Agent 在同一时刻并行管理着：实时 24 kHz 麦克风音频流、缓存在 Azure `/openai/v1/responses` 端点的数 MB 视觉与动作提示前缀、一条在途流式 HTTP/2 SSE 响应、已排队的 `CGEvent` 键鼠输入、自适应 `sleep` 等待，以及异步长期记忆蒸馏器（`memory.md` / `preferences.md`）。

Copilot Skydive 通过一套**三阶段、双平面打断架构**系统性解决了这一难题：

1. **阶段 1 — 语音起音（`.speechStarted`）：“预采集，不强杀。”** 检测到开口说话绝不立刻取消在途 SSE 回合。空闲时，它抓拍前台应用身份、预截一张新鲜屏幕帧，并预热池化 HTTP/2 套接字与 Tier-1 KV Cache；当已有活跃回合时，打断必须等待最终转写结果，并依次通过本地 VAD 近场声学门禁（`0.015` RMS）与 `ActiveTurnBargeInGuard`（`0.024` 活跃回合 RMS + 轻声紧急控制词直通 + 双语填充词拦截）。
2. **阶段 2 — 确认打断：外科手术式 HTTP/2 `RST_STREAM` + `<5 ms` 纪元急刹。** 取消活跃 Swift `Task` 会在 `ResponsesURLSessionStreamBridge` 内触发 `URLSessionDataTask.cancel()`，仅向该单条逻辑流发送 HTTP/2 `RST_STREAM`，而保持池化 TCP + TLS 1.3 + HTTP/2 连接持续温热（`0 ms` 重新握手）。本地侧 `TurnEpochCoordinator.advance()` 在 `<5 ms` 内唤醒 `sleepCheckingEpoch`（含 `sleep` / `sleep hard`）、清空排队指令，并按严格逆序原子释放所有按住的输入（**普通键 → 鼠标键 → 修饰键**）。
3. **阶段 3 — 分支上下文恢复。** 依据被打断的回合是否已产生外部副作用，`DesktopSession` 在两条路径间干净分叉：**无副作用回滚 + 语音碎片合并**（`rollbackInFlightResponseItems()` + `UnactedVoiceFragmentBuffer`，或在显式取消时干净丢弃且排除记忆轨迹）与 **部分执行态交接**（`TurnState.interruptedActionsSummary` + 动作后新鲜截图，零旧语音重放）。

---

## 1. 核心难题：朴素语音打断在桌面视觉 Agent 上的三种失灵模式

在教科书式的语音助手中，“抢话打断（barge-in）”通常被实现为单一边沿触发器：*VAD 检测到能量 → 中止当前生成 → 开启新回合*。直接搬到多模态 macOS 桌面操控 Agent 上，这种朴素方案会以三种可预见的高代价方式崩盘：

### 失灵模式 1：误打断（声学与会话级误伤）

真实笔记本麦克风紧挨机械键盘且处于开放办公环境。咳嗽、敲键、远处同事说话以及简短的对话附和词（`"嗯"`、`"是的，然后"`、`"um, yeah, okay"`）都会频繁触发能量阈值甚至神经网络 VAD。

- 如果原始 `.speechStarted` 直接杀死活跃回合，一次咳嗽或环境人声就会把正在执行的多步桌面工作流拦腰斩断。
- 反过来，如果简单把单一能量阈值拉高到足以屏蔽办公室杂音，又会拦掉用户轻声说出的紧急止损指令（如 `"停"` 或 `"forget it"`）。

### 失灵模式 2：连接与 Prompt Cache 双重抖动

多模态桌面回合通过 Azure OpenAI `/openai/v1/responses` API（`store: true` + `previous_response_id` 增量续链 + `prompt_cache_key`）承载庞大的静态 Tier-1 System Prompt 与滚动视觉上下文。粗暴打断会从两端同时摧毁延迟：

- **传输层抖动**：取消时销毁或重置底层 `URLSession` / TCP 套接字，会迫使接替回合在首个请求字节抵达推理前重付一次完整的冷启 **TCP SYN/ACK + TLS 1.3 握手 + HTTP/2 SETTINGS 协商**（1–2 个完整公网 RTT）。
- **Prompt Cache 投毒**：把已中止回合的用户消息、孤立未缓存 `input_image` 或截断的半成品助手输出残留在 `ResponsesConversationWindow` 内，要么破坏客户端对 `syncedItemCount` 的视图（打断 `previous_response_id` 增量链、被迫全窗口重传），要么将过期未执行截图带入后续回合，导致 Azure Prompt Cache 稳态前缀命中率雪崩。

### 失灵模式 3：意图被吞 vs. 重复执行（及长期记忆污染）

桌面用户说话速度往往快于多模态首字延迟（TTFT）。在 500–1500 ms 的 TTFT 窗口内，两种相反的故障会迎面相撞：

- **意图被吞**：用户先说 `"慢一点"`（仍在等 TTFT，零动作执行），随即补充 `"上右"`，再补 `"下"`。如果每次打断都直接丢弃前一未执行语音回合，`"慢一点"` 与 `"上右"` 就会无声消失。
- **重复执行**：用户说 `"上"`，Agent 已落地执行了 `press up`，用户紧接着打断说 `"左"`。若客户端对已触碰操作系统的回合盲目重放早先语音文本，Agent 就会把 `"上"` 重复执行两遍。
- **长期记忆污染**：用户说 `"记住以后默认用英文"`（显式记忆触发词），在尚未执行任何动作前发现口误并立刻喊 `"算了"`。如果被取消的未执行回合仍被写入 `MemoryConsolidator` 轨迹队列，这条已被撤回的偏好就会永久泄露进 `memory.md` / `preferences.md`。

---

## 2. 端到端架构总览

Copilot Skydive 将实时打断拆分为**两个松耦合平面**，由 `ResponsesVoiceDirectTransport`（`swift/Sources/CopilotSkydive/Transport/ResponsesVoiceDirectTransport.swift`）桥接：

| 平面 | 核心组件 | 职责 |
|---|---|---|
| **音频 / ASR 平面** | `AudioCaptureEngine`、`HybridVoiceActivityDetector`、`SileroVADCoreMLDetector`、`SmartTurnCoreMLPredictor`、`AzureTranscriptionClient` | 24 kHz 单声道 PCM16 采集、三阶段本地 VAD + CoreML 语义判停、近场峰值 RMS 过滤（`0.015`）、Voice Live v1 流式转写（`azure-streaming-asr`）、透传 `SpeechUtteranceMetrics` |
| **视觉 / 动作平面** | `ResponsesVoiceDirectTransport`、`ResponsesClient`、`ResponsesURLSessionStreamBridge`、`ResponsesConversationWindow`、`DesktopSession`、`ActiveTurnBargeInGuard`、`UnactedVoiceFragmentBuffer`、`TurnEpochCoordinator`、`CommandExecutor`（`DesktopInput`）、`MemoryConsolidator` | 非破坏性起音预截帧与套接字/KV 预热、活跃回合声学+词法抢话门禁、HTTP/2 `RST_STREAM` 单流中止、`<5 ms` 纪元唤醒 + 按住输入释放、`ResponsesConversationWindow` 尾部回滚、Branch A/B 上下文恢复 |

```mermaid
sequenceDiagram
    autonumber
    participant Mic as AudioCaptureEngine<br/>(24kHz PCM16)
    participant VAD as HybridVoiceActivityDetector<br/>(Silero + Smart-Turn)
    participant ASR as AzureTranscriptionClient<br/>(Voice Live v1 WS)
    participant Transport as ResponsesVoiceDirectTransport
    participant Session as DesktopSession<br/>(Guard + Buffer + Epoch)
    participant SSE as ResponsesClient<br/>+ ResponsesURLSessionStreamBridge
    participant Input as CommandExecutor<br/>(DesktopInput)

    Note over Mic,Input: 轮次 1 — 空闲语音起音（预采集，不强杀）
    Mic->>VAD: 40ms PCM16 音频分片
    VAD->>ASR: didStartSpeech (RMS >= 0.004 + Silero >= 0.50)
    ASR-->>Transport: .speechStarted
    Transport->>SSE: scheduleBackgroundPrewarm()<br/>(HTTP/2 套接字 + Tier-1 KV 预热)
    Transport-->>Session: .speechStarted (hasActiveTurn == false)
    Session->>Session: SpeechOnsetSnapshot + 异步 captureLatestFrame -> prewarmedFrame
    VAD->>ASR: Smart-Turn EOU (220ms@0.92 或 340ms@0.50)<br/>+ peakRMS >= 0.015 -> 提交音频
    ASR-->>Session: .userTranscript("慢一点", isFinal: true, metrics)
    Session->>SSE: sendUserText(..., triggerResponse: true)
    SSE->>SSE: POST /openai/v1/responses (HTTP/2 Stream #1)

    Note over Mic,Input: 轮次 2 — 轮次 1 活跃期间重叠抢话
    Mic->>VAD: 用户在轮次 1 TTFT / 执行期间再次开口
    VAD->>ASR: didStartSpeech
    ASR-->>Transport: .speechStarted
    Transport-->>Session: .speechStarted (hasActiveTurn == true -> 空操作，绝不取消 Stream #1)
    VAD->>ASR: Smart-Turn EOU + peakRMS >= 0.015 -> 提交音频
    ASR-->>Session: .userTranscript("上右", isFinal: true, metrics)

    Note over Session: ActiveTurnBargeInGuard.evaluate()
    alt 拦截 (far_field_ghost / low_energy_during_active_turn / filler_fragment)
        Session->>Session: 记录 voice.barge_in_ignored；轮次 1 原样继续
    else 放行 (explicit_control_command / directional_command / substantive_near_field)
        Session->>Session: interruptActiveTurnSilently() + bumpTurnEpoch() (<5ms 唤醒)
        Session->>Input: releaseAllHeldInputs() (普通键 -> 鼠标键 -> 修饰键)
        Session->>Session: 分支 A (UnactedVoiceFragmentBuffer) 或 分支 B (interruptedActionsSummary)
        Session->>SSE: sendUserText(effectivePrompt, attachedJPEG, triggerResponse: true)
        SSE->>SSE: cancelResponse(): dataTask.cancel() -> HTTP/2 RST_STREAM (Stream #1)<br/>保留池化 URLSession TCP+TLS 存活 + rollbackInFlightResponseItems()
        SSE->>SSE: POST /openai/v1/responses (复用热连接 HTTP/2 Stream #3，0ms 重新握手)
    end
```

---

## 3. 阶段 1 — 语音起音（`.speechStarted`）：“预采集，不强杀”

### 3.1 刻意将语音起音与回合取消解耦

当用户开始说话时，`AzureTranscriptionClient` 发出 `.speechStarted`（`swift/Sources/CopilotSkydive/Audio/AzureTranscriptionClient.swift:1583, 1849`）。链路上的任何一层都不把它当作“急停开关”：

- **`ResponsesVoiceDirectTransport.handleTranscriptionEvent`（`ResponsesVoiceDirectTransport.swift:730–739`）**：
  标记 `isVoiceSpeechActive = true`，重置 `StreamingPartialTranscriptBuffer`，触发 `scheduleBackgroundPrewarm(includeConnectionPrewarm: true, connectionMaxIdleSeconds: 45, forceRestart: false)` 以在用户说话期间保持 HTTP/2 套接字与 Tier-1 KV Cache 温热，并转发 `.speechStarted`。**它绝不调用 `responsesClient.cancelResponse()`。**
- **`DesktopSession.handleRealtimeEvent(.speechStarted)`（`DesktopSession.swift:1517–1539`）**：
  入口即执行 `guard !hasActiveTurn else { return }`：
  - **空闲态（`hasActiveTurn == false`）**：中断自动淡出的底部旁白胶囊（`state.requestNarrationInterrupt(.newVoiceTurn)`），写入 `SpeechOnsetSnapshot` 锁定起音瞬间的精确前台应用 `(pid, name, bundleID)`（防止说话过程中移动鼠标导致目标 App 漂移），并启动后台 `speechOnsetTask` 调用 `captureLatestFrame(forceFresh: true)` 填充 `prewarmedFrame`。若提交前发生任何外部 OS 动作，`recordExternalOSActionExecuted()` 会推进 `lastExternalActionAt` 并自动作废陈旧预截帧（`onsetCaptureStartedAt >= lastExternalActionAt`）。
  - **活跃态（`hasActiveTurn == true`）**：`.speechStarted`（以及 `DesktopSession.swift:1598–1599` 的中间/增量 partial 转写）直接返回，完全不触碰在途 HTTP/2 SSE 流、命令执行器或 `speechOnsetSnapshot`。

> **设计动机**：在 `.speechStarted` 上投机取消活跃回合，本质上是在为少数场景牺牲大多数场景——每一次环境突发噪音、咳嗽或远场碎语都会腰斩真实任务并白废已算好的 Token。多等约 220–340 ms 让 Smart-Turn 判停并拿到 ASR 终稿，就能在真正耗费一次打断之前同时掌握声学指标与真实词义。

### 3.2 两层声学与词法联合门禁

重叠语音在真正打断活跃回合前，必须依次通过**两道相互独立的门禁**：

#### 第一层 — ASR 前本地 VAD 与声学判停（`HybridVoiceActivityDetector`）

定义于 `swift/Sources/CopilotSkydive/Audio/HybridVoiceActivityDetector.swift`（配套 CoreML 模型位于 `SileroVADDetector.swift` 与 `SmartTurnDetector.swift`，默认阈值见 `EnvConfig.swift:470–474`）：

| 阶段 | 核心机制 | 已核验默认阈值 | 拦截 / 优化目标 |
|---|---|---|---|
| **1. 低成本 RMS 预门控** | `shouldRunNeuralSpeechDetector` + `effectiveNeuralOnsetRMSFloorLocked()` | `sileroRMSPreGateThreshold = 0.004`（`≈ -48 dBFS`）；自适应神经起音底噪线 `max(noiseFloorRMS * 1.6, min(minUtterancePeakRMS * 0.65, 0.010))`；能量回退 `speechStartThreshold = 0.018`、`maxOnsetCrestFactor = 4.5` | 在室内静默（Mac 麦克风本底约 `0.002`）跳过 CoreML 推理，并滤除尖锐机械键盘脉冲（`crestFactor > 4.5`）。 |
| **2. CoreML Silero VAD** | `SileroVADCoreMLDetector`（`SpeechActivityDetector`） | `sileroStartThreshold = 0.50`、`sileroStopThreshold = 0.35`、`neuralMinSpeechMs = 80`、`neuralMinOnsetFrames = 1` | 区分真实人声与瞬态杂音，同时允许干脆的单字方向指令（`"上"`、`"下"`，约 100–200 ms）顺利提交。 |
| **3. CoreML Smart-Turn v3.2 + 近场底线** | `SmartTurnCoreMLPredictor`（`AcousticTurnPredictor`）+ `finalizeEndingUtterance` | 提前阶梯探针：`earlySmartTurnMinSilenceMs = 220` ms @ `earlySmartTurnThreshold = 0.92`（若 `utterancePeakRMS < minUtterancePeakRMS` 则跳过）；标准探针：`smartTurnProbeSilenceMs = 340` ms @ `smartTurnThreshold = 0.50`；每 `150` ms 复检；硬上限 `smartTurnMaxSilenceMs = 1200` ms；近场底线 `EnvConfig.defaultVADMinUtterancePeakRMS = 0.015` | 对完整干脆的短指令大幅压低句尾等待，又不会截断思考停顿。`metrics.peakRMS < 0.015` 的语段直接标记 `rejectedAsFarField = true`、`shouldCommit = false`、`shouldClearBuffer = true`，既不发 `.speechStopped` 也不送入云端 ASR。 |

每条提交的语段都会把 `SpeechUtteranceMetrics(peakRMS, meanRMS, speechDurationMs, frameCount)` 一路透传经 `AzureTranscriptionClient` → `ResponsesVoiceDirectTransport` → `DesktopSession.handleRealtimeEvent(.userTranscript)`。

#### 第二层 — 活跃回合声学与词法守卫（`ActiveTurnBargeInGuard`）

**严格仅在 `hasActiveTurn == true` 时求值**（`DesktopSession.swift:1550–1571`；空闲会话直接接受一切非空转写，不走守卫）。实现位于 `swift/Sources/CopilotSkydive/Skydive/ActiveTurnBargeInGuard.swift`。

求值按确定性优先级依次执行：

1. **归一化分词（`normalizedSegments`）**：转小写、去除撇号（`'` / `’`），并按标点/符号/空白切分（`"don't send"` → `["dont", "send"]`）。为空则返回 `.ignore(reason: "empty_after_normalization")`。
2. **基础近场幽灵底线（`minUtterancePeakRMS = 0.015`）**：若存在 `utteranceMetrics` 且 `peakRMS < 0.015`，**即便内容是显式控制词或方向词也一律拒绝**（`.ignore(reason: "far_field_ghost")`），防止远处办公室人声喊 `"stop"` 或 `"up"` 劫持会话。
3. **轻声控制词与方向词直通（`0.015 <= peakRMS < 0.024`）**：
   - **显式控制/取消命令**（`isExplicitControlCommand` → `.allow(reason: "explicit_control_command")`）：匹配精确双语停止/取消/变速/切换指令（`"停"`、`"停一下"`、`"算了"`、`"取消"`、`"别发了"`、`"不要执行"`、`"慢点"`、`"快点"`、`"stop"`、`"cancel"`、`"abort"`、`"pause"`、`"wait"`、`"nevermind"`、`"forget it"`、`"undo"` 等）、短中文控制前缀（`<= 10` 字符）、短英文控制开头（`<= 3` 词）及 `isExplicitCancelOrStopUtterance(_:)` 接受的全部表达。
   - **前置语气词剥离**（`matchesAfterStrippingInterjections`）：最多剥离 **2** 个前置语气词——中文（`"嗯"`、`"啊"`、`"诶"`、`"先"`、`"快"`）或英文（`"oh"`、`"hey"`、`"no"`、`"please"`），且永不剥空，使 `"先停一下"`、`"oh, please stop"`、`"oh, forget it"` 等自然紧急表达同样享受轻声直通。
   - **方向指令**（`isDirectionalCommand` → `.allow(reason: "directional_command")`）：`"上"`、`"下"`、`"左"`、`"右"`、`"往上"`..`"向右"`、`"up"`、`"down"`、`"left"`、`"right"`、`"goup"`..`"goright"`。
4. **更严格的活跃回合近场门禁（`activeTurnMinPeakRMS = 0.024`）**：活跃回合期间，任何非指令语段若 `peakRMS < 0.024`（`EnvConfig.defaultVADActiveTurnMinPeakRMS`），返回 `.ignore(reason: "low_energy_during_active_turn")`。
5. **会话填充词 / 附和碎语拦截（`isFillerOnly`）**：长度 `<= 16` 字符且完全由中英文填充词构成的语段（`"um"`、`"uh"`、`"yeah"`、`"okay"`、`"嗯"`、`"好的"`、`"是的"`、`"然后"`、`"因为"` 等）返回 `.ignore(reason: "filler_fragment")`。内置轻量动态规划分词器（`isSingleFillerSegment`，长度 `2...8` 字符）专门拆解无空格中文 ASR 粘连串（如 `"是的然后"`、`"因为因为"`、`"嗯好的"`），防止复合附和词漏网。
6. **实质近场指令放行**：通过 1–5 全部校验后返回 `.allow(reason: "substantive_near_field")`，进入阶段 2。

#### 窄化英文 `"don't"` / `"do not"` 取消分类规则

在区分**显式取消**（必须丢弃缓冲语音并中止）与**节奏/纠偏指导**（必须合并并引导 Agent）时，存在一个微妙的双语边界：

- `ActiveTurnBargeInGuard.isExplicitCancelOrStopUtterance(_:)`（`ActiveTurnBargeInGuard.swift:135–177`）刻意**不**把所有 `"don't ..."` 短语都判为取消。
- 当首词为 `"dont"`（或前两词为 `"do", "not"`，总长至多 4 段）时，紧随其后的动词必须落在窄化的动作禁止集合 `cancelNegatedActionVerbsEN` 中：
  ```swift
  send, click, do, run, type, press, submit, post,
  delete, touch, move, open, execute, continue
  ```
- **效果**：
  - `"don't send"`、`"don't click that"`、`"do not run"`、`"forget it"`、`"oh, forget it"`、`"算了"`、`"不要执行"` → **显式取消**（`true`）——在 `0.020` RMS 下享受轻声直通，**并且**清空未执行的缓冲语音碎片。
  - `"don't go so fast"`、`"do not go too fast"`、`"don't rush"`、`"慢一点"`、`"不要太快"`、`"click the stop button"` → **非取消**（`false`）——绝不抹除已缓冲的语音上下文，作为活跃纠偏指导继续送给模型。

被忽略的活跃回合转写会发射结构化遥测 `voice.barge_in_ignored`（`reason`、`text_preview`、`peak_rms`、`mean_rms`、`duration_ms`），同时对在途回合保持零干扰。

---

## 4. 阶段 2 — 确认打断：外科手术式 HTTP/2 `RST_STREAM` + `<5 ms` 纪元急刹

一旦抢话转写通过 `ActiveTurnBargeInGuard`（或用户通过 `DesktopSession.interrupt()` / `PhysicalInputMonitor.swift` 的 `DoubleEscapeDetector` 触发人工急停），Copilot Skydive 同步拉下两道精准刹车：**网络流取消**与**本地执行取消**。

### 4.1 外科手术式 HTTP/2 `RST_STREAM`：保活池化连接

`ResponsesClient`（`swift/Sources/CopilotSkydive/Transport/ResponsesClient.swift`）持有一个长生命周期的 `ResponsesURLSessionStreamBridge`（`lines 811–1009`），底层绑定单一持久化 `URLSession`（`timeoutIntervalForRequest = 60`、`timeoutIntervalForResource = 300`、`.reloadIgnoringLocalCacheData`）。

当 `submitPrompt` 启动接替回合时，`ResponsesClient.sendUserText`（`lines 2108–2110, 2135–2137`）检测到在途响应（`isPreparingResponse || activeStreamTask != nil || !inFlightResponseAppendedIndices.isEmpty`），先 `await cancelResponse()`（`lines 2213–2219`）再追加新回合：

```swift
public func cancelResponse() async {
    activeStreamGeneration &+= 1
    isPreparingResponse = false
    activeStreamTask?.cancel()
    activeStreamTask = nil
    rollbackInFlightResponseItems()
}
```

将 `activeStreamTask?.cancel()` 一路追踪至 `ResponsesURLSessionStreamBridge.execute(_:)`（`lines 840–876`）：

1. `withTaskCancellationHandler` 的 `onCancel` 闭包先标记 `cancelEntry(forTaskID: dataTask.taskIdentifier)`（经由 `cancelledBeforeStart` 防范 resume 前竞态）并立即调用 `dataTask.cancel()`。
2. 与此同时，`streamContinuation.onTermination`（`lines 852–854`）在 SSE 消费循环提前终止时同样会取消 `dataTask`。
3. 在 HTTP/2（与 Azure OpenAI 端点经 ALPN 协商）下，Apple `URLSession` / `CFNetwork` 将 `URLSessionDataTask.cancel()` 翻译为**仅针对该单一逻辑 Stream ID 的 HTTP/2 `RST_STREAM`（`CANCEL`）帧**。
4. **最关键的是，`cancelResponse()` 绝不调用 `streamBridge?.invalidate()`。** 完整 `URLSession` 销毁（`invalidateAndCancel()`）严格仅发生在显式 `disconnect()`（`lines 1584–1593`）或首字之前出现真实套接字级传输错误（`ECONNRESET`、`.networkConnectionLost`、`.cannotConnectToHost`、`.timedOut`）触发 `resetConnectionPoolForRetry()`（`lines 2597–2607`）时。

| 取消策略 | 协议线层动作 | 下一回合传输开销 | 陈旧 SSE Delta 泄露风险 |
|---|---|---|---|
| **朴素方案：销毁 `URLSession` / 套接字** | TCP `FIN`/`RST` 关闭物理传输 | **冷重连握手**：`POST` 前重付 TCP SYN/ACK（1 RTT）+ TLS 1.3 握手（1 RTT）+ HTTP/2 `SETTINGS` | 已消除，但每次抢话白付 1–2 个公网 RTT |
| **Skydive：在池化 `ResponsesURLSessionStreamBridge` 上 `URLSessionDataTask.cancel()`** | 仅向中止的 Stream ID 发 HTTP/2 **`RST_STREAM`**；池化 TCP + TLS 1.3 连接保持打开 | **热池化流（`0 ms` 重新握手）**：下一条 `POST /openai/v1/responses` 直接在活跃套接字上开启新的奇数 HTTP/2 Stream ID | 由单调 `activeStreamGeneration` 守卫 + `AsyncThrowingStream` 终止彻底杜绝 |

### 4.2 `<5 ms` 本地纪元急刹（`TurnEpochCoordinator` + `sleepCheckingEpoch`）

仅取消网络流远远不够：Agent 此刻可能正处于 `drainPendingCommands` 批执行中途、停在 `sleep 3000 hard` 里、处在指令间稳态等待（`click`/`hotkey` 后 `80 ms`，键盘切换间 `30 ms`），或正在等待 `SCStream` 动作后画面稳定。

`AdaptiveWaitController.swift`（`swift/Sources/CopilotSkydive/Skydive/AdaptiveWaitController.swift:10–51, 221–262`）实现了一个带锁保护、非主线程安全的纪元原语：

- **`TurnEpochCoordinator`**：
  - 维护单调递增的 `UInt64` `_epoch` 与等待者回调表 `[UInt64: @Sendable () -> Void]`。
  - `DesktopSession.bumpTurnEpoch()` 调用 `epochCoordinator.advance()`，在 `NSLock` 下原子递增 `_epoch` 并摘出全部已注册取消回调，随后在锁外立即同步唤醒所有回调。
- **`DesktopSession.sleepCheckingEpoch(nanoseconds:expectedEpoch:coordinator:)`**：
  - 将 `Task.sleep(nanoseconds:)` 包裹在同时向 `coordinator.registerCancelHandler(expectedEpoch:)` 与 `withTaskCancellationHandler` 注册的子 `sleepTask` 中。
  - 由于 `advance()` 在纪元递增瞬间直接取消 `sleepTask` 而无需等待任何轮询滴答，**所有类型的等待均在 `<5 ms` 内立即苏醒**——包括：
    - 软等待 `sleep MS`（`>= 500 ms`，由 `EarlyExitWaitDetector` 每 `100 ms` 轮询前台 PID + `32×20` `SCStream` 亮度缩略图 MAD），
    - 严格硬等待 **`sleep MS hard`**（以及 `performAdaptiveSleep` 中 `< 500 ms` 的短等——它们关闭视觉提前退出以保证慢速节拍精准，但在抢话打断时依然保持 `<5 ms` 瞬时可中断！），
    - 指令间过渡等待（`waitInterCommandSettleIfNeeded`），
    - 动作后结算与运动稳定等待（`performPostActionSettleBeforeContinuation`）。
- **贯穿所有异步边界的纪元围栏**：
  `runUserTurn`、`drainPendingCommands`、`applyVFSPatchBlock`、`finalizeCurrentResponse` 和 `sendContinuationTurn` 在每次 `await` 前后均检查 `guard !Task.isCancelled, epoch == turnEpoch else { return }`。来自旧纪元的陈旧截帧、延迟完成的 VFS 补丁或晚到的 `response.done` 续轮调度全部静默自毁，绝不污染新回合。
- **原子级按住输入释放（`CommandExecutor.releaseAllHeldInputs()`，`DesktopInput.swift:927–959`）**：
  在 `interruptActiveTurnSilently()` 与 `interrupt()` 内调用。在锁内快照并清空 `_state.heldKeys` 与 `_state.heldButtons` 后，按严格逆依赖顺序合成抬起事件：
  1. **普通按键**（逆序，此时修饰键标志仍生效），
  2. **鼠标按键**（逆序，干净结束任何进行中的拖拽），
  3. **修饰键**（逆序，经 `isModifierFlagsChanged: true` 逐一剥离每个 `CGEventFlags` 位）。
  任何中途被打断的拖拽或组合键，都绝不会把 macOS 留在 Shift/Command 卡键或鼠标长按状态。

---

## 5. 阶段 3 — 分支上下文恢复

刹停旧回合后，最关键的设计问题是：**接替回合应当让模型看到怎样的上下文？**

在 `DesktopSession.submitPrompt(_:source:speechOnset:)`（`DesktopSession.swift:1103–1163`）中，Skydive 在清理回合标志**之前**先计算一条严格的副作用感知谓词：

```swift
let previousWasUnactedVoiceTurn =
    hasActiveTurn
    && currentTurnInputSource == "voice"
    && !activeTurnExecutedExternalAction
    && replyState.patchSummaries.isEmpty
    && !activeTurnAppliedLongTermMemoryPatch
    && !activeTurnAppliedAnyVFSPatch
    && pendingVFSPatchTasks.isEmpty
```

> **精妙不变量**：`externalOSActionCommands`（`DesktopSession.swift:135–137`）定义为 `[.move, .click, .scroll, .press, .hold, .release, .text, .hotkey]`。注意 `sleep` **不属于**外部 OS 动作——如果一个回合在被新语音打断前仅执行过 `sleep`（零外部动作、零 VFS 补丁），它仍满足 `previousWasUnactedVoiceTurn`，从而完整保留用户早先说出的意图而不致被吞。

```mermaid
flowchart TD
    Start(["已确认的语音抢话<br/>(通过 ActiveTurnBargeInGuard)"]) --> CheckBranch{"previousWasUnactedVoiceTurn?<br/>(!activeTurnExecutedExternalAction<br/>且无 VFS 补丁 / 在途补丁任务)"}

    CheckBranch -- "是 — 分支 A<br/>(零外部副作用)" --> SkipTraj["interruptActiveTurnSilently(skipTrajectoryRecord: true)<br/>bumpTurnEpoch() (<5ms) + releaseAllHeldInputs()"]
    SkipTraj --> CheckCancel{"isExplicitCancelOrStopUtterance(latest)?<br/>(如 '停', '算了', '取消', 'forget it', 'don't send')"}

    CheckCancel -- "是 — 子分支 A1<br/>(显式取消)" --> DiscardBuf["unactedVoiceBuffer.clearAndCount()<br/>记录 voice.unacted_discarded<br/>排除出 MemoryConsolidator 轨迹<br/>(绝不污染 memory.md / preferences.md)"]
    DiscardBuf --> RollbackA1["ResponsesClient.cancelResponse():<br/>HTTP/2 RST_STREAM + rollbackInFlightResponseItems()<br/>剔除孤立未缓存截图；<br/>保留 previous_response_id + syncedItemCount"]
    RollbackA1 --> SendA1["在热池化 HTTP/2 套接字上<br/>仅发送干净的取消语句"]

    CheckCancel -- "否 — 子分支 A2<br/>(追补 / 自我纠偏)" --> RecordBuf["unactedVoiceBuffer.record(previousRawVoicePrompt)<br/>(FIFO 至多 4 段，10.0s TTL；<br/>绝不记录取消短语)"]
    RecordBuf --> ComposeBuf["composePrompt():<br/>[Earlier unexecuted voice]: frag1 | frag2<br/>[Latest voice]: latest<br/>记录 voice.unacted_coalesced"]
    ComposeBuf --> RollbackA2["ResponsesClient.cancelResponse():<br/>HTTP/2 RST_STREAM + rollbackInFlightResponseItems()<br/>剔除孤立未缓存截图；<br/>保留 previous_response_id + syncedItemCount"]
    RollbackA2 --> SendA2["在热池化 HTTP/2 套接字上<br/>发送分层合并后的 Prompt"]

    CheckBranch -- "否 — 分支 B<br/>(已执行部分外部动作或 VFS 补丁)" --> KeepTraj["interruptActiveTurnSilently(skipTrajectoryRecord: false)<br/>记录已中断轨迹<br/>bumpTurnEpoch() (<5ms) + releaseAllHeldInputs()"]
    KeepTraj --> ClearBufB["unactedVoiceBuffer.clear()<br/>(零旧语音重放 — 彻底杜绝重复执行)"]
    ClearBufB --> SummaryB["handleInterruptedExternalActionsIfNeeded():<br/>作废 prewarmedFrame；<br/>提取最近 <= 5 条精简动作摘要"]
    SummaryB --> CaptureB["runUserTurn():<br/>强制抓取动作后新鲜截图<br/>+ Tier-2 帧头：TurnState.interruptedActionsSummary<br/>('Interrupted prior turn executed: ...')"]
    CaptureB --> SendB["ResponsesClient.cancelResponse() (RST_STREAM)<br/>+ 在热 HTTP/2 套接字上发送新鲜状态与最新语音"]
```

### 5.1 分支 A — 被打断回合零外部副作用

当已中止回合尚未改写桌面或 VFS 记忆时（典型场景：打断发生在 TTFT 期间、旁白流式输出期间或纯 `sleep` 阶段），Skydive 在**网络平面与记忆平面同步执行干净回滚**：

1. **孤立截图与增量链回滚（`ResponsesClient.rollbackInFlightResponseItems()`，`ResponsesClient.swift:1434–1462`）**：
   - 在途回合追加到 `ResponsesConversationWindow` 的每一项（用户回合文本、附带的未缓存 `input_image` 及任何半截助手输出）均在 `inFlightResponseAppendedIndices` 中按索引追踪。
   - 调用 `cancelResponse()` 时，`rollbackInFlightResponseItems()` 严格筛选 `indices >= syncedItemCount`（绝不触碰已提交前缀历史），原地移除未同步尾部项并回夹 `committedItemCount`，同时**完整保留 `lastServerResponseID` 与 `syncedItemCount`**。
   - 遥测发射 `responses.aborted_turn_rollback`（`rolled_back_items`、`rolled_back_images`、`retained_items`、`preserved_chain`）。
   - 由于 `lastServerResponseID` 与 `syncedItemCount` 原封不动且 `appendOnlyIntact` 保持 `true`，接替回合的 `buildRequestPayloadWithChain`（`lines 1474–1519`）依然只发送基于 `previous_response_id` 的严格增量——维持 Azure Prompt Cache 前缀严格单调，保住稳态（约 95%）KV Cache 复用率。

2. **有界语音碎片恢复（`UnactedVoiceFragmentBuffer`，`ActiveTurnBargeInGuard.swift:364–434`）**：
   - 维护至多 `defaultMaxFragments = 4` 条 `UnactedVoiceFragment(text:capturedAt:)`，滑动 TTL 为 `defaultMaxWindowSeconds = 10.0` 秒。
   - **子分支 A1 — 显式取消 / 停止（`"停"`、`"算了"`、`"取消"`、`"forget it"`、`"don't send"`）**：
     - `unactedVoiceBuffer.clearAndCount()` 清空所有待处理未执行碎片并发射 `voice.unacted_discarded`。
     - 由于 `interruptActiveTurnSilently(skipTrajectoryRecord: previousWasUnactedVoiceTurn)` 直接清空了中止回合的轨迹字段而非调用 `recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)`，像 `"记住以后默认用英文"` 紧接 `"算了"` 这种已撤回偏好**绝不会进入 `unconsolidatedTrajectories`**，从而保证 `MemoryConsolidator` 永不会将取消的偏好固化进 `memory.md` 或 `preferences.md`。
     - 取消语句本身也绝不记入 `UnactedVoiceFragmentBuffer`，因此 `"算了"` 之后的下一轮（例如 `"上"`）从完全干净的状态起步。
   - **子分支 A2 — 快速追补或自我纠偏（例如 `"慢一点"` → `"上右"` → `"下"`）**：
     - 通过 `unactedVoiceBuffer.record(fragment:at:now:)` 记录中止回合的原始语音（自动淘汰超过 `10.0 s` 的旧项并封顶 `4` 段）。
     - `composePrompt(latestVoice:now:)` 拼装两层结构化提示词并记录 `voice.unacted_coalesced`：
       ```text
       [Earlier unexecuted voice]: 慢一点 | 上右
       [Latest voice]: 下
       ```
     - 将早期碎片与 `[Latest voice]` 分层，既在递进组合（`"慢一点"` + `"上右"` + `"下"`）时保留完整约束，又在用户自我纠偏时明确最新一句的最高优先级。
     - 一旦后续回合实际落地任何外部 OS 动作（`DesktopSession.swift:1880–1882`）、应用 VFS 补丁（`DesktopSession.swift:1731`）、正常结束（`completeActiveTurn`）、切至文本输入或收到 `interrupt()`，`unactedVoiceBuffer` 即立刻清空。

### 5.2 分支 B — 被打断回合已执行部分外部动作

一旦前一回合至少执行了一条外部 OS 动作（`activeTurnExecutedExternalAction == true`，例如已触发 `press up`）或触碰了 VFS 记忆（`activeTurnAppliedAnyVFSPatch` / `pendingVFSPatchTasks`），再回放旧语音就会制造危险的现实错位：

1. **零旧语音重放**：`previousWasUnactedVoiceTurn` 为 `false`，立即执行 `unactedVoiceBuffer.clear()`，旧语音绝不拼入新回合。`"上"` 已执行 `press up` 后再打断说 `"左"`，绝不会再误按一次 `up`。
2. **动作后真实状态交接（`TurnState.interruptedActionsSummary`）**：
   - `handleInterruptedExternalActionsIfNeeded()`（`DesktopSession.swift:1321–1334`）作废任何陈旧的 `prewarmedFrame`（`invalidatePrewarmedFrames()`），并将最近至多 5 条精简动作描述（`activeTurnExternalActionDescriptions.suffix(5)`，如 `"press up"` 或 `"hotkey spotlight, text Notes"`）压缩为 `lastInterruptedActionSummary`。
   - `runUserTurn`（`DesktopSession.swift:1410–1455`）见到 `prewarmedFrame == nil`，立即强制抓取**动作后新鲜截图**（`captureLatestFrame(forceFresh: true)`），并将 `consumeInterruptedActionSummary()` 传入 `buildTier2TurnHeader(...)` → `SkydiveSystemPrompt.TurnState.interruptedActionsSummary`。
   - `SkydiveSystemPrompt.buildTurnHeader(_:)`（`SkydiveSystemPrompt.swift:379–381`）在 Tier-2 Header 中直接注入一行客观事实：
     ```text
     Interrupted prior turn executed: press up
     ```
   - 模型同时拿到“已在 macOS 上落地的精确动作”和“展示其真实视觉结果的新鲜截图”，从而基于客观真实状态无缝续行。
3. **忠实轨迹留存**：`skipTrajectoryRecord` 为 `false`，`recordActiveTurnTrajectoryIfNonEmpty(interrupted: true)` 保留这段部分执行轨迹，服务于遥测分析与重试纠偏模式学习。

---

## 6. 核心设计原则与技术分享要点

1. **把逻辑流取消与物理传输解耦。**
   中止一次 LLM 生成应当针对单个 `URLSessionDataTask` 发送 HTTP/2 `RST_STREAM`，绝不能摧毁底层 TCP + TLS 1.3 连接池。仅在显式 `disconnect()` 或真实套接字故障时才调用 `URLSession.invalidateAndCancel()`。
2. **在“语义 + 声学”边界把关打断，而非原始能量边沿。**
   用 `.speechStarted` 做*准备*（前台 App 快照、预截帧、套接字/KV 预热），而非*强杀*。把本地神经判停（Silero VAD + 阶梯 Smart-Turn + `0.015` RMS 底线）与活跃回合词法/声学守卫（`0.024` RMS + 轻声控制词直通 + 窄化 `"don't"` 动词分类）结合，既消灭误打断，又丝毫不损紧急急停的灵敏度。
3. **严格区分“无副作用回滚”与“部分执行态交接”。**
   未触碰操作系统前被打断的回合可安全逆转，适合有界语音碎片合并（`UnactedVoiceFragmentBuffer`）；一旦哪怕一条 `CGEvent` 或 VFS 补丁落地，绝不重放旧语音，而是作废预截帧、补拍新图，并通过 `TurnState.interruptedActionsSummary` 交接真实状态。
4. **跨中止保持 Prompt Cache 前缀单调性。**
   取消时仅回滚未同步的尾部索引（`>= syncedItemCount`），既剔除孤立未缓存截图，又不破坏 `lastServerResponseID` 与 `syncedItemCount`，即便在高频快节奏打断对话中也能稳住 Azure Prompt Cache 命中率。
5. **绝不让已取消的意图污染长期记忆。**
   当未执行语音回合被覆盖或显式取消（`"记住以后默认用英文"` → `"算了"`）时，必须绕过 `MemoryConsolidator` 轨迹记录，防止撤回的念头固化为持久化的 `memory.md` / `preferences.md` 规则。

---

## 附录：已核验实现与遥测速查（`03d81f1`）

| 模块路径 | 核心符号 | 已核验契约与常量 |
|---|---|---|
| `swift/Sources/CopilotSkydive/Audio/HybridVoiceActivityDetector.swift` | `HybridVoiceActivityDetector`、`SpeechUtteranceMetrics`、`Decision` | `sileroRMSPreGateThreshold = 0.004`、`sileroStartThreshold = 0.50`、`sileroStopThreshold = 0.35`、`neuralMinSpeechMs = 80`、`earlySmartTurnMinSilenceMs = 220`、`earlySmartTurnThreshold = 0.92`、`smartTurnProbeSilenceMs = 340`、`smartTurnThreshold = 0.50`、`smartTurnRecheckIntervalMs = 150`、`smartTurnMaxSilenceMs = 1200`、`minUtterancePeakRMS = 0.015`、`rejectedAsFarField` |
| `swift/Sources/CopilotSkydive/Audio/SileroVADDetector.swift` | `SileroVADCoreMLDetector`、`SpeechActivityDetector` | CoreML 帧级神经人声分类器 |
| `swift/Sources/CopilotSkydive/Audio/SmartTurnDetector.swift` | `SmartTurnCoreMLPredictor`、`AcousticTurnPredictor`、`TurnAudioRingBuffer` | CoreML Smart-Turn v3.2 语义句尾判停预测器 |
| `swift/Sources/CopilotSkydive/Audio/AzureTranscriptionClient.swift` | `AzureTranscriptionClient`、`AzureTranscriptionEvent`、`StreamingPartialTranscriptBuffer` | Voice Live v1 WebSocket（`azure-streaming-asr`），发射 `.speechStarted`、`.speechStopped`、`.completed(..., metrics:)` |
| `swift/Sources/CopilotSkydive/Config/EnvConfig.swift` | `EnvConfig` | `defaultVADMinUtterancePeakRMS = 0.015`、`defaultVADActiveTurnMinPeakRMS = 0.024`、`defaultSmartTurnEarlyMinSilenceMs = 220`、`defaultSmartTurnEarlyThreshold = 0.92` |
| `swift/Sources/CopilotSkydive/Skydive/ActiveTurnBargeInGuard.swift` | `ActiveTurnBargeInGuard`、`isExplicitCancelOrStopUtterance(_:)`、`UnactedVoiceFragmentBuffer` | 活跃回合 RMS（`0.024`）+ 幽灵底线（`0.015`）+ 轻声控制/方向直通 + `cancelNegatedActionVerbsEN` + 填充词 DP；缓冲 `defaultMaxFragments = 4`、`defaultMaxWindowSeconds = 10.0` |
| `swift/Sources/CopilotSkydive/Skydive/AdaptiveWaitController.swift` | `TurnEpochCoordinator`、`DesktopSession.bumpTurnEpoch()`、`sleepCheckingEpoch`、`performAdaptiveSleep`、`EarlyExitWaitDetector` | 软 `sleep`（`>= 500 ms`、`100 ms` 轮询）、严格 `sleep hard`、指令间稳态（`80 ms` / `30 ms`）与动作后稳态（`100 ms`）统一 `<5 ms` 纪元唤醒 |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopInput.swift` | `CommandExecutor.executeSleep(_:)`、`CommandExecutor.releaseAllHeldInputs()` | 封顶 `<= 60,000 ms` 的 sleep 派发；原子释放逆序：普通键 → 鼠标键 → 修饰键 |
| `swift/Sources/CopilotSkydive/Transport/ResponsesVoiceDirectTransport.swift` | `ResponsesVoiceDirectTransport`、`handleTranscriptionEvent(_:)` | 桥接音频/ASR 与视觉/动作平面；`.speechStarted` 预热 HTTP/2 套接字与 Tier-1 KV Cache 而不取消在途 SSE |
| `swift/Sources/CopilotSkydive/Transport/ResponsesClient.swift` | `ResponsesClient`、`ResponsesURLSessionStreamBridge`、`ResponsesConversationWindow`、`cancelResponse()`、`rollbackInFlightResponseItems()` | 持久化 `URLSession` 上 `URLSessionDataTask.cancel()` → HTTP/2 `RST_STREAM`；仅回滚尾部并保留 `lastServerResponseID` + `syncedItemCount` |
| `swift/Sources/CopilotSkydive/Skydive/DesktopSession.swift` | `SpeechOnsetSnapshot`、`externalOSActionCommands`、`submitPrompt`、`interruptActiveTurnSilently`、`handleInterruptedExternalActionsIfNeeded`、`interrupt`、`drainPendingCommands` | 编排阶段 1 起音预采集、阶段 2 纪元急刹、阶段 3 分支 A/B 恢复及 `MemoryConsolidator` 轨迹排除 |
| `swift/Sources/CopilotSkydive/Skydive/SkydiveSystemPrompt.swift` | `SkydiveSystemPrompt.TurnState`、`buildTurnHeader(_:)` | 从 `TurnState.interruptedActionsSummary` 渲染 `Interrupted prior turn executed: <summary>` |
| `swift/Sources/CopilotSkydive/Memory/MemoryConsolidator.swift` | `MemoryConsolidator`、`MemoryTrajectoryRecord`、`MemoryConsolidationTrigger` | 将未跳过轨迹蒸馏为持久化的 `memory.md` 与 `preferences.md` |

### 关键可观测性遥测事件

- `voice.barge_in_ignored` — `DesktopSession` 在 `ActiveTurnBargeInGuard` 拦截活跃回合转写时发射（`reason`、`text_preview`、`peak_rms`、`mean_rms`、`duration_ms`）。
- `voice.unacted_coalesced` — 分支 A 合并 `1...4` 段早期未执行语音碎片时发射（`fragment_count`）。
- `voice.unacted_discarded` — 显式取消/停止语句清空未执行语音碎片时发射（`reason: "explicit_cancel"`、`discarded_count`）。
- `responses.aborted_turn_rollback` — `ResponsesClient.rollbackInFlightResponseItems()` 执行尾部回滚时发射（`rolled_back_items`、`rolled_back_images`、`retained_items`、`preserved_chain`）。
- `sleep.executed` — 记录 `requested_mode`、`effective_mode`、`requested_ms`、`actual_ms`、`saved_ms`、`early_exited` 与 `exit_reason`（`completed` / `early_exit` / `cancelled`）。
