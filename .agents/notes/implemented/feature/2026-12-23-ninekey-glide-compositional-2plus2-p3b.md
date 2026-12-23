# Agent Note: P3-B / P3-B.1 九键超长轨迹 2+2 双段组合词桥接与真机整词门控

Status: implemented

## Problem

P3-A 九键真机首测（`RCe2027`，76 笔）以 `+3/-0` 验收通过，同时暴露出九键单笔 11–12 键四字超长词召回断崖（`1/11`：`谷歌邮箱 0/5`、`微信消息 0/3`、`腾讯会议 1/3`）。进一步在 P3-B 首轮 156 笔真机实测（`8775f1cd745511bd`）中验证了 2+2 双段架构对词库缺失词的高收益（`国庆旅游 0/4→4/4`、`腾讯会议 4/6→6/6`、`微信消息 0/8→2/8 Top1 & 5/8 Top3`、`中华人民 0/5→2/5`），同时也暴露出两项真机-合成差异导致的缺陷：

1. **合成绝对阈值在真机长轨迹上失效**：真机 130–205 点手指轨迹的自然抖动使真实 3–4 字词典整词（`张婧仪`、`谷歌邮箱`、`快递单号`、`高德导航`）绝对 `geom_cost` 超过 `3.6 / 4.2`，绕过了早退与 OOV 门控，导致 14 笔已有整词被 OOV 2+2 伪组合反杀，并造成 `16/156` 笔真机时延超过 `50 ms`；
2. **Beam 与 `score_collapsed_path_dual` 跨量纲比较**：当主通道 3–4 字整词来自 Beam（`hypotheses`）而非 `lexicon_hits` 时，其 `geom_cost` 基准系统性高于 `score_collapsed_path_dual` `~0.8–1.4` 分，若直接与 OOV 2+2 比较几何代价会导致同码 OOV（如 `快递蛋糕`、`贵的邮箱`）反杀已有真实整词。

## Decision

严守 26 键 I8-D 零改动、零新增 `unsafe` 与零额外 SQL 往返约束，实施 P3-B + P3-B.1 完整方案：

1. **零分配 2+2 双段发现与紧预算整笔复评**（[nine_key/glide_compositional.rs](../../../../crates/engine/src/nine_key/glide_compositional.rs)）：
   - 仅在 `!is_preview && arc_length >= 13.5 && count >= 36` 且主通道未命中弧长自适应高置信 3–4 字整词（`best_whole_34_lex_geom > (decoder.arc_length * 0.25).max(3.6)`）时启动，短中词与高置信真机整词 `0.0 ms` 跳过；
   - 复用 `msime-glide.bin` 九键折叠索引（`clen 3..=8`，`HALF_PER_BUCKET_CAP = 400`，`HALF_MAX_WORD_COST = 3.2`，单侧预算收紧至 `3 ms`、整笔复评上限收紧至 `MAX_JOINED_REVAL = 24`），在 5 个弧长分带内前/后向 DP 发现最优 2 字半词路径并交由 `score_collapsed_path_dual` 同量纲复评。
2. **主通道解耦 + SQLite 校验的 `lexicon` / `Beam` 双量纲整词门控**（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）：
   - 保持 `lexicon_hits` 与主通道 `owned_rows` 100% 纯净，零覆写已有整词的真实 SQLite 4 字语料词频；将 `left_pinyin`/`right_pinyin`/`full_pinyin` 并入同一次 `exact_rows_for_keys` 批量查询，新增组合词权重校准至 `[1000, 5000]`；
   - 先将 `owned_rows` 中已有整词的几何代价同步至同量纲 `score_collapsed_path_dual`（不改其真实词频与非组合身份），再严格基于已过 SQLite 校验的 `owned_rows` 区分 `lexicon_34_keys` 同量纲整词与 Beam 跨量纲整词：
     - 若存在 `lexicon` 同量纲真实 3–4 字整词：OOV 2+2 必须全轨迹几何严格领先至少 `0.50` 分（全量程生效，移除合成 `4.2` 绝对上限）；
     - 否则若存在 Beam 命中的真实 SQLite 3–4 字整词（如 `快递单号`、`张婧仪`）：直接禁止跨量纲 OOV 2+2 反杀；
     - 词典埋没整词（如 `谷歌邮箱`、`中华人民`）在不超过既有 `lexicon` 整词 `+0.35` 滞后时以零拼接罚分救回；OOV 2+2 施加 `+0.85` 温和拼接代价。
