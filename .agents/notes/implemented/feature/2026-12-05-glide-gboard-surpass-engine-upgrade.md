# Agent Note: 26 键与九键滑行引擎对标并超越 Gboard 的系统升级与消融边界

Status: implemented

## Problem

在完成 [26 键曲率/速度/停顿透传与平滑起滑曲线抽象](./2026-11-30-glide-26key-geometry-and-start-threshold.md)、[26 键跨拼音重排](./2026-11-30-glide-26key-cross-pinyin-rerank-and-preheat.md) 与 [九键滑行四至六阶升级](./2026-12-02-nine-key-glide-gboard-parity.md) 后，通过对 Gboard iOS 实包（`Gboard_2.3.19.ipa`：`DecoderEngine` 空间模型 `SpatialModel`、`TransitScore`、联合词格解码、中英双语和用户词库）的架构拆解与离线量化基线对比，当前水杉输入法在 26 键、九键与触控起滑三个层面仍存在明确短板：

1. **26 键滑行缺少神经语境消歧、多笔整句回溯与低延迟几何剪枝**：
   - 26 键单笔跨拼音重排仅使用静态二元 PMI 与 `.gram`，未接入随包共享神经打分器（iOS `SharedOnnxScorer` / 内置 `NeuralReranker`），在强语境同形歧义对（如「换个电池/点此」「买了新鲜草莓/草帽」等 24 组上下文基准）上 Top1 仅 `58.3% (14/24)`；
   - 26 键 2–6 笔连续滑行仍锁死前序单读音与单候选前缀，无法像九键多笔词网格那样随后续笔段整体回溯并支持单步按笔撤回，16 组多笔测试 CPU 基线仅 `75.0%`、ONNX 基线 `87.5%`；
   - 26 键冷启动未对同向拇指偏移做共模补偿，缺少带拐角阻尼的各向同性切线方向 `TransitScore` 信号，且全拼整词扫描与 DP 未实施严格分支定界，CPU `daily/center` commit p50 达 `20.80 ms`、长词 `45.42 ms`、`daily/offset` Top1 仅 `91.7%`。
2. **九键滑行在高耗时尾延迟与真实使用能力上落后于 Gboard**：
   - 在 284 笔真实人手九键录制轨迹上，九键 commit p95 仍达 `47.34 ms`（p50 `7.19 ms`），整词扫描与 `match_syllable` 仍有大量可数学无损裁掉的高代价路径；
   - 九键滑行既不直评用户个人自造词与删除墓碑（用户造了新词后仍滑不出来），又在 `session/mod.rs` 硬性阻断了纯英文九键滑行，且中文九键下完全不支持常用英文词中英混滑（如 `hello`、`thanks`、`python`、`email`）。
3. **iOS 起滑防误触停留在硬阶跃，且 26 键多笔预览存在读音契约风险**：
   - `KeyboardViewController` 的起滑曲线仍保持旧版 240 ms 硬阶跃 `.discrete`，连打转快滑过渡不够顺滑；此前因未获单独授权未切换至已抽象好的 `.smoothDecay`（本次获明确授权将整体滑行体验打磨至接近或超越 Gboard）。

## Decision

本轮按「不破坏既有回归契约、不在巨型文件堆逻辑、每项几何改动必须经合成 + 真实轨迹双消融」的原则，在共享 Rust 引擎与 iOS 宿主落地五组升级，并建立 26 键离线/ONNX 与九键隐私安全回放评测基建：

### 1. 26 键几何升级：冷启动共模偏移补偿、稳定切线 `TransitScore` 与无损分支定界

