//! WezTerm lines and palettes to `iwez-proto` rows and palettes (DESIGN §5).

use crate::images::placements;
use codec::SerializedImageCell;
use iwez_proto as p;
use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use termwiz::cell::{Blink, CellAttributes, Intensity, Underline};
use termwiz::color::{ColorAttribute, SrgbaTuple};
use wezterm_term::color::ColorPalette;
use wezterm_term::Line;

pub(crate) fn color(c: ColorAttribute) -> u32 {
    match c {
        ColorAttribute::Default => p::COLOR_DEFAULT,
        ColorAttribute::PaletteIndex(i) => p::color_index(i),
        ColorAttribute::TrueColorWithPaletteFallback(s, _)
        | ColorAttribute::TrueColorWithDefaultFallback(s) => {
            let (r, g, b, _) = s.to_srgb_u8();
            p::color_rgb(r, g, b)
        }
    }
}

fn rgb(c: SrgbaTuple) -> u32 {
    let (r, g, b, _) = c.to_srgb_u8();
    (r as u32) << 16 | (g as u32) << 8 | b as u32
}

pub(crate) fn palette(pal: &ColorPalette) -> p::Palette {
    p::Palette {
        fg: rgb(pal.foreground),
        bg: rgb(pal.background),
        cursor_fg: rgb(pal.cursor_fg),
        cursor_bg: rgb(pal.cursor_bg),
        cursor_border: rgb(pal.cursor_border),
        selection_fg: rgb(pal.selection_fg),
        selection_bg: rgb(pal.selection_bg),
        colors: pal.colors.0.iter().map(|c| rgb(*c)).collect(),
    }
}

/// Style bits of a cell, without `ATTR_WIDE`/`ATTR_CLUSTERS` (those are per run).
pub(crate) fn style_bits(a: &CellAttributes) -> u16 {
    let mut b = 0;
    match a.intensity() {
        Intensity::Bold => b |= p::ATTR_BOLD,
        Intensity::Half => b |= p::ATTR_DIM,
        Intensity::Normal => {}
    }
    if a.italic() {
        b |= p::ATTR_ITALIC;
    }
    let underline: u16 = match a.underline() {
        Underline::None => 0,
        Underline::Single => 1,
        Underline::Double => 2,
        Underline::Curly => 3,
        Underline::Dotted => 4,
        Underline::Dashed => 5,
    };
    b |= underline << p::ATTR_UNDERLINE_SHIFT;
    if a.reverse() {
        b |= p::ATTR_REVERSE;
    }
    if a.strikethrough() {
        b |= p::ATTR_STRIKE;
    }
    if a.invisible() {
        b |= p::ATTR_INVISIBLE;
    }
    if a.overline() {
        b |= p::ATTR_OVERLINE;
    }
    let blink: u16 = match a.blink() {
        Blink::None => 0,
        Blink::Slow => 1,
        Blink::Rapid => 2,
    };
    b | blink << p::ATTR_BLINK_SHIFT
}

/// Hyperlink ids of one subscription. Ids start at 1 (0 = no link) and are never reused within
/// the subscription; every subscription (each session re-subscribes) starts again at 1. A cached
/// row still keeps meaning the same URL: a subscription's first frame replaces the viewport and
/// invalidates every row above it, so no row cached under an earlier subscription's ids remains.
/// When the id space is exhausted, new URLs get no link.
#[derive(Default)]
pub(crate) struct LinkTable {
    ids: HashMap<String, u16>,
    unsent: Vec<p::Link>,
}

impl LinkTable {
    pub fn id_for(&mut self, url: &str) -> u16 {
        if let Some(id) = self.ids.get(url) {
            return *id;
        }
        let Ok(id) = u16::try_from(self.ids.len() + 1) else {
            return 0;
        };
        self.ids.insert(url.to_string(), id);
        self.unsent.push(p::Link {
            id,
            url: url.to_string(),
        });
        id
    }

    /// Links registered since the last call; they must reach the client before the frame
    /// that uses them.
    pub fn take_unsent(&mut self) -> Vec<p::Link> {
        std::mem::take(&mut self.unsent)
    }
}

/// One visible cell, as the row encoder needs it.
#[derive(Clone, PartialEq)]
struct CellStyle {
    fg: u32,
    bg: u32,
    ul_color: u32,
    attrs: u16,
    link: u16,
    wide: bool,
}

