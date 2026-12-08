//! Codec frame parsing without I/O (DESIGN §4.3, §4.4; direct-e2e.md §6).
//!
//! A codec frame is `len:leb128 serial:leb128 ident:leb128 payload`, where `len` counts the
//! serial, ident and payload bytes and bit 63 of `len` marks a zstd-compressed payload
//! (`codec/src/lib.rs` `encode_raw`/`decode_raw`). The reader splits frames itself, so an
//! undecodable payload can be skipped by its length without losing the stream.

use crate::images::MAX_IMAGE_BYTES;
use mux::renderable::{RenderableDimensions, StableCursorPosition};
use serde::de::{self, DeserializeSeed, Deserializer, SeqAccess, Visitor};
use serde::Deserialize;
use std::ops::Range;
use std::time::Duration;

/// codec ident of `GetPaneRenderChangesResponse` (`codec/src/lib.rs` `pdu!` table).
pub(crate) const IDENT_RENDER_CHANGES_RESPONSE: u64 = 25;
/// codec ident of `GetImageCellResponse` (`codec/src/lib.rs` `pdu!` table).
pub(crate) const IDENT_IMAGE_CELL_RESPONSE: u64 = 47;
const COMPRESSED_MASK: u64 = 1 << 63;
/// Largest frame accepted. The biggest real frames are full-viewport pushes, scrollback replies
/// (a few MB at most) and image data; anything larger is a corrupt length, except an image
/// reply (WezTerm caps each image frame at 100 MB of pixels, not an animation's total), which is
/// discarded as it arrives ([`FrameHeader::oversized`]).
pub(crate) const MAX_FRAME_LEN: u64 = 256 << 20;
/// An empty reader buffer whose capacity grew past this (for a large image reply) is shrunk.
const SHRINK_ABOVE: usize = 4 << 20;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FrameHeader {
    /// Bytes of the whole frame, including the length varint.
    pub total_len: usize,
    /// Bytes before the payload (the three varints).
    pub header_len: usize,
    pub serial: u64,
    pub ident: u64,
    pub compressed: bool,
    /// An image reply longer than [`MAX_FRAME_LEN`]: [`FrameBuffer`] yields its header alone and
    /// discards its bytes as they arrive.
    pub oversized: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum FrameError {
    VarintOverflow,
    /// `len` is smaller than the serial and ident varints it must contain.
    BadSizes {
        len: u64,
        serial: u64,
        ident: u64,
    },
    TooLarge(u64),
}

impl std::fmt::Display for FrameError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FrameError::VarintOverflow => write!(f, "codec frame: leb128 value overflows u64"),
            FrameError::BadSizes { len, serial, ident } => {
                write!(f, "codec frame: sizes don't make sense (len {len}, serial {serial}, ident {ident})")
            }
            FrameError::TooLarge(len) => {
                write!(f, "codec frame: length {len} exceeds {MAX_FRAME_LEN}")
            }
        }
    }
}

/// Reads one unsigned leb128 value at `*pos`. `Ok(None)`: the buffer ends inside the value.
fn read_varint(buf: &[u8], pos: &mut usize) -> Result<Option<u64>, FrameError> {
    let mut value = 0u64;
    let mut shift = 0u32;
    loop {
        let Some(&byte) = buf.get(*pos) else {
            return Ok(None);
        };
        *pos += 1;
        let bits = (byte & 0x7f) as u64;
        if shift == 63 && bits > 1 || shift > 63 {
            return Err(FrameError::VarintOverflow);
        }
        value |= bits << shift;
        if byte & 0x80 == 0 {
            return Ok(Some(value));
        }
        shift += 7;
    }
}

/// Parses the header of the frame at the start of `buf`. `Ok(None)`: more bytes are needed to
/// read the header. The caller still has to check that `total_len` bytes are available.
pub(crate) fn parse_header(buf: &[u8]) -> Result<Option<FrameHeader>, FrameError> {
    let mut pos = 0;
    let Some(raw_len) = read_varint(buf, &mut pos)? else {
        return Ok(None);
    };
    let len_bytes = pos;
    let (len, compressed) = (raw_len & !COMPRESSED_MASK, raw_len & COMPRESSED_MASK != 0);
    let Some(serial) = read_varint(buf, &mut pos)? else {
        return Ok(None);
    };
    let Some(ident) = read_varint(buf, &mut pos)? else {
        return Ok(None);
    };
    let oversized = len > MAX_FRAME_LEN;
    if oversized && (ident != IDENT_IMAGE_CELL_RESPONSE || serial == 0) {
        return Err(FrameError::TooLarge(len));
    }
    if ((pos - len_bytes) as u64) > len {
        return Err(FrameError::BadSizes { len, serial, ident });
    }
    Ok(Some(FrameHeader {
        total_len: len_bytes + len as usize,
        header_len: pos,
        serial,
        ident,
        compressed,
        oversized,
    }))
}

