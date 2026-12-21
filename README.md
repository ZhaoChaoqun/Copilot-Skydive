# copilot-skydive

一个 Skydive 风格的 macOS 电脑操作 agent：**语音输入 → gpt-realtime-2.1 决策 → 本地定位 → CGEvent 执行 → 浮层输出**。
独立运行（`copilot-skydive voice`），也可作为 MCP server 接入 GitHub Copilot。

## 快速开始（语音 + 浮层）

```bash
uv run copilot-skydive voice            # 直接说话；右上角浮层显示你说的话、进度和答案；■ 停止
uv run copilot-skydive voice --audio-file q.pcm --once   # 用 PCM16/24kHz 音频文件代替麦克风（自测）
uv run copilot-skydive task "在计算器里用鼠标算 123×45"   # 文本任务模式
uv run copilot-skydive telemetry --last 3                # 各环节耗时 p50/p90、每轮拆解
```

宿主 App 需要：录屏与系统录音、麦克风、**系统与 App 保护覆盖**（新版 macOS 中“辅助功能”的名称；
从 Claude 运行时宿主是 `~/Library/Application Support/Claude-3p/claude-code-fixed/a/claude.app`）。

## 架构（对照 Skydive 逆向结论）

| Skydive 原版 | 本项目 |
|---|---|
| WebRTC 上行 H.264 屏幕 + Opus 语音 | Realtime WebSocket，逐帧 `input_image`（Realtime 不收视频），只保留最近 2 帧 |
| 服务端模型直接下发像素坐标命令 | 模型只描述目标（`target`），由定位层给出坐标 |
| `DesktopControl`（CGEvent 注入） | `desktop.py`（CGEvent，Unicode 输入，缓动指针） |
| `ComputerUseAllowForbiddenTargets` | `safety.py`（同一份 Bundle ID 名单 + Secure Input 检测） |
| `UserInputInterruption` | 用户移动鼠标即中断 |
| `inspect`（AX 树） | `local_ground.py`：AX 树 + Apple Vision OCR 精确标签匹配 |

定位顺序：AX/OCR 精确匹配（本地 ~0.3s）→ **Holo-3.1-4B（本地 MLX 4bit，~0.66s）** → gpt-5.4（~3.3s，兜底）。
由 `SKYDIVE_GROUNDER=holo:mlx-community/Holo-3.1-4B-4bit,chat:gpt-5.4` 配置（逗号分隔即回退链）。

## 实测（合成截图点按钮）

| 方案 | 命中 | 定位耗时 |
|---|---|---|
| gpt-realtime-2.1 直接报坐标 | 1–3/8 | 0 |
| + 坐标网格 | 5/8 | 0 |
| gpt-5.4 二段定位（单次） | 32/32，误差 ~1px | p50 3.3–3.5s |
| **Holo-3.1-4B MLX 4bit（M5 Pro 本机）** | **32/32（文字 16 + 纯图标 16），误差 4–13px** | **p50 0.66s** |
| AX/OCR 精确匹配 | 16/16（仅有文字的目标） | ~0.08–0.35s |
| Set-of-Mark（编号框 + realtime 选编号） | 16/16（含纯图标） | 无额外调用 |

复现：`scripts/holo_bench.py`、`scripts/grounding_probe.py`、`scripts/grounder_probe.py`、`scripts/som_probe.py`、`scripts/sim_e2e.py`。

## 安装

```bash
uv sync
# 首次使用 Holo 会自动从 Hugging Face 下载 ~2.8GB 权重（mlx-community/Holo-3.1-4B-4bit，Apache-2.0）
cp .env.example .env   # 填 Azure endpoint / 部署名；不填 key 则用 az login 的 Entra ID
```

首次运行需在「系统设置 → 隐私与安全性」给**宿主进程**（VS Code / 终端）授予：屏幕录制、辅助功能。

```bash
uv run copilot-skydive status
uv run copilot-skydive task "打开 Safari，搜索今天北京天气"
```

## 接入 GitHub Copilot

- **VS Code**：用 VS Code 打开本目录，`.vscode/mcp.json` 已配置；在 Copilot Chat 切到 Agent 模式，工具里会出现 `skydive`。
  在其他项目里使用，把同样的配置放进用户级 MCP 配置，并把 `${workspaceFolder}` 换成本目录绝对路径。
- **Copilot CLI**：`~/.copilot/mcp-config.json`
  ```json
  {"mcpServers": {"skydive": {"type": "local", "command": "uv",
    "args": ["run", "--directory", "/ABS/PATH/copilot-skydive", "copilot-skydive-mcp"], "tools": ["*"]}}}
  ```

MCP 工具：`skydive_task`（整段任务交给 realtime agent）、`screenshot`、`click`、`scroll`、`type_text`、`press_keys`、`open_app`。

## 真机实测（2026-12-18，M5 Pro）

