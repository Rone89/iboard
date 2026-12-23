# Agent Note: I8-C 48 点 `comp_skip` 核验、双段末段 48 点精评与超长减速谷阈值细化

Status: implemented

## Problem

I8-B 真机 57 笔验收（`RCe2027`，会话 `768b21c8cb39be20`）将「快递单号」推升至 `6/6 (100%)`、「高德导航」推升至 `7/7 (100%)`，但同时暴露出两类精准可复现的精度短板：

1. **Tier-1 扩桶后 24 点混叠假低分误触 `comp_skip`，饿死双段组合词**：
   - 在 `I8B#15/#17`（「微信消息」，不在整词桶内，弧长 `67.9–68.8` 键）与 `I8B#20`（「中秋快乐」，`z->e` 第 `2,648 > 2,400`，弧长 `60.5` 键）上，`lex_long` 扫到 `2400` 后捞到了无关 Tier-1 词；该词在 24 点通道下混叠产出假低分（或 48 点下仍为 `16–18` 的平庸差匹配），却落入随弧长无上限膨胀的 `comp_skip = max(7.0, 0.40 * arc_len)`（达 `24.2–27.5`），把 `compositional` 直接掐死为 `0.00 ms`；
   - 此外在 `I8B#19`（`60.8` 键「中秋快乐」）上，`score_compositional_two_part` 虽已执行，但其第 4 步（最多 32 条拼接候选）仍按 24 点精评，导致 `zhongqiukuaile` 在进池前因 24 点混叠被淘汰。
2. **`slow_valley` 半权衰减阈值偏低（`28.0` 键）削弱中长词减速消歧**：
   - 在 `I8B#48/#50`（33–34 键「腾讯会议」）与 `I8A#07`（46.4 键「谷歌邮箱」）上，用户在 `h` / `y` 键有真实的蓄意减速（`target_pause = 0.0`），但 I8-B 在 `>= 28.0` 键统一将 `slow_valley` 减半至 `0.575`，使缺键错词「腾讯意义」「谷歌就像」少罚 `0.575` 分而以 `0.37–0.47` 分微弱反超；真正因长跨距横扫拉高中位速度并诱发伪减速谷的是 `>= 48.0` 键的超长笔画（如 53–56 键「明天下午」）。

## Decision

在严守全部既有冻结权重（`SHAPE_DIR_SCALE = 10.0`、`smoothDecay`、H1 默认 `0.0`、I4、I5 默认关闭）、零新增 `unsafe`、不触碰 `< 28.0` 键短/中词及九键的前提下，实施三项最小正交修复：

