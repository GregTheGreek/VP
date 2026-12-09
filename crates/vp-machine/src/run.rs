use crate::{Refusal, Res, random_hex, state_dir};
use std::collections::BTreeMap;
use std::fs;
use std::hash::{Hash, Hasher};
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, Instant};

pub const RUN_LEASE: u64 = 3600;

struct RunSession {
    broker: String,
    parent: String,
    id: String,
    token: String,
    lease: u64,
}

impl RunSession {
    fn start(broker: &str, parent: Option<&str>) -> Res<Self> {
        let parent = parent.filter(|t| t.starts_with("vpm_")).ok_or_else(|| Refusal::new(0, "enrollment_required", "vp run needs an enrolled machine token for run attribution; ask the owner for vp machine token NAME, then run vp enroll CODE").err())?;
        let body = request(broker, "POST", "/v1/run", Some(parent)).map_err(Refusal::err)?;
        let field = |key: &str| {
            body.lines()
                .find_map(|l| l.strip_prefix(key)?.strip_prefix('\t'))
        };
        let (Some(id), Some(token), Some(lease)) = (
            field("run"),
            field("token"),
            field("lease")
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|v| *v >= 2),
        ) else {
            return Err("broker: invalid run session response; not starting command".into());
        };
        if id.len() != 16
            || !id.bytes().all(|b| b.is_ascii_hexdigit())
            || !token.starts_with("vpr_")
            || token.len() != 68
            || !token[4..].bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err("broker: invalid run session response; not starting command".into());
        }
        Ok(Self {
            broker: broker.into(),
            parent: parent.into(),
            id: id.into(),
            token: token.into(),
            lease,
        })
    }

    fn action(&self, action: &str) -> Result<String, Refusal> {
        request(
            &self.broker,
            "POST",
            &format!("/v1/run?action={action}&id={}", self.id),
            Some(&self.parent),
        )
    }
}

