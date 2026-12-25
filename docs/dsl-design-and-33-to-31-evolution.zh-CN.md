> 🌐 Language: [English](./dsl-design-and-33-to-31-evolution.md) | [简体中文](./dsl-design-and-33-to-31-evolution.zh-CN.md)

# 桌面 DSL 设计哲学、原生 Swift 复刻与 33 → 31 原语演进

> **范围与事实基准**：本文阐述 Copilot Skydive 为何采用极简的面向行纯文本与双协议 JSON 桌面 DSL，而非通用 GUI Agent 的工具调用（Function Calling）；完整梳理原版 Skydive 全部 33 条原生原语及其在 Copilot Skydive 中的精确状态；详解原生 Swift 复刻架构；并从第一性原理复盘为何主动裁剪掉 2 条原语（`33 → 32 → 31`）。文中所有文件路径、符号名、命令语法、错误枚举与行号均已直接核验于 `main`（`c097ef9`）。

---

## 1. 执行摘要与设计哲学

大多数 GUI Agent 通过通用 LLM 函数调用（Function Calling）Schema 暴露桌面操控能力：动辄数十个臃肿的 JSON 工具（`open_app`、`click_element`、`double_click_at`、`drag_and_drop`、`type_and_submit`、`scroll_page`、`focus_window`、`highlight_box`），每个都附带嵌套参数说明、强制工具调用信封以及互相割裂的坐标系。

在 macOS 上运行的实时语音+视觉桌面 Copilot 中，通用 JSON 工具调用会撞上四面结构性高墙：

- **Schema Token 膨胀**：冗长的 JSON 工具定义撑大静态提示前缀，并迫使模型把大量输出 Token 消耗在 JSON 键名、大括号、引号与 Tool Call ID 上，而非桌面操控意图本身。
- **每轮一工具的往返税（Round-Trip Tax）**：把每次鼠标移动、点击、按键或停顿当作孤立的工具调用，会把一个 5 步序列（`hotkey spotlight` → `sleep 250` → `text Notes` → `press enter`）拆成多次多模态 LLM 往返——每次都要支付 500–2000 ms 的首字延迟（TTFT）与一张新的屏幕截图上传。
- **坐标系碎片化**：鼠标点击用桌面逻辑点、Accessibility 树用全局左上角坐标、浮层用 `0..1` 归一化比例、截图用缩放后像素，极易埋下隐蔽的双重缩放与多显示器原点偏移 Bug。
- **复合动词歧义**：同时提供语义重叠的宏命令（`drag` vs `hold` + `move` + `release`、`type_submit` vs `text` + `press enter`、`open_app` vs Spotlight），既分散模型输出的概率质量，又使客户端状态机的边界分支成倍膨胀。

Copilot Skydive 以**31 条命令、面向行的纯文本 DSL**（`reply` 格式）配对同构的结构化 JSON 编码（`appAction` / `skydive_v1`）一举破除全部四面墙，围绕四大设计支柱展开：

| 设计支柱 | 通用 GUI Agent 工具调用 | Copilot Skydive 桌面 DSL（`skydive_31`） |
|---|---|---|
| **坐标空间** | 像素、逻辑点、归一化比例与 AX Frame 互相割裂 | **100% 统一图片像素空间**（`0..pictureWidth` × `0..pictureHeight`），贯穿全部输入（`move`、`click`、`confirm`）与全部视觉浮层（`box`..`label`、`canvas`、`ink`） |
| **动词设计** | 复合便利宏（`open_app`、`drag_and_drop`、`type_submit`） | **正交原子原语**（`move` + `click`、`hold` + `move` + `release`、`hotkey spotlight` + `text` + `press enter`）；显式拒绝 27 个废弃/复合动词 |
| **执行与延迟** | 死板的每轮一工具 JSON 信封；必须等待完整响应结束 | **零开销开环批处理 + 流式逐行执行**（`ReplyStreamParser` 随 SSE Token 到达逐行派发；在 `\n` 前即可流式呈现旁白与 `ink text1`） |
| **控制与反馈** | 硬编码应用启发式、沉重的 AX 全树抓取或刺耳的 TTS 播报 | **视觉优先、100% 应用无关控制**（零硬编码应用名、按需 `inspect` AX 增量逃生舱、原生 Liquid Glass 浮层与胶囊、**零 TTS**） |

### 代码中的四大支柱

1. **100% 统一的图片像素坐标空间**：
   每一个空间参数——无论是光标定位（`move 640,360`）、人工确认锚点（`confirm 3000 720,450`）、矢量高亮框（`box 400,200,560,248`）、Liquid Glass 卡片（`platter`）、浮动白板（`canvas`）还是手绘 `ink` 笔迹——都使用模型眼前截图的同一套精确像素网格（`0..pictureWidth` × `0..pictureHeight`）。`DisplayCoordinateSpace` 与 `CoordinateResolver.resolveStrict(_:in:currentCursor:)`（`swift/Sources/CopilotSkydive/Capture/CoordinateResolver.swift`）作为唯一权威投影层映射到 CoreGraphics 显示点坐标；同时 `SkydiveSystemPrompt.buildSessionPrompt(_:)`（`SkydiveSystemPrompt.swift:154–166`）通过 `display_points_per_pixel` 动态把默认线宽、卡片内边距、Composer 避让间距、`ink text1` 字号以及全部 11 套 Apple Dynamic Type 文本样式换算成图片像素写入提示词。
2. **正交组合优于复合动词**：
   Skydive 不维护脆弱的复合宏，而是用小巧正交的原子组合复杂交互：
   - 点击任意位置：`move X,Y` → `click`（纯 `click` 刻意**不接受坐标**，强制显式定位并把瞄准与触发解耦）。
   - 直线、曲线、带修饰键或中途停顿的拖拽：`move X1,Y1` → `hold left` → `move X2,Y2 600` → `release`。
   - 在 macOS 上启动或切换任意应用：`hotkey spotlight` → `sleep 250` → `text AppName` → `press enter`。
   废弃的复合动词（`open_app`、`open_url`、`focus_window`、`list_windows`、`zoom`、`drag`、`type_text`、`type_submit`、`say`、`done`、`highlight`、`pin_card` 等）均显式登记在 `DesktopCommandSyntax.retiredLegacyVerbs`（`DesktopCommandSyntax.swift:27–33`）中，确保快速报错而非被静默当作自然语言旁白放过。
3. **零开销开环批处理 + 流式逐行执行**：
   - **双线协议契约**：`SkydiveSystemPrompt.CommandFormat.reply` 流式传输极致紧凑的纯文本行（例如 `press left\npress down\npress left`——每个动作仅约 3 Token），而 `.appAction`（`skydive_v1`）接受等价的结构化 JSON 对象（`{"command":"press","key":"left"}`）。即便在 `reply` 流内部，`ReplyStreamParser` 也能无缝接受单行 JSON `appAction` 对象。
   - **续跑 vs `stop` 语义**：Tier-1 提示词不设任何拍脑袋的步数配额，而是编码为一条清晰的两分法原则（`SkydiveSystemPrompt.swift:196–201`）：凡是从当前截图即可预测结果的连续动作一律开环批量发出（客户端自带 ~25 ms 自动节奏与视觉看门狗保护）；凡是遇到未见 UI、弹窗、跨应用或不可逆边界则省略 `stop`，由客户端自动补拍新鲜截图续跑；仅在任务彻底完成、单步请求完成或需要等待用户时才输出 `stop`。
4. **视觉优先、应用无关的控制（零 TTS）**：
   Copilot Skydive 是静默的视觉 Liquid Glass 副驾驶。简短的进度旁白流式呈现在底部自动淡出的旁白胶囊中，短视觉答复流式呈现在随背景亮度自适应对比度（`BackdropContrastResolver`）的自适应 `ink text1` 胶囊中，多条目结构化答复使用 `platter` + `label`，而 `inspect` 仅在像素本身存在歧义时按需提供一次 Accessibility 树增量差分（`UIElementTreeTransaction` / `AccessibilityTreePresentation`）。`ArchitectureContractTests` 从静态测试层面强约束 `SkydiveSystemPrompt` 零硬编码应用/游戏名且零 TTS 措辞。

