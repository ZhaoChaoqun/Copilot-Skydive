> 🌐 Language: [English](./multi-agent-roundtable-ai-best-practices.en.md) | [简体中文](./multi-agent-roundtable-ai-best-practices.md)

# 多 Agent 圆桌与平行竞写工程最佳实践（Multi-Agent Roundtable & Parallel Bake-Off）

> **文档范围与事实基准**：本文沉淀 Copilot Skydive 团队在真实高强度迭代中打磨出的 **多模型家族 AI 工程协作体系**——涵盖核心方法论、6 个带完整 PR/Commit 证据的实战战例、`bash + it2 CLI + 本地 JSONL/SQLite` 零抢焦点底座选型、算力充足时代的「隔离竞写（Parallel Bake-Off）+ 单写多审」双轨范式，以及四大标准化 Playbook 与反模式红线。
>
> 文中所有 PR 编号、Commit SHA、Swift 文件路径与行号、测试数及工具实现均已基于 `ZhaoChaoqun/Copilot-Skydive` `origin/main`（`96b36a6`）以及全局技能 `~/.copilot/skills/multi-agent-roundtable/SKILL.md`、`scripts/roundtable_helper.py` 逐项核实。
>
> 同系列深度架构文档：[`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) · [`cascaded-asr-llm-vs-voice-live-architecture.md`](./cascaded-asr-llm-vs-voice-live-architecture.md) · [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) · [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md)

---

## 一句话看懂：为什么单 Agent 有天花板，而「多模型家族圆桌」能带来数量级跃迁

> **让同一个模型家族自己写代码、再自己做 Code Review，本质上是在同一个「推理盆地（Reasoning Basin）」里自我证实；把 GitHub Copilot、Claude Code、OpenAI Codex、Gemini CLI、Grok CLI 组织成对抗式工程团队，才能真正打破结构性盲区——在代码合入 `main` 之前，把上线后几乎不可能复现的并发、协议与缓存暗雷精准拆掉。**

### 单 Agent 自审的三大结构性盲区

1. **同源先验与盲区共振**：同一模型在生成阶段跳过的边界条件（例如跨异步流的乱序到达、语言级 Protocol Witness 派发语义、或隐藏的缓存断链成本），在自审阶段往往会沿用同一条心智捷径「自洽放过」。
2. **首版抽象的路径依赖**：单个 Agent 如果在第一轮就选了偏重的抽象（例如用 `ignoringSupersededResponseEvents` 状态位 + `Task.yield()` 屏障去堵并发洞），后续修补大概率沿着错误地基继续叠补丁，而不是推倒重来换一个更干净的模型。
3. **跨模态与跨仓视野受限**：不同 CLI 工具链在长上下文架构推演、视频抽帧/多模态取证、跨仓库协议逐字对账、底层语言特性审计和横向方案发散上，呈现出显著的**非对称强项**。

### 五方异构协作拓扑

| 角色 | 工具 / 模型家族 | 在实战中展现的突出强项 | 典型分工 |
|---|---|---|---|
| **Host / Moderator & Builder** | **GitHub Copilot**（主协调会话 + 隔离 `worktree` 编码子会话） | 全局架构串联、**1 秒强事实核验**（核对 `origin/main`、遥测、CI）、隔离 `worktree` 落地、多方分歧综合裁决与设计减法 | 主持圆桌、准备共享事实包、拆穿幻觉、派发收敛修复、把关最终合入 |
| **状态机与生命周期捕手** | **Claude Code** | 长上下文状态机推演、异步取消/重入路径 P0 阻断挖掘、代码结构洁癖 | Round-1 独立审查、Parallel Bake-Off 竞写选手、架构权衡辩手 |
| **冷酷实证与底层拆雷专家** | **OpenAI Codex** | 跨仓库协议源码对账、Token/缓存定量算账、视频抽帧取证、Swift 底层派发语义与 **30 秒高密度增量终检** | Round-1/2/3 对抗复核、批量录屏审计、跨模态取证、竞写选手 |
| **广域发散与替代视角** | **Gemini CLI** | 大窗口横向扫描、备选交互/架构思路发散（需配主持方强事实核验防陈旧工作区幻觉） | 四方设计圆桌、开放式探索、Bake-Off 备选架构选手 |
| **独立校验备份** | **Grok CLI**（`grok-build`） | 额外异构视角与只读 `plan` 审计备份（严格遵循**诚实归因**：超时即如实记未参会） | 多方圆桌补充视角、独立对照评审 |

### 本周实战量化战果（`ZhaoChaoqun/Copilot-Skydive` · PR #44 – #55）

过去一周，团队在 Copilot Skydive 仓库全面启用该体系，连续高频交付 **PR #44 – #55**（含 8 个硬核功能/性能 PR 与 3 篇体系化架构文档 PR），在极快节奏下保持 **0 警告、0 测试失败、0 线上回退**：

```text
测试规模与质量基线（全程 swift build / swift test -Xswiftc -warnings-as-errors）：
PR #44前 (~420) ─▶ PR #44 (425) ─▶ PR #45 (427) ─▶ PR #47 (445) ─▶ PR #50 (456) ─▶ PR #51 (473) ─▶ PR #53 初稿 (497) ─▶ PR #53 三轮复核终稿 (506 / 506)
                                                                                                                           ▲
                                                                                                      单 PR 合入前拦截 1 P0 + 9 P1 + 1 颗 Swift 派发暗雷
```

| PR 编号 | Merge Commit | 主题与交付内容 | 多 Agent 圆桌 / 评审核心贡献 |
|---|---|---|---|
| **#44** | `cd8f970` | 多点 `ink pen` 截断、Canvas 圆角毛刺与 Composer 116pt 裁切修复 | 跨 Agent 验证 `ptScale = 2.0` 回归基线（425 测试全绿） |
| **#45** | `be2571f` | 跨会话 Memory 读写闭环、异步整理器与 Memory 管理页 | 守住 Tier-1 冻结快照不破坏 Prompt Cache 与 inline patch 纪元安全（427 测试） |
| **#47** | `aa3810e` | 未执行语音合并、`sleep [hard]`（32→31 裁掉 `wait`）、**macOS 27.3 Spotlight** 与 `ink pen up` | **30 份真机录屏批量审计**直接揪出 `com.apple.campo`，每次打开 App 省 ~2.5s（445 测试） |
| **#48** | `cd0113d` | 220ms 阶梯 Smart-Turn 探测与 Partial ASR 影子遥测（TTFT-1） | 严格文件隔离并行落地，0 冲突合入（447 测试） |
| **#49** | `ec5c24b` | 1-token 隔离式 Tier-1 KV Cache 预热（冷启动首轮 TTFT 优化） | 保障与正式会话零状态串扰、6 路离线契约单测护航 |
| **#50** | `19cb024` | `ink text1` 与旁白亚行流式渲染 + 200ms 实时转写 HUD（TTFT-3） | 评审顺带挖出 3 个传输/会话卫生隐患，直接喂给 PR #53 一并根治（456 测试） |
| **#51** | `03d81f1` | 解析 Voice Live `intermediate` 字段 + `confirmed+provisional` 双缓冲 | **跨仓协议源码对账**发现漏解析 `json["intermediate"]`（473 测试） |
| **#52 / #54 / #55** | `c097ef9` / `fc61d6a` / `853f19c` | Barge-In & SSE 取消、33→31 DSL 演进、Streaming Command Interpreter 架构文档 | 逐行核对 `main` 符号、常量与控制流，沉淀可讲可查的工程知识库 |
| **#53** | `96b36a6` | 隔离式 Partial ASR 投机推理 + Final 验证门控（TTFT-4） | **三轮对抗复核封神战例**：`35f12af` → `b08116a` → `4ce9ceb` → `dd37bc3`（**506 / 506**） |

---

## 1. 六大真实战例（铁证如山，全部可追溯至真实 PR 与 Commit）

### 战例 1（头牌明星案例）：PR #53 TTFT-4 三轮对抗式复核 — 互补捕杀与 30 秒拆雷

**任务背景**：PR #53（Squash Merge `96b36a6`）实现 **TTFT-4 隔离式 Partial ASR 投机推理与 Final 验证门控**，在用户说话末尾停顿 ≥160ms、部分转写稳定时提前发起隔离的 HTTP/2 投机推理，等权威 Final 转写到达后通过门控决定「零重复提交直接晋升（HIT）」或「`RST_STREAM` 丢弃回退（MISS）」。横跨 `AzureTranscriptionClient.swift`、`TerraVoiceDirectTransport.swift`、`TerraResponsesClient.swift`、`RealtimeTransport.swift` 与 `DesktopSession.swift` 五个高并发核心模块。

首版实现 `35f12af` 已经**编译 0 警告、497 路测试全绿**——如果只靠单 Agent 自审，这个 PR 几乎肯定直接合入了。但在启动 Claude Code × Codex 并行对抗复核后，三轮接力把藏在深水区的致命隐患层层剥光：

```mermaid
flowchart TD
    C0["首版提交 35f12af<br/>497 tests全绿 · 0 warnings<br/>(单 Agent 自审视角: 看似可合入)"] --> R1

    subgraph R1["Round 1 · 平行独立全量初审 (Claude Code × Codex)"]
        direction LR
        CL1["Claude Code 独立捕杀<br/>[P0] 已取消 promote 盲调无作用域 cancelResponse()<br/>误杀 Turn B 并把会话永久卡死在 .thinking"]
        CX1["Codex 独立捕杀 (与 Claude 几乎零重叠!)<br/>[P1] 复用有损 normalize(): '输入 1.5' 误命中 '输入 1/5'<br/>[P1] pendingCancelledFinalCount 跨句 FIFO 错杀前句<br/>[P1] 投机前调 syncPictureGeometry 提前触发 resetServerChain()"]
    end

    R1 -->|"1 P0 + 6 P1 + 3 P2 合并收敛修复"| C1["修复提交 b08116a<br/>作用域 cancel · strictPromotionKey · item_id 集合 · 只读几何校验"]
    C1 --> R2

    subgraph R2["Round 2 · 增量复核 git show b08116a"]
        direction LR
        CL2["Claude Code: 确认修复到位, 给出放行"]
        CX2["Codex 敏锐叫停 [P0/P1]:<br/>不能把 Task.yield() 当 AsyncStream 队列屏障!<br/>+ activeUtteranceID 可被旧句迟到 partial 覆写<br/>+ 文本失配与切窗并发时须先验上下文不变量"]
    end

    R2 -->|"架构做减法: 彻底删掉 Task.yield() 脆弱屏障"| C2["修复提交 4ce9ceb<br/>全链路单调 responseGeneration: UInt64<br/>+ stoppedOrSupersededUtteranceIDs + 上下文前置校验"]
    C2 --> R3

    subgraph R3["Round 3 · 30 秒毒辣终检 git show 4ce9ceb (经典封神时刻!)"]
        CX3["Codex 仅扫 30 秒一眼盯出 Swift 底层派发暗坑:<br/>TerraResponsesClient.setVersionedEventHandler 漏写 async!<br/>协议扩展存在同名 async 默认实现 -> 经 any RealtimeTransport 派发时<br/>存在命中默认实现把 responseGeneration 静默降为 nil 的隐患!"]
    end

    R3 -->|"1 分钟精准拆弹 + 补真实存在类型端到端测试"| C3["终极提交 dd37bc3 -> Squash 96b36a6<br/>显式标记 async + TerraVoiceDirectTransport 存在类型单测<br/>506 / 506 全绿 · 零回退合入 main"]
```

#### 三轮复核的关键技术证据拆解

1. **Round 1（`35f12af` → `b08116a`）：两家模型抓出的 P0/P1 几乎零重叠、高度互补**
   - **Claude Code 抓出的 P0（生命周期竞态）**：当旧投机轮次在晋升途中被新语音打断，`promotePendingSpeculativeTurn` 盲目调用无作用域 `cancelResponse()`，结果一刀砍掉了刚刚接棒的 **Turn B**，还把 `DesktopSession` 永久卡死在 `.thinking` 状态。修复方案是在 `RealtimeTransport` 新增按 handle ID 作用域精准取消的 `cancelPromotedSpeculativeResponse(id:)`（`RealtimeTransport.swift:129`）。
   - **Codex 独立抓出的 3 颗截然不同的 P1 暗雷**：
     - **有损文本归一化误命中**：初版复用了为影子遥测设计的 `PartialASRShadowEvaluator.normalize()`（会剥离标点与大小写），导致 `"输入 1.5"` 误命中 `"输入 1/5"`、`"输入 A/B"` 误命中 `"输入 A.B"`、`"type Hello"` 误命中 `"type HELLO!"`。在 `b08116a` 中新增专属严苛比较器 `strictPromotionKey(_:)` / `matchesForSpeculativePromotion(partial:final:)`（`AzureTranscriptionClient.swift:391–406`），**只裁剪首尾空白与句末标点**，内部标点、代码符号、大小写一字不差。
     - **跨句乱序取消错杀**：初版用整型计数器 `pendingCancelledFinalCount: Int` 跳过被取消句子的迟到 final，在 `A 已取消 → B 开始说 → 乱序返回` 场景下可能错杀前句、放行已取消句。`b08116a` 将其升级为从 `AzureTranscriptionClient` 贯通到 `DesktopSession` 的 `item_id` 精确作用域集合 `cancelledUtteranceIDs`。
     - **投机发射污染主缓存链**：初版在投机启动前调用 `syncTransportPictureGeometryIfNeeded`，会提前改写 live `instructions` 并触发 `TerraResponsesClient.resetServerChain()`，哪怕投机最终 MISS 也已经把主会话的 Azure Prompt Cache 打穿。`b08116a` 改为纯只读检查 `matchesSyncedPictureGeometry(...)`（`RealtimeTransport.swift:112`），几何不匹配时发 `speculative.skipped` 直接放弃投机，做到 **100% 零副作用**。

2. **Round 2（`b08116a` → `4ce9ceb`）：删掉脆弱 `Task.yield()` 屏障，用单调纪元做减法**
   - Claude Code 复核 `b08116a` 后已经同意合入；但 Codex 死咬住 `b08116a` 中新引入的 `ignoringSupersededResponseEvents` + `Task.yield()` 排空技巧：**Swift `Task.yield()` 只让出当前 executor 一次，绝不构成 `AsyncStream` 异步事件队列的确定性屏障**——高负载下 Turn A 的滞后事件依然可能在屏障撤掉后渗入 Turn B。
   - 团队没有继续往 `Task.yield()` 上叠 sleep 或锁，而是直接**做减法**：`4ce9ceb` 彻底删除 `ignoringSupersededResponseEvents` 与 `Task.yield()`，改为在 `RealtimeTransport` 全链路携带单调递增的 `responseGeneration: UInt64`（`reserveResponseGeneration()` + `setVersionedEventHandler`），在 `DesktopSession` 中只需一行 `if let gen = responseGeneration, gen != activeResponseGeneration` 即可确定性丢弃一切陈旧事件；同时引入 `stoppedOrSupersededUtteranceIDs` 锁定 `activeUtteranceID`，并把上下文不变量（窗口/显示器/记忆版本）校验提前到严格文本比对之前。

3. **Round 3（`4ce9ceb` → `dd37bc3`）：30 秒毒辣终检拆掉 Swift Protocol Witness 派发暗雷**
   - 就在准备点 Squash Merge 前，我们花了 **30 秒**让 Codex 扫了一眼 `git show 4ce9ceb`。Codex 一眼盯出一个极其刁钻的 Swift 语言机制陷阱：

```swift
// Transport/RealtimeTransport.swift:83 & 150
public protocol RealtimeTransport: Sendable {
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async
}
public extension RealtimeTransport {
    // 默认实现会把 responseGeneration 静默抹成 nil！
    func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
        await setEventHandler { event in handler(event, nil) }
    }
}

