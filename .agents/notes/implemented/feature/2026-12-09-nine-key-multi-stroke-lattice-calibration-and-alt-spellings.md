# Agent Note: 九键多笔连滑词网格跨段定标、选池多样性与首笔拼音快切

Status: implemented

## Problem

在完成 [九键滑行引擎 Gboard 超越级升级](./2026-12-05-glide-gboard-surpass-engine-upgrade.md) 与 [尾键回勾与拼音边缘渐隐修复](../bug-fix/2026-12-07-nine-key-glide-end-bounce-and-spelling-edge-fade.md) 后，对 59 条真机多笔连滑链（其中 39 条为无中途编辑/退格的纯连续滑行并带真实确认结果）以及 16 组合成连滑评测 `multi-stroke/16` 做专项审计，发现四项结构性缺陷导致真机纯连滑 `Top1` 仅 `17/39 (43.6%)`、合成 `multi-stroke/16` `Top1` 仅 `10/16 (62.5%)`：

1. **跨段层 `(start, end)` 独立自归一化导致低频偶合词反超**：`decode_multi_stroke_lattice` 原先按每个 `(start, end)` 跨度单独计算 `layer_max_weight` 与 `layer_min_trie`。当某 2 笔跨段仅命中低频偶合词（如 `普遍是 w=12,944`、`卖水果 w=6,211`、`点阵 w=12,622`、`打底子 w=4,536`）时，它们以自身作基准得到 `rel_freq = 0.00`，再叠加 `CROSS_SPAN_WHOLE_BONUS(1.05)` + 3 字 `phrase_bonus(1.08)` + 免 `SPAN_BREAK_COST(0.42)`，凭空拿到 +2.3–2.55 分优势，把真实高频分拆短语（如 `去+超市 w=420k`、`买+水果 w=360k`、`点+一份 w=761k`）直接压出前排甚至挤出 32 槽终态束。
2. **单笔段 `extract_stroke_segment` 被 3 音节组合噪声占满槽位**：`extract_stroke_segment` 原按含高 `phrase_bonus` 的 `hyp.score` 排序且不参考 `word_trie`，导致 `yi'he'fen`、`de'di'hao`、`zhi'he'fen` 等非前缀树 3 音节噪声占据 `GlideStrokeSegment::options` 的 7–8 个槽位（上限 12，跨段只取前 5/7），把真实单字与双字词挤出跨段窗口。
3. **多笔神经 LM 选池缺后缀多样性保护**：`select_neural_pool` 原只对前缀限 2 槽，当 10 余条不同前缀共享同一错误尾段（如 `{去/如/入/区/取}×{表示/超市/标识}×卖水果`）时，单一错尾占满全部 12 个神经打分槽，把真正的 `去超市买水果` 拦在池外并施加 `+2.60` `tail_bump`。
4. **连滑 2+ 笔后拼音栏丢失首笔跨数字串重键读音**：真机日志显示用户在多笔连滑后仍频繁点按「选拼音」（13 次），但 `push_glide_lattice_fast` 直接清空 `glide_alt_spellings`，一旦首笔落入带隐藏重键的竞争数字串（如 `94226 yi'ban`），左侧/顶部拼音栏就不再展示同路径的 `zhao`/`xiao`（`9426`），无法原地改选首笔。

## Decision

全部改动限定在 `crates/engine/src/nine_key/{glide.rs, glide_lattice.rs, glide_lm.rs}`，零 C ABI 变更、零默认值调整：

