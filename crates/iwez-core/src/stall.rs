//! Stall diagnostics (DESIGN §4.6). When a session is lost to silence (the mux missed a Ping, a
//! resume probe got no Pong) or to a read or write error, one SSH-event line describes the
//! connection as this device saw it at that moment: when bytes last moved each way, and the
//! kernel's TCP state for the socket (retransmit timer, bytes not yet acknowledged, packet
//! counts). Then, until the host has a session again or stops retrying (at most [`WATCH_FOR`]),
//! the path to the address the session used is probed every [`PROBE_EVERY`], without SSH or the
//! mux: an ICMP echo, and for a Tailscale address a DNS query to Tailscale's resolver at
//! 100.100.100.100, which the device's own Tailscale answers. Every new session runs one round
//! while its path works: the baseline the outage rounds are read against. The lines tell a path
//! that carries nothing from a host that stopped answering while the path still works.

use crate::ssh::SshEventFn;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How often a lost session's path is probed.
const PROBE_EVERY: Duration = Duration::from_secs(5);
/// How long after the loss the path is probed at most.
const WATCH_FOR: Duration = Duration::from_secs(180);
/// Bound on each probe.
const PROBE_TIMEOUT: Duration = Duration::from_secs(2);
/// Tailscale's resolver. The device's own Tailscale answers it, so it shows whether the local
/// Tailscale is passing packets at all.
const TAILSCALE_RESOLVER: Ipv4Addr = Ipv4Addr::new(100, 100, 100, 100);

/// When bytes last moved through one connection's socket, in Unix milliseconds (0: never).
#[derive(Default)]
pub(crate) struct Activity {
    last_read_ms: AtomicU64,
    last_write_ms: AtomicU64,
}

impl Activity {
    pub(crate) fn read(&self) {
        self.last_read_ms.store(crate::unix_ms(), Ordering::Relaxed);
    }

    pub(crate) fn wrote(&self) {
        self.last_write_ms
            .store(crate::unix_ms(), Ordering::Relaxed);
    }
}

/// What an established connection keeps for [`describe_loss`]: a second descriptor for its
/// socket, which only reads the socket's TCP state (dropping it closes the descriptor, never the
/// connection), the address it is connected to, and its [`Activity`].
pub(crate) struct SocketDiag {
    fd: Option<OwnedFd>,
    pub(crate) peer: Option<SocketAddr>,
    activity: Arc<Activity>,
}

impl SocketDiag {
    pub(crate) fn new(tcp: &tokio::net::TcpStream, activity: Arc<Activity>) -> Self {
        use std::os::fd::AsFd;
        SocketDiag {
            fd: tcp.as_fd().try_clone_to_owned().ok(),
            peer: tcp.peer_addr().ok(),
            activity,
        }
    }
}

/// The kernel's view of a TCP connection (`TCP_CONNECTION_INFO`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TcpInfo {
    pub state: u8,
    pub rto_ms: u32,
    pub srtt_ms: u32,
    pub rtt_ms: u32,
    /// Bytes in the send buffer: written but not yet acknowledged by the peer.
    pub unacked_bytes: u32,
    pub send_window: u32,
    pub receive_window: u32,
    pub tx_packets: u64,
    pub tx_bytes: u64,
    pub rx_packets: u64,
    pub rx_bytes: u64,
    pub retransmitted_packets: u64,
}

impl TcpInfo {
    fn state_name(&self) -> &'static str {
        // <netinet/tcp_fsm.h>
        match self.state {
            0 => "closed",
            1 => "listen",
            2 => "syn_sent",
            3 => "syn_received",
            4 => "established",
            5 => "close_wait",
            6 => "fin_wait_1",
            7 => "closing",
            8 => "last_ack",
            9 => "fin_wait_2",
            10 => "time_wait",
            _ => "unknown",
        }
    }
}

impl std::fmt::Display for TcpInfo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "state={} rto_ms={} srtt_ms={} rtt_ms={} unacked={} snd_wnd={} rcv_wnd={} \
             tx_pkts={} tx_bytes={} rx_pkts={} rx_bytes={} retx_pkts={}",
            self.state_name(),
            self.rto_ms,
            self.srtt_ms,
            self.rtt_ms,
            self.unacked_bytes,
            self.send_window,
            self.receive_window,
            self.tx_packets,
            self.tx_bytes,
            self.rx_packets,
            self.rx_bytes,
            self.retransmitted_packets,
        )
    }
}

