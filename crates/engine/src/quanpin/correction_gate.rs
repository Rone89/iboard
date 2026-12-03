//! 26 键全拼触点纠错双头轻量神经网络（排序头 `Ranker` + 触发门控头 `Trigger`）。
//!
//! 架构设计：
//! - 排序头（`16 -> 8 -> 4 -> 1`，隐藏层 `tanh`）：对同一组触点纠错候选打连续质量分，
//!   联合评估词格/词频增益、编辑比例、字面是否命中精确词典词、字面破碎度、候选词凝聚度、
//!   亚像素触点亲和度与个人历史接受次数，用来在多条纠错候选中择优并计算冠亚军分差（`margin`）。
//! - 触发门控头（`19 -> 8 -> 4 -> 1`，隐藏层 `tanh`）：读取榜首候选的 16 维特征以及
//!   `top1_ranker_score`、`runner_up_margin`、`candidate_pool_density` 三维池级上下文，
//!   输出连续门控 logit 并映射为三级决策：
//!   - [`CorrectionDecision::PromoteToFirst`]：高置信误触，提至首位并标记 `confident_correction`；
//!   - [`CorrectionDecision::OfferSecondary`]：保留字面首选，在次选位提供纠错候选；
//!   - [`CorrectionDecision::Suppress`]：键心明确点击或信号不足，抑制噪声纠错候选。
//!
//! 全链路纯 Rust 栈上数组运算、零堆分配、零外部推理框架依赖，单次评估耗时在亚微秒级。

use std::sync::OnceLock;

use serde::{Deserialize, Serialize};

/// 排序头输入特征维度。
pub const RANKER_INPUT_DIM: usize = 16;
/// 触发门控头输入特征维度（16 维候选特征 + 3 维候选池上下文）。
pub const TRIGGER_INPUT_DIM: usize = 19;
/// 第一隐藏层宽度。
pub const HIDDEN1_DIM: usize = 8;
/// 第二隐藏层宽度。
pub const HIDDEN2_DIM: usize = 4;

/// 触发门控头判定「提至首位」的基础 logit 阈值。
pub const PROMOTE_LOGIT_THRESHOLD: f64 = 1.20;
/// 当字面输入已命中精确词典词时，提至首位所需的更高 logit 阈值（防止轻微偏移误覆盖合法词）。
pub const EXACT_LITERAL_PROMOTE_LOGIT_THRESHOLD: f64 = 2.20;
/// 字面命中精确词典词时，提至首位所需的最低触点亲和度（约对应空间罚分 ≤ 8.5）。
pub const EXACT_LITERAL_MIN_TOUCH_AFFINITY: f64 = 0.72;
/// 触发门控头判定「次选位提供」的下限 logit 阈值，低于此值直接抑制。
pub const SECONDARY_LOGIT_THRESHOLD: f64 = -0.35;
/// 触点纠错仅存在单一候选时的默认冠亚军分差（与标定分布一致）。
const SINGLE_CANDIDATE_DEFAULT_MARGIN: f64 = 1.5;

/// 三级纠错门控决策。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CorrectionDecision {
    /// 高置信触点纠错：坐上第 0 位并标记 `confident_correction = true`。
    PromoteToFirst,
    /// 中等置信：保留字面首选，将纠错候选放在次选区。
    OfferSecondary,
    /// 低置信或键心明确点击：抑制该纠错候选，不注入噪声。
    Suppress,
}