- **带粗糙度守卫的冷启动共模拇指平移（[geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：
  - 在 `Decoder::new` 中，当起止采样点均落在最近键内部且存在同向偏移时，扣除保守共模平移；与九键不同，26 键额外加入相邻步粗糙度门控（连续步粗糙度 `<= 0.22`），自动放行真实人手或平滑偏心轨迹、精准拒绝高频随机抖动轨迹，避免把人为噪声错当整体拇指偏心。
- **拐角阻尼切线方向 `TransitScore`（[geometry.rs](../../../../crates/engine/src/pinyin/glide/geometry.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：
  - 参考 Gboard `SpatialModel` 的切线转角惩罚，在 26 键 `±2` 步各向同性坐标下计算轨迹切线与目标键段方向的夹角偏差，引入死区 `DEADZONE = 0.50`、温和权重 `WEIGHT = 0.14` 与拐点阻尼（在真实急拐弯与首尾端点处自动衰减），仅惩罚中段明显偏离行进方向的邻键误蹭。
- **全拼整词与 DP 无损分支定界（[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：
  - 按起止端点联合代价排序遍历 `MSGL` 整词桶，并向 DP 与形状通道透传当前严格上界 `max_cost` 提前终止必败路径，数学上不损失任何合法前排候选，大幅压缩 26 键预览与提交延迟。

### 2. 抽离共享神经打分后端，为 26 键补齐贝叶斯 PMI 跨拼音重排与 2–6 笔多笔词格解码

- **共享神经打分基础设施（[glide_lm.rs](../../../../crates/engine/src/glide_lm.rs)、[nine_key/glide_lm.rs](../../../../crates/engine/src/nine_key/glide_lm.rs)）**：
  - 将原先仅服务于九键的 `GlideLmBackend`（优先零额外内存复用宿主挂载的 `Arc<dyn SentenceScorer>`，独立运行时回退内置 `NeuralReranker`）抽离至共享模块 `crates/engine/src/glide_lm.rs`，供 26 键与九键统一复用，消除双份维护与 KV-Cache 语义漂移。
- **26 键单笔跨拼音神经 PMI 重排与去重复推理（[rerank.rs](../../../../crates/engine/src/session/glide/rerank.rs)、[quanpin/engine.rs](../../../../crates/engine/src/quanpin/engine.rs)）**：
  - 新增单批次精确查词接口 `quanpin_exact_rows_for_keys`，将跨读音候选查询合并进单次批量检索；
  - 在 `rerank.rs` 接入 `GlideLmBackend` 贝叶斯 PMI 重排（读音代价护栏 `NEURAL_READING_DELTA_GUARD = 2.60`），在有明确前文时按比例温和衰减无条件个人 `word_bonus`，防止高频旧词压过语境消歧；
  - 滑行分支已执行神经终审时跳过会话层冗余的第二次 ONNX 重排，避免同笔抬手重复推理。
- **26 键 2–6 笔全局 Viterbi 词格解码与按笔撤回（[lattice.rs](../../../../crates/engine/src/session/glide/lattice.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）**：
  - 新建独立模块 `crates/engine/src/session/glide/lattice.rs`，为每笔 26 键滑行保留最多 `MAX_LATTICE_ALTERNATIVES = 8` 条高优备选读音，在 2–6 笔连续滑行时构造含单段与跨段整词边的有向无环词格，执行 K-Best Viterbi 与 `GlideLmBackend` 整句终审，自动回溯纠正前序错判拼音与切分，并与 `pop_last_glide_stroke` 对齐支持无损逐笔退格；
  - **关键预览读音契约**：26 键连滑期间 `preview_glide` 产出跨笔拼合后的词格候选，但对外返回的实时预览读音字段严格返回当前最后一笔的读音（`best_path.stroke_spellings.last()`），确保与既有 iOS 实时预览契约（`testReadOnlyPreviewPreservesActiveComposition` 等）及九键行为保持一致。

### 3. 九键滑行 100% 无损分支定界提速、确定性束剪枝与隐私安全轨迹回放

- **九键整词索引与束搜索无损分支定界（[nine_key/glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)、[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：
  - 8×8 桶遍历改为按起止键联合距离升序访问，尽早收紧剪枝上界；
  - `score_collapsed_path_dp_bounded` 引入 `DpOutcome` 严格早停，`ShapeContext::eval_template` 在重采样前执行端点/下界预判并收紧带状 DTW MSE 上界；
  - `NineKeyDecoder` 束推进引入 `best_completed_geom + 9.0` 数学安全上界，并在 `match_syllable` 内提前截断 `base >= best` 分支；
  - **确定性不变量**：每步束扩展的 `step_ceiling` 必须在 `state_groups`（`HashMap`）遍历前固定一次，`prune_beam` 必须附加 `.then_with(|| a.len.cmp(&b.len)).then_with(|| a.syllable_ids.cmp(&b.syllable_ids))` 确定性平局序，杜绝 `HashMap` 迭代次序引发的边界词（如 `明天见`）偶发抖动。
- **隐私安全真实轨迹回放评测（[ninekey_trace_replay.rs](../../../../crates/engine/examples/ninekey_trace_replay.rs)）**：
  - 新增本地聚合回放工具，可批量重放真机录制的九键 `.jsonl` 轨迹并仅输出聚合命中率（Top1/Top3/Top10）与延迟分位（p50/p95），绝不向终端、日志或仓内文件打印任何真实输入明文。

### 4. 九键滑行补齐个人自造词直评、纯英文九键滑行与中英混滑

- **个人自造词实时直评索引（[glide_user_words.rs](../../../../crates/engine/src/nine_key/glide_user_words.rs)）**：
  - 新建 `NineKeyUserGlideCache`，通过 O(1) `MAX(rowid)` 水位与 `user_dictionary_operations` 表增量同步，精确尊重 `delete` 墓碑语义；
  - 用户自造中文短语直接参与九键双通道 DP/SHARK2 评分，即使不在预构建 `msime-glide.bin` 内也能一笔滑出并在删除后立即失效。
- **紧凑 8×8 九键英文索引：纯英文模式 + 中文九键零污染混滑与显式双语（[glide_english.rs](../../../../crates/engine/src/nine_key/glide_english.rs)、[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)、[session/mod.rs](../../../../crates/engine/src/session/mod.rs)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 新建 `NineKeyEnglishCache`，延迟加载 `msime-glide.bin` 前 16,000 高频英文词及手工收录零权重/驼峰科技品牌词（`iPhone`/`iPad`/`GitHub`/`WeChat`/`AirPods`/`WiFi`/`Xcode` 等；无二进制词典时自动回退 `EnglishDictionary`），预先按九键折叠路径归入 8×8 桶（约 380 KB 内存）；
  - 移除 `session/mod.rs` 对纯英文九键滑行的拦截，使纯英文九键与中文九键连续英文滑行均支持实时预览、英文读音栏展示（`self.reading = top.display`）、自动空格上屏与转中文自动提交；
  - 中文九键完整词滑行不再复用逐键前缀补全的 `english_options.minimum_prefix`（iOS 默认 `5`，曾误删全部 2–4 字母常用词），改以相对中文的几何净优势（而非在真机切角/偏心轨迹上必败的 `<= 1.1`/`1.5` 绝对硬墙）裁决英文首位与第 4 位次选，确保对中文 284 笔真实轨迹保持零 Top1–Top3 污染；
  - 将 iOS「中英混合滑行」开关（`bilingualGlide`）完整贯通至九键实时预览与抬手提交（`preview_glide_with_scores_and_bilingual` / `glide_with_bilingual`），开启后即便关闭「中英混输」也能在九键上让英文直冲首位或第 2 位。

### 5. iOS 启用平滑余弦衰减起滑曲线

- **激活 `.smoothDecay` 起滑曲线（[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)、[GlideTypingTests.swift](../../../../platforms/ios/KeyboardTests/input/GlideTypingTests.swift)）**：
  - 本次已获得用户明确授权统一优化滑行体验至接近或超越 Gboard，在 `KeyboardViewController` 中将 `glideGesture.startThresholdCurve` 由 `.discrete` 切换为 `.smoothDecay`（见原保守决策 [2026-11-30-glide-26key-geometry-and-start-threshold.md](./2026-11-30-glide-26key-geometry-and-start-threshold.md) 的互链记录），配合既有 `timeSinceLastTap` 消除 240 ms 阶跃突兀感，并补齐 `.smoothDecay` 与 26 键连滑撤回的 Xcode 模拟器回归测试。

## Alternatives considered

1. **在九键引入与 26 键/Gboard 类似的宽键水平胶囊中心线（`x_capsule_half ≈ 0.114`）**：
   - **最强论据**：九键物理按键宽扁（约 `80×49pt`），水平方向触点落区宽于垂直方向；按水平线段胶囊而非单中心点计算点到键距，理论上更贴合按键几何外形并可减少左右偏心误差。
   - **否决原因（真实消融数据）**：在 6 维合成基准与 284 笔真实人手九键轨迹上实测全线退化——`daily/center` Top1 由 `34/48` 降至 `33/48`，`daily/offset` 由 `34/48` 降至 `33/48`，`context/24` 由 `20/24` 降至 `19/24`（例如目标 `滑行` 被借道 `6` 键左缘的 `欢迎` 劫持），`single/cut` 由 `44/48` 降至 `43/48`，284 笔真机轨迹 Top3 由 `230/284` 降至 `227/284`。根因在于九键仅 3 列、相邻键水平边缘极度贴近，放宽水平零代价区会严重削弱相邻列的横向区分度，因此彻底回退并永久否决。
2. **把 26 键效果显著的切线方向 `TransitScore` 移植到九键（实测 `v1`–`v4` 多组参数）**：
   - **最强论据**：Gboard `SpatialModel` 拥有切线方向评分，且同一机制在 26 键上显著改善偏心与切角歧义；在九键上理论上同样可以压低擦边经过但行进方向不符的误蹭键。
   - **否决原因（真实消融数据）**：系统消融了 `±2` / `±1` 步长、`deadzone ∈ [0.48, 0.62]`、`weight ∈ [0.06, 0.10]` 及中段投影门控四个变体，即便最保守的 `±1` 内部门控（`deadzone=0.62, weight=0.06`）仍导致 `long/center` 的 `明天见` 被共线词 `明天好` 挤出 Top3/Top10、284 笔真机轨迹 Top3 由 `230/284` 降至 `229/284`，并带来 `+3.4 ms` p95 开销。根因在于 3×3 网格大量合法词由 1 键短段与 180° 折返构成，离散切线方向信噪比远低于 10 列 QWERTY，因此彻底回退。
3. **九键中英混滑直接复用 `msime-glide.bin` 的 26×26 字母序英文桶逐笔扫描**：
   - **最强论据**：无需新增 `NineKeyEnglishCache` 结构与约 300 KB 运行时内存，直接复用现有二进制文件布局即可完成英文词检索。
   - **否决原因（实测延迟）**：九键每个数字键对应 3–4 个字母，按起止数字键展开需遍历最多 `16` 个字母桶且同物理路径英文词分散在多桶重复做 DP，每笔中文九键滑行平白增加 `+1.7 ms` 延迟；改为延迟构建 8×8 折叠路径缓存 `NineKeyEnglishCache` 后，中文滑行额外耗时压降至 `< 0.1 ms`，纯英文九键 commit p50 仅 `0.50 ms`（p95 `0.85 ms`）。
4. **26 键冷启动共模平移不加粗糙度守卫、照搬九键纯端点判定**：
   - **最强论据**：逻辑更简单，可与九键共用几乎相同的几行端点偏移公式。
   - **否决原因**：26 键按键宽度远小于九键，高频合成随机抖动或急促误触轨迹在起止点恰好同向微偏时，无守卫平移会错误移动整条轨迹、放大中段误对齐；加入连续步粗糙度 `<= 0.22` 门控后，既保住 `daily/offset` Top1 `+4.1%`（`91.7% → 95.8%`）的真实偏心收益，又对高频抖动零误伤。
5. **26 键多笔连滑 `preview_glide` 直接返回整句拼接后的 `canonical_pinyin`（如 `"ni'hao"`）**：
   - **最强论据**：预览读音与整句候选字数表面一一对应，代码少一次切片。
   - **否决原因**：违反既有 iOS 实时预览契约（`GlideLivePreviewAndUndoTests::testReadOnlyPreviewPreservesActiveComposition` 明确断言第二笔预览仅显示当前笔读音 `"hao"` 而非整句 `"ni'hao"`，因为前序已提交笔段已存在于组字栏中），改为返回 `best_path.stroke_spellings.last()` 后同时满足整句候选预览与宿主 UI 契约。

## Consequences

### 收益（全维度 Before → After 实测数据）

1. **26 键 CPU 基准（[glide26_eval.rs](../../../../crates/engine/examples/glide26_eval.rs)，出货词库 `target/ios/EngineResources`）**：
   - `daily/center`：Top1 保持 `95.8%`，commit p50 **`20.80 → 12.57 ms`（-40%）**，preview p50 **`15.61 → 6.01 ms`（-62%）**；
   - `daily/offset`：Top1 **`91.7% → 95.8%`（+4.1%）**，commit p50 **`19.89 → 8.25 ms`（-59%）**；
   - `daily/cut23`：Top1 **`89.6% → 91.7%`（+2.1%）**，commit p50 **`19.21 → 6.88 ms`（-64%）**；
   - `daily/cut_offset`：Top1 保持 `89.6%`，commit p50 **`19.83 → 6.53 ms`（-67%）**；
   - `long/center`：Top1 保持 `90.0%`，commit p50 **`45.42 → 26.90 ms`（-41%）**，preview p50 **`27.26 → 10.95 ms`（-60%）**；
   - `long/cut23`：Top1 保持 `75.0%`，commit p50 **`37.55 → 15.06 ms`（-60%）**；
   - `multi-stroke/16`：Top1 **`75.0% → 93.8%`（+18.8%）**，末笔 p50 `18.73 → 13.73 ms`；
   - `bilingual-en/16`：Top1 保持 `100.0%`，commit p50 `34.50 → 30.78 ms`。
2. **26 键 iOS 同款 ONNX 基准（[glide26_onnx_eval.rs](../../../../crates/onnx-rerank/examples/glide26_onnx_eval.rs)，`target/ios/rerank-model-small`）**：
   - `daily/center`：Top1 保持 `95.8%`，commit p50 **`16.40 → 10.66 ms`（-35%）**，preview p50 **`12.03 → 6.15 ms`（-49%）**；
   - `context/24 primed`：Top1 **`58.3% (14/24) → 95.8% (23/24)`（+37.5%）**，commit p50 **`16.25 → 9.20 ms`（-43%）**，preview p50 **`9.04 → 5.66 ms`（-37%）**；
   - `multi-stroke/16`：Top1 **`87.5% (14/16) → 100.0% (16/16)`（+12.5%）**，末笔 p50 **`14.74 → 9.63 ms`（-35%）**，`pop-undo 16/16`。
3. **九键真机 284 笔真实人手轨迹聚合回放（[ninekey_trace_replay.rs](../../../../crates/engine/examples/ninekey_trace_replay.rs)）与 7 维基准（[ninekey_glide_eval.rs](../../../../crates/engine/examples/ninekey_glide_eval.rs)）**：
   - 284 笔真实九键轨迹：Top1 保持 `178/284 (62.7%)`，Top3 **`229 → 230/284 (81.0%)`**，Top10 **`253 → 254/284 (89.4%)`**；纯分支定界阶段 commit p50 **`7.19 → 5.22 ms`（-27%）**、p95 **`47.34 → 31.76 ms`（-33%）**；叠加个人自造词与中英混滑后仍保持 Top1/Top3/Top10 零回退、p50 `5.60 ms` / p95 `33.52 ms`；
   - 中文 6 维合成基准零回退：`daily/center` Top1 `70.8%` / Top3 `97.9%` / commit p50 `4.95 ms` / preview p50 `2.41 ms`、`long/center` Top1 `80.0%` / Top3 `90.0%` / Top10 `100.0%` / commit p50 `21.33 ms` / p95 `30.40 ms`、`context/24` `83.3%`（ONNX `91.7%` / Top3 `100%`）、`multi-stroke/16` `81.2%`（ONNX `87.5%` / Top3 `100%` / `pop-undo 16/16`）、`single/center` `95.8%`；
   - 新增第 7 维 20 词 × 4 档人手误差九键英文评测（覆盖 2–6 字母与科技品牌词，采用 iOS 默认 `minimum_prefix = 5`）：
     - `en-ded`（纯英文九键）：中心/偏移/切角/复合四档均达 Top1 **`17/20 (85.0%)`**、Top3 **`18/20 (90.0%)`**、p50 **`0.38–0.72 ms`**；
     - `en-mix`（中文九键默认混滑，`bilingual = false`）：`center` Top1 **`11/20 (55.0%)`** / Top5 **`18/20 (90.0%)`**，`cut_offset` 真实人手复合误差下 Top1 **`8/20 (40.0%)`** / Top5 **`18/20 (90.0%)`**（`anyEnTop5 = 20/20`），且 284 笔真机中文九键轨迹保持 `178 / 230 / 254`、`single/cut_offset` 保持 `47/48` 零回退；
     - `en-bi`（显式开启「中英混合滑行」，即便 `mixed_english = false`）：`center` Top1 **`14/20 (70.0%)`** / Top5 **`18/20 (90.0%)`**，`cut_offset` Top1 **`13/20 (65.0%)`** / Top5 **`18/20 (90.0%)`**。

### 代价、边界与重访触发条件

- **内存与代码维护成本**：
  - `NineKeyEnglishCache` 首次触发九键滑行时延迟占用约 300 KB 堆内存；`NineKeyUserGlideCache` 按 `MAX(rowid)` 增量持有个人自造词表。在 iOS 键盘扩展的 Jetsam 预算内可忽略，但若未来将英文索引词量扩至 50k+ 或引入多语种缓存，需重访是否迁入 `MSGL` 零拷贝只读段。
  - `26 键` 与 `9 键` 的几何建模（切线 `TransitScore` 与宽键胶囊）现已明确分叉，后续维护者不得未经双基线消融直接把 26 键几何特征复制到九键（或反之）。
- **已验证覆盖面与已知边界**：
  - 跨 crate Rust 单测与 ONNX 运行时测试全量通过：`cargo test -p msime-engine --lib glide`（140 通过 / 0 失败 / 3 忽略）、`cargo test -p msime-input-runtime --lib`（481 通过 / 0 失败）、`cargo test -p msime-host-api --lib glide`（9 通过 / 0 失败）、`ORT_LIB_LOCATION="$PWD/target/onnxruntime/aarch64-apple-darwin" cargo test -p msime-onnx-rerank --features runtime`（5 项单测 + 12 项 golden 全通）；Release 离线与 ONNX 基准、`platforms/ios/build-native.sh simulator`、iOS 模拟器 `xcodebuild`（`GlideTypingTests` 35/35 + `GlideLivePreviewAndUndoTests` 4 项预览/退格用例全通，合计 39/39）与 `pnpm run verify-notes`（2457 篇笔记与 7 篇归档校验通过）全部通过。
  - 注：`fork/iboard` 分支基线上存在两处与本轮滑行改动无关的既有失败：① `GlideLivePreviewAndUndoTests::testSingleBackspaceAfterGlideDeletesCharacterByCharacter`（因既有 `suppressesInlineComposition` 策略使 `document.markedText` 故意为空）；② `nine_key::tests::spellings_lock_and_partial_selection_advances`（`gang`/`hang` 点按拼音顺序差异，本轮未触及九键点击拼音排序逻辑）。遵守不改弱既有回归前置条件的约定均保持原样。
  - 26 键 `.smoothDecay` 曲线已在单测与模拟器通过验证；如需微调余弦时间窗（350 ms）或防抖按住时长（22 ms），可在真机连续高速中英混打后直接调整 `StartThresholdSpec` 常量并原地同步笔记。

### 2026-12-14 全拼滑行位置评分

每个字母的可达采样点已按序排列。位置评分只扫描上一层可达点，复用两行固定缓冲，逐个覆盖当前层的全部可达点，无有限前驱时结束。未改候选数、长词召回、权重或超时阈值。延后模板方向计算的对照收益不稳定，未采用。直接关闭滑行词库虽降低过提交耗时，却增加预览和九键等待，也未采用。

独立穷举前驱对照覆盖 14 条合成路径、两档扰动和 14 个待评词，共 392 组分数与不可达结果一致。Mac Release 小模型 48 词日常集三轮交替对照，提交 P95 从 34.88、36.01、36.18 ms 降至 32.69、30.28、30.83 ms。三轮中位数 36.01 → 30.83 ms。日常、前文、多笔首选分别保持 47/48、23/24、16/16。另跑普通引擎评测，长词中心与切角首选保持 20/20 和 19/20。计时不含 UIKit、系统键盘与屏幕呈现。