3. **空前文组合 ONNX 终审非组合整词保序不变量**（[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)）：
   - 无前文且 Top-12 出现新增 2+2 组合候选时复用共享 ONNX 整句流畅度终审，经 `preserve_non_compositional_order` 严格保持所有原有非组合整词彼此之间的相对排位不变。

新增单测：
- [nine_key/glide_compositional.rs](../../../../crates/engine/src/nine_key/glide_compositional.rs)：`sub_arc_penalty_is_zero_on_exact_match_and_symmetric_in_log_ratio`、`unpack_keys_round_trips_packed_nine_key_path`、`insert_half_into_zone_dedupes_and_maintains_top_k_cutoff`。
- [nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs)：`preserve_non_compositional_order_keeps_existing_whole_words_stable`。

### P3-C 同一路径保留最低拼接代价

相同左右折叠键序在几个弧长分带内可能同时成立。原实现只保留第一次出现的切点，导致较差的切点把正确路径挤出 24 项复评范围。以左右两段的折叠键序为键，记录首次插入的位置。后续命中只更新该位置的最低估算代价。整笔复评使用的合并键序和读音索引不依赖切点，因此无需替换半段数据。保留原来的稳定排序、每侧 3 毫秒搜索预算、24 项复评上限、20 项输出上限和整词保护。

编译时设置 `MSIME_NK_COMP_STATS=1` 可为完成组合搜索的轨迹输出两侧超时标志和各阶段数量。默认不输出，诊断不记录触摸、读音或候选文本。提前退出组合搜索的轨迹不产生这条记录。

### P3-C.2 四字词整词补录与半段弧长

九键整词索引原来与前缀树共用一份输入，四音节只取前 45,000 个键。部分低频整词缺席，拆成两段后又会遇到同键序读音截断。单纯增大分段候选池可能挤掉已有正确结果。

- 仅在带元数据的词库构建九键索引时，补录折叠长度为 11 或 12 键的四音节词。原始整词权重至少 500，两半需分别等于对应拼音下权重至少 5,000 的首选双字词。相同拼音保留真实最高整词权重，原有键不覆盖。按权重降序、拼音升序取至多 16,000 条。若索引超出格式限制则回退到原数据。前缀树和 26 键区段不参与补录。
- 11 至 12 键是本轮选定的实验范围。筛选条件根据历史回放确定，不能据此推算其他输入习惯的收益。新索引需要重新运行 `build_glide_bin` 生成。iOS 的 `keyboard_resources.py` 已使用这个构建入口。
- 左右分段原先各自考虑弧长，拼接时却丢掉这部分代价。现在从两侧各自的排序分提取非负弧长罚分，再与路径代价、衔接代价和一次词频项合并。复评数量、整词保护和单侧搜索预算保持不变。

### P3-C.3 已通过整词保护的自由组合排序

部分词库外的 2+2 候选已经通过整词保护，几何代价也明显低于最接近的整词，但固定的 0.85 拼接罚分仍会压低它们的排序。仅对合成权重达到既有 5,000 上限的候选，按几何领先超过 0.50 的部分抵扣罚分，最低为零。权重由两个半词的几何平均词频换算，不能单独作为正确性的证据。

保留原有准入门槛。减免时，先要求主通道有可比的有限整词几何代价，再把已由组合查回的 SQLite 整词也纳入比较，取最小代价。缺少可比基准、低于权重上限或几何非有限时不减免。没有改变候选生成、查库次数、模型、分段预算和多笔排序。

### P3-D 合并路径反查九键整词索引与 4 字词树外误罚消除

