pub mod chatgpt;
pub(crate) mod receive;

use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

use crate::store::{self, Store};
use crate::{Ctx, Res, Secret, clean, fmt_utc, now, write_private};

const DEVICE_GRANT: &str = "urn:ietf:params:oauth:grant-type:device_code";
const REFRESH_MARGIN_CAP_SECS: u64 = 600;
const FAILED_RETRY_AFTER_SECS: u64 = 60;
const STORE_WRITE_RETRY_WAITS_SECS: [u64; 3] = [0, 2, 5];
const OLD_ITEMS: &str = "oauth-old.tsv";

const SHARED_GITHUB_CLIENT_ID: &str = "Iv23litYAGrENletDAqH";
const SHARED_LINEAR_CLIENT_ID: &str = "";

fn shared_client_id(preset: &str) -> Option<String> {
    let (var, shipped) = match preset {
        "linear" => ("VP_LINEAR_CLIENT_ID", SHARED_LINEAR_CLIENT_ID),
        _ => return None,
    };
    std::env::var(var)
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| (!shipped.is_empty()).then(|| shipped.to_string()))
}

fn default_client_id(ctx: &Ctx) -> Option<String> {
    std::env::var("VP_GITHUB_CLIENT_ID")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| {
            ctx.read_rows("github-app.tsv")
                .ok()?
                .into_iter()
                .next()?
                .get(1)
                .cloned()
        })
        .or_else(|| {
            (!SHARED_GITHUB_CLIENT_ID.is_empty()).then(|| SHARED_GITHUB_CLIENT_ID.to_string())
        })
}

struct Conn {
    name: String,
    provider: String,
    base: String,
    client_id: String,
    store: String,
    access_expires: u64,
    access_lifetime: u64,
    refresh_expires: u64,
    login: String,
    auth: String,
    since: u64,
    resource: String,
}

impl Conn {
    fn due(&self, now: u64) -> bool {
        if self.access_expires == 0 {
            return false;
        }
        let margin = (self.access_lifetime / 4).min(REFRESH_MARGIN_CAP_SECS);
        now + margin >= self.access_expires
    }

    fn label(&self) -> String {
        match self.provider.as_str() {
            "github" => "GitHub".into(),
            chatgpt::PROVIDER => "ChatGPT".into(),
            _ => host_of(&self.base).to_string(),
        }
    }

    fn item(&self) -> Option<(&'static dyn Store, &str)> {
        owned_item(&self.store)
    }
}

fn owned_item(handle: &str) -> Option<(&'static dyn Store, &str)> {
    if handle.starts_with("op://") {
        return Some((&store::op::OnePassword, handle));
    }
    store::of_source(handle)
}

pub fn connect(ctx: &Ctx, args: &[&str]) -> Res<()> {
    match args {
        ["oauth2", "--create-app", "github", rest @ ..] | ["github", "--create-app", rest @ ..] => {
            create_app(ctx, rest)
        }
        ["github", name, rest @ ..] => connect_github(ctx, &conn_name(name)?, rest),
        ["oauth2", name, rest @ ..] if rest.windows(2).any(|w| w == ["--preset", "github"]) => {
            let at = rest
                .windows(2)
                .position(|w| w == ["--preset", "github"])
                .unwrap_or(0);
            let rest = [&rest[..at], &rest[at + 2..]].concat();
            connect_github(ctx, &conn_name(name)?, &rest)
        }
        ["oauth2", "--preset", preset, "--manifest"] | ["oauth2", "--manifest", preset] => {
            let p = PRESETS
                .iter()
                .find(|p| p.name == *preset && !p.manifest.is_empty())
                .ok_or(format!("no app manifest for {preset}: only slack has one"))?;
            println!("{}", p.manifest);
            Ok(())
        }
        ["oauth2", name, rest @ ..] if rest.windows(2).any(|w| w == ["--preset", "chatgpt"]) => {
            let at = rest
                .windows(2)
                .position(|w| w == ["--preset", "chatgpt"])
                .unwrap_or(0);
            let rest = [&rest[..at], &rest[at + 2..]].concat();
            chatgpt::connect(ctx, &conn_name(name)?, &rest)
        }
        ["oauth2", name, rest @ ..] => connect_oauth2(ctx, &conn_name(name)?, rest),
        ["list"] => {
            let now = now();
            println!("NAME\tPROVIDER\tACCESS TOKEN\tREFRESH TOKEN\tSTORED IN");
            for c in conns(ctx)? {
                let when = |t: u64| match t {
                    0 => "never expires".to_string(),
                    t if t <= now => format!("expired {}", fmt_utc(t)),
                    t => format!("until {}", fmt_utc(t)),
                };
                let refresh = if c.access_expires == 0 {
                    "none".into()
                } else {
                    when(c.refresh_expires)
                };
                let stored = match c.item() {
                    Some((s, _)) if pending_path(ctx, &c.name).exists() => format!("broker disk until {} takes the renewed tokens", s.name()),
                    Some((s, item)) => s.describe_owned(item),
                    None => "broker disk, from before 1Password: vp serve moves it once a store is connected".into(),
                };
                println!(
                    "{}\t{}\t{}\t{refresh}\t{stored}",
                    c.name,
                    c.provider,
                    when(c.access_expires)
                );
            }
            Ok(())
        }
        ["move"] => {
            let to = store::active(ctx);
            let place = to
                .configured()
                .ok_or(format!("{} is not connected on this broker", to.name()))?;
            let names = pending_moves(ctx, to)?;
            if names.is_empty() {
                println!("every connection's tokens are already where new sign-ins go");
                return Ok(());
            }
            move_to(ctx, to)?;
            ctx.apply(true).map_err(|e| format!("{e}\nThe old store items are kept until a reload succeeds: run `vp connect move` again then, and it deletes them."))?;
            collect_old(ctx)?;
            for c in conns(ctx)?.iter().filter(|c| names.contains(&c.name)) {
                if let Some((s, item)) = c.item() {
                    println!(
                        "connection {}: its tokens moved to {}",
                        c.name,
                        s.describe_owned(item)
                    );
                }
            }
            println!(
                "moved {} connection(s) into {} ({place})",
                names.len(),
                to.name()
            );
            Ok(())
        }
        ["refresh", name] => {
            let mut all = conns(ctx)?;
            let c = all
                .iter_mut()
                .find(|c| c.name == *name)
                .ok_or(format!("unknown connection {name}"))?;
            let result = renew(ctx, c);
            save_conns(ctx, &all)?;
            result?;
            ctx.apply(true)?;
            println!(
                "{name}: refreshed, valid until {}",
                fmt_utc(c_expiry(&all, name))
            );
            Ok(())
        }
        ["rm", name] => {
            let mut all = conns(ctx)?;
            let Some(c) = all
                .iter()
                .position(|c| c.name == *name)
                .map(|i| all.remove(i))
            else {
                return Err(format!("unknown connection {name}"));
            };
            let revoked = crate::revoke_matching(ctx, |g| g.secret == *name)?;
            save_conns(ctx, &all)?;
            save_app(ctx, name, None)?;
            let _ = fs::remove_file(vault_path(ctx, name));
            clear_pending(ctx, name);
            let mut secrets = ctx.secrets()?;
            secrets.retain(|s| s.name != *name);
            ctx.save_secrets(&secrets)?;
            let applied = ctx.apply(true);
            if let Some((s, item)) = c.item()
                && let Err(e) = s.delete_owned(item)
            {
                eprintln!(
                    "vp: deleting its {} failed, delete it by hand: {e}",
                    s.describe_owned(item)
                );
            }
            applied?;
            if revoked > 0 {
                println!("revoked {revoked} active grant(s)");
            }
            if c.provider == "github" {
                println!(
                    "connection {name} removed. To revoke it at GitHub too: Settings > Applications > Authorized GitHub Apps."
                );
            } else {
                println!(
                    "connection {name} removed. To revoke it at {} too, remove the app from your account's connected apps there.",
                    c.label()
                );
            }
            Ok(())
        }
        _ => Err(crate::USAGE.into()),
    }
}

fn conn_name(name: &str) -> Res<String> {
    if name.is_empty()
        || name.starts_with(['.', '-'])
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return Err(format!(
            "invalid connection name {name:?}: use letters, digits, . _ and -, such as linear"
        ));
    }
    Ok(name.to_string())
}

fn c_expiry(all: &[Conn], name: &str) -> u64 {
    all.iter()
        .find(|c| c.name == name)
        .map_or(0, |c| c.access_expires)
}

fn connect_github(ctx: &Ctx, name: &str, rest: &[&str]) -> Res<()> {
    let (mut client_id, mut scope, mut vault, mut to) =
        (None, String::new(), None, store::active(ctx));
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        let val = it.next().ok_or(format!("{flag} needs a value"))?;
        match *flag {
            "--client-id" => client_id = Some(clean("client-id", val)?),
            "--scope" => scope = clean("scope", val)?,
            "--vault" => vault = Some(clean("vault", val)?),
            "--store" => to = store::by_scheme(val).ok_or(format!("unknown store {val}"))?,
            _ => return Err(format!("unknown flag {flag}")),
        }
    }
    if vault.is_none() && to.configured().is_none() {
        return Err(format!(
            "vp keeps OAuth tokens in {0}, which is not connected on this broker: connect it, or pick another store with --store",
            to.name()
        ));
    }
    if vault.as_ref().is_some_and(|v| v.contains('/')) {
        return Err(format!("invalid vault {vault:?}: name it without '/'"));
    }
    let client_id = client_id.or_else(|| default_client_id(ctx)).ok_or(
        "no GitHub App configured: pass --client-id, or create one with `vp connect oauth2 --create-app github --public-url URL`",
    )?;
    if ctx.secrets()?.iter().any(|s| s.name == name) && !conns(ctx)?.iter().any(|c| c.name == name)
    {
        return Err(format!(
            "a secret named {name} already exists; pick another name"
        ));
    }
    let base = std::env::var("VP_GITHUB_URL").unwrap_or_else(|_| "https://github.com".into());

    let code = post(
        &format!("{base}/login/device/code"),
        &[("client_id", &client_id), ("scope", &scope)],
    )?;
    if let Some(e) = code.get("error") {
        return Err(format!(
            "GitHub refused the device code request: {e} {}",
            code.get("error_description").map_or("", |s| s)
        ));
    }
    let field = |k: &str| {
        code.get(k)
            .cloned()
            .ok_or(format!("GitHub response is missing {k}"))
    };
    let (device_code, user_code, uri) = (
        field("device_code")?,
        field("user_code")?,
        field("verification_uri")?,
    );
    let mut interval: u64 = field("interval")?.parse().unwrap_or(5);
    let deadline = now() + field("expires_in")?.parse::<u64>().unwrap_or(900);
    eprintln!(
        "Open {uri} and enter the code {user_code}  (valid until {})",
        fmt_utc(deadline)
    );

    let tok = loop {
        if now() >= deadline {
            return Err("the code expired before it was entered; run vp connect again".into());
        }
        thread::sleep(Duration::from_secs(interval));
        let r = post(
            &format!("{base}/login/oauth/access_token"),
            &[
                ("client_id", &client_id),
                ("device_code", &device_code),
                ("grant_type", DEVICE_GRANT),
            ],
        )?;
        match r.get("error").map(String::as_str) {
            None => break r,
            Some("authorization_pending") => {}
            Some("slow_down") => {
                interval = r
                    .get("interval")
                    .and_then(|i| i.parse().ok())
                    .unwrap_or(interval + 5)
            }
            Some("access_denied") => return Err("the request was cancelled on GitHub".into()),
            Some("device_flow_disabled") => {
                return Err(
                    "device flow is off for this app: enable it in the GitHub App's settings"
                        .into(),
                );
            }
            Some(e) => {
                return Err(format!(
                    "GitHub: {e} {}",
                    r.get("error_description").map_or("", |s| s)
                ));
            }
        }
    };

    let mut c = Conn {
        name: name.to_string(),
        provider: "github".into(),
        base,
        client_id,
        store: String::new(),
        access_expires: 0,
        access_lifetime: 0,
        refresh_expires: 0,
        login: String::new(),
        auth: String::new(),
        since: 0,
        resource: String::new(),
    };
    let (access, refresh) = store_tokens(&mut c, &tok, "")?;
    c.login = github_login(&c.base, &access).unwrap_or_else(|e| {
        eprintln!("vp: could not read the signed-in GitHub account: {e}");
        String::new()
    });
    let item = to
        .create_owned(vault.as_deref(), name, &fields(&access, &refresh, ""))
        .map_err(|e| {
            format!(
                "saving the tokens to {} failed, nothing was saved; run vp connect again: {e}",
                to.name()
            )
        })?;
    c.store = handle(to, &item);
    install(ctx, c, None)?;
    if refresh.is_empty() {
        eprintln!("Note: this token doesn't expire. Revoke it at GitHub to cut it off everywhere.");
    }
    println!(
        "connected {name}; its tokens are in {}. Grant it with: vp grant {name} --machine <m> --host api.github.com",
        to.describe_owned(&item)
    );
    Ok(())
}