/// 单个全拼纠错候选的 16 维归一化特征。
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct CorrectionCandidateFeatures {
    /// `(cand_score - literal_score) / 6.0`，钳位到 `[-4.0, 4.0]`。
    pub score_delta: f64,
    /// `(cand_score - literal_score) / (6.0 * edits)`，钳位到 `[-4.0, 4.0]`。
    pub score_delta_per_edit: f64,
    /// `edits / syllables`，范围 `[0.0, 1.0]`。
    pub edit_ratio: f64,
    /// `syllables / 6.0`，范围 `[0.0, 1.5]`。
    pub length_norm: f64,
    /// 字面输入是否命中完整精确词典词（`0.0` 或 `1.0`）。
    pub has_literal_exact_phrase: f64,
    /// 字面最优切分中单字占比，范围 `[0.0, 1.0]`。
    pub literal_fragmentation: f64,
    /// 纠错候选的词凝聚度 `1 - (words - 1) / max(syllables - 1, 1)`，范围 `[0.0, 1.0]`。
    pub candidate_cohesion: f64,
    /// 候选相对字面的凝聚度增益 `candidate_cohesion - literal_cohesion`，范围 `[-1.0, 1.0]`。
    pub cohesion_gain: f64,
    /// 本次查询是否携带全量触点坐标（`0.0` 或 `1.0`）。
    pub has_touch: f64,
    /// 改动音节是否全部落在 `TouchTuning::show_penalty` 以内（`0.0` 或 `1.0`）。
    pub touch_supported: f64,
    /// 触点空间亲和度 `(20.0 - max_changed_penalty) / 16.0`，钳位到 `[-0.5, 1.2]`。
    pub touch_affinity: f64,
    /// 个人历史接受纠错次数对数归一化 `ln(1 + accepted) / 3.0`，钳位到 `[0.0, 1.5]`。
    pub personal_accept: f64,
    /// 字面词频对数归一化 `ln(weight) / 15.0`，钳位到 `[0.0, 1.5]`。
    pub literal_weight_norm: f64,
    /// 纠错候选词频对数归一化 `ln(weight) / 15.0`，钳位到 `[0.0, 1.5]`。
    pub candidate_weight_norm: f64,
    /// 候选相对字面的对数词频优势 `(cand_ln - literal_ln) / 6.0`，钳位到 `[-3.0, 3.0]`。
    pub weight_advantage: f64,
    /// 是否属于 1–2 音节短词路径（`1.0` 短词，`0.0` 3+ 音节整句）。
    pub is_short_word: f64,
}

impl CorrectionCandidateFeatures {
    /// 从原始引擎信号构造并归一化 16 维候选特征。
    #[allow(clippy::too_many_arguments)]
    pub fn from_raw(
        cand_score: f64,
        literal_score: f64,
        edits: usize,
        syllables: usize,
        has_literal_exact_phrase: bool,
        literal_single_chars: usize,
        literal_word_count: usize,
        candidate_word_count: usize,
        has_touch: bool,
        touch_supported: bool,
        touch_penalty: f64,
        personal_accepted: i32,
        literal_log_weight: f64,
        candidate_log_weight: f64,
        is_short_word: bool,
    ) -> Self {
        let syl = syllables.max(1) as f64;
        let edits_f = edits.max(1) as f64;
        let raw_delta = cand_score - literal_score;
        let score_delta = (raw_delta / 6.0).clamp(-4.0, 4.0);
        let score_delta_per_edit = (raw_delta / (6.0 * edits_f)).clamp(-4.0, 4.0);
        let edit_ratio = (edits_f / syl).clamp(0.0, 1.0);
        let length_norm = (syl / 6.0).clamp(0.0, 1.5);
        let lit_exact = if has_literal_exact_phrase { 1.0 } else { 0.0 };
        let literal_fragmentation = if has_literal_exact_phrase {
            0.0
        } else {
            (literal_single_chars as f64 / syl).clamp(0.0, 1.0)
        };
        let literal_cohesion = if has_literal_exact_phrase || syllables <= 1 {
            1.0
        } else {
            (1.0 - (literal_word_count.saturating_sub(1) as f64) / ((syllables - 1) as f64))
                .clamp(0.0, 1.0)
        };
        let candidate_cohesion = if syllables <= 1 {
            1.0
        } else {
            (1.0 - (candidate_word_count.saturating_sub(1) as f64) / ((syllables - 1) as f64))
                .clamp(0.0, 1.0)
        };
        let cohesion_gain = (candidate_cohesion - literal_cohesion).clamp(-1.0, 1.0);
        let touch_affinity = if has_touch {
            ((20.0 - touch_penalty) / 16.0).clamp(-0.5, 1.2)
        } else {
            0.0
        };
        let personal_accept = ((1.0 + personal_accepted.max(0) as f64).ln() / 3.0).clamp(0.0, 1.5);
        let literal_weight_norm = (literal_log_weight.max(0.0) / 15.0).clamp(0.0, 1.5);
        let candidate_weight_norm = (candidate_log_weight.max(0.0) / 15.0).clamp(0.0, 1.5);
        let weight_advantage =
            ((candidate_log_weight - literal_log_weight) / 6.0).clamp(-3.0, 3.0);

        Self {
            score_delta,
            score_delta_per_edit,
            edit_ratio,
            length_norm,
            has_literal_exact_phrase: lit_exact,
            literal_fragmentation,
            candidate_cohesion,
            cohesion_gain,
            has_touch: if has_touch { 1.0 } else { 0.0 },
            touch_supported: if touch_supported { 1.0 } else { 0.0 },
            touch_affinity,
            personal_accept,
            literal_weight_norm,
            candidate_weight_norm,
            weight_advantage,
            is_short_word: if is_short_word { 1.0 } else { 0.0 },
        }
    }

