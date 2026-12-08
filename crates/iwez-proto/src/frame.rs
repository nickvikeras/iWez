//! `PaneFrame` v3: the packed form of a pane's rows (DESIGN §5).
//!
//! Wire layout (little-endian); there is no version byte, the layout is fixed by
//! [`PANE_FRAME_VERSION`] and the golden vectors in `ios/Tests/Golden`:
//!
//! ```text
//! header  pane:u64 seq:u32 flags:u8 cols:u16 rows:u16 top:i64 cursor_x:u16 cursor_row:i64
//!         cursor_visible:u8 cursor_shape:u8 mode_bits:u8 layout_epoch:u32 scrollback_top:i64
//!         input_serial:u64 n_inval:u16 {start:i64 end:i64}×n_inval n_rows:u16 row×n_rows
//! row     row:i64 row_bits:u8 text_len:u32 text[text_len] n_runs:u16 run×n_runs
//!         [n_images:u16 image×n_images   if row_bits & ROW_IMAGES]
//!         (TEXT_ONLY frames: no n_runs, no runs and no images)
//! run     bytes:u16 cols:u16 fg:u32 bg:u32 ul_color:u32 attrs:u16 link:u16
//!         [n:u16 cluster_bytes:u8×n   if attrs & ATTR_CLUSTERS]
//! image   col:u16 cols:u16 z:i32 image:u64 quad_x0:f32 quad_y0:f32 quad_x1:f32 quad_y1:f32
//!         tex_x0:f32 tex_y0:f32 tex_x1:f32 tex_y1:f32
//! ```
//!
//! Runs cover a row's text exactly, in order. A run's cells are one Unicode scalar each, or,
//! with `ATTR_CLUSTERS`, the listed per-cell byte lengths; every cell is 2 columns wide with
//! `ATTR_WIDE`, else 1. `cursor_shape` uses DECSCUSR numbering: 0 default, 1 blinking block,
//! 2 steady block, 3 blinking underline, 4 steady underline, 5 blinking bar, 6 steady bar.
//! Image placements are described at [`ImagePlacement`].

use std::collections::BTreeMap;
use std::fmt;

pub const PANE_FRAME_VERSION: u8 = 3;

/// Rows cover the whole viewport and replace it; the client drops cached rows below the
/// viewport and keeps the ones above it unless they are invalidated.
pub const FRAME_FULL: u8 = 1;
/// Rows omit `n_runs` and runs (thumbnails).
pub const FRAME_TEXT_ONLY: u8 = 2;
/// Reply to a scrollback request.
pub const FRAME_SCROLLBACK: u8 = 4;
const FRAME_KNOWN: u8 = FRAME_FULL | FRAME_TEXT_ONLY | FRAME_SCROLLBACK;

/// Most older rows above the newer frame's viewport that [`PaneFrame::absorb`] keeps.
pub const ABSORB_MAX_ROWS: usize = 4096;
/// Most invalidation ranges [`PaneFrame::absorb`] and [`PaneFrame::encode`] leave as they are;
/// past it, the ranges outside the viewport are collapsed.
pub const MAX_INVALIDATIONS: usize = 1024;

pub const MODE_MOUSE_GRABBED: u8 = 1;
pub const MODE_REVERSE_VIDEO: u8 = 2;
const MODE_KNOWN: u8 = MODE_MOUSE_GRABBED | MODE_REVERSE_VIDEO;

/// Highest valid `cursor_shape` (DECSCUSR 6, steady bar).
pub const CURSOR_SHAPE_MAX: u8 = 6;

pub const ROW_WRAPPED: u8 = 1;
pub const ROW_DOUBLE_WIDTH: u8 = 2;
pub const ROW_DOUBLE_HEIGHT_TOP: u8 = 4;
pub const ROW_DOUBLE_HEIGHT_BOTTOM: u8 = 8;
/// Image placements follow the row's runs (never in TEXT_ONLY frames).
pub const ROW_IMAGES: u8 = 16;
const ROW_KNOWN: u8 =
    ROW_WRAPPED | ROW_DOUBLE_WIDTH | ROW_DOUBLE_HEIGHT_TOP | ROW_DOUBLE_HEIGHT_BOTTOM | ROW_IMAGES;

