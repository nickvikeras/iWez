use iwez_proto::golden::{self, valid_cases};
use iwez_proto::*;
use std::collections::{BTreeMap, BTreeSet};

#[test]
fn golden_output_is_deterministic_and_names_are_unique() {
    let a = golden::files();
    let b = golden::files();
    assert_eq!(a, b);
    let mut names: Vec<&str> = a.iter().map(|(n, _)| n.as_str()).collect();
    names.sort_unstable();
    names.dedup();
    assert_eq!(names.len(), a.len());
}

#[test]
fn golden_cases_cover_every_enumerated_value() {
    let cases = valid_cases();
    let frames: Vec<&PaneFrame> = cases.iter().map(|c| &c.frame).collect();
    let runs: Vec<&Run> = frames
        .iter()
        .flat_map(|f| &f.rows_data)
        .flat_map(|r| &r.runs)
        .collect();
    for shape in 0..=CURSOR_SHAPE_MAX {
        assert!(
            frames.iter().any(|f| f.cursor_shape == shape),
            "cursor_shape {shape}"
        );
    }
    for mode in [MODE_MOUSE_GRABBED, MODE_REVERSE_VIDEO] {
        assert!(
            frames.iter().any(|f| f.mode_bits & mode != 0),
            "mode {mode}"
        );
    }
    for bit in [
        ROW_WRAPPED,
        ROW_DOUBLE_WIDTH,
        ROW_DOUBLE_HEIGHT_TOP,
        ROW_DOUBLE_HEIGHT_BOTTOM,
    ] {
        assert!(
            frames
                .iter()
                .flat_map(|f| &f.rows_data)
                .any(|r| r.bits & bit != 0),
            "row bit {bit}"
        );
    }
    for u in 0..=5u16 {
        assert!(
            runs.iter()
                .any(|r| (r.attrs & ATTR_UNDERLINE_MASK) >> ATTR_UNDERLINE_SHIFT == u),
            "underline {u}"
        );
    }
    for b in 0..=2u16 {
        assert!(
            runs.iter()
                .any(|r| (r.attrs & ATTR_BLINK_MASK) >> ATTR_BLINK_SHIFT == b),
            "blink {b}"
        );
    }
    for bit in 0..14 {
        assert!(
            runs.iter().any(|r| r.attrs & (1 << bit) != 0),
            "attr bit {bit}"
        );
    }
    for kind in 0..=2u32 {
        let has = |c: u32| {
            if kind == 0 {
                c == COLOR_DEFAULT
            } else {
                c >> 24 == kind
            }
        };
        assert!(
            runs.iter().any(|r| has(r.fg))
                && runs.iter().any(|r| has(r.bg))
                && runs.iter().any(|r| has(r.ul_color)),
            "color kind {kind}"
        );
    }
    for flag in [FRAME_FULL, FRAME_TEXT_ONLY, FRAME_SCROLLBACK] {
        assert!(frames.iter().any(|f| f.flags & flag != 0), "flag {flag}");
    }
    assert!(
        frames
            .iter()
            .any(|f| f.flags & FRAME_FULL == 0 && !f.invalidations.is_empty()),
        "delta with invalidations"
    );
    assert!(
        runs.iter().any(|r| r
            .clusters
            .as_ref()
            .is_some_and(|c| c.iter().any(|&l| l > 4))),
        "multi-scalar cluster"
    );
    assert!(runs.iter().any(|r| r.link != 0));
    assert!(frames.iter().any(|f| f.rows_data.iter().any(|r| r.row < 0)));
}

fn put(buf: &mut [u8], at: usize, bytes: &[u8]) {
    buf[at..at + bytes.len()].copy_from_slice(bytes);
}

