# Agent Note: I6 26 键全拼滑行 Beam 热路径无损提速与编辑文字候选刷新去重

Status: implemented

## Problem

26 键全拼滑行在长轨迹和折返轨迹上频繁触发 `beam_hit_hurry`，真机 `beam_ms` 约 23.7–28.4 ms，Mac 上占整笔 FFI 耗时约 75%。首轮优化后发现同机 7 轮 Release 对照的 `beam_ms` 只下降 0.3%（97.71 -> 97.38 ms），`sample` 采样定位到真正的头号热点：`WordTrieLayout::phrase_astar_bonus` → `WordTrieLayout::step` 占 Beam 总 CPU 的 50.3%（其中 `step` 约 38%）。同时首轮遗留两处问题：`trie.extend` 仍在精确先验过滤之前执行，约 4,000–6,000 次 `beam_prefixes_dropped_prior` 前缀白做 Trie 延伸；决策笔记曾用 `.zh.md` 后缀绕过 `verify-notes`，不符合仓库笔记校验约定。

## Decision

1. **父前缀音节起点预计算与逐位等价先验**（[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）：`SyllableTrie::collect_prior_starts` 在 `for &(_, p_idx) in &order` 外层为每个父前缀一次性预计算 `(p_len + 1).saturating_sub(MAX_SYLLABLE_LENGTH)..=p_len` 起点上的 `(start, base, prev_syl, node)`，存入 `[PriorStart; MAX_SYLLABLE_LENGTH]` 栈数组，零堆分配；`start == p_len` 时节点为根 0，其余起点沿 `letters[start..p_len]` 走到父节点。`extend_segmentation_prior_from_parent` 计算 `(dp_next, exact_prior, next_astar_cache)`，每个后继字母只查一次 `children[parent_node][letter]`，保持原 `extend_segmentation_prior_cached` 的起点顺序、浮点运算顺序与 A* 缓存规则；原函数保留给初始化及等价性单测对比。
2. **延迟对象写入与 `trie.extend` 后置**（[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）：单个复用 `scratch_costs: Vec<(usize, f32)>`（`with_capacity(count)`）完成几何扫描与精确先验 `retain`；几何后为空计 `beam_prefixes_dropped_geometry`，先验后为空计 `beam_prefixes_dropped_prior`；`trie.extend` 进一步后置到精确先验过滤之后、`recycled` 弹出之前，并保留 `debug_assert!(states_len > 0)` 与防御分支。因 `followers` 保证 `allowed` 内字母必有一条有效 Trie 延伸，F2 守恒式 `beam_expand_attempts == beam_reach_filtered + beam_trie_filtered + beam_candidate_prefixes` 与 `beam_candidate_prefixes == dropped_geometry + dropped_prior + dropped_prune + dropped_ceiling + kept` 在包含防御分支时仍恒成立。几何内循环按是否 `boundary_consonant_repeat` 拆分，保持 `best + lines[j - 1] + align[j] + step` 与 `cost + prior_lb <= floors[j] + beam` 的运算顺序不变。
3. **`prune` 按当层 `floors` 预滤**（[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）：热路径 `prune_with_floors` 写入 `scratch.at[j]` 前跳过 `cost + prior > floors[j] + beam` 的令牌；当层进入 `next` 的全部 `(j, cost)` 都在精确先验后更新过 `floors[j]`，该采样点全局最小 `floor` 即 `floors[j]`。测试构建下保留五参数 `prune` 兼容入口，未改既有 `beam_storage_tests.rs`。
4. **词前缀树根节点直查与 `phrase_astar_bonus`/`step` 无损加速**（[word_trie.rs](../../../../crates/engine/src/pinyin/glide/word_trie.rs)、[binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs)）：
   - `GlideLexiconBin` 加载 `word_trie` 时一次性构建 `word_trie_root_children: Option<Box<[u32]>>`（长度 `syllable_count`，缺边 `u32::MAX`，约 1.7 KB），由根节点出边直接填充。
   - `WordTrieLayout::phrase_astar_bonus_with_root` 接收 `Option<&[u32]>`；`len == 1` 不再对根节点出边反复查找，直接 O(1) 查根表；`len == 1` 跳过只与循环尾 `dp[start + 1]` 冗余的 `word_cost` 读取，仅在 `end == limit` 时按原公式算前瞻；`start + 1 < limit` 且节点无出边时直接跳过 `len = 2..=5`。原 `phrase_astar_bonus` 保留并委托 `None`。
   - `WordTrieLayout::step` 对 `end - start <= 16` 的小度数节点用紧凑顺序扫描，大度数节点保留二分查找，输出与原实现完全一致。
5. **同一父前缀 `complete_wins == false` 奖励复用**（[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）：外层每个父前缀维护 `parent_incomplete_bonus: Option<f32>`；当后继满足 `complete_wins == false && start_cursor == p_len` 时，只计算一次 `(parent_syls, false)` 奖励并复用于同一父前缀的全部同条件后继字母。
6. **单笔无原子 `u64` 精确短语缓存**（[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)、[binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs)）：`Decoder::run_with_mode_and_budget` 在 `bigram.is_some_and(|b| b.has_word_trie())` 时分配 2048 槽直映表 `Vec<(u64, f32)>`（约 32 KB，解码结束即释放）。1..=6 个 `< 512` 的 `syl_id` 与 `complete_end` 按“高位哨兵 1 + 每音节 9 bit + 末位 1 bit”打包为唯一非零 `u64` 键；命中直接返回槽值，未命中调用绕过原子缓存的 `word_trie_phrase_bonus_direct`；超过 6 音节或 `id >= 512` 回退 `word_trie_phrase_bonus`。
7. **编辑文字候选刷新去重**（[composition.rs](../../../../crates/engine/src/session/composition.rs)、[editing.rs](../../../../crates/engine/src/session/editing.rs)）：`apply_pending_sequence_without_refresh` 只接管暂存编辑串、调用 `replace_active_raw_input` 并作废在线请求；普通组字分支改用它，待 `replace_editing_text` 设好 `self.caret` 后只在末尾调用一次 `update_mixed_candidates()`。`TemporaryJapanese` 分支保留先 `apply_pending_sequence()` 再 `refresh_temporary_japanese()` 的原有顺序，`recompute_candidates` 仍走包含刷新的完整 `apply_pending_sequence()`。

不修改任何滑行打分公式、权重、`BEAM`/`TOKENS_PER_SAMPLE`/时间预算/`LONGER_WORD_MARGIN`、起滑曲线、H1 默认值、I4 内存策略或 I5 默认开关。

## Alternatives considered

- **只调大 `hurried_beam`/`hurried_tokens` 或直接早停**：最强理由是立刻减少单笔计算量。但会改变束搜索搜索空间与候选结果，无法保证候选顺序和打分 100% 等价，也会让长词召回随负载波动；本次保持所有阈值和预算原样，只消除被过滤分支的无效工作与重复查表。
- **把 `prune` 改成两轮分桶或提前按 `floors` 排序**：最强理由是可减少 `select_nth_unstable_by` 的输入规模。但引入额外容器或排序开销，并可能改变相等代价值令牌的淘汰顺序；直接复用当层已收紧的 `floors` 做严格大于过滤，数学上不改变可保留集合，也不改选择语义。
- **只扩大 `binary/phrase_cache.rs` 的原子缓存到 6 音节**：最强理由是复用现成结构。但 Beam 单线程且一次解码即可结束，原子读写与跨笔共享缓存会带来额外同步与常驻内存开销；改用解码局部的 2048 槽直映 `u64` 表，键无冲突、无原子操作，且解码结束立即释放。
- **删除编辑流程里的 `apply_pending_sequence` 统一为直接替换**：最强理由是与普通编辑路径更一致。但 `recompute_candidates` 和 `TemporaryJapanese` 依赖在光标重置时先刷新一次候选的中间状态；拆出无刷新版本并仅让普通 `replace_editing_text` 使用，能把语义变化限制在去重本身。

## Consequences

- 几何/先验过滤淘汰的前缀不再写入 `Prefix`，精确先验淘汰的前缀也不再执行 `trie.extend`；每个父前缀的音节路径遍历与未完成音节奖励查表次数显著下降，词前缀树根节点出边查询变为 O(1)，小度数边扫描减少分支预测失败。
- `prune` 写入令牌减少，`floors` 在非法状态前不被更新；普通组字每次 `replace_editing_text` 少执行一次完整 `update_mixed_candidates()`，末尾与句中光标行为不变。
- 测试验证：
  - [binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs) 新增 `phrase_astar_bonus_with_root_matches_unrooted_bit_exact_across_lengths`，覆盖 1–6 音节、单字无后继、完整/未完结尾与根表缺边，比较原函数、`with_root(None)`、带根表、共享缓存与 direct 的 `to_bits()`。
  - [glide/tests.rs](../../../../crates/engine/src/pinyin/glide/tests.rs) 新增 `precomputed_parent_prior_matches_cached_extension_bit_exact`、`beam_hot_path_keeps_f2_counters_conserved` 与 `decode_phrase_cache_key_round_trips_boundaries`（覆盖 1/6/7 音节、id=0/511/512 与 complete true/false）。
  - [session/tests.rs](../../../../crates/engine/src/session/tests.rs) 新增 `replace_editing_text_matches_caret_commands_at_end_and_in_sentence`，对比末尾与句中光标下的完整快照与前缀状态。
  - 已运行 `git diff --check`、`cargo test --locked --offline -p msime-engine --lib glide`（268 passed，3 ignored）、`cargo test --locked --offline -p msime-engine --lib session`（732 passed）、`cargo test --locked --offline -p msime-host-api glide`（12 passed 加 1 个测试二进制用例）与 `pnpm run verify-notes`（实际校验 2514 篇笔记）。