pub const ATTR_BOLD: u16 = 1 << 0;
pub const ATTR_DIM: u16 = 1 << 1;
pub const ATTR_ITALIC: u16 = 1 << 2;
/// 3 bits: 0 none, 1 single, 2 double, 3 curly, 4 dotted, 5 dashed.
pub const ATTR_UNDERLINE_SHIFT: u16 = 3;
pub const ATTR_UNDERLINE_MASK: u16 = 0b111 << 3;
pub const ATTR_REVERSE: u16 = 1 << 6;
pub const ATTR_STRIKE: u16 = 1 << 7;
pub const ATTR_INVISIBLE: u16 = 1 << 8;
pub const ATTR_OVERLINE: u16 = 1 << 9;
/// 2 bits: 0 none, 1 slow, 2 rapid.
pub const ATTR_BLINK_SHIFT: u16 = 10;
pub const ATTR_BLINK_MASK: u16 = 0b11 << 10;
/// Every cell of the run is 2 columns wide.
pub const ATTR_WIDE: u16 = 1 << 12;
/// Per-cell cluster byte lengths follow the run.
pub const ATTR_CLUSTERS: u16 = 1 << 13;
const ATTR_RESERVED: u16 = !((1 << 14) - 1);
/// Highest valid underline style value.
pub const UNDERLINE_MAX: u16 = 5;
/// Highest valid blink value.
pub const BLINK_MAX: u16 = 2;

/// `0` = default color, `0x01_0000ii` = palette index `ii`, `0x02_rrggbb` = truecolor.
pub const COLOR_DEFAULT: u32 = 0;
const COLOR_KIND_INDEX: u32 = 0x01;
const COLOR_KIND_RGB: u32 = 0x02;

pub fn color_index(i: u8) -> u32 {
    (COLOR_KIND_INDEX << 24) | i as u32
}

pub fn color_rgb(r: u8, g: u8, b: u8) -> u32 {
    (COLOR_KIND_RGB << 24) | (r as u32) << 16 | (g as u32) << 8 | b as u32
}

/// Half-open range of stable rows `[start, end)`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RowRange {
    pub start: i64,
    pub end: i64,
}