/// Reads `TCP_CONNECTION_INFO` for a socket.
#[cfg(target_vendor = "apple")]
pub(crate) fn tcp_info(fd: &OwnedFd) -> Option<TcpInfo> {
    /// `struct tcp_connection_info` from `<netinet/tcp.h>`. The libc crate's copy declares the
    /// TCP Fast Open bit-fields as one word each, which puts its later fields at the wrong
    /// offsets.
    #[repr(C, align(8))]
    struct Raw {
        state: u8,
        snd_wscale: u8,
        rcv_wscale: u8,
        pad1: u8,
        options: u32,
        flags: u32,
        rto: u32,
        maxseg: u32,
        snd_ssthresh: u32,
        snd_cwnd: u32,
        snd_wnd: u32,
        snd_sbbytes: u32,
        rcv_wnd: u32,
        rttcur: u32,
        srtt: u32,
        rttvar: u32,
        tfo_bits: u32,
        txpackets: u64,
        txbytes: u64,
        txretransmitbytes: u64,
        rxpackets: u64,
        rxbytes: u64,
        rxoutoforderbytes: u64,
        txretransmitpackets: u64,
    }
    let mut raw = std::mem::MaybeUninit::<Raw>::zeroed();
    let mut len = std::mem::size_of::<Raw>() as libc::socklen_t;
    // SAFETY: `raw` is a writable buffer of `len` bytes; the kernel writes at most that many.
    let rc = unsafe {
        libc::getsockopt(
            fd.as_raw_fd(),
            libc::IPPROTO_TCP,
            libc::TCP_CONNECTION_INFO,
            raw.as_mut_ptr().cast(),
            &mut len,
        )
    };
    if rc != 0 {
        return None;
    }
    // SAFETY: every field is an integer, so any bytes (zeroed, or written by the kernel) are valid.
    let raw = unsafe { raw.assume_init() };
    Some(TcpInfo {
        state: raw.state,
        rto_ms: raw.rto,
        srtt_ms: raw.srtt,
        rtt_ms: raw.rttcur,
        unacked_bytes: raw.snd_sbbytes,
        send_window: raw.snd_wnd,
        receive_window: raw.rcv_wnd,
        tx_packets: raw.txpackets,
        tx_bytes: raw.txbytes,
        rx_packets: raw.rxpackets,
        rx_bytes: raw.rxbytes,
        retransmitted_packets: raw.txretransmitpackets,
    })
}

#[cfg(not(target_vendor = "apple"))]
pub(crate) fn tcp_info(_: &OwnedFd) -> Option<TcpInfo> {
    None
}

/// The SSH-event line for a session lost with `reason`: when bytes last moved each way, and the
/// kernel's TCP state for the socket.
pub(crate) fn describe_loss(diag: &SocketDiag, reason: &str) -> String {
    let now = crate::unix_ms();
    let ago = |ms: &AtomicU64| match ms.load(Ordering::Relaxed) {
        0 => "never".to_string(),
        at => format!("{:.1}s", now.saturating_sub(at) as f64 / 1000.0),
    };
    let peer = diag
        .peer
        .map_or_else(|| "unknown".to_string(), |p| p.to_string());
    let tcp = diag
        .fd
        .as_ref()
        .and_then(tcp_info)
        .map_or_else(|| "unavailable".to_string(), |info| info.to_string());
    format!(
        "stall peer={peer} last_rx={} last_tx={} tcp {tcp} after: {reason}",
        ago(&diag.activity.last_read_ms),
        ago(&diag.activity.last_write_ms),
    )
}

/// Probes the path to `peer` every [`PROBE_EVERY`] for [`WATCH_FOR`], one SSH-event line per
/// round. The caller aborts it when the host has a session again.
async fn watch_outage(events: SshEventFn, peer: Option<SocketAddr>) {
    let Some(ip) = probe_target(peer) else {
        events("stall probe skipped: no IPv4 peer address".to_string());
        return;
    };
    let started = Instant::now();
    let ident = probe_ident();
    let mut seq: u16 = 0;
    while started.elapsed() < WATCH_FOR {
        let round = Instant::now();
        seq = seq.wrapping_add(1);
        let result = probe_round(ip, ident, seq).await;
        events(format!(
            "stall probe +{}s {result}",
            started.elapsed().as_secs()
        ));
        tokio::time::sleep(PROBE_EVERY.saturating_sub(round.elapsed())).await;
    }
}

/// One round to `peer` while its session works, logged as the baseline.
async fn probe_baseline(events: SshEventFn, peer: Option<SocketAddr>) {
    if let Some(ip) = probe_target(peer) {
        let result = probe_round(ip, probe_ident(), 1).await;
        events(format!("stall probe baseline {result}"));
    }
}

