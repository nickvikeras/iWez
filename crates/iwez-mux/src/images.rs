//! Inline images (DESIGN §5): turning WezTerm's per-cell image references into row placements,
//! remembering which cell showed each image, the images the embedder asked for, and turning a
//! `GetImageCell` reply into an [`p::Image`].
//!
//! Image data is fetched only when the embedder asks for an id ([`crate::MuxClient::request_image`]):
//! it knows which images it holds and which its rows need. An id is fetched through the latest
//! cell that showed it, so an id the client has not yet seen in an encoded row waits until a row
//! with it is encoded. An id whose data can never be sent (too large, or a reply that does not
//! decode) is refused from then on without a fetch: ids are content-derived, so a retry cannot
//! help.

use crate::frames::{ImageDataReply, ImagePayload};
use codec::SerializedImageCell;
use iwez_proto as p;
use std::collections::{HashMap, HashSet, VecDeque};

/// `GetImageCell` requests a session keeps in flight; the rest wait their turn.
pub(crate) const MAX_IMAGE_FETCHES: usize = 2;
/// Cells remembered per client, one per image id; the least recently seen go first.
const MAX_ORIGINS: usize = 4096;
/// Requested ids waiting for a fetch; the oldest is dropped beyond this (the embedder asks again).
const MAX_WANTED: usize = 256;
/// Refused ids remembered; the oldest is forgotten beyond this.
const MAX_REFUSED: usize = 1024;
/// Longest image side sent to the embedder (the largest texture every iOS 27 GPU takes).
pub(crate) const MAX_IMAGE_SIDE: u32 = 16384;
/// Most bytes of one image sent to the embedder: the file, or every RGBA frame together. An
/// animation over it is sent as its first frame.
pub(crate) const MAX_IMAGE_BYTES: usize = 128 << 20;

/// The placement id of an image: the first 8 bytes, little-endian, of the SHA-256 WezTerm keys
/// its data by.
pub(crate) fn image_id(hash: &[u8; 32]) -> u64 {
    u64::from_le_bytes(hash[..8].try_into().expect("8 bytes"))
}

/// A cell that showed an image: where `GetImageCell` finds its data.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ImageOrigin {
    pub pane: u64,
    pub row: i64,
    pub col: usize,
    pub hash: [u8; 32],
}

/// The images of one client, kept across sessions: stable rows keep their numbers on the same mux.
#[derive(Default)]
pub(crate) struct ImageIndex {
    /// Per id, the cell that showed it last and when (a counter).
    origins: HashMap<u64, (u64, ImageOrigin)>,
    seen_counter: u64,
    /// Requested `(pane, id)`s in request order, without repeated ids.
    wanted: VecDeque<(u64, u64)>,
    /// Ids never fetched again, in the order they were refused.
    refused: HashSet<u64>,
    refused_order: VecDeque<u64>,
}

impl ImageIndex {
    /// Remembers that `origin` showed image `id`.
    pub fn seen(&mut self, id: u64, origin: ImageOrigin) {
        self.seen_counter += 1;
        self.origins.insert(id, (self.seen_counter, origin));
        if self.origins.len() > MAX_ORIGINS {
            // Forget the least recently seen quarter at once, so this stays amortized O(1).
            let mut by_age: Vec<(u64, u64)> = self
                .origins
                .iter()
                .map(|(id, (at, _))| (*at, *id))
                .collect();
            by_age.sort_unstable();
            for (_, id) in by_age.into_iter().take(MAX_ORIGINS / 4) {
                self.origins.remove(&id);
            }
        }
    }

    /// The embedder asked for image `id` of `pane`. A repeated id keeps its place.
    pub fn want(&mut self, pane: u64, id: u64) {
        if self.wanted.iter().any(|(_, w)| *w == id) {
            return;
        }
        self.wanted.push_back((pane, id));
        if self.wanted.len() > MAX_WANTED {
            self.wanted.pop_front();
        }
    }

    /// Takes up to `n` requested images whose cell is known and for which `busy` is false, in
    /// request order; the others keep waiting.
    pub fn take_ready(
        &mut self,
        n: usize,
        busy: impl Fn(u64) -> bool,
    ) -> Vec<(u64, u64, ImageOrigin)> {
        let mut ready = Vec::new();
        let mut i = 0;
        while ready.len() < n && i < self.wanted.len() {
            let (pane, id) = self.wanted[i];
            match self.origins.get(&id) {
                Some((_, origin)) if !busy(id) => {
                    self.wanted.remove(i);
                    ready.push((pane, id, *origin));
                }
                _ => i += 1,
            }
        }
        ready
    }