/// A cell's text is `text[start..start + len]` of the row buffer being built.
struct Cell {
    start: usize,
    len: usize,
    style: CellStyle,
}

const BLANK_STYLE: CellStyle = CellStyle {
    fg: 0,
    bg: 0,
    ul_color: 0,
    attrs: 0,
    link: 0,
    wide: false,
};

/// A blank that renders as nothing: a space on the default background with no reverse,
/// underline, strikethrough or overline.
fn is_plain_blank(text: &str, cell: &Cell) -> bool {
    &text[cell.start..cell.start + cell.len] == " "
        && cell.style.bg == p::COLOR_DEFAULT
        && cell.style.attrs
            & (p::ATTR_REVERSE | p::ATTR_UNDERLINE_MASK | p::ATTR_STRIKE | p::ATTR_OVERLINE)
            == 0
}

/// Cluster byte lengths are u8 on the wire; a longer grapheme keeps its first scalar.
fn cell_text(s: &str) -> &str {
    if s.is_empty() {
        return " ";
    }
    if s.len() <= u8::MAX as usize {
        return s;
    }
    let first = s.chars().next().map_or(1, char::len_utf8);
    &s[..first]
}

pub(crate) fn row_bits(line: &Line) -> u8 {
    let mut bits = 0;
    if line.last_cell_was_wrapped() {
        bits |= p::ROW_WRAPPED;
    }
    if line.is_double_width() {
        bits |= p::ROW_DOUBLE_WIDTH;
    }
    if line.is_double_height_top() {
        bits |= p::ROW_DOUBLE_WIDTH | p::ROW_DOUBLE_HEIGHT_TOP;
    }
    if line.is_double_height_bottom() {
        bits |= p::ROW_DOUBLE_WIDTH | p::ROW_DOUBLE_HEIGHT_BOTTOM;
    }
    bits
}

/// Encodes one line. TEXT_ONLY rows carry only the text; full rows carry style runs that
/// cover the text exactly and the placements of `images`, the line's image cells (see
/// [`placements`] for `cell_pixels`). Trailing plain blanks are trimmed.
pub(crate) fn encode_row(
    row: i64,
    line: &Line,
    images: &[SerializedImageCell],
    cell_pixels: Option<(f32, f32)>,
    text_only: bool,
    links: &mut LinkTable,
) -> p::Row {
    let mut bits = row_bits(line);
    if text_only {
        let mut text = String::new();
        let mut col = 0usize;
        for cell in line.visible_cells() {
            while col < cell.cell_index() {
                text.push(' ');
                col += 1;
            }
            text.push_str(cell_text(cell.str()));
            col += cell.width().max(1);
        }
        let kept = text.trim_end_matches(' ').len();
        text.truncate(kept);
        return p::Row {
            row,
            bits,
            text,
            runs: vec![],
            images: vec![],
        };
    }
    let mut text = String::new();
    let mut cells: Vec<Cell> = Vec::new();
    let mut push = |text: &mut String, s: &str, style: CellStyle| {
        cells.push(Cell {
            start: text.len(),
            len: s.len(),
            style,
        });
        text.push_str(s);
    };
    let mut col = 0usize;
    for cell in line.visible_cells() {
        // Columns the line does not store are blanks.
        while col < cell.cell_index() {
            push(&mut text, " ", BLANK_STYLE);
            col += 1;
        }
        let a = cell.attrs();
        let width = cell.width().max(1);
        let link = a.hyperlink().map_or(0, |h| links.id_for(h.uri()));
        let style = CellStyle {
            fg: color(a.foreground()),
            bg: color(a.background()),
            ul_color: color(a.underline_color()),
            attrs: style_bits(a),
            link,
            wide: width >= 2,
        };
        push(&mut text, cell_text(cell.str()), style);
        col += width;
    }
    let keep = cells
        .iter()
        .rposition(|c| !is_plain_blank(&text, c))
        .map_or(0, |i| i + 1);
    cells.truncate(keep);
    text.truncate(cells.last().map_or(0, |c| c.start + c.len));
    let runs = runs_from_cells(&text, &cells);
    let images = placements(images, cell_pixels);
    if !images.is_empty() {
        bits |= p::ROW_IMAGES;
    }
    p::Row {
        row,
        bits,
        text,
        runs,
        images,
    }
}