/// The ICMP echo to `ip` and, for a Tailscale address, the query to Tailscale's resolver, run
/// together: `peer=… icmp=… tailscale_resolver=…`.
async fn probe_round(ip: Ipv4Addr, ident: u16, seq: u16) -> String {
    let icmp = tokio::task::spawn_blocking(move || icmp_echo(ip, ident, seq));
    let resolver = async {
        if is_tailscale(ip) {
            Some(resolver_query(ip).await)
        } else {
            None
        }
    };
    let (icmp, resolver) = tokio::join!(icmp, resolver);
    let icmp = icmp.unwrap_or_else(|e| Err(e.to_string()));
    format!(
        "peer={ip} icmp={} tailscale_resolver={}",
        outcome(icmp),
        resolver.map_or_else(|| "n/a".to_string(), outcome),
    )
}

/// The probes only speak IPv4.
fn probe_target(peer: Option<SocketAddr>) -> Option<Ipv4Addr> {
    match peer?.ip() {
        IpAddr::V4(ip) => Some(ip),
        IpAddr::V6(_) => None,
    }
}

/// The ICMP identifier for one run of probes.
fn probe_ident() -> u16 {
    (std::process::id() as u16) ^ (crate::unix_ms() as u16)
}

fn outcome(result: Result<Duration, String>) -> String {
    match result {
        Ok(rtt) => format!("ok/{}ms", rtt.as_millis()),
        Err(e) => e.replace(' ', "_"),
    }
}

/// 100.64.0.0/10, the address range Tailscale assigns.
fn is_tailscale(ip: Ipv4Addr) -> bool {
    let [a, b, ..] = ip.octets();
    a == 100 && (b & 0xc0) == 64
}

/// One ICMP echo to `dst` through an unprivileged datagram ICMP socket; the reply's round trip.
fn icmp_echo(dst: Ipv4Addr, ident: u16, seq: u16) -> Result<Duration, String> {
    let os_error = || std::io::Error::last_os_error().to_string();
    // SAFETY: plain socket calls on a descriptor this function owns; every buffer passed is
    // valid for the length given with it.
    unsafe {
        let raw = libc::socket(libc::AF_INET, libc::SOCK_DGRAM, libc::IPPROTO_ICMP);
        if raw < 0 {
            return Err(os_error());
        }
        let fd = OwnedFd::from_raw_fd(raw);
        let timeout = libc::timeval {
            tv_sec: PROBE_TIMEOUT.as_secs() as libc::time_t,
            tv_usec: PROBE_TIMEOUT.subsec_micros() as libc::suseconds_t,
        };
        libc::setsockopt(
            fd.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            (&timeout as *const libc::timeval).cast(),
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
        let request = echo_request(ident, seq);
        let mut addr: libc::sockaddr_in = std::mem::zeroed();
        #[cfg(target_vendor = "apple")]
        {
            addr.sin_len = std::mem::size_of::<libc::sockaddr_in>() as u8;
        }
        addr.sin_family = libc::AF_INET as libc::sa_family_t;
        addr.sin_addr = libc::in_addr {
            s_addr: u32::from(dst).to_be(),
        };
        let sent_at = Instant::now();
        let sent = libc::sendto(
            fd.as_raw_fd(),
            request.as_ptr().cast(),
            request.len(),
            0,
            (&addr as *const libc::sockaddr_in).cast(),
            std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
        );
        if sent < 0 {
            return Err(os_error());
        }
        let mut buf = [0u8; 1500];
        while sent_at.elapsed() < PROBE_TIMEOUT {
            let n = libc::recv(fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len(), 0);
            if n < 0 {
                let err = std::io::Error::last_os_error();
                return Err(if err.kind() == std::io::ErrorKind::WouldBlock {
                    "timed out".to_string()
                } else {
                    err.to_string()
                });
            }
            if is_echo_reply(&buf[..n as usize], ident, seq) {
                return Ok(sent_at.elapsed());
            }
        }
        Err("timed out".to_string())
    }
}

/// An ICMP echo request: type 8, code 0, checksum, identifier, sequence, 8 bytes of payload.
fn echo_request(ident: u16, seq: u16) -> [u8; 16] {
    let mut packet = [0u8; 16];
    packet[0] = 8;
    packet[4..6].copy_from_slice(&ident.to_be_bytes());
    packet[6..8].copy_from_slice(&seq.to_be_bytes());
    packet[8..].copy_from_slice(b"iwezstal");
    let sum = internet_checksum(&packet);
    packet[2..4].copy_from_slice(&sum.to_be_bytes());
    packet
}

/// Whether `packet` is the reply to echo request `seq`. Darwin delivers the IPv4 header first;
/// Linux does not, and replaces the identifier with its own, so only Darwin checks it.
fn is_echo_reply(packet: &[u8], ident: u16, seq: u16) -> bool {
    let icmp = match packet.first() {
        Some(first) if first >> 4 == 4 => {
            let header = usize::from(first & 0x0f) * 4;
            packet.get(header..).unwrap_or(&[])
        }
        _ => packet,
    };
    if icmp.len() < 8 || icmp[0] != 0 || icmp[6..8] != seq.to_be_bytes() {
        return false;
    }
    !cfg!(target_vendor = "apple") || icmp[4..6] == ident.to_be_bytes()
}

/// The RFC 1071 checksum.
fn internet_checksum(data: &[u8]) -> u16 {
    let mut sum: u32 = data
        .chunks(2)
        .map(|pair| u32::from(u16::from_be_bytes([pair[0], *pair.get(1).unwrap_or(&0)])))
        .sum();
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

/// A reverse lookup of `peer` sent to Tailscale's resolver; the reply's round trip. Any reply
/// counts: it shows the device's Tailscale is answering.
async fn resolver_query(peer: Ipv4Addr) -> Result<Duration, String> {
    let socket = tokio::net::UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))
        .await
        .map_err(|e| e.to_string())?;
    socket
        .connect((TAILSCALE_RESOLVER, 53))
        .await
        .map_err(|e| e.to_string())?;
    let id = crate::unix_ms() as u16;
    let query = ptr_query(id, peer);
    let sent_at = Instant::now();
    socket.send(&query).await.map_err(|e| e.to_string())?;
    let mut buf = [0u8; 512];
    let reply = async {
        loop {
            let n = socket.recv(&mut buf).await.map_err(|e| e.to_string())?;
            if n >= 2 && buf[..2] == id.to_be_bytes() {
                return Ok(sent_at.elapsed());
            }
        }
    };
    tokio::time::timeout(PROBE_TIMEOUT, reply)
        .await
        .unwrap_or_else(|_| Err("timed out".to_string()))
}

