mod lexicon_equivalence;
mod preview_equivalence;

use std::collections::HashMap;

use super::*;

const KEY_WIDTH: f32 = 100.0;
const KEY_HEIGHT: f32 = 150.0;

#[test]
fn an_english_word_uses_the_shared_geometry_and_collapses_repeated_letters() {
    for word in ["hello", "meeting", "women", "world"] {
        let matcher = GlideMatcher::new(&keyboard(), &stroke(word, 0.1, &[])).unwrap();
        let score = matcher.score(word).unwrap();
        assert!(score.is_finite(), "{word}");
        assert!(matcher.score("zqxzqx").is_none_or(|wrong| score < wrong));
    }
    let points = stroke("helo", 0.0, &[]);
    let matcher = GlideMatcher::new(&keyboard(), &points).unwrap();
    assert_eq!(matcher.score("hello"), matcher.score("helo"));
    assert!(matcher.score("hello-world").is_none());
}

#[test]
fn sparse_alignment_matches_dense_costs() {
    // 独立遍历全部前驱，验证滚动缓冲不会把隔层可达的旧值带入新字母。
    fn dense(matcher: &GlideMatcher, word: &str) -> Option<f32> {
        let decoder = &matcher.decoder;
        let mut keys: Vec<_> = word.bytes().map(|b| usize::from(b - b'a')).collect();
        keys.dedup();
        if !decoder.reach[keys[0]].contains(&0) {
            return None;
        }
        let mut costs = vec![f32::INFINITY; decoder.count];
        costs[0] = decoder.align[keys[0]].as_ref()?[0] + LETTER_COST;
        for pair in keys.windows(2) {
            let line = decoder.line(pair[0], pair[1])?;
            let align = decoder.align[pair[1]].as_ref()?;
            let mut next = vec![f32::INFINITY; decoder.count];
            for &at in &decoder.reach[pair[1]] {
                if at > 0 {
                    let best = (0..at).map(|i| costs[i] - line[i]).fold(f32::INFINITY, f32::min);
                    next[at] = best + line[at - 1] + align[at] + LETTER_COST;
                }
            }
            costs = next;
        }
        let score = *costs.last()?;
        score.is_finite().then_some(score)
    }

    let words = ["nihao", "nihaoo", "niho", "nhihao", "nonghao", "shangdian", "shaodeng",
                 "shanghang", "xiangjiao", "zhaoshang", "zhuanzhang", "hello", "hehe", "helol"];
    for trace in words {
        for noise in [0.0, 0.25] {
            let matcher = GlideMatcher::new(&keyboard(), &stroke(trace, noise, &[])).unwrap();
            for word in words {
                assert_eq!(matcher.score(word), dense(&matcher, word), "{trace} → {word}");
            }
        }
    }
}

/// 各移动宿主画的 26 键布局：第二行缩进半个键，第三行越过 Shift 缩进一个半键。
pub(crate) fn keyboard() -> GlideKeyboard {
    let rows: [(&[u8], f32); 3] = [(b"qwertyuiop", 0.0), (b"asdfghjkl", 0.5), (b"zxcvbnm", 1.5)];
    let mut centers = [(0.0, 0.0); 26];
    for (row, (keys, indent)) in rows.iter().enumerate() {
        for (column, &key) in keys.iter().enumerate() {
            centers[usize::from(key - b'a')] = (
                (column as f32 + indent + 0.5) * KEY_WIDTH,
                (row as f32 + 0.5) * KEY_HEIGHT,
            );
        }
    }
    GlideKeyboard {
        centers,
        key_width: KEY_WIDTH,
        key_height: KEY_HEIGHT,
        semicolon: None,
        landscape: false,
        posture: GlidePosture::Portrait,
    }
}

fn center(keyboard: &GlideKeyboard, letter: u8) -> (f32, f32) {
    keyboard.centers[usize::from(letter - b'a')]
}

/// `-amplitude..amplitude` 之间的确定性抖动，让带噪声的笔画每次运行都相同。
struct Jitter(u32);

impl Jitter {
    fn next(&mut self, amplitude: f32) -> f32 {
        self.0 = self.0.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        ((self.0 >> 8) as f32 / (1u32 << 24) as f32 * 2.0 - 1.0) * amplitude
    }
}

/// 经过 `word` 各键中心的笔画，每十像素、8 毫秒一个点，每点偏移至多 `noise` 个键；`dwell_on` 里的字母上停留 200 毫秒。
pub(crate) fn stroke(word: &str, noise: f32, dwell_on: &[usize]) -> Vec<GlidePoint> {
    let keyboard = keyboard();
    let mut jitter = Jitter(word.len() as u32 * 7919 + 17);
    let mut points = Vec::new();
    let mut time = 0;
    let letters = word.as_bytes();
    let mut push = |x: f32, y: f32, time: u32, jitter: &mut Jitter| {
        points.push(GlidePoint {
            x: x + jitter.next(noise) * KEY_WIDTH,
            y: y + jitter.next(noise) * KEY_HEIGHT,
            time_ms: Some(time),
        });
    };
    for (index, pair) in letters.windows(2).enumerate() {
        let (ax, ay) = center(&keyboard, pair[0]);
        let (bx, by) = center(&keyboard, pair[1]);
        if dwell_on.contains(&index) {
            for _ in 0..25 {
                push(ax, ay, time, &mut jitter);
                time += 8;
            }
        }
        let steps = (((bx - ax).powi(2) + (by - ay).powi(2)).sqrt() / 10.0)
            .ceil()
            .max(1.0) as usize;
        for step in 0..steps {
            let t = step as f32 / steps as f32;
            push(ax + (bx - ax) * t, ay + (by - ay) * t, time, &mut jitter);
            time += 8;
        }
    }
    let (x, y) = center(&keyboard, *letters.last().expect("non-empty word"));
    if dwell_on.contains(&(letters.len() - 1)) {
        for _ in 0..25 {
            push(x, y, time, &mut jitter);
            time += 8;
        }
    }
    push(x, y, time, &mut jitter);
    points
}

fn decoded(points: &[GlidePoint]) -> Vec<String> {
    decode_glide(&keyboard(), points, 16)
        .into_iter()
        .map(|hypothesis| hypothesis.letters)
        .collect()
}

#[test]
fn clean_strokes_decode_to_the_letters_they_trace() {
    for word in [
        "nihao", "shi", "women", "xian", "xiang", "wo", "de", "shenme", "pinyin", "shurufa",
        "huanying", "qing", "jintian", "mei",
    ] {
        let result = decoded(&stroke(word, 0.0, &[]));
        assert_eq!(
            result.first().map(String::as_str),
            Some(word),
            "{word}: {result:?}"
        );
    }
}

#[test]
fn a_key_on_the_line_between_two_others_is_left_to_the_dictionary() {
    // `h` 几乎在 `z` 到 `o` 的连线上，`y` 在 `e` 到 `i` 的连线上，`d` 在 `i` 到 `a` 的连线上，所以每一对的笔画几乎相同；两个都要返回，留给词典来选。
    for (word, twin) in [
        ("zhong", "zong"),
        ("zhongguo", "zongguo"),
        ("keyi", "kei"),
        ("zhidao", "zhiao"),
    ] {
        let result = decoded(&stroke(word, 0.0, &[]));
        assert!(result.contains(&word.to_owned()), "{word}: {result:?}");
        assert!(result.contains(&twin.to_owned()), "{word}: {result:?}");
    }
}

/// `letters` 能否切成完整音节。
fn splits_into_syllables(letters: &str) -> bool {
    letters.is_empty()
        || (1..=letters.len().min(6)).any(|end| {
            crate::pinyin::syllables::is_intact(&letters[..end])
                && splits_into_syllables(&letters[end..])
        })
}

#[test]
fn noisy_strokes_still_decode() {
    for word in ["nihao", "women", "xiang", "shenme", "huanying", "jintian"] {
        let result = decoded(&stroke(word, 0.3, &[]));
        assert_eq!(
            result.first().map(String::as_str),
            Some(word),
            "{word}: {result:?}"
        );
    }
}

#[test]
fn a_corner_the_stroke_turns_on_is_a_letter() {
    // `shi` 在 `h` 上拐弯；从 `s` 到 `i` 的直线会读成 `si`。
    let result = decoded(&stroke("shi", 0.0, &[]));
    assert_eq!(result[0], "shi");
    let straight = decoded(&stroke("si", 0.0, &[]));
    assert_eq!(straight[0], "si");
    assert!(!straight.iter().take(1).any(|letters| letters == "shi"));
}

#[test]
fn a_key_passed_over_is_not_typed_but_a_dwell_on_it_is() {
    // `u` 在 `s` 到 `i` 的直线上。
    let passed = decoded(&stroke("sui", 0.0, &[]));
    assert_eq!(passed[0], "si", "{passed:?}");
    assert!(passed.contains(&"sui".to_owned()), "{passed:?}");
    let rested = decoded(&stroke("sui", 0.0, &[1]));
    assert_eq!(rested[0], "sui", "{rested:?}");
}

#[test]
fn every_hypothesis_is_complete_quanpin() {
    let hypotheses = decode_glide(&keyboard(), &stroke("zhongguo", 0.2, &[]), 8);
    assert!(!hypotheses.is_empty());
    for hypothesis in &hypotheses {
        let letters = &hypothesis.letters;
        assert!(splits_into_syllables(letters), "{letters}");
    }
    assert!(hypotheses
        .windows(2)
        .all(|pair| pair[0].cost <= pair[1].cost));
}

#[test]
fn coordinates_are_measured_in_keys() {
    let mut scaled = keyboard();
    scaled.key_width *= 3.0;
    scaled.key_height *= 0.5;
    for center in &mut scaled.centers {
        center.0 *= 3.0;
        center.1 *= 0.5;
    }
    let points: Vec<GlidePoint> = stroke("women", 0.1, &[])
        .into_iter()
        .map(|p| GlidePoint {
            x: p.x * 3.0,
            y: p.y * 0.5,
            ..p
        })
        .collect();
    let original = decode_glide(&keyboard(), &stroke("women", 0.1, &[]), 4);
    let rescaled = decode_glide(&scaled, &points, 4);
    let letters =
        |list: &[GlideHypothesis]| list.iter().map(|h| h.letters.clone()).collect::<Vec<_>>();
    assert_eq!(letters(&original), letters(&rescaled));
}

#[test]
fn unusable_input_decodes_to_nothing() {
    let points = stroke("nihao", 0.0, &[]);
    assert!(decode_glide(&keyboard(), &points[..1], 8).is_empty());
    assert!(decode_glide(&keyboard(), &points, 0).is_empty());
    let mut broken = keyboard();
    broken.key_width = 0.0;
    assert!(decode_glide(&broken, &points, 8).is_empty());
    let mut nan = points.clone();
    nan[3].x = f32::NAN;
    assert!(decode_glide(&keyboard(), &nan, 8).is_empty());
}

#[test]
fn a_very_long_stroke_is_bounded() {
    let word = "zhonghuarenmingongheguowansui";
    let points = stroke(word, 0.0, &[]);
    let started = std::time::Instant::now();
    let hypotheses = decode_glide(&keyboard(), &points, 8);
    let elapsed = started.elapsed();
    assert!(!hypotheses.is_empty());
    eprintln!(
        "{} letters, {} points: {elapsed:?}, best {:?}",
        word.len(),
        points.len(),
        hypotheses[0]
    );
}

/// 出货词典里的权重量级：单字几百万，常用词几十万。
fn shipped_weights(keys: &[String]) -> HashMap<String, i64> {
    let table: &[(&str, i64)] = &[
        ("zhong", 7_680_869),
        ("zong", 1_273_655),
        ("kei", 192),
        ("ke", 3_000_000),
        ("yi", 20_000_000),
        ("ke'yi", 505_814),
        ("shi", 31_422_712),
        ("si", 1_979_349),
        ("sui", 1_211_358),
        ("ni'hao", 332_885),
        ("ni", 9_000_000),
        ("hao", 6_000_000),
        ("zhong'guo", 505_879),
        ("guo", 8_000_000),
        ("de", 40_000_000),
        ("e", 400_000),
        ("wo", 20_000_000),
        ("wu", 3_000_000),
        ("o", 300_000),
        ("you", 12_000_000),
        ("yi'ou", 1_200),
        ("ou", 400_000),
        ("zhi'dao", 480_000),
        ("zhi", 5_000_000),
        ("dao", 3_000_000),
        ("ao", 300_000),
    ];
    keys.iter()
        .filter_map(|key| {
            table
                .iter()
                .find(|(known, _)| known == key)
                .map(|&(_, weight)| (key.clone(), weight))
        })
        .collect()
}

fn ranked(points: &[GlidePoint]) -> Vec<String> {
    rank_by_dictionary(decode_glide(&keyboard(), points, 16), shipped_weights)
        .into_iter()
        .map(|hypothesis| hypothesis.letters)
        .collect()
}

#[test]
fn the_dictionary_settles_what_the_stroke_cannot() {
    for (word, dwell) in [
        ("zhong", &[][..]),
        ("zong", &[]),
        ("keyi", &[]),
        ("zhongguo", &[]),
        ("nihao", &[]),
        ("de", &[]),
        ("wo", &[]),
        ("you", &[]),
        ("zhidao", &[]),
        ("si", &[]),
        ("shi", &[]),
        ("sui", &[1]),
    ] {
        let result = ranked(&stroke(word, 0.15, dwell));
        assert_eq!(
            result.first().map(String::as_str),
            Some(word),
            "{word}: {result:?}"
        );
    }
}

#[test]
fn a_doubled_key_needs_more_than_a_touch() {
    for word in ["de", "ta", "le"] {
        let result = decoded(&stroke(word, 0.15, &[]));
        let doubled = format!("{word}{}", &word[word.len() - 1..]);
        let plain = result.iter().position(|letters| letters == word);
        let twice = result.iter().position(|letters| *letters == doubled);
        assert_eq!(plain, Some(0), "{word}: {result:?}");
        assert!(twice.is_none_or(|at| at > 0), "{word}: {result:?}");
    }
}

#[test]
fn ranking_scores_a_string_by_its_best_word_split() {
    let hypotheses = vec![
        GlideHypothesis {
            letters: "xian".into(),
            cost: 2.0,
        },
        GlideHypothesis {
            letters: "xiaan".into(),
            cost: 2.0,
        },
    ];
    let ranked = rank_by_dictionary(hypotheses, |keys| {
        assert!(
            keys.contains(&"xi'an".to_owned()) && keys.contains(&"xian".to_owned()),
            "{keys:?}"
        );
        assert!(keys.windows(2).all(|pair| pair[0] < pair[1]), "{keys:?}");
        HashMap::from([("xi'an".to_owned(), 100_000), ("xi".to_owned(), 1_000_000)])
    });
    assert_eq!(ranked[0].letters, "xian");
}

#[test]
fn ranking_a_decoded_stroke_keeps_dictionary_key_allocations_bounded() {
    let hypotheses = decode_glide(
        &keyboard(),
        &stroke("zhonghuarenmingongheguowansui", 0.0, &[]),
        16,
    );
    let (_, allocations) = crate::ime::personal_rerank::allocations::count(|| {
        rank_by_dictionary(hypotheses, |_| HashMap::new())
    });
    assert!(
        allocations <= 200,
        "glide ranking allocations: {allocations}"
    );
}

#[test]
fn ranking_reuses_materialized_split_keys_for_scoring() {
    let hypotheses = (0..16)
        .map(|index| GlideHypothesis {
            letters: "xian".into(),
            cost: index as f32,
        })
        .collect();
    let (_, allocations) = crate::ime::personal_rerank::allocations::count(|| {
        rank_by_dictionary(hypotheses, |_| HashMap::new())
    });
    assert!(
        allocations <= 110,
        "glide ranking repeated split-key allocations: {allocations}"
    );
}

#[test]
fn a_stroke_that_doubles_back_is_not_one_pass() {
    // 这几笔都在一条线上来回走；读成只走一遍就会是 `lao`、`keng`、`shou` 和 `gen`。
    for (word, single) in [
        ("laishuo", "lao"),
        ("keneng", "keng"),
        ("shihou", "shou"),
        ("geren", "gen"),
    ] {
        let result = decoded(&stroke(word, 0.0, &[]));
        let found = result.iter().position(|letters| letters == word);
        let one_pass = result.iter().position(|letters| letters == single);
        assert_eq!(found, Some(0), "{word}: {result:?}");
        assert!(one_pass.is_none_or(|at| at > 0), "{word}: {result:?}");
    }
}

#[test]
fn decoding_a_long_stroke_reuses_beam_storage() {
    let keyboard = keyboard();
    let points = stroke("zhonghuarenmingongheguowansui", 0.0, &[]);
    let (_, allocations) =
        crate::ime::personal_rerank::allocations::count(|| decode_glide(&keyboard, &points, 8));
    assert!(
        allocations <= 22_000,
        "glide beam allocations: {allocations}"
    );
}

#[test]
fn resting_on_end_key_does_not_double_the_final_letter() {
    // 在 `hao`、`wo`、`de` 的尾键上停留 200ms（模拟抬手前自然减速/稍作停顿），不能把尾字母重复拼成 `haoo`、`woo`、`dee`。
    for word in ["hao", "wo", "de"] {
        let points = stroke(word, 0.12, &[word.len() - 1]);
        let result = ranked(&points);
        assert_eq!(
            result.first().map(String::as_str),
            Some(word),
            "{word} with end-key rest: {result:?}"
        );
    }
}

#[test]
fn liftoff_hook_tail_is_trimmed_without_affecting_clean_strokes() {
    let kb = keyboard();
    let mut points = stroke("nihao", 0.0, &[]);
    for (index, point) in points.iter_mut().enumerate() {
        point.time_ms = Some((index as u32) * 10);
    }
    let last = *points.last().expect("non-empty stroke");
    let prev = points[points.len() - 2];
    let dx = last.x - prev.x;
    let dy = last.y - prev.y;
    let len = (dx * dx + dy * dy).sqrt().max(1.0);
    // 在最后 10ms 构造一个反向短回勾（0.3 个键宽）模拟拇指离屏抖动。
    let hook = GlidePoint {
        x: last.x - (dx / len) * kb.key_width * 0.3,
        y: last.y - (dy / len) * kb.key_width * 0.3,
        time_ms: Some(last.time_ms.unwrap() + 10),
    };
    let mut hooked = points.clone();
    hooked.push(hook);
    let normalize = |pts: &[GlidePoint]| -> Vec<GlidePoint> {
        pts.iter()
            .map(|p| GlidePoint {
                x: p.x / kb.key_width,
                y: p.y / kb.key_height,
                time_ms: p.time_ms,
            })
            .collect()
    };
    let normalized_hooked = normalize(&hooked);
    let normalized_clean = normalize(&points);
    assert_eq!(trim_liftoff_hook(&normalized_hooked).len(), normalized_clean.len());
    assert_eq!(trim_liftoff_hook(&normalized_clean).len(), normalized_clean.len());

    let result = decoded(&hooked);
    assert_eq!(result.first().map(String::as_str), Some("nihao"));
}

