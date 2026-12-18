# 26 键滑行引擎：完整资源与真机采样包同款资源的延迟对比（P5）

日期：2026-12-19  
代码基线：`7603939c3d`（工作区未改动 `crates/` 与 example）  
机器与工具链：Apple M5（10 核）、macOS 27.0（`26A5425a`）、`rustc 1.97.1 (8bab26f4f 2026-07-14)`、`release` 优化构建  
评测入口：`target/release/examples/glide26_onnx_eval`（主口径，真机同款 ONNX 重排路径）与 `target/release/examples/glide26_eval`（不走外部 ONNX 重排的对照）  
构建命令：

```bash
cargo build --release -p msime-engine --example glide26_eval
ORT_LIB_LOCATION="$PWD/target/onnxruntime/aarch64-apple-darwin" \
  cargo build --release -p msime-onnx-rerank --features runtime --example glide26_onnx_eval
```

---

## 1. 结论先行

同一台 Mac 上，**用真机采样包同款精简资源（B）与完整资源（A）分别跑 26 键 ONNX 滑行评测，延迟差异在 10% 以内，资源差异不能解释真机 `43–56 ms` 与 Mac `18.24 ms` 之间的差距。**

真机数字本身并不反常：用九键做参照，真机稳态的引擎耗时约是 Mac 引擎内部的 4.4 倍，按这个倍率 26 键那 6 笔落在稳态预期范围内（见第 6 节）。真机上引擎为什么比 Mac 慢 4.4 倍是留下来的问题。

主口径 `glide26_onnx_eval` 的 6 轮 AB/BA 交替结果（A、B 各取 3 轮中位数再比较）：

| 指标 | 完整资源 A（中位数） | 采样包同款资源 B（中位数） | B 相对 A |
|---|---:|---:|---:|
| `daily/center commit p50` | 7.81 ms | 7.39 ms | **-5.4%** |
| `daily/center commit p95` | 18.98 ms | 18.14 ms | **-4.4%** |
| `daily/center preview p50` | 2.19 ms | 2.21 ms | +0.9% |
| `daily/center preview p95` | 4.53 ms | 4.55 ms | +0.4% |
| `context/24 commit p50` | 5.19 ms | 5.03 ms | -3.1% |
| `context/24 commit p95` | 9.50 ms | 9.17 ms | -3.5% |
| `context/24 preview p50` | 1.32 ms | 1.29 ms | -2.3% |
| `context/24 preview p95` | 2.85 ms | 2.83 ms | -0.7% |
| `multi-stroke/16 last p50` | 6.91 ms | 6.45 ms | -6.7% |
| `multi-stroke/16 last p95` | 14.46 ms | 13.67 ms | -5.5% |

- 上述所有延迟指标的 A/B 中位数差异绝对值为 `0.4%–6.7%`，均小于 `10%`。
- 固定基准命中率两套资源每轮完全一致：`daily` Top1/Top3/Top10 = `46/48`、`48/48`、`48/48`；`context` = `23/24`、`24/24`、`24/24`；`multi` = `16/16`、`16/16`、`16/16`；附加同音对照 `shi'yong` = `6/6`。
- 两套资源下各轮日志的 `[provenance]` 完全相同：`glide_bin=mapped qp_entries=585495 en_entries=74067 bigram=true word_trie_nodes=233329 nine_key_index=true external_scorer=true builtin_neural_keyboard=false`。

补充说明（对照 `glide26_eval` 的口径）：`glide26_eval` 的 A/B 差异很大（B 比 A 快 `23%–68%`），但该 example 在 `crates/engine/examples/glide26_eval.rs:395` 显式设置了 `options.sentence_association.neural_keyboard = true`。完整资源中存在 `sentence-model.safetensors`，会加载内置键盘神经重排模型；精简资源缺少该文件时 `shared_sentence_model` 返回 `None`，内置神经重排被静默跳过，且精简资源也缺少 `msime-bigram.bin`/`msime-trigram.bin`。因此 `glide26_eval` 的差异反映的是**缺少可选模型/表后走了不同的算法路径**，不能当作“完整资源比采样包资源慢”的引擎延迟对比。真机走 ONNX 路径，结论以 `glide26_onnx_eval` 为准。

---

## 2. 资源清单、哈希对比与读取回退行为

### 2.1 两套资源的文件清单与 SHA-256

A = 完整资源：`target/ios/EngineResources` + `target/ios/glide-lexicon`。  
B = 真机采样包同款资源：`target/nk-reference/EngineResources` + `target/nk-reference/glide-lexicon`。  
两套运行共同的 ONNX 模型目录：`target/ios/rerank-model-small`（两个 example 都通过第二个命令行参数显式传入，不随资源目录变化）。

#### 共同文件（两套都在、大小与 SHA-256 完全相同）

