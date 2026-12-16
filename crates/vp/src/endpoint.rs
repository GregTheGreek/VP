use crate::{Ctx, Res, now};
use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::net::{IpAddr, TcpListener};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use vp_machine::run::{Mode, hex};

pub(crate) fn serve_env(addr: &str) -> Res<()> {
    let tls = tls_config()?;
    let listener = TcpListener::bind(addr).map_err(|e| format!("--listen {addr}: {e}"))?;
    let public = listener
        .local_addr()
        .map(|a| !private_address(a.ip()))
        .unwrap_or(true);
    let announced_tls = std::env::var("VP_BROKER").is_ok_and(|b| vp_machine::tls::is_tls(&b));
    if (public || announced_tls) && tls.is_none() {
        return Err(format!(
            "--listen {addr}: a public address, or VP_BROKER on https, needs TLS (VP_TLS_CERT and VP_TLS_KEY; install/broker.sh --no-tailnet sets them up)"
        ));
    }
    eprintln!(
        "vp serve: env endpoint on {addr}{}",
        if tls.is_some() { " (TLS)" } else { "" }
    );
    std::thread::spawn(move || {
        let gate = Gate::start();
        for conn in listener.incoming().flatten() {
            let Ok(peer) = conn.peer_addr().map(|a| canonical(a.ip())) else {
                continue;
            };
            let Some(mut admission) = Gate::arrive(&gate, &conn) else {
                continue;
            };
            let tls = tls.clone();
            std::thread::spawn(move || {
                let _ = conn.set_read_timeout(Some(Duration::from_secs(5)));
                match tls {
                    None => {
                        let _ = handle(conn, peer, &mut admission);
                    }
                    Some(cfg) => {
                        if let Ok(mut s) = vp_machine::tls::accept(&cfg, conn) {
                            let _ = handle(&mut s, peer, &mut admission);
                            s.conn.send_close_notify();
                            let _ = s.flush();
                        }
                    }
                }
            });
        }
    });
    Ok(())
}

const MAX_PENDING_CONNS: usize = 64;
const PENDING_DEADLINE: Duration = Duration::from_secs(5);
const MAX_ADMITTED_CONNS: usize = 256;
const MAX_CONNS_PER_CREDENTIAL: usize = 32;

#[derive(Default)]
struct GateState {
    next: u64,
    pending: std::collections::VecDeque<(u64, std::net::TcpStream, std::time::Instant)>,
    admitted: usize,
    by_credential: HashMap<String, usize>,
}

struct Gate(Mutex<GateState>);

struct Admission {
    gate: Arc<Gate>,
    id: u64,
    credential: Option<String>,
}

