# Agent Note: 九键滑行输入对标 Gboard 的四阶引擎升级

Status: implemented

## Problem

在 [拼音九键支持滑行输入](./2026-11-23-nine-key-glide-typing.md) 与 [九键滑行多音节加分防幻觉、零拷贝词前缀展开剪枝与同码前文重排](./2026-11-30-nine-key-glide-prefix-pruning-and-context.md) 落地后，在真实出货词库（锁定 `dict-v2.1.2` + `msime-glide.bin` + 随包 4.3 MB 键盘神经模型 `sentence-model.safetensors`）上建立五维离线基准 [ninekey_glide_eval.rs](../../../../crates/engine/examples/ninekey_glide_eval.rs)，暴露出与 Gboard 体验之间的五个结构性差距：

1. **九键整词直评借道 26 键 676 字母桶与全量点击态 `refresh()` 造成高延迟**：九键需遍历 26 键 `26×26` 字母桶、逐条折叠字母为九键并在运行时用 `quanpin_syllable_keys` 重切音节；长词束搜索在 144 个状态间对同一 `(last_key, sample_at)` 重复执行 17 万次 `match_syllable`；抬手落字 `push_glide_digits` 还会触发完整点击态 `refresh()` 跑 24+ 条全切分词网格，导致 3–4 字长词 commit 延迟达 53–76 ms。
2. **随包键盘神经模型对九键滑行完全旁路**：`NineKeySession::glide` 调用的 `rerank_sentences` 仅重排 `sentence_association == true` 的词网格行，而滑行联合候选全部为 `false`；同时真实移动端宿主（`host-api` / `input-runtime`）将引擎侧 `neural_keyboard` 置为 `false`、改为经 `Session::set_sentence_scorer` 挂载共享打分器，导致九键同路径高歧义对（`地址/第一`、`医院/资源`、`老师/老是`、`超市/表示`、`商店/强调`、`招商/线上`、`稍等/山东`、`草莓/奥迪`）在前文明确时翻转率为 `0/11`。
3. **2–6 笔连续滑行缺乏全局词网格回溯**：旧版连续滑行将前序组字焊死在单一 `prefix_word` 与少量静态备选上，超过 2 笔的跨笔语境纠错（如「我想吃草莓」「去超市买水果」「今天天气很好」「点一份外卖」「找我们老师」）无法随后续笔段整体回溯，16 组多笔测试 Top1 仅 `43.8%`。
4. **九键滑行不支持模糊音**：用户开启 `z/zh`、`c/ch`、`s/sh`、`n/l`、`f/h`、`an/ang` 等模糊音后，九键滑行仍只查精确读音，10 组模糊音专项 Top1/Top10 仅 `20.0%`。
5. **冷启动偏心与 24% 自然切角退化严重**：宽扁九键（`80×49pt`）下 `ENDPOINT_NEAR_SQ` 在各向同性坐标仅合 `0.43` 键宽，把键内边缘的 24% 切角拐点误罚为跳过拐点；`collapsed_arc_mismatch_penalty` 用锐角模板长度误罚真实多拐角切弯词（`米饭/鸡蛋/快递/视频通话`）；`ShapeContext` 未将保守共模平移作用于 `loc_mse` 与端点误差，导致冷启动 `daily/cut_offset` Top1 仅 `39.6%`。

## Decision

遵循不往巨型文件（`nine_key.rs`、`nine_key/glide.rs`）继续堆逻辑的约定，新建 3 个独立子模块与 1 套基准程序，并将 `msime-glide.bin` 演进为向后兼容的 `MSGL` v3 格式：

### 1. `MSGL` v3 零拷贝 8×8 九键折叠路径索引、束分组去重与快提交链路

