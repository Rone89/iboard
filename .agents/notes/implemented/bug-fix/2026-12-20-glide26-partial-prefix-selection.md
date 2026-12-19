# Agent Note: 26 键滑行候选选前缀字后保留剩余拼音继续组字

Status: implemented

## Problem

在 26 键全拼滑行输入多音节拼写（如单笔 `pinyin` 或真机轨迹中的 `shi'bi'jiao`）时，当次优读音重排、多笔词网格或续滑次优候选注入写入了 `self.glide_candidates`，候选列表尾部仍会追加来自引擎基础查询的 `base_candidates`——其中包括只覆盖前几个音节的**局部前缀单字/前缀词**（如 `pinyin` 列表中的 `拼`、`shi'bi'jiao` 列表中的 `市`）。

此前 [commit.rs](../../../../crates/engine/src/session/commit.rs) 的 `if let Some((_, rows)) = &self.glide_candidates` 分支与 [composition.rs](../../../../crates/engine/src/session/composition.rs) 的 `selection_completes_composition` 都默认「`glide_candidates` 中的每一条都覆盖整段拼写」。因此用户点选 `拼` 或 `市` 后：

1. 直接执行 `self.reset_composition()`，把剩余音节（`yin` / `bi'jiao`）与候选栏全部清空；
2. 把局部前缀字误交给 `observe_confirmed_glide_calibration`，用残缺读音污染整笔滑行的键心偏移校准；
3. 快照中的 `candidate_answers_key` 也将这些前缀字误标为完整覆盖整段输入。

## Decision

1. **记录整笔假设索引区间 `glide_complete_range`（[input.rs](../../../../crates/engine/src/session/input.rs)、[glide.rs](../../../../crates/engine/src/session/glide.rs)、[glide/composition.rs](../../../../crates/engine/src/session/glide/composition.rs)、[candidates.rs](../../../../crates/engine/src/session/candidates.rs)）**：
   - 在 `InputSession` 中新增 `glide_complete_range: std::ops::Range<usize>`，并提供 `set_glide_candidates` / `clear_glide_candidates` 成对维护，避免候选列表与区间失步；
   - 单笔重排（`rerank.candidates`）、多笔词网格（`lattice_rows`）、`pop_last_stroke` 恢复、双语滑行（`rows`）与续滑次优假设注入（`insert_start..insert_at`）分别精确记录属于「整笔/连滑完整读音假设」的索引区间；区间外追加自 `base_candidates` 的词条不进入该区间。
2. **引入按索引判定的 `selection_completes_composition_at`（[composition.rs](../../../../crates/engine/src/session/composition.rs)、[mod.rs](../../../../crates/engine/src/session/mod.rs)、[conversion.rs](../../../../crates/engine/src/session/conversion.rs)）**：
   - 处于 `glide_candidates` 视图时，若 `glide_selection_pending` 为真（中英混滑门禁）或 `index` 落在 `glide_complete_range` 内，直接返回 `true`，保持既有整笔与短次优读音上屏语义；
   - 否则对非英文且带拼音读音的词条，复用 `selection_completes_request(self.engine.request(), selected)` 核对是否消费完全部拼写。
   - 保留 `selection_completes_composition(&self, selected)` 原签名与行为，不改动非 `glide_candidates` 路径。
3. **局部前缀候选交回 `commit_plain`（[commit.rs](../../../../crates/engine/src/session/commit.rs)）**：
   - 在 `glide_candidates` 提交分支中，若 `!self.selection_completes_composition_at(index, &selected)`，先在 `self.mixed_candidates` 中定位对应 `base_index`（优先按 `word + pinyin + canonical_pinyin + source` 匹配，未命中再回退 `word + pinyin`），随后清理 `glide_candidates`、`glide_selection_pending` 与 `glide_lattice`，直接委托 `self.commit_plain(base_index)`；
   - 由此 100% 复用普通点按全拼/双拼的剩余音节保留、候选刷新、调频、个人上下文、`phrase_progress` 联词造词与 `finish()` 循环收尾逻辑，同时避免用局部前缀字触发整笔滑行键心校准。

## Alternatives considered

1. **忽略来源区间，直接用 `selection_completes_request` 判断 `glide_candidates` 中的所有行**：
   - 最强理由：无需给 `InputSession` 增加 `glide_complete_range` 字段，也不必改动各个 `glide_candidates` 写入点。
   - 放弃原因：单笔滑行的 `glide_candidates` 会混入更短的次优完整读音（如滑 `ping` 时混入 `pin -> 拼`、滑 `dan` 时混入 `da -> 大`）。如果对这些次优整笔假设也按 `self.engine.request()`（`ping` / `dan`）做前缀长度比对，会把它们误判成局部前缀字并在预编辑里残留孤立的 `g` 或 `n`。
2. **在 `glide_candidates` 分支内另写一套剩余音节切片与造词逻辑**：
   - 最强理由：不依赖 `self.mixed_candidates` 反查 `base_index`。
   - 放弃原因：会与 `commit_plain` / `commit_selection` / `advance_composition_after_selection` 重复维护双拼、辅助码、五笔反查、个人上下文与联词造词逻辑；由于 `base_candidates` 本身就来自 `self.mixed_candidates`，反查并委托 `commit_plain` 风险最低且行为完全一致。

## Consequences

- 单笔或多笔滑行后选中 `glide_candidates` 中追加自 `base_candidates` 的前缀字/前缀词（如 `pinyin` 选 `拼`、`shi'bi'jiao` 选 `市`）时，仅上屏前缀部分，剩余拼音留在组字中并立即刷新候选；续选剩余部分后可正常结束组字并自动造词；按 `finish()` 也可逐段完成上屏不死循环。
- 次优完整读音（如 `ping` 选 `pin -> 拼`）与中英混滑门禁（`glide_selection_pending`）保持原有整笔上屏语义，不会残留孤立尾字母。
- 局部前缀选择不会触发整笔滑行键心偏移校准，避免用残缺读音污染 `GlideKeyCalibrator`。