impl Gate {
    fn start() -> Arc<Gate> {
        let gate = Arc::new(Gate(Mutex::new(GateState::default())));
        let reaper = gate.clone();
        std::thread::spawn(move || {
            loop {
                std::thread::sleep(Duration::from_millis(200));
                let mut st = reaper.lock();
                while st
                    .pending
                    .front()
                    .is_some_and(|(_, _, at)| at.elapsed() >= PENDING_DEADLINE)
                {
                    if let Some((_, conn, _)) = st.pending.pop_front() {
                        let _ = conn.shutdown(std::net::Shutdown::Both);
                    }
                }
            }
        });
        gate
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, GateState> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn arrive(gate: &Arc<Gate>, conn: &std::net::TcpStream) -> Option<Admission> {
        let watch = conn.try_clone().ok()?;
        let mut st = gate.lock();
        if st.pending.len() >= MAX_PENDING_CONNS
            && let Some((_, oldest, _)) = st.pending.pop_front()
        {
            let _ = oldest.shutdown(std::net::Shutdown::Both);
        }
        st.next += 1;
        let id = st.next;
        st.pending.push_back((id, watch, std::time::Instant::now()));
        Some(Admission {
            gate: gate.clone(),
            id,
            credential: None,
        })
    }
}

impl Admission {
    fn admit(&mut self, credential: String) -> bool {
        let mut st = self.gate.lock();
        let Some(i) = st.pending.iter().position(|(id, _, _)| *id == self.id) else {
            return false;
        };
        st.pending.remove(i);
        if st.admitted >= MAX_ADMITTED_CONNS
            || st.by_credential.get(&credential).copied().unwrap_or(0) >= MAX_CONNS_PER_CREDENTIAL
        {
            return false;
        }
        st.admitted += 1;
        *st.by_credential.entry(credential.clone()).or_insert(0) += 1;
        self.credential = Some(credential);
        true
    }
}

impl Drop for Admission {
    fn drop(&mut self) {
        let mut st = self.gate.lock();
        if let Some(i) = st.pending.iter().position(|(id, _, _)| *id == self.id) {
            st.pending.remove(i);
        }
        if let Some(c) = self.credential.take() {
            st.admitted -= 1;
            if let Some(n) = st.by_credential.get_mut(&c) {
                *n -= 1;
                if *n == 0 {
                    st.by_credential.remove(&c);
                }
            }
        }
    }
}

pub(crate) fn tls_config() -> Res<Option<std::sync::Arc<rustls::ServerConfig>>> {
    match (
        std::env::var("VP_TLS_CERT").ok().filter(|v| !v.is_empty()),
        std::env::var("VP_TLS_KEY").ok().filter(|v| !v.is_empty()),
    ) {
        (Some(cert), Some(key)) => vp_machine::tls::server_config(&cert, &key).map(Some),
        (None, None) => Ok(None),
        _ => Err("set both VP_TLS_CERT and VP_TLS_KEY, or neither".into()),
    }
}

pub(crate) fn tls_pin() -> Option<String> {
    let cert = std::env::var("VP_TLS_CERT")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| {
            Ctx::from_env()
                .state
                .join("tls/server.crt")
                .display()
                .to_string()
        });
    use rustls::pki_types::pem::PemObject;
    let der = rustls::pki_types::CertificateDer::from_pem_file(&cert).ok()?;
    let spki = webpki::EndEntityCert::try_from(&der)
        .ok()?
        .subject_public_key_info();
    let hex = crate::sha256_hex(spki.as_ref());
    let raw: Vec<u8> = (0..hex.len())
        .step_by(2)
        .filter_map(|i| u8::from_str_radix(&hex[i..i + 2], 16).ok())
        .collect();
    Some(vp_machine::up::base64(&raw))
}

pub(crate) fn install_line(broker: &str, code: &str) -> String {
    match (vp_machine::tls::is_tls(broker), tls_pin()) {
        (true, Some(pin)) => format!(
            "curl -sS --pinnedpubkey 'sha256//{pin}' -k -H 'Authorization: Bearer {code}' {broker}/v1/install | sh"
        ),
        (true, None) => format!(
            "(no install line: {broker} is https, but the broker's certificate isn't readable here, at $VP_TLS_CERT or $VP_STATE/tls/server.crt, so it can't be pinned. Run vp on the broker as the vp user. Code: {code})"
        ),
        (false, _) => {
            format!("curl -sS -H 'Authorization: Bearer {code}' {broker}/v1/install | sh")
        }
    }
}

pub(crate) fn pair_line(broker: &str) -> String {
    match (vp_machine::tls::is_tls(broker), tls_pin()) {
        (true, Some(pin)) => {
            format!("curl -sS --pinnedpubkey 'sha256//{pin}' -k '{broker}/v1/install?pair' | sh")
        }
        (true, None) => String::new(),
        (false, _) => format!("curl -sS '{broker}/v1/install?pair' | sh"),
    }
}

pub(crate) fn private_address(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(a) => {
            a.is_loopback()
                || a.is_private()
                || a.is_link_local()
                || (a.octets()[0] == 100 && a.octets()[1] & 0xc0 == 64)
        }
        IpAddr::V6(a) => a.is_loopback() || a.is_unique_local() || a.is_unicast_link_local(),
    }
}

