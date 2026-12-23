//! 滑行输入：手指一笔滑过若干字母键，解码成它最可能拼出的全拼字母串，代价低的在前。
//!
//! 解码器只看几何，只认得音节表；按词典给这些字母串排序是会话的事。一个假设是一串字母，加上每个字母对齐到的轨迹采样点：第一个字母在第一个采样点，最后一个在最后一个，其余按次序落在中间。它的代价有四部分：
//!
//! - 每个对齐点付它到字母键中心距离的平方，所以笔画可以偏离键位一部分键宽；
//! - 两个对齐字母之间的每个采样点付它到两键连线距离的平方，所以笔画拐弯的地方必须对齐一个字母，而笔画没有拐弯的键只有恰好在连线上时才不额外付费；沿两键方向往回走也要付费，所以沿一条线来回折返的笔画（`keneng`）不会被读成只走了一遍（`keng`）；
//! - 对齐时跳过的每一次停留（手指在键上停住）付固定罚分，所以在键上停一下，即使在直线上也能确认这个键；
//! - 每个字母付一个小的固定价，所以笔画走得同样好的两个串里短的那个胜出，只是经过的键不会被当成按下。
//!
//! 坐标先除以键宽和键高，不论宿主的像素、密度和键距如何，一个键都是单位正方形。搜索对每个采样点只保留对齐在那里的少数几个最便宜的前缀（令牌传递），连线代价来自前缀和，所以一次扩展的耗时只与这个字母键附近的采样点数有关。

use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

use super::syllables::{
    canonical_lattice_syllable, intact_pinyin_list, is_intact, MAX_SYLLABLE_LENGTH,
};

pub mod anchor_dp;
mod binary;
mod calibration;
mod compositional;
mod fuzzy;
mod geometry;
mod lexicon;
mod nine_key_index;
mod shuangpin;
pub(crate) mod stream_cache;
mod word_trie;
#[cfg(test)]
mod beam_storage_tests;
pub use binary::{build_glide_lexicon_bin, GlideBinBuildStats, GlideLexiconBin};
pub use calibration::{GlideCalibrationUndo, GlideKeyCalibrator};
pub(crate) use fuzzy::canonical_matches_spelling_fuzzy;
pub use lexicon::{
    compiled_shape_dir_scale, glide_turn_arc_cap, glide_turn_arc_discount, glide_turn_arc_mode,
    set_glide_turn_arc_cap, set_glide_turn_arc_discount, set_glide_turn_arc_mode,
    with_glide_turn_arc_trial, GlideLexiconEntry, GlideMatcher, TurnArcMode,
};

/// 样本结构版本：新增字段时递增；宿主据此区分“引擎未采集”与“实测为零”（F1）。
/// v2 = E1/E2 字段；v3 = 增加 schema、候选路径与各段执行标记、Beam 精确计数。
pub const GLIDE_PROFILE_SCHEMA: u32 = 3;

#[derive(Debug, Clone, Default, serde::Serialize)]
pub struct GlideProfileSample {
    /// 本样本的字段结构版本（`GLIDE_PROFILE_SCHEMA`）。旧引擎没有此键。
    pub profile_schema: u32,
    pub matcher_ms: f64,
    pub beam_ms: f64,
    pub beam_hit_hurry: bool,
    pub beam_hit_hard: bool,
    /// Beam 搜索规模（任务 E2）：每层扩展的状态数合计、每层活跃状态数峰值、被束/剪枝丢弃的候选数合计。
    pub beam_expansions: usize,
    pub beam_states_peak: usize,
    pub beam_pruned: usize,
    // 任务 F2：Beam 精确计数（单位：次 / 前缀数 / 位置数；旧 `beam_expansions`/`beam_pruned` 保留历史语义）。
    /// 尝试扩展的 (前缀, 字母) 次数（进入循环即计，含可达性与字典树过滤前）。
    pub beam_expand_attempts: usize,
    /// 被可达性检查（`last_reach` 评论）滤掉的尝试次数。
    pub beam_reach_filtered: usize,
    /// 被音节前缀树（`trie.extend == 0`）拒绝的尝试次数。
    pub beam_trie_filtered: usize,
    /// 通过可达性与字典树、进入几何扫描的前缀候选数。
    pub beam_candidate_prefixes: usize,
    /// 被束宽下界（`cost + prior_lb <= floors[j] + beam`）滤掉的对齐位置数。
    pub beam_positions_lower_filtered: usize,
    /// 精确先验复评后被滤掉的对齐位置数。
    pub beam_positions_prior_filtered: usize,
    /// 几何阶段后无任何位置存活的整条前缀淘汰数。
    pub beam_prefixes_dropped_geometry: usize,
    /// 精确先验后无任何位置存活的整条前缀淘汰数。
    pub beam_prefixes_dropped_prior: usize,
    /// 被 `prune()` 束宽裁剪淘汰的整条前缀数。
    pub beam_prefixes_dropped_prune: usize,
    /// 被后续上界（`finals` 上限/`LONGER_WORD_MARGIN` ceiling）淘汰的整条前缀数。
    pub beam_prefixes_dropped_ceiling: usize,
    /// 通过全部过滤、进入下一层的前缀数。
    pub beam_prefixes_kept: usize,
    pub lex_regular_ms: f64,
    pub lex_buckets: usize,
    pub lex_regular_evals: usize,
    pub lex_regular_timed_out: bool,
    pub lex_long_ms: f64,
    pub lex_long_evals: usize,
    pub lex_long_overlap_evals: usize,
    pub lex_long_timed_out: bool,
    pub compositional_ms: f64,
    /// 组合词搜索（`score_compositional_two_part`）返回的候选条数（数量指标）。
    pub compositional_hits: usize,
    pub sqlite_or_fallback_ms: f64,
    pub dict_rank_ms: f64,
    /// 跨拼音重排总耗时（首次 + 二次；包含 `post_first_rerank_ms` 与 `post_second_rerank_ms`，不可与它们相加）。
    pub rerank_ms: f64,
    /// 候选后处理总耗时（当前等于 `post_collect_batches_ms + post_first_rerank_ms`，包含二者，不可与它们相加）。
    pub post_decode_ms: f64,
    // 以下为任务 E1 新增的互不重叠拆分：提交路径上每个候选处理段只归属一次，彼此可直接相加。
    /// 候选处理路径：`single_stroke`（单笔提交）、`continuation_lattice`（续滑词网格）、
    /// `continuation_backtrack`（续滑回溯）或 `continuation_other`。空串表示未判定。
    pub post_path: &'static str,
    /// 各段是否实际执行（未执行 ≠ 实测为零，宿主与分析器据此区分非适用）。
    pub post_collect_executed: bool,
    pub post_first_rerank_executed: bool,
    pub post_second_rerank_executed: bool,
    pub post_merge_executed: bool,
    /// `collect_single_stroke_batches`：单笔读音批次收集（读库/遍历候选/构批）耗时。
    pub post_collect_batches_ms: f64,
    /// 首轮跨拼音重排（`run_cross_pinyin_rerank` 第一次调用）耗时。
    pub post_first_rerank_ms: f64,
    /// `head_changed` 触发的二次重排耗时（不发生时为零，且 `post_second_rerank_executed` 为 false）。
    pub post_second_rerank_ms: f64,
    /// 落字后候选合并与写入（`set_glide_candidates` 合并路径）耗时。
    pub post_merge_ms: f64,
    /// 批次收集到的读音条数与候选总行数。
    pub post_collect_readings: usize,
    pub post_collect_rows: usize,
    /// 首轮/二次重排输入的候选总行数（二次重排不发生时为零）。
    pub post_first_rerank_candidates: usize,
    pub post_second_rerank_candidates: usize,
    /// 合并后的候选总数。
    pub post_merge_candidates: usize,
    /// 是否发生二次重排（`head_changed` 为真）。
    pub post_second_rerank: bool,
    // 续滑路径（任务 F1 / G2）：单笔四段在续滑时不执行，这里补记录实际走的多笔路径耗时。
    /// 续滑词网格（`run_quanpin_multi_stroke_lattice`）耗时与返回候选条数。
    pub post_multi_lattice_ms: f64,
    pub post_multi_lattice_candidates: usize,
    /// 词网格是否执行（返回空结果后可能转回溯，两段可同笔触发）。
    pub post_multi_lattice_executed: bool,
    /// 续滑回溯（`resolve_cross_stroke_backtrack`）耗时。
    pub post_backtrack_ms: f64,
    /// 回溯是否执行（`post_path` 只保留最终路径，阶段统计按执行标记独立判定）。
    pub post_backtrack_executed: bool,
}

std::thread_local! {
    static GLIDE_PROFILE: std::cell::RefCell<GlideProfileSample> = std::cell::RefCell::new(GlideProfileSample::default());
}

static GLIDE_PROFILE_ENABLED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// 测试隔离：`GLIDE_PROFILE_ENABLED` 是进程级全局开关，多个测试并发开关它会互相踩踏
/// （A 已打开、B 关掉 → A 采样为零）。所有会切换该开关的测试先取得这把锁，串行执行。
#[cfg(test)]
pub(crate) static GLIDE_PROFILE_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[cfg(test)]
pub(crate) fn lock_glide_profile_for_test() -> std::sync::MutexGuard<'static, ()> {
    GLIDE_PROFILE_TEST_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub fn set_glide_profile_enabled(enabled: bool) {
    GLIDE_PROFILE_ENABLED.store(enabled, std::sync::atomic::Ordering::Relaxed);
}

#[inline]
pub fn glide_profile_enabled() -> bool {
    GLIDE_PROFILE_ENABLED.load(std::sync::atomic::Ordering::Relaxed)
}

/// 无条件清零当前输入线程的累计样本：不依赖开关状态，避免“关→再开”的循环把旧计数带进新样本。
/// 每个滑行请求（预览/同步提交/异步提交）入口都必须调用一次，保证请求之间互不污染。
pub fn reset_glide_profile() {
    GLIDE_PROFILE.with(|p| {
        *p.borrow_mut() = GlideProfileSample {
            profile_schema: GLIDE_PROFILE_SCHEMA,
            ..GlideProfileSample::default()
        }
    });
}

pub fn with_glide_profile_mut(f: impl FnOnce(&mut GlideProfileSample)) {
    if glide_profile_enabled() {
        GLIDE_PROFILE.with(|p| f(&mut p.borrow_mut()));
    }
}

pub fn take_glide_profile() -> GlideProfileSample {
    GLIDE_PROFILE.with(|p| {
        let sample = std::mem::take(&mut *p.borrow_mut());
        // 取走后保持 schema：下一请求即使尚未 reset 也带当前版本（`reset_glide_profile` 是入口常规路径）。
        *p.borrow_mut() = GlideProfileSample {
            profile_schema: GLIDE_PROFILE_SCHEMA,
            ..GlideProfileSample::default()
        };
        sample
    })
}

std::thread_local! {
    /// 当前线程正在处理的请求是否显式允许无效尾键恢复；按嵌套深度恢复，绝不跨请求或跨线程残留。
    static GLIDE_TAIL_RECOVERY_DEPTH: std::cell::Cell<u32> = const { std::cell::Cell::new(0) };
}

struct GlideTailRecoveryGuard;

impl Drop for GlideTailRecoveryGuard {
    fn drop(&mut self) {
        GLIDE_TAIL_RECOVERY_DEPTH.with(|depth| {
            depth.set(depth.get().saturating_sub(1));
        });
    }
}

/// 在当前线程同步执行 `f`，期间仅本次请求允许全拼滑行无效尾键的前缀恢复；支持嵌套，
/// 正常返回或 panic 展开都会恢复进入前的线程状态。
#[inline]
pub fn with_glide_tail_recovery<R>(f: impl FnOnce() -> R) -> R {
    GLIDE_TAIL_RECOVERY_DEPTH.with(|depth| depth.set(depth.get().saturating_add(1)));
    let _guard = GlideTailRecoveryGuard;
    f()
}

/// 当前线程是否处于显式 `tail_recovery` 请求作用域内。
#[inline]
pub(crate) fn glide_tail_recovery_enabled() -> bool {
    GLIDE_TAIL_RECOVERY_DEPTH.with(|depth| depth.get() > 0)
}

pub use shuangpin::{
    rank_shuangpin_by_dictionary_with_prefix, ShuangpinGlideLexiconEntry, ShuangpinGlideMatcher,
    ShuangpinGlideTable,
};