#[test]
fn english_matcher_prunes_mismatched_words_with_zero_heap_allocations() {
    let kb = keyboard();
    let points = stroke("hello", 0.0, &[]);
    let matcher = GlideMatcher::new(&kb, &points).expect("matcher");
    let (matched, allocs_hit) =
        crate::ime::personal_rerank::allocations::count(|| matcher.score("hello"));
    assert!(matched.is_some());
    assert_eq!(allocs_hit, 0, "matching word should allocate zero heap memory");

    let (missed, allocs_miss) =
        crate::ime::personal_rerank::allocations::count(|| matcher.score("happy"));
    assert!(missed.is_none());
    assert_eq!(allocs_miss, 0, "pruned word should allocate zero heap memory");
}

#[test]
fn boundary_consonant_repeat_decodes_diannao_and_zhongguo_in_one_pass() {
    for word in ["diannao", "zhongguo"] {
        let result = decoded(&stroke(word, 0.0, &[]));
        assert!(
            result.contains(&word.to_owned()),
            "{word} should survive beam with single-pass boundary repeat: {result:?}"
        );
    }
}

#[test]
fn ranking_compositional_dp_prefers_known_phrase_pieces_over_scattered_syllables() {
    let hypotheses = vec![
        GlideHypothesis {
            letters: "chifanle".into(),
            cost: 3.0,
        },
        GlideHypothesis {
            letters: "cidanle".into(),
            cost: 2.6,
        },
    ];
    let ranked = rank_by_dictionary(hypotheses, |_| {
        HashMap::from([
            ("chi'fan".to_owned(), 400_000),
            ("chi".to_owned(), 5_000_000),
            ("fan".to_owned(), 3_000_000),
            ("le".to_owned(), 25_000_000),
            ("ci".to_owned(), 4_000_000),
            ("dan".to_owned(), 3_000_000),
        ])
    });
    assert_eq!(
        ranked[0].letters, "chifanle",
        "chi'fan + le 组合短语应击败零散三音节 ci'dan'le: {ranked:?}"
    );
}

#[test]
fn lexicon_matcher_recovers_curved_multisyllable_words_with_bitmask_filter() {
    let kb = keyboard();
    let entries: Vec<GlideLexiconEntry> = [
        "xian'zai",
        "mei'guan'xi",
        "bu'hao'yi'si",
        "dian'hua",
        "zhong'guo",
        "bu'zhi'dao",
    ]
    .into_iter()
    .filter_map(GlideLexiconEntry::from_key)
    .collect();
    for word in ["xianzai", "meiguanxi", "buhaoyisi", "dianhua"] {
        let pts = human_curved_stroke(word, 0.45, 0.20, 0.15);
        let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
        let hits = matcher.score_lexicon(&entries, 8);
        assert!(
            hits.iter().any(|h| h.letters == word),
            "{word} should be recovered directly by lexicon matcher: {hits:?}"
        );
    }

    // 模拟单手拇指缩手滑长词（整体向键盘中心收缩 22%，边缘键 `a`/`i` 落在严格邻域外），SHARK2 形状+方向双通道应仍能召回整词。
    let center_x = 4.5 * KEY_WIDTH;
    let center_y = 1.5 * KEY_HEIGHT;
    let shrunk_entries: Vec<GlideLexiconEntry> = [
        "kai'xin",
        "dian'nao",
        "bu'hao'yi'si",
        "wan'shang'hao",
        "he'wo",
        "mo'ren",
    ]
    .into_iter()
    .filter_map(GlideLexiconEntry::from_key)
    .collect();
    for word in ["kaixin", "diannao", "buhaoyisi"] {
        let shrunk: Vec<GlidePoint> = stroke(word, 0.05, &[])
            .into_iter()
            .map(|p| GlidePoint {
                x: center_x + (p.x - center_x) * 0.78,
                y: center_y + (p.y - center_y) * 0.85,
                time_ms: p.time_ms,
            })
            .collect();
        let matcher = GlideMatcher::new(&kb, &shrunk).expect("matcher");
        let hits = matcher.score_lexicon(&shrunk_entries, 8);
        assert_eq!(
            hits.first().map(|h| h.letters.as_str()),
            Some(word),
            "缩手整词 {word} 应由 SHARK2 形状通道排到首位: {hits:?}"
        );
    }
}

/// 模拟真实人手拇指滑行：首尾落点带轻微偏移，中间拐角按 `corner_cut` 做 Chaikin 圆角切弯，并叠加平滑抖动。
fn human_curved_stroke(
    word: &str,
    corner_cut: f32,
    jitter_amp: f32,
    endpoint_offset: f32,
) -> Vec<GlidePoint> {
    let kb = keyboard();
    let letters = word.as_bytes();
    let mut jitter = Jitter(word.len() as u32 * 31337 + 911);
    let mut anchors: Vec<(f32, f32)> = letters
        .iter()
        .enumerate()
        .map(|(i, &b)| {
            let (cx, cy) = center(&kb, b);
            let scale = if i == 0 || i + 1 == letters.len() {
                endpoint_offset
            } else {
                jitter_amp
            };
            (
                cx + jitter.next(scale) * KEY_WIDTH,
                cy + jitter.next(scale) * KEY_HEIGHT,
            )
        })
        .collect();
    if anchors.len() >= 3 && corner_cut > 0.0 {
        // 两轮可控圆角切弯：保持首尾锚点不动，中间拐点向相邻线段内切。
        let t = (corner_cut * 0.5).clamp(0.0, 0.35);
        let mut next = Vec::with_capacity(anchors.len() * 2);
        next.push(anchors[0]);
        for i in 0..anchors.len() - 1 {
            let a = anchors[i];
            let b = anchors[i + 1];
            if i > 0 {
                next.push((a.0 * (1.0 - t) + b.0 * t, a.1 * (1.0 - t) + b.1 * t));
            }
            if i + 2 < anchors.len() {
                next.push((a.0 * t + b.0 * (1.0 - t), a.1 * t + b.1 * (1.0 - t)));
            }
        }
        next.push(*anchors.last().unwrap());
        anchors = next;
    }
    let mut points = Vec::new();
    let mut time = 0u32;
    for pair in anchors.windows(2) {
        let (ax, ay) = pair[0];
        let (bx, by) = pair[1];
        let dist = ((bx - ax).powi(2) + (by - ay).powi(2)).sqrt();
        let steps = (dist / 14.0).ceil().max(1.0) as usize;
        for step in 0..steps {
            let f = step as f32 / steps as f32;
            points.push(GlidePoint {
                x: ax + (bx - ax) * f,
                y: ay + (by - ay) * f,
                time_ms: Some(time),
            });
            time += 8;
        }
    }
    let &(lx, ly) = anchors.last().unwrap();
    points.push(GlidePoint {
        x: lx,
        y: ly,
        time_ms: Some(time),
    });
    points
}

#[test]
#[ignore]
fn benchmark_shipped_dictionary_real_human_glides() {
    let db_path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/ios/EngineResources/msime-pinyin.db");
    let db = crate::dictionary::pinyin::PinyinDatabase::open(&db_path);
    assert!(db.is_open(), "shipped msime-pinyin.db should open");
    let lookup = |keys: &[String]| -> HashMap<String, i64> {
        db.query_exact_keys_per_key(keys, 1)
            .into_iter()
            .filter_map(|(k, rows)| rows.first().map(|r| (k, r.weight)))
            .collect()
    };
    let mut lex_cache: [Option<Vec<GlideLexiconEntry>>; 26] = std::array::from_fn(|_| None);
    let words = [
        // 常见单音节与双音节词
        "wo", "ni", "de", "shi", "bu", "you", "zhe", "le", "hao", "men",
        "nihao", "women", "shenme", "zenme", "zhidao", "keyi", "xianzai", "wanshang",
        "mingtian", "jintian", "zuotian", "pengyou", "shijian", "gongzuo", "dianhua",
        "weixin", "shouji", "diannao", "xihuan", "kaixin", "xiexie", "zhongguo",
        "shihou", "laishuo", "keneng", "geren", "yijing", "yinwei", "suoyi", "ruguo",
        // 三四音节常用词与日常组合短语（含非整词短语）
        "meiguanxi", "buhaoyisi", "weishenme", "zenmeyang", "duibuqi", "buzhidao",
        "woqu", "zaima", "chifanle", "henhao", "haode", "shide", "bushi", "woshuo",
        "nishuo", "zaoshanghao", "wanshanghao", "meiwenti", "yidianer", "kexi",
    ];
    let kb = keyboard();
    for (label, cut, jit, end_off) in [
        ("clean", 0.0f32, 0.0f32, 0.0f32),
        ("human-medium", 0.45, 0.25, 0.20),
        ("human-sloppy", 0.65, 0.35, 0.30),
    ] {
        for use_lexicon in [false, true] {
            let mut top1 = 0usize;
            let mut top3 = 0usize;
            let mut in_pool = 0usize;
            let mut misses = Vec::new();
            let started = std::time::Instant::now();
            for &word in &words {
                let pts = human_curved_stroke(word, cut, jit, end_off);
                let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
                let mut hyps = matcher.decode_quanpin(48);
                if use_lexicon {
                    for initial in matcher.lexicon_starting_letters() {
                        let slot = usize::from(initial - b'a');
                        let entries = lex_cache[slot]
                            .get_or_insert_with(|| db.top_glide_lexicon_for_initial(initial));
                        for hit in matcher.score_lexicon(entries, 48) {
                            if let Some(existing) = hyps.iter_mut().find(|h| h.letters == hit.letters) {
                                existing.cost = existing.cost.min(hit.cost);
                            } else {
                                hyps.push(hit);
                            }
                        }
                    }
                    hyps.sort_by(|a, b| a.cost.total_cmp(&b.cost).then_with(|| a.letters.cmp(&b.letters)));
                    hyps.truncate(96);
                }
                if hyps.iter().any(|h| h.letters == word) {
                    in_pool += 1;
                }
                let ranked = rank_by_dictionary(hyps, &lookup);
                let pos = ranked.iter().position(|h| h.letters == word);
                if pos == Some(0) {
                    top1 += 1;
                }
                if pos.is_some_and(|p| p < 3) {
                    top3 += 1;
                } else {
                    let got: Vec<&str> = ranked.iter().take(3).map(|h| h.letters.as_str()).collect();
                    misses.push(format!("{word}->{got:?}"));
                }
            }
            let elapsed = started.elapsed();
            let mode = if use_lexicon { "beam+lex" } else { "beam-only" };
            eprintln!(
                "[{label} | {mode}] total={} top1={top1} ({:.1}%) top3={top3} ({:.1}%) recall={in_pool} ({:.1}%) avg={:.2}ms",
                words.len(),
                top1 as f64 * 100.0 / words.len() as f64,
                top3 as f64 * 100.0 / words.len() as f64,
                in_pool as f64 * 100.0 / words.len() as f64,
                elapsed.as_secs_f64() * 1000.0 / words.len() as f64,
            );
            if use_lexicon && !misses.is_empty() {
                eprintln!("  misses: {}", misses.join(", "));
            }
        }
    }
}

#[test]
fn glide_calibrator_adapts_systematic_thumb_bias_clamps_outliers_and_persists() {
    let kb = keyboard();
    let raw_centers = kb.normalized_centers();
    let mut calibrator = GlideKeyCalibrator::default();

    // 模拟单手拇指系统性右偏 +0.28 键宽、上偏 -0.10 键高
    let shift_x = KEY_WIDTH * 0.28;
    let shift_y = -KEY_HEIGHT * 0.10;
    for word in ["nihao", "women", "shenme", "nihao"] {
        let mut pts = stroke(word, 0.0, &[]);
        for p in &mut pts {
            p.x += shift_x;
            p.y += shift_y;
        }
        let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
        let aligned = matcher.align_letters(word).expect("aligned");
        assert!(calibrator.observe_alignment(&aligned, &raw_centers));
    }
    assert_eq!(calibrator.total_observations(), 4);

    let adapted = calibrator.apply(&kb);
    let idx_n = usize::from(b'n' - b'a');
    let (ax, ay) = center(&adapted, b'n');
    let (bx, by) = center(&kb, b'n');
    let dx_n = (ax - bx) / kb.key_width;
    let dy_n = (ay - by) / kb.key_height;
    assert!(
        dx_n > 0.05 && dx_n <= 0.35,
        "expected calibrated x shift toward +0.28, got {dx_n}"
    );
    assert!(
        dy_n < -0.02 && dy_n >= -0.35,
        "expected calibrated y shift toward -0.10, got {dy_n}"
    );

    // 极端离群样本（偏 2 格）应被拒收，且多次大偏移也受 ±0.35 键宽硬上限约束
    let wild = vec![(idx_n, raw_centers[idx_n].0 + 2.0, raw_centers[idx_n].1)];
    assert!(!calibrator.observe_alignment(&wild, &raw_centers));
    for _ in 0..30 {
        let big = vec![(idx_n, raw_centers[idx_n].0 + 0.70, raw_centers[idx_n].1)];
        let _ = calibrator.observe_alignment(&big, &raw_centers);
    }
    let clamped = calibrator.apply(&kb);
    let (cx, _) = center(&clamped, b'n');
    let clamped_dx = (cx - bx) / kb.key_width;
    assert!(
        clamped_dx <= 0.351,
        "calibration offset must stay clamped <= 0.35, got {clamped_dx}"
    );

    // 落盘与重加载往返一致
    let path = std::env::temp_dir().join(format!(
        "msime-glide-cal-test-{}.json",
        std::process::id()
    ));
    calibrator.save(&path);
    let reloaded = GlideKeyCalibrator::load(&path);
    let _ = std::fs::remove_file(&path);
    assert_eq!(reloaded.total_observations(), calibrator.total_observations());
    let reloaded_kb = reloaded.apply(&kb);
    let (rx, _) = center(&reloaded_kb, b'n');
    assert!((rx - cx).abs() < 1e-3);
}

#[test]
fn rank_by_dictionary_with_prefix_bridges_multi_stroke_phrases() {
    let hyps = vec![
        GlideHypothesis {
            letters: "ren".to_owned(),
            cost: 4.0,
        },
        GlideHypothesis {
            letters: "men".to_owned(),
            cost: 4.0,
        },
    ];
    let lookup = |keys: &[String]| -> HashMap<String, i64> {
        let mut map = HashMap::new();
        for key in keys {
            match key.as_str() {
                "ren" => {
                    map.insert(key.clone(), 900_000);
                }
                "men" => {
                    map.insert(key.clone(), 300_000);
                }
                "wo'men" => {
                    map.insert(key.clone(), 3_000_000);
                }
                _ => {}
            }
        }
        map
    };

    // 无前缀时高频单字 `ren` 领先；有前缀 `wo` 时跨笔整词 `wo'men` 将 `men` 拉到首位
    let standalone = rank_by_dictionary_with_prefix(hyps.clone(), None, lookup);
    assert_eq!(standalone[0].letters, "ren");

    let bridged = rank_by_dictionary_with_prefix(hyps, Some("wo"), lookup);
    assert_eq!(bridged[0].letters, "men");
}

#[test]
fn rounded_template_and_banded_dtw_recover_corner_cut_long_words() {
    let kb = keyboard();
    let entries = vec![
        GlideLexiconEntry::from_key("mei'guan'xi").unwrap(),
        GlideLexiconEntry::from_key("xian'zai").unwrap(),
        GlideLexiconEntry::from_key("bu'hao'yi'si").unwrap(),
    ];
    for word in ["meiguanxi", "xianzai", "buhaoyisi"] {
        let pts = human_curved_stroke(word, 0.65, 0.35, 0.30);
        let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
        let hits = matcher.score_lexicon(&entries, 8);
        assert_eq!(
            hits.first().map(|h| h.letters.as_str()),
            Some(word),
            "corner-cut long word `{word}` should lead lexicon hits, got {hits:?}"
        );
    }
}

#[test]
fn shuangpin_xiaohe_decodes_clean_and_curved_strokes() {
    use crate::shuangpin::profile::profile;
    use crate::types::ShuangpinProfileKind;
    let kb = keyboard();
    let xiaohe = profile(ShuangpinProfileKind::Xiaohe).expect("xiaohe profile");
    let table = ShuangpinGlideTable::build(xiaohe);
    let entries: Vec<ShuangpinGlideLexiconEntry> = [
        "ni'hao",
        "zhong'guo",
        "shu'fu",
        "jin'tian",
        "ming'tian",
        "wo'men",
        "xie'xie",
    ]
    .iter()
    .filter_map(|k| ShuangpinGlideLexiconEntry::from_quanpin_key(k, xiaohe))
    .collect();

    for (code, expected_qp) in [
        ("nihc", "ni'hao"),
        ("vsgo", "zhong'guo"),
        ("uufu", "shu'fu"),
        ("jbtm", "jin'tian"),
        ("mktm", "ming'tian"),
    ] {
        // 1. 干净笔画：束搜索与词典直评都能稳稳命中目标双拼码。
        let clean = stroke(code, 0.0, &[]);
        let matcher = ShuangpinGlideMatcher::new(&kb, &clean).expect("shuangpin matcher");
        let beam = matcher.decode_beam(&table, 24, GlideDecodeMode::Final);
        assert!(
            beam.iter().any(|h| h.letters == code),
            "xiaohe beam missed `{code}` ({expected_qp}), got {beam:?}"
        );
        let lex = matcher.score_lexicon(&entries, 8, GlideDecodeMode::Final);
        assert_eq!(
            lex.first().map(|h| h.letters.as_str()),
            Some(code),
            "xiaohe lexicon should rank `{code}` first, got {lex:?}"
        );

        // 2. 拟人切弯笔画（带弧度与噪声）：双通道（位置 DP + SHARK2 圆角/DTW）照常救回。
        let curved = human_curved_stroke(code, 0.50, 0.25, 0.20);
        let matcher_curved =
            ShuangpinGlideMatcher::new(&kb, &curved).expect("curved shuangpin matcher");
        let lex_curved = matcher_curved.score_lexicon(&entries, 8, GlideDecodeMode::Final);
        assert!(
            lex_curved.iter().take(2).any(|h| h.letters == code),
            "curved xiaohe stroke missed `{code}` ({expected_qp}), got {lex_curved:?}"
        );
    }
}

#[test]
fn shuangpin_microsoft_semicolon_27th_key_decodes_ing_words() {
    use crate::shuangpin::profile::profile;
    use crate::types::ShuangpinProfileKind;
    let mut kb = keyboard();
    // 微软双拼第 27 键 `;` 位于第二排 `l` 键右侧一格。
    let (lx, ly) = center(&kb, b'l');
    let semi = (lx + KEY_WIDTH, ly);
    kb.semicolon = Some(semi);

    let ms = profile(ShuangpinProfileKind::Microsoft).expect("microsoft profile");
    let table = ShuangpinGlideTable::build(ms);
    let entries: Vec<ShuangpinGlideLexiconEntry> = ["ming'tian", "ting", "ling", "jing'chang"]
        .iter()
        .filter_map(|k| ShuangpinGlideLexiconEntry::from_quanpin_key(k, ms))
        .collect();

    // 构造 `m -> ; -> t -> m`（微软双拼 `ming'tian`：`ing = ;`, `ian = m` -> `m;tm`）。
    let ms_mt = crate::shuangpin::utils::encode_pinyin("ming'tian", ms)
        .expect("encode ming'tian")
        .replace('\'', "");
    assert_eq!(ms_mt, "m;tm");
    let key_pt = |ch: u8| -> (f32, f32) {
        if ch == b';' {
            semi
        } else {
            center(&kb, ch)
        }
    };
    let build_stroke = |code: &str| -> Vec<GlidePoint> {
        let mut pts = Vec::new();
        let mut t = 0u32;
        let bytes = code.as_bytes();
        for pair in bytes.windows(2) {
            let a = key_pt(pair[0]);
            let b = key_pt(pair[1]);
            for step in 0..=8 {
                if !pts.is_empty() && step == 0 {
                    continue;
                }
                let u = step as f32 / 8.0;
                pts.push(GlidePoint {
                    x: a.0 + (b.0 - a.0) * u,
                    y: a.1 + (b.1 - a.1) * u,
                    time_ms: Some(t),
                });
                t += 10;
            }
        }
        pts
    };

    for code in ["m;tm", "t;", "l;"] {
        let pts = build_stroke(code);
        let matcher = ShuangpinGlideMatcher::new(&kb, &pts).expect("ms matcher");
        let beam = matcher.decode_beam(&table, 24, GlideDecodeMode::Final);
        assert!(
            beam.iter().any(|h| h.letters == code),
            "microsoft beam missed `{code}`, got {beam:?}"
        );
        let lex = matcher.score_lexicon(&entries, 8, GlideDecodeMode::Final);
        assert_eq!(
            lex.first().map(|h| h.letters.as_str()),
            Some(code),
            "microsoft lexicon missed `{code}`, got {lex:?}"
        );
    }
}

