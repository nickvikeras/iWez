//! Golden vectors for `PaneFrame` v3 (DESIGN §5, §12.1): the cases `iwez-golden` writes to
//! `ios/Tests/Golden` and the expected decoded form Swift XCTest compares field by field.
//!
//! `expected.json` shape: `{"pane_frame_version": 3, "valid": [{"file", "size", "frame"}],
//! "invalid": [{"file", "error": "truncated"|"invalid", "reason"}]}`. Every u64/i64 value is a
//! JSON string of its decimal value; every u8/u16/u32/i32 and f32 is a JSON number.

use crate::frame::*;
use serde_json::{json, Value};

/// A frame that decodes, and the file stem it is written under.
pub struct ValidCase {
    pub name: &'static str,
    pub frame: PaneFrame,
}

/// Bytes that must fail to decode with `expected`.
pub struct InvalidCase {
    pub name: &'static str,
    pub bytes: Vec<u8>,
    pub expected: DecodeError,
}

/// One run's worth of row content: its cells and style.
struct Seg {
    cells: Vec<String>,
    clusters: bool,
    fg: u32,
    bg: u32,
    ul_color: u32,
    attrs: u16,
    link: u16,
}

impl Seg {
    fn fg(mut self, c: u32) -> Seg {
        self.fg = c;
        self
    }
    fn bg(mut self, c: u32) -> Seg {
        self.bg = c;
        self
    }
    fn ul(mut self, style: u16, c: u32) -> Seg {
        self.attrs |= style << ATTR_UNDERLINE_SHIFT;
        self.ul_color = c;
        self
    }
    fn attrs(mut self, a: u16) -> Seg {
        self.attrs |= a;
        self
    }
    fn link(mut self, id: u16) -> Seg {
        self.link = id;
        self
    }
}

/// Plain cells: one Unicode scalar per cell.
fn seg(text: &str) -> Seg {
    Seg {
        cells: text.chars().map(String::from).collect(),
        clusters: false,
        fg: COLOR_DEFAULT,
        bg: COLOR_DEFAULT,
        ul_color: COLOR_DEFAULT,
        attrs: 0,
        link: 0,
    }
}

/// Cells given as grapheme clusters (`ATTR_CLUSTERS`).
fn clusters(cells: &[&str]) -> Seg {
    Seg {
        cells: cells.iter().map(|c| c.to_string()).collect(),
        clusters: true,
        ..seg("")
    }
}

fn row(row: i64, bits: u8, segs: Vec<Seg>) -> Row {
    let mut text = String::new();
    let runs = segs
        .into_iter()
        .map(|s| {
            let width = if s.attrs & ATTR_WIDE != 0 { 2 } else { 1 };
            let before = text.len();
            s.cells.iter().for_each(|c| text.push_str(c));
            let attrs = if s.clusters {
                s.attrs | ATTR_CLUSTERS
            } else {
                s.attrs
            };
            Run {
                bytes: (text.len() - before) as u16,
                cols: (s.cells.len() * width) as u16,
                fg: s.fg,
                bg: s.bg,
                ul_color: s.ul_color,
                attrs,
                link: s.link,
                clusters: s
                    .clusters
                    .then(|| s.cells.iter().map(|c| c.len() as u8).collect()),
            }
        })
        .collect();
    Row {
        row,
        bits,
        text,
        runs,
        images: Vec::new(),
    }
}

fn text_row(row: i64, text: &str) -> Row {
    Row {
        row,
        bits: 0,
        text: text.to_owned(),
        runs: Vec::new(),
        images: Vec::new(),
    }
}

/// `row` with `images` placed on it.
fn with_images(mut row: Row, images: Vec<ImagePlacement>) -> Row {
    row.bits |= ROW_IMAGES;
    row.images = images;
    row
}

/// A placement of `image` over columns `col .. col + cols` with no padding.
fn placement(col: u16, cols: u16, z: i32, image: u64, tex: [f32; 4]) -> ImagePlacement {
    ImagePlacement {
        col,
        cols,
        z,
        image,
        quad: [0.0, 0.0, cols as f32, 1.0],
        tex,
    }
}