/// 一笔最多重采样成多少个点；更长的笔画改为更稀的采样。
const MAX_SAMPLES: usize = 128;
/// 重采样的步长，以键为单位。
const SAMPLE_STEP: f32 = 0.25;
/// 对齐一个字母时代价为 1 所对应的距离平方（键为单位）；略微放宽以包容人手弧线滑行时的自然切弯。
const ALIGN_SCALE: f32 = 0.33;
/// 首尾两个采样点（起手与抬手落点）的对齐加权：人手起止更贴近目标键，强化首尾锚定。
const ENDPOINT_ALIGN_WEIGHT: f32 = 1.65;
/// 离两键连线多远（距离平方，键为单位）时，每单位笔画长度的代价为 1；略放宽以减少自然圆弧的连线罚分。
const LINE_SCALE: f32 = 0.20;
/// 每个字母的固定价。取得小：落在另外两个键连线上的键（`z` 与 `o` 之间的 `h`、`z` 与 `i` 之间的 `u`）对齐它只比跳过它贵一点，近直线拐弯（`zui`、`sui`）能靠几何胜出，完全共线则交由词典分辨。
const LETTER_COST: f32 = 0.55;
/// 字母与前一个相同时的额外价（元音或非音节边界重复）。笔画画不出连按两次，没有它的话每个经过的键都会被再读一遍（`de` 读成 `dee`）。
const REPEAT_COST: f32 = 0.85;
/// 音节边界处的同辅音连字（如 `dian'nao`、`zhong'guo`、`nan'ning`）允许单次经过同键并在同一采样点上低价完成边界重复。
const BOUNDARY_CONSONANT_REPEAT_COST: f32 = 0.30;
/// [`rank_by_dictionary`] 重排时，词典权重的一个对数单位抵多少几何代价。
const DICTIONARY_WEIGHT: f32 = 0.7;
/// 不是词典词的串在按最罕见音节计分之外再付的代价。
const UNKNOWN_WORD_COST: f32 = 6.0;
/// 词典词每多一个音节，对数权重加多少。出货词典里常用词的权重在五十万上下、常用字在几百万，没有这一项的话，只要 `y` 落在笔画的连线上，企业（`qi'ye`）就会输给切（`qie`）。
const WORD_SYLLABLE_BONUS: f32 = 1.5;
/// 多词组合 DP 每多一次词边界切分所付的代价，确保整词始终明显优于拆词，同时避免 `zaima`/`woqu`/`haode`/`shide` 等常用高频组合被 1 键偏移的整词反超。
const COMPOSITIONAL_SPLIT_PENALTY: f32 = 1.95;
/// 束搜索中每个音节的基础切分代价与生僻度先验权重，抑制 `he'di'o`、`du'de'nv` 等无意义碎音节抢占槽位。
const SYLLABLE_PRIOR_BASE: f32 = 0.25;
const SYLLABLE_PRIOR_SCALE: f32 = 0.16;
const SYLLABLE_PRIOR_MAX_RARITY: f32 = 1.8;
/// 单字母元音音节（`a`/`e`/`o`）紧接在另一音节之后时的额外先验惩罚，避免 `hao`、`shuo`、`zhongguo` 误落成 `he'di'o`、`su'o`、`zhong'o`。
const SINGLE_VOWEL_TAIL_PENALTY: f32 = 0.85;
/// 笔画逆着一个对齐键到下一个对齐键的方向每走一个键所付的代价。只有连线代价时，笔画沿一条线来回走不花钱，于是在键盘一行上来回两次的 `laishuo` 被读成了 `lao`。
const BACKTRACK_COST: f32 = 2.0;
/// 没有字母对齐到的停留付多少。
const SKIPPED_DWELL_COST: f32 = 4.0;
/// 没有字母对齐到的瞬时减速谷（短于停留门槛但明显放慢）付多少；刻意低于 `LETTER_COST`（0.55），不诱发重复字母。
const SKIPPED_SLOW_COST: f32 = 0.40;
/// 没有字母对齐到的轨迹尖锐拐点付多少；刻意低于 `LETTER_COST`（0.55），防止噪声抖动诱导虚构多余字母，只作为真实急转弯的对齐加权。
const SKIPPED_CORNER_COST: f32 = 0.45;
/// 判定拐点的余弦阈值（约 80° 急转，配合 ±3 采样弦窗过滤高频手抖）。
const CORNER_COS_THRESHOLD: f32 = 0.17;
/// 抬手甩尾过滤的时间窗（毫秒）、最大回勾长度（键宽单位）与反向余弦阈值。
const LIFTOFF_WINDOW_MS: u32 = 18;
const LIFTOFF_MAX_LEN: f32 = 0.45;
const LIFTOFF_REVERSE_COS: f32 = -0.5;
/// 减速谷判定的最短持续时间（毫秒）及相对整笔中位速度的上限比例。
const SLOW_WINDOW_MS: u32 = 55;
const SLOW_SPEED_RATIO: f32 = 0.30;
/// 静止微抖折叠半径（键宽单位）：电容屏静止停靠时的微小抖动不应累加假弧长或触发回退罚分。
const JITTER_COLLAPSE_RADIUS: f32 = 0.18;
/// 首尾静止团折叠半径（键宽单位）：起手前或抬手前在同一键上原地晃动的多点折为单点。
const ENDPOINT_CLUSTER_RADIUS: f32 = 0.30;
/// 首尾端点空间豁免半径（键宽单位）：距首/尾点在此范围内的停留或减速一律不标记，避免把 `hao` 读成 `haoo`。
const ENDPOINT_EXEMPT_RADIUS: f32 = 0.55;
/// 离每个中段采样点都比这远（键为单位）的键不可能在串里；放宽到 1.65 以接住边缘键（`a`/`q`/`p`）的自然圆角切弯。
const NEAR_DISTANCE: f32 = 1.65;
/// 起止采样点优先收紧的邻域半径（键为单位），无命中时自动回退到 [`NEAR_DISTANCE`]。
const ENDPOINT_NEAR_DISTANCE: f32 = 1.25;
/// 每个采样点保留的前缀数（正式精解 vs 拖动实时预览）。
const TOKENS_PER_SAMPLE: usize = 12;
const PREVIEW_TOKENS_PER_SAMPLE: usize = 5;
/// 比同一采样点上最便宜的前缀贵出这么多的前缀会被丢掉。
const BEAM: f32 = 12.0;
const PREVIEW_BEAM: f32 = 7.5;
// `PruneToken` 用 u16 存前缀下标：起始最多 26 个前缀，每轮剪枝后存活不超过
// `MAX_SAMPLES * TOKENS_PER_SAMPLE` 个且每个最多扩展 26 个字母，总数需小于 65536。
const _: () = assert!(
    MAX_SAMPLES * TOKENS_PER_SAMPLE * 26 <= u16::MAX as usize
        && PREVIEW_TOKENS_PER_SAMPLE <= TOKENS_PER_SAMPLE
        && MAX_SAMPLES <= 128
);

/// 滑行解码算力档位：`Final` 用于抬手精解（满束宽 + 锐角/圆角双模板）；`Preview` 用于拖动中 55ms 节拍快速预览（对齐 Y 键盘 `hurriedBeam` 思路）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GlideDecodeMode {
    Final,
    Preview,
}

/// 已有足够短词候选到达终点时，给更长多音节前缀保留的几何余量，防止 2–4 字母短词在词典重排前提前掐死 6–10 字母长词。
const LONGER_WORD_MARGIN: f32 = 5.5;
/// 考虑的最长字母串；拼出更长的笔画不解码。
pub const MAX_GLIDE_LETTERS: usize = 30;
/// 手指在离停下处 [`DWELL_RADIUS`] 以内停这么久算一次主动停留（高于自然减速、低于刻意停顿）。
const DWELL_MS: u32 = 115;
const DWELL_RADIUS: f32 = 0.35;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GlidePoint {
    pub x: f32,
    pub y: f32,
    /// 距笔画开始的毫秒数，宿主量了才有；只有带时间才能找出停留。
    pub time_ms: Option<u32>,
}

/// 滑行与触点校准的握姿分桶：全宽竖屏、横屏、单手靠左、单手靠右各自独立学习偏心与方差，避免切换单手模式互相冲刷。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GlidePosture {
    #[default]
    Portrait,
    Landscape,
    OneHandedLeft,
    OneHandedRight,
}

impl GlidePosture {
    pub const fn from_landscape(landscape: bool) -> Self {
        if landscape {
            Self::Landscape
        } else {
            Self::Portrait
        }
    }

    pub fn parse_str(value: &str) -> Option<Self> {
        match value {
            "portrait" => Some(Self::Portrait),
            "landscape" => Some(Self::Landscape),
            "one_handed_left" => Some(Self::OneHandedLeft),
            "one_handed_right" => Some(Self::OneHandedRight),
            _ => None,
        }
    }
}

/// 宿主画出来的字母键，用宿主自己的坐标。
#[derive(Debug, Clone, PartialEq)]
pub struct GlideKeyboard {
    /// `a`..=`z` 各键的中心，按这个次序。
    pub centers: [(f32, f32); 26],
    pub key_width: f32,
    pub key_height: f32,
    /// 可选第 27 键（微软/自定义双拼的 `;` 韵母键中心），默认 `None`。
    pub semicolon: Option<(f32, f32)>,
    /// 是否横屏姿态（兼容既有字段；未显式指定 `posture` 时按 `Portrait`/`Landscape` 解析），默认 `false`。
    pub landscape: bool,
    /// 四分桶握姿（全宽竖屏 / 横屏 / 左单手 / 右单手），默认 `Portrait`。
    pub posture: GlidePosture,
}

#[derive(Debug, Clone, PartialEq)]
pub struct GlideHypothesis {
    /// 小写全拼字母，不带分隔符，每个音节都完整。
    pub letters: String,
    pub cost: f32,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct Sample {
    pub(super) x: f32,
    pub(super) y: f32,
    pub(super) dwell: bool,
    pub(super) slow: bool,
    pub(super) corner: bool,
    /// 多尺度局部转角强度（`0.0` 直线，`0.5` 90° 拐弯，`1.0` 180° 折返）。
    pub(super) turn: f32,
    /// 相对整笔中位速度的平滑局部速度比（无时间戳或匀速轨迹恒为 `1.0`）。
    pub(super) rel_speed: f32,
    /// 中段蓄意减速谷的非极大值抑制峰值强度（`0.0..=1.0`）。
    pub(super) slow_valley: f32,
}

impl GlideKeyboard {
    /// 解析生效的校准握姿：未显式设为单手/横屏但 `landscape == true` 时仍按 `Landscape` 处理，兼容旧调用方。
    pub const fn resolved_posture(&self) -> GlidePosture {
        match self.posture {
            GlidePosture::Portrait if self.landscape => GlidePosture::Landscape,
            other => other,
        }
    }

    /// 这套键位能不能用来解码：键宽键高为正的有限数，键中心都有限。
    pub fn is_valid(&self) -> bool {
        self.key_width.is_finite()
            && self.key_height.is_finite()
            && self.key_width > 0.0
            && self.key_height > 0.0
            && self
                .centers
                .iter()
                .all(|(x, y)| x.is_finite() && y.is_finite())
            && self
                .semicolon
                .is_none_or(|(x, y)| x.is_finite() && y.is_finite())
    }

    pub(crate) fn normalized_centers(&self) -> [(f32, f32); 26] {
        self.centers
            .map(|(x, y)| (x / self.key_width, y / self.key_height))
    }