#[test]
fn shuangpin_other_profiles_ziranma_shoudao_smartabc_decode_cleanly() {
    use crate::shuangpin::profile::profile;
    use crate::types::ShuangpinProfileKind;
    let kb = keyboard();
    for kind in [
        ShuangpinProfileKind::Ziranma,
        ShuangpinProfileKind::Shoudao,
        ShuangpinProfileKind::SmartAbc,
    ] {
        let prof = profile(kind).expect("profile");
        let table = ShuangpinGlideTable::build(prof);
        let code = crate::shuangpin::utils::encode_pinyin("ni'hao", prof)
            .expect("encode ni'hao")
            .replace('\'', "");
        let pts = stroke(&code, 0.0, &[]);
        let matcher = ShuangpinGlideMatcher::new(&kb, &pts).expect("matcher");
        let beam = matcher.decode_beam(&table, 16, GlideDecodeMode::Final);
        assert!(
            beam.iter().any(|h| h.letters == code),
            "{kind:?} beam missed `{code}`, got {beam:?}"
        );
    }
}

#[test]
fn english_dual_channel_recovers_sloppy_curved_words_and_supports_preview_mode() {
    let kb = keyboard();
    for word in ["tomorrow", "beautiful", "important", "because"] {
        let curved = human_curved_stroke(word, 0.55, 0.30, 0.25);
        let matcher = GlideMatcher::new(&kb, &curved).expect("matcher");
        let final_cost = matcher.score_english_dual(word, GlideDecodeMode::Final);
        let preview_cost = matcher.score_english_dual(word, GlideDecodeMode::Preview);
        assert!(
            final_cost.is_some(),
            "english dual channel (Final) must score curved `{word}`"
        );
        assert!(
            preview_cost.is_some(),
            "english dual channel (Preview) must score curved `{word}`"
        );
        // 与无关词相比，目标词应显著胜出。
        let unrelated = matcher.score_english_dual("umbrella", GlideDecodeMode::Final);
        if let (Some(good), Some(bad)) = (final_cost, unrelated) {
            assert!(
                good < bad,
                "expected `{word}` ({good}) to beat `umbrella` ({bad})"
            );
        }
    }
}

#[test]
fn preview_decode_mode_matches_final_top_reading_with_reduced_work() {
    let kb = keyboard();
    for word in ["nihao", "zhongguo", "xianzai", "meiguanxi"] {
        let pts = stroke(word, 0.08, &[]);
        let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
        let final_hyps = matcher.decode_quanpin_with_mode(48, GlideDecodeMode::Final);
        let preview_hyps = matcher.decode_quanpin_with_mode(20, GlideDecodeMode::Preview);
        assert!(
            preview_hyps.iter().take(3).any(|h| h.letters == word),
            "Preview mode missed `{word}`, got {preview_hyps:?}"
        );
        assert!(
            final_hyps.iter().take(3).any(|h| h.letters == word),
            "Final mode missed `{word}`, got {final_hyps:?}"
        );
    }
}

#[test]
fn glide_calibrator_separates_portrait_and_landscape_and_migrates_legacy_json() {
    let mut portrait_kb = keyboard();
    portrait_kb.landscape = false;
    let mut landscape_kb = keyboard();
    landscape_kb.landscape = true;
    let raw_centers = portrait_kb.normalized_centers();
    let idx_n = usize::from(b'n' - b'a');
    let idx_h = usize::from(b'h' - b'a');

    let mut calibrator = GlideKeyCalibrator::default();
    // 竖屏向右偏 +0.25，横屏向左偏 -0.25：两者应完全隔离。
    for _ in 0..5 {
        let p_aligned = vec![
            (idx_n, raw_centers[idx_n].0 + 0.25, raw_centers[idx_n].1),
            (idx_h, raw_centers[idx_h].0 + 0.25, raw_centers[idx_h].1),
        ];
        assert!(calibrator.observe_alignment_for(&p_aligned, &raw_centers, false));
        let l_aligned = vec![
            (idx_n, raw_centers[idx_n].0 - 0.25, raw_centers[idx_n].1),
            (idx_h, raw_centers[idx_h].0 - 0.25, raw_centers[idx_h].1),
        ];
        assert!(calibrator.observe_alignment_for(&l_aligned, &raw_centers, true));
    }
    let p_off = calibrator.effective_offset_for(idx_n, false);
    let l_off = calibrator.effective_offset_for(idx_n, true);
    assert!(p_off.0 > 0.05, "portrait offset should be positive, got {p_off:?}");
    assert!(l_off.0 < -0.05, "landscape offset should be negative, got {l_off:?}");

    let p_applied = calibrator.apply(&portrait_kb);
    let l_applied = calibrator.apply(&landscape_kb);
    assert!(center(&p_applied, b'n').0 > center(&portrait_kb, b'n').0);
    assert!(center(&l_applied, b'n').0 < center(&landscape_kb, b'n').0);

    // 持久化并验证横竖屏双桶往返。
    let path = std::env::temp_dir().join(format!(
        "msime-glide-cal-orient-{}.json",
        std::process::id()
    ));
    calibrator.save(&path);
    let reloaded = GlideKeyCalibrator::load(&path);
    assert!(reloaded.effective_offset_for(idx_n, false).0 > 0.05);
    assert!(reloaded.effective_offset_for(idx_n, true).0 < -0.05);

    // 旧版 JSON（不含 `landscape` 字段）应向后兼容加载，横屏桶默认归零。
    let legacy_json = r#"{"version":1,"total_observations":6,"global_offset":[0.15,0.0],"key_offsets":[[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.2,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0],[0.0,0.0]],"key_counts":[0,0,0,0,0,0,0,0,0,0,0,0,0,6,0,0,0,0,0,0,0,0,0,0,0,0]}"#;
    std::fs::write(&path, legacy_json).unwrap();
    let migrated = GlideKeyCalibrator::load(&path);
    let _ = std::fs::remove_file(&path);
    assert!(migrated.effective_offset_for(idx_n, false).0 > 0.05);
    assert_eq!(migrated.effective_offset_for(idx_n, true), (0.0, 0.0));
}

#[test]
#[ignore]
fn benchmark_shipped_preview_shuangpin_and_english_glides() {
    use crate::dictionary::english::EnglishDictionary;
    use crate::shuangpin::profile::profile;
    use crate::types::ShuangpinProfileKind;

    let res_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../target/ios/EngineResources");
    let py_db = crate::dictionary::pinyin::PinyinDatabase::open(&res_dir.join("msime-pinyin.db"));
    let en_db = EnglishDictionary::open(&res_dir.join("msime-english.db"), None, None);
    assert!(py_db.is_open(), "shipped msime-pinyin.db should open");
    assert!(en_db.ready(), "shipped msime-english.db should open");

    let lookup = |keys: &[String]| -> HashMap<String, i64> {
        py_db
            .query_exact_keys_per_key(keys, 1)
            .into_iter()
            .filter_map(|(k, rows)| rows.first().map(|r| (k, r.weight)))
            .collect()
    };

    let kb = keyboard();
    let mut ms_kb = keyboard();
    let (lx, ly) = center(&kb, b'l');
    let semi_pt = (lx + KEY_WIDTH, ly);
    ms_kb.semicolon = Some(semi_pt);

    let curved_stroke_with_semi =
        |code: &str, kb_ref: &GlideKeyboard, cut: f32, jit: f32, end_off: f32| -> Vec<GlidePoint> {
            let bytes = code.as_bytes();
            let mut jitter = Jitter(bytes.len() as u32 * 31337 + 911);
            let mut anchors: Vec<(f32, f32)> = bytes
                .iter()
                .enumerate()
                .map(|(i, &b)| {
                    let (cx, cy) = if b == b';' {
                        kb_ref.semicolon.unwrap_or(semi_pt)
                    } else {
                        center(kb_ref, b)
                    };
                    let scale = if i == 0 || i + 1 == bytes.len() {
                        end_off
                    } else {
                        jit
                    };
                    (
                        cx + jitter.next(scale) * KEY_WIDTH,
                        cy + jitter.next(scale) * KEY_HEIGHT,
                    )
                })
                .collect();
            if anchors.len() >= 3 && cut > 0.0 {
                let t = (cut * 0.5).clamp(0.0, 0.35);
                let mut next = Vec::with_capacity(anchors.len() * 2);
                next.push(anchors[0]);
                for i in 0..anchors.len() - 1 {
                    let a = anchors[i];
                    let b = anchors[i + 1];
                    if i > 0 {
                        next.push((a.0 * (1.0 - t) + b.0 * t, a.1 * (1.0 - t) + b.1 * t));
                    }
                    if i + 2 < anchors.len() {
                        next.push((a.0 * t + b.0 * (1.0 - t), a.1 * t + b.1 * (1.0 - t)));
                    }
                }
                next.push(*anchors.last().unwrap());
                anchors = next;
            }
            let mut points = Vec::new();
            let mut time = 0u32;
            for pair in anchors.windows(2) {
                let (ax, ay) = pair[0];
                let (bx, by) = pair[1];
                let dist = ((bx - ax).powi(2) + (by - ay).powi(2)).sqrt();
                let steps = (dist / 14.0).ceil().max(1.0) as usize;
                for step in 0..steps {
                    let f = step as f32 / steps as f32;
                    points.push(GlidePoint {
                        x: ax + (bx - ax) * f,
                        y: ay + (by - ay) * f,
                        time_ms: Some(time),
                    });
                    time += 8;
                }
            }
            let &(lx, ly) = anchors.last().unwrap();
            points.push(GlidePoint {
                x: lx,
                y: ly,
                time_ms: Some(time),
            });
            points
        };

    // 1. 全拼 Final vs Preview（预热词表后对比真实纯解码耗时与准确率）
    let qp_words = [
        "wo", "ni", "de", "shi", "bu", "you", "zhe", "le", "hao", "men",
        "nihao", "women", "shenme", "zenme", "zhidao", "keyi", "xianzai", "wanshang",
        "mingtian", "jintian", "zuotian", "pengyou", "shijian", "gongzuo", "dianhua",
        "weixin", "shouji", "diannao", "xihuan", "kaixin", "xiexie", "zhongguo",
        "shihou", "laishuo", "keneng", "geren", "yijing", "yinwei", "suoyi", "ruguo",
        "meiguanxi", "buhaoyisi", "weishenme", "zenmeyang", "duibuqi", "buzhidao",
        "woqu", "zaima", "chifanle", "henhao", "haode", "shide", "bushi", "woshuo",
        "nishuo", "zaoshanghao", "wanshanghao", "meiwenti", "yidianer", "kexi",
    ];
    let mut qp_lex_cache: [Option<Vec<GlideLexiconEntry>>; 26] = std::array::from_fn(|_| None);
    for ch in b'a'..=b'z' {
        if !matches!(ch, b'i' | b'u' | b'v') {
            qp_lex_cache[usize::from(ch - b'a')] = Some(py_db.top_glide_lexicon_for_initial(ch));
        }
    }
    eprintln!("=== 1. Quanpin Final vs Preview (warm cache, 60 words) ===");
    for (label, cut, jit, end_off) in [
        ("clean", 0.0f32, 0.0f32, 0.0f32),
        ("human-medium", 0.45, 0.25, 0.20),
        ("human-sloppy", 0.65, 0.35, 0.30),
    ] {
        for (mode_name, mode, limit) in [
            ("Final", GlideDecodeMode::Final, 48usize),
            ("Preview", GlideDecodeMode::Preview, 20usize),
        ] {
            let mut top1 = 0usize;
            let mut top3 = 0usize;
            let started = std::time::Instant::now();
            for &word in &qp_words {
                let pts = human_curved_stroke(word, cut, jit, end_off);
                let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
                let mut hyps = matcher.decode_quanpin_with_mode(limit, mode);
                for initial in matcher.lexicon_starting_letters() {
                    if let Some(entries) = qp_lex_cache[usize::from(initial - b'a')].as_ref() {
                        for hit in matcher.score_lexicon_with_mode(entries, limit, mode) {
                            if let Some(existing) = hyps.iter_mut().find(|h| h.letters == hit.letters) {
                                existing.cost = existing.cost.min(hit.cost);
                            } else {
                                hyps.push(hit);
                            }
                        }
                    }
                }
                hyps.sort_by(|a, b| a.cost.total_cmp(&b.cost).then_with(|| a.letters.cmp(&b.letters)));
                hyps.truncate(limit * 2);
                let ranked = rank_by_dictionary(hyps, &lookup);
                let pos = ranked.iter().position(|h| h.letters == word);
                if pos == Some(0) {
                    top1 += 1;
                }
                if pos.is_some_and(|p| p < 3) {
                    top3 += 1;
                }
            }
            let elapsed = started.elapsed();
            eprintln!(
                "[QP {label} | {mode_name}] top1={top1}/{} ({:.1}%) top3={top3}/{} ({:.1}%) avg={:.2}ms",
                qp_words.len(),
                top1 as f64 * 100.0 / qp_words.len() as f64,
                qp_words.len(),
                top3 as f64 * 100.0 / qp_words.len() as f64,
                elapsed.as_secs_f64() * 1000.0 / qp_words.len() as f64,
            );
        }
    }

    // 2. 双拼 26/27 键（小鹤 + 微软含 `;`）
    let sp_quanpin_keys = [
        "ni'hao", "wo'men", "shen'me", "zen'me", "zhi'dao", "ke'yi", "xian'zai", "wan'shang",
        "ming'tian", "jin'tian", "zuo'tian", "peng'you", "shi'jian", "gong'zuo", "dian'hua",
        "wei'xin", "shou'ji", "dian'nao", "xi'huan", "kai'xin", "xie'xie", "zhong'guo",
        "shi'hou", "lai'shuo", "ke'neng", "ge'ren", "yi'jing", "yin'wei", "suo'yi", "ru'guo",
        "mei'guan'xi", "bu'hao'yi'si", "wei'shen'me", "zen'me'yang", "dui'bu'qi", "bu'zhi'dao",
        "qing'wen", "jing'chang", "ting'shuo", "xing'qi", "ying'gai", "qing'kuang",
        "cheng'shi", "sheng'huo", "zheng'chang", "chuan'tong", "shuo'ming", "wen'ti",
        "fa'zhan", "gong'si",
    ];
    eprintln!("=== 2. Shuangpin 26/27-key (Xiaohe & Microsoft ';', 50 words) ===");
    for (sp_name, kind, kb_ref) in [
        ("Xiaohe", ShuangpinProfileKind::Xiaohe, &kb),
        ("Microsoft(;)", ShuangpinProfileKind::Microsoft, &ms_kb),
    ] {
        let prof = profile(kind).expect("profile");
        let table = ShuangpinGlideTable::build(prof);
        let mut sp_cache: [Option<Vec<ShuangpinGlideLexiconEntry>>; 26] =
            std::array::from_fn(|_| None);
        for ch in b'a'..=b'z' {
            if !matches!(ch, b'i' | b'u' | b'v') {
                sp_cache[usize::from(ch - b'a')] =
                    Some(py_db.top_shuangpin_glide_lexicon_for_initial(ch, prof));
            }
        }
        let encoded_words: Vec<(&str, String)> = sp_quanpin_keys
            .iter()
            .filter_map(|&qp| {
                let code = crate::shuangpin::utils::encode_pinyin(qp, prof)?.replace('\'', "");
                Some((qp, code))
            })
            .collect();
        for (label, cut, jit, end_off) in [
            ("clean", 0.0f32, 0.0f32, 0.0f32),
            ("human-medium", 0.45, 0.25, 0.20),
            ("human-sloppy", 0.65, 0.35, 0.30),
        ] {
            for (mode_name, mode, limit) in [
                ("Final", GlideDecodeMode::Final, 48usize),
                ("Preview", GlideDecodeMode::Preview, 20usize),
            ] {
                let mut top1 = 0usize;
                let mut top3 = 0usize;
                let started = std::time::Instant::now();
                for (_qp, code) in &encoded_words {
                    let pts = curved_stroke_with_semi(code, kb_ref, cut, jit, end_off);
                    let Some(matcher) = ShuangpinGlideMatcher::new(kb_ref, &pts) else {
                        continue;
                    };
                    let mut hyps = matcher.decode_beam(&table, limit, mode);
                    let starts = matcher.lexicon_starting_keys();
                    for init in table.quanpin_initials_for_shuangpin_starts(&starts) {
                        if let Some(entries) = sp_cache[usize::from(init - b'a')].as_ref() {
                            for hit in matcher.score_lexicon(entries, limit, mode) {
                                if let Some(existing) =
                                    hyps.iter_mut().find(|h| h.letters == hit.letters)
                                {
                                    existing.cost = existing.cost.min(hit.cost);
                                } else {
                                    hyps.push(hit);
                                }
                            }
                        }
                    }
                    hyps.sort_by(|a, b| {
                        a.cost
                            .total_cmp(&b.cost)
                            .then_with(|| a.letters.cmp(&b.letters))
                    });
                    hyps.truncate(limit * 2);
                    let ranked =
                        rank_shuangpin_by_dictionary_with_prefix(hyps, prof, None, &lookup);
                    let pos = ranked.iter().position(|h| h.letters == *code);
                    if pos == Some(0) {
                        top1 += 1;
                    }
                    if pos.is_some_and(|p| p < 3) {
                        top3 += 1;
                    }
                }
                let elapsed = started.elapsed();
                eprintln!(
                    "[SP {sp_name} {label} | {mode_name}] top1={top1}/{} ({:.1}%) top3={top3}/{} ({:.1}%) avg={:.2}ms",
                    encoded_words.len(),
                    top1 as f64 * 100.0 / encoded_words.len() as f64,
                    encoded_words.len(),
                    top3 as f64 * 100.0 / encoded_words.len() as f64,
                    elapsed.as_secs_f64() * 1000.0 / encoded_words.len() as f64,
                );
            }
        }
    }

    // 3. 英文 676 双端分桶 + SHARK2/DTW 双通道 vs 旧版 26 桶 + 纯位置单通道（出货 msime-english.db）
    let en_words = [
        "hello", "world", "thank", "please", "sorry", "today", "tomorrow", "yesterday",
        "morning", "afternoon", "evening", "night", "people", "friend", "family", "school",
        "office", "meeting", "project", "schedule", "computer", "keyboard", "phone", "message",
        "because", "through", "between", "around", "without", "before", "after", "always",
        "sometimes", "actually", "probably", "possible", "different", "important", "beautiful",
        "something", "everything", "nothing", "remember", "understand", "question", "answer",
        "problem", "continue", "together", "language",
    ];
    let all_initials: Vec<u8> = (b'a'..=b'z').collect();
    en_db.with_glide_entries_for_initials(&all_initials, |_| {});
    let floor = en_db.glide_weight_floor();
    eprintln!("=== 3. English 26-bucket Legacy vs 676-bucket Dual-Channel (50 words) ===");
    for (label, cut, jit, end_off) in [
        ("clean", 0.0f32, 0.0f32, 0.0f32),
        ("human-medium", 0.45, 0.25, 0.20),
        ("human-sloppy", 0.65, 0.35, 0.30),
    ] {
        for (variant, use_676_dual, mode) in [
            ("Legacy-26+Pos", false, GlideDecodeMode::Final),
            ("New-676+Dual-Final", true, GlideDecodeMode::Final),
            ("New-676+Dual-Preview", true, GlideDecodeMode::Preview),
        ] {
            let mut top1 = 0usize;
            let mut top3 = 0usize;
            let started = std::time::Instant::now();
            for &target in &en_words {
                let pts = human_curved_stroke(target, cut, jit, end_off);
                let Some(matcher) = GlideMatcher::new(&kb, &pts) else {
                    continue;
                };
                let starting = matcher.lexicon_starting_letters();
                let end_mask = matcher.lexicon_end_mask();
                let mut hits: Vec<(String, i64, f32)> = Vec::new();
                en_db.with_glide_entries_for_initials(&starting, |bucket| {
                    if use_676_dual {
                        for last in 0..26usize {
                            if (end_mask & (1u32 << last)) == 0 {
                                continue;
                            }
                            let mut last_w = "";
                            let mut last_c: Option<f32> = None;
                            for entry in bucket.entries_for_last(last) {
                                if !matcher.matches_lexicon_masks(entry.letter_mask, entry.last) {
                                    continue;
                                }
                                let w = bucket.word(entry);
                                let c = if w == last_w {
                                    last_c
                                } else {
                                    last_w = w;
                                    last_c = matcher.score_english_dual(w, mode);
                                    last_c
                                };
                                if let Some(cost) = c {
                                    hits.push((w.to_owned(), entry.weight, cost));
                                }
                            }
                        }
                    } else {
                        let mut last_w = "";
                        let mut last_c: Option<f32> = None;
                        for entry in bucket.entries() {
                            if !matcher.matches_lexicon_masks(entry.letter_mask, entry.last) {
                                continue;
                            }
                            let w = bucket.word(entry);
                            let c = if w == last_w {
                                last_c
                            } else {
                                last_w = w;
                                last_c = matcher.score(w);
                                last_c
                            };
                            if let Some(cost) = c {
                                hits.push((w.to_owned(), entry.weight, cost));
                            }
                        }
                    }
                });
                let max_w = hits
                    .iter()
                    .map(|(_, w, _)| (*w).max(1))
                    .max()
                    .unwrap_or(1)
                    .max(floor.max(1)) as f64;
                for (_, w, c) in &mut hits {
                    *c += ((max_w / (*w).max(1) as f64).ln() * 0.25).min(2.5) as f32;
                }
                hits.sort_by(|a, b| a.2.total_cmp(&b.2).then_with(|| b.1.cmp(&a.1)));
                let mut uniq: Vec<&str> = Vec::new();
                for (w, _, _) in &hits {
                    if !uniq.contains(&w.as_str()) {
                        uniq.push(w.as_str());
                        if uniq.len() >= 3 {
                            break;
                        }
                    }
                }
                let pos = uniq.iter().position(|&w| w == target);
                if pos == Some(0) {
                    top1 += 1;
                }
                if pos.is_some() {
                    top3 += 1;
                }
            }
            let elapsed = started.elapsed();
            eprintln!(
                "[EN {label} | {variant}] top1={top1}/{} ({:.1}%) top3={top3}/{} ({:.1}%) avg={:.2}ms",
                en_words.len(),
                top1 as f64 * 100.0 / en_words.len() as f64,
                en_words.len(),
                top3 as f64 * 100.0 / en_words.len() as f64,
                elapsed.as_secs_f64() * 1000.0 / en_words.len() as f64,
            );
        }
    }
}