fn handle(
    mut conn: impl Read + Write,
    peer: IpAddr,
    admission: &mut Admission,
) -> std::io::Result<()> {
    let mut req = Vec::new();
    let mut buf = [0u8; 1024];
    while !req.windows(4).any(|w| w == b"\r\n\r\n") && req.len() < 8192 {
        let n = conn.read(&mut buf)?;
        if n == 0 {
            break;
        }
        req.extend_from_slice(&buf[..n]);
    }
    let req = String::from_utf8_lossy(&req);
    if !admission.admit(crate::presented_token(&req).unwrap_or_else(|| format!("address {peer}"))) {
        return Ok(());
    }
    let mut first = req.lines().next().unwrap_or("").split(' ');
    let (method, target) = (first.next().unwrap_or(""), first.next().unwrap_or(""));
    let host = req
        .lines()
        .find_map(|l| {
            l.split_once(':')
                .filter(|(k, _)| k.eq_ignore_ascii_case("host"))
                .map(|(_, v)| v.trim())
        })
        .unwrap_or("");
    let ctx = Ctx::from_env();
    let json = wants_json(&req);
    let refused = |r: crate::Refusal| {
        eprintln!(
            "vp serve: {method} {} from {peer}: {} {} {}",
            target.split('?').next().unwrap_or(""),
            r.status,
            r.code,
            r.message
        );
        (
            r.status,
            if json {
                r.json() + "\n"
            } else {
                r.message.clone() + "\n"
            }
            .into_bytes(),
        )
    };
    let (status, body) = match (method, target.split_once('?').unwrap_or((target, ""))) {
        ("POST", ("/v1/run", query)) => match crate::session::command(&ctx, peer, &req, query) {
            Ok(body) => (200, body.into_bytes()),
            Err(e) => refused(e),
        },
        ("GET", ("/v1/env", query)) => match ctx.caller(peer, &req, false) {
            Ok(mine) => {
                let param = |k: &str| {
                    query
                        .split('&')
                        .filter_map(|kv| kv.strip_prefix(k)?.strip_prefix('='))
                        .collect::<Vec<_>>()
                };
                let releases = param("release")
                    .iter()
                    .any(|v| v.split(',').any(|s| !s.is_empty()));
                let run = match (
                    crate::presented_token(&req).is_some_and(|t| t.starts_with("vpr_")),
                    param("run").first(),
                ) {
                    (true, _) if releases => Err(crate::Refusal::new(
                        403,
                        "release_needs_machine_token",
                        "a run session token cannot release passthrough values; vp run releases them with the machine token before starting its command",
                    )),
                    (true, _) | (false, None) => Ok(String::new()),
                    (false, Some(id)) => crate::session::owned(&ctx, &mine, id),
                };
                match run {
                    Ok(id) => {
                        let (s, b) = env_for(&ctx, peer, &mine, query, &id);
                        (s, b.into_bytes())
                    }
                    Err(e) => refused(e),
                }
            }
            Err(e) => refused(e),
        },
        ("GET", ("/v1/list", query)) => match ctx.caller(peer, &req, false) {
            Ok(mine) => {
                for m in &mine {
                    crate::audit::seen(&m.name, now());
                }
                match crate::list::render_machine(
                    &ctx,
                    &mine,
                    query.split('&').any(|kv| kv == "format=json"),
                ) {
                    Ok(body) => (200, body.into_bytes()),
                    Err(e) => refused(crate::Refusal::new(
                        500,
                        "broker_error",
                        format!("broker: {e}; tell the owner"),
                    )),
                }
            }
            Err(e) => refused(e),
        },
        ("GET", ("/v1/catalog", _)) => {
            let (s, b) = crate::catalog::serve(&ctx, peer, &req);
            (s, b.into_bytes())
        }
        ("POST", ("/v1/enroll", query)) => match enroll_machine(&ctx, peer, &req, query) {
            Ok(body) => (200, body.into_bytes()),
            Err((s, b)) => {
                eprintln!("vp serve: POST /v1/enroll from {peer}: {s} {}", b.trim());
                (s, b.into_bytes())
            }
        },
        ("POST", (path @ ("/v1/group/enroll" | "/v1/group/remove"), query)) => {
            match lead(&ctx, peer, &req, query, host, path == "/v1/group/enroll") {
                Ok(body) => (200, body.into_bytes()),
                Err(e) => refused(e),
            }
        }
        ("POST", ("/v1/leave", query)) => match leave(&ctx, peer, &req, query) {
            Ok(body) => (200, body.into_bytes()),
            Err(e) => refused(e),
        },
        ("GET", (path @ ("/v1/install" | "/v1/vp" | "/v1/ca.crt"), query)) => {
            match setup_file(&ctx, peer, path, query, host, &req) {
                (s, b) if s != 200 && path == "/v1/install" => (
                    s,
                    format!(
                        "echo '{}' >&2; exit 1\n",
                        String::from_utf8_lossy(&b).trim().replace('\'', r"'\''")
                    )
                    .into_bytes(),
                ),
                r => r,
            }
        }
        _ => (404, b"not found\n".to_vec()),
    };
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        _ => "Error",
    };
    let kind = if body.starts_with(b"{") {
        "application/json"
    } else {
        "text/plain"
    };
    write!(
        conn,
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )?;
    conn.write_all(&body)
}