    pub(crate) fn normalized_semicolon(&self) -> Option<(f32, f32)> {
        self.semicolon
            .map(|(x, y)| (x / self.key_width, y / self.key_height))
    }
}

/// 这一笔至多 `limit` 个字母串，代价低的在前；键位无效、不足两个点、有非有限坐标，或者没有完整的全拼串跟得上这一笔时为空。
#[allow(dead_code)]
pub fn decode_glide(
    keyboard: &GlideKeyboard,
    points: &[GlidePoint],
    limit: usize,
) -> Vec<GlideHypothesis> {
    if limit == 0
        || points.len() < 2
        || !keyboard.is_valid()
        || points.iter().any(|p| !p.x.is_finite() || !p.y.is_finite())
    {
        return Vec::new();
    }
    let normalized: Vec<GlidePoint> = points
        .iter()
        .map(|p| GlidePoint {
            x: p.x / keyboard.key_width,
            y: p.y / keyboard.key_height,
            time_ms: p.time_ms,
        })
        .collect();
    let mut samples = resample(&normalized);
    if samples.len() < 2 {
        return Vec::new();
    }
    let centers = keyboard.normalized_centers();
    let raw_samples_xy: Vec<(f32, f32)> = samples.iter().map(|s| (s.x, s.y)).collect();
    let (shift_x, shift_y) = geometry::compute_common_mode_shift(&centers, &samples);
    if shift_x != 0.0 || shift_y != 0.0 {
        for s in &mut samples {
            s.x -= shift_x;
            s.y -= shift_y;
        }
    }
    let aspect = (keyboard.key_width / keyboard.key_height).clamp(0.5, 2.5);
    let iso_x = aspect.sqrt();
    let iso_y = 1.0 / iso_x;
    Decoder::new(centers, &samples, raw_samples_xy, iso_x, iso_y).run(limit)
}

/// `points` 里各次停留的空间位置 `(x, y)`：手指在 [`DWELL_RADIUS`] 以内停了 [`DWELL_MS`] 或更久的地方。
fn dwell_locations(points: &[GlidePoint]) -> Vec<(f32, f32)> {
    let mut dwells = Vec::new();
    let mut start = 0;
    while start < points.len() {
        let Some(begin) = points[start].time_ms else {
            start += 1;
            continue;
        };
        let mut end = start;
        while end + 1 < points.len() && distance(points[start], points[end + 1]) <= DWELL_RADIUS {
            end += 1;
        }
        let rested = points[end]
            .time_ms
            .is_some_and(|stop| stop.saturating_sub(begin) >= DWELL_MS);
        if rested {
            let count = (end - start + 1) as f32;
            let (sx, sy) = points[start..=end]
                .iter()
                .fold((0.0f32, 0.0f32), |(ax, ay), p| (ax + p.x, ay + p.y));
            dwells.push((sx / count, sy / count));
            start = end + 1;
        } else {
            start += 1;
        }
    }
    dwells
}

fn distance(a: GlidePoint, b: GlidePoint) -> f32 {
    ((a.x - b.x).powi(2) + (a.y - b.y).powi(2)).sqrt()
}

/// 过滤抬手最后十余毫秒内因拇指离屏产生的短距反向回勾，不改动正常连续笔画与无时间戳的合成轨迹。
fn trim_liftoff_hook(points: &[GlidePoint]) -> &[GlidePoint] {
    if points.len() < 6 {
        return points;
    }
    let (Some(first_ms), Some(last_ms)) = (points[0].time_ms, points[points.len() - 1].time_ms)
    else {
        return points;
    };
    if last_ms.saturating_sub(first_ms) < 80 {
        return points;
    }
    let mut end = points.len();
    for _ in 0..2 {
        if end < 5 {
            break;
        }
        let tail = points[end - 1];
        let prev = points[end - 2];
        let (Some(t_tail), Some(t_prev)) = (tail.time_ms, prev.time_ms) else {
            break;
        };
        if last_ms.saturating_sub(t_prev) > LIFTOFF_WINDOW_MS
            || t_tail.saturating_sub(t_prev) > LIFTOFF_WINDOW_MS
        {
            break;
        }
        let (tx, ty) = (tail.x - prev.x, tail.y - prev.y);
        let t_len = (tx * tx + ty * ty).sqrt();
        if t_len <= 1e-4 || t_len > LIFTOFF_MAX_LEN {
            break;
        }
        // 回溯找到一段有效的主行进方向（至少 0.25 个键宽），避免用微抖动当参考方向。
        let mut anchor = end - 2;
        while anchor > 0 && distance(points[anchor], prev) < 0.25 {
            anchor -= 1;
        }
        let (px, py) = (prev.x - points[anchor].x, prev.y - points[anchor].y);
        let p_len = (px * px + py * py).sqrt();
        if p_len <= 1e-4 {
            break;
        }
        let cos = (tx * px + ty * py) / (t_len * p_len);
        if cos < LIFTOFF_REVERSE_COS {
            end -= 1;
        } else {
            break;
        }
    }
    &points[..end]
}

/// 折叠静止电容抖动与首尾键原地晃动团，避免静止微抖产生假弧长并在 `a -> o` 上累积回退罚分逼出 `haoo`。
fn collapse_stationary_jitter(points: &[GlidePoint]) -> Vec<GlidePoint> {
    if points.len() <= 2 {
        return points.to_vec();
    }
    let mut clean = Vec::with_capacity(points.len());
    clean.push(points[0]);
    for &point in &points[1..] {
        if distance(*clean.last().expect("non-empty"), point) >= JITTER_COLLAPSE_RADIUS {
            clean.push(point);
        } else if let Some(last) = clean.last_mut() {
            last.time_ms = point.time_ms;
        }
    }
    // 折叠尾键静止晃动团：如果末尾连续若干点始终停在末点 `ENDPOINT_CLUSTER_RADIUS` 内，只留一个干净终点。
    let tail_anchor = *points.last().expect("non-empty");
    let mut tail_start = clean.len();
    while tail_start > 1 && distance(clean[tail_start - 1], tail_anchor) <= ENDPOINT_CLUSTER_RADIUS {
        tail_start -= 1;
    }
    if tail_start < clean.len() {
        let kept_end = tail_start + 1;
        clean.truncate(kept_end);
        if let Some(last) = clean.last_mut() {
            last.time_ms = tail_anchor.time_ms;
        }
    }
    // 折叠首键静止晃动团。
    let head_anchor = points[0];
    let mut head_end = 0;
    while head_end + 2 < clean.len()
        && distance(clean[head_end + 1], head_anchor) <= ENDPOINT_CLUSTER_RADIUS
    {
        head_end += 1;
    }
    if head_end > 0 {
        clean.drain(1..=head_end);
    }
    if clean.len() < 2 {
        return vec![points[0], *points.last().expect("non-empty")];
    }
    clean
}

/// 找出未达到停留时长但瞬时速度跌至整笔中位速度一定比例以下的减速谷空间位置 `(x, y)`。
fn slow_locations(points: &[GlidePoint]) -> Vec<(f32, f32)> {
    if points.len() < 6 {
        return Vec::new();
    }
    let (Some(first_ms), Some(last_ms)) = (points[0].time_ms, points[points.len() - 1].time_ms)
    else {
        return Vec::new();
    };
    if last_ms.saturating_sub(first_ms) < 100 {
        return Vec::new();
    }
    let mut speeds = Vec::with_capacity(points.len());
    for index in 1..points.len() {
        let (Some(t0), Some(t1)) = (points[index - 1].time_ms, points[index].time_ms) else {
            continue;
        };
        let dt = t1.saturating_sub(t0);
        if dt > 0 {
            let ds = distance(points[index - 1], points[index]);
            speeds.push(ds / dt as f32);
        }
    }
    if speeds.len() < 4 {
        return Vec::new();
    }
    speeds.sort_by(f32::total_cmp);
    let median = speeds[speeds.len() / 2];
    let threshold = median * SLOW_SPEED_RATIO;
    if threshold <= 1e-6 {
        return Vec::new();
    }
    let mut slows = Vec::new();
    let mut start = 1;
    while start + 1 < points.len() {
        let Some(begin_ms) = points[start].time_ms else {
            start += 1;
            continue;
        };
        let mut end = start;
        while end + 2 < points.len() {
            let (Some(t0), Some(t1)) = (points[end].time_ms, points[end + 1].time_ms) else {
                break;
            };
            let dt = t1.saturating_sub(t0);
            let ds = distance(points[end], points[end + 1]);
            if dt > 0 && (ds / dt as f32) <= threshold {
                end += 1;
            } else {
                break;
            }
        }
        let duration = points[end]
            .time_ms
            .map_or(0, |stop| stop.saturating_sub(begin_ms));
        if end > start && duration >= SLOW_WINDOW_MS && duration < DWELL_MS {
            let count = (end - start + 1) as f32;
            let (sx, sy) = points[start..=end]
                .iter()
                .fold((0.0f32, 0.0f32), |(ax, ay), p| (ax + p.x, ay + p.y));
            slows.push((sx / count, sy / count));
            start = end + 1;
        } else {
            start += 1;
        }
    }
    slows
}

/// 沿笔画等距的采样点，含两端，先折叠静止微抖再重采样，并按空间坐标投影中间键的停留、减速谷、曲率与速度特征。
fn resample(points: &[GlidePoint]) -> Vec<Sample> {
    let raw = trim_liftoff_hook(points);
    let clean = collapse_stationary_jitter(raw);
    let mut arc = Vec::with_capacity(clean.len());
    let mut length = 0.0;
    arc.push(0.0);
    for pair in clean.windows(2) {
        length += distance(pair[0], pair[1]);
        arc.push(length);
    }
    let step = SAMPLE_STEP.max(length / (MAX_SAMPLES - 1) as f32);
    let count = ((length / step).ceil() as usize + 1).clamp(2, MAX_SAMPLES);
    let mut samples = Vec::with_capacity(count);
    let mut sample_times_ms: Vec<Option<f32>> = Vec::with_capacity(count);
    let mut segment = 0;
    for index in 0..count {
        let target = length * index as f32 / (count - 1) as f32;
        while segment + 2 < arc.len() && arc[segment + 1] < target {
            segment += 1;
        }
        let (a, b) = (clean[segment], clean[segment + 1]);
        let span = arc[segment + 1] - arc[segment];
        let t = if span > 0.0 {
            ((target - arc[segment]) / span).clamp(0.0, 1.0)
        } else {
            0.0
        };
        let interp_ms = match (a.time_ms, b.time_ms) {
            (Some(ta), Some(tb)) => Some(ta as f32 + (tb as f32 - ta as f32) * t),
            _ => None,
        };
        sample_times_ms.push(interp_ms);
        samples.push(Sample {
            x: a.x + (b.x - a.x) * t,
            y: a.y + (b.y - a.y) * t,
            dwell: false,
            slow: false,
            corner: false,
            turn: 0.0,
            rel_speed: 1.0,
            slow_valley: 0.0,
        });
    }
    if length > 0.0 && count >= 5 {
        let head = clean[0];
        let tail = *clean.last().expect("non-empty");
        let exempt_sq = ENDPOINT_EXEMPT_RADIUS * ENDPOINT_EXEMPT_RADIUS;
        let max_interior = count - 3;
        let nearest_interior = |x: f32, y: f32, list: &[Sample]| -> Option<usize> {
            let d_head = (x - head.x).powi(2) + (y - head.y).powi(2);
            let d_tail = (x - tail.x).powi(2) + (y - tail.y).powi(2);
            if d_head <= exempt_sq || d_tail <= exempt_sq {
                return None;
            }
            (2..=max_interior)
                .map(|i| (i, (list[i].x - x).powi(2) + (list[i].y - y).powi(2)))
                .min_by(|a, b| a.1.total_cmp(&b.1))
                .filter(|&(_, dist_sq)| dist_sq <= DWELL_RADIUS * DWELL_RADIUS)
                .map(|(i, _)| i)
        };
        // 先计算几何转角，再抑制急转拐点制动区内的伪停顿/伪减速，避免圆角切弯误罚目标词。
        geometry::populate_turn_and_corners(&mut samples);
        for (dx, dy) in dwell_locations(raw) {
            if let Some(index) = nearest_interior(dx, dy, &samples) {
                if !geometry::in_corner_braking_zone(&samples, index) {
                    samples[index].dwell = true;
                }
            }
        }
        for (sx, sy) in slow_locations(raw) {
            if let Some(index) = nearest_interior(sx, sy, &samples) {
                if !geometry::in_corner_braking_zone(&samples, index) {
                    samples[index].slow = true;
                }
            }
        }
        geometry::populate_speed_profile(&mut samples, &sample_times_ms, head, tail);
    }
    samples
}

/// 完整音节组成的字母前缀树。节点 0 是根，也代表一个恰好结束在两个音节之间的前缀。
/// 同时保存每个音节由出货词库统计的先验惩罚及子树最小先验，供束搜索在剪枝阶段优先保留自然中文音节。
struct SyllableTrie {
    /// 每个字母的子节点；0 表示没有，因为根不会是谁的子节点。
    children: Vec<[u16; 26]>,
    intact: Vec<bool>,
    /// 节点为完整音节时对应的 `INTACT_PINYIN` 索引（`0..421`），供 O(1) 查询 `421×421` 音节二元转移表；非完整音节为 `u16::MAX`。
    syl_id: Vec<u16>,
    /// 节点为完整音节时的音节先验代价；非完整音节为 `f32::INFINITY`。
    intact_prior: Vec<f32>,
    /// 以该节点为前缀的所有完整音节中最小的先验代价（用于未完成音节的可容许下界）。
    min_subtree_prior: Vec<f32>,
    /// 节点有字母 `l` 的子节点时第 `l` 位为 1。
    masks: Vec<u32>,
}

/// 26 键滑行不会刻意用 `v` 代替 `j/q/x/y` 后的 `u`，而 `v` 恰好位于键盘底排中央，极易被对角轨迹误拼出 `xv`/`yv`/`jv` 垃圾音节；仅保留必须用 `v` 区分的 `lv`/`lve`/`nv`/`nve`。
fn is_redundant_v_alias(syllable: &str) -> bool {
    matches!(
        syllable,
        "jv" | "jve" | "qv" | "qve" | "xv" | "xve" | "yv" | "yve"
    )
}

fn syllable_trie() -> &'static SyllableTrie {
    static TRIE: OnceLock<SyllableTrie> = OnceLock::new();
    TRIE.get_or_init(|| {
        let mut freqs: HashMap<&'static str, u64> = HashMap::new();
        for line in crate::nine_key::SYLLABLE_FREQUENCY.lines() {
            let mut parts = line.split('\t');
            let (Some(syl), Some(weight)) = (parts.next(), parts.next()) else {
                continue;
            };
            if let Ok(w) = weight.parse::<u64>() {
                freqs.insert(syl, w);
            }
        }
        let max_freq = freqs.values().copied().max().unwrap_or(1).max(1) as f64;

        let mut trie = SyllableTrie {
            children: vec![[0; 26]],
            intact: vec![false],
            syl_id: vec![u16::MAX],
            intact_prior: vec![f32::INFINITY],
            min_subtree_prior: vec![f32::INFINITY],
            masks: Vec::new(),
        };
        let canonical_ids: HashMap<&'static str, u16> = intact_pinyin_list()
            .iter()
            .enumerate()
            .map(|(i, &syl)| (syl, i as u16))
            .collect();

        for (idx, &syllable) in intact_pinyin_list().iter().enumerate() {
            if is_redundant_v_alias(syllable) {
                continue;
            }
            // `lue`/`nue` 在频度表、`421×421` 音节二元表与 `WordTrie` 中统一按规范拼写 `lve`/`nve` 建索引，
            // 复用规范音节的频度与 `syl_id` 可避免滑行 `lue`/`celue`/`nuedai` 吃满生僻罚分并漏掉整词奖励。
            let canonical = canonical_lattice_syllable(syllable);
            let freq = freqs.get(canonical).copied().unwrap_or(1).max(1) as f64;
            let rarity = ((max_freq / freq).ln() as f32 * SYLLABLE_PRIOR_SCALE)
                .clamp(0.0, SYLLABLE_PRIOR_MAX_RARITY);
            let prior = SYLLABLE_PRIOR_BASE + rarity;
            let mut node = 0;
            for &letter in syllable.as_bytes() {
                let slot = usize::from(letter - b'a');
                if trie.children[node][slot] == 0 {
                    trie.children.push([0; 26]);
                    trie.intact.push(false);
                    trie.syl_id.push(u16::MAX);
                    trie.intact_prior.push(f32::INFINITY);
                    trie.min_subtree_prior.push(f32::INFINITY);
                    trie.children[node][slot] =
                        u16::try_from(trie.children.len() - 1).expect("the syllable trie is small");
                }
                node = usize::from(trie.children[node][slot]);
                trie.min_subtree_prior[node] = trie.min_subtree_prior[node].min(prior);
            }
            trie.intact[node] = true;
            trie.syl_id[node] = canonical_ids.get(canonical).copied().unwrap_or(idx as u16);
            trie.intact_prior[node] = prior;
        }
        trie.min_subtree_prior[0] = SYLLABLE_PRIOR_BASE;
        trie.masks = trie
            .children
            .iter()
            .map(|children| {
                (0..26)
                    .filter(|&letter| children[letter] != 0)
                    .fold(0, |mask, letter| mask | 1 << letter)
            })
            .collect();
        trie
    })
}

/// 一个前缀在音节前缀树里同时活跃的状态上限：长度 1..=5 的后缀各至多 1 个节点，加上根节点 0，最多 6 个。
const MAX_TRIE_STATES: usize = 6;

/// 父前缀为延伸新字母预先算好的一个合法音节起点，`node` 是 `letters[start..p_len]` 在前缀树里走到的节点；
/// `start == p_len` 表示新单字母音节从根节点（0）起步。
#[derive(Clone, Copy)]
struct PriorStart {
    start: usize,
    base: f32,
    prev_syl: u16,
    node: u16,
}

/// 单笔解码的局部短语直映缓存槽数（每槽 16 字节，合计约 32 KB）。
const DECODE_PHRASE_CACHE_SLOTS: usize = 2048;

/// 将 1..=6 个 `< 512` 的音节 ID 与 `complete_end` 无损打包为唯一非零 `u64` 键：
/// 高位哨兵 1 后每音节 9 bit，末位 1 bit 记录完整/未完结尾；超过 6 音节或 `id >= 512` 返回 `None`。
fn phrase_cache_key(ids: &[u16], complete_end: bool) -> Option<u64> {
    if ids.is_empty() || ids.len() > 6 {
        return None;
    }
    let mut key = 1u64;
    for &id in ids {
        if id >= 512 {
            return None;
        }
        key = (key << 9) | u64::from(id);
    }
    Some((key << 1) | u64::from(complete_end))
}

#[inline]
fn phrase_cache_slot(key: u64) -> usize {
    (key.wrapping_mul(0x9e37_79b9_7f4a_7c15)
        >> (u64::BITS - DECODE_PHRASE_CACHE_SLOTS.ilog2())) as usize
}

#[cfg(test)]
fn unpack_phrase_cache_key(mut key: u64) -> Option<([u16; 6], usize, bool)> {
    if key == 0 {
        return None;
    }
    let complete_end = (key & 1) != 0;
    key >>= 1;
    let bits = u64::BITS as usize - key.leading_zeros() as usize;
    if bits == 0 || (bits - 1) % 9 != 0 {
        return None;
    }
    let count = (bits - 1) / 9;
    if !(1..=6).contains(&count) || (key >> (bits - 1)) != 1 {
        return None;
    }
    let mut ids = [0u16; 6];
    for pos in (0..count).rev() {
        ids[pos] = (key & 0x1ff) as u16;
        key >>= 9;
    }
    (key == 1).then_some((ids, count, complete_end))
}

/// 单笔解码内复用的无原子短语缓存：只在词前缀树存在时分配，解码结束即释放。
struct DecodePhraseCache {
    slots: Vec<(u64, f32)>,
}

impl DecodePhraseCache {
    fn new(enabled: bool) -> Self {
        Self {
            slots: if enabled {
                vec![(0, 0.0); DECODE_PHRASE_CACHE_SLOTS]
            } else {
                Vec::new()
            },
        }
    }

    #[inline]
    fn bonus(
        &mut self,
        bigram: &GlideLexiconBin,
        syl_ids: &[u16],
        complete_end: bool,
    ) -> f32 {
        let Some(key) = phrase_cache_key(syl_ids, complete_end) else {
            return bigram.word_trie_phrase_bonus(syl_ids, complete_end);
        };
        if self.slots.is_empty() {
            return bigram.word_trie_phrase_bonus_direct(syl_ids, complete_end);
        }
        let slot = &mut self.slots[phrase_cache_slot(key)];
        if slot.0 == key {
            return slot.1;
        }
        let value = bigram.word_trie_phrase_bonus_direct(syl_ids, complete_end);
        *slot = (key, value);
        value
    }
}

const EMPTY_PRIOR_START: PriorStart = PriorStart {
    start: 0,
    base: 0.0,
    prev_syl: u16::MAX,
    node: 0,
};

impl SyllableTrie {
    /// `states` 里某种切分后面可以接的字母。
    fn followers(&self, states: &[u16]) -> u32 {
        states
            .iter()
            .fold(0, |mask, &state| mask | self.masks[usize::from(state)])
    }