fn empty_frame() -> PaneFrame {
    PaneFrame {
        pane: 0,
        seq: 0,
        flags: 0,
        cols: 0,
        rows: 0,
        top: 0,
        cursor_x: 0,
        cursor_row: 0,
        cursor_visible: false,
        cursor_shape: 0,
        mode_bits: 0,
        layout_epoch: 0,
        scrollback_top: 0,
        input_serial: 0,
        invalidations: Vec::new(),
        rows_data: Vec::new(),
    }
}

fn blink(v: u16) -> u16 {
    v << ATTR_BLINK_SHIFT
}

/// Every valid golden case, in file order. File names are `<name>.bin`.
pub fn valid_cases() -> Vec<ValidCase> {
    let full_styled = PaneFrame {
        pane: 1,
        seq: 1,
        flags: FRAME_FULL,
        cols: 80,
        rows: 7,
        top: 100,
        cursor_x: 2,
        cursor_row: 106,
        cursor_visible: true,
        cursor_shape: 1,
        mode_bits: MODE_MOUSE_GRABBED | MODE_REVERSE_VIDEO,
        layout_epoch: 7,
        scrollback_top: 0,
        input_serial: 42,
        invalidations: Vec::new(),
        rows_data: vec![
            // Every color kind in fg, bg and underline color.
            row(
                100,
                0,
                vec![
                    seg("def "),
                    seg("idx").fg(color_index(1)).bg(color_index(255)),
                    seg(" "),
                    seg("rgb").fg(color_rgb(255, 128, 0)).bg(color_rgb(0, 0, 0)),
                    seg(" "),
                    seg("ul").ul(1, color_rgb(1, 2, 3)),
                    seg(" "),
                    seg("uli").ul(3, color_index(9)).fg(color_index(0)),
                    seg("  ").bg(color_rgb(0x12, 0x34, 0x56)),
                ],
            ),
            // Every underline style.
            row(
                101,
                0,
                (0..=UNDERLINE_MAX)
                    .map(|u| {
                        seg(&format!("u{u} ")).ul(
                            u,
                            if u == 0 {
                                COLOR_DEFAULT
                            } else {
                                color_index(u as u8)
                            },
                        )
                    })
                    .collect(),
            ),
            // Every blink value.
            row(
                102,
                0,
                vec![
                    seg("b0 ").attrs(blink(0)),
                    seg("b1 ").attrs(blink(1)),
                    seg("b2").attrs(blink(2)),
                ],
            ),
            // Every single attr bit, then all of them at once.
            row(
                103,
                0,
                vec![
                    seg("B").attrs(ATTR_BOLD),
                    seg("D").attrs(ATTR_DIM),
                    seg("I").attrs(ATTR_ITALIC),
                    seg("R").attrs(ATTR_REVERSE),
                    seg("S").attrs(ATTR_STRIKE),
                    seg("V").attrs(ATTR_INVISIBLE),
                    seg("O").attrs(ATTR_OVERLINE),
                    seg("全").attrs(ATTR_WIDE),
                    clusters(&["e\u{301}"]),
                    clusters(&["語"])
                        .attrs(
                            ATTR_BOLD
                                | ATTR_DIM
                                | ATTR_ITALIC
                                | ATTR_REVERSE
                                | ATTR_STRIKE
                                | ATTR_INVISIBLE
                                | ATTR_OVERLINE
                                | ATTR_WIDE
                                | blink(2),
                        )
                        .ul(5, color_rgb(255, 255, 255))
                        .fg(color_rgb(10, 20, 30))
                        .bg(color_index(17))
                        .link(9),
                ],
            ),
            // Hyperlinks.
            row(
                104,
                0,
                vec![
                    seg("see "),
                    seg("https://example.com/a?b=c")
                        .link(1)
                        .ul(1, COLOR_DEFAULT),
                    seg(" and "),
                    seg("docs").link(2).fg(color_index(4)),
                ],
            ),
            row(105, 0, Vec::new()),
            row(106, 0, vec![seg("$ ").fg(color_index(2)).attrs(ATTR_BOLD)]),
        ],
    };

    let full_wide_clusters = PaneFrame {
        pane: 2,
        seq: 17,
        flags: FRAME_FULL,
        cols: 40,
        rows: 6,
        top: 0,
        cursor_x: 0,
        cursor_row: 5,
        cursor_visible: true,
        cursor_shape: 2,
        mode_bits: MODE_MOUSE_GRABBED,
        layout_epoch: 1,
        scrollback_top: 0,
        input_serial: 3,
        invalidations: Vec::new(),
        rows_data: vec![
            row(
                0,
                0,
                vec![seg("漢字").attrs(ATTR_WIDE).fg(color_index(1)), seg(" ok")],
            ),
            row(
                1,
                ROW_WRAPPED,
                vec![
                    clusters(&["e\u{301}", "a", "n\u{303}"]),
                    // Skin-tone modifier, ZWJ family, regional-indicator flag.
                    clusters(&["👍🏽", "👨\u{200d}👩\u{200d}👧", "🇯🇵"]).attrs(ATTR_WIDE),
                ],
            ),
            row(2, ROW_DOUBLE_WIDTH, vec![seg("wide row")]),
            row(3, ROW_DOUBLE_HEIGHT_TOP, vec![seg("tall").attrs(ATTR_BOLD)]),
            row(
                4,
                ROW_DOUBLE_HEIGHT_BOTTOM,
                vec![seg("tall").attrs(ATTR_BOLD)],
            ),
            row(
                5,
                ROW_WRAPPED | ROW_DOUBLE_WIDTH,
                vec![
                    seg("a"),
                    seg("中").attrs(ATTR_WIDE | ATTR_BOLD),
                    clusters(&["🧑\u{200d}💻"]).attrs(ATTR_WIDE).link(3),
                    // Decomposed Hangul syllable (conjoining jamo) as one wide cell.
                    clusters(&["\u{1112}\u{1161}\u{11ab}"]).attrs(ATTR_WIDE),
                    clusters(&["g\u{308}"]).fg(color_rgb(0, 255, 0)),
                ],
            ),
        ],
    };

    let text_only = PaneFrame {
        pane: 3,
        seq: 9,
        flags: FRAME_FULL | FRAME_TEXT_ONLY,
        cols: 149,
        rows: 3,
        top: -5,
        cursor_x: 0,
        cursor_row: -3,
        cursor_visible: false,
        cursor_shape: 3,
        mode_bits: 0,
        layout_epoch: 2,
        scrollback_top: -5,
        input_serial: 0,
        invalidations: Vec::new(),
        rows_data: vec![
            text_row(-5, "thumb row with 漢字 and 👨\u{200d}👩\u{200d}👧"),
            text_row(-4, ""),
            text_row(-3, "second"),
        ],
    };

    let scrollback = PaneFrame {
        pane: 4,
        seq: 30,
        flags: FRAME_SCROLLBACK,
        cols: 80,
        rows: 24,
        top: 5000,
        cursor_x: 12,
        cursor_row: 5010,
        cursor_visible: true,
        cursor_shape: 4,
        mode_bits: 0,
        layout_epoch: 3,
        scrollback_top: -1200,
        input_serial: 5,
        invalidations: Vec::new(),
        rows_data: vec![
            row(-1200, 0, vec![seg("oldest line").fg(color_index(8))]),
            row(
                -1199,
                ROW_WRAPPED,
                vec![seg("wrapped ").attrs(ATTR_ITALIC), seg("tail")],
            ),
            row(-1198, 0, Vec::new()),
        ],
    };

    let delta = PaneFrame {
        pane: 5,
        seq: 4096,
        flags: 0,
        cols: 80,
        rows: 24,
        top: 300,
        cursor_x: 7,
        cursor_row: 322,
        cursor_visible: true,
        cursor_shape: 5,
        mode_bits: MODE_REVERSE_VIDEO,
        layout_epoch: 9,
        scrollback_top: 12,
        input_serial: 7,
        invalidations: vec![
            RowRange {
                start: 290,
                end: 295,
            },
            RowRange {
                start: 310,
                end: 310,
            },
            RowRange {
                start: 320,
                end: 330,
            },
        ],
        rows_data: vec![
            row(302, 0, vec![seg("dirty ").attrs(ATTR_BOLD), seg("row")]),
            row(307, 0, vec![seg("x").bg(color_index(1))]),
            row(322, 0, vec![seg("$ ls")]),
        ],
    };

    let extremes = PaneFrame {
        pane: u64::MAX,
        seq: u32::MAX,
        flags: FRAME_FULL,
        cols: u16::MAX,
        rows: 2,
        top: i64::MAX - 1,
        cursor_x: u16::MAX,
        cursor_row: i64::MIN,
        cursor_visible: true,
        cursor_shape: 6,
        mode_bits: 0,
        layout_epoch: u32::MAX,
        scrollback_top: i64::MIN,
        input_serial: u64::MAX,
        invalidations: vec![RowRange {
            start: i64::MIN,
            end: i64::MAX,
        }],
        rows_data: vec![
            row(
                i64::MAX - 1,
                0,
                vec![seg("max-1").fg(color_rgb(255, 255, 255)).link(u16::MAX)],
            ),
            row(
                i64::MAX,
                ROW_WRAPPED,
                vec![seg("max").bg(color_index(u8::MAX))],
            ),
        ],
    };

    let images = PaneFrame {
        pane: 8,
        seq: 2,
        flags: FRAME_FULL,
        cols: 20,
        rows: 4,
        top: 40,
        cursor_x: 0,
        cursor_row: 43,
        cursor_visible: true,
        cursor_shape: 0,
        mode_bits: 0,
        layout_epoch: 4,
        scrollback_top: 0,
        input_serial: 0,
        invalidations: Vec::new(),
        rows_data: vec![
            // An image under text (z < 0) beside one over it, on a row with text.
            with_images(
                row(40, 0, vec![seg("caption")]),
                vec![
                    placement(0, 7, -1, 0x0102_0304_0506_0708, [0.0, 0.0, 1.0, 0.5]),
                    placement(10, 4, 0, u64::MAX, [0.25, 0.0, 0.75, 0.1]),
                ],
            ),
            // The last row of an image: blank cells (no text) and bottom padding.
            with_images(
                row(41, 0, Vec::new()),
                vec![ImagePlacement {
                    col: 0,
                    cols: 7,
                    z: -1,
                    image: 0x0102_0304_0506_0708,
                    quad: [0.125, 0.25, 6.875, 0.75],
                    tex: [0.0, 0.5, 1.0, 1.0],
                }],
            ),
            // Two placements on one span (kitty stacks images on a cell by z), on a
            // double-width row.
            with_images(
                row(42, ROW_DOUBLE_WIDTH, vec![seg("x")]),
                vec![
                    placement(2, 1, i32::MIN, 7, [0.0, 0.0, 1.0, 1.0]),
                    placement(2, 1, i32::MAX, 9, [0.0, 0.0, 1.0, 1.0]),
                ],
            ),
            row(43, 0, vec![seg("$ ")]),
        ],
    };

    vec![
        ValidCase {
            name: "01-full-styled",
            frame: full_styled,
        },
        ValidCase {
            name: "02-full-wide-clusters",
            frame: full_wide_clusters,
        },
        ValidCase {
            name: "03-text-only",
            frame: text_only,
        },
        ValidCase {
            name: "04-scrollback",
            frame: scrollback,
        },
        ValidCase {
            name: "05-delta",
            frame: delta,
        },
        ValidCase {
            name: "06-empty",
            frame: empty_frame(),
        },
        ValidCase {
            name: "07-extremes",
            frame: extremes,
        },
        ValidCase {
            name: "08-images",
            frame: images,
        },
    ]
}