#[test]
fn msime_glide_bin_builds_loads_mmap_and_rejects_corrupt_files() {
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("msime-pinyin.db");
    let en_path = dir.path().join("msime-english.db");
    let bin_path = dir.path().join("msime-glide.bin");

    rusqlite::Connection::open(&py_path)
        .unwrap()
        .execute_batch(
            "CREATE TABLE tbl_1_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_n VALUES('ni','n','你',900000);\
             CREATE TABLE tbl_1_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_1_w VALUES('wo','w','我',950000);\
             CREATE TABLE tbl_2_n(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','nh','你好',5000000);\
             CREATE TABLE tbl_2_w(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_w VALUES('wo''men','wm','我们',6000000);\
             CREATE TABLE tbl_3_m(key TEXT,jp TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_3_m VALUES('mei''guan''xi','mgx','没关系',3000000);",
        )
        .unwrap();
    rusqlite::Connection::open(&en_path)
        .unwrap()
        .execute_batch(
            "CREATE TABLE english_words(word TEXT,display TEXT,weight INTEGER);\
             INSERT INTO english_words VALUES('the','the',10000000),('hello','hello',500000),('hello','Hello',250000),('tomorrow','tomorrow',400000);",
        )
        .unwrap();

    let stats = build_glide_lexicon_bin(&py_path, Some(&en_path), &bin_path).expect("build bin");
    let rebuilt = dir.path().join("rebuilt.bin");
    build_glide_lexicon_bin(&py_path, Some(&en_path), &rebuilt).expect("rebuild bin");
    assert!(
        std::fs::read(&bin_path).unwrap() == std::fs::read(&rebuilt).unwrap(),
        "相同词典重建的滑行索引必须逐字节一致"
    );
    assert!(stats.quanpin_entries >= 5);
    assert_eq!(stats.english_entries, 4);
    assert!(stats.bigram_nonzero_pairs >= 4);
    assert!(stats.word_trie_nodes >= 5);

    let bin = GlideLexiconBin::load(&bin_path).expect("load mmap bin");
    assert!(bin.has_syllable_bigram());
    assert!(bin.has_word_trie());
    assert_eq!(bin.word_trie_node_count(), stats.word_trie_nodes);
    assert_eq!(bin.quanpin_entry_count(), stats.quanpin_entries);
    assert_eq!(bin.english_entry_count(), 4);
    assert_eq!(bin.english_weight_floor(), Some(10_000));

    // 1. 音节 Bigram 先验与 `MSGL` v2 音节词 A* 前缀树奖励：
    //    `ni -> hao` 与 `mei -> guan -> xi` 必须拿到正向词级/前缀前瞻奖励，显著高于未入词典组合。
    let intact = crate::pinyin::syllables::intact_pinyin_list();
    let id_of = |s: &str| intact.iter().position(|&x| x == s).unwrap();
    let seen_pen = bin.syllable_bigram_penalty(id_of("ni"), id_of("hao"));
    let unseen_pen = bin.syllable_bigram_penalty(id_of("he"), id_of("di"));
    assert!(
        seen_pen < unseen_pen,
        "seen bigram ni->hao ({seen_pen}) should beat unseen he->di ({unseen_pen})"
    );
    let word_bonus = bin.word_trie_phrase_bonus(&[id_of("ni") as u16, id_of("hao") as u16], true);
    let prefix_lookahead =
        bin.word_trie_phrase_bonus(&[id_of("mei") as u16, id_of("guan") as u16], false);
    let gibberish_bonus =
        bin.word_trie_phrase_bonus(&[id_of("he") as u16, id_of("di") as u16], true);
    assert!(
        word_bonus > 0.5 && prefix_lookahead > 0.3 && gibberish_bonus == 0.0,
        "word trie A* bonus expected >0 for real words/prefixes, got word={word_bonus} prefix={prefix_lookahead} gibberish={gibberish_bonus}"
    );

    // 2. 全拼 676 双端分桶零拷贝直评（Final 与 Preview）与 Bigram 束搜索均命中目标词。
    let kb = keyboard();
    let pts = human_curved_stroke("meiguanxi", 0.55, 0.25, 0.20);
    let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
    let hits_final = matcher.score_binary_lexicon(&bin, 8, GlideDecodeMode::Final);
    assert_eq!(
        hits_final.first().map(|h| h.letters.as_str()),
        Some("meiguanxi")
    );
    let beam = matcher.decode_quanpin_with_mode_and_bigram(16, GlideDecodeMode::Final, Some(&bin));
    assert!(!beam.is_empty());

    // 3. 英文 676 桶零拷贝遍历能命中同词双大小写词形。
    let mut displays = Vec::new();
    bin.for_each_english_bucket(usize::from(b'h' - b'a'), usize::from(b'o' - b'a'), |w, d, _, _, _| {
        if w == "hello" {
            displays.push(d.to_owned());
        }
    });
    assert_eq!(displays, vec!["hello", "Hello"]);

    // 4. 损坏与截断文件必须被安全拒绝返回 `None`。
    let bad_path = dir.path().join("corrupt.bin");
    std::fs::write(&bad_path, b"BAD!").unwrap();
    assert!(GlideLexiconBin::load(&bad_path).is_none());
    let full = std::fs::read(&bin_path).unwrap();
    let trunc_path = dir.path().join("truncated.bin");
    std::fs::write(&trunc_path, &full[..full.len() / 2]).unwrap();
    assert!(GlideLexiconBin::load(&trunc_path).is_none());
}

#[test]
fn syllable_bigram_contract_enforces_direction_oob_sentinel_and_umlaut_aliases() {
    let dir = tempfile::tempdir().unwrap();
    let py_path = dir.path().join("py_bigram_contract.db");
    let bin_path = dir.path().join("glide_bigram_contract.bin");
    rusqlite::Connection::open(&py_path)
        .unwrap()
        .execute_batch(
            "CREATE TABLE tbl_2_n(key TEXT,value TEXT,weight INTEGER);\
             CREATE TABLE tbl_2_s(key TEXT,value TEXT,weight INTEGER);\
             CREATE TABLE tbl_2_l(key TEXT,value TEXT,weight INTEGER);\
             CREATE TABLE tbl_2_j(key TEXT,value TEXT,weight INTEGER);\
             INSERT INTO tbl_2_n VALUES('ni''hao','你好',900000),('nv''er','女儿',400000),('nve''dai','虐待',120000);\
             INSERT INTO tbl_2_s VALUES('shao''deng','稍等',300000);\
             INSERT INTO tbl_2_l VALUES('lve''guo','略过',250000);\
             INSERT INTO tbl_2_j VALUES('ju''ti','具体',600000);",
        )
        .unwrap();

    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build bigram contract bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load bigram contract bin");
    assert!(bin.has_syllable_bigram());

    let intact = crate::pinyin::syllables::intact_pinyin_list();
    assert_eq!(intact.len(), 421, "intact syllable contract must stay 421");
    let id_of = |s: &str| intact.iter().position(|&x| x == s).unwrap();

    // 1. prev -> next 方向性契约：正向有记录必显著优于未出现的反向组合。
    let ni_hao = bin.syllable_bigram_penalty(id_of("ni"), id_of("hao"));
    let hao_ni = bin.syllable_bigram_penalty(id_of("hao"), id_of("ni"));
    assert!(
        ni_hao < hao_ni && (hao_ni - super::binary::SYLLABLE_BIGRAM_MAX_PENALTY).abs() < 1e-6,
        "prev->next orientation broken: ni->hao={ni_hao}, hao->ni={hao_ni}"
    );
    let shao_deng = bin.syllable_bigram_penalty(id_of("shao"), id_of("deng"));
    let deng_shao = bin.syllable_bigram_penalty(id_of("deng"), id_of("shao"));
    assert!(
        shao_deng < deng_shao && (deng_shao - super::binary::SYLLABLE_BIGRAM_MAX_PENALTY).abs() < 1e-6,
        "prev->next orientation broken: shao->deng={shao_deng}, deng->shao={deng_shao}"
    );

    // 2. 越界与哨兵 ID 契约：有二元表时不得静默返回 0.0 零罚分，必须返回最大罚分。
    for (p, n) in [
        (usize::from(u16::MAX), id_of("hao")),
        (id_of("ni"), usize::from(u16::MAX)),
        (intact.len(), id_of("hao")),
        (id_of("ni"), intact.len()),
    ] {
        assert!(
            (bin.syllable_bigram_penalty(p, n) - super::binary::SYLLABLE_BIGRAM_MAX_PENALTY).abs()
                < 1e-6,
            "OOB/sentinel ({p}, {n}) must return max penalty, got {}",
            bin.syllable_bigram_penalty(p, n)
        );
    }

    // 3. 10 个 umlaut 别名音节必须与规范音节返回逐位一致的转移罚分。
    assert_eq!(
        bin.syllable_bigram_penalty(id_of("lue"), id_of("guo")),
        bin.syllable_bigram_penalty(id_of("lve"), id_of("guo")),
        "lue->guo must canonicalize to lve->guo"
    );
    assert_eq!(
        bin.syllable_bigram_penalty(id_of("nue"), id_of("dai")),
        bin.syllable_bigram_penalty(id_of("nve"), id_of("dai")),
        "nue->dai must canonicalize to nve->dai"
    );
    assert_eq!(
        bin.syllable_bigram_penalty(id_of("jv"), id_of("ti")),
        bin.syllable_bigram_penalty(id_of("ju"), id_of("ti")),
        "jv->ti must canonicalize to ju->ti"
    );
    assert!(
        bin.syllable_bigram_penalty(id_of("jv"), id_of("ti"))
            < super::binary::SYLLABLE_BIGRAM_MAX_PENALTY
    );
}

#[test]
fn two_letter_edge_undershoot_fallback_rescues_short_quanpin_and_rejects_reverse() {
    let kb = keyboard();
    // 模拟单手滑 `ta` 时末尾向 `s`/`d` 方向缩手约 1.38 键（超出严格 1.25 端域，仍在宽松 1.65 端域内）。
    let (tx, ty) = center(&kb, b't');
    let (ax, ay) = center(&kb, b'a');
    let short_end = (ax + 1.38 * KEY_WIDTH, ay);
    let mut pts = Vec::new();
    for step in 0..=16 {
        let t = step as f32 / 16.0;
        pts.push(GlidePoint {
            x: tx + (short_end.0 - tx) * t,
            y: ty + (short_end.1 - ty) * t,
            time_ms: Some(step * 10),
        });
    }
    let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
    // 严格位置通道未达 `a`，但双通道 2 字母兜底必须接住 `ta`，同时拒绝反向 `at`。
    let ta_cost = matcher.score_pinyin_dual("ta");
    assert!(
        ta_cost.is_some(),
        "2-letter edge undershoot fallback should rescue `ta`"
    );
    assert!(
        matcher.score_pinyin_dual("at").is_none(),
        "2-letter fallback must reject reversed stroke `at`"
    );
}

#[test]
fn fuzzy_pinyin_ranking_and_calibrator_word_bonus_work_together() {
    use crate::types::{fuzzy_rule, FuzzyPinyinOptions};

    let hyps = vec![
        GlideHypothesis {
            letters: "zongguo".to_owned(),
            cost: 1.8,
        },
        GlideHypothesis {
            letters: "zonggu".to_owned(),
            cost: 2.2,
        },
    ];
    let weights = |keys: &[String]| -> HashMap<String, i64> {
        let mut map = HashMap::new();
        for k in keys {
            match k.as_str() {
                "zhong'guo" => {
                    map.insert(k.clone(), 5_000_000);
                }
                "zong'gu" => {
                    map.insert(k.clone(), 12_000);
                }
                "zong" | "guo" | "gu" => {
                    map.insert(k.clone(), 500_000);
                }
                _ => {}
            }
        }
        map
    };

    // 1. 开启 `Z_ZH` 模糊音时，`zongguo` 查到 `zhong'guo` 高频整词并稳居首位。
    let fuzzy_opts = GlideRankOptions {
        prefix_syllables: None,
        fuzzy: FuzzyPinyinOptions {
            rules: fuzzy_rule::Z_ZH,
        },
        word_bonus: None,
        source: GlideRankSource::Geometric,
        lm_scale: 1.0,
        max_splits: 0,
        collinear_fast_pass_onsets: None,
    };
    let ranked_fuzzy = rank_by_dictionary_with_options(hyps.clone(), &fuzzy_opts, weights);
    assert_eq!(ranked_fuzzy[0].letters, "zongguo");
    assert!(canonical_matches_spelling_fuzzy(
        "zhong'guo",
        "zongguo",
        fuzzy_opts.fuzzy
    ));
    assert!(!canonical_matches_spelling_fuzzy(
        "zhong'guo'ren",
        "zongguo",
        fuzzy_opts.fuzzy
    ));

    // 2. 个人滑行词频偏置：`GlideKeyCalibrator::observe_confirmed_word` 持久化往返并按对数曲线封顶 1.2。
    let mut cal = GlideKeyCalibrator::default();
    assert_eq!(cal.word_bonus("wo'men"), 0.0);
    for _ in 0..5 {
        cal.observe_confirmed_word("wo'men");
    }
    let bonus5 = cal.word_bonus("wo'men");
    assert!(bonus5 > 0.6 && bonus5 <= 1.2, "got {bonus5}");
    for _ in 0..100 {
        cal.observe_confirmed_word("wo'men");
    }
    assert!((cal.word_bonus("wo'men") - 1.2).abs() < 1e-4);
    assert_eq!(cal.learned_word_count("wo'men"), 105);

    let path = std::env::temp_dir().join(format!(
        "msime-glide-words-test-{}.json",
        std::process::id()
    ));
    cal.save(&path);
    let reloaded = GlideKeyCalibrator::load(&path);
    let _ = std::fs::remove_file(&path);
    assert_eq!(reloaded.learned_word_count("wo'men"), 105);
    assert!((reloaded.word_bonus("wo'men") - 1.2).abs() < 1e-4);

    // 3. 个人词频加分在相近几何代价词之间稳定胜出。
    let tied = vec![
        GlideHypothesis {
            letters: "woren".to_owned(),
            cost: 2.0,
        },
        GlideHypothesis {
            letters: "women".to_owned(),
            cost: 2.4,
        },
    ];
    let equal_weights = |keys: &[String]| -> HashMap<String, i64> {
        keys.iter().map(|k| (k.clone(), 100_000)).collect()
    };
    let bonus_fn = |k: &str| reloaded.word_bonus(k);
    let with_bonus = rank_by_dictionary_with_options(
        tied,
        &GlideRankOptions {
            prefix_syllables: None,
            fuzzy: FuzzyPinyinOptions::default(),
            word_bonus: Some(&bonus_fn),
            source: GlideRankSource::Geometric,
            lm_scale: 1.0,
            max_splits: 0,
            collinear_fast_pass_onsets: None,
        },
        equal_weights,
    );
    assert_eq!(with_bonus[0].letters, "women");
}

