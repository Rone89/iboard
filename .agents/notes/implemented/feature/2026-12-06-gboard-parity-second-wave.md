# Agent Note: 对标 Gboard 第二轮离线体验升级（盲打容错、开放域联想交互与端侧精简）

Status: implemented

## Problem

在完成第一轮深度优化（见 [2026-12-05-ime-gboard-deep-optimization.md](2026-12-05-ime-gboard-deep-optimization.md) 与 [2026-12-06-ios-deep-pruning-and-shared-host-framework.md](../simplification/2026-12-06-ios-deep-pruning-and-shared-host-framework.md)）后，纯离线、隐私优先的 iOS 端侧（全拼 26 键、全拼 9 键、英文 26 键）对照 Gboard 仍有三组明显体感缺口：

1. **核心盲打与容错**：26 键动态热区仅依赖前端静态音节/二三元表、尚未接入引擎基于真实候选与联想词的概率分布，且热区误改撤回惩罚在键盘扩展重启后丢失；九键点按容错在已锁定前缀 `self.locked` 非空时完全失效且不支持触屏临键倒序/连击去抖；点按与滑行偏心校准只分竖屏/横屏，左右单手切换会互相冲刷统计，且九键数字 `2..9` 尚未纳入点按偏心学习；26 键全拼跨音节边界倒序（如 `nhiao → 你好`、`wmoen → 我们`）与英文底排字母误触空格（如 `thanknyou → thank you`）缺少专门挽救路径。
2. **智能联想与顺手交互**：ONNX 生成式续写第一阶段受限于硬编码的 94 个口语首字，长句开放域场景（如「今晚我们去吃」→「火锅」、「今天天气真」→「冷/热」）召回不足；上下文 Emoji 仅做原串精确后缀匹配，无法命中句末带标点或语气助词的口语表达（如「今晚去吃火锅了！」）；快捷粘贴仅显示前 6 字截断摘要，无法一键提取短信验证码、URL、邮箱或手机号；空格光标仅支持一维水平移动且缺少原生文本编辑面板；已上屏文本回点或选中汉字后缺少就地同音/纠错重选能力。
3. **长期手感与端侧精简**：个人学习二元/三元表仅在满表（20 万条）时做统一减半，数月前的历史高频旧词可能长期压过近期新词；iOS 键盘扩展已经统一运行 6x256 ONNX 模型承担逐键重排、束搜索打分、26/九键滑行 PMI 与开放域续写，但资源校验清单仍强制要求打包旧版纯 Rust 句子模型 `sentence-model.safetensors`（约 4.3 MB）。

## Decision

在**纯离线、零云端、零通讯录导入、零默认偏好值变更、零新增 C ABI 符号**约束下，将改造拆分为六个可独立验证的切片落地：

### 1. 盲打与输入容错（引擎层）
- **九键点按词格尾段与触屏结构容错**（`crates/engine/src/nine_key/tap_touch.rs`、`crates/engine/src/nine_key.rs`）：
  - 在 `NineKey` 会话中记录 `has_tap_touch` 标志，严格限定结构容错仅在存在真实触屏落点时生效，纯硬件/测试数字输入不受影响。
  - 放开 `self.locked` 非空后的未锁尾段容错（结合整句与锁前缀词网格），支持 Top-2 外缘擦碰替换、邻位数字倒序（如 `64462 → 你好`）与连击去抖（如 `644426 → 你好`），并引入 `PersonalNgramStore` 上下文打破平分，同时严格保留 56% 按键核心区保护。
- **26 键跨音节边界倒序**（`crates/engine/src/quanpin/cross_syllable.rs`）：仅当原始按键串无未纠错精确整词命中时，探测跨音节首尾字母交换（如 `nhiao`/`wmoen`/`shemne`/`xeixie`/`jnitian`），避免正常词频路径受损。
- **英文底排误触空格容错**（`crates/engine/src/dictionary/english/correction.rs`）：在英文纠错 DP 中增加底排 `b/n/v/c/m` 替换为空格的转移（配合向下偏心落点折扣），挽救 `thanknyou → thank you`、`goodbmorning → good morning`、`seevyou → see you`，同时对真实完整英文词（如 `subnet`）不触发误拆。

