> 🌐 Language: [English](./why-command-dsl-over-function-calling.en.md) | [简体中文](./why-command-dsl-over-function-calling.md)

# 为什么 Computer-Use Agent 选择 Command DSL，而不是 Function Calling？——从 40 条按键、124 个 Token 与 33ms 首命令延迟说起

> **文档范围与事实基准**：本文是五方异构工程圆桌（**GitHub Copilot + Claude Code + OpenAI Codex + Gemini CLI + Grok CLI**）全票推举的 **Top #1 架构决策专题**（参见路线图 [`docs/skydive-architecture-topics-roadmap.md`](./skydive-architecture-topics-roadmap.md)）。
>
> 在一次真实的桌面 2048 操作中，Copilot Skydive 用**单次模型响应**生成了 **40 条方向按键命令**，总计仅消耗 **124 个输出 Token**；首个文本 Token 到达后仅 **34.0 ms** 客户端便分派了第 1 条按键；当云端模型结束生成（`response.done`）时，已有 **28 条按键（70%）在 macOS 上执行成功**。这引出了一个比「纯文本和 JSON 谁更短」深刻得多的问题：**当模型还在思考后续动作时，计算机为什么必须停下来等它把一整段 JSON 说完？**
>
> - **源码复核基准（2026-12-24）**：`ZhaoChaoqun/Copilot-Skydive` `origin/main`（`0eb52fc`，76 个核心 Swift 文件）。
> - **真机遥测依据**：本地真机完整会话日志 `5f1ef3af/events.jsonl`（`gpt-6.1-terra`，`reasoning.effort = none`，`schema_prompt_chars = 8,723`，42 次完成计费的 `terra.usage` 响应，44 组配对的 `protocol.ab_timing` 计时样本）。
> - **与姐妹文档的边界**：31 条原语分类与 `33→31` 裁剪历史请参阅 [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md)；L0–L3 解析状态机细节请参阅 [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md)；语音打断与 `RST_STREAM` 回滚请参阅 [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md)。本文聚焦于 **协议选型本身的架构决策论证、定量账本与反例边界**。

---

## 0. 核心判决：连续物理控制 vs RPC 事务模型

传统 JSON Function Calling（以及上层生态协议 MCP）天生为 **离散业务 RPC** 而生：

```text
Function Calling / MCP 的主场（低频 · 重事务 · 强结构回执）：
  查订单状态 / 创建日历会议 / 读写数据库 / 发起 GitHub PR / 调用企业 ERP API
```

而实时多模态桌面代理（Computer-Use Agent）面对的是一类本质不同的 **高频连续物理控制闭环**：

```text
Desktop Computer-Use 的主场（高频 · 短动作 · 随时可抢占）：
  观察屏幕 → 移动指针 → 点击 → 输入 → 短暂等待 → 连续按键
          → 同步流式旁白 / 原位视觉绘制 → 随时被用户语音打断 → 再观察纠偏
```

因此，协议选型的第一性原理优化目标不是「JSON 看起来有多规整」，而是：

> **单位时间内完成多少个正确、有效、可毫秒级中断的桌面动作，以及完成一次真实任务需要付出多少模型往返、输出解码与 TPM 账单。**

### 现行架构判决（`0eb52fc` 源码事实）

- **桌面高频内环**：采用面向行的裸文本 **`reply` Command DSL**（31 条正交原语，协议标签 `skydive_31`）。Azure `/openai/v1/responses` 请求体**不携带原生 `"tools"` 字段**（`Transport/TerraResponsesClient.swift:1638–1658`），并由集成测试硬性断言 `XCTAssertNil(bodies[0]["tools"])`（`swift/Tests/CopilotSkydiveTests/TerraDirectIntegrationTests.swift:925`）。
- **单行 JSON 兼容兜底**：同一解析器 `DesktopCommandSyntax.ReplyStreamParser` 原生兼容单行 `appAction` / `skydive_v1` JSON 对象（`DesktopControl/DesktopCommandSyntax.swift:1478,2210`），作为同执行器的格式兜底，无需另建第二套引擎。
- **外部业务外环（反例边界）**：桌面之外、带鉴权、需幂等审计或开放第三方动态发现的 SaaS/企业 API，**严格应交由 Function Calling / MCP 处理**，绝不应塞进 31 条桌面原语中。

### 六维架构决策总表

| 评估维度 | 裸文本 Command DSL（`reply`） | JSON Function Calling / MCP | 五方综合判断 |
|---|---|---|---|
| **1. 多步延迟与流水线重叠** | 完整首行 `\n` 即入 FIFO，解码与执行并发重叠（真机中位 `+33.35 ms` 派发） | 逐动作调用付 $N$ 倍 RTT；批量工具仍须定义增量边界与部分提交语义 | **DSL 在桌面高频连动中明显占优** |
| **2. Token 与 Schema 账本** | 消除独立 `tools[]` 定义（全部规则打包进 `8,723 chars` 可缓存前缀）；输出极密（`3.10 tok/动作`） | 稳定 `tools[]` 可部分受益于 Prompt Cache，但 Azure 仍按 `cached_tokens` 100% 扣 TPM；输出信封与 `function_call_output` 回声无法缓存 | **通用序列 DSL 占优；专用批量工具可比 DSL 更短（见 §2.3 反例）** |
| **3. 单流多路复用与亚行提交** | 单段 `output_text` 按 `\n` / `:` / `*** Begin Patch` 无损混排 5 类异构负载，可撤销视觉提前渲染 | `content` 与 `tool_calls` 通道割裂；未闭合 JSON 难以安全分离旁白、视觉预览与副作用 | **DSL 显著降低实时多模态 UI 协议复杂度** |
| **4. 错误恢复与物理中断** | 无 `call_id` 强配对债务；`RST_STREAM`、Fail-Fast 批中止与半行截断零死锁，Tier-3 一行纠偏 | `function_call` ↔ `function_call_output` 强制 1:1 `call_id` 闭环，中断/跳过易触发 HTTP 400 或污染墓碑 | **高打断桌面场景下 DSL 更健壮；静态参数强校验 FC 占优** |
| **5. SFT / RL 后训练亲和度** | 纯文本、无厂商锁死特殊 token、短序列动作程序、统一截图像素坐标 | 通用模型已深度微调 JSON FC 与 Strict Schema | **DSL 具潜在轨迹密度与迁移优势（严禁未验证即宣称已专项微调）** |
| **6. 开放生态与业务集成** | 封闭、精炼、正交的 31 原语集合，新增原语会抬高决策熵 | 动态工具发现、OAuth 权限边界、强类型嵌套对象与结构化回执 | **Function Calling / MCP 严格胜出** |