impl RowRange {
    pub fn contains(&self, row: i64) -> bool {
        self.start <= row && row < self.end
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Run {
    pub bytes: u16,
    pub cols: u16,
    pub fg: u32,
    pub bg: u32,
    pub ul_color: u32,
    pub attrs: u16,
    pub link: u16,
    /// Per-cell UTF-8 byte lengths; `Some` iff `attrs & ATTR_CLUSTERS`.
    pub clusters: Option<Vec<u8>>,
}

/// Part of an image drawn over columns `col .. col + cols` of a row: the inline images of the
/// kitty, iTerm2 and sixel protocols, which WezTerm stores per cell (DESIGN §5).
///
/// `quad` is the drawn rectangle `[x0, y0, x1, y1]` in cell units from the top-left corner of
/// cell `col` (a span with no padding is `[0, 0, cols, 1]`); `tex` holds the normalized texture
/// coordinates `[x0, y0, x1, y1]` (0 to 1 over the whole image, origin top-left) of its top-left
/// and bottom-right corners. Placements with `z < 0` are drawn under the row's text, the others
/// over it, each group in row order. `image` names the pixels by content: the first 8 bytes,
/// little-endian, of the SHA-256 that WezTerm keys the image data by, so one id always means the
/// same pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct ImagePlacement {
    pub col: u16,
    pub cols: u16,
    pub z: i32,
    pub image: u64,
    pub quad: [f32; 4],
    pub tex: [f32; 4],
}

/// Every placement [`PaneFrame::decode`] returns has finite coordinates, so equality is total.
impl Eq for ImagePlacement {}

/// Bytes of one encoded [`ImagePlacement`].
pub(crate) const IMAGE_PLACEMENT_LEN: usize = 2 + 2 + 4 + 8 + 4 * 4 + 4 * 4;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    /// Stable row index.
    pub row: i64,
    /// `ROW_*` bits; `ROW_IMAGES` is set exactly when `images` is not empty.
    pub bits: u8,
    /// UTF-8, trailing plain blanks trimmed.
    pub text: String,
    /// Empty in `FRAME_TEXT_ONLY` frames.
    pub runs: Vec<Run>,
    /// Empty in `FRAME_TEXT_ONLY` frames.
    pub images: Vec<ImagePlacement>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaneFrame {
    pub pane: u64,
    pub seq: u32,
    pub flags: u8,
    pub cols: u16,
    pub rows: u16,
    /// Stable row index of viewport row 0.
    pub top: i64,
    pub cursor_x: u16,
    pub cursor_row: i64,
    pub cursor_visible: bool,
    pub cursor_shape: u8,
    pub mode_bits: u8,
    pub layout_epoch: u32,
    pub scrollback_top: i64,
    pub input_serial: u64,
    pub invalidations: Vec<RowRange>,
    pub rows_data: Vec<Row>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DecodeError {
    /// The input ended before a field or a declared length was complete.
    Truncated,
    /// The bytes are complete but violate the v2 layout.
    Invalid(&'static str),
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DecodeError::Truncated => f.write_str("PaneFrame truncated"),
            DecodeError::Invalid(why) => write!(f, "invalid PaneFrame: {why}"),
        }
    }
}

impl std::error::Error for DecodeError {}

fn put_u16(b: &mut Vec<u8>, v: u16) {
    b.extend_from_slice(&v.to_le_bytes());
}
fn put_u32(b: &mut Vec<u8>, v: u32) {
    b.extend_from_slice(&v.to_le_bytes());
}
fn put_u64(b: &mut Vec<u8>, v: u64) {
    b.extend_from_slice(&v.to_le_bytes());
}
fn put_i64(b: &mut Vec<u8>, v: i64) {
    b.extend_from_slice(&v.to_le_bytes());
}
fn put_i32(b: &mut Vec<u8>, v: i32) {
    b.extend_from_slice(&v.to_le_bytes());
}
fn put_f32(b: &mut Vec<u8>, v: f32) {
    b.extend_from_slice(&v.to_le_bytes());
}

struct Cursor<'a>(&'a [u8]);

impl<'a> Cursor<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], DecodeError> {
        if self.0.len() < n {
            return Err(DecodeError::Truncated);
        }
        let (head, rest) = self.0.split_at(n);
        self.0 = rest;
        Ok(head)
    }
    fn array<const N: usize>(&mut self) -> Result<[u8; N], DecodeError> {
        let mut out = [0u8; N];
        out.copy_from_slice(self.take(N)?);
        Ok(out)
    }
    fn u8(&mut self) -> Result<u8, DecodeError> {
        Ok(self.take(1)?[0])
    }
    fn u16(&mut self) -> Result<u16, DecodeError> {
        Ok(u16::from_le_bytes(self.array()?))
    }
    fn u32(&mut self) -> Result<u32, DecodeError> {
        Ok(u32::from_le_bytes(self.array()?))
    }
    fn u64(&mut self) -> Result<u64, DecodeError> {
        Ok(u64::from_le_bytes(self.array()?))
    }
    fn i64(&mut self) -> Result<i64, DecodeError> {
        Ok(i64::from_le_bytes(self.array()?))
    }
    fn i32(&mut self) -> Result<i32, DecodeError> {
        Ok(i32::from_le_bytes(self.array()?))
    }
    fn f32x4(&mut self) -> Result<[f32; 4], DecodeError> {
        let mut out = [0f32; 4];
        for v in &mut out {
            *v = f32::from_le_bytes(self.array()?);
        }
        Ok(out)
    }
}