/// Bytes assembled by offset, independent of `encode`: header, one invalidation, one row
/// holding a plain run and a clusters run.
fn hand_assembled() -> Vec<u8> {
    let text = "ab👍🏽";
    let mut b = vec![0u8; 60 + 16 + 2 + 8 + 1 + 4 + text.len() + 2 + 22 + 22 + 2 + 1];
    put(&mut b, 0, &0x0102_0304_0506_0708u64.to_le_bytes()); // pane
    put(&mut b, 8, &0x1122_3344u32.to_le_bytes()); // seq
    b[12] = FRAME_FULL | FRAME_SCROLLBACK; // flags
    put(&mut b, 13, &132u16.to_le_bytes()); // cols
    put(&mut b, 15, &43u16.to_le_bytes()); // rows
    put(&mut b, 17, &(-77i64).to_le_bytes()); // top
    put(&mut b, 25, &9u16.to_le_bytes()); // cursor_x
    put(&mut b, 27, &(-70i64).to_le_bytes()); // cursor_row
    b[35] = 1; // cursor_visible
    b[36] = 5; // cursor_shape
    b[37] = MODE_REVERSE_VIDEO; // mode_bits
    put(&mut b, 38, &0xdead_beefu32.to_le_bytes()); // layout_epoch
    put(&mut b, 42, &(-4096i64).to_le_bytes()); // scrollback_top
    put(&mut b, 50, &0x0a0b_0c0d_0e0f_1011u64.to_le_bytes()); // input_serial
    put(&mut b, 58, &1u16.to_le_bytes()); // n_inval
    put(&mut b, 60, &(-100i64).to_le_bytes());
    put(&mut b, 68, &(-90i64).to_le_bytes());
    put(&mut b, 76, &1u16.to_le_bytes()); // n_rows
    put(&mut b, 78, &(-77i64).to_le_bytes()); // row
    b[86] = ROW_WRAPPED; // row_bits
    put(&mut b, 87, &(text.len() as u32).to_le_bytes());
    put(&mut b, 91, text.as_bytes());
    let mut at = 91 + text.len();
    put(&mut b, at, &2u16.to_le_bytes()); // n_runs
    at += 2;
    // run 1: "ab"
    put(&mut b, at, &2u16.to_le_bytes());
    put(&mut b, at + 2, &2u16.to_le_bytes());
    put(&mut b, at + 4, &color_index(3).to_le_bytes());
    put(&mut b, at + 8, &color_rgb(1, 2, 3).to_le_bytes());
    put(&mut b, at + 12, &0u32.to_le_bytes());
    put(
        &mut b,
        at + 16,
        &(ATTR_BOLD | 2 << ATTR_UNDERLINE_SHIFT).to_le_bytes(),
    );
    put(&mut b, at + 18, &7u16.to_le_bytes());
    at += 20;
    // run 2: one wide cluster
    put(&mut b, at, &8u16.to_le_bytes());
    put(&mut b, at + 2, &2u16.to_le_bytes());
    put(&mut b, at + 4, &0u32.to_le_bytes());
    put(&mut b, at + 8, &0u32.to_le_bytes());
    put(&mut b, at + 12, &color_rgb(9, 8, 7).to_le_bytes());
    put(&mut b, at + 16, &(ATTR_WIDE | ATTR_CLUSTERS).to_le_bytes());
    put(&mut b, at + 18, &0u16.to_le_bytes());
    put(&mut b, at + 20, &1u16.to_le_bytes());
    b[at + 22] = 8;
    b.truncate(at + 23);
    b
}

#[test]
fn decode_reads_each_field_at_its_offset() {
    let bytes = hand_assembled();
    let f = PaneFrame::decode(&bytes).unwrap();
    assert_eq!(f.pane, 0x0102_0304_0506_0708);
    assert_eq!(f.seq, 0x1122_3344);
    assert_eq!(f.flags, FRAME_FULL | FRAME_SCROLLBACK);
    assert_eq!((f.cols, f.rows), (132, 43));
    assert_eq!(f.top, -77);
    assert_eq!(f.cursor_x, 9);
    assert_eq!(f.cursor_row, -70);
    assert!(f.cursor_visible);
    assert_eq!(f.cursor_shape, 5);
    assert_eq!(f.mode_bits, MODE_REVERSE_VIDEO);
    assert_eq!(f.layout_epoch, 0xdead_beef);
    assert_eq!(f.scrollback_top, -4096);
    assert_eq!(f.input_serial, 0x0a0b_0c0d_0e0f_1011);
    assert_eq!(
        f.invalidations,
        vec![RowRange {
            start: -100,
            end: -90
        }]
    );
    assert_eq!(f.rows_data.len(), 1);
    let row = &f.rows_data[0];
    assert_eq!(
        (row.row, row.bits, row.text.as_str()),
        (-77, ROW_WRAPPED, "ab👍🏽")
    );
    assert_eq!(
        row.runs,
        vec![
            Run {
                bytes: 2,
                cols: 2,
                fg: 0x0100_0003,
                bg: 0x0201_0203,
                ul_color: 0,
                attrs: ATTR_BOLD | 2 << ATTR_UNDERLINE_SHIFT,
                link: 7,
                clusters: None,
            },
            Run {
                bytes: 8,
                cols: 2,
                fg: 0,
                bg: 0,
                ul_color: 0x0209_0807,
                attrs: ATTR_WIDE | ATTR_CLUSTERS,
                link: 0,
                clusters: Some(vec![8]),
            },
        ]
    );
    assert_eq!(row.run_cells(), vec![vec!["a", "b"], vec!["👍🏽"]]);
    assert_eq!(f.encode(), bytes, "encode writes the same offsets");
}

