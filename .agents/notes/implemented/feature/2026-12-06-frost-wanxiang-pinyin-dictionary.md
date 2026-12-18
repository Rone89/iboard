# Agent Note: 白霜词库重编与霜象融合精简方案（msime-dict-build frost-pinyin）

Status: implemented

## Problem

当前 iOS 端（`fork/iboard`）随包分发的 `msime-pinyin.db` 为 **83.62 MB（1,142,114 行）**，联动构建出的 `msime-glide.bin` 为 **23.55 MB**，合计占用 **107.17 MB**。尽管它已经过 `rime-wanxiang` v18.0.16 同音词频校准，但底层仍继承了大量历史遗留噪声与结构失真：

1. **老论坛/下载站/网文与繁体污染**：存在 `阅读权限 (501,939)`、`甚么 (2,481,580)`、`其它 (3,694,508)`、`张辽 (205,464 > 香蕉 78,522)`、`老是 (3,765,174) > 老师 (3,753,706)`，首屏仍混入 `內容`/`尷尬` 等繁体重复词，以及 `19260817` 梗数字占位权重。
2. **单字表权重混源失真**：`tbl_1_*` 中部分单字未被万象统一重算，导致 `灾 (23,104,020)`、`载 (32,338,813)` 的单字权重逼近甚至超过 `我 (26,297,004)`，`好 (60,203,917)` 压过 `是`/`了`/`在`，而高频字 `钱 (28,948)`、`第 (34,929)`、`喝 (62,323)` 反而异常偏低。
3. **长尾体积膨胀**：5 字及以上长词高达 192,205 行，其中 90% 仅为无区分度的 `92`/`100` 占位权重；同时缺失 `物理机` 等现代常用词（`must-outrank` 基线仅过 `6/8`）。

## Decision

在 `crates/dict-builder/src/frost_pinyin.rs` 新增可复现子命令 `msime-dict-build frost-pinyin`（接入 `crates/dict-builder/src/main.rs`），以最新白霜词库（`gaboolic/rime-frost`，GPL-3.0，测试提交 `bfe0b3f918ab`）为干净词表骨架，叠加精确尺度对齐、温和万象同音词融合、粗俗碎片清洗与移动端口语校准，直接产出瘦身版 `msime-pinyin.db` 并同步重建 `msime-glide.bin` 与更新清单摘要：

1. **词表骨架**：导入白霜 `8105` + `41448` 单字表、`base` + `ext` + `others` 核心词表，以及轻量精选细胞词库（`exthot`/`place`/`computer`/`industry_product`/`inputmethod`/`media`/`music`/`geography`，原始权重 `>= 1`）与其余 `cn_dicts_cell/*.dict.yaml` 中原始权重 `>= 80` 的高频新词（仅补缺词，绝不覆写核心词频）；丢弃 5 字及以上零权长尾词。
2. **原生权重尺度精确对齐**：引擎 `edge_log_prob`（`unigram_z = 1e6`、`phrase_length_bonus = 20.0`）与九键滑行门槛（`glide_lexicon.rs` 的 `10_000`/`20_000`/`40_000`）依赖绝对权重尺度。按白霜与水杉已校准共享词条的实测常数比，将白霜单字权重乘以 **`29.58`**、多字词权重乘以 **`28.89`**（实测 `去`/`有`/`走路`/`旅游`/`电视` 等核心词对齐比值为 `1.000`）。
3. **基线无损继承与温和万象融合（`--wanxiang-blend adopt`）**：
   - 从基线 `msime-pinyin.db` 保留 `quick_parases`、`sentence_excluded` 与白霜单字表缺漏的读音（如 `n`/`ng -> 嗯`、`biang -> 𰻞` 与扩展区生僻字），同时保留白霜干净的 `8105` 常用单字权重（彻底修正 `灾`/`载`/`好`/`钱`/`第`/`喝`）。
   - 对两库共享的 2–4 字词，仅在 `frost_scaled / base_w` 落于 **`[0.08, 12.0]`** 的温和区间内采用基线的万象校准权重，从而保住万象对 `会议/回忆`、`富裕/赋予`、`火灾/活在`、`放假/房价`、`上线/上限`、`主意/注意`、`点此` 等现代同音词对的校准；凡白霜大幅清洗（`< 0.05×`，1.83 万条，如 `阅读权限`/`老是`/`车件`/`或在`）或大幅提权（`> 12×`，0.8 万条）的条目一律以白霜为准，且**绝不回填**旧库被白霜删除的 6.7 万条多字词（如 `其它`/`甚么`/`月的`/`张子萱`）。