fn install(ctx: &Ctx, c: Conn, app: Option<[String; 4]>) -> Res<()> {
    let name = c.name.clone();
    let _lock = ctx.lock()?;
    let mut all = conns(ctx)?;
    let old = all
        .iter()
        .position(|x| x.name == name)
        .map(|i| all.remove(i));
    if old.is_none() && ctx.secrets()?.iter().any(|s| s.name == name) {
        if let Some((s, i)) = c.item() {
            let _ = s.delete_owned(i);
        }
        return Err(format!(
            "a secret named {name} was added while the sign-in waited, so nothing was saved; pick another name"
        ));
    }
    all.push(c);
    save_conns(ctx, &all)?;
    save_app(ctx, &name, app)?;
    point_secret(ctx, all.last().expect("just pushed"))?;
    let _ = fs::remove_file(vault_path(ctx, &name));
    clear_pending(ctx, &name);
    codes().remove(&name);
    errors().remove(&name);
    let applied = ctx.apply(true);
    if let Some((s, i)) = old.as_ref().and_then(Conn::item)
        && let Err(e) = s.delete_owned(i)
    {
        eprintln!(
            "vp: deleting the previous {} failed, delete it by hand: {e}",
            s.describe_owned(i)
        );
    }
    applied.map(drop)
}

struct Preset {
    name: &'static str,
    auth_url: &'static str,
    token_url: &'static str,
    client_auth: &'static str,
    scope_param: &'static str,
    scope_sep: &'static str,
    extra: &'static [(&'static str, &'static str)],
    broker: bool,
    redirect: &'static str,
    hosts: &'static str,
    manifest: &'static str,
    scopes: &'static [&'static str],
}

fn default_scopes(p: &Preset) -> Vec<String> {
    use vp_machine::json::Json;
    let listed = Json::parse(p.manifest).and_then(|m| {
        match m.get("oauth_config")?.get("scopes")?.get("user")? {
            Json::Arr(a) => Some(a.iter().filter_map(|s| s.str().map(String::from)).collect()),
            _ => None,
        }
    });
    listed.unwrap_or_else(|| p.scopes.iter().map(|s| s.to_string()).collect())
}

const PRESETS: &[Preset] = &[
    Preset {
        name: "linear",
        auth_url: "https://linear.app/oauth/authorize",
        token_url: "https://api.linear.app/oauth/token",
        client_auth: "post",
        scope_param: "scope",
        scope_sep: ",",
        extra: &[],
        broker: true,
        redirect: LOOPBACK_REDIRECT,
        hosts: "api.linear.app",
        manifest: "",
        scopes: &["read", "write"],
    },
    Preset {
        name: "slack",
        auth_url: "https://slack.com/oauth/v2/authorize",
        token_url: "https://slack.com/api/oauth.v2.access",
        client_auth: "post",
        scope_param: "user_scope",
        scope_sep: ",",
        extra: &[],
        broker: false,
        redirect: "http://localhost:8790/callback",
        hosts: "slack.com",
        manifest: SLACK_MANIFEST,
        scopes: &[],
    },
    Preset {
        name: "google",
        auth_url: "https://accounts.google.com/o/oauth2/v2/auth",
        token_url: "https://oauth2.googleapis.com/token",
        client_auth: "post",
        scope_param: "scope",
        scope_sep: " ",
        extra: &[("access_type", "offline"), ("prompt", "consent")],
        broker: false,
        redirect: LOOPBACK_REDIRECT,
        hosts: "gmail.googleapis.com, www.googleapis.com",
        manifest: "",
        scopes: &["https://www.googleapis.com/auth/drive.readonly"],
    },
];

const SLACK_MANIFEST: &str = r#"{"display_information":{"name":"vp broker"},"oauth_config":{"redirect_urls":["http://localhost:8790/callback"],"scopes":{"user":["channels:history","groups:history","im:history","mpim:history","channels:read","groups:read","im:read","mpim:read","users:read","chat:write","reactions:read","reactions:write","files:write","search:read","team:read","emoji:read"]},"pkce_enabled":true},"settings":{"org_deploy_enabled":false,"socket_mode_enabled":false,"token_rotation_enabled":true}}"#;

const LOOPBACK_REDIRECT: &str = "http://127.0.0.1:8790/callback";
const SIGN_IN_WAIT_SECS: u64 = 600;

fn host_of(url: &str) -> &str {
    let rest = url.split_once("://").map_or(url, |(_, r)| r);
    rest.split(['/', '?', '#']).next().unwrap_or(rest)
}

fn loopback(url: &str) -> bool {
    let host = host_of(url);
    let host = host
        .rsplit_once(':')
        .filter(|(_, p)| p.chars().all(|c| c.is_ascii_digit()))
        .map_or(host, |(h, _)| h);
    matches!(host, "127.0.0.1" | "localhost" | "[::1]")
}

fn endpoint(flag: &str, url: &str) -> Res<String> {
    let url = clean(flag, url)?;
    if url.contains(char::is_whitespace) || url.contains('#') || host_of(&url).is_empty() {
        return Err(format!("invalid {flag}: {url:?}"));
    }
    if url.starts_with("https://") || (url.starts_with("http://") && loopback(&url)) {
        return Ok(url);
    }
    Err(format!(
        "invalid {flag}: {url:?}: use https://, or http:// only on 127.0.0.1 or localhost"
    ))
}

fn b64url(b: &[u8]) -> String {
    vp_machine::up::base64(b)
        .trim_end_matches('=')
        .replace('+', "-")
        .replace('/', "_")
}

fn pkce_challenge(verifier: &str) -> String {
    let hex = crate::sha256_hex(verifier.as_bytes());
    let raw: Vec<u8> = (0..hex.len())
        .step_by(2)
        .filter_map(|i| u8::from_str_radix(&hex[i..i + 2], 16).ok())
        .collect();
    b64url(&raw)
}

fn query_of(url: &str) -> &str {
    let url = url.trim();
    let q = url.split_once('?').map_or(url, |(_, q)| q);
    q.split('#').next().unwrap_or(q)
}

fn parse_query(q: &str) -> HashMap<String, String> {
    q.split('&')
        .filter_map(|kv| kv.split_once('='))
        .map(|(k, v)| (dec(k), dec(v)))
        .collect()
}

fn callback(url: &str, state: &str) -> Result<Res<String>, &'static str> {
    let q = parse_query(query_of(url));
    if q.get("state").map(String::as_str) != Some(state) {
        return Err(
            "wrong or missing state: this is not the sign-in vp started; open the link vp printed",
        );
    }
    if let Some(e) = provider_error(&q) {
        return Ok(Err(format!("the provider refused the sign-in: {e}")));
    }
    match q
        .get("code")
        .filter(|c| !c.is_empty() && !c.contains(char::is_control))
    {
        Some(code) => Ok(Ok(code.clone())),
        None => Err("no code in it"),
    }
}

fn flows_dir(ctx: &Ctx) -> PathBuf {
    ctx.state.join("oauth-flows")
}

fn query_path(claim: &Path) -> PathBuf {
    let name = claim
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    claim.with_file_name(format!(".{name}.query"))
}

struct Flow(PathBuf);

impl Drop for Flow {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
        let _ = fs::remove_file(query_path(&self.0));
        let _ = self.0.parent().map(fs::remove_dir);
    }
}

fn alive(pid: &str) -> bool {
    unsafe extern "C" {
        fn kill(pid: i32, sig: i32) -> i32;
    }
    pid.parse::<i32>()
        .is_ok_and(|p| p > 0 && unsafe { kill(p, 0) } == 0)
}

fn flow_state(ctx: &Ctx, name: &str) -> Option<String> {
    let text = fs::read_to_string(flows_dir(ctx).join(name)).ok()?;
    let mut lines = text.lines();
    let state = lines.next()?.trim().to_string();
    let pid = lines.next()?.trim();
    let live = if pid == std::process::id().to_string() {
        let mut flows = page_flows();
        let live = flows
            .get(name)
            .is_some_and(|f| f.state == state && now() < f.started + SIGN_IN_WAIT_SECS);
        if !live {
            flows.remove(name);
        }
        live
    } else {
        alive(pid)
    };
    if live {
        Some(state)
    } else {
        let _ = fs::remove_file(flows_dir(ctx).join(name));
        let _ = fs::remove_file(query_path(&flows_dir(ctx).join(name)));
        None
    }
}

pub fn waiting(ctx: &Ctx) -> Vec<String> {
    let Ok(dir) = fs::read_dir(flows_dir(ctx)) else {
        return vec![];
    };
    let mut out: Vec<String> = dir
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| !n.starts_with('.') && flow_state(ctx, n).is_some())
        .collect();
    out.sort();
    out
}

