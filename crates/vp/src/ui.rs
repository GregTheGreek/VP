use crate::{Ctx, Res, audit, catalog::ip_matches, now, q, random_hex, revoke, write_private};
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpListener, TcpStream};
use std::thread;
use std::time::{Duration, Instant};

const HTML: &str = include_str!("ui/index.html");
const JS: &str = include_str!("ui/app.js");
const CSS: &str = include_str!("ui/app.css");
const SETUP_JS: &str = include_str!("ui/setup.js");
const GEIST: &[u8] = include_bytes!("ui/fonts/geist.woff2");
const GEIST_MONO: &[u8] = include_bytes!("ui/fonts/geist-mono.woff2");
const AUDIT_MAX: usize = 2000;

pub fn start(addr: &str, listen: Option<String>) -> Res<()> {
    let sock: SocketAddr = addr
        .parse()
        .map_err(|_| format!("--ui {addr}: expected IP:PORT"))?;
    if !owner_address(sock.ip()) {
        return Err(format!(
            "--ui {addr}: serve the owner page on loopback or the broker's Tailscale address, never on an address the open network reaches"
        ));
    }
    started();
    let ctx = Ctx::from_env();
    let path = ctx.state.join("ui-token");
    let token = match std::fs::read_to_string(&path) {
        Ok(t) if !t.trim().is_empty() => t.trim().to_string(),
        _ => {
            let t = random_hex(24)?;
            write_private(&path, &format!("{t}\n"))?;
            t
        }
    };
    let owner = std::env::var("VP_OWNER")
        .map(|o| o.trim().to_string())
        .unwrap_or_default();
    let listener = TcpListener::bind(sock).map_err(|e| format!("--ui {addr}: {e}"))?;
    audit::follow();
    eprintln!(
        "vp serve: owner page at http://{addr}/ (owner token in {})",
        path.display()
    );
    match (owner.is_empty(), sock.ip().is_loopback()) {
        (true, _) => {}
        (false, true) => eprintln!(
            "vp serve: owner page: {owner} signs in through tailscale serve (https://<broker>.ts.net/)"
        ),
        (false, false) => eprintln!(
            "vp serve: owner page: VP_OWNER is ignored on {addr}; tailnet sign-in needs --ui on loopback behind tailscale serve"
        ),
    }
    thread::spawn(move || {
        thread::scope(|scope| {
            for conn in listener.incoming().flatten() {
                scope.spawn(|| {
                    if let Err(e) = handle(&ctx, &token, &owner, listen.as_deref(), conn) {
                        eprintln!("vp serve: ui: {e}");
                    }
                });
            }
        });
    });
    Ok(())
}