/// Offset of `cursor_visible` in the header.
const CURSOR_VISIBLE_OFFSET: usize = 35;

/// A small valid frame the invalid cases are derived from.
fn base_frame(rows_data: Vec<Row>) -> PaneFrame {
    PaneFrame {
        pane: 9,
        seq: 1,
        flags: FRAME_FULL,
        cols: 20,
        rows: 1,
        top: 10,
        cursor_x: 0,
        cursor_row: 10,
        cursor_visible: true,
        cursor_shape: 0,
        mode_bits: 0,
        layout_epoch: 1,
        scrollback_top: 0,
        input_serial: 0,
        invalidations: Vec::new(),
        rows_data,
    }
}

fn base_row() -> Row {
    row(10, 0, vec![seg("hé "), seg("漢").attrs(ATTR_WIDE)])
}

fn base() -> PaneFrame {
    base_frame(vec![base_row()])
}

/// `base()` with the first run of its row changed.
fn base_with_run(edit: impl FnOnce(&mut Run)) -> Vec<u8> {
    let mut f = base();
    edit(&mut f.rows_data[0].runs[0]);
    f.encode()
}

/// A frame whose single row is `abc` in one run of clusters.
fn clusters_frame(lens: &[u8], cols: u16) -> Vec<u8> {
    let run = Run {
        bytes: 3,
        cols,
        fg: 0,
        bg: 0,
        ul_color: 0,
        attrs: ATTR_CLUSTERS,
        link: 0,
        clusters: Some(lens.to_vec()),
    };
    base_frame(vec![Row {
        row: 10,
        bits: 0,
        text: "abc".into(),
        runs: vec![run],
        images: Vec::new(),
    }])
    .encode()
}