fn setup_file(
    ctx: &Ctx,
    peer: IpAddr,
    path: &str,
    query: &str,
    host: &str,
    head: &str,
) -> (u16, Vec<u8>) {
    let keyed = crate::presented_token(head)
        .is_some_and(|t| t.starts_with("vpk_") && crate::machine_key::valid(ctx, &t));
    let pairing =
        path == "/v1/install" && query == "pair" && crate::presented_token(head).is_none();
    if let (false, Err((s, b))) = (
        keyed || pairing,
        ctx.caller(peer, head, true).map_err(<(u16, String)>::from),
    ) {
        eprintln!("vp serve: {path} request from {peer}: {s} {}", b.trim());
        return (s, b.into_bytes());
    }
    let mine: Vec<String> = ctx
        .caller(peer, head, true)
        .unwrap_or_default()
        .into_iter()
        .map(|m| m.name)
        .collect();
    for m in &mine {
        crate::audit::seen(m, now());
    }
    let cred = crate::presented_token(head)
        .filter(|t| t.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'))
        .unwrap_or_default();
    if host.is_empty()
        || !host
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || ".:-[]".contains(c))
    {
        return (400, b"bad Host header\n".to_vec());
    }
    let read = |p: PathBuf| {
        fs::read(&p).map_err(|e| format!("broker: {}: {e}\n", p.display()).into_bytes())
    };
    if path == "/v1/ca.crt" {
        return read(ctx.state.join("ca/ca.crt")).map_or_else(|e| (500, e), |f| (200, f));
    }
    let dist = std::env::var_os("VP_DIST")
        .map(PathBuf::from)
        .or_else(|| Some(std::env::current_exe().ok()?.with_file_name("dist")));
    let Some(dist) = dist else {
        return (500, b"broker: cannot find VP_DIST\n".to_vec());
    };
    let Ok(sums) = read(dist.join("SHA256SUMS")).map(|s| String::from_utf8_lossy(&s).into_owned())
    else {
        let msg = format!(
            "broker: no vp builds in {}; run install/build-dist.sh (install/broker.sh does)\n",
            dist.display()
        );
        return (500, msg.into_bytes());
    };
    let file = if path == "/v1/install" {
        let scheme = if tls_config().ok().flatten().is_some() {
            "https"
        } else {
            "http"
        };
        let proxy = std::env::var("VP_PROXY")
            .ok()
            .filter(|p| !p.is_empty())
            .unwrap_or_else(|| {
                format!(
                    "{scheme}://{}:8080",
                    host.rsplit_once(':').map_or(host, |(h, _)| h)
                )
            });
        Ok(include_str!("../../../install/machine.sh")
            .replace("@BROKER@", &format!("{scheme}://{host}"))
            .replace("@PROXY@", &proxy)
            .replace(
                "@CA@",
                String::from_utf8_lossy(&read(ctx.state.join("ca/ca.crt")).unwrap_or_default())
                    .trim(),
            )
            .replace("@CREDENTIAL@", &cred)
            .replace("@PAIR@", if pairing { "1" } else { "" })
            .replace(
                "@PIN@",
                &tls_config()
                    .ok()
                    .flatten()
                    .and(tls_pin())
                    .unwrap_or_default(),
            )
            .replace("@SHA256SUMS@", sums.trim())
            .into_bytes())
    } else {
        let build = query
            .split('&')
            .find_map(|kv| kv.strip_prefix("build="))
            .unwrap_or("");
        let name = format!("vp-{build}");
        if build.is_empty()
            || !sums
                .lines()
                .any(|l| l.split_whitespace().nth(1) == Some(name.as_str()))
        {
            return (
                404,
                format!("broker: no vp build {build:?}; it has:\n{sums}").into_bytes(),
            );
        }
        read(dist.join(name))
    };
    match file {
        Ok(f) => {
            if path == "/v1/install"
                && let Err(e) = record_install(ctx, &mine)
            {
                eprintln!("vp serve: installer sent to {peer}, but not recorded: {e}");
            }
            (200, f)
        }
        Err(e) => (500, e),
    }
}