#[test]
fn text_only_rows_have_no_run_fields() {
    let mut f = valid_cases().remove(0).frame;
    f.flags |= FRAME_TEXT_ONLY;
    let bytes = f.encode();
    let expected_len: usize = 60
        + f.rows_data
            .iter()
            .map(|r| 8 + 1 + 4 + r.text.len())
            .sum::<usize>()
        + 2;
    assert_eq!(bytes.len(), expected_len);
    let decoded = PaneFrame::decode(&bytes).unwrap();
    assert!(decoded.rows_data.iter().all(|r| r.runs.is_empty()));
    assert_eq!(
        decoded
            .rows_data
            .iter()
            .map(|r| &r.text)
            .collect::<Vec<_>>(),
        f.rows_data.iter().map(|r| &r.text).collect::<Vec<_>>()
    );
}

#[test]
fn every_proper_prefix_is_truncated() {
    for case in valid_cases() {
        let bytes = case.frame.encode();
        for len in 0..bytes.len() {
            assert_eq!(
                PaneFrame::decode(&bytes[..len]),
                Err(DecodeError::Truncated),
                "{} prefix {len}",
                case.name
            );
        }
    }
}

#[test]
fn color_helpers_use_the_documented_encoding() {
    assert_eq!(color_index(0), 0x0100_0000);
    assert_eq!(color_index(255), 0x0100_00ff);
    assert_eq!(color_rgb(0x12, 0x34, 0x56), 0x0212_3456);
    assert_eq!(color_rgb(0, 0, 0), 0x0200_0000);
    assert_ne!(color_rgb(0, 0, 0), COLOR_DEFAULT);
}

// ---------------------------------------------------------------- absorb

fn frame(flags: u8, epoch: u32, top: i64, rows: u16, seq: u32) -> PaneFrame {
    PaneFrame {
        pane: 1,
        seq,
        flags,
        cols: 10,
        rows,
        top,
        cursor_x: seq as u16,
        cursor_row: top,
        cursor_visible: true,
        cursor_shape: 0,
        mode_bits: 0,
        layout_epoch: epoch,
        scrollback_top: 0,
        input_serial: seq as u64,
        invalidations: Vec::new(),
        rows_data: Vec::new(),
    }
}

fn line(row: i64, text: &str) -> Row {
    let runs = if text.is_empty() {
        Vec::new()
    } else {
        vec![Run {
            bytes: text.len() as u16,
            cols: text.len() as u16,
            fg: 0,
            bg: 0,
            ul_color: 0,
            attrs: 0,
            link: 0,
            clusters: None,
        }]
    };
    Row {
        row,
        bits: 0,
        text: text.into(),
        runs,
        images: Vec::new(),
    }
}

fn rows_of(f: &PaneFrame) -> Vec<(i64, &str)> {
    f.rows_data
        .iter()
        .map(|r| (r.row, r.text.as_str()))
        .collect()
}

