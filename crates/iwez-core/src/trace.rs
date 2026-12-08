//! The PDU trace file (§4.3 safety proof): MuxClient's line per outgoing PDU, plus one
//! `# session start …` header per session, main or side (scripts/pdu-trace-check.sh counts and
//! skips headers). A header with ` side=` precedes a side session, whose lines end in
//! ` session=side` and may interleave with the main session's lines.

use parking_lot::Mutex;
use std::io::Write;

/// Append-only file shared by every session of one host. Each line is ONE `write` on an
/// unbuffered `O_APPEND` file, so lines never interleave, and each is in the kernel (page cache)
/// when the call returns: another process reading the file sees it, and a crash of this process
/// loses no line already written. There is no fsync, so a power loss can.
pub(crate) struct PduTraceFile {
    file: Mutex<std::fs::File>,
}

impl PduTraceFile {
    pub fn open(path: &str) -> std::io::Result<Self> {
        if let Some(dir) = std::path::Path::new(path)
            .parent()
            .filter(|d| !d.as_os_str().is_empty())
        {
            std::fs::create_dir_all(dir)?;
        }
        let file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)?;
        Ok(PduTraceFile {
            file: Mutex::new(file),
        })
    }

    pub fn write_line(&self, line: &str) {
        let mut buf = String::with_capacity(line.len() + 1);
        buf.push_str(line);
        buf.push('\n');
        let _ = self.file.lock().write_all(buf.as_bytes());
    }

    /// `# session start host=<via>:<port> transport=<streamlocal|exec> socket=<path> t=<unix_ms>`
    pub fn write_session_header(&self, via: &str, port: u16, transport: &str, socket_path: &str) {
        self.write_line(&format!(
            "# session start host={via}:{port} transport={transport} socket={socket_path} t={}",
            crate::unix_ms()
        ));
    }

    /// `# session start host=<via>:<port> transport=<…> socket=<path> side=<purpose> t=<unix_ms>`,
    /// before the lines of a short-lived side session (§4.3), which end in ` session=side`.
    pub fn write_side_session_header(
        &self,
        via: &str,
        port: u16,
        transport: &str,
        socket_path: &str,
        purpose: &str,
    ) {
        self.write_line(&format!(
            "# session start host={via}:{port} transport={transport} socket={socket_path} \
             side={purpose} t={}",
            crate::unix_ms()
        ));
    }
}