/// Every invalid golden case: one fault each.
pub fn invalid_cases() -> Vec<InvalidCase> {
    use DecodeError::{Invalid, Truncated};
    let good = base().encode();
    let mut cases = Vec::new();
    let mut add = |name: &'static str, bytes: Vec<u8>, expected: DecodeError| {
        cases.push(InvalidCase {
            name,
            bytes,
            expected,
        })
    };

    add("50-truncated-header", good[..30].to_vec(), Truncated);
    let mut thumb = base();
    thumb.flags |= FRAME_TEXT_ONLY;
    let thumb = thumb.encode();
    add(
        "51-truncated-row-text",
        thumb[..thumb.len() - 2].to_vec(),
        Truncated,
    );
    add(
        "52-truncated-run",
        good[..good.len() - 1].to_vec(),
        Truncated,
    );
    let with_clusters = clusters_frame(&[1, 1, 1], 3);
    add(
        "53-truncated-clusters",
        with_clusters[..with_clusters.len() - 1].to_vec(),
        Truncated,
    );
    let mut trailing = good.clone();
    trailing.push(0);
    add(
        "54-trailing-bytes",
        trailing,
        Invalid("trailing bytes after the last row"),
    );
    let mut f = base();
    f.flags |= 8;
    add(
        "55-reserved-flag-bits",
        f.encode(),
        Invalid("reserved flag bits set"),
    );
    let mut visible2 = good.clone();
    visible2[CURSOR_VISIBLE_OFFSET] = 2;
    add(
        "56-cursor-visible-2",
        visible2,
        Invalid("cursor_visible is not 0 or 1"),
    );
    let mut f = base();
    f.cursor_shape = CURSOR_SHAPE_MAX + 1;
    add(
        "57-cursor-shape-7",
        f.encode(),
        Invalid("cursor_shape out of range"),
    );
    let mut f = base();
    f.mode_bits = 4;
    add(
        "58-reserved-mode-bits",
        f.encode(),
        Invalid("reserved mode bits set"),
    );
    let mut f = base();
    f.invalidations.push(RowRange { start: 5, end: 4 });
    add(
        "59-inverted-invalidation",
        f.encode(),
        Invalid("invalidation start > end"),
    );
    let mut f = base();
    f.rows_data[0].bits = 0x20;
    add(
        "60-reserved-row-bits",
        f.encode(),
        Invalid("reserved row bits set"),
    );
    let mut non_utf8 = good.clone();
    let at = non_utf8
        .windows(3)
        .position(|w| w == "hé".as_bytes())
        .expect("row text in base frame");
    non_utf8[at + 1] = 0xff;
    add(
        "61-non-utf8-text",
        non_utf8,
        Invalid("row text is not UTF-8"),
    );
    add(
        "62-reserved-attr-bits",
        base_with_run(|r| r.attrs |= 1 << 14),
        Invalid("reserved attr bits set"),
    );
    add(
        "63-underline-6",
        base_with_run(|r| r.attrs |= 6 << ATTR_UNDERLINE_SHIFT),
        Invalid("underline style out of range"),
    );
    add(
        "64-blink-3",
        base_with_run(|r| r.attrs |= 3 << ATTR_BLINK_SHIFT),
        Invalid("blink value out of range"),
    );
    let mut f = base();
    f.rows_data[0].runs[1].bytes += 1;
    add(
        "65-runs-exceed-text",
        f.encode(),
        Invalid("runs exceed text"),
    );
    let mut f = base();
    f.rows_data[0].runs.pop();
    add(
        "66-runs-short-of-text",
        f.encode(),
        Invalid("runs do not cover text"),
    );
    add(
        "67-run-splits-char",
        base_with_run(|r| {
            r.bytes = 2;
            r.cols = 2;
        }),
        Invalid("run splits a UTF-8 character"),
    );
    add(
        "68-run-cols-mismatch",
        base_with_run(|r| r.cols = 4),
        Invalid("run cols do not match its cells"),
    );
    let mut f = base();
    f.rows_data[0].runs[1].cols = 1;
    add(
        "69-wide-cols-mismatch",
        f.encode(),
        Invalid("run cols do not match its cells"),
    );
    add(
        "70-cluster-sum-mismatch",
        clusters_frame(&[1, 1], 2),
        Invalid("cluster bytes do not sum to run bytes"),
    );
    add(
        "71-cluster-count-mismatch",
        clusters_frame(&[1, 1, 1], 2),
        Invalid("run cols do not match its cells"),
    );
    add(
        "72-empty-cluster",
        clusters_frame(&[0, 3], 2),
        Invalid("empty cluster"),
    );
    let split = Run {
        bytes: 2,
        cols: 2,
        fg: 0,
        bg: 0,
        ul_color: 0,
        attrs: ATTR_CLUSTERS,
        link: 0,
        clusters: Some(vec![1, 1]),
    };
    add(
        "73-cluster-splits-char",
        base_frame(vec![Row {
            row: 10,
            bits: 0,
            text: "é".into(),
            runs: vec![split],
            images: Vec::new(),
        }])
        .encode(),
        Invalid("cluster splits a UTF-8 character"),
    );
    let image_frame =
        |images: Vec<ImagePlacement>| base_frame(vec![with_images(base_row(), images)]).encode();
    let one_image = || placement(0, 2, 0, 1, [0.0, 0.0, 1.0, 1.0]);
    let mut thumb = base();
    thumb.flags |= FRAME_TEXT_ONLY;
    thumb.rows_data[0].bits |= ROW_IMAGES;
    add(
        "74-images-in-text-only-row",
        thumb.encode(),
        Invalid("image section in a text-only row"),
    );
    let mut empty = image_frame(vec![one_image()]);
    // n_images is the u16 before the one 48-byte placement at the end.
    let count_at = empty.len() - IMAGE_PLACEMENT_LEN - 2;
    empty.truncate(count_at);
    empty.extend_from_slice(&0u16.to_le_bytes());
    add(
        "75-empty-image-section",
        empty,
        Invalid("empty image section"),
    );
    add(
        "76-image-span-no-columns",
        image_frame(vec![ImagePlacement {
            cols: 0,
            ..one_image()
        }]),
        Invalid("image span with no columns"),
    );
    add(
        "77-image-coordinates-not-finite",
        image_frame(vec![ImagePlacement {
            tex: [0.0, 0.0, f32::INFINITY, 1.0],
            ..one_image()
        }]),
        Invalid("image coordinates are not finite"),
    );
    let truncated = image_frame(vec![one_image()]);
    add(
        "78-truncated-image",
        truncated[..truncated.len() - 1].to_vec(),
        Truncated,
    );
    cases
}

