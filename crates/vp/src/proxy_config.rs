use crate::*;
use std::collections::BTreeSet;
use std::fs;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::Duration;

pub(crate) const MARKER: &str = "{{GRANTS}}";

pub(crate) const DENIED_MARKER: &str = "{{DENIED}}";

pub(crate) const HOSTS_MARKER: &str = "{{HOSTS}}";

pub(crate) const CLIENTS_MARKER: &str = "{{CLIENTS}}";

pub(crate) const AWS_MARKER: &str = "{{AWS_AUTH}}";

pub(crate) const REGISTRIES: &[&str] = &[
    "pypi.org",
    "files.pythonhosted.org",
    "registry.npmjs.org",
    "registry.yarnpkg.com",
    "repo.yarnpkg.com",
    "index.crates.io",
    "static.crates.io",
    "crates.io",
    "proxy.golang.org",
    "sum.golang.org",
];

#[derive(Clone)]
pub(crate) enum ReloadOutcome {
    Live,
    SavedNotLive(String),
    Paused(String),
}

impl ReloadOutcome {
    pub(crate) fn name(&self) -> &'static str {
        match self {
            Self::Live => "live",
            Self::SavedNotLive(_) => "saved_not_live",
            Self::Paused(_) => "paused",
        }
    }

    pub(crate) fn error(&self) -> &str {
        match self {
            Self::Live => "",
            Self::SavedNotLive(e) | Self::Paused(e) => e,
        }
    }
}

pub(crate) static RELOAD: std::sync::Mutex<(u64, ReloadOutcome)> =
    std::sync::Mutex::new((0, ReloadOutcome::Live));