| 相对资源根路径 | 大小（字节） | SHA-256 | A | B |
|---|---:|---|---|---|
| `msime-pinyin.db` | 73891840 | `69a09c58978b402399c241a5553ca2beff1b8cb756e3ec635184178ccb1c140d` | 有 | 有 |
| `msime-english.db` | 4485120 | `4e9e96e7cc764d05b5b1b434c7065bc9a754b9f8b941cf99e4d9190321cb2210` | 有 | 有 |
| `msime-others.db` | 1323008 | `2a53f91302928c47a45eb2f91aac02d17f0c21c354f0c838eaf1584f702d4206` | 有 | 有 |
| `msime-dictionary-manifest.json` | 5394 | `473f0eb4b6c6d7d2f6fba0935d026f5139ef45a666a3d7e467fd6298728eb6ec` | 有 | 有 |
| `msime-scowl_Copyright.txt` | 4028 | `586063cc4345559d5347c6cdb73fbb4d1261118bb009a03530754df004419193` | 有 | 有 |
| `glide-lexicon/msime-glide.bin` | 24464610 | `d1b6ca90b3c88a097525c688d81b638869d9f4fb7333b617febbd4458b256e7a` | 有 | 有 |

`msime-glide.bin` 的 SHA-256 与 [S0 清单](s0-manifest.md) 中的 `resources.sha256` 一致（`d1b6ca90...`）。

#### 仅完整资源 A 有的文件

| 相对资源根路径 | 大小（字节） | SHA-256 | B |
|---|---:|---|---|
| `helpcodes/NOTICE.md` | 1625 | `a09450c963771747a9078ac193ac485f04b510d6974f60de754367b197bf31d7` | 无 |
| `helpcodes/NOTICE-jiajia.md` | 3146 | `4390d02a263305c5b3f2d59a2b24d5ad87910aa03df006d9c4e1b25401917ec9` | 无 |
| `helpcodes/NOTICE-wubi86.md` | 14768 | `922f25c0e9e93a4d04594dd51955c0c559e1c7e92520f6b822df9d323daae071` | 无 |
| `helpcodes/helpcode.txt` | 58032 | `f1b9affcd4920ed3af0812bbba0267a429926c79c0a7ae7c59d86a46eeb72296` | 无 |
| `helpcodes/jiajia_helpcode.txt` | 55776 | `6538d744547b590630e93160198ac16bf76112a51ec78b4dbae505b914761879` | 无 |
| `helpcodes/shouyou2_0_helpcode.txt` | 146324 | `8683d8374a1d5e5201615de1ca65402fb7f745fa7bbcef98fc01edac9d40375a` | 无 |
| `helpcodes/shouyouplus_helpcode.txt` | 56527 | `3b683a4fd2efe18a38f73c4c19a610c33ac39727c4dfa0618f2df567ce7f42ae` | 无 |
| `helpcodes/wubi86_helpcode.txt` | 145068 | `51b6f9d1c47ffa4dbaf24437d07eaec13e6bfd8ddcfb909c818e57471dfe4162` | 无 |
| `helpcodes/xiaohe_helpcode.txt` | 58178 | `bb869a3525ade912d3d71b5a02fd2c34b6563cc993d10052dd0036c796cfe5f9` | 无 |
| `helpcodes/zrm_helpcode_big_unique.txt` | 146587 | `e93ccc178465cbfdeb1e825eb1502fa779995566e95c6c109f6e81f4d2d98764` | 无 |
| `msime-bigram.bin` | 12000016 | `53c1561cead0314a12c37e5ad2656b064b6e87891ce5e180b602b68b5a57f0d5` | 无 |
| `msime-trigram.bin` | 12000016 | `8b0a51720e3f836ff7576ea330e9b14e2912218f8edf52dfd80a703991e8b601` | 无 |
| `msime-japanese.dat` | 66547565 | `83e093c5697ee81e3ccde63856e9131446e373d452854b4012ad34eb6efbe469` | 无 |
| `msime-mozc_LICENSE.txt` | 5734 | `44cdd923b91ea9199293abecc2762c70c87dbf1e581c027a94c416368d1a648c` | 无 |
| `msime-mozc_dictionary_oss_README.txt` | 5750 | `6b1de66bc6fa30e0b45dc45b8c8f6c57bd78aff923c261a3efffac8eb86f7bac` | 无 |
| `msime-wubi.db` | 142508032 | `2e1ff8eaaa4a6dee7fc0947c17c4bf58f5bf5fc5c8a2f87c2ed7ccbf9926b146` | 无 |
| `sentence-model.safetensors` | 4486280 | `86ac529510cb3b4968a5e6ade83ec8080f5b34a0a681e75c362accbbd387d1c1` | 无 |

#### 两套运行共用的 ONNX 模型（显式第二个参数）

| 路径 | 大小（字节） | SHA-256 | 说明 |
|---|---:|---|---|
| `target/ios/rerank-model-small/lm_step.ort` | 8220336 | `e036febfb8f7bdf941f1637be127ff539ea95b937a4c2a27f4c6ab897138fc6c` | A、B 共用同一份文件 |
| `target/ios/rerank-model-small/model.json` | 951 | `33e2b903a0d576730488864a007e67d518d8c7123572e6f4f77a80487fb5eda5` | 同上 |
| `target/ios/rerank-model-small/vocab.json` | 85613 | `d7fb2e70de9f0c2c65b822a8fbf604655bfef6d0dcd8f1975d73f1cd5ea7f038` | 同上 |

### 2.2 example 的参数与资源查找方式

