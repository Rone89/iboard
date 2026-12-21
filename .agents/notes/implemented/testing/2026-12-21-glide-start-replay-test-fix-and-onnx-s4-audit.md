# Agent Note: 起滑回放测试修复、`long/cut23` 波动定位与 ONNX `s4_blind_eval` 隔离对照

Status: implemented

## Problem

在基于 `4aae93d620` 推进下一轮计划时，需解决四个核查项：

1. [GlideStartReplayTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideStartReplayTests.swift) 第 77–78 行在 `g -> k`、120 Hz 测试中统一把按下帧 `events[0]` 传为参照原点，导致 `gboardSpec`（按 SPEC §4.4 锁存首次检出快速移动的当前点 `p_last`）返回第 4 帧（33.33 ms）而断言失败（`9/10`）。
2. `glide26_eval` 的 `long/cut23` 连跑四次出现 `19/20`、`18/20`、`18/20`、`18/20` 的非确定性波动，原因未明。
3. 方向权重 `SHAPE_DIR_SCALE: 4.0 -> 10.0`（独立提交 `4aae93d620`）需要补齐逐条配对 ID（含 `holdout_26key` Top-1 `+2` 与 Top-3 `-1`）、英文/双语延迟及相同 `8x448` ONNX 模型下的 `s4_blind_eval` 隔离对照。
4. 需要明确九键 `daily/cut`（19 条）与 `multi-stroke/16`（6 条）失误分类，并采集九键 `dev_ninekey.jsonl` 的 ONNX 基线，同时确认模拟器 XCTest/App 构建缺项。

## Decision

1. **修正 `GlideStartReplayTests.swift` 中 `gboardSpec` 的参照计时原点**（不改动产品起滑实现或其余三条曲线预期）：
   - 对 `.smoothDecay` / `.discrete` / `.gatedDecay` 仍以按下帧 `events[0]` 为原点、`from: 1`；
   - 对 `.gboardSpec` 使用 `GlideTyping.gboardDetectsFastMovement` 寻找首次触发快速移动的当前帧作为原点 `p_last`，自 `index + 1` 开始判定。
   - 本机 macOS 离线执行（`GlideTyping.swift` + `GlideStartTouchRecorder.swift` + `GlideStartReplay.swift` + `HostStubs.swift` + 轻量 XCTest shim）两组起滑测试 **17/17 全部通过，0 断言失败**。
