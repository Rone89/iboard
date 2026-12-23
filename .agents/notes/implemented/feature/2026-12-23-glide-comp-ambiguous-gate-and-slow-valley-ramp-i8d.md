# Agent Note: I8-D 模糊整词带双段压倒性门槛与 `slow_valley` 平滑过渡带

Status: implemented

## Problem

I8-C 真机 44 笔实测（`RCe2027`，会话 `4406af025fc3bb81`）在时延、缺页与内存稳态全部达标的同时，精准暴露出两类残余边界问题：

1. **Tier-1 邻词在中等模糊带（`13.5 < best_lex_cost <= 15.5`）仍遮蔽非整词组合词**：
   - 在 `I8C#07/#08`（68–70 键「微信消息」）上，Tier-1 整词桶收录的一字母邻词 `weixingxiaoxi`（「卫星消息」）真实 48 点几何代价落在 `14.18–15.36`，刚好低于 `comp_skip = 15.5`，继续把双段组合掐死为 `0.00 ms`；
   - 而若简单把 `comp_skip` 统一拉低到 `13.5` 且不设几何门槛，双段自由拼接产出的非整词组合（如 `gugelixiang`「谷歌+理想」、`mingtianxiatu`「明天+下图」）会凭借双字高频联合折扣反杀原本已命中的真实四字整词（`I8C#24`「谷歌邮箱」、`I8C#32`「明天下午」）。
2. **`slow_valley` 在 `48.0` 键的硬阶跃切分边界过陡**：
   - 在 `I8C#23`（「谷歌邮箱」，原始弧长 `50.3` 键、重采样内部弧长略 `< 48.0` 键）上，用户经过 `t` 键放慢产生的 `0.92` 分相对速度减速谷因跨在硬阶跃左侧未受衰减，使「谷歌头像」反超「谷歌邮箱」。

## Decision

严守全部既有冻结约束（`SHAPE_DIR_SCALE = 10.0`、`smoothDecay`、H1 `0.0`、I4 内存策略、I5 默认关闭，零新增 `unsafe`，`< 28.0` 键短/中词及九键零改动），实施两项正交结构性修复：

1. **模糊整词带（`13.5 < best_lex_cost <= 15.5`）双段几何压倒性门槛**（[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）：
   - `best_lex_cost <= 13.5`：高置信整词直接命中，继续 `0.0 ms` 跳过双段；
   - `13.5 < best_lex_cost <= 15.5`：按整词先验原则放行 `score_compositional_two_part`，但将其截断上界收紧为 `comp_cutoff = (best_lex_cost - 1.5).max(0.0)`，仅接纳在 48 点几何上严格领先既有整词至少 `1.5` 分的压倒性组合候选（如 `I8C#07/#08` `weixinxiaoxi` 分别领先 `3.44 / 1.94` 分直出首选，而 `I8C#24` `gugelixiang` 与 `I8C#32` `mingtianxiatu` 分别仅领先 `0.05` / 落后 `0.25` 分被精准拦下）；
   - `best_lex_cost > 15.5`：整词无合理命中，维持原全量双段自由召回（`best_lex_cost + 11.5`）。
2. **`slow_valley` 衰减连续平滑过渡带 `40.0..48.0` 键**（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）：
   - 新增 `slow_valley_scale_for_arc(stroke_arc_len)`：`<= 40.0` 键保持 `1.0×`（完整护住 32–36 键「腾讯会议」）、`>= 48.0` 键保持 `0.5×`（完整护住 53–56 键「明天下午」）、`40.0..48.0` 键线性平滑过渡，消除 `48.0` 键硬阶跃边界抖动（真实 `dwell` 停顿全程 `1.0×` 不变）。

新增单测（[lexicon_equivalence.rs](../../../../crates/engine/src/pinyin/glide/tests/lexicon_equivalence.rs)）：
- 覆盖 `slow_valley_scale_for_arc` 的端点（`28.0 / 40.0 / 48.0 / 64.0`）、线性中点（`44.0 == 0.75`）及区间单调不增断言。

## Alternatives considered

- **直接将 `comp_skip` 封顶降至 `13.5` 或 `12.5` 而不加几何领先门槛**：消融实测在救回 `I8C#07/#08` 的同时会令 `I8C#24`（谷歌邮箱）与 `I8C#32`（明天下午）被双段自由拼接词反杀，净收益为负。
- **将 `slow_valley` 阶跃整体降至 `42.0` 或 `44.0`**：消融实测会连带令 `I8A#07`（46.4 键「谷歌邮箱」）回退，而 `40.0..48.0` 连续线性斜坡在全 6 批 233 笔真机上实现纯 `+1 / -0` 零退化。

## Consequences

- **离线开发集、冻结盲测与全 6 批 233 笔真机离线核**：
  - `VAL_LONG30`（冻结盲测 120 笔）稳守 `100/120 (83.3%)`（较 I8-A 累计 `+9 / +7.5 pp`），`DEV_LONG30` `106/120` 零退化；
  - `S4 dev_26key`（`206/217`）、`S4 holdout_26key`（`588/617`）、`glide26_eval`（`daily/cut15 44/48`、`long/cut23 20/20`）与 `ninekey_glide_eval` 全量零退化；
  - 全 6 批真机 233 笔（有效目标词 208 笔）由 `168/208 (80.8%)` 升至 `170/208 (81.7%)`（Top3 `180 → 181`）；
- **486 笔真机同构 ONNX A/B 与 1,200 笔 ONNX 内存长测**：
  - `I8C-44`（34 笔有效目标词）由 `24/34 (70.6%)` 跃升至 `26/34 (76.5%)`（救回 `#07/#08` 微信消息与 `#23` 谷歌邮箱，FFI 仅 `+0.6%`，P95/Max 反降至 `15.9 / 16.1 ms`）；
  - 其余全部 442 笔（`I8B-57 / I8A-57 / I7B-45 / I6-15 / I7A-15 / I5-13 / I4-240`）`0/442` 零漂移；合并 I8-B + I8-C 两轮 87 笔长词真机 Top1 达 `71/87 (81.6%)`（较 I8-A 累计 `+21 / +24.1 pp`）；
  - 1,200 笔 ONNX 内存长测（循环 I8C-44）PRE `143.0 → 146.0 MiB` vs POST `142.0 → 146.0 MiB`（终点 `0.00 MiB` 增量）；
- **工程门禁**：Rust 5 组单测全绿（`quanpin::dictionary 165`、`glide 284`、`nine_key 427`、`session 734`、`msime-host-api glide 13`）、iOS 模拟器 7 组 `MSIMEKeyboardTests` `117/117`（1 跳过，0 失败）、`check_iboard_compat.sh`（`224/224`）、`pnpm run verify-notes`（`2520 + 7`）与双端真机包体检全绿。