---

## 1. 维度一：多步延迟与流水线重叠——消除「1-Tool-Per-Turn 往返税」

### 1.1 先公平界定四个对照基线（不打稻草人）

讨论 Function Calling 的延迟，**不能只拿最弱的「逐动作串行调用」作靶子**。真实工程中至少存在四种方案：

| 对照基线 | 模型输出形式 | 最早执行边界 | 主要代价 |
|---|---|---|---|
| **方案 A：逐动作 Function Calling** | 每轮 1 个 `function_call` | 单工具完成 → 截新图 → 再次 LLM 推理 | $N$ 步动作付 $N$ 次多模态 TTFT 与 $N$ 张截屏 TPM |
| **方案 B：批量 Function Calling** | `execute_actions(actions: [...])` | 默认等整段 JSON 闭合校验；流式增量需自建 partial-JSON 状态机 | 提交粒度粗、单步中断与部分回执语义复杂 |
| **方案 C：单行 JSONL（`appAction`）** | 每行一个 `{"command":"..."}` | 单行 JSON 对象闭合 + `\n` | 保留行边界，但仍缴纳 JSON 键名/引号/转义税 |
| **方案 D：Skydive Command DSL（`reply`）** | 每行一个极简纯文本原语 | **完整首行 `\n` 即入 FIFO**；`ink text1` 在 `:` 后即可启动视觉入场 | 依赖严格客户端词法解析与运行时守卫 |

> **关键认知**：Function Calling 并非物理上禁止批处理或流式传输；DSL 真正的工程红利在于 **以极低协议复杂度，把「行边界提交 + 边解码边执行」变成零摩擦默认行为**。

### 1.2 流水线重叠的数学模型与时序

设单轮包含 $N$ 个可预测动作，首 Token 延迟为 $F$，第 $i$ 条命令解码耗时为 $D_i$，OS 执行耗时为 $E_i$，批末稳帧与观察耗时为 $O$：

- **等完整响应闭合后再执行（Batch-then-Execute）**：
  $$T_{\text{batch}} = F + \sum_{i=1}^{N} D_i + \sum_{i=1}^{N} E_i + O$$
- **逐行流式边解码边执行（Streaming Line-by-Line）**：
  $$\text{Ready}_i = F + \sum_{k=1}^{i} D_k, \qquad \text{Finish}_i = \max(\text{Ready}_i,\; \text{Finish}_{i-1}) + E_i, \qquad T_{\text{stream}} = \text{Finish}_N + O$$

当命令解码速度与 OS 执行节拍（如无修饰连按 `~25 ms/key`，`DesktopInput.swift:164–165`：`10 ms` 按下 + `15 ms` 抬起）同量级时，绝大部分执行时间被直接藏进模型解码窗口内：

```mermaid
sequenceDiagram
    participant M as gpt-6.1-terra (SSE)
    participant P as ReplyStreamParser
    participant E as DesktopSession FIFO
    participant OS as macOS Desktop

    M->>P: "hotkey spotlight\n"
    P->>E: 立即入队 hotkey
    E->>OS: 发送 Cmd+Space (打开 Spotlight)
    M->>P: "sleep 250\n"
    P->>E: 排队 sleep 250
    M->>P: "text Notes\n"
    P->>E: 排队 text（前挂 350ms Spotlight 焦点核验）
    M->>P: "press enter\n"
    P->>E: 排队 press enter
    Note over M,OS: 模型仍在吐第 3–4 行时，Spotlight 已在屏幕上弹出
    E->>OS: 校验 com.apple.campo 窗口可见 → 输入 Notes → 回车
    OS-->>M: 批末稳帧截图 + 执行回执
```

源码锚点：`DesktopControl/DesktopCommandSyntax.swift:2100–2158`、`Skydive/DesktopSession.swift:3364–3475`、`Skydive/AdaptiveWaitController.swift:104–130,309–340`。

### 1.3 真机定量证据一：44 组响应配对延迟（`5f1ef3af/events.jsonl`）

在真实会话 `5f1ef3af` 中，42 次完成计费响应里有 **37 次（88.1%）为单轮多行动作批**。对全部 **44 组配对** `protocol.ab_timing` 事件逐响应计算 `first_command_dispatch_ms - first_token_ms` 后取分位数（P90 采 nearest-rank 口径）：