#[test]
fn absorb_delta_into_delta_unions_rows_and_newer_wins() {
    let mut older = frame(0, 3, 0, 5, 1);
    older.rows_data = vec![line(3, "old3"), line(1, "old1")];
    let mut newer = frame(0, 3, 0, 5, 2);
    newer.rows_data = vec![line(3, "new3"), line(2, "new2")];
    older.absorb(newer);
    assert_eq!(rows_of(&older), vec![(1, "old1"), (2, "new2"), (3, "new3")]);
    assert_eq!(
        (older.seq, older.cursor_x, older.input_serial, older.flags),
        (2, 2, 2, 0)
    );
    assert_eq!(PaneFrame::decode(&older.encode()).unwrap(), older);
}

#[test]
fn absorb_drops_older_rows_inside_newer_invalidations() {
    let mut older = frame(0, 3, 0, 20, 1);
    older.invalidations = vec![RowRange { start: 0, end: 1 }];
    older.rows_data = vec![
        line(2, "keep"),
        line(5, "gone"),
        line(6, "edge"),
        line(9, "stale"),
    ];
    let mut newer = frame(0, 3, 0, 20, 2);
    newer.invalidations = vec![
        RowRange { start: 4, end: 6 },
        RowRange { start: 9, end: 10 },
    ];
    newer.rows_data = vec![line(4, "fresh")];
    older.absorb(newer);
    // Row 6 sits on the exclusive end of [4, 6) and survives; newer's own row 4 is kept.
    assert_eq!(
        rows_of(&older),
        vec![(2, "keep"), (4, "fresh"), (6, "edge")]
    );
    assert_eq!(
        older.invalidations,
        vec![
            RowRange { start: 0, end: 1 },
            RowRange { start: 4, end: 6 },
            RowRange { start: 9, end: 10 }
        ]
    );
}

/// What the client (`PaneRowStore.apply`) does with a live frame of its cached epoch:
/// invalidations drop their ranges, a FULL frame drops the viewport rows it does not carry and
/// every row below the viewport, the frame's rows land, and rows above `scrollback_top` go.
fn apply_live(cache: &mut BTreeMap<i64, Row>, f: &PaneFrame) {
    for range in &f.invalidations {
        cache.retain(|&row, _| !range.contains(row));
    }
    if f.flags & FRAME_FULL != 0 {
        let end = f.top.saturating_add(f.rows as i64);
        let carried: BTreeSet<i64> = f.rows_data.iter().map(|r| r.row).collect();
        cache.retain(|&row, _| row < f.top || (row < end && carried.contains(&row)));
    }
    for row in &f.rows_data {
        if row.row >= f.scrollback_top {
            cache.insert(row.row, row.clone());
        }
    }
    cache.retain(|&row, _| row >= f.scrollback_top);
}

/// Applies `frames` to `cache` one by one and, separately, as one `absorb` merge. The merge may
/// leave holes but never a row the one-by-one client lacks or holds differently, and it shows
/// the last viewport exactly. Returns the merged frame.
fn check_merge(cache: &BTreeMap<i64, Row>, frames: Vec<PaneFrame>) -> PaneFrame {
    let mut one_by_one = cache.clone();
    for f in &frames {
        apply_live(&mut one_by_one, f);
    }
    let mut frames = frames.into_iter();
    let mut merged = frames.next().expect("at least one frame");
    for f in frames {
        merged.absorb(f);
    }
    assert_eq!(PaneFrame::decode(&merged.encode()).unwrap(), merged);
    let mut at_once = cache.clone();
    apply_live(&mut at_once, &merged);
    for (row, content) in &at_once {
        assert_eq!(one_by_one.get(row), Some(content), "row {row} after the merge");
    }
    for row in merged.top..merged.top + merged.rows as i64 {
        assert_eq!(at_once.get(&row), one_by_one.get(&row), "viewport row {row}");
    }
    merged
}

