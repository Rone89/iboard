# Agent Note: 合成起滑意图评测集与 Gboard 研究规格实验曲线（`.gboardSpec`）

Status: implemented

## Problem

基于 [26 键起滑阈值曲线抽象](./2026-11-30-glide-26key-geometry-and-start-threshold.md)，仓库已有 `.discrete`、`.smoothDecay`（出厂默认）和 `.gatedDecay`（`0.5s` 窗、`4.0W → 0.45W`）三条曲线，但仍缺少两块验证能力：

1. 现有合成基线回放只包含 112 条意图滑行样本，无法分别衡量点按、蹭键、键缝起手、长按、双指快打、取消和短距离跨键下的误起滑率与漏判率；`GlideStartReplay` 也依赖人工导出真实日志，没有零外部依赖的自包含对照命令。
2. 现有 `.gatedDecay` 与 Gboard iOS 2.3.19 静态反汇编规格（`250 ms` 点按后窗口、`5.0W → 0.35W`、`250 ms → 20 ms`、快速移动检测锁存 `p_last` 而非 `p_prev`、最常见键宽 `W`、时间和距离严格 `>`）存在参数与语义差异，需要独立实验曲线而不影响默认 `.smoothDecay` 或既有 `.gatedDecay`。

## Decision

1. **新增自包含 P0 意图评测夹具与 CLI 入口**（[glide_start_intent_cases.json](../../../../platforms/ios/scripts/glide-start-replay/fixtures/glide_start_intent_cases.json)、[IntentEval.swift](../../../../platforms/ios/scripts/glide-start-replay/IntentEval.swift)、[glide-start-intent-eval.sh](../../../../platforms/ios/scripts/glide-start-intent-eval.sh)）：
   - 夹具包含 192 条带显式意图标签的合成样本（112 条固定 26 键基线滑行、24 条短跨键滑行、2 条九键滑行、15 条纯点按、3 条九键同键点按、18 条边缘蹭键、4 条键缝起手、4 条长按/慢漂、7 条双指快打/滚指、3 条取消/重置），不依赖外部仓库或词库资源，可在无 Xcode 工程下经 `swiftc` 直接运行。
   - 报表将滑行漏判率、点按误起滑（成滑行 / 被兜底丢弃）、取消结局、成功起滑时间 P50/P95、较 `.smoothDecay` 的配对得失及 112 条基线在 `idle / 20 / 249 / 250 / 251 / 500 ms` 下的扫描结果分列输出，并支持 `--details` / `--csv`。
   - 对已进入起滑态的系统取消样本，`IntentEval` 标注为 `cancelled_after_start`（识别器在 `touchesCancelled` 走 `onCancelled` 而非提交），避免误报成已提交滑行。
2. **新增独立实验曲线 `.gboardSpec`**（[GlideTyping.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift)、[GlideTypingGesture.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)、[GlideStartReplay.swift](../../../../platforms/ios/scripts/glide-start-replay/GlideStartReplay.swift)、[main.swift](../../../../platforms/ios/scripts/glide-start-replay/main.swift)、[GlideStartAbView.swift](../../../../platforms/ios/App/Sources/settings/GlideStartAbView.swift)）：
   - **默认仍为 `.smoothDecay`**；九键遇到 `.gboardSpec` 回退至 `.smoothDecay`，不改动九键策略与既有 `.discrete` / `.smoothDecay` / `.gatedDecay` 行为。
   - 仅在 26 键启用 `.gboardSpec` 时，以 `mostCommonKeyWidth` 计算 `W`（避免 `l` 等加宽键拉偏阈值），在 `gboardDetectsFastMovement`（整数毫秒差 `dt >= 1` 且步长严格 `> 1.5 * W / 1000 * dt`）首次命中时锁存当前点 `p_last` 与时刻，并在 `elapsedMs` 自 `p_last` 起算、`sinceTap < 250 ms`（`gboardIsAfterTapping`）时于 350 ms 窗口（`elapsedMs <= 349`）内线性衰减 `5.0W → 0.35W` 与 `trunc((elapsedMs / -350) * 230 + 250)`（`250 → 20 ms`）；时间和距离均采用严格大于 `>`。
   - 非负数截断函数 `gboardTruncatedMs` 补偿 `1e-9` ms 浮点减法噪声（例如 `0.48 - 0.13` 秒按 `350 ms` 处理）。
   - 保留 `downKey` 退出校验与 `allowsVerticalGlide` 上滑保护（越过 `fastMoveDetectedY` 回落时永久解除），不叠加 16% 目标键内缩与 `0.85W` 键缝下限，以忠实暴露规格参数本身的防误触与短划代价。