fn owner_address(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(a) => a.is_loopback() || (a.octets()[0] == 100 && a.octets()[1] & 0xc0 == 64),
        IpAddr::V6(a) => a.is_loopback() || a.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

const NOT_TAILSCALED: &str = "This request carries your tailnet login, but it did not come from tailscaled running as root, so any program on the broker could have sent it. Sign in with the owner token. (The Mac App Store Tailscale runs as you, not root; the Standalone app signs you in.)";
const ON_THE_BROKER: &str = "This request came through tailscale serve from the broker itself, where any program can open this page with your tailnet login. Sign in with the owner token here, or open the page from another of your devices.";

struct Resp {
    status: u16,
    kind: &'static str,
    body: Vec<u8>,
    location: Option<String>,
}

fn json(status: u16, body: String) -> Resp {
    Resp {
        status,
        kind: "application/json",
        body: body.into_bytes(),
        location: None,
    }
}

fn err(status: u16, e: &str) -> Resp {
    json(status, format!("{{\"error\":{}}}", js(e)))
}

fn answer(a: crate::setup::Answer) -> Resp {
    match a {
        Ok(body) => json(200, body),
        Err((status, e)) => err(status, &e),
    }
}

fn read_by(conn: &mut TcpStream, buf: &mut [u8], deadline: Instant) -> std::io::Result<usize> {
    let left = deadline.saturating_duration_since(Instant::now());
    if left.is_zero() {
        return Err(std::io::ErrorKind::TimedOut.into());
    }
    conn.set_read_timeout(Some(left))?;
    conn.read(buf)
}

fn handle(
    ctx: &Ctx,
    token: &str,
    owner: &str,
    listen: Option<&str>,
    mut conn: TcpStream,
) -> Res<()> {
    let deadline = Instant::now() + Duration::from_secs(5);
    conn.set_write_timeout(Some(Duration::from_secs(10))).ok();
    let io = |e: std::io::Error| e.to_string();
    let peer = conn.peer_addr().map_err(io)?.ip().to_canonical();
    let local = conn.local_addr().map_err(io)?.ip().to_canonical();
    let mut req = Vec::new();
    let mut buf = [0u8; 4096];
    let head_end = loop {
        if let Some(i) = req.windows(4).position(|w| w == b"\r\n\r\n") {
            break i + 4;
        }
        if req.len() > 16384 {
            return Err(format!("{peer}: request head too large"));
        }
        match read_by(&mut conn, &mut buf, deadline) {
            Ok(0) | Err(_) => return Ok(()),
            Ok(n) => req.extend_from_slice(&buf[..n]),
        }
    };
    let head = String::from_utf8_lossy(&req[..head_end]).to_string();
    let header = |name: &str| {
        head.lines().skip(1).find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.trim()
                .eq_ignore_ascii_case(name)
                .then(|| v.trim().to_string())
        })
    };
    let len = header("content-length")
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(0)
        .min(16384);
    let mut body = req[head_end..].to_vec();
    while body.len() < len {
        match read_by(&mut conn, &mut buf, deadline) {
            Ok(0) | Err(_) => break,
            Ok(n) => body.extend_from_slice(&buf[..n]),
        }
    }
    body.truncate(len);
    let mut first = head.lines().next().unwrap_or("").split(' ');
    let (method, target) = (first.next().unwrap_or(""), first.next().unwrap_or(""));
    let (path, query) = target.split_once('?').unwrap_or((target, ""));

    let forwarded = header("x-forwarded-for")
        .and_then(|v| v.parse::<IpAddr>().ok())
        .map(|ip| ip.to_canonical());
    let peer = match forwarded {
        Some(ip) if local.is_loopback() && peer.is_loopback() => ip,
        _ => peer,
    };
    let registered = if peer == local {
        None
    } else {
        ctx.machines()?
            .into_iter()
            .find(|m| !m.any_address() && m.ips.iter().any(|ip| ip_matches(ip, peer)))
    };
    let by_token = header("authorization")
        .and_then(|v| v.strip_prefix("Bearer ").map(|t| same(t.trim(), token)))
        .unwrap_or(false);
    let host = header("host").unwrap_or_default();
    let ts_host = host
        .split(':')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase()
        .ends_with(".ts.net");
    let owner_login = !owner.is_empty()
        && local.is_loopback()
        && ts_host
        && header("tailscale-user-login").is_some_and(|l| same(&l, owner));
    let tailnet_refusal = match forwarded {
        _ if !owner_login || by_token => None,
        _ if crate::peer::uid(&conn) != Some(0) => Some(NOT_TAILSCALED),
        Some(ip) if !crate::peer::on_this_host(ip) => None,
        _ => Some(ON_THE_BROKER),
    };
    let by_tailnet = owner_login && !by_token && tailnet_refusal.is_none();
    let via = if by_token {
        "token"
    } else if by_tailnet {
        "tailnet"
    } else {
        ""
    };
    let same_origin = header("sec-fetch-site").as_deref() == Some("same-origin")
        || header("origin").is_some_and(|o| {
            !host.is_empty() && (o == format!("https://{host}") || o == format!("http://{host}"))
        });
    let page = |kind, body: &[u8]| Resp {
        status: 200,
        kind,
        body: body.to_vec(),
        location: None,
    };
    let resp = match (method, path) {
        _ if registered.is_some() => Resp {
            status: 403,
            kind: "text/plain; charset=utf-8",
            body: format!("{peer} is registered machine {}; the owner page is not served to registered machines.\n", registered.as_ref().unwrap().name).into_bytes(),
            location: None,
        },
        ("GET", "/" | "/grant" | "/ask" | "/setup") => page("text/html; charset=utf-8", HTML.as_bytes()),
        ("GET", "/app.js") => page("text/javascript; charset=utf-8", JS.as_bytes()),
        ("GET", "/setup.js") => page("text/javascript; charset=utf-8", SETUP_JS.as_bytes()),
        ("GET", "/app.css") => page("text/css; charset=utf-8", CSS.as_bytes()),
        ("GET", "/fonts/geist.woff2") => page("font/woff2", GEIST),
        ("GET", "/fonts/geist-mono.woff2") => page("font/woff2", GEIST_MONO),
        ("GET", p) if p.starts_with("/oauth/") && p.ends_with("/callback") => {
            let name = &p["/oauth/".len()..p.len() - "/callback".len()];
            let (status, msg, connected) = crate::oauth::deliver(ctx, Some(name), query);
            let title = if status == 200 { "Signed in" } else { "Not signed in" };
            let body = crate::oauth::page(title, &format!("{} <a href=\"/#/secrets\">Back to the owner page</a>", crate::oauth::html(&msg))).into_bytes();
            match connected {
                Some(n) => Resp { status: 303, kind: "text/html; charset=utf-8", body, location: Some(format!("/grant?connected={n}")) },
                None => Resp { status, kind: "text/html; charset=utf-8", body, location: None },
            }
        }
        (_, p) if p.starts_with("/api/") && via.is_empty() => err(401, tailnet_refusal.unwrap_or("owner token required")),
        ("POST", _) if !by_token && !same_origin => err(403, "cross-site request refused: send it from the owner page, or with the owner token"),
        ("GET", "/api/state") => state(ctx, owner, via, listen).unwrap_or_else(|e| json(500, format!("{{\"error\":{}}}", js(&e)))),
        ("GET", "/api/health") => json(200, crate::health::snapshot(ctx)),
        ("GET", "/api/audit") => timeline(ctx, query).unwrap_or_else(|e| json(500, format!("{{\"error\":{}}}", js(&e)))),
        ("GET", "/api/op" | "/api/stores") => op_fields(ctx).unwrap_or_else(|e| err(500, &e)),
        ("POST", "/api/revoke") => revoke_from(ctx, &String::from_utf8_lossy(&body)),
        ("GET", "/api/website") => website(ctx, query),
        ("POST", "/api/grant") => grant_from(ctx, &String::from_utf8_lossy(&body)),
        ("POST", "/api/ask") => ask_from(ctx, &String::from_utf8_lossy(&body)),
        ("POST", "/api/secret") => secret_from(ctx, &String::from_utf8_lossy(&body)),
        ("POST", "/api/group") => group_from(ctx, &String::from_utf8_lossy(&body)),
        ("POST", "/api/oauth/paste") => oauth_paste(ctx, &String::from_utf8_lossy(&body)),
        ("POST", "/api/oauth/start") => oauth_start(ctx, &String::from_utf8_lossy(&body)),
        ("POST", "/api/oauth/device") => oauth_device(&String::from_utf8_lossy(&body)),
        ("GET", "/api/tailnet") => tailnet(ctx),
        ("POST", "/api/machine") => machine_from(ctx, &String::from_utf8_lossy(&body), listen),
        ("POST", "/api/machine/remove") => remove_from(ctx, &String::from_utf8_lossy(&body)),
        ("POST", "/api/machine/code") => code_from(ctx, &String::from_utf8_lossy(&body), listen),
        ("GET", "/api/setup") => answer(crate::setup::state(ctx, listen)),
        ("POST", "/api/store/switch") => store_switch(&String::from_utf8_lossy(&body)),
        ("POST", "/api/oauth/move") => run_vp(&["connect", "move"]),
        ("POST", "/api/setup/store") => answer(crate::setup::save_store(ctx, &String::from_utf8_lossy(&body))),
        ("POST", "/api/setup/tokens") => answer(crate::setup::save_tokens(ctx, &String::from_utf8_lossy(&body))),
        ("POST", "/api/setup/network") => answer(crate::setup::network_seen(ctx)),
        ("POST", "/api/setup/machine") => answer(crate::setup::machine(ctx, &String::from_utf8_lossy(&body), listen)),
        ("POST", "/api/restart") => restart(ctx, if via == "tailnet" { owner } else { "the owner token" }).unwrap_or_else(|e| err(500, &e)),
        _ => Resp { status: 404, kind: "text/plain; charset=utf-8", body: "not found\n".into(), location: None },
    };
    let reason = match resp.status {
        200 => "OK",
        303 => "See Other",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        410 => "Gone",
        502 => "Bad Gateway",
        _ => "Error",
    };
    let csp = "default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'";
    let location = resp
        .location
        .as_deref()
        .map_or(String::new(), |l| format!("Location: {l}\r\n"));
    let head = format!(
        "HTTP/1.1 {} {reason}\r\n{location}Content-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: {csp}\r\nConnection: close\r\n\r\n",
        resp.status,
        resp.kind,
        resp.body.len()
    );
    conn.write_all(&[head.as_bytes(), &resp.body].concat())
        .map_err(io)?;
    if path.starts_with("/api/") || resp.status == 403 {
        let machine = registered.map(|m| m.name).unwrap_or_default();
        eprintln!(
            "{{\"time\":{},\"event\":\"ui\",\"remote\":\"{peer}\",\"machine\":{},\"via\":\"{via}\",\"method\":{},\"path\":{},\"status\":{}}}",
            now(),
            q(&machine),
            js(method),
            js(path),
            resp.status
        );
    }
    Ok(())
}