    /// 转为定长 16 维数组供排序头直接前向传播。
    #[inline]
    pub fn to_array(&self) -> [f64; RANKER_INPUT_DIM] {
        [
            self.score_delta,
            self.score_delta_per_edit,
            self.edit_ratio,
            self.length_norm,
            self.has_literal_exact_phrase,
            self.literal_fragmentation,
            self.candidate_cohesion,
            self.cohesion_gain,
            self.has_touch,
            self.touch_supported,
            self.touch_affinity,
            self.personal_accept,
            self.literal_weight_norm,
            self.candidate_weight_norm,
            self.weight_advantage,
            self.is_short_word,
        ]
    }
}

/// 一次候选池评估结果。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CorrectionEvaluation {
    /// 排序头选出的最佳候选下标。
    pub winner_index: usize,
    /// 榜首候选的排序头得分。
    pub ranker_score: f64,
    /// 榜首与次优候选的排序分差（单候选时为默认常数）。
    pub runner_up_margin: f64,
    /// 触发门控头输出的原始 logit。
    pub trigger_logit: f64,
    /// 结合安全护栏后的最终门控决策。
    pub decision: CorrectionDecision,
}

/// 三层全连接前馈网络（`IN -> H1 -> H2 -> 1`，隐藏层使用 `tanh`）。
#[derive(Debug, Clone, PartialEq)]
pub struct CompactMlp<const IN: usize, const H1: usize, const H2: usize> {
    pub w1: [[f64; IN]; H1],
    pub b1: [f64; H1],
    pub w2: [[f64; H1]; H2],
    pub b2: [f64; H2],
    pub w3: [f64; H2],
    pub b3: f64,
}

impl<const IN: usize, const H1: usize, const H2: usize> CompactMlp<IN, H1, H2> {
    /// 零堆分配前向推理，输出单个标量分数。
    #[inline]
    pub fn forward(&self, input: &[f64; IN]) -> f64 {
        let mut h1 = [0.0f64; H1];
        for (o, out) in h1.iter_mut().enumerate() {
            let mut sum = self.b1[o];
            let row = &self.w1[o];
            for i in 0..IN {
                sum += row[i] * input[i];
            }
            *out = sum.tanh();
        }
        let mut h2 = [0.0f64; H2];
        for (o, out) in h2.iter_mut().enumerate() {
            let mut sum = self.b2[o];
            let row = &self.w2[o];
            for i in 0..H1 {
                sum += row[i] * h1[i];
            }
            *out = sum.tanh();
        }
        let mut out = self.b3;
        for i in 0..H2 {
            out += self.w3[i] * h2[i];
        }
        out
    }
}

/// 用于 JSON 反序列化或外部权重热加载的动态层结构。
#[allow(dead_code)]
#[derive(Debug, Clone, Serialize, Deserialize)]
struct MlpJson {
    w1: Vec<Vec<f64>>,
    b1: Vec<f64>,
    w2: Vec<Vec<f64>>,
    b2: Vec<f64>,
    w3: Vec<f64>,
    b3: f64,
}

#[allow(dead_code)]
#[derive(Debug, Clone, Serialize, Deserialize)]
struct CorrectionNetJson {
    ranker: MlpJson,
    trigger: MlpJson,
}

