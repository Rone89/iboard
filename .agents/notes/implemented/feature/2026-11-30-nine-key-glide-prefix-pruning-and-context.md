# Agent Note: 九键滑行多音节加分防幻觉、零拷贝词前缀展开剪枝与同码前文重排

Status: implemented

## Problem

在 [拼音九键支持滑行输入](./2026-11-23-nine-key-glide-typing.md) 落地后，对 49 词 × 4 档（中心、偏移、切角、切角并偏移）九键合成轨迹做分阶段拆解，暴露出三个核心瓶颈：

1. **多音节 `phrase_bonus` 过高诱发幻觉插字**：`score_sequence_dictionary` 原先对整词按 `1.05 * (n - 1).min(3)` 线性加分（2 音节 `+1.05`、3 音节 `+2.10`、4 音节 `+3.15`），每多拆一个音节白送 `+1.05`，远高于几何新增一个音节的代价（`SYLLABLE_COST = 0.42` + `INTRA_REPEAT_COST = 0.08`）。结果在中心轨迹 13 笔数字串失配中，有 9 笔是凭空插入 `de(33)` 或路过键凑 3–4 字词反超原词（如 `米饭 → 你的答案`、`鸡蛋 → 记得到`、`商店 → 上的高`、`姐姐 → 记得记得`、`爷爷 → 我的我的`、`电话 → 电吉他`、`密码 → 莫里纳`）。
2. **拼音展开盲目按槽名次和截断且重键假设易被挤出**：`expand_pinyin_sequences` 仅按各槽读音名次和做笛卡尔展开，既容易把低名次槽位组合的真实多音节词挤出，又产生大量无效键查询 SQLite；`decode_nine_key_hypotheses` 终态按纯几何代价截断时，无重键短路径会挤掉同折叠键序下的重键/边界变体。
3. **同数字串高冲突词缺乏末端前文消歧**：即使数字串已完全准确（如 `949826`「医院/资源」、`526744`「老师/老是」），`NineKeySession::refresh` 仅按静态词频排同码候选，存在明确上文时也无法把贴合语境的词提到首位。

## Decision

遵循不往巨型文件继续堆代码的约定，新建独立模块 [crates/engine/src/nine_key/glide_prune.rs](../../../../crates/engine/src/nine_key/glide_prune.rs) 并在 [crates/engine/src/nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)、[crates/engine/src/nine_key.rs](../../../../crates/engine/src/nine_key.rs) 与 [crates/engine/src/pinyin/glide/binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs) 中以最小接线接入：

1. **递减多音节整词加分（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：
   - 将 `score_sequence_dictionary` 的 `phrase_bonus` 改为递减曲线：`n <= 1 → 0.0`、`n = 2 → 0.90`、`n = 3 → 1.12`（边际 `+0.22 < SYLLABLE_COST 0.42`）、`n >= 4 → 1.28`（边际 `+0.16 < SYLLABLE_COST 0.42`），从数学上杜绝凭空插入多余音节净赚分，同时保留真实 2–4 字词的几何优势。
2. **单遍早停的重键/边界多样性筛选（`select_diverse_hypotheses`）**：
   - 在 `config.hypothesis_limit` 预算内，前 75% 席位留给全局几何代价最优的去重数字串，剩余 25% 席位在有界扫描窗口（最多 `limit * 6` 条去重数字串，填满即 `break`）内优先保护与前 3 条主折叠键序共享物理路径的重键/边界变体（如 `226634`/`22634`、`22694`/`2694`、`2464426`/`246426`、`34944`/`3494`、`24/224/244`、`74/744`、`64|426`）。
3. **零拷贝词前缀树引导的拼音展开（`expand_pinyin_sequences_with_trie`）**：
   - 在 `GlideLexiconBin` 暴露 `word_trie_step` / `word_trie_word_cost` / `word_trie_best_cost` 三个零拷贝查询接口，由 `NineKeySession::glide_lexicon_bin` 懒加载并复用到 `DigitSyllable.reading_syl_ids`（与 `intact_pinyin_list()` 下标同源）。
   - 存在 `MSGL` v2 词前缀树时，展开上限收紧至 `min(output_limit, 10)`：7 个席位优先给词前缀树命中的真实词前缀/整词，固定预留 3 个树外兜底席位覆盖人名、生僻词、组合短语与跨笔词；已由词前缀树确认为完整词典词的序列不再向 SQLite 追加冗余组合拆词子键；缺失 `msime-glide.bin` 时自动退回原名次和展开。