| 任务 | 结果 | 端到端 | 备注 |
|---|---|---|---|
| 计算器：只用鼠标算 123×45 | ✅ 5,535 | 24.9s / 9 步 | 数字键 AX 定位 ~48ms；AC/×/= 落到 Holo ~1.2s |
| 语音：“看 Teams 下周一有哪些会” | ✅（加 read_text 后） | 10.9s / 4 步 | 首个动作 2.0s；未加 read_text 时把 11:05 误读为“10 点附近” |
| 计算器（SCK 截屏，gpt-realtime-1.5） | ✅ 5,535 | 31.8s / 9 步 | 截屏 p50 36 ms；2.1 测试部署在同任务被内容过滤拦截 |
| 语音 Teams 查会（gpt-realtime-1.5 + 日期上下文） | ✅ 12/21 三项全对 | 8.2s / 4 步 | 首个动作 0.85s，TTFT p50 700 ms；仍未上滑查看 9 点前开始的事件 |

## 浮层与语音

- 浮层两层：全屏点击穿透画布（点击光圈、`show_card` 卡片）+ 右上 HUD（状态、转写、答案、停止）。
  `NSWindowSharingNone` 使截图不含浮层（已验证）；调试时 `SKYDIVE_OVERLAY_CAPTURABLE=1`。
- 语音：服务端 VAD（`create_response=false`）断句 → 客户端附最新截图 → `response.create`；
  执行中你开口即打断剩余动作。转写走 Azure Speech 短音频 STT（realtime 内置转写与
  `gpt-4o-mini-transcribe` REST 在该资源上无响应），仅用于浮层显示。
- `read_text` 工具：本地 OCR（屏幕点分辨率）返回 `[x,y] 文本` 行，避免模型从缩小截图误读小字。

## 截屏、隐私与新工具

- **截屏**默认走 ScreenCaptureKit 常驻流（`sck_capture.py`）：热启动 p50 **~17–36 ms**（旧 `screencapture` ~255 ms），
  `SKYDIVE_CAPTURE=screencapture` 可切回。启动时预热以隐藏 ~130 ms 冷启动。
- **截图排除整个 App**（同 Skydive 隐藏自身窗口）：默认排除宿主 Claude（它显示 agent 自己的对话/日志）、
  密码管理器、终端、系统认证弹窗；`SKYDIVE_EXCLUDE_APPS` 追加 bundle id。模型会被告知哪些 App 被隐藏。
- `read_text` 默认只读前台窗口。
- **demo 工具**（`demo_tools.py`）：`screenshot_region`、`record_screen`、`copy_file_to_clipboard`（再 `cmd+v` 粘贴为附件）、
  `camera_snapshot`（照片作为图像交给模型）。`scripts/demo_tools_test.py` 无头自测。

## 已知问题：内容过滤

`gpt-realtime-2.1-global-standard` 部署挂的是测试用策略 `Sexual`（含 **Purview** 与 **Defender for AI** 阻断）。
长任务中途会出现 `incomplete / content_filter`（`input_tokens: 0`，输入阶段被拦），无法从客户端看到具体原因。
同一计算器任务在默认策略的 `gpt-realtime-1.5` 上 0 次拦截。客户端会删除触发内容并重试 2 次，仍失败则停止并提示。
建议给 Skydive 使用挂 `Microsoft.DefaultV2` 的 gpt-realtime-2.1 部署（该资源 2.1 配额 10/10 已用满）。
**当前 `.env` 默认使用 `gpt-realtime-1.5`**（默认策略）。1.5 日期推算较弱，所以每轮上下文都会列出本周/下周的日期与星期（`date_context()`）。

## Telemetry

每个会话写 `~/Library/Logs/copilot-skydive/<时间>-<kind>-<sid>.jsonl`（`SKYDIVE_TELEMETRY=0` 关闭，
`SKYDIVE_TELEMETRY_TEXT=0` 不记录转写/回答等文本）。主要事件：

| name | 含义 |
|---|---|
| `capture` | 截屏总耗时，含 `screencapture_ms / decode_resize_ms / jpeg_ms / jpeg_bytes` |
| `ground` / `ground.local` / `ground.holo` / `ground.chat` | 定位（来源 `source`：ax/ocr/holo/chat） |
| `action.exec` | 动作执行（`action/status/code`） |
| `model.response` | 每次模型回复：`ms`、`ttft_ms`、token（image/audio/cached/reasoning）、`calls`、`status_details` |
| `voice.speech_started/stopped`、`voice.transcribe`、`voice.reply` | 语音轮次 |
| `turn.start` / `turn.end` | 每轮端到端：`first_action_ms`、`final_ms`、`steps`、是否被打断 |
| `session.connected`、`auth.token`、`startup.*` | 连接与启动 |

## 安全

- 密码管理器、终端、系统认证对话框禁止操作（`SKYDIVE_ALLOW_FORBIDDEN=1` 可关闭，不建议）。
- 密码框（Secure Input）禁止输入。
- 移动鼠标即中断任务。
- 提示词要求：付款、发送、删除等不可逆操作不执行，改为 `finish(success=false)` 交还用户。