1. **48 点核验 `comp_skip` 并封顶 `15.5`**（[session/glide.rs](../../../../crates/engine/src/session/glide.rs)、[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：
   - 在 `decode_quanpin_merged` 中，当 `matcher.has_long_shape()` 为真时，用 `score_pinyin_dual_hd48` 核验 `lexicon_hits` 前 4 条最优直评词的真实 48 点代价作为 `best_lex_cost`（耗时约 `20 µs`），并将 `comp_skip` 封顶为 `7.0f32.max((matcher.stroke_arc_len * 0.40).min(15.5))`；
   - 真实整词命中（`48` 点代价通常 `10.5–15.5`）继续 `0.0 ms` 跳过双段，而 24 点混叠词或 `16+` 差匹配不再误杀双段组合。
2. **双段组合第 4 步（`<= 32` 拼接候选）直走 48 点有界精评**（[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs)、[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：
   - 新增 `score_pinyin_dual_hd48_bounded(word, mode, max_cost)`，在 `score_compositional_two_part_impl` 末段最多 32 条拼接候选上于 `self.has_long_shape()` 时直走 48 点精评，消除 60+ 键组合词进池前的 24 点 Nyquist 混叠淘汰。
3. **`slow_valley` 衰减阈值细化为 `LONG_SLOW_VALLEY_ARC_THRESHOLD = 48.0`**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：
   - 将 `slow_valley` `0.5×` 衰减门槛与 `LONG_SHAPE_ARC_THRESHOLD (28.0)` 解耦，保留 `30–47` 键中长词（「腾讯会议」「谷歌邮箱」）的 `1.0×` 减速谷护栏，仅在 `>= 48.0` 键跨全盘超长轨迹上衰减至 `0.5×`（真实 `dwell` 全程 1.0× 不变，I7-B `key_min_fast_pass` 豁免仍保持 `28.0` 键）。

新增单测（[lexicon_equivalence.rs](../../../../crates/engine/src/pinyin/glide/tests/lexicon_equivalence.rs)）：
- `hd48_dual_bounded_matches_unbounded_and_respects_cutoff`：验证 `score_pinyin_dual_hd48_bounded` 在未触界时与无界评分逐位一致、超界时严格返回 `None`，并锁定 `LONG_SLOW_VALLEY_ARC_THRESHOLD == 48.0`。

## Alternatives considered

- **仅封顶 24 点 `comp_skip = 18.0` 而不做 48 点核验**：单因子消融证实 `I8B#15/#17/#20` 依然被 24 点混叠假低分跳过，`微信消息` / `中秋快乐` 零改善，故必须先经 48 点核验再判定 `comp_skip`。
- **将 `LONG_BUCKET_PRIMARY_CAP` 继续拉高到 `3000+` 以硬塞「中秋快乐」（第 2,648 位）**：无法覆盖不在整词桶里的任意组合词（如「微信消息」），且会显著拉高每笔 `lex_long_ms`，不如从根本上修好 `comp_skip` 48 点核验与双段末段 48 点精评。

## Consequences

- **全 5 批历史真机 189 笔（有效目标词 174 笔）实现纯 `+8 / -0` 零退化跃升**：
  - 总计 Top1 `136/174 (78.2%) → 144/174 (82.8%)`（`+8 / +4.6 pp`）、Top3 `148 → 154/174 (88.5%)`（`+6`）；
  - 「微信消息」`1/3 → 3/3 (100%)`、「中秋快乐」`1/4 → 3/4`、「谷歌邮箱」`22/26 → 24/26 (92.3%)`、「腾讯会议」`9/17 → 11/17`（I8-B 批 `5/6 = 83.3%`），「快递单号」`8/10`（I8-B `6/6`）、「高德导航」`7/7`、「明天下午」`10/11` 等全部零退化；
  - 189 笔均摊耗时仅 `+0.24 ms/笔`（双段仅多触发 14 笔）。
- **冻结盲测与常规评测全量零退化**：
  - 冻结盲测 `VAL_LONG30`（120 笔）再涨至 `100/120 (83.3%)`（较 I8-B `+2`，较 I8-A 累计 `+9 / +7.5 pp`）；
  - `glide26_eval` `daily/cut15 43 → 44/48`、`long/center 20/20`、`long/cut23 20/20`、`bilingual-en 16/16`；`S4 dev_26key`（`206/217`）、`S4 holdout_26key`（`588/617`）与 `ninekey_glide_eval` 零退化；
- **442 笔真机同构 ONNX A/B 与 1,200 笔 ONNX 内存长测**：
  - `I8B-57` 全部 7 处 Top1 变化均为精准翻正（53 笔有效目标词 Top1 由 I8-B `38/53 (71.7%)` 升至 `45/53 (84.9%)`，FFI 仅 `+0.78%`，Max `18.67 → 17.92 ms`）；`I8A-57` 救回 `#07` 谷歌邮箱（`8/8`）；`I6/I7A/I5/I4` 共 283 笔零漂移；
  - 1,200 笔 ONNX 内存长测（循环 I8B-57）PRE/POST 均为 `142.0 → 147.0 MiB (+5.0)`（`0.00 MiB` 增量）；
- **工程门禁**：Rust 5 组单测全绿（`quanpin::dictionary 165`、`glide 284`、`nine_key 427`、`session 734`、`msime-host-api glide 13`）、iOS 模拟器 7 组 `MSIMEKeyboardTests` `117/117`（1 跳过，0 失败）、`check_iboard_compat.sh`（112+112）与双端真机包体检全绿。
