# Agent Note: I7-A 26 键全拼滑行 compositional 与 lexicon 热路径位级无损提速

Status: implemented

## Problem

26 键全拼滑行 `sample` 剖析显示 CPU 高度集中在两段热点：

- `compositional.rs` 占 89.0% CPU，其中 `score_suffix_from_interior_with_rows` 60.8%、`score_prefix_to_interior_with_rows` 28.2%。每个 1–2 音节词条都在同一锚点下重复从起点/终点重算相同内部字母前缀；分带已满窗后仍对必然进不了 `TOP_PER_ZONE` 的候选做完整 DP；内侧字母可达性预检与字母解析还包含多次线性扫描。
- `lexicon.rs` / `geometry.rs` 占 74.6% CPU，其中 `eval_shape_template_bounded` 里带状 DTW（33.6%）、本体（24.8%）、重采样（14.9%）、严格位置 DP（8.3%）与形状通道（7.0%）。每个候选词条既重复做 `LB_Keogh` 重采样/归一化多趟扫描，又在 DTW 之后独立遍历 114 格求局部峰值；`score_pinyin_dual_bounded_with_buf` 还重复三次扫描字节；二进制桶遍历在热路径上逐条 `from_utf8`。

## Decision

全部改造保持既有打分公式、权重（含 `SHAPE_DIR_SCALE = 10.0`）、剪枝阈值、时间预算、起滑曲线、H1 默认值、I4 内存策略与 I5 默认开关不变，只消除可证明无效的工作量：

1. **C1 局部 Trie DP 状态缓存**（[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs)）：`score_compositional_two_part_impl` 在单次调用内分配左/右两类临时 `InteriorDpCache`（退出即释放，不常驻）。节点使用紧凑子节点表 `[u16; 26]`、最多 `1024` 节点、深度上限 `4`，值按 `reach[letter]` 顺序存入共享 `Vec<f32>` 池，仅缓存 `skipped == 0` 的正常内部转移，绝不以单条词的 `dp_cutoff` 截断节点创建。前向按 `upper = max_split - 1` 计算，记录 `min_valid_at` 与链上 `max_req`，仅当 `max_end_at - 1 >= max_req` 时复用并把 `idx <= max_end_at - 1` 写入继续缓冲（其余写 `INFINITY`）；后向对称按 `lower = min_split + 1` 计算，记录 `max_valid_at` 与链上 `min_req`，仅当 `min_start_at + 1 <= min_req` 时复用并只写 `idx >= min_start_at + 1`。任一守卫失败、节点数达上限或需要跳过时无缝退回精确无缓存路径。
2. **C2 分带可证明无损下界剪枝**（[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs)）：`left_evals += 1` / `right_evals += 1` 仍在回调第一行计数，桶 `cap` 与 `SECONDARY_SIDE_EVAL_CAP` 边界不变。若某桶覆盖的全部可达分带 `z_lo..=z_hi` 均已满 `TOP_PER_ZONE`，取 `worst_rank = max worst_rank_score(zones[z])`，令 `dp_cutoff = worst_rank + freq_bonus + 1e-4`。预计算 26 键内部步最小贡献 `min_interior_step[l] = (min_align_in_interior[l].min(DISCOVERY_ALIGN_CAP) + LETTER_COST).min(RELAXED_SKIP_PENALTY)` 与切分端点最小贡献 `min_split_step[l] = min_align_in_split[l] + LETTER_COST`；查缓存前做 O(L) 下界预检，命中节点与每步正常 DP 后用 `row_min + rem_lb >= dp_cutoff` 早停。`line` 前缀和非递减、`interior_align_cost >= 0` 且 `short_pen >= 0`，所以下界严格可容许。
3. **C3 零浪费内循环与 O(1) 预检**（[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs)）：顶部一次性计算 `first_pos_after_0` 与 `last_pos_before_last`；单趟 `parse_dedup_letters_and_arc` 同步完成连续去重与 `key_dist` 弧长累加；前向 `at > upper` 立即 `break`、后向 `at < lower` 立即 `break`，跳过惩罚只清理/扫描有效可达区间切片。
4. **L1 交错重采样与归一化融合 `LB_Keogh`**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：新增 `resample_raw_and_lb_keogh`，先用 `k = 0` 与 `k = 23` 的 `raw_env` 盒距做零重采样淘汰，再在插值循环中保持与 `resample_raw_with_seg_lens` 完全一致的 `t` 与坐标运算，同步保存 `lb_raw` 并按 `k = 0..24` 原顺序累积归一化统计量；新增 `normalize_shape_and_lb_keogh` 复用统计量单趟生成 `word_norm` 与 `lb_norm`，中途仅按 `sum > limit` 或 `sum + lb_last > limit` 的严格无损条件早停。原重采样、归一化与 `LB_Keogh` 函数保留给 `eval_template_diag` 与单测。
5. **L2 5 寄存器展开带状 DTW、后缀下界与 `loc_mse` 融合 `peak_loc_d2`**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：`banded_dtw_5reg` 用行 0 三格、行 1 四格、行 `2..=21` 固定五格 `p0..p4`、行 22 四格、行 23 三格的寄存器滑动窗口直算，严格保留 `d + above.min(diagonal).min(left)` 的运算顺序，无堆分配、无代价数组下标。后缀列下界 `rem_lb[i] = d_end + Σ_{k=i+3..23} lb[k]`（`rem_lb[21]=rem_lb[22]=d_end`、`rem_lb[23]=0`）用标量维护尾和并在每行早退。`banded_dtw_loc_with_peak_and_rem_lb` 在同一趟 5 宽循环内取每行 `best_d2` 并实时按 `max_peak_d2_upper + 1e-4` 早退，删除原先独立的 114 格峰值二次遍历；最终仍按精确 `rem_after_loc` 校验。
6. **L3 `GlideMatcher` 预计算掩码、单趟解析与严格 DP 末步直算**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)、[geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs)）：构造时预计算 `pause_anchor_masks`（与 `PAUSE_ANCHOR_COVER_RADIUS_SQ` 完全一致）、`fast_pass_mask` 与 `repeat_letter_cost`，使停顿罚分变为 O(anchors) 位与操作、无高速掠过字母时跳过共线循环、重复代价不再逐词扫描锚点。新增 `parse_word_letters` 单趟产出 `(dedup_letters, unique_len, letter_mask, repeat_cost)`，严格位置 DP 先用 `letter_mask` 与起止/近邻掩码做 O(1) 判定，最后一步只直算终点采样槽 `count - 1`；形状通道复用同一解析结果，二进制桶内直接复用已算好的 `endpoint_cost`。
7. **字节切片桶遍历**（[binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs)）：新增 `for_each_quanpin_bucket_len_filtered_budgeted_bytes`、`for_each_quanpin_bucket_long_words_bytes` 与 `for_each_quanpin_bucket_by_syms_bytes`，直接向热路径提供 `arena` 的 `&[u8]`，仅在真正进入 `results`、`left_zones`/`right_zones` 时安全调用 `std::str::from_utf8`；原 `&str` 方法保持不变，`reusable_scores` 直接用字节切片作键。