- `glide26_onnx_eval` 的命令行是 `glide26_onnx_eval <EngineResources-dir> <onnx-model-dir> [diagnose]`（`crates/onnx-rerank/examples/glide26_onnx_eval.rs:210-217`）：
  - 第一个参数 `resources` 传给 `prepare_options`，是 EngineResources 目录；
  - 第二个参数 `model_dir` 显式用于读取 `lm_step.ort`、`model.json`、`vocab.json`，与第一个参数没有相对位置关系；
  - 第三个参数仅控制是否开启分段 profiling（`diagnose`），不影响正常评测数据；
  - example 把 `options.helpcode_fallback_resources` 设成同一个 `resources` 路径（同文件 `231-232`），在临时目录下准备会话；没有额外的资源路径参数。
- `glide26_eval` 的命令行只有 `glide26_eval <EngineResources-dir>`（`crates/engine/examples/glide26_eval.rs:381-396`），同样把 `options.helpcode_fallback_resources` 设成该目录，并在临时目录下准备会话。
- 两个 example 都关闭学习（`options.learning = false`），先做一笔 `ni'hao` 预热，再按固定合成数据集循环；`daily/center` 计时只包住 `session.glide`（和 `preview_glide`），`snapshot()` 在计时之外调用。
- `glide26_onnx_eval` 关闭内置 safetensors 模型并挂载外部 ONNX 打分器（`options.sentence_association.neural_keyboard = false`，`session.set_sentence_scorer(Some(sentence_scorer))`，同文件 `233-252`）；`glide26_eval` 打开内置模型（`neural_keyboard = true`，`glide26_eval.rs:394-395`）。

### 2.3 example 读取资源时的回退行为

代码中与两套资源差异有关的查找/回退路径如下：

1. **`msime-glide.bin`：两套都从兄弟目录命中，未走 SQLite 回退。**  
   `GlideLexiconBin::resolve`（`crates/engine/src/pinyin/glide/binary.rs:405-433`）依次尝试：
   1. `<resources>/msime-glide.bin`（直接路径）；
   2. `<resources>/../glide-lexicon/msime-glide.bin`（兄弟目录，iOS 随包布局）；
   3. `<fallback_resources>/msime-glide.bin` 与 `<fallback_resources>/../glide-lexicon/msime-glide.bin`。

   本次四个资源根（A 的 `target/ios/EngineResources`、B 的 `target/nk-reference/EngineResources`）都没有直接路径的 `msime-glide.bin`，但都在各自父目录的 `glide-lexicon/msime-glide.bin` 命中，且两份 SHA-256 相同，故都映射了同一份 `msime-glide.bin`。若第 3 步也找不到，会返回 `None`，会话退回 SQLite 路径（`session/glide.rs:310` 的 `glide_bin=missing_fallback_sqlite`）；本次未发生。两个日志中的 `[provenance]` 均为 `glide_bin=mapped ...`。

2. **`helpcodes/`：B 缺少时回退为空的辅助码表，不报错。**  
   默认 `helpcode_schema = "ziranma"`。`load_helpcode_keymap_with_fallback`（`crates/engine/src/helpcode.rs:172-189`）在主资源找不到 `helpcodes/zrm_helpcode_big_unique.txt` 时，若 `helpcode_fallback_resources` 是绝对路径就调用 `load_helpcode_keymap(fallback, schema)`。两个 example 的 fallback 都指向与主资源相同的目录，所以 B 在第二次查找仍缺失；`load_helpcode_keymap` 打开失败时返回 `Ok(HelpcodeKeymap::default())`（`crates/engine/src/helpcode.rs:149-150`），即空表，会话照常创建。完整资源 A 正常加载 `helpcodes/zrm_helpcode_big_unique.txt`。

3. **`msime-bigram.bin` / `msime-trigram.bin`：B 缺少时不复制、二元分查表返回 0。**  
   `prepare_runtime_paths` 的代次复制列表只有 `[BIGRAM_TABLE, TRIGRAM_TABLE]`（`crates/engine/src/user_dictionary/generation.rs:24`），`stage_generation_copies`（同文件 `871-916`）仅对存在的源文件复制；B 的资源目录没有这两个文件，代次目录里也没有。`SentenceNgramTables::load`（`crates/engine/src/lattice/decode.rs:191-198`）因此把 `bigram`/`trigram` 设为 `None`，`bigram_score` 返回 `0.0`（同文件 `211-215`）。完整资源 A 会带上这两张表。  
   注：日志 `[provenance]` 中的 `bigram=true` 指的是 `msime-glide.bin` 内部的音节二元先验表（`GlideLexiconBin::has_bigram`），不是 `msime-bigram.bin`；两套资源都映射了同一份 `msime-glide.bin`，所以这一项相同。

4. **`sentence-model.safetensors`：只影响 `glide26_eval` 对照，ONNX 主口径不读它。**  
   `glide26_eval` 打开 `neural_keyboard = true`；`QuanpinDictionary::set_sentence_association`（`crates/engine/src/quanpin/dictionary.rs:1199-1204`）只有在 `shared_sentence_model(resources/sentence-model.safetensors)` 返回 `Some` 时才把内置神经重排器加入 `rerankers`。完整资源 A 找到并加载；精简资源 B 没有该文件，返回 `None`，`rerankers` 为空，内置神经重排被跳过。`session/glide.rs:1689-1701` 的 `ensure_glide_lm_keyboard` 也是同样“缺失即 `None`”的静默回退。`glide26_onnx_eval` 设 `neural_keyboard = false`，改由外部 ONNX 打分器提供语境重排，因此两套资源下这一路径都不读该 safetensors 文件。

