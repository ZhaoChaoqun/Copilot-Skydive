> 🌐 Language: [English](./skydive-architecture-topics-roadmap.en.md) | [简体中文](./skydive-architecture-topics-roadmap.md)

# Copilot Skydive 深度架构专题路线图（五方圆桌共识）

> **文档范围与事实基准**：本文沉淀五方异构工程圆桌（**GitHub Copilot + Claude Code + OpenAI Codex + Gemini CLI + Grok CLI**）对 Copilot Skydive 最具长期工程价值的深度架构专题盘点与优先级排序。目标不是罗列功能清单，而是系统规划一批能讲透 **「怎么实现（How） + 为什么必须这么做（Why） + 反例边界在哪（When Not）」** 的硬核技术文档。
>
> - **源码复核基准（2026-12-24）**：`ZhaoChaoqun/Copilot-Skydive` `origin/main`（`0eb52fc`，`swift/Sources/CopilotSkydive/` 共 76 个核心 Swift 文件，另含 `CopilotSkydiveEval/` 5 个与 `CopilotSkydiveApp/` 1 个，共 82 个源码文件及 53 个测试文件）。
> - **路径约定**：下文 Swift 核心库路径默认相对 `swift/Sources/CopilotSkydive/`；评估工具链与测试路径均写出仓库相对完整路径，并已全部核验真实存在。
> - **配套首篇落地**：五方全票推举的 **Top #1 专题** 已在本 PR 同期成文：[`docs/why-command-dsl-over-function-calling.md`](./why-command-dsl-over-function-calling.md)。

---

## 一、已有文档版图与去重边界（避免重复造轮子）

在规划新专题之前，五方首先对 `origin/main` 已合入文档及同期在建系列文档完成逐篇边界划定，确保本路线图与既有内容 **零重叠、强互补**：