/// Accumulates stream bytes and yields whole frames.
#[derive(Default)]
pub(crate) struct FrameBuffer {
    buf: Vec<u8>,
    start: usize,
    /// Bytes of an oversized frame still to discard.
    skip: usize,
}

impl FrameBuffer {
    pub fn with_capacity(capacity: usize) -> Self {
        FrameBuffer {
            buf: Vec::with_capacity(capacity),
            start: 0,
            skip: 0,
        }
    }

    /// The next whole frame, as its header and its bytes (length varint included). An oversized
    /// frame comes as its header with no bytes, as soon as the header is in; its bytes are then
    /// discarded as they arrive.
    pub fn next_frame(&mut self) -> Result<Option<(FrameHeader, &[u8])>, FrameError> {
        if self.skip > 0 {
            let discard = self.skip.min(self.buf.len() - self.start);
            self.start += discard;
            self.skip -= discard;
            if self.skip > 0 {
                return Ok(None);
            }
        }
        let pending = &self.buf[self.start..];
        let Some(header) = parse_header(pending)? else {
            return Ok(None);
        };
        if header.oversized {
            self.skip = header.total_len;
            return Ok(Some((header, &[])));
        }
        if pending.len() < header.total_len {
            return Ok(None);
        }
        let begin = self.start;
        self.start += header.total_len;
        Ok(Some((header, &self.buf[begin..begin + header.total_len])))
    }

    /// Drops consumed bytes and returns the buffer to read more bytes into.
    pub fn space(&mut self, min_free: usize) -> &mut Vec<u8> {
        if self.start > 0 {
            self.buf.drain(..self.start);
            self.start = 0;
        }
        if self.buf.is_empty() && self.buf.capacity() > SHRINK_ABOVE {
            self.buf.shrink_to(min_free);
        }
        self.buf.reserve(min_free);
        &mut self.buf
    }

    #[cfg(test)]
    pub fn extend(&mut self, bytes: &[u8]) {
        self.space(bytes.len()).extend_from_slice(bytes);
    }
}

/// Head of `GetPaneRenderChangesResponse`, in the field order of `codec/src/lib.rs`
/// (`pane_id, mouse_grabbed, cursor_position, dimensions, dirty_lines, title, …`). varbincode is
/// a plain sequential encoding, so deserializing this prefix and ignoring the rest is exact.
#[derive(Deserialize, Debug, Clone)]
pub(crate) struct RenderHead {
    pub pane_id: usize,
    pub mouse_grabbed: bool,
    pub cursor_position: StableCursorPosition,
    pub dimensions: RenderableDimensions,
    pub dirty_lines: Vec<Range<isize>>,
    pub title: String,
}

/// Decodes only the head of a render push payload (DESIGN §4.4 HeadOnly).
pub(crate) fn decode_head(payload: &[u8], compressed: bool) -> anyhow::Result<RenderHead> {
    if compressed {
        let mut z = zstd::Decoder::new(payload)?;
        let mut de = varbincode::Deserializer::new(&mut z);
        Ok(RenderHead::deserialize(&mut de)?)
    } else {
        let mut r = payload;
        let mut de = varbincode::Deserializer::new(&mut r);
        Ok(RenderHead::deserialize(&mut de)?)
    }
}

/// `GetImageCellResponse` (`codec/src/lib.rs`) with its `ImageData` and `ImageDataType`
/// (`wezterm-cell/src/image.rs`) mirrored field for field and variant for variant, so it
/// decodes the same varbincode bytes. Through WezTerm's own types, an `EncodedLease` (how the
/// mux keeps most iTerm2 images: the file bytes, swapped out to its blob store) deserializes
/// into WezTerm's process-wide blob store, which only a WezTerm process sets up; here its bytes
/// stay a plain `Vec<u8>`.
///
/// Decoding holds at most about [`MAX_IMAGE_BYTES`] of image bytes: a file or frame longer than
/// that fails the decode before it is read, and an animation keeps its frames only up to that
/// total ([`BoundedFrames`]). Fields named with a leading `_` are decoded only to keep the
/// sequence aligned.
#[derive(Deserialize, Debug)]
pub(crate) struct ImageCellReply {
    _pane_id: usize,
    pub data: Option<ImageDataReply>,
}