/// Header bytes before the invalidation list.
const HEADER_FIXED_LEN: usize = 8 + 4 + 1 + 2 + 2 + 8 + 2 + 8 + 1 + 1 + 1 + 4 + 8 + 8;

impl Run {
    /// Number of cells, from the attrs, clusters and the run's slice of the row text.
    fn cell_count(&self, text: &str) -> usize {
        match &self.clusters {
            Some(c) => c.len(),
            None => text.chars().count(),
        }
    }

    fn encode_into(&self, b: &mut Vec<u8>) {
        put_u16(b, self.bytes);
        put_u16(b, self.cols);
        put_u32(b, self.fg);
        put_u32(b, self.bg);
        put_u32(b, self.ul_color);
        put_u16(b, self.attrs);
        put_u16(b, self.link);
        if self.attrs & ATTR_CLUSTERS != 0 {
            let clusters = self.clusters.as_deref().unwrap_or(&[]);
            put_u16(b, clusters.len() as u16);
            b.extend_from_slice(clusters);
        }
    }

    fn decode(c: &mut Cursor<'_>) -> Result<Run, DecodeError> {
        let bytes = c.u16()?;
        let cols = c.u16()?;
        let fg = c.u32()?;
        let bg = c.u32()?;
        let ul_color = c.u32()?;
        let attrs = c.u16()?;
        let link = c.u16()?;
        if attrs & ATTR_RESERVED != 0 {
            return Err(DecodeError::Invalid("reserved attr bits set"));
        }
        if (attrs & ATTR_UNDERLINE_MASK) >> ATTR_UNDERLINE_SHIFT > UNDERLINE_MAX {
            return Err(DecodeError::Invalid("underline style out of range"));
        }
        if (attrs & ATTR_BLINK_MASK) >> ATTR_BLINK_SHIFT > BLINK_MAX {
            return Err(DecodeError::Invalid("blink value out of range"));
        }
        let clusters = if attrs & ATTR_CLUSTERS != 0 {
            let n = c.u16()? as usize;
            Some(c.take(n)?.to_vec())
        } else {
            None
        };
        Ok(Run {
            bytes,
            cols,
            fg,
            bg,
            ul_color,
            attrs,
            link,
            clusters,
        })
    }

    /// Checks the run against its slice of the row text (already on char boundaries).
    fn validate(&self, text: &str) -> Result<(), DecodeError> {
        let width = if self.attrs & ATTR_WIDE != 0 { 2 } else { 1 };
        if let Some(clusters) = &self.clusters {
            let mut at = 0usize;
            for &len in clusters {
                if len == 0 {
                    return Err(DecodeError::Invalid("empty cluster"));
                }
                at += len as usize;
                if at > text.len() {
                    return Err(DecodeError::Invalid(
                        "cluster bytes do not sum to run bytes",
                    ));
                }
                if !text.is_char_boundary(at) {
                    return Err(DecodeError::Invalid("cluster splits a UTF-8 character"));
                }
            }
            if at != text.len() {
                return Err(DecodeError::Invalid(
                    "cluster bytes do not sum to run bytes",
                ));
            }
        }
        if self.cell_count(text) * width != self.cols as usize {
            return Err(DecodeError::Invalid("run cols do not match its cells"));
        }
        Ok(())
    }
}

impl ImagePlacement {
    fn encode_into(&self, b: &mut Vec<u8>) {
        put_u16(b, self.col);
        put_u16(b, self.cols);
        put_i32(b, self.z);
        put_u64(b, self.image);
        for v in self.quad.iter().chain(&self.tex) {
            put_f32(b, *v);
        }
    }

