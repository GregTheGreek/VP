use crate::run::{
    broker_url, connect, fetch_env, host_port, machine_token, proxy_vars, runtime_env,
};
use crate::tls::{dial, pump};
use crate::{Refusal, Res};
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::Command;
use std::sync::Arc;
use std::time::Duration;

const REFRESH: Duration = Duration::from_secs(2);
const MAX_HEAD: usize = 64 * 1024;

struct Relay {
    proxy: String,
    broker: String,
    basic: String,
    bearer: String,
    uid: u32,
    also: Option<u32>,
}

pub fn config_dir() -> PathBuf {
    std::env::var("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|_| std::env::var("HOME").map(|h| PathBuf::from(h).join(".config")))
        .unwrap_or_else(|_| PathBuf::from("."))
        .join("vp")
}

pub fn up(args: &[&str]) -> Res<()> {
    let usage = "usage: vp up [--port N] [--env FILE] [--allow-uid UID] [-- <command> [args...]]";
    let (mut port, mut env_file, mut rest, mut also) = (0u16, config_dir().join("env"), args, None);
    let cmd = loop {
        match rest {
            ["--port", v, r @ ..] => {
                (port, rest) = (
                    v.parse().map_err(|_| format!("bad --port {v}\n{usage}"))?,
                    r,
                )
            }
            ["--env", v, r @ ..] => (env_file, rest) = (PathBuf::from(v), r),
            ["--allow-uid", v, r @ ..] => {
                (also, rest) = (
                    Some(
                        v.parse()
                            .map_err(|_| format!("bad --allow-uid {v}\n{usage}"))?,
                    ),
                    r,
                )
            }
            ["--", cmd @ ..] => break cmd,
            [] => break &[][..],
            _ => return Err(usage.into()),
        }
    };
    let var = |k: &str, d: &str| std::env::var(k).unwrap_or_else(|_| d.to_string());
    let (broker, proxy) = (broker_url(), var("VP_PROXY", "http://127.0.0.1:8080"));
    let ca = std::env::var("VP_CA")
        .map(PathBuf::from)
        .unwrap_or_else(|_| crate::state_dir().join("ca/ca.crt"));
    let ca_pem = fs::read_to_string(&ca).map_err(|e| {
        format!(
            "proxy CA {}: {e} (set VP_CA to the broker's ca.crt)",
            ca.display()
        )
    })?;
    let token = machine_token()?.ok_or_else(|| {
        Refusal::new(0, "no_token", "vp up needs this machine's token: enroll it first (the installer, or `vp enroll CODE`)").err()
    })?;
    connect(host_port(&proxy)).map_err(|e| {
        Refusal::new(
            0,
            "proxy_unreachable",
            format!("proxy unreachable at {proxy}: {e}. If the broker is down, tell the owner."),
        )
        .with("proxy", &proxy)
        .err()
    })?;
    let (machine, granted, _) =
        fetch_env(&broker, "/v1/env", Some(&token)).map_err(Refusal::err)?;

    let relay_url = start_relay(port, &proxy, &broker, &token, also)?;
    let holding = crate::holding_token(&token);
    let mut static_env = relay_env(&broker, &relay_url, &ca, &ca_pem)?;
    static_env.push(("VP_UP".into(), relay_url.clone()));
    let mut written = write_env(&env_file, &static_env, &granted, "", true, also.is_some())?;
    let initial: Vec<(String, String)> = static_env
        .iter()
        .cloned()
        .chain(proxy_vars(&granted, "").0)
        .collect();
    eprintln!(
        "vp up: machine {machine}; relay {relay_url} adds this machine's token; {} keeps its placeholders current",
        env_file.display()
    );

    {
        let (env_file, broker) = (env_file.clone(), broker.clone());
        std::thread::spawn(move || {
            let mut last_err = String::new();
            loop {
                std::thread::sleep(REFRESH);
                match fetch_env(&broker, "/v1/env", Some(&token)) {
                    Ok((_, granted, _)) => {
                        last_err.clear();
                        match write_env(
                            &env_file,
                            &static_env,
                            &granted,
                            &written,
                            false,
                            also.is_some(),
                        ) {
                            Ok(body) => written = body,
                            Err(e) => eprintln!("vp up: {e}"),
                        }
                    }
                    Err(r) if r.message != last_err => {
                        eprintln!("vp up: {}", r.message);
                        last_err = r.message;
                    }
                    Err(_) => {}
                }
            }
        });
    }

    let [program, cmd_args @ ..] = cmd else {
        loop {
            std::thread::park();
        }
    };
    if std::env::var_os("BASH_ENV").is_some_and(|v| v != env_file) {
        return Err("BASH_ENV is already set; vp up -- <command> sets it to its env file. Unset it, or source it from that command another way".into());
    }
    let mut c = Command::new(program);
    c.args(cmd_args)
        .envs(initial)
        .env("BASH_ENV", &env_file)
        .env("VP_ENV_FILE", &env_file)
        .env_remove("VP_TOKEN");
    for k in &holding {
        c.env_remove(k);
    }
    let status = c.status().map_err(|e| format!("{program}: {e}"))?;
    std::process::exit(status.code().unwrap_or(1));
}

pub fn relay_env(
    broker: &str,
    relay_url: &str,
    ca: &PathBuf,
    ca_pem: &str,
) -> Res<Vec<(String, String)>> {
    Ok(runtime_env(broker, relay_url, None, ca, ca_pem)?
        .into_iter()
        .map(|(k, v)| match k {
            "VP_CATALOG" => (k.to_string(), format!("{relay_url}/v1/catalog")),
            "NO_PROXY" | "no_proxy" => (k.to_string(), "localhost,127.0.0.1,::1".into()),
            _ => (k.to_string(), v),
        })
        .collect())
}

pub fn start_relay(
    port: u16,
    proxy: &str,
    broker: &str,
    token: &str,
    also: Option<u32>,
) -> Res<String> {
    let listener =
        TcpListener::bind(("127.0.0.1", port)).map_err(|e| format!("127.0.0.1:{port}: {e}"))?;
    let relay_url = format!(
        "http://{}",
        listener.local_addr().map_err(|e| e.to_string())?
    );
    let relay = Arc::new(Relay {
        proxy: proxy.to_string(),
        broker: broker.to_string(),
        basic: base64(format!("vp:{token}").as_bytes()),
        bearer: token.to_string(),
        uid: own_uid(),
        also,
    });
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            let relay = relay.clone();
            std::thread::spawn(move || {
                let _ = serve(&relay, conn);
            });
        }
    });
    Ok(relay_url)
}