// 4ce9ceb 中 TerraResponsesClient 最初写成了同步签名（漏了 async），
// 在存在类型 `any RealtimeTransport` 派发时存在命中默认扩展、导致 generation 静默退化为 nil 的隐患！
// dd37bc3 在 Transport/TerraResponsesClient.swift:1684 显式补齐 async：
public func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
    self.versionedEventHandler = handler
}
```

   - `dd37bc3` 在 1 分钟内显式补齐 `async`，并在 `TTFT4SpeculativePartialASRTests.swift:2396` 补上真实的存在类型擦除端到端测试 `testRealtimeTransportExistentialDeliversNonNilResponseGenerationThroughTerraResponsesAndTerraVoiceDirect`，同时验证 `TerraResponsesClient` 与生产组合类 `TerraVoiceDirectTransport` 被擦除为 `any RealtimeTransport` 后，正式 turn 与投机 promote 实时流都能 100% 保真传递非 `nil` 的 `responseGeneration`。
   - **试想一下**：如果这颗暗雷漏到生产环境，它会表现为「偶发并发竞态下旧回复串台」，没有任何编译报错、没有任何日志异常，在线上几乎不可能稳定复现。**30 秒增量终检，省掉了未来数周的幽灵 Bug 排查。**

---

### 战例 2：TTFT 架构圆桌 — 2 分钟定量证伪，拦下 14.2× 缓存反优化

- **背景与初始直觉**：在 TTFT 优化圆桌上，主持方提出一个听起来「非常合理」的降本提速假设——把 `TerraConversationWindow` 的批量截屏水线（`TerraResponsesClient.swift:149–150`）从 **`imageWatermarkThreshold = 24, imageWatermarkRetainCount = 8`** 收紧到 **`14 → 6`**，直觉认为保留更少历史截图可以降低多模态输入体积、压低单轮 TTFT 与费用。
- **Codex 的冷酷算账证伪**：Codex 没有停留在直觉讨论，而是直接对照 `TerraResponsesClient.swift:1513` 的 `resetServerChain()` 逻辑展开定量核算：
  - Azure `/openai/v1/responses` 依托 `previous_response_id` 增量前缀链实现稳态高缓存命中——平时增量轮次只需发送本轮新增的少量未命中缓存（uncached）输入，约 **1,054 tokens**；
  - 每次触发水线批量裁剪，都会改写历史消息数组并调用 `resetServerChain()` 断开服务端增量链，迫使下一轮全量重传前缀，未命中缓存输入瞬间飙升至 **15,014 tokens（14.2× 暴涨）**！
  - 从 `24 → 8`（每累积 16 张新图才断链重传 1 次）收紧到 `14 → 6`（每累积 8 张新图就断链重传 1 次），会把断链重传频率直接翻倍，不但没省钱，反而大幅拉高长会话的平均未命中缓存成本与周期性冷启动尖刺延迟。
- **战果**：短短 2 分钟圆桌，靠**证据驱动的定量反证**直接否决了一次看似聪明的反优化，牢牢守住了 `24 → 8` 批量水线不变量。

---

### 战例 3：跨仓协议逐字对账 — 揪出 Voice Live 漏解析 `json["intermediate"]`（PR #51 · `03d81f1`）

- **痛点**：Copilot Skydive 接入 Azure Voice Live v1 流式转写（`mai-transcribe-2-streaming`）后，客户端实时字幕与 Partial ASR 影子遥测经常丢失中间态候选文本，看似像网络抖动或服务端偶发不发包。
- **跨仓破壁**：Codex 直接把 Swift 客户端 `AzureTranscriptionClient.swift` 与上游 Voice Live 服务端仓库 `voice-agent-orchestrator`（`server/websocket_handler.py` 与 `docs/transcription/standalone-transcription-user-guide.md`）并排比对，一眼抓出现场铁证：
  - 服务端下发的 `conversation.item.input_audio_transcription.intermediate` 事件把草稿文本装在 **`"intermediate"`** 键里；
  - 客户端此前只尝试读取 `transcript` / `delta` / `text`，把真实的 `json["intermediate"]` 静默丢弃了！
- **落地（PR #51 · `03d81f1`）**：
  - 在 `AzureTranscriptionClient.swift:1464` 优先提取 `json["intermediate"] as? String`（保留有意义的前导空格如 `" safari"` 以及清空草稿用的空串 `""`）；
  - 抽离出客户端/传输层共用的 `StreamingPartialTranscriptBuffer`（`AzureTranscriptionClient.swift:253`），用精确的 **`confirmedPrefix + provisionalSuffix`** 双缓冲模型对齐服务端语义（`delta` 追加到 `confirmedPrefix` 并清空旧 `provisionalSuffix`，`intermediate` 覆写 `provisionalSuffix`），单测跃升至 473/473，为后续 PR #50 实时字幕与 PR #53 投机推理打通了地基。

---

### 战例 4：30 份真机录屏批量审计 — 揭开 macOS 27.3 Spotlight 秘密，每次开 App 提速 ~2.5s（PR #47 · `aa3810e`）

- **痛点**：真机日常操作「打开某 App」时，经常感觉 `hotkey spotlight` 后愣神 2 秒多才继续打字，但单条日志很难看出全貌。
- **批量取证**：Codex 一次性批量审计了 **30 份真实录屏与遥测包**，拉出一组触目惊心的统计数据：
  - Spotlight 弹窗可见性校验（Guard 2）总计 **12 / 15 次失败**；
  - 更要命的是，只要 `hotkey spotlight` 后面紧跟后续命令（如 `text Notes`），失败率高达 **12 / 12 = 100%**！每次都要硬生生耗光超时窗口并触发额外重传观测轮次。
- **深挖 macOS 27.3 运行时物理**：顺藤摸瓜排查 WindowServer 窗口列表，发现 **macOS 27.3** 已经悄悄把 Spotlight 搜索栏从老进程 `com.apple.Spotlight`（中文系统 owner `"聚焦"`）搬进了 **`/System/Applications/Siri AI.app`**（bundle ID **`com.apple.campo`**，owner `"Siri"` / `"Siri AI"`，Layer 23）！旧版校验器不认 `com.apple.campo`，导致百发百中超时误判。
- **落地（PR #47 · `aa3810e`）**：在 `SessionCaptureCoordinator.swift:139–245` 同时支持传统 `com.apple.Spotlight` 与 macOS 27.3 `com.apple.campo`，叠加两道反误报防线——① 居中宽搜索栏几何校验（`layer >= 20`, `alpha > 0.01`, `width >= 480`, `height >= 40`, `|midX - screen.midX| <= 120pt`）；② `SpotlightWindowSnapshot` 热键前后窗口 ID 差集（Fail-Closed，避免无关 Siri 常驻窗误判）。**一次修复，为每一次打开 App 直接省下约 2.5 秒！**

---

### 战例 5：四方 Composer UI 圆桌 — 视频抽帧 + Metal 源码破壁 + 1 秒拆穿幻觉

- **场景**：团队希望升级顶部悬浮 Composer 胶囊的液态玻璃动效，围绕「Copilot Skydive vs 原版 ChatGPT Skydive Composer 到底差在哪、该如何高性价比复刻」召开四方圆桌（Copilot + Claude Code + Codex + Gemini CLI）。
- **两幕教科书级名场面**：
  1. **Codex 跨模态取证 + Metal 着色器破壁**：Codex 不仅对原版教学视频逐帧抽帧分析状态切换，还直接精读原版着色器源码 **`BlossomSurface.metal:174`**，得出一个颠覆团队预期的结论——原版根本**没有**昂贵地实时采样底层桌面像素（Backdrop sampling），而是只对内部程序化色素做 UV/相位偏移！这一发现瞬间把复刻工程量从「重型跨进程桌面折射管线」砍成轻量原生着色器；同时精准点出原版「状态提示 + 一键停止胶囊」的交互辨识度优势。
  2. **主持方 Copilot 1 秒拆穿 Gemini 幻觉**：同一轮讨论中，Gemini CLI 因读取了陈旧工作区缓存，信誓旦旦地宣称仓库里「已经存在 `GlassChimes.swift`」并以此为基础设计了音效/视觉联动方案。主持方 Copilot 1 秒检索 `origin/main` 文件树，当场证实 `GlassChimes.swift` 根本不存在，瞬间把幻觉拦截在写第一行代码之前。
- **核心启示**：多 Agent 圆桌的价值从来不是「四个人投票少数服从多数」，而是 **「异构并发探索（视频/源码/发散） + 主持方强事实核验（Ground-Truth Gating）」**。

---

### 战例 6：跨会话一键赋能 — 1 分钟救活兄弟会话 `CI 技术债治理`

- **现场**：同机并行运行的兄弟项目会话 **`CI 技术债治理`**（分支 `zhaochaoqun-ci-trustworthiness-baseline`）准备拉起多 Agent 圆桌研讨 CI 可信度基线改造方案，却误走 `computer-use` MCP 去点 iTerm2 窗口，当场撞上 macOS 权限墙（`client is not authorized to use this service`），彻底卡死。
- **一键破局**：我们直接把验证成熟的 **`bash + it2 CLI + 本地 JSONL`** 通信方案与封装好的 `roundtable_helper.py` 跨会话传递给兄弟会话，**1 分钟内立刻跑通**多方圆桌，随后快速收敛并拆出四路并行 CI 治理 PR（PR-A/B/C/D）同步推进。
- **可复用证明**：这套协作底座完全与具体编程语言或业务仓库解耦——无论是 Swift macOS 桌面客户端，还是 Python/YAML 大型 CI 基础设施治理，开箱即用。

---

## 2. 底层工程选型：为什么坚持 `bash + it2 CLI + 本地 JSONL/SQLite`，坚决不用 `computer-use` 与 `cli resume`

多 Agent 圆桌能不能高频日常化，**80% 取决于通信底座稳不稳**。在踩遍像素点击与进程文件锁的坑之后，我们彻底定型为 **「控制面 `it2` Unix Socket RPC + 数据面只读解析本地 JSONL/SQLite」** 的双通道架构。

### 三种通信方案硬核对比

| 传输方案 | 稳定性与确定性 | 是否抢占焦点 | 权限 / 文件锁风险 | 输出文本完整性 | 人类实时可见性 | 工程结论 |
|---|---|---|---|---|---|---|
| **`bash` + `it2` CLI + 本地 JSONL/SQLite** | **确定性 Socket RPC**（直连 `~/Library/Application Support/iTerm2/private/socket`） | **零抢焦点**（纯后台 Tab 静默交互） | 无需 `computer-use` 授权；**零 active-writer 文件锁冲突** | **100% 无截断**（直接读取各 Agent 原生落盘会话库） | 人类随时切 Tab 围观/插话 | **唯一推荐（Always use）** |
| `computer-use` MCP | 极脆弱（像素坐标、窗口 Z-order、输入法/粘贴时序全靠运气） | 强抢焦点，与用户抢鼠标键盘 | 频繁报错 `client is not authorized to use this service` | 屏幕 OCR 或被 TUI 裁切的终端视口 | 会打断用户当前桌面操作 | **严禁用于终端 Agent** |
| `codex exec resume` / `claude --resume` | 新起第二个进程争抢同一个会话文件 | 无 | 极易触发 `already has an active writer` / `thread-store conflict`，或把会话分叉脱离可见 Tab | 必须等子进程退出才能拿到输出 | 丢失 live TUI 实时过程 | **仅作无实时 Tab 时的兜底** |

> **受限沙箱注意**：若某个 Copilot 会话运行在限制访问 `~/Library/Application Support/iTerm2/private/socket` 的命令沙箱中，正确做法是申请在沙箱外执行 `it2`，**绝不要退化回 `computer-use`**。

### 控制面 / 数据面分离架构图

```mermaid
flowchart LR
    Mod["Host / Moderator<br/>GitHub Copilot<br/>(roundtable_helper.py)"]

    subgraph Control["控制面 · 写输入 & 快速判活 (零抢焦点)"]
        IT2["~/.local/bin/it2 CLI"] --> Sock["Unix Socket RPC<br/>~/Library/Application Support/iTerm2/private/socket"]
        Sock --> T1["Tab: Claude Code<br/>(bypassPermissions)"]
        Sock --> T2["Tab: Codex<br/>(-a never -s read-only)"]
        Sock --> T3["Tab: Gemini CLI<br/>(--approval-mode plan)"]
        Sock --> T4["Tab: Grok CLI<br/>(--permission-mode plan)"]
    end

    subgraph Data["数据面 · 100% 无截断只读回取 (零 Active-Writer 锁冲突)"]
        S1["~/.claude/projects/*/*.jsonl<br/>(message.role == 'assistant')"]
        S2["~/.codex/sessions/*/*/*/*.jsonl<br/>(response_item / agent_message)"]
        S3["~/.gemini/tmp/*/chats/session-*.jsonl<br/>(type == 'gemini')"]
        S4["~/.grok/agent-host/sessions/*/session.sqlite<br/>(URI mode=ro · cursorDiskKV agentKv:blob:*)"]
    end

    Mod -->|"send --message-file<br/>(动态粘贴延迟 + CR 回车保护)"| IT2
    Mod -.->|"screen --lines 40<br/>(仅用于确认 Working 状态)"| IT2
    T1 -.->|"原生落盘"| S1
    T2 -.->|"原生落盘"| S2
    T3 -.->|"原生落盘"| S3
    T4 -.->|"原生落盘"| S4
    S1 -->|"read-jsonl --agent claude"| Mod
    S2 -->|"read-jsonl --agent codex"| Mod
    S3 -->|"read-jsonl --agent gemini"| Mod
    S4 -->|"read-jsonl --agent grok"| Mod