5. **其余仅 A 有的文件**：`msime-japanese.dat` 只在日文方案读取，`msime-wubi.db` 只在准备代次时尝试并入五笔表，`msime-mozc_*` 只是许可/说明文本；它们不在本次 26 键中文全拼滑行路径的读取链上。两套运行都没有把 A 的任何文件隐式回退到 B，也没有把 B 的文件回退到 A；除上述可选项外，两套实际使用的词典/滑行二进制/ONNX 模型哈希相同。

---

## 3. 六轮原始数字表

### 3.1 计时前负载检查与批次说明

- 首轮准备时 `uptime` 的 1 分钟平均负载高于 20（`2:55` 时约 `74.89`，`2:58` 降到 `14.87`），按规则等待后开始。  
- 第一次 6 轮跑完后发现同时有后台 `xcodebuild` / 模拟器测试占用 CPU，同一配置的轮间波动很大（例如 `daily/center commit p50` 在 `12.69–25.65 ms`），因此等后台测试结束后在低负载下重跑完整 A→B→B→A→A→B，并覆盖 `target/ios/26key-reconcile/` 下的轮次日志。下表与第 1 节均使用低负载重跑的 6 轮结果。
- 低负载重跑每轮开始前的 1 分钟平均负载（记录在 `target/ios/26key-reconcile/meta.log`，均为 1 分钟值 < 20，未标注“负载下测得”）：

| 轮次 | 执行顺序 | 配置 | 运行前 1 分钟负载 |
|---:|---:|---|---:|
| 1 | A→B→B→A→A→B 的第 1 轮 | A（完整） | 3.92 |
| 2 | 第 2 轮 | B（采样包同款） | 3.93 |
| 3 | 第 3 轮 | B（采样包同款） | 3.93 |
| 4 | 第 4 轮 | A（完整） | 3.93 |
| 5 | 第 5 轮 | A（完整） | 4.49 |
| 6 | 第 6 轮 | B（采样包同款） | 4.69 |
| 对照 1 | 同上顺序 | A（完整） | 4.69 |
| 对照 2 | 同上顺序 | B（采样包同款） | 4.40 |
| 对照 3 | 同上顺序 | B（采样包同款） | 4.53 |
| 对照 4 | 同上顺序 | A（完整） | 4.53 |
| 对照 5 | 同上顺序 | A（完整） | 4.40 |
| 对照 6 | 同上顺序 | B（采样包同款） | 4.20 |

每轮原始 stdout 保存在 `target/ios/26key-reconcile/`：

- 主口径：`onnx-A-1.log`、`onnx-B-2.log`、`onnx-B-3.log`、`onnx-A-4.log`、`onnx-A-5.log`、`onnx-B-6.log`
- 对照：`ctrl-A-1.log`、`ctrl-B-2.log`、`ctrl-B-3.log`、`ctrl-A-4.log`、`ctrl-A-5.log`、`ctrl-B-6.log`

### 3.2 主口径：`glide26_onnx_eval`（真机同款 ONNX 路径）

A = `target/ios/EngineResources` + `target/ios/glide-lexicon` + `target/ios/rerank-model-small`；  
B = `target/nk-reference/EngineResources` + `target/nk-reference/glide-lexicon` + `target/ios/rerank-model-small`。

| 轮次 | 配置 | `daily/center commit p50/p95` | `daily/center preview p50/p95` | `context/24 commit p50/p95` | `multi-stroke/16 last p50/p95` | `daily` Top1/Top3/Top10 | `context` Top1/Top3/Top10 | `multi` Top1/Top3/Top10 |
|---:|---|---:|---:|---:|---:|---|---|---|
| 1 | A（完整） | 8.51 / 19.86 ms | 2.39 / 5.72 ms | 5.46 / 9.50 ms | 6.66 / 14.15 ms | 46/48 · 48/48 · 48/48 | 23/24 · 24/24 · 24/24 | 16/16 · 16/16 · 16/16 |
| 2 | B（采样包） | 7.39 / 18.14 ms | 2.23 / 4.96 ms | 5.03 / 9.17 ms | 6.45 / 13.67 ms | 46/48 · 48/48 · 48/48 | 23/24 · 24/24 · 24/24 | 16/16 · 16/16 · 16/16 |
| 3 | B（采样包） | 7.21 / 17.85 ms | 2.19 / 4.45 ms | 5.04 / 9.13 ms | 6.32 / 13.76 ms | 46/48 · 48/48 · 48/48 | 23/24 · 24/24 · 24/24 | 16/16 · 16/16 · 16/16 |
| 4 | A（完整） | 7.80 / 18.36 ms | 2.19 / 4.53 ms | 5.19 / 9.48 ms | 6.91 / 14.81 ms | 46/48 · 48/48 · 48/48 | 23/24 · 24/24 · 24/24 | 16/16 · 16/16 · 16/16 |
| 5 | A（完整） | 7.81 / 18.98 ms | 2.18 / 4.47 ms | 5.07 / 9.57 ms | 7.50 / 14.46 ms | 46/48 · 48/48 · 48/48 | 23/24 · 24/24 · 24/24 | 16/16 · 16/16 · 16/16 |
| 6 | B（采样包） | 7.61 / 19.41 ms | 2.21 / 4.55 ms | 5.00 / 9.29 ms | 7.48 / 13.57 ms | 46/48 · 48/48 · 48/48 | 23/24 · 24/24 · 24/24 | 16/16 · 16/16 · 16/16 |

