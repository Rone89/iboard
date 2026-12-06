# Agent Note: 轻声助词加分只对非首音节生效并排除「着」

Status: implemented

## Problem

真机九键锁定 `zhe'bu'qu`（或 26 键打 `zhebuqu`）时，候选栏依次为「1. 着不去 | 2. 这不去 | 3. 着不屈 | 4. 着部曲 | 5. 这不」，日常短语「这不去」退居第二，前面和后面夹着不通顺的「着不去」「着不屈」「着部曲」；句中输入 `明天这不去`、`我觉得这太贵` 同样被解成「明天着不去」「我觉得着太贵」。

词库 `msime-pinyin.db` 只在口语读音 `zhei'bu'qu` 下收了「这不去」（1656；标准读音兼容召回见[口语合音词条的标准读音兼容召回与九键搭配整句可比分对齐](../feature/2026-12-06-colloquial-allophone-recall.md)），未走词表直出时的 `zhe'tai'gui`、`zhe'zhen'hao`、`zhe'mei'fa` 等仍靠词网格临时拼装。[单独的轻声助词也拿一份成词加分](../feature/2026-11-03-function-word-bonus.md)在建图时给 `('的', "de")`、`('地', "de")`、`('得', "de")`、`('了', "le")`、`('着', "zhe")` 单字边一律加 `FUNCTION_WORD_BONUS`（8.0 自然对数，相当于词频乘 $e^8 \approx 2981$），存在两处越界：

1. **首音节（`start == 0`）也拿加分**。轻声助词加分原本只为抵消「前字 + 助词」双字词条吞并末字时的成词奖励差（如「高铁 | 飘了」对「高铁票 | 了」）。第 0 列左边没有前字，图里不可能存在跨过 0 把首音节吞掉的双字边；而后附轻声助词在语法上也不能单独起头。
2. **`('着', "zhe")` 倒置了同音节内的字频次序**。`de` 的「的 / 得 / 地」（4.55 亿 / 3133 万 / 2870 万）与 `le` 的「了」（5201 万）本身就是各自音节的词频榜首，加 8.0 不改变同音节首选；唯独 `zhe` 的榜首是高频指示代词「这」（956 万），「着」（61.8 万）排在「者」（63.1 万）之后居第三。只给「着」加 8.0 让其等效权重飙升至 18.4 亿，在所有单字 `zhe` 边上反超「这」约 193 倍（+5.26 nat），连 `着 | 不屈`、`着 | 部曲` 都高过 `这不 | 去`（+1.6 到 +2.1 nat）。即便宿主挂上随包句子模型或 `rerank-model-small`，静态证据与神经分混合后仍被这笔虚高的词网格分压回第二位。

## Decision

收窄 `crates/engine/src/lattice/decode.rs` 中 `function_word_bonus` 的生效条件（部分取代[单独的轻声助词也拿一份成词加分](../feature/2026-11-03-function-word-bonus.md)的范围定义，其余权重与机制保持不变）：

- `start == 0` 的图边一律返回 `0.0`，只在 `start > 0`（前面确有音节可形成吞并竞争）时加 `FUNCTION_WORD_BONUS`；`build_graph` 与 `build_graph_borrowed` 的 `span_cache` 从第 0 列复用到后续列时补算该项，保证「这看着」「德才兼备的」等首尾同音节短语在非首列仍拿到准确分数。
- `FUNCTION_WORDS` 保留 `('的', "de")`、`('地', "de")`、`('得', "de")`、`('了', "le")`，移除 `('着', "zhe")`。
- 顺带补齐 iOS `KeyboardViewController.finishDictionarySessionResumed`：异步恢复词库会话完成后若处于空闲态，立即调用一次 `syncSurroundingContext()`，避免恢复期间 `textDidChange` 早退导致首键缺少光标前上文。

## 评测

用锁定词库与随包句子模型跑六套 `convert_eval`（1,764 条）：

- `sentences-v1`（60）、`sentences-v2`（312）、`sentences-neutral-v1`（1,105）、`sentences-particles-v1`（全拼 103、九键 103）首选与前五**逐句零变化**，「高铁票了」等助词用例继续命中首选。
- `sentences-nine-key-v1`（81）唯一变化 `nk-029` 回到已提交基线 `baseline-nine-key-sentences.json` 记录的「这叫衣服很好看」（此前靠首音节 `着 +8.0` 拼出的错词「着建议…」偶然保住切分种子）。
- 口语短语集中，`zhebuqu`（及九键锁定 `zhe'bu'qu`）、`mingtianzhebuqu`、`wojuedezhetaigui`、`zhetaigui`、`zhezhenhao`、`zhemeifa` 全部恢复「这不去」「明天这不去」「我觉得这太贵」「这太贵」「这真好」「这没法」为首选。

## Alternatives considered

- **只禁 `start == 0`，句中（`start > 0`）保留 `('着', "zhe")` 加分。** 实测句首 `zhebuqu` 能修好，但句中 `mingtianzhebuqu` 首选仍是「明天着不去」，`wojuedezhetaigui` 首选仍是「我觉得着太贵」——只要单字「着」比「这」高 5.26 nat，句中一切未收整词的「这 + 双字词」都会重现同一缺陷。
- **把 `('这', "zhe")` 也放进 `FUNCTION_WORDS` 一起加 8.0。** 「这」乘 $e^8$ 后等效权重达 285 亿，会把「记者」「作者」「或者」拆成「记 | 这」「作 | 这」「或 | 这」，破坏正常双字词切分。

## Consequences

- **收益**：「这不去」「明天这不去」「我觉得这太贵」等未收整词的「这 + 双字词」在 26 键与九键下均回到首位；首音节以 `le`、`de` 开头的合成短语不再被「了」「的」夺走词首；原有全拼与语气词评测集零退步。
- **代价**：四字以上「三字动词 + 着」在词库未收整词且后两字恰有同音双字词时，「着」不再享受 +8.0 补贴，需靠词频与二元表竞争；汉语三字动词极少带动态助词「着」，实测 1,764 条评测集无一例受影响。

## Verification

- `crates/engine/src/lattice/decode.rs` 的 `function_word_bonus_does_not_invert_zhe_or_corrupt_opening_syllable` 与 `a_lone_function_word_competes_with_entries_that_swallow_it`：验证句首 `zhe'bu'qu` 与句中 `ming'tian'zhe'bu'qu` 均以「这不去」「明天这不去」居首，且首尾同音节跨 `span_cache` 复用时末列助词仍获得 `FUNCTION_WORD_BONUS`。
- `cargo test -p msime-engine --lib lattice::`、`cargo test -p msime-input-runtime --lib` 及真机 `RCe2027` 装包验收通过。