- **九键专属折叠路径索引（[nine_key_index.rs](../../../../crates/engine/src/pinyin/glide/nine_key_index.rs)、[binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs)）**：
  - 将 `MSGL` 升级至 `VERSION_V3 = 3`（头部 `136` 字节、新增 `FLAG_HAS_NINE_KEY_INDEX = 1 << 2`，严格保持 v1/v2 向后兼容），在离线构建期把全拼清洗词条按起止九键分入 `64`（`8×8`）桶，并将相同物理折叠路径（如 `cao'mei`/`ao'di`/`bao'di` 同属 `2→6→3→4`）合并为一条唯一路径节点，下挂按清洗词频升序排列的带 `'` 规范全拼词条与首尾重键标记；`msime-glide.bin`（v3）体积 14.50 MB（含 122,267 条唯一折叠路径、183,231 条全拼词条）。
  - 运行期 `score_nine_key_v3_index`（[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）每条唯一物理轨迹仅计算一次 DP/SHARK2，直接零拷贝读出规范全拼键与词频排序，消除 26 键字母桶遍历、运行时 HashMap 与 `quanpin_syllable_keys` 反复切分。
- **束搜索步内分组去重与音节二元剪枝（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：
  - 束推进按 `(last_key, sample_at)` 分组共享 `match_syllable` DP 结果（数学完全等价，长轨迹 `match_syllable` 次数直降 8–12×），并在束剪枝叠加 `MSGL` 内置 `421×421` 音节二元先验。
  - 在存在 `MSGL` 整词直评与词前缀树时，树外拆词子键仅对前排高几何优先假设展开（`h_idx < 16 && s_idx < 6`），压低 4 字长滑 SQLite 查词量。
- **零冗余抬手快提交（`push_glide_digits_fast` / `push_glide_lattice_fast`）**：
  - 联合重排已产出真实词典排序后，常规状态直接写入 `self.digits`、`self.candidates`、`self.spellings`（含 `append_key_choices(0)` 支持首音节局部选词）、固定位/淘汰位/中英混输与 `sync_reading_and_spellings_from_leader`，跳过点击态 24+ 路径全切分 `refresh()`。
  - 在 `rank_joint_nine_key_candidates` 中补齐 4 键及以上长滑单字表（千万级）与双/多字词表（十万级）量级对齐（`phrase_bonus` 1.45/1.67/1.83，且仅在 `collapsed_len <= 3` 时执行单音节读音轮转）。

### 2. 共享 `SentenceScorer` 接入、贝叶斯 PMI 语境消歧与模糊音九键滑行

- **统一神经后端（[glide_lm.rs](../../../../crates/engine/src/nine_key/glide_lm.rs)、[neural.rs](../../../../crates/engine/src/lattice/neural.rs)、[nine_key.rs](../../../../crates/engine/src/nine_key.rs)、[session/mod.rs](../../../../crates/engine/src/session/mod.rs)）**：
  - `Session::set_sentence_scorer` 同步将宿主挂载的 `Arc<dyn SentenceScorer>` 转发给 `NineKeySession`，`GlideLmBackend` 优先零额外内存复用宿主共享打分器，在独立引擎/评测开启 `sentence_association.neural_keyboard` 时回退到内置 `NeuralReranker::mean_log_probabilities`。
- **贝叶斯 PMI 语境增益（`rerank_joint_candidates_with_neural_lm`）**：
  - 单笔带前文时，对几何护栏（`NEURAL_SINGLE_GEOM_GUARD = 0.55`）内同路径竞争候选计算 `eff = cond_lp - 0.42 * uncond_lp.clamp(-6.2, -0.5)`（无条件概率 `log P(w|"")` 经 512 槽会话缓存免重复推理），精准消除静态高频词（如 `的时候/线上/奥迪/山东/老师`）的无条件先验双计，且下界 `-6.2` 杜绝生僻词获得虚高 PMI 增益；当整体处于 OOD 极低置信度区（`best_cond < -6.5`）时自动平滑衰减权重，防止噪声踢掉几何首位（如 `滑行`）。
  - 多笔连滑整句重排对内置 `NeuralReranker` 保留 12 槽、对带共享前缀树批处理的宿主 `SentenceScorer`（如 iOS ONNX）扩容至 20 槽，首轮按前两字前缀各限 2 槽确保多前缀公平入池、次轮按 Viterbi 序补齐同前缀尾字变体（如 `去楼下取快递`、`我想吃草莓`）；`eff` 保持对字长中立的每字平均对数概率，仅对正差值 `delta` 按 `leader_chars` 施加句长补偿，无前文且首位为 2 字短词时收敛 LM 权重以防常见拆字（如 `但没`）压过整词（如 `倒霉`）。
- **模糊音读音展开（`expand_fuzzy_glide_readings`）**：
  - 当 `self.fuzzy.rules != 0` 时，复用 `pinyin::fuzzy::fuzzy_segmentations` 对前排高优滑行读音展开合法模糊等价读音（附加温和罚分 `FUZZY_GLIDE_PENALTY = 0.24`），并入同一批 SQLite 查权与联合排序；低代价模糊展开允许覆盖高代价绕路精确假设（如 `sen'me -> shen'me`）；未开启模糊音时零开销直通。

### 3. 2–6 笔连续滑行多笔词网格解码器（[glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs)）

- 每笔滑行仅在 `NineKeySession.glide_strokes` 保存一个至多 12 条高优读音的 `GlideStrokeSegment`（取消/提交/重置即清空）。
- 连续滑行 `2..=6` 笔且未锁定、光标在末尾时，构造包含单段边 `[i, i+1)` 与跨 2–3 段整词边 `[i, i+2)`、`[i, i+3)`（有 `WordTrie` 时零拷贝预剪枝）的小型词网格 DAG，单次批量查词后执行 K-Best Viterbi（`BEAM = 32`、按尾词多样性截断、传入完整前缀 `state.word` 同时激活 Bigram + Trigram + `.gram` 4-gram 上下文），终态经 `GlideLmBackend` 整句终审并自动回溯改写前序错判数字串与切分点（`preview_glide` 与 `glide` 共用）。

### 4. 冷启动瞬时共模拇指平移补偿与切角几何鲁棒性

- **冷启动首笔共模平移补偿（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)、[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）**：
  - 在 `NineKeyDecoder::new` 中，仅当起止两点均落在各自最近键清晰内部（`|dx|, |dy| <= 0.34`）且同向偏移时，对本次解码样本扣除保守共模偏移 `0.85 * min(|d0|, |d1|)`（上限 `±0.20` 键格；居中轨迹为 `0`，传给校准器的原始 `sample_points` 保持未改写）；`ShapeContext` 同步将起止同向保守平移作用于 `unvisited_pen`、`loc_mse` 与端点误差。
- **切角防误罚与双通道连续单调融合**：
  - `NineKeyDecoder::new` 将跳过停顿/拐点的近端阈值由各向同性 `0.55²`（宽扁九键横向仅 `0.43` 键宽）修正为键格 `0.62²`，消除键内边缘切角误罚；
  - `collapsed_arc_mismatch_penalty` 的过长模板检查改用保留 180° 折返的 `smooth_corners` 弧长，既继续拦截 `7→4→7→4→6`、`9→4→5→4` 等折返幻觉，又不误罚真实 24% 切角多拐角词（`米饭/鸡蛋/快递/视频通话`）；
  - `ShapeContext` 新增轨迹尖角锚点覆盖检查（`collect_nine_key_corner_anchors` / `uncovered_nine_key_corner_penalty`），`score_collapsed_path_dual` 按三角形不等式门控（`tpl_len >= arc_length * 0.98`）为真实切角路径提供与 `tight == None` 连续单调的 `shape_bound = s + SHAPE_OUT_OF_REACH_PENALTY + len_floor`。

### 5. iOS 端到端链路适配（零 KV-Cache 驱逐、原子按笔退格与起滑预热）

- **`onnx-rerank` 空上文 PMI 零 KV-Cache 驱逐（[scorer.rs](../../../../crates/onnx-rerank/src/scorer.rs)、[shared.rs](../../../../crates/onnx-rerank/src/shared.rs)、[golden.rs](../../../../crates/onnx-rerank/tests/golden.rs)）**：
  - iOS 实机经 `host-api --features onnx-rerank` 挂载 `SharedOnnxScorer`（随包 `rerank-model` 8×448 / `rerank-model-small` 6×256）。为防止九键滑行贝叶斯 PMI 查询 `log P(w | "")` 时驱逐已预热的 64 字非空上文 KV-Cache，`OnnxScorer` 新增 `score_unconditioned_ephemeral`：当 `context.is_empty()` 且内部 `cache` 已持有非空上文状态时，在短生命周期临时缓存上单独跑 `[BOS]` 并在返回后释放，原有非空上文 KV-Cache 原样保留；
  - `SharedOnnxScorer` 的 `ScoreMemo` 将空上文无条件分独立缓存在持久表 `uncond_by_text` 中，既不清空当前上文的 `by_text`，又跨上文切换持久复用。
- **九键多笔滑行原子按笔退格（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)、[session/mod.rs](../../../../crates/engine/src/session/mod.rs)、[engine.rs](../../../../crates/input-runtime/src/engine.rs)）**：
  - `NineKeySession::pop_last_glide_stroke` 原子完成「将当前首候选与读音记入避重 → 弹出最后一笔 `glide_strokes` → 在剩余 `m - 1` 笔段上直接重算词网格或单笔状态并完整保留前序 `glide_strokes`」；
  - `msime-input-runtime` 为 `Session` 覆写 `InputEngine::segment_command`，使 iOS `Action::SegmentBackspace`（`session.segmentBackspace()`）在九键连滑期间优先命中 `pop_last_glide_stroke`。
