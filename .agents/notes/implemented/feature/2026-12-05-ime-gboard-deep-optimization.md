# Agent Note: 对标 Gboard 的整套输入体验深度优化（动态热区、英文触点与 NWP、ONNX 生成式中文联想、滑行流式自适应与分层内存防护）

Status: implemented

## Problem

在完成 [26 键与九键滑行引擎对标并超越 Gboard 的系统升级](./2026-12-05-glide-gboard-surpass-engine-upgrade.md) 后，对 Gboard iOS 实包（`Gboard_2.3.19.ipa`）与水杉输入法进行整套输入法维度的系统对比，识别出滑行之外仍然影响日常打字准确率、速度与稳定性的六项关键短板：

1. **26 键点按缺少语言模型驱动的动态按键热区（Dynamic Key Hitbox）**：相邻按键交界处的轻微擦边只能靠纯静态距离路由（`KeyGapRouting`），未结合当前拼音/英文前缀的下一字母概率温和调整外圈边界，也缺少 Gboard `DynamicKeySizeRevertEvent` 式的误改撤回降权闭环。
2. **英文自动纠错缺少一键退格还原，且纠错/补全未利用键内触点坐标与前序上下文**：
   - `BackspaceSwipeDelete` 已具备整段左滑删词的「撤销删除」胶囊，但英文空格/标点自动纠错后若用户发现改错，退格只能逐字母删改并容易在同一词上再次被纠错；
   - `msime_client_english_completions_request` 仅接收纯文本前缀，无法用键内触点偏向区分等距邻键（如 `fir` 偏向 `o`→`for` 还是偏向 `u`→`fur`、`wird` 偏向 `o`→`word`），也没有前序二元/三元上下文消歧与空格后下一词预测（NWP）。
3. **中文上屏联想局限于单末词词库查询，缺少基于预热 ONNX KV-Cache 的生成式续写与轻量上下文 Emoji**：
   - `Prediction::show` 仅按最后一个词查 `PinyinDatabase::query_next_words`，当用户上屏多字长句或滑行词时词库续写常为空白，而 `OnnxScorer` 内存里已经预热了 64 字上文 KV-Cache 与 `cache_h`；
   - 日常聊天短语（如「生日快乐」「晚安」「哈哈」「火锅」）上屏后没有轻量级上下文 Emoji 推荐。
4. **滑行拖动实时预览、跨键盘急转弯长词与九键点按外圈擦边仍有优化空间**：
   - 手指在末键微停/微抖时每 55 ms 节拍重复完整解码；
   - 26 键跨键盘发卡急转弯（如 `a→o→s`、`u→a→i`）在 23% 圆角切弯时拐点退缩 1.74–1.85 键，刚好超出常量 `NEAR_DISTANCE = 1.65`；
   - 九键点按 `2–9` 未上报 `KeyTouch`，外圈擦偏邻键（如 `54426` 擦到 `6` 实际想打 `你好`）无法给出高置信整词救援；
   - 26/9 键滑行校准器只学均值偏移 `(dx, dy)`，未统计逐键方差 `(σx², σy²)` 及撤回率，无法区分随手快滑用户与精准慢滑用户自动回调 `LM_SCALE`。
5. **iOS 键盘扩展缺少分级 Jetsam 主动内存释放**：
   - 仅依赖系统 `didReceiveMemoryWarning()` 事后清理，未在键盘收起、高占用空闲上屏或余量吃紧前主动按级别裁剪评分备忘、滑行预览/英文缓存与 ONNX KV-Cache；
   - 真机瘦身安装脚本 `install-18pm.sh` 注释写明裁剪五笔但遗漏排除 `msime-wubi.db`（136 MB），导致真机安装包膨胀至 475 MB。
6. **范围边界**：用户明确要求**不做通讯录人名导入功能**，本轮不触碰 `SystemLexiconStore.swift` 的通讯录读取。

## Decision

按「每个独立切片单独验证提交、不向巨型文件堆逻辑、不改既有默认偏好、每项几何改动以真实基准消融把关」的原则，分六个切片落地全部优化：

### 1. 26 键 LM 驱动动态按键热区 + 英文自动纠错一键退格还原