```

### 隐藏在 `roundtable_helper.py` 里的四大工程细节

1. **Codex v0.180+ 多行粘贴递交保护**：Codex TUI 在粘贴长多行提示词时，若立刻发 `\r` 容易把整段话卡在输入框里不提交。`roundtable_helper.py send` 专门做了两重保护：先去除尾部换行，按 payload 长度动态缩放粘贴后等待时间 `min(1.8, 0.35 + len(text) / 3000.0)` 秒再发送 `\r`（并支持 `--extra-enter` 二次回车保险），随后用 `screen` 确认 TUI 已进入 `Working (...)`。
2. **终端视口只判活、绝不读长报告**：TUI 状态栏、自动折行以及用户滚动回看（`New activity · ↓ Back to bottom`）都会截断 `it2 session read`。因此**永远只用 `screen` 判断「做完没有」，用 `read-jsonl` 取回 100% 完整无截断全文**（其中 Grok 使用 SQLite 只读 URI `file:<path>?mode=ro`，绝不阻塞正在写入的进程）。
3. **三点 Diff 铁律（`git diff origin/main...HEAD`）**：给只读审查员派发 PR 评审时，**必须传本地 `worktree` 绝对路径**（Codex 在 `-s read-only` 沙箱下无网络，无法调用 `gh pr diff`），并且**必须指定三点 merge-base diff `git diff origin/main...HEAD`**（或单提交 `git show <SHA>`），**严禁两点 `git diff origin/main`**——否则分支切出后已合入 `origin/main` 的兄弟 PR 代码会被审查员误判成「本 PR 把别人的功能删掉了」！
4. **跨项目 Tab 隔离红线**：同一台开发机上经常并行跑着多个仓库的圆桌（如 `Copilot-Skydive` 与 `voice-agent-orchestrator`）。发送任何消息前必须先跑 `roundtable_helper.py list`，按 Tab 名称、仓库名与 `--hint <session-uuid-prefix>` 精确配对，**绝不盲发给「列表里的第一个 claude tab」**。

---

## 3. 算力充足时代的双轨协作范式（Abundant-Token Operating Model）

> **核心范式转换：不要为了省几个 token，把异构多模型团队压扁回单 Agent 串行试错。**
>
> 在算力充足的今天，一个漏到线上的并发幽灵 Bug、一次走偏的架构返工，消耗的工程师注意力与排障时间比并行跑 3 个 Agent 多出几个数量级。我们的目标不是「尽快拿到第一个能编译通过的草稿」，而是用**并行算力换取最简洁、最优雅、边界零缺陷的上限解**。

### 双轨决策路由图

```mermaid
flowchart TD
    Task["新工程任务进入"] --> Q{"是否存在唯一确定性答案?<br/>(如纯文档 / 配置微调 / 精确锁定 Spec)"}
    Q -->|"否 (非平凡特性 / 性能优化 / 并发状态机 / UX / 无前置 Design Doc)"| TrackA
    Q -->|"是 (确定性快车道)"| TrackB

    subgraph TrackA["默认主轨 · 多 Agent 隔离竞写 (Parallel Bake-Off · Playbook D)"]
        A1["2–4 个异构模型各自开独立 git worktree<br/>(同一 origin/main · 同一问题陈述 · 不锁死内部设计)"]
        A2["全员跑通编译 / 零警告测试 / 基准压测"]
        A3["客观指标计分卡 + 跨 Agent 互读全部 diff 盲评打分<br/>(简洁度 · 状态面最小化 · 边界安全 · 实测指标)"]
        A4["黄金法则: 选 1 个最优雅底盘作为唯一胜出分支<br/>定点吸收亚军/季军的边界防御与单测 · 绝不逐行硬合并 PR!"]
        A5["30 秒 Round-2 Delta 终检 -> Squash Merge -> 清理败选 worktree"]
        A1 --> A2 --> A3 --> A4 --> A5
    end

    subgraph TrackB["确定性快车道 · 单写 + 多审 (Single-Author + Multi-Reviewer · Playbook B)"]
        B1["1 个隔离 worktree 编码代理完成初版"]
        B2["2–3 家异构只读审查员并行初审<br/>(git diff origin/main...HEAD + 3–4 个对抗焦点)"]
        B3["设计重估与减法 -> 一揽子收敛修复<br/>(复用热上下文与增量编译缓存)"]
        B4["20–40 秒 Round-2 Delta 复核 (git show FIX_SHA) -> Squash Merge"]
        B1 --> B2 --> B3 --> B4
    end
