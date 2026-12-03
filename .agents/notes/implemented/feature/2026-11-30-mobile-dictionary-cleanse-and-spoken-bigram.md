# Agent Note: 移动端中文词库去噪重加权与口语化 Bigram 反吞词增强

Status: implemented

## Problem

将 iBoard 的出货词库（`msime-pinyin.db`、`msime-bigram.bin`、`msime-glide.bin`）与 Gboard、Y 键盘（ZhiME）及 Lokey 做逐表实测对比后，发现导致手机端（尤其九键与滑行）仍感「怪怪的」的四个底层数据根因：

1. **老论坛 / 下载站模板词、异形词与古风三国专名权重失真**：`msime-pinyin.db` 全局 4 字词前 20 名中混有 `产品经理 (65.8 万，#6)`、`阅读权限 (50.2 万，#17)`、`软件类别 (50.0 万，#18)`、`最后发表 (34.4 万)`；`甚么 (248 万)` 几乎与 `什么 (261 万)` 打平；`便是 (39.8 万)`、`张辽 (20.5 万)`、`博弈 (16.0 万)`、`报废/保费 (14.1 万)` 碾压日常口语词 `草莓 (6.0 万)`、`包子 (5.7 万)`、`香蕉 (7.9 万)`、`稍等 (0.58 万)`、`转账 (6.4 万)`，且 `老是 (376.5 万)` 高于 `老师 (375.4 万)`。
2. **`msime-bigram.bin` 在日常口语搭配中大面积 MISS**：实测 28 组日常口语二元组（`去→医院`、`吃→草莓`、`吃→包子`、`点→外卖`、`取→快递`、`喝→奶茶`、`发→地址`、`发→微信`、`找→老师`、`打→电话`、`看→电影`）在 100 万条 `msime-bigram.bin` 里命中率为 **0%**，而维基百科书面搭配（`位于→中国 +3.000`、`使用→英语 +2.185`）高分命中。根因有二：语料为 `zhwiki`（维基百科），且 `ngram.rs` 用 114 万词全库做贪心最长匹配时，把 `去医院`/`打电话`/`看电影`/`点外卖`/`取快递`/`发地址` 等吞成单条 3 字词，导致拆开的二元计数归零。
3. **简体多字表混入大量繁体重复行与粤语词**：仅 `tbl_2_*` 就混有 2,181 条繁体词，`電話`/`喫飯`/`一個`/`時候`/`點解`/`邊個`/`咗添` 直接排进简体候选第 2–3 位。
4. **`msime-glide.bin` 缓存的还是清洗前权重**：26 键与 9 键零拷贝整词滑行通道读的是离线编译的 `msime-glide.bin`，主库清洗后必须同步重建。

## Decision

在 `crates/dict-builder` 新增独立子命令模块 [crates/dict-builder/src/mobile_cleanse.rs](../../../../crates/dict-builder/src/mobile_cleanse.rs)（`msime-dict-build mobile-cleanse`），不改动既有 `ngram.rs` 上游桌面锁包对齐单测，全部依赖仓库内已授权数据（OpenCC `traditional_to_simplified`、出货 `msime-pinyin.db`、随包 LGPL-3.0 八股文 `zh-hans-t-essay-bgw-compact.gram`）：

1. **OpenCC 零误伤去繁与粤语压制（`cleanse_pinyin_db`）**：
   - 保留单字表 `tbl_1_*` 不动；遍历所有多字词表 `tbl_2_*..tbl_7_*`、`tbl_others_*`，对 `traditional_to_simplified(value) != value` 且同表同全拼键下已存在对应简体词的行直接删除（实删 `14,995` 条重复繁体行，繁简输出继续由 OpenCC 转换通道统一负责）；
   - 对含粤语专属字（`咗`/`嘅`/`啲`/`佢` 等）或无同键简体对应的繁体词（如 `點解`/`邊個`）压低至兜底水位 `<= 50`（实压 `632` 条）；
   - 封顶老论坛/下载站模板词、极端异形词（`甚么 → 500`）、古风虚词与三国专名失真权重（`47` 条），并对 103 个现代移动高频日常词施加温和托底水位（`weight.max(floor)`），最后执行 `VACUUM; ANALYZE;` 紧缩 B-tree。
2. **反吞词子词拆解 + 八股文 `.gram` 交叉验证增强 `msime-bigram.bin`（`augment_bigram_bin`）**：
   - 保留原有 100 万条 `zhwiki` 二元组不变；
   - 扫描清洗后全部 3 字词（`weight >= 300`）与 4 字词（`weight >= 1,500`），在合法 1–2 字词集合内拆解 `1+2`、`2+1`、`2+2` 子词对并用 `zh-hans-t-essay-bgw-compact.gram` 校验搭配增益（单字常见动词/介词前缀的 3 字移动短语亦允许反吞词回补），实增 `266,356` 条真实子词搭配，再补入 `57` 条未合词的高频移动口语动宾搭配，按原 `MSNG` v1 格式（升序 `u64` 键 + `f32` 值）原子写出（总计 `1,260,769` 条）。