    /// 父前缀一次预计算延伸新字母会用到的所有合法音节起点，内层对多个后继字母复用同一份结果（栈上定长数组，零堆分配）。
    /// 起点范围与 `extend_segmentation_prior_cached` 的 `min_start..len` 精确对应：`min_start = (p_len + 1).saturating_sub(MAX_SYLLABLE_LENGTH)`。
    fn collect_prior_starts(
        &self,
        letters: &[u8],
        parent_dp: &[(f32, u16, u8); MAX_GLIDE_LETTERS + 1],
    ) -> ([PriorStart; MAX_SYLLABLE_LENGTH], usize) {
        let p_len = letters.len();
        let min_start = (p_len + 1).saturating_sub(MAX_SYLLABLE_LENGTH);
        let mut starts = [EMPTY_PRIOR_START; MAX_SYLLABLE_LENGTH];
        let mut count = 0usize;
        for start in min_start..=p_len {
            let (base, prev_syl, _) = parent_dp[start];
            if !base.is_finite() {
                continue;
            }
            let node = if start == p_len {
                // 新单字母音节从根节点起步，根节点记作 0。
                0
            } else {
                let mut node = 0usize;
                for &letter in &letters[start..p_len] {
                    let child = self.children[node][usize::from(letter)];
                    if child == 0 {
                        node = 0;
                        break;
                    }
                    node = usize::from(child);
                }
                if node == 0 {
                    continue;
                }
                u16::try_from(node).expect("the syllable trie is small")
            };
            starts[count] = PriorStart {
                start,
                base,
                prev_syl,
                node,
            };
            count += 1;
        }
        (starts, count)
    }

    /// 基于父前缀预计算起点的单字母增量音节先验：对每个合法起点只查一次 `children[parent_node][letter]`，
    /// 输出 `(dp_next, exact_prior, next_astar_cache)`，结果与 `extend_segmentation_prior_cached` 逐位一致。
    fn extend_segmentation_prior_from_parent(
        &self,
        parent_dp: &[(f32, u16, u8); MAX_GLIDE_LETTERS + 1],
        p_len: usize,
        starts: &[PriorStart],
        letter: u8,
        bigram: Option<&GlideLexiconBin>,
        phrase_cache: &mut DecodePhraseCache,
        parent_incomplete_bonus: &mut Option<f32>,
        astar_cache: &mut (u8, bool, f32),
    ) -> ((f32, u16, u8), f32) {
        let len = p_len + 1;
        if len == 0 || len > MAX_GLIDE_LETTERS {
            return ((f32::INFINITY, u16::MAX, 0), 0.0);
        }
        let mut dp_next = (f32::INFINITY, u16::MAX, 0u8);
        let mut best_partial = f32::INFINITY;
        let mut best_partial_start = 0usize;
        for start in starts {
            let child = self.children[usize::from(start.node)][usize::from(letter)];
            if child == 0 {
                continue;
            }
            let node = usize::from(child);
            if self.intact[node] {
                let mut step = self.intact_prior[node];
                if start.start > 0 && len - start.start == 1 {
                    step += SINGLE_VOWEL_TAIL_PENALTY;
                }
                let next_syl = self.syl_id[node];
                if let Some(bg) = bigram {
                    if start.prev_syl != u16::MAX && next_syl != u16::MAX {
                        step += bg.syllable_bigram_penalty(
                            usize::from(start.prev_syl),
                            usize::from(next_syl),
                        );
                    }
                }
                let next_cost = start.base + step;
                if next_cost < dp_next.0 {
                    dp_next = (next_cost, next_syl, start.start as u8);
                }
            }
            let mut partial = self.min_subtree_prior[node];
            if start.start > 0
                && len - start.start == 1
                && self.intact[node]
                && self.masks[node] == 0
            {
                partial += SINGLE_VOWEL_TAIL_PENALTY;
            }
            let next_cost = start.base + partial;
            if next_cost < best_partial {
                best_partial = next_cost;
                best_partial_start = start.start;
            }
        }
        let complete_wins = dp_next.0 <= best_partial;
        let result = dp_next.0.min(best_partial);
        if !result.is_finite() {
            return (dp_next, 0.0);
        }
        if let Some(bg) = bigram.filter(|b| b.has_word_trie()) {
            let start_cursor = if complete_wins {
                len
            } else {
                best_partial_start
            };
            if start_cursor == 0 {
                *astar_cache = (0, complete_wins, 0.0);
                return (dp_next, result);
            }
            if start_cursor < len
                && start_cursor as u8 == astar_cache.0
                && complete_wins == astar_cache.1
            {
                return (dp_next, result - astar_cache.2);
            }
            // 父前缀以完整音节结尾而新字母开启未完成音节时，同一父前缀下所有此类后继共享同一份
            // `(parent_syls, false)` 奖励，只算一次并复用给其余后继字母。
            let share_parent_incomplete = !complete_wins && start_cursor == p_len;
            if share_parent_incomplete {
                if let Some(bonus) = *parent_incomplete_bonus {
                    *astar_cache = (start_cursor as u8, complete_wins, bonus);
                    return (dp_next, result - bonus);
                }
            }
            let mut syl_rev = [0u16; 16];
            let mut count = 0usize;
            let mut cursor = start_cursor;
            while cursor > 0 && count < syl_rev.len() {
                let (_, syl_id, prev) = if cursor == len {
                    dp_next
                } else {
                    parent_dp[cursor]
                };
                if syl_id == u16::MAX {
                    break;
                }
                syl_rev[count] = syl_id;
                count += 1;
                cursor = usize::from(prev);
            }
            let astar_bonus = if count > 0 {
                syl_rev[..count].reverse();
                phrase_cache.bonus(bg, &syl_rev[..count], complete_wins)
            } else {
                0.0
            };
            if share_parent_incomplete {
                *parent_incomplete_bonus = Some(astar_bonus);
            }
            *astar_cache = (start_cursor as u8, complete_wins, astar_bonus);
            return (dp_next, result - astar_bonus);
        }
        (dp_next, result)
    }

    /// 把在 `states` 所示切分的前缀后面接上 `letter` 之后、每种合法切分的状态写进栈缓冲区并返回数量。
    fn extend(&self, states: &[u16], letter: u8, next: &mut [u16; MAX_TRIE_STATES]) -> usize {
        let mut len = 0usize;
        for &state in states {
            let child = self.children[usize::from(state)][usize::from(letter)];
            if child == 0 {
                continue;
            }
            let node = usize::from(child);
            if self.intact[node] && !next[..len].contains(&0) && len < MAX_TRIE_STATES {
                next[len] = 0;
                len += 1;
            }
            if self.masks[node] != 0 && !next[..len].contains(&child) && len < MAX_TRIE_STATES {
                next[len] = child;
                len += 1;
            }
        }
        len
    }

    /// 增量计算增加末尾字母后的最小音节先验代价：`dp[0..len]` 由前驱前缀直接继承，只扫描跨越新末尾 `len` 的最后至多 6 个起始位置，零堆分配且与全量 `segmentation_prior` 逐位一致。
    fn extend_segmentation_prior(
        &self,
        letters: &[u8],
        dp: &mut [(f32, u16, u8); MAX_GLIDE_LETTERS + 1],
        bigram: Option<&GlideLexiconBin>,
    ) -> f32 {
        let mut cache = (u8::MAX, false, 0.0f32);
        self.extend_segmentation_prior_cached(letters, dp, bigram, &mut cache)
    }

    /// 带父节点 `(start_cursor, complete_wins, astar_bonus)` 复用的增量音节先验计算：
    /// 延伸未完音节时若 `(start_cursor, complete_wins)` 未变且 `start_cursor < len`，
    /// 则 `dp[0..=start_cursor]` 回溯链与父节点逐字节一致，可直接复用缓存奖励，100% 位级等价。
    fn extend_segmentation_prior_cached(
        &self,
        letters: &[u8],
        dp: &mut [(f32, u16, u8); MAX_GLIDE_LETTERS + 1],
        bigram: Option<&GlideLexiconBin>,
        astar_cache: &mut (u8, bool, f32),
    ) -> f32 {
        let len = letters.len();
        if len == 0 || len > MAX_GLIDE_LETTERS {
            return 0.0;
        }
        dp[len] = (f32::INFINITY, u16::MAX, 0);
        let mut best_partial = f32::INFINITY;
        let mut best_partial_start = 0usize;
        let min_start = len.saturating_sub(MAX_SYLLABLE_LENGTH);
        for start in min_start..len {
            let (base, prev_syl, _) = dp[start];
            if !base.is_finite() {
                continue;
            }
            let mut node = 0usize;
            for &letter in &letters[start..len] {
                let child = self.children[node][usize::from(letter)];
                if child == 0 {
                    node = 0;
                    break;
                }
                node = usize::from(child);
            }
            if node == 0 {
                continue;
            }
            if self.intact[node] {
                let mut step = self.intact_prior[node];
                if start > 0 && len - start == 1 {
                    step += SINGLE_VOWEL_TAIL_PENALTY;
                }
                let next_syl = self.syl_id[node];
                if let Some(bg) = bigram {
                    if prev_syl != u16::MAX && next_syl != u16::MAX {
                        step += bg.syllable_bigram_penalty(
                            usize::from(prev_syl),
                            usize::from(next_syl),
                        );
                    }
                }
                let next_cost = base + step;
                if next_cost < dp[len].0 {
                    dp[len] = (next_cost, next_syl, start as u8);
                }
            }
            let mut partial = self.min_subtree_prior[node];
            if start > 0 && len - start == 1 && self.intact[node] && self.masks[node] == 0 {
                partial += SINGLE_VOWEL_TAIL_PENALTY;
            }
            let next_cost = base + partial;
            if next_cost < best_partial {
                best_partial = next_cost;
                best_partial_start = start;
            }
        }
        let complete_wins = dp[len].0 <= best_partial;
        let result = dp[len].0.min(best_partial);
        if !result.is_finite() {
            return 0.0;
        }
        if let Some(bg) = bigram.filter(|b| b.has_word_trie()) {
            let start_cursor = if complete_wins {
                len
            } else {
                best_partial_start
            };
            if start_cursor == 0 {
                *astar_cache = (0, complete_wins, 0.0);
                return result;
            }
            if start_cursor < len
                && start_cursor as u8 == astar_cache.0
                && complete_wins == astar_cache.1
            {
                return result - astar_cache.2;
            }
            let mut syl_rev = [0u16; 16];
            let mut count = 0usize;
            let mut cursor = start_cursor;
            while cursor > 0 && count < syl_rev.len() {
                let (_, syl_id, prev) = dp[cursor];
                if syl_id == u16::MAX {
                    break;
                }
                syl_rev[count] = syl_id;
                count += 1;
                cursor = usize::from(prev);
            }
            let astar_bonus = if count > 0 {
                syl_rev[..count].reverse();
                bg.word_trie_phrase_bonus(&syl_rev[..count], complete_wins)
            } else {
                0.0
            };
            *astar_cache = (start_cursor as u8, complete_wins, astar_bonus);
            return result - astar_bonus;
        }
        result
    }

    /// 计算字母前缀在所有合法音节切分（可含末尾未完音节）下的最小先验代价，零堆分配；
    /// 传入离线 `msime-glide.bin` 时同步叠加 `421×421` 音节 Bigram 转移先验与 `MSGL` v2 全拼音节词前缀树 A* 下界减免，
    /// 使束搜索在剪枝阶段优先保住真实高频多音节词与连词短语。
    fn segmentation_prior(&self, letters: &[u8], bigram: Option<&GlideLexiconBin>) -> f32 {
        let len = letters.len();
        if len == 0 || len > MAX_GLIDE_LETTERS {
            return 0.0;
        }
        // dp[pos] = (最小音节先验代价, 到达 pos 的末尾音节 ID, 上一边界位置)
        let mut dp = [(f32::INFINITY, u16::MAX, 0u8); MAX_GLIDE_LETTERS + 1];
        dp[0] = (0.0, u16::MAX, 0);
        let mut best_partial = f32::INFINITY;
        let mut best_partial_start = 0usize;
        for start in 0..len {
            let (base, prev_syl, _) = dp[start];
            if !base.is_finite() {
                continue;
            }
            let mut node = 0usize;
            let max_end = (start + MAX_SYLLABLE_LENGTH).min(len);
            for end in (start + 1)..=max_end {
                let child = self.children[node][usize::from(letters[end - 1])];
                if child == 0 {
                    break;
                }
                node = usize::from(child);
                if self.intact[node] {
                    let mut step = self.intact_prior[node];
                    if start > 0 && end - start == 1 {
                        step += SINGLE_VOWEL_TAIL_PENALTY;
                    }
                    let next_syl = self.syl_id[node];
                    if let Some(bg) = bigram {
                        if prev_syl != u16::MAX && next_syl != u16::MAX {
                            step += bg.syllable_bigram_penalty(
                                usize::from(prev_syl),
                                usize::from(next_syl),
                            );
                        }
                    }
                    let next_cost = base + step;
                    if next_cost < dp[end].0 {
                        dp[end] = (next_cost, next_syl, start as u8);
                    }
                }
                if end == len {
                    let mut partial = self.min_subtree_prior[node];
                    if start > 0 && end - start == 1 && self.intact[node] && self.masks[node] == 0 {
                        partial += SINGLE_VOWEL_TAIL_PENALTY;
                    }
                    let next_cost = base + partial;
                    if next_cost < best_partial {
                        best_partial = next_cost;
                        best_partial_start = start;
                    }
                }
            }
        }
        let complete_wins = dp[len].0 <= best_partial;
        let result = dp[len].0.min(best_partial);
        if !result.is_finite() {
            return 0.0;
        }
        if let Some(bg) = bigram.filter(|b| b.has_word_trie()) {
            let mut syl_rev = [0u16; 16];
            let mut count = 0usize;
            let mut cursor = if complete_wins {
                len
            } else {
                best_partial_start
            };
            while cursor > 0 && count < syl_rev.len() {
                let (_, syl_id, prev) = dp[cursor];
                if syl_id == u16::MAX {
                    break;
                }
                syl_rev[count] = syl_id;
                count += 1;
                cursor = usize::from(prev);
            }
            if count > 0 {
                syl_rev[..count].reverse();
                let astar_bonus = bg.word_trie_phrase_bonus(&syl_rev[..count], complete_wins);
                return result - astar_bonus;
            }
        }
        result
    }

    /// 完整串是否只能通过把单字母元音音节（`a`/`e`/`o`）粘在另一音节后面才能切分（如 `he'di'o`、`zhong'o`）。
    /// 不引入词频（避免与 `rank_by_dictionary` 双重计权），仅做结构正则。
    fn structural_tail_penalty(&self, letters: &[u8]) -> f32 {
        let len = letters.len();
        if len <= 1 || len > MAX_GLIDE_LETTERS {
            return 0.0;
        }
        let mut dp = [f32::INFINITY; MAX_GLIDE_LETTERS + 1];
        dp[0] = 0.0;
        for start in 0..len {
            let base = dp[start];
            if !base.is_finite() {
                continue;
            }
            let mut node = 0usize;
            let max_end = (start + MAX_SYLLABLE_LENGTH).min(len);
            for end in (start + 1)..=max_end {
                let child = self.children[node][usize::from(letters[end - 1])];
                if child == 0 {
                    break;
                }
                node = usize::from(child);
                if self.intact[node] {
                    let penalty = if start > 0 && end - start == 1 {
                        SINGLE_VOWEL_TAIL_PENALTY
                    } else {
                        0.0
                    };
                    let next_cost = base + penalty;
                    if next_cost < dp[end] {
                        dp[end] = next_cost;
                    }
                }
            }
        }
        if dp[len].is_finite() {
            dp[len]
        } else {
            0.0
        }
    }
}

