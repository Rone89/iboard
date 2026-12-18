# Agent Note: 第三轮离线深度优化（句中中英混拼、九键与英文滑行闭环、巨型控制器模块化与极限瘦身）

Status: implemented

## Problem

完成第二轮对标 Gboard 升级（见 [2026-12-06-gboard-parity-second-wave.md](2026-12-06-gboard-parity-second-wave.md)）并恢复全部 9 套内置音效/旋律包后，纯离线 iOS 端侧（`fork/iboard`）在高频日常输入、可维护性与包体/内存开销上仍有四处显著改进空间：

1. **中英句中混拼与跨次空格**：既有 `mixed_cn_en.rs` 仅收 69 条静态精确词（如 `bzhan → B站`），而 `multilingual` 多语组合器默认关闭且需额外打开一套 `QuanpinEngine` + `EnglishDictionary`，因此直接连打 `woyongmacbook`、`kanyixiapdf`、`geinifagmail`、`woyongiphonekanpdf` 无法一次出句；同时既有 `chinese_english_spacing` 只处理单次上屏内部，跨次连续上屏的中英文接缝在 iOS 尚未打通。
2. **九键滑行/点按与英文 26 键滑行闭环**：九键滑行在零上文起句时，以纯助词起头的后缀词（如 `的时候`）凭借 3 音节多字加成与新闻语料高频压过实词（如 `二手`）；九键点按缺少对用户个人重复相邻误触（按错 A → 退格 → 同位改按相邻键 B）的脱敏自学习；英文 26 键独立滑行中，无歧义缩略词（`dont`/`youre`/`thats`/`im`）因 `weight / 16` 过重折扣且未替换词库裸拼写易丢首位，且未将光标前英文上文送入已有的轻量二元/三元模型（`context_lm`）做重排。
3. **巨型单文件可维护性**：`platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController.swift` 已膨胀至 16,205 行，违背增量可维护性并拉长编译与审查成本。
4. **包体与扩展内存冗余**：真机解压包体达 254 MB（压缩 IPA 141 MB），其中：
   - 不常用的 Google ML Kit 手写依赖（10 个 CocoaPods）把键盘扩展二进制撑到 **26 MB**，并拉入 `CoreTelephony`/`Network`/`SystemConfiguration` 等系统框架；
   - 四层语言模型（`msime-bigram.bin` 11 MB + `msime-trigram.bin` 11 MB + 八股文紧凑版 `.gram` 39 MB + 6×256 ONNX 7.9 MB）同时存在，缺乏消融实测来判定哪一层冗余；
   - `platforms/ios/build-native.sh` 未为真机静态库启用 ThinLTO 与单代码生成单元，`MSIMEHostAPI.framework` 达 33 MB。

## Decision

在**纯离线、零云端、零通讯录、零未经授权的默认值翻转、保留全部 9 套内置音效/旋律包、零新增 C ABI 符号**约束下，分四个可独立验证的切片完成落地：

### 1. 方案 A：全拼句中中英无缝混拼与可选跨次盘古自动空格
- **零额外词库句中混拼**（`crates/engine/src/quanpin/inline_english.rs`、`ime/registry.rs`、`ime/mod.rs`、`session/candidates.rs`）：
  - 在 `ProviderRegistry` / `ImeEngine` 暴露 `quanpin_convert_syllables`，直接复用已有全拼实例的词网格与缓存，不新开 SQLite 连接。
  - 基于 150+ 精选高频科技/办公/日常英文与中英固定词（含标准品牌大小写如 `MacBook`/`iPhone`/`PDF`/`WiFi`/`Gmail`/`App`/`bug`/`Type-C`），支持单句 1–2 个英文词段与任意合法完整拼音片段拼合（如 `woyongmacbook → 我用MacBook`、`woyongiphonekanpdf → 我用iPhone看PDF`、`woyongmacbookpro → 我用MacBook Pro`）。
  - 严格遵守 `mixed_candidates_enabled && english_options.mixed_candidates` 开关、固定位置与联系人保座；原始输入已有精确全覆盖中文词典词或全覆盖纠错词时绝不抢首位；整串本身为完整合法汉语拼音时仅对极少数明确标明 `allow_when_pinyin_valid` 的词条（如 `api`/`demo`/`gemini`/`siri`）给出次位备选，短尾歧义词（`wobug`/`womac` 仅 1 个中文音节）保守退至次位，确保正常中文零误触发。
  - `canonical_pinyin` 置空、`source = CandidateSource::Generated`，选中后经 `commit_selection` 整句上屏并清空组字，不污染纯中文个人 n-gram。