#[allow(dead_code)]
fn parse_mlp<const IN: usize, const H1: usize, const H2: usize>(
    raw: &MlpJson,
) -> Option<CompactMlp<IN, H1, H2>> {
    if raw.w1.len() != H1 || raw.b1.len() != H1 || raw.w2.len() != H2 || raw.b2.len() != H2 || raw.w3.len() != H2 {
        return None;
    }
    let mut w1 = [[0.0; IN]; H1];
    for (o, row) in raw.w1.iter().enumerate() {
        if row.len() != IN {
            return None;
        }
        w1[o].copy_from_slice(row);
    }
    let mut b1 = [0.0; H1];
    b1.copy_from_slice(&raw.b1);

    let mut w2 = [[0.0; H1]; H2];
    for (o, row) in raw.w2.iter().enumerate() {
        if row.len() != H1 {
            return None;
        }
        w2[o].copy_from_slice(row);
    }
    let mut b2 = [0.0; H2];
    b2.copy_from_slice(&raw.b2);

    let mut w3 = [0.0; H2];
    w3.copy_from_slice(&raw.w3);

    Some(CompactMlp {
        w1,
        b1,
        w2,
        b2,
        w3,
        b3: raw.b3,
    })
}

/// 全拼双头纠错网络（排序头 + 触发门控头）。
#[derive(Debug, Clone, PartialEq)]
pub struct CorrectionNet {
    pub ranker: CompactMlp<RANKER_INPUT_DIM, HIDDEN1_DIM, HIDDEN2_DIM>,
    pub trigger: CompactMlp<TRIGGER_INPUT_DIM, HIDDEN1_DIM, HIDDEN2_DIM>,
}