| 计时指标（`5f1ef3af`，`TelemetryLogger.swift:162–176`） | 样本数 $n$ | P50 | P90 | 含义 |
|---|---:|---:|---:|---|
| 请求发出 → 首文本 Token（`first_token_ms`） | 44 | `1,975.75 ms` | `2,295.6 ms` | 端到端主瓶颈在云端多模态 TTFT |
| 请求发出 → 首命令分派（`first_command_dispatch_ms`） | 44 | `2,058.25 ms` | `2,377.8 ms` | 模型首字吐出后极速启动物理执行 |
| **逐响应差值：首 Token → 首命令分派** | **44** | **`33.35 ms`** | **`233.3 ms`** | **首行命令极短，几十毫秒即过 `\n` 派发** |
| 其中首命令为 `press` 的子集 | 19 | **`17.0 ms`** | **`47.6 ms`** | 单键原语仅 ~3 tokens，几乎零解码排队 |

典型真机单轮实录对比（均为单次 LLM RTT）：

| 真机步骤（`5f1ef3af`） | 原始模型输出（`assistant.raw_wire`） | 输出 Token | 首 Token → 首命令派发 / 视觉里程碑 | 若按方案 A 逐动作 FC 的最小代价 |
|---|---|---:|---|---|
| **Turn 1 · 启动 Teams**（L15–20） | `我来打开 Teams 并给你自己发消息。hotkey spotlight\nsleep 250\ntext Microsoft Teams\npress enter` | 51 | 旁白 `+18.6 ms` 上屏；因首行无换行粘连，首命令在 `+527.5 ms` 派发 | 4 次多模态 RTT（`~7.2s`）+ 4 张截屏 |
| **Turn 1 · 点击入口**（L40–46） | `move 1042,28\nclick` | 13 | **`+33.3 ms`**（`1,883.0 → 1,916.3 ms`）开始移鼠 | 2 次 RTT（`~3.6s`） |
| **Turn 1 · 发送消息**（L83–90） | `move 508,527\nclick\ntext 晚上好\npress enter` | 21 | **`+12.7 ms`**（`1,831.9 → 1,844.6 ms`）开始移鼠 | 4 次 RTT（`~7.2s`）+ 4 张截屏 |
| **Turn 1 · 视觉答复**（L105–111） | `ink text1 white 10 600,560:已给你自己发送“晚上好”。\nstop` | 27 | `+192.9 ms`（`1,824.4 → 2,017.3 ms`）派发（执行本身仅数毫秒） | 需拆分文本模态 + 额外结束工具调用 |

### 1.4 真机定量证据二：T13 实录——40 条按键中 28 条（70%）在模型说完前已完成

直接对账 `5f1ef3af/events.jsonl` 第 `734–782` 行（Turn 13，2048 连续方向操控）：

| 日志行 | 事件名 | 实测值 | 说明 |
|---:|---|---|---|
| `734` | `ws.event` (`response.created`) | Turn 13 开始 | 单次 Responses SSE 响应 |
| `736` | `protocol.ab_timing` (`first_token`) | `3,296.7 ms` | 收到首个文本 Token |
| `737` | `protocol.ab_timing` (`first_command_dispatch`) | `3,330.7 ms` | **首 Token 后仅 `+34.0 ms`** 分派第 1 条 `press left` |
| `738` | `turn.ttf_action` | `3,389.8 ms` | 首个外部 OS 动作落地里程碑 |
| `739–766` | `tool.call` (`press`, `ok: true`) | **已成功执行 28 次** | 累计记录执行耗时 **`810.0 ms`** |
| `767` | `terra.usage` | **124 output tokens** | 输入 `21,889`（缓存命中 `20,691`，**94.5%**） |
| `768` | `ws.event` (`response.done`) | 模型生成结束 | 此时 **28 / 40（70.0%）** 动作已执行完毕 |
| `769` | `assistant.raw_wire` | `419 bytes`（40 行 `press`） | 平均 **`3.10` output tokens / 动作** |
| `771–782` | 剩余 `tool.call` (`press`, `ok: true`) | 补完剩余 **12 次** | 40 条总记录执行耗时 **`1,135.9 ms`** |

横向汇总该会话中**全部 12 次纯 40 条方向键响应**（不含首行带 `clear`、消耗 `126` tokens 的 L258 批次）：
- 共生成 **`480` 条**方向命令，12 批输出用量**全部精确等于 `124` output tokens**；
- 在各自 `response.done` 到达之前，共有 **`217 / 480`（45.2%）** 条按键已经执行成功并落盘日志（若含 L258 共 13 批则为 `234 / 520 = 45.0%`，其中 L407 在第 4 步触发看门狗提前急停）。

> **严谨口径声明**：`810.0 ms` 是模型结束前已落盘的 28 条动作执行时长之和，用于实证「解码与 OS 执行大幅重叠」的物理事实；不应直接将其等同为相对任意 Function Calling 实现节省的绝对墙钟时间（同时这组数据来自含用户打断的游戏连续操控任务，用于衡量流水线重叠度，不代表游戏通关率）。

---

## 2. 维度二：Token 与 JSON Schema 税——拆清三本账

工程界常把「DSL 省 Token」说得过于笼统，甚至错误宣称「DSL 零 Schema 成本」。五方圆桌坚持**拆清三本独立账本**：

```text
总输入 = 静态协议/工具定义（可缓存前缀） + 动态截图上下文 + 对话历史 + 环境回执
总输出 = 动作参数 + 序列化包装信封 + 自然语言旁白
TPM 消耗 = (未缓存输入 + 已缓存输入 × 100%[Azure 口径]) + 预占/实际输出
```