fn allowances(ctx: &Ctx) -> Res<String> {
    let addr = ctx.mgmt.parse::<SocketAddr>().map_err(|e| e.to_string())?;
    let mut conn =
        TcpStream::connect_timeout(&addr, Duration::from_secs(1)).map_err(|e| e.to_string())?;
    conn.set_read_timeout(Some(Duration::from_secs(2)))
        .map_err(|e| e.to_string())?;
    conn.set_write_timeout(Some(Duration::from_secs(2)))
        .map_err(|e| e.to_string())?;
    let token = ctx.token()?;
    let request = format!(
        "GET /v1/budgets HTTP/1.0\r\nHost: {addr}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
    );
    conn.write_all(request.as_bytes())
        .map_err(|e| e.to_string())?;
    let mut response = String::new();
    conn.take(4 * 1024 * 1024)
        .read_to_string(&mut response)
        .map_err(|e| e.to_string())?;
    if response.split_whitespace().nth(1) != Some("200") {
        return Err("live request allowances unavailable".into());
    }
    let body = response
        .split_once("\r\n\r\n")
        .ok_or("invalid allowance response")?
        .1;
    if !matches!(
        vp_machine::json::Json::parse(body),
        Some(vp_machine::json::Json::Obj(_))
    ) {
        return Err("invalid allowance snapshot".into());
    }
    Ok(body.into())
}

static STARTED: std::sync::OnceLock<std::time::SystemTime> = std::sync::OnceLock::new();

fn started() -> std::time::SystemTime {
    *STARTED.get_or_init(std::time::SystemTime::now)
}

fn broker_json() -> String {
    let started = started();
    let changed = std::env::var_os("VP_BROKER_ENV")
        .and_then(|p| std::fs::metadata(p).and_then(|m| m.modified()).ok())
        .is_some_and(|m| m > started);
    let secs = started
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    format!("{{\"started\":{secs},\"settings_changed\":{changed}}}")
}