    fn decode(c: &mut Cursor<'_>) -> Result<ImagePlacement, DecodeError> {
        let col = c.u16()?;
        let cols = c.u16()?;
        let z = c.i32()?;
        let image = c.u64()?;
        let quad = c.f32x4()?;
        let tex = c.f32x4()?;
        if cols == 0 {
            return Err(DecodeError::Invalid("image span with no columns"));
        }
        if !quad.iter().chain(&tex).all(|v| v.is_finite()) {
            return Err(DecodeError::Invalid("image coordinates are not finite"));
        }
        Ok(ImagePlacement {
            col,
            cols,
            z,
            image,
            quad,
            tex,
        })
    }
}

impl Row {
    fn encode_into(&self, b: &mut Vec<u8>, text_only: bool) {
        put_i64(b, self.row);
        b.push(self.bits);
        put_u32(b, self.text.len() as u32);
        b.extend_from_slice(self.text.as_bytes());
        if !text_only {
            put_u16(b, self.runs.len() as u16);
            for run in &self.runs {
                run.encode_into(b);
            }
        }
        if self.bits & ROW_IMAGES != 0 {
            put_u16(b, self.images.len() as u16);
            for image in &self.images {
                image.encode_into(b);
            }
        }
    }

    fn decode(c: &mut Cursor<'_>, text_only: bool) -> Result<Row, DecodeError> {
        let row = c.i64()?;
        let bits = c.u8()?;
        if bits & !ROW_KNOWN != 0 {
            return Err(DecodeError::Invalid("reserved row bits set"));
        }
        if text_only && bits & ROW_IMAGES != 0 {
            return Err(DecodeError::Invalid("image section in a text-only row"));
        }
        let text_len = c.u32()? as usize;
        let text = std::str::from_utf8(c.take(text_len)?)
            .map_err(|_| DecodeError::Invalid("row text is not UTF-8"))?
            .to_owned();
        let mut runs = Vec::new();
        if !text_only {
            let n_runs = c.u16()? as usize;
            runs.reserve(n_runs);
            let mut at = 0usize;
            for _ in 0..n_runs {
                let run = Run::decode(c)?;
                let end = at + run.bytes as usize;
                if end > text.len() {
                    return Err(DecodeError::Invalid("runs exceed text"));
                }
                if !text.is_char_boundary(end) {
                    return Err(DecodeError::Invalid("run splits a UTF-8 character"));
                }
                run.validate(&text[at..end])?;
                at = end;
                runs.push(run);
            }
            if at != text.len() {
                return Err(DecodeError::Invalid("runs do not cover text"));
            }
        }
        let mut images = Vec::new();
        if bits & ROW_IMAGES != 0 {
            let n_images = c.u16()? as usize;
            if n_images == 0 {
                return Err(DecodeError::Invalid("empty image section"));
            }
            images.reserve(n_images);
            for _ in 0..n_images {
                images.push(ImagePlacement::decode(c)?);
            }
        }
        Ok(Row {
            row,
            bits,
            text,
            runs,
            images,
        })
    }

    /// The text of each cell of every run, in order (empty for TEXT_ONLY rows). The row
    /// must satisfy the layout rules, as every row returned by [`PaneFrame::decode`] does.
    pub fn run_cells(&self) -> Vec<Vec<&str>> {
        let mut at = 0usize;
        self.runs
            .iter()
            .map(|run| {
                let end = at + run.bytes as usize;
                let text = &self.text[at..end];
                at = end;
                match &run.clusters {
                    Some(clusters) => {
                        let mut pos = 0usize;
                        clusters
                            .iter()
                            .map(|&len| {
                                let cell = &text[pos..pos + len as usize];
                                pos += len as usize;
                                cell
                            })
                            .collect()
                    }
                    None => text
                        .char_indices()
                        .map(|(i, ch)| &text[i..i + ch.len_utf8()])
                        .collect(),
                }
            })
            .collect()
    }
}

