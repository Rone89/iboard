# S0 固定对照、依赖核对与路径证明清单

日期：2026-12-17  
基线提交：`8ebd27515f`（`main`，工作区增量开发，未提交/未推送）  
工具链：`rustc 1.97.1 (8bab26f4f 2026-07-14)` · `Xcode 27.1 (27A9269)` · 目标架构 `arm64`

---

## S0.1 版本与资源清单

- **已验证精简词典源**：`target/nk-reference/EngineResources`（5 个精简核心文件：`msime-pinyin.db`、`msime-english.db`、`msime-others.db`、`msime-scowl_Copyright.txt`、`msime-dictionary-manifest.json`）
- **滑行二进制索引**：`target/nk-reference/glide-lexicon/msime-glide.bin`（SHA-256 `d1b6ca90b3c88a097525c688d81b638869d9f4fb7333b617febbd4458b256e7a`，与 `resources.sha256` 一致）
- **小重排模型**：`target/ios/rerank-model-small`（`lm_step.ort`、`model.json`、`vocab.json` 三项 SHA-256 与 `resources.sha256` 及 `resources/rerank-model.lock.json` 一致）
- **九键抬手补判回放基线**：`swiftc -O` 编译运行 `docs/measurements/2026-12-17-ios-glide/main.swift`，输出与 `lift.csv` `cmp` 逐字节一致（退出码 0）。
- **真机留存目标**：`RCe2027`（iPhone 18 Pro Max，UDID `00008160-001C311028434036`），当前已装变体 `iBoard 18pm`（`com.rayc.corvid.18pm`，`0.54.0 (1)`），重签使用 `~/Desktop/18pm证书`（Team `G933USCY46`，App Group `group.fa78a510e6f158e0.1`）。

---

## S0.2 关键依赖核对表

| 项 | 路径 | 归属与用途 | 核对结论 |
|---|---|---|---|
| `phrase_cache.rs` | `crates/engine/src/pinyin/glide/binary/phrase_cache.rs` | 仅在 `#[cfg(target_has_atomic = "64")]` 下由 `binary.rs` 引入；每份带词树索引使用 1024 槽 `AtomicU64`（8 KiB），缓存 1–3 音节静态 `word_trie_phrase_bonus` 分数 | 已接入 `GlideLexiconBin`，带 64 位原子守卫；无 64 位原子目标回退直算 |
| `lexicon_equivalence.rs` | `crates/engine/src/pinyin/glide/tests/lexicon_equivalence.rs` | `crates/engine/src/pinyin/glide/tests.rs` 引入，用完整矩阵验证带状 DTW 与无界词典打分排序等价性 | 仅测试模块，不进入生产二进制 |
| `glide_undo.rs` 及其测试 | `crates/engine/src/nine_key/glide_undo.rs`、`crates/engine/src/nine_key/glide_undo/tests.rs` | `nine_key.rs` 引入；维护 `GlideUndoPage` 栈（单页上限 16 KiB，最多 7 页），供 `pop_last_glide_stroke` 恢复上一笔九键组合态 | 已接入 `nine_key.rs` / `nine_key/glide.rs` / `session/mod.rs` |
| `short_english.rs` | `crates/engine/src/nine_key/short_english.rs` | `nine_key.rs` 引入；九键点按未达 `minimum_prefix` 时匹配 2–4 键精确短英文（含已有完整拼音时后置第 4 位守卫） | 已接入 `nine_key.rs` |
| `keyboard_resources.py` | `platforms/ios/scripts/keyboard_resources.py` | 由 `stage-resources.sh`、`build-app.sh`、`upload-testflight.sh` 及 `scripts/test-ios-keyboard-resources.py` 调用 | 本轮已扩展支持 `--profile slim \| full` 双配置校验 |
| ONNX 示例特性声明 | `crates/onnx-rerank/Cargo.toml` | 为 `calibrate`、`footprint`、`glide26_onnx_eval`、`ninekey_glide_onnx_eval` 声明 `required-features = ["runtime"]` | 已对齐，需配合 `ORT_LIB_LOCATION` |
| `_msime_client_select_any_edge` | `platforms/ios/HostAPI/exported_symbols.txt`、`crates/host-api/src/ffi/candidates.rs`、`crates/host-api/include/msime_client.h` | FFI 导出候选边缘选择符号，配套 `crates/host-api/src/tests.rs` 覆盖 | 符号声明、实现、头文件与导出表四端一致 |

---

## S0.3 双配置资源规则验证

- **精简真机包（`slim`，`MSIME_IOS_OMIT_ON_DEMAND=1`）**：
  - `stage-resources.sh` 仅拉取 `rerank-model-small`，并保留空的 `target/ios/rerank-model` 占位目录以适配 XcodeGen `type: folder` 拷贝；`keyboard_resources.py verify --profile slim` 拒绝非空 `rerank-model`、非空 `language-dictionaries` 及 7 个瘦包排除文件。
- **完整包（`full`，`MSIME_IOS_OMIT_ON_DEMAND=0`）**：
  - `stage-resources.sh` 拉齐 `rerank-model` 与 `rerank-model-small` 两档模型；`keyboard_resources.py verify --profile full` 校验 `desktop-dictionary.lock.json` 12 个文件、两档各 3 个模型文件、紧凑语法、`msime-glide.bin`，并在启用 `--require-languages` 时强制校验 `language-dictionaries.lock.json` 6 个文件。
- **单测结果**：`python3 scripts/test-ios-keyboard-resources.py`（6/6 通过）与 `python3 scripts/test-fetch-rerank-model.py`（通过）。

---

## S0.4 运行路径证明

- **索引容错单测** `missing_corrupt_magic_and_truncated_files_fail_safely`（`crates/engine/src/pinyin/glide/binary.rs`）：通过（exit 0），验证缺失文件、错误魔数与截断文件均安全返回 `None`。
- **26 键 ONNX 评测进程实测 `[provenance]`**（使用 `target/nk-reference/EngineResources` + `target/nk-reference/glide-lexicon/msime-glide.bin` + `target/ios/rerank-model-small`）：
  `backend=builtin_rust_engine nine_key=false glide_bin=mapped qp_entries=585495 en_entries=74067 bigram=true word_trie_nodes=233329 nine_key_index=true external_scorer=true builtin_neural_keyboard=false`
- **九键 ONNX 评测进程实测 `[provenance]`**：
  `backend=builtin_rust_engine nine_key=true glide_bin=mapped qp_entries=585495 en_entries=74067 bigram=true word_trie_nodes=233329 nine_key_index=true external_scorer=true builtin_neural_keyboard=true`