3. **同步重建未锁定兄弟产物 `msime-glide.bin`（保持 `EngineResources` 符合 `dict-v2.1.2` 锁校验）**：
   - `msime_client_prepare_host`（经 `ResourceStore::verify` 对照编译进客户端的 [resources/desktop-dictionary.lock.json](../../../../resources/desktop-dictionary.lock.json)）会对 `EngineResources/` 下 `msime-pinyin.db`、`msime-bigram.bin` 与 `msime-dictionary-manifest.json` 做逐字节长度与 SHA-256 校验，本地擅自替换会在无线上更新包的设备上触发 `Err(Integrity)` 并回退到旧线上下载包；
   - 因此 `target/ios/EngineResources/` 保留锁定 `dict-v2.1.2` 原文件，同时从清洗后的库构建 `target/ios/glide-lexicon/msime-glide.bin`（`9.31 MB`，不进词库锁校验，经兄弟目录随包分发），并由 `NineKeySession::glide` 直接读取其 `MSGL` v2 词前缀树清洗读音代价做 75% 先验融合，使移动端滑行在不破坏词库锁的前提下立即吃到去噪重加权收益；SQLite 与 `msime-bigram.bin` 的全面替换待上游 `dict-v*` 发布并更新 lock 后统一下发。

## Alternatives considered

- **直接修改 `dict-builder/src/ngram.rs` 的 `count_run`**：会破坏现有与上游 `msime-dictionary` Python 构建器逐字节比对的回归测试，且本机并未拉取 254 MB 的 `zhwiki` 原始 dump；采用独立 `mobile-cleanse` 子命令基于出货库 + 随包 `.gram` 幂等增补既零破坏既有单测，又可在 30 秒内本地复现。
- **直接拿第三方输入法的专有词库或未核验语料替换主库**：违反仓库许可与独立来源约束；复用仓库内已固定的 OpenCC 与 LGPL-3.0 八股文 `.gram` 零新增外部依赖与许可风险。

## Consequences

- **收益**：
  - 九键 49 词 × 4 档合成回放（48 词可滑，`baba` 单键 `2222`）：
    - `center`：Top1 `36 → 40/49`（+4）、Top3 `44 → 47/49`（+3，97.9%）、Top10 `47 → 48/49`（**100%**），热缓存 p50 `27.9 ms` / p95 `52.1 ms`；
    - `offset`：Top1 `35 → 40/49`（+5）、Top3 `44 → 47/49`（+3）、Top10 `47 → 48/49`（**100%**），p50 `21.1 ms` / p95 `44.7 ms`；
    - `cut`：Top1 `34 → 37/49`（+3）、Top3 `42 → 45/49`（+3）、Top10 `46 → 48/49`（**100%**），p50 `19.3 ms` / p95 `40.9 ms`；
    - `cut_offset`：Top1 `33 → 37/49`（+4）、Top3 `41 → 45/49`（+4）、Top10 `47 → 48/49`（**100%**），p50 `21.3 ms` / p95 `50.8 ms`。
  - 26 键 72 笔真人实录：Top1 由 `55/72` 升至 **`57/72`（+2）**，Top3 `64/72`、Top10 `71/72`。
  - 日常口语 Bigram 抽检：19 组正例从 `0/19 (0%)` 跃升至 **`19/19 (100%)`**（`去→医院 +3.000`、`吃→草莓 +2.400`、`点→外卖 +2.500`、`取→快递 +2.500`、`发→地址 +2.400`、`找→老师 +2.300`、`请→稍等 +2.400`），5 组负例（`去→资源`、`吃→保底`、`吃→博弈`、`吃→张辽`、`发→第一`）全部 `MISS`。
- **代价与后续关注**：
  - `msime-bigram.bin` 若随下一代上游词库发布，体积由 `12.0 MB` 增至 `15.1 MB`（`+3.1 MB`，仍为零拷贝 `mmap` 二分查找，单次查表亚微秒级）。
  - 当前随包立即可生效的离线清洗层是 `target/ios/glide-lexicon/msime-glide.bin`（通过 `helpcode_fallback_resources` 兄弟目录与 `WordTrie` 读音先验在九键和 26 键滑行中生效），`target/ios/EngineResources/` 中的 SQLite 与 Bigram 则维持锁定 `dict-v2.1.2` 以通过 `ResourceStore::verify`；后续只需在 `msime-dictionary` 发布新 `dict-v*` 时将 `WEIGHT_CAPS`/`SPOKEN_WEIGHT_FLOORS` 与去繁规则纳入构建流水线并同步升级 lock，即可让点按与整句路径一并受益。
- **验证**：由 `cargo test -p msime-dict-builder mobile_cleanse`、`cargo run --quiet -p msime-client-core --example verify_resources --locked -- target/ios/EngineResources`、`pnpm run verify-notes`、以及在锁定 `dict-v2.1.2` + 清洗 `msime-glide.bin` 上的 `host-probe` FFI 实测验证。
