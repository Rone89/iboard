# Agent Note: 组合桥接确定性化与中英混滑无损剪枝提速

Status: implemented

## Problem

在 [起滑回放测试修复与 ONNX `s4_blind_eval` 审计](../testing/2026-12-21-glide-start-replay-test-fix-and-onnx-s4-audit.md) 中遗留两个性能与确定性问题：

1. **`long/cut23` 非确定性波动（`18/20 ↔ 19/20`）**：[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs) 原先使用 `COMPOSITIONAL_BUDGET_MS = 5`（整数除法 `5 / 2 = 2 ms`）按字母表 `0..26` 墙钟早退。实测连续 6 次运行全部在 `2.00–2.14 ms` 触发 `[COMP_RIGHT_TO]`，系统性歧视以 `w/x/y/z` 开头的后半词（`you'xiang` 仅差 `0.05 ms` 就在 `谷歌邮箱` 与 `谷歌偶像` 间翻转）。
2. **`bilingual-en/16` 延迟偏高（`4.0` 时 P50 `19.74–21.42 ms`、`10.0` 时 `23.51–25.92 ms`，P95 `54.38–58.49 ms`）**：分项计时推翻了“英文解码变慢”的初始猜测——`decode_english_words` 自身仅耗时 `0.03–2.03 ms`（P50 `~0.75 ms`），真正占 75%–95% 耗时的是 `bilingual_glide` 排在英文解码之前对最多 6 条伪中文拼音执行的 `query_raw_candidates`（如 `good` 英文 `0.83 ms` 得 `1.87`，6 条 `18.57–21.12` 的假中文查表烧掉 `25.4 ms`；`project` 烧掉 `43.1 ms`；`tomorrow` 烧掉 `61.1 ms`）。

## Decision

保留 `4aae93d620`（`SHAPE_DIR_SCALE = 10.0`）为独立提交不动，在三个文件内实施 100% 确定性与数学无损优化：

1. **移除 `compositional.rs` 墙钟早退，改为分层确定性扫描**（[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs)）：
   - 删除 `COMPOSITIONAL_BUDGET_MS`、`Instant::now()`、`debug_scale` 与墙钟检查；
   - 主起止锚点（`anchor_rank == 0`）完整扫完所有可达桶，消除字母序偏置与跨次运行抖动；
   - 次级锚点（`anchor_rank > 0`）受确定性计数上限 `SECONDARY_SIDE_EVAL_CAP = 5200` 约束。
2. **英文分桶无损剪枝与缓冲复用**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）：
   - 新增 `english_bucket_pairs_sorted_with_dist`、`english_bucket_can_beat` 与 `score_english_dual_bounded_with_buf`，使 `decode_english_words` 复用栈上 `dp_rows` 并整桶跳过不可能胜出的远端 `(first, last)` 桶；
   - 在 `eval_shape_template_bounded` 的 `dir_mismatch` 循环中加入增量超界早退（不改变任何得分）。
3. **中英混滑前置英文解码并无损跳过无效中文查表**（[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）：
   - 在 `bilingual_glide` 中先执行极轻量的 `decode_english_words` 并读取语言偏好折扣 `cn_pref_discount`（`0.5` 或 `0.0`）；
   - 按下游候选截断条件 `ceiling = best + 10.0` 计算 `cn_ceiling = min_en_cost + 10.0 + cn_pref_discount`，对 `h.cost > cn_ceiling`（数学上绝对无法入榜）的伪中文读音跳过 `query_raw_candidates`。

## Verification

| 指标 | `4.0` 基线 | `10.0` 优化前 | `10.0` 本次优化后 | 对比变化 |
| --- | ---: | ---: | ---: | --- |
| `bilingual-en/16` Top-1 / P50 | 16/16 / `19.74–21.42 ms` | 16/16 / `23.51–25.92 ms` | **16/16 / `14.35–14.87 ms`** | 较 `4.0` 快 `~5.9 ms`（`-30%`），较 `10.0` 快 `~10.0 ms`（`-41%`） |
| `bilingual-en/16` P95 | `54.30–58.77 ms` | `54.38–58.49 ms` | **`32.97–34.72 ms`** | 下降约 `40%` |
| `long/cut23` Top-1 | `17/20`（5/5） | `18/20 ↔ 19/20`（波动） | **`19/20`（9/9 稳定）** | 彻底消除波动，稳定救回 `谷歌邮箱` |
| `long/cut23` P50 / P95 | `9.17–9.44 / 19.00–19.83 ms` | `10.07–10.34 / 17.98–18.46 ms` | `10.15–10.57 / 18.16–19.47 ms` | 基本持平 |
| `s4_blind_eval`（ONNX `8x448`）`holdout_26key` | 592/617 | 594/617 | **594/617 (96.27%)** | `+0/-0`（`McNemar p=1.0000`） |
| 无 ONNX `dev_26key` / `holdout_26key` | 204/217 / 586/617 | 206/217 / 588/617 | **206/217 / 588/617** | 零回归 |
| `cargo test --locked --offline -p msime-engine --lib glide` | — | 241 passed | **241 passed; 0 failed; 3 ignored** | 全过 |

## Alternatives considered

- **仅将 `COMPOSITIONAL_BUDGET_MS` 由 `5` 放宽至 `10`**：仍依赖墙钟 `elapsed()`，在低配或后台负载较高设备上依旧会出现按字母序截断与非确定性波动，因此改为分层确定性评估配额。
- **在 `bilingual_glide` 中使用启发式分差直接砍掉中文候选**：可能损害模糊边界下中英文混滑的中文召回；改为按精确 `ceiling = best + 10.0` 与语言偏好折扣推导无损 `cn_ceiling`，保持结果等价。

## Consequences

- **收益**：彻底消除了长词切角 `compositional.rs` 的墙钟非确定性与字母序偏置；大幅削减中英混滑滑英文词时的无谓中文查表开销，使 `bilingual-en/16` 不仅完全抵消 `4aae93d620` 带来的 `+3.8 ms` P50 回退，还比原 `4.0` 基线快约 30%–40%。
- **后续边界**：`long/cut23` 仍余 `快递单号`（1 条未命中）与 `daily/cut` 的 `稍等` 等既有难点；完整 `MSIMEClientTests` / `MSIMEApp` 模拟器验收与真机 `RCe2027` 测试仍待准备 `target/ios/EngineResources` 与 `GlideEngine.xcframework` / `glide.wmdict`。