### 2. 动态热区概率融合、撤回持久化与四握姿偏心校准（引擎 + iOS）
- **引擎真实下一键概率**（`crates/engine/src/next_key.rs`、`crates/engine/src/host/session.rs`、`crates/input-runtime/src/runtime.rs`、`crates/input-runtime/src/transform.rs`、`crates/input-runtime/src/types.rs`）：零额外磁盘 I/O、零新增 C ABI 符号，基于重排后的候选读音实时计算量化 `[u8; 26]` 下一键权重（同时覆盖组字延续与上屏联想起音），经既有快照 JSON 的向后兼容可选字段 `next_key_weights` 传给宿主：
  - **26 键全拼**：消费 `candidate_codes` 输出 `a..=z` 权重；
  - **九键全拼（2–9）**：九键组字时 `candidate.pinyin` 仅保留已覆盖数字串，因此在 `EngineSnapshot` 内以零拷贝方式同步携带 `nine_key_candidate_canonical_pinyins`（非九键组字态保持空向量，跟随重排/置顶/插件变换同步），经 `nine_key_next_key_weights` 将严格延伸已输入数字串的候选下一数字键（及上屏联想态 `candidate_codes` 首字起音键）聚合到 8 桶并均匀展开到 `[u8; 26]` 既有槽位。
  - **iOS 端适配**（`DynamicKeyHitbox.swift`、`KeyGapRouting.swift`、`KeyboardViewController+TouchAndCursor.swift`、`KeyboardViewController+CandidateStrip.swift`、`KeyboardViewController.swift`）：`DynamicKeyHitboxPredictor.nineKeyWeights` 从全拼合法音节表预编译九键数字前缀表并支持分词符 `'` 重置，按 `0.72 * engine + 0.28 * fallback`（联想态 `0.65 * engine`）融合；针对九键 `~80×49 pt` 宽扁键，`DynamicKeyHitboxResolver.resolveDirectHit(..., normalizeAspect: true)` 采用归一化格距 `(dx/w, dy/h)` 与保守 `0.12` 边界平移上限（保持 56%×56% 核心区绝不改判），`KeyGapRouting.nearest` 按 `min(width, height)` 缩放键缝减免以防垂直行缝过抢；同时覆盖标准九键与 `IOSNativeNineKeyView`（数字模式自动关闭）。
- **误改撤回持久化**（`platforms/ios/KeyboardExtension/Sources/input/DynamicKeyHitbox.swift`）：`DynamicHitboxRevertTracker` 将键对惩罚持久化到 App Group `UserDefaults`（`keyboard.hitbox.revertPenaltiesV1`），扩展重启加载时施加 `0.85` 温和衰减，防止单次历史误撤回永久锁死键对；九键 `2..9` 键编码为 `102...109` 独立命名空间，与 26 键 `0..<26` 互不污染。
- **四握姿独立偏心分桶 + 九键点按覆盖**（`crates/engine/src/pinyin/glide.rs`、`calibration.rs`、`nine_key/glide_adapt.rs`、`crates/host-api/src/ffi/input.rs`、`platforms/ios/SharedUI/preferences/KeyboardLayoutPreference.swift`、`GlideTyping.swift`）：引入 `GlidePosture` / `KeyboardPosture`（`portrait` / `landscape` / `one_handed_left` / `one_handed_right`），旧版双桶 JSON 序列化与线协议全量向后兼容；iOS `TouchOffsetTrainer` 扩展支持九键数字键 `2..9` 并同时覆及标准九键与 `IOSNativeNineKeyView`。

### 3. 开放域 ONNX 续写与上下文 Emoji 滑动窗口
- **全词表高频首字开放域续写**（`crates/onnx-rerank/src/generative_nwp.rs`、`scorer.rs`、`shared.rs`、`crates/engine/src/ordering.rs`、`dictionary/hanzi.rs`、`dictionary/pinyin.rs`、`session/prediction.rs`）：
  - `OnnxScorer` 启动加载时按 `vocab.json` 频次序一次性缓存前 600 个常用汉字（与既有 94 口语首字取并集），第一阶段走零层 Transformer 单字打分（不新增前缀节点，`< 0.6 ms`）。
  - 第二阶段对 Top-6 首字同时合并「静态口语短语 + `PinyinDatabase::query_short_words_starting_with` 经 `tbl_2_*`/`tbl_3_*` 索引区间查出的高频 2–3 字真实词」（复用 `hanzi::single_hanzi_pinyin_with_connection` 进程缓存，零全表扫描），一次性共享 ≤ 6 节点批打分，并按 `PHRASE_TOTAL_FLOOR`（`-6.2`）严格过滤低相关词。
- **上下文 Emoji 滑动窗口**（`crates/engine/src/local/emoji_suggest.rs`）：按「原始精确后缀 → 去标点后缀 → 去句末语气助词后缀 → 末尾 6 字滑动窗口（仅多字词防单字误触）」四级回落，覆盖「今晚去吃火锅了！」「今天过生日呀~」「去买杯奶茶喝」等口语句尾。