fn cache_of(rows: impl IntoIterator<Item = (i64, &'static str)>) -> BTreeMap<i64, Row> {
    rows.into_iter().map(|(r, t)| (r, line(r, t))).collect()
}

#[test]
fn absorb_full_newer_replaces_the_viewport_and_keeps_rows_above() {
    let mut older = frame(0, 3, 10, 3, 1);
    older.invalidations = vec![RowRange { start: 2, end: 4 }];
    older.rows_data = vec![line(8, "gone"), line(9, "above"), line(11, "old11")];
    let mut newer = frame(FRAME_FULL, 3, 10, 3, 2);
    newer.invalidations = vec![RowRange { start: 8, end: 9 }];
    newer.rows_data = vec![line(10, "a"), line(11, "b"), line(12, "c")];
    let cache = cache_of([(2, "x"), (3, "x"), (8, "x"), (9, "x"), (10, "x")]);
    let merged = check_merge(&cache, vec![older, newer]);
    assert_eq!((merged.seq, merged.flags, merged.top), (2, FRAME_FULL, 10));
    assert_eq!(
        merged.invalidations,
        vec![RowRange { start: 2, end: 4 }, RowRange { start: 8, end: 9 }]
    );
    assert_eq!(
        rows_of(&merged),
        vec![(9, "above"), (10, "a"), (11, "b"), (12, "c")]
    );
}

#[test]
fn absorb_delta_with_an_invalidation_then_a_full_frame() {
    // Row 150 was cached half-written; the delta invalidates it after it scrolled out, and
    // row 160 changed just before leaving the viewport.
    let cache = cache_of([
        (150, "Compiling fo"),
        (151, "keep"),
        (160, "v160"),
        (161, "v161"),
        (162, "v162"),
    ]);
    let mut delta = frame(0, 3, 160, 3, 1);
    delta.invalidations = vec![RowRange {
        start: 150,
        end: 151,
    }];
    delta.rows_data = vec![line(160, "w160")];
    let mut full = frame(FRAME_FULL, 3, 161, 3, 2);
    full.rows_data = vec![line(161, "a"), line(162, "b"), line(163, "c")];
    let merged = check_merge(&cache, vec![delta, full]);
    assert_eq!(merged.flags, FRAME_FULL);
    assert_eq!(
        merged.invalidations,
        vec![RowRange {
            start: 150,
            end: 151
        }]
    );
    assert_eq!(
        rows_of(&merged),
        vec![(160, "w160"), (161, "a"), (162, "b"), (163, "c")]
    );
}

#[test]
fn absorb_epoch_change_replaces_and_drops_full() {
    let mut older = frame(FRAME_FULL, 3, 0, 5, 1);
    older.rows_data = vec![line(0, "a"), line(1, "b")];
    let mut newer = frame(0, 4, 0, 5, 2);
    newer.rows_data = vec![line(1, "B")];
    let expected = newer.clone();
    older.absorb(newer);
    assert_eq!(older, expected);
    assert_eq!(older.flags & FRAME_FULL, 0);
}

#[test]
fn absorb_text_only_change_invalidates_older_rows() {
    let mut older = frame(0, 3, 10, 2, 1);
    older.invalidations = vec![RowRange { start: 3, end: 4 }];
    older.rows_data = vec![line(9, "above"), line(10, "styled")];
    let mut newer = frame(FRAME_FULL | FRAME_TEXT_ONLY, 3, 10, 2, 2);
    newer.rows_data = ["thumb", "t11"]
        .iter()
        .zip(10..)
        .map(|(text, row)| Row {
            row,
            bits: 0,
            text: (*text).into(),
            runs: Vec::new(),
            images: Vec::new(),
        })
        .collect();
    let expected_rows = newer.rows_data.clone();
    let cache = cache_of([(3, "x"), (9, "x"), (10, "x")]);
    let merged = check_merge(&cache, vec![older, newer]);
    assert_eq!(merged.flags, FRAME_FULL | FRAME_TEXT_ONLY);
    assert_eq!(merged.rows_data, expected_rows);
    // Row 9 cannot travel in a TEXT_ONLY frame, so the client drops its old copy instead.
    assert_eq!(
        merged.invalidations,
        vec![RowRange { start: 3, end: 4 }, RowRange { start: 9, end: 10 }]
    );
}

#[test]
fn absorb_delta_into_full_stays_full() {
    let mut older = frame(FRAME_FULL, 3, 100, 3, 1);
    older.rows_data = vec![line(100, "r100"), line(101, "r101"), line(102, "r102")];
    // Scrolled by one row: viewport is now [101, 104), and row 100 is scrollback.
    let mut newer = frame(0, 3, 101, 3, 2);
    newer.rows_data = vec![line(103, "r103"), line(101, "R101")];
    let merged = check_merge(&cache_of([(100, "x"), (104, "x")]), vec![older, newer]);
    assert_eq!(merged.flags, FRAME_FULL);
    assert_eq!(merged.top, 101);
    assert_eq!(
        rows_of(&merged),
        vec![(100, "r100"), (101, "R101"), (102, "r102"), (103, "r103")]
    );
}

#[test]
fn absorb_chain_keeps_latest_header_and_accumulated_rows() {
    let mut slot = frame(FRAME_FULL, 1, 0, 3, 1);
    slot.rows_data = vec![line(0, "a"), line(1, "b"), line(2, "c")];
    for seq in 2..=5u32 {
        let mut d = frame(0, 1, 0, 3, seq);
        d.rows_data = vec![line((seq % 3) as i64, &format!("v{seq}"))];
        slot.absorb(d);
    }
    assert_eq!(slot.seq, 5);
    assert_eq!(slot.flags, FRAME_FULL);
    assert_eq!(rows_of(&slot), vec![(0, "v3"), (1, "v4"), (2, "v5")]);
}

#[test]
fn absorb_bounds_a_stalled_scrolling_merge() {
    // A 40-row pane scrolls a full screen per flush while nobody takes its frames.
    let stale: Vec<(i64, &str)> = (0..8040).map(|r| (r, "stale")).collect();
    let cache = cache_of(stale);
    let mut frames = Vec::new();
    for k in 0..=200i64 {
        let mut f = frame(if k == 0 { FRAME_FULL } else { 0 }, 1, 40 * k, 40, k as u32 + 1);
        f.rows_data = (40 * k..40 * k + 40)
            .map(|r| line(r, &format!("k{k}")))
            .collect();
        if k > 0 {
            f.invalidations = vec![RowRange {
                start: 40 * k - 1,
                end: 40 * k,
            }];
        }
        frames.push(f);
    }
    let merged = check_merge(&cache, frames);
    let above = merged.rows_data.iter().filter(|r| r.row < merged.top).count();
    assert!(above <= ABSORB_MAX_ROWS, "{above} rows above the viewport");
}

#[test]
fn absorb_bounds_invalidations_above_the_viewport() {
    let odd_and_even: Vec<(i64, &str)> = (0..4003).map(|r| (r, "c0")).collect();
    let cache = cache_of(odd_and_even);
    let mut full = frame(FRAME_FULL, 1, 4000, 3, 1);
    full.rows_data = (4000..4003).map(|r| line(r, "v")).collect();
    let mut frames = vec![full];
    for k in 0..200i64 {
        let mut f = frame(0, 1, 4000, 3, k as u32 + 2);
        f.invalidations = (0..10)
            .map(|i| {
                let row = 2 * (10 * k + i);
                RowRange {
                    start: row,
                    end: row + 1,
                }
            })
            .collect();
        frames.push(f);
    }
    let merged = check_merge(&cache, frames);
    assert!(
        merged.invalidations.len() <= MAX_INVALIDATIONS,
        "{} invalidations",
        merged.invalidations.len()
    );
}

#[test]
fn encode_bounds_the_invalidation_count_instead_of_wrapping() {
    // More ranges than n_inval:u16 can count, all above the viewport.
    let mut f = frame(0, 1, 200_000, 3, 1);
    f.invalidations = (0..70_000i64)
        .map(|k| RowRange {
            start: 2 * k,
            end: 2 * k + 1,
        })
        .collect();
    let decoded = PaneFrame::decode(&f.encode()).expect("the encoded frame decodes");
    assert!(decoded.invalidations.len() <= MAX_INVALIDATIONS);
    for range in &f.invalidations {
        assert!(
            decoded
                .invalidations
                .iter()
                .any(|d| d.start <= range.start && range.end <= d.end),
            "{range:?} is no longer invalidated"
        );
    }
}

#[cfg(debug_assertions)]
#[test]
#[should_panic(expected = "scrollback")]
fn absorb_refuses_to_mix_scrollback_and_live_frames() {
    let mut live = frame(0, 1, 0, 3, 1);
    live.absorb(frame(FRAME_SCROLLBACK, 1, 0, 3, 2));
}