### 2.1 输入账本：Prompt Cache 能抵消费用与 TTFT，但抵消不了 Azure TPM 税

- **DSL 也有提示词成本**：Skydive 将 31 条命令语法、34 个 Symbolic HotKeys、坐标与绘图度量、示例以及 VFS 记忆规则统一编排在静态 Tier-1 System Prompt 中（`SkydiveSystemPrompt.swift:191–315`）。真机 `5f1ef3af` 全程 88 条 `protocol.ab_timing` 均稳定记录 **`schema_prompt_chars = 8,723`**（`DesktopSession.swift:479`），首轮总输入含首张截图仅 `3,489` tokens，整场 42 轮加权 Prompt Cache 命中率达 **`90.21%`**（`709,229 / 786,210`）。
- **Function Calling `tools[]` 的真实税负**：即便把 31 个桌面原语写成精简的 Strict JSON Schema，仅 4 个不含任何自然语言描述的极简工具（`move`/`click`/`text`/`press`）就占 **`665 bytes`**；完整 31 个工具（含 `ink` 11 画笔、`canvas` 7 子动作、颜色/字体/方向枚举与 `description`）通常膨胀至 `4,500–7,500` tokens。
- **决定性分水岭**：如果只看单价与 TTFT，稳定不变的 `tools[]` 同样可进入 Prompt Cache；**但在 Azure OpenAI 的限流计费模型下，`cached_tokens` 仍 100% 计入 TPM 配额**。一个 20 步视觉任务中，多出 `~4,500` 个前缀 Schema Token 就会在 20 轮内白白多烧 **`+90,000 TPM`**，直接把单用户推向 HTTP 429。
- **隐藏的输入税——废弃动词熵**：`DesktopCommandSyntax.retiredLegacyVerbs`（`DesktopCommandSyntax.swift:27–33`）显式封禁了 27 个复合/历史动词（如 `open_app`、`drag`、`type_submit`、`vfs_write`、`recall_screen`），防止它们在前缀长度与模型策略决策熵上征收永久税。

### 2.2 输出账本（无法缓存，直击解码耗时）与历史回声税

输出 Token **每轮必付、无法缓存、且每多 1 个 Token 就多一拍自回归解码时间**。在 `5f1ef3af` 的 42 轮实录中，DSL 输出 Token 分布极为紧凑：**最小值 `7`、中位数 `29.0`、最大值 `361`**（让 PR #62 的 `max_output_tokens = 1024` 绰绰有余）。

此外，Function Calling 在下一轮还必须为每一个 `call_id` 回传一条 `function_call_output` 结构化信封；在 20 步连续任务中，这些结构化回执会通过多轮历史三角累加继续放大输入与 TPM。

### 2.3 可复算序列化实验（含诚实反例）

#### 实验 A：4 步典型交互（取自 `SkydiveSystemPrompt.swift:245–248`）

```text
# Command DSL（51 UTF-8 bytes）
move 640,90
click
text quarterly report
press enter
```

对比语义等价的通用 JSONL（`{"command":"move","x":640,"y":90}\n...`）与通用批量 JSON（`{"actions":[...]}`），以及带 `type`/`call_id`/`name`/`arguments` 的完整 4 调用 `function_call` 信封：

| 编码格式 | UTF-8 字节数（不含尾换行） | 相对 DSL 倍数 | 相对 DSL 字节增减 |
|---|---:|---:|---:|
| **Command DSL（`reply`）** | **51 bytes** | **1.00×** | 基准 |
| 单行 JSONL（`appAction`） | 132 bytes | 2.59× | DSL 减少 **61.4%** |
| 通用批量 JSON 参数（`{"actions":[...]}`） | 146 bytes | 2.86× | DSL 减少 **65.1%** |
| 4 个完整 `function_call` 信封（以 4 步启动实测 50 字符对比 373 字符为例） | ~370+ bytes | ~7.5× | 信封膨胀 7 倍以上 |

#### 实验 B：T13 真实 40 条方向键序列（含诚实反例！）

| 编码格式（同一条 T13 40 键序列） | UTF-8 字节数 | 相对 DSL 倍数 | 说明 |
|---|---:|---:|---|
| **Command DSL（逐行 `press left` 等）** | **419 bytes** | **1.00×** | 真实 Terra 用量 **`124` output tokens**（`3.10 tok/动作`） |
| 单行 JSONL（40 行 `{"command":"press","key":"..."}`） | 1,299 bytes | 3.10× | DSL 减少 **67.7%** |
| 通用批量 JSON（`{"actions":[...]}`） | 1,313 bytes | 3.13× | DSL 减少 **68.1%** |
| **反例：专用批量工具 `{"keys":["left",...]}`** | **270 bytes** | **0.64×** | **反而比通用 DSL 少 35.6% 字节！** |

> **这个反例的价值极大**：如果你为某一特定任务量身定制专用批量工具（如 `press_sequence`），紧凑 JSON 数组完全可以比逐行 DSL 更短。**但是一旦你需要在这个批量工具里支持中途停止、单步错误归属、前台焦点变化拦截、与其他动作（`move`/`sleep`/`ink`）交错编排，以及局部成功回执，这个批量工具就会迅速膨胀成另一套自定义指令语言与解释器**——反而不如统一且正交的 31 原语 DSL 干净。