pub fn deliver(ctx: &Ctx, name: Option<&str>, url: &str) -> (u16, String, Option<String>) {
    let query = query_of(url);
    let given = parse_query(query).remove("state").unwrap_or_default();
    let dir = flows_dir(ctx);
    let candidates: Vec<String> = waiting(ctx)
        .into_iter()
        .filter(|n| name.is_none_or(|x| x == n))
        .collect();
    if candidates.is_empty() {
        return (
            404,
            "No sign-in is waiting on this broker: start one with + Connect under Secrets, or vp connect oauth2.".into(),
            None,
        );
    }
    let found = candidates
        .iter()
        .find(|n| !given.is_empty() && flow_state(ctx, n).as_deref() == Some(given.as_str()));
    let Some(n) = found else {
        return (
            400,
            "Wrong or missing state: this is not the sign-in vp started. Open the link vp gave you."
                .into(),
            None,
        );
    };
    let mine = {
        let mut flows = page_flows();
        match flows.get(n.as_str()) {
            Some(f) if f.state == given => flows.remove(n.as_str()),
            _ => None,
        }
    };
    if let Some(f) = mine {
        let _ = fs::remove_file(dir.join(n));
        let _ = fs::remove_dir(&dir);
        return match callback(url, &f.state) {
            Err(why) => (400, why.into(), None),
            Ok(Err(e)) => (400, format!("{e}. Start the sign-in again."), None),
            Ok(Ok(code)) => {
                match exchange(&f.plan, &code, &f.verifier).and_then(|r| finish(ctx, &f.plan, &r)) {
                    Ok(line) => {
                        eprintln!("vp serve: owner page {line}");
                        (
                            200,
                            format!("Signed in: {n} is connected."),
                            Some(n.clone()),
                        )
                    }
                    Err(e) => (502, format!("Signing in {n} failed: {e}"), None),
                }
            }
        };
    }
    let cli_owned = fs::read_to_string(dir.join(n)).is_ok_and(|t| {
        t.lines()
            .nth(1)
            .is_some_and(|pid| pid.trim() != std::process::id().to_string())
    });
    if !cli_owned {
        return (
            409,
            format!("The sign-in for {n} was already used. Check its row under Secrets."),
            None,
        );
    }
    match write_private(&query_path(&dir.join(n)), query) {
        Ok(()) => (
            200,
            format!(
                "Handed to vp connect oauth2 {n}, which finishes the sign-in in its terminal. You can close this page."
            ),
            None,
        ),
        Err(e) => (500, format!("saving the sign-in failed: {e}"), None),
    }
}

fn listen_loopback(redirect: &str, state: String, tx: std::sync::mpsc::Sender<Res<String>>) {
    let host = host_of(redirect);
    let path = redirect
        .split_once("://")
        .and_then(|(_, r)| r.find('/').map(|i| r[i..].to_string()))
        .unwrap_or_else(|| "/".into());
    let addrs = match host.strip_prefix("localhost") {
        Some(port) => vec![format!("127.0.0.1{port}"), format!("[::1]{port}")],
        None => vec![host.to_string()],
    };
    let mut bound = 0;
    for addr in &addrs {
        let Ok(listener) = TcpListener::bind(addr) else {
            continue;
        };
        bound += 1;
        serve_callback(listener, path.clone(), state.clone(), tx.clone());
    }
    if bound == 0 {
        eprintln!(
            "vp: can't listen on {}; paste the address the browser ends on instead",
            addrs.join(" or ")
        );
    }
}

fn serve_callback(
    listener: TcpListener,
    path: String,
    state: String,
    tx: std::sync::mpsc::Sender<Res<String>>,
) {
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
            let mut buf = Vec::new();
            let mut chunk = [0u8; 2048];
            while !buf.windows(4).any(|w| w == b"\r\n\r\n") && buf.len() < 16384 {
                match stream.read(&mut chunk) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => buf.extend_from_slice(&chunk[..n]),
                }
            }
            let req = String::from_utf8_lossy(&buf);
            let target = req.split_whitespace().nth(1).unwrap_or("/").to_string();
            let (status, title, body, result) = if target.split('?').next() != Some(path.as_str()) {
                ("404 Not Found", "Not found", "", None)
            } else {
                match callback(&target, &state) {
                    Err(why) => ("400 Bad Request", "Refused", why, None),
                    Ok(Err(e)) => (
                        "200 OK",
                        "Sign-in refused",
                        "The provider refused the sign-in; vp connect says why.",
                        Some(Err(e)),
                    ),
                    Ok(Ok(code)) => (
                        "200 OK",
                        "Signed in",
                        "vp connect finishes the sign-in in its terminal. You can close this page.",
                        Some(Ok(code)),
                    ),
                }
            };
            let page = page(title, body);
            let _ = write!(
                stream,
                "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{page}",
                page.len()
            );
            if let Some(r) = result {
                let _ = tx.send(r);
                return;
            }
        }
    });
}

struct Ask {
    client_id: Option<String>,
    preset: Option<&'static Preset>,
    issuer: Option<String>,
    auth_url: Option<String>,
    token_url: Option<String>,
    device_url: Option<String>,
    resource: Option<String>,
    device: bool,
    scopes: Vec<String>,
    secret: String,
    client_auth: Option<String>,
    mode: Option<String>,
    redirect: Option<String>,
    ui: Option<String>,
    vault: Option<String>,
    to: &'static dyn Store,
}

struct Plan {
    name: String,
    preset: Option<&'static Preset>,
    auth_url: String,
    token_url: String,
    device_url: Option<String>,
    client_id: String,
    auth: String,
    secret: String,
    scopes: Vec<String>,
    resource: Option<String>,
    redirect: String,
    mode: String,
    vault: Option<String>,
    to: &'static dyn Store,
}

fn find_preset(val: &str) -> Res<&'static Preset> {
    let names = PRESETS
        .iter()
        .map(|p| p.name)
        .collect::<Vec<_>>()
        .join(", ");
    PRESETS.iter().find(|p| p.name == val).ok_or(format!(
        "unknown preset {val}: use one of {names}, or --auth-url and --token-url"
    ))
}

fn ui_url() -> Option<String> {
    std::env::var("VP_UI_URL")
        .ok()
        .filter(|u| !u.is_empty())
        .map(|u| u.trim_end_matches('/').to_string())
}

fn connect_oauth2(ctx: &Ctx, name: &str, rest: &[&str]) -> Res<()> {
    let mut a = Ask {
        client_id: None,
        preset: None,
        issuer: None,
        auth_url: None,
        token_url: None,
        device_url: None,
        resource: None,
        device: false,
        scopes: vec![],
        secret: String::new(),
        client_auth: None,
        mode: None,
        redirect: None,
        ui: ui_url(),
        vault: None,
        to: store::active(ctx),
    };
    let mut secret_stdin = false;
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        if *flag == "--client-secret-stdin" {
            secret_stdin = true;
            continue;
        }
        if *flag == "--device" {
            a.device = true;
            continue;
        }
        let val = it.next().ok_or(format!("{flag} needs a value"))?;
        match *flag {
            "--client-id" => a.client_id = Some(clean("client-id", val)?),
            "--issuer" => {
                a.issuer = Some(endpoint("issuer", val)?.trim_end_matches('/').to_string())
            }
            "--device-url" => a.device_url = Some(endpoint("device-url", val)?),
            "--resource" => a.resource = Some(endpoint("resource", val)?),
            "--preset" => a.preset = Some(find_preset(val)?),
            "--auth-url" => a.auth_url = Some(endpoint("auth-url", val)?),
            "--token-url" => a.token_url = Some(endpoint("token-url", val)?),
            "--scope" => a.scopes.push(clean("scope", val)?),
            "--client-auth" => match *val {
                "basic" | "post" => a.client_auth = Some(val.to_string()),
                _ => return Err(format!("invalid client-auth {val:?}: use basic or post")),
            },
            "--callback" => match *val {
                "loopback" | "broker" => a.mode = Some(val.to_string()),
                _ => return Err(format!("invalid callback {val:?}: use loopback or broker")),
            },
            "--redirect-uri" => a.redirect = Some(endpoint("redirect-uri", val)?),
            "--vault" => a.vault = Some(clean("vault", val)?),
            "--store" => a.to = store::by_scheme(val).ok_or(format!("unknown store {val}"))?,
            _ => return Err(format!("unknown flag {flag}")),
        }
    }
    if secret_stdin {
        no_secret_in(a.to)?;
        let mut s = String::new();
        std::io::stdin()
            .read_line(&mut s)
            .map_err(|e| format!("reading the client secret: {e}"))?;
        let s = s.trim().to_string();
        if s.is_empty() || s.contains(char::is_control) {
            return Err(
                "--client-secret-stdin: the first line on stdin must be the client secret".into(),
            );
        }
        a.secret = s;
    }
    let plan = plan(ctx, name, a)?;
    if let Some(device_url) = &plan.device_url {
        let mut body = vec![("scope", plan.scopes.join(" "))];
        body.extend(plan.resource.iter().map(|r| ("resource", r.clone())));
        let tok = device_sign_in(
            device_url,
            &plan.token_url,
            &plan.client_id,
            &plan.auth,
            &plan.secret,
            &body,
        )?;
        println!("{}", finish(ctx, &plan, &tok)?);
        return Ok(());
    }
    let (redirect, mode) = (&plan.redirect, plan.mode.as_str());
    let state = crate::random_hex(16)?;
    let verifier = crate::random_hex(32)?;
    let link = link(&plan, &state, &verifier);

    let dir = flows_dir(ctx);
    fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let _ = flow_state(ctx, name);
    let claim = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(dir.join(name));
    let mut claim = match claim {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            return Err(format!(
                "another vp connect oauth2 {name} is waiting for its sign-in; finish or stop it first"
            ));
        }
        Err(e) => return Err(format!("{}: {e}", dir.join(name).display())),
    };
    let flow = Flow(dir.join(name));
    claim
        .write_all(format!("{state}\n{}\n", std::process::id()).as_bytes())
        .map_err(|e| format!("{}: {e}", flow.0.display()))?;
    drop(claim);
    let (tx, rx) = std::sync::mpsc::channel::<Res<String>>();
    if mode == "loopback" {
        listen_loopback(redirect, state.clone(), tx.clone());
    }
    let paste_state = state.clone();
    thread::spawn(move || {
        for line in std::io::stdin().lines().map_while(Result::ok) {
            if line.trim().is_empty() {
                continue;
            }
            match callback(&line, &paste_state) {
                Ok(r) => {
                    let _ = tx.send(r);
                    return;
                }
                Err(why) => eprintln!("vp: refused that address: {why}"),
            }
        }
    });
    eprintln!(
        "The app at {} must have this redirect URI registered, exactly: {redirect}",
        host_of(&plan.auth_url)
    );
    eprintln!(
        "Open this link in a browser signed in to {}:\n\n  {link}\n",
        host_of(&plan.auth_url)
    );
    if mode == "broker" {
        eprintln!("The browser comes back to {redirect} and vp finishes here.");
    } else {
        eprintln!(
            "The browser comes back to {redirect}. If that page doesn't load (vp runs on another machine), copy its address and paste it here, or on the owner page."
        );
    }
    let deadline = now() + SIGN_IN_WAIT_SECS;
    let code = loop {
        if let Ok(r) = rx.recv_timeout(Duration::from_secs(1)) {
            break r?;
        }
        let path = query_path(&flow.0);
        if let Ok(q) = fs::read_to_string(&path) {
            let _ = fs::remove_file(&path);
            match callback(&q, &state) {
                Ok(r) => break r?,
                Err(why) => eprintln!("vp: refused a callback: {why}"),
            }
        }
        if now() >= deadline {
            return Err(
                "nobody finished the sign-in within 10 minutes; run vp connect oauth2 again".into(),
            );
        }
    };
    let r = exchange(&plan, &code, &verifier)?;
    drop(flow);
    println!("{}", finish(ctx, &plan, &r)?);
    Ok(())
}