- **iOS 键盘扩展起滑预热、55 ms 预览节奏与跨笔回溯安全退格（[GlideLivePreviewAndUndo.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/GlideLivePreviewAndUndo.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - `glideGesture.onBegan` 在空组字起滑瞬间即调用 `syncSurroundingContext()`，一方面保证实时预览与抬手提交共享一致语境（消除抬手候选跳变），另一方面利用拖动期 150–400 ms 窗口提前触发后台 ONNX 上文 KV-Cache 预热；
  - 借助 `MSGL` v3 将九键实时预览 p50/p95 压至 ~4–8 ms，将 `GlideLivePreviewPolicy.nineKeyMinimumInterval` 由 `80 ms` 调优至与 26 键同档的 `55 ms`（忙时门槛 `25 ms`、退让至 `85 ms`）；
  - 新增纯值类型 `NineKeyGlideUndoRecord`（按 `digitsBefore + "'"` 边界或末段 `'` 计算兜底位数，彻底摆脱对 `hasPrefix(digitsBefore)` 的依赖，跨笔回溯改写前序数字后仍有效），轻点 ⌫ 优先单次调用 `session.segmentBackspace()` 并在剩余笔段非空时自动刷新退格记录，支持连续单按 ⌫ 逐笔无损撤完。

## Alternatives considered

- **直接在单笔语境消歧中叠加裸 `log P_LM(w | ctx)` 而不扣除无条件先验**：实测因为 `rank_joint_nine_key_candidates` 已含静态词典先验，叠加裸条件概率会双重计入 4.3 MB 小模型的有偏字先验，导致「网上买了一台 + 二手/的时候」「下午买了新鲜的 + 草莓/奥迪」「去银行办张 + 招商/线上」「请大家稍微 + 稍等/山东」「你怎么最近 + 老是/老师」仍停留在静态高频词，`context/24` 停在 `66.7%`；改用下界钳位 `-6.2` 的贝叶斯 PMI 后升至 `83.3%`（Top3 `95.8%`）。
- **将 `PMI_UNCOND_BETA` 设为 `0.80` 且不设下界钳位**：因为词典先验系数为 `0.45`，`0.80 × 1.50 = 1.20` 会过度扣除无条件先验，把极低频词（`小强/香料/唤醒/餐费`）抬到常用词之前；收紧至 `β = 0.42` + 下界 `-6.2` 后兼顾高频消歧与零生僻词反超。
- **不在 `MSGL` 新增 v3 九键索引，继续优化 26 键 676 字母桶遍历**：九键每键含 3–4 字母导致跨桶数膨胀 9–16×、且同折叠轨迹词条分散在不同字母桶重复触发几何 DP 与音节切分；v3 仅在 `msime-glide.bin` 增加约 2.8 MB（总计 14.50 MB）即可把九键路径扫描变为 8×8 零拷贝直达，同时完全向后兼容旧版 v1/v2 文件。
- **在引擎内强制把真实宿主的 `sentence_association.neural_keyboard` 翻为 `true`**：会违背 `host-api` 既有契约（键盘模型只加载一次并挂载于 `input-runtime`，引擎内保持关闭以防双份 4.5 MB 内存占用）；经 `Session::set_sentence_scorer` 向 `NineKeySession` 共享 `Arc<dyn SentenceScorer>` 既满足现有测试契约又零额外内存开销。

## Consequences

- **收益（出货词库 + `MSGL` v3 + `sentence-model.safetensors`，Release 离线五维基准 [ninekey_glide_eval.rs](../../../../crates/engine/examples/ninekey_glide_eval.rs) Before → After）**：
  - `daily/center`（48 词）：Top1 `70.8% → 72.9%`、Top3 `95.8% → 97.9%`、Top10 `100.0%`，commit p50 `14.78 → 10.44 ms`（-29%）、p95 `46.45 → 35.01 ms`（-25%），preview p95 `11.99 → 8.32 ms`（-31%）。
  - `daily/offset`（48 词，冷启动 `(+0.18, +0.18)` 偏心）：Top1 `68.8% → 72.9%`、Top3 `93.8% → 97.9%`、Top10 `95.8% → 100.0%`（冷启动首笔即与完美中心档完全持平），commit p50 `16.10 → 9.60 ms`（-40%）。
  - `daily/cut`（48 词，24% 切角）：Top1 `58.3% → 70.8%`（+12.5%）、Top3 `87.5% → 95.8%`、Top10 `93.8% → 100.0%`（`米饭/快递` 由 MISS 跃至 #1），commit p50 `11.36 → 7.53 ms`（-34%）、p95 `36.92 → 17.17 ms`（-53%）。
  - `daily/cut_offset`（48 词，切角+偏心复合）：Top1 `39.6% → 60.4%`（+20.8%）、Top3 `72.9% → 93.8%`（+20.9%）、Top10 `87.5% → 97.9%`，commit p50 `11.40 → 5.15 ms`（-55%）、p95 `31.73 → 15.99 ms`（-50%）。
  - `long/center`（20 组 3–4 字长词）：Top1 `80.0%`、Top3 `90.0%`、Top10 `100.0%`，commit p50 `53.16 → 32.29 ms`（-39%）、p95 `75.84 → 46.13 ms`（-39%），preview p50 `13.88 → 9.32 ms`（-33%）。
  - `long/cut`（20 组 3–4 字切角）：Top1 `60.0% → 55.0%`、Top3 `70.0% → 75.0%`（+5.0%）、Top10 `85.0%`（`视频通话` MISS → #1），commit p50 `37.62 → 20.22 ms`（-46%）、p95 `55.03 → 40.07 ms`（-27%）。
  - `context/24`（24 组前文高歧义同路径成对消歧）：Top1 `54.2% (13/24) → 83.3% (20/24)`（+29.1%）、Top3 `91.7% → 95.8% (23/24)`，commit p50 `18.34 → 14.85 ms`。
  - `multi-stroke/16`（16 组 2–5 笔连滑跨笔合词与整句）：Top1 `43.8% (7/16) → 75.0% (12/16)`（+31.2%）、Top3 `56.2% (9/16) → 93.8% (15/16)`（+37.6%），末笔 p50 `12.72 → 10.71 ms`、p95 `22.55 → 17.08 ms`。
  - `fuzzy/10`（10 组模糊音九键滑行）：Top1 `20.0% → 70.0%`（+50.0%）、Top3 `20.0% → 90.0%`（+70.0%）、Top10 `20.0% → 100.0%`（+80.0%）。
- **iOS 真机同款 ONNX 模型实测（[ninekey_glide_onnx_eval.rs](../../../../crates/onnx-rerank/examples/ninekey_glide_onnx_eval.rs)，含起滑上文预热 `prime_context` + `pop_last_glide_stroke` 逐笔退格校验）**：
  - `target/ios/rerank-model`（8×448）：`daily/center` Top1 `72.9%` / Top3 `97.9%` / preview p50 `4.76 ms`；`context/24 primed` Top1 **`91.7% (22/24)`**（较升级前 `54.2%` 提升 +37.5%）/ Top3 **`100.0% (24/24)`** / commit p50 `15.45 ms` / preview p50 `8.59 ms`；`multi-stroke/16` Top1 `75.0% (12/16)` / Top3 **`100.0% (16/16)`** / `pop-undo 16/16`。
  - `target/ios/rerank-model-small`（6×256）：`daily/center` Top1 `72.9%` / Top3 `97.9%` / preview p50 `4.65 ms`；`context/24 primed` Top1 **`91.7% (22/24)`** / Top3 **`100.0% (24/24)`** / commit p50 `12.32 ms` / preview p50 `6.80 ms`；`multi-stroke/16` Top1 **`81.2% (13/16)`** / Top3 **`100.0% (16/16)`** / 末笔 p50 `9.67 ms` / `pop-undo 16/16`。
- **代价与后续边界**：
  - `msime-glide.bin`（v3）体积较 v2 增加约 2.8 MB（总 14.50 MB），构建时需运行最新 `msime-dict-build mobile-cleanse`（或 `build_glide_bin`）以生成 v3 索引；旧版 v1/v2 文件仍可无损加载并自动走 676 字母桶路径；`platforms/ios/project.yml` 已直接打包 `target/ios/glide-lexicon/` 目录。
  - 按需求本轮原生宿主适配仅覆盖 iOS；`long/cut` 在极端 24% 切角下仍有 1 个 Top1 折损（`12/20 → 11/20`，`身体健康`/`谢谢大家` 升至 #2 而 Top3 反增至 `15/20`），若需进一步突破极端切角与真机离线采样对齐，下一阶段可基于 iOS 轨迹日志训练端侧轻量 CTC 空间编码器。
- **验证**：由 `cargo test -p msime-engine --lib nine_key::glide`（45 项全通）、`cargo test -p msime-engine --lib nine_key_index`、`cargo test -p msime-input-runtime --lib`（481 项全通）、`cargo test -p msime-host-api --lib glide`（9 项全通）、`cargo test -p msime-onnx-rerank --features runtime`（12 项 golden + 5 项单测全通，含空上文零驱逐与共享缓存隔离）、`verify_resources target/ios/EngineResources`、`platforms/ios/build-native.sh simulator`、iOS 模拟器 `xcodebuild` `MSIMEKeyboardTests`（`GlideTypingTests` 34 项 + 九键滑行/预览/退格与真桥接 7 项共 41 项全通）、`pnpm run verify-notes` 以及 `ninekey_glide_eval` / `ninekey_glide_onnx_eval` Release 基准共同验证。
- **第五阶精度与延迟精修（2026-12-03）**：
  - **无损分支定界剪枝与短词快束宽（[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)、[glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：将 `score_nine_key_v3_index` 当前上界 `path_cutoff + bonus_margin` 传入 `score_collapsed_path_dual` 与 `ShapeContext::score_keys`，在重采样与带状 DTW 之前按 `min_possible >= max_cost` 数学无损早退；同时在 `MSGL` v3 就绪时将非长轨迹（`arc_length <= 11.0`）兜底束宽由 `84/5/32` 收紧至 `64/4/24`（`> 11.0` 仍保持 `144/6/40` 保住词表外 4 字词）。
  - **长滑短模板护栏与冷启动精确共模平移（[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)、[glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：在 `collapsed_arc_mismatch_penalty` 中新增 2 音节长滑短模板护栏（`ratio > 1.15 && excess_stroke > 1.30`），并在 `score_collapsed_path_dual` 中禁止模板短于 `arc_length * 0.90` 的短词借形状融合抵消 DP 跳段罚分，精准遏制 `漂亮/相差/王朝/观众` 劫持 3–4 字切角长词；`NineKeyDecoder::new` 冷启动共模平移由 `0.85 / ±0.20` 提升为精确保守下界 `1.0 / ±0.24`（居中轨迹仍为 `0`）。
  - **多笔单段 2 音节分级加分、单笔神经池读音多样性与模糊音罚分调优（[glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs)、[glide_lm.rs](../../../../crates/engine/src/nine_key/glide_lm.rs)）**：`decode_multi_stroke_lattice` 中 `span_len == 1` 的 2 音节 `phrase_bonus` 按折叠键长分级（`<= 3 → 0.40`、`4 → 0.52`、`>= 5 → 0.85`），消除单笔 4 键重键词（`一般`）压过 4 字母单音节动词（`找`）；`select_neural_pool` 单笔带前文时首轮按 `canonical_pinyin` 每读音限 2 槽避免同音字截断竞争读音；`FUZZY_GLIDE_PENALTY` 调优为 `0.14`。
  - **实测对比（Release `ninekey_glide_eval` 与 `rerank-model-small` ONNX）**：
    - `daily/center` commit p50 `10.44 → 6.48 ms`（-38%）、p95 `31.98 → 26.81 ms`、preview p50 `4.02 → 3.05 ms`（-24%）；`daily/cut_offset` Top1 `60.4% → 66.7%`（+6.3%）、p95 `14.65 → 12.08 ms`；
    - `long/cut` Top1 `55.0% → 60.0%`（+5.0%，`身体健康` 与 `快递单号` 均跃至 #1）、Top3 `75.0% → 80.0%`、Top10 `85.0% → 90.0%`；`long/center` 保持 Top1 `80.0%` / Top10 `100.0%`；
    - `multi-stroke/16`（引擎内置模型）Top1 `75.0% → 81.2%`（+6.2%，`找我们老师` 跃至 #1），末笔 p50 `11.26 → 8.65 ms`（-23%）、p95 `17.07 → 13.42 ms`；
    - iOS ONNX `rerank-model-small`：`daily/center` commit p50 `10.38 → 6.55 ms`（-37%）、`context/24 primed` 保持 Top1 `91.7%` / Top3 `100.0%` 且 commit p50 `10.56 → 7.29 ms`（-31%）、`multi-stroke/16` 保持 Top1 `81.2%` / Top3 `100.0%` / `pop-undo 16/16` 且末笔 p50 `7.53 → 6.20 ms` / p95 `15.77 → 11.32 ms`（-28%）。
- **真机 `nine-key-glide-traces.jsonl_4` 第 4 部分前文消歧修复（2026-12-03）**：
  - **禁止滑行选词写入点击态 `remember_recent` 硬置顶（[nine_key.rs](../../../../crates/engine/src/nine_key.rs)）**：在 `remember_recent` 条件增加 `self.active_glide_stroke.is_none()`，避免滑行次位选出跨数字串词（如 `保底`/`二手`）时污染 `nine-key:<digits>:` 固定位而在后续换前文后仍强制置顶。
  - **有前文时跳过滑行 `apply_fixed_positions` 覆写并衰减无条件个人词频（[glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：`push_glide_digits_fast` / `push_glide_lattice_fast` 仅在空前文时应用 `apply_fixed_positions`，同时 `build_joint_candidates_for_batch` 在有前文时将 `cal.word_bonus` 温和衰减至 `0.30×`（上限 `0.45`），防止前序高频点击/滑行积累的个人词频压过 ONNX PMI 语境消歧。
- **第六阶单字防双字劫持与滑行后补按自动分音节（2026-12-04）**：
  - **九键滑行后点按数字键自动分音节与一步退格（[nine_key.rs](../../../../crates/engine/src/nine_key.rs)）**：在九键拼音滑行态末尾紧接点按数字键时（如滑 `58` `ju` 再按 `3` `e`），自动在 `caret` 处插入音节切分点 `auto_glide_split`（产出 `58'3` `ju'e` 而非并成 `583` `jue`），并在单次 `Command::Backspace` 删除该补按数字时一并移除自动切分点恢复 `58`。
  - **消除同数字串读音白嫖单字 `geom_cost` 与重复计步偏差（[glide.rs](../../../../crates/engine/src/nine_key/glide.rs)、[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）**：`ScoredNineKeyHypothesis.top_full_keys` 为每条全拼读音保留自身独立 `reading_geom_cost`（防止 `5824 据此`、`94264 小米`、`7484 气体` 在 `by_digits` 合并时白嫖同数字串单音节 `快/想/水` 的几何代价）；移除 `score_collapsed_path_dp` 对整词通道重复叠加的 `keys.len() * LEX_KEY_STEP_COST`，统一 `SYLLABLE_COST = LEX_SYLLABLE_COST = 0.32`。
  - **拓扑跨度自适应 `phrase_bonus`、中键 `5` 共线无停顿直掠护栏与首屏多字词多样性席位（[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)、[glide_lattice.rs](../../../../crates/engine/src/nine_key/glide_lattice.rs)）**：4–6 键单字（20 万–300 万词频）与常用双字词处于同一词频量级，因此仅当多音节候选真实超出全部等长/更长单音节覆盖（`exceeds_single_span`）时给予完整 `phrase_bonus`（`1.22/1.44/1.60`），与单音节共享折叠跨度时收敛至 `0.10–0.27` 并移除 `long_single_pen`；对无停留/减速直掠穿过中键 `5` 的共线三元组（`4↔5↔6`、`2↔5↔8`、`3↔5↔7`）施加 `0.68` 直掠罚分（放行右列 `3↔6↔9` 保住 `我的/我们`），杜绝滑 `换/将/装` 幻觉出 `古老/建立/专辑`；4–6 键单字领跑时保住 `#1/#2` 单字并将最优同路径多字词提至 `#3`（如 `你好`），避免被第 3–8 个同音单字挤出首屏。
  - **单笔 PMI 按单字/多字分层对齐与多笔神经池去尾前缀分桶（[glide_lm.rs](../../../../crates/engine/src/nine_key/glide_lm.rs)）**：字符级神经 LM 对双字词求均值时含词内高概率转移 `log P(c2|c1)`，将单笔 PMI 拆分为单字基准 `best_eff_single` 与多字词基准 `best_eff_multi` 分层对比，消除带前文时双字词对单字的系统性偏置；多笔 `select_neural_pool` 改为按 `n_chars.saturating_sub(2).max(2)` 前缀分桶，确保「我想吃草莓」不被「我想爱/比」截断在 12 槽之外。
  - **实测对比（新增第 6 维 `SINGLE_CHAR_CASES` 48 单字基准 + ONNX 复验）**：
    - 48 组 2–6 键日常单字防双字劫持率（`SingleTop1`）：`single/center` `64.6% → 95.8%`（46/48，CharTop5 `97.9%`）、`single/offset` `62.5% → 95.8%`、`single/cut` `64.6% → 91.7%`（44/48，CharTop5 `97.9%`）、`single/cut_offset` `66.7% → 89.6%`（43/48，CharTop5 `97.9%`）；
    - `long/cut` Top1 `60.0% → 70.0%`（+10.0%），`daily/center` 与 `daily/offset` Top3 保持 `97.9%` / Top10 `100.0%`，`context/24` 保持 Top1 `83.3%` / Top3 `95.8%`，`multi-stroke/16` 保持 Top1 `81.2%`；
    - iOS ONNX `rerank-model-small`：`context/24 primed` Top1 `91.7%` / Top3 `100.0%`，`multi-stroke/16` Top1 进一步升至 **`87.5%`（14/16）** / Top3 **`100.0%（16/16）`** / `pop-undo 16/16`，预览 p50 `2.83 ms`。
