# Agent Note: 26 键内置滑行曲率/速度/停顿透传、GlideBeam 仅加载 Trie 实测与 iOS 平滑起滑曲线抽象

Status: implemented

## Problem

完成 [26 键跨读音重排](./2026-11-30-glide-26key-cross-pinyin-rerank-and-preheat.md)、[九键前缀剪枝](./2026-11-30-nine-key-glide-prefix-pruning-and-context.md) 与 [iOS 预览队前取消](./2026-11-30-ios-glide-preview-coalescing-and-liftoff-priority.md) 后，26 键滑行仍有三块待核实与改进：

1. **单因素切角归因未分离 & 内置 26 键几何短板**：合成回放中的 `cut` 条件同时改变了折线几何（内拐点 23% 切角）与重采样时序；内置 26 键在 72 条实录轨迹上仍有 `29/72` Top1 失误（集中于 `yusan`、`dianchi`、`dayinji`、`jidan`、`mifan`、`niuzai` 等含共线目标键的词）。排查发现两条直接根因：
   - 人手蓄意经过共线目标键时并不完全静止，而是以 `0.37–0.53×` 中位速度减速经过 `138–458 ms`（高速路过则为 `2.5–3.9×`、仅 `8–25 ms`），现有 `SLOW_SPEED_RATIO = 0.30` 与 `SKIPPED_SLOW_COST = 0.40 < LETTER_COST (0.55)` 无法捕获该信号；
   - 更致命的是 `GlideMatcher::score_pinyin_dual_with_mode` 在短词跳过停顿导致位置代价 `t` 升高后，会触发忽略时间停顿的 SHARK2 `score_shape_channel` 并执行 `t.min(s)`，直接抹平位置通道的 `SKIPPED_DWELL_COST` / `SKIPPED_SLOW_VALLEY_COST` 罚分；同时 `score_binary_lexicon` 按字母序 `0..26` 扫起手桶，在带停顿高 `cutoff` 场景下可能让相邻桶耗光 16ms 预算并饿死真实起手桶。
2. **GlideBeam 资产常驻内存过大**：iBoard 仅消费 GlideBeam 的拼音读音，当前 `gk_load_pinyin_compiled` 仍连带加载 14.94 MiB 的 `pinyin.wmcd` 与 `ngrams.wmcn`，在 iOS 键盘扩展的 Jetsam 内存预算下负担偏重。
3. **iOS 点按后起滑门槛为硬阶跃**：`GlideTyping.startsGlide` 在 `240ms` 连打保护窗边界存在阶跃跳变，缺少与 Gboard 连续衰减曲线做 A/B 对比的纯值策略抽象（同时遵守不静默改变现有用户出厂默认手感的原则）。

## Decision

1. **单因素切角消融（49 双字词 × 6 条件）**：
   - 分离纯时序（`sharp_cut_timing`）与纯几何恒速切角（`15% / 23% / 30%`）：纯时序下内置 `msime` 保持 `47/49`（Top3 `49/49`）、`GlideBeam` 保持 `46/49`（拼音召回 `49/49`），证实切角掉分 100% 源自几何变形而非时间戳伪影；且内置 `msime` 在 `15% / 23% / 30%` 切角下 Top1 分别为 `41/49`、`41/49`、`31/49`，显著稳于 `GlideBeam`（`27/49`、`5/49`、`2/49`）。
2. **内置 26 键曲率/速度/停顿锚点透传与按距排桶（[geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)、[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)）**：
   - 新建 `crates/engine/src/pinyin/glide/geometry.rs`：用 `±2` / `±4` 多尺度弦窗计算连续局部转角 `turn` 与宽弦圆角峰值，在 `Decoder::new` 中按 `1 + 0.75 * turn` 适度放宽中段拐点对齐尺度（起止点严格维持 `ENDPOINT_ALIGN_WEIGHT`）；按 `±2` 采样点（约 1 键）计算平滑相对速度 `rel_speed`，对高速路过（`> 1.50×`）增加对齐罚分、对蓄意减速谷（`<= 0.62×` 且跨键 `>= 75 ms`、经 `±4` NMS 去重且豁免首尾）施加 `SKIPPED_SLOW_VALLEY_COST = 1.15`（无时间戳或匀速合成轨迹零影响）。
   - 将去重后的停顿/减速锚点（`PauseAnchor`）透传给 `GlideMatcher::score_shape_channel`：未在 `0.75` 键宽内覆盖锚点的候选在形状通道补记同等罚分，彻底堵住 `t.min(s)` 抹平停顿信号的漏洞。
   - `score_binary_lexicon` 的起手/收尾桶改为按距首尾采样点距离升序遍历，确保真实起手桶最先收紧分支定界 `cutoff`，杜绝邻键桶按字母序耗光时间预算。