---

## 2. 原版 33 条原生原语完整分类学（`33 → 31`）

原版 ChatGPT Skydive 定义了 **33 条原生桌面命令原语**。Copilot Skydive 以纯原生 Swift 完整复刻了整套协议，随后主动裁剪了 **2 条冗余 / 时钟模型错配的动词**（PR #2 移除 `drag`，PR #47 移除 `wait`），收敛为精确的 **31 个规范 `SkydiveAppEvent.Command.Kind` 枚举项**（`swift/Sources/CopilotSkydive/Skydive/SkydiveAppEvent.swift:10–52`，遥测协议标签 `skydive_31`）：

| 功能分组 | 原版数量 | `main` (`c097ef9`) 现役数量 | 已退役原语 |
|---|---:|---:|---|
| **A 组 — 指针与运动** | 5 | **4** | `drag` *（PR #2，`508f0dc`）* |
| **B 组 — 键盘、文本与系统符号热键** | 5 | **5** | — |
| **C 组 — 时序、确认、检查与会话控制** | 7 | **6** | `wait` *（PR #47，`aa3810e`）* |
| **D 组 — 矢量图形、毛玻璃卡片、标签与浮动画布** | 13 | **13** *（10 绘图 + 3 画布/墨水）* | — |
| **E 组 — 任务生命周期** | 3 | **3** | — |
| **总计** | **33** | **31** | **2**（`drag`、`wait`） |

> **配套工作区笔记（`apply_patch`）**：在 31 条可执行桌面命令之外，`ReplyStreamParser` 还支持解析多行 `*** Begin Patch` … `*** End Patch` 补丁块（`DesktopCommandSyntax.swift:2143–2158`），路由至 `ApplyPatchProcessor` / `VFSMemoryStore` 用于持久化工作区笔记（`notes.md`、`memory.md`、`preferences.md`、`taskN/notes.md`）。它们属于文档补丁信封，不计入 `Command.Kind` 原语。

### A 组 — 指针与运动（5 → 4）

| 原语（`Kind`） | 精确 `reply` 语法（及紧凑形式） | 目标桌面场景与语义 | 状态（`c097ef9`） |
|---|---|---|---|
| `move`（`.move`） | `move X,Y [SPEED]`<br>`move +DX,-DY [SPEED]`<br>紧凑：`moveX,Y [SPEED]` | 绝对图片像素或带符号相对偏移光标定位；`SPEED` 支持预设（`fast`、`balanced`、`deliberate`）或显式 `>= 1` 桌面 pt/s。按住鼠标键时自动插值派发 `.left`/`.right`/`.otherMouseDragged`。 | **现役** |
| `click`（`.click`） | `click [left\|right\|middle] [1\|2\|3]` | 在**当前光标位置**触发点击（显式拒绝传入坐标，确保瞄准完全解耦在 `move`）。自动继承已按住修饰键；`ClickStateTracker` 追踪原生连击计数；纯左键单击（`x1`）会消除其下方的桌面标注/胶囊。 | **现役** |
| `scroll`（`.scroll`） | `scroll DY` / `scroll DY,DX`<br>紧凑：`scrollDY` / `scrollDY,DX` | 严格整数像素单位的纵向（`DY` 在前）与可选横向（`DX`）滚轮事件，经 `CGEvent(scrollWheelEvent2Source:units:.pixel)` 派发。 | **现役** |
| `angle`（`.angle`） | `angle DEGREES`（`-360..360`） | 旋转本地虚拟模型光标朝向（`LocalPointerPresentation`，需本机 Mac 且启用本地模型光标）。 | **现役** |
| ~~`drag`~~ | ~~`drag X1,Y1 X2,Y2 [button] [speed]`~~ | 废弃的复合拖拽宏。已由正交组合 `move X1,Y1` → `hold left\|right\|middle` → `move X2,Y2 [SPEED]` → `release` 取代。 | **退役 #1** *（PR #2；登记于 `retiredLegacyVerbs` 并返回可操作指引）* |

### B 组 — 键盘、文本与系统符号热键（5）

| 原语（`Kind`） | 精确 `reply` 语法 | 目标桌面场景与语义 | 状态（`c097ef9`） |
|---|---|---|---|
| `press`（`.press`） | `press KEY`<br>`press MOD+KEY` | 单键、修饰组合键（`cmd+shift+left_bracket`）、具名标点（`equal`、`minus`、`left_bracket`、`right_bracket`、`apostrophe`、`semicolon`、`backslash`、`comma`、`slash`、`period`、`grave`）、方向键、`f1..f20` 或独立左/右修饰键轻击。强制执行 `release`-first 守卫（`keyAlreadyHeld`）。无修饰快速连按自动节流在 `~25 ms/键`。 | **现役** |
| `hold`（`.hold`） | `hold KEY`<br>`hold left\|right\|middle` | 按住指定键、修饰键（`cmd`、`shift`、`option`、`ctrl`、`fn` 及左/右变体）或鼠标键直至 `release`。禁止重复按住（`keyAlreadyHeld` / `mouseButtonAlreadyHeld`）。 | **现役** |
| `release`（`.release`） | `release` *（无参）* | 按严格逆依赖顺序原子释放全部已按住输入（**普通键 → 鼠标键 → 修饰键**）。在 `text`、`hotkey`、`confirm` 或重新轻击已按住键前必须先行调用。 | **现役** |
| `text`（`.text`） | `text LITERAL` | 与键盘布局无关的 Unicode 文本输入，单条上限 `4096` UTF-16 码元（`DesktopText.maxLiteralTextUTF16Units`）；`\n` 映射回车（`keyCode 36`），`\t` 映射 Tab（`keyCode 48`）。包裹于 `PeriodSubstitutionGuard` 防止 macOS 双空格自动转句号。 | **现役** |
| `hotkey`（`.hotkey`） | `hotkey NAME` | 触发全部 **34 个 macOS 系统符号热键**（`SymbolicHotKey`），实时经 `CopySymbolicHotKeys` 与 `com.apple.symbolichotkeys` 读取用户绑定并配标准 Apple 回退；`show_desktop` 另具 `CoreDockSendNotification("com.apple.showdesktop.awake")` 直通快路径（配 AppKit Finder 激活/隐藏回退）。 | **现役** |

#### 全部 34 个受支持的 macOS 符号热键（`SymbolicHotKeys.swift:9–43`）

| 分类 | 精确 `hotkey <NAME>` 标识符（已核验 `SymbolicHotKey.allCases.count == 34`） |
|---|---|
| **桌面与空间（5）** | `show_desktop` *（CoreDock SPI 快路径）*、`mission_control`、`application_windows`、`space_left`、`space_right` |
| **截屏（4）** | `screenshot`、`screenshot_to_clipboard`、`screenshot_region`、`screenshot_region_to_clipboard` |
| **窗口与焦点导航（8）** | `focus_menu_bar`、`focus_dock`、`focus_toolbar`、`focus_floating_window`、`focus_next_window`、`focus_application_window`、`focus_next_control`、`focus_status_items` |
| **系统实用工具与输入法（8）** | `spotlight`、`spotlight_window`、`look_up_word`、`character_viewer`、`toggle_dock_autohide`、`previous_input_source`、`next_input_source`、`help` |
| **辅助功能与缩放（9）** | `toggle_full_keyboard_access`、`toggle_zoom`、`zoom_in`、`zoom_out`、`toggle_zoom_smoothing`、`invert_screen`、`increase_contrast`、`decrease_contrast`、`toggle_voice_over` |

### C 组 — 时序、确认、检查与会话控制（7 → 6）