- **独立动态热区模块（[DynamicKeyHitbox.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/DynamicKeyHitbox.swift)、[KeyGapRouting.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyGapRouting.swift)）**：
  - `DynamicKeyHitboxPredictor` 内置完整 413 个全拼音节状态机、双拼与英文 26×26 二元/三元转移加权，在零磁盘与微秒级延迟下预测下一字母先验；
  - `DynamicKeyHitboxResolver` 强制保护每个按键中央 56% 核心区（`protectedCoreHalfRatio = 0.28`），仅在外圈 22% 擦边带按 Voronoi `2×Δx` 偏移模型温和扩界（硬上限 `maxBoundaryShiftRatio = 0.16`）；
  - `DynamicHitboxRevertTracker` 捕获「动态改道后立刻退格重按原键」事件，自动对该键对降权衰减，防止形成误判循环。
- **英文自动纠错一键退格还原（[EnglishTypingAssistPolicy.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/EnglishTypingAssistPolicy.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 自动纠错上屏后记录 `EnglishAutocorrectUndoRecord`（同文档、紧接退格触发）；用户按一次退格即整词还原回原始按键并把纠错词挂回候选第二槽，同时将该词记入短期抑制集合避免再次被同一纠错改写。

### 2. 英文键内触点空间纠错、上下文 Bigram/Trigram 消歧与空格后下一词预测

- **纯 Rust 空间与上下文引擎（[context_lm.rs](../../../../crates/engine/src/dictionary/english/context_lm.rs)、[correction.rs](../../../../crates/engine/src/dictionary/english/correction.rs)、[glosses.rs](../../../../crates/engine/src/host/glosses.rs)）**：
  - 新增 `english_touch_sub_cost`：以键内归一化偏移 `(dx, dy) ∈ [-0.75, 0.75]` 计算相对目标邻键距离比 `ratio = d_cand / d_nom`，无触点或键心落点严格返回原 `SUBSTITUTE_COST = 8.0`（零回归），偏向目标邻键时最低降至 `0.42×`，偏向反方向最高升至 `1.45×`；
  - 内置 < 20 KB 高频英文对话二元/三元上下文表，提供 `english_context_bonus`（用于等距纠错消歧，如 `go ther -> there`、`use ther -> their`、以及前缀补全置顶如 `thank y -> you`）与 `english_next_words`（空格后英文 NWP，如 `thank -> you -> so -> much`）。
- **向后兼容 FFI 与 iOS 接线（[translation.rs](../../../../crates/host-api/src/ffi/translation.rs)、[EnglishSuggestionPolicy.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/EnglishSuggestionPolicy.swift)、[MetasequoiaInputSessionBridge.swift](../../../../platforms/ios/SharedUI/core/MetasequoiaInputSessionBridge.swift)）**：
  - `msime_client_english_completions_request` 保持 `#[serde(deny_unknown_fields)]`，新增全可选 `#[serde(default)]` 字段 `prev_word`、`prev2_word`、`touches`、`next_word`；
  - iOS 侧通过 `EnglishTouchBuffer` 维护当前英文词逐键归一化触点偏移，词长/光标失配自动失效；空格边界自动拉取下一词预测，点选预测词自动带空格上屏并衔接标点回贴与下一轮预测。

### 3. ONNX 预热 KV-Cache 两阶段生成式中文续写 + 轻量上下文 Emoji 推荐

- **两阶段零额外模型内存生成式续写（[generative_nwp.rs](../../../../crates/onnx-rerank/src/generative_nwp.rs)、[ordering.rs](../../../../crates/engine/src/ordering.rs)、[prediction.rs](../../../../crates/engine/src/session/prediction.rs)）**：
  - 利用 `lm_step.ort` 单字候选不新增前缀节点（`prefix.rs::single_character_pages_need_no_new_node`）的特性，第一阶段在已预热 64 字 `cache_h` 上以零层 Transformer 前向评估 ~94 个高频中文续写首字（< 0.4 ms）；
  - 第二阶段仅对得分最高的 6 个首字展开高频口语 2–3 字短语（共享 ≤ 6 个首字节点），与词库续写合并进入 `prediction_order` 公平排序，并严格受 `scores_prediction_pool_within_keystroke_budget()` 预算自测门控；
  - 默认 `CandidateScorer::propose_next_tokens` 返回空表，不改变任何非生成式打分器及旧单测契约。
- **< 15 KB 上下文短语 Emoji 推荐（[emoji_suggest.rs](../../../../crates/engine/src/local/emoji_suggest.rs)、[prediction.rs](../../../../crates/engine/src/session/prediction.rs)、[session/mod.rs](../../../../crates/engine/src/session/mod.rs)）**：
  - 按最长后缀优先匹配中文日常情绪/事件短语（英文按词边界匹配），严格受 `mixed_candidates && expressive.emoji_candidates` 开关门控（不改任何默认值）；
  - 仅追加在联想候选尾部 1–2 槽，绝不挤占个人习惯行或文本续写，点击直接上屏且不写入个人 n-gram 学习。

### 4. 滑行流式预览缓存、26 键急转弯动态可达半径、九键点按外圈软纠错与方差自适应 `LM_SCALE`

- **26/9 键流式预览停顿缓存（[stream_cache.rs](../../../../crates/engine/src/pinyin/glide/stream_cache.rs)、[glide_stream.rs](../../../../crates/engine/src/nine_key/glide_stream.rs)）**：
  - 当实时预览处于同一笔画且末点位移处于微抖阈值内（26 键 ≤ 0.12 键、9 键 ≤ 0.10 键，点数差 ≤ 2）时 O(1) 命中缓存，键盘/模式/上下文变更立即失效。
- **26 键急转弯动态可达半径（[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)）**：
  - 仅在急转弯采样点（`s.turn >= 0.45`）将可达半径放宽为 `NEAR_DISTANCE + 0.45 * s.turn`，直线段维持 `1.65`，零延迟回退且把 `daily/cut23` Top3 从 `97.9%` 提升至 `100.0% (48/48)`。
- **九键点按 `KeyTouch` 外圈邻键软纠错（[tap_touch.rs](../../../../crates/engine/src/nine_key/tap_touch.rs)、[touch/mod.rs](../../../../crates/engine/src/touch/mod.rs)、[TouchPointPolicy.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/TouchPointPolicy.swift)）**：
  - 复用 `msime_client_set_key_geometry` / `msime_client_touch_character`（零新增 FFI），当 `KeyGeometry::is_nine_key_layout()` 为真时将 `2..=9` 映射至代表字母槽；
  - 键心中央 56% 核心区永不干预；仅当外圈擦偏（> 0.28 键宽/高）且主数字串缺少真实词库整词命中（拼句 `Generated` 行不阻挡救援）或邻键词频呈压倒优势（≥ 6×）时温和插入候选第 1 或第 2 槽。
- **逐键 Welford/EWMA 方差与撤回率自适应 `LM_SCALE`（[calibration.rs](../../../../crates/engine/src/pinyin/glide/calibration.rs)、[glide_adapt.rs](../../../../crates/engine/src/nine_key/glide_adapt.rs)、[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）**：
  - 在 26/9 键持久化校准 JSON 中以向后兼容 `#[serde(default)]` 增量记录 `key_variances`、`revert_ewma` 与 `lm_scale`；冷启动前 6 笔恒为 `1.0`（零回归），成熟期在 `[0.82, 1.20]` 内根据空间离散度与撤回率动态平衡语言与几何权重。

### 5. 分层 Jetsam 主动内存释放与真机安装瘦身

- **跨层 `msime_client_trim_memory(session, level)`（[msime_client.h](../../../../crates/host-api/include/msime_client.h)、[ffi/session.rs](../../../../crates/host-api/src/ffi/session.rs)、[runtime.rs](../../../../crates/input-runtime/src/runtime.rs)、[scorer.rs](../../../../crates/onnx-rerank/src/scorer.rs)、[shared.rs](../../../../crates/onnx-rerank/src/shared.rs)）**：
  - Level 1：释放释义连接、英文纠错连接、滑行预览缓存、PMI 无条件缓存、九键英文滑行缓存与 ONNX `ScoreMemo`；
  - Level 2：额外释放 ONNX 64 字 KV-Cache 与空闲词库句柄，且绝不打断正在进行的组字；
  - Level 3：同步释放进程级闲置日文词典、闲置个人上下文模型与插件缓存表。
- **iOS 分层控制器与真机瘦身（[MemoryPressureManager.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/MemoryPressureManager.swift)、[MetasequoiaInputSessionBridge.swift](../../../../platforms/ios/SharedUI/core/MetasequoiaInputSessionBridge.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 优先依据真实余量 `os_proc_available_memory()` 分级（< 36/22/12 MiB 触发 1/2/3 级），`available == 0` 时回退保守绝对占用阈值（38/48/56 MiB），配 5 秒冷却窗防止抖动；
  - 键盘收起触发 Level 1，空闲上屏按冷却主动检测，系统 `didReceiveMemoryWarning` 在保留全部既有日志与组字保护契约的同时触发 Level 2/3；
  - 补齐真机个人瘦身安装脚本 `target/ios/signed-18pm/install-18pm.sh` 对 `msime-wubi.db` 的裁剪（与脚本文档一致，不改动标准发包 `project.yml`），并在 [resources.rs](../../../../crates/client-core/src/resources.rs) 允许 iOS 瘦包按需省略 `msime-wubi.db`，真机 `.app` 从 `475 MB` 实测降至 `339 MB`（`-136 MB`）。

### 6. 真机实测反馈三项补强（26 键长词一次滑出、九键空格移光标动效、中文联想空格行为统一）

- **26 键 3–4 字长词分层全拼桶 + 双段组合召回 + 低权整词保护（[binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs)、[lexicon.rs](../../../../crates/engine/src/pinyin/glide/lexicon.rs)、[compositional.rs](../../../../crates/engine/src/pinyin/glide/compositional.rs)、[glide.rs](../../../../crates/engine/src/pinyin/glide.rs)、[session/glide.rs](../../../../crates/engine/src/session/glide.rs)）**：
  - 根因：`msime-glide.bin` 原 3/4 字上限（6 万 / 4.5 万）截掉了「谷歌邮箱」（原权 100）、「快递单号」（1969）、「早上好」「晚上好」「明天见」等日常多字词，且 `rank_by_dictionary_with_options` 命中 3–4 字低权整词后 `continue` 跳过了组合 DP，导致真整词反输给未收录拼词（如「谷歌邮箱」输给「谷歌偶像」、「明天见」输给「明天年」）；
  - 方案：利用全拼条目 `syms` 字节未用的最高位 `0x80`（`QP_SYMS_EXTENDED_LONG_BIT`），将 676 双端桶分为 **Tier 0 核心层**（与原 18.5 万清洗词库逐条同序，常规 26 键与 9 键遍历遇高位标记即 `break`，零挤占、零延迟回退）与 **Tier 1 长词扩展层**（补齐全部中高权 3–4 字词与高频 2+2/2+1 子词组合词，按子词组合有效权重降序排列，须经 `msime-dict-build mobile-cleanse` 清洗重建）；
  - 长笔画（`Final` 且 `stroke_arc_len >= 27.5`）在主桶上执行独立长词直扫（`syms >= 3 && len >= 9`）并叠加双段组合合成器 `score_compositional_two_part` 覆盖词表外 2+2 组合，同时在 `rank_by_dictionary_with_options` 中对 `k >= 3` 取 `max(整词得分, 组合DP得分)`。
- **九键空格滑动移动光标动效对齐 26 键（[IOSNativeNineKeyView.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/IOSNativeNineKeyView.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 为 `IOSNativeNineKeyView` 暴露 `spaceCursorDimmedViews`（除 `spaceButton` 外的全部周围键）与 `setSpaceCursorTitle(_:)`，在 `setSpaceCursorDimmed` 与 `handleSpaceCursorMovement` 中对传统九键、原生九键、14/18 键、注音键面统一施加与 26 键完全一致的 `0.12s` 淡出（`alpha = 0.28`）、微缩（`scale = 0.985`）、`isCursorTrackpadActive` 轨道板聚焦与临时标题「移动光标」/「移动拼音光标」恢复。
- **中文纯联想态按空格统一插入空格（[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 在 `handleSpace()` 提交候选前拦截 `(enginePrediction || visibleCandidatesArePrediction) && !hasComposition`：收起中文联想条并直接插入空格，不再自动选中首位联想词，与英文键盘体验保持一致；点击联想词或数字选词照常上屏。
- **26 键/九键左右滑空格切候选词 + 九键左右滑「选拼音」切候选拼音（默认开启，[SpaceCandidateSwipePolicy.swift](../../../../platforms/ios/KeyboardExtension/Sources/input/SpaceCandidateSwipePolicy.swift)、[KeyboardLayoutPreference.swift](../../../../platforms/ios/SharedUI/preferences/KeyboardLayoutPreference.swift)、[KeyboardLayoutSettingsView.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardLayoutSettingsView.swift)、[IOSNativeNineKeyView.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/IOSNativeNineKeyView.swift)、[KeyboardNineKeyPanelColumns.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardNineKeyPanelColumns.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)）**：
  - 独立抽离 `SpaceCandidateSwipeStepper`（含灵敏度倍率换算、异常跳点防护及反向清零残余位移以消除微调死区）与 `SpaceCandidateSwipePolicy`（两端夹紧不意外回绕），由用户明确授权默认开启（`keyboard.gesture.spaceSwipeCandidate = true`），并在设置页手势区提供「滑动切换候选与拼音」开关；
  - 26 键与九键在候选栏展示 ≥ 2 个候选词（覆盖组字候选、中/英联想候选、邮箱后缀与九键常用标点）时，左右滑动空格键实时切换高亮候选（胶囊平滑跟随并自动滚入视口 + 触感反馈），松手保持高亮不误上屏，再轻点空格确认上屏该高亮项（联想态未滑选时按空格仍直接插入空格；无候选词或关闭开关时自动回退为移动光标）；
  - 九键有候选拼音时，在原生九键及展开面板的「选拼音」按钮上**始终支持左右滑动**（不依赖空格滑选候选词开关）通过 `browseVisibleNineKeySpelling` 原地前后切换候选拼音并实时预览；**点击「选拼音」**改为仅在多音节态（当前未锁定数字位数大于目标拼音占用位数，确认后仍有后续音节待选）调用 `chooseVisibleNineKeySpelling` 正式确认锁定当前高亮或首段音节并切入剩余音节，单音节下点击不误锁（九键 1 键常用标点仍保留点击循环）。
- **基于原生皮肤定制并生成新皮肤（原生皮肤工坊，[preferences.rs](../../../../crates/client-core/src/preferences.rs)、[CustomKeyboardSkin.swift](../../../../platforms/ios/SharedUI/keyboard/CustomKeyboardSkin.swift)、[KeyboardTheme.swift](../../../../platforms/ios/SharedUI/keyboard/KeyboardTheme.swift)、[SkinKeySurfaceView.swift](../../../../platforms/ios/SharedUI/keyboard/SkinKeySurfaceView.swift)、[IOSNativeNineKeyView.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/IOSNativeNineKeyView.swift)、[KeyboardViewController.swift](../../../../platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift)、[KeyboardSkinPreview.swift](../../../../platforms/ios/App/Sources/keyboard/KeyboardSkinPreview.swift)、[NativeSkinStudioView.swift](../../../../platforms/ios/App/Sources/community/NativeSkinStudioView.swift)、[FeatureSettingsViews.swift](../../../../platforms/ios/App/Sources/settings/FeatureSettingsViews.swift)）**：
  - 在共享 Rust `TouchKeyboardSkinDesign` 中以向后兼容 `#[serde(default, skip_serializing_if = "Option::is_none")]` 新增 11 个可选字段与范围校验：`usesSystemBackdrop`、`followsNativePalette`、`rowSpacing`（`4–14pt`）、`keySpacing`（`2–10pt`）、`heightAdjustment`（`-12–+48pt`）、`candidateSelectionStyle`、`candidateCapsuleColorMode`、`candidateSelectionColor`、`candidateDividerStyle`、`candidateBarScale`（`0.85–1.25`）与 `candidateBarOpacity`（`0–1`），避免经 `updateSharedPreferences` 写盘时被 Serde 静默截断；
  - `followsNativePalette = true` 时动态跟随 iOS 27 浅/深色系统原生 Liquid Glass 配色，同时按单一 `keyOpacity`（`25%–100%`）无缝调节浅白与深灰键帽通透度，并保留系统毛玻璃底板、原生弹窗气泡与细边；
  - 在 App「皮肤 → 内置 / 我的」提供「基于原生定制新皮肤」入口（`NativeSkinStudioView`），提供固定 26/9 键及浅/深色实时预览，支持保存为独立命名皮肤进入 `CustomSkinLibrary` 并立即应用；切回内置原生或其他未覆写皮肤时，自动还原全局行距、键距、高度与候选栏设置，零污染全局偏好；
  - **支持同一皮肤为 26 键与 9 键分别设置外观参数**：在 Rust `TouchKeyboardSkinDesign` 与 Swift `CustomKeyboardSkin` 中新增可选的 `twentySixKey` / `nineKey` 布局覆盖结构（`TouchKeyboardSkinLayoutOverrides` / `SkinLayoutOverrides`），含按键不透明度、圆角、边框、阴影、行距、键距、高度与候选栏全套效果；键盘扩展经 `activeSkin = KeyboardTheme.current.resolved(forNineKey:)` 在 26 键与 9 键切换时实时切肤，工坊内提供「26 键与 9 键分别设置」开关及跨布局一键复制；
  - **彻底消除原生九键自定义皮肤边缘重影**：根因是 `recolorKeys` 先给 `iosNativeNineKeyView` 内所有按钮挂载了内缩 1pt 非连续圆角的 `SkinKeySurfaceView`，随后 `IOSNativeNineKeyView.applyTheme` 未清除 `customView` 又叠加了一层满框连续圆角的 `configuration.background.backgroundColor`，低透明度（25%）+ 大圆角（20pt）时两层错位重叠产生双层重影。修复方式是在 `recolorKeys` 跳过 `iosNativeNineKeyView` 子树及其回车键并在 `IOSNativeNineKeyView.applyTheme` 显式清空 `config.background.customView = nil`，使全部九键按钮严格走单层连续曲率圆角绘制。

## Alternatives considered

1. **在 26 键束搜索与词表直评中为 `>= 9` 字母长词开启无界 `long_max = f32::INFINITY` 保留档位**（已实测并否决）：
   - *最强理由*：理论上可避免短词以更低的 `len * LETTER_COST` 提前收紧 `cutoff`/`ceiling`，防止 3–4 字长词被剪死。
   - *实测与弃用原因*：实测 `glide26_eval` 后，由于 2 字词同样可触发样本数阈值且填不满 12 个长词槽，导致 `ceiling` 剪枝失效，`daily/center` commit p50 从 `15.26 ms` 恶化至 `26.24 ms`，且 `long/cut23` 仍停留在 `15/20`（真实根因是跨键盘 170° 急转弯拐点退缩超出 `NEAR_DISTANCE`）。已完整回退该试验并改用零耗时回退的急转弯动态可达半径方案。
2. **基于当前 284 条单用户真机轨迹训练全局神经空间重排器（原计划 P2-1）**（审慎延后）：
   - *最强理由*：有望在 284 条真机轨迹上进一步收窄 Top1（62.7%）与 Top3（81.0%）之间 18.3 个百分点的差距。
   - *暂不落地原因*：284 条轨迹全部来自单一用户、单一握姿与窄词域，在此小样本上拟合静态全局重排权重极易过拟合特定个人习惯而伤害泛化人群；当前解析几何 + 个人词频 + Welford 方差与撤回自适应 `LM_SCALE` 已能在线适配个人分布且零过拟合风险，待积累多用户脱敏样本（≥ 2,000 笔）后再引入离线训练。
3. **立即把 `MSIMEApp` 与 `MSIMEKeyboardExtension` 共享的 `libmsime_host_api.a` 合并为动态 `MSIMECore.framework`**（审慎延后）：
   - *最强理由*：可减少主 App 与键盘扩展双份静态链接产生的 ~70 MB 体积冗余。
   - *暂不改动原因*：`platforms/ios/project.yml` 明确要求 `libmsime_host_api.a` 链接序先于 `-lsqlite3` 以满足 `rusqlite` 的 `sqlite3_set_errmsg` 符号绑定，且涉及真机嵌入式动态库签名及 `ProjectConfigurationTests.py` 工程配置契约，需作为独立打包重构 PR 专项评估验证。
4. **基于原生皮肤定制参数直接覆写全局行距/高度/候选栏偏好，而非扩展共享 `TouchKeyboardSkinDesign`**（已否决）：
   - *最强理由*：无需扩展 Rust 皮肤 schema，也不必在键盘扩展的布局与候选栏解析路径里增加皮肤覆盖层。
   - *弃用原因*：直接修改全局偏好会让用户生成的多套皮肤相互污染，切回内置原生皮肤后高度、行距和候选栏效果也无法自动恢复；若仅存在 Swift 端 `CustomKeyboardSkin` 而不进 Rust `TouchKeyboardSkinDesign`，经过 `GlobalThemePreference.apply` 写共享偏好文档时会被 Serde 静默丢弃。因此必须先在共享 Rust 层落地全部 11 个向后兼容字段及边界校验。

## Consequences

- **正向收益**：26 键点按外圈擦边获得语言先验动态纠偏且核心 56% 零误改；英文空格/标点误纠可一键退格还原并记入短期抑制，配合键内触点空间代价与二元/三元上下文模型补齐英文 NWP 体验；中文长句上屏后无需额外模型内存即可借预热 ONNX KV-Cache 产出自然口语续写，开启表情候选时自动在尾部推荐贴合 Emoji；26 键 `daily/cut23` Top3 升至 `100.0%`，26/9 键停顿预览 O(1) 命中缓存，九键外圈点按擦边获得整词救援，26/9 键长期滑行按逐键方差与撤回率自动收敛 `LM_SCALE`；iOS 键盘扩展具备三级主动 Jetsam 内存裁剪能力，真机个人瘦身包体积实测减少 136 MB（475 MB → 339 MB）。
- **边界与维护代价**：新增约 35 KB 静态中文/英文/Emoji 查表数据与向后兼容校准字段；未改动任何现有用户默认设置值，未引入通讯录人名权限，亦未在小样本单用户轨迹上冒险训练全局神经重排器。

## Verification

- **Rust 引擎 / 运行时 / ONNX / FFI 测试**：
  - `cargo test -p msime-engine --lib dictionary::english`：50/50 通过（含触点邻键消歧、上下文 Bigram 纠错、前缀补全置顶与词表键唯一性检查）；
  - `cargo test -p msime-engine --lib emoji_suggest`（3/3）、`prediction_pool`（11/11）、`cargo test -p msime-input-runtime --lib prediction_rerank`（12/12）、`cargo test -p msime-onnx-rerank --features runtime`（5 单元 + 13 真实 ONNX 集成，含两阶段生成式续写测试）全部通过；
  - `cargo test -p msime-engine --lib stream_cache`（1/1）、`tap_touch`（4/4，含 `54426` 外圈擦偏救回「你好」而键心精准点按零误触）、`glide_calibrator_tracks_key_variance`（1/1）、`touch::tests`（13/13）、`glide::tests`（67/67）、`nine_key::glide`（53/53）全部通过。
- **离线与真实轨迹基准（单任务 release 实测）**：
  - `glide26_eval`（清洗版 Tier 0/1 `msime-glide.bin`，23.55 MB）：`daily/center` Top1 `95.8%` / Top3 `100.0%`，`daily/cut23` Top1 `91.7% (44/48)` / Top3 **`100.0% (48/48)`**，`long/center` Top1 从 `90.0% (18/20)` 升至 **`100.0% (20/20)`**，`long/cut23` Top1 从 `75.0% (15/20)` 升至 **`90.0% (18/20)`**、Top3 从 `75.0%` 升至 **`100.0% (20/20)`**（「谷歌邮箱」「快递单号」「早上好」均中 Top1，「明天见」「晚上好」均为 Top2），`bilingual-en/16` Top1 `100.0%`；
  - `ninekey_trace_replay`（284 笔真实人手轨迹聚合回放，不输出明文）：Top1 `178/284 (62.7%)`、Top3 `230/284 (81.0%)`、Top10 `254/284 (89.4%)`、unhandled `0`（与升级前逐笔一致，零回归）；
  - Rust 单测：`pinyin::glide`（45/45，含 `rank_by_dictionary_protects_low_weight_long_words_with_compositional_dp` 与 `long_word_binary_bucket_and_compositional_two_part_recall_four_char_compounds`）、`nine_key::glide`（53/53）、`glide_adaptive`（9/9）、`bilingual_glide`（22/22）全部通过。
- **iOS 模拟器测试（`iPhone 18 Pro Max`）与真机 Release 打包（`RCe2027`）**：
  - `MSIMEKeyboardTests` 中 `DynamicKeyHitboxAndEnglishUndoTests`（8/8）、`KeyGapRoutingTests`（20/20）、`EnglishSuggestionPolicyTests`（14/14）、`EnglishTypingAssistTests`（5/5）、`MemoryPressureManagerTests`（4/4）、`NextWordPredictionTests`（7/7，含 `testSpaceDuringChinesePredictionInsertsSpaceWithoutSelectingFirstPrediction`）、`SpaceCandidateSwipeTests`（8/8，覆盖默认开启、反向零死区步进、26 键组字与联想滑选空格、关闭回退光标移动、九键「选拼音」始终左右滑切且仅多音节点击确认锁定）、`NativeSkinStudioTests`（5/5，覆盖原生皮肤基底与范围归一化、动态浅深色键帽不透明度、候选栏覆盖与底板透明度、Rust 共享偏好无损往返、键盘高度与行距生效及切回原生零污染还原）及 `KeyLayoutStyleTests/testNineKeyExpandedPanel56DoesNotFalselyHighlightLoBeforeSelection`（1/1）全部通过；Rust 侧 `msime-client-core` 皮肤偏好单测（6/6）与 `msime-client-services` 皮肤服务单测（371/371）全部通过；`KeyboardCursorSwipeTests` 23/24 通过（新增 `testNineKeySpacePanDimsSurroundingKeysAndRestoresSpaceTitle` 通过，唯一失败 `testNineKeySymbolShortcutIsExcludedButTheDigitLayerCanSwipe` 查找旧 `nineKey1` 系 `iosNativeNineKey` 既有皮肤差异）；
  - `KeyboardMemoryTests` 14/15 通过（唯一失败项 `testUnpresentedKeyboardsReleaseViewsAfterCompositionAndLayoutChanges` 查找旧 `nineKey6`，系 `fork/iboard` 默认采用 `iosNativeNineKey` 皮肤的既有差异），`TouchPointTests` 16/19 通过（3 项失败均因 `fork/iboard` 已通过 `isShuangpinFamily` 屏蔽双拼方案导致微软双拼 `;` 与双拼 14 键用例回退全拼，其余含全拼双头触点纠错的 16 项全部通过）；
  - 真机 Release 包完成全量重编（含真机 `libmsime_host_api.a`）、`msime-wubi.db` 裁剪与 `codesign --verify --deep --strict` 严格验签，成品 `target/ios/signed-18pm/MSIMEApp.app` 体积 `339 MB`（较 475 MB 缩减 136 MB）；验证时真机 `RCe2027` 处于 `unavailable` 离线状态，待连接/解锁后即可 `--skip-build` 直接推送安装。

## Follow-ups

- 待多用户、多机型匿名九键/26 键真实轨迹样本达到 ≥ 2,000 笔后，在留出交叉验证集上评估 Top-16 轻量空间-语言融合重排器（P2-1）。
- 单独开 PR 评估将 `libmsime_host_api.a` 抽离为 `MSIMECore.framework` 的链接序（`sqlite3_set_errmsg`）与真机冷启动耗时影响。
- 后续将英文触点偏移透传与空格后 NWP、以及 `msime_client_trim_memory` 逐步接入 Android 与 HarmonyOS 宿主（共享 Rust 引擎与 FFI 均已就绪）。