    /// A fetch of `id` ended: a request made for it while it was in flight is answered by it.
    pub fn fetched(&mut self, id: u64) {
        self.wanted.retain(|(_, w)| *w != id);
    }

    /// `id`'s data can never be sent; later requests for it are answered without a fetch.
    pub fn refuse(&mut self, id: u64) {
        self.fetched(id);
        if self.refused.insert(id) {
            self.refused_order.push_back(id);
            if self.refused_order.len() > MAX_REFUSED {
                if let Some(oldest) = self.refused_order.pop_front() {
                    self.refused.remove(&oldest);
                }
            }
        }
    }

    pub fn is_refused(&self, id: u64) -> bool {
        self.refused.contains(&id)
    }
}

/// The placements of one row: `cells` are the row's image cells (any order) and
/// `cell_pixels` the mux's cell size, which WezTerm's paddings are measured in (`None` when the
/// pane reports no pixel size: paddings are then left out). Neighbouring cells that continue the
/// same slice of an image merge into one placement, as WezTerm draws them edge to edge.
pub(crate) fn placements(
    cells: &[SerializedImageCell],
    cell_pixels: Option<(f32, f32)>,
) -> Vec<p::ImagePlacement> {
    let mut cells: Vec<&SerializedImageCell> = cells.iter().collect();
    // WezTerm keeps a cell's images sorted by z; the stable sort keeps that order per cell.
    cells.sort_by_key(|c| c.cell_idx);
    let (cell_w, cell_h) = cell_pixels.unwrap_or((0.0, 0.0));
    let fraction = |px: u16, cell: f32| if cell > 0.0 { px as f32 / cell } else { 0.0 };
    // Per placement: the right padding of its last cell, which ends the merge if not zero.
    let mut out: Vec<(p::ImagePlacement, u16)> = Vec::new();
    for c in cells {
        let Ok(col) = u16::try_from(c.cell_idx) else {
            continue;
        };
        let id = image_id(&c.data_hash);
        let left = fraction(c.padding_left, cell_w);
        let top = fraction(c.padding_top, cell_h);
        let quad_y = [top, 1.0 + top - fraction(c.padding_bottom, cell_h)];
        let tex = [
            *c.top_left.x,
            *c.top_left.y,
            *c.bottom_right.x,
            *c.bottom_right.y,
        ];
        let right = fraction(c.padding_right, cell_w);
        let continues = out.iter_mut().rev().find(|(prev, prev_right)| {
            *prev_right == 0
                && prev.image == id
                && prev.z == c.z_index
                && prev.col as usize + prev.cols as usize == c.cell_idx
                && prev.quad[0] == left
                && [prev.quad[1], prev.quad[3]] == quad_y
                && prev.tex[2] == tex[0]
                && [prev.tex[1], prev.tex[3]] == [tex[1], tex[3]]
        });
        match continues {
            Some((prev, prev_right)) if prev.cols < u16::MAX => {
                prev.cols += 1;
                prev.quad[2] = prev.cols as f32 + left - right;
                prev.tex[2] = tex[2];
                *prev_right = c.padding_right;
            }
            _ => out.push((
                p::ImagePlacement {
                    col,
                    cols: 1,
                    z: c.z_index,
                    image: id,
                    quad: [left, quad_y[0], 1.0 + left - right, quad_y[1]],
                    tex,
                },
                c.padding_right,
            )),
        }
    }
    let mut placements: Vec<p::ImagePlacement> = out.into_iter().map(|(p, _)| p).collect();
    // In z order, as WezTerm stacks a cell's images; equal z in column order. So the
    // placements under the text (z < 0) come first (§5 draw order).
    placements.sort_by_key(|p| p.z);
    placements
}