#[test]
fn glide_calibrator_tracks_key_variance_and_adapts_lm_scale_within_bounds() {
    let mut cal = GlideKeyCalibrator::default();
    let mut centers = [(0.0f32, 0.0f32); 26];
    for (i, c) in centers.iter_mut().enumerate() {
        *c = ((i % 10) as f32, (i / 10) as f32);
    }
    // 冷启动期恒为 1.0。
    assert_eq!(cal.adaptive_lm_scale(false), 1.0);
    // 连续喂入大离散残差样本（模拟随手快速滑行，σ > 0.27）。
    for step in 0..8 {
        let sign = if step % 2 == 0 { 1.0 } else { -1.0 };
        let aligned = vec![
            (0usize, centers[0].0 + 0.38 * sign, centers[0].1 + 0.35 * sign),
            (1usize, centers[1].0 - 0.36 * sign, centers[1].1 + 0.34 * sign),
        ];
        assert!(cal.observe_alignment_for(&aligned, &centers, false));
    }
    let var0 = cal.key_variance_for(0, false);
    assert!(var0.0 > 0.08 && var0.1 > 0.08, "var0={var0:?}");
    // 随手滑遇撤回时温和提高 LM 权重，且严格受 `[0.82, 1.20]` 钳位。
    for _ in 0..20 {
        cal.observe_outcome(false, true);
    }
    let high_lm = cal.adaptive_lm_scale(false);
    assert!(high_lm > 1.05 && high_lm <= 1.20, "high_lm={high_lm}");

    // 精准低方差用户遇撤回时温和降低 LM 权重，下限不低于 0.82。
    let mut crisp = GlideKeyCalibrator::default();
    for _ in 0..8 {
        let aligned = vec![
            (0usize, centers[0].0 + 0.05, centers[0].1 + 0.04),
            (1usize, centers[1].0 + 0.04, centers[1].1 - 0.05),
        ];
        assert!(crisp.observe_alignment_for(&aligned, &centers, false));
    }
    for _ in 0..20 {
        crisp.observe_outcome(false, true);
    }
    let low_lm = crisp.adaptive_lm_scale(false);
    assert!(low_lm < 0.95 && low_lm >= 0.82, "low_lm={low_lm}");
}

#[test]
fn decoder_hard_budget_terminates_gracefully_without_empty_failure() {
    let kb = keyboard();
    let pts = stroke("zhonghuarenmingongheguo", 0.1, &[]);
    let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
    // 模拟极端紧缩时间预算（0ms 紧急束宽 / 0ms 硬截止），仍能安全结束且不 panic。
    let hyps = matcher.decoder.run_with_mode_and_budget(
        16,
        GlideDecodeMode::Final,
        None,
        std::time::Duration::ZERO,
        std::time::Duration::ZERO,
    );
    assert!(
        hyps.len() <= 16,
        "budgeted run must respect result limit, got {}",
        hyps.len()
    );
}

#[test]
#[ignore]
fn benchmark_shipped_mmap_vs_sqlite_and_bigram() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/ios");
    let py_db = crate::dictionary::pinyin::PinyinDatabase::open(
        &root.join("EngineResources/msime-pinyin.db"),
    );
    let bin_path = root.join("glide-lexicon/msime-glide.bin");
    assert!(py_db.is_open(), "shipped msime-pinyin.db should open");

    let t_mmap_open = std::time::Instant::now();
    let bin = GlideLexiconBin::load(&bin_path).expect("shipped msime-glide.bin should load");
    let mmap_open_ms = t_mmap_open.elapsed().as_secs_f64() * 1000.0;

    let words = [
        "wo", "ni", "de", "shi", "bu", "you", "zhe", "le", "hao", "men",
        "nihao", "women", "shenme", "zenme", "zhidao", "keyi", "xianzai", "wanshang",
        "mingtian", "jintian", "zuotian", "pengyou", "shijian", "gongzuo", "dianhua",
        "weixin", "shouji", "diannao", "xihuan", "kaixin", "xiexie", "zhongguo",
        "shihou", "laishuo", "keneng", "geren", "yijing", "yinwei", "suoyi", "ruguo",
        "meiguanxi", "buhaoyisi", "weishenme", "zenmeyang", "duibuqi", "buzhidao",
        "woqu", "zaima", "chifanle", "henhao", "haode", "shide", "bushi", "woshuo",
        "nishuo", "zaoshanghao", "wanshanghao", "meiwenti", "yidianer", "kexi",
    ];
    let lookup = |keys: &[String]| -> HashMap<String, i64> {
        py_db
            .query_exact_keys_per_key(keys, 1)
            .into_iter()
            .filter_map(|(k, rows)| rows.first().map(|r| (k, r.weight)))
            .collect()
    };
    let kb = keyboard();

    // 1. 冷启动首笔聚合对比（23 个有效拼音首字母首次加载总耗时）
    let t_sql_cold = std::time::Instant::now();
    let mut sql_cache: [Option<Vec<GlideLexiconEntry>>; 26] = std::array::from_fn(|_| None);
    let mut sql_total_entries = 0usize;
    for ch in b'a'..=b'z' {
        if !matches!(ch, b'i' | b'u' | b'v') {
            let entries = py_db.top_glide_lexicon_for_initial(ch);
            sql_total_entries += entries.len();
            sql_cache[usize::from(ch - b'a')] = Some(entries);
        }
    }
    let sql_cold_ms = t_sql_cold.elapsed().as_secs_f64() * 1000.0;
    eprintln!(
        "[Cold Load] SQLite 23-initial load={sql_cold_ms:.2}ms ({sql_total_entries} words, heap) vs mmap open={mmap_open_ms:.3}ms ({} QP + {} EN words, 0 heap)",
        bin.quanpin_entry_count(),
        bin.english_entry_count(),
    );

    // 2. 对比 SQLite 26 桶（无 Bigram）vs mmap 676 桶（18.5 万词 + 421×421 音节 Bigram）
    for (label, cut, jit, end_off) in [
        ("clean", 0.0f32, 0.0f32, 0.0f32),
        ("human-medium", 0.45, 0.25, 0.20),
        ("human-sloppy", 0.65, 0.35, 0.30),
    ] {
        for (variant, use_mmap, mode, limit) in [
            ("SQLite-60k-Final", false, GlideDecodeMode::Final, 48usize),
            ("Mmap-185k+Bigram-Final", true, GlideDecodeMode::Final, 48usize),
            ("Mmap-185k+Bigram-Preview", true, GlideDecodeMode::Preview, 20usize),
        ] {
            let mut top1 = 0usize;
            let mut top3 = 0usize;
            let started = std::time::Instant::now();
            for &word in &words {
                let pts = human_curved_stroke(word, cut, jit, end_off);
                let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
                let mut hyps = matcher.decode_quanpin_with_mode_and_bigram(
                    limit,
                    mode,
                    use_mmap.then_some(&bin),
                );
                let lex_hits = if use_mmap {
                    matcher.score_binary_lexicon(&bin, limit, mode)
                } else {
                    let mut acc = Vec::new();
                    for init in matcher.lexicon_starting_letters() {
                        if let Some(entries) = sql_cache[usize::from(init - b'a')].as_ref() {
                            acc.extend(matcher.score_lexicon_with_mode(entries, limit, mode));
                        }
                    }
                    acc
                };
                for hit in lex_hits {
                    if let Some(existing) = hyps.iter_mut().find(|h| h.letters == hit.letters) {
                        existing.cost = existing.cost.min(hit.cost);
                    } else {
                        hyps.push(hit);
                    }
                }
                hyps.sort_by(|a, b| a.cost.total_cmp(&b.cost).then_with(|| a.letters.cmp(&b.letters)));
                hyps.truncate(limit * 2);
                let ranked = rank_by_dictionary(hyps, &lookup);
                let pos = ranked.iter().position(|h| h.letters == word);
                if pos == Some(0) {
                    top1 += 1;
                }
                if pos.is_some_and(|p| p < 3) {
                    top3 += 1;
                }
            }
            let avg_ms = started.elapsed().as_secs_f64() * 1000.0 / words.len() as f64;
            eprintln!(
                "[{label} | {variant}] top1={top1}/{} ({:.1}%) top3={top3}/{} ({:.1}%) avg={avg_ms:.2}ms",
                words.len(),
                top1 as f64 * 100.0 / words.len() as f64,
                words.len(),
                top3 as f64 * 100.0 / words.len() as f64,
            );
        }
    }
}

#[test]
fn rank_by_dictionary_protects_low_weight_long_words_with_compositional_dp() {
    // 真实 4 字词 `gu'ge'you'xiang` 原权仅 100，但拆成 2+2（`gu'ge` + `you'xiang`）极高频；
    // 组合 DP 参与取 max 后，真整词不再输给未收录的拼词 `gu'ge'ou'xiang`（几何略便宜 0.25）。
    let hyps4 = vec![
        GlideHypothesis {
            letters: "gugeouxiang".to_owned(),
            cost: 9.0,
        },
        GlideHypothesis {
            letters: "gugeyouxiang".to_owned(),
            cost: 9.25,
        },
    ];
    let ranked4 = rank_by_dictionary(hyps4, |_| {
        HashMap::from([
            ("gu'ge'you'xiang".to_owned(), 100),
            ("gu'ge".to_owned(), 280_000),
            ("you'xiang".to_owned(), 220_000),
            ("ou'xiang".to_owned(), 40_000),
        ])
    });
    assert_eq!(ranked4[0].letters, "gugeyouxiang");

    // 真实 3 字词 `ming'tian'jian` 原权适中，同样不应输给仅靠 2+1 组合拼出的非词 `ming'tian'nian`。
    let hyps3 = vec![
        GlideHypothesis {
            letters: "mingtiannian".to_owned(),
            cost: 9.1,
        },
        GlideHypothesis {
            letters: "mingtianjian".to_owned(),
            cost: 9.2,
        },
    ];
    let ranked3 = rank_by_dictionary(hyps3, |_| {
        HashMap::from([
            ("ming'tian'jian".to_owned(), 2_500),
            ("ming'tian".to_owned(), 250_000),
            ("jian".to_owned(), 600_000),
            ("nian".to_owned(), 200_000),
        ])
    });
    assert_eq!(ranked3[0].letters, "mingtianjian");
}

#[test]
fn incremental_segmentation_prior_matches_full_dp_bit_exact() {
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("pinyin.db");
    let bin_path = dir.path().join("msime-glide.bin");
    {
        let conn = rusqlite::Connection::open(&py_path).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE tbl_2_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_3_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_z VALUES ('zhao''shang', 'zs', '招商', 500000);
             INSERT INTO tbl_3_z VALUES ('zhao''shang''ju', 'zsj', '招商局', 300000);",
        )
        .expect("seed sqlite");
    }
    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build glide bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load glide bin");
    let trie = syllable_trie();

    for word in ["zhaoshangju", "gugeyouxiang", "kuaididanhao", "shuangpin", "xian"] {
        let bytes: Vec<u8> = word.bytes().map(|b| b - b'a').collect();
        for bg in [None, Some(&bin)] {
            let mut dp = [(f32::INFINITY, u16::MAX, 0u8); MAX_GLIDE_LETTERS + 1];
            dp[0] = (0.0, u16::MAX, 0);
            let mut astar_cache = (u8::MAX, false, 0.0f32);
            for len in 1..=bytes.len() {
                let inc = trie.extend_segmentation_prior(&bytes[..len], &mut dp, bg);
                let cached = trie.extend_segmentation_prior_cached(
                    &bytes[..len],
                    &mut dp,
                    bg,
                    &mut astar_cache,
                );
                let full = trie.segmentation_prior(&bytes[..len], bg);
                assert_eq!(
                    inc.to_bits(),
                    full.to_bits(),
                    "增量先验 DP 必须与全量计算逐位一致: {word} len={len}"
                );
                assert_eq!(
                    cached.to_bits(),
                    full.to_bits(),
                    "带 A* 缓存复用的增量先验必须与全量计算逐位一致: {word} len={len}"
                );
            }
        }
    }
}