未修改任何打分公式、权重、阈值、预算、起滑曲线、H1 默认值、I4 内存策略或 I5 默认开关；未新增 `unsafe`。

### 第二轮收口（Release 二次 `sample` 与 ARM64 反汇编定位）

第一轮三套样本对照 0 漂移、0 计数变化后，针对 `eval_shape_template_bounded` 51% 独占与 `banded_dtw_5reg` 27% 继续做同一位级等价改造：

- **无分支 `lb_box_dist`**：利用包络恒满足 `min <= max`，改为 `(min_x - x).max(x - max_x).max(0.0)` 与 y 轴同式，ARM64 生成无分支 `fmaxnm`，位级结果与原两段比较一致。
- **原地栈缓冲重采样/归一化**：调用方在栈上声明 `word_raw` / `lb_raw` / `word_norm` / `lb_norm`，`resample_raw_and_lb_keogh` 与 `normalize_shape_and_lb_keogh` 改为接收 `&mut` 原地写入，仅返回 6 个 `f32` 的 `RawShapeStats`，消除每次模板评分按值返回 312 B `PreparedRawShape` 的 `memcpy`。重采样循环外断言 `seg_lens.len() + 1 >= points.len()`，并在 `seg_idx` 前进时更新 `a`/`b`，消除内层重复越界检查；保留首尾 `k = 0`/`23` 零重采样早退并去掉重复判定。
- **const 泛型 5 寄存器 DTW**：`banded_dtw_5reg<const WITH_REM_LB: bool, const WITH_PEAK: bool>` 以 `#[inline]` 特化，三个入口分别实例化为 `<false, false>`、`<true, false>`、`<true, true>`；行前一次性以 `f64` 倒序累加生成 `f32` `rem_lb_arr`，返回 `(f32, f32)` 经两个浮点寄存器传值（超限 `(INFINITY, 0.0)`），消除 `Option` 分支与 `DtwBoundOutcome` 栈槽。`peak` 更新内联到 `WITH_PEAK` 分支。
- **轮弧配置外提**：`effective_turn_arc_config()` 不再在每个模板内读 TLS 与 3 个原子变量；`score_binary_lexicon` 每次整笔读取一次并通过 `Copy` 参数贯穿 `score_pinyin_dual_bounded_bytes_with_buf`/`score_shape_channel_bounded_parsed`/`eval_shape_template_bounded`，其他整词计分入口每次调用读一次。
- **`compositional` 融合末步与缓存直读**：当缓存命中覆盖全部内部字母（`used_steps == len - 2`，含全部 `<= 6` 长度 1–2 音节词）时不拷贝 `cache.pool` 到 `costs`，直接从值池切片读取上一层代价，并把末步 `is_end`/`is_start` DP 与 `sub_arc`/`ratio`/`short_pen`/`best_pos` 归约融合为单趟；按单调弧长比例提前在 `ratio < 0.60` 时 `break`，后向降序以下用 `<=` 保持原升序严格 `<` 的等代价最小切点选择。
- **部分缓存命中保留最深有效节点**：Trie 走到第 `k` 步满足 `boundary_req` 后若第 `k+1` 步受阻，不再回退 `used_steps = 0` 重算；保留前 `k` 步有效节点物化后从下一步继续，只有根节点也无可利用状态时才完全回退。
- **实时分带 `zone_worst` 与逐词弧长合法子带**：维护 `left_zone_worst`/`right_zone_worst`，仅当 `push_zone_top` 实际写入或更新满窗分带时 O(8) 刷新；每条词先通过二分在 `cum_arc` 单调区间上定位满足 `0.60 <= ratio <= 2.80` 的合法切点闭区间，映射为其实际可达分带子区间后再取 `worst_rank` 计算 `dp_cutoff = worst_rank + freq_bonus + 1e-4`，无关分带未满窗也可剪枝。