/// 一个字母前缀（字母记作 `0..26`）、它各种合法切分在前缀树里的状态，以及它对齐到各采样点的代价，按采样点排序。`letters` 与 `states` 驻留在栈定长数组，避免束扩展高频堆分配。
struct Prefix {
    letters: [u8; MAX_GLIDE_LETTERS],
    letters_len: u8,
    states: [u16; MAX_TRIE_STATES],
    states_len: u8,
    costs: Vec<(usize, f32)>,
    prior: f32,
    astar_cursor: u8,
    astar_complete: bool,
    astar_bonus: f32,
    seg_dp: [(f32, u16, u8); MAX_GLIDE_LETTERS + 1],
}

impl Prefix {
    fn empty() -> Self {
        let mut seg_dp = [(f32::INFINITY, u16::MAX, 0); MAX_GLIDE_LETTERS + 1];
        seg_dp[0] = (0.0, u16::MAX, 0);
        Self {
            letters: [0; MAX_GLIDE_LETTERS],
            letters_len: 0,
            states: [0; MAX_TRIE_STATES],
            states_len: 0,
            costs: Vec::new(),
            prior: 0.0,
            astar_cursor: u8::MAX,
            astar_complete: false,
            astar_bonus: 0.0,
            seg_dp,
        }
    }

    #[inline]
    fn letters_slice(&self) -> &[u8] {
        &self.letters[..usize::from(self.letters_len)]
    }

    #[inline]
    fn states_slice(&self) -> &[u16] {
        &self.states[..usize::from(self.states_len)]
    }
}

/// `level`、`next` 与 `recycled` 只搬运指针而不是约 330 字节的 [`Prefix`]；
/// 前缀在同一次解码内反复进出这些容器，复用堆上的对象，不做跨笔缓存。
/// 这里刻意使用 `Box`。
type BeamPrefix = Box<Prefix>;

/// `prune` 在每个采样点上的候选令牌：综合代价、前缀下标与 `costs` 里的项下标。
/// 三个字段共 8 字节，避免每个采样点为上百个令牌搬运更大的元组。
#[derive(Clone, Copy)]
struct PruneToken {
    cost: f32,
    prefix: u16,
    entry: u8,
}

/// `prune` 跨 beam 轮次复用的临时容器，避免每轮为采样点和前缀重新建嵌套向量；`keep` 用 `u128` 位图替代 `Vec<Vec<bool>>`（`MAX_SAMPLES == 128`），零内层堆分配。
struct PruneScratch {
    at: Vec<Vec<PruneToken>>,
    keep: Vec<u128>,
}

impl PruneScratch {
    fn new(count: usize) -> Self {
        Self {
            at: (0..count).map(|_| Vec::new()).collect(),
            keep: Vec::new(),
        }
    }
}

struct Decoder {
    /// 把字母 `l` 对齐到采样点 `j` 的代价是 `align[l][j]`；笔画从没靠近的字母为 `None`。
    align: [Option<Vec<f32>>; 26],
    /// 离各字母键 [`NEAR_DISTANCE`] 以内的采样点，升序：字母只对齐到这些地方。
    reach: [Vec<usize>; 26],
    centers: [(f32, f32); 26],
    norm_xy: Box<[(f32, f32)]>,
    base_step_pen: Box<[f32]>,
    tangents: Box<[(f32, bool)]>,
    turn_damp_weight: Box<[f32]>,
    weight: f32,
    iso_x: f32,
    iso_y: f32,
    near_slot: [u8; 26],
    near_count: usize,
    /// 仅针对可达字母对 `sf * near_count + st` 的惰性内联连线前缀池（`OnceLock<[f32; MAX_SAMPLES]>`），
    /// 既避免预计算几百条未用边，又保证 `score()` / `beam` 期间零堆分配。
    line_slots: Box<[OnceLock<[f32; MAX_SAMPLES]>]>,
    seed_lines: Vec<Option<Vec<f32>>>,
    weight_bits: u32,
    start_limit_bits: u32,
    samples_snapshot: Vec<Sample>,
    samples_xy: Vec<(f32, f32)>,
    count: usize,
}

#[inline]
fn sample_bit_eq(a: &Sample, b: &Sample) -> bool {
    a.x.to_bits() == b.x.to_bits()
        && a.y.to_bits() == b.y.to_bits()
        && a.dwell == b.dwell
        && a.slow == b.slow
        && a.corner == b.corner
        && a.turn.to_bits() == b.turn.to_bits()
        && a.rel_speed.to_bits() == b.rel_speed.to_bits()
        && a.slow_valley.to_bits() == b.slow_valley.to_bits()
}