fn restart(ctx: &Ctx, by: &str) -> Res<Resp> {
    audit::record_restart(ctx, by)?;
    write_private(
        &crate::supervise::request_file("proxy"),
        &format!("{}\n", now()),
    )?;
    eprintln!(
        "vp serve: restart requested from the owner page by {by}; exiting so the service restarts it"
    );
    thread::spawn(|| {
        thread::sleep(Duration::from_secs(1));
        std::process::exit(0);
    });
    Ok(json(200, format!("{{\"broker\":{}}}", broker_json())))
}

fn state(ctx: &Ctx, owner: &str, via: &str, listen: Option<&str>) -> Res<Resp> {
    let now = now();
    let grants = ctx.grants()?;
    let grants_all = grants.clone();
    let installs = crate::endpoint::installs(ctx)?;
    let (used, seen) = audit::latest();
    let at = |m: &std::collections::BTreeMap<String, u64>, k: &str| m.get(k).copied().unwrap_or(0);
    let list = |v: &[String]| {
        format!(
            "[{}]",
            v.iter().map(|s| js(s)).collect::<Vec<_>>().join(",")
        )
    };
    let active = |pred: &dyn Fn(&crate::Grant) -> bool| {
        grants.iter().filter(|g| g.active(now) && pred(g)).count()
    };
    let machines: Vec<String> = ctx
        .machines()?
        .iter()
        .map(|m| {
            let installed = installs.iter().find(|(n, _)| *n == m.name).map_or(0, |(_, t)| *t);
            let token = m.token.name();
            format!(
                "{{\"name\":{},\"ips\":{},\"active\":{},\"seen\":{},\"installed\":{installed},\"token\":\"{token}\"}}",
                js(&m.name),
                list(&m.ips),
                active(&|g| g.machine == m.name),
                at(&seen, &m.name)
            )
        })
        .collect();
    let marks = crate::store::missing(ctx);
    let titles = crate::store::entry_titles(ctx);
    let secrets: Vec<String> = ctx
        .secrets()?
        .iter()
        .map(|s| {
            let from = crate::store::of_source(crate::signing::credential_source(&s.source))
                .map_or("", |(st, _)| st.name());
            let entry = crate::store::entry_of(&s.source);
            let title = titles.iter().find(|(e, _)| *e == entry).map_or_else(
                || {
                    entry
                        .rsplit(['/', ':'])
                        .find(|p| !p.is_empty())
                        .unwrap_or(&s.name)
                        .to_string()
                },
                |(_, t)| t.clone(),
            );
            format!(
                "{{\"name\":{},\"entry\":{},\"title\":{},\"active\":{},\"missing\":{},\"from\":{}}}",
                js(&s.name),
                js(&crate::sha256_hex(entry.as_bytes())[..16]),
                js(&title),
                active(&|g| g.secret == s.name),
                marks
                    .iter()
                    .find(|(n, _)| *n == s.name)
                    .map_or(0, |(_, t)| *t),
                js(from)
            )
        })
        .collect();
    let grants: Vec<String> = grants
        .iter()
        .map(|g| {
            let state = g.status(now).name();
            format!(
                "{{\"id\":{},\"state\":\"{state}\",\"machine\":{},\"secret\":{},\"var\":{},\"mode\":\"{}\",\"host\":{},\"rules\":{},\"expires\":{},\"revoked\":{},\"used\":{},\"rate\":{},\"max_requests\":{}}}",
                js(&g.id),
                js(&g.machine),
                js(&g.secret),
                js(&g.var),
                crate::mode_name(g),
                js(&g.host),
                js(&crate::fmt_rules(&g.rules)),
                g.expires,
                g.revoked,
                at(&used, &g.id),
                g.rate,
                g.max_requests
            )
        })
        .collect();
    let asks: Vec<String> = crate::ask::visible(ctx, None)?
        .iter()
        .map(|a| crate::ask::json(a, &grants_all, now, true))
        .collect();
    let holds = crate::groups::holds(ctx)?;
    let (leaders, led) = (crate::groups::leaders(ctx)?, crate::groups::led(ctx)?);
    let machines_all = ctx.machines()?;
    let names: Vec<&str> = machines_all.iter().map(|m| m.name.as_str()).collect();
    let groups: Vec<String> = crate::groups::groups(ctx)?
        .iter()
        .map(|g| {
            let list = |v: Vec<&str>| v.iter().map(|s| js(s)).collect::<Vec<_>>().join(",");
            let leader = leaders.iter().find(|l| l.group == g.name);
            format!(
                "{{\"name\":{},\"title\":{},\"follow\":{},\"members\":[{}],\"holders\":[{}],\"leader\":{},\"max\":{},\"led\":[{}]}}",
                js(&g.name),
                js(&g.title),
                g.follow,
                list(g.members.iter().map(String::as_str).collect()),
                list(
                    holds
                        .iter()
                        .filter(|h| h.group == g.name && h.live(now))
                        .map(|h| h.machine.as_str())
                        .collect()
                ),
                leader.map_or("null".into(), |l| js(&l.machine)),
                leader.map_or(0, |l| l.max),
                list(
                    led.iter()
                        .filter(|r| r[0] == g.name && names.contains(&r[2].as_str()))
                        .map(|r| r[2].as_str())
                        .collect()
                )
            )
        })
        .collect();
    let b = crate::backup::status(ctx);
    let backup = format!(
        "{{\"state\":\"{}\",\"ok\":{},\"finished\":{},\"file\":{},\"to\":{},\"error\":{},\"key\":{},\"legacy\":{}}}",
        b.state,
        b.ok,
        b.finished,
        js(&b.file),
        js(&b.to),
        js(&b.error),
        js(&b.key),
        b.legacy
    );
    let providers: Vec<String> = crate::presets::PRESETS
        .iter()
        .filter(|p| p.host.is_some())
        .map(|p| {
            let rules = |ro| crate::fmt_rules(&p.rules(vec![], vec![], ro).unwrap_or_default());
            format!(
                "{{\"name\":{},\"host\":{},\"var\":{},\"placement\":{},\"rules\":{},\"read_only\":{}}}",
                js(p.name),
                js(p.host.unwrap_or("")),
                js(p.var),
                js(&format!("{} header", p.header)),
                js(&rules(false)),
                js(&rules(true))
            )
        })
        .collect();
    Ok(json(
        200,
        format!(
            "{{\"now\":{now},\"broker\":{},\"owner\":{{\"login\":{},\"via\":\"{via}\"}},\"setup\":{},\"install\":{},\"backup\":{backup},\"update\":{},\"health\":{},\"machines\":[{}],\"grants\":[{}],\"secrets\":[{}],\"providers\":[{}],\"groups\":[{}],\"asks\":[{}],\"ask_ttl\":\"{}\",\"budgets\":{},\"connect\":{}}}",
            broker_json(),
            js(owner),
            crate::setup::summary(ctx)?,
            js(&install_command(listen, None)),
            crate::update::Status::read(ctx).json(),
            crate::health::snapshot(ctx),
            machines.join(","),
            grants.join(","),
            secrets.join(","),
            providers.join(","),
            groups.join(","),
            asks.join(","),
            crate::ask::DEFAULT_TTL,
            allowances(ctx).unwrap_or_else(|_| "null".into()),
            crate::oauth::page_json()
        ),
    ))
}