#[test]
fn long_word_binary_bucket_and_compositional_two_part_recall_four_char_compounds() {
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("pinyin.db");
    let bin_path = dir.path().join("msime-glide.bin");
    {
        let conn = rusqlite::Connection::open(&py_path).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE tbl_2_g (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_2_y (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_2_k (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_2_d (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_4_k (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_g VALUES ('gu''ge', 'gg', '谷歌', 280000);
             INSERT INTO tbl_2_y VALUES ('you''xiang', 'yx', '邮箱', 220000);
             INSERT INTO tbl_2_k VALUES ('kuai''di', 'kd', '快递', 120000);
             INSERT INTO tbl_2_d VALUES ('dan''hao', 'dh', '单号', 8000);
             INSERT INTO tbl_4_k VALUES ('kuai''di''dan''hao', 'kddh', '快递单号', 1969);",
        )
        .expect("seed sqlite");
    }
    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build glide bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load glide bin");

    // 1. `kuaididanhao` 应在长词双端桶直扫中命中（即使不靠束搜索）。
    let mut long_hits = Vec::new();
    let mut max_len = MAX_GLIDE_LETTERS;
    let all_mask = (1u32 << 26) - 1;
    bin.for_each_quanpin_bucket_long_words(
        usize::from(b'k' - b'a'),
        usize::from(b'o' - b'a'),
        all_mask,
        3,
        9,
        &mut max_len,
        0,
        |letters, _| {
            long_hits.push(letters.to_owned());
            true
        },
    );
    assert!(
        long_hits.iter().any(|w| w == "kuaididanhao"),
        "expected kuaididanhao in long-word bucket scan, got {long_hits:?}"
    );

    // 2. 即使词库未收录 4 字整词 `gugeyouxiang`，`score_compositional_two_part` 也能从 `guge` + `youxiang` 合成并召回。
    let kb = keyboard();
    let pts = stroke("gugeyouxiang", 0.0, &[]);
    let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
    let comp = matcher.score_compositional_two_part(&bin, 16, GlideDecodeMode::Final, f32::INFINITY);
    assert!(
        comp.iter().any(|h| h.letters == "gugeyouxiang"),
        "expected compositional 2+2 recall for gugeyouxiang, got {:?}",
        comp.iter().map(|h| &h.letters).collect::<Vec<_>>()
    );
}

#[test]
fn glide_syllable_keys_and_dictionary_ranking_normalize_lue_and_nue_aliases() {
    assert_eq!(quanpin_syllable_keys("lue", 4), vec!["lve", "lu'e"]);
    assert_eq!(quanpin_syllable_keys("nue", 4), vec!["nve", "nu'e"]);
    assert_eq!(quanpin_syllable_keys("celue", 4), vec!["ce'lve", "ce'lu'e"]);
    assert_eq!(quanpin_syllable_keys("lu", 4), vec!["lu"]);
    assert_eq!(quanpin_syllable_keys("lv", 4), vec!["lv"]);

    // 词库仅以规范键 `lve` 存「略」时，滑行解码出的 `lue` 必须拿到 `lve` 权重，不能因为未规整而被同轨迹的 `lie` 反超。
    let hypotheses = vec![
        GlideHypothesis {
            letters: "lue".to_owned(),
            cost: 1.0,
        },
        GlideHypothesis {
            letters: "lie".to_owned(),
            cost: 1.4,
        },
    ];
    let ranked = rank_by_dictionary(hypotheses, |keys| {
        let mut weights = HashMap::new();
        if keys.iter().any(|k| k == "lve") {
            weights.insert("lve".to_owned(), 165_323);
        }
        if keys.iter().any(|k| k == "lie") {
            weights.insert("lie".to_owned(), 154_792);
        }
        weights
    });
    assert_eq!(ranked[0].letters, "lue", "{ranked:?}");

    // 模糊音 `n=l` 下 `lue` 应与 `nve` 互为模糊等价，且不混淆 `lu`/`lv`。
    let nl = crate::types::FuzzyPinyinOptions {
        rules: crate::types::fuzzy_rule::N_L,
    };
    assert!(canonical_matches_spelling_fuzzy("nve", "lue", nl));
    assert!(canonical_matches_spelling_fuzzy("lve", "nue", nl));
    assert!(!canonical_matches_spelling_fuzzy("lv", "lu", nl));
}

fn corner_cut_stroke_with_turn_slowdown(word: &str, cut_ratio: f32) -> Vec<GlidePoint> {
    let kb = keyboard();
    let mut raw: Vec<(f32, f32)> = Vec::new();
    for b in word.bytes() {
        if !b.is_ascii_lowercase() {
            continue;
        }
        let center = kb.centers[usize::from(b - b'a')];
        if raw.last().copied() != Some(center) {
            raw.push(center);
        }
    }
    let mut waypoints = Vec::new();
    waypoints.push(raw[0]);
    for i in 1..(raw.len() - 1) {
        let prev = raw[i - 1];
        let cur = raw[i];
        let next = raw[i + 1];
        let a = (
            cur.0 + (prev.0 - cur.0) * cut_ratio,
            cur.1 + (prev.1 - cur.1) * cut_ratio,
        );
        let b = (
            cur.0 + (next.0 - cur.0) * cut_ratio,
            cur.1 + (next.1 - cur.1) * cut_ratio,
        );
        waypoints.push(a);
        waypoints.push(((a.0 + b.0) * 0.5, (a.1 + b.1) * 0.5));
        waypoints.push(b);
    }
    waypoints.push(*raw.last().unwrap());
    let mut points = Vec::new();
    let mut time_ms = 0u32;
    for (seg_idx, pair) in waypoints.windows(2).enumerate() {
        for step in 0..=6 {
            if seg_idx > 0 && step == 0 {
                continue;
            }
            let t = step as f32 / 6.0;
            points.push(GlidePoint {
                x: pair[0].0 + (pair[1].0 - pair[0].0) * t,
                y: pair[0].1 + (pair[1].1 - pair[0].1) * t,
                time_ms: Some(time_ms),
            });
            time_ms += 10;
        }
    }
    points
}

#[test]
fn strong_corner_cut_rescues_cut_apex_keys_and_ignores_turn_braking_dwell() {
    let kb = keyboard();
    // 1. 强切角 `jinnian`（cut_ratio = 0.36）：`a` 被内缩切掉超 2.5 键，仍应进入外法向掩码且大幅领先 `jifen`。
    let pts_jn = corner_cut_stroke_with_turn_slowdown("jinnian", 0.36);
    let m_jn = GlideMatcher::new(&kb, &pts_jn).expect("jinnian matcher");
    assert!(
        m_jn.matches_lexicon_masks(
            GlideLexiconEntry::from_key("jin'nian").unwrap().letter_mask,
            b'n' - b'a',
        ),
        "急转拐点外法向扩域应覆盖被切掉的边缘键 a"
    );
    let jn_cost = m_jn.score_pinyin_dual("jinnian").expect("jinnian score");
    assert!(
        jn_cost.is_finite(),
        "jinnian 经拐点外法向扩域后应返回有限双通道代价 ({jn_cost:.2})"
    );

    // 2. `weilai` 与 `youle` 切角时在弯道中段减速不应生成伪停顿锚点拖垮代价。
    let pts_wl = corner_cut_stroke_with_turn_slowdown("weilai", 0.28);
    let m_wl = GlideMatcher::new(&kb, &pts_wl).expect("weilai matcher");
    let wl_cost = m_wl.score_pinyin_dual("weilai").expect("weilai score");
    assert!(
        wl_cost < 7.0,
        "weilai ({wl_cost:.2}) 不应再承受弯道伪停顿惩罚"
    );

    let pts_yl = corner_cut_stroke_with_turn_slowdown("youle", 0.28);
    let m_yl = GlideMatcher::new(&kb, &pts_yl).expect("youle matcher");
    let yl_cost = m_yl.score_pinyin_dual("youle").expect("youle score");
    assert!(
        yl_cost < 8.0,
        "youle ({yl_cost:.2}) 不应再承受弯道伪停顿惩罚"
    );
}

/// 构造一段带自定义时间步长的多段轨迹（每段按 0.25 键宽近似等距采样），便于验证高速直线过键惩罚。
fn timed_stroke_segments(segments: &[(&str, f32)], dt_ms: f32) -> Vec<GlidePoint> {
    let kb = keyboard();
    let mut points = Vec::new();
    let mut t = 0.0f32;
    for &(seg, step_scale) in segments {
        let letters: Vec<usize> = seg.bytes().map(|b| usize::from(b - b'a')).collect();
        for pair in letters.windows(2) {
            let a = kb.centers[pair[0]];
            let b = kb.centers[pair[1]];
            let dist = ((b.0 - a.0).powi(2) + (b.1 - a.1).powi(2)).sqrt();
            let steps = ((dist / (kb.key_width * 0.25)).ceil() as usize).max(2);
            for s in 0..steps {
                if !points.is_empty() && s == 0 {
                    continue;
                }
                let u = s as f32 / steps as f32;
                points.push(GlidePoint {
                    x: a.0 + (b.0 - a.0) * u,
                    y: a.1 + (b.1 - a.1) * u,
                    time_ms: Some(t.round() as u32),
                });
                t += dt_ms * step_scale;
            }
        }
    }
    if let Some(&(last_seg, _)) = segments.last() {
        let last_ch = *last_seg.as_bytes().last().unwrap();
        let last_c = kb.centers[usize::from(last_ch - b'a')];
        points.push(GlidePoint {
            x: last_c.0,
            y: last_c.1,
            time_ms: Some(t.round() as u32),
        });
    }
    points
}

#[test]
fn vowel_repeat_daan_costs_more_than_dan_without_pause_but_consonant_repeat_stays_cheap() {
    let kb = keyboard();
    // 1. 无停顿 `d→a→n`：元音重复 `daan` 必须明显贵于 `dan`（对齐束搜索 1.40 代价）。
    let pts_dan = stroke("dan", 0.0, &[]);
    let m_dan = GlideMatcher::new(&kb, &pts_dan).expect("dan matcher");
    let dan_cost = m_dan.score_pinyin_dual("dan").expect("dan score");
    let daan_cost = m_dan.score_pinyin_dual("daan").expect("daan score");
    assert!(
        daan_cost >= dan_cost + 1.3,
        "无停顿 `d→a→n` 下 daan ({daan_cost:.2}) 应显著贵于 dan ({dan_cost:.2})"
    );
    let ranked = rank_by_dictionary(
        vec![
            GlideHypothesis {
                letters: "dan".into(),
                cost: dan_cost,
            },
            GlideHypothesis {
                letters: "daan".into(),
                cost: daan_cost,
            },
        ],
        |keys| {
            keys.iter()
                .filter_map(|k| match k.as_str() {
                    "dan" => Some((k.clone(), 1_910_960)),
                    "da'an" => Some((k.clone(), 2_252_344)),
                    _ => None,
                })
                .collect()
        },
    );
    assert_eq!(ranked[0].letters, "dan", "dan 应稳居首位: {ranked:?}");

    // 2. 在 `a` 键刻意停顿后，`daan` 重复罚分应显著下降且仍可解码。
    let pts_daan_pause = stroke("dan", 0.0, &[1]);
    let m_pause = GlideMatcher::new(&kb, &pts_daan_pause).expect("daan pause matcher");
    let daan_pause = m_pause.score_pinyin_dual("daan").expect("daan pause score");
    let dan_pause = m_pause.score_pinyin_dual("dan").expect("dan pause score");
    assert!(
        daan_pause - dan_pause < daan_cost - dan_cost - 0.5,
        "停顿后的元音重复差值 ({:.2}) 应低于无停顿 ({:.2})",
        daan_pause - dan_pause,
        daan_cost - dan_cost
    );

    // 3. 辅音连字 `diannao` / `jinnian` 仍保持低重复代价无退化。
    let pts_dn = stroke("diannao", 0.0, &[]);
    let m_dn = GlideMatcher::new(&kb, &pts_dn).expect("diannao matcher");
    let dn_cost = m_dn.score_pinyin_dual("diannao").expect("diannao score");
    let dnao_cost = m_dn.score_pinyin_dual("dianao").expect("dianao score");
    assert!(
        dn_cost <= dnao_cost + 0.35,
        "辅音连字 diannao ({dn_cost:.2}) 不应被误重罚 (dianao={dnao_cost:.2})"
    );
}

#[test]
fn fast_collinear_pass_through_rejects_niyao_nihao_and_pufa() {
    let kb = keyboard();
    // `n→i` 慢速停留、`i→a` 高速直线掠过 `y`/`h`、`a→o` 正常速度。
    let pts_niao = timed_stroke_segments(&[("ni", 2.0), ("ia", 0.45), ("ao", 1.8)], 12.0);
    let m_niao = GlideMatcher::new(&kb, &pts_niao).expect("niao matcher");
    let niao_c = m_niao.score_pinyin_dual("niao").expect("niao score");
    let niyao_c = m_niao.score_pinyin_dual("niyao").expect("niyao score");
    assert!(
        niyao_c > niao_c + 1.0,
        "高速直穿 y 时 niyao ({niyao_c:.2}) 应明显贵于 niao ({niao_c:.2})"
    );
    let mut hyps = vec![
        GlideHypothesis {
            letters: "niao".into(),
            cost: niao_c,
        },
        GlideHypothesis {
            letters: "niyao".into(),
            cost: niyao_c,
        },
    ];
    if let Some(nihao_c) = m_niao.score_pinyin_dual("nihao") {
        hyps.push(GlideHypothesis {
            letters: "nihao".into(),
            cost: nihao_c,
        });
    }
    let opts = GlideRankOptions {
        collinear_fast_pass_onsets: Some(&|syls| m_niao.collinear_fast_pass_onset_count(syls)),
        ..Default::default()
    };
    let ranked = rank_by_dictionary_with_options(hyps, &opts, |keys| {
        keys.iter()
            .filter_map(|k| match k.as_str() {
                "niao" => Some((k.clone(), 142_270)),
                "ni'yao" => Some((k.clone(), 953_911)),
                "ni'hao" => Some((k.clone(), 705_916)),
                _ => None,
            })
            .collect()
    });
    assert_eq!(ranked[0].letters, "niao", "高速直穿下 niao 应胜过 niyao/nihao: {ranked:?}");
    assert_eq!(m_niao.collinear_fast_pass_onset_count(&["ni", "yao"]), 1);

    // 真实滑 `ni'hao`（在 `h` 处明显减速拐弯）仍应胜过 `niao`。
    let pts_nihao = timed_stroke_segments(&[("ni", 1.0), ("ih", 1.2), ("ha", 1.6), ("ao", 1.0)], 14.0);
    let m_nh = GlideMatcher::new(&kb, &pts_nihao).expect("nihao matcher");
    let nh_c = m_nh.score_pinyin_dual("nihao").expect("nihao score");
    let niao_on_nh = m_nh.score_pinyin_dual("niao").expect("niao on nihao");
    assert!(nh_c < niao_on_nh + 1.5, "真滑 nihao ({nh_c:.2}) 不应输给 niao ({niao_on_nh:.2})");
    assert_eq!(m_nh.collinear_fast_pass_onset_count(&["ni", "hao"]), 0);
}

#[test]
fn rank_by_dictionary_protects_geom_leader_low_freq_two_syllable_word_without_boosting_rivals() {
    // 几何冠军梯队的低频双音节实词（如 `xuanyuan` 15,971）应获得封顶 `12.0` 的双单字组合保底，
    // 不被高词频但几何落后的近邻词或三音节拆词压掉。
    let hyps = vec![
        GlideHypothesis {
            letters: "xuanyuan".to_owned(),
            cost: 7.24,
        },
        GlideHypothesis {
            letters: "xuanyuyan".to_owned(),
            cost: 8.14,
        },
        GlideHypothesis {
            letters: "xiangguan".to_owned(),
            cost: 9.86,
        },
    ];
    let ranked = rank_by_dictionary(hyps, |keys| {
        keys.iter()
            .filter_map(|k| match k.as_str() {
                "xuan'yuan" => Some((k.clone(), 15_971)),
                "xuan" => Some((k.clone(), 981_159)),
                "yuan" => Some((k.clone(), 2_656_054)),
                "yu'yan" => Some((k.clone(), 1_412_568)),
                "xiang'guan" => Some((k.clone(), 1_543_429)),
                _ => None,
            })
            .collect()
    });
    assert_eq!(ranked[0].letters, "xiangguan");
    let xy_cost = ranked
        .iter()
        .find(|h| h.letters == "xuanyuan")
        .expect("xuanyuan present")
        .cost;
    let xyy_cost = ranked
        .iter()
        .find(|h| h.letters == "xuanyuyan")
        .expect("xuanyuyan present")
        .cost;
    // 保底后应稳定压过三音节拆词 `xuanyuyan`，且精确落在 `7.24 - 0.70 * 12.0 = -1.16`（远优于无保底的 `-0.58`）。
    assert!(
        xy_cost < xyy_cost && (xy_cost - (7.24 - 0.70 * 12.0)).abs() < 1e-4,
        "xuanyuan 保底得分异常: {ranked:?}"
    );

    // 落后于几何冠军梯队的低频假竞争词（如 `wei'ye`）不得触发保底反超正常高频词 `wo'ye`。
    let rival_hyps = vec![
        GlideHypothesis {
            letters: "woye".to_owned(),
            cost: 5.00,
        },
        GlideHypothesis {
            letters: "weiye".to_owned(),
            cost: 5.40,
        },
    ];
    let rival_ranked = rank_by_dictionary(rival_hyps, |keys| {
        keys.iter()
            .filter_map(|k| match k.as_str() {
                "wo'ye" => Some((k.clone(), 300_000)),
                "wei'ye" => Some((k.clone(), 2_000)),
                "wei" => Some((k.clone(), 2_500_000)),
                "ye" => Some((k.clone(), 3_000_000)),
                _ => None,
            })
            .collect()
    });
    assert_eq!(rival_ranked[0].letters, "woye", "非几何冠军梯队的低权词不应被保底反超: {rival_ranked:?}");
}

#[test]
fn turn_arc_discount_reduces_only_excess_arc_penalty_on_turning_traces() {
    let kb = keyboard();
    // 无局部急转的轨迹不改变任何弧长罚分。
    let straight = corner_cut_stroke_with_turn_slowdown("weizhi", 0.0);
    let straight_matcher = GlideMatcher::new(&kb, &straight).expect("straight matcher");
    assert_eq!(straight_matcher.turn_arc_count_for_test(), 0);
    assert_eq!(
        straight_matcher.effective_arc_penalty_for_test(1.25, 0.35),
        1.25f32.ln().abs() * 5.0
    );
    // 急转切角轨迹仅在弧长比 > 1 时折减超额部分；比例 <= 1 保持不变。
    let cut = corner_cut_stroke_with_turn_slowdown("weizhi", 0.36);
    let cut_matcher = GlideMatcher::new(&kb, &cut).expect("cut matcher");
    assert!(
        cut_matcher.turn_arc_count_for_test() >= 1,
        "36% 切角应检出局部急转采样点"
    );
    assert_eq!(
        cut_matcher.effective_arc_penalty_for_test(1.25, 0.0),
        1.25f32.ln().abs() * 5.0,
        "折减系数为 0 时必须保持原版弧长罚分"
    );
    assert!(
        cut_matcher.effective_arc_penalty_for_test(1.25, 0.35) < 1.25f32.ln().abs() * 5.0,
        "急转超额弧长罚分应被折减"
    );
    assert_eq!(
        cut_matcher.effective_arc_penalty_for_test(0.90, 0.35),
        0.90f32.ln().abs() * 5.0,
        "未超长轨迹不享受弧长折减"
    );
    // 默认关闭折减（0.0），保持原版几何；只有显式设为 0.35 才折减超额弧长罚分。
    assert_eq!(super::glide_turn_arc_discount(), 0.0);
    assert_eq!(
        cut_matcher.effective_arc_penalty_default_for_test(1.25),
        1.25f32.ln().abs() * 5.0,
        "默认未开实验时弧长罚分必须与原版几何完全一致"
    );
}

#[test]
fn shape_direction_weight_favors_corner_cut_target_over_shortcut_rival() {
    let kb = keyboard();
    // 32% 圆角切弯下的 `duifang` 与少一个拐角的近邻词 `difang` 在 shape_mse/loc_mse 上接近，
    // 但 `duifang` 切向夹角误差显著更低；提高 `SHAPE_DIR_SCALE` 至 `10.0` 后应拉开几何优势。
    let pts_df = corner_cut_stroke_with_turn_slowdown("duifang", 0.32);
    let m_df = GlideMatcher::new(&kb, &pts_df).expect("duifang matcher");
    let duifang_c = m_df.score_pinyin_dual("duifang").expect("duifang score");
    let difang_c = m_df.score_pinyin_dual("difang").expect("difang score");
    assert!(
        duifang_c < difang_c + 0.35,
        "32% 切角 duifang ({duifang_c:.2}) 与 difang ({difang_c:.2}) 的几何差距应收紧在词频差内"
    );

    // 36% 圆角切弯下的 `zuode` 与 3 音节 `zijide`：`zuode` 切向贴合度远优于 `zijide`，
    // 提高 `SHAPE_DIR_SCALE` 后几何优势应足以抵消 `zijide` 的额外音节奖励与词频差。
    let pts_zd = corner_cut_stroke_with_turn_slowdown("zuode", 0.36);
    let m_zd = GlideMatcher::new(&kb, &pts_zd).expect("zuode matcher");
    let zuode_c = m_zd.score_pinyin_dual("zuode").expect("zuode score");
    let zijide_c = m_zd.score_pinyin_dual("zijide").expect("zijide score");
    assert!(
        zuode_c + 2.1 < zijide_c,
        "36% 切角 zuode ({zuode_c:.2}) 应领先 zijide ({zijide_c:.2}) 超过 2.1（抵消三音节奖励与词频差）"
    );
}

#[test]
fn glide_profile_sample_accumulates_only_when_enabled_and_resets_on_take() {
    // 全局开关由进程内多个测试共用：先取锁串行化，避免并发测试互相开关造成采样为零。
    let _profile_guard = super::lock_glide_profile_for_test();
    // 关闭时埋点必须是无操作：累计不出数、take 返回零样本。
    super::set_glide_profile_enabled(false);
    super::reset_glide_profile();
    super::with_glide_profile_mut(|p| {
        p.matcher_ms += 1.0;
        p.lex_regular_evals += 9;
    });
    let off = super::take_glide_profile();
    assert_eq!(off.matcher_ms, 0.0, "关闭计时时不得累计");
    assert_eq!(off.lex_regular_evals, 0);

    // 开启后逐笔累计，take 取走并清零；同一输入线程下一笔从零开始。
    super::set_glide_profile_enabled(true);
    super::reset_glide_profile();
    super::with_glide_profile_mut(|p| {
        p.matcher_ms += 2.5;
        p.beam_ms += 0.75;
        p.lex_regular_evals += 3;
        p.lex_buckets = 12;
        p.beam_hit_hard = true;
        p.lex_regular_timed_out = true;
    });
    let sample = super::take_glide_profile();
    assert_eq!(sample.matcher_ms, 2.5);
    assert_eq!(sample.beam_ms, 0.75);
    assert_eq!(sample.lex_regular_evals, 3);
    assert_eq!(sample.lex_buckets, 12);
    assert!(sample.beam_hit_hard);
    assert!(sample.lex_regular_timed_out);
    let cleared = super::take_glide_profile();
    assert_eq!(cleared.matcher_ms, 0.0);
    assert_eq!(cleared.lex_regular_evals, 0);
    assert_eq!(cleared.lex_buckets, 0);
    assert!(!cleared.beam_hit_hard);
    super::set_glide_profile_enabled(false);
}


#[test]
fn turn_arc_modes_dedupe_resampled_hits_by_raw_interval() {
    let kb = keyboard();
    let original = 1.25f32.ln().abs() * 5.0;
    // 无命中轨迹在各 mode 下都为 0，折减 0 与原版完全一致。
    let straight = corner_cut_stroke_with_turn_slowdown("weizhi", 0.0);
    let straight_matcher = GlideMatcher::new(&kb, &straight).expect("straight matcher");
    assert_eq!(straight_matcher.turn_arc_count_for_test(), 0);
    assert_eq!(straight_matcher.turn_arc_run_count_for_test(), 0);
    for mode in [TurnArcMode::Raw, TurnArcMode::Runs, TurnArcMode::Multi] {
        assert_eq!(
            straight_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, mode),
            original
        );
    }

    // 同一原始急转区间的两个相邻重采样命中只折减一次。
    let cut = corner_cut_stroke_with_turn_slowdown("weizhi", 0.36);
    let cut_matcher = GlideMatcher::new(&kb, &cut).expect("cut matcher");
    assert_eq!(cut_matcher.turn_arc_count_for_test(), 2);
    assert_eq!(cut_matcher.turn_arc_run_count_for_test(), 1);
    let expected_raw = (1.0f32 + 0.25 * (1.0 - 0.35 * 2.0)).ln().abs() * 5.0;
    let expected_runs = (1.0f32 + 0.25 * (1.0 - 0.35)).ln().abs() * 5.0;
    let raw_penalty = cut_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Raw);
    let runs_penalty = cut_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Runs);
    let multi_penalty = cut_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Multi);
    assert!((raw_penalty - expected_raw).abs() < 1e-5, "raw={raw_penalty} expected={expected_raw}");
    assert!((runs_penalty - expected_runs).abs() < 1e-5, "runs={runs_penalty} expected={expected_runs}");
    assert_eq!(multi_penalty, raw_penalty, "multi 在命中数 >= 2 时保持 raw 计数");
    assert!(raw_penalty < original && runs_penalty > raw_penalty);
    for mode in [TurnArcMode::Raw, TurnArcMode::Runs, TurnArcMode::Multi] {
        assert_eq!(
            cut_matcher.effective_arc_penalty_for_mode_test(1.25, 0.0, mode),
            original,
            "折减为 0 时各 mode 都必须与原版一致"
        );
        assert_eq!(
            cut_matcher.effective_arc_penalty_for_mode_test(0.90, 0.35, mode),
            0.90f32.ln().abs() * 5.0
        );
    }

    // 单点原始命中在 multi 下保护为 0（不折减），raw/runs 仍按 1 计。
    let single = corner_cut_stroke_with_turn_slowdown("zuode", 0.36);
    let single_matcher = GlideMatcher::new(&kb, &single).expect("single matcher");
    assert_eq!(single_matcher.turn_arc_count_for_test(), 1);
    assert_eq!(
        single_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Multi),
        original
    );
    assert!(single_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Raw) < original);

    // 两个分离的原始急转区间各计一次：raw=4（3 来自同一区间），runs=2；multi 仍用 raw=4。
    let separate = corner_cut_stroke_with_turn_slowdown("jinnian", 0.36);
    let separate_matcher = GlideMatcher::new(&kb, &separate).expect("separate matcher");
    assert_eq!(separate_matcher.turn_arc_count_for_test(), 4);
    assert_eq!(separate_matcher.turn_arc_run_count_for_test(), 2);
    let raw_four = separate_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Raw);
    let runs_two = separate_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Runs);
    let multi_four = separate_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Multi);
    assert_eq!(raw_four, 0.0);
    assert!((runs_two - (1.0f32 + 0.25 * 0.3).ln() * 5.0).abs() < 1e-5);
    assert_eq!(multi_four, raw_four, "multi 命中数 >= 2 时使用 raw 计数而非 runs");
}

