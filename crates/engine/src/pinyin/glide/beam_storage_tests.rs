use super::{prune, BeamPrefix, Prefix, PruneScratch, MAX_SAMPLES};

fn beam_prefix(label: u8, prior: f32, costs: &[(usize, f32)]) -> BeamPrefix {
    let mut prefix = Prefix::empty();
    prefix.letters[0] = label;
    prefix.letters_len = 1;
    prefix.prior = prior;
    prefix.costs = costs.to_vec();
    Box::new(prefix)
}

fn labels(prefixes: &[BeamPrefix]) -> Vec<u8> {
    prefixes.iter().map(|prefix| prefix.letters[0]).collect()
}

fn costs(prefix: &Prefix) -> &[(usize, f32)] {
    &prefix.costs
}

#[test]
fn prune_mixes_kept_and_dropped_and_keeps_survivor_order() {
    // 采样点 0 上的最便宜项是 p0（0.0）与 p2 的第 0 项（0.2）；采样点 1 上只有 p3。
    let p0 = beam_prefix(b'a', 0.0, &[(0, 0.0)]);
    let p1 = beam_prefix(b'b', 0.0, &[(0, 100.0)]);
    let p2 = beam_prefix(b'c', 0.0, &[(0, 0.2), (1, 50.0)]);
    let p3 = beam_prefix(b'd', 0.0, &[(1, 0.1)]);
    let p4 = beam_prefix(b'e', 10.0, &[(0, 100.0)]);
    let mut prefixes = vec![p0, p1, p2, p3, p4];
    let mut scratch = PruneScratch::new(2);
    let mut recycled = Vec::new();

    prune(&mut prefixes, &mut scratch, &mut recycled, 2, 1.0);

    // 幸存者按原顺序压缩到前面，p2 只保留进入 beam 的第 0 项。
    assert_eq!(labels(&prefixes), vec![b'a', b'c', b'd']);
    assert_eq!(costs(&prefixes[0]), vec![(0, 0.0)]);
    assert_eq!(costs(&prefixes[1]), vec![(0, 0.2)]);
    assert_eq!(costs(&prefixes[2]), vec![(1, 0.1)]);
    // 淘汰者全部回收，且保持原来的相对顺序。
    assert_eq!(labels(&recycled), vec![b'b', b'e']);
}

#[test]
fn prune_handles_cost_entry_bit_127() {
    // 第 127 项是唯一最便宜的项：位图必须能置上 `1 << 127` 且 `retain` 保留下标 127 之后的那一项。
    let mut entries: Vec<(usize, f32)> = (0..MAX_SAMPLES - 1).map(|_| (0, 1.0)).collect();
    entries.push((0, 0.0));
    assert_eq!(entries.len(), MAX_SAMPLES);
    let mut prefixes = vec![beam_prefix(b'x', 0.0, &entries)];
    let mut scratch = PruneScratch::new(1);
    let mut recycled = Vec::new();

    prune(&mut prefixes, &mut scratch, &mut recycled, 1, 0.5);

    assert_eq!(labels(&prefixes), vec![b'x']);
    assert_eq!(prefixes[0].costs, vec![(0, 0.0)]);
    assert!(recycled.is_empty());

    // 不截断令牌时，第 127 位同样要能被置位保留。
    let mut prefixes = vec![beam_prefix(b'y', 0.0, &entries)];
    prune(&mut prefixes, &mut scratch, &mut recycled, MAX_SAMPLES, 0.5);
    assert_eq!(labels(&prefixes), vec![b'y']);
    assert_eq!(prefixes[0].costs, vec![(0, 0.0)]);
    assert!(recycled.is_empty());
}

#[test]
fn prune_recycles_repeatedly_and_appends_in_order() {
    let mut scratch = PruneScratch::new(1);
    let mut recycled = vec![beam_prefix(b'z', 0.0, &[(0, 0.0)])];

    let mut first = vec![
        beam_prefix(b'a', 0.0, &[(0, 0.0)]),
        beam_prefix(b'b', 0.0, &[(0, 100.0)]),
        beam_prefix(b'd', 0.0, &[(0, 101.0)]),
    ];
    prune(&mut first, &mut scratch, &mut recycled, 1, 1.0);
    assert_eq!(labels(&first), vec![b'a']);
    // 原有回收项保留在前，新淘汰者按原顺序追加。
    assert_eq!(labels(&recycled), vec![b'z', b'b', b'd']);

    // 复用对象再次参与剪枝：原 `b` 带旧 costs 直接淘汰，`e` 保留。
    let mut reused = recycled.pop().expect("recycled prefix");
    reused.costs.clear();
    reused.letters[0] = b'e';
    reused.prior = 0.0;
    reused.costs.push((0, 0.0));
    let mut second = vec![
        recycled.pop().expect("recycled prefix"),
        reused,
        beam_prefix(b'f', 0.0, &[(0, 100.0)]),
    ];
    prune(&mut second, &mut scratch, &mut recycled, 1, 1.0);
    assert_eq!(labels(&second), vec![b'e']);
    assert_eq!(second[0].costs, vec![(0, 0.0)]);
    // 回收顺序不保证，只核对淘汰者集合及数量。
    assert_eq!(recycled.len(), 3);
    let mut recycled_labels = labels(&recycled);
    recycled_labels.sort_unstable();
    assert_eq!(recycled_labels, vec![b'b', b'f', b'z']);
}
