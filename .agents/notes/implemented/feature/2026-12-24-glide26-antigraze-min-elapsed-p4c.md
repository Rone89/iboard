# Agent Note: P4-C 26 键 `.smoothDecay` 41–55 ms 防蹭键时长底线（P1 收口）

Status: implemented

## Problem

在 192 条 P0/P1 起滑意图评测夹具（`platforms/ios/scripts/glide-start-intent-eval.sh`）上，现网 26 键默认起滑曲线 `.smoothDecay` 虽然实现了 `138/138 (0.0% 漏判)`，但点按总误触发率仍达 **`11.8% (6/51)`**，包括 2 笔点按蹭键误起滑后被丢弃而**吞掉点按**（`graze-gh-24pt-35ms-t249/t250`）、2 笔快速短扫直接**误成滑行**（`graze-brush-1.2w-35ms-t20/t249`）以及 2 笔双指滚打抢先起滑（`twofinger-early-rollover-40ms`、`twofinger-multi-touch-50ms`）。

根因在于 `.smoothDecay` 的 `smoothDecayPeakMinElapsed` 仅 `22 ms`（在 `t=350 ms` 衰减至 `0 ms`），且 `exemptsFarMovesFromMinimumElapsed = true` 允许 `1.15W` 短扫绕过一切时长检查；而备选的 `.gatedDecay` / `.gboardSpec` 将连打时长闸拉到 `250 ms`，虽能拦截部分蹭键，却导致 `short_cross_key` 漏判 `5–7` 笔、20–249 ms 接滑窗口 112 词命中骤降至 `31–48/112`。

## Decision

基于实测边界（377 笔真机 26 键滑行最短 `187.5 ms`，138 条合成合法滑行最短 `60.0 ms`，120Hz 5 帧快滑首达为 `41.67 ms`，而误触蹭键/早滚打均落在 `26–40 ms`），仅在 **26 键 `.smoothDecay`** 上收敛温和的防蹭键时长底线（**九键 100% 不改动**）：

1. **`platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift`**：
   - 新增 26 键常数 `twentySixKeySmoothDecayFloorMinElapsed = 0.041`（`41 ms`，严格 `< 41.67 ms` 120Hz 5 帧且严格 `> 40 ms` 蹭键/早滚打）与 `twentySixKeySmoothDecayPeakMinElapsed = 0.055`（`55 ms`，在 `350 ms` 窗口内按既有余弦平滑回落至 `41 ms`）。
   - 26 键 `.smoothDecay` 设置 `exemptsFarMovesFromMinimumElapsed = false`（杜绝 `35 ms` 1.2W 快速蹭键绕过时长底线），九键继续保持 `22 ms → 0 ms` 且 `exemptsFarMovesFromMinimumElapsed = true`。
2. **`platforms/ios/KeyboardTests/input/GlideTypingTests.swift`**：
   - 更新 `testSmoothDecayStartThresholdCurveDecaysMonotonicallyWithoutChangingDiscreteDefault`，分别断言九键（`22ms → 0ms`）与 26 键（`55ms → 41ms`、`exemptsFarMovesFromMinimumElapsed == false`）的曲线边界，并覆盖 `35 ms` 蹭键拦截与 `42/56 ms` 合法跨键放行。

## Alternatives considered

- **直接切到 `.gatedDecay` 或 `.gboardSpec`**：20–249 ms 接滑窗口会将合法短滑（`100–220 ms`）误杀 5–7 笔，且 112 条基线词在 20–249 ms 间隔的命中率跌至 `31–48/112`，体感发粘不可接受。
- **将底线提高至 `52 ms` 以一并拦截 `twofinger-multi-touch-50ms`**：会推迟 `41.67 ms` 的 120Hz 干脆快滑首帧起滑并逼近 `60 ms` 合法短滑边界；`41 ms` 在零延迟增加（`+0.0 ms`）与高拦截率之间达到最优平衡。

## Consequences

- **192 项 P0/P1 意图离线对照（`glide-start-intent-eval.sh`）**：
  - 意图滑行命中稳守 **`138/138 (0.0% 漏判)`**，起滑延迟 P50/P95 维持 **`58.3 / 75.0 ms`（`+0.0 ms`）**；
  - **点按误成滑行由 `2/51` 降至 `0/51 (0.0%)`**，**蹭键 `graze` 由 `14/18` 升至 `18/18 (100%)`**，**双指滚打 `two_finger` 由 `5/7` 升至 `6/7`**，点按总误触发率由 **`11.8% (6/51)` 降至 `2.0% (1/51)`（`-83.3%`）**；
  - 固定 112 词 × 6 档点按间隔（`idle / 20 / 249 / 250 / 251 / 500 ms`）全部保持 **`112/112`**，P50/P95 零变化（`50–60 ms`）。
- **回归门禁**：`check_iboard_compat.sh` `224/224` 全通过，`MSIMEKeyboardTests` 滑行核心单测套组全绿，`pnpm run verify-notes` 通过。