impl CorrectionNet {
    /// 返回进程内共享的默认全拼双头纠错网络（零运行时文件 IO）。
    pub fn default_quanpin() -> &'static Self {
        static DEFAULT: OnceLock<CorrectionNet> = OnceLock::new();
        DEFAULT.get_or_init(Self::embedded_quanpin)
    }

    /// 从 JSON 字符串解析双头纠错权重（便于离线评测或模型替换）。
    #[allow(dead_code)]
    pub fn from_json_str(json: &str) -> Option<Self> {
        let parsed: CorrectionNetJson = serde_json::from_str(json).ok()?;
        let ranker = parse_mlp(&parsed.ranker)?;
        let trigger = parse_mlp(&parsed.trigger)?;
        Some(Self { ranker, trigger })
    }

    /// 导出为 JSON 字符串（供调试与校验）。
    #[allow(dead_code)]
    pub fn to_json_string(&self) -> Option<String> {
        let payload = CorrectionNetJson {
            ranker: MlpJson {
                w1: self.ranker.w1.iter().map(|r| r.to_vec()).collect(),
                b1: self.ranker.b1.to_vec(),
                w2: self.ranker.w2.iter().map(|r| r.to_vec()).collect(),
                b2: self.ranker.b2.to_vec(),
                w3: self.ranker.w3.to_vec(),
                b3: self.ranker.b3,
            },
            trigger: MlpJson {
                w1: self.trigger.w1.iter().map(|r| r.to_vec()).collect(),
                b1: self.trigger.b1.to_vec(),
                w2: self.trigger.w2.iter().map(|r| r.to_vec()).collect(),
                b2: self.trigger.b2.to_vec(),
                w3: self.trigger.w3.to_vec(),
                b3: self.trigger.b3,
            },
        };
        serde_json::to_string(&payload).ok()
    }

    /// 对单条候选计算排序头得分。
    #[inline]
    pub fn score_candidate(&self, features: &CorrectionCandidateFeatures) -> f64 {
        let input = features.to_array();
        self.ranker.forward(&input)
    }

    /// 对整组纠错候选执行「排序头择优 -> 触发门控头裁决 -> 安全护栏校验」。
    pub fn evaluate(
        &self,
        candidates: &[CorrectionCandidateFeatures],
    ) -> Option<CorrectionEvaluation> {
        if candidates.is_empty() {
            return None;
        }
        let mut best_index = 0usize;
        let mut best_score = f64::NEG_INFINITY;
        let mut second_score = f64::NEG_INFINITY;
        for (index, features) in candidates.iter().enumerate() {
            let score = self.score_candidate(features);
            if score > best_score {
                second_score = best_score;
                best_score = score;
                best_index = index;
            } else if score > second_score {
                second_score = score;
            }
        }

        let margin = if candidates.len() >= 2 && second_score.is_finite() {
            (best_score - second_score).clamp(0.0, 4.0)
        } else {
            SINGLE_CANDIDATE_DEFAULT_MARGIN
        };
        let density = (candidates.len() as f64 / 6.0).clamp(0.0, 2.0);
        let winner = &candidates[best_index];
        let base = winner.to_array();
        let mut trigger_input = [0.0f64; TRIGGER_INPUT_DIM];
        trigger_input[..RANKER_INPUT_DIM].copy_from_slice(&base);
        trigger_input[16] = best_score;
        trigger_input[17] = margin;
        trigger_input[18] = density;

        let trigger_logit = self.trigger.forward(&trigger_input);
        let decision = classify_decision(winner, trigger_logit);

        Some(CorrectionEvaluation {
            winner_index: best_index,
            ranker_score: best_score,
            runner_up_margin: margin,
            trigger_logit,
            decision,
        })
    }

    /// 内置洁净室标定的全拼双头权重。
    fn embedded_quanpin() -> Self {
        Self {
            ranker: CompactMlp {
                w1: [
                    [
                        -0.18819850, -0.16139979, 0.18675430, 0.01016046, -0.05273754, 0.07164401,
                        0.01455921, 0.06302758, -0.07241580, -0.06612063, 0.07894719, 0.05159254,
                        0.08818765, -0.00319957, -0.20940541, 0.17180809,
                    ],
                    [
                        0.42133514, 0.24077888, -0.42369059, 0.04573027, 0.01225474, 0.33278289,
                        0.27634579, 0.24247213, -0.19844777, 0.45271662, 0.15996579, 0.19943857,
                        -0.08018203, 0.03193986, 0.21115822, -0.05941485,
                    ],
                    [
                        -0.58733245, -0.30999054, 0.34380180, -0.37700223, 0.76007700, -0.61433548,
                        -0.54671795, -0.23077625, -0.35571048, -0.24796926, -0.46058209,
                        -0.26629040, 0.13465605, -0.20121082, -0.20630029, 0.13968641,
                    ],
                    [
                        -0.29024993, -0.16479553, 0.25812433, -0.14498542, 0.40217124, -0.11645669,
                        -0.22776370, -0.42926713, 0.29035985, 0.12746712, 0.22576318, -0.13719571,
                        0.03575984, -0.09274332, -0.08728808, 0.21179933,
                    ],
                    [
                        0.44639763, 0.30610234, -0.33132561, 0.24025789, -0.37538753, -0.09082514,
                        -0.03353917, 0.74922244, -0.25091891, -0.26890369, 0.14368571, 0.20988731,
                        0.08082507, -0.00996933, 0.27125667, -0.15051239,
                    ],
                    [
                        0.45540730, 0.26930590, -0.62272951, 0.05428803, -0.70076868, -0.44607831,
                        -0.29789211, 1.01984385, -0.00578001, 0.22141351, 0.77652819, 0.20422399,
                        -0.19495482, 0.15161025, 0.19528294, -0.09920315,
                    ],
                    [
                        0.21783839, 0.05463808, -0.24603561, -0.01509341, -1.38079224, 0.34470584,
                        0.29796078, -0.11689459, 0.29308136, 0.32965146, 0.91654280, 0.07143014,
                        -0.00811307, 0.04526821, 0.06799515, 0.00093329,
                    ],
                    [
                        0.29206598, 0.08298848, -0.09542582, 0.06326534, -0.75304747, -0.14550023,
                        -0.24659865, 0.47880860, 0.41523412, 0.24717457, 1.42802739, 0.08610108,
                        -0.01741669, -0.01927113, 0.10838265, -0.09985134,
                    ],
                ],
                b1: [
                    -0.97472218,
                    0.63317001,
                    -1.56348910,
                    -0.65944435,
                    -0.45366213,
                    -1.21298689,
                    0.69680893,
                    -0.82791340,
                ],
                w2: [
                    [
                        0.16996775, -0.71528312, 0.29115607, 0.46371065, -0.67358955, -0.17021452,
                        -0.94199594, -0.49745985,
                    ],
                    [
                        -0.02275318, 0.59215691, -0.29372495, 0.08973260, 0.62772588, 0.87197144,
                        0.56638212, 0.74543764,
                    ],
                    [
                        -0.10712004, 0.35165116, -0.11409624, 0.43745523, -0.93487132, -1.64528651,
                        -0.30927074, -1.03892887,
                    ],
                    [
                        0.13706848, -0.58988707, 0.95062189, 0.32458068, -0.20660583, -0.25339974,
                        -0.75949506, -0.16639825,
                    ],
                ],
                b2: [-0.06584502, 0.05697058, 0.15079247, -0.39616752],
                w3: [-0.89725562, 1.34750700, -0.69359099, -1.11594060],
                b3: -0.02807693,
            },
            trigger: CompactMlp {
                w1: [
                    [
                        0.53702400, 0.32251331, -0.47409809, 0.16192099, 1.45691812, 0.34384526,
                        0.34209031, 0.60569599, -1.78230933, 0.41648412, 2.12439428, 0.47784744,
                        -0.01268925, 0.03714595, 0.30280855, 0.46008088, -0.42674874, 0.19153319,
                        -0.10431913,
                    ],
                    [
                        -0.52003243, -0.18580955, 0.76577430, 1.20811018, 1.39788798, 0.43639401,
                        0.55022722, -1.14926379, -0.35587681, -0.67124839, -0.32335154,
                        -0.24521529, 0.37050136, 0.25199752, -0.46383834, 0.38463357, -0.24789945,
                        -0.41193791, 0.68979277,
                    ],
                    [
                        -0.09229429, 0.03000929, -0.07825285, -0.30668285, 0.01353147, -0.18684834,
                        -0.24696467, 0.10167022, 0.03520894, -0.16320166, -0.26752426, -0.06195114,
                        -0.06268702, -0.04076329, -0.01259849, -0.15682175, -0.33647151,
                        -0.05127110, -0.03841194,
                    ],
                    [
                        0.02344774, 0.28308142, -0.19616421, 0.27129245, -0.84762552, 0.51703593,
                        0.33487588, -0.27069302, 0.63530422, -0.09278905, 0.43658671, -0.04170553,
                        -0.15337026, -0.38575435, 0.10027429, 0.03107352, -0.07429203, -7.09849714,
                        -0.02509509,
                    ],
                    [
                        -0.24075251, 0.09771797, 0.15876603, -0.07673301, 0.73118172, -0.37353765,
                        -0.29003513, 0.19685128, 0.31786860, -0.35594650, -1.19490833, -0.11074614,
                        -0.00602210, -0.04568896, 0.13954961, 0.03674315, -0.82220949, -0.30409758,
                        0.03397046,
                    ],
                    [
                        -0.15426367, -0.62932994, 0.51558567, 0.00341485, -1.53847145, -0.32112056,
                        -0.29482389, -0.75940565, -0.73069066, 0.13909994, 1.53202095, -0.52376270,
                        0.08443807, 0.14408719, -0.47429731, 0.41425513, 1.13178841, -0.03067229,
                        0.02703923,
                    ],
                    [
                        0.53369587, 0.09908363, -0.57877170, -0.10031446, -1.55740687, 0.16374075,
                        0.37095343, 0.34321796, 0.69913353, 1.09459649, -1.05873474, 0.57771948,
                        0.13550482, -0.20444673, 0.16464290, -0.71133346, 0.64853991, 0.51495435,
                        -0.29372655,
                    ],
                    [
                        0.32122446, -0.17027643, -0.46859911, -0.13001060, -2.15171555,
                        -0.87165351, -1.01955109, 1.03315131, -0.36300316, 0.73347814, 1.98532154,
                        0.21007724, 0.25839870, -0.48539867, 0.04445842, -0.20995768, 0.68089689,
                        0.18519493, 0.05261894,
                    ],
                ],
                b1: [
                    0.24299005,
                    1.58237115,
                    -1.46521708,
                    0.40217105,
                    -0.66196867,
                    0.07291090,
                    0.57607170,
                    -1.20675561,
                ],
                w2: [
                    [
                        -0.36780808, 0.88616621, -1.24128379, 3.69705608, -0.18291409, -0.79527425,
                        -0.04434023, -1.52865514,
                    ],
                    [
                        0.63823729, 1.48677417, -0.58395139, 2.93365812, -0.48148268, 0.02721227,
                        -0.20331939, -2.35825724,
                    ],
                    [
                        0.03396569, -0.47670276, 0.29507166, -0.13721182, 1.06385896, -0.30989804,
                        -0.54940692, -0.42274520,
                    ],
                    [
                        -1.63344315, 0.67679148, 0.33939514, -0.10691415, 0.37255243, -0.49692240,
                        -0.75843062, -1.69270484,
                    ],
                ],
                b2: [1.19036081, 0.82936123, -0.46581961, 0.10775348],
                w3: [-1.15170084, -0.80669926, -1.25698353, -1.49644136],
                b3: -0.19155185,
            },
        }
    }
}