| 原语（`Kind`） | 精确 `reply` 语法（及别名） | 目标桌面场景与语义 | 状态（`c097ef9`） |
|---|---|---|---|
| `sleep`（`.sleep`） | `sleep [MS] [hard]`<br>紧凑：`sleepMS [hard]`<br>JSON：`{"command":"sleep","ms":1000,"hard":true}` | 非负有限停顿（封顶 `<= 60,000 ms`）。`< 500 ms` 按字面等待；`>= 500 ms` 默认启用**软提前退出**（`EarlyExitWaitDetector`），显式加 `hard` / `"hard": true` 则严格按字面满额等待。两种模式均保持 `< 5 ms` 纪元可中断。 | **现役** *（PR #47 升级）* |
| ~~`wait`~~ | ~~`wait TIMESTAMP`~~ | 原版用于连续 30–50 fps 视频流同步的单调主机时钟绝对时间戳屏障（秒）。 | **退役 #2** *（PR #47；从 `Command.Kind` 移除，`reply` 模式下安全降级为 `.prose`）* |
| `confirm`（`.confirm`） | `confirm MS X,Y` | 仅限本机 Mac 的限时人工审阅确认框，锚定在绝对图片像素坐标上（`MS > 0`，要求先 `release`；由 `SkydiveAppSession.startConfirmReview` 管理）。 | **现役** |
| `confirm.cancel`（`.confirmCancel`） | `confirm.cancel`<br>别名：`confirm cancel` | 关闭当前待决的 `confirm` 审阅确认框。 | **现役** |
| `inspect`（`.inspect`） | `inspect` *（无参）* | 按需采集一次 macOS Accessibility 树快照与差分（`UIElementTreeTransaction` + `AccessibilityTreePresentation`），在像素视觉存在语义歧义时注入后续回合上下文。 | **现役** |
| `stop`（`.stop`） | `stop` *（无参）* | 显式运行终止符：释放所有按住输入，结束开环续跑，并将控制权交还给用户。 | **现役** |
| `hangup`（`.hangup`） | `hangup` *（无参）* | 释放按住输入并干净终止当前 Skydive 会话。 | **现役** |

### D 组 — 矢量图形、毛玻璃卡片、标签与浮动画布（13）

#### D1. 矢量与 Liquid Glass 标注（10）

所有绘图 ID 须满足 `[a-z0-9_-]`（`<= 64` 字符），在桌面与各画布间唯一（不同显示器互相隔离）。颜色支持 26 个具名色（`DesktopCommandSyntax.knownColorNames`）、`#RRGGBB` 或 `#RRGGBBAA`。

| 原语（`Kind`） | 精确 `reply` 语法（及别名） | 目标桌面场景与语义 | 状态（`c097ef9`） |
|---|---|---|---|
| `box`（`.box`） | `box X1,Y1,X2,Y2 [COLOR] [fill C] [stroke C] [width N] [id NAME] [canvas CID]` | 在桌面或指定画布绘制非空（`X2 > X1, Y2 > Y1`）矩形 UI 高亮框。 | **现役** |
| `rect`（`.rect`） | `rect X1,Y1,X2,Y2 [COLOR] [fill C] [stroke C] [width N] [id NAME] [canvas CID]` | 与 `box`/`fill` 共享几何与选项契约的结构化矩形原语。 | **现役** |
| `fill`（`.fill`） | `fill X1,Y1,X2,Y2 [COLOR] [fill C] [stroke C] [width N] [id NAME] [canvas CID]` | 半透明/实色填充高亮区域（裸 `COLOR` 默认作用于 `fillColor`）。 | **现役** |
| `line`（`.line`） | `line X1,Y1,X2,Y2 [COLOR] [stroke C] [width N] [id NAME] [canvas CID]` | 图片边界内两个不同端点之间的连接线或分割线。 | **现役** |
| `circle`（`.circle`） | `circle CX,CY,R [COLOR] [fill C] [stroke C] [width N] [id NAME] [canvas CID]` | 圆形重点标记（`R > 0`，受图片边界约束）。 | **现役** |
| `arc`（`.arc`） | `arc CX,CY,R,START,END [COLOR] [stroke C] [width N] [id NAME] [canvas CID]` | 圆弧（角度制），适用于示意图、径向提示与方向指示。 | **现役** |
| `polyline`（`.polyline`） | `polyline X1,Y1 X2,Y2 ... [COLOR] [stroke C] [width N] [id NAME] [canvas CID]` | 多顶点矢量折线路径（`>= 2` 个不同绝对坐标点），用于平滑曲线、箭头与草图。 | **现役** |
| `platter`（`.platter`） | `platter X1,Y1,X2,Y2 [tint COLOR] [radius N] [id NAME] [canvas CID]` | 可拖拽交互式 Liquid Glass 圆角底板卡片（`GlassPlatterPanelView`），用于多条目总结与清单。 | **现役** |
| `label`（`.label`） | `label X,Y [COLOR] [style STYLE\|size N] [font "NAME"] [emphasized] [id NAME] [canvas CID] : TEXT` | 悬浮排版标签，完整支持全部 11 种 Apple Dynamic Type `LabelFontStyle`（`largetitle`、`title1`、`title2`、`title3`、`headline`、`body`、`callout`、`subheadline`、`footnote`、`caption1`、`caption2`）、已安装字体校验、行内 SF Symbols（`[[sf:symbol.name]]`），以及复用 `id` 原地刷新。 | **现役** |
| `annotations.clear`（`.annotationsClear`） | `annotations.clear`<br>别名：`clear` *（无参）* | 清除当前显示器上全部桌面图形、标签、卡片与墨水（同时中断当前旁白播报）。 | **现役** |

#### D2. 浮动画布与 11 工具状态机墨水引擎（3）

| 原语（`Kind`） | 精确 `reply` 语法（及别名） | 目标桌面场景与语义 | 状态（`c097ef9`） |
|---|---|---|---|
| `canvas`（`.canvas`） | `canvas [open\|close\|focus\|clear\|move\|resize\|rename] [id NAME] [title "T"] [X1,Y1,X2,Y2]` | 管理独立可拖拽 Liquid Glass 白板浮窗（`DesktopCanvasWindows`，7 种 `CanvasOperation`），用于隔离呈现示意图、数学草稿与手绘作品。 | **现役** |
| `canvas.list`（`.canvasList`） | `canvas.list`<br>别名：`canvas list` *（无参）* | 枚举所有打开的浮动画布，返回 z-order 焦点标记、标题与图片像素边界。 | **现役** |
| `ink`（`.ink`） | `ink <TOOL> ...` 或直接 `<TOOL> ...`<br>**11 种工具**（`SkydiveAppEvent.Ink.Tool`）：`pen`、`pen2`..`pen7` *（线宽 4.0、2.5、6.0、9.0、12.0、16.0、22.0 pt）*、`eraser`、`bg`、`selection`、`text1`<br>**12 种手势**（`SkydiveAppEvent.Ink.Gesture`）：`stroke`、`hold`、`lift`、`move`、`down`、`up`、`on`、`off`、`copy`、`cut`、`paste`、`text` | 自由手绘（`@1..@10000` 速度）、橡皮擦、荧光笔/胶囊底色（`bg on [COLOR]\|off\|move\|down\|up`）、笔迹框选与按显示器隔离的剪贴板（`selection down\|move\|up\|copy\|cut\|paste`），以及自适应流式答复胶囊（`ink text1 [COLOR] [SIZE] X,Y:TEXT`）。 | **现役** |

### E 组 — 任务生命周期（3）