pub(crate) fn installs(ctx: &Ctx) -> Res<Vec<(String, u64)>> {
    Ok(ctx
        .read_rows("installs.tsv")?
        .into_iter()
        .filter_map(|r| match r.as_slice() {
            [name, t] => Some((name.clone(), t.parse().ok()?)),
            _ => None,
        })
        .collect())
}

pub(crate) fn save_installs(ctx: &Ctx, rows: &[(String, u64)]) -> Res<()> {
    crate::write_private(
        &ctx.state.join("installs.tsv"),
        &rows
            .iter()
            .map(|(n, t)| format!("{n}\t{t}\n"))
            .collect::<String>(),
    )
}

fn record_install(ctx: &Ctx, names: &[String]) -> Res<()> {
    if names.is_empty() {
        return Ok(());
    }
    let _lock = ctx.lock()?;
    let mut rows = installs(ctx)?;
    let new: Vec<&String> = names
        .iter()
        .filter(|n| !rows.iter().any(|(r, _)| r == *n))
        .collect();
    if new.is_empty() {
        return Ok(());
    }
    rows.extend(new.into_iter().map(|n| (n.clone(), now())));
    save_installs(ctx, &rows)
}

fn enroll_machine(
    ctx: &Ctx,
    peer: IpAddr,
    head: &str,
    query: &str,
) -> Result<String, (u16, String)> {
    let code = crate::presented_token(head).ok_or((
        401,
        "send the machine's enrollment code as Authorization: Bearer CODE\n".to_string(),
    ))?;
    let after = after_param(query).map_err(|()| {
        (
            400,
            "after= takes a number of seconds above 0\n".to_string(),
        )
    })?;
    let locked = || ctx.lock().map_err(|e| (500, format!("broker: {e}\n")));
    if code.starts_with("vpk_") {
        if !crate::machine_key::known(ctx, &code) {
            return Err((
                401,
                "that is not a machine key this broker issued\n".to_string(),
            ));
        }
        let _lock = locked()?;
        let fail = |e: String| (403, format!("{e}\n"));
        let (name, token) = crate::machine_key::enroll(ctx, &code, after)
            .map_err(fail)?
            .ok_or((
                401,
                "that is not a machine key this broker issued\n".to_string(),
            ))?;
        eprintln!("vp serve: machine {name} enrolled with a machine key from {peer}");
        if let Err(e) = ctx.apply(true) {
            eprintln!("vp serve: after enrolling {name}: {e}");
        }
        return Ok(format!("machine\t{name}\ntoken\t{token}\n"));
    }
    let hash = crate::sha256_hex(code.as_bytes());
    let name = ctx
        .caller(peer, head, true)
        .map_err(<(u16, String)>::from)?
        .into_iter()
        .find(|m| m.enrollment().is_some_and(|(h, _)| h == hash))
        .map(|m| m.name)
        .ok_or((
            400,
            "that is not an enrollment code; this machine is already enrolled\n".to_string(),
        ))?;
    let _lock = locked()?;
    let fail = |e: String| (500, format!("broker: {e}\n"));
    let token = {
        let mut machines = ctx.machines().map_err(fail)?;
        let m = machines
            .iter_mut()
            .find(|m| {
                m.name == name
                    && m.enrollment()
                        .is_some_and(|(h, exp)| h == hash && exp > now())
            })
            .ok_or((401, "that enrollment code was just used\n".to_string()))?;
        if let Some(after) = after {
            set_leave_deadline(ctx, &name, after).map_err(fail)?;
        }
        let token = m.issue_token().map_err(fail)?;
        ctx.save_machines(&machines).map_err(fail)?;
        token
    };
    eprintln!("vp serve: machine {name} enrolled from {peer}");
    if let Err(e) = ctx.apply(true) {
        eprintln!("vp serve: after enrolling {name}: {e}");
    }
    Ok(format!("machine\t{name}\ntoken\t{token}\n"))
}