> **口径严守（不把字节比直接写成 Token 比）**：上述 `61.4%–68.1%` 均为严格可复算的 **UTF-8 字节缩减**；真实 40 步动作在 `gpt-6.1-terra` 上实测 `124` output tokens。**由于仓库尚未跑通同一模型、同一任务下的原生 Function Calling 双臂对照实验，本文不沿用早期文档「节省 60%–75% 生成 Token」的未经双臂实测数字**（详见 §7 纠偏表与四臂 Bake-Off 设计）。

---

## 3. 维度三：单流语义级增量提交与 `ink text1` 冒号亚行流式渲染

支持流式传输并不是 DSL 的专利——现代 Responses API 也能流式推送 `response.function_call_arguments.delta`。**Command DSL 真正难以被 JSON Tool Calling 优雅复刻的，是把「不同副作用等级的 5 类异构语义」塞进同一条文本流，并各自赋予最优提交边界**：

| 流内语义通道 | 帧定界符 / 识别条件 | 最早可消费时机 | 是否允许外部副作用 | 对应核心实现 |
|---|---|---|---|---|
| **1. 自然语言旁白** | 非命令前缀的普通文本行 | **换行前亚行预览**（扣留尾部命令歧义前缀） | ❌ 仅可撤销底部胶囊 | `DesktopCommandSyntax.classifyPartialLine` (`:1901`) |
| **2. 屏幕原位答复（`ink text1`）** | 合法头 + 冒号 `:` | **冒号到达即刻启动 265ms 液态入场并逐字渲染**（经 FIFO 屏障校验） | ❌ 仅可撤销屏幕墨水预览 | `parsePartialInkText1` (`:1858`) + `canStreamInkText1PreviewNow` (`DesktopSession.swift:3081`) + `InkTextPillAnimation.swift:92–148` |
| **3. 桌面操控动作** | 完整合法命令行 + `\n` | **仅完整行提交后入 FIFO** | ✅ 真实 OS 键鼠 / 标注 | `ReplyStreamParser.feed` (`:2100–2158`) + `drainPendingCommands` (`DesktopSession.swift:3390`) |
| **4. 长期记忆补丁** | `*** Begin Patch` … `*** End Patch` | 整块闭合 + 路径白名单校验后异步落盘（不阻塞动作 FIFO） | ✅ 沙箱 VFS 文件写入 | `ReplyStreamParser` (`:2143–2158`) + `ApplyPatchProcessor.swift` |
| **5. 终止控制符** | `stop` / `hangup` 完整行 | **入队瞬间置 `terminationQueued = true` 封锁后续一切流项** | 🛑 终止控制 | `DesktopSession.swift:3371–3380`（PR #66） |

核心设计哲学只有一句话：

> **可撤销的视觉反馈可以越过换行边界提前上屏，不可撤销的桌面物理副作用必须死守有效提交边界。**

例如模型吐出同一段文本流：

```text
我找到需要修改的位置了。
move 420,260
click
ink text1 white 12 480,320:这里填写项目名称。
stop
```

- 在 JSON Tool Calling 下，模型必须在 `content` 与 `tool_calls` 字段间来回切换；且因为 JSON 字符串对双引号 `\"`、反斜杠 `\\`、换行 `\n` 的强制转义，往 `text` 命令输入代码/路径、或在 `*** Begin Patch` 里输出多行 diff 时极易出现转义截断。
- 在 `reply` DSL 下，`canStreamInkText1PreviewNow()`（`DesktopSession.swift:3081–3095`）精确拦截前序尚未执行的 `.ink` / `.annotationsClear` / `.canvas` / 观察类命令，避免亚行预览抢跑覆盖画布；同时 `unwrapDecoratedCommandCandidate`（`:2255`）与 `splitInlineProseAndCommand`（`:236`）可自动挽救弱推理档位偶发的 Markdown 反引号或无换行粘连（例如真机 `5f1ef3af` L20 的 `我来打开 Teams 并给你自己发消息。hotkey spotlight` 与 L130 的 `给你画一朵花。canvas open title "一朵花" 270,80,790,530`）。
- **诚实记录的实测边界**：粘连在同一行的命令无法提前预执行，必须等该行结束切分后才能派发（这也是 L15–17 首命令派发滞后于首字 `527.5 ms` 的直接原因）；而 JSON 只要漏掉一个引号或花括号，整批工具调用便会直接解析雪崩。

---

## 4. 维度四：错误恢复、物理中断与自愈协议（无锁 Tier-3 vs `call_id` 死锁）

先看一个极其朴素却直击要害的事实：

```json
{"command": "click"}
```

这条工具调用 **100% 满足 Strict JSON Schema**——但它依然可能点在一个 50 毫秒前刚弹出、盖住目标按钮的系统弹窗上。

### 4.1 桌面 Agent 面临的五类错误：Strict Schema 只覆盖不到一类

| 错误类型 | 典型场景 | Strict JSON Schema 能否解决？ | Copilot Skydive 运行时机制与源码锚点 |
|---|---|---|---|
| **1. 语法与参数错误** | 非法坐标、缺参数、调用已淘汰动词 | 部分可解决（约束字段类型与枚举） | 严格词法校验 + `retiredLegacyVerbs` + Tier-3 `errorUsageHint`（`SkydiveSystemPrompt.swift:433`） |
| **2. 输入状态机错误** | 按住 `Cmd` 时直接 `text` 输入文本 | ❌ 无法感知 OS 实时按住态 | `CommandExecutor` 强制 `release`-first 守卫（`DesktopInput.swift:226–252,790,847`） |
| **3. 环境突变错误** | 模型思考期间用户切屏或显示器热插拔 | ❌ 无法感知物理屏幕变化 | `DisplayFrameFence` 代际围栏（`MultiDisplayCoordinator.swift:62–155,436`） |
| **4. 批内失效 / 焦点漂移** | 连发 40 键途中前台 App 突然切走 | ❌ 整批参数在生成时均合法 | `RapidPressBurstWatchdog` 秒停剩余队列（`RapidPressBurstWatchdog.swift:11,136–161`） |
| **5. 业务终态未完成** | 开了名为「一朵花」的空画布却没画花 | ❌ 画布创建调用本身完全成功 | 续跑仲裁 `shouldContinueAfterResponse`（`DesktopSession.swift:3950–4053`，PR #66）+ 视觉终态核验 |