各轮均 `errors=0 unhandled=0 empty=0`，`pop-undo=16/16`，`[shi'yong] Top1=6/6`。唯一 `context` 未命中轮次相同，为固定合成样例中首位与目标差 1 名，两套资源一致。

中位数汇总（A 取第 1/4/5 轮，B 取第 2/3/6 轮）：

| 指标 | A 三轮原值 | A 中位数 | B 三轮原值 | B 中位数 | B 相对 A |
|---|---|---:|---|---:|---:|
| `daily/center commit p50` | 8.51 / 7.80 / 7.81 | 7.81 ms | 7.39 / 7.21 / 7.61 | 7.39 ms | -5.4% |
| `daily/center commit p95` | 19.86 / 18.36 / 18.98 | 18.98 ms | 18.14 / 17.85 / 19.41 | 18.14 ms | -4.4% |
| `daily/center preview p50` | 2.39 / 2.19 / 2.18 | 2.19 ms | 2.23 / 2.19 / 2.21 | 2.21 ms | +0.9% |
| `daily/center preview p95` | 5.72 / 4.53 / 4.47 | 4.53 ms | 4.96 / 4.45 / 4.55 | 4.55 ms | +0.4% |
| `context/24 commit p50` | 5.46 / 5.19 / 5.07 | 5.19 ms | 5.03 / 5.04 / 5.00 | 5.03 ms | -3.1% |
| `context/24 commit p95` | 9.50 / 9.48 / 9.57 | 9.50 ms | 9.17 / 9.13 / 9.29 | 9.17 ms | -3.5% |
| `context/24 preview p50` | 1.31 / 1.35 / 1.32 | 1.32 ms | 1.29 / 1.28 / 1.32 | 1.29 ms | -2.3% |
| `context/24 preview p95` | 3.27 / 2.82 / 3.19 | 2.85 ms | 2.81 / 2.83 / 2.89 | 2.83 ms | -0.7% |
| `multi-stroke/16 last p50` | 6.66 / 6.91 / 7.50 | 6.91 ms | 6.45 / 6.32 / 7.48 | 6.45 ms | -6.7% |
| `multi-stroke/16 last p95` | 14.15 / 14.81 / 14.46 | 14.46 ms | 13.67 / 13.76 / 13.57 | 13.67 ms | -5.5% |

> 注：`context/24 preview p95` A 三轮中位数为 `2.85 ms`，基于原值 `3.27 / 2.82 / 2.85`；B 为 `2.81 / 2.83 / 2.89` 的中位数 `2.83 ms`。

### 3.3 对照：`glide26_eval`（external ONNX 未挂载；内置 `neural_keyboard = true`）

该 example 的完整资源 A 会把 `sentence-model.safetensors` 装入 `rerankers` 并参与整句解码；B 缺少该文件时静默没有内置神经重排，且缺少 `msime-bigram.bin`/`msime-trigram.bin`。因此下表展示的是“两套资源按各自实际能力运行”的结果，不是同一算法在同一资源规模上的对照。

| 轮次 | 配置 | `daily/center commit p50/p95` | `daily/center preview p50/p95` | `context/24 commit p50/p95` | `multi-stroke/16 last p50/p95` | `daily` Top1/Top3/Top10 | `context` Top1/Top3 | `multi` Top1/Top3 |
|---:|---|---:|---:|---:|---:|---|---|---|
| 1 | A（完整） | 9.21 / 25.60 ms | 2.17 / 6.74 ms | 10.87 / 16.04 ms | 12.32 / 19.73 ms | 46/48 · 48/48 · 48/48 | 14/24 · 23/24 | 15/16 · 16/16 |
| 2 | B（采样包） | 6.48 / 16.81 ms | 1.67 / 3.45 ms | 4.05 / 8.49 ms | 3.90 / 11.29 ms | 46/48 · 48/48 · 48/48 | 14/24 · 24/24 | 15/16 · 16/16 |
| 3 | B（采样包） | 6.42 / 17.26 ms | 1.66 / 3.43 ms | 3.99 / 8.24 ms | 3.62 / 10.77 ms | 46/48 · 48/48 · 48/48 | 14/24 · 24/24 | 15/16 · 16/16 |
| 4 | A（完整） | 9.08 / 25.51 ms | 2.20 / 6.50 ms | 10.85 / 15.87 ms | 11.12 / 19.39 ms | 46/48 · 48/48 · 48/48 | 14/24 · 23/24 | 15/16 · 16/16 |
| 5 | A（完整） | 9.03 / 25.49 ms | 2.17 / 6.39 ms | 10.44 / 17.09 ms | 11.51 / 18.45 ms | 46/48 · 48/48 · 48/48 | 14/24 · 23/24 | 15/16 · 16/16 |
| 6 | B（采样包） | 6.47 / 17.90 ms | 1.86 / 3.85 ms | 4.05 / 8.39 ms | 3.69 / 10.75 ms | 46/48 · 48/48 · 48/48 | 14/24 · 24/24 | 15/16 · 16/16 |