fn plan(ctx: &Ctx, name: &str, a: Ask) -> Res<Plan> {
    let preset = a.preset;
    let found = match &a.issuer {
        Some(i) => discover(i)?,
        None => HashMap::new(),
    };
    let from =
        |given: Option<String>, key: &str, preset_url: Option<&str>| -> Res<Option<String>> {
            match given.or_else(|| preset_url.map(String::from)) {
                Some(u) => Ok(Some(u)),
                None => found.get(key).map(|u| endpoint(key, u)).transpose(),
            }
        };
    let auth_url = from(
        a.auth_url,
        "authorization_endpoint",
        preset.map(|p| p.auth_url),
    )?;
    let token_url = from(a.token_url, "token_endpoint", preset.map(|p| p.token_url))?
        .ok_or("--token-url is required without --preset or --issuer")?;
    let device_url = from(a.device_url, "device_authorization_endpoint", None)?;
    let device = a.device || (auth_url.is_none() && device_url.is_some());
    let auth_url = if device {
        auth_url.unwrap_or_default()
    } else {
        auth_url.ok_or("--auth-url is required without --preset or --issuer")?
    };
    if device && device_url.is_none() {
        return Err("--device needs --device-url, or an --issuer that lists a device_authorization_endpoint".into());
    }
    if a.vault.is_none() && a.to.configured().is_none() {
        return Err(format!(
            "vp keeps OAuth tokens in {0}, which is not connected on this broker: connect it, or pick another store with --store",
            a.to.name()
        ));
    }
    if a.vault.as_ref().is_some_and(|v| v.contains('/')) {
        return Err(format!("invalid vault {:?}: name it without '/'", a.vault));
    }
    if ctx.secrets()?.iter().any(|s| s.name == name) && !conns(ctx)?.iter().any(|c| c.name == name)
    {
        return Err(format!(
            "a secret named {name} already exists; pick another name"
        ));
    }
    let (mode, redirect) = if device {
        (String::new(), String::new())
    } else {
        callback_for(name, preset, a.mode, a.redirect, a.ui)?
    };
    let client_id = a
        .client_id
        .or_else(|| preset.and_then(|p| shared_client_id(p.name)));
    let (client_id, secret) = match client_id {
        Some(id) => (id, a.secret),
        None => {
            let reg = found.get("registration_endpoint").ok_or(
                "--client-id is required: the client ID of the OAuth app you registered at the provider (this server offers no dynamic registration)",
            )?;
            if device {
                return Err("--device needs --client-id: vp registers itself only for the authorization code flow".into());
            }
            register(&endpoint("registration_endpoint", reg)?, &redirect)?
        }
    };
    if !secret.is_empty() {
        no_secret_in(a.to)?;
    }
    let auth = match (a.client_auth, secret.is_empty()) {
        (Some(a), false) => a,
        (Some(a), true) => {
            return Err(format!(
                "--client-auth {a} needs the client secret: pass --client-secret-stdin"
            ));
        }
        (None, false) => preset.map_or("post", |p| p.client_auth).to_string(),
        (None, true) => String::new(),
    };
    Ok(Plan {
        name: name.to_string(),
        preset,
        auth_url,
        token_url,
        device_url: if device { device_url } else { None },
        client_id,
        auth,
        secret,
        scopes: match (a.scopes.is_empty(), preset) {
            (true, Some(p)) => default_scopes(p),
            _ => a.scopes,
        },
        resource: a.resource,
        redirect,
        mode,
        vault: a.vault,
        to: a.to,
    })
}

fn callback_for(
    name: &str,
    preset: Option<&Preset>,
    mode: Option<String>,
    redirect: Option<String>,
    ui: Option<String>,
) -> Res<(String, String)> {
    let mode = mode.unwrap_or_else(|| {
        if preset.is_some_and(|p| p.broker)
            && ui.as_ref().is_some_and(|u| u.starts_with("https://"))
        {
            "broker".into()
        } else {
            "loopback".into()
        }
    });
    let redirect = match (mode.as_str(), redirect) {
        ("broker", Some(_)) => return Err("--redirect-uri goes with --callback loopback; the broker callback is VP_UI_URL/oauth/NAME/callback".into()),
        ("broker", None) if preset.is_some_and(|p| !p.broker) => {
            return Err(format!("the {} preset needs a loopback redirect: the provider gives a public client no refresh without one. Leave out --callback broker", preset.map_or("", |p| p.name)));
        }
        ("broker", None) => format!("{}/oauth/{name}/callback", ui.ok_or("--callback broker needs VP_UI_URL, the owner page's address")?),
        (_, Some(r)) if !r.starts_with("http://") || !loopback(&r) => return Err(format!("--redirect-uri {r}: a loopback callback is http://127.0.0.1:PORT/PATH or http://localhost:PORT/PATH")),
        (_, r) => r.unwrap_or_else(|| preset.map_or(LOOPBACK_REDIRECT, |p| p.redirect).into()),
    };
    Ok((mode, redirect))
}

fn link(p: &Plan, state: &str, verifier: &str) -> String {
    let mut params = vec![
        ("response_type", "code".to_string()),
        ("client_id", p.client_id.clone()),
        ("redirect_uri", p.redirect.clone()),
        ("state", state.to_string()),
        ("code_challenge", pkce_challenge(verifier)),
        ("code_challenge_method", "S256".into()),
    ];
    if !p.scopes.is_empty() {
        params.push((
            p.preset.map_or("scope", |p| p.scope_param),
            p.scopes.join(p.preset.map_or(" ", |p| p.scope_sep)),
        ));
    }
    params.extend(
        p.preset
            .map_or(&[][..], |p| p.extra)
            .iter()
            .map(|(k, v)| (*k, v.to_string())),
    );
    params.extend(p.resource.iter().map(|r| ("resource", r.clone())));
    let sep = if p.auth_url.contains('?') { '&' } else { '?' };
    format!(
        "{}{sep}{}",
        p.auth_url,
        params
            .iter()
            .map(|(k, v)| format!("{k}={}", enc(v)))
            .collect::<Vec<_>>()
            .join("&")
    )
}

fn exchange(p: &Plan, code: &str, verifier: &str) -> Res<HashMap<String, String>> {
    let mut form = vec![
        ("grant_type", "authorization_code"),
        ("code", code),
        ("redirect_uri", p.redirect.as_str()),
        ("code_verifier", verifier),
    ];
    form.extend(p.resource.iter().map(|r| ("resource", r.as_str())));
    token_request(&p.token_url, &p.client_id, &p.auth, &p.secret, &form)
}

fn finish(ctx: &Ctx, p: &Plan, r: &HashMap<String, String>) -> Res<String> {
    let mut c = Conn {
        name: p.name.clone(),
        provider: p
            .preset
            .map_or("oauth2".into(), |p| format!("oauth2:{}", p.name)),
        base: p.token_url.clone(),
        client_id: p.client_id.clone(),
        store: String::new(),
        access_expires: 0,
        access_lifetime: 0,
        refresh_expires: 0,
        login: String::new(),
        auth: p.auth.clone(),
        since: 0,
        resource: p.resource.clone().unwrap_or_default(),
    };
    if let Some(e) = provider_error(r) {
        return Err(format!("{} refused the sign-in: {e}", c.label()));
    }
    let (access, refresh) = store_tokens(&mut c, r, "")?;
    let item =
        p.to.create_owned(
            p.vault.as_deref(),
            &p.name,
            &fields(&access, &refresh, &p.secret),
        )
        .map_err(|e| {
            format!(
                "saving the tokens to {} failed, nothing was saved; sign in again: {e}",
                p.to.name()
            )
        })?;
    c.store = handle(p.to, &item);
    let label = c.label();
    let app = p.device_url.is_none().then(|| {
        [
            p.auth_url.clone(),
            p.scopes.join(" "),
            p.redirect.clone(),
            p.vault.clone().unwrap_or_default(),
        ]
    });
    install(ctx, c, app)?;
    if refresh.is_empty() {
        eprintln!(
            "Note: {label} sent no refresh token, so vp can't renew this one. Revoke it at {label} to cut it off everywhere."
        );
    }
    let host = p
        .resource
        .as_deref()
        .map(host_of)
        .or(p.preset.map(|p| p.hosts))
        .unwrap_or("<api host>");
    Ok(format!(
        "connected {}; its tokens are in {}. Grant it with: vp grant {} --machine <m> --host {host}",
        p.name,
        p.to.describe_owned(&item),
        p.name
    ))
}

struct PageFlow {
    plan: Plan,
    state: String,
    verifier: String,
    started: u64,
}

fn page_flows() -> std::sync::MutexGuard<'static, std::collections::BTreeMap<String, PageFlow>> {
    static FLOWS: std::sync::Mutex<std::collections::BTreeMap<String, PageFlow>> =
        std::sync::Mutex::new(std::collections::BTreeMap::new());
    FLOWS.lock().unwrap_or_else(|e| e.into_inner())
}

pub struct Started {
    pub url: String,
    pub redirect: String,
    pub loopback: bool,
    pub code: String,
}

pub fn begin(ctx: &Ctx, f: &[(String, String)]) -> Res<Started> {
    let field = |k: &str| {
        f.iter()
            .find(|(n, _)| n == k)
            .map(|(_, v)| v.trim().to_string())
            .unwrap_or_default()
    };
    let name = conn_name(&field("name"))?;
    let ui = ui_url().or_else(|| {
        endpoint("origin", &field("origin"))
            .ok()
            .map(|o| o.trim_end_matches('/').to_string())
    });
    let reconnecting = field("reconnect") == "1";
    if let Some(to) = chatgpt_store(ctx, &name, reconnecting, &field("preset"))? {
        return chatgpt::begin(ctx, &name, to);
    }
    let plan = if reconnecting {
        replan(ctx, &name)?
    } else {
        let preset = match field("preset").as_str() {
            "" => None,
            p => Some(find_preset(p)?),
        };
        let issuer = match (preset, field("issuer")) {
            (Some(_), _) => None,
            (None, i) if i.is_empty() => {
                return Err("pick a provider, or name its issuer URL".into());
            }
            (None, i) => Some(endpoint("issuer", &i)?.trim_end_matches('/').to_string()),
        };
        let scopes = field("scope")
            .split([' ', ','])
            .filter(|s| !s.is_empty())
            .map(|s| clean("scope", s))
            .collect::<Res<Vec<_>>>()?;
        let secret = field("client_secret");
        if secret.contains(char::is_control) {
            return Err("invalid client secret".into());
        }
        let client_id = Some(field("client_id"))
            .filter(|s| !s.is_empty())
            .map(|s| clean("client ID", &s))
            .transpose()?;
        let broker = preset.is_none_or(|p| p.broker)
            && ui
                .as_deref()
                .is_some_and(|u| u.starts_with("https://") || loopback(u));
        plan(
            ctx,
            &name,
            Ask {
                client_id,
                preset,
                issuer,
                auth_url: None,
                token_url: None,
                device_url: None,
                resource: None,
                device: false,
                scopes,
                secret,
                client_auth: None,
                mode: Some(if broker { "broker" } else { "loopback" }.into()),
                redirect: None,
                ui,
                vault: None,
                to: store::active(ctx),
            },
        )?
    };
    if plan.device_url.is_some() {
        return Err(
            "this issuer offers only the device flow: sign in on the broker with vp connect oauth2"
                .into(),
        );
    }
    let state = crate::random_hex(16)?;
    let verifier = crate::random_hex(32)?;
    let dir = flows_dir(ctx);
    fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let _ = flow_state(ctx, &name);
    let path = dir.join(&name);
    let mut flows = page_flows();
    if flows.remove(&name).is_some() {
        let _ = fs::remove_file(&path);
    }
    let mut claim = match fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
    {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            return Err(format!(
                "vp connect oauth2 {name} is waiting for its sign-in on the broker; finish or stop it first"
            ));
        }
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    claim
        .write_all(format!("{state}\n{}\n", std::process::id()).as_bytes())
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let started = Started {
        url: link(&plan, &state, &verifier),
        redirect: plan.redirect.clone(),
        loopback: plan.mode == "loopback",
        code: String::new(),
    };
    flows.insert(
        name.clone(),
        PageFlow {
            plan,
            state,
            verifier,
            started: now(),
        },
    );
    eprintln!("vp serve: owner page started the sign-in for {name}");
    Ok(started)
}

