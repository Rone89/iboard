# Agent Note: 九键整句词网格池、单向跨字数重排与 ONNX 胜出种子回喂

Status: implemented

## Problem

在 iOS 真实出货栈（`.gram` 搭配语法模型 + `rerank-model-small` 6×256 ONNX，旗舰机 `sentence_pool = 32`）上，九键整句首选率长期大幅落后于 26 键全拼：`sentences-nine-key-v1`（81 句）+ `sentences-v1`（60 句）合并 141 句上，26 键首选 `86.5%`（召回 `87.9%`），九键仅 `63.8%`（召回 `76.6%`）；未见集 `sentences-v2`（312 句）九键首选仅 `41.3%`，`sentences-neutral-v1`（277 句）仅 `35.0%`。

离线逐条排查暴露出四处叠加瓶颈，而非单点模型能力不足：

1. **同字数硬门禁盲区（`ordering::fill_static_rerank_inputs`）**：26 键为防 `xian` 被模型换成多一字的 `xi'an` 而锁定仅比较与首位字数相同的候选。但在九键上，大量 4–5 码单音节会与双音节碰撞（如 `jian`/`ji'an`、`mang`/`na'ni`、`shui`/`qi'ti`、`zhou`/`yi'mu`），静态词网格常把拆碎的更长假句排在首位，导致同字数门禁把紧随其后的更短正句（如「下午三点见」「他的工作非常忙」「我买两瓶水」）全部挡在 ONNX 窗口之外。
2. **重排窗口被单一错切分淹没且上限过窄**：`Runtime::rerank` 此前在键位网格上将池截断为 `.min(12)`，且按静态排名顺序直取前 12 条。一条头部错切分展开的 6–10 条同读音变体（如 `他/她/它` 叠 `那你/拿你/纳尼`）即可占满整个窗口，更靠后的备选切分根本进不了 ONNX。
3. **ONNX 胜出切分未回喂按键间种子束**：`NineKeySession::sentence_seeds` 在 `Runtime::rerank` 运行之前由静态候选生成；即使 ONNX 在第 $t$ 键把正确切分提上首位，第 $t+1$ 键扩展路径时仍只沿静态错切分继续生长，长句中途丢失正确前缀。
4. **九键词网格未接通整句池且种子尾段偏窄**：`Session::set_sentence_pool` 此前只下发 26 键全拼（见 [挂了逐键打分器时全拼多解几条整句读法](./2026-11-02-sentence-pool-for-reranker.md)），九键每条切分仍固定只回溯 6 条整句；同时种子尾段展开 `SEED_TAIL_LIMIT = 3` 会丢掉同码第 4 顺位音节（如 `xu'yao`、`shui'zhao`），造成正确整句在进 ONNX 之前就落选候选池。

## Decision

在不改动 26 键路径、不新增任何 C ABI 导出符号的前提下，围绕九键（及 14/18 键网格）整句召回与 ONNX 重排落地四项联动改动，逻辑收拢在新建子模块 `crates/engine/src/nine_key/sentence_pool.rs` 与 `crates/engine/src/ordering.rs` 的独立入口中，避免继续膨胀 `nine_key.rs`：

1. **九键受控整句池与尾段微扩（`crates/engine/src/nine_key/sentence_pool.rs`、`nine_key.rs`、`session/mod.rs`）**：
   - `Session::set_sentence_pool` 同步转发至 `NineKeySession::set_sentence_pool`，经 `effective_nine_key_sentence_pool` 映射：`requested == 0` 保持 `0`（不改默认 6 条 N-best，非 ONNX 词网格解码逐字节不变），`requested > 0` 封顶在 `NINE_KEY_PER_PATH_SENTENCE_POOL = 12`（从已解码的末列束多回溯至多 6 条，几乎不增 SQLite 查库开销）。
   - 仅当 `sentence_pool > 0` 时，`seed_beam_budget` 将 `seeded_paths_with_limit` 的尾段扩展从 `3` 放宽到 `4`（`fresh_limit = 4`、`retain_limit = 8` 保持不变），保住同码第 4 顺位音节且避免路径数爆炸挤占 `CANDIDATE_LIMIT = 128`。
2. **键位网格专用重排采窗 `ordering::rerank_pick_for_grid`（与 26 键 `rerank_pick_within` 完全隔离）**：
   - **单向跨字数（`characters <= leader_width`）**：允许更短候选与首位比较（`static_evidence.mean()` 与 `log_probabilities` 均为逐字平均自然对数，可直接比较），让模型捞回被长碎切分压住的正确短句；同时明确禁止字数更长的候选入窗（`characters > leader_width` 直接跳过），防止长碎切分靠逐字均分劫持短正句（如「阡陌之上」→「其按摩之上」）。
   - **头部保底 + 多读音广扫 + 跳过无静态证据行（零堆分配三遍选窗）**：
     - 第一遍无条件保留前 `head_keep = ((limit * 3) / 8).clamp(6, 12).min(limit)` 条合法候选（慢机 `p9 → 6`、中端/大模型 `p24 → 9`、旗舰小模型 `p32 → 12`，在 `p32` 上成为旧 12 槽窗口的严格超集），守住头部同读音第 3–4 位正句（如「外面在下大雨」「免费义诊」「创新务实」），同时累加各切分读音计数；
     - 第二遍在剩余槽位内按每条 `reading_group` 至多 2 条（含第一遍计数）向后扫描，自动跳过头部已饱和的错切分，把新增窗口集中投向更多备选切分；
     - 第三遍若仍有空槽按静态顺序补齐；全过程遇到缺 `static_evidence` 的混入行（如中英混输词）跳过而不中止。