impl PaneFrame {
    /// Encodes the exact §5 v3 layout. The encoder does not validate: a frame that violates
    /// the layout rules encodes to bytes that [`PaneFrame::decode`] rejects.
    ///
    /// Counts never wrap. Past [`MAX_INVALIDATIONS`] ranges, the invalidations are written
    /// sorted and coalesced, and if still too many, with the ranges above the viewport and the
    /// ranges past its end each collapsed into one covering range: the client then drops more
    /// rows than needed, never fewer. At most `u16::MAX` rows are written, and one more
    /// invalidation covers the rest, so the client drops them rather than keeping old copies;
    /// producers stay far below that (a viewport's rows plus [`ABSORB_MAX_ROWS`]), and debug
    /// builds assert it.
    pub fn encode(&self) -> Vec<u8> {
        debug_assert!(
            self.rows_data.len() <= u16::MAX as usize,
            "{} rows do not fit n_rows",
            self.rows_data.len()
        );
        let (rows_data, cut) = self
            .rows_data
            .split_at(self.rows_data.len().min(u16::MAX as usize));
        let cut_range = cut.iter().map(|r| r.row).min().zip(cut.iter().map(|r| r.row).max());
        let bounded;
        let invalidations = if self.invalidations.len() > MAX_INVALIDATIONS || cut_range.is_some()
        {
            let mut ranges = self.invalidations.clone();
            ranges.extend(cut_range.map(|(start, last)| RowRange {
                start,
                end: last.saturating_add(1),
            }));
            bound_invalidations(&mut ranges, self.scrollback_top, self.viewport());
            bounded = ranges;
            &bounded
        } else {
            &self.invalidations
        };
        let row_bytes: usize = rows_data
            .iter()
            .map(|r| {
                let images = if r.images.is_empty() {
                    0
                } else {
                    2 + r.images.len() * IMAGE_PLACEMENT_LEN
                };
                15 + r.text.len() + r.runs.len() * 22 + images
            })
            .sum();
        let mut b =
            Vec::with_capacity(HEADER_FIXED_LEN + 4 + invalidations.len() * 16 + row_bytes);
        put_u64(&mut b, self.pane);
        put_u32(&mut b, self.seq);
        b.push(self.flags);
        put_u16(&mut b, self.cols);
        put_u16(&mut b, self.rows);
        put_i64(&mut b, self.top);
        put_u16(&mut b, self.cursor_x);
        put_i64(&mut b, self.cursor_row);
        b.push(self.cursor_visible as u8);
        b.push(self.cursor_shape);
        b.push(self.mode_bits);
        put_u32(&mut b, self.layout_epoch);
        put_i64(&mut b, self.scrollback_top);
        put_u64(&mut b, self.input_serial);
        put_u16(&mut b, invalidations.len() as u16);
        for range in invalidations {
            put_i64(&mut b, range.start);
            put_i64(&mut b, range.end);
        }
        put_u16(&mut b, rows_data.len() as u16);
        let text_only = self.flags & FRAME_TEXT_ONLY != 0;
        for row in rows_data {
            row.encode_into(&mut b, text_only);
        }
        b
    }