impl Drop for RunSession {
    fn drop(&mut self) {
        if self.action("close").is_err() {
            eprintln!(
                "vp run: could not retire run {}; its current lease will expire",
                self.id
            );
        }
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Mode {
    Proxy,
    Withheld,
    Omit,
    Passthrough,
}

impl Mode {
    pub fn parse(s: &str) -> Option<Mode> {
        Some(match s {
            "proxy" => Mode::Proxy,
            "withheld" => Mode::Withheld,
            "omit" => Mode::Omit,
            "passthrough" => Mode::Passthrough,
            _ => return None,
        })
    }
    pub fn name(self) -> &'static str {
        match self {
            Mode::Proxy => "proxy",
            Mode::Withheld => "withheld",
            Mode::Omit => "omit",
            Mode::Passthrough => "passthrough",
        }
    }
}

pub fn hex(b: &[u8]) -> String {
    b.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    (0..s.len())
        .step_by(2)
        .map(|i| s.get(i..i + 2).and_then(|h| u8::from_str_radix(h, 16).ok()))
        .collect()
}

pub fn run(args: &[&str]) -> Res<()> {
    let usage = "usage: vp run [--schema FILE] -- <command> [args...]";
    let mut schema_path = std::env::var("VP_SCHEMA").ok();
    let mut rest = args;
    let cmd = loop {
        match rest {
            ["--schema", v, r @ ..] => (schema_path, rest) = (Some(v.to_string()), r),
            ["--", cmd @ ..] => break cmd,
            [flag, ..] if flag.starts_with("--") => {
                return Err(format!("unknown flag {flag}\n{usage}"));
            }
            cmd => break cmd,
        }
    };
    let [program, cmd_args @ ..] = cmd else {
        return Err(usage.into());
    };
    let var = |k: &str, d: &str| std::env::var(k).unwrap_or_else(|_| d.to_string());
    let (broker, proxy) = (broker_url(), var("VP_PROXY", "http://127.0.0.1:8080"));
    let ca = std::env::var("VP_CA")
        .map(PathBuf::from)
        .unwrap_or_else(|_| state_dir().join("ca/ca.crt"));

    let schema =
        match schema_path.or_else(|| fs::exists("vp.schema").ok()?.then(|| "vp.schema".into())) {
            Some(p) => Some(
                parse_schema(&fs::read_to_string(&p).map_err(|e| format!("schema {p}: {e}"))?)
                    .map_err(|e| format!("schema {p}: {e}"))?,
            ),
            None => None,
        };
    let ca_pem = fs::read_to_string(&ca).map_err(|e| {
        format!(
            "proxy CA {}: {e} (set VP_CA to the broker's ca.crt)",
            ca.display()
        )
    })?;
    let token = machine_token()?;

    let proxy_addr = host_port(&proxy);
    connect(proxy_addr).map_err(|e| {
        let msg = format!("proxy unreachable at {proxy}: {e}; not starting {program}. If the broker is down, tell the owner.");
        Refusal::new(0, "proxy_unreachable", msg).with("proxy", &proxy).err()
    })?;
    let release: Vec<&str> = schema
        .iter()
        .flatten()
        .filter(|(_, m)| *m == Mode::Passthrough)
        .map(|(v, _)| v.as_str())
        .collect();
    let want: Vec<&str> = schema
        .iter()
        .flatten()
        .filter(|(_, m)| matches!(m, Mode::Proxy | Mode::Passthrough))
        .map(|(v, _)| v.as_str())
        .collect();
    let session = RunSession::start(&broker, token.as_deref())?;
    let path = format!(
        "/v1/env?release={}&want={}&ask=1&run={}",
        release.join(","),
        want.join(","),
        session.id
    );
    let (machine, granted, links) =
        fetch_env(&broker, &path, Some(&session.parent)).map_err(|mut r| {
            r.message += &format!("; not starting {program}");
            r.err()
        })?;

    let mut env: Vec<(String, Option<String>)> = vec![];
    let lookup = |v: &str| -> Res<Option<&(Mode, String)>> {
        Ok(granted.iter().rfind(|g| g.0 == v).map(|g| &g.1))
    };
    match &schema {
        Some(schema) => {
            let mut missing = vec![];
            for (v, want) in schema {
                let value = match want {
                    Mode::Omit => None,
                    Mode::Withheld => Some(format!("ph_withheld_{}", random_hex(12)?)),
                    Mode::Proxy | Mode::Passthrough => match lookup(v)? {
                        None => {
                            missing.push((v, want));
                            continue;
                        }
                        Some((got, _)) if got != want => {
                            return Err(format!(
                                "{v}: the schema says {}, but its grant on machine {machine} is {}",
                                want.name(),
                                got.name()
                            ));
                        }
                        Some((_, value)) => Some(value.clone()),
                    },
                };
                env.push((v.clone(), value));
            }
            let refusal = |msg: String| {
                let vars = missing
                    .iter()
                    .map(|(v, _)| v.as_str())
                    .collect::<Vec<_>>()
                    .join(",");
                let first = missing
                    .first()
                    .and_then(|(v, _)| links.iter().find(|l| &l.0 == *v));
                Refusal::new(0, "not_granted", msg)
                    .with("machine", &machine)
                    .with("var", &vars)
                    .with("secret", first.map_or("", |l| l.1.as_str()))
                    .with("grant_link", first.map_or("", |l| l.2.as_str()))
                    .err()
            };
            if !missing.is_empty() && !links.is_empty() {
                let mut msg = String::new();
                for (v, _) in &missing {
                    msg += &match links.iter().find(|l| &l.0 == *v) {
                        Some((_, s, link, asked)) => {
                            let what = if s.is_empty() {
                                v.to_string()
                            } else {
                                format!("{s} ({v})")
                            };
                            let next = if asked.is_empty() {
                                format!("Grant it: {link}")
                            } else {
                                asked.clone()
                            };
                            format!("{machine} has no grant for {what}.\n{next}\n")
                        }
                        None => format!("{machine} has no grant for {v}.\n"),
                    };
                }
                return Err(refusal(format!("{msg}not starting {program}")));
            } else if !missing.is_empty() {
                return Err(refusal(format!(
                    "no active grant on machine {machine} for {}; ask the owner to grant it to machine {machine}; not starting {program}",
                    missing
                        .iter()
                        .map(|(v, m)| format!("{v} ({})", m.name()))
                        .collect::<Vec<_>>()
                        .join(", ")
                )));
            }
        }
        None => {
            let (vars, passthrough) = proxy_vars(&granted, "vp run");
            for v in passthrough {
                eprintln!(
                    "vp run: {v} not set: it is passthrough, so it needs `{v} passthrough` in vp.schema"
                );
            }
            env.extend(vars.into_iter().map(|(k, v)| (k, Some(v))));
        }
    }

    let mut c = Command::new(program);
    c.args(cmd_args);
    let relayed = crate::tls::is_tls(&proxy) || crate::tls::is_tls(&broker);
    let base: Vec<(String, String)> = if relayed {
        let relay_url = crate::up::start_relay(0, &proxy, &broker, &session.token, None)?;
        crate::up::relay_env(&broker, &relay_url, &ca, &ca_pem)?
    } else {
        runtime_env(&broker, &proxy, Some(&session.token), &ca, &ca_pem)?
            .into_iter()
            .map(|(k, v)| (k.to_string(), v))
            .collect()
    };
    c.envs(base);
    c.env_remove("VP_TOKEN");
    for k in token
        .as_deref()
        .map(crate::holding_token)
        .unwrap_or_default()
    {
        c.env_remove(k);
    }
    for (k, v) in env {
        match v {
            Some(v) => c.env(k, v),
            None => c.env_remove(k),
        };
    }
    let mut child = c.spawn().map_err(|e| format!("{program}: {e}"))?;
    let mut renew_at = Instant::now() + Duration::from_secs(session.lease / 2);
    let mut warned = false;
    let status = loop {
        if let Some(status) = child.try_wait().map_err(|e| format!("{program}: {e}"))? {
            break status;
        }
        if Instant::now() >= renew_at {
            match session.action("renew") {
                Ok(_) => {
                    warned = false;
                    renew_at = Instant::now() + Duration::from_secs(session.lease / 2);
                }
                Err(_) => {
                    if !warned {
                        eprintln!(
                            "vp run: run {} could not renew; requests stop when its current lease expires",
                            session.id
                        );
                        warned = true;
                    }
                    renew_at = Instant::now() + Duration::from_secs(30.min(session.lease / 2));
                }
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    drop(session);
    use std::os::unix::process::ExitStatusExt;
    std::process::exit(
        status
            .code()
            .unwrap_or_else(|| 128 + status.signal().unwrap_or(1)),
    );
}

pub fn proxy_vars(granted: &Granted, warn_as: &str) -> (Vec<(String, String)>, Vec<String>) {
    let (mut seen, mut passthrough) = (BTreeMap::new(), vec![]);
    for (v, (mode, value)) in granted.iter().map(|g| (&g.0, &g.1)) {
        if let Some(problem) = crate::var_problem(v) {
            if !warn_as.is_empty() {
                eprintln!("{warn_as}: not set: {problem}");
            }
        } else if *mode == Mode::Proxy {
            seen.insert(v.clone(), value.clone());
        } else {
            passthrough.push(v.clone());
        }
    }
    (seen.into_iter().collect(), passthrough)
}

fn parse_schema(text: &str) -> Res<Vec<(String, Mode)>> {
    let mut out: Vec<(String, Mode)> = vec![];
    for (n, line) in text.lines().enumerate() {
        let line = line.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        let mut words = line.split_whitespace();
        let (Some(var), Some(mode), None) = (words.next(), words.next(), words.next()) else {
            return Err(format!("line {}: expected `NAME MODE`", n + 1));
        };
        let mode = Mode::parse(mode).ok_or(format!(
            "line {}: unknown mode {mode}: use proxy, withheld, omit or passthrough",
            n + 1
        ))?;
        if let Some(problem) = crate::var_problem(var) {
            return Err(format!("line {}: {problem}", n + 1));
        }
        if out.iter().any(|(v, _)| v == var) {
            return Err(format!("line {}: repeated name {var}", n + 1));
        }
        out.push((var.to_string(), mode));
    }
    Ok(out)
}

pub type Granted = Vec<(String, (Mode, String))>;

pub fn machine_token() -> Res<Option<String>> {
    if let Ok(t) = std::env::var("VP_TOKEN") {
        return Ok(Some(t.trim().to_string()));
    }
    let path = match std::env::var_os("VP_TOKEN_FILE") {
        Some(p) => PathBuf::from(p),
        None => match [token_file(), state_dir().join("machine-token")]
            .into_iter()
            .find(|p| p.exists())
        {
            Some(p) => p,
            None => return Ok(None),
        },
    };
    let t = fs::read_to_string(&path).map_err(|e| {
        let msg = format!("no machine token: {}: {e}. Enroll this machine (the installer, or `vp enroll CODE`); ask the owner for a new enrollment code.", path.display());
        Refusal::new(0, "no_token", msg).err()
    })?;
    Ok(Some(t.trim().to_string()).filter(|t| !t.is_empty()))
}

pub fn token_file() -> PathBuf {
    if let Some(p) = std::env::var_os("VP_TOKEN_FILE") {
        return PathBuf::from(p);
    }
    std::env::var("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|_| std::env::var("HOME").map(|h| PathBuf::from(h).join(".config")))
        .unwrap_or_else(|_| PathBuf::from("."))
        .join("vp/token")
}

pub fn broker_url() -> String {
    std::env::var("VP_BROKER").unwrap_or_else(|_| "http://127.0.0.1:9094".into())
}

pub fn enroll(args: &[&str]) -> Res<()> {
    const USE: &str = "usage: vp enroll <code> [--after DURATION]   (the one-time code or machine key the owner gave; --after, such as 6h, has the broker set this machine's leave deadline in the same step)";
    let (code, path) = match args {
        [code] => (code, "/v1/enroll".to_string()),
        [code, "--after", v] => (
            code,
            format!(
                "/v1/enroll?after={}",
                crate::kits::seconds(v).ok_or_else(|| format!(
                    "bad duration {v}: use a number with s, m, h or d, such as 6h\n{USE}"
                ))?
            ),
        ),
        _ => return Err(USE.into()),
    };
    let broker = broker_url();
    let body = request(&broker, "POST", &path, Some(code)).map_err(Refusal::err)?;
    let field = |k: &str| {
        body.lines()
            .find_map(|l| l.strip_prefix(k)?.strip_prefix('\t'))
            .map(str::to_string)
    };
    let (Some(machine), Some(token)) = (field("machine"), field("token")) else {
        return Err("broker: bad response".into());
    };
    let path = token_file();
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    }
    crate::write_private(&path, &format!("{token}\n"))?;
    println!(
        "enrolled: this is machine {machine} on {broker}; its token is in {}",
        path.display()
    );
    Ok(())
}

pub fn request(
    broker: &str,
    method: &str,
    path: &str,
    token: Option<&str>,
) -> Result<String, Refusal> {
    let addr = host_port(broker);
    let err = |e: std::io::Error| {
        let msg = format!(
            "broker unreachable at {broker}: {e}. Check the tailnet, then tell the owner the broker is down."
        );
        Refusal::new(0, "broker_unreachable", msg).with("broker", broker)
    };
    let mut conn = crate::tls::dial(broker).map_err(err)?;
    conn.tcp()
        .set_read_timeout(Some(Duration::from_secs(15)))
        .ok();
    let auth = token
        .map(|t| format!("Authorization: Bearer {t}\r\n"))
        .unwrap_or_default();
    write!(conn, "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nAccept: application/json\r\n{auth}Content-Length: 0\r\nConnection: close\r\n\r\n").map_err(err)?;
    let mut resp = String::new();
    conn.read_to_string(&mut resp).map_err(err)?;
    let (head, body) = resp.split_once("\r\n\r\n").unwrap_or((&resp, ""));
    let status = head
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    if status == 200 {
        return Ok(body.to_string());
    }
    let mut r = crate::json::refusal(body.trim()).unwrap_or_else(|| {
        let text = if body.trim().is_empty() {
            head.lines().next().unwrap_or("")
        } else {
            body.trim()
        };
        Refusal::new(status, "broker_error", text)
    });
    r.status = status;
    r.message = format!("broker at {broker}: {}", r.message);
    Err(r)
}

pub type Missing = Vec<(String, String, String, String)>;

pub fn fetch_env(
    broker: &str,
    path: &str,
    token: Option<&str>,
) -> Result<(String, Granted, Missing), Refusal> {
    let body = request(broker, "GET", path, token)?;
    parse_env(&body)
        .ok_or_else(|| Refusal::new(0, "broker_error", "broker: bad response; tell the owner"))
}

pub fn parse_env(body: &str) -> Option<(String, Granted, Missing)> {
    let mut lines = body.lines();
    let machine = lines.next()?.strip_prefix("machine\t")?.to_string();
    let (mut granted, mut links) = (vec![], vec![]);
    for l in lines {
        match l.split('\t').collect::<Vec<_>>().as_slice() {
            ["missing", var, secret, link, asked @ ..] if asked.len() <= 1 => links.push((
                var.to_string(),
                secret.to_string(),
                link.to_string(),
                asked.first().map_or(String::new(), |a| a.to_string()),
            )),
            [var, mode, value] => granted.push((
                var.to_string(),
                (Mode::parse(mode)?, String::from_utf8(unhex(value)?).ok()?),
            )),
            _ => return None,
        }
    }
    Some((machine, granted, links))
}

pub fn host_port(url: &str) -> &str {
    let rest = url.split_once("://").map_or(url, |(_, r)| r);
    rest.split('/').next().unwrap_or(rest)
}

pub fn connect(addr: &str) -> std::io::Result<TcpStream> {
    let mut last = std::io::Error::other("no address");
    for a in addr.to_socket_addrs()? {
        match TcpStream::connect_timeout(&a, Duration::from_secs(3)) {
            Ok(s) => return Ok(s),
            Err(e) => last = e,
        }
    }
    Err(last)
}

pub fn runtime_env(
    broker: &str,
    proxy: &str,
    token: Option<&str>,
    ca: &PathBuf,
    ca_pem: &str,
) -> Res<Vec<(&'static str, String)>> {
    let ca = fs::canonicalize(ca)
        .map_err(|e| format!("{}: {e}", ca.display()))?
        .display()
        .to_string();
    let bundle = ca_bundle(ca_pem)?;
    let mut env: Vec<(&str, String)> = vec![];
    let with_token = |url: &str| match (token, url.split_once("://")) {
        (Some(t), Some((scheme, rest))) => format!("{scheme}://vp:{t}@{rest}"),
        _ => url.to_string(),
    };
    for k in ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"] {
        env.push((k, with_token(proxy)));
    }
    let catalog = std::env::var("VP_CATALOG")
        .unwrap_or_else(|_| format!("{}/v1/catalog", broker.trim_end_matches('/')));
    let catalog_host = host_port(&catalog)
        .rsplit_once(':')
        .map_or(host_port(&catalog), |(h, _)| h)
        .to_string();
    env.push(("VP_CATALOG", with_token(&catalog)));
    for k in ["NO_PROXY", "no_proxy"] {
        env.push((k, format!("localhost,127.0.0.1,::1,{catalog_host}")));
    }
    env.extend([
        ("NODE_USE_ENV_PROXY", "1".into()),
        ("NODE_EXTRA_CA_CERTS", ca.clone()),
        ("DENO_CERT", ca.clone()),
        ("SSL_CERT_FILE", bundle.clone()),
        ("REQUESTS_CA_BUNDLE", bundle.clone()),
        ("CURL_CA_BUNDLE", bundle.clone()),
        ("GIT_SSL_CAINFO", bundle.clone()),
        ("AWS_CA_BUNDLE", bundle.clone()),
        ("CODEX_CA_CERTIFICATE", bundle),
    ]);
    Ok(env)
}

fn ca_bundle(ca_pem: &str) -> Res<String> {
    let system = std::env::var("SSL_CERT_FILE")
        .into_iter()
        .chain(
            [
                "/etc/ssl/certs/ca-certificates.crt",
                "/etc/pki/tls/certs/ca-bundle.crt",
                "/etc/ssl/cert.pem",
            ]
            .map(String::from),
        )
        .find_map(|p| fs::read_to_string(p).ok())
        .unwrap_or_default();
    let body = format!("{system}\n{ca_pem}");
    let mut h = std::collections::hash_map::DefaultHasher::new();
    body.hash(&mut h);
    let dir = std::env::var("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|_| std::env::var("HOME").map(|h| PathBuf::from(h).join(".cache")))
        .unwrap_or_else(|_| std::env::temp_dir())
        .join("vp");
    let path = dir.join(format!("ca-bundle-{:016x}.pem", h.finish()));
    if !path.exists() {
        let err = |e: std::io::Error| format!("{}: {e}", path.display());
        fs::create_dir_all(&dir).map_err(err)?;
        let tmp = dir.join(format!(".ca-bundle.{}", std::process::id()));
        fs::write(&tmp, body)
            .and_then(|_| fs::rename(&tmp, &path))
            .map_err(err)?;
    }
    Ok(path.display().to_string())
}

pub fn list_mine(json: bool) -> Res<()> {
    if json {
        crate::JSON_MODE.store(true, std::sync::atomic::Ordering::Relaxed);
    }
    let broker = broker_url();
    let token = machine_token()?;
    let path = if json {
        "/v1/list?format=json"
    } else {
        "/v1/list"
    };
    let body = request(&broker, "GET", path, token.as_deref()).map_err(Refusal::err)?;
    print!("{body}");
    Ok(())
}