/// A DNS query for the PTR record of `ip` (recursion desired).
fn ptr_query(id: u16, ip: Ipv4Addr) -> Vec<u8> {
    let mut query = Vec::with_capacity(48);
    query.extend_from_slice(&id.to_be_bytes());
    query.extend_from_slice(&[0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
    let [a, b, c, d] = ip.octets();
    for label in [d, c, b, a]
        .map(|octet| octet.to_string())
        .iter()
        .map(String::as_str)
        .chain(["in-addr", "arpa"])
    {
        query.push(label.len() as u8);
        query.extend_from_slice(label.as_bytes());
    }
    query.push(0);
    query.extend_from_slice(&[0, 12, 0, 1]);
    query
}

/// Probes running for one host; dropping it aborts them.
pub(crate) struct PathProbes(tokio::task::JoinHandle<()>);

impl PathProbes {
    /// The outage probes: a round every [`PROBE_EVERY`] for at most [`WATCH_FOR`].
    pub(crate) fn outage(events: SshEventFn, peer: Option<SocketAddr>) -> Self {
        PathProbes(tokio::spawn(watch_outage(events, peer)))
    }

    /// One baseline round while the session to `peer` works.
    pub(crate) fn baseline(events: SshEventFn, peer: Option<SocketAddr>) -> Self {
        PathProbes(tokio::spawn(probe_baseline(events, peer)))
    }
}

impl Drop for PathProbes {
    fn drop(&mut self) {
        self.0.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_vendor = "apple")]
    #[tokio::test]
    async fn tcp_info_reads_the_kernel_counters_at_their_offsets() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (client, accepted) =
            tokio::join!(tokio::net::TcpStream::connect(addr), listener.accept());
        let mut client = client.unwrap();
        let (mut server, _) = accepted.unwrap();
        client.write_all(&[7u8; 1000]).await.unwrap();
        let mut got = [0u8; 1000];
        server.read_exact(&mut got).await.unwrap();
        server.write_all(&[9u8; 300]).await.unwrap();
        let mut back = [0u8; 300];
        client.read_exact(&mut back).await.unwrap();

        let diag = SocketDiag::new(&client, Arc::default());
        let info = tcp_info(diag.fd.as_ref().unwrap()).unwrap();
        assert_eq!(info.state, 4, "established: {info}");
        // The trailing 64-bit counters are where the misdeclared libc layout goes wrong.
        assert_eq!(info.tx_bytes, 1000, "{info}");
        assert_eq!(info.rx_bytes, 300, "{info}");
        assert!(info.tx_packets >= 1 && info.rx_packets >= 1, "{info}");
        assert_eq!(info.unacked_bytes, 0, "{info}");
        assert_eq!(diag.peer, Some(addr));
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn an_icmp_echo_to_loopback_is_answered() {
        // Exercises the checksum, Darwin's leading IPv4 header and the identifier match: a
        // mistake in any of them reads as "timed out" on every probe.
        let rtt = icmp_echo(Ipv4Addr::LOCALHOST, 0x1234, 7).expect("loopback answers");
        assert!(rtt < PROBE_TIMEOUT);
    }
}