### 4.2 Function Calling 的 `call_id` 强配对状态机死锁

在 Responses / Chat Completions 协议中，模型每发出一个 `function_call(call_id)`，上下文就**强制要求**客户端在下一轮严格回填对应的 `function_call_output(call_id)`。但在高频实时桌面场景下，以下四种事件是**常态而非异常**：

1. **语音抢话（Barge-in）**：SSE 流刚吐出 2 个 `tool_call` 时触发 HTTP/2 `RST_STREAM` 撤流；
2. **双击 `Esc` 物理急停或人类接管**：`PhysicalInputMonitor` 在批内第 2 步立刻终止执行；
3. **Fail-Fast 批中止**：4 步批处理在第 2 步触发焦点漂移或 `release`-first 错误，主动丢弃第 3–4 步；
4. **`response.incomplete` 网络/长度截断**：最后一个工具调用残缺。

在 Function Calling 下，客户端只要漏填任何一个已登记或中途跳过的 `call_id`，下一轮 API 就会直接返回 **`HTTP 400: No tool output found for function call`** 把整条会话链打崩；客户端被迫合成大量伪造的 `"cancelled"` / `"skipped"` 墓碑输出塞进历史上下文，持续污染模型注意力与缓存。

### 4.3 Command DSL 的无锁自愈与真机 Fail-Fast 实证

因为裸文本命令行不存在协议级 `call_id` 绑定债务，Copilot Skydive 的错误恢复被压缩成极其简洁的闭环：

- **中途撤流零债务**：直接 `RST_STREAM` + `rollbackInFlightResponseItems`（`TerraResponsesClient.swift:1536`）回滚未提交尾部；
- **半行截断零污染**：`response.incomplete` 时调用 `discardIncompleteTrailingBuffer()`（`DesktopCommandSyntax.swift:2160`）直接丢弃残缺尾行，已完整落地的合法动作不受影响；
- **批内 Fail-Fast + Tier-3 精准纠偏**：一旦单条失败或看门狗触发，立即置 `abortedBatchOnError = true`（`DesktopSession.swift:3671`）清空剩余待执行队列，由 `shouldContinueAfterResponse`（`:3950`）自动续轮，并在下一轮 Tier-2 头部注入 `Command errors:`（`:4434`）与一行精炼用法提示（如 `"Use release before text when any keys or modifiers are held."`）配一张最新真实截图，模型一眼即可换路自愈。

**真机 Fail-Fast 实证**（`5f1ef3af/events.jsonl:415`）：

```json
{
  "turn": 5,
  "name": "rapid_press_burst.aborted",
  "reason": "foreground_app_changed",
  "executed_steps": 4,
  "aborted_steps": 11
}
```

模型生成的方向键序列语法 100% 合法，但执行到第 4 步时前台应用发生切换，客户端运行时行使最终否决权，瞬间丢弃剩余 11 步未执行按键——没有把 11 次按键误打进新切出的窗口，也不必为这 11 条被弃置动作伪造 11 条 `function_call_output` 墓碑。

这也指向一个跨越具体编码格式的**三层解耦原则**：

```mermaid
flowchart LR
    W["线协议 Wire Format<br/>(Command DSL / JSONL / Function Calling)"] --> AST["统一规范 Command AST<br/>(SkydiveAppEvent.Command · 31 原语)"]
    AST --> G["执行前物理状态守卫<br/>(release-first · DisplayFence · Spotlight锁 · Watchdog)"]
    G --> EX["离主线程桌面执行器<br/>(CommandExecutor · VirtualInput.performOffMain)"]
    EX --> V["独立视觉与终态验证<br/>(Post-Action 稳帧截图 · AX · Eval)"]
    V -->|"未达终态 / 诊断非空"| R["Tier-2 反馈 + Tier-3 纠偏 → 续轮重规划"]
    R --> W
```

**可以替换最左侧的序列化协议，但绝不能省略中间的运行时守卫与最右侧的终态验证。**

---

## 5. 维度五：SFT / RL 后训练亲和度（严分「格式事实」与「待验证假设」）

关于模型后训练（Post-training），五方圆桌特别强调**学术与工程诚实**：

> **事实边界声明**：在 `origin/main`（`0eb52fc`）中，我们可以确证的是 Skydive 的 31 条 Prompt 契约、客户端流式解析器以及 `gpt-6.1-terra` 的真机执行轨迹；**我们没有任何内部训练证据可以断言 `gpt-6.1-terra` 专门针对这套 31 条文本行做过私有微调**。因此，本节只陈述**格式层面的结构性亲和事实**，并将训练收益列为可验证的假设与数据契约。

### 5.1 紧凑裸文本 DSL 的结构性亲和优势