```

### 为什么「默认主轨 = Parallel Bake-Off（隔离竞写）」比「单写再修补」上限更高？

| 维度 | 传统单 Agent 闷头写 + 多轮打补丁 | 默认主轨：多 Agent 隔离竞写（Parallel Bake-Off · Playbook D） | 确定性快车道：单写 + 多审（Playbook B） |
|---|---|---|---|
| **适用任务** | 仅适合极小个人实验 | **非平凡功能、性能/TTFT 工程、并发/状态机、UX 交互、无固定 Design Doc 的开放难题** | 纯文档 PR、配置/Manifest、单行修复、已锁定精确 Spec 的落地 |
| **抽象探索广度** | 锁死在第一个模型的初始抽象盆地 | 2–4 个模型家族并行探索截然不同的底层抽象，天然发现**最简单底盘** | 单一写手快速落地，多审查员负责边界兜底 |
| **墙钟耗时** | 多轮串行返工 + 补丁越叠越慢 | 并发执行 = **1 轮墙钟时间**换 2–4 套完整可跑方案 | 最短墙钟（避免多写手在确定性任务上产生无谓汇总等待） |
| **代码演进形态** | 容易出现补丁叠补丁（如标志位 + `Task.yield()`） | 选最优雅单一底盘 + **吸收其余分支最锋利的边界防御与单测** | 经 4 步设计重估做减法 + 30 秒增量终检 |
| **合并纪律** | N/A | **严禁对两个重叠 PR 做逐行 git merge！** 唯一胜出者合入，败选 worktree 当场 `git worktree remove --force` | Squash Merge + 立即归档工作子会话 |

---

## 4. 四大实战 Playbook 与反模式清单（Playbooks & Guardrails）

### 四大标准化 Playbook 速查矩阵

| Playbook | 触发场景 | 核心标准动作 | 关键防呆机制 |
|---|---|---|---|
| **Playbook A · 架构 / 设计圆桌** | 硬核设计权衡、TTFT/延迟调查、跨仓协议变更、根因争论 | ① **Evidence First** 先收集真实行号/遥测/压测构成共享事实包 → ② Round 1 并发独立提案并主动尝试**证伪主持方假设** → ③ 输出 `Copilot \| Claude \| Codex \| Verdict` 投票矩阵 → ④ 未收敛时最多补 1 轮 2 句交叉质证锁案 | 严禁凭空清谈；严禁伪造共识；超过 2 轮未决直接把真实权衡交给人类决策 |
| **Playbook B · 对抗式 PR 评审 + Delta 复核** | 所有非平凡代码 PR 合入前最后防线 | ① 传本地 `worktree` 绝对路径 + `git diff origin/main...HEAD` + 3–4 个对抗焦点（并发重入/回滚原子性/脏输入/零回退）→ ② 去重合并并做 **4 步设计重估** → ③ 派发单一收敛修复清单给热子会话 → ④ Round-2 仅审 **`git show <FIX_SHA>`（20–40 秒）** → Squash Merge | 绝不用两点 diff；Round-2 绝不重审全文；发现新底层隐患可加一轮 30 秒 Round-3 终检（见战例 1） |
| **Playbook C · 30 分钟水位线增量自动审计** | 人类不定期实测真机，需后台自动发现回归并提 Issue | ① 维护 `recording-audit-watermark.json` → ② 挂 `save_session_automation` 每 30 分钟扫描 mtime > 15s 的新录屏 → ③ **零噪声短路**：0 新包 1 行退出不打扰任何 Tab → ④ 有新包则并发只读 `explore` + Claude/Codex（含关键视频抽帧）→ 对照 Open Issues/PRs 去重、剔除人工操作、提结构化 Issue 并推进水位线 | 零噪声短路防刷屏；先与 Open Issues/PRs 去重防重复建单 |
| **Playbook D · 多 Agent 隔离竞写（Parallel Bake-Off）** | 无前置 Design Doc、开放度高的非平凡开发任务（**默认主轨**） | ① 为每个模型家族从 `origin/main` 创建独立 `/tmp/bakeoff-<slug>-<peer>` worktree → ② 喂入完全一致的问题定义与零警告验证命令（不预设内部实现）→ ③ 收集硬指标 + 互评打分 → ④ **单胜出底盘 + 择优收割单测/防御** + Round-2 Delta 终检 → Squash Merge 并清理败选 worktree | 绝不共享 working copy；绝不触碰主 checkout；**绝不逐行硬合并两份重叠 PR** |

### 五大不可妥协的纪律与反模式红线（Anti-Patterns & Guardrails）

| # | 必须守住的铁律（Do） | 致命反模式（Don't） | 真实反例 / 教训 |
|---|---|---|---|
| **1** | **Evidence First（先拿硬证据，再开圆桌）**：先收集代码行号、服务端对照、遥测统计或基准数字作为共享地基，再邀各方辩论。 | 甩一句模糊问题让 4 个 Agent 凭印象自由发挥，最后挑一句「听起来最顺耳」的话拍板。 | 战例 2 中若无 `resetServerChain()` 的 `1,054 → 15,014` 定量算账，团队就会凭直觉把 `24→8` 改成 `14→6`。 |
| **2** | **诚实归因，绝不伪造共识**：明确列出每个参与者的真实状态与分歧；单一审稿员拿出硬数据反对多数派时，高亮分歧让证据裁决。 | Grok 超时没回却写「五方一致同意」；或者为了画面和谐，把某一方尖锐的 P0 反对压成「小建议」。 | 若 Grok 超时未响应，必须如实记为 **「4/5 参会（Grok 超时未回复）」**；PR #53 Round 2 中 Claude 已放行但 Codex 独立叫停，直接拦下了 `Task.yield()` 隐患。 |
| **3** | **每轮评审后先做「设计重估与减法」**：拿到评审意见先自问：① 够优雅吗？② 为什么招来这么多意见（是不是旧补丁叠出了复杂度）？③ 能否删一半代码换更强不变量？④ 低影响吹毛求疵用证据回复并 Won't fix。 | 像机器人一样逐条接受所有 review comment，在脆弱地基上层层叠 `if`、标志位和 `Task.yield()`。 | PR #53 `4ce9ceb` 删掉 `ignoringSupersededResponseEvents` + `Task.yield()` 改用单调 `responseGeneration: UInt64`，代码更短、确定性高一个量级。 |
| **4** | **严格只读审查员，绝不污染主工作区**：主本地克隆里的审稿员一律运行只读权限模式，一切代码写入、构建和测试严格隔离在独立 `git worktree`。 | 让多个终端 Agent 同时在主仓库 checkout 里改文件、切分支、跑 `git checkout`，把工作区搅成一锅粥。 | Codex 用 `-a never -s read-only`，Gemini 用 `--approval-mode plan`，Grok 用 `--permission-mode plan`；竞写时才在 `/tmp/bakeoff-*` 独立 worktree 放开写入。 |
| **5** | **主持方 1 秒强事实核验 + 两轮辩论封顶**：任何 peer 提及的文件名、符号、API 行为必须即时核对 `origin/main`；同一议题辩论不超过 2 轮（除非出现全新实证）。 | 轻信模型言之凿凿的文件引用直接照单全收，或者让两个 Agent 在同一道审美权衡题上无限互相回复。 | 战例 5 中 Gemini 读到陈旧工作区声称存在 `GlassChimes.swift`，主持方 1 秒核查 `origin/main` 当场拆穿，零幻觉入设计。 |

---

## 附录：3 分钟复现速查卡（Quick-Start Cheat Sheet）

### 1. 在新 iTerm2 Tab（`Cmd+T`）启动四个只读审查 Peer

```bash
# OpenAI Codex（严格只读沙箱，零弹窗审批）
codex -a never -s read-only -C "<ABSOLUTE_REPO_OR_WORKTREE_PATH>"