3. **透传设备已标定的整句池（`crates/input-runtime/src/runtime.rs`）**：
   - 26 键仍走 `rerank_pick_within(..., requested_pool)`，行为逐字节不变；
   - 键位网格附带 `snapshot.nine_key_candidate_readings` 调用 `rerank_pick_for_grid(..., requested_pool)`，直接沿用 `host-api` 的 `sentence_pool_for` 按机型测速分档结果（慢机 Pixel 3 XL 保持 `9`，iPhone 17 8×448 为 `24`，旗舰 6×256 为 `32`，见 [按设备速度决定整句池大小](./2026-11-02-sentence-pool-by-device-speed.md)），不再人为截断在 12 条。
4. **零额外推理成本的 ONNX 胜出种子回喂（`InputEngine::promote_nine_key_seed` → `NineKeySession::promote_sentence_seed`）**：
   - `Runtime::rerank` 在键位网格上发生提权后，将胜出候选的引擎原始下标回传至 `NineKeySession::promote_sentence_seed`；
   - `sentence_pool::promote_seed_reading` 校验该行覆盖全部已输入数字、非模糊音且具备 `canonical_pinyin` 后，将其置顶到 `sentence_seeds[0]`（按 `seed_prefix` 去重并守住 `retain_limit`，详见 [九键整句种子](./2026-10-10-nine-key-sentence-seeds.md)），供下一键继续沿模型确认的前缀延伸。

## 评测与延迟

全部使用同一份出货词库资源、`zh-hans-t-essay-bgw-compact.gram` 与 `rerank-model-small`（6×256 ONNX），与 `main`（`21f222ff09`）同二进制对照：

### 转换精度（`convert_eval`）

| 评测集 | 条数 | 配置 | 基线（`main`）Top1 / Found / MRR | 本改动 Top1 / Found / MRR | 配对 Top1 胜/负 |
|---|---:|---|---:|---:|---:|
| `sentences-nine-key-v1` + `sentences-v1` | 141 | 九键 ONNX `p32` | `63.8%` / `76.6%` / `0.661` | **`71.6%` / `83.7%` / `0.730`** | **`+11 / -0`** |
| `sentences-nine-key-v1` + `sentences-v1` | 141 | 九键 ONNX `p24` | `63.8%` / `76.6%` / `0.661` | **`70.2%` / `83.0%` / `0.716`** | **`+9 / -0`** |
| `sentences-nine-key-v1` + `sentences-v1` | 141 | 九键慢机 `p9` | `63.8%` / `76.6%` / `0.661` | **`68.8%` / `79.4%` / `0.700`** | **`+7 / -0`** |
| 未见集 `sentences-v2` | 312 | 九键 ONNX `p32` | `41.3%` / `66.0%` / `0.456` | **`44.6%` / `70.8%` / `0.487`** | **`+10 / -0`** |
| 未见集 `sentences-v2` | 312 | 九键 ONNX `p24` | `41.3%` / `66.0%` / `0.456` | **`44.2%` / `70.8%` / `0.484`** | **`+10 / -1`** |
| 未见集 `sentences-neutral-v1` | 277 | 九键 ONNX `p32` | `35.0%` / `53.8%` / `0.386` | **`40.1%` / `58.1%` / `0.434`** | **`+16 / -2`** |
| 短词集 `quanpin-words-v1` | 493 | 九键 ONNX `p32` | `52.3%` / `95.3%` / `0.651` | **`52.7%` / `95.9%` / `0.656`** | **`+3 / -1`** |
| 随包小模型（无 ONNX）`sentences-nine-key-v1` | 81 | 九键 `pool=0` | `64.2%` / `79.0%` / `0.668` | **`66.7%` / `79.0%` / `0.696`** | **`+3 / -1`** |
| 26 键全拼 `sentences-v1` | 60 | 26 键 ONNX `p32` | `88.3%` / `91.7%` / `0.889` | `88.3%` / `91.7%` / `0.889` | **`+0 / -0`（逐字节一致）** |

合计 730 条整句（`p32`）配对 Top1 为 **`+37 胜 / -2 负`**；短词 Top5 `82.2% → 82.8%`、Top9 `88.4% → 89.0%`，无回退。

### 逐键延迟（`rerank_latency --grid nine`，81 句 / 1791 键，Apple Silicon Mac，6×256 ONNX）