1. **零厂商锁定的通用文本续写**：动作即普通 UTF-8 文本行，不依赖特定推理服务商的私有 tool-call 特殊控制 token。更换基座模型时，只需迁移稳定的 Tier-1 前缀语法，不与特定 API 的工具协议强耦合。
2. **高密度动作轨迹与正交概率质量**：每条原子键鼠操作仅 3–6 tokens（T13 实测 `3.10 tok/动作`）；删掉 27 个近义复合宏后，策略概率质量高度集中在正交原子上（`move` + `click`、`hold` + `move` + `release`），在相同上下文窗口内可容纳更长的 `Observation → Action Script → Observation` 轨迹，在 RL 阶段有利于缩短 Credit Assignment 路径、降低策略梯度方差。
3. **统一坐标与零模式切换摩擦**：全部点击、标注、画布共享同一套截图像素格，旁白、动作、墨水与 VFS Patch 共享同一文本 token 分布，避免模型在自然语言解码与严格 JSON Constrained Decoding 之间反复切模式；配合锁定 `reasoning.effort = none`（`TerraResponsesClient.swift:1360–1367`），把延迟预算全部让给动作吞吐。

### 5.2 反方假设（不可忽视的现实权衡）

- 通用前沿大模型已接受海量 JSON Function Calling 与 Strict Structured Output 后训练，天然擅长遵守 JSON Schema 约束；
- 自定义纯文本 DSL 需要更清晰的 Tier-1 Few-Shot 示例来稳定边界格式（如 `ink text1` 冒号语法与禁止单行粘连）；
- 更长的开环动作批在提升吞吐的同时，也会放大相邻错误动作的相关性（必须依赖客户端 Watchdog 与 Fail-Fast 兜底）。

### 5.3 建议面向未来的 AST 中心后训练数据契约

为避免未来的高质量桌面轨迹资产被任何单一线协议锁死，建议以规范化 **Command AST** 为唯一事实源同时渲染多协议视图：

```json
{
  "observation_id": "frame_023",
  "goal": "在搜索框输入指定内容并提交",
  "action": { "kind": "press", "key": "enter" },
  "wire_dsl": "press enter",
  "wire_json": { "command": "press", "key": "enter" },
  "execution_ok": true,
  "screen_changed": true,
  "goal_verified": true,
  "next_observation_id": "frame_024"
}
```

---

## 6. 维度六：诚实反例与架构边界——什么时候 Function Calling / MCP 严格更优？

好的架构文档必须诚实划清边界，避免把特定场景下的最优解神化为放之四海而皆准的宗教。

先厘清三个常被混为一谈的层次：
- **Command DSL**：面向连续动作的紧凑**表达语言**；
- **Function Calling**：模型输出结构化工具调用的**推理接口机制**；
- **MCP（Model Context Protocol）**：跨系统工具、资源发现与安全调用的**开放生态协议**。

三者并不互斥，完全可以正交组合。下表给出明确的工程选型分界线：

| 典型业务与交互场景 | 推荐协议 | 为什么必须这样选 |
|---|---|---|
| 高频键鼠、拖拽、游戏/设计软件连续步进 | **Command DSL** | 动作严格串行 FIFO、亚行/行级低延迟、高频可打断、与截图共用像素网格 |
| 屏幕实时 `ink` 标注、白板矢量绘图 | **Command DSL** | 冒号后即可流式入场预览，零 JSON 转义，几何参数扁平简洁 |
| 过程旁白 + 视觉答复 + 本地动作同流交错 | **Command DSL** | 同一条文本流内直接仲裁呈现与副作用屏障 |
| 查询订单、库存、数据库或权威指标 | **Function Calling / MCP** | 存在权威结构化数据源；用 GUI 点屏幕查库既慢又脆弱 |
| 创建日历会议、修改 CRM/工单业务对象 | **Function Calling / MCP** | 需要深层嵌套参数、枚举强约束、幂等键与权威结构化回执 |
| 企业知识检索、多系统跨应用 API 工作流 | **MCP + Function Calling** | 几十到上百个第三方工具需运行时动态发现、标准化 OAuth 鉴权与审计日志 |
| 同一重复业务批量处理数百条记录 | **专用批量 API / Function Calling** | 直接走结构化批量接口，避免无意义的 GUI 物理模拟 |
| 高风险付款、删除生产数据、外部审批提交 | **受控业务 API + 显式授权** | 权限隔离、服务端校验与不可抵赖审计必须独立于模型输出文本格式 |
| 仅稳定支持 JSON 输出的特定基座模型 | **已有单行 `appAction` JSON** | 直接复用现有 `ReplyStreamParser` 兜底通道，无需另起执行器 |

> 仓内两处现成印证：`vfs_read`/`vfs_write` 已退休并改为流内 `*** Begin Patch`；`recall_screen` 已退休并交由客户端水线自动管理——说明只要属于本地低延迟闭环，即便「长得像工具」，Skydive 也没有将其做成原生 `function_call`。

### 推荐长期演进架构：双执行平面（Future Evolution）

> **状态标注**：以下双执行平面为面向未来的长期演进架构建议，**并非 `0eb52fc` 当前已落地实现**（当前版本专注桌面内环）。

```mermaid
flowchart TD
    U["用户语音 / 文本目标"] --> M["多模态推理模型"]
    M --> R{"执行平面路由"}

    R -->|"必须经由视觉界面与连续物理操控"| DSL["热路径：Streaming Command DSL<br/>（31 正交原语 · 行级流式 · FIFO）"]
    R -->|"已有权威、可鉴权、可审计业务接口"| FC["业务面：Function Calling / MCP<br/>（动态工具发现 · Strict Schema · OAuth）"]

    DSL --> E["本地 Desktop Executor<br/>（Off-Main CGEvent · 液态玻璃浮层）"]
    FC --> API["MCP Server / Enterprise Business API"]

    E --> V["截图 / AX / 物理终态"]
    API --> S["结构化结果 / Idempotency Receipt"]

    V --> J["统一目标终态验证器"]
    S --> J
    J --> M
```