#[cfg(test)]
impl ImageCellReply {
    /// A reply carrying `data`, as the reader decodes one.
    pub fn new(data: Option<ImageDataReply>) -> Self {
        ImageCellReply { _pane_id: 0, data }
    }
}

/// `ImageData`: the `Mutex<ImageDataType>` and `Arc` around it serialize as their contents.
#[derive(Deserialize, Debug)]
pub(crate) struct ImageDataReply {
    pub data: ImagePayload,
    /// SHA-256 the mux keys the image by (`ImageData::hash`).
    pub hash: [u8; 32],
}

/// `ImageDataType`, in its declaration order (WezTerm builds it with the `std` feature, so
/// `EncodedLease` is present).
#[derive(Deserialize, Debug)]
pub(crate) enum ImagePayload {
    EncodedFile(#[serde(deserialize_with = "bounded_bytes")] Vec<u8>),
    EncodedLease(#[serde(deserialize_with = "bounded_bytes")] Vec<u8>),
    Rgba8 {
        #[serde(deserialize_with = "bounded_bytes")]
        data: Vec<u8>,
        width: u32,
        height: u32,
        _hash: [u8; 32],
    },
    AnimRgba8 {
        width: u32,
        height: u32,
        durations: Vec<Duration>,
        frames: BoundedFrames,
        _hashes: Vec<[u8; 32]>,
    },
}

/// The frames of an `AnimRgba8` that fit [`MAX_IMAGE_BYTES`] together, in order; the frames past
/// it are read and dropped one at a time.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct BoundedFrames {
    pub frames: Vec<Vec<u8>>,
    /// Some frames were dropped.
    pub truncated: bool,
}

impl<'de> Deserialize<'de> for BoundedFrames {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        frames_within(d, MAX_IMAGE_BYTES)
    }
}

/// [`BoundedFrames`] with frames kept up to `limit` bytes together (each frame at most `limit`).
fn frames_within<'de, D: Deserializer<'de>>(d: D, limit: usize) -> Result<BoundedFrames, D::Error> {
    struct Frames(usize);
    impl<'de> Visitor<'de> for Frames {
        type Value = BoundedFrames;
        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            f.write_str("animation frames")
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<BoundedFrames, A::Error> {
            let mut kept = BoundedFrames {
                frames: Vec::new(),
                truncated: false,
            };
            let mut total = 0usize;
            while let Some(frame) = seq.next_element_seed(Bytes(self.0))? {
                total = total.saturating_add(frame.len());
                if kept.truncated || total > self.0 {
                    kept.truncated = true;
                } else {
                    kept.frames.push(frame);
                }
            }
            Ok(kept)
        }
    }
    d.deserialize_seq(Frames(limit))
}

/// A byte sequence of at most `self.0` bytes; a longer one fails before it is read.
struct Bytes(usize);

impl<'de> DeserializeSeed<'de> for Bytes {
    type Value = Vec<u8>;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Vec<u8>, D::Error> {
        d.deserialize_seq(self)
    }
}

impl<'de> Visitor<'de> for Bytes {
    type Value = Vec<u8>;
    fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        write!(f, "at most {} image bytes", self.0)
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Vec<u8>, A::Error> {
        let len = seq.size_hint().unwrap_or(0);
        if len > self.0 {
            return Err(de::Error::custom(format!(
                "{len} image bytes exceed {}",
                self.0
            )));
        }
        let mut out = Vec::with_capacity(len);
        while let Some(byte) = seq.next_element::<u8>()? {
            if out.len() == self.0 {
                return Err(de::Error::custom(format!("image bytes exceed {}", self.0)));
            }
            out.push(byte);
        }
        Ok(out)
    }
}

fn bounded_bytes<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
    Bytes(MAX_IMAGE_BYTES).deserialize(d)
}