    /// Strict decode of exactly one frame: truncation, trailing bytes and every layout rule
    /// in the module docs are errors.
    pub fn decode(bytes: &[u8]) -> Result<PaneFrame, DecodeError> {
        let mut c = Cursor(bytes);
        let pane = c.u64()?;
        let seq = c.u32()?;
        let flags = c.u8()?;
        if flags & !FRAME_KNOWN != 0 {
            return Err(DecodeError::Invalid("reserved flag bits set"));
        }
        let cols = c.u16()?;
        let rows = c.u16()?;
        let top = c.i64()?;
        let cursor_x = c.u16()?;
        let cursor_row = c.i64()?;
        let cursor_visible = match c.u8()? {
            0 => false,
            1 => true,
            _ => return Err(DecodeError::Invalid("cursor_visible is not 0 or 1")),
        };
        let cursor_shape = c.u8()?;
        if cursor_shape > CURSOR_SHAPE_MAX {
            return Err(DecodeError::Invalid("cursor_shape out of range"));
        }
        let mode_bits = c.u8()?;
        if mode_bits & !MODE_KNOWN != 0 {
            return Err(DecodeError::Invalid("reserved mode bits set"));
        }
        let layout_epoch = c.u32()?;
        let scrollback_top = c.i64()?;
        let input_serial = c.u64()?;
        let n_inval = c.u16()? as usize;
        let mut invalidations = Vec::with_capacity(n_inval);
        for _ in 0..n_inval {
            let start = c.i64()?;
            let end = c.i64()?;
            if start > end {
                return Err(DecodeError::Invalid("invalidation start > end"));
            }
            invalidations.push(RowRange { start, end });
        }
        let n_rows = c.u16()? as usize;
        let text_only = flags & FRAME_TEXT_ONLY != 0;
        let mut rows_data = Vec::with_capacity(n_rows);
        for _ in 0..n_rows {
            rows_data.push(Row::decode(&mut c, text_only)?);
        }
        if !c.0.is_empty() {
            return Err(DecodeError::Invalid("trailing bytes after the last row"));
        }
        Ok(PaneFrame {
            pane,
            seq,
            flags,
            cols,
            rows,
            top,
            cursor_x,
            cursor_row,
            cursor_visible,
            cursor_shape,
            mode_bits,
            layout_epoch,
            scrollback_top,
            input_serial,
            invalidations,
            rows_data,
        })
    }

    /// Folds a newer frame of the same pane into this undelivered one, so a bounded outbox
    /// holds one live frame per subscription (DESIGN §4.4). A client that applies the result
    /// ends up as if it had applied both frames in order, except that some rows may be
    /// missing (invalidated, so local scrollback fetches them again); no row is ever stale.
    ///
    /// Callers MUST NOT absorb across differing `FRAME_SCROLLBACK` flags (checked by a
    /// `debug_assert`): scrollback replies travel in their own queue, never merged with live
    /// frames.
    ///
    /// - If `newer`'s `layout_epoch` differs, the result is exactly `newer`: the client drops
    ///   every cached row of the older epoch anyway.
    /// - Otherwise the header is `newer`'s and the result is FULL if either frame was. The
    ///   invalidations are both frames', sorted and coalesced. The rows are `newer`'s, plus the
    ///   older rows that `newer`'s invalidations do not cover and that are not above
    ///   `newer.scrollback_top`. If `newer` is FULL, it replaces its viewport, so only older
    ///   rows above that viewport are kept; if only `self` is FULL, older rows at or past the
    ///   end of `newer`'s viewport go, as the client drops them.
    /// - If the TEXT_ONLY flag differs, older rows cannot travel in `newer`'s format, so each
    ///   older row that would be kept becomes an invalidation instead. A LOD switch comes with
    ///   a FULL frame, so this only drops scrollback rows.
    /// - At most [`ABSORB_MAX_ROWS`] older rows above `newer`'s viewport are kept; the oldest
    ///   of the rest become one invalidation. Invalidations are bounded as in
    ///   [`PaneFrame::encode`].
    pub fn absorb(&mut self, newer: PaneFrame) {
        debug_assert_eq!(
            self.flags & FRAME_SCROLLBACK,
            newer.flags & FRAME_SCROLLBACK,
            "PaneFrame::absorb across a scrollback reply and a live frame"
        );
        if newer.layout_epoch != self.layout_epoch {
            *self = newer;
            return;
        }
        let older_full = self.flags & FRAME_FULL != 0;
        let format_changed = (self.flags ^ newer.flags) & FRAME_TEXT_ONLY != 0;
        let viewport = newer.viewport();
        let floor = newer.scrollback_top;
        let PaneFrame {
            pane,
            seq,
            flags,
            cols,
            rows,
            top,
            cursor_x,
            cursor_row,
            cursor_visible,
            cursor_shape,
            mode_bits,
            layout_epoch,
            scrollback_top,
            input_serial,
            invalidations: mut newer_invalidations,
            rows_data: newer_rows,
        } = newer;
        bound_invalidations(&mut newer_invalidations, floor, viewport.clone());
        // Older rows from here on are replaced by `newer` or dropped by the client.
        let replaced_from = if flags & FRAME_FULL != 0 {
            viewport.start
        } else if older_full {
            viewport.end
        } else {
            i64::MAX
        };
        let mut invalidations = std::mem::take(&mut self.invalidations);
        let mut merged: BTreeMap<i64, Row> = BTreeMap::new();
        for row in self.rows_data.drain(..) {
            if row.row < floor || row.row >= replaced_from || covers(&newer_invalidations, row.row)
            {
                continue;
            }
            if format_changed {
                invalidations.push(RowRange {
                    start: row.row,
                    end: row.row.saturating_add(1),
                });
            } else {
                merged.insert(row.row, row);
            }
        }
        let above = merged.range(..viewport.start).count();
        if above > ABSORB_MAX_ROWS {
            let (&first_kept, _) = merged
                .range(..viewport.start)
                .nth(above - ABSORB_MAX_ROWS)
                .expect("fewer rows above the viewport than counted");
            let kept = merged.split_off(&first_kept);
            let dropped = std::mem::replace(&mut merged, kept);
            if let (Some((&start, _)), Some((&last, _))) =
                (dropped.first_key_value(), dropped.last_key_value())
            {
                invalidations.push(RowRange {
                    start,
                    end: last.saturating_add(1),
                });
            }
        }
        for row in newer_rows {
            merged.insert(row.row, row);
        }
        invalidations.extend(newer_invalidations);
        bound_invalidations(&mut invalidations, floor, viewport);
        *self = PaneFrame {
            pane,
            seq,
            flags: if older_full { flags | FRAME_FULL } else { flags },
            cols,
            rows,
            top,
            cursor_x,
            cursor_row,
            cursor_visible,
            cursor_shape,
            mode_bits,
            layout_epoch,
            scrollback_top,
            input_serial,
            invalidations,
            rows_data: merged.into_values().collect(),
        };
    }