/// Groups cells into runs of one style and one width that cover `text` exactly.
fn runs_from_cells(text: &str, cells: &[Cell]) -> Vec<p::Run> {
    let mut runs: Vec<p::Run> = Vec::new();
    let mut i = 0;
    while i < cells.len() {
        let style = &cells[i].style;
        let width: usize = if style.wide { 2 } else { 1 };
        let mut j = i;
        let mut bytes = 0usize;
        let mut clustered = false;
        while j < cells.len() && cells[j].style == *style {
            let c = &cells[j];
            // bytes and cols are u16 on the wire.
            if bytes + c.len > u16::MAX as usize || (j - i + 1) * width > u16::MAX as usize {
                break;
            }
            bytes += c.len;
            clustered |= text[c.start..c.start + c.len].chars().nth(1).is_some();
            j += 1;
        }
        let mut attrs = style.attrs;
        if style.wide {
            attrs |= p::ATTR_WIDE;
        }
        let clusters = clustered.then(|| cells[i..j].iter().map(|c| c.len as u8).collect());
        if clustered {
            attrs |= p::ATTR_CLUSTERS;
        }
        runs.push(p::Run {
            bytes: bytes as u16,
            cols: ((j - i) * width) as u16,
            fg: style.fg,
            bg: style.bg,
            ul_color: style.ul_color,
            attrs,
            link: style.link,
            clusters,
        });
        i = j;
    }
    runs
}