fn chatgpt_store(
    ctx: &Ctx,
    name: &str,
    reconnecting: bool,
    preset: &str,
) -> Res<Option<&'static dyn Store>> {
    if !reconnecting {
        return Ok((preset == chatgpt::PROVIDER).then(|| store::active(ctx)));
    }
    let Some(c) = conns(ctx)?
        .into_iter()
        .find(|c| c.name == name && c.provider == chatgpt::PROVIDER)
    else {
        return Ok(None);
    };
    Ok(Some(c.item().map_or(store::active(ctx), |(s, _)| s)))
}

fn replan(ctx: &Ctx, name: &str) -> Res<Plan> {
    let c = conns(ctx)?
        .into_iter()
        .find(|c| c.name == name)
        .ok_or(format!("unknown connection {name}"))?;
    if c.provider == "github" {
        return Err(format!(
            "GitHub signs in with a code on the broker: run vp connect oauth2 {name} --preset github"
        ));
    }
    let app = app_of(ctx, name)?.filter(|a| a.len() == 5).ok_or(format!(
        "vp has no sign-in settings saved for {name}, which was connected before it kept them: connect it again with + Connect, or run vp connect oauth2 {name} on the broker"
    ))?;
    let (to, secret) = match c.item() {
        Some((st, item)) => (st, client_secret(&c, st, item)?),
        None => {
            return Err(format!(
                "{name}'s tokens are on the broker's disk, from before 1Password; vp serve moves them into a store first"
            ));
        }
    };
    let redirect = app[3].clone();
    Ok(Plan {
        name: name.to_string(),
        preset: c
            .provider
            .strip_prefix("oauth2:")
            .and_then(|p| PRESETS.iter().find(|x| x.name == p)),
        auth_url: app[1].clone(),
        token_url: c.base,
        device_url: None,
        client_id: c.client_id,
        auth: c.auth,
        secret,
        scopes: app[2].split_whitespace().map(String::from).collect(),
        resource: Some(c.resource).filter(|r| !r.is_empty()),
        mode: if redirect.ends_with(&format!("/oauth/{name}/callback")) {
            "broker"
        } else {
            "loopback"
        }
        .into(),
        redirect,
        vault: Some(app[4].clone()).filter(|v| !v.is_empty()),
        to,
    })
}

const APPS: &str = "oauth-apps.tsv";

fn app_of(ctx: &Ctx, name: &str) -> Res<Option<Vec<String>>> {
    Ok(ctx
        .read_rows(APPS)?
        .into_iter()
        .find(|r| r.first().is_some_and(|n| n == name)))
}

fn save_app(ctx: &Ctx, name: &str, app: Option<[String; 4]>) -> Res<()> {
    let mut rows: Vec<Vec<String>> = ctx
        .read_rows(APPS)?
        .into_iter()
        .filter(|r| r.first().is_none_or(|n| n != name))
        .collect();
    rows.extend(app.map(|a| std::iter::once(name.to_string()).chain(a).collect()));
    let path = ctx.state.join(APPS);
    if rows.is_empty() {
        return fs::remove_file(&path).or_else(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                Ok(())
            } else {
                Err(format!("{}: {e}", path.display()))
            }
        });
    }
    write_private(
        &path,
        &rows.iter().map(|r| r.join("\t") + "\n").collect::<String>(),
    )
}

pub fn page_json() -> String {
    let presets: Vec<String> = PRESETS
        .iter()
        .map(|p| {
            format!(
                "{{\"name\":{},\"site\":{},\"broker\":{},\"redirect\":{},\"shared\":{},\"scopes\":{}}}",
                json_str(p.name),
                json_str(host_of(p.auth_url)),
                p.broker,
                json_str(p.redirect),
                shared_client_id(p.name).is_some(),
                json_str(&default_scopes(p).join(" "))
            )
        })
        .collect();
    format!(
        "{{\"ui\":{},\"loopback\":{},\"chatgpt\":{},\"presets\":[{}]}}",
        json_str(&ui_url().unwrap_or_default()),
        json_str(LOOPBACK_REDIRECT),
        json_str(chatgpt::terms()),
        presets.join(",")
    )
}

fn discover(issuer: &str) -> Res<HashMap<String, String>> {
    let mut tried = vec![];
    for well_known in ["oauth-authorization-server", "openid-configuration"] {
        let (base, path) = match issuer.split_once("://").and_then(|(s, r)| {
            r.find('/')
                .map(|i| (format!("{s}://{}", &r[..i]), r[i..].to_string()))
        }) {
            Some((b, p)) => (b, p),
            None => (issuer.to_string(), String::new()),
        };
        let url = format!("{base}/.well-known/{well_known}{path}");
        match get_json(&url) {
            Ok(m) if m.get("issuer").map(|i| i.trim_end_matches('/')) == Some(issuer) => {
                return Ok(m);
            }
            Ok(m) => tried.push(format!(
                "{url} names issuer {:?}, not {issuer}",
                m.get("issuer").map_or("", |s| s)
            )),
            Err(e) => tried.push(e),
        }
    }
    Err(format!("discovering {issuer}: {}", tried.join("; ")))
}

