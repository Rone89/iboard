# Agent Note: P4-A 高频现代 2–4 字词表扩充与双端整词滑行闭环

Status: implemented

## Problem

九键 P3 全系列（P3-A → P3-F）与 26 键 I8-D 收官后，真机与离线复盘暴露出一个跨双端的共性数据短板：受 SHA-256 锁定的出货词库 `dict-v2.1.2`（`msime-pinyin.db`）缺少大量日常高频现代 3–4 字词与少量现代职场双字词（例如 `支付密码`、`微信消息`、`腾讯会议`、`国庆旅游`、`在线考试`、`在线报名`、`手机相册`、`收款码`、`付款码`、`取件码`、`电子发票`、`语音消息`、`语音通话`、`共享文档`、`考勤打卡`、`高铁站`、`体检报告`、`医保报销` 等）：

1. **九键端被迫走 2+2 自由组合兜底**：无整词条目时无法直达 `MSGL` v3 8×8 整词索引，只能靠双段拼接并与同码低频组合竞争（例如 P3-E 中 5/5 笔「支付密码」均因缺少整词而在无前文下微弱落后同码 `衣服密码` 屈居 `#2`）。
2. **26 键端触发昂贵双段回退或被近邻整词遮蔽**：如 `teng'xun'hui'yi`（「腾讯会议」）、`wei'xin'xiao'xi`（「微信消息」）、`zhi'fu'mi'ma`（「支付密码」）缺失整词条目，既增加 `compositional_ms` 时延，又在轻微偏键时易被 `腾讯获益` / `卫星消息` / `字符密码` 压制。
3. **`PinyinDatabase::query_exact_segmentations_keyed_flat` 尚未接入 `supplement`**：全拼多切分/模糊精确批量查询入口此前仅挂载 `colloquial`，未合并内置补词表。

## Decision

严守既有冻结约束（不改动 SHA-256 锁定的 `msime-pinyin.db`、不改动 `MSGL` v3 二进制格式、不触碰 `SHAPE_DIR_SCALE = 10.0` / `smoothDecay` / I4 内存策略），沿既有 `supplement.rs` + `build_glide_lexicon_bin` 统一管线落地 P4-A：

1. **系统扩充 `crates/engine/src/dictionary/supplement.rs`（19 → 176 条，净增 157 条）**：
   - 覆盖七大日常现代场景（职场双字、支付金融消费、通讯社交、办公学习、数码与 AI、出行与本地生活、医疗政务民生）：`23` 双字 + `44` 三字 + `109` 四字。
   - 全量经 `msime-pinyin.db` 自动化核验确认主词库缺失，剔除所有高权同音冲突词（如 `预售款/息屏/合码/私户/冰美/申研`），且与 `S4` 全部 26 键/九键目标词零碰撞。
   - **按词长分层定权**（对齐 `msime-pinyin.db` 各表分布与 `SYLLABLE_CAPS` 截断门槛）：
     - 二字词 `SUPPLEMENT_WEIGHT = 14_000`（原值不变，约 `tbl_2` 前 1.8 万档）；
     - 三字词 `SUPPLEMENT_WEIGHT_3 = 12_000`（约 `tbl_3` 前 1.5 万档，高于三音节截断 `2,797`）；
     - 四字词 `SUPPLEMENT_WEIGHT_4 = 10_000`（约 `tbl_4` 前 1.2 万档，高于四音节截断 `3,174`）。
   - 仅在主库含 `metadata` 表时激活，零影响微型单测夹具；新增结构性单测 `all_supplement_entries_are_canonical_unique_and_tiered` 强制校验全部 176 条的唯一性、规范音节、纯汉字与分档权重。
2. **补齐 `query_exact_segmentations_keyed_flat` 接线**（`crates/engine/src/dictionary/pinyin.rs`）：
   - 在 `self.supplement_enabled` 下同步调用 `super::supplement::append_exact_segmentations`，使全拼多切分与模糊精确批量查询与其余 6 个查询入口保持一致。
3. **优化 `build_glide_lexicon_bin` 合并复杂度并重建 `msime-glide.bin`**（`crates/engine/src/pinyin/glide/binary.rs`）：
   - 将补词合并从线性扫描改为按音节长哈希索引 O(1) 合并；重建 `target/ios/glide-lexicon/msime-glide.bin`（`27.68 MB → 27.69 MB`，增幅仅 ~10 KB，SHA-256 `132c00ec...`），双端（26 键 Tier-0、九键 v3 8×8 索引、`WordTrie`）同步原生生效。