fn leave(ctx: &Ctx, peer: IpAddr, head: &str, query: &str) -> Result<String, crate::Refusal> {
    let presented = crate::presented_token(head).map(|t| crate::sha256_hex(t.as_bytes()));
    let names: Vec<String> = ctx
        .caller(peer, head, false)?
        .into_iter()
        .filter(|m| m.token_hash().is_some() && m.token_hash() == presented.as_deref())
        .map(|m| m.name)
        .collect();
    let Some(name) = names.first() else {
        return Err(crate::Refusal::new(
            401,
            "no_token",
            "vp leave revokes the token it is sent with; send this machine's own token",
        ));
    };
    let fail = |e: String| {
        crate::Refusal::new(500, "broker_error", format!("broker: {e}; tell the owner"))
    };
    let after = after_param(query);
    let _lock = ctx.lock().map_err(fail)?;
    let Ok(after) = after else {
        return Err(crate::Refusal::new(
            400,
            "bad_request",
            "after= takes a number of seconds above 0",
        ));
    };
    let Some(after) = after else {
        let (n, _) = crate::revoke_machine(ctx, name).map_err(fail)?;
        eprintln!("vp serve: machine {name} left from {peer}: token revoked, {n} grant(s) revoked");
        return Ok(format!("machine\t{name}\nrevoked\t{n}\n"));
    };
    let (at, capped) = set_leave_deadline(ctx, name, after).map_err(fail)?;
    if capped > 0 {
        ctx.apply(true).map_err(fail)?;
    }
    eprintln!("vp serve: machine {name} leaves by itself at {at}; {capped} grant(s) now end then");
    Ok(format!(
        "machine\t{name}\nleaves_at\t{at}\ncapped\t{capped}\n"
    ))
}

fn lead(
    ctx: &Ctx,
    peer: IpAddr,
    head: &str,
    query: &str,
    host: &str,
    enroll: bool,
) -> Result<String, crate::Refusal> {
    let presented = crate::presented_token(head).map(|t| crate::sha256_hex(t.as_bytes()));
    let leader = ctx
        .caller(peer, head, false)?
        .into_iter()
        .find(|m| m.token_hash().is_some() && m.token_hash() == presented.as_deref())
        .map(|m| m.name)
        .ok_or(crate::Refusal::new(
            401,
            "no_token",
            "a group leader sends its own machine token",
        ))?;
    let param = |k: &str| {
        query
            .split('&')
            .find_map(|kv| kv.strip_prefix(k)?.strip_prefix('='))
            .map(crate::ui::decode)
            .unwrap_or_default()
    };
    let fail = |e: String| {
        crate::Refusal::new(500, "broker_error", format!("broker: {e}; tell the owner"))
    };
    let refuse = |e: String| crate::Refusal::new(403, "not_allowed", e);
    let _lock = ctx.lock().map_err(fail)?;
    if enroll {
        let group = param("group");
        let (name, code) = crate::groups::leader_enroll(ctx, &leader, &group).map_err(refuse)?;
        ctx.apply(true).map_err(fail)?;
        eprintln!("vp serve: group leader {leader} enrolled {name} in group {group} from {peer}");
        let broker = match std::env::var("VP_BROKER") {
            Ok(b) if !b.is_empty() => b,
            _ if !host.is_empty()
                && host
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || ".:-[]".contains(c)) =>
            {
                let scheme = if tls_config().ok().flatten().is_some() {
                    "https"
                } else {
                    "http"
                };
                format!("{scheme}://{host}")
            }
            _ => vp_machine::run::broker_url(),
        };
        let install = install_line(&broker, &code);
        return Ok(format!(
            "machine\t{name}\ncode\t{code}\ninstall\t{install}\n"
        ));
    }
    let machine = param("machine");
    crate::groups::leader_remove(ctx, &leader, &machine).map_err(refuse)?;
    ctx.apply(true).map_err(fail)?;
    eprintln!("vp serve: group leader {leader} removed {machine} from {peer}");
    Ok(format!("machine\t{machine}\n"))
}

fn after_param(query: &str) -> Result<Option<u64>, ()> {
    query
        .split('&')
        .find_map(|kv| kv.strip_prefix("after="))
        .map_or(Ok(None), |v| {
            v.parse::<u64>().ok().filter(|n| *n > 0).map(Some).ok_or(())
        })
}

pub(crate) fn set_leave_deadline(ctx: &Ctx, name: &str, after: u64) -> Res<(u64, usize)> {
    let mut deadlines = leave_deadlines(ctx)?;
    let at = deadlines
        .iter()
        .find(|(m, _)| m == name)
        .map_or(now() + after, |(_, t)| (*t).min(now() + after));
    deadlines.retain(|(m, _)| m != name);
    deadlines.push((name.to_string(), at));
    save_leave_deadlines(ctx, &deadlines)?;
    let mut grants = ctx.grants()?;
    let mut capped = 0;
    for g in grants
        .iter_mut()
        .filter(|g| g.machine == name && g.active(now()) && (g.expires == 0 || g.expires > at))
    {
        g.expires = at;
        capped += 1;
    }
    if capped > 0 {
        ctx.save_pruned(grants, ctx.retain()?, &[])?;
    }
    Ok((at, capped))
}