中位数汇总：

| 指标 | A 中位数 | B 中位数 | B 相对 A |
|---|---:|---:|---:|
| `daily/center commit p50` | 9.08 ms | 6.47 ms | -28.7% |
| `daily/center commit p95` | 25.51 ms | 17.26 ms | -32.3% |
| `daily/center preview p50` | 2.17 ms | 1.67 ms | -23.0% |
| `daily/center preview p95` | 6.50 ms | 3.45 ms | -46.9% |
| `context/24 commit p50` | 10.85 ms | 4.05 ms | -62.7% |
| `context/24 commit p95` | 16.04 ms | 8.39 ms | -47.7% |
| `multi-stroke/16 last p50` | 11.51 ms | 3.69 ms | -67.9% |
| `multi-stroke/16 last p95` | 19.39 ms | 10.75 ms | -44.5% |

补充：`glide26_eval` 日志还输出 `long/center`、`long/cut23`、`daily` 的其他切角档与 `bilingual-en/16`，本表未展开；所有轮次 `errors=0 unhandled=0 empty=0`。该对照的 A/B 差异与 `neural_keyboard` 在缺少 `sentence-model.safetensors` 时静默关闭、以及缺少 n-gram 表的事实一致，不能用于把真机 `engine_ms` 的差距归因于完整资源。

### 3.4 长滑补充

两个 example 都不支持指定别的数据集或词长：`glide26_onnx_eval` 只接受资源目录、模型目录与可选的 `diagnose`；`glide26_eval` 只接受资源目录。按要求不修改 example。核对其固定的 `MULTI_STROKE_CASES` 后发现代码注释写“2–5 笔连续滑行”，但实际用例数组最长只有 4 笔（2 笔 ×5、3 笔 ×5、4 笔 ×6）。因此：**Mac 基准最长只到 5 笔连滑（实际固定用例最长 4 笔），真机 6 笔的滑行长度未知。**

---

## 4. 口径差异清单

### 4.1 Mac 基准实际计时范围

`glide26_onnx_eval` 的 `daily/center` 计时为：

- `let t1 = Instant::now(); match session.glide(&kb, &pts) { ... } let total_ms = t1.elapsed().as_secs_f64() * 1000.0;`（`crates/onnx-rerank/examples/glide26_onnx_eval.rs:296-302`，`session` 是 `msime_engine::host::Session`）；
- `preview` 计时只包住 `session.preview_glide(&kb, &pts[..mid.max(2)], &[])`（同文件 `282-284`）；
- `let snap = session.snapshot()?;` 在计时之后单独调用（同文件 `308`）；
- 其余条件：合成轨迹（中心/切点/偏移）、每进程独立临时 `user`/`cache`、`learning = false`、一笔 `ni'hao` 预热、默认单线程（没有 UI、没有 Swift 桥接、没有主线程调度）。

因此 Mac 基准的 `commit p50/p95` 是**纯 Rust 引擎的 `Session::glide` 调用内部耗时**（不包含 `host-api` 的 JSON 编解码、FFI、Swift 解码/快照，也不包含队列等待、主线程 hop 与渲染）。

### 4.2 真机 `engine_ms` 包含的全部步骤

已知真机口径在 `platforms/ios/SharedUI/core/MetasequoiaInputSessionBridge.swift` 第 1694–1713 行：

- 第 1694 行在 `MSIMEInputThread.shared.async` 后台闭包内记录 `let engineStartedAt = CACurrentMediaTime()`；
- 第 1695–1697 行解析 `sessionHandle`：优先 `capturedHandle`，否则从 `resumeEpoch` 取 `resumeState.liveHandle(for:)`；若为 0 则跳去构造诊断快照；
- 第 1703–1705 行 `request.withUnsafeBytes { bytes in ... }` 绑定请求字节指针，并调用第 1704 行的 `msimeClientGlideRaw(sessionHandle, ...)`；该函数声明在第 26 行 `@_silgen_name("msime_client_glide")`；
- 第 1706 行 `guard let value = try Self.decode(rawResponse) as? [String: Any]`：调用 `decode`（第 3426–3428 行）→ `decodeResponse`（第 3395–3424 行），执行 `strlen`、`JSONSerialization.jsonObject(with: Data(bytesNoCopy: ...))` 解析完整响应 JSON、校验 `"ok": true`、通过 `defer` 调用 `msimeClientStringFree` 释放 C 字符串，并取出 `envelope["value"]`；
- 第 1708 行 `snapshot = try Self.snapshot(value)`：调用 `snapshot(_:)`（第 3317–3372 行），把响应字典映射成 `MetasequoiaInputSnapshot`，逐项处理：
  - `value["view"]`、`view["candidates"]` 与 `rows.allSatisfy { $0["text"] is String }`、`view["preedit"]`、`view["reading"]`、`view["phrase_prefix"]`、`view["generation"]`、`view["page_count"]`、`view["editing_text"]`、`view["caret_position"]`、`view["punctuation_marks"]`、`value["commit_context"]` 的 `script_conversion`、`handled`、`commit`、`commit_cursor_suffix`；
  - 候选行逐行映射：`text`、`code`、`id`（`generation`/`index`）、`translation`、`annotation`、`source`（`strictInt`，0…255）、`fixed_position`（`strictInt`，0…255）、`highlighted`、`confident_correction`、`corrected`；
  - `local_mode`、`answered_by_pinyin_fallback`、`diagnostic`、全部九键字段（`nine_key_spellings`、`nine_key_reading`、`nine_key_single_character`、`nine_key_strokes`）、`grid_composing`、标点标记字段、`prediction`、`requires_candidate_selection`、`next_key_weights`（`decodeNextKeyWeights` 第 3374–3386 行对 26 个 `NSNumber` 逐项 clamp 成 26 个 `Float`）；