fn machine_endpoint(listen: Option<&str>) -> Option<String> {
    if let Some(broker) = std::env::var("VP_BROKER")
        .ok()
        .filter(|b| vp_machine::tls::is_tls(b))
    {
        return Some(broker);
    }
    let sock = listen.and_then(|l| l.parse::<SocketAddr>().ok())?;
    let host = if sock.ip().is_unspecified() {
        crate::tailscale::self_ips()
            .ok()
            .and_then(|ips| ips.into_iter().find(|ip| !ip.contains(':')))?
    } else {
        match sock.ip() {
            IpAddr::V6(a) => format!("[{a}]"),
            a => a.to_string(),
        }
    };
    Some(format!("http://{host}:{}", sock.port()))
}

pub(crate) fn install_command(listen: Option<&str>, code: Option<&str>) -> String {
    machine_endpoint(listen).map_or(String::new(), |b| {
        crate::endpoint::install_line(&b, code.unwrap_or("vpe_…"))
    })
}

pub(crate) fn pair_command(listen: Option<&str>) -> String {
    machine_endpoint(listen).map_or(String::new(), |b| crate::endpoint::pair_line(&b))
}

fn tailnet(ctx: &Ctx) -> Resp {
    let (peers, error) = match crate::tailscale::unregistered(ctx) {
        Ok(p) => (p, String::new()),
        Err(e) => (vec![], e),
    };
    let list = |v: &[String]| {
        format!(
            "[{}]",
            v.iter().map(|s| js(s)).collect::<Vec<_>>().join(",")
        )
    };
    let peers: Vec<String> = peers
        .iter()
        .map(|n| {
            format!(
                "{{\"name\":{},\"ips\":{},\"tags\":{},\"os\":{}}}",
                js(&n.machine.name),
                list(&n.machine.ips),
                list(&n.tags),
                js(&n.os)
            )
        })
        .collect();
    json(
        200,
        format!(
            "{{\"peers\":[{}],\"error\":{}}}",
            peers.join(","),
            js(&error)
        ),
    )
}

fn machine_from(ctx: &Ctx, body: &str, listen: Option<&str>) -> Resp {
    let name = form(body)
        .into_iter()
        .find(|(k, _)| k == "name")
        .map(|(_, v)| v.trim().to_string())
        .unwrap_or_default();
    if name.is_empty() {
        return err(400, "pick a machine to add");
    }
    let _lock = match ctx.lock() {
        Ok(l) => l,
        Err(e) => return err(500, &e),
    };
    match crate::tailscale::add(ctx, &name) {
        Ok((name, code)) => json(
            200,
            format!(
                "{{\"machine\":{},\"install\":{}}}",
                js(&name),
                js(&install_command(listen, Some(&code)))
            ),
        ),
        Err(e) if e.contains("already registered") => err(409, &e),
        Err(e) => err(400, &e),
    }
}

fn remove_from(ctx: &Ctx, body: &str) -> Resp {
    let name = form(body)
        .into_iter()
        .find(|(k, _)| k == "name")
        .map(|(_, v)| v.trim().to_string())
        .unwrap_or_default();
    let _lock = match ctx.lock() {
        Ok(l) => l,
        Err(e) => return err(500, &e),
    };
    match crate::remove_machine(ctx, &name) {
        Ok(()) => {}
        Err(e) if e.starts_with("unknown machine") => return err(404, &e),
        Err(e) => return err(500, &e),
    }
    if let Err(e) = ctx.apply(true) {
        return err(500, &format!("{name} removed, but: {e}"));
    }
    eprintln!("vp serve: machine {name} removed from the owner page");
    json(200, format!("{{\"machine\":{}}}", js(&name)))
}

