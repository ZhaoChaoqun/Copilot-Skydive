> 🌐 Language: [English](./cascaded-asr-llm-vs-voice-live-architecture.en.md) | [简体中文](./cascaded-asr-llm-vs-voice-live-architecture.md)

# Copilot Skydive 语音与视觉编排架构选型：客户端自研 Cascaded（独立 ASR + 直连 Responses API）vs 一体化 Voice Live

> **文档范围与事实基准**：本文沉淀五方工程圆桌（GitHub Copilot + Claude Code + OpenAI Codex + Gemini CLI + Grok CLI）对 Copilot Skydive 语音-视觉实时架构选型的深度共识，系统回答三个核心工程问题：**（1）为什么现阶段坚定采用客户端自研 Cascaded 而非一体化 Voice Live 会话管道；（2）若未来要迁回一体化 Voice Live，`voice-agent-orchestrator` 与公开协议必须完成哪些 P0/P1/P2 改造；（3）何时迎来真正的战略拐点，以及迁回的量化验收门禁与三阶段灰度路线。**
>
> - **源码复核基准（2026-12-24）**：`Copilot-Skydive` `origin/main`（`cad38b8`，含 PR #62 TPM 护链与投机熔断、PR #65、PR #66）；`voice-agent-orchestrator`（简称 VAO）`origin/main`（`dbc7a8365` / `4782ba21f`）。
> - **生产遥测依据**：本地真机遥测日志 `events-20261224.jsonl`（重点对账 `054f2e37`、`5f1ef3af` 两场完整真机会话）。
> - **路径约定**：下文 Swift 路径相对 `swift/Sources/CopilotSkydive/`；VAO Python 路径相对 `src/voice_agent_orchestrator/`（`configs/` 与 `docs/` 相对 VAO 仓库根目录）。VAO 本地源码代表仓库主线实现，不直接等同于所有 Azure 生产区域均已上线同等能力。
>
> 同系列深度架构文档：[`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) · [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) · [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md) · [`multi-agent-roundtable-ai-best-practices.md`](./multi-agent-roundtable-ai-best-practices.md)

---

## Executive Summary 与核心澄清

### 1. 先澄清一个关键事实：我们本来就在使用 Azure Voice Live

Copilot Skydive 现行架构依然是 **100% 纯 Azure 架构**，并不存在“绕开 Voice Live”或“另起炉灶”：

```text
ASR（Azure Voice Live 独立转录端点）:
  wss://<resource>.cognitiveservices.azure.com/voice-live/realtime?api-version=v1&intent=transcription
  model = mai-transcribe-2-streaming

LLM（Azure Foundry Responses API 直连）:
  POST https://<resource>.openai.azure.com/openai/v1/responses
  model = gpt-6.1-terra (SSE, store=true, previous_response_id, prompt_cache_key)
```

源码锚点：`Audio/AzureTranscriptionClient.swift:898–969`、`Transport/TerraVoiceDirectTransport.swift:164–208`、`Transport/TerraResponsesClient.swift:1014–1021`、`Config/EnvConfig.swift:350–365,428–469`。

**真正的架构分歧从来不是“用不用 Voice Live”，而是“由谁拥有桌面任务控制面”**：

- **现行拆分方案（Client-Owned Cascaded）**：Voice Live 只负责独立流式转录（`intent=transcription`），由 macOS 原生客户端（`DesktopSession` + `TerraResponsesClient` + `SessionCaptureCoordinator`）持有**对话上下文、视觉帧生命周期、Prompt Cache 链、投机响应提交权、取消抢占权与桌面副作用事务**。
- **对比方案（Unified Voice Live Cascaded）**：将语音、截图、LLM 推理与会话历史全部收口到同一条 `/voice-live/realtime` WebSocket 背后的 `CascadedPipeline`（`pipelines/cascaded.py`）。

**五方圆桌共识结论**：
1. **现阶段（Phase 1）**：坚定保留 **Voice Live 独立转录 + 客户端直连 Foundry Responses API** 的拆分架构，继续深化客户端遥测、视觉水线、投机熔断与真实 Audio Fixture 回归测试。
2. **中期（Phase 2）**：推动 `voice-agent-orchestrator` 与公开协议按 Part B 补齐桌面 Agent 所需的 P0/P1 原语（尤其是手动判停下的流式 ASR 转发、有状态 Responses 续链、图像块级裁剪与两阶段投机提交），在 `RealtimeTransport` 协议抽象下挂载 **Voice Live Shadow Backend** 做同源对照验证。
3. **长期（Phase 3）**：以**原生实时音视频 + 推理交织单模型（Native Audio+Video-in → Thinking + DSL Out）**为战略拐点，在量化门禁全部达标后按 `5% → 25% → 100%` 受控灰度迁移。

---

### 2. 对 2026-12-21 旧笔记的七项事实纠偏（严禁沿用过时论断）

在 2026-12-24 逐行复核 `Copilot-Skydive` 与 `voice-agent-orchestrator` 最新源码后，我们发现早期笔记中有 **7 处已被现行代码推翻或需要精确化**。下文全部以本表为事实准绳，**不再重复任何过时神话**：

| # | 2026-12-21 旧笔记表述（已过时 / 不精确） | 2026-12-24 源码核验事实（权威基准） | 关键源码锚点 |
|---|---|---|---|
| **1** | “Voice Live 不支持纯文本 Zero-TTS，强绑语音合成” | **Voice Live 已支持 Zero-TTS（`output_modalities: ["text"]`）**。`session.modalities == {"text"}` 时合成器置空，单轮 `response.modalities == {"text"}` 亦设 `suppress_audio` 并走纯文本增量转发。真正的缺口是**默认会话剖面仍面向语音对话机**（默认 `{"audio","text"}`、自动 `create_response`、单活跃响应锁、900s 空闲销毁与工具投影），而非无法关闭 TTS。 | `types/ga_interface_types.py:1588–1605`<br>`pipelines/cascaded_helpers/speech_output_coordinator.py:120`<br>`pipelines/cascaded_helpers/response_generator.py:1784–1799,3657–3666` |
| **2** | “Voice Live 不支持 `conversation.item.delete`，也不支持多图” | **Cascaded 已实现整条消息级 `conversation.item.delete`，且已支持多图 `input_image` + `detail`**。虽然基类 `pipelines/interface.py:467–474` 仍抛未支持异常，但 WebSocket 分发与 Cascaded `ConversationItemHandler` 已真正执行整条删除。真正的缺口是**缺少按 `input_image` 内容块定点替换为归档标记**（删整条消息会连带毁掉用户意图与执行结果锚点）。 | `server/websocket_server.py:4502–4526`<br>`pipelines/cascaded_helpers/conversation_items.py:672–707,773–779`<br>`rtclient/models.py:253–267`、`types/context.py:94–135`<br>`components/chat_bot/chat_responses.py:748–769` |
| **3** | “Cascaded / Bridge 不支持 `response.cancel`” | **Cascaded 与 Bridge 均已实现 `response.cancel`**（支持定向取消与超时处理，Cascaded 取消还会联动停止 TTS）。真正阻断投机预推与瞬时抢占的是**单活跃响应准入忙锁**（`conversation_already_has_active_response`），而非缺失取消接口。 | `pipelines/cascaded.py:4393–4427`<br>`pipelines/cascaded_helpers/response_lifecycle.py:208–232`<br>`pipelines/bridge_pipeline.py:1244–1284` |
| **4** | “Voice Live 完全没有投机预推理机制” | **VAO 已具备 EOU 驱动的投机基础设施**（`try_start_speculative_llm_call` 在 `output.eou_status == "speculative"` 且自动回复开启时复制上下文预推并支持 promote）。真正的缺口是 **MAI Partial ASR 不进入 `ChatContext`、不触发 LLM**，无法承接 Skydive 的“稳定 Partial ASR + 客户端只读截图”联合投机。 | `pipelines/cascaded_helpers/response_generator.py:1988–2044,2187–2209`<br>`docs/transcription/mai-transcribe-2-phase3-internal-processing.md:234–238` |
| **5** | “`store=False` 意味着 Prompt Cache 为 0%，且高缓存命中就能免于 429” | **两半均不精确**：① `store=False` 不等于底层模型完全无隐式前缀缓存，缺口在于无法显式管理 `previous_response_id` 增量续链、`prompt_cache_key` 路由和批量水线边界；② **Azure 上 `cached_tokens` 依然计入 TPM 限流配额**，真机 90%+ 缓存命中会话仍会触发 429，因此必须把缓存命中、费用与 TPM 限流分别观测。 | `components/chat_bot/chat_responses.py:430,841–878`<br>`events-20261224.jsonl`（`054f2e37` / `5f1ef3af`） |
| **6** | “Skydive 现行生产会按轮动态切换 `reasoning.effort`（`none ↔ low`）” | **现行生产将 `reasoning.effort` 锁死为 `.none`**。`TerraResponsesClient.recommendedEffort` 固定返回 `.none`，明确注明中途 `none → low → none` 切换会把 Azure 服务端 KV Prompt Cache 击穿至 0%，每轮凭空增加 `+600–1,500 ms`。而 VAO Cascaded 则在 `response.create` 层直接拒绝 `reasoning` 参数。 | `Transport/TerraResponsesClient.swift:1357–1377`<br>`pipelines/cascaded.py:396–404,4186–4197` |
| **7** | “客户端本地转录休眠为 `900s`，且含 `recall_screen` / `run_bash`；区域硬编码 `japaneast`” | **客户端默认转录休眠为 `60s`**（`900s` 是 VAO 服务端看门狗 `DEFAULT_SESSION_IDLE_TIMEOUT_S`）；`recall_screen` 与 `run_bash` 均不属于现行 31 条规范指令契约；区域由 `EnvConfig.azureEndpoint` 动态配置并把 `.cognitiveservices.azure.com` 归一至 `.openai.azure.com`，仓库未硬编码 `japaneast`。另注：2026-12-21 的 `1,564 ms vs 1,848 ms` 属于直连请求模式历史基准，不可引用为“Voice Live vs 直连”正式端到端 A/B 数据。 | `Config/EnvConfig.swift:552–561`<br>`Audio/AzureTranscriptionClient.swift:69,95`<br>`types/defaults.py:593`<br>`Transport/TerraResponsesClient.swift:1275,1327–1330` |

---

## Part A — 现阶段选择客户端自研 Cascaded 的 10 条源码级决定性理由

先从全局拓扑对比两种架构的控制面归属差异：

```mermaid
flowchart TB
    subgraph Split["现行架构：Voice Live 独立转录 + 客户端自研 Cascaded（Client-Owned）"]
        direction TB
        MIC1["麦克风 24kHz PCM16"] --> VAD1["本地 CoreML Silero VAD<br/>+ 220ms 阶梯 Smart-Turn v3.2"]
        VAD1 -->|"边说边发 append<br/>Smart-Turn 触发 commit"| ASR1["Azure Voice Live 独立转录<br/>intent=transcription<br/>mai-transcribe-2-streaming"]
        ASR1 -->|"Partial / Final"| DS1["DesktopSession<br/>（31 指令流式解释器 · Zero-TTS · 纪元刹车）"]
        SCR1["ScreenCaptureKit<br/>（MAD 静帧去重 · 1056px）"] --> DS1
        MEM1["VFS Memory<br/>（Tier-1 冻结快照）"] --> DS1
        DS1 -->|"store=true + previous_response_id<br/>+ prompt_cache_key + 12→4 水线"| TERRA1["Foundry Responses API<br/>gpt-6.1-terra（HTTP/2 SSE）"]
        TERRA1 -->|"逐行/亚行 delta"| DS1
        DS1 -->|"Off-Main CGEvent + Liquid Glass"| OS1["macOS 桌面真实终态"]
        OS1 -->|"5–20 轮纯视觉续跑闭环"| SCR1
    end

    subgraph Unified["对比架构：一体化 Voice Live Cascaded（pipelines/cascaded.py）"]
        direction TB
        MIC2["麦克风 PCM16"] --> WS2["单条 WS /voice-live/realtime<br/>（900s 会话看门狗）"]
        WS2 --> BUF2["AudioProcessor PassThrough<br/>turn_detection=null 时默认缓冲至 commit"]
        BUF2 --> PIPE2["CascadedPipeline<br/>单活跃响应忙锁 · ChatContext 全量重放"]
        PIPE2 --> BOT2["OpenAIResponsesChatBot<br/>store=false · 无 previous_response_id / cache key"]
        BOT2 --> UP2["上游 LLM<br/>（model-config 未注册 gpt-6.1-terra）"]
        UP2 --> PIPE2
        PIPE2 -->|"可选 TTS/Avatar · 工具投影"| WS2
    end
```

### A1. 【本次复核 P0 新发现】两种 `turn_detection=null` 并不等价：一体化 Cascaded 默认缓冲音频，直接抹杀流式 ASR 重叠与投机窗口

这是本次跨仓库逐行审计中最具决定性的新发现——**比“多一跳网络延迟”更致命**。

很多工程讨论默认假设：“只要把一体化 Voice Live Cascaded 的 `turn_detection` 设为 `null`，由客户端继续跑本地 Smart-Turn 并发送 `input_audio_buffer.commit`，音频识别时序就和现在完全等价。”**源码证明这是错的**：

```mermaid
flowchart LR
    subgraph Standalone["A. 现行独立转录代理（pipelines/transcription.py）"]
        direction LR
        S1["input_audio_buffer.append<br/>（讲话进行中）"] --> S2["_proxy.push_audio(audio)<br/>即时流式上送 MAI"]
        S2 --> S3["讲话期间持续产出<br/>delta / intermediate"]
        S3 --> S4["Smart-Turn 触发 commit<br/>→ _proxy.commit()"]
        S4 --> S5["快速收回 Final<br/>（ASR 计算已与说话重叠）"]
    end

    subgraph CascadedNoVAD["B. 一体化 Cascaded + turn_detection=null（默认路径）"]
        direction LR
        C1["input_audio_buffer.append<br/>（讲话进行中）"] --> C2["PassThrough(buffer_audio=True)<br/>因 never_buffer_audio=False 且 vad_type=='none'"]
        C2 --> C3["音频滞留内存缓冲<br/>讲话期间无流式重叠"]
        C3 --> C4["客户端发送 commit<br/>→ _input_buffer.flush()"]
        C4 --> C5["句尾才集中送入识别器<br/>挤压 Partial 投机窗口并拉长首轮延迟"]
    end
```

- **现行独立转录代理路径（流式重叠）**：
  - 客户端 `Audio/AzureTranscriptionClient.swift:1986–2028` 在 Silero 检出语音后持续发送 `decision.chunksToSend`，句尾再独立发送 `input_audio_buffer.commit`。
  - VAO `pipelines/transcription.py:724–745` 的 `_process_manual_proxy_audio` 在收到 `append` 时直接调用 `await self._proxy.push_audio(audio)`，在收到 `commit` 时再独立调用 `await self._proxy.commit()`（由 `pipelines/turn_based_transcription.py:1736–1766,1806–1809` 按模型分派至 streaming proxy）。**ASR 计算与用户说话时间并行重叠，讲话过程中即可提前拿到稳定 Partial。**
- **一体化 Voice Live Cascaded 路径（默认缓存至句尾）**：
  - `components/audio_processor/processor_chain_factory.py:817–833` 为 Cascaded 构建处理器链时固定传入 **`never_buffer_audio=False`**；
  - 同文件 `:956–968` 计算缓冲开关：`buffer_audio = not options.never_buffer_audio and options.vad_type == "none"`，因此只要关闭服务端 VAD（`turn_detection=null`），`PassThrough`（`components/audio_processor/audio_primitives.py:682,710–725`）就会开启 `buffer_audio=True` 将整段语音先滞留在本地缓冲区；
  - 直到客户端发送手动 `commit`，`components/audio_processor/pipelines/cascade.py:223–242` 才调用 `await self._input_buffer.flush(item_id=item_id)` 把整段音频一次性冲进识别器。
  - VAO 自身的设计文档 `docs/transcription/mai-transcribe-2-phase3-internal-processing.md:339` 也白纸黑字确认了这一点：*“Local-VAD mode uploads audio during speech; no-VAD mode forwards the buffered segment before client COMMIT finalization.”*

| 音频路径 | 讲话期间流式送音频至 ASR | 客户端 Smart-Turn 掌握句尾 | 讲话期间获得稳定 Partial 触发投机 |
|---|---|---|---|
| 现行独立转录 MAI streaming proxy | ✅ 边说边送（`push_audio`） | ✅ | ✅ |
| 一体化 Cascaded + `turn_detection=null`（现状） | ❌ 缓冲至 commit 才 `flush` | ✅ | ❌ 窗口被严重挤压 |
| 一体化 Cascaded + 服务端 VAD | ✅ | ❌ 服务端主导（默认 500ms 静音） | ❌ MAI Partial 不进 `ChatContext` / 不驱 LLM |

**结论**：若直接照搬 `turn_detection=null` 迁入一体化 Cascaded，不仅会把原本与说话并行的识别计算退化为句尾串行等待，还会一举废掉 TTFT-4 Partial ASR 投机窗口。此项已被五方圆桌一致升级为 **迁移 P0-1**。

---

### A2. 执行拓扑本质不同：多轮视觉 Observe–Act 控制闭环 vs 语音回合对话机

| 维度 | 一体化 Voice Live 对话模式 | Copilot Skydive 桌面 Agent |
|---|---|---|
| **输入形态** | 连续语音、对话消息 | 语音 + 动态桌面截图 + AX 差异 + 窗口/显示器状态 + 上一步副作用反馈 |
| **输出形态** | 语音音频（默认）、文本、Function Tool、Avatar | 31 条裸文本行式 DSL、亚行流式 `ink text1` 视觉胶囊、Liquid Glass 浮层（**Zero-TTS**） |
| **基本工作单元** | Speech Turn → Single Response | 1 次 User Turn → **5–20 轮纯视觉 Observe–Act 续跑闭环** |
| **中断语义** | 取消响应、截断已播 TTS 音频（`truncated_audio_end_ms`） | `<5 ms` 纪元刹车（`TurnEpochCoordinator`）、撤销未执行命令、逆序释放按住键鼠、区分零副作用回滚与半途副作用交接 |
| **成功判定** | 模型回复生成完毕 | **真实 macOS 桌面终态**满足用户意图（如窗口聚焦、文本落盘、画布绘制完成） |

- `Skydive/DesktopSession.swift:3847`（`finalizeCurrentResponse`）在模型单轮 SSE 结束后，等待 FIFO 命令队列与异步 VFS Patch 全部落盘，只要未见 `stop` 且发生外部动作或可恢复错误，就立即自动稳帧截屏、组装 Tier-2 头部并发起下一轮纯视觉推理。
- 虽然 Voice Live 已经支持通过 `output_modalities: ["text"]` 抑制音频合成，但一体化会话的默认主循环依然围绕“一轮人声 → 一条助手回复”设计。一次用户口令衍生出的 10+ 轮纯视觉闭环既不需要重新识别语音、也不需要 TTS，把它全量绕道语音编排器只会凭空增加一跳状态同步与序列化负担。

---

### A3. 31 条裸文本行式 DSL 边吐边执行 vs JSON Tool-Calling 往返税

Copilot Skydive 放弃了传统 GUI Agent 的 JSON Function Calling，采用极简 **31 原语面向行裸文本协议**（详见 [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) 与 [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md)）：

- **0 JSON Schema Token 税**：`Skydive/SkydiveAppEvent.swift:10–52` 与 `Skydive/SkydiveSystemPrompt.swift:69,195–223` 约定自然语言旁白与极简命令（如 `move 640,360`、`click`、`hotkey spotlight`、`sleep 250`、`text Notes`、`press enter`、`ink text1 ...:正文`）在同一条裸文本 SSE 流里混排，单步仅 ~3 tokens。
- **逐行乃至亚行流式执行**：`DesktopControl/DesktopCommandSyntax.swift` 中的 `ReplyStreamParser` 每收到一个 `\n` 立即派发真实 OS 动作，不等整段回复闭合；在 `\n` 到达之前即通过 `classifyPartialLine` / `parsePartialInkText1` 驱动底部旁白胶囊与 `ink text1` 265ms 入场动画并行展开（TTFT-3）。
- **Voice Live 工具投影阻抗**：`components/chat_bot/chat_responses.py:604–615` 将会话工具投影为标准 Responses `function` tool calls。若将高频多步桌面操作塞进传统 function-calling 往返，不仅每步都要等待完整 JSON 闭合，还会将 500–2,000 ms 的多模态 TTFT 成倍放大（1-tool-per-turn 往返税）；即使纯走 `response.output_text.delta`，服务端仍须确保不对裸文本做面向语音朗读的分句缓冲或改写，严格保留换行、空格与 `*** Begin Patch` 边界。

---

### A4. Prompt Cache、`previous_response_id` 增量续链与真实生产缓存账本

**必须明确区分三个相互独立的概念**：

| 机制 | 真实工程收益 | **不能**错误假设的事项 |
|---|---|---|
| `previous_response_id` 续链 | 客户端只需发送 `syncedItemCount` 之后的新增量（不再每轮重传历史 Base64 截图请求体），复用服务端对话链 | 历史 token 仍参与计费与 TPM 配额核算，不会变成免费 |
| `prompt_cache_key`（≤64 字符） | 为冻结 Tier-1 System Prompt + `<user_memory>` + 稳定前缀提供路由亲和提示 | 不能保证 100% 命中，修改前缀或切 `reasoning.effort` 仍会击穿 |
| 视觉历史批量裁剪 | 抑制上下文长度与长期 token/TPM 二次方膨胀 | 裁剪改变历史前缀后必须主动 `resetServerChain()` 重建链 |

**现行客户端实现（`Transport/TerraResponsesClient.swift:1606–1658`）**：

```json
{
  "model": "gpt-6.1-terra",
  "instructions": "<frozen Tier-1 system prompt + user_memory snapshot>",
  "input": "<only new delta items after syncedItemCount>",
  "stream": true,
  "store": true,
  "previous_response_id": "<last healthy server response id>",
  "prompt_cache_key": "<stable conversation key (<=64 chars)>",
  "reasoning": { "effort": "none" },
  "max_output_tokens": 1024
}
```

**VAO 源码现状（`components/chat_bot/chat_responses.py`）**：
- `:430` 设 `_uses_local_response_state = language_model.uses_responses_api`；
- `:875–876` 在 `_add_reasoning_params` 中直接硬编码 **`request["store"] = False`**；
- `:632–670, 841–868, 1265–1274` 每轮先按局部策略裁剪本地 `ChatContext`，再将其**全量重建为 `input`** 重发上游；全文件不传 `previous_response_id`，也不透传 `prompt_cache_key`。

#### 真实生产缓存账本（`events-20261224.jsonl` 复算）

**1. 真机会话 `054f2e37`（9 步连续桌面任务）**：

| Step | Input Tokens | Cached Tokens | 单步缓存命中率 |
|---:|---:|---:|---:|
| 1 | 3,483 | 2,340 | 67.18% |
| 2 | 4,438 | 3,480 | 78.41% |
| 4 | 6,266 | 5,333 | 85.11% |
| 6 | 8,094 | 7,193 | 88.87% |
| 8 | 10,213 | 9,281 | 90.87% |
| 9 | 11,144 | 10,210 | **91.62%** |
| **9 步合计** | **65,454** | **56,626** | **86.51%** |

**2. 真机会话 `5f1ef3af`（42 次带 usage 的长链请求汇总）**：
- 累计 `input_tokens`：**786,210**
- 累计 `cached_tokens`：**709,229**
- **加权缓存命中率：90.21%**；**单请求命中率中位数：94.39%**。

> **重要工程警示**：上述 90%+ 高命中会话在实际运行中依然遭遇过 HTTP 429——**Azure Prompt Cache 显著降低 TTFT 与输入单价，但 `cached_tokens` 仍计入部署的 TPM（Tokens Per Minute）准入配额**。因此高命中绝不等于“高枕无忧”，必须配合下文 A5 的视觉水线严格压控绝对 `input_tokens` 规模。

---

### A5. 语义级视觉水线与静帧去重：`12→4` / `>=6→2` / MAD `< 2.0` vs 粗粒度头截断

单张默认宽度 `1056px`（`Config/EnvConfig.swift:634–643`）的桌面截屏约消耗 `~930` tokens。在 15–20 步复杂 GUI 任务中，若不做精细视觉上下文治理，输入规模与 TPM 会呈二次方膨胀。PR #62 落地后的三层客户端治理体系：

| 策略层级 | 精确行为与阈值 | 源码锚点 |
|---|---|---|
| **任务内批量水线（`12 → 4`）** | 任务执行期间严格 append-only 保住连续前缀缓存；当保留截图数达到 `12` 时一次性将最旧图原地替换为文本标记 `[previous screenshot archived]`，仅留最新 `4` 张（约每 8 张图才触发一次 KV 刷新，避免每步滑窗删头击穿缓存）。 | `Transport/TerraResponsesClient.swift:143–152,327–361,2245–2270` |
| **回合收尾主动瘦身（`≥ 6 → 2`）** | 用户回合正常结束进入空闲时（`completeActiveTurn` → `compactAfterCompletedTurn()`），若留存截图 `≥ 6` 张则主动压缩至最新 `2` 张并有意 `resetServerChain()`，为下一句新指令腾出 TPM 空间。 | `Transport/TerraResponsesClient.swift:2404–2416`<br>`Skydive/DesktopSession.swift:4150–4153` |
| **纯 `sleep` 静帧去重（MAD `< 2.0`）** | `SleepScreenSnapshot` 校验显示器 ID、屏幕矩形、DPI 缩放、前景 PID、Window ID 与窗口 Frame 完全一致，且缩略图最大分块平均绝对差（`thumbnailMaxBlockMAD`）**`< 2.0`** 时，不附带新 JPEG，改发文本 `[Screen unchanged after sleep]`，直接省下 ~930 tokens 与一帧编码上传。 | `Skydive/SessionCaptureCoordinator.swift:369–415`<br>`Skydive/DesktopSession.swift:4101–4130` |
| **投机图预算保护（`≥ 8` 跳过）** | `speculativeSkipReason` 在 `activeImageCount >= 8` 或限流冷却期间主动跳过 Partial ASR 投机，防止高图上下文下投机未命中引爆 TPM 限流。 | `Transport/TerraResponsesClient.swift:2399–2402` |

**VAO 现状差距**：尽管 Voice Live 已具备整条 `conversation.item.delete` 与基础截断策略（`components/chat_bot/history_truncation.py:277–308` 支持 `auto`、`disabled`、`last_messages`、`retention_ratio`），但**缺少按图像 content-part 定点替换为占位文本的能力**。删整条消息会同时抹掉用户口令与命令执行摘要，而按消息头部滑窗截断又会在每步推新图时持续破坏前缀缓存。

---

### A6. TTFT-1 ～ TTFT-4 跨层计算重叠与真机延迟账本

客户端掌控麦克风、CoreML 本地模型、屏幕捕获与 HTTP/2 SSE 四条管线，得以实施四层端到端延迟压缩（仓库落地顺序对应 TTFT-1 PR #48、KV Warmup PR #49、TTFT-3 PR #50、TTFT-4 PR #53）：

| 优化代号 | 核心机制与精确参数 | 源码锚点 | 与 VAO 现状的实质差距 |
|---|---|---|---|
| **TTFT-1 · 本地阶梯判停** | 24kHz mono PCM16、40ms 分块；CoreML **Silero VAD v6.2.0** + **Smart-Turn v3.2**：**220ms** 静音高置信（`≥ 0.92`）提前判停、**340ms** 标准探针（`≥ 0.50`）、150ms 复查、1200ms 硬顶，并带弱语音首音保护（按 40ms 块推进实际落点约 240ms / 360ms）。 | `Audio/AudioEngine.swift:85–86`<br>`Audio/SileroVADDetector.swift:51`<br>`Audio/HybridVoiceActivityDetector.swift:141,166–169,745–782`<br>`Config/EnvConfig.swift:478–479` | VAO `types/defaults.py:796–813` 的 Server VAD 与 Azure Semantic VAD 默认静音为 **500ms**（200ms 仅为旧回退开关）；且独立转录公开模型 `types/ga_transcription_interface_types.py:188–206,231–240` 仅声明 `server_vad` / `null`；云端 VAD 结束后仍需 commit 并异步等 Final（`components/speech_recognition/speech_recognition_realtime_transcription_session.py:56–70,267–288`）。 |
| **TTFT-2 · Tier-1 KV Prefix Warmup**（PR #49） | 语音起音即发 `stream=false, store=false, max_output_tokens=16`、零截图的轻量预热请求，复用与正式请求完全一致的 `(model, instructions, prompt_cache_key, reasoning)` 前缀，不写入正式对话链；已热或已有真实请求时自动跳过。 | `Transport/TerraResponsesClient.swift:1019,1766–1790,1812–1818,1886–1924` | VAO `pipelines/cascaded.py:2704–2708` 与 `components/chat_bot/chat_responses.py:1193–1222` 调用的是 `warmup_connection_models_list()`，仅消除连接冷启动，**不预填充正式请求的 KV Prefix**。 |
| **TTFT-3 · 亚行视觉流式呈现**（PR #50） | 底部旁白首字即显，`ink text1` 冒号一到即并行启动 265ms 液态胶囊入场动画与逐字填充；`response.incomplete` 自动丢弃截断残行，避免脏命令。 | `Skydive/DesktopSession.swift:2952–2997,3663–3678` | VAO 虽有 `response.output_text.delta`（`types/ga_interface_types.py:1184–1190`），但仍需核验零缓冲透传节奏与不完整响应边界保真。 |
| **TTFT-4 · 隔离式 Partial ASR + 桌面快照联合投机**（PR #53） | 空闲态检测到稳定 Partial（文本与尾静音均 `≥ 160ms`）时，以独立对话窗口快照打包**只读截图 + Partial 文本**直发隔离 SSE 流；缓存全部输出且禁止执行外部动作；Final 到达时本地 0ms 校验 `(frontmostPID, frontmostWindowID, liveDisplayID, memoryRevision, strictPromotionKey)` 后原子 promote 或定向 `RST_STREAM` 丢弃。 | `Audio/AzureTranscriptionClient.swift:373,386,622–635`<br>`Skydive/DesktopSession.swift:1990–2035,2201–2257,2493–2569`<br>`Transport/TerraResponsesClient.swift:2437–2548,2633–2649` | VAO 现有 `try_start_speculative_llm_call` 依赖 `eou_status == "speculative"` 且 MAI Partial 不入 `ChatContext`；更重要的是**服务端不可能在用户说话停顿瞬间实时抓到客户端屏幕与前景窗口快照**。 |

```mermaid
sequenceDiagram
    autonumber
    participant U as 用户
    participant A as Voice Live 独立转录<br/>(MAI Streaming)
    participant C as DesktopSession<br/>(本地上下文守卫)
    participant T as Terra Responses API<br/>(gpt-6.1-terra)
    participant D as macOS 桌面

    U->>A: 连续说话（边说边流式 push_audio）
    A-->>C: delta / intermediate（文本与尾静音 >= 160ms）
    Note over C: 校验空闲态 · 非冷却 · activeImageCount < 8<br/>冻结只读截图 + 窗口身份快照
    C->>T: [隔离投机流] Partial 文本 + 只读截图（不修改正式链）
    T-->>C: SSE delta（严格缓冲，零外部动作，零正式历史写入）
    U->>A: Smart-Turn 220ms 判停 → commit
    A-->>C: completed Final 转写
    alt strictPromotionKey 与 (PID, WindowID, DisplayID, memoryRevision) 全一致
        C->>C: 原子 promote（检查版本、拒错误/截断流、切归属）
        C->>D: 有序回放缓冲 delta 并流式执行确认命令
    else 文本变化或前景窗口/屏幕已切换
        C->>T: 按投机 ID 定向 URLSessionDataTask.cancel() (HTTP/2 RST_STREAM)
        C->>T: 以 Final 文本（必要时重截屏）发起正式请求
    end
```

> **成本与隔离边界澄清**：TTFT-4 在未 promote 前保证的是**正式客户端对话历史、Memory 与外部桌面副作用 100% 隔离**，**不代表**云端零计算或零 TPM 消耗。

#### 真机延迟账本（`events-20261224.jsonl` · 会话 `5f1ef3af` 复算）

| 延迟里程碑 | 有效样本数 | 中位数（Median） | 工程解读 |
|---|---:|---:|---|
| 本地 Endpoint Latency（Silero + Smart-Turn） | 21 | **255.9 ms** | 贴近 220ms 阶梯阈值 + 40ms 帧对齐理论极限 |
| `commit` → ASR Final 返回 | 19 | **322.8 ms** | 独立转录流式重叠下的收尾耗时 |
| 最后有效语音 → ASR Final 到达 | 19 | **619.7 ms** | 语音前段完整收尾时间 |
| **Terra First Token（多模态首字延迟）** | 44 | **1,975.8 ms** | **当前端到端关键路径的最大绝对瓶颈** |
| Shadow Speculative Lead（影子投机提前量） | 19 | **371.0 ms** | 投机窗口的典型可重叠时间 |

在同一会话中，2 次命中投机的实际提前启动量高达 **1,147.2 ms** 与 **346.8 ms**，但也伴随 **13 次 `text_mismatch` 与 1 次取消**（注：该场历史会话跑在旧 24 图水线上，属于 PR #62 落地前基线）。这组真实数据说明了两个事实：**① 投机的延迟收益真实且可观；② 离开客户端连续 2 次失配熔断（`Skydive/DesktopSession.swift:1950–1969`）与 `activeImageCount >= 8` 门控，投机会放大 TPM 消耗**——而这套精细协同目前只有客户端闭环能做到毫秒级闭环治理。

---

### A7. 代际隔离抢占、无锁打断与 429 `prePrunePrefix` 护链回滚事务

在高频语音插话与配额波动下，桌面 Agent 需要的是**“旧流即时失效、新流无需排空旧连接、后台推理绝不越权执行桌面动作、429 不炸毁已热缓存链”**的完整事务边界：

- **客户端代际抢占与单流取消**：
  - 直连 Responses API 不必经过 Voice Live 会话级忙锁；但客户端自身依然维护单一正式执行流，通过单调 `responseGeneration`、`conversationStateVersion` 与独立投机 ID 实现安全抢占（`Transport/TerraResponsesClient.swift:2283–2298,2384–2393`、`Skydive/DesktopSession.swift:2552–2569`）。
  - 取消在途流调用 `URLSessionDataTask.cancel()` 发出单个 HTTP/2 `RST_STREAM`，底层 TCP + TLS 1.3 + HTTP/2 连接池保活（详见 [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md)）。需诚实指出：本地取消极快，但无法承诺远端算力在 0ms 内停止，也不能撤销已落地的物理点击。
- **独创 `prePrunePrefix` 429 护链回滚与全局冷却门控（PR #62）**：
  - 当一轮追加刚好触发 `12→4` 批水线裁剪时，`syncChainAfterWindowAppend`（`Transport/TerraResponsesClient.swift:2245–2259`）会在 `resetServerChain()` **之前**把健康的裁剪前快照 `(window, lastServerResponseID)` 存入 `prePrunePrefix`；
  - 若该请求旋即遭遇 HTTP 429 或 SSE `rate_limit_exceeded`（`:3177–3180,3463–3467`），`rollbackInFlightResponseItems(rateLimited: true)`（`:1536–1565`）不仅精准撤回失败轮的未同步用户项与未缓存截图，还会**自动还原 `prePrunePrefix`**，保住原先已热的 `lastServerResponseID` 与 `syncedItemCount`（遥测 `preserved_chain: true`）；
  - 未吐出任何 token 且 `Retry-After ≤ 10s` 时才允许同 generation 最多重试 1 次（`:3075–3114`）；
  - 共享 `TerraRateLimitGate`（`Transport/TerraRateLimitGate.swift:3–53`）立即武装 `35–120s` 冷却（按服务端 `Retry-After` 钳位），**跨模块联动暂停** TTFT-4 投机、Tier-1 KV Warmup 与后台无图 `MemoryConsolidator`（`Memory/MemoryConsolidator.swift:427–493`），彻底避免雪崩重试。
- **VAO 现状差距**：
  - `pipelines/cascaded.py:4198–4210` 在 `_lifecycle.is_busy()` 或存在排队响应时直接以 **`conversation_already_has_active_response`** 拒绝新请求，甚至 `conversation: "none"` 也绕不过这道忙锁（`pipelines/cascaded_helpers/conversation_context.py:278–334`）；Bridge 同理拒绝重叠调用（`pipelines/bridge_pipeline.py:1056–1068`）。
  - 虽然 `components/chat_bot/chat_responses.py:1396–1427,1679–1689` 已支持识别 SSE 限流并在零输出且有备用目标时 failover，但若客户端重试、Voice Live failover 与底层 SDK 重试未统一在同一事务边界内，极易形成**跨层请求放大**，且客户端拿不到“只回滚失败尾项、保住 `previous_response_id`”的精确控制旋钮。

---

### A8. 前沿 Computer-Use 模型上线节奏与单轮生成参数控制

- **模型注册与发现耦合**：
  - 在 VAO `configs/model-config.json:5–10,689–694,855–869` 中，托管默认与生命周期表收录至 `gpt-5.6-terra`、`gpt-6-sol`、`gpt-6.1-sol`、`gpt-6-luna`，**尚未原生登记 `gpt-6.1-terra`**（仅 `configs/byom-model-pricing.json` 出现过 `gpt-6.1-terra-2026-10-26` 价目行）。
  - VAO 虽已具备 `byom-responses` 路由（`server/websocket_server.py:3078–3099`）与 `AzureSpeechResponsesCascadedPipeline`（`pipelines/cascaded.py:5579–5591`），但新模型在一体化托管通道下仍受注册表、计费 meter、v1 allowlist 与区域发布列车约束；而直连 Foundry Responses API 在部署可用当天即可切换模型。
  - 同时，VAO 的 `MultimodalCascadedPipeline`（`pipelines/cascaded.py:5605,5662`）面向 `model_input_type = "audio"` 的 omni/flash 模型且显式关闭 speculative LLM，并非“每步 JPEG + 裸文本 DSL”的替代路径。
- **单轮参数控制受限**：
  - `pipelines/cascaded.py:396–404,4186–4197`（`_unsupported_cascaded_response_control`）**明确拒绝 `response.create` 上的 `reasoning`（`unsupported_response_parameter`）与 `parallel_tool_calls`**；
  - 修改 session 级 `reasoning_effort` 会触发重建整个聊天适配器（`_LIVE_TEXT_MODEL_FIELDS`，`pipelines/cascaded.py:463–471`）；
  - `pipelines/cascaded_helpers/response_generator.py:3469–3481` 的 response-local options 目前未向下透传单轮 `max_output_tokens`，而 `components/chat_bot/chat_responses.py:858–859` 绑定在配置期保存的 `_max_completion_tokens`。这使客户端无法在同一会话内对正式请求（`1024`）与 KV Warmup（`16`）使用不同的输出预算（防 Azure TPM 准入预占膨胀）。

---

### A9. 长时桌面挂机生命周期解耦：60s 本地休眠 / 900s 服务端超时零失忆

桌面 copilot 往往伴随用户全天常驻，用户可能半小时不说话、突然开口发一条延续上文视觉记忆的指令：

- **VAO 一体化会话耦合**：`types/defaults.py:593` 定义全局看门狗 `DEFAULT_SESSION_IDLE_TIMEOUT_S = 900.0`，超时以 `session_idle_timeout` 关闭连接（`server/websocket_server.py:660,2237,4744–4749` → `session.close()`，`server/live_websocket_handler.py:793`）。尽管 VAO 存在 AOAI 上游重连与 `server/live_session_registry.py:1–12` 等机制，但普通 Cascaded 客户端一旦断开，无法自动无损续接完整桌面任务上下文。
- **现行拆分架构彻底解耦**：
  - `Audio/AzureTranscriptionClient.swift:69,95,1629–1645,1698–1723` 与 `Config/EnvConfig.swift:552–561` 默认静默 **60 秒**即自动断开转录 WebSocket 进入 `.dormant` 休眠（零空闲音频流量，同时把服务端偶发的 900s `session_idle_timeout` 同样优雅收编为 `.dormant`）；
  - 休眠期间本地 CoreML Silero VAD 与 pre-roll 缓冲继续轻载守候，开口瞬间秒级重连并回放 pre-roll（零吞首字）；
  - **最关键的是**：转录插座开关 100 次，都不触碰 `TerraResponsesClient` 的对话窗口、`previous_response_id` 链与 Tier-1 `<user_memory>` 快照。

---

### A10. 零多余编排器跳数与端到端 TPM / 可观测性主权

- **少一跳大帧中转**：高频 GUI 闭环每 1.5–2.5 秒产生一张 `50–120 KB` Base64 JPEG。客户端按 `EnvConfig.azureEndpoint` 直连目标部署区域（例如 Japan East 等低延迟部署，非代码硬编码），省去 Voice Live 编排层的 JSON 重序列化、大帧内存拷贝、单连接队头阻塞与代理跳延迟。
- **图片生死与账本同侧闭环**：客户端直接产出结构化毫秒级遥测——`terra.rate_limited`、`terra.aborted_turn_rollback`、`terra.previous_response_id_fallback`、`terra.image_watermark_pruned`、`continuation.sleep_screenshot_deduped`、`speculative.outcome`、`speculative.skipped` 与 `turn.ttf_*`。虽然 VAO `resource_management/transaction.py` 已记录 `input_image_tokens`，但在图片生命周期由服务端粗粒度托管时，客户端既无法在静帧时省掉上传，也无法在 429 回滚时精确核销未缓存图片并保住前缀链。

---

## Part B — Voice Live 迁移改造路线图（`voice-agent-orchestrator` + 公开协议扩展）

> **协议声明**：本节所有 JSON Schema 增量、新增字段（如 `desktop_agent`、`execution`）及新增事件（如 `response.speculation.ready` / `response.promote` / `conversation.context.compact`）均属于**面向未来迁移的提案扩展（Proposed Extensions），并非当前 Voice Live GA 公开 API**。
>
> **6 层联动约束**：由于 VAO 在 `types/ga_interface_types.py:761,1588` 对外部模型强制启用 **`extra="forbid"`**，任何公开协议新增字段都必须同步完成 6 层变更，不能仅改文档或 SDK 类型：
> 1. GA 外部 Schema（`types/ga_interface_types.py`）
> 2. 内部领域模型（`types/interface_types.py`）
> 3. GA ↔ Internal 双向转换器
> 4. WebSocket 分发与参数合法性校验（`server/websocket_server.py`）
> 5. Pipeline 与 ChatBot 实际执行路径（`pipelines/cascaded.py`、`components/chat_bot/chat_responses.py` 等）
> 6. 对存量语音客户端的零回归兼容测试（通过可选 `desktop_agent` 剖面隔离，不改变默认语音对话行为）

### B1. 改造优先级总览与 `voice-agent-orchestrator` 精确模块映射

#### P0 — 阻塞性改造（未全部落地前，迁回将导致严重退化或功能不可用）

| 编号 | 改造项 | `voice-agent-orchestrator` 精确文件与模块 | 核心验收契约 |
|---|---|---|---|
| **P0-1** | **手动判停与流式 ASR 解耦（解决 `turn_detection=null` 缓冲陷阱）** | `components/audio_processor/processor_chain_factory.py:817–829,956–968`<br>`components/audio_processor/audio_primitives.py:682–725`<br>`components/audio_processor/pipelines/cascade.py:223–242` | 引入 `audio_delivery: "stream_before_commit"`：当客户端接管句尾判停（`turn_detection=null`）时，允许 `never_buffer_audio=True`，讲话期间持续向识别器流式送音频，手动 `commit` 仅负责触发句尾定稿，恢复与说话并行的 ASR 重叠与 Partial 窗口。 |
| **P0-2** | **正式 Responses 有状态续链与缓存键透传** | `components/chat_bot/chat_responses.py:430,632–670,841–878,1265–1274` | 支持 `context.mode = "responses_chain"`：解除 `store = False` 硬编码，按 `synced_item_count` 仅发送增量 `input`，透传 `prompt_cache_key`（≤64）与 `previous_response_id`；公开协议优先暴露不透明的 `context_revision` / `checkpoint_id`，隐藏上游供应商内部响应 ID。 |
| **P0-3** | **有归属的响应并发、代际抢占与单轮参数透传** | `pipelines/cascaded.py:396–404,4186–4244`<br>`pipelines/cascaded_helpers/response_lifecycle.py:208–232,304–316`<br>`pipelines/cascaded_helpers/response_generator.py:3469–3481`<br>`pipelines/bridge_pipeline.py:1056–1068` | ① 支持前台正式车道（`foreground`）与隔离投机车道（`speculative`）并发，不再一刀切报 `conversation_already_has_active_response`；② 支持按 ID/代际非阻塞抢占取消，丢弃无效预览不报 `response_cancel_not_active`；③ 放行 `response.create` 级 `reasoning` 与 `max_output_tokens`，作为**单次调用不可变参数**下传（严禁在共享 adapter 上临时改写再恢复，防止并发串台）。 |
| **P0-4** | **Partial ASR + 桌面快照两阶段投机提交** | `components/speech_recognition/speech_recognition_realtime_transcription_session.py:267–288,573–575`<br>`pipelines/cascaded_helpers/response_generator.py:1988–2044,2187–2209` | 允许客户端基于稳定 Partial 附带只读截图开启隔离投机流；未 promote 前绝不修改正式 `ChatContext`、不推进链、不触发外部工具；收到客户端上下文校验通过的 `response.promote` 后原子转正并无缝衔接缓冲与实时 delta。 |
| **P0-5** | **按图像 Content-Part 语义裁剪与批水线压缩** | `types/context.py:94–135`<br>`components/chat_bot/history_truncation.py:277–308,408–443`<br>`pipelines/cascaded_helpers/conversation_items.py:672–707` | 新增 `conversation.context.compact` / content-part 替换能力：仅把历史消息中的 `input_image` 块原地替换为 `[previous screenshot archived]`，保留用户口令与命令执行摘要；支持 `12→4` 任务内批水线与 `≥6→2` 回合收尾压缩，并显式回报 `chain_reset` 状态与新 `context_revision`。 |
| **P0-6** | **429 护链回滚与统一重试事务边界** | `components/chat_bot/chat_responses.py:1396–1427,1679–1689`<br>`pipelines/cascaded_helpers/response_lifecycle.py` | 上游 429 时下发结构化 `error`（含 `code=rate_limit_exceeded` 与 `retry_after_ms`）且**不断开会话**；撤回失败轮的未同步用户项与图片，**保留健康的 `previous_response_id`（含 `prePrunePrefix` 等价回滚）**；仅在零输出且 `retry_after_ms ≤ 10000` 时由单一层执行最多 1 次重试，严禁客户端/编排器/SDK 叠加放大；投机流 429 仅杀死预览并上报冷却状态。 |
| **P0-7** | **原生注册 `gpt-6.1-terra` 与 `desktop_agent` 剖面协商** | `configs/model-config.json:5–10,689–694,855–869`<br>`server/websocket_server.py:3078–3099`<br>`types/ga_interface_types.py:746–794,1581–1606` | 原生注册 `gpt-6.1-terra`（含默认 `reasoning_effort`、生命周期、meter、v1 allowlist）；过渡期允许 `desktop_agent` 剖面通过 `byom-responses` 直通 Responses 而不误触发 omni 模型的 `session_thinking_token_budget` 拦截（`pipelines/cascaded.py:6022–6037`）；剖面默认 `output_modalities: ["text"]`、不分配 TTS 合成器、不注入默认 function tools。 |

#### P1 — 体验、成本与长驻运行对等改造

| 编号 | 改造项 | 核心设计要点 |
|---|---|---|
| **P1-1** | **真实 KV Prefix Warmup 原语** | 在现有 `warmup_connection_models_list()` 之外，新增独立可取消的 `session.warmup_cache`（执行 1-token / `max_output_tokens: 16`、`store: false` 的真实前缀预填充），独立计量、不污染 `ChatContext` 且服从 429 冷却门控。 |
| **P1-2** | **视觉上传优化与 WS 优先级调度** | 支持预上传帧引用（`frame_id`、原始尺寸、display ID、内容版本）与复用最近已确认帧；在 WebSocket 上保证音频帧、取消与控制事件优先于大体积 JPEG（或提供独立视觉帧上传通道），彻底消除大帧队头阻塞。 |
| **P1-3** | **连接休眠与会话链跨连接恢复** | 借鉴 `server/live_session_registry.py` 实现 `session.resume` 与短期检查点恢复令牌：允许音频 WS 在静默 60s 后主动断开进入休眠（零音频占用），30 分钟内凭令牌与最后已确认序号秒级热恢复原 `ChatContext` 与 Responses 链，消除 900s 空闲失忆。 |
| **P1-4** | **端到端细粒度账本与可观测性对齐** | 每轮响应与终态事件完整回传 `cached_tokens`、`reasoning_tokens`、`input_image_tokens`、是否命中续链、投机状态（`promoted \| discarded`）及废弃用量、429 `retry_after_ms`。 |
| **P1-5** | **裸文本 DSL 零改写保真** | `desktop_agent` 剖面下 `response.output_text.delta` 严格零缓冲透传，禁止经过面向语音朗读的标点/数字规整，完整保留换行、缩进、JSON 与 `*** Begin Patch` 边界。 |

#### P2 — 终极融合（超越客户端 Cascaded 的长期差异化护城河）

1. **原生实时音视频 + 推理交织单模型（Native Audio+Video-in → Thinking + DSL Out）**：单次前向直接摄入麦克风音频与屏幕视频流，同步理解语调、急促程度与背景闲聊过滤，直接流式输出 31 原语 DSL，从根本上消除“等 ASR Final 才能启动 LLM”的串行税（注：当前 `gpt-live-*` 语音时长模型与 `MultimodalCascadedPipeline` 均尚未具备此形态）。
2. **原生增量屏幕视频轨道**：以低延迟视频流（动态 ROI、变化区域增量编码、关键帧优先与坐标映射）替代离散 Base64 JPEG 轮询，等模型内部原生具备帧差分能力后，再把 `SleepScreenSnapshot` 下线。
3. **独立后台任务生命周期与双系统路由**：借鉴 VAO 已有 `components/chat_bot/copilot_tasks.py:542–550,588–605` 隔离前台 GUI 执行与后台记忆整理/规划，结合 `enable_two_system_routing`（`pipelines/cascaded.py:5532–5551`）实现快模型操盘 + 强模型复核共享同一任务检查点。
4. **动作级副作用确认协议**：客户端回传 `action_id`、真实执行结果与桌面状态差异，使服务端在断线恢复时具备幂等续跑能力（DSL 物理执行器始终留在用户 Mac 侧，云端编排器只做决策编排）。

---

### B2. 建议公开协议增量草案（Proposed Extensions — 非当前 GA API）

在不破坏存量 v1 事件（`response.create`、`response.cancel`、`response.output_text.delta`、`output_modalities`、`session.truncation`）的前提下，通过三组增量补齐桌面 Agent 契约：

#### 提案 1：`session.update` 的 `desktop_agent` 能力剖面

```json
{
  "type": "session.update",
  "session": {
    "type": "realtime",
    "model": "gpt-6.1-terra",
    "output_modalities": ["text"],
    "audio": {
      "input": {
        "transcription": {
          "model": "mai-transcribe-2-streaming"
        },
        "turn_detection": null
      }
    },
    "desktop_agent": {
      "enabled": true,
      "audio_delivery": "stream_before_commit",
      "response_admission": "client_controlled",
      "context": {
        "mode": "responses_chain",
        "store": true,
        "prompt_cache_key": "desktop-session-42"
      },
      "vision": {
        "image_high_watermark": 12,
        "image_retain_count": 4,
        "turn_end_threshold": 6,
        "turn_end_retain_count": 2
      },
      "speculation": {
        "enabled": true,
        "max_pending": 1,
        "publish_before_commit": false
      }
    }
  }
}
```

#### 提案 2：`response.create` 的执行车道与单轮不可变控制参数

```json
{
  "type": "response.create",
  "response": {
    "output_modalities": ["text"],
    "reasoning": {
      "effort": "none"
    },
    "max_output_tokens": 1024,
    "execution": {
      "lane": "speculative",
      "client_turn_id": "turn-42",
      "generation": 108,
      "base_context_revision": 27,
      "utterance_id": "utt-17",
      "frame_id": "frame-903",
      "memory_revision": 6
    }
  }
}
```

#### 提案 3：两阶段投机提交与图像块级压缩事件集

| 事件名（Proposed） | 方向 | 协议语义与不变量 |
|---|---|---|
| `response.speculation.ready` | Server → Client | 候选投机流已建立或已有缓冲增量，客户端仅缓存、严禁执行外部动作 |
| `response.promote` | Client → Server | Final 转写与客户端桌面快照（PID / WindowID / DisplayID / memoryRevision）全一致，请求原子转正 |
| `response.promoted` | Server → Client | 校验 `base_context_revision` 通过并完成原子提交，返回新 `context_revision` 与正式响应 ID，有序衔接已缓冲与实时 delta |
| `response.discard` | Client → Server | 丢弃未转正候选，上游中止且不污染正式上下文（对已失效预览幂等成功，不报 `response_cancel_not_active`） |
| `response.discarded` | Server → Client | 确认候选彻底失效，旧 `generation` 不再投递任何 delta |
| `conversation.context.compact` | Client → Server | 指定 `base_context_revision`、保留图数与占位标记，按图像 content-part 原子归档旧截图 |
| `conversation.context.compacted` | Server → Client | 返回新 `context_revision`、剩余图数与 `chain_reset: bool` |

**强制安全不变量（Contract Invariants）**：
- **Promote 前**：正式 `ChatContext` 不变、正式 Responses 链不变、零外部工具执行、零 Memory 写入、零可执行 DSL 释放；
- **Promote 时**：必须通过服务端 `base_context_revision` + 客户端本地桌面上下文双重校验，桌面窗口与屏幕一致性始终由客户端做最终裁决；
- **Discard / Preempt 后**：落后于最新 `generation` 的迟到 delta 由服务端与客户端双层拦截丢弃，绝不触发跨代动作。

---

## Part C — 战略拐点与三阶段量化迁移门禁

### C1. 战略拐点不是“少调一个 HTTP 接口”，而是打破串行延迟公式

当前语音驱动桌面 GUI 的首动作关键路径为：

```text
T_first_action ≈ T_endpoint + T_ASR_final + T_LLM_first_token + T_command_assembly + T_execution - T_effective_overlap
```

对照 `5f1ef3af` 的真机账本：
- 语音收尾段（`T_endpoint + T_ASR_final`）：中位数 **619.7 ms**；
- 多模态推理首字（`T_LLM_first_token`）：中位数 **1,975.8 ms**。

这意味着：**只要底层仍然是“独立 ASR → 文本/截图 → 独立 LLM”的同构级联，把客户端 Cascaded 原样搬进 Voice Live 服务端，即使把 620 ms 语音收尾压到极限，也不可能让同一个 `gpt-6.1-terra` 模型奇迹般迈入 `< 1s` 区间；反而会因为多一跳编排与失去客户端细粒度控制而倒退。**

**真正值得切回一体化 Voice Live 的四大战略拐点**：

1. **模型拐点（最强拐点）**：Azure Foundry / Voice Live 推出**原生实时音频 + 持续视频流直入、同步交织思考并直接吐出 31 原语 DSL 的 Computer-Use 单模型**——模型在用户讲话过程中即已同步理解意图与屏幕动态变化，彻底消除 ASR Final 串行墙与离散 JPEG 重复上传。
2. **缓存与增量视觉拐点**：在 P0/P1 完整落地后，服务端借助区域亲和、KV 常驻与增量视觉编码，在 8–12 图真实长链任务上实现不低于直连方案的缓存命中率与更低的单任务总成本/TPM。
3. **并发与失败语义拐点**：在注入 429、投机未命中、中途抢占取消与 60s/900s 休眠重连测试下，正式链保留率、零误动作率与无重复执行语义全面追平客户端事务机。
4. **产品形态拐点**：若未来产品需要强全双工语音对话、超低延迟语音打断截断、Avatar 或跨端/SIP 会话协同，且这些能力必须与视觉闭环共享同一条会话，一体化编排将从负资产转为正资产。

---

### C2. 量化迁移验收门禁（Migration Acceptance Gate）

以下为**建议上线验收门禁（非当前实测结果）**。所有指标必须在**同一套脱敏真机 Audio Fixture、相同初始桌面状态、相同模型部署与同等级 TPM 配额**下对照验证，并将冷启动、热缓存、长链与语音打断分层统计；**任何任务失败、误操作、错误拒绝或提前中止的样本均不得计入速度成绩**：

| 验收维度 | 量化指标 | 迁移硬门槛（必须全部通过） |
|---|---|---|
| **端到端首动作延迟** | `last_voiced → first_action`（首个正确外部动作） | **P50 ≤ 1.5 s** 且 **P95 ≤ 2.5 s** |
| **相对直连的净收益** | 相对当前客户端 Cascaded 基线 | **P50 改善 ≥ 20%**（或连续 GUI 吞吐“正确步骤/分钟”提升 **≥ 20%**）；在纯同构模型替代场景下，编排器额外跳 P50 开销须 `< 100 ms` 或被服务端独有优化抵消 |
| **抢占与取消安全** | 取消/打断后旧 `generation` 触发的外部桌面动作 | **0**（零容忍） |
| **投机隔离安全** | 未经 `promote` 的投机流触发的外部桌面动作 | **0**（零容忍） |
| **任务完成质量** | 端到端任务成功率（核心评测集） | **非劣于基线**（回退界限 ≤ 1 个百分点）；短语音误切与吞字率不高于基线 |
| **成本与 TPM 对等** | 单成功任务综合成本 / TPM 与长链缓存命中率 | 成本不高于基线且目标下降 **≥ 20%**；8–12 图任务 `cached_tokens / input_tokens` 与直连基线差距 **≤ 3 个百分点** |
| **故障与长驻连续性** | 注入 429、网络闪断、60s/900s 休眠恢复 | **0 重复副作用执行**，健康上下文与续链保留率与当前 `prePrunePrefix` 机制持平 |

---

### C3. 三阶段演进路线（Phase 1 → Phase 2 Shadow → Phase 3 Canary）

```mermaid
flowchart LR
    P1["Phase 1 · 生产深耕（当前）<br/>Voice Live 独立转录 + Terra Direct<br/>完善 Telemetry · 水线 · 投机熔断 · Audio Fixture QA"]
    P2["Phase 2 · Voice Live Shadow Backend<br/>在 RealtimeTransport 下挂载影子实现<br/>回放同源 Audio Fixture + 录屏序列<br/>禁外部动作 · 独立限额预算"]
    P3["Phase 3 · 受控灰度迁移<br/>5% → 25% → 100% 用户会话<br/>仅在用户回合边界切换后端<br/>保留 Terra Direct 一键回退"]

    P1 -->|"VAO 合入 P0-1 ~ P0-7"| P2
    P2 -->|"C2 量化门禁 7 项全绿"| P3
```

- **Phase 1 — 坚持并深化客户端自研 Cascaded（当前生产）**：继续以 Voice Live `mai-transcribe-2-streaming` 承担独立转录、以 `TerraResponsesClient` 直连 `gpt-6.1-terra` 承担视觉推理；持续沉淀真机 Audio Fixture 回归套件与结构化账本，为后续 A/B 建立不可篡改的基线。
- **Phase 2 — `RealtimeTransport` 协议下的 Voice Live Shadow Backend**：严守仓库“协议优先派发（Protocol-first transport dispatch）”原则，在 `Transport/RealtimeTransport.swift` 抽象下新增一体化 Voice Live 实验后端，复用脱敏 Audio Fixture 与录制屏幕序列进行镜像验证。**硬红线：影子流严禁执行真实桌面动作，且使用独立限额预算**。重点验证四项生死问题：① 手动 `commit` 下 MAI 是否真正实现边说边识别；② 单次纯视觉 continuation 的编排器额外延迟；③ 长链多图下的缓存命中、用量与 429 护链表现；④ 投机、抢占取消与休眠恢复的端到端一致性。
- **Phase 3 — 门禁达标后受控灰度（`5% → 25% → 100%`）**：按受控会话比例逐步切流，**只在干净的用户回合边界切换后端**，并长期保留 Terra Direct 快速回退通道；**严禁在已发出外部副作用但尚未确认桌面终态的半途步骤中跨后端切换并重放**。

---

## 结语

**客户端继续拥有桌面执行权，Voice Live 逐步进化出更强的多模态计算编排能力——两者并非对立，而是分阶段的最优分工。**

在 Voice Live 补齐手动判停下的流式 ASR 转发（P0-1）、有状态 Responses 续链与缓存键（P0-2）、有归属并发与两阶段投机提交（P0-3/P0-4）、图像内容块级水线压缩（P0-5）、429 护链回滚（P0-6）以及原生 `gpt-6.1-terra` 注册（P0-7）之前，当前的 **Voice Live 独立转录 + 客户端直连 Responses API** 拆分架构在首动作延迟、Prompt Cache 稳定性、TPM 可控性与桌面操作安全性上拥有压倒性的工程优势；一旦一体化 Voice Live 结合原生实时音视频推理模型跨过 Part C 的全部量化门禁，我们将依托 `RealtimeTransport` 协议边界与三阶段灰度机制平滑完成演进。