- 第 1713 行记录 `let engineFinishedAt = CACurrentMediaTime()`；`engine_ms` 由 `max(0, (engineFinishedAt - engineStartedAt) * 1000)` 计算（`platforms/ios/KeyboardExtension/Sources/keyboard/KeyboardViewController+Glide.swift:823` 及异步回调路径第 897 行）。

### 4.3 Mac 基准不包含、而真机 `engine_ms` 包含的部分

| 真机 `engine_ms` 包含的步骤（第 1694–1713 行及 callee） | 代码位置 | Mac `glide26_*` 计时是否包含 |
|---|---|---|
| `msime_client_glide` C ABI 调用本身：请求 JSON 反序列化（`parse_glide_request`、`serde_json`）、host-api 分发 | `crates/host-api/src/ffi/input.rs:919`、`:1091`；`crates/host-api/src/lib.rs:4039-4044` | 否（example 直接调 `msime_engine::host::Session::glide`） |
| runtime `dispatch` 的 `Action::Glide` 分发、`glide_with_readings_and_scores` 之外的 caps lock/快捷键改道、生命周期钩子 | `crates/host-api/src/lib.rs:4044`；`crates/input-runtime/src/runtime.rs:4474` | 否（只计引擎 `Session::glide`） |
| `complete_transition`、`lifecycle_after`、结果 `serde_json::to_value` 与 `response` 的 `{"ok":true,"value":...}` C 字符串封装 | `crates/host-api/src/lib.rs:4104-4107`、`:4039-4044`、`:4005-4014` | 否 |
| Swift `Self.decode(rawResponse)`：`JSONSerialization.jsonObject` 解析响应、校验 envelope、释放 C 字符串 | `MetasequoiaInputSessionBridge.swift:3395-3428` | 否 |
| Swift `Self.snapshot(value)`：把整个响应字典逐字段映射为 `MetasequoiaInputSnapshot`，包括逐候选行解析、九键字段、`next_key_weights` 26 项转换 | `MetasequoiaInputSessionBridge.swift:3317-3386` | 否（example 的 `snapshot()` 在计时器停止后才调用） |
| `request.withUnsafeBytes` 指针绑定、`sessionHandle`/`resumeEpoch` 解析与 `CACurrentMediaTime()` 取时 | `MetasequoiaInputSessionBridge.swift:1694-1705` | 否 |
| 真实触摸轨迹（点数、时间戳）与已学校准偏移；真实会话状态 | 设备端输入 | 否（Mac 固定合成轨迹、新临时会话、关闭学习） |

反过来，`engine_ms` **不包含** `enqueuedAt` 到 `engineStartedAt` 的排队等待、`engineFinishedAt` 到 `deliveredAt` 的主线程 hop、以及 `deliveredAt` 到 `renderFinishedAt` 的渲染；这些在真机时间线中分别记作 `queue_wait_ms`、`main_hop_ms`、`render_ms`，Mac 基准也没有这些 UI 阶段。两者都不包含的还有起滑判定与触摸采样之前的阶段。

### 端到端桥接耗时（待补）

以上仅列出代码口径差异，本任务未测量 `msime_client_glide` + `Self.decode` + `Self.snapshot` 的端到端实际耗时；端到端桥接实测由另一个任务补充。

---

## 5. 仍然不知道的事

- **6 笔真机样本的滑行长度**：`2026-12-19-s1-3-s6-device-verification.md` 的 26 键时间线样本只有 6 笔，报告未记录每笔的点数、滑行时长、笔画数或滑行字母长度；`glide-performance-timeline` 的这些分项无法从现有报告读出。Mac 基准的 `multi-stroke/16` 固定用例实际最长 4 笔，无法代表 6 笔或更长的真实滑行。
- **是否冷启动**：无法判断这 6 笔是否发生在键盘扩展进程刚启动、首次滑行、模型/词库首次映射或系统内存压力回收之后；也无法判断它们是稳态样本还是包含首次加载冷开销。Mac 每轮都是新进程（带一笔预热），但跨轮文件页缓存是热的；两套资源都在同一台空闲机器上测得。
- **设备状态**：无法从现有 6 笔时间线确认当时的电源模式、热降频状态、后台进程/内存压力、`MSIMEInputThread` 上是否有其他请求排队（排队另计 `queue_wait_ms` 但不等于无 CPU 竞争）、实际使用的键盘布局/横竖屏姿态（报告称全部竖屏）、学习数据与偏好状态，以及 6 笔样本中 `engine_ms` 是否混入了首次 ONNX 推理预热或模型懒加载。样本量只有 6 笔，且真机 `engine_ms` 与 Mac 计时口径不同，均不足以单独归因。