3. **补充边界单元测试**（[GlideStartSpecTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideStartSpecTests.swift)）：覆盖最常见键宽、`249/250/251 ms`、`0/349/350 ms`、快速移动速度与 `dt == 0`、时间与距离严格相等边界、按下停顿后从 `p_last` 起算、上滑保护解除及九键回退。

## Alternatives considered

- **直接修改 `.gatedDecay` 为 Gboard 规格参数**：会让既有 A/B 历史曲线失真，无法在同一份数据上对比 `0.5s / 4W→0.45W / p_prev` 与 `250ms / 5W→0.35W / p_last` 的差异，因此另立 `.gboardSpec`。
- **把 `.gboardSpec` 设为默认曲线**：实测表明它在点按后 249 ms 内会漏掉大多数短滑且在空闲态因 `0.35W` 无内缩/键缝下限导致蹭键与键缝误触发升高，在没有真机正向收益前不改变默认。
- **评测夹具直接读取相邻 `gboard` 目录**：违反干净检出可独立构建与测试的约定，因此将合成坐标固化为仓库内自包含 JSON。

## Consequences

- **收益**：
  - 无需词库资源或 Xcode 工程即可在 macOS 上一条命令复现四条起滑曲线的意图对照与边界验证。
  - 实测结论（192 条合成意图样本）：
    - `smoothDecay` / `discrete`：滑行命中 `138/138`（漏判 `0.0%`，P50/P95 `58.3 / 75.0 ms`），点按误触发 `6/51`（`11.8%`：成滑行 `2`、兜底丢弃 `4`），固定 112 条基线在所有测试间隔均为 `112/112`（`50/60` 或 `60/60 ms`）。
    - `gatedDecay`：滑行命中 `131/138`（漏判 `5.1%`），点按误触发 `7/51`（`13.7%`），112 条基线在 `20/249/250/251 ms` 均为 `48/112`（`210/240 ms`）。
    - `gboardSpec`：滑行命中 `133/138`（漏判 `3.6%`，P50/P95 `70.0 / 90.0 ms`），点按误触发 `10/51`（`19.6%`：成滑行 `3`、兜底丢弃 `7`）；虽拦住了 `longpress-a-550ms-ultra-slow-0.5w` 和 `20/249 ms` 的短快蹭，但因缺少 `0.85W` 键缝下限与 `16%` 内缩而在空闲 `14/16.8 pt` 蹭键与键缝滚移上新增误触发；112 条基线在 `20/249 ms` 仅 `31/112`（`220/260 ms`），`250/251 ms` 立即回到 `112/112`（`80/90 ms`）。
  - 因此 `.gboardSpec` **仅保留为实验选项**，出厂默认维持 `.smoothDecay`。
- **代价与后续验证缺口**：
  - 合成意图集不等同于真机手指分布，仍需在真机采集和有 `target/ios` 资源的完整模拟器测试中复核；
  - `GlideStartSpecTests` 已通过轻量 XCTest shim 独立执行 `7/7` 通过，完整 `MSIMEKeyboardTests` 与 `MSIMEApp` 宿主编译需等本机暂存 `target/ios/simulator` 原生库与词库资源后补跑。