四批共 258 项九键真机失误盘点暴露两处结构性断层：
1. **同键序半词与深桶整词双重截断**：部分真实四字整词在九键索引大桶中排在常规直评 `per_bucket_paths = 2400` 之后（如 `kuai'di'dan'hao` 在 `5→6` 桶 `len>=7` 排 `#4,278`），走 2+2 组合时其右半词（如 `dan'hao` 在 `326426` 桶排 `#22/33`）又被 `PER_HALF_ENTRIES_CAP = 4` 截断，导致反复输出同键序 OOV（`快递方案 / 快递蛋糕`）却漏掉词典真实整词；
2. **`word_trie` 树外 `+0.80` 误罚**：`rank_joint_nine_key_candidates` 对所有不在 `word_trie`（仅含 45,000 条旧四字词）里的多字母读音施加 `+0.80` 生僻读音罚分，原意用于防 2–3 字树外生僻读音（如 `zi'zhuang`），却误伤了 P3-C.2 刻意只写入 `nine_key_index` 的 12,792 条补录四字整词与全部已过严格门控的 2+2 组合候选。

因此实施两项零格式变动、零额外 SQL 的精准修复：
- 在 [nine_key_index.rs](../../../../crates/engine/src/pinyin/glide/nine_key_index.rs) 与 [binary.rs](../../../../crates/engine/src/pinyin/glide/binary.rs) 新增零分配精确折叠路径查找 `find_bucket_path`；[glide_compositional.rs](../../../../crates/engine/src/nine_key/glide_compositional.rs) 对通过整笔复评的 Top-24 合并路径先反查九键索引内真实 4 音节词典整词（每路径最多 4 条），拆回 `(left_pinyin, right_pinyin)` 并入同一次批量查词，零 OOV 噪声救回深桶整词；
- 在 [glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs) 的 `JointRankingExtras` 新增 `exempt_trie_miss_penalty`，仅在 [nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs) 单笔路径为已过 2+2 门控的组合词与九键索引收录的 4 音节整词免除 `+0.80` 树外罚分，1–3 字普通树外读音维持原罚分不变。

## Alternatives considered

- **只和主通道已有整词比较**能提升可信组合，但遗漏了经分段搜索找回的词典整词。首版回放中同一词的三笔排名分别从第 1 降到第 2、第 1 降到第 2、第 3 降到第 6。因此只在减免阶段增加对已查回整词的比较，不改变准入逻辑。


- **直接按原权重扩充长词**能让更多罕见整词进入直评，但 60,000 条补词实验中出现既有首选降到第二、前三降到第四的问题。即使限制两半都是首选，放开到 13 至 16 键依然存在竞争退化。因此将首轮补录限定在已验证的长度范围，并用相邻长度检测干扰。


- **在左右半段动态规划之前过滤**可以节省无效路径的计算量，但改变了分带候选池。三轮同模型历史回放中，第 24 项均从第三名跌出前十。
- **拼接排序后跳过没有双音节读音的组合**能把复评名额留给能展开的路径，但补入的新路径会参与竞争。对前 48 对检查并选取至多 24 对复评时，同一项仍然稳定退化，两种过滤均未启用。

- **使用固定绝对阈值 `best_whole_34_lex_geom <= 3.6` 与 `WHOLE_34_HIGH_CONF_MAX_GEOM = 4.2`（P3-B 初版）**：离线合成全零退化，但在 156 笔真机实测上因手指自然抖动导致 14 笔真实整词反杀与 16 笔 `>50 ms`；改用弧长自适应早退 + 全量程 `lexicon`/`Beam` 双量纲整词门控后，156 笔真机全部 14 笔整词反杀彻底清零。
- **对 `decode_nine_key_hypotheses` 中的未查库 `lexicon_hits` 直接计算 `best_whole_34_lex_geom`**：会混入未落入 SQLite `owned_rows` 的词表键并误拦 `clean_微信消息`；改为记录 `lexicon_34_keys` 并在 `owned_rows` 中按真实 SQLite 命中计算后，`gen4_27` 恢复 `+5/-0` 满收益。

## Consequences