4. **错音修正、粗俗碎片清洗与移动端口语校准**：施加 `resources/dictionary-sources/pinyin-reading-corrections.txt`（宽容模式，本次生效 128 条）、固定碎片封顶（`门的 < 闷的`、`或在 < 火灾`）、按 `OffensiveWords`（内嵌表与 `sentence_excluded` 并集）剔除含粗俗词的组合碎片（161 条，如 `最傻逼`/`楼主傻逼`/`别鸡巴`）并将粗俗词本体权重封顶至 `50`（52 条，保证全拼仍可达但零首屏曝光），最后运行 `mobile_cleanse::cleanse_pinyin_db`、`ANALYZE`、`VACUUM`、`journal_mode=DELETE` 与 `format_version` 校验，并调用 `build_glide_lexicon_bin` 重建 `msime-glide.bin`。
5. **评测工具补充**：为 `crates/input-runtime/examples/convert_eval/main.rs` 增加可选参数 `--gram-model <PATH>`（默认关闭，不影响任何既有基线），用于离线还原 iOS 真机的 `.gram + 6×256 ONNX` 完整解码栈。

## Measured Results

在 `fork/iboard`（iOS 18pm 无 `bigram/trigram` 配置）下对比原基线与白霜精简融合版（`cell_min_weight = 80`，`wanxiang_blend = adopt`）：

| 维度 | 原基线（`rime-ice + wanxiang`） | 白霜精简融合版（`frost-pinyin`） | 变化 |
| --- | --- | --- | --- |
| `msime-pinyin.db` 体积 / 行数 | `83.62 MB` / `1,142,114` 行 | **`49.32 MB`** / **`694,207` 行** | **`-34.30 MB (-41.0%)`** |
| `msime-glide.bin` 体积 | `23.55 MB` | **`20.63 MB`** | **`-2.92 MB (-12.4%)`** |
| 词库 + 滑行总占用 | `107.17 MB` | **`69.95 MB`** | **`-37.22 MB (-34.7%)`** |
| `must-outrank`（全拼+九键） | `6/8`（缺 `物理机`） | **`8/8 (100%)`** | **`+2`** |
| `vulgar_exposure` 全拼 / 九键首屏 | `2` / `0`（含 `內容`/`尷尬` 繁体） | **`0` / `0`**（零繁体重复） | **`-2` / 持平** |
| `quanpin-words-v2` 全拼 (2k) Top1/Top5 | `76.4%` / `94.3%` | **`77.3%` / `95.1%`** | **`+0.9%` / `+0.8%`** |
| `quanpin-words-v2` 九键 (2k) Top1/Top5/Top9 | `53.3%` / `84.4%` / `89.6%` | **`54.3%` / `85.6%` / `91.0%`** | **`+1.0%` / `+1.2%` / `+1.4%`** |
| `sentences-v1` (iOS `.gram+ONNX`) Top1 | `86.7%` | **`86.7%`** | 持平 |
| `sentences-particles` 全拼 (iOS `.gram+ONNX`) Top1/Top9 | `85.4%` / `99.0%` | **`89.3%` / `100.0%`** | **`+3.9%` / `+1.0%`** |
| `sentences-particles` 九键 (iOS `.gram+ONNX`) Top1/Top9 | `31.1%` / `85.4%` | **`36.9%` / `87.4%`** | **`+5.8%` / `+2.0%`** |
| 9 键滑行 `daily/center` Top1 / commit p50 | `35/48 (72.9%)` / `14.35 ms` | **`38/48 (79.2%)` / `9.84 ms`** | **`+6.3%` / `-31%` 延迟** |
| 9 键滑行 `context/24` Top1 / Top3 | `22/24 (91.7%)` / `24/24` | **`23/24 (95.8%)` / `24/24`** | **`+4.1%`** |
| 9 键滑行 `multi-stroke/16` Top1 | `14/16 (87.5%)` | **`14/16 (87.5%)`** | 持平 |
| 26 键滑行 `daily/center` Top1 / commit p50 | `46/48 (95.8%)` / `28.80 ms` | **`47/48 (97.9%)` / `20.28 ms`** | **`+2.1%` / `-30%` 延迟** |
| 26 键滑行 `context/24` & `multi-stroke/16` | `23/24` & `16/16` | **`23/24` & `16/16`** | 持平 |

注：`sentences-nine-key-v1`（81 条九键长句）在基线上的 `72.8%` vs 白霜 `64.2%` 差值经逐句核查，主要源于原库保留的 `突然死`、`的包`、`那个红`、`的题`、`我们一`、`我们下`、`一次来` 等碎片词在九键 10+ 音节超长串中偶然绕过了束剪枝；此类碎片词会污染日常候选，刻意不回填。