| 原语（`Kind`） | 精确 `reply` 语法 | 目标桌面场景与语义 | 状态（`c097ef9`） |
|---|---|---|---|
| `task.activate`（`.taskActivate`） | `task.activate ID` | 在 `SkydiveAppSession` 中将排队任务 `ID`（`[a-zA-Z0-9_-]`）提升为 `.active`，同时将原活跃任务降回 `.queued`。 | **现役** |
| `task.dismiss`（`.taskDismiss`） | `task.dismiss ID` | 将任务 `ID` 标记为 `.dismissed` 而不执行。 | **现役** |
| `task.finish`（`.taskFinish`） | `task.finish [ID]` | 将任务 `ID`（省略时为当前活跃任务）标记为 `.finished`，若队列中存在下一排队任务则自动激活。 | **现役** |

---

## 3. Copilot Skydive 如何在原生 Swift 中复刻整套 DSL

Copilot Skydive 以**纯原生 Swift（macOS 15+，零第三方 Swift 包依赖）**实现了全部 31 条命令协议。整条管线在**协议解析**、**回合纪元执行**、**离主线程 HID 合成**与**单向规范 UI 投影**之间保持清晰边界：

```mermaid
flowchart TB
    SSE["Azure /openai/v1/responses<br/>HTTP/2 SSE Token 流"] --> Parser["DesktopCommandSyntax.ReplyStreamParser<br/>(DesktopCommandSyntax.swift)"]

    Parser -- "换行前局部缓冲<br/>classifyPartialLine() / parsePartialInkText1()" --> Preview["DesktopSession.updatePartialLineStreamingPreview()<br/>FIFO 屏障: canStreamInkText1PreviewNow()"]
    Parser -- "已完整行:<br/>parseReplyLine() / parseAppActionObject()<br/>splitInlineProseAndCommand() / unwrapDecorated()" --> Queue["DesktopSession.drainPendingCommands()<br/>TurnEpochCoordinator + 指令间稳态<br/>+ RapidPressBurstWatchdog (双层)"]
    Parser -- "*** Begin Patch ... *** End Patch" --> VFS["ApplyPatchProcessor -> VFSMemoryStore<br/>(notes.md / memory.md / preferences.md)"]

    Preview -- "自然语言旁白" --> Capsule["NarrationCapsulePanelController<br/>(底部自动淡出胶囊，鼠标穿透)"]
    Preview -- "已校验 ink text1 冒号 :" --> InkStream["InkLayer.beginOrUpdateStreamingText1()<br/>(265ms 胶囊入场与 SSE 重叠)"]

    Queue --> Exec["CommandExecutor (DesktopInput.swift)<br/>InputGuard (release-first) + SecureInputFocus<br/>+ PhysicalInputMonitor + PointerController"]

    Exec -- "move/click/scroll/press/hold/release/text/hotkey" --> HID["VirtualInput.performOffMain()<br/>串行 .userInteractive 队列<br/>CGEvent + PeriodSubstitutionGuard<br/>+ CoreDockSendNotification"]
    Exec -- "sleep [MS] [hard]" --> Adaptive["AdaptiveWaitController.performAdaptiveSleep()<br/>软 >=500ms: EarlyExitWaitDetector (PID + 32x20 SCStream)<br/>硬 / &lt;500ms: sleepCheckingEpoch (&lt;5ms 唤醒)"]
    Exec -- "box..label, clear, canvas, ink" --> Canonical["规范浮层权威状态<br/>DesktopDrawingOverlay + InkLayer + DesktopCanvasWindows<br/>(按显示器隔离 + 原子 resolvePoints)"]
    Exec -- "inspect / confirm / task.*" --> AppSess["SkydiveAppSession + UIElementTreeTransaction<br/>(任务队列、确认倒计时、AX 差分)"]

    InkStream --> Canonical
    Canonical -- "单向投影<br/>DesktopOverlayProjector" --> AppState["AppState -> DesktopCanvasPanelController<br/>InkOverlayPanel (鼠标穿透)<br/>InteractiveOverlayPanel (GlassPlatter + FloatingCanvas)<br/>InkTextPillAnimation (8 阶段 metaball 动效)"]

    Exec -- "DesktopControlError (74 种类型化错误)" --> Prompt["SkydiveSystemPrompt<br/>Tier 1 (31 命令 Schema) / Tier 2 (回合头)<br/>Tier 3 (原样 'Use ...' 纠错提示)"]
    Adaptive -- "sleep.executed 遥测" --> Telemetry["TelemetryLogger<br/>(commandProtocol: skydive_31)"]
```

### 3.1 双协议解析器与换行前流式安全（`DesktopCommandSyntax.swift`）

`DesktopCommandSyntax`（`swift/Sources/CopilotSkydive/DesktopControl/DesktopCommandSyntax.swift`）是两种线缆格式的唯一权威解析器：

- **面向行 `reply` 解析 + 紧凑别名**：`parseReplyLine(_:pictureBounds:)` 识别全部 31 个规范动词、紧凑无空格前缀（经 `tryParseCompactPrefix` 解析 `moveX,Y`、`scrollDY[,DX]`、`sleepMS`）、别名（`clear` → `.annotationsClear`、`confirm cancel` → `.confirmCancel`、`canvas list` → `.canvasList`），以及省略 `ink ` 前缀的全部 11 个直写墨水动词（`pen`、`pen2..pen7`、`bg`、`eraser`、`selection`、`text1`）。
- **严格 `appAction` JSON（`skydive_v1`）解析**：`parseAppActionJSON(_:pictureBounds:)` 与 `parseAppActionObject(_:pictureBounds:)` 将结构化 JSON 载荷映射至完全相同的 `SkydiveAppEvent.Command` 值类型。在 `ReplyStreamParser.processCompletedLine` 内，携带 `"command"`、`"kind"` 或 `"type"` 的单行 JSON 对象会走同一解析路径——包含对 `sleep` 的非布尔 `"hard"` 或字符串/布尔 `"ms"` 值的严格类型拒收（`DesktopCommandSyntax.swift:1598–1629`）。
- **散文保护与保守恢复**：
  - `isCapitalizedEnglishWord(_:)` 确保以首字母大写命令词开头的英文自然句（如 `"Click the button below."`、`"Press enter to continue."`）归类为 `.prose` 而不会误报语法错。
  - `unwrapDecoratedCommandCandidate(_:)` **仅在**剥离外层 Markdown 装饰（`` `hotkey spotlight` ``、`- move 500,300`、`1. press enter`）后能严格解析为规范命令时才容错放行。
  - `splitInlineProseAndCommand(_:pictureBounds:)` 保守修复简短旁白与规范命令粘连在同一行的情况（`"我先打开应用。hotkey spotlight"`、`"Opening now. move 400,200"`），强制要求命令头为小写 ASCII，并把自由文本 `text` 的拆分严格限制在显式句末标点（`.cjkSentenceEnding` / `.asciiSentenceTerminator`）之后，避免误拆 `"正在检查 text 输入框。"`。
- **零闪烁换行前流式预览（`classifyPartialLine` & `parsePartialInkText1`）**：
  - 中文旁白即刻流式展示；ASCII 旁白则暂存至首个空白分隔 token 确认不属于 `allNonProseFirstTokens`、紧凑命令前缀、命名空间点号、JSON、代码块围栏或 `*** Begin Patch` 后再释放。
  - `stripTrailingAmbiguousInlineCommand` 扣留末尾可能尚未闭合的小写命令前缀或引号片段，避免命令行语法在 `\n` 前一闪而过地污染底部旁白胶囊。
  - `parsePartialInkText1` 严格校验 `ink text1 [COLOR] [SIZE] X,Y:` 至头部冒号 `:`，在正文尚未生成完之前即抢先拉起胶囊入场动画。
- **宽容的 `ink pen up` 解析（PR #47，`DesktopCommandSyntax.swift:1370–1400`）**：
  模型偶尔会在抬笔时重复附带画笔属性（例如 `ink pen up red 4 300,400`）。对 `tool.isPen`，解析器允许在至多**一个**坐标点前（`!seenPoint`）出现冗余颜色与正字号，同时对非法 token、`eraser`、`selection` 及严格无参的 `ink bg up`（`.bgUpTakesNoArguments`）维持零容忍校验。`up` 端点的坐标越界检查延后至 `InkLayer` 执行期，确保越界点能原子中止整批。