fn code_from(ctx: &Ctx, body: &str, listen: Option<&str>) -> Resp {
    let name = form(body)
        .into_iter()
        .find(|(k, _)| k == "name")
        .map(|(_, v)| v.trim().to_string())
        .unwrap_or_default();
    let _lock = match ctx.lock() {
        Ok(l) => l,
        Err(e) => return err(500, &e),
    };
    let result = ctx.machines().and_then(|mut machines| {
        let m = machines
            .iter_mut()
            .find(|m| m.name == name)
            .ok_or(format!("unknown machine {name:?}"))?;
        let code = m.issue_enroll_code()?;
        ctx.save_machines(&machines)?;
        ctx.apply(true)?;
        Ok(code)
    });
    match result {
        Ok(code) => {
            eprintln!("vp serve: machine {name}: new enrollment code from the owner page");
            json(
                200,
                format!(
                    "{{\"machine\":{},\"install\":{}}}",
                    js(&name),
                    js(&install_command(listen, Some(&code)))
                ),
            )
        }
        Err(e) if e.starts_with("unknown machine") => err(404, &e),
        Err(e) => err(500, &e),
    }
}

fn op_fields(ctx: &Ctx) -> Res<Resp> {
    let secrets = ctx.secrets()?;
    let (mut connected, mut error, mut fields) = (false, String::new(), vec![]);
    for st in crate::store::configured() {
        let refs = match st.list() {
            Ok(refs) => refs,
            Err(e) => {
                if st.scheme() == "op" {
                    error = e;
                }
                vec![]
            }
        };
        connected |= st.scheme() == "op";
        for (r, name) in refs {
            let store = js(st.scheme());
            fields.push(
                match secrets
                    .iter()
                    .find(|s| crate::store::names(&s.source, st, &r))
                {
                    Some(s) => format!(
                        "{{\"name\":{},\"store\":{store},\"secret\":{},\"item\":{}}}",
                        js(&name),
                        js(&s.name),
                        js(
                            &crate::sha256_hex(crate::store::source(st, st.item(&r)).as_bytes())
                                [..16]
                        )
                    ),
                    None => format!(
                        "{{\"name\":{},\"store\":{store},\"ref\":{}}}",
                        js(&name),
                        js(&crate::store::shown(st, &r))
                    ),
                },
            );
        }
    }
    Ok(json(
        200,
        format!(
            "{{\"connected\":{connected},\"error\":{},\"fields\":[{}]}}",
            js(&error),
            fields.join(",")
        ),
    ))
}

fn website(ctx: &Ctx, query: &str) -> Resp {
    let secret = form(query)
        .into_iter()
        .find(|(k, _)| k == "secret")
        .map(|(_, v)| v)
        .unwrap_or_default();
    match crate::website_of(ctx, &secret) {
        Ok(host) => json(
            200,
            format!("{{\"host\":{}}}", js(&host.unwrap_or_default())),
        ),
        Err(e) => err(500, &e),
    }
}

fn grant_json(g: &crate::Grant, replaces: &Option<String>) -> String {
    format!(
        "\"id\":{},\"secret\":{},\"var\":{},\"machine\":{},\"host\":{},\"mode\":\"{}\",\"expires\":{},\"replaces\":{}",
        js(&g.id),
        js(&g.secret),
        js(&g.var),
        js(&g.machine),
        js(&g.host),
        crate::mode_name(g),
        g.expires,
        js(replaces.as_deref().unwrap_or_default())
    )
}

fn grant_from(ctx: &Ctx, body: &str) -> Resp {
    let (mut secrets, mut flags, mut group) = (vec![], vec![], None);
    for (k, v) in form(body) {
        match k.as_str() {
            "secret" if !v.is_empty() => secrets.push(v),
            "group" if !v.is_empty() => group = Some(format!("@{v}")),
            _ if v.is_empty() => {}
            "read_only" => flags.push("--read-only".to_string()),
            "provider" if v == "aws" => {
                return err(
                    400,
                    "the owner page doesn't grant AWS keys; use vp grant --provider aws on the broker",
                );
            }
            "machine" | "provider" | "host" | "var" | "header" | "ttl" | "mode" | "method"
            | "path" => flags.extend([format!("--{k}"), v]),
            _ => return err(400, &format!("unknown field {k}")),
        }
    }
    if secrets.is_empty() == group.is_none() {
        return err(400, "pick a secret or a group");
    }
    let secrets: Vec<&str> = secrets.iter().map(String::as_str).collect();
    let flags: Vec<&str> = flags.iter().map(String::as_str).collect();
    let _lock = match ctx.lock() {
        Ok(l) => l,
        Err(e) => return err(500, &e),
    };
    let made = match group.as_deref() {
        Some(g) => crate::groups::grant_cli(ctx, g, &flags),
        None => crate::grant_secrets(ctx, &secrets, &flags),
    };
    let made = match made {
        Ok(r) => r,
        Err(e) => return err(400, &e),
    };
    let ids: Vec<&str> = made.iter().map(|(g, _)| g.id.as_str()).collect();
    if let Err(e) = ctx.apply(true) {
        return err(500, &format!("grant {} saved, but: {e}", ids.join(", ")));
    }
    let all: Vec<String> = made
        .iter()
        .map(|(g, r)| format!("{{{}}}", grant_json(g, r)))
        .collect();
    let (g, r) = &made[0];
    json(
        200,
        format!("{{{},\"grants\":[{}]}}", grant_json(g, r), all.join(",")),
    )
}