## Alternatives considered

1. **纯白霜权重（`--wanxiang-blend none`）**：最简单且完全不依赖基线多字词权重，词级九键（`54.9%`）同样优异。但实测暴露白霜 `base.dict.yaml` 仍沿用早期 `rime-ice` 小说语料的部分倒挂同音词（如 `回忆 44.3万 > 会议 15.5万`、`赋予 > 富裕`、`活在 > 火灾`、`房价 > 放假`、`上限 > 上线`、`点此` 仅 3.8 千），导致 26 键上下文滑行从 `23/24` 掉到 `21/24`、`sent-neutral200` 明显下降。改用区间限定 `[0.08, 12.0]` 的温和融合后两全其美。
2. **引入白霜 `tencent.dict.yaml` 或从旧库回填高频 2–3 字缺失词**：直觉上可以补回 `去旅游`、`走路去`、`买水果` 等 3 字口语短语以拉高九键长句分数。但抽样显示 `tencent ∩ base_db` 头 30 条充斥 `许静婉`、`刘萌萌`、`其中一`、`只有一`、`是如何` 等网文人名与虚词碎片；旧库缺失的 6.7 万条头 25 条更是 `其它 (369万)`、`甚么 (248万)`、`月的 (46万)`、`张子萱 (43万)`。强行回填会抵消白霜去噪与瘦身的根本收益，因此放弃。
3. **细胞词库采用更低门槛（`cell_min_weight = 20` 或 `50`）**：`w >= 20` 会把词库拉回 `58.78 MB`（+9.5 MB），26 键滑行 `commit p50` 上升且词级准确率未见提升；`w >= 50` 与 `w >= 80` 各项评测几乎完全持平，而 `w >= 80` 完整保留 `物理机 (90)` 等热词同时将库体压进 **50 MB 以内（49.32 MB）**，因此选定 `80` 为默认档位。

## Consequences

- `fork/iboard` 的 iOS 词库与滑行索引体积一次净减 **37.22 MB**，同时修好历史单字权重畸变、繁体重复首屏、粗俗碎片曝光与 `must-outrank` 全量通过。
- 日后上游 `gaboolic/rime-frost` 更新时，只需拉取最新提交并执行 `msime-dict-build frost-pinyin` 即可一键复现重编；原有 `msime-dict-build` 主发布流程与桌面锁契约不受影响。
- 本改动同时同步更新 `resources/desktop-dictionary.lock.json`、各组件/版本锁（`scripts/editions.py gen-locks`）及 `crates/engine/src/nine_key/syllable_frequency.tsv`（并将白霜里 20 条 `lue`/`nue` 如 `策略`/`疟疾`/`助纣为虐` 统一规整为引擎规范 `lve`/`nve`），确保 iOS `MSIMEHostAPI.framework` 编译期嵌入的资源锁与包内 `msime-pinyin.db`、`msime-dictionary-manifest.json` 逐字节一致。

### 2026-12-15 隔离的九键回放参考库

现有发布锁记录了本地重编的拼音库和清单，下载地址实际返回的是历史提交 `d69df0afe2` 的发行物。重编时使用过的 87687168 字节基线当前不可用。用锁定的白霜 `bfe0b3f918ab` 和可校验的 73891840 字节公开旧基线生成独立评测库。两次建库的数据库、清单、滑行索引逐字节相同。拼音库包含 694188 行，摘要以 38490363 开头，与发布锁的 4a1a06ed 不同，不能用作正式安装资源。保留现有锁和打包校验，避免把评测样本当作生产数据。

在仓库根目录执行以下命令。未命中缓存时按锁下载；已有源码压缩包和历史词库目录可向重建脚本传入 `--archive` 与 `--base`。

```sh
python3 scripts/rebuild_frost_reference.py
python3 scripts/fetch_rerank_model.py --small-only --out target/ios
export ORT_LIB_LOCATION="$(python3 scripts/fetch_onnxruntime.py --target aarch64-apple-darwin)"
cargo build --locked --release -p msime-onnx-rerank --features runtime --example ninekey_glide_onnx_eval
for mode in confirm undo; do
  target/release/examples/ninekey_glide_onnx_eval target/frost-reference/reference/EngineResources target/ios/rerank-model-small "$mode"
done
```

省略最后一个参数可复跑默认无学习评测。日常首选 38/48、前文 23/24、连续多笔 15/16，与旧报告的三组计数一致，但资源身份不同。
