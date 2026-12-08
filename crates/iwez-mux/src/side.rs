//! The short-lived `SetFocusedPane` session behind "Show on desktop" (DESIGN §4.3, §7.10).
//!
//! It runs on its own codec stream (a second channel on the host's SSH connection), so the main
//! session never has a focused pane and `wezterm cli` commands run outside a pane never target
//! the phone (`probe.md` §6). It sends `GetCodecVersion`, then `SetFocusedPane` under one
//! `ActionGrant`, and nothing else: no `SetClientId`, no subscriptions.

use crate::allowlist::{ActionGrant, SideWriter};
use crate::frames::FrameBuffer;
use crate::{PduTrace, CODEC_VERSION};
use codec::{DecodedPdu, Pdu};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// The whole side session, handshake included, ends within this.
const SIDE_TIMEOUT: Duration = Duration::from_secs(5);
/// The side session's replies are small; one read usually holds them.
const READ_CHUNK: usize = 4096;

/// Focuses `pane` on the desktop over its own mux session on `reader`/`writer`, and returns as
/// soon as the mux answers `SetFocusedPane` (Err with the mux's reason, a codec other than
/// [`CODEC_VERSION`], a stream failure, or no answer within 5 s). Serials start at
/// [`crate::FIRST_SERIAL`]; every PDU is traced with ` session=side`. The write half is shut
/// down before it returns.
pub async fn show_on_desktop<R, W>(
    reader: R,
    mut writer: W,
    pane: u64,
    trace: Option<PduTrace>,
) -> Result<(), String>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let focus = tokio::time::timeout(SIDE_TIMEOUT, focus(reader, &mut writer, pane, trace))
        .await
        .unwrap_or_else(|_| {
            Err(format!(
                "no answer within {} s",
                SIDE_TIMEOUT.as_secs()
            ))
        });
    // Best effort: the caller closes the stream either way.
    let _ = tokio::time::timeout(Duration::from_millis(500), writer.shutdown()).await;
    focus
}

async fn focus<R, W>(
    mut reader: R,
    writer: &mut W,
    pane: u64,
    trace: Option<PduTrace>,
) -> Result<(), String>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut w = SideWriter::new(trace);
    let mut buf = FrameBuffer::with_capacity(READ_CHUNK);

    let serial = w
        .get_codec_version()
        .map_err(|e| format!("encoding GetCodecVersion: {e:#}"))?;
    flush(&mut w, writer).await?;
    match reply(&mut reader, &mut buf, serial).await? {
        Pdu::GetCodecVersionResponse(v) if v.codec_vers == CODEC_VERSION => {}
        Pdu::GetCodecVersionResponse(v) => {
            return Err(format!(
                "the mux speaks codec {}, this build {CODEC_VERSION}",
                v.codec_vers
            ))
        }
        other => return Err(unexpected("GetCodecVersion", &other)),
    }

    let serial = w
        .set_focused_pane(ActionGrant::new(), pane)
        .map_err(|e| format!("encoding SetFocusedPane: {e:#}"))?;
    flush(&mut w, writer).await?;
    match reply(&mut reader, &mut buf, serial).await? {
        Pdu::UnitResponse(_) => Ok(()),
        other => Err(unexpected("SetFocusedPane", &other)),
    }
}

fn unexpected(request: &str, reply: &Pdu) -> String {
    match reply {
        Pdu::ErrorResponse(e) => e.reason.clone(),
        other => format!("unexpected reply {} to {request}", other.pdu_name()),
    }
}

async fn flush<W: AsyncWrite + Unpin>(w: &mut SideWriter, writer: &mut W) -> Result<(), String> {
    writer
        .write_all(&w.take_output())
        .await
        .map_err(|e| format!("writing to mux: {e}"))?;
    writer
        .flush()
        .await
        .map_err(|e| format!("writing to mux: {e}"))
}

/// The reply with `serial`. Other frames, pushes (serial 0) and replies to other serials (e.g.
/// the one `wezterm cli proxy` forwards, direct-e2e.md G2), are skipped by their length
/// without being decoded, as the main session's reader does.
async fn reply<R: AsyncRead + Unpin>(
    reader: &mut R,
    buf: &mut FrameBuffer,
    serial: u64,
) -> Result<Pdu, String> {
    loop {
        while let Some((header, frame)) = buf.next_frame().map_err(|e| e.to_string())? {
            if header.serial != serial {
                continue;
            }
            return match Pdu::decode(frame) {
                Ok(DecodedPdu {
                    pdu: Pdu::Invalid { .. },
                    ..
                })
                | Err(_) => Err(format!("undecodable reply (ident {})", header.ident)),
                Ok(DecodedPdu { pdu, .. }) => Ok(pdu),
            };
        }
        match reader.read_buf(buf.space(READ_CHUNK)).await {
            Ok(0) => return Err("the mux closed the stream".into()),
            Ok(_) => {}
            Err(e) => return Err(format!("reading from mux: {e}")),
        }
    }
}