pub(crate) fn leave_deadlines(ctx: &Ctx) -> Res<Vec<(String, u64)>> {
    Ok(ctx
        .read_rows("leave-at.tsv")?
        .into_iter()
        .filter_map(|r| match r.as_slice() {
            [name, t] => Some((name.clone(), t.parse().ok()?)),
            _ => None,
        })
        .collect())
}

pub(crate) fn forget_leave_deadline(ctx: &Ctx, name: &str) -> Res<()> {
    let mut deadlines = leave_deadlines(ctx)?;
    let before = deadlines.len();
    deadlines.retain(|(m, _)| m != name);
    if deadlines.len() == before {
        return Ok(());
    }
    save_leave_deadlines(ctx, &deadlines)
}

fn save_leave_deadlines(ctx: &Ctx, rows: &[(String, u64)]) -> Res<()> {
    crate::write_private(
        &ctx.state.join("leave-at.tsv"),
        &rows
            .iter()
            .map(|(n, t)| format!("{n}\t{t}\n"))
            .collect::<String>(),
    )
}

pub(crate) fn leave_due(ctx: &Ctx) -> Res<()> {
    if !ctx.state.join("leave-at.tsv").exists() {
        return Ok(());
    }
    let _lock = ctx.lock()?;
    let due: Vec<_> = leave_deadlines(ctx)?
        .into_iter()
        .filter(|(_, t)| *t <= now())
        .collect();
    for (name, _) in &due {
        match crate::revoke_machine(ctx, name) {
            Ok((n, _)) => eprintln!(
                "vp serve: machine {name} reached the deadline it set: token revoked, {n} grant(s) revoked"
            ),
            Err(e) => eprintln!("vp serve: machine {name} reached its deadline: {e}"),
        }
    }
    Ok(())
}

