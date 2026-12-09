use crate::Res;
use std::io::{BufRead, IsTerminal, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use vp_machine::json::json_str;

pub fn receive(url: &str, rest: &[&str]) -> Res<()> {
    let (mut listen, mut timeout, mut tailnet) = ("localhost:8790", 300u64, false);
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        match *flag {
            "--tailnet" => tailnet = true,
            "--listen" => listen = it.next().ok_or("--listen needs a loopback address and port")?,
            "--timeout" => {
                timeout = it.next().and_then(|s| s.parse().ok()).filter(|n| (1..=3600).contains(n)).ok_or("--timeout needs seconds from 1 to 3600")?;
            }
            _ => return Err("use vp connect oauth2 --receive URL [--listen ADDR] [--timeout SECONDS] [--tailnet]".into()),
        }
    }
    let (scheme, page) = url
        .split_once("://")
        .ok_or("--receive needs the owner page's HTTP(S) URL")?;
    let authority = page.split('/').next().unwrap_or_default();
    if authority.is_empty()
        || url.contains(['?', '#', '@', '\\', '"'])
        || url.contains(char::is_whitespace)
        || url.contains(char::is_control)
    {
        return Err(
            "--receive needs an owner page URL without credentials, query or fragment".into(),
        );
    }
    let local = authority
        .parse::<SocketAddr>()
        .is_ok_and(|a| a.ip().is_loopback())
        || matches!(authority, "localhost" | "127.0.0.1" | "[::1]")
        || authority
            .strip_prefix("localhost:")
            .is_some_and(|p| p.parse::<u16>().is_ok());
    if scheme != "https" && !(scheme == "http" && local) {
        return Err(
            "the owner page must use HTTPS (plain HTTP is allowed only on loopback)".into(),
        );
    }
    let origin = format!("{scheme}://{authority}");
    if tailnet && (scheme != "https" || !authority.ends_with(".ts.net")) {
        return Err(
            "--tailnet needs the HTTPS .ts.net owner page served by tailscale serve".into(),
        );
    }
    let token = if tailnet {
        String::new()
    } else {
        match std::env::var("VP_UI_TOKEN").ok().filter(|s| !s.is_empty()) {
            Some(t) => t,
            None => {
                eprintln!("Owner token (VP_UI_TOKEN or one line on stdin):");
                let terminal = std::io::stdin().is_terminal();
                if terminal
                    && !Command::new("stty")
                        .arg("-echo")
                        .status()
                        .is_ok_and(|s| s.success())
                {
                    return Err(
                        "cannot hide owner token input; pipe the token on stdin instead".into(),
                    );
                }
                let mut t = String::new();
                let read = std::io::stdin().lock().take(4097).read_line(&mut t);
                if terminal {
                    let _ = Command::new("stty").arg("echo").status();
                    eprintln!();
                }
                read.map_err(|_| "reading owner token failed")?;
                t.trim_end_matches(['\r', '\n']).to_string()
            }
        }
    };
    if !tailnet
        && (token.is_empty()
            || token.len() > 4096
            || !token.bytes().all(|b| b.is_ascii_graphic())
            || token.contains(['"', '\\']))
    {
        return Err(
            "owner token is missing or invalid; set VP_UI_TOKEN or provide one line on stdin"
                .into(),
        );
    }
    let addrs: Vec<SocketAddr> =
        if let Some(port) = listen
            .strip_prefix("localhost:")
            .and_then(|p| p.parse::<u16>().ok())
        {
            vec![
                SocketAddr::from(([127, 0, 0, 1], port)),
                SocketAddr::from(([0, 0, 0, 0, 0, 0, 0, 1], port)),
            ]
        } else {
            vec![listen.parse().map_err(
                |_| "--listen needs a numeric loopback address and port, or localhost:PORT",
            )?]
        };
    if addrs.iter().any(|a| !a.ip().is_loopback() || a.port() == 0) {
        return Err("--listen must use loopback and a nonzero port".into());
    }
    let mut listeners = vec![];
    for addr in addrs {
        let listener = TcpListener::bind(addr).map_err(|_| {
            format!("cannot listen on {addr}; stop the other listener or use --listen")
        })?;
        listener
            .set_nonblocking(true)
            .map_err(|_| "setting receiver nonblocking failed")?;
        listeners.push(listener);
    }
    let deadline = Instant::now() + Duration::from_secs(timeout);
    eprintln!(
        "OAuth receiver listening on {listen}/callback for {timeout} seconds; start sign-in on the broker."
    );
    while Instant::now() < deadline {
        for listener in &listeners {
            let (mut stream, _) = match listener.accept() {
                Ok(s) => s,
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => continue,
                Err(_) => return Err("accepting loopback callback failed".into()),
            };
            let remaining = deadline
                .saturating_duration_since(Instant::now())
                .min(Duration::from_secs(5))
                .max(Duration::from_millis(1));
            let _ = stream.set_read_timeout(Some(remaining));
            let _ = stream.set_write_timeout(Some(remaining));
            let mut request = vec![];
            let mut buf = [0; 2048];
            while request.len() < 16384 && !request.windows(4).any(|w| w == b"\r\n\r\n") {
                if Instant::now() >= deadline {
                    return Err("OAuth receiver timed out waiting for a successful handoff".into());
                }
                let _ = stream.set_read_timeout(Some(
                    deadline
                        .saturating_duration_since(Instant::now())
                        .min(remaining)
                        .max(Duration::from_millis(1)),
                ));
                match stream.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => request.extend_from_slice(&buf[..n]),
                }
            }
            let req = String::from_utf8_lossy(&request);
            let mut first = req.lines().next().unwrap_or_default().split_whitespace();
            let method = first.next().unwrap_or_default();
            let target = first.next().unwrap_or_default();
            let (path, query) = target.split_once('?').unwrap_or((target, ""));
            if method != "GET"
                || path != "/callback"
                || query.is_empty()
                || request.len() >= 16384
                || !request.windows(4).any(|w| w == b"\r\n\r\n")
            {
                reply(
                    &mut stream,
                    400,
                    "Expected an OAuth GET /callback with a query.",
                );
                continue;
            }
            let seconds = deadline
                .saturating_duration_since(Instant::now())
                .as_secs()
                .clamp(1, 30);
            let status = match forward(&origin, &token, query, seconds) {
                Ok(s) => s,
                Err(e) => {
                    reply(&mut stream, 502, &e);
                    return Err(e);
                }
            };
            match status {
                200 => {
                    reply(
                        &mut stream,
                        200,
                        "Callback handed to the broker. It finishes sign-in; you can close this page.",
                    );
                    eprintln!("OAuth callback handed to the broker.");
                    return Ok(());
                }
                400 => reply(
                    &mut stream,
                    400,
                    "Wrong or missing state. Open the broker's sign-in link; the receiver is still waiting.",
                ),
                401 | 403 => {
                    reply(
                        &mut stream,
                        502,
                        "Broker refused owner authentication; check the receiver's terminal.",
                    );
                    return Err(format!(
                        "broker refused owner authentication (HTTP {status}); check the owner token or --tailnet login"
                    ));
                }
                _ => {
                    reply(
                        &mut stream,
                        502,
                        "Broker refused the handoff; check the receiver's terminal.",
                    );
                    return Err(format!(
                        "broker refused OAuth handoff (HTTP {status}); check that a sign-in is waiting"
                    ));
                }
            }
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    Err("OAuth receiver timed out waiting for a successful handoff".into())
}

fn forward(origin: &str, token: &str, query: &str, seconds: u64) -> Res<u16> {
    let body = format!("{{\"url\":{}}}", json_str(query));
    let mut config = format!(
        "header = \"Content-Type: application/json\"\nheader = \"Origin: {origin}\"\ndata-binary = {}\n",
        json_str(&body)
    );
    if !token.is_empty() {
        config += &format!("header = \"Authorization: Bearer {token}\"\n");
    }
    let mut child = Command::new("curl")
        .args([
            "-q",
            "-s",
            "--noproxy",
            "*",
            "--proto",
            "=http,https",
            "--max-time",
            &seconds.to_string(),
            "-o",
            "/dev/null",
            "-w",
            "%{http_code}",
            "-K",
            "-",
            &format!("{origin}/api/oauth/paste"),
        ])
        .env_remove("VP_UI_TOKEN")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "could not run curl for OAuth handoff")?;
    let written = child
        .stdin
        .take()
        .expect("piped")
        .write_all(config.as_bytes());
    let out = child
        .wait_with_output()
        .map_err(|_| "waiting for OAuth handoff failed")?;
    if written.is_err() || !out.status.success() {
        return Err(
            "cannot reach the broker for OAuth handoff; check its URL, TLS and tailnet connection"
                .into(),
        );
    }
    String::from_utf8_lossy(&out.stdout)
        .parse()
        .map_err(|_| "invalid HTTP status from OAuth handoff".into())
}

fn reply(stream: &mut TcpStream, status: u16, body: &str) {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        _ => "Bad Gateway",
    };
    let _ = write!(
        stream,
        "HTTP/1.1 {status} {reason}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
}