/// Decodes a `GetImageCellResponse` payload.
pub(crate) fn decode_image_reply(
    payload: &[u8],
    compressed: bool,
) -> anyhow::Result<ImageCellReply> {
    if compressed {
        let mut z = zstd::Decoder::new(payload)?;
        let mut de = varbincode::Deserializer::new(&mut z);
        Ok(ImageCellReply::deserialize(&mut de)?)
    } else {
        let mut r = payload;
        let mut de = varbincode::Deserializer::new(&mut r);
        Ok(ImageCellReply::deserialize(&mut de)?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use codec::{GetLines, ListPanes, Pdu};

    fn encode(pdu: &Pdu, serial: u64) -> Vec<u8> {
        let mut out = vec![];
        pdu.encode(&mut out, serial).unwrap();
        out
    }

    #[test]
    fn header_matches_codec_encoding() {
        let bytes = encode(&Pdu::ListPanes(ListPanes {}), 300);
        let h = parse_header(&bytes).unwrap().unwrap();
        assert_eq!(h.serial, 300);
        assert_eq!(h.ident, 3);
        assert_eq!(h.total_len, bytes.len());
        assert!(!h.compressed);
        // serial 300 is a 2-byte varint: len(1) + serial(2) + ident(1).
        assert_eq!(h.header_len, 4);
    }

    /// Decodes what the mux sends for `data` through the mirror types.
    fn image_reply_round_trip(data: Option<termwiz::image::ImageDataType>) -> ImageCellReply {
        use termwiz::image::ImageData;
        let pdu = Pdu::GetImageCellResponse(codec::GetImageCellResponse {
            pane_id: 3,
            data: data.map(|d| std::sync::Arc::new(ImageData::with_data(d))),
        });
        let bytes = encode(&pdu, 120);
        let h = parse_header(&bytes).unwrap().unwrap();
        assert_eq!(h.ident, IDENT_IMAGE_CELL_RESPONSE);
        decode_image_reply(&bytes[h.header_len..], h.compressed).unwrap()
    }

    #[test]
    fn image_replies_decode_through_the_mirror_types() {
        use termwiz::image::ImageDataType;
        assert!(image_reply_round_trip(None).data.is_none());

        // Large enough that the codec compresses it.
        let pixels: Vec<u8> = (0..64 * 32 * 4).map(|i| (i % 251) as u8).collect();
        let still = ImageDataType::new_single_frame(64, 32, pixels.clone());
        let expected_hash = still.compute_hash();
        let reply = image_reply_round_trip(Some(still)).data.unwrap();
        assert_eq!(reply.hash, expected_hash);
        match reply.data {
            ImagePayload::Rgba8 {
                data,
                width,
                height,
                ..
            } => assert_eq!((data, width, height), (pixels.clone(), 64, 32)),
            other => panic!("{other:?}"),
        }

        let frames = vec![vec![1u8; 2 * 2 * 4], vec![2u8; 2 * 2 * 4]];
        let animation = ImageDataType::AnimRgba8 {
            width: 2,
            height: 2,
            durations: vec![Duration::from_millis(40), Duration::from_millis(1500)],
            hashes: frames
                .iter()
                .map(|f| ImageDataType::hash_bytes(f))
                .collect(),
            frames: frames.clone(),
        };
        match image_reply_round_trip(Some(animation)).data.unwrap().data {
            ImagePayload::AnimRgba8 {
                width,
                height,
                durations,
                frames: got,
                ..
            } => {
                assert_eq!((width, height), (2, 2));
                assert_eq!(
                    durations,
                    vec![Duration::from_millis(40), Duration::from_millis(1500)]
                );
                assert_eq!(
                    got,
                    BoundedFrames {
                        frames,
                        truncated: false
                    }
                );
            }
            other => panic!("{other:?}"),
        }

        let file = b"\x89PNG\r\n\x1a\n not really a png".to_vec();
        match image_reply_round_trip(Some(ImageDataType::EncodedFile(file.clone())))
            .data
            .unwrap()
            .data
        {
            ImagePayload::EncodedFile(got) => assert_eq!(got, file),
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn compressed_flag_is_read_from_len_bit_63() {
        // A GetLines with many ranges serializes above the 32-byte compression threshold.
        let lines = (0..200).map(|i| i * 3..i * 3 + 1).collect();
        let bytes = encode(&Pdu::GetLines(GetLines { pane_id: 7, lines }), 101);
        let h = parse_header(&bytes).unwrap().unwrap();
        assert!(h.compressed);
        assert_eq!(h.total_len, bytes.len());
        assert_eq!(h.ident, 22);
    }

    #[test]
    fn partial_header_and_partial_payload_wait_for_more_bytes() {
        let bytes = encode(&Pdu::ListPanes(ListPanes {}), 1000);
        for cut in 0..bytes.len() {
            let mut fb = FrameBuffer::default();
            fb.extend(&bytes[..cut]);
            assert!(fb.next_frame().unwrap().is_none(), "cut at {cut}");
            fb.extend(&bytes[cut..]);
            let (h, frame) = fb.next_frame().unwrap().unwrap();
            assert_eq!(frame, &bytes[..]);
            assert_eq!(h.serial, 1000);
            assert!(fb.next_frame().unwrap().is_none());
        }
    }

    #[test]
    fn frames_split_back_to_back() {
        let mut stream = encode(&Pdu::ListPanes(ListPanes {}), 100);
        stream.extend(encode(&Pdu::Ping(codec::Ping {}), 101));
        let mut fb = FrameBuffer::default();
        fb.extend(&stream);
        assert_eq!(fb.next_frame().unwrap().unwrap().0.serial, 100);
        assert_eq!(fb.next_frame().unwrap().unwrap().0.serial, 101);
        assert!(fb.next_frame().unwrap().is_none());
    }

    fn varint(mut v: u64) -> Vec<u8> {
        let mut out = vec![];
        loop {
            let b = (v & 0x7f) as u8;
            v >>= 7;
            if v == 0 {
                out.push(b);
                return out;
            }
            out.push(b | 0x80);
        }
    }

    #[test]
    fn corrupt_lengths_are_errors() {
        // len 1 cannot hold a serial and an ident varint.
        assert!(matches!(
            parse_header(&[1, 0, 0]),
            Err(FrameError::BadSizes { .. })
        ));
        // len above MAX_FRAME_LEN, for anything but an image reply.
        let mut huge = varint(MAX_FRAME_LEN + 1);
        huge.extend(varint(101));
        huge.extend(varint(22));
        assert!(matches!(parse_header(&huge), Err(FrameError::TooLarge(_))));
        // 11 continuation bytes overflow u64.
        assert_eq!(parse_header(&[0xff; 11]), Err(FrameError::VarintOverflow));
    }

    #[test]
    fn an_oversized_image_reply_is_discarded_as_it_arrives_and_the_stream_goes_on() {
        let len = MAX_FRAME_LEN + 1000;
        let mut header = varint(len);
        header.extend(varint(105));
        header.extend(varint(IDENT_IMAGE_CELL_RESPONSE));
        let total = varint(len).len() + len as usize;
        let mut fb = FrameBuffer::default();
        fb.extend(&header);
        let (h, bytes) = fb.next_frame().unwrap().expect("the header alone");
        assert!(h.oversized && bytes.is_empty());
        assert_eq!(
            (h.serial, h.ident, h.total_len),
            (105, IDENT_IMAGE_CELL_RESPONSE, total)
        );
        // The rest arrives in chunks and is dropped; the buffer never holds more than a chunk.
        let chunk = vec![0u8; 1 << 20];
        let mut left = total - header.len();
        while left > 0 {
            let n = left.min(chunk.len());
            fb.extend(&chunk[..n]);
            left -= n;
            assert!(fb.next_frame().unwrap().is_none());
            assert!(fb.buf.capacity() <= SHRINK_ABOVE);
        }
        let next = encode(&Pdu::ListPanes(ListPanes {}), 106);
        fb.extend(&next);
        let (h, bytes) = fb.next_frame().unwrap().expect("the frame after it");
        assert_eq!((h.serial, bytes), (106, &next[..]));
    }

    #[test]
    fn image_bytes_are_bounded_while_decoding() {
        fn encode_value<T: serde::Serialize>(value: &T) -> Vec<u8> {
            let mut out = vec![];
            value
                .serialize(&mut varbincode::Serializer::new(&mut out))
                .unwrap();
            out
        }
        // Three 4-byte frames, then a trailing value that must still decode in place.
        let frames = encode_value(&(vec![vec![1u8; 4], vec![2u8; 4], vec![3u8; 4]], 7u32));
        let mut r = &frames[..];
        let mut de = varbincode::Deserializer::new(&mut r);
        let kept = frames_within(&mut de, 10).unwrap();
        assert_eq!(
            kept,
            BoundedFrames {
                frames: vec![vec![1; 4], vec![2; 4]],
                truncated: true
            }
        );
        assert_eq!(u32::deserialize(&mut de).unwrap(), 7);
        // A frame or file longer than the limit fails before it is read.
        let long = encode_value(&vec![vec![0u8; 11]]);
        let mut r = &long[..];
        assert!(frames_within(&mut varbincode::Deserializer::new(&mut r), 10).is_err());
        let file = encode_value(&vec![0u8; 11]);
        let mut r = &file[..];
        assert!(Bytes(10)
            .deserialize(&mut varbincode::Deserializer::new(&mut r))
            .is_err());
    }
}