fn ask_from(ctx: &Ctx, body: &str) -> Resp {
    let _lock = match ctx.lock() {
        Ok(l) => l,
        Err(e) => return err(500, &e),
    };
    let answer = match crate::ask::answer(ctx, &form(body)) {
        Ok(a) => a,
        Err((status, e)) => return err(status, &e),
    };
    let grant = match &answer.grant {
        Some((g, replaces)) => {
            if let Err(e) = ctx.apply(true) {
                return err(500, &format!("grant {} saved, but: {e}", g.id));
            }
            format!(
                ",\"grant\":{},\"secret\":{},\"var\":{},\"machine\":{},\"expires\":{},\"replaces\":{},\"widened\":{}",
                js(&g.id),
                js(&g.secret),
                js(&g.var),
                js(&g.machine),
                g.expires,
                js(replaces.as_deref().unwrap_or("")),
                answer.widened
            )
        }
        None => String::new(),
    };
    json(
        200,
        format!(
            "{{\"id\":{},\"status\":{}{grant}}}",
            js(&answer.id),
            js(&answer.state)
        ),
    )
}

fn oauth_paste(ctx: &Ctx, body: &str) -> Resp {
    let url = match vp_machine::json::Json::parse(body) {
        Some(j) => j
            .get("url")
            .and_then(|v| v.str())
            .unwrap_or_default()
            .to_string(),
        None => form(body)
            .into_iter()
            .find(|(k, _)| k == "url")
            .map(|(_, v)| v)
            .unwrap_or_default(),
    };
    match crate::oauth::deliver(ctx, None, &url) {
        (200, msg, connected) => json(
            200,
            format!(
                "{{\"ok\":true,\"message\":{},\"connected\":{}}}",
                js(&msg),
                js(connected.as_deref().unwrap_or_default())
            ),
        ),
        (status, msg, _) => err(status, &msg),
    }
}

fn oauth_start(ctx: &Ctx, body: &str) -> Resp {
    match crate::oauth::begin(ctx, &form(body)) {
        Ok(s) => json(
            200,
            format!(
                "{{\"url\":{},\"redirect\":{},\"loopback\":{},\"code\":{}}}",
                js(&s.url),
                js(&s.redirect),
                s.loopback,
                js(&s.code)
            ),
        ),
        Err(e) if e.contains("is waiting for its sign-in") => err(409, &e),
        Err(e) => err(400, &e),
    }
}

fn oauth_device(body: &str) -> Resp {
    let f = form(body);
    let field = |k: &str| {
        f.iter()
            .find(|(n, _)| n == k)
            .map(|(_, v)| v.as_str())
            .unwrap_or_default()
    };
    if field("cancel") == "1" {
        crate::oauth::chatgpt::cancel(field("name"));
    }
    let (state, message) = crate::oauth::chatgpt::status(field("name"));
    json(
        200,
        format!("{{\"state\":{},\"message\":{}}}", js(state), js(&message)),
    )
}

fn store_switch(body: &str) -> Resp {
    let f = form(body);
    let field = |k: &str| {
        f.iter()
            .find(|(n, _)| n == k)
            .map(|(_, v)| v.trim().to_string())
            .unwrap_or_default()
    };
    let Some(st) = crate::store::by_scheme(&field("store")).filter(|s| s.configured().is_some())
    else {
        return err(400, "pick a connected password manager");
    };
    let mut args = vec!["store", "switch", st.scheme()];
    let vault = field("vault");
    if st.scheme() == "op" && !vault.is_empty() {
        args.extend(["--vault", &vault]);
    }
    if field("dry_run") == "1" {
        args.push("--dry-run");
    }
    run_vp(&args)
}

fn run_vp(args: &[&str]) -> Resp {
    let out = match std::env::current_exe()
        .and_then(|exe| std::process::Command::new(exe).args(args).output())
    {
        Ok(out) => out,
        Err(e) => return err(500, &e.to_string()),
    };
    if !out.status.success() {
        let e = String::from_utf8_lossy(&out.stderr);
        return err(400, e.trim().trim_start_matches("vp: "));
    }
    let lines: Vec<String> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(js)
        .collect();
    eprintln!("vp serve: owner page: {}", args.join(" "));
    json(200, format!("{{\"lines\":[{}]}}", lines.join(",")))
}