fn get_json(url: &str) -> Res<HashMap<String, String>> {
    let out = Command::new("curl")
        .args([
            "-sS",
            "--fail",
            "--max-time",
            "15",
            "-H",
            "Accept: application/json",
            url,
        ])
        .output()
        .map_err(|e| format!("running curl: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "GET {url}: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let m = parse_reply(text.trim());
    if m.is_empty() {
        Err(format!("GET {url}: not a JSON object"))
    } else {
        Ok(m)
    }
}

fn register(url: &str, redirect: &str) -> Res<(String, String)> {
    let body = format!(
        r#"{{"client_name":"vp","redirect_uris":[{}],"grant_types":["authorization_code","refresh_token"],"response_types":["code"],"token_endpoint_auth_method":"none"}}"#,
        json_str(redirect)
    );
    let mut child = Command::new("curl")
        .args([
            "-sS",
            "--max-time",
            "30",
            "-X",
            "POST",
            "-H",
            "Content-Type: application/json",
            "-H",
            "Accept: application/json",
            "--data-binary",
            "@-",
            "-w",
            "\n%{http_code}",
            url,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("running curl: {e}"))?;
    child
        .stdin
        .take()
        .expect("piped")
        .write_all(body.as_bytes())
        .map_err(|e| format!("curl: {e}"))?;
    let out = child.wait_with_output().map_err(|e| format!("curl: {e}"))?;
    let text = String::from_utf8_lossy(&out.stdout);
    let (reply, code) = text.rsplit_once('\n').unwrap_or(("", &text));
    let r = parse_reply(reply.trim());
    if let Some(e) = provider_error(&r) {
        return Err(format!("{} refused the registration: {e}", host_of(url)));
    }
    if code != "201" && code != "200" {
        return Err(format!("POST {url}: HTTP {code}"));
    }
    let id = r
        .get("client_id")
        .filter(|i| !i.is_empty() && !i.contains(char::is_control))
        .ok_or(format!("{} registered no client_id", host_of(url)))?;
    let secret = r.get("client_secret").cloned().unwrap_or_default();
    if secret.contains(char::is_control) {
        return Err(format!(
            "{} returned a malformed client secret",
            host_of(url)
        ));
    }
    eprintln!("Registered client {id} at {}", host_of(url));
    Ok((id.clone(), secret))
}

fn device_sign_in(
    device_url: &str,
    token_url: &str,
    client_id: &str,
    auth: &str,
    secret: &str,
    body: &[(&str, String)],
) -> Res<HashMap<String, String>> {
    let form: Vec<(&str, &str)> = body.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let code = token_request(device_url, client_id, auth, secret, &form)?;
    if let Some(e) = provider_error(&code) {
        return Err(format!(
            "{} refused the device code request: {e}",
            host_of(device_url)
        ));
    }
    let field = |k: &str| {
        code.get(k)
            .cloned()
            .ok_or(format!("{} answered with no {k}", host_of(device_url)))
    };
    let device_code = field("device_code")?;
    let user_code = field("user_code")?;
    let uri = code
        .get("verification_uri")
        .or_else(|| code.get("verification_url"))
        .cloned()
        .ok_or(format!(
            "{} answered with no verification_uri",
            host_of(device_url)
        ))?;
    let mut interval: u64 = code
        .get("interval")
        .and_then(|i| i.parse().ok())
        .unwrap_or(5);
    let deadline = now()
        + code
            .get("expires_in")
            .and_then(|e| e.parse::<u64>().ok())
            .unwrap_or(900);
    eprintln!(
        "Open {uri} and enter the code {user_code}  (valid until {})",
        fmt_utc(deadline)
    );
    loop {
        if now() >= deadline {
            return Err(
                "the code expired before it was entered; run vp connect oauth2 again".into(),
            );
        }
        thread::sleep(Duration::from_secs(interval));
        let mut poll = vec![
            ("grant_type", DEVICE_GRANT),
            ("device_code", device_code.as_str()),
        ];
        poll.extend(form.iter().filter(|(k, _)| *k == "resource").copied());
        let r = token_request(token_url, client_id, auth, secret, &poll)?;
        match r.get("error").map(String::as_str) {
            None => return Ok(r),
            Some("authorization_pending") => {}
            Some("slow_down") => interval += 5,
            Some(_) => {
                return Err(format!(
                    "{}: {}",
                    host_of(token_url),
                    provider_error(&r).unwrap_or_default()
                ));
            }
        }
    }
}

pub fn any(ctx: &Ctx) -> bool {
    conns(ctx).is_ok_and(|all| !all.is_empty())
}

pub fn refresh_due(ctx: &Ctx, failed: &mut HashMap<String, u64>) -> Res<bool> {
    let now = now();
    let todo = |c: &Conn, failed: &HashMap<String, u64>| {
        (c.due(now) || c.item().is_none() || pending_path(ctx, &c.name).exists())
            && !failed
                .get(&c.name)
                .is_some_and(|t| now < t + FAILED_RETRY_AFTER_SECS)
    };
    if !conns(ctx)?.iter().any(|c| todo(c, failed)) {
        return Ok(false);
    }
    let _lock = ctx.lock()?;
    let mut all = conns(ctx)?;
    let mut changed = false;
    for i in 0..all.len() {
        let c = &mut all[i];
        if !todo(c, failed) {
            continue;
        }
        let due = c.due(now);
        match if due {
            renew(ctx, c).map(|()| true)
        } else {
            settle(ctx, c)
        } {
            Ok(moved) => {
                failed.remove(&c.name);
                errors().remove(&c.name);
                changed |= moved;
                if due {
                    eprintln!(
                        "vp serve: refreshed {}; valid until {}",
                        c.name,
                        fmt_utc(c.access_expires)
                    );
                }
            }
            Err(e) => {
                failed.insert(c.name.clone(), now);
                errors().insert(c.name.clone(), e.clone());
                eprintln!("vp serve: {}: {e}", c.name);
            }
        }
        save_conns(ctx, &all)?;
    }
    Ok(changed)
}

fn errors() -> std::sync::MutexGuard<'static, std::collections::BTreeMap<String, String>> {
    static ERRORS: std::sync::Mutex<std::collections::BTreeMap<String, String>> =
        std::sync::Mutex::new(std::collections::BTreeMap::new());
    ERRORS.lock().unwrap_or_else(|e| e.into_inner())
}

pub struct Health {
    pub name: String,
    pub login: String,
    pub expires: u64,
    pub error: String,
    pub code: String,
    pub dead: bool,
    pub since: u64,
    pub reconnect: bool,
}

pub fn health(ctx: &Ctx) -> Res<Vec<Health>> {
    let (now, errors, codes) = (now(), errors().clone(), codes().clone());
    let apps = ctx.read_rows(APPS).unwrap_or_default();
    Ok(conns(ctx)?
        .into_iter()
        .map(|c| {
            let error = if let Some(e) = errors.get(&c.name) {
                e.clone()
            } else if pending_path(ctx, &c.name).exists() {
                format!(
                    "renewed tokens wait on the broker's disk until {} takes them",
                    c.item().map_or("the store", |(s, _)| s.name())
                )
            } else if c.access_expires != 0 && c.access_expires <= now {
                format!("the access token expired at {}", fmt_utc(c.access_expires))
            } else {
                String::new()
            };
            let code = codes.get(&c.name).cloned().unwrap_or_default();
            let dead = DEAD_CODES.contains(&code.as_str());
            let reconnect = c.provider == chatgpt::PROVIDER
                || (c.provider != "github" && apps.iter().any(|a| a.len() == 5 && a[0] == c.name));
            Health {
                reconnect,
                name: c.name,
                login: c.login,
                expires: c.access_expires,
                error,
                code,
                dead,
                since: c.since,
            }
        })
        .collect())
}

fn github_login(base: &str, access: &str) -> Res<String> {
    let api = std::env::var("VP_GITHUB_API_URL").unwrap_or_else(|_| {
        if base == "https://github.com" {
            "https://api.github.com".into()
        } else {
            format!("{base}/api/v3")
        }
    });
    let mut child = Command::new("curl")
        .args([
            "-sS",
            "--fail",
            "--max-time",
            "15",
            "-H",
            "@-",
            "-H",
            "Accept: application/vnd.github+json",
            &format!("{api}/user"),
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("running curl: {e}"))?;
    child
        .stdin
        .take()
        .expect("piped")
        .write_all(format!("Authorization: Bearer {access}\n").as_bytes())
        .map_err(|e| format!("curl: {e}"))?;
    let out = child.wait_with_output().map_err(|e| format!("curl: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "GET {api}/user: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    let j = crate::tailscale::parse(&String::from_utf8_lossy(&out.stdout))?;
    j.get("login")
        .and_then(|v| v.str())
        .filter(|l| !l.is_empty() && !l.contains(['\t', '\n', '\r']))
        .map(String::from)
        .ok_or(format!("GET {api}/user: no login"))
}

fn settle(ctx: &Ctx, c: &mut Conn) -> Res<bool> {
    let Some((st, item)) = c.item().map(|(s, i)| (s, i.to_string())) else {
        let to = store::active(ctx);
        if to.configured().is_none() {
            return Err(format!(
                "its tokens are on the broker's disk, from before 1Password. vp keeps OAuth tokens in {}, which is not connected on this broker",
                to.name()
            ));
        }
        let path = vault_path(ctx, &c.name);
        let access = fs::read_to_string(&path).map_err(|e| format!("{}: {e}", path.display()))?;
        let item = to.create_owned(None, &c.name, &fields(access.trim(), &c.store, ""))?;
        c.store = handle(to, &item);
        point_secret(ctx, c)?;
        let _ = fs::remove_file(&path);
        eprintln!(
            "vp: moved connection {}'s tokens into {}",
            c.name,
            to.describe_owned(&item)
        );
        return Ok(true);
    };
    let path = pending_path(ctx, &c.name);
    let Ok(text) = fs::read_to_string(&path) else {
        return Ok(false);
    };
    let Ok([access, refresh, previous]) =
        <[&str; 3]>::try_from(text.trim_end_matches('\n').split('\t').collect::<Vec<_>>())
    else {
        return Err(format!(
            "{}: malformed; delete it and sign in again with `vp connect oauth2 {} --preset github`",
            path.display(),
            c.name
        ));
    };
    if read_owned(st, &item, "refresh_token")? != previous {
        clear_pending(ctx, &c.name);
        eprintln!(
            "vp: {}: dropped a pending renewal: {} holds a newer refresh token",
            c.name,
            st.name()
        );
        return Ok(false);
    }
    let secret = client_secret(c, st, &item)?;
    st.update_owned(
        &item,
        &c.name,
        &fields(access, refresh, &secret),
        Some(previous),
    )
    .map_err(|e| {
        format!(
            "the renewed tokens are still waiting in {} for {}: {e}",
            path.display(),
            st.name()
        )
    })?;
    clear_pending(ctx, &c.name);
    eprintln!("vp: {}: saved the pending renewal to {}", c.name, st.name());
    Ok(true)
}

fn renew(ctx: &Ctx, c: &mut Conn) -> Res<()> {
    settle(ctx, c)?;
    if c.access_expires == 0 {
        return Err(format!(
            "{} has no refresh token (its token doesn't expire)",
            c.name
        ));
    }
    let (st, item) = c.item().map(|(s, i)| (s, i.to_string())).expect("settled");
    let previous = read_owned(st, &item, "refresh_token")?;
    let secret = client_secret(c, st, &item)?;
    let r = if c.provider == chatgpt::PROVIDER {
        chatgpt::refresh(c, &previous)?
    } else if c.provider == "github" {
        post(
            &format!("{}/login/oauth/access_token", c.base),
            &[
                ("client_id", &c.client_id),
                ("grant_type", "refresh_token"),
                ("refresh_token", &previous),
            ],
        )?
    } else {
        let mut form = vec![
            ("grant_type", "refresh_token"),
            ("refresh_token", previous.as_str()),
        ];
        if !c.resource.is_empty() {
            form.push(("resource", c.resource.as_str()));
        }
        token_request(&c.base, &c.client_id, &c.auth, &secret, &form)?
    };
    if let Some(e) = provider_error(&r) {
        let code = r.get("error").cloned().unwrap_or_default();
        codes().insert(c.name.clone(), code.clone());
        let hint = match code.as_str() {
            "bad_refresh_token" if c.provider == "github" => {
                format!(
                    "; reconnect with `vp connect oauth2 {} --preset github`",
                    c.name
                )
            }
            "invalid_client" | "unauthorized_client" => format!(
                "; the provider refused the app's client ID or secret, not the sign-in: fix the app, or sign in again with the right one using `vp connect oauth2 {}`",
                c.name
            ),
            code if DEAD_CODES.contains(&code) => format!(
                "; it no longer accepts the refresh token, issued {} ago: sign in again with `vp connect oauth2 {}`{}",
                age(now().saturating_sub(c.since)),
                c.name,
                if c.provider == "oauth2:google" {
                    ". A Google app in Testing mode gets refresh tokens that die after 7 days: publish it, or use Personal mode"
                } else if c.provider == chatgpt::PROVIDER {
                    " --preset chatgpt, or Reconnect on the owner page"
                } else {
                    ""
                }
            ),
            _ => String::new(),
        };
        return Err(format!("{}: {e}{hint}", c.label()));
    }
    codes().remove(&c.name);
    let (access, refresh) = store_tokens(c, &r, &previous)?;
    let path = pending_path(ctx, &c.name);
    let saved = write_private(&path, &format!("{access}\t{refresh}\t{previous}\n"));
    let mut last = String::new();
    for wait in STORE_WRITE_RETRY_WAITS_SECS {
        thread::sleep(Duration::from_secs(wait));
        match st.update_owned(
            &item,
            &c.name,
            &fields(&access, &refresh, &secret),
            Some(&previous),
        ) {
            Ok(()) => {
                clear_pending(ctx, &c.name);
                return Ok(());
            }
            Err(e) => last = e,
        }
    }
    saved?;
    Err(format!(
        "{} refused the renewed tokens ({last}); they wait in {} until it takes them (vp serve retries every minute)",
        st.name(),
        path.display()
    ))
}

fn store_tokens(
    c: &mut Conn,
    r: &HashMap<String, String>,
    previous: &str,
) -> Res<(String, String)> {
    let access = r
        .get("access_token")
        .cloned()
        .filter(|t| !t.is_empty())
        .ok_or(format!("{} answered with no access_token", c.label()))?;
    let issued = r.get("refresh_token").cloned().filter(|t| !t.is_empty());
    let refresh = issued.clone().unwrap_or_else(|| previous.to_string());
    if [&access, &refresh]
        .iter()
        .any(|t| t.contains(char::is_control))
    {
        return Err(format!("{} returned a malformed token", c.label()));
    }
    let secs = |k: &str| r.get(k).and_then(|v| v.parse::<u64>().ok()).unwrap_or(0);
    let now = now();
    if secs("expires_in") > 0 {
        c.access_lifetime = secs("expires_in");
    }
    c.access_expires = if c.access_lifetime == 0 || refresh.is_empty() {
        0
    } else {
        now + c.access_lifetime
    };
    if issued.is_some() || previous.is_empty() {
        c.refresh_expires = match secs("refresh_token_expires_in") {
            0 => 0,
            s => now + s,
        };
        c.since = now;
    }
    Ok((access, refresh))
}

fn fields<'a>(access: &'a str, refresh: &'a str, secret: &'a str) -> Vec<(&'static str, &'a str)> {
    let mut f = vec![("credential", access)];
    if !refresh.is_empty() {
        f.push(("refresh_token", refresh));
    }
    if !secret.is_empty() {
        f.push(("client_secret", secret));
    }
    f
}

fn client_secret(c: &Conn, st: &dyn Store, item: &str) -> Res<String> {
    if c.auth.is_empty() {
        Ok(String::new())
    } else {
        read_owned(st, item, "client_secret")
    }
}

fn handle(st: &dyn Store, item: &str) -> String {
    if item.starts_with("op://") {
        item.to_string()
    } else {
        store::source(st, item)
    }
}

fn read_owned(st: &dyn Store, item: &str, field: &str) -> Res<String> {
    let value = st.read(&st.owned_ref(item, field))?;
    if value.is_empty() {
        return Err(format!("{} has no {field}", st.describe_owned(item)));
    }
    Ok(value)
}

fn point_secret(ctx: &Ctx, c: &Conn) -> Res<()> {
    let (st, item) = c.item().ok_or("the connection is in no store")?;
    let mut secrets = ctx.secrets()?;
    secrets.retain(|s| s.name != c.name);
    secrets.push(Secret {
        name: c.name.clone(),
        source: store::source(st, &st.owned_ref(item, "credential")),
    });
    ctx.save_secrets(&secrets)
}

fn names_item(item: &str, reference: &str) -> bool {
    let (item, r) = (item.to_ascii_lowercase(), reference.to_ascii_lowercase());
    if r.contains("vp-oauth") {
        return true;
    }
    if let (Some(i), Some(rr)) = (item.strip_prefix("op://"), r.strip_prefix("op://")) {
        return i
            .split('/')
            .nth(1)
            .is_some_and(|id| rr.split('/').nth(1) == Some(id));
    }
    r.strip_prefix(item.as_str())
        .is_some_and(|rest| rest.is_empty() || rest.starts_with(['/', '#']))
}

pub fn refuse_owned_field(ctx: &Ctx, name: &str, source: &str) -> Res<()> {
    let Some((st, reference)) = store::of_source(source) else {
        return Ok(());
    };
    let all = conns(ctx)?;
    let own = all.iter().find(|c| c.name == name).and_then(|c| {
        c.item()
            .map(|(s, i)| store::source(s, &s.owned_ref(i, "credential")))
    });
    if own.is_some_and(|o| o.eq_ignore_ascii_case(source)) {
        return Ok(());
    }
    let owner = all.iter().find(|c| {
        c.item()
            .is_some_and(|(s, i)| s.scheme() == st.scheme() && names_item(i, reference))
    });
    if owner.is_none() && !reference.to_ascii_lowercase().contains("vp-oauth") {
        return Ok(());
    }
    Err(match owner {
        Some(c) => format!(
            "{source} is inside OAuth connection {}'s store item, which holds its refresh token and client secret: only the secret {} can use it, by its credential",
            c.name, c.name
        ),
        None => format!(
            "{source} names a vp-oauth item, which vp keeps for an OAuth connection's tokens: secrets can't point at it"
        ),
    })
}

pub fn refuse_connection(ctx: &Ctx, name: &str) -> Res<()> {
    if conns(ctx)?.iter().any(|c| c.name == name) {
        return Err(format!(
            "{name} is OAuth connection {name}'s credential, which vp renews: remove the connection with `vp connect rm {name}`"
        ));
    }
    Ok(())
}

pub fn resource_host(ctx: &Ctx, secret: &str) -> Res<Option<String>> {
    Ok(conns(ctx)?
        .into_iter()
        .find(|c| c.name == secret && !c.resource.is_empty())
        .map(|c| host_of(&c.resource).to_ascii_lowercase()))
}

pub fn handles(ctx: &Ctx) -> Res<Vec<String>> {
    Ok(conns(ctx)?.into_iter().map(|c| c.store).collect())
}

pub fn owned_secrets(ctx: &Ctx) -> Res<Vec<String>> {
    Ok(conns(ctx)?.into_iter().map(|c| c.name).collect())
}

fn no_secret_in(to: &dyn Store) -> Res<()> {
    if to.scheme() == "bws" {
        return Err("Bitwarden takes values only as command-line arguments, so vp won't keep a client secret there, where every renewal would show it in the process list: use a public client, or another store".into());
    }
    Ok(())
}

pub fn pending_moves(ctx: &Ctx, to: &dyn Store) -> Res<Vec<String>> {
    let mut out = vec![];
    for c in conns(ctx)? {
        if !c.auth.is_empty()
            && c.item()
                .is_some_and(|(s, i)| !store::owned_settled(s, i, to))
        {
            no_secret_in(to)
                .map_err(|e| format!("connection {} has a client secret: {e}", c.name))?;
        }
        match c.item() {
            Some((s, i)) if store::owned_settled(s, i, to) => {}
            Some((s, _)) if pending_path(ctx, &c.name).exists() => {
                return Err(format!(
                    "connection {}: renewed tokens still wait on the broker's disk for {}; try again once vp serve saved them",
                    c.name,
                    s.name()
                ));
            }
            Some(_) => out.push(c.name),
            None => {
                return Err(format!(
                    "connection {}: its tokens are from before 1Password; let vp serve move them into a store first",
                    c.name
                ));
            }
        }
    }
    Ok(out)
}

pub fn move_to(ctx: &Ctx, to: &dyn Store) -> Res<()> {
    pending_moves(ctx, to)?;
    let mut all = conns(ctx)?;
    let mut created = vec![];
    if let Err(e) = copy_all(ctx, to, &mut all, &mut created) {
        for item in created {
            if let Err(d) = to.delete_owned(&item) {
                eprintln!(
                    "vp: deleting the unused copy {} failed, delete it by hand: {d}",
                    to.describe_owned(&item)
                );
            }
        }
        return Err(e);
    }
    for c in all
        .iter()
        .filter(|c| c.item().is_some_and(|(s, _)| s.scheme() == to.scheme()))
    {
        point_secret(ctx, c)?;
    }
    Ok(())
}

fn copy_all(ctx: &Ctx, to: &dyn Store, all: &mut [Conn], created: &mut Vec<String>) -> Res<()> {
    let mut old = vec![];
    for c in all.iter_mut() {
        let Some((from, item)) = c.item().map(|(s, i)| (s, i.to_string())) else {
            continue;
        };
        if store::owned_settled(from, &item, to) {
            continue;
        }
        let access = read_owned(from, &item, "credential")?;
        let refresh = if c.access_expires == 0 {
            String::new()
        } else {
            read_owned(from, &item, "refresh_token")?
        };
        let secret = client_secret(c, from, &item)?;
        let new = to
            .create_owned(None, &c.name, &fields(&access, &refresh, &secret))
            .map_err(|e| {
                format!(
                    "connection {}: {} refused its tokens, nothing was switched: {e}",
                    c.name,
                    to.name()
                )
            })?;
        created.push(new.clone());
        old.push(std::mem::replace(&mut c.store, handle(to, &new)));
    }
    let mut journal = old_items(ctx)?;
    journal.extend(old);
    save_old_items(ctx, &journal)?;
    save_conns(ctx, all)
}

fn old_items(ctx: &Ctx) -> Res<Vec<String>> {
    let path = ctx.state.join(OLD_ITEMS);
    match fs::read_to_string(&path) {
        Ok(t) => Ok(t
            .lines()
            .filter(|l| !l.is_empty())
            .map(String::from)
            .collect()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(vec![]),
        Err(e) => Err(format!("{}: {e}", path.display())),
    }
}

fn save_old_items(ctx: &Ctx, rows: &[String]) -> Res<()> {
    let path = ctx.state.join(OLD_ITEMS);
    if rows.is_empty() {
        return fs::remove_file(&path).or_else(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                Ok(())
            } else {
                Err(format!("{}: {e}", path.display()))
            }
        });
    }
    write_private(
        &path,
        &rows.iter().map(|r| format!("{r}\n")).collect::<String>(),
    )
}

pub fn collect_old(ctx: &Ctx) -> Res<()> {
    let live: Vec<String> = conns(ctx)?.into_iter().map(|c| c.store).collect();
    let mut rows = old_items(ctx)?;
    let mut kept = vec![];
    while !rows.is_empty() {
        let row = rows.remove(0);
        let done = match owned_item(&row) {
            _ if live.contains(&row) => true,
            None => true,
            Some((st, item)) => match st.delete_owned(item) {
                Ok(()) => true,
                Err(_)
                    if st.read(&st.owned_ref(item, "credential")).is_err()
                        && st.check().is_ok() =>
                {
                    true
                }
                Err(e) => {
                    eprintln!(
                        "vp: deleting the old {} failed, delete it by hand (the next `vp store switch` tries again): {e}",
                        st.describe_owned(item)
                    );
                    false
                }
            },
        };
        if !done {
            kept.push(row);
        }
        save_old_items(ctx, &[kept.clone(), rows.clone()].concat())?;
    }
    Ok(())
}

pub fn restore_notes(ctx: &Ctx, taken: u64) -> Res<Vec<String>> {
    Ok(conns(ctx)?
        .iter()
        .map(|c| match c.item() {
            Some((st, item)) => {
                let pending = if pending_path(ctx, &c.name).exists() {
                    format!(" A renewal that {0} had refused is restored too: vp serve writes it there if {0} still holds the refresh token it replaced, and drops it otherwise.", st.name())
                } else {
                    String::new()
                };
                format!(
                    "connection {}: its tokens are in {}, which vp serve renews from, so this backup's age doesn't matter.{pending}",
                    c.name,
                    st.describe_owned(item)
                )
            }
            None => format!(
                "connection {}: its refresh token is from before 1Password and dead if the old broker renewed it after {}; vp serve moves it into 1Password. If renewal fails, sign in again with `vp connect oauth2 {} --preset github`.",
                c.name,
                fmt_utc(taken),
                c.name
            ),
        })
        .collect())
}

fn vault_path(ctx: &Ctx, name: &str) -> PathBuf {
    ctx.state.join("vault").join(name)
}

fn pending_path(ctx: &Ctx, name: &str) -> PathBuf {
    ctx.state.join("oauth-pending").join(name)
}

fn clear_pending(ctx: &Ctx, name: &str) {
    let path = pending_path(ctx, name);
    let _ = fs::remove_file(&path);
    let _ = path.parent().map(fs::remove_dir);
}

fn conns(ctx: &Ctx) -> Res<Vec<Conn>> {
    ctx.read_rows("oauth.tsv")?
        .into_iter()
        .map(|r| match r.as_slice() {
            [
                name,
                provider,
                base,
                client_id,
                store,
                ae,
                al,
                re,
                rest @ ..,
            ] if rest.len() <= 4 => {
                let n = |s: &String| {
                    s.parse::<u64>()
                        .map_err(|_| "oauth.tsv: bad number".to_string())
                };
                Ok(Conn {
                    name: name.clone(),
                    provider: provider.clone(),
                    base: base.clone(),
                    client_id: client_id.clone(),
                    store: store.clone(),
                    access_expires: n(ae)?,
                    access_lifetime: n(al)?,
                    refresh_expires: n(re)?,
                    login: rest.first().cloned().unwrap_or_default(),
                    auth: rest.get(1).cloned().unwrap_or_default(),
                    since: rest.get(2).map_or(Ok(0), n)?,
                    resource: rest.get(3).cloned().unwrap_or_default(),
                })
            }
            _ => Err("oauth.tsv: malformed row".into()),
        })
        .collect()
}

fn save_conns(ctx: &Ctx, all: &[Conn]) -> Res<()> {
    let body: String = all
        .iter()
        .map(|c| {
            format!(
                "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\n",
                c.name,
                c.provider,
                c.base,
                c.client_id,
                c.store,
                c.access_expires,
                c.access_lifetime,
                c.refresh_expires,
                c.login,
                c.auth,
                c.since,
                c.resource
            )
        })
        .collect();
    write_private(&ctx.state.join("oauth.tsv"), &body)
}

fn post(url: &str, form: &[(&str, &str)]) -> Res<HashMap<String, String>> {
    post_with(url, form, None, false)
}

fn token_request(
    url: &str,
    client_id: &str,
    auth: &str,
    secret: &str,
    form: &[(&str, &str)],
) -> Res<HashMap<String, String>> {
    let mut body = form.to_vec();
    let mut basic = None;
    match auth {
        "basic" => basic = Some(format!("{}:{}", enc(client_id), enc(secret))),
        "post" => body.extend([("client_id", client_id), ("client_secret", secret)]),
        _ => body.push(("client_id", client_id)),
    }
    post_with(url, &body, basic.as_deref(), true)
}

fn post_with(
    url: &str,
    form: &[(&str, &str)],
    basic: Option<&str>,
    json: bool,
) -> Res<HashMap<String, String>> {
    let body = form
        .iter()
        .filter(|(_, v)| !v.is_empty())
        .map(|(k, v)| format!("{k}={}", enc(v)))
        .collect::<Vec<_>>()
        .join("&");
    let mut config = format!("data-binary = \"{body}\"\n");
    if let Some(b) = basic {
        config += &format!(
            "header = \"Authorization: Basic {}\"\n",
            vp_machine::up::base64(b.as_bytes())
        );
    }
    if json {
        config += "header = \"Accept: application/json\"\n";
    }
    let (reply, code) = curl_post(url, &config)?;
    let r = parse_reply(reply.trim());
    if code != "200" && !r.contains_key("error") {
        let temporary = code == "429" || code.starts_with('5');
        return Err(format!(
            "POST {url}: HTTP {code}{}",
            if temporary {
                " (temporary: vp serve tries again in a minute)"
            } else {
                ""
            }
        ));
    }
    Ok(r)
}

fn curl_post(url: &str, config: &str) -> Res<(String, String)> {
    let mut child = Command::new("curl")
        .args([
            "-sS",
            "--max-time",
            "30",
            "-X",
            "POST",
            "-K",
            "-",
            "-w",
            "\n%{http_code}",
            url,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("running curl: {e}"))?;
    child
        .stdin
        .take()
        .expect("piped")
        .write_all(config.as_bytes())
        .map_err(|e| format!("curl: {e}"))?;
    let out = child.wait_with_output().map_err(|e| format!("curl: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "POST {url}: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let (reply, code) = text.rsplit_once('\n').unwrap_or(("", &text));
    Ok((reply.to_string(), code.to_string()))
}

fn parse_reply(text: &str) -> HashMap<String, String> {
    use vp_machine::json::Json;
    if !text.starts_with('{') {
        return text
            .split('&')
            .filter_map(|kv| kv.split_once('='))
            .map(|(k, v)| (dec(k), dec(v)))
            .collect();
    }
    let scalar = |v: &Json| match v {
        Json::Str(s) => Some(s.clone()),
        Json::Num(n) if *n >= 0.0 && n.fract() == 0.0 => Some(format!("{}", *n as u64)),
        Json::Num(n) => Some(n.to_string()),
        _ => None,
    };
    let flat = |j: &Json| -> HashMap<String, String> {
        match j {
            Json::Obj(kv) => kv
                .iter()
                .filter_map(|(k, v)| Some((k.clone(), scalar(v)?)))
                .collect(),
            _ => HashMap::new(),
        }
    };
    let Some(j) = Json::parse(text) else {
        return HashMap::new();
    };
    let mut r = flat(&j);
    if !r.contains_key("access_token")
        && let Some(user) = j.get("authed_user")
    {
        for (k, v) in flat(user) {
            if matches!(
                k.as_str(),
                "access_token" | "refresh_token" | "expires_in" | "refresh_token_expires_in"
            ) {
                r.insert(k, v);
            }
        }
    }
    r
}

fn provider_error(r: &HashMap<String, String>) -> Option<String> {
    let e = r.get("error")?;
    let text = match r.get("error_description").filter(|d| !d.is_empty()) {
        Some(d) => format!("{e}: {d}"),
        None => e.clone(),
    };
    Some(
        text.chars()
            .map(|c| if c.is_control() { ' ' } else { c })
            .take(300)
            .collect(),
    )
}

const DEAD_CODES: [&str; 7] = [
    "invalid_grant",
    "bad_refresh_token",
    "invalid_refresh_token",
    "refresh_token_already_used",
    chatgpt::DEAD[0],
    chatgpt::DEAD[1],
    chatgpt::DEAD[2],
];

fn codes() -> std::sync::MutexGuard<'static, std::collections::BTreeMap<String, String>> {
    static CODES: std::sync::Mutex<std::collections::BTreeMap<String, String>> =
        std::sync::Mutex::new(std::collections::BTreeMap::new());
    CODES.lock().unwrap_or_else(|e| e.into_inner())
}

fn age(secs: u64) -> String {
    let (n, unit) = match secs {
        s if s < 120 => (s, "second"),
        s if s < 7200 => (s / 60, "minute"),
        s if s < 172_800 => (s / 3600, "hour"),
        s => (s / 86400, "day"),
    };
    format!("{n} {unit}{}", if n == 1 { "" } else { "s" })
}

fn enc(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

fn dec(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            b'+' => out.push(b' '),
            b'%' if i + 2 < b.len() => match std::str::from_utf8(&b[i + 1..i + 3])
                .ok()
                .and_then(|h| u8::from_str_radix(h, 16).ok())
            {
                Some(v) => {
                    out.push(v);
                    i += 2;
                }
                None => out.push(b'%'),
            },
            c => out.push(c),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn create_app(ctx: &Ctx, rest: &[&str]) -> Res<()> {
    let (mut public, mut listen, mut org, mut name) = (
        None,
        "127.0.0.1:8787".to_string(),
        None,
        "vp-broker".to_string(),
    );
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        let val = it.next().ok_or(format!("{flag} needs a value"))?;
        match *flag {
            "--public-url" => public = Some(val.trim_end_matches('/').to_string()),
            "--listen" => listen = val.to_string(),
            "--org" => org = Some(clean("org", val)?),
            "--name" => name = clean("name", val)?,
            _ => return Err(format!("unknown flag {flag}")),
        }
    }
    let public = public
        .ok_or("--public-url is required: the address your browser reaches this broker at")?;
    let base = std::env::var("VP_GITHUB_URL").unwrap_or_else(|_| "https://github.com".into());
    let api =
        std::env::var("VP_GITHUB_API_URL").unwrap_or_else(|_| "https://api.github.com".into());
    let state = crate::random_hex(16)?;
    let manifest = format!(
        r#"{{"name":{},"url":{},"description":"Lets vp act on your behalf with short-lived, renewable tokens that stay on your own broker.","public":true,"redirect_url":{},"default_permissions":{{"contents":"write","pull_requests":"write","issues":"write","metadata":"read"}}}}"#,
        json_str(&name),
        json_str(&public),
        json_str(&format!("{public}/done"))
    );
    let action = match &org {
        Some(o) => format!("{base}/organizations/{o}/settings/apps/new?state={state}"),
        None => format!("{base}/settings/apps/new?state={state}"),
    };
    let listener = TcpListener::bind(&listen).map_err(|e| format!("listening on {listen}: {e}"))?;
    eprintln!(
        "Open {public}/?state={state} in a browser signed in to GitHub (waiting on {listen})."
    );

    for stream in listener.incoming() {
        let Ok(mut stream) = stream else { continue };
        let mut buf = Vec::new();
        let mut chunk = [0u8; 2048];
        while !buf.windows(4).any(|w| w == b"\r\n\r\n") && buf.len() < 16384 {
            match stream.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
            }
        }
        let req = String::from_utf8_lossy(&buf);
        let target = req.split_whitespace().nth(1).unwrap_or("/").to_string();
        let (path, query) = target.split_once('?').unwrap_or((&target, ""));
        let q: HashMap<String, String> = query
            .split('&')
            .filter_map(|kv| kv.split_once('='))
            .map(|(k, v)| (dec(k), dec(v)))
            .collect();
        let (status, body, done) = match path {
            "/" if q.get("state") == Some(&state) => {
                ("200 OK", page_form(&name, &action, &manifest), None)
            }
            "/done" if q.get("state") != Some(&state) => (
                "400 Bad Request",
                page("Wrong or missing state", "Start again from the first page."),
                None,
            ),
            "/done" => match q
                .get("code")
                .filter(|c| !c.is_empty() && c.chars().all(|c| c.is_ascii_alphanumeric()))
            {
                None => (
                    "400 Bad Request",
                    page("No code from GitHub", "Start again from the first page."),
                    None,
                ),
                Some(code) => match convert(&api, code) {
                    Ok((slug, client_id)) => {
                        let settings = match &org {
                            Some(o) => format!("{base}/organizations/{o}/settings/apps/{slug}"),
                            None => format!("{base}/settings/apps/{slug}"),
                        };
                        write_private(
                            &ctx.state.join("github-app.tsv"),
                            &format!("{slug}\t{client_id}\t{settings}\n"),
                        )?;
                        let msg = format!(
                            "Client ID {client_id} is saved on the broker. Last step, which GitHub manifests can't do: open <a href=\"{settings}\">the app's settings</a>, tick <b>Enable Device Flow</b> and save. Then run <code>vp connect oauth2 gh --preset github</code>.",
                            client_id = html(&client_id),
                            settings = html(&settings)
                        );
                        (
                            "200 OK",
                            page(&format!("Created {}", html(&slug)), &msg),
                            Some((slug, client_id, settings)),
                        )
                    }
                    Err(e) => (
                        "502 Bad Gateway",
                        page("GitHub refused the exchange", &html(&e)),
                        None,
                    ),
                },
            },
            _ => ("404 Not Found", page("Not found", ""), None),
        };
        let _ = write!(
            stream,
            "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        if let Some((slug, client_id, settings)) = done {
            println!("created GitHub App {slug}, client ID {client_id}");
            println!(
                "Now tick \"Enable Device Flow\" at {settings}, then: vp connect oauth2 gh --preset github"
            );
            return Ok(());
        }
    }
    Err("listener closed".into())
}

fn convert(api: &str, code: &str) -> Res<(String, String)> {
    let out = Command::new("curl")
        .args([
            "-sS",
            "--max-time",
            "30",
            "-X",
            "POST",
            "-H",
            "Accept: application/vnd.github+json",
            "-w",
            "\n%{http_code}",
        ])
        .arg(format!("{api}/app-manifests/{code}/conversions"))
        .output()
        .map_err(|e| format!("running curl: {e}"))?;
    let text = String::from_utf8_lossy(&out.stdout);
    let (body, http) = text.rsplit_once('\n').unwrap_or(("", &text));
    if http != "201" && http != "200" {
        return Err(format!("HTTP {http}"));
    }
    let j = crate::tailscale::parse(body)?;
    let field = |k: &str| {
        j.get(k)
            .and_then(|v| v.str())
            .map(String::from)
            .ok_or(format!("response has no {k}"))
    };
    Ok((field("slug")?, field("client_id")?))
}

fn page_form(name: &str, action: &str, manifest: &str) -> String {
    page(
        &format!("Create the {} GitHub App", html(name)),
        &format!(
            r#"<form id="f" method="post" action="{}"><input type="hidden" name="manifest" value="{}"><p>GitHub will show the app, prefilled. You can rename it there. Click <b>Create GitHub App</b>.</p><button type="submit">Continue to GitHub</button></form><script>document.getElementById("f").submit()</script>"#,
            html(action),
            html(manifest)
        ),
    )
}

pub(crate) fn page(title: &str, body: &str) -> String {
    format!(
        "<!doctype html><meta name=viewport content='width=device-width'><title>{title}</title><body style='font-family:system-ui;max-width:36em;margin:3em auto;padding:0 1em'><h1>{title}</h1><p>{body}</p>"
    )
}

pub(crate) fn html(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

pub(crate) use vp_machine::json::json_str;
