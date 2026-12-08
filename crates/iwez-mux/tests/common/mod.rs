//! Setup shared by the integration tests.

use codec::{DecodedPdu, Pdu};

/// The first whole PDU in `buf`, removed from it; None until one has fully arrived. Bytes that
/// can never decode panic, so a malformed request fails the test instead of stalling it. (Not
/// `Pdu::stream_decode`: its `copy_nonoverlapping` overlaps when several PDUs arrive at once.)
pub fn next_request(buf: &mut Vec<u8>) -> Option<DecodedPdu> {
    let mut cursor = std::io::Cursor::new(&buf[..]);
    match Pdu::decode(&mut cursor) {
        Ok(decoded) => {
            let used = cursor.position() as usize;
            buf.drain(..used);
            Some(decoded)
        }
        Err(err) => match err.root_cause().downcast_ref::<std::io::Error>() {
            Some(io) if io.kind() == std::io::ErrorKind::UnexpectedEof => None,
            _ => panic!("the client sent an undecodable request: {err:#}"),
        },
    }
}