/// The image the embedder receives for a `GetImageCell` reply about image `id`, and whether the
/// id is to be refused from now on (its data can never be sent).
pub(crate) fn image_from_reply(id: u64, data: Option<ImageDataReply>) -> (p::Image, bool) {
    let unavailable = |reason: String, refuse: bool| {
        (
            p::Image {
                id,
                content: p::ImageContent::Unavailable(reason),
            },
            refuse,
        )
    };
    let Some(data) = data else {
        return unavailable("the mux no longer holds the image".into(), false);
    };
    if image_id(&data.hash) != id {
        return unavailable("the mux answered with another image".into(), false);
    }
    let content = match data.data {
        ImagePayload::EncodedFile(bytes) | ImagePayload::EncodedLease(bytes) => {
            p::ImageContent::Encoded(bytes)
        }
        ImagePayload::Rgba8 {
            data,
            width,
            height,
            ..
        } => match rgba(width, height, vec![(data, 0)]) {
            Ok(content) => content,
            Err(reason) => return unavailable(reason, true),
        },
        ImagePayload::AnimRgba8 {
            width,
            height,
            durations,
            frames: bounded,
            ..
        } => {
            let mut frames: Vec<(Vec<u8>, u32)> = bounded
                .frames
                .into_iter()
                .zip(
                    durations
                        .into_iter()
                        .chain(std::iter::repeat(std::time::Duration::ZERO)),
                )
                .map(|(rgba, d)| (rgba, d.as_millis().min(u32::MAX as u128) as u32))
                .collect();
            // Frames past MAX_IMAGE_BYTES were dropped while decoding: the image shows still.
            if bounded.truncated {
                frames.truncate(1);
            }
            match rgba(width, height, frames) {
                Ok(content) => content,
                Err(reason) => return unavailable(reason, true),
            }
        }
    };
    (p::Image { id, content }, false)
}