- **74 种类型化 `DesktopControlError` 诊断（`DesktopControlError.swift`）**：
  每次非法调用都映射为确定性 `DesktopControlError`（13 指针、14 键盘/文本/热键、11 时序/确认/检查/任务、8 绘图/画布、**18 条原版逐字 Ink 诊断**、10 通用/安全项），经 `SkydiveSystemPrompt.errorUsageHint(for:)` 直接向模型反馈精准的 Tier-3 `"Use ..."` 自愈提示。

### 3.2 原子执行、输入账本与自动节拍（`DesktopInput.swift`、`DesktopAction.swift`、`RapidPressBurstWatchdog.swift`）

`CommandExecutor`（`swift/Sources/CopilotSkydive/DesktopControl/DesktopInput.swift`）守护硬件级确定性与 macOS 安全契约：

- **离主线程 HID 合成（`VirtualInput.performOffMain`）**：所有 `CGEvent` 构造、`CGWarpMouseCursorPosition`、`usleep` 节拍及 `CoreDockSendNotification` 派发均脱离 `@MainActor`，运行在专用串行 `.userInteractive` 队列（`com.copilot.skydive.virtual-input`，`VirtualInput.swift:9–29`）。
- **经校准的指针运动（`PointerController` & `PointerAccelerationProfile`，`DesktopAction.swift`）**：
  - `.fast`（默认）：未按住按键时 `0 ms` 瞬移；按住鼠标键时自动执行 `defaultDragStepCount = 8` × `6 ms`（`~48 ms`）线性插值，确保 macOS 拖拽手势识别器稳定接住。
  - `.balanced`（`1200 pt/s`）与 `.deliberate`（`650 pt/s`）：在 `600 pt` 处校准的对数曲线（`(600 / rate) * log2(1 + distance / 600)`，限幅 `0.04..1.5 s`），以 60 Hz 三次缓入缓出插值。
  - 显式 `SPEED >= 1` pt/s：恒速 60 Hz 线性插值（`distance / speed`，未按住且 `> 6000 pt/s` 时瞬移）。
- **严格 `release`-first 输入账本（`DesktopInput.InputGuard`）**：
  在 `DesktopInput.State` 中精确记录每一个按住的按键、修饰标志与鼠标键。`InputGuard` 拒绝重复轻击已按住键（`.keyAlreadyHeld`）、重复按住鼠标键（`.mouseButtonAlreadyHeld`）、按住键/修饰键时输入文本（`.useReleaseBeforeText`），或按住任意输入时调用 `hotkey`/`confirm`（`.useReleaseBeforeHotkey` / `.useReleaseBeforeConfirm`）。
- **原子逆依赖释放（`CommandExecutor.releaseAllHeldInputs()`，`DesktopInput.swift:927–959`）**：
  在 `release`、`stop`、`hangup`、物理人工中断（`PhysicalInputMonitor` / `DoubleEscapeDetector`）或语音抢话时调用，按严格逆序释放：**普通键**（保留修饰标志）→ **鼠标键**（干净结束拖拽）→ **修饰键**（通过 `.flagsChanged` 逐位剥离 `CGEventFlags`）。
- **Unicode `text` 注入 + macOS 句号替换守卫（`DesktopText.swift`、`DesktopInput.swift:783–839`）**：
  将 `\n` 转为回车、`\t` 转为 Tab，按不拆断代理对的方式分块发送 UTF-16（`DesktopText.chunkUTF16`：`<= 40` UTF-16 码元采用 2 码元 / `8 ms` 自然节奏；长文本采用 20 码元 / `6 ms` 分块），执行 `SecureInputFocus.isSecureInputActive()` 密码框守卫，并包裹于 `PeriodSubstitutionGuard.withDisabled`——临时关闭全局 `NSAutomaticPeriodSubstitutionEnabled` 并在 `defer` 中原样恢复用户偏好。
- **无修饰快速 `press` 自动节拍 + 双层视觉无操作看门狗**：
  - `DesktopInput.PressPacing.rapidUnmodified` 对无修饰非边界单键统一采用去重后的 **~25 ms/键** 节拍（`10 ms` 按下 + `15 ms` 抬起后稳定），且 `DesktopSession.interCommandSettleNs` 在连续快按之间贡献 `0 ms`（杜绝双重等待）。修饰组合键与 UI 边界键（`boundaryKeyCodes = [36, 48, 53]`：Return、Tab、Escape）保留 `.standard` 节拍（`18 ms` + `24 ms` = `42 ms`）外加 `30 ms` 过渡等待；`click` 与 `hotkey` 保留 `80 ms` 过渡等待（`AdaptiveWaitController.swift:56–99`）。
  - `RapidPressBurstWatchdog`（`RapidPressBurstWatchdog.swift`）在连续 `>= 3` 步无修饰快按时激活：
    - **第一层（单步即停）**：前台外部应用 PID 一旦变化立即中止剩余队列（`foreground_app_changed`）。
    - **第二层（连续 2 次无视觉变化即停）**：基于 15 fps `SCStream` 的 `32×20` 灰度缩略图计算 `4×4` 局部 `thumbnailMaxBlockMAD < 3.5`（尊重 `sequence` 递进并配 `95 ms` 无损伤间隔以容忍 60 Hz 5-vsync `83.3 ms` 抖动），连续 2 步无变化即中止剩余连按（`consecutive_visual_no_ops`）。

### 3.3 原生 Liquid Glass 浮层与墨水引擎（`InkTracking.swift`、`DesktopOverlayProjector.swift`、`InkTextPillAnimation.swift`、`DesktopCanvasPanel.swift`）

- **多点原子路径校验与按显示器隔离（`InkTracking.swift`，PR #44）**：
  `InkLayer` 按显示器隔离存储 `DisplayInkState`（笔迹、`text1` 条目、背景开关、选区及每屏独立墨水剪贴板）。`resolvePoints(_:startingFrom:)` 在写入任何笔迹前，先统一校验 `pen..pen7`、`eraser`、`bg`、`selection`（`down`/`move`/`up`）的全部坐标与累计相对偏移是否落在 `pictureSize` 内，保证桌面与浮动画布上的路径提交全成或全败。
- **单向规范投影（`DesktopOverlayProjector.swift`）**：
  `DesktopDrawingOverlay`、`InkLayer` 与 `DesktopCanvasWindows` 是唯一权威存储。所有 UI 关闭或拖拽回调（`onFloatingLabelDismissed`、`onShapeGroupDismissed`、`onGlassPlatterDismissed`、`onGlassPlatterMoved`）都先改写权威存储再单向投影至 `AppState`（`syncDrawingOverlayToAppState`、`syncInkLayerToAppState`、`syncCanvasWindowsToAppState`），彻底根治 `Display 1 → Display 2 → Display 1` 切屏后已删标注复活的问题。
- **流式 `ink text1` 冒号到换行重叠渲染（`InkTextPillAnimation.swift`、`DesktopSession.swift`，PR #50）**：
  - 由 `DesktopSession.canStreamInkText1PreviewNow()`（`DesktopSession.swift:1806–1820`）把关：当任何 `.ink`、`.annotationsClear`、`.canvas` 或需观察命令正在执行或排队时，实施严格 FIFO 屏障。
  - 一旦校验通过头部冒号 `:`，`InkLayer.beginOrUpdateStreamingText1` 以稳定 `UUID` 挂载胶囊（并将同区域已有正式标签暂存至 `stashedTextsByStreamingID`，确保预览中止或出错时原样恢复旧标签）。
  - `InkTextPillTiming.evaluate(elapsed:characterCount:isStreaming:)` 把 **265 ms** 入场编排（`dotToRing` `133 ms` → `ringHold` `65 ms` → `ringToMiniPill` `67 ms`）与 SSE 文本生成并行重叠，在 `.streaming` 态保持尾随白点呼吸直至 `\n` 触发 `finalizeStreamingText1`，再平滑走完 `.metaballDetach`（`150 ms`）→ `.detachedDotHold`（`1.10 s`）→ `.detachedDotFadeOut`（`150 ms`）→ `.settled`（`0%` 空闲 GPU/CPU 功耗）。
  - `BackdropContrastResolver` 对未合成的主屏 `CGImage` 局部背景采样（`Rec.709` 阈值 `0.35`），让默认单色胶囊自动选择清晰深底白字或浅底黑字，杜绝句中闪烁。
