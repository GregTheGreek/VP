use crate::run::{connect, host_port};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName};
use rustls::{
    ClientConfig, ClientConnection, RootCertStore, ServerConfig, ServerConnection, StreamOwned,
};
use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);

pub enum Stream {
    Plain(TcpStream),
    Tls(Box<StreamOwned<ClientConnection, TcpStream>>),
}

impl Read for Stream {
    fn read(&mut self, b: &mut [u8]) -> io::Result<usize> {
        match self {
            Stream::Plain(s) => s.read(b),
            Stream::Tls(s) => s.read(b),
        }
    }
}

impl Write for Stream {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        match self {
            Stream::Plain(s) => s.write(b),
            Stream::Tls(s) => s.write(b),
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        match self {
            Stream::Plain(s) => s.flush(),
            Stream::Tls(s) => s.flush(),
        }
    }
}

impl Stream {
    pub fn tcp(&self) -> &TcpStream {
        match self {
            Stream::Plain(s) => s,
            Stream::Tls(s) => &s.sock,
        }
    }
}

fn other(e: impl std::fmt::Display) -> io::Error {
    io::Error::other(e.to_string())
}

fn provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

pub fn is_tls(url: &str) -> bool {
    url.get(..8)
        .is_some_and(|s| s.eq_ignore_ascii_case("https://"))
}

fn ca_path() -> PathBuf {
    std::env::var("VP_CA")
        .map(PathBuf::from)
        .unwrap_or_else(|_| crate::state_dir().join("ca/ca.crt"))
}

fn client_config() -> io::Result<Arc<ClientConfig>> {
    let ca = ca_path();
    let mut roots = RootCertStore::empty();
    for c in
        CertificateDer::pem_file_iter(&ca).map_err(|e| other(format!("{}: {e}", ca.display())))?
    {
        roots
            .add(c.map_err(|e| other(format!("{}: {e}", ca.display())))?)
            .map_err(other)?;
    }
    let cfg = ClientConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(other)?
        .with_root_certificates(roots)
        .with_no_client_auth();
    Ok(Arc::new(cfg))
}

fn server_name(url: &str) -> io::Result<ServerName<'static>> {
    let hp = host_port(url);
    let host = match hp.rsplit_once(':') {
        Some((h, p)) if p.bytes().all(|b| b.is_ascii_digit()) => h,
        _ => hp,
    };
    ServerName::try_from(
        host.trim_start_matches('[')
            .trim_end_matches(']')
            .to_string(),
    )
    .map_err(other)
}

pub fn dial(url: &str) -> io::Result<Stream> {
    let tcp = connect(host_port(url))?;
    if !is_tls(url) {
        return Ok(Stream::Plain(tcp));
    }
    let conn = ClientConnection::new(client_config()?, server_name(url)?).map_err(other)?;
    let mut s = StreamOwned::new(conn, tcp);
    s.sock.set_read_timeout(Some(HANDSHAKE_TIMEOUT))?;
    while s.conn.is_handshaking() {
        s.conn.complete_io(&mut s.sock)?;
    }
    s.sock.set_read_timeout(None)?;
    Ok(Stream::Tls(Box::new(s)))
}

pub fn server_config(cert: &str, key: &str) -> Result<Arc<ServerConfig>, String> {
    let certs = CertificateDer::pem_file_iter(cert)
        .map_err(|e| format!("{cert}: {e}"))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("{cert}: {e}"))?;
    let key = PrivateKeyDer::from_pem_file(key).map_err(|e| format!("{key}: {e}"))?;
    let cfg = ServerConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| e.to_string())?
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| format!("{cert}: {e}"))?;
    Ok(Arc::new(cfg))
}

pub fn accept(
    cfg: &Arc<ServerConfig>,
    tcp: TcpStream,
) -> io::Result<StreamOwned<ServerConnection, TcpStream>> {
    let mut s = StreamOwned::new(ServerConnection::new(cfg.clone()).map_err(other)?, tcp);
    s.sock.set_read_timeout(Some(HANDSHAKE_TIMEOUT))?;
    while s.conn.is_handshaking() {
        s.conn.complete_io(&mut s.sock)?;
    }
    Ok(s)
}

fn send(
    conn: &Mutex<ClientConnection>,
    out: &Mutex<TcpStream>,
    plain: &[u8],
    close: bool,
) -> io::Result<()> {
    let mut c = conn.lock().map_err(other)?;
    if !plain.is_empty() {
        c.writer().write_all(plain)?;
    }
    if close {
        c.send_close_notify();
    }
    let mut tls = Vec::new();
    while c.wants_write() {
        c.write_tls(&mut tls)?;
    }
    let mut o = out.lock().map_err(other)?;
    drop(c);
    o.write_all(&tls)
}

fn relay_down(
    conn: &Mutex<ClientConnection>,
    out: &Mutex<TcpStream>,
    raw: &mut TcpStream,
    client: &mut TcpStream,
) -> io::Result<()> {
    let mut buf = [0u8; 16384];
    loop {
        let n = raw.read(&mut buf)?;
        if n == 0 {
            return Ok(());
        }
        let (mut rest, mut plain, mut closed) = (&buf[..n], Vec::new(), false);
        {
            let mut c = conn.lock().map_err(other)?;
            while !rest.is_empty() {
                c.read_tls(&mut rest)?;
                let state = c.process_new_packets().map_err(other)?;
                let start = plain.len();
                plain.resize(start + state.plaintext_bytes_to_read(), 0);
                c.reader().read_exact(&mut plain[start..])?;
                closed |= state.peer_has_closed();
            }
        }
        send(conn, out, &[], false)?;
        client.write_all(&plain)?;
        if closed {
            return Ok(());
        }
    }
}

pub fn pump(client: TcpStream, up: Stream) -> io::Result<()> {
    match up {
        Stream::Plain(up) => {
            let (mut c2, mut u2) = (client.try_clone()?, up.try_clone()?);
            let t = std::thread::spawn(move || {
                let _ = io::copy(&mut u2, &mut c2);
                let _ = c2.shutdown(Shutdown::Write);
            });
            let (mut c, mut u) = (client, up);
            let _ = io::copy(&mut c, &mut u);
            let _ = u.shutdown(Shutdown::Write);
            let _ = t.join();
        }
        Stream::Tls(up) => {
            let StreamOwned { conn, sock } = *up;
            sock.set_read_timeout(None)?;
            let conn = Arc::new(Mutex::new(conn));
            let out = Arc::new(Mutex::new(sock.try_clone()?));
            let (conn2, out2, mut raw, mut c2) =
                (conn.clone(), out.clone(), sock, client.try_clone()?);
            let t = std::thread::spawn(move || {
                let _ = relay_down(&conn2, &out2, &mut raw, &mut c2);
                let _ = c2.shutdown(Shutdown::Write);
            });
            let mut c = client;
            let mut buf = [0u8; 16384];
            loop {
                match c.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if send(&conn, &out, &buf[..n], false).is_err() {
                            break;
                        }
                    }
                }
            }
            let _ = send(&conn, &out, &[], true);
            let _ = t.join();
        }
    }
    Ok(())
}