- **两批 232 笔九键真机同源 ONNX 配对（P3-A vs P3-B.1，`rerank-model-small`）**：
  - **P3-B 156 笔真机（113 项有效测试）**：全部 14 笔真实整词退化彻底清零（`张婧仪 7/7`、`谷歌邮箱 5/5`、`快递单号`、`高德导航` 均 0 退化），保留全部 **`+11` Top1 / `+13` Top3 / `+15` Top10** 增益（`国庆旅游 0/4→4/4`、`腾讯会议 4/6→6/6`、`微信消息 0/8→2/8 Top1 & 5/8 Top3`、`中华人民 0/5→2/5`、`谷歌邮箱 #60 None→#1`），FFI P95 由 P3-B 初版 `17.64 ms` 降至 `14.63 ms`；
  - **P3-A 76 笔真机（46 项有效测试）**：Top1 `28→30 (+3/-1)`、Top3 `34→37 (+4/-1)`（`谷歌邮箱 dev_29 None→#1`、`腾讯会议 dev_31/32 None→#1`、`谷歌邮箱 dev_24 #3`、`微信消息 dev_35 #3`）。
- **离线、盲测、26 键零漂移与内存稳态**：
  - `gen4_27` **`13→18 (+5/-0)`**、`nk_cut_44` **`20→22 (+2/-0)`**、`holdout_ninekey` **`367→367 (+0/-0)`**（FFI p95 `8.66→8.89 ms` 仅 `+0.23 ms`）、`dev_ninekey` **`127→127 (+0/-0)`**、`nk_multi_16` **`15→15 (+0/-0)`**；
  - 26 键全量 8 批 283 笔历史真机 **`0/283` Top1/Top3 零漂移**；
  - 九键含 4 字长词混合 1,200 笔 ONNX 内存长测终点足迹 **`60.0 MiB`**（`+9.0 MiB` vs P3-A `61.0 MiB / +10.0 MiB`）。
- **工程门禁**：Rust 5 组单测、`pnpm run verify-notes`、`ninekey_glide_eval`、双模型 `ninekey_glide_onnx_eval`、`glide26_eval`、`s4_blind_eval`、`check_iboard_compat.sh`（224/224）、iOS 模拟器 8 组 `82/82` 与 `RCe2027` 18pm 双端体检全绿。

### P3-C 验证

- 新增三项合成测试，分别验证同一对路径先差后好、先好后差，以及不同路径独立更新。开启组合统计编译并执行 `cargo test --offline -p msime-engine --lib nine_key`，437 项通过，15 项忽略，0 失败。
- 用同一小模型对三批历史轨迹共 210 项各回放三轮，逐项核对前三、前十与首选。区分限时搜索波动和稳定收益。此处为主机离线验证，不代表 iOS 抬手到显示时延。

### P3-C.2 构建与验证

- `cargo test --offline -p msime-engine --lib -- nine_key pinyin::glide::binary` 通过 447 项，忽略 15 项。新增测试覆盖不同词频的同音词筛选、四字整词去重、原有拼音键保护和拼接代价。
- 相同词库两次构建结果逐字节一致。九键条目从 269,733 增至 282,525，文件增加 496,788 字节。对照原始索引逐项检查，原有键序、元数据、量化代价以及九键以外的数据段均未变化。

### P3-E 中段防饥饿排序、分层路径多样性与 2+2 整词防劫持闭环

P3-D 真机 56 笔（43 项有效）复盘及内部阶段剖析暴露了五处通用结构瓶颈：
1. **固定 `mid_k = 0..8` 预算饥饿**：[glide_compositional.rs](../../../../crates/engine/src/nine_key/glide_compositional.rs) 左右半词搜索按 `2..9` 固定顺序扫桶，遇到深桶触发 3 ms 预算上限时直接饿死 `8`/`9` 等高编号中段切分键（如 `xiao'xi`/`you'xiang`）；
2. **单条合并路径笛卡尔积垄断输出池**：`results.truncate(20)` 未做路径多样性约束，单条路径 16 组笛卡尔积即可挤光全部名额，把邻近真实路径（如 `谷歌邮箱`）挡在 SQLite 查词之外；
3. **2+2 救回词典整词未纳入 OOV 准入基线**：[nine_key/glide.rs](../../../../crates/engine/src/nine_key/glide.rs) 仅将 2+2 救回的真实 4 字词典整词用于拼接减免基准，未用于 OOV 准入护栏，导致同路径 OOV（如 `好的导航`）绕过 `0.50` 门槛反杀 `高德导航`；
4. **3 字与 4 字整词在拼接减免中的音节税不对称**：已通过严格 `0.50` 准入的强势 4 字 OOV 已多付 `+0.32` 音节代价，对 3 字整词基线计算拼接减免时被双重扣税；
5. **抬手仅落无中文韵尾键（`5`/`9`）导致空候选**：`DIGIT_FINAL_LETTERS` 在 `5`/`9` 键为空，若 `end_mask` 仅含 `5`/`9` 且未触发 `end_mask == 0` 兜底，整笔返回空候选。