4. **同数字串候选前文重排（`rerank_same_digit_candidates_by_context`）**：
   - 在 `NineKeySession::glide` 写回数字串后，若存在 `rescoring_context` 或活跃组字语境，复用 [26 键跨拼音重排](./2026-11-30-glide-26key-cross-pinyin-rerank-and-preheat.md) 中新增的 `QuanpinDictionary::context_log_bonuses`，对前排连续覆盖全长且无固定位的词典候选按 `ln(weight) + 1.15 * context_bonus` 温和重排。
5. **后续真机反馈迭代：九键整词双通道直评、音节先验解耦与跨数字串联合重排（[nine_key/glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）**：
   - **整词直评双通道（零拷贝复用 `msime-glide.bin`）**：按起止九键映射 `26×26` 高频分桶（按距首尾采样点升序排桶），以 `u64` 折叠键序缓存几何代价（命中率 >95%），结合精确折叠路径 DP（含多尺度曲率 `turn` 中段对齐放宽与首尾锚定）与 SHARK2 锐角/Chaikin 圆角带状 DTW，补齐每音节结构成本（`0.36`）与超额隐藏重键罚分（1 次隐藏重键零罚分，仅 >1 次起罚），同时在存在整词通道时收紧音节束宽以降延迟。
   - **消除音节先验双重计权与切分误杀**：`BeamState.prior` 仅用于 `prune_beam` 与 `completed` 排序，不再写入纯几何代价 `geom_cost`；`BOUNDARY_REPEAT_COST` / `INTRA_REPEAT_COST` 降为 `0.02` 平局微调；`select_diverse_hypotheses` 按 `syllable_ids` 去重，防止同数字串不同音节切分（如 `64|326` `米饭` vs `643|26` `nie'an`）在查词前互相误杀。
   - **跨数字串联合候选重排与简拼前缀降权**：`build_joint_candidates_for_batch` 统一按 `geom_cost + rel_freq - phrase_bonus - ctx_bonus` 对所有竞争数字解释（如 `3494` 与 `34944`、`22634` 与 `226634`）的真实汉字排序并同步写回胜出 `best_digits`（`preview_glide` 与 `glide` 共用）；`demote_prefix_completions` 将未滑全的简拼前缀补全（如 `2694` 下 6 字母的 `an'zhao`「按照」）降权至精确覆盖滑行长度的候选之后，并取代旧版不看词频直接硬插第 2–3 位的 `runners` 注入。
6. **第二轮全面对齐（项 1–4，新增独立模块 [nine_key/glide_adapt.rs](../../../../crates/engine/src/nine_key/glide_adapt.rs)）**：
   - **连续速度剖面、`PauseAnchor` 形状透传与凸偏离防单字捷径（项 1）**：`resample` 插值保留时间戳并计算各向同性相对速度 `rel_speed` 与蓄意减速谷 `slow_valley`（对无时间戳/匀速合成轨迹零影响）；高速路过中段键（如对角滑过中心 `5`）在 `align` 施加额外罚分，减速谷与停留统一汇总为去重 `NineKeyPauseAnchor` 透传进 SHARK2 形状通道；`lines` 垂直偏离改为凸型 `dist * (0.55 + 0.55 * dist)`（且仅在远离起止键 `> 0.55` 处计跳过停顿/拐点罚分），辅以 `collapsed_arc_mismatch_penalty` 遏制高频单字（`被`/`也`）在切角长轨迹上劫持多字词。
   - **误滑防重复记忆（项 2）**：`NineKeyRejectedGlide` 在 `Command::Cancel`、退格删空刚滑出的组字或秒删回滚（`undo_last_learning`）时记录被拒首词与读音，紧随重滑时对被拒词/读音施加 `+2.40` 罚分令次优词（如拒「第一」→「地址」）直接升至首位；成功选词上屏（`select`/`finish`）或切换输入框（`Session::reset_commit_context` → `clear_rejected_glide`）时立即清空，绝不跨输入框污染。
   - **8 键分横竖屏拇指偏移自适应校准与个人九键滑行词频（项 3）**：`NineKeyGlideCalibrator` 在 `learning` 开启时按竖屏/横屏分别以带收缩与硬上限（`±0.40` 键距、单点离群拒绝 `> 0.85`）的 EWMA 对确认单笔词执行折叠九键逆向对齐，并维护个人高频九键滑行词计数，批量落盘到 `nine_key_glide_calibration.json`；同时将联合重排产生的真实词典候选源修正为 `CandidateSource::Database`，恢复选词调频与个人二元/三元语境学习。
   - **连续多笔九键联合重排与完整上下文叠加（项 4）**：新增 `build_joint_consecutive_candidates_for_batch`（`preview_glide` 与 `glide` 共用），在同一联合评分池里竞争跨笔整词（`-0.55` 整词优势）与合成词（`+0.90` 拆词代价，防止单字超高词频压过跨笔整词），对续滑词部分以 `rescoring_context + prefix_word` 完整上下文打语境分（联合重排上下文权重提至 `0.85`），并统一执行 `demote_prefix_completions` 与按需 `rerank_sentences`。
7. **连续同键短滑音节召回与读音优先多样性（针对 `cao`/`bao`/`ban`/`can`/`bai`/`bang`/`cang`/`dong`/`feng`/`tuo`/`tuan`/`tong`/`chong`）**：
   - **短路径双音节加分分级（[nine_key/glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）**：在 `rank_joint_nine_key_candidates` 中按候选折叠键长 `collapsed_digit_len(digits)` 对 2 音节 `phrase_bonus` 分级：`<= 2` 键给 `0.20`、`3` 键给 `0.45`、`>= 4` 键保持 `0.90`，防止 2–3 键短滑时低频双字词（如 `264` 下的 `案例/把你/办理/玻璃`、`86` 下的 `涂抹`、`826` 下的 `吐槽/图案`）靠固定 `+0.90` 补贴把真正同路径单音节高频字（`帮`/`藏`/`托`/`脱`/`团`）挤出首屏，同时对 4 键及以上多音节词零影响。
   - **同路径单音节读音优先多样性（`rank_joint_nine_key_candidates`）**：当联合重排首位为单音节时，先把各几何竞争读音的 #1 代表字依次排入前排（上限 8 个读音），防止头两个读音的 4 个同音字占满首屏把同路径其他读音（如 `2→6` 上的 `cao`/`can`/`bo`/`ao`、`2→4` 上的 `bai`、`2→6→4` 上的 `cang`、`3→6→4` 上的 `feng`）挤出候选栏；与首位折叠键序完全一致的读音（`collapsed_digits_eq`）放宽预算至 `best_score + 2.55`（需 `weight >= 10_000`）以跨越「从/等」等千万级虚词频差，异路径邻居则收紧至 `best_score + 1.25`，避免邻键杂音抢占首屏读音位。
   - **联合候选池扩容与首键小晃灵敏度调优（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：`build_joint_candidates_for_batch` 的 `query_keys` 上限 `24 → 32`、单读音行取 `5`、落地候选上限 `12 → 32`；左侧「选拼音」上限 `ALT_SPELLING_LIMIT` 由 `8 → 10`；首键微晃检测 `detect_start_key_repeat` 略微放宽（`seg >= 0.12`、`max_r >= 0.13`、`local_arc >= 0.34`、`ratio >= 1.65`）且 `START_REPEAT_LOOP_BONUS` 提至 `0.90`，使直滑与首键轻晃两种习惯都能稳定打出 `cao`/`bao`/`ban` 等连续同键音节。
8. **真机读音/拼写栏同步、回退 `msime-glide.bin` 解析与清洗读音先验融合**：
   - **全链路同步 `nine_key_reading` 与 `nine_key_spellings[0]`**：在 [nine_key.rs](../../../../crates/engine/src/nine_key.rs) 提取 `sync_reading_and_spellings_from_leader` 于 `NineKeySession::glide` 末尾合并/重排后同步更新 `self.reading` 与 `self.spellings[0]`；同时在 `SessionSnapshot` 与 `EngineSnapshot` 为九宫格非空候选附带 `nine_key_candidate_readings` / `nine_key_candidate_spellings`（26 键与空候选零分配），由 `Runtime::promote_row` 与 `Runtime::apply_candidate_order` 调用 `sync_nine_key_presentation_leader`（并同步接入 [transform.rs](../../../../crates/input-runtime/src/transform.rs)，视图旋转对应的引擎下标映射由 [修复运行时重排旋转九键候选拼音后点选错位](../bug-fix/2026-12-10-runtime-nine-key-spelling-engine-order.md) 补齐），彻底消除引擎或运行时重排后顶部拼音条仍停留在旧首候选（如候选首位已出 `香蕉` 顶部仍显示 `zhang'liao`、或首位已换成 `ban'mei` 顶部仍停在 `cao'mei`）的脱节。
   - **在线更新下透传 `helpcode_fallback_resources`**：在 `NineKeySession` 新增 `set_helpcode_fallback_resources` 并于 `Session::new` 接线，使 `GlideLexiconBin::resolve(&self.paths, self.helpcode_fallback_resources.as_deref())` 在 App Group 启用 `selected_update` 覆盖 `paths.resources` 时仍能命中随包兄弟目录 `glide-lexicon/msime-glide.bin`。
   - **融合 `msime-glide.bin` 清洗读音先验**：在 [pinyin/glide/binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs) 新增零拷贝 `word_trie_reading_cost`，于 `score_sequence_dictionary` 与 `rank_joint_nine_key_candidates` 中按批内 `within_rel` 还原 `75% 清洗词前缀树读音先验 + 25% SQLite 原始权重`（仅对命中前缀树的候选生效，单元测试无 `.bin` 时零改动），在 `msime-pinyin.db` 受限于锁定 `dict-v2.1.2` 时依然让 `香蕉 (xiang'jiao)`、`草莓 (cao'mei)` 稳定排至首位，同时保持同音选词顺序与个人学习权重。
9. **基于 117 笔真机九键实录（`nine-key-glide-traces.jsonl`）的系统性失配修复**：
   - **消除幻觉邻键与零步假折返（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)、[nine_key/glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)）**：实测真机相邻键距为横 `1.078` / 纵 `1.143` 键格，原 `REACH = 1.15` 使站在键心即泄入未触及邻键，且 `segment_cost` 在 `b == a + 1` 直接返回 `0.0` 允许在两键交界处零代价塞入逆向折返（`7→4→6` 连续 7 次误判 `744746 视频`、`9→4` 误判 `9454 自己`、`7→4→6→9→4→6` 误插 `3` 变 `深圳`/`身心`、`评价` 误插 `2` 变 `商家`）。现将 `REACH` 收紧至 `1.04`（严低于相邻键距且保留切角可达性），对 `cell_d > 0.65` 键外未进入邻键施加二次凸对齐罚分（系数 `6.5`，超过 `0.80` 不享拐角放宽），在 `segment_cost` 加入 O(1) 有向位移护栏（`progress <= 0.0` 即施加逆向罚分），并将 `collapsed_arc_mismatch_penalty` 扩展为双向（对模板长度超过轨迹 `1.62×` 且超出 `1.50` 键距的虚构绕路加罚），同时将 `NINE_KEY_FAST_PASS_ALIGN_PENALTY` 提至 `0.55`、`LEX_EXCESS_REPEAT_COST` 提至 `0.24`。
   - **大桶 4 字长滑 `min_len` 零拷贝过滤（[pinyin/glide/binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs)）**：原 `for_each_quanpin_bucket_filtered_budgeted` 在掩码与词长过滤前就截断前 `240` 条，导致大桶（如 `('z','g')`）被短词占满而漏扫 16 键 4 字词「招商银行」。新增 `for_each_quanpin_bucket_len_filtered_budgeted`，按轨迹弧长保守下界 `min_len` 零开销跳过不可能短词并仅对通过过滤的条目计入配额，4 字长滑在数毫秒内直达目标词。
   - **两笔续滑跨笔前缀网格回溯与拼词权重隔离（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）**：在 `build_joint_consecutive_candidates_for_batch` 纳入同数字串全读音（`self.spellings`）及未锁定首笔的跨数字串备选读音（`self.glide_alt_spellings`，经 `reading_matches_digits` 严格校验，胜出时写回替换未锁定前缀数字串），实现类似 Gboard 的跨笔回溯（首笔 `2→6` 落 `按(26)` 续滑 `6→3→4` 直接翻出 `草莓(226634)`、首笔 `9→4→2→6` 落 `一般(94226)` 续滑 `7→4→2→6→4` 翻出 `招商`）；同时修正 `combo_rows` 不再盗用整词 `word_trie` 先验与 `phrase_bonus`，并在存在跨笔整词时对单字尾词千万级字频按 `1/30` 归一化，根治 `到没/品新/办没/找上` 反超 `倒霉/拼音/草莓/招商` 的倒挂。
   - **修正 `word_trie` 缺失项倒挂与个人词频封顶（[nine_key/glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs)、[nine_key/glide_adapt.rs](../../../../crates/engine/src/nine_key/glide_adapt.rs)）**：当批内存在 `word_trie` 命中时，未入清洗树的多字母生僻读音（如 `zi'zhuang` 自装）改按 `sqlite_rel + 0.80`（`score_sequence_dictionary` 为 `+0.75`）避免反超树内高频词（如 `xi'zhuang` 西装）；`NineKeyGlideCalibrator` 个人词频加分提至 `scale = 0.50 / max = 1.85`，使用户显式选 3–4 次的偏好词（如「二手」「滑行」）能真正压过静态高频同码词。

## Alternatives considered

- **为九键单独新建一套内存 SQLite 词前缀表**：会在首次九键滑行时增加额外 SQLite 全表扫描与数 MB 堆内存占用（对 iOS 键盘扩展 Jetsam 风险高）；复用已随包分发的零拷贝 `mmap` `msime-glide.bin`（`MSGL` v2 `WordTrieLayout` + `421×421` 音节二元表）零额外内存拷贝、零启动扫描开销。
- **不在 `select_diverse_hypotheses` 上加扫描上限**：实测在 6 音节束搜索产生数万条 `completed` 时全量遍历克隆 `String` 会把 `commit p95` 拖慢至 100–220 ms；改为单遍早停（`max_unique_scan = limit * 6`、填满即 `break`）后时延回落至与基线持平。
- **把九键 8 键偏移混进 26 键 `GlideKeyCalibrator` 的 `a..z` 26 槽 JSON**：九键键宽约为 26 键的 3 倍且每键共享 3–4 字母，混存会导致 26 键与九键互相污染偏移量；独立为 `nine_key_glide_calibration.json` 按 `2–9` 八键 × 横竖屏分桶最干净安全。
- **仅靠强迫用户在首键画大圈或在词库里硬编码拉高 `cao`/`cang` 权重**：强迫画圈会破坏九键单手快速直滑的肌肉记忆，硬编码拉权会误伤正常点击与上下文排序；通过同路径读音优先多样性 + 短路径双音节加分分级，同时兼顾直滑首屏直达与首键轻晃优先，且零破坏点击/长词排序。
- **把 `REACH` 直接砍到 `0.95` 并对 `tpl_ratio > 1.25` 一刀切加罚**：实测虽能在真机直滑上再快 3 ms，但会把 49 词 `cut`/`cut_offset` 切角档 Top1 从 `37` 拉低至 `26/23`（误伤重度切角的 `米饭/鸡蛋/妈妈/视频`）；改用 `REACH = 1.04` + 仅惩罚真正逆向/零进展 `progress <= 0.0` + 键外凸对齐 `6.5` + `tpl_ratio > 1.62` 后，兼得真机去幻觉与切角鲁棒性。

## Consequences

- **收益**：
  - **117 笔真机九键实录验证（冷启动零学习）**：
    - 91 笔真机独立单笔轨迹：Top1 `34 → 38/91`（+4，零回退）、Top3 `50 → 52/91`（+2）、Top10 `74 → 75/91`（+1），p50 时延 **`20.4 → 15.3 ms`（-25%）**：16 键 4 字词「招商银行」从 `MISS` 跃至 **#1**，「评价」#2 → **#1**，「拼音」两笔分别 #4/#2 → **#1**，`7→4→6` 连续 6 笔彻底摆脱 `744746 视频` 回归 `746`。
    - 18 组真机两笔续滑对：冷启动 **Top1 12/18（66.7%）、Top3 13/18（72.2%）、Top10 18/18（100%）**（「草莓」5/5 首笔即便落「按」全自动回溯为 #1、「倒霉」首笔落「但」自动回溯为 #1、「太子」#1、「拼音」5/6 直接 #1 且另 1 笔 #2、「招商」首笔落「一般」自动回溯出 #4）。
  - **49 词 × 4 档九键合成回放（锁定 `dict-v2.1.2` + 清洗版 `msime-glide.bin`）**：
    - `center`：Top1 `39/49`、Top3 `47/49`、Top10 `48/49`（100%），commit `16.5 / 36.9 ms`；
    - `offset`：Top1 `38/49`、Top3 `47/49`、Top10 `48/49`（100%），commit `14.1 / 34.5 ms`；
    - `cut`：Top1 `36/49`、Top3 `44/49`、Top10 `47/49`，commit `12.8 / 33.4 ms`；
    - `cut_offset`：Top1 `36/49`、Top3 `42/49`、Top10 `47/49`，commit `13.2 / 31.0 ms`。
  - **36 条连续同键短滑直线探针**：保持 **Top1 9/36、Top3 29/36（80.6%）、Top8 33/36（91.7%）、Top10 35/36（97.2%）**（零回退）。
  - 26 键 72 笔真人实录复验保持 `57/72` Top1、`64/72` Top3、`71/72` Top10（零回归）。
  - 真机交互体验闭环：选词即可触发个人词频与 8 键拇指偏移学习，误滑取消/删空后紧随重滑直接翻出次优词，连续多笔九键与实时预览保持同序且吃到完整上下文。
- **代价与后续关注**：
  - 无上文单笔基准中剩余未进 Top1 的词几乎全部是同物理折叠路径的静态高频同码词冲突（如 `第一/地址`、`各个/哥哥`、`资源/医院`、`表示/超市`、`强调/商店`、`线上/招商`、`观众/滑行`、`的时候/二手`），现已由语境消歧、个人词频（封顶已提至 `1.85`）与误滑防重复在真实连续输入流中解决。
  - **基于 117 笔真机实录与最新 9 笔真机复测（`226–234`）的几何防幻觉迭代**：
    - `ShapeContext` 保留 180° 折返顶点不被 Chaikin 圆角截短（防止 `7→4→7→4→6` 折返尖刺被切短后绕过 DP 逆向护栏在停顿 `7→4→6` 上误出 `视频`），并新增逐键最小键格距离 `min_key_cell_d` 与未触达内部键二次凸罚分（`SHAPE_OUT_OF_KEY_WEIGHT = 18.0`）。
    - 收紧 `NineKeyDecoder::new` 键外（`cell_d > 0.65`）对齐罚分（取消 `y_align_scale` 纵向阻尼、系数 `6.5 → 18.0`），并将 `segment_cost` 有向推进下限从 `progress <= 0.0` 收紧至 `min_progress = (len * 0.20).min(0.25)`，根治沿第 2 行键体上沿平直滑 `7→4→6` 误出 `7426 前` 或 `74526 思考`。
  - **基于 136 笔真机实录（`jsonl_3`）的 4 项系统性优化**：
    - `ShapeContext` 改为按模板弧长比例局部窗口校验每个内部键（解决起点触达 `9` 掩盖中段 `4→9→2` 偏键），并在 `score_collapsed_path_dual` 对长路径 `t.min(s)` 补齐长度尺度与混合加权；
    - `score_nine_key_binary_lexicon` 按中文声母频度重排 `DIGIT_LETTERS`、新增仅含合法全拼韵尾的 `DIGIT_FINAL_LETTERS` 跳过 17 个无效尾字母、收紧长滑 `min_len` 除数（`3.5 → 2.75`）并将长词桶上限提至 `600`（`张婧仪` 从 0/4 跃至 3/4 #1、`谷歌邮箱 #400` 升至 #1）；
    - 对齐 3–4 音节 `phrase_bonus`（`1.12/1.28`）并放宽 6+ 键长词超额重键封顶（`阿里巴巴 #431` 升至 #1）；
    - 新增 `NineKeySession::glide_prefix_alts` 支持 3 笔连续滑行跨笔前缀回溯（第二笔优先保留 `is_whole` 跨笔整词供第三笔回溯）。
- **验证**：由 `cargo test -p msime-engine --lib glide`（119 项全部通过，零警告）、`cargo test -p msime-host-api --lib glide`（9 项全部通过）、`pnpm run verify-notes`，以及 117 + 9 + 136 笔真机九键实录离线回放验证。

### 2026-12-14 同码回退候选的相对次序

单笔滑行未产生联合候选、退回普通候选且有前文时，原逻辑只要任一候选有加分就按词频与语境加分重排整个头部。这样即使只有第三项得到微弱加分，前两项也会因静态词频反转。改为只允许语境加分和综合分都更高的后项越过相邻项，保持无差别证据时的已有次序。只处理与首项数字串完全相同的连续普通候选，按相同交换顺序移动候选对应的裁决标记。固定项、其他码串、非有限分数均不能触发越界调整。联合解码、无前文首选与学习权重不变。

新增合成测试覆盖弱尾部信号、同分、无效分、不同数字串、有效前文和裁决标记。九键滑行相关 63 项测试通过。公开下载地址的拼音库和清单符合历史提交 d69df0afe2 的锁，未通过当前白霜锁，旧词库仅供隔离对照，不计作当前出货基准。

### 2026-12-15 重滑保留同音候选

取消一个具体词时，旧逻辑同时压低所有同音词和对应读音假设。现在 `NineKeyRejectedGlide::record` 只记录被拒词，拿不到具体词的笔段仍按读音记录。合成词库覆盖连续拒绝「第一」「敌意」后轮到「地址」，另测重复拒绝不误写读音、仅有读音时仍去重。原有重置、上屏清空和容量限制保留。

在 Mac Release 隔离白霜参考资源上运行 `target/release/examples/ninekey_glide_onnx_eval target/frost-reference/reference/EngineResources target/ios/rerank-model-small retry`。关闭学习，逐例清空前文，仅对首滑未命中的样本退回一笔并原样重滑。首滑均为 38/48，重滑纠正从 7/10 增至 8/10。「各个」重滑从「呵呵」变为「哥哥」，「你好」「招商」仍未纠正。普通回放的前文首选 23/24、多笔首选 15/16 均未变化。参考资源与当前出货锁未核实一致，合成样本不能代表真机准确率。

### 2026-12-15 单笔重滑避免高频词反复领跑

单笔预览与提交共用的联合重排完成后，若首位仍是已拒词，只从前三项中挑选首个未拒、非模糊音、折叠数字路径相同的候选，旋到首位并保留其余顺序。无合适候选时维持排序。早期试验扫描前七项，导致「我们」反复重滑出现原本排位很低的「卧佛」，所以收窄到前三项。该规则不处理多笔拼接。

上述命令把 `retry` 换成 `cycle`，每条轨迹连续滑四次，前三次不论命中与否均退回一笔。出现重复首选的轨迹从 8/48 降至 4/48，仍有「我们」「明天」「快递」「奶茶」。这只衡量连续拒绝后的候选变化。首滑仍为 38/48，首次误选后重滑纠正仍为 8/10。另测「秒」「站上」与「你好」「招商」的同轨迹竞争，四次首选次序保持不变。

### 2026-12-15 重滑第二候选

空上文单笔重滑时，若候选池内存在同折叠路径的被拒词，只在第二和第三项间调整。第三项须为同路径、未拒且非模糊音。第二项已拒时优先展示第三项；被拒词与前两项都是单音节时给多音节词一个位置，三者尾字相同时给不同尾字一个位置。先前仅检查前两项尾字的实验误将「弄到、你到」中的「你到」后移，现要求被拒词也符合。无前文以外的语境排序和第一候选保持原样。

同一隔离参考词库的 `retry` 新增重滑名次和前二覆盖。首滑未命中的 10 条中，重滑前二覆盖由 8 条增至 10 条，重滑第一仍为 8 条。48 条轨迹各连续退回三次，144 次重滑中，第二位为已拒词的次数从 19 降到 8。另取「秒、站上」两条反例，合计 50 条各滑四次，逐条对比前四项，变化仅为重滑第二、第三位互换。「面、献上」在对应重滑中从第二位降至第三位。

### 2026-12-15 九键滑行预览缓存校验中间路径

旧缓存仅比较首尾位置、点数差、键盘和部分上下文。合成词库连续预览 `3494`（第一）和 `3274`（大师），两笔均为 25 点且起终点相同。旧逻辑第二次仍返回「第一」，清缓存后才得到「大师」。

单槽预览缓存现在只增加一个 64 位轨迹指纹，覆盖中间坐标及全部采样时间。点数减少时重新解码；最多追加两点时检查原末点和所有追加点的位移，时间须连续不倒退，且新增时长小于慢滑窗口。无时间的轨迹仍支持末键抖动复用。上下文指纹纳入被拒笔段读音，切换词库回退目录、句子选项、打分器或清除拒绝记忆时清空旧预览。提交排序未改动。

`nine_key::glide_stream::tests` 覆盖连续两条同端点路径、时间变化、缩短轨迹、末键短暂停留、长停留、移出后折返和仅拒绝读音的上下文。指纹计算会扫描轨迹，不保存整笔坐标。

### 2026-12-15 同码换拼音后的续滑预览与缓存复用

输入 `64`，锁定 `ni` 后预览 `326`，再换选 `mi` 并预览同一笔。原缓存只看到相同数字串和轨迹，仍返回「逆反」。现在候选刷新时丢弃旧预览，光标进出组码末尾和成功进入按笔回退流程时也清除缓存。无需每次拖动时对候选和拼写表做哈希。合成词库往返换选 `ni / mi` 后预览依次跟随「逆反 / 米饭」，光标移入数字串只预览「饭」，回到末尾预览和落笔均为「米饭」。

同一笔拖动期间，缓存替换时分别复用读音和候选数组及其字符串。用 `replacing_preview_reuses_reading_and_candidate_buffers` 测量已有容量充足的两个候选替换，写缓存的堆分配由 4 次降至 0 次。首次填充、扩容、完整解码和向调用方返回结果的开销不在此计数内。组字状态变更时仍释放整个缓存。

### 2026-12-15 九键逐笔撤回原样恢复候选

连续滑行第三笔退回第二笔、第二笔再退回第一笔时，重新解码有时会改掉前一笔的数字、同码首选或候选顺序。词网格本身依据滑行几何和前文排序，产品运行时的普通退格却会再用逐键模型排列一次，这也可能挪动本来已还原的候选。

九键只在未锁定的连续滑行顺序成功推进时，将原候选、完整组码、分段、读音、拼写、跨笔备选与组字种子移给当前会话的撤回历史。最多保留此前五笔，每页的自有缓冲区按容量保守估计不得超过 16 KiB。历史仅保留滑行首词和读音摘要，不留历史触点或重放几何学习。重新查词或切换输入框、前文、模型、候选模式、资源以及收到内存告警时全部失效；过大或找不到紧邻的旧页时走原解码。只在恢复成功时沿用滑行的展示排序，每次仍产生新的候选代次。普通点按、单笔及新增的滑行解码、词典权重、默认设置和高度不变。

试过在撤回到第一笔时调用同一套打分器。它减少了部分漂移，但在 79 个前置状态一致的合成样本上，前五顺序仍有 17 个不能还原，还增加了重算成本。因此不把撤回当成一次新输入，不重复跑排序模型，也不从客户端保存复制整套列表。

模拟器的 48 组探索和 40 组独立留出均用合成内容及同一离线评测词库。独立留出四窗的 480 个入笔状态共核对 11,388 个全列表候选位置，正文、顺序、码、来源、固定位置、身份席位一致。退回第一笔的全列表一致由每窗 2/40 到 40/40，第二笔由 35/40 到 40/40；两窗 P95 均值分别约 0.38→0.15 ms、1.37→0.15 ms（iOS 模拟器桥接，不是真机）。原生用小词库覆盖连续六笔、搬移原候选、补点按分段、超限回退与多种失效。发布资源校验仍未完成，评测词库不能用于出包。