# Claude Code（交互式只读协作，配合 ~/.claude/settings.json 的 bypassPermissions）
cd "<ABSOLUTE_REPO_OR_WORKTREE_PATH>" && claude

# Gemini CLI（只读 plan 模式，自动信任工作区）
cd "<ABSOLUTE_REPO_OR_WORKTREE_PATH>" && gemini --approval-mode plan --skip-trust

# Grok CLI（grok-build 只读 plan 权限模式）
grok --cwd "<ABSOLUTE_REPO_OR_WORKTREE_PATH>" --permission-mode plan
```

### 2. `roundtable_helper.py` 日常四连招

```bash
HELPER=~/.copilot/skills/multi-agent-roundtable/scripts/roundtable_helper.py

# 1. 发现所有活跃 iTerm2 Tab（确认项目归属，严防跨项目串台）
python3 "$HELPER" list

# 2. 零转义误差投递长提示词（自动处理 Codex 多行粘贴延迟与 \r 提交）
python3 "$HELPER" send --session "<ITERM2_SESSION_ID>" --message-file /tmp/roundtable_prompt.txt

# 3. 快速判活（确认 Working 进度或是否已收尾）
python3 "$HELPER" screen --session "<ITERM2_SESSION_ID>" --lines 40

# 4. 从本地持久化存储 100% 无截断回取最终完整回复
python3 "$HELPER" read-jsonl --agent claude [--hint "<session-uuid-prefix>"]
python3 "$HELPER" read-jsonl --agent codex  [--hint "<session-uuid-prefix>"]
python3 "$HELPER" read-jsonl --agent gemini [--hint "<session-uuid-prefix>"]
python3 "$HELPER" read-jsonl --agent grok   [--hint "<session-uuid-prefix>"]
```

### 3. 一键搭建 Parallel Bake-Off 隔离竞写矩阵（Playbook D）

```bash
git -C "<PRIMARY_REPO>" fetch origin main
git -C "<PRIMARY_REPO>" worktree add -b "bakeoff/<slug>-claude" "/tmp/bakeoff-<slug>-claude" origin/main
git -C "<PRIMARY_REPO>" worktree add -b "bakeoff/<slug>-codex"  "/tmp/bakeoff-<slug>-codex"  origin/main
git -C "<PRIMARY_REPO>" worktree add -b "bakeoff/<slug>-gemini" "/tmp/bakeoff-<slug>-gemini" origin/main
git -C "<PRIMARY_REPO>" worktree add -b "bakeoff/<slug>-grok"   "/tmp/bakeoff-<slug>-grok"   origin/main

# 评审完唯一胜出者并 Squash Merge 后，干净销毁败选 worktree 与临时分支：
git -C "<PRIMARY_REPO>" worktree remove --force "/tmp/bakeoff-<slug>-<loser>"
git -C "<PRIMARY_REPO>" branch -D "bakeoff/<slug>-<loser>"
```