4. **更新无关单测夹具词**（`crates/engine/src/nine_key/glide_lexicon.rs`）：
   - `exempt_trie_miss_penalty` 单测原本借用 `"微信消息"` 充当树外普通词；该词进入内置补词表后改用非补词四字样例 `"星河旅途"`，继续严格验证树外豁免不变量。

## Alternatives considered

- **直接修改锁定版 `msime-pinyin.db` 入库**：会破坏 `resources/desktop-dictionary.lock.json` 的 SHA-256 校验与构建可复现性，改为沿用既有引擎内置 `supplement.rs` + `build_glide_bin` 兄弟产物，后续可一键同步至上游 `msime-dictionary` 并在换锁后清零重复项。
- **把新增 3–4 字词统一沿用 `14_000` 权重**：`tbl_4` 前 1 万档权重约为 `11,638`，统一 `14,000` 会令四字现代补词略高于常见四字成语/高频词；按 2/3/4 字分设 `14_000 / 12_000 / 10_000` 既稳定跨过 `SYLLABLE_CAPS` 门槛，又保持全库零误伤。

## Consequences

- **九键全量 10 套同源 ONNX A/B（`rerank-model-small`，`P3-F` → `P4-A`，共 1,191 项，零单笔回退 `-0`）**：
  - 6 批 377 项真实设备用例合计 Top1 **`288 → 302`（纯 `+14 / -0`，`76.4% → 80.1%`）**、Top3 **`324 → 335`（纯 `+11 / -0`，`88.9%`）**：
    - `real258`：`193 → 203` Top1（`+10/-0`）、`221 → 228` Top3（`+7/-0`），P50 `10.06 → 9.56 ms`；
    - `p3d_43 (n=41)`：`30 → 31` Top1（`+1/-0`）、`33 → 34` Top3（`+1/-0`），P50 `13.19 → 12.04 ms`；
    - `p3e_45 (n=45)`：`39 → 40` Top1（`+1/-0`）、`42 → 43` Top3（`+1/-0`），P50 `12.77 → 10.80 ms`；
    - `p3f_33 (n=33)`：`26 → 28` Top1（`+2/-0`，`78.8% → 84.8%`）、`28 → 30` Top3（`+2/-0`，`84.8% → 90.9%`）；
  - `gen4_27`：`19 → 23` Top1（`+4/-0`）、`20 → 23` Top3（`+3/-0`），P50 `10.67 → 8.97 ms`；
  - `oov132`：`75 → 78` Top1（`+3/-0`）、`88 → 91` Top3（`+3/-0`）；
  - 全部冻结基准零漂移：`holdout_ninekey (461)` `367/429/453`（`+0/-0`）、`dev_ninekey (153)` `127/146/152`（`+0/-0`）、`cut44` `22/34/41`（`+0/-0`）、`multi16` `14/16/16`（`+0/-0`）。
- **26 键全量同源 ONNX A/B（`rerank-model-small`，共 972 项，零单笔回退 `-0`）**：
  - `I8-B (57)` + `I8-C (44)` + `I8-D (37)` 共 138 笔真机实现纯 **`+13 / -0` Top1 净增**，且三批总 FFI 耗时同步提速：**`I8-B` `606.4 → 583.2 ms (-3.8%)`**、**`I8-C` `473.5 → 443.2 ms (-6.4%)`**、**`I8-D` `433.1 → 370.1 ms (-14.5%)`**；
  - `S4 dev_26key (217)` `201/206`（`+0/-0`）、`S4 holdout_26key (617)` `541/557`（`+0/-0`，P50 `3.50 → 3.45 ms` / P95 `8.37 → 8.28 ms`）。
- **157 新增现代词双端覆盖扫测（每词纯净 + 切角各 1 笔，`n=314`）**：
  - 26 键：Top1 `102 → 272 (86.6%)`（纯净轨迹 **`157/157 = 100%`** 首选直出），Top3 `125 → 285 (90.8%)`；
  - 九键：Top1 `27 → 164 (52.2%)`（增长超 6 倍），Top3 `36 → 171 (54.5%)`。
- **工程门禁**：Rust 核心单测全绿（`supplement`、`binary`、`quanpin::dictionary`、`glide 305/305`、`nine_key`、`session`、`msime-host-api glide`），`check_iboard_compat.sh` `224/224` 全通过。