- **浮动画布、连续圆角裁切与原生阴影（`DesktopCanvasPanel.swift`、`GlassPrimitives.swift`，PR #44）**：
  - 非输入浮层面板（`InkOverlayPanel`、`NarrationCapsuleFloatingPanel`、`AgentCursorPanel`、`TranscriptFeedbackFloatingPanel`）强制 `ignoresMouseEvents == true`、`.borderless` + `.nonactivatingPanel`、`canBecomeKey == false`、`canBecomeMain == false` 及 `applyOverlaySharingType(to:)`。
  - 可拖拽 `GlassPlatter` 与 `FloatingCanvasWindowView`（`cornerRadius = 20`）面板采用 `InteractiveOverlayPanel`（`canBecomeKey == false`、`canBecomeMain == false`），通过 `SkydiveLiquidGlassModifier(..., includeShadow: false)` 关闭 SwiftUI 外阴影，调用 `DesktopCanvasPanelController.applyCornerClip`（`cornerCurve = .continuous`、`masksToBounds = true`）裁切 `NSHostingView` 底层，并开启原生 AppKit `panel.hasShadow = true` + `invalidateShadow()`，彻底消除 macOS Liquid Glass 表面上的直角毛刺。

### 3.4 契约测试锁死的双射一致性（`Protocol32AndSystemPromptTests.swift` & `ArchitectureContractTests.swift`）

枚举定义、解析器、执行器与系统提示词之间的协议漂移，由可执行契约测试强硬兜底（注：`Protocol32AndSystemPromptTests.swift` 保留了历史文件名，内部严格断言现役 31 命令 `skydive_31` 契约）：

| 契约测试套件 | 已核验不变量（`main`，`c097ef9`） |
|---|---|
| `Protocol32AndSystemPromptTests` | `SkydiveAppEvent.Command.Kind.allCases.count == 31`；31/31 全量 `reply`（`testAll31CommandsParsedInReplySyntax`）与 `appAction` JSON（`testAll31CommandsParsedInAppActionJSON`）往返解析；34/34 唯一 Apple SymbolicHotKey ID（`testAll34SymbolicHotKeys`）；精确 Tier-3 逐字报错字符串；严格 `release`-first 守卫（`testCommandExecutorStrictReleaseFirstGuards`）；`drag` 拒收 + 正交拖拽端到端；`wait` 干净移除 + `sleep <ms> hard` 绕过与 `sleep.executed` 遥测；`commandProtocol == "skydive_31"`（`testProtocolABTimingEmitsSkydive31`）。 |
| `ArchitectureContractTests` | **契约 1**：全部非输入 `NSPanel` 的鼠标穿透 / 非激活 / `applyOverlaySharingType`。**契约 2**：`Display 1 → Display 2 → Display 1` 切屏下 box、pen、label、`ink text1`、platter 零复活。**契约 3**：100% 应用无关 Prompt、零魔法批配额、零 TTS 措辞，且 `## Examples` 内每条命令均通过 `ReplyStreamParser` 往返解析。**契约 4**：非 1.0 `ptScale = 2.0` 单次字号/坐标缩放 + 真实 `0.002` 麦克风本底 VAD。**契约 5**：原子切屏定稿顺序、零 `as? Responses*` 向下转型，以及降级/音频属性零顶层 `AppState` 扇出。 |

---

## 4. 为何主动裁剪 2 条原语（`33 → 32 → 31`）—— 第一性原理复盘

桌面 DSL 里的每一条命令都要支付一笔永久的经常性税负：每次会话的 Tier-1 提示词 Token、双协议解析器分支复杂度、`CommandExecutor` 状态机不变量，以及多模态模型的决策熵。删掉一条糟糕的原语，往往反而能**提升表达力、同时减少 Bug**。

```mermaid
flowchart LR
    S33["原版 ChatGPT Skydive<br/>33 条原生原语<br/>(指针 5, 键盘 5, 控制 7,<br/>绘图/画布/墨水 13, 任务 3)"]
    S33 -- "裁剪 #1 (PR #2, 6d0ff9d / 508f0dc)<br/>移除冗余 drag 宏；<br/>统一到带插值的 hold + move + release" --> S32["32 条原语<br/>(指针 5 -> 4)"]
    S32 -- "裁剪 #2 (PR #47, aa3810e)<br/>移除时钟错配的 wait TIMESTAMP；<br/>升级 sleep 为 sleep MS [hard]" --> S31["Copilot Skydive (skydive_31)<br/>31 条规范正交原语<br/>(控制 7 -> 6)"]
```

### 4.1 裁剪 #1：移除 `drag`（`33 → 32`，PR #2 — `6d0ff9d` / `508f0dc`）

- **最初为何存在**：
  面向两点式拖放的便利宏（`drag X1,Y1 X2,Y2 [button] [speed]`）。
- **历史渊源**：
  早期提交（`9b2f8b2`）曾移除过独立 `drag` 动词并改用带插值的 `hold` + `move` + `release`，但在全协议对齐阶段（`360bede`）意外重新引入，导致 `SkydiveSystemPrompt` 内部出现自相矛盾：`dragGuidance` 教模型用 `hold` + 定时 `move` + `release`，而指针命令列表又列出了 `drag`。PR #2（`6d0ff9d`，合入于 `508f0dc`）彻底终结了这一分裂。
- **为何果断裁掉**：
  1. **与正交原语 100% 冗余**：`move X1,Y1` → `hold left` → `move X2,Y2 600` → `release` 足以完整表达一切直线拖拽，无需第五个指针动词。
  2. **指针状态机边界翻倍**：独立的 `executeDrag` 复制了一整套鼠标按住追踪、安全策略校验、物理中断回滚与 `InputGuard` 冲突处理（例如：鼠标键已按住时再调 `drag` 怎么办？拖拽中途双击 Esc 怎么办？）。
  3. **模型决策歧义**：同时暴露 `drag` 与 `hold` + `move` + `release` 迫使模型在两种互斥写法间摇摆。
  4. **删掉它反而让拖拽表达力严格增强**：当 `CommandExecutor.executeMove` 与 `CursorMovementPlan.plan`（`DesktopAction.swift:22–73`、`DesktopInput.swift:438–485`）自动识别 `isDragging = (heldButton != nil)`——显式 `SPEED` 走 60 Hz 线性 `.leftMouseDragged`/`.rightMouseDragged`/`.otherMouseDragged` 插值，即便 `.fast` 预设也自动走 8 步 `~48 ms` 平滑路径——正交组合立即解锁了两点式 `drag` 宏根本无法表达的三类高频桌面操作：
     - **多航点曲线拖拽**（如绕开障碍物或手绘路径）：`move X1,Y1` → `hold left` → `move X2,Y2 500` → `move X3,Y3 500` → `release`。
     - **带修饰键的拖拽**（如 Finder 里按住 Option 拖拽复制文件、按住 Shift 约束轴向）：`hold option` → `move X1,Y1` → `hold left` → `move X2,Y2 600` → `release`。
     - **拖拽中途停顿**（如触发 macOS 弹性文件夹或悬停展开 Dock/窗口）：`move X1,Y1` → `hold left` → `move X2,Y2 600` → `sleep 800 hard` → `move X3,Y3 600` → `release`。