| 序号 | 已有 / 在建文档 | 当前状态 | 已完整覆盖的核心问题（后续专题不再复述） |
|---|---|---|---|
| **A1** | [`docs/dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) | ✅ 已合入 `main` | 33→31 原语完整分类表、与原版 Skydive 1:1 复刻映射、为什么淘汰 `drag` 与 `wait` |
| **A2** | [`docs/streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md) | ✅ 已合入 `main` | L0–L3 四层流式解析器实现（`ResponsesSSEParser`、`ReplyStreamParser`、FIFO 执行器、亚行预览、`TurnEpochCoordinator`） |
| **A3** | [`docs/barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) | ✅ 已合入 `main` | 语音抢话三阶段机制、HTTP/2 `RST_STREAM` 取消、`<5 ms` 纪元刹车与分支上下文回滚 |
| **A4** | [`docs/multi-agent-roundtable-ai-best-practices.md`](./multi-agent-roundtable-ai-best-practices.md) | ✅ 已合入 `main` | 五方圆桌方法论、平行竞写（Parallel Bake-Off）、对抗审查与 `it2` 底座实践 |
| **A5** | [`docs/cascaded-asr-llm-vs-voice-live-architecture.md`](./cascaded-asr-llm-vs-voice-live-architecture.md) | ✅ 已合入 `main`（PR #67） | 客户端自研 Cascaded（Voice Live 独立转录 + 直连 Responses API）vs 一体化 Voice Live 控制面归属与三阶段演进路线 |
| **B1** | 单流多路复用与四端视觉呈现（Event Stream Multiplexing & 4-Surface Projection） | 🚧 系列并行专题 | 单条事件流到 Narration Capsule、`ink text1`、Vector/Platter、Canvas 四端 UI 投影的分流拓扑 |

---

## 二、五方圆桌共识优先级总览（P0 / P1 / P2）

五方独立盘点全仓 76 个核心 Swift 模块与真机遥测后，收敛为 **11 篇零重复的硬核架构专题**（`4 P0 + 4 P1 + 3 P2`）。它们按四条主轴组织：**协议与成本（P0-1/2）→ 感知与操控闭环（P0-3/4, P1-5）→ 验证与记忆（P1-6/7）→ 渲染与 macOS 底层物理学（P1-8, P2-9/10/11）**。

```mermaid
flowchart TB
    subgraph P0["P0 · 架构决策与核心瓶颈（最具传播力与决定性取舍）"]
        T1["P0-1 ✅ 本 PR 已落地<br/>Command DSL vs Function Calling"]
        T2["P0-2<br/>TPM 经济学 · Prompt Cache · 429 护链"]
        T3["P0-3<br/>视觉坐标统一 · 多屏围栏 · HID 校准"]
        T4["P0-4<br/>亚秒级 TTFT · CoreML 判停 · 投机推理"]
    end

    subgraph P1["P1 · 闭环安全、验证、记忆与原生图形引擎"]
        T5["P1-5<br/>开环批处理安全 · 自适应等待 · 人类抢权"]
        T6["P1-6<br/>桌面终态验证 · 独立 Eval · QA 闭环"]
        T7["P1-7<br/>零破坏缓存 VFS 记忆闭环与无图蒸馏"]
        T8["P1-8<br/>6 瓣 Metal Blossom 与严格 0-FPS 纪律"]
    end

    subgraph P2["P2 · macOS 系统工程物理学与逃生舱"]
        T9["P2-9<br/>ScreenCaptureKit 15fps 物理与热帧去重"]
        T10["P2-10<br/>原生悬浮窗黑科技与 6 阶段 Ink 物理动效"]
        T11["P2-11<br/>AX Tree 低 Token 增量压缩与 inspect 权衡"]
    end

    T1 --> T2
    T1 --> T5
    T3 --> T5
    T4 --> T2
    T5 --> T6
    T2 --> T7
    T9 --> T3
    T9 --> T5
    T10 --> T8
    T11 --> T3
```

---

## 三、五方模型家族投票矩阵

下表如实记录五方（**GitHub Copilot、Claude Code、OpenAI Codex、Gemini CLI、Grok CLI**）在独立评审中的优先级落位与合流映射（`—` 表示该方未单独拆篇或已并入邻近专题）：

| 编号 | 共识专题 | 目标文件名 | Copilot | Claude | Codex | Gemini | Grok | 共识强度 | 当前状态 |
|---|---|---|---|---|---|---|---|---|---|
| **P0-1** | **Command DSL vs Function Calling** | [`why-command-dsl-over-function-calling.md`](./why-command-dsl-over-function-calling.md) | **P0 #1** | **P0 #1** | **P0 #1** | **P0 #1** | **P0 #1** | **5/5 全票 #1** | ✅ **本 PR 落地** |
| **P0-2** | **TPM 经济学、Prompt Cache 与 429 护链** | `tpm-economics-prompt-cache-and-rate-limit-architecture.md` | **P0 #2** | **P0 #3** | **P0 #3** | **P0 #2** | **P0 #3** | **5/5 全票 P0** | 📋 待撰写 |
| **P0-3** | **视觉坐标统一、多屏围栏与 HID 校准** | `visual-coordinates-multidisplay-and-hid-calibration.md` | **P0 #3** | **P0 #4** | **P0 #2** | **P0 #4** | P1 #5 | **5/5（4×P0）** | 📋 待撰写 |
| **P0-4** | **亚秒级 TTFT：端云判停 + KV Warmup + 隔离投机** | `sub-second-ttft-endpointing-and-speculative-asr.md` | **P0 #4** | **P0 #2** | 并入 A5 | **P0 #3** | **P0 #4** | **4/5 P0** | 📋 待撰写 |
| **P1-5** | **开环批处理安全、自适应等待与人类接管边界** | `open-loop-batch-safety-and-adaptive-pacing.md` | P1 #5 | P1 #6/#8 | P1 #5 / P2 #9 | P1 #7/#8 | **P0 #2** / P1 #7 / P2 #10 | **5/5 全员覆盖** | 📋 待撰写 |
| **P1-6** | **桌面终态验证、独立 Eval 与遥测驱动 QA 闭环** | `ground-truth-eval-and-autonomous-qa-loop.md` | P1 #6 | — | **P0 #4 力荐** | P2 #10 | — | **3/5（含 1×P0）** | 📋 待撰写 |
| **P1-7** | **零破坏缓存的跨会话 VFS 记忆与异步无图蒸馏** | `cache-preserving-vfs-memory-closed-loop.md` | P1 #7 | P2 #9 | P1 #8 | P2 #9 | P1 #6 | **5/5 全员覆盖** | 📋 待撰写 |
| **P1-8** | **6 瓣 Metal Blossom 光学引擎与 0-FPS 休眠纪律** | `blossom-metal-optics-and-zero-fps-discipline.md` | P1 #8 | P1 #5 | P2 #10 | P1 #5 | — | **4/5 覆盖** | 📋 待撰写 |
| **P2-9** | **ScreenCaptureKit 15fps 物理、热帧缓存与静帧去重** | `screencapturekit-hot-frame-and-capture-physics.md` | P2 #9 | 并入 P1-5 | P1 #6 | 并入 P1-5 | P1 #8 | **3/5 独立立题** | 📋 待撰写 |
| **P2-10** | **macOS 原生浮层工程与 6 阶段 `ink text1` 动效** | `macos-overlay-windowing-and-zero-tts-choreography.md` | P2 #10 | P1 #7 / P2 #10 | — | P1 #6 | — | **3/5 覆盖** | 📋 待撰写 |
| **P2-11** | **AX Tree 低 Token 增量压缩与 `inspect` 逃生舱** | `accessibility-tree-semantic-compression.md` | P2 #11 | — | P1 #7 | 并入 P0-3 | P2 #9 | **3/5 覆盖** | 📋 待撰写 |

> **合流说明**：为避免碎片化写作，五方同意将若干紧耦合主题收口到单一专题——例如将「高速连按节奏、`sleep soft/hard` 运动稳定器、`RapidPressBurstWatchdog`、`PhysicalInputMonitor`、`SecureInputFocus`、`confirm` 审阅门控与 `release`-first 键鼠语义」合并为 **P1-5**；将 Grok 提到的语音 WebSocket 60s `.dormant` 生命周期与 `VoiceCueSoundPlayer` 并入 **P0-4**。

---

## 四、各专题深度规格（怎么实现 + 为什么必须这么做 + 源码索引）

### P0 级：最具架构传播价值与决定性工程取舍

#### P0-1 · 为什么 Computer-Use Agent 采用 Command DSL 而非 Function Calling？
- **落盘文件**：[`docs/why-command-dsl-over-function-calling.md`](./why-command-dsl-over-function-calling.md)（✅ **本 PR 已完成**）
- **核心命题（How + Why）**：即使 Function Calling 也支持流式参数、批量调用与 Prompt Cache，为什么桌面高频连续操控内环仍坚持裸文本行协议？从多步延迟与流水线重叠（真机 T13 40 键 28/40 提前执行）、输入/输出/TPM 三账本分离、亚行语义级提交、`call_id` 强配对死锁 vs 无锁 Tier-3 自愈、SFT/RL 亲和度与诚实反例（何时 MCP / Function Calling 严格更优）六维定量论证。
- **核心源码模块**：`DesktopControl/DesktopCommandSyntax.swift`、`Skydive/SkydiveSystemPrompt.swift`、`Skydive/DesktopSession.swift`、`Transport/ResponsesClient.swift`、`Config/TelemetryLogger.swift`。

#### P0-2 · 长时视觉桌面 Agent 的 TPM 经济学、Prompt Cache 工程与 429 护链
- **建议文件**：`docs/tpm-economics-prompt-cache-and-rate-limit-architecture.md`
- **核心命题（How + Why）**：
  - **为什么单用户也能轻松打穿 50K TPM？** 推导多图历史上下文的 $O(N^2)$ 三角累积模型，揭示 Azure 上 **`cached_tokens` 依然 100% 计入 TPM 限流配额** 的生产真相（高缓存命中省钱省 TTFT，但救不了 429），以及缺失 `max_output_tokens` 时服务端默认输出预占对 TPM 的隐形放大。
  - **怎么实现**：`store: true` + `previous_response_id` 增量续链、`prompt_cache_key` 锚定、锁死 `reasoning.effort = .none`（防中途切换击穿 KV Cache）、`12→4` 批内截图水线 + 回合结束 `>=6→2` 尾批瘦身、`SleepScreenSnapshot` 静帧去重（`[Screen unchanged after sleep]`）、`prePrunePrefix` 事务式 429 护链回滚（失败输入回滚但不摧毁健康前缀），以及 `ResponsesRateLimitGate` 35–120s 全局冷却门控（同步暂停投机、KV 预热与后台记忆蒸馏）。
- **核心源码模块**：`Transport/ResponsesClient.swift`、`Transport/ResponsesRateLimitGate.swift`、`Skydive/SessionCaptureCoordinator.swift`、`Memory/MemoryConsolidator.swift`、`swift/Tests/CopilotSkydiveTests/TPMHardeningAndRateLimitTests.swift`。

#### P0-3 · 看见的屏幕还是现在的屏幕吗？视觉坐标统一、多屏围栏与物理级 HID 校准
- **建议文件**：`docs/visual-coordinates-multidisplay-and-hid-calibration.md`
- **核心命题（How + Why）**：
  - **为什么模型决策时的屏幕可能已经不是现在的屏幕？** 推理耗时 1.5–2.5s 期间用户可能切屏或插拔显示器；若鼠标、标注、AX 树与副屏使用多套坐标系，Retina 非 1.0 `ptScale` 和副屏原点偏移会造成系统性点偏甚至误点错误显示器。
  - **怎么实现**：`1056px` 默认视觉宽度与 100% 统一图片像素网格（`CoordinateResolver`）；多屏底部缩略图条（`MultiDisplayComposition`）与 `DisplayFrameFence` 的 **Peek / Commit** 代际围栏（在拿到新显示器真帧前拒绝跨屏坐标动作）；`SessionCaptureCoordinator.finalizeCapturedFrame` 四步原子帧定稿顺序（保留未拼接的干净 `backdropCGImage`，最后再写 `activeCapturedDisplayID`）；红十字准星闭环校准（`PointerMarkerAnnotator`）；`600pt` 对数指针速度曲线 + 线性匀速拖拽（`DesktopAction.swift`）；34 个实时读取系统偏好的 `SymbolicHotKeys`。
- **核心源码模块**：`Capture/CoordinateResolver.swift`、`Capture/MultiDisplayComposition.swift`、`Capture/PointerMarkerAnnotator.swift`、`Skydive/MultiDisplayCoordinator.swift`、`Skydive/SessionCaptureCoordinator.swift`、`DesktopControl/DesktopAction.swift`、`DesktopControl/SymbolicHotKeys.swift`。

#### P0-4 · 亚秒级 TTFT 端云延迟工程：本地 CoreML 判停、KV Warmup 与隔离式 Partial ASR 投机推理
- **建议文件**：`docs/sub-second-ttft-endpointing-and-speculative-asr.md`
- **核心命题（How + Why）**：
  - **为什么纯云端静音等待做不到 240ms 级自然断句？** 端到端延迟的首个 200–500ms 消耗在用户说完到系统敢提交请求的判停窗口，以及冷启 KV Prefill。
  - **怎么实现**：本地 CoreML `SileroVADDetector` + 220ms 阶梯语义判停 `SmartTurnDetector` v3.2（`HybridVoiceActivityDetector` 融合真实麦克风底噪建模）；`AzureTranscriptionClient` 60s 空闲 `.dormant` 休眠保活与 `VoiceCueSoundPlayer` 零丢帧提示音；`store: false` + `max_output_tokens: 16` + 零截图的轻量 **KV Cache Warmup**；以及**零上下文污染的隔离式 Partial ASR 投机预推理**（只读快照分叉 + Final 文本一致性门禁 + 2 次失配触发 35s 暂停的 `SpeculativeCircuitBreaker` + `>=8` 张留存图时自动跳过投机）。
- **核心源码模块**：`Audio/HybridVoiceActivityDetector.swift`、`Audio/SileroVADDetector.swift`、`Audio/SmartTurnDetector.swift`、`Audio/AzureTranscriptionClient.swift`、`Audio/VoiceCueSoundPlayer.swift`、`Transport/ResponsesClient.swift`、`Skydive/DesktopSession.swift`、`Config/EnvConfig.swift`。

---

### P1 级：闭环安全、终态验证、长期记忆与原生 GPU 渲染

#### P1-5 · 开环高速批处理为何不会盲跑：物理安全护栏、自适应运动稳定器与人类抢权边界
- **建议文件**：`docs/open-loop-batch-safety-and-adaptive-pacing.md`
- **核心命题（How + Why）**：
  - **为什么敢让模型一轮连发 40 条按键，又不怕把失控连击打进错窗口或密码框？** 安全边界绝不能依赖 Prompt 自觉，必须下沉到客户端执行期的物理否决权。
  - **怎么实现**：
    1. **高速节奏与运动稳定**：无修饰连按 `~25ms/key`（`10ms` down + `15ms` up，`DesktopInput.swift`）；`AdaptiveWaitController` 区分 `sleep <ms>`（`>=500ms` 启用 `EarlyExitWaitDetector`，以 live `SCStream` `32×20` 灰度 MAD + `maxBlockMAD` + 前台 PID 跃迁提前唤醒）与 `sleep <ms> hard` 严格硬等待；
    2. **批内急停与窗口锁**：`RapidPressBurstWatchdog` 在前台 App PID 变更或连续视觉无操作时秒停剩余队列；`SessionCaptureCoordinator` 的 macOS 27.3 `com.apple.campo` / `com.apple.Spotlight` 居中窗口焦点锁（`<=350ms` 核验）；
    3. **物理输入语义与人机共驾**：严格 `release`-first 防卡键守卫 + UTF-16 代理对/分块 Unicode 注入 + `PeriodSubstitutionGuard`（`DesktopText.swift`）；`PhysicalInputMonitor` 键鼠冲突即刻让权 + 400ms 双击 `Esc` 急停；`SecureInputFocus` 密码框硬阻断；`ActionGate` 纯几何多屏 Dock 禁区；以及 31 条原语中唯一的人在回路门禁 `confirm MS X,Y`。
- **核心源码模块**：`Skydive/AdaptiveWaitController.swift`、`Skydive/RapidPressBurstWatchdog.swift`、`Skydive/SessionCaptureCoordinator.swift`、`Skydive/PhysicalInputMonitor.swift`、`Skydive/SecureInputFocus.swift`、`Skydive/SkydiveActions.swift`、`Skydive/SkydiveAppSession.swift`、`DesktopControl/DesktopInput.swift`、`DesktopControl/DesktopText.swift`、`DesktopControl/ClickPacing.swift`。

#### P1-6 · 如何证明 Agent 真的做对了？从工具成功到桌面终态验证与遥测驱动 QA 闭环
- **建议文件**：`docs/ground-truth-eval-and-autonomous-qa-loop.md`
- **核心命题（How + Why）**：
  - **为什么「命令返回 `ok: true`」≠「模型宣称完成」≠「真实桌面世界达成目标」？**（如 PR #66 中模型打开空画布即自认完成，或消息发送点击了旧聊天记录）。
  - **怎么实现**：拆解仓内独立进程内评估套件 `CopilotSkydiveEval`（`EvalRunner`、`EvalGrader`、`EvalJudge`、`evals/core_cases.json`、`scripts/run_eval.sh`，自动隔离临时 VFS 并支持 `--dry-run` / `--judge`）、`TelemetryLogger` 结构化 `events.jsonl` 证据链，以及配合外部伴生真机观测工具链（原生音视频同步录屏 + 确定性 Audio Fixture 事件回放）构建零人工阻塞回归闭环的工程原则。
- **核心源码模块**：`swift/Sources/CopilotSkydiveEval/EvalRunner.swift`、`swift/Sources/CopilotSkydiveEval/EvalGrader.swift`、`swift/Sources/CopilotSkydiveEval/EvalJudge.swift`、`swift/Sources/CopilotSkydiveEval/EvalModels.swift`、`evals/core_cases.json`、`scripts/run_eval.sh`、`Config/TelemetryLogger.swift`。

#### P1-7 · 零破坏 Prompt Cache 的跨会话 VFS 记忆闭环：冻结快照、原子补丁与乐观锁无图蒸馏
- **建议文件**：`docs/cache-preserving-vfs-memory-closed-loop.md`
- **核心命题（How + Why）**：
  - **为什么放弃向量数据库，且绝不能在会话中途改写 Tier-1 System Prompt 里的用户记忆？** 改写 Tier-1 会立刻击穿整个会话的 Prompt Cache 前缀；而后台异步写入如果缺少并发版本控制，会把用户刚清空或在线刚更新的偏好「复活覆盖」。
  - **怎么实现**：人类可读的 Markdown VFS（`memory.md`、`preferences.md`、`notes.md`、`taskN/notes.md`）；启动时将 `<user_memory>` 非信任只读快照冻结在 Tier-1，会话中变更走 `*** Begin Patch` 旁路原子写入（`ApplyPatchProcessor`）并以 Tier-2 `[Memory updated]` 增量通知覆盖；后台 `MemoryConsolidator` 严格在热路径外以 `store: false`、`reasoning.effort = none`、`max_output_tokens = 300`、**零截图** 异步蒸馏，读取快照片刻版本号并通过 `mutationGeneration` 乐观并发校验拒绝陈旧写入，且服从 `ResponsesRateLimitGate` 429 冷却避让。
- **核心源码模块**：`Memory/VFSMemoryStore.swift`、`Memory/ApplyPatchProcessor.swift`、`Memory/MemoryConsolidator.swift`、`Skydive/SkydiveSystemPrompt.swift`、`swift/Tests/CopilotSkydiveTests/MemoryClosedLoopTests.swift`。

#### P1-8 · 6 瓣 Metal Blossom 实时光学引擎：连续形变、21-tap 飞行动态模糊与严格 0-FPS 功耗纪律
- **建议文件**：`docs/blossom-metal-optics-and-zero-fps-discipline.md`
- **核心命题（How + Why）**：
  - **常驻菜单栏/桌面 AI 助手如何在 120Hz 液态光学质感与静默 0% GPU 功耗之间兼得？** 持续空转渲染会把用户笔记本续航拖垮，而顶层 `AppState` 高频 `@Published` 更新会触发灾难性 SwiftUI 整树重绘。
  - **怎么实现**：洁净室 Metal 着色器（折射率 `1.47`、`bloom` 胶囊↔6 瓣无折角参数化几何、丝绸染流与焦散）、`BlossomFlexState` 弹性玻璃肩部弯曲、`ComposerFlightController` 21-tap GPU 飞行动态模糊、`BlossomAcousticEngine` 声学包络映射、按状态分级调度的弱代理 `CADisplayLink`（`.interactive` / `.active` / `.tail` / `.paused`），以及 `AudioMeterModel` 叶子级可观测模型隔离与噪声死区，把空闲态压至严格 **0 FPS**。
- **核心源码模块**：`UI/BlossomMetalSurface.swift`、`UI/BlossomAcousticEngine.swift`、`UI/ComposerFlightController.swift`、`UI/ComposerPanel.swift`、`UI/GrowingComposerEditor.swift`、`UI/AudioMeterModel.swift`、`UI/BlossomStatusPillModel.swift`。

---

### P2 级：macOS 系统工程物理学与结构化逃生舱

#### P2-9 · macOS ScreenCaptureKit 采集物理学：15 fps 损伤驱动、`.idle` 心跳保活、热帧缓存与静帧去重
- **建议文件**：`docs/screencapturekit-hot-frame-and-capture-physics.md`
- **核心命题（How + Why）**：
  - **为什么静止桌面会导致把健康采集流误判为假死？** `SCStream` 是损伤驱动（damage-driven）的 ~15 fps 流（`66.7ms` 标称、`83.3ms` 5-vsync 抖动），屏幕静止时只投递 `imageBuffer == nil` 的 `.idle` 回调；若不在 `.idle` 上刷新活性心跳，多秒 LLM TTFT 就会触发灾难性重建。
  - **怎么实现**：持续热帧缓冲、`.idle` 心跳刷新（`recordIdleHeartbeat`）、帧序号（`sequence`）单调递增防复用陈旧缩略图、`SCContentFilter` 自身进程 PID 排除与缓存、显示器/分辨率变化重建、ROI 原生裁切，以及 `SleepScreenSnapshot` 静帧去重省 Token。
- **核心源码模块**：`Capture/ScreenCapture.swift`、`Skydive/SessionCaptureCoordinator.swift`、`Capture/MultiDisplayComposition.swift`。

#### P2-10 · macOS 原生桌面浮层工程与 Zero-TTS 视觉动效编排
- **建议文件**：`docs/macos-overlay-windowing-and-zero-tts-choreography.md`
- **核心命题（How + Why）**：
  - **不发声（Zero-TTS）如何给用户极强的状态确定感，同时保证所有透明浮层绝不抢焦点、绝不污染截屏、绝不干扰 XCTest？**
  - **怎么实现**：非输入 `NSPanel` 铁律（`.nonactivatingPanel`、`ignoresMouseEvents == true`、`canBecomeKey/Main == false`、`applyOverlaySharingType`）；`.stationary` 免疫 Show Desktop / Exposé；按外部前台 App PID 显隐的 `windowAtAttachment`；零边距圆形 `hitTest` 关闭钮（`InkCloseHoverController`）；`DesktopOverlayProjector` 单向投影根治「已关闭标注在切屏后复活」；Rec.709 背景亮度自适应对比度；`InkTextPillAnimation` 基于余弦定理的 G1 连续凹面液态 metaball 6 阶段分离（265ms 入场与 SSE 重叠 + 67ms 左到右擦除退场）；以及 XCTest 壁纸层之下（`kCGDesktopWindowLevel - 1`）零像素干扰隔离（PR #65）。
- **核心源码模块**：`UI/DesktopCanvasPanel.swift`、`UI/GlassPrimitives.swift`、`UI/InkCloseHoverController.swift`、`UI/NarrationCapsulePanel.swift`、`DesktopControl/InkTextPillAnimation.swift`、`DesktopControl/InkTracking.swift`、`DesktopControl/DesktopDrawingOverlay.swift`、`Skydive/DesktopOverlayProjector.swift`、`swift/Tests/CopilotSkydiveTests/ArchitectureContractTests.swift`。

#### P2-11 · macOS Accessibility Tree 低 Token 增量压缩与 `inspect` 逃生舱
- **建议文件**：`docs/accessibility-tree-semantic-compression.md`
- **核心命题（How + Why）**：
  - **为什么桌面 Agent 不能每轮都把整棵 AX Tree 塞进上下文，却又不能完全放弃 AX？** 游戏、Canvas 和部分 Electron 应用像素清晰但 AX 稀疏，而密集表单/小字按钮恰恰相反；全树每轮序列化会迅速爆掉 Token 预算。
  - **怎么实现**：默认纯视觉运行，仅当像素有歧义时由模型显式发出无参 `inspect` 拉取增量语义树；有预算 DFS 遍历、无意义容器折叠、独立焦点提取、同 PID 增量文本差分，以及诚实剖析集合差分丢失兄弟节点顺序信息的工程代价。
- **核心源码模块**：`AccessibilitySupport/UIElementTreeTransaction.swift`、`AccessibilitySupport/AccessibilityTreePresentation.swift`、`DesktopControl/DesktopCommandSyntax.swift`、`swift/Tests/CopilotSkydiveTests/AccessibilitySupportTests.swift`。

---

## 五、推荐写作与发布节奏

1. **Wave 1（协议与经济模型主线 — 已启动）**：**P0-1**（本 PR 已完成）→ **P0-2**（TPM 经济学与 429 护链）→ **P0-3**（多屏坐标与物理围栏）→ **P0-4**（亚秒级 TTFT 与隔离投机）。这 4 篇加上已合入的 A1–A5，构成 Copilot Skydive 对外技术分享的完整核心骨架。
2. **Wave 2（闭环正确性与工程纵深）**：**P1-5**（开环批处理安全）→ **P1-6**（终态验证与 Eval 闭环）→ **P1-7**（零破坏缓存 VFS 记忆）→ **P1-8**（Metal Blossom 0-FPS 引擎）。
3. **Wave 3（macOS 系统物理学沉淀）**：**P2-9**（ScreenCaptureKit 物理）→ **P2-10**（浮层与 Ink 动效）→ **P2-11**（AX 增量压缩）。

> **共同写作纪律**：每篇专题均须遵循本次五方圆桌确立的四条硬标准——**（1）所有路径与符号逐行核对 `origin/main`；（2）引用遥测数字必须可复算并注明口径；（3）明确写出方案反例与失效边界；（4）严禁将未做双臂对照的猜测写成既定实测结论。**