因此实施五项零索引变更、零额外 SQL 的结构修复：
- 新增 `ordered_split_mid_keys`：仅扫描在 `[split_lo..=split_hi]` 真正可达的中段切分键，并按中段最小对齐代价升序遍历，消除高编号键饥饿并降低整体延迟；
- 新增 `select_diverse_compositional_pairs`（`MAX_OUTPUT_PAIRS = 24`、`PER_MERGED_PATH_SOFT_CAP = 8`）：轮次 1A/1B 为窗口内各合并路径保底代表读音（优先保留 `is_exact_whole`），轮次 2A 以每路径软上限 8 槽填满，兼顾主路径低频真词（如第 5 名的 `国庆旅游`）与次优真实路径；
- 将通过 `DICT_WHOLE_COMP_MAX_LAG` 准入的 2+2 救回真实 4 字词典整词统一纳入 `oov_whole_4_baseline` 与准入护栏；同时保持 3/4 字统一严格 `0.50` 准入门槛不变，仅在拼接减免基准 `oov_relief_baseline` 中对 3 字整词基线补偿 `NON_WHOLE_COMP_3CHAR_RELIEF_OFFSET = 0.28`；
- 在 `build_nine_key_decoder` 中，当 `(end_mask & VALID_FINAL_DIGIT_MASK) == 0` 时保留原 `5`/`9` 位（不影响英文混输），同时补入 `REACH` 内可达终点或最近的合法中文尾键（`2/3/4/6/7/8`）。

同时完成单因子负向消融并回退两项噪声实验：放宽对 3 字整词的准入门槛至 `0.22` 会导致两笔 `张婧仪` 被 4 字 OOV 反杀；在 2+2 `rank_score` 引入跨界音节 Bigram 罚分对 Top1 零净增且使两笔 `支付密码` 排名由 `#2` 退至 `#3`，均已明确否决并移除。

### P3-F 宽扁九键跨半段桥接适配与长词 SHARK2 连续斜坡

全量 344 项真实九键样本（6 批汇总）的失误盘点与内部几何 X 光剖析暴露两处纯几何尺度缺陷：
1. **跨半段 `gap_arc` 阈值偏紧**：[glide_compositional.rs](../../../../crates/engine/src/nine_key/glide_compositional.rs) 原设 `1.8 / 3.6`，未充分适配 `80×49 pt` 宽扁九键在 `iso_scales = (1.278, 0.783)` 下的跨键斜跳物理弧长（如 `kuai'di(4) -> dan'hao(3)` 略带弧度即超 `3.6`），导致 3 笔真机 `快递单号` 误被剪枝；放宽至 `SAME_BOUNDARY_MAX_GAP_ARC = 2.4` / `CROSS_BOUNDARY_MAX_GAP_ARC = 4.8`（物理仍由 `segment_cost` 与整笔复评严格护栏）后，全量 344 项中 `快递单号` 达成 `19/19 (100%)`；
2. **长词 `0.90` SHARK2 形状融合阶跃悬崖**：[glide_lexicon.rs](../../../../crates/engine/src/nine_key/glide_lexicon.rs) 原用二值门槛 `tpl_len < 0.90 * arc_length` 决定是否施加 `0.35` SHARK2 形状融合，真机 4 字长轨迹因手指自然圆弧弯曲常使正确目标落于 `0.76..0.89` 而被剥夺折扣，反被略微绕路跨过 `0.90` 的伪词白嫖 2.5–5.6 分；新增 `collapsed_path_shape_weight` 保持短中词（`klen < 8`）严格 `0.90` 不变，对长路径（`klen >= 8`）在 `0.70..0.85` 平滑爬坡至 `0.35` 并同步维持 `dp_bound` 数学无损。