#[test]
fn turn_arc_diagnostics_report_raw_hits_indices_and_merged_counts() {
    let _cap_lock = TURN_ARC_CAP_TEST_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    assert_eq!(super::glide_turn_arc_discount(), 0.0);
    assert_eq!(super::glide_turn_arc_mode(), TurnArcMode::Raw);
    assert_eq!(super::glide_turn_arc_cap(), None);
    let kb = keyboard();
    let cut = corner_cut_stroke_with_turn_slowdown("weizhi", 0.36);
    let matcher = GlideMatcher::new(&kb, &cut).expect("cut matcher");
    let diag = matcher
        .geometry_diag("weizhi", GlideDecodeMode::Final)
        .expect("geometry diag");
    let turn_arc = &diag["turn_arc"];
    assert_eq!(turn_arc["mode"], "raw");
    assert_eq!(turn_arc["discount"], 0.0);
    assert_eq!(turn_arc["cap"], serde_json::Value::Null);
    assert_eq!(turn_arc["raw_hit_count"], 2);
    assert_eq!(turn_arc["raw_hit_indices"], serde_json::json!([8, 9]));
    assert_eq!(turn_arc["merged_turn_count"], 1);
    assert_eq!(turn_arc["selected_turn_count"], 2);
    assert_eq!(turn_arc["discount_turn_count"], 0);
}

static TURN_ARC_CAP_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

struct TurnArcCapReset;

impl Drop for TurnArcCapReset {
    fn drop(&mut self) {
        super::set_glide_turn_arc_cap(None);
    }
}

#[test]
fn turn_arc_cap_limits_reduction_by_max_of_raw_minus_cap_and_discounted() {
    let kb = keyboard();
    let cut = corner_cut_stroke_with_turn_slowdown("weizhi", 0.36);
    let cut_matcher = GlideMatcher::new(&kb, &cut).expect("cut matcher");
    let raw = 1.25f32.ln().abs() * 5.0;
    let discounted_raw = (1.0f32 + 0.25 * (1.0 - 0.35 * 2.0)).ln().abs() * 5.0;
    let discounted_runs = (1.0f32 + 0.25 * (1.0 - 0.35)).ln().abs() * 5.0;
    assert_eq!(
        cut_matcher.effective_arc_penalty_for_config_test(1.25, 0.35, TurnArcMode::Raw, None),
        cut_matcher.effective_arc_penalty_for_mode_test(1.25, 0.35, TurnArcMode::Raw),
        "未设置 cap 时必须精确保留旧折减结果"
    );

    // cap=None 无上限：各模式沿用原已折减罚分。
    assert_eq!(
        cut_matcher.effective_arc_penalty_for_config_test(1.25, 0.35, TurnArcMode::Raw, None),
        discounted_raw
    );
    assert_eq!(
        cut_matcher.effective_arc_penalty_for_config_test(1.25, 0.35, TurnArcMode::Runs, None),
        discounted_runs
    );
    // cap=0 不允许降分：任何模式都退回原始弧长罚分。
    for mode in [TurnArcMode::Raw, TurnArcMode::Runs, TurnArcMode::Multi] {
        assert_eq!(
            cut_matcher.effective_arc_penalty_for_config_test(1.25, 0.35, mode, Some(0.0)),
            raw,
            "cap=0 必须禁止任何降分 ({mode:?})"
        );
    }
    // 极大有限值与无上限等价；超过可降空间时取下界即已折减罚分。
    for huge in [1.0f32, 1e6, f32::MAX] {
        assert_eq!(
            cut_matcher.effective_arc_penalty_for_config_test(1.25, 0.35, TurnArcMode::Raw, Some(huge)),
            discounted_raw,
            "cap={huge} 不应改动已折减结果"
        );
    }
    // 降幅上限在 0 与原始-折减差额之间：取 max(raw-cap, discounted)，结果随 cap 增大而降低。
    let reduction = raw - discounted_raw;
    let capped = cut_matcher.effective_arc_penalty_for_config_test(
        1.25,
        0.35,
        TurnArcMode::Raw,
        Some(0.2),
    );
    assert!((capped - (raw - 0.2)).abs() < 1e-6, "capped={capped} expected={}", raw - 0.2);
    assert!(discounted_raw < capped && capped < raw);
    assert!(
        (cut_matcher.effective_arc_penalty_for_config_test(
            1.25,
            0.35,
            TurnArcMode::Raw,
            Some(reduction),
        ) - discounted_raw)
            .abs()
            < 1e-6,
        "cap 恰好等于可降幅度时等于已折减罚分"
    );
    // runs 模式的降分空间不同，cap 与对应 mode 的折减结果比较。
    let runs_reduction = raw - discounted_runs;
    assert!(
        (cut_matcher.effective_arc_penalty_for_config_test(
            1.25,
            0.35,
            TurnArcMode::Runs,
            Some(runs_reduction * 0.5),
        ) - (raw - runs_reduction * 0.5))
            .abs()
            < 1e-6
    );
    assert_eq!(
        cut_matcher.effective_arc_penalty_for_config_test(
            1.25,
            0.35,
            TurnArcMode::Runs,
            Some(runs_reduction),
        ),
        discounted_runs
    );

    // 未超长弧长、无急转或折减为 0：cap 不改变原版罚分，且未设置 cap 不走额外分支。
    for cap in [None, Some(0.0), Some(0.2), Some(f32::MAX)] {
        assert_eq!(
            cut_matcher.effective_arc_penalty_for_config_test(0.90, 0.35, TurnArcMode::Raw, cap),
            0.90f32.ln().abs() * 5.0
        );
        assert_eq!(
            cut_matcher.effective_arc_penalty_for_config_test(1.25, 0.0, TurnArcMode::Raw, cap),
            raw
        );
    }
    let straight = corner_cut_stroke_with_turn_slowdown("weizhi", 0.0);
    let straight_matcher = GlideMatcher::new(&kb, &straight).expect("straight matcher");
    assert_eq!(
        straight_matcher.effective_arc_penalty_for_config_test(
            1.25,
            0.35,
            TurnArcMode::Raw,
            Some(0.2),
        ),
        raw
    );

    // 分离急转区间上 raw/runs/multi 的折减不同，cap 对每条模板与各模式都取 max(raw-cap, 已折减)。
    let separate = corner_cut_stroke_with_turn_slowdown("jinnian", 0.36);
    let separate_matcher = GlideMatcher::new(&kb, &separate).expect("separate matcher");
    let multi_capped = separate_matcher.effective_arc_penalty_for_config_test(
        1.25,
        0.35,
        TurnArcMode::Multi,
        Some(0.5),
    );
    assert!((multi_capped - (raw - 0.5)).abs() < 1e-6);
    let runs_discounted = separate_matcher.effective_arc_penalty_for_mode_test(
        1.25,
        0.35,
        TurnArcMode::Runs,
    );
    let small_cap = raw - runs_discounted - 0.05;
    let runs_capped = separate_matcher.effective_arc_penalty_for_config_test(
        1.25,
        0.35,
        TurnArcMode::Runs,
        Some(small_cap),
    );
    assert!((runs_capped - (raw - small_cap)).abs() < 1e-6, "小于差额时只能降到 raw-cap");
    let big_cap = raw - runs_discounted + 0.05;
    let runs_limited = separate_matcher.effective_arc_penalty_for_config_test(
        1.25,
        0.35,
        TurnArcMode::Runs,
        Some(big_cap),
    );
    assert!((runs_limited - runs_discounted).abs() < 1e-6, "大于差额时保留已折减罚分");
}

#[test]
fn turn_arc_diagnostics_report_effective_cap_configuration() {
    let _cap_lock = TURN_ARC_CAP_TEST_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let _reset = TurnArcCapReset;
    super::set_glide_turn_arc_cap(Some(0.2));
    assert_eq!(super::glide_turn_arc_cap(), Some(0.2));
    let kb = keyboard();
    let cut = corner_cut_stroke_with_turn_slowdown("weizhi", 0.36);
    let matcher = GlideMatcher::new(&kb, &cut).expect("cut matcher");
    let diag = matcher
        .geometry_diag("weizhi", GlideDecodeMode::Final)
        .expect("geometry diag");
    let turn_arc = &diag["turn_arc"];
    assert_eq!(turn_arc["mode"], "raw");
    assert_eq!(turn_arc["discount"], 0.0);
    assert!((turn_arc["cap"].as_f64().expect("cap") - 0.2).abs() < 1e-6);
    for name in ["sharp", "rounded"] {
        let template = &diag[name];
        if template.is_null() {
            continue;
        }
        let arc_ratio = template["arc_ratio"].as_f64().expect("arc_ratio") as f32;
        let expected = matcher.effective_arc_penalty_for_config_test(
            arc_ratio,
            0.0,
            TurnArcMode::Raw,
            Some(0.2),
        );
        let actual = template["arc_penalty"].as_f64().expect("arc_penalty") as f32;
        assert!((actual - expected).abs() < 1e-6, "{name} arc_penalty={actual} expected={expected}");
        assert!(template["cost"].as_f64().unwrap() >= template["base_lb"].as_f64().unwrap());
    }
}

#[test]
fn turn_arc_trial_closure_overrides_only_current_thread_and_restores() {
    let _cap_lock = TURN_ARC_CAP_TEST_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let kb = keyboard();
    let cut = corner_cut_stroke_with_turn_slowdown("weizhi", 0.36);
    let matcher = GlideMatcher::new(&kb, &cut).expect("cut matcher");
    let original = 1.25f32.ln().abs() * 5.0;
    let trial_penalty = matcher.effective_arc_penalty_for_config_test(
        1.25,
        0.35,
        TurnArcMode::Multi,
        Some(0.50),
    );

    let check_default = |matcher: &GlideMatcher| {
        assert_eq!(super::glide_turn_arc_mode(), TurnArcMode::Raw);
        assert_eq!(super::glide_turn_arc_discount(), 0.0);
        assert_eq!(super::glide_turn_arc_cap(), None);
        assert_eq!(matcher.effective_arc_penalty_default_for_test(1.25), original);
        let diag = matcher
            .geometry_diag("weizhi", GlideDecodeMode::Final)
            .expect("geometry diag");
        let turn_arc = &diag["turn_arc"];
        assert_eq!(turn_arc["mode"], "raw");
        assert_eq!(turn_arc["discount"], 0.0);
        assert_eq!(turn_arc["cap"], serde_json::Value::Null);
        assert_eq!(turn_arc["discount_turn_count"], 0);
    };
    check_default(&matcher);

    let result = super::with_glide_turn_arc_trial(|| {
        let check_trial = |matcher: &GlideMatcher| {
            // 进程全局仍是默认关闭，只改当前线程的有效配置。
            assert_eq!(super::glide_turn_arc_mode(), TurnArcMode::Raw);
            assert_eq!(super::glide_turn_arc_discount(), 0.0);
            assert_eq!(super::glide_turn_arc_cap(), None);
            assert_eq!(
                matcher.effective_arc_penalty_default_for_test(1.25),
                trial_penalty
            );
            let diag = matcher
                .geometry_diag("weizhi", GlideDecodeMode::Final)
                .expect("geometry diag");
            let turn_arc = &diag["turn_arc"];
            assert_eq!(turn_arc["mode"], "multi");
            assert!((turn_arc["discount"].as_f64().expect("discount") - 0.35).abs() < 1e-6);
            assert!((turn_arc["cap"].as_f64().expect("cap") - 0.50).abs() < 1e-6);
            assert_eq!(turn_arc["discount_turn_count"], 2);
        };
        check_trial(&matcher);

        // 嵌套调用返回后仍处于外层闭包的实验覆盖中。
        assert_eq!(super::with_glide_turn_arc_trial(|| 7u8), 7);
        check_trial(&matcher);

        // 同一时刻另一线程不受当前线程闭包影响。
        let other_thread = std::thread::spawn(|| {
            let kb = keyboard();
            let cut = corner_cut_stroke_with_turn_slowdown("weizhi", 0.36);
            let matcher = GlideMatcher::new(&kb, &cut).expect("cut matcher");
            let diag = matcher
                .geometry_diag("weizhi", GlideDecodeMode::Final)
                .expect("geometry diag");
            let turn_arc = &diag["turn_arc"];
            (
                matcher.effective_arc_penalty_default_for_test(1.25),
                turn_arc["mode"].as_str().map(str::to_owned),
                turn_arc["discount"].as_f64(),
                turn_arc["cap"].is_null(),
            )
        })
        .join()
        .expect("other thread");
        assert_eq!(other_thread.0, original);
        assert_eq!(other_thread.1.as_deref(), Some("raw"));
        assert_eq!(other_thread.2, Some(0.0));
        assert!(other_thread.3);
        9u8
    });
    assert_eq!(result, 9);
    check_default(&matcher);

    // 闭包内 panic 展开时 guard 的 Drop 也必须恢复，随后再次进入仍正常。
    let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        super::with_glide_turn_arc_trial(|| {
            assert_eq!(
                matcher.effective_arc_penalty_default_for_test(1.25),
                trial_penalty
            );
            std::panic::resume_unwind(Box::new("turn_arc_trial_test_unwind"));
        })
    }));
    assert!(unwound.is_err());
    check_default(&matcher);
    super::with_glide_turn_arc_trial(|| {
        assert_eq!(
            matcher.effective_arc_penalty_default_for_test(1.25),
            trial_penalty
        );
    });
    check_default(&matcher);
}

#[test]
fn precomputed_parent_prior_matches_cached_extension_bit_exact() {
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("pinyin.db");
    let bin_path = dir.path().join("msime-glide.bin");
    {
        let conn = rusqlite::Connection::open(&py_path).expect("open sqlite");
        conn.execute_batch(
            "CREATE TABLE tbl_2_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_3_z (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_z VALUES ('zhao''shang', 'zs', '招商', 500000);
             INSERT INTO tbl_3_z VALUES ('zhao''shang''ju', 'zsj', '招商局', 300000);",
        )
        .expect("seed sqlite");
    }
    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build glide bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load glide bin");
    let trie = syllable_trie();

    for word in [
        "zhaoshangju",
        "gugeyouxiang",
        "zhonghuarenmingongheguo",
        "shuangpin",
        "xian",
        "a",
    ] {
        let bytes: Vec<u8> = word.bytes().map(|b| b - b'a').collect();
        for bg in [None, Some(&bin)] {
            let initial = {
                let mut dp = [(f32::INFINITY, u16::MAX, 0u8); MAX_GLIDE_LETTERS + 1];
                dp[0] = (0.0, u16::MAX, 0);
                dp
            };
            let mut dp_cached = initial;
            let mut astar_cached = (u8::MAX, false, 0.0f32);
            let mut dp_precomputed = initial;
            let mut astar_precomputed = (u8::MAX, false, 0.0f32);
            let mut phrase_cache =
                super::DecodePhraseCache::new(bg.is_some_and(|b| b.has_word_trie()));
            for len in 1..=bytes.len() {
                let old_prior = trie.extend_segmentation_prior_cached(
                    &bytes[..len],
                    &mut dp_cached,
                    bg,
                    &mut astar_cached,
                );
                let p_len = len - 1;
                let parent_dp = dp_precomputed;
                let (starts, count) = trie.collect_prior_starts(&bytes[..p_len], &parent_dp);
                let mut next_cache = astar_precomputed;
                let mut parent_incomplete_bonus = None;
                let (dp_next, new_prior) = trie.extend_segmentation_prior_from_parent(
                    &parent_dp,
                    p_len,
                    &starts[..count],
                    bytes[p_len],
                    bg,
                    &mut phrase_cache,
                    &mut parent_incomplete_bonus,
                    &mut next_cache,
                );
                dp_precomputed[len] = dp_next;
                astar_precomputed = next_cache;
                assert_eq!(
                    new_prior.to_bits(),
                    old_prior.to_bits(),
                    "预计算父节点先验必须与缓存扩展逐位一致: {word} len={len} bg={}",
                    bg.is_some()
                );
                assert_eq!(
                    dp_next.0.to_bits(),
                    dp_cached[len].0.to_bits(),
                    "dp 代价必须逐位一致: {word} len={len}"
                );
                assert_eq!(dp_next.1, dp_cached[len].1);
                assert_eq!(dp_next.2, dp_cached[len].2);
                assert_eq!(astar_precomputed.0, astar_cached.0);
                assert_eq!(astar_precomputed.1, astar_cached.1);
                assert_eq!(
                    astar_precomputed.2.to_bits(),
                    astar_cached.2.to_bits(),
                    "A* 奖励缓存必须逐位一致: {word} len={len}"
                );
            }
        }
    }
}

#[test]
fn beam_hot_path_keeps_f2_counters_conserved() {
    let _profile_guard = super::lock_glide_profile_for_test();
    let kb = keyboard();
    for word in ["shurufa", "huanying", "zhonghuarenmingongheguo"] {
        for mode in [GlideDecodeMode::Final, GlideDecodeMode::Preview] {
            let pts = stroke(word, 0.0, &[]);
            let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
            super::set_glide_profile_enabled(true);
            super::reset_glide_profile();
            let hyps = matcher.decoder.run_with_mode_and_budget(
                16,
                mode,
                None,
                std::time::Duration::from_secs(30),
                std::time::Duration::from_secs(30),
            );
            let sample = super::take_glide_profile();
            super::set_glide_profile_enabled(false);
            assert!(
                sample.beam_expand_attempts > 0,
                "Beam 尝试未记录: {word} {mode:?} {sample:?}"
            );
            assert_eq!(
                sample.beam_expand_attempts,
                sample.beam_reach_filtered
                    + sample.beam_trie_filtered
                    + sample.beam_candidate_prefixes,
                "Beam 尝试守恒失败: {word} {mode:?} {sample:?}"
            );
            let dropped_prefixes = sample.beam_prefixes_dropped_geometry
                + sample.beam_prefixes_dropped_prior
                + sample.beam_prefixes_dropped_prune
                + sample.beam_prefixes_dropped_ceiling;
            assert_eq!(
                sample.beam_candidate_prefixes,
                dropped_prefixes + sample.beam_prefixes_kept,
                "Beam 前缀淘汰守恒失败: {word} {mode:?} {sample:?}"
            );
            assert!(
                !hyps.is_empty(),
                "无损加速后仍应产出候选: {word} {mode:?}"
            );
            if mode == GlideDecodeMode::Final && word != "zhonghuarenmingongheguo" {
                assert_eq!(
                    hyps.first().map(|h| h.letters.as_str()),
                    Some(word),
                    "无噪笔画解码不得回归: {word} {mode:?}"
                );
            }
        }
    }
}

