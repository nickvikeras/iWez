//! Setup shared by the integration tests: an in-process SSH server with fixed keys, a software
//! signer, request framing for scripted muxes, and waiting for observer calls.

// Every test file compiles this module and uses a subset of it.
#![allow(dead_code)]

use iwez_core::{host_key_fingerprint, SignerError, SshSigner};
use iwez_mux::codec::{DecodedPdu, Pdu};
use p256::ecdsa::signature::Signer;
use russh::keys::ssh_key::private::EcdsaKeypair;
use russh::keys::ssh_key::{PrivateKey, PublicKey};
use russh::server;
use std::sync::mpsc::Receiver;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::runtime::Runtime;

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

pub struct SoftSigner(pub p256::ecdsa::SigningKey);

#[async_trait::async_trait]
impl SshSigner for SoftSigner {
    fn public_key_sec1(&self) -> Vec<u8> {
        self.0
            .verifying_key()
            .to_sec1_point(false)
            .as_bytes()
            .to_vec()
    }
    async fn sign(&self, data: Vec<u8>) -> Result<Vec<u8>, SignerError> {
        let sig: p256::ecdsa::Signature = self.0.sign(&data);
        Ok(sig.to_bytes().to_vec())
    }
}

/// The in-process server's host key and its fingerprint, and the user key it accepts.
pub struct TestKeys {
    pub host_key: PrivateKey,
    pub pin: String,
    pub user: p256::ecdsa::SigningKey,
    pub user_key: PublicKey,
}

pub fn test_keys() -> TestKeys {
    let host_secret = p256::SecretKey::from_slice(&[9u8; 32]).unwrap();
    let host_key = PrivateKey::from(EcdsaKeypair::NistP256 {
        public: host_secret.public_key().into(),
        private: host_secret.into(),
    });
    let pin = host_key_fingerprint(host_key.public_key());
    let user = p256::ecdsa::SigningKey::from_slice(&[7u8; 32]).unwrap();
    let user_key = PublicKey::from(
        russh::keys::ssh_key::public::EcdsaPublicKey::from_sec1_bytes(
            user.verifying_key().to_sec1_point(false).as_bytes(),
        )
        .unwrap(),
    );
    TestKeys {
        host_key,
        pin,
        user,
        user_key,
    }
}

/// An in-process SSH server on a loopback port, presenting `host_key`; each accepted connection
/// is served by the handler `new_handler` returns for it. Returns the port.
pub fn spawn_sshd<H>(
    rt: &Runtime,
    host_key: PrivateKey,
    mut new_handler: impl FnMut() -> H + Send + 'static,
) -> u16
where
    H: server::Handler + Send + 'static,
{
    let config = Arc::new(server::Config {
        keys: vec![host_key],
        inactivity_timeout: None,
        ..Default::default()
    });
    let listener = rt
        .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
        .unwrap();
    let port = listener.local_addr().unwrap().port();
    rt.spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            let handler = new_handler();
            let config = Arc::clone(&config);
            tokio::spawn(async move {
                if let Ok(running) = server::run_stream(config, socket, handler).await {
                    let _ = running.await;
                }
            });
        }
    });
    port
}

/// The next observer call that `pick` accepts, skipping others; panics after 10 s.
pub fn wait_for<S, T>(rx: &Receiver<S>, what: &str, mut pick: impl FnMut(&S) -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let seen = rx
            .recv_timeout(left)
            .unwrap_or_else(|_| panic!("no {what} within 10 s"));
        if let Some(t) = pick(&seen) {
            return t;
        }
    }
}