2. **锁定 `long/cut23` 波动根因为 `compositional.rs` 的 `2 ms` 墙钟早退**：
   - 在 [compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs#L28) 中 `COMPOSITIONAL_BUDGET_MS = 5`，整数除法 `5 / 2 = 2 ms`；
   - 连续 6 次带超时抓拍的 `glide26_eval` 全部在 `ms = 2.00–2.14` 处触发 `[COMP_RIGHT_TO]`（`evals = 2779–4311`）。后半词 `you'xiang`（`谷歌邮箱`）以 `y` 开头，按字母表 `0..26` 扫至 `y` 时刚好压在 `2 ms` 临界线上，快 `0.05 ms` 即命中（`19/20`），慢 `0.05 ms` 即早退为 `谷歌偶像`（`18/20`）。
   - 本轮仅记录根因，暂不修改预算常量以免混入无关行为变更。
3. **完成 `SHAPE_DIR_SCALE` `4.0` vs `10.0` 的全隔离配对对照（`4aae93d620` 为独立单提交，可直接 `git revert 4aae93d620` 单独回退，不耦合起滑开关）**：

### `s4_blind_eval` 隔离对照（同一 `rerank-v2` `8x448` ONNX 模型，`learning=false`，`msime-glide.bin` 已映射）

| 数据集 | 权重 | Top-1 | Top-3 | Top-5 | Top-10 | P50 / P95 | 失败层级 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `dev_26key` (`n=217`) | `4.0` | 204/217 (94.01%) | 216 | 217 | 217 | 9.77 / 19.05 ms | `reading_miss 9, top3 4` |
| `dev_26key` (`n=217`) | `10.0` | **206/217 (94.93%)** | 216 | 217 | 217 | 10.16 / 21.56 ms | `reading_miss 7, top3 4` |
| `holdout_26key` (`n=617`) | `4.0` | 592/617 (95.95%) | 611 | 614 | 616 | 9.03 / 24.78 ms | `reading_miss 13, top3 10, top10 2` |
| `holdout_26key` (`n=617`) | `10.0` | **594/617 (96.27%)** | 610 | 614 | **617** | 9.54 / 24.79 ms | `reading_miss 11, top3 10, top10 2` |
| `dev_ninekey` (`n=153`) | `10.0` | 126/153 (82.35%) | 146 | 150 | 152 | 2.91 / 7.62 ms | `recall 1, top3 20, top10 6` |

- **配对逐条得失（`4.0 -> 10.0`，无 ONNX 与带 ONNX 集合完全一致）**：
  - `dev_26key`（`+2/-0`，McNemar `p=0.5000`）：新增 `d26_0167 做的 #2→#1`、`d26_0175 对方 #2→#1`；`d26_0185 语言 #3→#2`。
  - `holdout_26key`（`+3/-1`，净 `+2`，McNemar `p=0.6250`）：新增 `h26_0475 有点 #2→#1`、`h26_0515 整体 #2→#1`、`h26_0528 达到 #2→#1`；丢失 `h26_0466 当年 #1→#3 (答辩)`；Top-3 `-1` 源自 `h26_0518 有时 #3→#4`；`person_name` 的 `h26_0318 王芳` 由 `MISS` 升至 `#5`（无 ONNX Top-5 `614→615`、`person_name` Top-10 `44→45`）。
- **固定 `SHAPE_DIR_SCALE = 10.0` 下 ONNX 自身收益**：`holdout_26key` 由 `588/617 (95.30%)` 升至 `594/617 (96.27%)`（`+6`：`context_disambig 23→26/27`、`multi_stroke_2_to_6 49→52/54`）。
- **`glide26_eval` 5× 重复对照（`4.0` vs `10.0`）**：
  - `daily/center` 均 `46/48`（commit `8.42–8.80 / 20.47–20.98 ms` vs `8.53–8.81 / 20.89–21.15 ms`；preview `1.67–1.85 / 6.15–6.61 ms` vs `1.85–1.90 / 6.16–6.44 ms`）；
  - `daily/cut_offset` 稳定 5/5 由 `42/48` 升至 **`43/48`**；
  - `long/cut23`：`4.0` 稳定 5/5 为 `17/20`（丢 `谷歌邮箱`/`明天见`/`快递单号`），`10.0` 稳定救回 `明天见`（5/5 为 `18/20`，`compositional.rs` 未超 `2 ms` 时为 `19/20`；P50 `9.17–9.44 → 10.07–10.34 ms`，P95 `19.00–19.83 → 17.98–18.46 ms`）；
  - `bilingual-en/16` 全部 10 次均 **`16/16 (100.0%)`**，但 P50 由 `19.74–21.42 ms` 增至 `23.51–25.92 ms`（`+3.8 ms`，P95 基本持平 `54.3–58.8` vs `54.4–58.5 ms`）。
- **九键失误分类（`ninekey_glide_eval`）**：
  - `daily/cut` 19 条失误：15 条在 `center` 已存在的同键/近路径词频排序歧义（`你好/谢谢/地址/医院/老师/草莓/包子/香蕉/商店/超市/一起/转账/招商/倒霉/哥哥`），4 条为切角新增退化（`鸡蛋 MISS`、`稍等 #9→MISS`、`滑行 #3`、`姐姐 #2`）。
  - `multi-stroke/16` 6 条失误：5 条为前缀词/单字劫持连带失误（`招商`、`我想吃草莓`、`给我发地址`、`找我们老师`、`去超市买水果`），1 条为跨笔多切一字（`去楼下取快递 → 去楼下去快递`）。

## Alternatives considered

- **为让旧测试通过给所有曲线统一后移一帧**：违背 `.smoothDecay` / `.discrete` / `.gatedDecay` 语义，已否决。
- **在未获确认前顺手改大 `COMPOSITIONAL_BUDGET_MS` 或改动九键逻辑**：为避免混入多个行为变更，本轮仅锁定根因并分类，留待后续单独立项。

## Consequences

- **已验证**：`GlideStartReplayTests` + `GlideStartSpecTests` 17/17 离线通过；`s4_blind_eval`（macOS `aarch64-apple-darwin` 精简 ORT + `8x448` `rerank-v2`）已在本机跑通。
- **待决策与未执行项**：
  - `4aae93d620` 的 `SHAPE_DIR_SCALE = 10.0` 虽在开发集与保留集（有/无 ONNX）均净 `+2` 且 Top-10 达 `100%`，但样本差异未达统计显著（McNemar `p=0.6250`），且伴随 `h26_0518` Top-3 `-1`、`h26_0466` Top-1 `-1` 以及 `bilingual-en/16` P50 `+3.8 ms`；是否合入主干或单独回退待审阅。
  - `xcodegen generate` 确认缺失 `target/ios/EngineResources`（完整词库锁集合）；同时 `~/Desktop/GlideKeyboard/build/` 不存在（缺少 `GlideEngine.xcframework` 与 `glide.wmdict`），故完整 `MSIMEKeyboardTests` / `MSIMEApp` 模拟器运行与真机 `RCe2027` 验收仍待准备上述制品后执行。