pub(crate) fn last_reload() -> (u64, ReloadOutcome) {
    RELOAD.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

pub(crate) fn source_yaml(s: &Secret, indent: &str) -> Res<String> {
    Ok(match s.source.split_once(':') {
        Some(("file", p)) => format!("type: file\n{indent}path: {}", q(p)),
        Some(("env", v)) => format!("type: env\n{indent}var: {}", q(v)),
        _ => match store::of_source(&s.source) {
            Some((store, r)) => store.source_yaml(r, indent)?,
            None => {
                return Err(format!(
                    "secret {}: unsupported source {}",
                    s.name, s.source
                ));
            }
        },
    })
}

pub(crate) fn split_host(host: &str) -> (bool, &str, Option<&str>) {
    let (plain, rest) = match host.get(..7) {
        Some(s) if s.eq_ignore_ascii_case("http://") => (true, &host[7..]),
        _ => (false, host),
    };
    match rest.rsplit_once(':') {
        Some((h, p)) => (plain, h, Some(p)),
        None => (plain, rest, None),
    }
}

pub(crate) fn rules_yaml(g: &Grant, indent: &str) -> Res<String> {
    let list = |v: &[String]| v.iter().map(|s| q(s)).collect::<Vec<_>>().join(", ");
    let (plain, host, port) = split_host(&g.host);
    let tls = if plain {
        ""
    } else {
        "\n{indent}  require_tls: true"
    };
    let ports = match port.map(str::parse::<u16>) {
        None if plain => "80".to_string(),
        None => "443".to_string(),
        Some(Ok(p)) if p != 0 => p.to_string(),
        _ => return Err(format!("host {:?} has no valid port", g.host)),
    };
    let mut out = String::new();
    for (i, r) in g.rules.iter().enumerate() {
        out += &format!(
            "{indent}- host: {}\n{indent}  ports: [{ports}]{}\n",
            q(host),
            tls.replace("{indent}", indent)
        );
        if let Some(t) = g.until.get(i).filter(|t| **t != 0) {
            out += &format!("{indent}  expires_at: {t}\n");
        }
        if !r.methods.is_empty() {
            out += &format!("{indent}  methods: [{}]\n", list(&r.methods));
        }
        if !r.paths.is_empty() {
            out += &format!("{indent}  paths: [{}]\n", list(&r.paths));
        }
    }
    Ok(out)
}

pub(crate) fn grant_comment(g: &Grant) -> String {
    let expires = if g.expires == 0 {
        "never".into()
    } else {
        g.expires.to_string()
    };
    format!(
        "# grant {} machine={} secret={} expires={}",
        g.id, g.machine, g.secret, expires
    )
}

pub(crate) fn render_grant(g: &Grant, s: &Secret) -> Res<String> {
    let source = source_yaml(s, "            ")?;
    let canonical = |w: &str| {
        let mut c = w.chars();
        c.next().map_or(String::new(), |f| {
            f.to_ascii_uppercase().to_string() + &c.as_str().to_ascii_lowercase()
        })
    };
    let header = g
        .header
        .split('-')
        .map(canonical)
        .collect::<Vec<_>>()
        .join("-");
    Ok(format!(
        "\n        {}\n        - id: {}\n          source:\n            {source}\n          replace:\n            proxy_value: {}\n            match_headers: [{}]\n          outside_rules:\n            message: {}\n          require_approval: true\n          swap_back: true\n{}          rules:\n{}",
        grant_comment(g),
        q(&g.id),
        q(&g.placeholder),
        q(&header),
        q(&g.outside_rules_message()),
        g.budget_yaml("          "),
        rules_yaml(g, "            ")?
    ))
}

pub(crate) fn render_account_header(g: &Grant, s: &Secret, account: &str) -> Res<String> {
    Ok(format!(
        "\n        - id: {}\n          source:\n            {}\n          inject:\n            header: \"Chatgpt-Account-Id\"\n            formatter: {}\n            proxy_value: {}\n          require_approval: true\n          rules:\n{}",
        q(&g.id),
        source_yaml(s, "            ")?,
        q(account),
        q(&g.placeholder),
        rules_yaml(g, "            ")?
    ))
}

pub(crate) fn render_sigv4(g: &Grant, s: &Secret) -> Res<String> {
    let source = source_yaml(s, "        ")?;
    Ok(format!(
        "  {}\n  - name: aws_auth\n    config:\n      id: {}\n      proxy_value: {}\n      outside_rules_message: {}\n      require_approval: true\n{}      access_key_id:\n        {source}\n        json_key: \"AccessKeyId\"\n      secret_access_key:\n        {source}\n        json_key: \"SecretAccessKey\"\n      rules:\n{}",
        grant_comment(g),
        q(&g.id),
        q(&g.placeholder),
        q(&g.outside_rules_message()),
        g.budget_yaml("      "),
        rules_yaml(g, "        ")?
    ))
}

pub(crate) fn q(s: &str) -> String {
    vp_machine::json::json_str(s)
        .chars()
        .map(|c| match c {
            '\u{7f}'..='\u{84}' | '\u{86}'..='\u{9f}' | '\u{fffe}' | '\u{ffff}' => {
                format!("\\u{:04x}", c as u32)
            }
            c => c.to_string(),
        })
        .collect()
}

pub(crate) fn proxy_update(addr: &str, token: &str, clients: Option<&str>) -> Res<()> {
    let mut conn = TcpStream::connect(addr)
        .map_err(|e| format!("reload: proxy management API at {addr}: {e}"))?;
    conn.set_read_timeout(Some(Duration::from_secs(10))).ok();
    let path = if clients.is_some() {
        "/v1/clients"
    } else {
        "/v1/reload"
    };
    let body = clients.unwrap_or("");
    let len = body.len();
    let req = format!(
        "POST {path} HTTP/1.1\r\nHost: {addr}\r\nAuthorization: Bearer {token}\r\nContent-Length: {len}\r\nConnection: close\r\n\r\n{body}"
    );
    conn.write_all(req.as_bytes())
        .map_err(|e| format!("reload: {e}"))?;
    let mut resp = String::new();
    conn.read_to_string(&mut resp)
        .map_err(|e| format!("reload: {e}"))?;
    match resp.split_whitespace().nth(1) {
        Some("200") => Ok(()),
        _ => {
            let body = resp.split("\r\n\r\n").nth(1).unwrap_or("").trim();
            Err(format!(
                "reload rejected: {} {body}",
                resp.lines().next().unwrap_or("")
            ))
        }
    }
}

impl Ctx {
    pub(crate) fn apply(&self, reload: bool) -> Res<usize> {
        let base =
            fs::read_to_string(&self.base).map_err(|e| format!("{}: {e}", self.base.display()))?;
        for m in [
            MARKER,
            DENIED_MARKER,
            HOSTS_MARKER,
            CLIENTS_MARKER,
            AWS_MARKER,
        ] {
            if !base.contains(m) {
                return Err(format!("{}: missing {m} marker", self.base.display()));
            }
        }
        let secrets = self.secrets()?;
        let now = now();
        let (mut entries, mut signers) = (String::new(), String::new());
        let mut count = 0;
        let retain = self.retain()?;
        let grants: Vec<Grant> = self
            .grants()?
            .into_iter()
            .filter(|g| g.retained(now, retain))
            .collect();
        let machines = self.machines()?;
        let (mut denied, mut paused) = (String::new(), String::new());
        let allowed = self.allowed()?;
        let hosts: BTreeSet<&str> = grants
            .iter()
            .filter(|g| !g.passthrough)
            .map(|g| split_host(&g.host).1)
            .chain(REGISTRIES.iter().copied())
            .chain(allowed.iter().map(String::as_str))
            .collect();
        let hosts = hosts.iter().map(|h| q(h)).collect::<Vec<_>>().join(", ");
        let clients = session::clients(self, &machines)?;
        for g in grants.iter().filter(|g| !g.passthrough) {
            let entry = if g.active(now) {
                let machine = machines
                    .iter()
                    .find(|m| m.name == g.machine && m.token != MachineToken::Revoked);
                let ips = machine.map(|m| m.ips.as_slice()).unwrap_or_default();
                if ips.is_empty() {
                    eprintln!(
                        "vp: grant {} is bound to unknown or revoked machine {:?}; its placeholder is rejected everywhere",
                        g.id, g.machine
                    );
                }
                let allow = ips.iter().map(|ip| q(ip)).collect::<Vec<_>>().join(", ");
                let mut allow = if ips.is_empty() {
                    String::new()
                } else {
                    format!("\n          allow_from: [{allow}]")
                };
                if let Some(m) = machine.filter(|m| m.token != MachineToken::Address) {
                    let hash = m.token_hash().unwrap_or("pending");
                    allow += &format!(
                        "\n          allow_client: {}\n          allow_client_sha256: {}",
                        q(&m.name),
                        q(hash)
                    );
                }
                if g.expires != 0 {
                    allow += &format!(
                        "\n          expires_at: {}\n          expired_message: {}",
                        g.expires,
                        q(&g.denial().1)
                    );
                }
                format!(
                    "          reason: \"wrong_machine\"\n          message: {}{allow}",
                    q(&g.wrong_machine_message())
                )
            } else {
                let (reason, message) = g.denial();
                format!(
                    "          reason: {}\n          message: {}",
                    q(reason),
                    q(&message)
                )
            };
            let budget = if g.active(now) && !g.budget_key().is_empty() {
                format!("          budget_key: {}\n", q(&g.budget_key()))
            } else {
                String::new()
            };
            let token = format!(
                "\n        - value: {}\n          id: {}\n{budget}",
                q(&g.placeholder),
                q(&g.id)
            );
            denied += &format!("{token}{entry}");
            paused += &if g.active(now) {
                format!(
                    "{token}          reason: \"paused\"\n          message: {}",
                    q(&g.paused_message())
                )
            } else {
                let (reason, message) = g.denial();
                format!(
                    "{token}          reason: {}\n          message: {}",
                    q(reason),
                    q(&message)
                )
            };
        }
        for g in grants.iter().filter(|g| g.active(now) && !g.passthrough) {
            let Some(secret) = secrets.iter().find(|s| s.name == g.secret) else {
                eprintln!("vp: grant {} skipped: unknown secret {}", g.id, g.secret);
                continue;
            };
            let account = crate::oauth::chatgpt::account(self, &g.secret);
            match if g.sigv4 {
                render_sigv4(g, secret)
            } else if let Some(account) = account {
                render_grant(g, secret)
                    .and_then(|y| Ok(y + &render_account_header(g, secret, &account)?))
            } else {
                render_grant(g, secret)
            } {
                Ok(y) if g.sigv4 => signers += &y,
                Ok(y) => entries += &y,
                Err(e) => {
                    eprintln!("vp: grant {} skipped: {e}", g.id);
                    continue;
                }
            }
            count += 1;
        }
        let or_empty = |s: String| if s.is_empty() { "[]".to_string() } else { s };
        let rendered = base
            .replace(MARKER, &or_empty(entries))
            .replace(DENIED_MARKER, &or_empty(denied))
            .replace(HOSTS_MARKER, &format!("[{hosts}]"))
            .replace(CLIENTS_MARKER, &format!("[{clients}]"))
            .replace(AWS_MARKER, &signers);
        write_private(&self.out, &rendered)?;
        if reload && std::env::var_os("VP_NO_RELOAD").is_none() {
            let mut result = self
                .token()
                .and_then(|t| proxy_update(&self.mgmt, &t, None));
            let mut fell_back = false;
            if let Some(e) = result
                .as_ref()
                .err()
                .filter(|e| e.starts_with("reload rejected"))
                .cloned()
            {
                let fallback = base
                    .replace(MARKER, "[]")
                    .replace(DENIED_MARKER, &or_empty(paused))
                    .replace(HOSTS_MARKER, &format!("[{hosts}]"))
                    .replace(CLIENTS_MARKER, &format!("[{clients}]"))
                    .replace(AWS_MARKER, "");
                write_private(&self.out, &fallback)?;
                result = Err(
                    match self
                        .token()
                        .and_then(|t| proxy_update(&self.mgmt, &t, None))
                    {
                        Ok(()) => {
                            fell_back = true;
                            format!(
                                "{e}\nThe proxy refused the new config, so it runs a fallback: every grant is paused and no placeholder is swapped. This change and every revocation are live. Fix the cause, then `vp apply` (or `vp serve`) loads the full config again."
                            )
                        }
                        Err(e2) => format!(
                            "{e}\nThe fallback config with every grant paused was refused too: {e2}"
                        ),
                    },
                );
            }
            let mut last = RELOAD.lock().unwrap_or_else(|e| e.into_inner());
            match &result {
                Ok(()) => *last = (now, ReloadOutcome::Live),
                Err(e) if fell_back => last.1 = ReloadOutcome::Paused(e.clone()),
                Err(e) => last.1 = ReloadOutcome::SavedNotLive(e.clone()),
            }
            drop(last);
            match &result {
                Ok(()) => {
                    fs::remove_file(self.state.join(RELOAD_PENDING)).ok();
                }
                Err(e) => {
                    write_private(&self.state.join(RELOAD_PENDING), e).ok();
                }
            }
            result.map_err(|e| if fell_back { e } else { format!("{e}\nThe change is saved but NOT live; `vp serve` retries, or run `vp apply`.") })?;
        }
        Ok(count)
    }
}