fn color_json(c: u32) -> Value {
    match c >> 24 {
        0 if c == COLOR_DEFAULT => json!({"kind": "default"}),
        1 if c & 0x00ff_ff00 == 0 => json!({"kind": "index", "index": c & 0xff}),
        2 => json!({"kind": "rgb", "r": (c >> 16) & 0xff, "g": (c >> 8) & 0xff, "b": c & 0xff}),
        _ => panic!("golden vectors use only valid colors, got {c:#010x}"),
    }
}

fn style_json(attrs: u16) -> Value {
    let bit = |b: u16| attrs & b != 0;
    json!({
        "bold": bit(ATTR_BOLD),
        "dim": bit(ATTR_DIM),
        "italic": bit(ATTR_ITALIC),
        "underline": (attrs & ATTR_UNDERLINE_MASK) >> ATTR_UNDERLINE_SHIFT,
        "reverse": bit(ATTR_REVERSE),
        "strike": bit(ATTR_STRIKE),
        "invisible": bit(ATTR_INVISIBLE),
        "overline": bit(ATTR_OVERLINE),
        "blink": (attrs & ATTR_BLINK_MASK) >> ATTR_BLINK_SHIFT,
        "wide": bit(ATTR_WIDE),
        "clusters": bit(ATTR_CLUSTERS),
    })
}