- **闭环退役**：
  `drag` 保留在 `DesktopCommandSyntax.retiredLegacyVerbs` 中，在 `parseReplyLine`、`parseCommandLine`、`parseAppActionJSON` 与 `ReplyStreamParser` 全链路抛出 `DesktopControlError.unsupportedCommand("drag")`，并返回即刻可自愈的 Tier-3 提示：
  > `"Unsupported Skydive command drag. Compose drags with move X1,Y1, hold left|right|middle, move X2,Y2 [SPEED], then release."`

### 4.2 裁剪 #2：移除 `wait TIMESTAMP` 并升级 `sleep <ms> [hard]`（`32 → 31`，PR #47 — `aa3810e`）

- **`wait TIMESTAMP` 最初为何存在**：
  原版 ChatGPT Skydive 运行在连续 **30–50 fps WebRTC H.264 视频流**之上，每一帧入站画面都带有单调主机时钟时间戳（秒级 `TIMESTAMP`）。在连续时钟架构里，`wait TIMESTAMP` 用于把动作精准卡点到共享视频时钟的未来时刻。
- **为何裁掉 `wait`**：
  1. **传输层时钟模型错配**：Copilot Skydive 采用按回合单截图的 HTTP/2 SSE `/openai/v1/responses` 管道，多模态 TTFT 约 500–2000 ms。等到模型从 Tier-2 Header 读出 `Monotonic time` / `Frame time` 再流式吐出 `wait TIMESTAMP` 时，基于截图时刻算出的绝对截止时间几乎早已过期，绝对时钟等待在结构上不可用。
  2. **真实调用为零**：横跨 **12 月 24 日全部 30 场真机会话**，`wait` 被调用了 **0 次**，却仍持续占用 Tier-1 系统提示词 Token、解析/执行分支、`Command.waitTimestamp` 存储与 2 个专用错误分支（`invalidWaitTimestamp`、`waitTimestampTooLarge`）。
  3. **散文安全式移除**：与 `drag` 不同，`"wait"` 刻意**不加入** `DesktopCommandSyntax.retiredLegacyVerbs`（`Protocol32AndSystemPromptTests.swift:1207–1215`），因为日常英文旁白经常以 `"wait"` 开头。在 `reply` 模式下 `parseReplyLine("wait 123.4")` 安全降级为 `.prose`，而严格 `parseCommandLine` 抛出 `.expectedSkydiveAppCommand`、JSON `parseAppActionObject` 抛出 `.unsupportedCommand("wait")`。
- **零启发式重构时序原语（`sleep <ms> [hard]`）**：
  PR #47 之前，`AdaptiveWaitController` 对**所有** `sleep >= 500 ms` 一刀切启用 `EarlyExitWaitDetector`。这在启动 App 和加载网页时大幅压低了延迟，却悄悄破坏了用户主动要求的慢速节拍（如*“每秒按一次”*）、固定间隔等待与定时 `hold`——因为每次按键产生的短暂画面变化随之归于静止，检测器往往在 ~300 ms 就把 `sleep 1000` 提前掐断了！

  我们没有引入脆弱的提示意图启发式去猜用户“到底是不是真想等满”，而是采用了**按频率最优的显式语义设计**：

| 时序场景 | 语法（`reply` / JSON） | `EarlyExitWaitDetector` | 实际等待行为 | `<5 ms` 纪元可中断？ | 流量占比 |
|---|---|---|---|---|---|
| **短停顿（`< 500 ms`）** | `sleep 250`<br>`{"command":"sleep","ms":250}` | 关闭（`effectiveHard = true`） | 严格字面等待（`250 ms`） | 是（`sleepCheckingEpoch`） | 高（Spotlight / 焦点稳定） |
| **默认长等待（`>= 500 ms`）** | `sleep 1500`<br>`{"command":"sleep","ms":1500}` | **开启**（`effectiveHard = false`，100 ms 轮询前台 PID + `32×20` `SCStream` MAD） | 过渡稳定即提前返回（下限 `>= 200 ms`，上限 `1500 ms`） | 是（`sleepCheckingEpoch`） | **~95%+** *（零额外 Token！）* |
| **严格字面延时** | `sleep 1000 hard`<br>`{"command":"sleep","ms":1000,"hard":true}` | **绕过**（`effectiveHard = true`，零 PID/缩略图轮询） | 精确满额等待（`1000 ms`），保障慢速节拍、定时间隔与定时 `hold` | **是**（抢话/中止时 `sleepCheckingEpoch` `<5 ms` 唤醒） | **~5%** *（显式 1-Token 退出）* |
| ~~**绝对时钟屏障**~~ | ~~`wait TIMESTAMP`~~ | — | **已移除** *（PR #47；12 月 24 日 30 场真机会话调用 0 次）* | — | **0%** |

  每次执行的等待都会写入一条结构化 `sleep.executed` 遥测记录（`AdaptiveWaitController.swift:295–305`、`DesktopSession.swift:897, 931`），包含 `requested_mode`、`effective_mode`、`requested_ms`、`actual_ms`、`saved_ms`、`early_exited` 与 `exit_reason`（`completed` | `early_exit` | `cancelled`），让生产日志直接量化软等省时与硬等合规率。

---

## 5. DSL 设计核心启示（技术分享要点）

1. **正交性胜过便利宏。**
   移除 `drag` 既删掉了冗余解析/执行分支、消除了提示词自相矛盾，又借助带插值的 `hold` + `move` + `release` 让拖拽能力*严格更强*（支持多航点曲线拖、修饰键组合拖与拖拽中途停顿）。
2. **时序原语必须匹配底层传输的时钟模型。**
   照搬自另一种传输架构的原语会在底层时钟变化后悄然失灵。连续 30–50 fps WebRTC 视频流适合绝对 `wait TIMESTAMP`；而 TTFT ~2 s 的按回合 HTTP/2 SSE 管道天然属于“相对时长 + 视觉稳定检测”。
3. **默认行为为 95% 主路径优化，为 5% 特殊路径留出 1-Token 显式开关——永远不要靠启发式瞎猜。**
   让纯 `sleep <ms>` 默认软自适应可在几乎所有 UI 过渡中省 Token 省延迟，而 `sleep <ms> hard` 为慢速节拍与定时长按提供了毫不含糊的显式契约，且从不牺牲 `<5 ms` 的可中断性。
4. **冷酷统一坐标空间。**
   把每一次指针动作、人工确认框、矢量高亮、Liquid Glass 卡片、浮动画布与 `ink` 笔迹全部锁死在同一张图片像素网格内，并把提示词中的排版尺寸动态换算进同一套网格，能整类消灭 Retina 与多显示器缩放 Bug。
5. **用可执行契约测试强锁「协议—提示词—执行器」双射。**
   一条 DSL 同时活在四个地方：枚举、双解析器、执行器与系统提示词。正如 `360bede` 短暂意外重新引入 `drag` 所证明的，只有断言精确数量、对提示词示例跑往返解析并锁死报错文案的确定性单测，才能让四层代码永不脱节。

---

## 附录：已核验实现与契约速查（`c097ef9`）