fn write_env(
    path: &PathBuf,
    base: &[(String, String)],
    granted: &crate::run::Granted,
    last: &str,
    warn: bool,
    shared: bool,
) -> Res<String> {
    let q = |v: &str| format!("'{}'", v.replace('\'', "'\\''"));
    let (vars, _) = proxy_vars(granted, if warn { "vp up" } else { "" });
    let mut body = String::new();
    for (k, v) in base.iter().chain(vars.iter()) {
        body += &format!("export {k}={}\n", q(v));
    }
    if body != last && shared {
        use std::os::unix::fs::PermissionsExt;
        let tmp = path.with_extension("tmp");
        let err = |e: std::io::Error| format!("{}: {e}", path.display());
        fs::write(&tmp, &body)
            .and_then(|_| fs::set_permissions(&tmp, fs::Permissions::from_mode(0o644)))
            .and_then(|_| fs::rename(&tmp, path))
            .map_err(err)?;
    } else if body != last {
        crate::write_private(path, &body)?;
    }
    Ok(body)
}

fn serve(relay: &Relay, mut client: TcpStream) -> std::io::Result<()> {
    client.set_read_timeout(Some(Duration::from_secs(30)))?;
    let (peer, local) = (client.peer_addr()?, client.local_addr()?);
    if !crate::peer::held_by_user(peer, local, relay.uid)
        && !relay
            .also
            .is_some_and(|u| crate::peer::held_by_user(peer, local, u))
    {
        return refuse(
            &mut client,
            403,
            "vp up's relay serves only the user that started it",
        );
    }
    let mut buf = vec![];
    let end = loop {
        let mut chunk = [0u8; 8192];
        let n = client.read(&mut chunk)?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&chunk[..n]);
        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break i + 4;
        }
        if buf.len() > MAX_HEAD {
            return refuse(&mut client, 431, "request head too large");
        }
    };
    let head = String::from_utf8_lossy(&buf[..end]).to_string();
    let mut lines = head.split("\r\n");
    let first = lines.next().unwrap_or("");
    let mut words = first.split(' ');
    let (method, target) = (words.next().unwrap_or(""), words.next().unwrap_or(""));
    let headers: Vec<&str> = lines.filter(|l| !l.is_empty()).collect();
    let keep = |drop: &[&str]| -> Vec<&str> {
        headers
            .iter()
            .copied()
            .filter(|h| {
                !drop.iter().any(|d| {
                    h.split(':')
                        .next()
                        .unwrap_or("")
                        .trim()
                        .eq_ignore_ascii_case(d)
                })
            })
            .collect()
    };
    let (upstream, out) = if method == "CONNECT" || target.starts_with("http://") {
        let mut extra = vec![format!("Proxy-Authorization: Basic {}", relay.basic)];
        let mut drop = vec!["Proxy-Authorization"];
        if method != "CONNECT" {
            drop.extend(["Connection", "Proxy-Connection"]);
            extra.push("Connection: close".into());
        }
        (relay.proxy.clone(), rebuild(first, &keep(&drop), &extra))
    } else if method == "GET"
        && (target == "/v1/catalog" || target == "/v1/list" || target.starts_with("/v1/list?"))
    {
        let addr = host_port(&relay.broker).to_string();
        let extra = [
            format!("Host: {addr}"),
            format!("Authorization: Bearer {}", relay.bearer),
            "Connection: close".into(),
        ];
        (
            relay.broker.clone(),
            rebuild(
                first,
                &keep(&["Host", "Authorization", "Connection", "Proxy-Connection"]),
                &extra,
            ),
        )
    } else {
        return refuse(
            &mut client,
            400,
            "vp up's relay forwards proxy requests and GET /v1/catalog or /v1/list only",
        );
    };
    let mut up = match dial(&upstream) {
        Ok(s) => s,
        Err(e) => {
            return refuse(
                &mut client,
                502,
                &format!("broker unreachable at {upstream}: {e}"),
            );
        }
    };
    client.set_read_timeout(None)?;
    up.write_all(out.as_bytes())?;
    up.write_all(&buf[end..])?;
    up.flush()?;
    pump(client, up)
}