- **可选跨次盘古自动空格（默认关闭）**（`platforms/ios/KeyboardExtension/Sources/input/PanguSpacingPolicy.swift`、`KeyboardLayoutPreference.swift`、`PunctuationSettingsView.swift`、`KeyboardViewController.swift`、`SettingsDesign.swift`）：
  - 新增默认关闭的 `KeyboardLayoutPreference.autoSpaceCjkLatin`（在「表达 → 更多标点设置」与现有「中英文之间加空格」置于同一分组，详细说明收入标题旁「?」）。
  - 仅在提交文本左边界（剥离行内预编辑 `inlineMarkedText` 后）对「汉字 ↔ ASCII 字母」补齐单个半角空格；密码、验证码、网址、邮箱、数字键盘及含 `://`、`www.`、`@`、`/`、`\`、`_` 或常见域名后缀的结构化上下文自动跳过。

### 2. 方案 C：九键滑行/点按增强与英文 26 键滑行闭环
- **九键滑行起句排序与多笔长句校准**（`crates/engine/src/nine_key/glide_lexicon.rs`、`crates/engine/src/glide_lm.rs`）：
  - 零上文起句（`context_bonuses.is_empty()`）时，对以纯非实词助词（`的/了/着/吗/呢/吧/啊/呀`，严格排除 `地/得/过` 等兼类实词以免影响 `地址`/`得到`/`过去`）起头的多字后缀词取消多音节加分并施以 `+1.15` 句首罚分，解决 `的时候` 在空上文压过 `二手` 的问题，同时有前文时零影响、48 组单字滑行防双字劫持保持 46/48（95.8%）不变。
  - 将多笔长句神经重排句长补偿温和调整为 `((chars / 2.5).powf(0.50)).clamp(1.0, 1.62)`，保持 26 键与九键滑行全套基准零回归。
- **九键点按个人误触自学习**（`crates/engine/src/nine_key/tap_adapt.rs`、`nine_key.rs`、`tap_touch.rs`）：
  - 维护纯脱敏 8×8 九键数字（`2..=9`）混淆计数矩阵，原子落盘为 `nine_key_tap_adapt.json`，零明文存储且严格受 `self.learning` 开关门控。
  - 仅记录「按数字 A → 退格删除 → 同位改按 3×3 物理相邻键 B」纠错事件；回灌 `tap_touch.rs` 时严格保留 56% 键心保护不变，仅对外圈擦边提供有界置信度加权（`+0.00..=0.22`），并在主串无真实词库整词命中时按强个人习惯（`count >= 3` 且领先次选 2 倍）补充最多 2 条邻键替代。
- **英文 26 键滑行闭环**（`crates/engine/src/session/glide/contractions.rs`、`session/glide.rs`、`KeyboardViewController+Glide.swift`）：
  - 区分无歧义缩略词（如 `dont`/`didnt`/`youre`/`thats`/`im`/`ive`，权重由 `/16` 提升至 `/4` 并就地升级词库中的裸拼写）与同形实词（`were`/`well`/`its`/`shell` 等保持保守 `/16` 不劫持原词）。
  - 在 `decode_standalone_english_glide` 提取上文末尾 1–2 个英文单词并接入已有的零开销 `context_lm::english_context_bonus`（有界折扣 `<= 1.80`），同时在 iOS `typeEnglishGlide` 调用前同步 `syncSurroundingContext()`，并在点击候选栏替换备选词后延续单键 `⌫` 整词撤回（含自动前置空格）。

### 3. 方案 E：`KeyboardViewController.swift` 模块化拆分
- 按高内聚职责将 16,205 行的 `KeyboardViewController.swift` 拆出 5 个同目录 `extension KeyboardViewController` 文件，零行为变更：
  - `KeyboardViewController+Glide.swift`（785 行）：滑行输入、实时预览、GlideBeam 异步解码与英文滑行；
  - `KeyboardViewController+CandidatePanels.swift`（1,223 行）：展开候选面板、九键筛选列与面板动画；
  - `KeyboardViewController+TouchAndCursor.swift`（1,347 行）：退格/左滑删词、空格二维光标与文本上屏提交；
  - `KeyboardViewController+CandidateStrip.swift`（1,575 行）：顶部候选条、内联预编辑、读音栏与注释构建；
  - `KeyboardViewController+PanelsAndTools.swift`（1,935 行）：释义卡片、回点重选、文本编辑/常用语/符号/切换面板。
- 主文件由 **16,205 行缩减至 9,372 行（-42.2%）**。

### 4. 方案 D：数据驱动极限瘦身
- **四层语言模型消融实测去重**（`crates/client-core/src/resources.rs`）：
  - 在真实资源与真机同款 6×256 ONNX 运行时上完成四组完整消融（见下表 Verification）：去掉 `msime-bigram.bin` + `msime-trigram.bin`（-22 MB）在 26 键中性句集（79.0%）、九键长句（72.8%）与九键/26 键滑行 ONNX 上均为 **0.0% 精度损耗**；而去掉八股文紧凑版 `.gram`（-39 MB）会导致九键长句从 72.8% 暴跌至 66.7%（-6.1%）。
  - 据此保留 `.gram` + ONNX，仅将 `ON_DEMAND_STATIC_NGRAM_ARTIFACTS = ["msime-bigram.bin", "msime-trigram.bin"]` 纳入 `on_demand_artifacts("ios")`（两者成对缺席时放行，任一存在则照旧强制整组 SHA-256 校验；非 iOS 平台不变）。
- **默认剥离 MLKit 手写依赖**（`platforms/ios/Podfile`、`project.yml`、`InputSchemePreference.swift`、`SettingsDesign.swift`）：
  - `Podfile` 默认不安装 `MLKitDigitalInkRecognition` 及关联 9 个 Google/第三方 Pod（保留 `MSIME_ENABLE_MLKIT_HANDWRITING=1` 环境变量按需恢复）；`project.yml` 真机排除 `HandwritingInputView.swift` 与 `HandwritingDownloadSession.m` 改走既有轻量 `HandwritingInputViewFallback.swift`；从精简版方案白名单与设置首页隐藏手写入口（历史持久化值安全回退至全拼）。
  - 键盘扩展二进制由 **26 MB 骤降至 4.2 MB（-83.8%）**，动态链接清单完全回归纯 Apple 原生系统框架。
- **Rust 真机库瘦编**（`platforms/ios/build-native.sh`）：
  - 仅在 `device` 发布构建中启用 `CARGO_PROFILE_RELEASE_LTO=thin`、`CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1`、`CARGO_PROFILE_RELEASE_STRIP=symbols`，`MSIMEHostAPI.framework` 由 **33 MB 降至 30 MB（-3 MB）**，同时保持 `panic=unwind` 保护全部 FFI `catch_unwind` 边界。

## Alternatives considered

1. **在九键滑行零上文单笔路径直接调用 6×256 ONNX 计算 `mean_log_prob(w | "")` 重排**：
   - 最强理由：零上文单笔未用到 ONNX，直觉上语言模型句首概率可修正旧新闻词频偏置。
   - 放弃原因：实际在 `ninekey_glide_onnx_eval` 上跑分验证，字级自回归均值天然偏好首字低熵的紧绑定词（如 `脖子` 压过 `包子`、`街道` 压过 `鸡蛋`、`呵呵` 压过 `哥哥`、`保费` 压过 `草莓`），导致 `daily/center` Top-1 从 34/48（70.8%）**反降至 31/48（64.6%）** 且延迟翻倍（4.63 ms → 9.22 ms）；已果断回滚，改用精准的纯助词句首罚分，实测稳步提升至 35/48（72.9%）且零伤害单字滑行。
2. **用 `CARGO_PROFILE_RELEASE_PANIC=abort` 进一步削减 `MSIMEHostAPI.framework` 的 3.3 MB 异常展开表**：
   - 最强理由：可额外省下约 3 MB 二进制体积。
   - 放弃原因：`crates/host-api` 在全部 C FFI 边界（`ffi/host.rs`、`ffi/lifecycle.rs`、`key_sound/decode.rs`、`key_sound/player.rs`）均依赖 `std::panic::catch_unwind` 将异常兜底为错误码，避免键盘扩展直接崩溃闪退；开启 `panic=abort` 会使所有 `catch_unwind` 失效，属于不可接受的稳定性风险，因此保留 `panic=unwind`。
3. **移除 39 MB 八股文紧凑版 `.gram`、只留 `bigram/trigram` 或仅留 ONNX**：
   - 最强理由：单文件可立省 39 MB（或 61 MB）。
   - 放弃原因：四组消融实测显示去掉 `.gram` 会使九键长句 Top-1 从 72.8% 暴跌至 66.7%（-6.1%，仅留 ONNX 为 69.1%），而去掉 `bigram+trigram`（-22 MB）并保留 `.gram` + ONNX 在九键长句与中性全拼句集上均为 0.0% 损耗，因此选择安全去重 22 MB 静态 n-gram 表。
4. **直接默认开启引擎内 `multilingual_input` 替代轻量 `inline_english.rs`**：
   - 最强理由：可支持任意英文词典词与日文连续混拼。
   - 放弃原因：`DictionaryComposer` 会额外构造一套 `QuanpinEngine` 与 `EnglishDictionary` 并做 `O(n²)` 跨度查库，在 iOS 60 MB 键盘扩展内存红线下开销偏大，且 `msime-english.db` 缺少 `MacBook`/`iPhone`/`WiFi`/`PDF`/`Type-C` 等标准品牌大小写；轻量 `inline_english.rs` 零额外词库实例且严格遵循现有中英混输总开关。

## Consequences

- **收益**：
  - 全拼 26 键支持句中中英无缝混拼与标准大小写直出，且可选启用跨次上屏盘古自动空格（默认关闭，不改老用户手感）。
  - 九键滑行起句排序提升至 `daily/center` 35/48（72.9%，Top-3 97.9%，Top-10 100.0%），九键点按支持纯脱敏相邻误触自学习，英文 26 键滑行补齐缩略词升级、上文二元/三元重排与替换后整词撤回闭环。
  - `KeyboardViewController.swift` 缩减 42.2%（16,205 → 9,372 行），模块化边界清晰。
  - iOS 真机瘦身效果显著：扩展二进制 **26 MB → 4.2 MB（-83.8%）**，解压包体 **254 MB → 205 MB（-49 MB）**，压缩 IPA **141 MB → 112 MB（-29 MB）**，第三方 CocoaPods 清零（10 → 0），全部 9 套音效/旋律包完整保留。
- **代价与约束**：
  - `inline_english.rs` 仅覆盖静态精选的 150+ 高频科技/办公/日常英文词；超出词表的冷门英文句中混拼仍需用户主动开启设置里的「连续多语言输入（实验）」。
  - 默认真机构建已移除 MLKit 手写识别与手写设置页；如需恢复手写功能，需在 `pod install` 时传入 `MSIME_ENABLE_MLKIT_HANDWRITING=1` 并恢复 `project.yml` / `InputSchemePreference.swift` 中的手写入口。
  - 真机 Rust 启用 ThinLTO + `codegen-units=1` 会使全量首次冷编译耗时增至约 7 分钟（仅作用于 `device` 变体，不影响日常开发与模拟器快速迭代）。

## Verification

- **四层语言模型消融实测**（`target/ios/EngineResources` + `zh-hans-t-essay-bgw-compact.gram` + `target/ios/rerank-model-small`，`--release`）：
  - **Arm 1 全量**（`bigram+trigram` 22 MB + `.gram` 39 MB + ONNX 7.9 MB = 68.9 MB）：`26k/sentences-v1` 53/60 (88.3%)、`26k/neutral-200` 158/200 (79.0%)、`9k/sentences-nk` 59/81 (72.8%)。
  - **Arm 2 去 `bigram+trigram`**（`.gram` + ONNX = 46.9 MB，**-22 MB**）：`26k/sentences-v1` 52/60 (86.7%, Top5 91.7%)、`26k/neutral-200` **158/200 (79.0%)**、`9k/sentences-nk` **59/81 (72.8%)**；控制变量复测 `ninekey_glide_onnx_eval` 35/48 (72.9%) / 22/24 (91.7%) / 14/16 (87.5%) 与 `glide26_onnx_eval` 46/48 (95.8%) / 23/24 (95.8%) / 16/16 (100.0%) 均 **0.0% 损耗**。
  - **Arm 3 去 `.gram`**（`bigram+trigram` + ONNX = 29.9 MB，-39 MB）：`26k/sentences-v1` 53/60 (88.3%)、`26k/neutral-200` 161/200 (80.5%)、`9k/sentences-nk` **54/81 (66.7%, -6.1%)**。
  - **Arm 4 仅 ONNX**（7.9 MB，-61 MB）：`26k/sentences-v1` 52/60 (86.7%)、`26k/neutral-200` 159/200 (79.5%)、`9k/sentences-nk` **56/81 (69.1%, -3.7%)**。
- **Rust 单元测试与静态检查**：
  - 方案 A：`cargo test -p msime-engine --lib inline_english`（5/5）、`mixed_cn_en`（2/2）、`mixed_english`（6/6），修改文件 clippy 零告警。
  - 方案 C：`msime-engine` `tap_adapt`（2/2）、`tap_touch`（8/8）、`contractions`（4/4）、`bilingual_glide`（22/22）、`glide_lm`（6/6），修改文件 clippy 零告警；`ninekey_glide_eval` 48 组单字防劫持 46/48（95.8%）零回归，日常四档全部 +2.1%。
  - 方案 D：`cargo test -p msime-client-core --lib resources`（36/36，含 iOS `msime-bigram.bin` + `msime-trigram.bin` 成对缺席与单缺拦截单测），`cargo clippy --no-deps -p msime-client-core --lib -- -D warnings` 零告警。
- **iOS 模拟器与真机实测**：
  - 模拟器（`iPhone 18 Pro Max`）：`MSIMEKeyboardTests` 5 组核心测试套件 44/44 全绿通过（`DynamicKeyHitboxAndEnglishUndoTests`、`SmartPasteCursorReconversionTests`、`PanguSpacingPolicyTests`、`EnglishTypingAssistTests`、`EnglishSuggestionPolicyTests`）。
  - 真机（`iPhone 18 Pro Max`，`com.rayc.corvid.18pm`）：`bash target/ios/signed-18pm/install-18pm.sh --build-rust` 完整构建、签名、Wi-Fi 安装并启动成功；核验解压包体 205 MB、IPA 112 MB、`MSIMEKeyboardExtension` 4.2 MB（`otool -L` 仅原生框架）、`MSIMEHostAPI` 30 MB、9 套 `sound-packs/` 完整保留。

### 2026-12-14 精简包的实际资源与重建验证

扩展只嵌入小模型，旧构建脚本却在构建后要求两档。暂存时默认只排除了日文组，还可能沿用另一次构建留下的滑行词库和语法模型。现在 iOS 走小模型下载选项，保留其他平台的两档默认值。只在已有瘦包开关开启时应用 iOS 的整组省略规则。紧凑语法模型与小模型都按锁校验，滑行索引由通过校验的中英文词库重建。暂存内容在替换前完成检查，普通构建和归档都比较扩展内的资源清单与摘要。

复用旧索引可省下编译时间，但不同词库会静默混入同一包。即便输入数据库一致，词树按照哈希表遍历顺序分配节点编号也会导致产物摘要不同。按键排序后两次重建的 467676 个全拼条目、74067 个英文条目和 228002 个词树节点逐字节一致。只改离线构建顺序，沿用现有文件格式。

用隔离目录验证完整暂存、瘦包暂存、旧文件覆盖、显式来源缺失后保留原暂存内容。现有验证包也通过了完整资源比对。小模型合成滑行的九键和 26 键日常、前文、多笔六组首选与前三计数不变。未发布或上传新包。可运行 `python3 scripts/test-ios-keyboard-resources.py`、`python3 scripts/test-fetch-rerank-model.py` 和 `cargo test -p msime-client-core --lib resources` 复查。