    /// The viewport's stable rows, `[top, top + rows)`.
    fn viewport(&self) -> RowRange {
        RowRange {
            start: self.top,
            end: self.top.saturating_add(self.rows as i64),
        }
    }
}

/// Whether the sorted, disjoint `ranges` cover `row`.
fn covers(ranges: &[RowRange], row: i64) -> bool {
    let after = ranges.partition_point(|r| r.start <= row);
    after > 0 && ranges[after - 1].contains(row)
}

/// Sorts and coalesces `ranges`, dropping empty ones and ones wholly above `floor` (the
/// client drops those rows anyway). Past [`MAX_INVALIDATIONS`] ranges, the ranges above
/// `viewport` collapse into one covering range, and so do the ranges past its end; that only
/// makes the client drop more rows. At most `rows / 2 + 1` ranges touch the viewport, so the
/// result always fits `n_inval`.
fn bound_invalidations(ranges: &mut Vec<RowRange>, floor: i64, viewport: RowRange) {
    ranges.retain(|r| r.start < r.end && r.end > floor);
    ranges.sort_unstable_by_key(|r| r.start);
    let mut coalesced: Vec<RowRange> = Vec::with_capacity(ranges.len());
    for range in ranges.drain(..) {
        match coalesced.last_mut() {
            Some(last) if range.start <= last.end => last.end = last.end.max(range.end),
            _ => coalesced.push(range),
        }
    }
    if coalesced.len() > MAX_INVALIDATIONS {
        let mut above: Option<RowRange> = None;
        let mut past: Option<RowRange> = None;
        for range in coalesced.drain(..) {
            let hull = if range.end <= viewport.start {
                &mut above
            } else if range.start >= viewport.end {
                &mut past
            } else {
                ranges.push(range);
                continue;
            };
            match hull {
                Some(covering) => covering.end = covering.end.max(range.end),
                None => *hull = Some(range),
            }
        }
        ranges.splice(0..0, above);
        ranges.extend(past);
    } else {
        *ranges = coalesced;
    }
}