### 4. iOS 顺手交互三件套（新增独立模块，最小化宿主控制器接线）
- **快捷粘贴智能提取**（`QuickPasteSmartExtractor.swift`、`QuickPasteToolbar.swift`）：离线按「验证码/取件码 > URL > 邮箱 > 手机号」优先级提取高价值片段并展示专用图标与标签，轻点粘贴提取值、长按胶囊可改为粘贴完整原文；零额外 `UIPasteboard` XPC 读取。
- **2D 光标控制与原生文本编辑面板**（`TextCursorEditingPolicy.swift`、`KeyboardTextEditPanelView.swift`）：空格轨道板在文档光标态接入带 `28pt` 防抖门限的 `SpaceCursorVerticalStepper`（组字编辑态锁定水平防误跳）；在「更多工具」新增原生「文本编辑」面板（十字方向键支持长按连发、行首/行尾、退格、粘贴、撤销删除与完成），遵循当前 `KeyboardTheme`。
- **已上屏词回点重选**（`ReconversionPolicy.swift`）：英文模式在 `selectionDidChange` 回点单词末尾时自动刷新纠错/补全建议；中文模式框选 1–4 字纯汉字时，离线经 CoreFoundation 拼音转写 + 引擎只读 `previewGlideAsync`（复用合成 26 键几何直通全拼词典与上下文重排，零新 C ABI 符号）提供等长同音候选，点击直接调用 `insertText` 替换选区。

### 5. 个人学习时间半衰期衰减
- 在 `crates/engine/src/user_dictionary/journal.rs` 新增轻量伴生表 `personal_ngram_recency(scope, key_hash, updated_at) WITHOUT ROWID`（以既有 FNV-1a 64 位哈希为键），不改动 `personal_bigram` / `personal_trigram` 原有列结构与 `PRAGMA user_version`，保证所有位置插入测试、`habits.rs` 导入导出及旧版客户端 100% 兼容。
- 在 `crates/engine/src/user_dictionary/ngram_store.rs` 加载模型与 `next_words` 查询时，按 **45 天半衰期** 折算有效计数（`updated_at == 0` 的历史/夹具行按原值保留）；满表减半时顺带清理超过 365 天的过期时间戳。

### 6. iOS 单神经模型归一与 ONNX 延迟评估
- 在 `crates/client-core/src/resources.rs` 中将 `ON_DEMAND_SENTENCE_MODEL_ARTIFACTS = ["sentence-model.safetensors"]` 仅纳入 `on_demand_artifacts("ios")`：iOS 资源目录存在该文件时仍严格校验哈希，整体缺席时按子集放行，允许真机瘦包安全裁去 4.3 MB 冗余模型而统一运行 `rerank-model-small/`（6x256 ONNX，`2` 线程、`memory_arena = false`，实测 `phys_footprint` 仅 ~11 MiB）。

## Alternatives considered

1. **向 `personal_bigram` / `personal_trigram` 原表直接追加 `updated_at` 列**：
   - 最强理由：查询单表即可读出时间戳，无需伴生表查找。
   - 放弃原因：仓库内多处既有回归与集成测试使用无列名的 `INSERT INTO personal_bigram VALUES(...)`，且 `habits.rs` 本地备份格式与旧版日志按原列数对齐；伴生表 `personal_ngram_recency` 每条仅约 20 字节且同事务写入，零破坏达成同等效果。
2. **新增独立 C ABI 接口实现中文选中词同音反查**：
   - 最强理由：可以直接从 Rust `msime-pinyin.db` 返回多音字全部读音的候选并集。
   - 放弃原因：iOS `MSIMEHostAPI.framework` 通过 `exported_symbols.txt` 与 `HostAPIAnchor.c` 精确锁死 144 个导出符号，新增 C ABI 会扩大维护面；离线 `CFStringTransform` + 只读 `previewGlideAsync(readings:)` 已能覆及全拼 26 键与 9 键并带上下文重排，性价比明显更高。
3. **开放域 ONNX 续写第二阶段采用纯神经两步 Beam（不经过词典）**：
   - 最强理由：无需任何词库查询，可生成词典外新词。
   - 放弃原因：无词典约束的 2 字神经生成容易吐出跨词碎片（如「的是」「了不」），污染联想条；借助已打开的 `PinyinDatabase` B-tree 索引区间只查 `tbl_2_*`/`tbl_3_*` 真实词再由 ONNX 按总分门槛过滤，既零全表扫描又杜绝生造碎片。