/// 结合硬安全护栏把触发门控 logit 映射为三级纠错决策。
fn classify_decision(
    winner: &CorrectionCandidateFeatures,
    trigger_logit: f64,
) -> CorrectionDecision {
    // 携带触点但改动音节不受触点支持且触点亲和度偏低（键心明确点击）：直接抑制噪声。
    if winner.has_touch > 0.5 && winner.touch_supported < 0.5 && winner.touch_affinity < 0.25 {
        return CorrectionDecision::Suppress;
    }

    // 提至首位硬护栏：仅在携带触点且触点支持时允许坐首位，避免无触点桌面端或非触点路径误翻首选。
    if winner.has_touch > 0.5 && winner.touch_supported > 0.5 {
        if winner.has_literal_exact_phrase > 0.5 {
            if trigger_logit >= EXACT_LITERAL_PROMOTE_LOGIT_THRESHOLD
                && winner.touch_affinity >= EXACT_LITERAL_MIN_TOUCH_AFFINITY
            {
                return CorrectionDecision::PromoteToFirst;
            }
        } else if trigger_logit >= PROMOTE_LOGIT_THRESHOLD {
            return CorrectionDecision::PromoteToFirst;
        }
    }

    if trigger_logit >= SECONDARY_LOGIT_THRESHOLD {
        CorrectionDecision::OfferSecondary
    } else {
        CorrectionDecision::Suppress
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clean_centered_tap_is_suppressed() {
        let net = CorrectionNet::default_quanpin();
        // 键心明确按中 `ni'gao`：触点罚分约 19.5（亲和度极低），不应注入纠错。
        let f = CorrectionCandidateFeatures::from_raw(
            8.0,   // cand_score
            10.5,  // literal_score
            1,     // edits
            2,     // syllables
            false, // has_literal_exact_phrase
            2,     // literal_single_chars
            2,     // literal_word_count
            1,     // candidate_word_count
            true,  // has_touch
            false, // touch_supported
            19.5,  // touch_penalty
            0,     // personal_accepted
            8.3,   // literal_log_weight
            9.4,   // candidate_log_weight
            true,  // is_short_word
        );
        let eval = net.evaluate(&[f]).unwrap();
        assert_eq!(eval.decision, CorrectionDecision::Suppress, "{eval:?}");
        assert!(eval.trigger_logit < -1.0, "{eval:?}");
    }

    #[test]
    fn strong_edge_typo_on_fragmented_literal_promotes_to_first() {
        let net = CorrectionNet::default_quanpin();
        // 类似 `nigao` 落点明显偏向 `h`：字面只能拆成单字「你」「高」，候选「你好」凝聚度高且触点罚分低。
        let f = CorrectionCandidateFeatures::from_raw(
            14.5,  // cand_score
            8.2,   // literal_score
            1,     // edits
            2,     // syllables
            false, // has_literal_exact_phrase
            2,     // literal_single_chars
            2,     // literal_word_count
            1,     // candidate_word_count
            true,  // has_touch
            true,  // touch_supported
            5.2,   // touch_penalty
            0,     // personal_accepted
            8.2,   // literal_log_weight
            9.4,   // candidate_log_weight
            true,  // is_short_word
        );
        let eval = net.evaluate(&[f]).unwrap();
        assert_eq!(eval.decision, CorrectionDecision::PromoteToFirst, "{eval:?}");
        assert!(eval.trigger_logit > PROMOTE_LOGIT_THRESHOLD, "{eval:?}");
    }

    #[test]
    fn mild_edge_lean_never_overrides_exact_dictionary_phrase() {
        let net = CorrectionNet::default_quanpin();
        // 字面本身已经是高频精确词典词，触点只是轻度偏向邻键：不得覆盖首位。
        let f = CorrectionCandidateFeatures::from_raw(
            9.8,  // cand_score
            9.5,  // literal_score
            1,    // edits
            2,    // syllables
            true, // has_literal_exact_phrase
            0,    // literal_single_chars
            1,    // literal_word_count
            1,    // candidate_word_count
            true, // has_touch
            true, // touch_supported
            10.2, // touch_penalty
            0,    // personal_accepted
            9.5,  // literal_log_weight
            9.8,  // candidate_log_weight
            true, // is_short_word
        );
        let eval = net.evaluate(&[f]).unwrap();
        assert_ne!(eval.decision, CorrectionDecision::PromoteToFirst, "{eval:?}");
    }

    #[test]
    fn ranker_prefers_cohesive_touch_supported_candidate_and_tracks_margin() {
        let net = CorrectionNet::default_quanpin();
        let noisy = CorrectionCandidateFeatures::from_raw(
            11.0, 10.5, 2, 4, false, 3, 3, 3, true, true, 11.5, 0, 7.0, 7.5, false,
        );
        let cohesive = CorrectionCandidateFeatures::from_raw(
            19.5, 10.5, 1, 4, false, 3, 3, 1, true, true, 4.5, 2, 7.0, 10.5, false,
        );
        let eval = net.evaluate(&[noisy, cohesive]).unwrap();
        assert_eq!(eval.winner_index, 1, "{eval:?}");
        assert!(eval.runner_up_margin > 0.5, "{eval:?}");
        assert_eq!(eval.decision, CorrectionDecision::PromoteToFirst, "{eval:?}");
    }

    #[test]
    fn close_ambiguous_race_withholds_promotion() {
        let net = CorrectionNet::default_quanpin();
        // 两条得分极其接近的候选形成竞争：冠亚军分差几乎为 0，应放弃强提首位。
        let first = CorrectionCandidateFeatures::from_raw(
            12.2, 10.0, 1, 3, false, 2, 2, 1, true, true, 7.8, 0, 7.5, 8.8, false,
        );
        let second = CorrectionCandidateFeatures::from_raw(
            12.15, 10.0, 1, 3, false, 2, 2, 1, true, true, 7.9, 0, 7.5, 8.75, false,
        );
        let eval = net.evaluate(&[first, second]).unwrap();
        assert!(eval.runner_up_margin < 0.1, "{eval:?}");
        assert_ne!(eval.decision, CorrectionDecision::PromoteToFirst, "{eval:?}");
    }

    #[test]
    fn non_touch_candidates_never_promote_to_first() {
        let net = CorrectionNet::default_quanpin();
        let f = CorrectionCandidateFeatures::from_raw(
            24.0, 10.0, 1, 4, false, 4, 4, 1, false, false, 20.0, 3, 6.0, 11.0, false,
        );
        let eval = net.evaluate(&[f]).unwrap();
        assert_ne!(eval.decision, CorrectionDecision::PromoteToFirst, "{eval:?}");
    }

    #[test]
    fn json_round_trip_preserves_embedded_weights_and_outputs() {
        let net = CorrectionNet::default_quanpin();
        let json = net.to_json_string().expect("序列化默认权重");
        let reloaded = CorrectionNet::from_json_str(&json).expect("反序列化默认权重");
        assert_eq!(net, &reloaded);

        let probe = CorrectionCandidateFeatures::from_raw(
            15.0, 9.0, 1, 3, false, 2, 2, 1, true, true, 5.0, 1, 7.5, 10.0, false,
        );
        assert_eq!(net.evaluate(&[probe]), reloaded.evaluate(&[probe]));
    }
}