1. **跨段归一化下界锚定与 3 字跨段去重计权（`glide_lattice.rs`）**：
   - 对 `span_len >= 2` 的跨段层，取其构成单笔段 `j in start..end` 的最小单段最大权重并封顶 `CROSS_SPAN_WEIGHT_FLOOR = 220_000.0` 作为 `layer_max_weight` 下界（尺度不变，同时兼容生产千万级权重与微型单测词库）；`layer_min_trie` 以构成单段平均最小前缀树代价 `+ 0.38` 作上界锚定，彻底消除低频跨段偶合词自归一化满分幻觉；
   - `CROSS_SPAN_WHOLE_BONUS` 调至 `0.82`，跨段 `syl_n == 3` 的 `phrase_bonus` 由 `1.08` 收敛至 `0.92`（4+ 音节由 `1.24` 收敛至 `1.15`），保留 2 字跨笔整词优势的同时消除 3 字跨段重复加分；
   - 单笔内（`span_len == 1`）当同折叠键长单音节纯几何已明显领先多音节词（`edge.geom_cost > seg_best_single_geom + 0.15` 且 `!single_span_exceeds`）或 5–6 键长单音节纯几何领先时，将多音节 `phrase_bonus` 置 `0.0`；
   - `exact_rows_for_keys` 查词深度由 `4` 提至 `6`，扩大高频单字第 5–6 号同音字召回。
2. **笔段选项清洗与音节数均衡保槽（`glide.rs` + `glide_lattice.rs`）**：
   - `NineKeySession::extract_stroke_segment` 直接基于各读音纯几何 `reading_geom` 与 `word_trie` / SQLite 先验打分，对缺失 `word_trie` 的多音节组合噪声施加 `+0.85` 罚分且仅给温和音节补偿（`0.18 / 0.22`）；
   - `build_stroke_segment` 首轮对 3+ 音节选项设 4 槽上限，不足 12 槽时由延后池补齐，保证 1–2 音节真词稳进前排与跨段窗口。
3. **多笔神经打分池后缀多样性保护（`glide_lm.rs`）**：
   - `select_neural_pool` 在 `is_multi_stroke == true` 且候选字数 `>= 4` 时，除原有前缀限 2 槽外，新增同尾段（5+ 字取后 3 字、4 字取后 2 字）上限 `(limit / 3).max(3)`（12 槽池即 4 槽），杜绝单一错尾霸占整个神经打分池。
4. **连滑后保留首笔跨数字串备选拼音（`glide.rs`）**：
   - `push_glide_lattice_fast` 从 `self.glide_strokes[0].options` 提取首键一致、数字串不同的合法首音节，构造 `opt.digits + rest_digits` 写入 `glide_alt_spellings` 并并入 `self.spellings`；点按切换首笔拼音时原地替换首笔数字并完整保留后续笔段。

## Benchmarks

全部离线评测均在相同 `EngineResources` 下以 `--release`、零学习口径复测（真机轨迹仅输出隐私安全的聚合统计）：

| 评测集 / 指标 | 优化前（`main` 基线） | 优化后 | 变化 |
|---|---:|---:|---:|
| 真机 39 条纯连滑链 `Top1` | 17/39 (43.6%) | **21/39 (53.8%)** | **+4 (+10.2 pp)** |
| 真机 39 条纯连滑链 `Top3` | 22/39 (56.4%) | **25/39 (64.1%)** | **+3 (+7.7 pp)** |
| 真机 39 条纯连滑链 `Top10` | 27/39 (69.2%) | **30/39 (76.9%)** | **+3 (+7.7 pp)** |
| 真机 39 条纯连滑链 `Found` | 29/39 (74.4%) | **32/39 (82.1%)** | **+3 (+7.7 pp)** |
| 真机 5 笔长句 `chain_len=5` `Top1` | 3/4 (75.0%) | **4/4 (100.0%)** | **+1（100%）** |
| 合成 `multi-stroke/16` `Top1` | 10/16 (62.5%) | **12/16 (75.0%)** | **+2 (+12.5 pp)** |
| 合成 `multi-stroke/16` `Top3` | 15/16 (93.8%) | **16/16 (100.0%)** | **+1（100%）** |
| 合成 `multi-stroke/16` 末笔 `p50 / p95` | 8.84 / 11.14 ms | **7.45 / 9.42 ms** | **-15.7% / -15.4%** |
| 真机 284 条单笔 `ninekey_trace_replay` | 184 / 224 / 244 | **184 / 224 / 244** | **0 回归（逐条一致）** |
| 合成其余 6 维（`daily`/`long`/`context`/`fuzzy`/`single`/`en-*`） | 见基线 | **100% 持平** | **0 回归** |