fn group_from(ctx: &Ctx, body: &str) -> Resp {
    let f = form(body);
    let field = |k: &str| {
        f.iter()
            .find(|(n, _)| n == k)
            .map(|(_, v)| v.trim().to_string())
            .unwrap_or_default()
    };
    let (action, group) = (field("action"), field("group"));
    let secrets: Vec<&str> = f
        .iter()
        .filter(|(n, v)| n == "secret" && !v.trim().is_empty())
        .map(|(_, v)| v.trim())
        .collect();
    let mut args: Vec<&str> = match action.as_str() {
        "add" | "rm" if !secrets.is_empty() => vec![action.as_str(), group.as_str()],
        "add" | "rm" => return err(400, "pick at least one secret"),
        "delete" => vec!["delete", group.as_str()],
        "follow" => vec!["follow", group.as_str()],
        "unfollow" => vec!["follow", group.as_str(), "off"],
        _ => return err(400, "send action=add, rm, delete, follow or unfollow"),
    };
    if action == "add" || action == "rm" {
        args.extend(secrets);
    }
    let _lock = match ctx.lock() {
        Ok(l) => l,
        Err(e) => return err(500, &e),
    };
    match crate::groups::edit(ctx, &args) {
        Ok(message) => json(200, format!("{{\"message\":{}}}", js(&message))),
        Err(e) => err(400, &e),
    }
}

fn secret_from(ctx: &Ctx, body: &str) -> Resp {
    let f = form(body);
    let field = |k: &str| {
        f.iter()
            .find(|(n, _)| n == k)
            .map(|(_, v)| v.trim().to_string())
            .unwrap_or_default()
    };
    let (name, reference) = (field("name"), field("ref"));
    let source = if reference.starts_with("op://") {
        format!("op:{reference}")
    } else {
        reference.clone()
    };
    if !crate::store::of_source(&source).is_some_and(|(st, _)| st.configured().is_some()) {
        return err(
            400,
            "the page adds references from a connected store only, such as op://vault/item/field",
        );
    }
    let _lock = match ctx.lock() {
        Ok(l) => l,
        Err(e) => return err(500, &e),
    };
    match ctx.secrets() {
        Ok(s) if s.iter().any(|s| s.name == name) => {
            return err(
                409,
                &format!("secret {name} already exists; pick another name"),
            );
        }
        Err(e) => return err(500, &e),
        _ => {}
    }
    match crate::add_secret(ctx, &name, &source) {
        Ok(name) => json(200, format!("{{\"secret\":{}}}", js(&name))),
        Err(e) => err(400, &e),
    }
}

pub(crate) fn form(body: &str) -> Vec<(String, String)> {
    body.split('&')
        .filter(|kv| !kv.is_empty())
        .map(|kv| kv.split_once('=').unwrap_or((kv, "")))
        .map(|(k, v)| (decode(k), decode(v)))
        .collect()
}

fn timeline(ctx: &Ctx, query: &str) -> Res<Resp> {
    let param = |k: &str| {
        query
            .split('&')
            .find_map(|kv| kv.strip_prefix(k)?.strip_prefix('='))
            .map(decode)
            .filter(|v| !v.is_empty())
    };
    let (grant, machine) = (param("grant"), param("machine"));
    let (mut total, mut rows) = (0, std::collections::VecDeque::new());
    let mut usage = audit::Usage::new();
    audit::rows_with_usage(
        ctx,
        grant.as_deref(),
        machine.as_deref(),
        |r| {
            total += 1;
            if rows.len() == AUDIT_MAX {
                rows.pop_front();
            }
            rows.push_back(r);
        },
        Some(&mut usage),
    )?;
    let out: Vec<String> = rows.iter().rev().map(audit::Row::json).collect();
    Ok(json(
        200,
        format!(
            "{{\"total\":{total},\"rows\":[{}],\"usage\":{}}}",
            out.join(","),
            usage.json()
        ),
    ))
}

fn revoke_from(ctx: &Ctx, body: &str) -> Resp {
    let fields = |k: &str| -> Vec<String> {
        body.split('&')
            .filter_map(|kv| kv.strip_prefix(k)?.strip_prefix('='))
            .map(decode)
            .filter(|v| !v.is_empty())
            .collect()
    };
    let _lock = match ctx.lock() {
        Ok(l) => l,
        Err(e) => return json(500, format!("{{\"error\":{}}}", js(&e))),
    };
    let (ids, machine) = (fields("grant"), fields("machine"));
    let result = match (ids.is_empty(), machine.as_slice()) {
        (false, []) => revoke(ctx, |g| ids.contains(&g.id)),
        (true, [m]) => crate::revoke_machine(ctx, m).map(|(n, _)| n),
        _ => return json(400, r#"{"error":"send grant=ID or machine=NAME"}"#.into()),
    };
    match result {
        Ok(n) => json(200, format!("{{\"revoked\":{n}}}")),
        Err(e) => json(409, format!("{{\"error\":{}}}", js(&e))),
    }
}

pub(crate) fn decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            b'+' => out.push(b' '),
            b'%' if i + 2 < b.len() => {
                match u8::from_str_radix(std::str::from_utf8(&b[i + 1..i + 3]).unwrap_or(""), 16) {
                    Ok(v) => {
                        out.push(v);
                        i += 2;
                    }
                    Err(_) => out.push(b'%'),
                }
            }
            c => out.push(c),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub(crate) fn js(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out += "\\\"",
            '\\' => out += "\\\\",
            c if (c as u32) < 0x20 || c == '<' || c == '>' || c == '&' => {
                out += &format!("\\u{:04x}", c as u32)
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn same(a: &str, b: &str) -> bool {
    a.len() == b.len()
        && a.bytes()
            .zip(b.bytes())
            .fold(0, |acc, (x, y)| acc | (x ^ y))
            == 0
}