impl Decoder {
    fn new(
        centers: [(f32, f32); 26],
        samples: &[Sample],
        raw_samples_xy: Vec<(f32, f32)>,
        iso_x: f32,
        iso_y: f32,
    ) -> Self {
        Self::new_with_incremental_prefix(
            centers,
            samples,
            raw_samples_xy,
            iso_x,
            iso_y,
            0,
            (0.0, 0.0),
            None,
        )
        .0
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn new_with_incremental_prefix(
        centers: [(f32, f32); 26],
        samples: &[Sample],
        raw_samples_xy: Vec<(f32, f32)>,
        iso_x: f32,
        iso_y: f32,
        keyboard_fp: u64,
        shift: (f32, f32),
        prev: Option<&stream_cache::IncrementalDecoderState>,
    ) -> (Self, bool) {
        let length: f32 = samples
            .windows(2)
            .map(|pair| ((pair[0].x - pair[1].x).powi(2) + (pair[0].y - pair[1].y).powi(2)).sqrt())
            .sum();
        // 每个采样点代表的笔画长度，这样连线代价与采样疏密无关。
        let weight = length / (samples.len() - 1) as f32;
        let near = NEAR_DISTANCE * NEAR_DISTANCE;
        let endpoint_near = ENDPOINT_NEAR_DISTANCE * ENDPOINT_NEAR_DISTANCE;
        let last = samples.len() - 1;
        let start_limit = if (0..26).any(|l| {
            let (cx, cy) = centers[l];
            (samples[0].x - cx).powi(2) + (samples[0].y - cy).powi(2) <= endpoint_near
        }) {
            endpoint_near
        } else {
            near
        };
        let end_limit = if (0..26).any(|l| {
            let (cx, cy) = centers[l];
            (samples[last].x - cx).powi(2) + (samples[last].y - cy).powi(2) <= endpoint_near
        }) {
            endpoint_near
        } else {
            near
        };

        // 仅当键盘指纹、采样步长、共模平移、起点半径及非末点前缀完全位级一致时才复用前缀几何。
        let stable_len = prev
            .filter(|p| {
                p.keyboard_fp == keyboard_fp
                    && p.weight_bits == weight.to_bits()
                    && p.start_limit_bits == start_limit.to_bits()
                    && p.shift_bits == (shift.0.to_bits(), shift.1.to_bits())
                    && p.iso_bits == (iso_x.to_bits(), iso_y.to_bits())
            })
            .map(|p| {
                let max_prefix = p.samples.len().saturating_sub(1).min(last);
                samples[..max_prefix]
                    .iter()
                    .zip(&p.samples[..max_prefix])
                    .take_while(|(a, b)| sample_bit_eq(a, b))
                    .count()
            })
            .unwrap_or(0);
        let reused = stable_len >= 4;
        let reuse_n = if reused { stable_len } else { 0 };
        let prev_reused = if reused { prev } else { None };

        let limit_at = |j: usize| -> f32 {
            if j == 0 {
                start_limit
            } else if j == last {
                end_limit
            } else if samples[j].turn >= 0.45 {
                let r = NEAR_DISTANCE + 0.45 * samples[j].turn;
                r * r
            } else {
                near
            }
        };

        let mut reach: [Vec<usize>; 26] = std::array::from_fn(|_| Vec::new());
        let mut align: [Option<Vec<f32>>; 26] = std::array::from_fn(|_| None);
        for letter in 0..26usize {
            let (cx, cy) = centers[letter];
            if let Some(p) = prev_reused {
                let prev_has = p.align[letter].as_deref();
                let mut r_list = Vec::new();
                for j in reuse_n..samples.len() {
                    let d = (samples[j].x - cx).powi(2) + (samples[j].y - cy).powi(2);
                    if d <= limit_at(j) {
                        r_list.push(j);
                    }
                }
                if prev_has.is_none() && r_list.is_empty() {
                    continue;
                }
                // `0..reuse_n` 内凡进过 `reach` 的采样点可直接沿用旧 `align` 或旧可达条件；若旧 `align` 为空则补扫 `0..reuse_n`。
                let mut full_reach = Vec::new();
                let mut costs = Vec::with_capacity(samples.len());
                if let Some(prev_costs) = prev_has {
                    for j in 0..reuse_n {
                        if (samples[j].x - cx).powi(2) + (samples[j].y - cy).powi(2) <= limit_at(j) {
                            full_reach.push(j);
                        }
                    }
                    costs.extend_from_slice(&prev_costs[..reuse_n]);
                } else {
                    for j in 0..reuse_n {
                        let d = (samples[j].x - cx).powi(2) + (samples[j].y - cy).powi(2);
                        let cost = if j == 0 {
                            (d / ALIGN_SCALE) * ENDPOINT_ALIGN_WEIGHT
                        } else {
                            geometry::interior_align_cost(d, ALIGN_SCALE, &samples[j])
                        };
                        costs.push(cost);
                    }
                }
                full_reach.extend_from_slice(&r_list);
                for j in reuse_n..samples.len() {
                    let d = (samples[j].x - cx).powi(2) + (samples[j].y - cy).powi(2);
                    let cost = if j == 0 || j == last {
                        (d / ALIGN_SCALE) * ENDPOINT_ALIGN_WEIGHT
                    } else {
                        geometry::interior_align_cost(d, ALIGN_SCALE, &samples[j])
                    };
                    costs.push(cost);
                }
                if !full_reach.is_empty() {
                    reach[letter] = full_reach;
                    align[letter] = Some(costs);
                }
            } else {
                let mut r_list = Vec::new();
                let mut squared_tail = Vec::with_capacity(samples.len());
                for (j, s) in samples.iter().enumerate() {
                    let d = (s.x - cx).powi(2) + (s.y - cy).powi(2);
                    squared_tail.push(d);
                    if d <= limit_at(j) {
                        r_list.push(j);
                    }
                }
                if !r_list.is_empty() {
                    reach[letter] = r_list;
                    align[letter] = Some(
                        squared_tail
                            .into_iter()
                            .enumerate()
                            .map(|(j, d)| {
                                if j == 0 || j == last {
                                    (d / ALIGN_SCALE) * ENDPOINT_ALIGN_WEIGHT
                                } else {
                                    geometry::interior_align_cost(d, ALIGN_SCALE, &samples[j])
                                }
                            })
                            .collect(),
                    );
                }
            }
        }

        let tangents = geometry::compute_stabilized_tangents(samples, iso_x, iso_y).into_boxed_slice();
        let norm_xy: Box<[(f32, f32)]> = samples.iter().map(|s| (s.x, s.y)).collect();
        let base_step_pen: Box<[f32]> = samples
            .iter()
            .map(|s| {
                let mut pen = if s.dwell {
                    SKIPPED_DWELL_COST
                } else {
                    let slow_pen = if s.slow { SKIPPED_SLOW_COST } else { 0.0 };
                    let valley_pen = s.slow_valley * geometry::SKIPPED_SLOW_VALLEY_COST;
                    slow_pen.max(valley_pen)
                };
                if s.corner && !s.dwell {
                    pen += SKIPPED_CORNER_COST;
                }
                pen
            })
            .collect();
        let turn_damp_weight: Box<[f32]> = samples
            .iter()
            .map(|s| {
                let corner_damp = (1.0 - 0.75 * s.turn).max(0.20);
                geometry::TRANSIT_ANGLE_WEIGHT * corner_damp * weight
            })
            .collect();
        let mut near_slot = [u8::MAX; 26];
        let mut near_count = 0usize;
        for letter in 0..26 {
            if align[letter].is_some() {
                near_slot[letter] = near_count as u8;
                near_count += 1;
            }
        }
        let line_slots: Box<[OnceLock<[f32; MAX_SAMPLES]>]> =
            (0..(near_count * near_count)).map(|_| OnceLock::new()).collect();
        let mut seed_lines = Vec::new();
        if let Some(p) = prev_reused {
            seed_lines.resize(near_count * near_count, None);
            for (from_u8, to_u8, prefix) in &p.line_prefixes {
                let from = usize::from(*from_u8);
                let to = usize::from(*to_u8);
                let sf = near_slot[from];
                let st = near_slot[to];
                if sf != u8::MAX && st != u8::MAX && prefix.len() >= reuse_n {
                    let idx = usize::from(sf) * near_count + usize::from(st);
                    seed_lines[idx] = Some(prefix[..reuse_n].to_vec());
                }
            }
        }
        let decoder = Self {
            align,
            reach,
            centers,
            norm_xy,
            base_step_pen,
            tangents,
            turn_damp_weight,
            weight,
            iso_x,
            iso_y,
            near_slot,
            near_count,
            line_slots,
            seed_lines,
            weight_bits: weight.to_bits(),
            start_limit_bits: start_limit.to_bits(),
            samples_snapshot: if prev.is_some() || keyboard_fp != 0 {
                samples.to_vec()
            } else {
                Vec::new()
            },
            samples_xy: raw_samples_xy,
            count: samples.len(),
        };
        (decoder, reused)
    }

    pub(super) fn export_incremental_state(
        &self,
        keyboard_fp: u64,
        shift: (f32, f32),
    ) -> stream_cache::IncrementalDecoderState {
        let mut line_prefixes = Vec::new();
        for from in 0..26usize {
            let sf = self.near_slot[from];
            if sf == u8::MAX {
                continue;
            }
            for to in 0..26usize {
                let st = self.near_slot[to];
                if st == u8::MAX {
                    continue;
                }
                let idx = usize::from(sf) * self.near_count + usize::from(st);
                if let Some(arr) = self.line_slots[idx].get() {
                    line_prefixes.push((from as u8, to as u8, arr[..self.count].to_vec()));
                }
            }
        }
        stream_cache::IncrementalDecoderState {
            keyboard_fp,
            weight_bits: self.weight_bits,
            start_limit_bits: self.start_limit_bits,
            shift_bits: (shift.0.to_bits(), shift.1.to_bits()),
            iso_bits: (self.iso_x.to_bits(), self.iso_y.to_bits()),
            samples: self.samples_snapshot.clone(),
            align: self.align.clone(),
            line_prefixes,
        }
    }

    #[inline]
    pub(super) fn line(&self, from: usize, to: usize) -> Option<&[f32]> {
        let sf = self.near_slot[from];
        let st = self.near_slot[to];
        if sf == u8::MAX || st == u8::MAX {
            return None;
        }
        let idx = usize::from(sf) * self.near_count + usize::from(st);
        let seed = self.seed_lines.get(idx).and_then(|v| v.as_deref());
        let arr = self.line_slots[idx].get_or_init(|| self.compute_line(from, to, seed));
        Some(&arr[..self.count])
    }

    fn compute_line(&self, from: usize, to: usize, seed: Option<&[f32]>) -> [f32; MAX_SAMPLES] {
        let a = self.centers[from];
        let b = self.centers[to];
        let (dx, dy) = (b.0 - a.0, b.1 - a.1);
        let span = dx * dx + dy * dy;
        let length = span.sqrt();
        let ideal_angle =
            (from != to && length > 1e-4).then(|| (dy * self.iso_y).atan2(dx * self.iso_x));
        let mut out = [0.0f32; MAX_SAMPLES];
        let (start_idx, mut total, mut previous) = if let Some(prefix) = seed {
            let n = prefix.len();
            out[..n].copy_from_slice(prefix);
            (n, prefix[n - 1], Some(self.norm_xy[n - 1]))
        } else {
            (0, 0.0f32, None)
        };
        for idx in start_idx..self.count {
            let (sx, sy) = self.norm_xy[idx];
            if let Some((px, py)) = previous.filter(|_| length > 0.0) {
                let along = ((sx - px) * dx + (sy - py) * dy) / length;
                total += (-along).max(0.0) * BACKTRACK_COST;
            }
            previous = Some((sx, sy));
            let t = if span > 0.0 {
                (((sx - a.0) * dx + (sy - a.1) * dy) / span).clamp(0.0, 1.0)
            } else {
                0.0
            };
            let off = (sx - a.0 - dx * t).powi(2) + (sy - a.1 - dy * t).powi(2);
            total += off / LINE_SCALE * self.weight;
            if let Some(ideal) = ideal_angle {
                let (theta, valid) = self.tangents[idx];
                if valid {
                    let dtheta = geometry::wrap_angle_diff(theta, ideal).abs();
                    let excess = (dtheta - geometry::TRANSIT_ANGLE_DEADZONE).max(0.0);
                    if excess > 0.0 {
                        total += excess * excess * self.turn_damp_weight[idx];
                    }
                }
            }
            total += self.base_step_pen[idx];
            out[idx] = total;
        }
        out
    }

    fn run(&self, limit: usize) -> Vec<GlideHypothesis> {
        self.run_with_mode(limit, GlideDecodeMode::Final, None)
    }

    fn run_with_mode(
        &self,
        limit: usize,
        mode: GlideDecodeMode,
        bigram: Option<&GlideLexiconBin>,
    ) -> Vec<GlideHypothesis> {
        // debug 构建未做优化时单步耗时约为 release 的 8–10 倍，放宽测试期墙钟阈值避免误截断；release 保持紧凑实时预算。
        let debug_scale: u64 = if cfg!(debug_assertions) { 8 } else { 1 };
        let (hurry_ms, hard_ms) = match mode {
            GlideDecodeMode::Final => (14 * debug_scale, 30 * debug_scale),
            GlideDecodeMode::Preview => (3 * debug_scale, 7 * debug_scale),
        };
        self.run_with_mode_and_budget(
            limit,
            mode,
            bigram,
            std::time::Duration::from_millis(hurry_ms),
            std::time::Duration::from_millis(hard_ms),
        )
    }

    #[allow(clippy::vec_box)]
    pub(super) fn run_with_mode_and_budget(
        &self,
        limit: usize,
        mode: GlideDecodeMode,
        bigram: Option<&GlideLexiconBin>,
        hurry_budget: std::time::Duration,
        hard_budget: std::time::Duration,
    ) -> Vec<GlideHypothesis> {
        let has_lexicon_bin = bigram.is_some_and(|b| b.quanpin_entry_count() > 0);
        let (mut beam, hurried_beam, mut tokens_per_sample, hurried_tokens) = match mode {
            GlideDecodeMode::Final => (BEAM, 8.5f32, TOKENS_PER_SAMPLE, 6usize),
            GlideDecodeMode::Preview => (PREVIEW_BEAM, 5.5f32, PREVIEW_TOKENS_PER_SAMPLE, 3usize),
        };
        let started = std::time::Instant::now();
        // Beam 规模统计（任务 E2 / F2）：只在 profile 打开时累加，普通路径零额外成本。
        // F2 按单位分计：尝试（前缀, 字母）→ 可达性过滤 → 字典树过滤 → 进入几何扫描；
        // 几何位置数过滤 → 整条前缀无存活淘汰 → 精确先验后位置过滤 → 无存活淘汰 →
        // prune() 整条淘汰 → 后续上界淘汰 → 保留前缀数。旧 `beam_expansions`/`beam_pruned`
        // 保留历史语义（后者是混合单位，不可与前者相除当剪枝率）。
        let beam_profile_on = glide_profile_enabled();
        let mut beam_expansions = 0usize;
        let mut beam_states_peak = 0usize;
        let mut beam_pruned = 0usize;
        let mut beam_expand_attempts = 0usize;
        let mut beam_reach_filtered = 0usize;
        let mut beam_trie_filtered = 0usize;
        let mut beam_candidate_prefixes = 0usize;
        let mut beam_positions_lower_filtered = 0usize;
        let mut beam_positions_prior_filtered = 0usize;
        let mut beam_prefixes_dropped_geometry = 0usize;
        let mut beam_prefixes_dropped_prior = 0usize;
        let mut beam_prefixes_dropped_prune = 0usize;
        let mut beam_prefixes_dropped_ceiling = 0usize;
        let mut beam_prefixes_kept = 0usize;
        let trie = syllable_trie();
        let count = self.count;
        let last = count - 1;
        let near: Vec<u8> = (0..26u8)
            .filter(|&letter| self.align[usize::from(letter)].is_some())
            .collect();
        let near_mask: u32 = near.iter().fold(0u32, |mask, &l| mask | (1u32 << l));
        let mut states = [0u16; MAX_TRIE_STATES];
        let mut level: Vec<BeamPrefix> = Vec::new();
        let mut next: Vec<BeamPrefix> = Vec::new();
        let mut order: Vec<(f32, usize)> = Vec::new();
        // 几何扫描与精确先验复评共用的候选位置缓冲；只有存活候选才与回收的 `Prefix` 交换所有权。
        let mut scratch_costs: Vec<(usize, f32)> = Vec::with_capacity(count);
        // 单笔解码内无原子短语直映缓存：只在词前缀树存在时分配，解码结束立即释放。
        let mut decode_phrase_cache = DecodePhraseCache::new(bigram.is_some_and(|b| b.has_word_trie()));
        for &letter in &near {
            // 第一个字母在第一个采样点上。
            if self.reach[usize::from(letter)].first() != Some(&0) {
                continue;
            }
            let states_len = trie.extend(&[0], letter, &mut states);
            if states_len == 0 {
                continue;
            }
            let cost = self.align[usize::from(letter)].as_ref().expect("near")[0] + LETTER_COST;
            let mut prefix = Prefix::empty();
            prefix.letters[0] = letter;
            prefix.letters_len = 1;
            prefix.states = states;
            prefix.states_len = states_len as u8;
            prefix.costs.push((0, cost));
            let mut astar_cache = (u8::MAX, false, 0.0f32);
            prefix.prior = trie.extend_segmentation_prior_cached(
                &[letter],
                &mut prefix.seg_dp,
                bigram,
                &mut astar_cache,
            );
            prefix.astar_cursor = astar_cache.0;
            prefix.astar_complete = astar_cache.1;
            prefix.astar_bonus = astar_cache.2;
            level.push(Box::new(prefix));
        }
        let mut finals: Vec<GlideHypothesis> = Vec::new();
        let mut floors = vec![f32::INFINITY; count];
        let mut prune_scratch = PruneScratch::new(count);
        let mut recycled = Vec::new();
        // 严格可容许下界：无词前缀树时 `segmentation_prior >= 0`，单步下降不超过 `3.5`；
        // 有词前缀树时单步新增一个完整音节至多带来 ~3.0 词级 A* 奖励与 `0.85` 单元音释放，取宽松 `5.5` 下界确保 100% 数学无损。
        let max_step_prior_drop: f32 = if has_lexicon_bin { 5.5 } else { 3.5 };
        let max_depth = match mode {
            GlideDecodeMode::Final => MAX_GLIDE_LETTERS,
            GlideDecodeMode::Preview => 14,
        };
        for _ in 1..max_depth {
            // 硬时间预算守护：超时接近时自动切入紧缩束宽（`hurriedBeam`），超时且已有可行解时立刻收尾返回，保证抬手与拖动零卡顿。
            let elapsed = started.elapsed();
            if elapsed >= hard_budget && !finals.is_empty() {
                with_glide_profile_mut(|p| p.beam_hit_hard = true);
                break;
            }
            if elapsed >= hard_budget + std::time::Duration::from_millis(8) {
                with_glide_profile_mut(|p| p.beam_hit_hard = true);
                break;
            }
            if elapsed >= hurry_budget {
                with_glide_profile_mut(|p| p.beam_hit_hurry = true);
                beam = hurried_beam;
                tokens_per_sample = hurried_tokens;
            }
            floors.fill(f32::INFINITY);
            // 优先扩展综合代价更低的前缀，尽快收紧各采样点 `floors[j]` 以减少后续高价前缀的先验与写入开销；仅对 `(cost, index)` 排序，避免搬运约 300B 的 `Prefix`。
            order.clear();
            for (idx, prefix) in level.iter().enumerate() {
                let min_cost = prefix.costs.iter().map(|&(_, c)| c).fold(f32::INFINITY, f32::min);
                order.push((min_cost + prefix.prior, idx));
            }
            order.sort_unstable_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
            next.clear();
            if beam_profile_on {
                beam_states_peak = beam_states_peak.max(level.len());
            }
            for &(_, p_idx) in &order {
                let prefix = &level[p_idx];
                let p_letters = prefix.letters_slice();
                let p_len = p_letters.len();
                let p_states = prefix.states_slice();
                let from = usize::from(*p_letters.last().expect("prefixes are never empty"));
                let followers = trie.followers(p_states);
                let earliest = prefix.costs[0].0;
                let at_syllable_boundary = p_states.contains(&0);
                let prior_lb = if has_lexicon_bin {
                    prefix.prior - max_step_prior_drop
                } else {
                    (prefix.prior - max_step_prior_drop).max(0.0)
                };
                // 每个父前缀只算一次所有合法音节起点，后面每个存活后继字母复用同一份父节点缓存。
                let (parent_starts, parent_start_count) =
                    trie.collect_prior_starts(p_letters, &prefix.seg_dp);
                let parent_starts = &parent_starts[..parent_start_count];
                let mut parent_incomplete_bonus: Option<f32> = None;
                let mut allowed = followers & near_mask;
                while allowed != 0 {
                    let letter = allowed.trailing_zeros() as u8;
                    allowed &= allowed - 1;
                    if beam_profile_on {
                        beam_expansions += 1;
                        beam_expand_attempts += 1;
                    }
                    let is_repeat = usize::from(letter) == from;
                    let is_vowel = matches!(letter, 0 | 4 | 8 | 14 | 20);
                    let boundary_consonant_repeat =
                        is_repeat && !is_vowel && at_syllable_boundary;
                    // 只扩展音节允许接在后面、并且键位在前缀最早对齐点之后还会被经过的字母（边界同辅音连字允许复对齐到同一采样点）。
                    let last_reach = self.reach[usize::from(letter)].last();
                    if if boundary_consonant_repeat {
                        last_reach < Some(&earliest)
                    } else {
                        last_reach <= Some(&earliest)
                    } {
                        if beam_profile_on {
                            beam_reach_filtered += 1;
                        }
                        continue;
                    }
                    let lines = self
                        .line(from, usize::from(letter))
                        .expect("lines are filled for every pair of near letters");
                    let align = self.align[usize::from(letter)].as_deref().expect("near");
                    let reach_to = &self.reach[usize::from(letter)];
                    let start_idx = if boundary_consonant_repeat {
                        reach_to.partition_point(|&j| j < earliest)
                    } else {
                        reach_to.partition_point(|&j| j <= earliest)
                    };
                    // 先跑轻量几何扫描，以数学严格可容许下界 `prior_lb` 筛掉绝不可能进束的分支，仅对存活分支计算精确先验并借用回收对象。
                    let mut best = f32::INFINITY;
                    let mut taken = 0usize;
                    scratch_costs.clear();
                    if boundary_consonant_repeat {
                        let step = LETTER_COST + BOUNDARY_CONSONANT_REPEAT_COST;
                        for &j in &reach_to[start_idx..] {
                            while taken < prefix.costs.len() && prefix.costs[taken].0 < j {
                                let (i, cost) = prefix.costs[taken];
                                best = best.min(cost - lines[i]);
                                taken += 1;
                            }
                            let mut cost = if best.is_finite() {
                                best + lines[j - 1] + align[j] + step
                            } else {
                                f32::INFINITY
                            };
                            // 音节边界同辅音（如 `dian'nao`、`zhong'guo`）允许在同一点完成一次滑过，不再重复收取 `align[j]` 与 `LETTER_COST`。
                            if taken < prefix.costs.len() && prefix.costs[taken].0 == j {
                                cost = cost
                                    .min(prefix.costs[taken].1 + BOUNDARY_CONSONANT_REPEAT_COST);
                            }
                            if !cost.is_finite() {
                                continue;
                            }
                            if cost + prior_lb <= floors[j] + beam {
                                scratch_costs.push((j, cost));
                            } else if beam_profile_on {
                                beam_pruned += 1;
                                beam_positions_lower_filtered += 1;
                            }
                        }
                    } else {
                        let step = if is_repeat {
                            LETTER_COST + REPEAT_COST
                        } else {
                            LETTER_COST
                        };
                        for &j in &reach_to[start_idx..] {
                            while taken < prefix.costs.len() && prefix.costs[taken].0 < j {
                                let (i, cost) = prefix.costs[taken];
                                best = best.min(cost - lines[i]);
                                taken += 1;
                            }
                            let cost = if best.is_finite() {
                                best + lines[j - 1] + align[j] + step
                            } else {
                                f32::INFINITY
                            };
                            if !cost.is_finite() {
                                continue;
                            }
                            if cost + prior_lb <= floors[j] + beam {
                                scratch_costs.push((j, cost));
                            } else if beam_profile_on {
                                beam_pruned += 1;
                                beam_positions_lower_filtered += 1;
                            }
                        }
                    }
                    if scratch_costs.is_empty() {
                        if beam_profile_on {
                            // `followers` 保证该字母至少有一条有效 Trie 延伸；几何为空后无需再调用 `trie.extend`。
                            beam_candidate_prefixes += 1;
                            beam_pruned += 1;
                            beam_prefixes_dropped_geometry += 1;
                        }
                        continue;
                    }
                    let mut astar_cache = (
                        prefix.astar_cursor,
                        prefix.astar_complete,
                        prefix.astar_bonus,
                    );
                    let (dp_next, exact_prior) = trie.extend_segmentation_prior_from_parent(
                        &prefix.seg_dp,
                        p_len,
                        parent_starts,
                        letter,
                        bigram,
                        &mut decode_phrase_cache,
                        &mut parent_incomplete_bonus,
                        &mut astar_cache,
                    );
                    scratch_costs.retain(|&(j, cost)| {
                        let ranked_cost = cost + exact_prior;
                        if ranked_cost <= floors[j] + beam {
                            true
                        } else {
                            if beam_profile_on {
                                beam_positions_prior_filtered += 1;
                            }
                            false
                        }
                    });
                    if scratch_costs.is_empty() {
                        if beam_profile_on {
                            beam_candidate_prefixes += 1;
                            beam_prefixes_dropped_prior += 1;
                        }
                        continue;
                    }
                    // 精确先验命中后才做 Trie 延伸；`allowed = followers & near_mask` 保证至少存在一条有效延伸。
                    let states_len = trie.extend(p_states, letter, &mut states);
                    debug_assert!(states_len > 0);
                    if states_len == 0 {
                        if beam_profile_on {
                            beam_trie_filtered += 1;
                        }
                        continue;
                    }
                    if beam_profile_on {
                        beam_candidate_prefixes += 1;
                    }
                    for &(j, cost) in &scratch_costs {
                        let ranked_cost = cost + exact_prior;
                        if ranked_cost < floors[j] {
                            floors[j] = ranked_cost;
                        }
                    }
                    let mut candidate = recycled
                        .pop()
                        .unwrap_or_else(|| Box::new(Prefix::empty()));
                    candidate.letters[..p_len].copy_from_slice(p_letters);
                    candidate.letters[p_len] = letter;
                    candidate.letters_len = (p_len + 1) as u8;
                    candidate.seg_dp[..=p_len].copy_from_slice(&prefix.seg_dp[..=p_len]);
                    candidate.seg_dp[p_len + 1] = dp_next;
                    candidate.prior = exact_prior;
                    candidate.astar_cursor = astar_cache.0;
                    candidate.astar_complete = astar_cache.1;
                    candidate.astar_bonus = astar_cache.2;
                    std::mem::swap(&mut candidate.costs, &mut scratch_costs);
                    candidate.states = states;
                    candidate.states_len = states_len as u8;
                    next.push(candidate);
                }
            }
            recycled.append(&mut level);
            let before_prune = next.len();
            prune_with_floors(
                &mut next,
                &mut prune_scratch,
                &mut recycled,
                &floors,
                tokens_per_sample,
                beam,
            );
            if beam_profile_on {
                let dropped = before_prune.saturating_sub(next.len());
                beam_pruned += dropped;
                beam_prefixes_dropped_prune += dropped;
            }
            finals.extend(next.iter().filter_map(|prefix| {
                let &(at, cost) = prefix.costs.last()?;
                (at == last && prefix.states_slice().contains(&0)).then(|| {
                    let letters_slice = prefix.letters_slice();
                    let tail_penalty = trie.structural_tail_penalty(letters_slice);
                    GlideHypothesis {
                        letters: letters_slice
                            .iter()
                            .map(|&l| char::from(b'a' + l))
                            .collect(),
                        cost: cost + tail_penalty,
                    }
                })
            }));
            // 给尚未走完的多音节长词保留 `LONGER_WORD_MARGIN` 几何余量，防止短词在词典重排前提前把长词剪死。
            let preview_early_prune =
                mode == GlideDecodeMode::Preview && finals.len() >= 4 && finals.len() < limit;
            if finals.len() >= limit || preview_early_prune {
                let ceiling = if finals.len() >= limit {
                    finals.select_nth_unstable_by(limit - 1, |a, b| a.cost.total_cmp(&b.cost));
                    finals.truncate(limit);
                    finals
                        .iter()
                        .map(|hypothesis| hypothesis.cost)
                        .fold(f32::NEG_INFINITY, f32::max)
                        + LONGER_WORD_MARGIN
                } else {
                    finals
                        .iter()
                        .map(|hypothesis| hypothesis.cost)
                        .fold(f32::INFINITY, f32::min)
                        + LONGER_WORD_MARGIN
                        + 3.0
                };
                for prefix in &mut next {
                    prefix.costs.retain(|&(_, cost)| cost < ceiling);
                }
                let mut write = 0usize;
                for read in 0..next.len() {
                    if next[read].costs.is_empty() {
                        continue;
                    }
                    if write != read {
                        next.swap(write, read);
                    }
                    write += 1;
                }
                if beam_profile_on {
                    beam_prefixes_dropped_ceiling += next.len().saturating_sub(write);
                }
                recycled.extend(next.drain(write..));
            }
            if next.is_empty() {
                break;
            }
            if beam_profile_on {
                beam_prefixes_kept += next.len();
            }
            std::mem::swap(&mut level, &mut next);
        }
        finals.sort_by(|a, b| {
            a.cost
                .total_cmp(&b.cost)
                .then_with(|| a.letters.cmp(&b.letters))
        });
        finals.truncate(limit);
        if beam_profile_on {
            with_glide_profile_mut(|p| {
                p.beam_expansions += beam_expansions;
                p.beam_states_peak = p.beam_states_peak.max(beam_states_peak);
                p.beam_pruned += beam_pruned;
                p.beam_expand_attempts += beam_expand_attempts;
                p.beam_reach_filtered += beam_reach_filtered;
                p.beam_trie_filtered += beam_trie_filtered;
                p.beam_candidate_prefixes += beam_candidate_prefixes;
                p.beam_positions_lower_filtered += beam_positions_lower_filtered;
                p.beam_positions_prior_filtered += beam_positions_prior_filtered;
                p.beam_prefixes_dropped_geometry += beam_prefixes_dropped_geometry;
                p.beam_prefixes_dropped_prior += beam_prefixes_dropped_prior;
                p.beam_prefixes_dropped_prune += beam_prefixes_dropped_prune;
                p.beam_prefixes_dropped_ceiling += beam_prefixes_dropped_ceiling;
                p.beam_prefixes_kept += beam_prefixes_kept;
            });
        }
        finals
    }
}

/// 在每个采样点上只保留 `tokens_per_sample` 个综合几何与音节先验最便宜、且与最便宜者相差不超过 `beam` 的前缀；哪里都没保留的前缀丢掉。
#[allow(clippy::vec_box)]
fn prune_with_floors(
    prefixes: &mut Vec<BeamPrefix>,
    scratch: &mut PruneScratch,
    recycled: &mut Vec<BeamPrefix>,
    floors: &[f32],
    tokens_per_sample: usize,
    beam: f32,
) {
    debug_assert!(scratch.at.len() <= MAX_SAMPLES);
    debug_assert!(prefixes.len() <= usize::from(u16::MAX));
    for tokens in &mut scratch.at {
        tokens.clear();
    }
    for (p, prefix) in prefixes.iter().enumerate() {
        let prior = prefix.prior;
        debug_assert!(prefix.costs.len() <= MAX_SAMPLES);
        for (entry, &(j, cost)) in prefix.costs.iter().enumerate() {
            let ranked_cost = cost + prior;
            // 当层所有进入 `next` 的 `(j, cost)` 都在精确先验后更新过 `floors[j]`，
            // 因此该采样点处全局最小 floor 就是 `floors[j]`；超过 `floors[j] + beam` 的令牌不可能被保留，直接跳过写入。
            if ranked_cost > floors[j] + beam {
                continue;
            }
            scratch.at[j].push(PruneToken {
                cost: ranked_cost,
                prefix: p as u16,
                entry: entry as u8,
            });
        }
    }
    scratch.keep.clear();
    scratch.keep.resize(prefixes.len(), 0u128);
    for tokens in &mut scratch.at {
        if tokens.len() > tokens_per_sample {
            tokens.select_nth_unstable_by(tokens_per_sample - 1, |a, b| {
                a.cost.total_cmp(&b.cost)
            });
            tokens.truncate(tokens_per_sample);
        }
        let floor = tokens
            .iter()
            .map(|token| token.cost)
            .fold(f32::INFINITY, f32::min);
        for &token in tokens.iter() {
            if token.cost <= floor + beam {
                scratch.keep[usize::from(token.prefix)] |= 1u128 << usize::from(token.entry);
            }
        }
    }
    let mut write = 0usize;
    for read in 0..prefixes.len() {
        let mask = scratch.keep[read];
        if mask == 0 {
            continue;
        }
        let mut idx = 0usize;
        prefixes[read].costs.retain(|_| {
            let keep = (mask & (1u128 << idx)) != 0;
            idx += 1;
            keep
        });
        if prefixes[read].costs.is_empty() {
            continue;
        }
        if write != read {
            prefixes.swap(write, read);
        }
        write += 1;
    }
    recycled.extend(prefixes.drain(write..));
}

/// 兼容既有剪枝单测的五参数入口：按当前前缀集合算出每个采样点的最小综合代价作为 `floors`，再走热路径的预滤剪枝。
#[cfg(test)]
#[allow(clippy::vec_box)]
fn prune(
    prefixes: &mut Vec<BeamPrefix>,
    scratch: &mut PruneScratch,
    recycled: &mut Vec<BeamPrefix>,
    tokens_per_sample: usize,
    beam: f32,
) {
    let mut floors = vec![f32::INFINITY; scratch.at.len()];
    for prefix in prefixes.iter() {
        for &(j, cost) in &prefix.costs {
            let ranked_cost = cost + prefix.prior;
            floors[j] = floors[j].min(ranked_cost);
        }
    }
    prune_with_floors(
        prefixes,
        scratch,
        recycled,
        &floors,
        tokens_per_sample,
        beam,
    );
}

/// 把 `letters` 切成完整音节的各种切法，至多 `limit` 种。
struct SyllableSplits<'a> {
    syllables: Vec<&'a str>,
    ranges: Vec<SplitRange>,
}