/// Checks RGBA frames against their size and the limits.
fn rgba(width: u32, height: u32, frames: Vec<(Vec<u8>, u32)>) -> Result<p::ImageContent, String> {
    if width == 0 || height == 0 || frames.is_empty() {
        return Err("the image has no pixels".into());
    }
    if width > MAX_IMAGE_SIDE || height > MAX_IMAGE_SIDE {
        return Err(format!("{width}×{height} image is too large"));
    }
    let frame_len = width as usize * height as usize * 4;
    if frame_len > MAX_IMAGE_BYTES {
        return Err(format!("{width}×{height} image is too large"));
    }
    if frames.iter().any(|(rgba, _)| rgba.len() != frame_len) {
        return Err(format!("image frames do not hold {width}×{height} pixels"));
    }
    Ok(p::ImageContent::Rgba {
        width,
        height,
        frames: frames
            .into_iter()
            .map(|(rgba, duration_ms)| p::ImageFrame { rgba, duration_ms })
            .collect(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::frames::BoundedFrames;
    use termwiz::image::TextureCoordinate;

    fn cell(
        col: usize,
        hash: u8,
        z: i32,
        tl: (f32, f32),
        br: (f32, f32),
        pad: [u16; 4],
    ) -> SerializedImageCell {
        SerializedImageCell {
            line_idx: 0,
            cell_idx: col,
            top_left: TextureCoordinate::new_f32(tl.0, tl.1),
            bottom_right: TextureCoordinate::new_f32(br.0, br.1),
            data_hash: [hash; 32],
            z_index: z,
            padding_left: pad[0],
            padding_top: pad[1],
            padding_right: pad[2],
            padding_bottom: pad[3],
            image_id: None,
            placement_id: None,
        }
    }

    #[test]
    fn a_row_of_one_image_slice_is_one_placement() {
        // A 3-cell-wide image row as WezTerm slices it: x advances by a third per cell, and the
        // last cell is only partly covered (padding_right 4 of a 10 px cell).
        let third = 1.0f32 / 3.0;
        let cells = vec![
            cell(5, 1, 0, (2.0 * third, 0.25), (1.0, 0.5), [0, 0, 4, 0]),
            cell(3, 1, 0, (0.0, 0.25), (third, 0.5), [0, 0, 0, 0]),
            cell(4, 1, 0, (third, 0.25), (2.0 * third, 0.5), [0, 0, 0, 0]),
        ];
        let got = placements(&cells, Some((10.0, 20.0)));
        assert_eq!(
            got,
            vec![p::ImagePlacement {
                col: 3,
                cols: 3,
                z: 0,
                image: image_id(&[1; 32]),
                quad: [0.0, 0.0, 2.6, 1.0],
                tex: [0.0, 0.25, 1.0, 0.5],
            }]
        );
    }

    #[test]
    fn padding_offsets_the_quad_and_stacked_images_keep_z_order() {
        let cells = vec![
            // Kitty: two images on the same cell; the one under the text (z < 0) sorts first.
            cell(0, 2, 5, (0.0, 0.0), (0.5, 1.0), [2, 4, 0, 0]),
            cell(1, 2, 5, (0.5, 0.0), (1.0, 1.0), [2, 4, 0, 8]),
            cell(0, 3, -1, (0.0, 0.0), (1.0, 1.0), [0, 0, 0, 0]),
        ];
        let got = placements(&cells, Some((8.0, 16.0)));
        assert_eq!(got.len(), 3, "{got:?}");
        assert_eq!((got[0].col, got[0].cols, got[0].z), (0, 1, -1));
        // Padding left 2 px and top 4 px of an 8×16 cell shift every cell of the image alike.
        assert_eq!(
            (got[1].col, got[1].cols, got[1].quad),
            (0, 1, [0.25, 0.25, 1.25, 1.25])
        );
        // The bottom padding differs, so the second cell does not merge into the first.
        assert_eq!(
            (got[2].col, got[2].cols, got[2].quad),
            (1, 1, [0.25, 0.25, 1.25, 0.75])
        );
        // No pixel size: paddings are left out.
        let no_pixels = placements(&cells[..1], None);
        assert_eq!(no_pixels[0].quad, [0.0, 0.0, 1.0, 1.0]);
    }

    #[test]
    fn requests_wait_for_their_origin_and_respect_busy_ids() {
        let mut index = ImageIndex::default();
        let origin = |row| ImageOrigin {
            pane: 1,
            row,
            col: 0,
            hash: [9; 32],
        };
        index.want(1, 10);
        index.want(1, 11);
        index.want(1, 10);
        assert!(
            index.take_ready(2, |_| false).is_empty(),
            "no origin known yet"
        );
        index.seen(11, origin(4));
        index.seen(10, origin(5));
        index.seen(10, origin(6));
        assert_eq!(index.take_ready(2, |id| id == 10), vec![(1, 11, origin(4))]);
        assert_eq!(index.take_ready(2, |_| false), vec![(1, 10, origin(6))]);
        assert!(index.take_ready(2, |_| false).is_empty());

        // Asked for again while its fetch is in flight: the fetch answers it.
        index.want(1, 10);
        index.fetched(10);
        assert!(index.take_ready(2, |_| false).is_empty());
        // A refused id is never fetched again.
        index.want(1, 11);
        index.refuse(11);
        assert!(index.is_refused(11) && !index.is_refused(10));
        assert!(index.take_ready(2, |_| false).is_empty());
    }

    #[test]
    fn replies_become_images_within_the_limits() {
        let hash = [7u8; 32];
        let id = image_id(&hash);
        let reply = |data| Some(ImageDataReply { data, hash });
        let rgba = |w: u32, h: u32| vec![0u8; (w * h * 4) as usize];
        let unavailable = |(image, refuse): (p::Image, bool)| {
            matches!(image.content, p::ImageContent::Unavailable(_)).then_some(refuse)
        };
        // Gone from the mux, or another image: a later fetch may still work.
        assert_eq!(unavailable(image_from_reply(id, None)), Some(false));
        assert_eq!(
            unavailable(image_from_reply(
                id + 1,
                reply(ImagePayload::EncodedLease(vec![1, 2]))
            )),
            Some(false)
        );
        assert_eq!(
            image_from_reply(id, reply(ImagePayload::EncodedLease(vec![1, 2]))),
            (
                p::Image {
                    id,
                    content: p::ImageContent::Encoded(vec![1, 2])
                },
                false
            )
        );
        let (still, _) = image_from_reply(
            id,
            reply(ImagePayload::Rgba8 {
                data: rgba(3, 2),
                width: 3,
                height: 2,
                _hash: hash,
            }),
        );
        assert!(
            matches!(still.content, p::ImageContent::Rgba { width: 3, height: 2, ref frames } if frames.len() == 1)
        );
        // Pixels that do not match their size can never be sent.
        assert_eq!(
            unavailable(image_from_reply(
                id,
                reply(ImagePayload::Rgba8 {
                    data: rgba(3, 1),
                    width: 3,
                    height: 2,
                    _hash: hash,
                }),
            )),
            Some(true)
        );
        let animation = |truncated| {
            image_from_reply(
                id,
                reply(ImagePayload::AnimRgba8 {
                    width: 1,
                    height: 1,
                    durations: vec![std::time::Duration::from_millis(70)],
                    frames: BoundedFrames {
                        frames: vec![rgba(1, 1), rgba(1, 1)],
                        truncated,
                    },
                    _hashes: vec![],
                }),
            )
            .0
        };
        let p::ImageContent::Rgba { frames, .. } = animation(false).content else {
            panic!("{:?}", animation(false))
        };
        // A frame without a duration shows for 0 ms; the client applies its minimum.
        assert_eq!(
            frames.iter().map(|f| f.duration_ms).collect::<Vec<_>>(),
            vec![70, 0]
        );
        // Frames dropped while decoding: the first frame alone, a still image.
        let p::ImageContent::Rgba { frames, .. } = animation(true).content else {
            panic!("{:?}", animation(true))
        };
        assert_eq!(frames.len(), 1);
    }
}