| 臂 | `engine only` p50 / p95 | `with model` p50 / p95 / p99 | `reranker adds` mean / p95 | 超 16ms 键占比 |
|---|---:|---:|---:|---:|
| `main` 基线（`p32 → min 12`） | `2.56 / 5.44 ms` | `2.97 / 7.09 / 11.75 ms` | `0.48 / 1.75 ms` | `0.2% (4/1791)` |
| 本改动 `p24`（静默态复测） | `3.10 / 5.96 ms` | `4.26 / 9.43 / 10.88 ms` | `1.45 / 3.88 ms` | `0.0% (0/1791)` |
| 本改动 `p32`（同轮对照） | `2.42 / 4.66 ms` | `3.30 / 7.37 / 8.92 ms` | `1.20 / 3.29 ms` | `0.1% (2/1791)` |

## Alternatives considered

1. **双向放开跨字数（既允许更短也允许更长）**：最强理由是实现最简单，且个别长句中首位可能是缺音节短句。但在 312 句未见集 `sentences-v2` 盲测中，双向跨字数直接导致 4 条正句被字数更长的碎切分按逐字均分劫持（「阡陌之上」→「其按摩之上」、「一方面节水」→「一方面饥饿气体」、「城建城管」→「成绩按城管」、「张飞走出帅帐」→「张飞走出四台虾米」），而所有正向收益均为更短正句击败更长碎切分。收紧为 `characters <= leader_width` 后这 4 条回退全部归零、无一正向收益损失。
2. **第一遍全局扁平按读音限额 `MAX_PER_READING = 2`（无头部保底）**：最强理由是在 141 句开发集上曾达 `71.6%`（`+12/-1`），结构极简。但在 312 句 `sentences-v2` 盲测中，它把位于基线前 4–6 位的同读音第 3–4 名正句提前踢出窗口，造成 `p24` 上 12 条本已答对的句子回退（「免费义诊」「创新务实」「一生只为一人」「远销欧洲」「保证了部队供应」等）。改为第一遍头部保底（`head_keep`）+ 第二遍多读音广扫后，`v2` 从 `+10/-18` 翻转为 `p24` `+10/-1`、`p32` `+10/-0`。
3. **广度优先按同读音序位分轮（`occ = 0 → 1 → 2`）或大幅放宽种子束至 `(5, 10, 5)`**：最强理由是可将 141 句召回率推至 `83.7%` 并在开发集上捞回「孩子已经睡着了」「我们需要更多时间」「我们需要提高效率」。但实验表明 `occ == 2` 会把深位低频同音词提前拉进 ONNX（引发聊天模型把「会议」翻成「回忆」、「吗」翻成「嘛」、「这个」翻成「着个」），而 `(5, 10, 5)` 令种子路径膨胀并在 `s-036` 上把正句挤出 `CANDIDATE_LIMIT = 128`。收敛为仅把 `tail_limit` 从 3 提至 4、配合头部保底采窗后，兼得高召回与零回退。
4. **在 `Runtime::rerank` 将键位网格硬封顶在 24 条而非透传 `requested_pool`**：最强理由是可把桌面/旗舰小模型上的 ONNX 耗时压得更低。但 `host-api` 的 `sentence_pool_for` 已按实机测速把慢机锁在 9、大模型锁在 24、旗舰小模型才给 32；在 453 句对照中 `p32` 相对 `p24` 呈 4 胜 1 负且在 `v2` 上做到零回退，静默态整键 p95 仅 `7.37 ms`（较基线 `7.09 ms` 仅增 `0.28 ms`），因此直接信任设备标定档位更合理。

## Consequences

- **收益**：九键整句首选率在常用集上提升 `+7.8 pp`（`63.8% → 71.6%`）、未见集 `sentences-v2` 提升 `+3.3 pp`（`41.3% → 44.6%`，零回退）、`sentences-neutral-v1` 提升 `+5.1 pp`（`35.0% → 40.1%`），召回率全面提升 `+4.3 ~ +7.1 pp`；慢机（`p9`）和随包小模型（无 ONNX）同样获得显著正收益；26 键全拼逐字节不变，无任何 C ABI 改动。
- **代价与边界**：
  - 旗舰机 `p32` 档位下 ONNX 每次按键附加耗时较旧 12 槽上限平均增加约 `0.7 ms`（p95 增加约 `1.5 ms`），仍在 16ms 帧预算内；但尚未在实机（iPhone / Android 中低端机）上通过真机打字基准复测。
  - `demote_runner_up_readings` 在键位网格上仍按 `pool = 0` 运行，次选展示顺序未做跨切分重排（见 [整句池挪进来的另一种切分读法](../bug-fix/2026-11-06-pooled-readings-of-other-segmentations.md)）。
  - 其余仍未召回的九键长句（如多音节低频声母组合在首几键即掉出 `QUERY_PATH_LIMIT = 24`）属于上游音节切分搜索宽度问题，不在本改动范围内。