/// Content hash of an encoded row, for deduplication (§4.4).
pub(crate) fn hash_row(r: &p::Row) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    r.bits.hash(&mut h);
    r.text.hash(&mut h);
    for run in &r.runs {
        (
            run.bytes,
            run.cols,
            run.fg,
            run.bg,
            run.ul_color,
            run.attrs,
            run.link,
        )
            .hash(&mut h);
        run.clusters.hash(&mut h);
    }
    for image in &r.images {
        (image.col, image.cols, image.z, image.image).hash(&mut h);
        for v in image.quad.iter().chain(&image.tex) {
            v.to_bits().hash(&mut h);
        }
    }
    h.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use termwiz::cell::Cell as WCell;
    use termwiz::surface::SEQ_ZERO;

    fn line_of(cells: Vec<WCell>) -> Line {
        Line::from_cells(cells, SEQ_ZERO)
    }

    fn check_decodes(row: p::Row, text_only: bool) -> p::Row {
        let frame = p::PaneFrame {
            pane: 1,
            seq: 1,
            flags: p::FRAME_FULL | if text_only { p::FRAME_TEXT_ONLY } else { 0 },
            cols: 80,
            rows: 1,
            top: row.row,
            cursor_x: 0,
            cursor_row: row.row,
            cursor_visible: true,
            cursor_shape: 0,
            mode_bits: 0,
            layout_epoch: 0,
            scrollback_top: 0,
            input_serial: 0,
            invalidations: vec![],
            rows_data: vec![row],
        };
        p::PaneFrame::decode(&frame.encode())
            .expect("row must satisfy the layout rules")
            .rows_data
            .remove(0)
    }

    #[test]
    fn styled_row_trims_plain_blanks_and_decodes() {
        let mut bold = CellAttributes::default();
        bold.set_intensity(Intensity::Bold)
            .set_foreground(ColorAttribute::PaletteIndex(2));
        let mut cells: Vec<WCell> = "ab".chars().map(|c| WCell::new(c, bold.clone())).collect();
        cells.push(WCell::new('c', CellAttributes::default()));
        cells.extend((0..5).map(|_| WCell::new(' ', CellAttributes::default())));
        let row = check_decodes(
            encode_row(
                -4,
                &line_of(cells),
                &[],
                None,
                false,
                &mut LinkTable::default(),
            ),
            false,
        );
        assert_eq!(row.row, -4);
        assert_eq!(row.text, "abc");
        assert_eq!(row.runs.len(), 2);
        assert_eq!(row.runs[0].attrs, p::ATTR_BOLD);
        assert_eq!(row.runs[0].fg, p::color_index(2));
        assert_eq!((row.runs[0].bytes, row.runs[0].cols), (2, 2));
    }

    #[test]
    fn trailing_blank_with_background_is_kept() {
        let mut red_bg = CellAttributes::default();
        red_bg.set_background(ColorAttribute::PaletteIndex(1));
        let cells = vec![
            WCell::new('x', CellAttributes::default()),
            WCell::new(' ', red_bg),
        ];
        let row = check_decodes(
            encode_row(
                0,
                &line_of(cells),
                &[],
                None,
                false,
                &mut LinkTable::default(),
            ),
            false,
        );
        assert_eq!(row.text, "x ");
        assert_eq!(row.runs[1].bg, p::color_index(1));
    }

    #[test]
    fn wide_and_clustered_cells_get_their_own_runs() {
        let mut line = Line::from_text("a漢e\u{301}z", &CellAttributes::default(), SEQ_ZERO, None);
        line.set_last_cell_was_wrapped(true, SEQ_ZERO);
        let row = check_decodes(
            encode_row(3, &line, &[], None, false, &mut LinkTable::default()),
            false,
        );
        assert_eq!(row.text, "a漢e\u{301}z");
        assert_eq!(row.bits & p::ROW_WRAPPED, p::ROW_WRAPPED);
        let wide = row
            .runs
            .iter()
            .find(|r| r.attrs & p::ATTR_WIDE != 0)
            .expect("wide run");
        assert_eq!(wide.cols, 2);
        let clustered = row
            .runs
            .iter()
            .find(|r| r.attrs & p::ATTR_CLUSTERS != 0)
            .expect("cluster run");
        assert!(clustered.clusters.as_ref().unwrap().contains(&3));
        let cols: u16 = row.runs.iter().map(|r| r.cols).sum();
        assert_eq!(cols, 5);
    }

    #[test]
    fn text_only_rows_have_no_runs() {
        let line = Line::from_text("hello   ", &CellAttributes::default(), SEQ_ZERO, None);
        let row = check_decodes(
            encode_row(0, &line, &[], None, true, &mut LinkTable::default()),
            true,
        );
        assert_eq!(row.text, "hello");
        assert!(row.runs.is_empty());
    }

    #[test]
    fn links_get_stable_ids_reported_once() {
        let mut table = LinkTable::default();
        assert_eq!(table.id_for("https://a"), 1);
        assert_eq!(table.id_for("https://b"), 2);
        assert_eq!(table.id_for("https://a"), 1);
        let unsent = table.take_unsent();
        assert_eq!(unsent.iter().map(|l| l.id).collect::<Vec<_>>(), [1, 2]);
        assert!(table.take_unsent().is_empty());
    }

    #[test]
    fn hash_changes_with_style_and_images_not_only_text() {
        let plain = Line::from_text("x", &CellAttributes::default(), SEQ_ZERO, None);
        let mut attrs = CellAttributes::default();
        attrs.set_reverse(true);
        let reversed = Line::from_text("x", &attrs, SEQ_ZERO, None);
        let mut t = LinkTable::default();
        let a = hash_row(&encode_row(0, &plain, &[], None, false, &mut t));
        let b = hash_row(&encode_row(0, &reversed, &[], None, false, &mut t));
        assert_ne!(a, b);
        assert_eq!(
            a,
            hash_row(&encode_row(0, &plain, &[], None, false, &mut t))
        );

        let image_cell = |hash: u8| SerializedImageCell {
            line_idx: 0,
            cell_idx: 2,
            top_left: termwiz::image::TextureCoordinate::new_f32(0.0, 0.0),
            bottom_right: termwiz::image::TextureCoordinate::new_f32(1.0, 1.0),
            data_hash: [hash; 32],
            z_index: 0,
            padding_left: 0,
            padding_top: 0,
            padding_right: 0,
            padding_bottom: 0,
            image_id: None,
            placement_id: None,
        };
        let with_image = |hash| {
            check_decodes(
                encode_row(
                    0,
                    &plain,
                    &[image_cell(hash)],
                    None,
                    false,
                    &mut LinkTable::default(),
                ),
                false,
            )
        };
        let first = with_image(1);
        assert_eq!(first.bits & p::ROW_IMAGES, p::ROW_IMAGES);
        assert_eq!((first.images[0].col, first.images[0].cols), (2, 1));
        // Only the image differs: a frame must still resend the row.
        assert_ne!(hash_row(&first), a);
        assert_ne!(hash_row(&first), hash_row(&with_image(2)));
        // Thumbnails draw no images.
        let thumb = encode_row(0, &plain, &[image_cell(1)], None, true, &mut t);
        assert!(thumb.images.is_empty() && thumb.bits & p::ROW_IMAGES == 0);
    }
}