| 模块路径 | 核心符号 | 已核验契约与常量 |
|---|---|---|
| `swift/Sources/CopilotSkydive/Skydive/SkydiveAppEvent.swift` | `SkydiveAppEvent.Command.Kind`、`CursorSpeedPreset`、`MoveSpeed`、`Point`、`Placement`、`Style`、`CanvasOperation`、`Ink.Tool`、`Ink.Gesture` | 精确 **31** 个 `Command.Kind`（`4` 指针、`5` 键盘/文本/热键、`6` 控制、`10` 绘图、`3` 画布/墨水、`3` 任务）；`11` 种 `Ink.Tool`；`12` 种 `Ink.Gesture`；`7` 种 `CanvasOperation`；`hardSleep: Bool` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopCommandSyntax.swift` | `DesktopCommandSyntax`、`retiredLegacyVerbs`、`parseReplyLine`、`parseAppActionJSON`、`parseAppActionObject`、`splitInlineProseAndCommand`、`classifyPartialLine`、`parsePartialInkText1`、`ReplyStreamParser` | 双协议 `reply` + `skydive_v1` JSON 解析器；27 个废弃动词（含 `drag`，不含 `wait`）；紧凑前缀（`moveX,Y`、`scrollDY[,DX]`、`sleepMS`）；`ink pen up` 属性容错（`!seenPoint`）；`maxTextUTF16Length = 4096` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopControlError.swift` | `DesktopControlError`、`drawingUsageHint(for:)` | **74** 种类型化错误（含 **18** 条原版逐字 Ink 诊断），产出精确 Tier-3 `"Use ..."` 提示；`.unsupportedCommand("drag")` 引导至 `move` → `hold` → `move` → `release` |
| `swift/Sources/CopilotSkydive/DesktopControl/SymbolicHotKeys.swift` | `SymbolicHotKey`、`SymbolicHotKeyDispatcher` | **34** 个具有唯一 Apple ID 的 macOS 符号热键（`CopySymbolicHotKeys` + `com.apple.symbolichotkeys` + 标准回退） |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopInput.swift` | `DesktopInput`、`InputGuard`、`PressPacing`、`CommandExecutor`、`releaseAllHeldInputs()` | 严格 `release`-first 守卫；`rapidUnmodified`（`10ms` + `15ms` = `~25ms/键`）、`standard`（`18ms` + `24ms`）、`boundaryKeyCodes = [36, 48, 53]`；原子释放顺序：普通键 → 鼠标键 → 修饰键；sleep 封顶 `<= 60,000 ms` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopAction.swift` | `CursorMovementPlan`、`PointerAccelerationProfile`、`PointerController` | `fast`（未按住 `0ms` / 拖拽 `8` 步 `~48ms`）、`balanced`（`1200 pt/s`）、`deliberate`（`650 pt/s`）@ `600pt` 对数曲线；显式 `SPEED >= 1` 60 Hz 线性插值 |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopText.swift` | `DesktopText`、`DesktopText.Layout`、`PeriodSubstitutionGuard`、`TypeTextToken` | `maxLiteralTextUTF16Units = 4096`、`shortTextNaturalTypingThreshold = 40`、`unicodeChunkSize = 20`、不拆代理对的 `chunkUTF16`、`NSAutomaticPeriodSubstitutionEnabled` 守卫 |
| `swift/Sources/CopilotSkydive/Skydive/VirtualInput.swift` | `VirtualInput.performOffMain`、`postMouseDrag`、`postUnicodeChunk`、`triggerShowDesktop` | 离主线程串行 `.userInteractive` 队列（`com.copilot.skydive.virtual-input`）；`CoreDockSendNotification` `"com.apple.showdesktop.awake"` 快路径 + AppKit 回退 |
| `swift/Sources/CopilotSkydive/Capture/CoordinateResolver.swift` | `CoordinateValue`、`CoordinateSpec`、`DisplayCoordinateSpace`、`CoordinateResolver.resolveStrict` | 统一图片像素 ↔ CoreGraphics 显示点权威投影 |
| `swift/Sources/CopilotSkydive/Skydive/AdaptiveWaitController.swift` | `TurnEpochCoordinator`、`EarlyExitWaitDetector`、`SleepExecutionOutcome`、`performAdaptiveSleep`、`sleepCheckingEpoch`、`interCommandSettleNs` | `>= 500ms` 软提前退出（`100ms` 轮询、`200ms` 下限、`macroJumpThreshold = 8.0`、`settleThreshold = 2.2`）；`hard` / `<500ms` 绕过；`<5ms` 纪元唤醒；`sleep.executed` 遥测字段 |
| `swift/Sources/CopilotSkydive/Skydive/RapidPressBurstWatchdog.swift` | `RapidPressBurstWatchdog` | 连续 `>= 3` 步快按激活；第一层前台 PID 中止；第二层连续 `2` 次视觉无操作中止（`thumbnailMaxBlockMAD < 3.5`、`95ms` `SCStream` 无损伤间隔） |
| `swift/Sources/CopilotSkydive/DesktopControl/InkTracking.swift` | `InkLayer`、`DisplayInkState`、`InkStroke`、`InkText`、`BackdropContrastResolver` | 11 工具状态机墨水引擎；原子 `resolvePoints`；流式 `ink text1` 暂存/恢复（`beginOrUpdateStreamingText1`、`finalizeStreamingText1`、`cancelStreamingText1`）；Rec.709 阈值 `0.35` |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopDrawingOverlay.swift` & `DrawingLabelLayer.swift` | `DesktopDrawingOverlay`、`DrawingLabelLayer`、`LabelFontStyle` | 规范矢量/卡片/标签注册表；唯一 `[a-z0-9_-]` ID；11 种 Apple Dynamic Type 样式（`largetitle..caption2`）；行内 `[[sf:...]]` SF Symbols |
| `swift/Sources/CopilotSkydive/DesktopControl/DesktopCanvasWindows.swift` & `UI/DesktopCanvasPanel.swift` | `DesktopCanvasWindows`、`DesktopCanvasPanelController`、`InkOverlayPanel`、`InteractiveOverlayPanel`、`applyCornerClip` | 7 种画布操作；鼠标穿透 `InkOverlayPanel`；非激活交互式 `GlassPlatter` 与 `FloatingCanvasWindowView`（`cornerRadius = 20`），配连续圆角裁切 + 原生 `hasShadow = true` |
| `swift/Sources/CopilotSkydive/DesktopControl/InkTextPillAnimation.swift` & `Skydive/DesktopOverlayProjector.swift` | `InkTextPillPhase`、`InkTextPillTiming`、`DesktopSession.wireOverlayAppStateCallbacks` | 8 阶段胶囊动效编排（`265ms` 入场与 SSE 重叠）；权威存储 → `AppState` 单向投影 |
| `swift/Sources/CopilotSkydive/Skydive/SkydiveAppSession.swift` | `SkydiveAppSession`、`TaskItem`、`PendingConfirmReview`、`Inspection` | 任务生命周期（`task.activate`、`task.dismiss`、`task.finish`）+ `confirm`/`confirm.cancel` 状态机 |
| `swift/Sources/CopilotSkydive/Skydive/SkydiveSystemPrompt.swift` | `SkydiveSystemPrompt`、`buildSessionPrompt`、`buildTurnHeader`、`errorUsageHint` | Tier-1 动态像素尺寸换算（31 命令、34 热键、11 标签样式、11 墨水工具、零 TTS、应用无关）、Tier-2 回合头、Tier-3 逐字报错提示 |
| `swift/Tests/CopilotSkydiveTests/Protocol32AndSystemPromptTests.swift` & `ArchitectureContractTests.swift` | `Protocol32AndSystemPromptTests`、`ArchitectureContractTests` | 可执行 31 命令双射、34 热键、`drag`/`wait` 退役、`sleep [hard]` 与遥测、契约 1–5 |

### 关键可观测性遥测事件

- `protocol_timing`（`commandProtocol: "skydive_31"`、`stage`: `"first_token"` / `"first_command_dispatch"`、`latencyMs`、`schemaPromptChars`）— 追踪 31 命令协议下的流式延迟（`DesktopSession.swift:1760–1765, 2163–2168`）。
- `sleep.executed`（`requested_mode`、`effective_mode`、`requested_ms`、`actual_ms`、`saved_ms`、`early_exited`、`exit_reason`）— 量化软提前退出节省的时间与严格 `sleep hard` 合规性（`AdaptiveWaitController.swift:295–305`、`DesktopSession.swift:897, 931`）。
- `turn.ttf_meaningful`（`kind`: `"ink_text1"` / `"prose"`、`streamed: true`）— 度量与 SSE 生成重叠的用户可见首字输出时间（`DesktopSession.swift:1853, 1865`）。