第二轮新增/加强单测：`branchless_lb_box_dist_matches_piecewise_boundaries_bit_exact`、原地重采样/归一化断言更新、`compositional_fused_final_step_and_legal_arc_intervals_match_reference`（融合末步对比原两趟参考逐位一致 + 合法切点区间对比暴力扫描；富词库测试断言满窗剪枝、部分缓存命中与缓存直读末步路径实际命中）。

## Alternatives considered

- **只给 `compositional` 加全局 LRU 缓存并持久保留**：最强理由是可跨笔画复用热门前缀。但会引入常驻内存和跨请求状态一致性负担，也违背零常驻内存要求；改为单次调用内临时缓存、退出即释放，并用锚点守卫证明局部截断与全局计算位级一致。
- **把 `banded_dtw` 改成指针遍历或动态带宽跳过不可达格**：最强理由是可减少每行分支。但会打破 `d + above.min(diagonal).min(left)` 的固定运算顺序或引入栈数组索引；改用显式 5 寄存器展开并保留标量后缀下界，既无数组下标又能按行早退。
- **在 `score_pinyin_dual` 里缓存整词分数而不是单趟字节解析**：最强理由是对同词二次调用可直接命中。但会引入跨请求内存与失效问题；单趟解析已经消除三趟冗余字节扫描，且不增加常驻状态。
- **把二进制桶直接在回调里校验 UTF-8 并保持 `&str` 接口**：最强理由是不改内部签名。但 `from_utf8` 在每条词目上都执行且占据 2.2%–2.8% 热路径开销；新增字节入口并只在真正入选候选上转字符串更直接，同时保留原方法兼容旧调用方。

## Consequences

- `compositional` 热路径在锚点内复用相同内部前缀/后缀 DP，分带满窗后不再完整计算必然落选的词条，可达性预检与字母弧长解析由多次线性扫描降为 O(1)/单趟。
- 形状通道把重采样与两层 `LB_Keogh`、带状 DTW 与局部峰值合并，消除重复字节扫描与逐词锚点扫描；原有公开与 `pub(super)` / `pub(crate)` 入口保持不变。
- 新增严格位级等价单测：
  - [tests.rs](../../../../crates/engine/src/pinyin/glide/tests.rs) 的 `compositional_cached_dp_matches_uncached_reference_on_skips_and_boundaries` 与 `compositional_cached_pruned_matches_uncached_reference_bit_exact`，覆盖 `skipped = 1/2`、不同 `max_end_at`/`min_start_at` 边界、长轨迹多桶、满窗分带剪枝与逐候选 `letters` / `cost.to_bits()` 对比，并断言满窗桶与下界剪枝路径实际命中。
  - [lexicon_equivalence.rs](../../../../crates/engine/src/pinyin/glide/tests/lexicon_equivalence.rs) 的 `fused_resample_and_normalize_match_reference_bits_and_abort_edges`、`banded_dtw_rem_lb_and_fused_peak_match_reference_bits_and_boundaries`、`pause_anchor_masks_repeat_costs_and_fused_shape_pipeline_match_reference` 与 `strict_dense_reference_and_binary_bytes_buckets_match_full_paths`，覆盖随机折线、边界阈值、停顿掩码、重复代价、严格 DP 末步、字节桶与二进制计分等价性。
- 验证记录见本次任务的本地门禁结果（`git diff --check`、`cargo test --locked --offline -p msime-engine --lib glide`、`nine_key`、`session`、`cargo test --locked --offline -p msime-host-api glide`、`pnpm run verify-notes`）。