3. **GlideBeam 仅加载 Trie 上游固定提交、打包与本仓接入（[stage-glide-engine.sh](../../../../platforms/ios/stage-glide-engine.sh)、[GlideBeamEngine.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideBeamEngine.swift)、[GlideEnginePreference.swift](../../../../platforms/ios/SharedUI/preferences/GlideEnginePreference.swift)）**：
   - 在上游 `GlideKeyboard` 固定提交 `14cd7f3`（`feat(ios-bridge): add gk_load_pinyin_trie_only for trie-only glide loading`）新增 `gk_load_pinyin_trie_only(engine, glide, glide_len)`（仅加载 2.38 MiB `glide.wmdict` 并保留 `glide_tuning::pinyin()`、`state.cjk = None`），并通过 `Scripts/build-rust.sh` 重新产出 `GlideEngine.xcframework`。
   - 实测在 72 条实录上与 `gk_load_pinyin_compiled` **72/72 读音与 `f64` 分数逐比特等价**，进程 `phys_footprint` 增量从 `+19.38 MiB` 降到 `+2.42 MiB`（**-16.96 MiB / -87.5%**），加载耗时从 `4.350 ms` 降到 `0.320 ms`（**13.6×**）。
   - 更新 `stage-glide-engine.sh` 锁定 `14cd7f3` 的双切片 SHA-256 并仅暂存 `glide.wmdict`（省去 14.94 MiB `pinyin.wmcd` + `ngrams.wmcn` 打包体积），`GlideBeamEngine.swift` 切换调用 `gk_load_pinyin_trie_only`，`GlideEnginePreference.hasDictionaries` 同步改为仅校验 `glide.wmdict`。
4. **iOS 起滑阈值平滑衰减策略抽象（[GlideTyping.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/GlideTyping.swift)、[GlideTypingGesture.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideTypingGesture.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
   - 新增纯值类型 `GlideTyping.StartThresholdCurve`（`.discrete` / `.smoothDecay`）与 `StartThresholdSpec`，默认严格保持 `.discrete`（出厂手感零变化）。
   - `.smoothDecay` 在点按后 350ms 窗内以余弦曲线将起滑距离倍数从连打峰值连续回落至常态阈值，并叠加 `22ms → 0ms` 最小防抖按住时长（整键跨度主动滑行自动豁免），供后续 A/B 真机对比。

## Alternatives considered

- **直接把 iOS 默认起滑曲线从 `.discrete` 切成 `.smoothDecay`**：未获单独产品授权前改动起滑防误触手感会静默影响所有老用户；先抽象策略并保持 `.discrete` 为默认，可在真机验证后再决定是否切换或开放选项。
- **直接将未提交的 `GlideKeyboard` 新静态库拷贝进 `iboard/target/ios/`**：违反本仓「不复制相邻仓库未提交内容、上游以固定提交与校验和为准」的约定，因此先在上游固定提交 `14cd7f3` 并通过 `Scripts/build-rust.sh` 与 `verify-xcframework.py` 构建校验后再由 `stage-glide-engine.sh` 按 SHA-256 暂存。
- **仅在 `Decoder`（位置通道）增加速度/减速谷罚分、不改 `score_shape_channel`**：实测在 72 条实录上 Top1 增量为 `0`（`43 → 43/72`），因为短词跳停顿后被 `t.min(s)` 路由到忽略停顿的形状通道；补齐 `PauseAnchor` 透传与按距排桶后立即跃升至 `55/72`（`+12`，`0` 回退）。

## Consequences

- **收益**：
  - 内置 26 键引擎（同时惠及 iOS 默认、Android 与 HarmonyOS）在 72 条真实人手实录上达到 **Top1 `43 → 55/72 (+12，0 回退)`、Top3 `60 → 64/72 (+4)`、Top10 `69 → 71/72 (+2，98.6%)`**（较初始基线 `30/52/57` 全面跃升，且反超 `GlideBeam` 的 `49/62/67`），`commit_ms` 为 `p50=23.45 ms / p95=48.24 ms`；
  - 6 组切角消融中 `cut15` Top1 `41 → 44/49 (+3)`、Top3 `48 → 49/49`，`cut23` Top3 各 `+1`，标准 4 条件 `center`/`offset` 均保持 `47/49`、`49/49`，`cut_offset` Top3 达 `49/49`；
  - 上游 `gk_load_pinyin_trie_only` 验证可为 iOS 扩展节省 `16.96 MiB` 物理内存与 `14.94 MiB` 打包体积，且读音与打分零差异；
  - iOS 起滑策略完成无侵入 A/B 抽象。
- **代价与后续关注**：
  - `GlideKeyboard` 本地提交 `14cd7f3` 需随上游分支推送后供 CI/协作者复现 `stage-glide-engine.sh`；
  - iOS `.smoothDecay` 曲线已在获得授权后于 [26 键与九键滑行引擎对标并超越 Gboard 的系统升级与消融边界](./2026-12-05-glide-gboard-surpass-engine-upgrade.md) 中正式在 `KeyboardViewController` 启用，原「默认保持 `.discrete`」的暂缓边界被该篇部分取代。
- **验证**：由 `crates/engine/src/pinyin/glide/geometry.rs` 单元测试、`cargo test -p msime-engine --lib glide`、`cargo test -p msime-host-api --lib glide`、[GlideEngineTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideEngineTests.swift)、[GlideTypingTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideTypingTests.swift)、`GlideKeyboard` `load_pinyin_trie_only_matches_compiled_decode_bit_for_bit` 与 `pnpm run verify-notes` 覆盖验证。