单测与编译检查：
- `cargo test -p msime-engine --lib nine_key::glide`：57/57 通过（含 3 项新增单测）；
- `cargo test -p msime-input-runtime --lib`：481/481 通过；
- `cargo check -p msime-host-api`：通过。

## Alternatives considered

1. **大幅砍低 `CROSS_SPAN_WHOLE_BONUS`（从 `1.05` 直接降至 `0.55`）并设 `CROSS_SPAN_WEIGHT_FLOOR = 300_000.0`**：
   - 最强理由：最激进地抑制低频跨段词，初测就能让 `去超市买水果`、`点一份外卖` 与真机 `M#34` 全部登顶。
   - 放弃原因：同时双重压制了中低频真实 2 字跨笔整词（真机 2 笔链 `M#11–13` 从 `#7` 掉到 `#11`）和 3 字真实搭配（`去楼下取快递` 从 `#2` 掉到 `#6`）。改用 `CROSS_SPAN_WHOLE_BONUS = 0.82` + 仅收敛 3 字跨段重复 `phrase_bonus` + 后缀多样性保护后，同时保住了 2 笔链 `Top10 18/21`、`multi-stroke/16` `Top3 100%` 与真机 39 条链 `Top1 53.8%`。
2. **将 `LATTICE_BEAM_WIDTH` 扩至 `40` 并关闭 `word_trie` 跨段预剪枝**：
   - 最强理由：可覆盖极少数未进 `word_trie` 的生僻 3 字跨段词。
   - 放弃原因：无 `word_trie` 剪枝会导致 3 笔跨段产生 `5×5×5` 组合 SQLite 查词放大，`LATTICE_BEAM_WIDTH = 40` 亦使真机末笔 `p95` 从 `10 ms` 升至 `13.7 ms`，而实测 `LATTICE_BEAM_WIDTH = 32` 配合后缀多样性保护已拿到同样的高召回且更快。
3. **同步修改 iOS 端 `NineKeyStripSpellingBar.swift` 的 `maxSyllableLength` 过滤**：
   - 最强理由：iOS 原生九键顶栏当前仍按 `raw.utf8.count > unlockedDigitCount` 过滤更长音节，可能遮蔽滑行产生的跨码重键拼音（如 `24` 下的 `cai`/`chi`）。
   - 放弃原因：属于独立的 iOS UI 展现层契约（牵涉点按补全过滤与 iOS 端单测），应另立单独 iOS 切片/PR 处理，不混入本篇纯引擎提交。

## Consequences

- **收益**：真机多笔连滑链 `Top1` 提升 10.2 个百分点、`Found` 达 82.1%，合成 `multi-stroke/16` 达到 `Top1 75.0% / Top3 100.0%` 且末笔耗时更低；连滑 2+ 笔后拼音栏可原地快切首笔跨码读音而完整保留后半句。
- **代价与后续事项**：`exact_rows_for_keys` 查词深度从 `4` 增至 `6`，实测被更干净的 `extract_stroke_segment` 抵消，合成末笔耗时反而更低；iOS 原生九键样式下若需在顶栏直接看到比 `editingText` 更长的滑行跨码拼音，需另起 iOS 切片调整 `NineKeySpellingCyclePolicy.nativeDisplayedItems`。
- **验证边界**：本次已完成 Rust 单元测试、真机 39 条纯连滑链 + 284 条单笔离线回放及 7 维合成评测；尚未合入真机包安装到 `RCe2027` 做端到端手感与 ONNX 联调复验。