struct SplitRange {
    range: std::ops::Range<usize>,
    key: String,
}

impl<'a> SyllableSplits<'a> {
    fn new(letters: &'a str, limit: usize) -> Self {
        Self {
            syllables: Vec::with_capacity(letters.len().saturating_mul(limit)),
            ranges: Vec::with_capacity(limit),
        }
    }

    fn iter(&self) -> impl Iterator<Item = &[&'a str]> {
        self.ranges
            .iter()
            .map(|range| &self.syllables[range.range.clone()])
    }
}

fn syllable_splits(letters: &str, limit: usize) -> SyllableSplits<'_> {
    fn walk<'a>(
        rest: &'a str,
        split: &mut Vec<&'a str>,
        found: &mut SyllableSplits<'a>,
        limit: usize,
    ) {
        if found.ranges.len() >= limit {
            return;
        }
        if rest.is_empty() {
            let start = found.syllables.len();
            found.syllables.extend_from_slice(split);
            found.ranges.push(SplitRange {
                range: start..found.syllables.len(),
                key: split.join("'"),
            });
            return;
        }
        for end in (1..=rest.len().min(MAX_SYLLABLE_LENGTH)).rev() {
            let piece = &rest[..end];
            if is_intact(piece) {
                // 统一将 `lue`/`nue` 等 ü 别名转为词库规范键（`lve`/`nve`），确保查词、重排与跨笔词网格命中词典条。
                split.push(canonical_lattice_syllable(piece));
                walk(&rest[end..], split, found, limit);
                split.pop();
            }
        }
    }
    let mut found = SyllableSplits::new(letters, limit);
    let mut split = Vec::with_capacity(letters.len());
    walk(letters, &mut split, &mut found, limit);
    found
}

/// 将无分隔符全拼串切分为至多 `limit` 种 `'` 分隔的合法音节串，供跨笔回溯网格与多笔校准使用。
pub(crate) fn quanpin_syllable_keys(letters: &str, limit: usize) -> Vec<String> {
    syllable_splits(letters, limit)
        .ranges
        .into_iter()
        .map(|range| range.key)
        .collect()
}

/// 按笔画与串的吻合程度和词典给出的常用程度重排解码出的串。
///
/// `weights` 对一组词典键（以 `'` 连接的音节）回答它认得的每个键下最好那一行的权重。
/// - 整个串命中整词时按最高整词权重 + 多音节词奖励计分；
/// - 未命中整词但能由已知词/高频单音节组合覆盖（2–6 音节短语，如 `chi'fan+le`、`wo+qu`、`bu+zhi'dao`）时，通过组合 DP 按平均词段对数权重 + 词内跨度奖励 − 词界切分惩罚计分，确保整词仍严格优于拆词，同时常见组合短语远胜零散生僻音节；
/// - 含词典未知音节的串退回按最罕见音节计分再减 [`UNKNOWN_WORD_COST`]。
#[cfg(test)]
pub fn rank_by_dictionary(
    hypotheses: Vec<GlideHypothesis>,
    weights: impl FnOnce(&[String]) -> HashMap<String, i64>,
) -> Vec<GlideHypothesis> {
    rank_by_dictionary_with_prefix(hypotheses, None, weights)
}

/// 滑行读音假设的来源类型：决定词典重排如何权衡静态词频与几何/外部先验。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum GlideRankSource {
    /// 内置纯几何解码器（`GlideMatcher`）或未附真实分数的外部列表：需要完整词典词频与多音节加分。
    #[default]
    Geometric,
    /// 外部已融合词频先验并附真实分数的解码器（如 GlideBeam）：
    /// 单笔静态词频与音节加分大幅收敛，避免二次放大把空间领先的读音翻盘；
    /// 跨笔整词桥接、未知词淘汰、个人词频与语境信号仍保持全权重。
    ExternalScored,
}

/// 全拼滑行词典重排的附加选项（连滑前文音节、模糊音开关、个人滑行词频加分回调、假设来源与自适应语言权重）。
/// 统计切分中共线高速过键非首音节数的回调类型。
pub type CollinearFastPassOnsetsFn<'a> = &'a dyn Fn(&[&str]) -> usize;

pub struct GlideRankOptions<'a> {
    pub prefix_syllables: Option<&'a str>,
    pub fuzzy: crate::types::FuzzyPinyinOptions,
    pub word_bonus: Option<&'a dyn Fn(&str) -> f32>,
    pub source: GlideRankSource,
    /// 自适应语言模型倍率（冷启动 1.0，成熟期 `[0.82, 1.20]`；<= 0 时按 1.0 兜底）。
    pub lm_scale: f32,
    /// 单条读音至多展开的音节切分数量（`0` 表示默认 `8`；实时预览可用 `4` 降低 SQLite 查键数）。
    pub max_splits: usize,
    /// 可选回调：统计某切分中高速直线掠过的共线非首音节数，用于撤销对应数量的 `WORD_SYLLABLE_BONUS`。
    pub collinear_fast_pass_onsets: Option<CollinearFastPassOnsetsFn<'a>>,
}

impl Default for GlideRankOptions<'_> {
    fn default() -> Self {
        Self {
            prefix_syllables: None,
            fuzzy: crate::types::FuzzyPinyinOptions::default(),
            word_bonus: None,
            source: GlideRankSource::Geometric,
            lm_scale: 1.0,
            max_splits: 0,
            collinear_fast_pass_onsets: None,
        }
    }
}