#[test]
fn decode_phrase_cache_key_round_trips_boundaries() {
    use super::{phrase_cache_key, unpack_phrase_cache_key};

    let cases: Vec<Vec<u16>> = vec![
        vec![0],
        vec![511],
        vec![0, 0],
        vec![511, 0, 1, 2, 3, 511],
        vec![0; 6],
        vec![511; 6],
        vec![1, 2, 3, 4, 5, 6],
    ];
    let mut keys = std::collections::HashSet::new();
    for ids in &cases {
        for complete in [false, true] {
            let key = phrase_cache_key(ids, complete).expect("1..=6 个合法 id 必须可编码");
            assert_ne!(key, 0, "哨兵保证键非零");
            assert!(keys.insert(key), "不同序列/结束标记不得共享键: {ids:?} {complete}");
            let (decoded, len, decoded_complete) =
                unpack_phrase_cache_key(key).expect("合法键必须可解码");
            assert_eq!(&decoded[..len], ids.as_slice());
            assert_eq!(len, ids.len());
            assert_eq!(decoded_complete, complete);
        }
    }
    assert_eq!(phrase_cache_key(&[], true), None);
    assert_eq!(phrase_cache_key(&[512], false), None);
    assert_eq!(phrase_cache_key(&[0, 512], true), None);
    assert_eq!(phrase_cache_key(&[1, 2, 3, 4, 5, 6, 7], false), None);
    assert_ne!(
        phrase_cache_key(&[0, 1], true),
        phrase_cache_key(&[0, 1], false)
    );
    assert_eq!(unpack_phrase_cache_key(0), None);
}

#[test]
fn compositional_cached_dp_matches_uncached_reference_on_skips_and_boundaries() {
    use super::compositional::InteriorDpCache;

    let kb = keyboard();
    for trace in [
        "gugeyouxiang",
        "zhaoshangyinhang",
        "kuaididanhao",
        "shuangpinyouxiang",
    ] {
        let pts = stroke(trace, 0.0, &[]);
        let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
        let count = matcher.decoder.count;
        let last = count - 1;
        let min_split = (count * 12 / 100).max(3);
        let max_split = (count * 88 / 100).min(last.saturating_sub(3));
        if min_split >= max_split || count < 56 || matcher.stroke_arc_len < 28.0 {
            continue;
        }
        let mut cum_arc = [0.0f32; MAX_SAMPLES];
        for i in 1..count {
            let a = matcher.decoder.samples_xy[i - 1];
            let b = matcher.decoder.samples_xy[i];
            cum_arc[i] =
                cum_arc[i - 1] + ((b.0 - a.0).powi(2) + (b.1 - a.1).powi(2)).sqrt();
        }
        let total_arc = cum_arc[last].max(1.0);
        let mut first_pos_after_0 = [usize::MAX; 26];
        let mut last_pos_before_last = [usize::MAX; 26];
        for letter in 0..26usize {
            if let Some(&idx) = matcher.decoder.reach[letter].iter().find(|&&j| j > 0) {
                first_pos_after_0[letter] = idx;
            }
            if let Some(&idx) = matcher.decoder.reach[letter].iter().rev().find(|&&j| j < last) {
                last_pos_before_last[letter] = idx;
            }
        }
        let absent = (0..26usize)
            .find(|&letter| matcher.decoder.reach[letter].is_empty())
            .map(|letter| char::from(b'a' + letter as u8))
            .unwrap_or('z');
        let anchored_last = (0..26usize)
            .find(|&letter| matcher.decoder.reach[letter].last() == Some(&last))
            .map(|letter| char::from(b'a' + letter as u8))
            .unwrap_or('g');
        let mut prefix_words: Vec<String> = vec![
            "guge".to_owned(),
            "gugeyou".to_owned(),
            "gugeyouxiang".to_owned(),
            "gugeyouxia".to_owned(),
            "gugeyouxiang".to_owned(),
            format!("g{absent}uge"),
            format!("gu{absent}ge"),
            format!("g{absent}u{absent}ge"),
            format!("g{absent}u{absent}g{absent}e"),
            format!("gugey{absent}ou"),
            format!("gugey{absent}{absent}u"),
            format!("gug{absent}u{absent}e"),
        ];
        let mut suffix_words: Vec<String> = vec![
            "youxiang".to_owned(),
            "xiang".to_owned(),
            "gugeyouxiang".to_owned(),
            "kuaididanhao".to_owned(),
            format!("you{absent}xiang"),
            format!("you{absent}xia{absent}ng"),
            format!("{anchored_last}{absent}ouxiang"),
            format!("yo{absent}xiang"),
            format!("y{absent}{absent}xiang"),
            format!("youx{absent}a{absent}ng"),
        ];
        if anchored_last != 'g' {
            suffix_words.push(format!("{anchored_last}ouxiang"));
            suffix_words.push("gugeyouxiang".replace('g', &anchored_last.to_string()));
        }
        prefix_words.shrink_to_fit();
        suffix_words.shrink_to_fit();

        let prefix_bounds =
            matcher.compute_step_bounds(1, max_split.saturating_sub(1), min_split, max_split);
        let suffix_bounds =
            matcher.compute_step_bounds(min_split + 1, last.saturating_sub(1), min_split, max_split);
        let mut prefix_cache = InteriorDpCache::new();
        let mut suffix_cache = InteriorDpCache::new();
        let mut rows = [[f32::INFINITY; MAX_SAMPLES]; 2];
        let mut prefix_cases = 0usize;
        let mut suffix_cases = 0usize;

        for first in 0..26usize {
            if matcher.decoder.reach[first].first() != Some(&0) {
                continue;
            }
            if !prefix_cache.reset_forward(&matcher.decoder, first) {
                continue;
            }
            let first_char = char::from(b'a' + first as u8);
            for word in prefix_words.iter().filter(|w| w.starts_with(first_char)) {
                for max_end_at in min_split..=max_split {
                    let cached = matcher.score_prefix_to_interior_cached_for_test(
                        word.as_bytes(),
                        min_split,
                        max_end_at,
                        max_split,
                        &cum_arc,
                        &mut rows,
                        &first_pos_after_0,
                        &mut prefix_cache,
                        &prefix_bounds,
                        &[f32::INFINITY; 5],
                        0.0,
                    );
                    let uncached =
                        matcher.score_prefix_to_interior(word, min_split, max_end_at, &cum_arc);
                    match (cached, uncached) {
                        (Some((pa, ca)), Some((pb, cb))) => {
                            assert_eq!(pa, pb, "prefix pos mismatch trace={trace} word={word} end={max_end_at}");
                            assert_eq!(
                                ca.to_bits(),
                                cb.to_bits(),
                                "prefix cost mismatch trace={trace} word={word} end={max_end_at}"
                            );
                        }
                        (None, None) => {}
                        (a, b) => panic!(
                            "prefix cached/uncached mismatch trace={trace} word={word} max_end_at={max_end_at}: {a:?} vs {b:?}"
                        ),
                    }
                    prefix_cases += 1;
                }
            }
        }

        for last_letter in 0..26usize {
            if matcher.decoder.reach[last_letter].last() != Some(&last) {
                continue;
            }
            if !suffix_cache.reset_suffix(&matcher.decoder, last_letter, last) {
                continue;
            }
            let last_char = char::from(b'a' + last_letter as u8);
            for word in suffix_words.iter().filter(|w| w.ends_with(last_char)) {
                for min_start_at in min_split..=max_split {
                    let cached = matcher.score_suffix_from_interior_cached_for_test(
                        word.as_bytes(),
                        min_start_at,
                        max_split,
                        min_split,
                        &cum_arc,
                        total_arc,
                        &mut rows,
                        &last_pos_before_last,
                        &mut suffix_cache,
                        &suffix_bounds,
                        &[f32::INFINITY; 5],
                        0.0,
                    );
                    let uncached = matcher.score_suffix_from_interior(
                        word,
                        min_start_at,
                        max_split,
                        &cum_arc,
                        total_arc,
                    );
                    match (cached, uncached) {
                        (Some((pa, ca)), Some((pb, cb))) => {
                            assert_eq!(pa, pb, "suffix pos mismatch trace={trace} word={word} start={min_start_at}");
                            assert_eq!(
                                ca.to_bits(),
                                cb.to_bits(),
                                "suffix cost mismatch trace={trace} word={word} start={min_start_at}"
                            );
                        }
                        (None, None) => {}
                        (a, b) => panic!(
                            "suffix cached/uncached mismatch trace={trace} word={word} min_start_at={min_start_at}: {a:?} vs {b:?}"
                        ),
                    }
                    suffix_cases += 1;
                }
            }
        }
        assert!(prefix_cases > 0 || suffix_cases > 0);
    }
}

#[test]
fn compositional_cached_pruned_matches_uncached_reference_bit_exact() {
    let kb = keyboard();
    let dir = tempfile::tempdir().expect("tempdir");
    let py_path = dir.path().join("pinyin.db");
    let bin_path = dir.path().join("msime-glide.bin");
    {
        let conn = rusqlite::Connection::open(&py_path).expect("open sqlite");
        let syllables = [
            "gu", "ge", "ga", "gai", "gan", "gao", "gou", "guo", "gui", "ya", "ye", "yi",
            "yo", "yong", "you", "yu", "yuan", "yue", "yun", "wo", "wa", "wai", "wan", "wang",
            "wei", "wen", "wu", "xi", "xia", "xian", "xiang", "xiao", "xie", "xin", "xing",
            "xiu", "xu", "na", "nai", "nan", "nao", "ne", "ni", "nian", "niao", "ning", "niu",
            "nong", "nu", "nuo", "o", "ou", "e", "a", "ai", "an", "ang", "en", "eng", "er",
            "kuai", "di", "dan", "hao", "zhao", "shang", "yin", "hang", "zao", "ming", "tian",
            "jian", "shuang", "pin", "zai", "ma", "qu", "de", "le", "shi", "zhong", "guo",
            "jing", "hai", "bei", "lu", "lv", "lve", "nve", "nuan",
        ];
        let mut sql = String::from(
            "CREATE TABLE tbl_2_a (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             CREATE TABLE tbl_4_a (key TEXT, jp TEXT, value TEXT, weight INTEGER);
             INSERT INTO tbl_2_a VALUES ('gu''ge', 'gg', '谷歌', 9000000);
             INSERT INTO tbl_2_a VALUES ('you''xiang', 'yx', '邮箱', 9000000);
             INSERT INTO tbl_2_a VALUES ('kuai''di', 'kd', '快递', 9000000);
             INSERT INTO tbl_2_a VALUES ('dan''hao', 'dh', '单号', 9000000);
             INSERT INTO tbl_2_a VALUES ('zhao''shang', 'zs', '招商', 9000000);
             INSERT INTO tbl_2_a VALUES ('yin''hang', 'yh', '银行', 9000000);
             INSERT INTO tbl_2_a VALUES ('zao''shang', 'zs', '早上', 9000000);
             INSERT INTO tbl_4_a VALUES ('gu''ge''you''xiang', 'ggyx', '谷歌邮箱', 3000000);
             INSERT INTO tbl_4_a VALUES ('kuai''di''dan''hao', 'kddh', '快递单号', 3000000);
             INSERT INTO tbl_4_a VALUES ('zhao''shang''yin''hang', 'zsyh', '招商银行', 3000000);",
        );
        let mut weight = 900_000i64;
        for first in &syllables {
            for second in &syllables {
                weight -= 1;
                if weight <= 0 {
                    break;
                }
                sql.push_str(&format!(
                    "INSERT INTO tbl_2_a VALUES ('{}''{}', '', '', {});\n",
                    first, second, weight
                ));
            }
        }
        conn.execute_batch(&sql).expect("seed rich sqlite");
    }
    build_glide_lexicon_bin(&py_path, None, &bin_path).expect("build glide bin");
    let bin = GlideLexiconBin::load(&bin_path).expect("load glide bin");

    let mut saw_nonempty = false;
    let mut saw_bucket_full = false;
    let mut saw_cutoff_prune = false;
    let mut saw_partial_cache = false;
    let mut saw_direct_final = false;
    for trace in [
        "gugeyouxiang",
        "kuaididanhao",
        "zhaoshangyinhang",
        "zaoshanghao",
        "shuangpinyouxiang",
    ] {
        for pts in [
            stroke(trace, 0.0, &[]),
            stroke(trace, 0.12, &[1, 3]),
            human_curved_stroke(trace, 0.4, 0.16, 0.12),
        ] {
            let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
            if matcher.decoder.count < 56 || matcher.stroke_arc_len < 28.0 {
                continue;
            }
            for limit in [1usize, 4, 16] {
                for cutoff in [f32::INFINITY, 1e6f32, 12.0f32] {
                    super::compositional::reset_compositional_prune_stats_for_test();
                    let optimized = matcher.score_compositional_two_part(
                        &bin,
                        limit,
                        GlideDecodeMode::Final,
                        cutoff,
                    );
                    let (full_buckets, cutoff_prunes, partial_cache, direct_final) =
                        super::compositional::compositional_prune_stats_for_test();
                    saw_bucket_full |= full_buckets > 0;
                    saw_cutoff_prune |= cutoff_prunes > 0;
                    saw_partial_cache |= partial_cache > 0;
                    saw_direct_final |= direct_final > 0;
                    let reference = matcher.score_compositional_two_part_reference(
                        &bin,
                        limit,
                        GlideDecodeMode::Final,
                        cutoff,
                    );
                    if !reference.is_empty() {
                        saw_nonempty = true;
                    }
                    assert_eq!(
                        optimized.len(),
                        reference.len(),
                        "trace={trace} limit={limit} cutoff={cutoff}: 候选数量不一致\nopt={optimized:?}\nref={reference:?}"
                    );
                    for (a, b) in optimized.iter().zip(&reference) {
                        assert_eq!(
                            a.letters, b.letters,
                            "trace={trace} limit={limit} cutoff={cutoff}: 候选顺序/读音不一致"
                        );
                        assert_eq!(
                            a.cost.to_bits(),
                            b.cost.to_bits(),
                            "trace={trace} limit={limit} cutoff={cutoff} word={}: 代价必须逐位一致",
                            a.letters
                        );
                    }
                }
            }
        }
    }
    assert!(saw_nonempty, "富词库长轨迹应至少产生一个组合词候选");
    assert!(saw_bucket_full, "富词库长轨迹应覆盖逐词分带满窗的剪枝启用路径");
    assert!(saw_cutoff_prune, "富词库长轨迹应覆盖分带下界剪枝实际命中");
    assert!(saw_partial_cache, "长词应覆盖部分缓存命中保留最深有效节点路径");
    assert!(saw_direct_final, "短词应覆盖缓存直读融合末步路径");
}

#[test]
fn compositional_fused_final_step_and_legal_arc_intervals_match_reference() {
    use super::compositional::{
        prefix_legal_split_interval, suffix_legal_split_interval,
    };

    let kb = keyboard();
    let mut state = 0x1357_9bdf_2468_ace0u64;
    for trace in ["gugeyouxiang", "zhaoshangyinhang", "shuangpin"] {
        for pts in [
            stroke(trace, 0.0, &[]),
            human_curved_stroke(trace, 0.4, 0.18, 0.12),
        ] {
            let matcher = GlideMatcher::new(&kb, &pts).expect("matcher");
            let count = matcher.decoder.count;
            let last = count - 1;
            let min_split = (count * 12 / 100).max(3);
            let max_split = (count * 88 / 100).min(last.saturating_sub(3));
            if min_split >= max_split {
                continue;
            }
            let mut cum_arc = [0.0f32; MAX_SAMPLES];
            for i in 1..count {
                let a = matcher.decoder.samples_xy[i - 1];
                let b = matcher.decoder.samples_xy[i];
                cum_arc[i] = cum_arc[i - 1]
                    + ((b.0 - a.0).powi(2) + (b.1 - a.1).powi(2)).sqrt();
            }
            let total_arc = cum_arc[last].max(1.0);

            // 合法切点区间二分实现与逐点暴力扫描完全一致。
            for step in 0..64usize {
                state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let word_arc = 0.4 + (state >> 40) as f32 / (1u64 << 24) as f32 * 12.0;
                let expected_prefix: Vec<usize> = (min_split..=max_split)
                    .filter(|&at| {
                        let ratio = word_arc / cum_arc[at].max(0.5);
                        (0.60..=2.80).contains(&ratio)
                    })
                    .collect();
                let got_prefix = prefix_legal_split_interval(
                    word_arc,
                    min_split,
                    max_split,
                    &cum_arc,
                );
                match (expected_prefix.first(), expected_prefix.last()) {
                    (Some(&lo), Some(&hi)) => {
                        assert_eq!(got_prefix, Some((lo, hi)), "step={step} trace={trace}")
                    }
                    _ => assert!(got_prefix.is_none(), "step={step} trace={trace}"),
                }
                let expected_suffix: Vec<usize> = (min_split..=max_split)
                    .filter(|&at| {
                        let ratio = word_arc / (total_arc - cum_arc[at]).max(0.5);
                        (0.60..=2.80).contains(&ratio)
                    })
                    .collect();
                let got_suffix = suffix_legal_split_interval(
                    word_arc,
                    min_split,
                    max_split,
                    total_arc,
                    &cum_arc,
                );
                match (expected_suffix.first(), expected_suffix.last()) {
                    (Some(&lo), Some(&hi)) => {
                        assert_eq!(got_suffix, Some((lo, hi)), "step={step} trace={trace}")
                    }
                    _ => assert!(got_suffix.is_none(), "step={step} trace={trace}"),
                }
            }

            // 融合末步 vs 原两趟参考：随机上一层代价（含 INF 与等代价）逐位对比。
            let mut prev = [f32::INFINITY; MAX_SAMPLES];
            for step in 0..24usize {
                state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                for slot in &mut prev {
                    *slot = f32::INFINITY;
                }
                for letter in 0..26usize {
                    if let Some(align) = matcher.decoder.align[letter].as_ref() {
                        for &at in &matcher.decoder.reach[letter] {
                            if (state >> (at % 32)) & 1 == 0 {
                                prev[at] = (state >> 33) as f32 / (1u64 << 20) as f32
                                    + align[at]
                                    + (step % 3) as f32 * 0.25;
                            }
                        }
                    }
                }
                state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let from = (state >> 8) as usize % 26;
                let end_letter = (state >> 16) as usize % 26;
                let start_letter = (state >> 24) as usize % 26;
                let to = (state >> 32) as usize % 26;
                let min_start_at = min_split + step % (max_split - min_split + 1);
                let max_end_at = min_split + step % (max_split - min_split + 1);
                let word_arc = 1.0 + (state >> 40) as f32 / (1u64 << 24) as f32 * 6.0;
                let (fused_p, ref_p) = matcher.prefix_final_fused_vs_reference_for_test(
                    from,
                    end_letter,
                    word_arc,
                    min_split,
                    max_end_at,
                    &cum_arc,
                    &prev,
                );
                assert_eq!(
                    fused_p.map(|(p, c)| (p, c.to_bits())),
                    ref_p.map(|(p, c)| (p, c.to_bits())),
                    "prefix fused final mismatch trace={trace} step={step}"
                );
                let (fused_s, ref_s) = matcher.suffix_final_fused_vs_reference_for_test(
                    start_letter,
                    to,
                    word_arc,
                    min_start_at,
                    max_split,
                    total_arc,
                    &cum_arc,
                    &prev,
                );
                assert_eq!(
                    fused_s.map(|(p, c)| (p, c.to_bits())),
                    ref_s.map(|(p, c)| (p, c.to_bits())),
                    "suffix fused final mismatch trace={trace} step={step}"
                );
            }
        }
    }
}