4. **九键动态热区直接覆写 `candidate_codes` 为 `canonical_pinyin` 并沿用 26 键像素宽度距离公式**：
   - 最强理由：无需在 `EngineSnapshot` 新增 `nine_key_candidate_canonical_pinyins` 内部字段，也无需在 `DynamicKeyHitboxResolver` 引入宽高比归一化分支。
   - 放弃原因：`CandidateRow.code` 及运行时多处逻辑（去重、插件触发、多语回退）直接消费 `candidate_codes`，在九键下改写其语义存在兼容性风险；同时九键实机键帽为 `80×49 pt` 宽扁几何，沿用按 `width = 80 pt` 缩放的欧氏距离会让垂直方向边界偏移达 `12.8 pt`（超过键高 25%），容易造成上下行误抢。改为内部独立 `nine_key_candidate_canonical_pinyins`（非九键空向量）加归一化格距 `normalizeAspect: true` + `0.12` 保守上限后，26 键路径逐字节不变，九键横纵手感均衡。

## Consequences

- **收益**：
  - 盲打容错覆盖九键锁前缀尾段与触屏倒序/连击、26 键跨音节倒序、英文底排空格误触与四握姿独立偏心，动态热区升级为真实引擎概率驱动且跨会话保留误改记忆。
  - ONNX 续写突破 94 词静态表限制进入开放域，上下文 Emoji 支持带语气词/标点的口语滑窗匹配，iOS 补齐智能验证码/URL 提取、2D 空格光标/文本编辑面板与回点同音重选。
  - 个人学习在 180 天尺度上自动让位于近期高频词，同时 iOS 可安全移除 4.3 MB 冗余 `sentence-model.safetensors`。
- **代价与约束**：
  - `personal_ngram_recency` 伴生表会给每次个人习惯刷盘增加一次同事务轻量 upsert，并占用少量额外 SQLite 空间（满表衰减时自动清理 365 天以上陈旧时间戳）。
  - iOS 中文回点重选依赖 `CFStringTransform` 对多音字给出的主读音，极端多音字场景可能只展开最常见读音对应的同音词；后续如确有需求可再按需扩展多音读音列表。
  - 全量既有用户默认偏好值保持不动，未触发任何静默手感变化。

## Verification

- **Rust 引擎与运行时单元测试**：
  - 切片 1：`cargo test -p msime-engine --lib tap_touch`（7/7）、`cross_syllable`（2/2）、`dictionary::english`（51/51）、`quanpin`（290/290）、`--test golden`（4/4 真实语料测试通过；6 条脚本场景差异为 `fork/iboard` 既有基线差异）。
  - 切片 2：`msime-engine` `next_key`（7/7，含九键组字与联想权重展开单测）、`host::session::annotation_move_tests`（2/2）、`posture_tests`（1/1）；`msime-input-runtime --lib`（482/482，含 `nine_key_next_key_weights_cover_composing_prediction_and_guards`）；`msime-host-api --lib glide`（9/9）。
  - 切片 3：`msime-engine` `emoji_suggest`（4/4）、`prediction`（27/27）；`msime-onnx-rerank --features runtime`（5 项单测 + 14 项含真实 ORT 模型的黄金集成测试全过）。
  - 切片 5：`msime-engine` `user_dictionary`（219/219，含 35/35 `ngram_store` 含半衰期单测）、`lattice::personal`（5/5）。
  - 切片 6：`msime-client-core --lib resources`（35/35，含 iOS `sentence-model.safetensors` 按需缺席与篡改拒绝单测）、`msime-host-api --lib the_platform_shipping_rule`（1/1）。
- **本地 6x256 ONNX 实测基准**（`target/ios/rerank-model-small`，2 线程，`--release`）：
  - `calibrate` 重负载单页中位耗时：**1.33 ms**（1.24–1.55 ms）。
  - `glide26_onnx_eval`：`daily/center` Top-1 46/48（95.8%）、Top-3 48/48（100.0%）；`context/24 primed` Top-1 23/24（95.8%）；`multi-stroke/16` Top-1 16/16（100.0%）。
  - `ninekey_glide_onnx_eval`：`daily/center` Top-1 34/48（70.8%）、Top-3 47/48（97.9%）；`context/24 primed` Top-1 22/24（91.7%）；`multi-stroke/16` Top-1 14/16（87.5%）、Top-3 16/16（100.0%）、`last-stroke p50=5.87 ms / p95=7.86 ms`。
- **iOS 模拟器构建与单元测试**（`iPhone 18 Pro Max`）：重编 `aarch64-apple-ios-sim` `libmsime_host_api.a` 并执行 `MSIMEKeyboardTests`（`DynamicKeyHitboxAndEnglishUndoTests` 17/17 + `KeyGapRoutingTests` 20/20 = 37/37 全部通过，覆盖九键宽扁 `80×49 pt` 宽高比归一化热区、键缝短边缩放与 `102..109` 撤回隔离，以及既有 `SmartPasteCursorReconversionTests` 与关联回归套件）。