/// The decoded form of a frame as `expected.json` spells it.
pub fn frame_json(f: &PaneFrame) -> Value {
    json!({
        "pane": f.pane.to_string(),
        "seq": f.seq,
        "flags": f.flags,
        "cols": f.cols,
        "rows": f.rows,
        "top": f.top.to_string(),
        "cursor_x": f.cursor_x,
        "cursor_row": f.cursor_row.to_string(),
        "cursor_visible": f.cursor_visible,
        "cursor_shape": f.cursor_shape,
        "mode_bits": f.mode_bits,
        "layout_epoch": f.layout_epoch,
        "scrollback_top": f.scrollback_top.to_string(),
        "input_serial": f.input_serial.to_string(),
        "invalidations": f.invalidations.iter().map(|r| json!({
            "start": r.start.to_string(),
            "end": r.end.to_string(),
        })).collect::<Vec<_>>(),
        "rows_data": f.rows_data.iter().map(|row| {
            let cells = row.run_cells();
            json!({
                "row": row.row.to_string(),
                "bits": row.bits,
                "text": row.text,
                "text_len": row.text.len(),
                "runs": row.runs.iter().zip(cells).map(|(run, cells)| json!({
                    "bytes": run.bytes,
                    "cols": run.cols,
                    "fg": run.fg,
                    "bg": run.bg,
                    "ul_color": run.ul_color,
                    "attrs": run.attrs,
                    "link": run.link,
                    "clusters": run.clusters,
                    "cells": cells,
                    "style": style_json(run.attrs),
                    "fg_color": color_json(run.fg),
                    "bg_color": color_json(run.bg),
                    "ul_color_decoded": color_json(run.ul_color),
                })).collect::<Vec<_>>(),
                "images": row.images.iter().map(|image| json!({
                    "col": image.col,
                    "cols": image.cols,
                    "z": image.z,
                    "image": image.image.to_string(),
                    "quad": image.quad,
                    "tex": image.tex,
                })).collect::<Vec<_>>(),
            })
        }).collect::<Vec<_>>(),
    })
}