/// 同 [`rank_by_dictionary`]，并在连续滑行（已有未上屏组字前缀 `prefix_syllables`，如 `"wo"` 或 `"jin'tian"`）时
/// 同步查询拼接整词键 `"{prefix}'{key}"`（如 `"wo'men"`）：若与前文凑成高频整词，则赋予连词加分，避免续滑被孤立高频单字反超。
#[allow(dead_code)]
pub fn rank_by_dictionary_with_prefix(
    hypotheses: Vec<GlideHypothesis>,
    prefix_syllables: Option<&str>,
    weights: impl FnOnce(&[String]) -> HashMap<String, i64>,
) -> Vec<GlideHypothesis> {
    let options = GlideRankOptions {
        prefix_syllables,
        ..Default::default()
    };
    rank_by_dictionary_with_options(hypotheses, &options, weights)
}

/// 全功能全拼滑行词典重排：
/// 在跨笔连词桥接与多词组合 DP 的基础上，按需融合模糊音等价键查频与个人滑行词频偏置（`min(ln(count + 1) * 0.4, 1.2)`）。
pub fn rank_by_dictionary_with_options(
    hypotheses: Vec<GlideHypothesis>,
    options: &GlideRankOptions<'_>,
    weights: impl FnOnce(&[String]) -> HashMap<String, i64>,
) -> Vec<GlideHypothesis> {
    const SPLITS: usize = 8;
    const MAX_COMP_SYLLABLES: usize = 6;
    const MAX_FUZZY_VARIANTS_PER_KEY: usize = 6;
    let max_splits = if options.max_splits > 0 {
        options.max_splits
    } else {
        SPLITS
    };
    let prefix_syllables = options.prefix_syllables.filter(|p| !p.is_empty());
    let fuzzy = options.fuzzy;
    let has_fuzzy = fuzzy.rules != 0;
    let splits: Vec<SyllableSplits<'_>> = hypotheses
        .iter()
        .map(|hypothesis| syllable_splits(&hypothesis.letters, max_splits))
        .collect();
    let key_capacity = splits
        .iter()
        .map(|hypothesis| {
            hypothesis
                .iter()
                .map(|split| split.len() + 1)
                .sum::<usize>()
        })
        .sum();
    let mut unique: HashSet<&str> = HashSet::with_capacity(key_capacity);
    let mut keys = Vec::with_capacity(key_capacity);
    let mut fuzzy_map: HashMap<String, Vec<(String, u8)>> = HashMap::new();
    for hypothesis in &splits {
        for range in &hypothesis.ranges {
            if unique.insert(range.key.as_str()) {
                keys.push(range.key.clone());
                if has_fuzzy {
                    let variants =
                        fuzzy::fuzzy_key_variants(&range.key, fuzzy, MAX_FUZZY_VARIANTS_PER_KEY);
                    if !variants.is_empty() {
                        for (v_key, _) in &variants {
                            keys.push(v_key.clone());
                        }
                        fuzzy_map.insert(range.key.clone(), variants);
                    }
                }
            }
            let slice = &hypothesis.syllables[range.range.clone()];
            for &syllable in slice {
                if unique.insert(syllable) {
                    keys.push(syllable.to_owned());
                    if has_fuzzy {
                        let variants = fuzzy::fuzzy_key_variants(syllable, fuzzy, 3);
                        if !variants.is_empty() {
                            for (v_key, _) in &variants {
                                keys.push(v_key.clone());
                            }
                            fuzzy_map.insert(syllable.to_owned(), variants);
                        }
                    }
                }
            }
        }
    }
    // 连续滑行时顺带把 `prefix'key` 放进同一批查询，零额外往返即可识别「我 + 们 → 我们」这类跨笔整词。
    if let Some(prefix) = prefix_syllables {
        let mut combined_buf = String::new();
        for hypothesis in &splits {
            for range in &hypothesis.ranges {
                combined_buf.clear();
                combined_buf.push_str(prefix);
                combined_buf.push('\'');
                combined_buf.push_str(&range.key);
                if !unique.contains(combined_buf.as_str()) {
                    keys.push(combined_buf.clone());
                    if has_fuzzy && !fuzzy_map.contains_key(combined_buf.as_str()) {
                        let variants = fuzzy::fuzzy_key_variants(
                            &combined_buf,
                            fuzzy,
                            MAX_FUZZY_VARIANTS_PER_KEY,
                        );
                        if !variants.is_empty() {
                            for (v_key, _) in &variants {
                                keys.push(v_key.clone());
                            }
                            fuzzy_map.insert(combined_buf.clone(), variants);
                        }
                    }
                }
            }
        }
    }
    // 对 3..=6 音节的切分额外收集 2–3 音节子词键进同一批 SQL 查询，支持 `chi'fan+le`、`bu+zhi'dao` 等多词组合 DP。
    // 直接追加后再排序去重，避免 `HashSet<String>` 带来的双倍堆分配。
    let mut sub_key_buf = String::new();
    for hypothesis in &splits {
        for range in &hypothesis.ranges {
            let slice = &hypothesis.syllables[range.range.clone()];
            if (3..=MAX_COMP_SYLLABLES).contains(&slice.len()) {
                for start in 0..slice.len() {
                    for span in 2..=3 {
                        let end = start + span;
                        if end > slice.len() || (start == 0 && end == slice.len()) {
                            continue;
                        }
                        sub_key_buf.clear();
                        for (idx, &syl) in slice[start..end].iter().enumerate() {
                            if idx > 0 {
                                sub_key_buf.push('\'');
                            }
                            sub_key_buf.push_str(syl);
                        }
                        if !unique.contains(sub_key_buf.as_str()) {
                            keys.push(sub_key_buf.clone());
                        }
                    }
                }
            }
        }
    }
    keys.sort_unstable();
    keys.dedup();
    let known = weights(&keys);
    let lookup_ln_weight = |key: &str| -> Option<f32> {
        let mut best = known.get(key).map(|&w| (w.max(0) as f32).ln_1p());
        if let Some(variants) = fuzzy_map.get(key) {
            for (v_key, edits) in variants {
                if let Some(&w) = known.get(v_key.as_str()) {
                    let penalized = (w.max(0) as f32).ln_1p()
                        - fuzzy::FUZZY_SYLLABLE_WEIGHT_PENALTY * f32::from(*edits);
                    best = Some(best.map_or(penalized, |cur| cur.max(penalized)));
                }
            }
        }
        best
    };
    let external_scored = options.source == GlideRankSource::ExternalScored;
    // 外部带分读音（GlideBeam）已内置静态词频先验：单笔静态词频权重收敛至 0.18，
    // 但 `syllable_bonus` 沿用 `WORD_SYLLABLE_BONUS`（1.5）以保持词典内单字（百万级）与多字词（十万级）的对数量级对齐，
    // 避免单字 `jian`/`mian` 借量级差反超双字 `jidan`/`mifan`；跨笔拼接词是外部引擎不可见的增量信号，维持全权重 `DICTIONARY_WEIGHT`。
    const EXTERNAL_DICTIONARY_WEIGHT: f32 = 0.18;
    const EXTERNAL_UNKNOWN_COST_PENALTY: f32 = 2.5;
    let lm_scale = if options.lm_scale > 0.0 && options.lm_scale.is_finite() {
        options.lm_scale.clamp(0.82, 1.20)
    } else {
        1.0
    };
    let dict_weight = (if external_scored {
        EXTERNAL_DICTIONARY_WEIGHT
    } else {
        DICTIONARY_WEIGHT
    }) * lm_scale;
    let syllable_bonus = WORD_SYLLABLE_BONUS;
    // 查词键已交给回调，沿用这块分词缓冲处理所有候选的临时键。
    let mut sub_buf = sub_key_buf;
    // 记录原始纯几何最佳代价，仅用于保护“贴近轨迹的低频 2 音节实词”免被高频近邻词反压。
    let min_geom = hypotheses
        .iter()
        .map(|h| h.cost)
        .fold(f32::INFINITY, f32::min);
    let scored: Vec<(f32, f32)> = hypotheses
        .iter()
        .zip(splits.iter())
        .map(|(hypothesis, splits)| {
            let is_geom_leader = min_geom.is_finite() && hypothesis.cost <= min_geom + 0.15;
            let mut best_word: Option<f32> = None;
            let mut best_cross_bonus = 0.0f32;
            let mut best_compositional: Option<f32> = None;
            let mut two_syl_floor_cap = false;
            let mut best_personal_bonus = 0.0f32;
            for (range, split) in splits.ranges.iter().zip(splits.iter()) {
                let k = split.len();
                if let Some(bonus_fn) = options.word_bonus {
                    best_personal_bonus = best_personal_bonus.max(bonus_fn(&range.key));
                }
                if let Some(prefix) = prefix_syllables {
                    sub_buf.clear();
                    sub_buf.push_str(prefix);
                    sub_buf.push('\'');
                    sub_buf.push_str(&range.key);
                    if let Some(bonus_fn) = options.word_bonus {
                        best_personal_bonus = best_personal_bonus.max(bonus_fn(sub_buf.as_str()));
                    }
                    if let Some(combined_ln) = lookup_ln_weight(sub_buf.as_str()) {
                        // 跨笔拼成词典整词时给予桥接加成，帮助续滑消歧（例如 `wo` 后续滑 `men` 胜过 `ren`）。
                        if external_scored {
                            let cross_gain =
                                (DICTIONARY_WEIGHT - EXTERNAL_DICTIONARY_WEIGHT) * combined_ln
                                    + DICTIONARY_WEIGHT * WORD_SYLLABLE_BONUS * (k as f32);
                            best_cross_bonus = best_cross_bonus.max(cross_gain);
                            let combined_score = combined_ln + syllable_bonus * (k as f32);
                            best_word =
                                Some(best_word.map_or(combined_score, |b| b.max(combined_score)));
                        } else {
                            let combined_score = combined_ln + WORD_SYLLABLE_BONUS * (k as f32);
                            best_word =
                                Some(best_word.map_or(combined_score, |b| b.max(combined_score)));
                        }
                    }
                }
                if let Some(ln_w) = lookup_ln_weight(&range.key) {
                    let skipped = if k >= 2 {
                        options
                            .collinear_fast_pass_onsets
                            .map_or(0, |f| f(split))
                            .min(k - 1)
                    } else {
                        0
                    };
                    let score = ln_w + syllable_bonus * (k - 1 - skipped) as f32
                        - 0.50 * skipped as f32;
                    best_word = Some(best_word.map_or(score, |b| b.max(score)));
                    // 1 音节词直接结束；2 音节词仅在纯几何冠军梯队且自身词频偏低（`ln_w < 10.5`）时允许走组合 DP 保底并封顶 `12.0`，
                    // 防止高频双字词被低权假竞争词反超；3 音节以上低权整词仍照常评估组合 DP。
                    if k < 2 || (k == 2 && !(is_geom_leader && ln_w < 10.5)) {
                        continue;
                    }
                    if k == 2 {
                        two_syl_floor_cap = true;
                    }
                }
                if (2..=MAX_COMP_SYLLABLES).contains(&k) {
                    // dp[pos][segments] = 覆盖 split[0..pos] 用恰好 segments 个已知词段时的最大 (最小段对数权重, 对数权重和)。
                    // 组合短语偏向按最弱词段约束（防止高频单字 `de`/`yi` 拉高 `ha'si+de`、`za+si'ma` 等假拆词反超真整词）。
                    let mut dp = [[(f32::NEG_INFINITY, f32::NEG_INFINITY); MAX_COMP_SYLLABLES + 1];
                        MAX_COMP_SYLLABLES + 1];
                    dp[0][0] = (f32::INFINITY, 0.0);
                    for start in 0..k {
                        for segs in 0..=start {
                            let (base_min, base_sum) = dp[start][segs];
                            if !base_sum.is_finite() {
                                continue;
                            }
                            for span in 1..=3.min(k - start) {
                                if start == 0 && span == k {
                                    continue;
                                }
                                let ln_opt = if span == 1 {
                                    lookup_ln_weight(split[start])
                                } else {
                                    sub_buf.clear();
                                    for (idx, &syl) in split[start..start + span].iter().enumerate() {
                                        if idx > 0 {
                                            sub_buf.push('\'');
                                        }
                                        sub_buf.push_str(syl);
                                    }
                                    known.get(sub_buf.as_str()).map(|&w| (w.max(0) as f32).ln_1p())
                                };
                                let Some(ln_w) = ln_opt else { continue };
                                let next_min = base_min.min(ln_w);
                                let next_sum = base_sum + ln_w;
                                let next_metric =
                                    next_min * 0.65 + (next_sum / (segs + 1) as f32) * 0.35;
                                let (cur_min, cur_sum) = dp[start + span][segs + 1];
                                let cur_metric = if cur_sum.is_finite() {
                                    cur_min * 0.65 + (cur_sum / (segs + 1) as f32) * 0.35
                                } else {
                                    f32::NEG_INFINITY
                                };
                                if next_metric > cur_metric {
                                    dp[start + span][segs + 1] = (next_min, next_sum);
                                }
                            }
                        }
                    }
                    for segs in 2..=k {
                        let (min_w, sum) = dp[k][segs];
                        if sum.is_finite() {
                            let blended = min_w * 0.65 + (sum / segs as f32) * 0.35;
                            let raw_score = blended
                                + syllable_bonus * 0.5 * (k - segs) as f32
                                - COMPOSITIONAL_SPLIT_PENALTY * (segs - 1) as f32;
                            let score = if two_syl_floor_cap && k == 2 {
                                raw_score.min(12.0)
                            } else {
                                raw_score
                            };
                            best_compositional =
                                Some(best_compositional.map_or(score, |b| b.max(score)));
                        }
                    }
                }
            }
            let best_lang = match (best_word, best_compositional) {
                (Some(w), Some(c)) => Some(w.max(c)),
                (Some(w), None) => Some(w),
                (None, Some(c)) => Some(c),
                (None, None) => None,
            };
            let (lang_discount, extra_penalty) = if let Some(score) = best_lang {
                (dict_weight * score, 0.0)
            } else {
                let fallback_ln = splits
                    .iter()
                    .map(|split| {
                        split
                            .iter()
                            .map(|syllable| lookup_ln_weight(syllable).unwrap_or(0.0))
                            .fold(f32::INFINITY, f32::min)
                    })
                    .fold(0.0, f32::max);
                if external_scored {
                    (dict_weight * fallback_ln, EXTERNAL_UNKNOWN_COST_PENALTY)
                } else {
                    (DICTIONARY_WEIGHT * (fallback_ln - UNKNOWN_WORD_COST), 0.0)
                }
            };
            (lang_discount + best_cross_bonus - extra_penalty, best_personal_bonus)
        })
        .collect();
    let mut ranked: Vec<GlideHypothesis> = hypotheses
        .into_iter()
        .zip(scored)
        .map(|(hypothesis, (lang_discount, personal_bonus))| GlideHypothesis {
            cost: hypothesis.cost - lang_discount - personal_bonus,
            ..hypothesis
        })
        .collect();
    ranked.sort_by(|a, b| {
        a.cost
            .total_cmp(&b.cost)
            .then_with(|| a.letters.cmp(&b.letters))
    });
    ranked
}

#[cfg(test)]
pub(crate) mod tests;