fn rebuild(first: &str, headers: &[&str], extra: &[String]) -> String {
    let mut out = format!("{first}\r\n");
    for h in headers
        .iter()
        .copied()
        .chain(extra.iter().map(String::as_str))
    {
        out += h;
        out += "\r\n";
    }
    out + "\r\n"
}

fn refuse(client: &mut TcpStream, status: u16, message: &str) -> std::io::Result<()> {
    let body = Refusal::new(status, "relay_refused", message).json();
    write!(
        client,
        "HTTP/1.1 {status} vp up\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )?;
    client.shutdown(std::net::Shutdown::Write)?;
    let deadline = std::time::Instant::now() + Duration::from_secs(1);
    let (mut sink, mut drained) = ([0u8; 8192], 0usize);
    while drained < 64 * 1024 {
        let left = deadline.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            break;
        }
        client.set_read_timeout(Some(left))?;
        match client.read(&mut sink) {
            Ok(n) if n > 0 => drained += n,
            _ => break,
        }
    }
    Ok(())
}

fn own_uid() -> u32 {
    unsafe extern "C" {
        fn getuid() -> u32;
    }
    unsafe { getuid() }
}

pub fn base64(b: &[u8]) -> String {
    const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for c in b.chunks(3) {
        let n = (c[0] as u32) << 16
            | (*c.get(1).unwrap_or(&0) as u32) << 8
            | *c.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            out.push(if i <= c.len() {
                A[(n >> (18 - 6 * i)) as usize & 63] as char
            } else {
                '='
            });
        }
    }
    out
}

const NANOCODE_NOTE: &str = "### On nanocode hands

Commands this session runs on a hand already have this machine's placeholders, the proxy and its CA in their environment: the hand runs under `vp up`, which keeps them current as the owner grants and revokes. Run commands as they are, without `vp run`, which would put the machine's token into the command's environment and so into this transcript. Never print or copy `~/.config/vp/token`. `vp list --json` on a hand shows what that hand is granted; each hand is its own machine, so a placeholder from one hand fails on another (`credential_wrong_machine`).";

pub fn setup(args: &[&str]) -> Res<()> {
    let usage = "usage: vp setup nanocode [DIR]   (vp's instructions into DIR/AGENTS.md, default the current directory: the nanocode brain's workspace)";
    let dir = match args {
        ["nanocode"] => PathBuf::from("."),
        ["nanocode", d] => PathBuf::from(d),
        _ => return Err(usage.into()),
    };
    let source = std::env::var("VP_AGENTS_MD").unwrap_or_else(|_| "/etc/vp/AGENTS.md".into());
    let snippet = fs::read_to_string(&source).map_err(|e| {
        format!("{source}: {e}; the machine installer writes it (or set VP_AGENTS_MD)")
    })?;
    let block = format!(
        "<!-- vp:begin -->\n{}\n\n{NANOCODE_NOTE}\n<!-- vp:end -->\n",
        snippet.trim_end()
    );
    let home = std::env::var("NANOCODE_HOME")
        .map(PathBuf::from)
        .or_else(|_| std::env::var("HOME").map(|h| PathBuf::from(h).join(".nanocode")));
    let mut written = vec![dir.join("AGENTS.md")];
    written.extend(home.ok().map(|h| h.join("AGENTS.md")));
    for path in &written {
        put_block(path, &block)?;
    }
    println!(
        "vp's instructions are in {}: the nanocode CLI reads the AGENTS.md files of the nanocode brain's workspace (run nc there); embedders read {}.",
        written[0].display(),
        written
            .get(1)
            .map_or(String::new(), |p| p.display().to_string())
    );
    println!("Start each hand with: vp up -- nc hand ws://<brain>:9000 --name <hand>");
    Ok(())
}

pub fn put_block(path: &PathBuf, block: &str) -> Res<()> {
    let old = fs::read_to_string(path).unwrap_or_default();
    let (mut kept, mut skip) = (String::new(), false);
    for line in old.lines() {
        if line == "<!-- vp:begin -->" {
            skip = true;
        } else if line == "<!-- vp:end -->" {
            skip = false;
        } else if !skip {
            kept += line;
            kept += "\n";
        }
    }
    if !kept.is_empty() && !kept.ends_with("\n\n") {
        kept += "\n";
    }
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    }
    fs::write(path, format!("{kept}{block}")).map_err(|e| format!("{}: {e}", path.display()))
}