fn env_for(
    ctx: &Ctx,
    peer: IpAddr,
    machines: &[crate::Machine],
    query: &str,
    run: &str,
) -> (u16, String) {
    let param = |k: &str| {
        query
            .split('&')
            .find_map(|kv| kv.strip_prefix(k)?.strip_prefix('='))
            .unwrap_or("")
    };
    let release: Vec<&str> = param("release")
        .split(',')
        .filter(|s| !s.is_empty())
        .collect();
    let (grants, secrets) = match (ctx.grants(), ctx.secrets()) {
        (Ok(g), Ok(s)) => (g, s),
        _ => return (500, "broker: unreadable state\n".into()),
    };
    let mine: Vec<&str> = machines.iter().map(|m| m.name.as_str()).collect();
    let now = now();
    for m in &mine {
        crate::audit::seen(m, now);
    }
    let mut body = format!("machine\t{}\n", mine.join(","));
    for g in grants
        .iter()
        .filter(|g| g.active(now) && mine.contains(&g.machine.as_str()))
    {
        if vp_machine::var_problem(&g.var).is_some() {
            continue;
        }
        let (mode, value) = if !g.passthrough {
            (Mode::Proxy, g.placeholder.clone())
        } else if release.contains(&g.var.as_str())
            && !g.unsafe_name
            && vp_machine::passthrough_problem(&g.var).is_some()
        {
            eprintln!(
                "vp serve: refused {} (grant {}) to machine {}: a passthrough name outside the credential shapes, granted without --unsafe-passthrough-name",
                g.var, g.id, g.machine
            );
            return (
                403,
                format!(
                    "grant {} releases the real value as {}, a name not shaped like a credential (ending in _KEY, _TOKEN, _SECRET or _PASSWORD, or a package index URL) and not granted with --unsafe-passthrough-name; not released. Ask the owner to grant it again under such a name, or with --unsafe-passthrough-name\n",
                    g.id, g.var
                ),
            );
        } else if release.contains(&g.var.as_str()) {
            let value = match secrets
                .iter()
                .find(|s| s.name == g.secret)
                .ok_or("unknown secret".to_string())
                .and_then(|s| read_secret(&s.source))
            {
                Ok(v) => v,
                Err(e) => return (500, format!("broker: {} (grant {}): {e}\n", g.var, g.id)),
            };
            let recorded = ctx.lock().and_then(|_lock| {
                if !still_entitled(ctx, g, machines)? {
                    return Ok(false);
                }
                crate::audit::append(ctx, &[crate::audit::run_row("released", g, run)])
                    .map(|()| true)
            });
            match recorded {
                Ok(true) => {}
                Ok(false) => {
                    eprintln!(
                        "vp serve: refused {} (grant {}): revoked, replaced or its machine changed while the value was being read",
                        g.var, g.id
                    );
                    return (
                        409,
                        format!(
                            "grant {} for {} ended while its value was being read; not released\n",
                            g.id, g.var
                        ),
                    );
                }
                Err(e) => {
                    eprintln!(
                        "vp serve: refused {} (grant {}): cannot record the release: {e}",
                        g.var, g.id
                    );
                    return (
                        500,
                        format!(
                            "broker: {} (grant {}): cannot record the release in the audit log\n",
                            g.var, g.id
                        ),
                    );
                }
            }
            eprintln!(
                "vp serve: released {} (grant {}, secret {}) to machine {} at {peer}",
                g.var, g.id, g.secret, g.machine
            );
            crate::audit::used(&g.id, now);
            (Mode::Passthrough, value)
        } else {
            (Mode::Passthrough, String::new())
        };
        body += &format!("{}\t{}\t{}\n", g.var, mode.name(), hex(value.as_bytes()));
    }
    for var in param("want")
        .split(',')
        .filter(|v| vp_machine::var_problem(v).is_none())
    {
        if grants
            .iter()
            .any(|g| g.var == var && g.active(now) && mine.contains(&g.machine.as_str()))
        {
            continue;
        }
        let last = grants
            .iter()
            .rev()
            .find(|g| g.var == var && secrets.iter().any(|s| s.name == g.secret));
        let secret = last.map_or("", |g| g.secret.as_str());
        if let Some(link) = crate::grant_link(mine[0], secret) {
            let note = crate::ask::not_granted(ctx, mine[0], var, last)
                .map(|o| crate::ask::Ask::agent_note(&o))
                .unwrap_or_else(|e| {
                    eprintln!("vp serve: recording an ask from machine {}: {e}", mine[0]);
                    String::new()
                });
            body += &match note.as_str() {
                n if param("ask") == "1" && !n.is_empty() => {
                    format!("missing\t{var}\t{secret}\t{link}\t{n}\n")
                }
                _ => format!("missing\t{var}\t{secret}\t{link}\n"),
            };
        }
    }
    (200, body)
}

fn still_entitled(ctx: &Ctx, g: &crate::Grant, machines: &[crate::Machine]) -> Res<bool> {
    let held = machines.iter().find(|m| m.name == g.machine);
    let same_machine = ctx
        .machines()?
        .iter()
        .any(|m| m.name == g.machine && held.is_some_and(|h| h.token == m.token));
    Ok(same_machine
        && ctx
            .grants()?
            .iter()
            .any(|f| f.id == g.id && f.secret == g.secret && f.passthrough && f.active(now())))
}

fn read_secret(source: &str) -> Res<String> {
    let value = match source.split_once(':') {
        Some(("file", p)) => fs::read_to_string(p).map_err(|e| format!("{p}: {e}"))?,
        Some(("env", v)) => {
            std::env::var(v).map_err(|_| format!("${v} is not set on the broker"))?
        }
        _ => match crate::store::of_source(source) {
            Some((store, r)) => store
                .read(r)
                .map_err(|e| format!("{}: {e}", store.name()))?,
            None => return Err(format!("unsupported source {source}")),
        },
    };
    Ok(value
        .strip_suffix('\n')
        .map(|v| v.strip_suffix('\r').unwrap_or(v))
        .unwrap_or(&value)
        .to_string())
}

fn canonical(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(a) => a.to_ipv4_mapped().map_or(ip, IpAddr::V4),
        v4 => v4,
    }
}

pub(crate) fn wants_json(head: &str) -> bool {
    head.lines().skip(1).any(|l| {
        l.split_once(':').is_some_and(|(k, v)| {
            k.eq_ignore_ascii_case("accept") && v.contains("application/json")
        })
    })
}