一句话路由准则：

> **当任务必须通过人类眼睛看见的界面去完成时，优先走桌面 Command DSL；当系统已经提供可靠、授权明确、可审计的语义 API 时，绝不绕道去点 GUI，直接走 Function Calling / MCP。**

---

## 7. 下一步可证伪实验（四臂 Protocol Bake-Off）与历史表述纠偏

### 7.1 现行埋点盘点与四臂对照实验设计

源码中 `Config/TelemetryLogger.swift:162–176` 已埋设 `protocol.ab_timing`（含 `stage`、`command_protocol`、`schema_prompt_chars`、`first_token_ms`、`first_command_dispatch_ms`），`swift/Tests/CopilotSkydiveTests/Protocol32AndSystemPromptTests.swift:1174–1199` 也覆盖了埋点契约测试。**但 `DesktopSession.swift:2980,3466` 目前固定上报 `"skydive_31"`，尚未开展跨协议真机双臂/四臂实测。**

为让本文的核心论断保持**完全可证伪**，建议执行如下 **四臂 Protocol Bake-Off**：

| 实验臂 | 线协议 | 核心对照问题 |
|---|---|---|
| **Arm A** | 现行纯文本 `reply` Command DSL | 生产基线 |
| **Arm B** | 紧凑单行 JSONL（`appAction` / `skydive_v1`） | 保持行级流式不变，纯隔离 JSON 序列化格式成本 |
| **Arm C** | 原生 Function Calling（31 工具，允许单响应多调用） | 验证原生工具协议在真实模型亲和度、TPM 与中断下的综合表现 |
| **Arm D** | 单个 `execute_actions(actions: [...])` 批量 Function Calling | 验证批量工具能否抵消 31 工具 Schema 与往返成本 |

- **受控条件**：共享同一模型部署/区域/`reasoning.effort = none`、同一初始截图与任务、同一底层 Command AST 与执行器、相同安全守卫与终态验证规则，分别测冷缓存与热缓存；建议覆盖 **8 个 Audio Fixture 场景 × 4 协议 × 10 次随机交叉 = 320 次配对实验**。
- **核心验收指标（11 项）**：`time_to_first_valid_action`、`time_to_first_effect`、`time_to_first_meaningful_visual`、`actions_before_response_done`、`output_tokens_per_effective_action`、`uncached_input_tokens_per_task`、`model_roundtrips_per_success`、`parse_error_rate`、`wrong_target_rate`、`post_cancel_action_count`、`verified_success_per_dollar`。
- **协议迁移触发门禁**：若未来某代原生多模态模型的专用 Computer-Use 动作 token 能够在不牺牲中断安全性与语义混排的前提下，使「首个可执行增量的 P50 延迟」稳定低于当前「首行 `\n` + `25 ms` 注入」，且单位成功任务综合成本更优，则应果断切换；**在此之前，保持 `reply` Command DSL 作为桌面热路径基准协议**。

### 7.2 对仓内早期文档四项偏绝对表述的显式纠偏

为维持 Copilot Skydive 架构文档库的高工程可信度，五方圆桌明确记录以下四处表述校准（后续更新旧文档时同步收敛）：

| 早期偏绝对的说法 | 校准后的严谨工程表述 |
|---|---|
| 「Function Calling 必须一个动作一次 LLM 往返」 | **逐动作串行编排**会产生 $N$ 倍 RTT；批量工具与多工具调用可以缓解往返，但会引入增量提交、局部中止与 `call_id` 状态机复杂度 |
| 「Command DSL 零 Schema 成本」 | Skydive **不发送独立 `tools[]` JSON Schema**，但 31 原语协议仍占用 `8,723 chars` 的静态 Tier-1 System Prompt（高度可缓存，且避开了更大规模 `tools[]` 的 TPM 放大） |
| 「DSL 比 JSON Tool Call 节省 60%–75% 生成 Token」（原见 `streaming-command-interpreter-architecture.md:137`） | 在两个代表性序列中，DSL 相对通用 JSONL / 批量 JSON 减少 **`61.4%–68.1%` UTF-8 字节**，40 步真机实测 `124` output tokens（`3.10 tok/动作`）；**同模型双臂真实 Token 节省比例待四臂 Bake-Off 实测确认**，且专用批量工具在纯字节密度上可反超通用 DSL |
| 「DSL 天然更符合 `gpt-6.1-terra` 后训练」 | 统一正交行协议具备明确的格式级轨迹密度与零厂商锁定优势，但**当前仓库源码无法证明目标模型已针对这 31 条命令做过专项微调** |

---

> **系列文档导航**：[`skydive-architecture-topics-roadmap.md`](./skydive-architecture-topics-roadmap.md) · [`dsl-design-and-33-to-31-evolution.md`](./dsl-design-and-33-to-31-evolution.md) · [`streaming-command-interpreter-architecture.md`](./streaming-command-interpreter-architecture.md) · [`barge-in-and-sse-interruption-architecture.md`](./barge-in-and-sse-interruption-architecture.md) · [`cascaded-asr-llm-vs-voice-live-architecture.md`](./cascaded-asr-llm-vs-voice-live-architecture.md) · [`multi-agent-roundtable-ai-best-practices.md`](./multi-agent-roundtable-ai-best-practices.md)