---

## 6. 补充实测：九键侧的真机/Mac 倍率与引擎内部分段

规划者复核时追加（2026-12-19 03:22–03:24）。目的：判断真机 26 键 `43–56 ms` 相对 Mac `7.4 / 18 ms` 的差距是否反常。

### 6.1 九键作参照

同一台 Mac、当前提交、采样包同款资源（`target/nk-reference/EngineResources` + `target/ios/rerank-model-small`），负载 3.8，`ninekey_glide_onnx_eval` 连跑三轮，原始日志 `target/ios/26key-reconcile/ninekey-onnx-B-{1,2,3}.log`：

| 轮次 | `daily/center commit p50/p95` | `daily/center preview p50/p95` | `multi-stroke/16 last p50/p95` |
|---:|---:|---:|---:|
| 1 | 2.53 / 5.93 ms | 1.45 / 3.40 ms | 3.85 / 6.13 ms |
| 2 | 2.55 / 5.84 ms | 1.45 / 3.39 ms | 3.47 / 4.53 ms |
| 3 | 2.58 / 5.92 ms | 1.59 / 3.45 ms | 3.50 / 5.07 ms |

真机九键是 202 笔稳态样本（[真机报告](2026-12-19-s1-3-s6-device-verification.md) 2.1 节）：`engine_ms` P50 `11.58 ms`、P95 `25.98 ms`。两者相除，真机约是 Mac 引擎内部的 **4.5 倍（P50）、4.4 倍（P95）**。

把同样的倍率套到 26 键：Mac 主口径 B 的中位数 `7.39 / 18.14 ms`，换算到真机约 **33 / 80 ms**。真机那 6 笔的 P50 是 `43.34 ms`、最大 `56.36 ms`，没有超出这个预期范围。**所以 26 键的真机数字并不反常：同一份引擎在真机上本来就比 Mac 慢约 4.4 倍，26 键和九键一样。** 资源差异、计时口径都不是原因，这 6 笔里是否还叠加了冷路径开销则无法从现有数据分辨（见第 5 节）。

### 6.2 引擎内部分段

`glide26_onnx_eval <资源> <模型> diagnose` 在采样包同款资源下输出引擎自己的分段（日志 `target/ios/26key-reconcile/onnx-B-diagnose.log`）。最慢的 12 条抬手（`total` 14.78–25.95 ms）各段的范围：

| 分段 | 范围 | 说明 |
|---|---:|---|
| `beam` | 2.38–9.14 ms | 集束搜索 |
| `lex_reg` | 0.81–2.82 ms | 常规词典求值，2,357–7,301 次 |
| `lex_long` | 0–8.75 ms | 长词词典求值，0–15,679 次 |
| `dict` | 2.23–8.91 ms | 词典查询 |
| `comp` | 0–3.70 ms | 组合，只在个别笔画出现 |
| `matcher` / `post` | ≤0.03 / ≤0.05 ms | |
| `rerank`（外部 ONNX） | ≤0.01 ms | |

外部 ONNX 重排在 Mac 上可以忽略；耗时在集束搜索、词典求值和词典查询上，都是 CPU 与访存型的工作，随单核速度和缓存行为伸缩。

### 6.3 由此更新的问题

原问题「43–56 ms 是真实引擎开销还是口径问题」的答案是：真实的设备端引擎开销。留下来的问题是 **4.4 倍从哪来**，候选原因都还没有证据：

- 硬件差异（M5 单核对手机大核）与热状态、低电量模式；
- 内存压力：键盘扩展常驻 77–86 MiB、上限约 177 MiB，映射的词典页被系统回收后每笔要重新缺页；
- `engine_ms` 里 FFI、JSON 解码、快照转换各占多少，真机与 Mac 都没测过；
- 那 6 笔都是同一进程里从九键切到 26 键之后的头几笔，可能叠加了冷路径。

对应的后续诊断：时间线已增加 `stroke_index`、`strokes_since_grid_change`、`sample_count_bucket` 三个匿名字段；计划再把 `engine_ms` 拆成 FFI、解码、快照三段并记录引擎调用期间的缺页数，等真机复采回答。

---

## 7. 原始日志索引

全部在 `target/ios/26key-reconcile/`：

- `onnx-A-1.log`、`onnx-B-2.log`、`onnx-B-3.log`、`onnx-A-4.log`、`onnx-A-5.log`、`onnx-B-6.log`：主口径 6 轮原始 stdout；
- `ctrl-A-1.log`、`ctrl-B-2.log`、`ctrl-B-3.log`、`ctrl-A-4.log`、`ctrl-A-5.log`、`ctrl-B-6.log`：对照 6 轮原始 stdout；
- `meta.log`：每轮开始前 `uptime` 与运行前后时间戳、返回码；
- `ninekey-onnx-B-1.log`、`ninekey-onnx-B-2.log`、`ninekey-onnx-B-3.log`：第 6.1 节九键参照的三轮原始 stdout；
- `onnx-B-diagnose.log`：第 6.2 节引擎分段剖析的原始 stdout；
- `smoke-onnx-A.log`、`smoke-onnx-B.log`：两套资源的首次试跑记录（未计入六轮统计）。