fn error_json(e: &DecodeError) -> (&'static str, &'static str) {
    match e {
        DecodeError::Truncated => ("truncated", "truncated"),
        DecodeError::Invalid(why) => ("invalid", why),
    }
}

/// Every file of the golden directory: `(file name, bytes)`, `expected.json` last. Panics if a
/// case does not decode as declared, so a written vector set is always self-consistent.
pub fn files() -> Vec<(String, Vec<u8>)> {
    let mut files = Vec::new();
    let mut valid = Vec::new();
    for case in valid_cases() {
        let bytes = case.frame.encode();
        let decoded = PaneFrame::decode(&bytes).unwrap_or_else(|e| panic!("{}: {e}", case.name));
        assert_eq!(decoded, case.frame, "{}: round trip", case.name);
        let file = format!("{}.bin", case.name);
        valid.push(json!({"file": file, "size": bytes.len(), "frame": frame_json(&decoded)}));
        files.push((file, bytes));
    }
    let mut invalid = Vec::new();
    for case in invalid_cases() {
        let got = PaneFrame::decode(&case.bytes).expect_err(case.name);
        assert_eq!(got, case.expected, "{}", case.name);
        let (error, reason) = error_json(&got);
        let file = format!("{}.bin", case.name);
        invalid.push(json!({"file": file, "error": error, "reason": reason}));
        files.push((file, case.bytes));
    }
    let expected =
        json!({"pane_frame_version": PANE_FRAME_VERSION, "valid": valid, "invalid": invalid});
    let mut text = serde_json::to_vec_pretty(&expected).expect("expected.json serializes");
    text.push(b'\n');
    files.push(("expected.json".to_owned(), text));
    files
}
