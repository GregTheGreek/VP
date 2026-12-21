use std::collections::{BTreeMap, HashMap};
use std::sync::{Mutex, MutexGuard};
use std::thread;
use std::time::Duration;

use vp_machine::json::{Json, json_str};

use super::{Conn, Started, conns, curl_post, fields, handle, host_of, install, parse_reply};
use crate::store::{self, Store};
use crate::{Ctx, Res, clean, fmt_utc, now};

pub(super) const PROVIDER: &str = "chatgpt";
const CLIENT_ID: &str = "app_EMoamEEZ73f0CkXaXp7hrann";
const RESOURCE: &str = "https://chatgpt.com";
const SIGN_IN_SECS: u64 = 900;
const UNKNOWN_LIFETIME_SECS: u64 = 86_400;
pub(super) const DEAD: [&str; 3] = [
    "refresh_token_expired",
    "refresh_token_reused",
    "refresh_token_invalidated",
];
const TERMS: &str = "This is the Codex CLI's sign-in: machines you grant it to use this ChatGPT plan, and OpenAI hasn't said whether its terms allow that outside Codex.";

fn issuer() -> String {
    std::env::var("VP_CHATGPT_ISSUER")
        .ok()
        .filter(|s| !s.is_empty())
        .map(|s| s.trim_end_matches('/').to_string())
        .unwrap_or_else(|| "https://auth.openai.com".into())
}

fn post_json(url: &str, body: &[(&str, &str)]) -> Res<(String, HashMap<String, String>)> {
    let json = format!(
        "{{{}}}",
        body.iter()
            .map(|(k, v)| format!("{}:{}", json_str(k), json_str(v)))
            .collect::<Vec<_>>()
            .join(",")
    );
    let config = format!(
        "data-binary = \"{}\"\nheader = \"Content-Type: application/json\"\nheader = \"Accept: application/json\"\n",
        json.replace('\\', "\\\\").replace('"', "\\\"")
    );
    let (reply, code) = curl_post(url, &config)?;
    let reply = reply.trim();
    let mut r = parse_reply(reply);
    if let Some(j) = Json::parse(reply)
        && let Some(e) = j.get("error")
    {
        for (k, to) in [("code", "error"), ("message", "error_description")] {
            if let Some(v) = e.get(k).and_then(Json::str) {
                r.insert(to.into(), v.to_string());
            }
        }
    }
    Ok((code, r))
}

fn http_error(url: &str, code: &str) -> String {
    let temporary = code == "429" || code.starts_with('5');
    format!(
        "POST {url}: HTTP {code}{}",
        if temporary {
            " (temporary: try again in a minute)"
        } else {
            ""
        }
    )
}

fn claims(jwt: &str) -> Option<Json> {
    let part: String = jwt
        .split('.')
        .nth(1)?
        .chars()
        .map(|c| match c {
            '-' => '+',
            '_' => '/',
            c => c,
        })
        .collect();
    Json::parse(&String::from_utf8(crate::base64_decode(&part)?).ok()?)
}

fn account_of(r: &HashMap<String, String>) -> Option<String> {
    claims(r.get("id_token")?)?
        .get("https://api.openai.com/auth")?
        .get("chatgpt_account_id")?
        .str()
        .filter(|a| {
            !a.is_empty()
                && a.len() <= 100
                && a.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        })
        .map(String::from)
}

fn with_lifetime(r: &mut HashMap<String, String>) {
    if r.get("expires_in")
        .and_then(|v| v.parse::<u64>().ok())
        .is_some_and(|v| v > 0)
    {
        return;
    }
    let exp = r
        .get("access_token")
        .and_then(|t| claims(t))
        .and_then(|c| match c.get("exp") {
            Some(Json::Num(n)) if *n > 0.0 => Some(*n as u64),
            _ => None,
        });
    let life = exp.map_or(UNKNOWN_LIFETIME_SECS, |e| e.saturating_sub(now()).max(1));
    r.insert("expires_in".into(), life.to_string());
}

struct Pending {
    issuer: String,
    device_auth_id: String,
    user_code: String,
    interval: u64,
    deadline: u64,
    url: String,
}

fn start() -> Res<Pending> {
    let issuer = issuer();
    let url = format!("{issuer}/api/accounts/deviceauth/usercode");
    let (code, r) = post_json(&url, &[("client_id", CLIENT_ID)])?;
    if code != "200" {
        return Err(match super::provider_error(&r) {
            Some(e) => format!("{} refused the sign-in code request: {e}", host_of(&issuer)),
            None => http_error(&url, &code),
        });
    }
    let field = |keys: &[&str]| {
        keys.iter()
            .find_map(|k| r.get(*k).filter(|v| !v.is_empty()))
            .cloned()
            .ok_or(format!("{} answered with no {}", host_of(&issuer), keys[0]))
    };
    Ok(Pending {
        device_auth_id: field(&["device_auth_id"])?,
        user_code: field(&["user_code", "usercode"])?,
        interval: r
            .get("interval")
            .and_then(|i| i.parse::<u64>().ok())
            .filter(|i| (1..=30).contains(i))
            .unwrap_or(5),
        deadline: now() + SIGN_IN_SECS,
        url: format!("{issuer}/codex/device"),
        issuer,
    })
}

fn wait(p: &Pending, current: impl Fn() -> bool) -> Res<HashMap<String, String>> {
    let url = format!("{}/api/accounts/deviceauth/token", p.issuer);
    let (code, r) = loop {
        if now() >= p.deadline {
            return Err(
                "nobody entered the code within 15 minutes; start the sign-in again".into(),
            );
        }
        thread::sleep(Duration::from_secs(p.interval));
        if !current() {
            return Err("a newer sign-in replaced this one".into());
        }
        let (code, r) = post_json(
            &url,
            &[
                ("device_auth_id", &p.device_auth_id),
                ("user_code", &p.user_code),
            ],
        )?;
        if code != "403" && code != "404" {
            break (code, r);
        }
    };
    if code != "200" {
        return Err(match super::provider_error(&r) {
            Some(e) => format!("ChatGPT refused the sign-in: {e}"),
            None => http_error(&url, &code),
        });
    }
    let field = |k: &str| {
        r.get(k)
            .filter(|v| !v.is_empty())
            .cloned()
            .ok_or(format!("{} answered with no {k}", host_of(&p.issuer)))
    };
    let (auth_code, verifier) = (field("authorization_code")?, field("code_verifier")?);
    let redirect = format!("{}/deviceauth/callback", p.issuer);
    let t = super::post_with(
        &format!("{}/oauth/token", p.issuer),
        &[
            ("grant_type", "authorization_code"),
            ("code", &auth_code),
            ("redirect_uri", &redirect),
            ("client_id", CLIENT_ID),
            ("code_verifier", &verifier),
        ],
        None,
        true,
    )?;
    if let Some(e) = super::provider_error(&t) {
        return Err(format!("ChatGPT refused the sign-in: {e}"));
    }
    Ok(t)
}

fn finish(
    ctx: &Ctx,
    name: &str,
    vault: Option<&str>,
    to: &'static dyn Store,
    mut r: HashMap<String, String>,
) -> Res<String> {
    let account = account_of(&r).ok_or("ChatGPT's answer named no ChatGPT account")?;
    with_lifetime(&mut r);
    let mut c = Conn {
        name: name.to_string(),
        provider: PROVIDER.into(),
        base: issuer(),
        client_id: CLIENT_ID.into(),
        store: String::new(),
        access_expires: 0,
        access_lifetime: 0,
        refresh_expires: 0,
        login: account.clone(),
        auth: String::new(),
        since: 0,
        resource: RESOURCE.into(),
    };
    let (access, refresh) = super::store_tokens(&mut c, &r, "")?;
    if refresh.is_empty() {
        return Err(
            "ChatGPT sent no refresh token, so vp couldn't renew this sign-in; nothing was saved"
                .into(),
        );
    }
    let item = to
        .create_owned(vault, name, &fields(&access, &refresh, ""))
        .map_err(|e| {
            format!(
                "saving the tokens to {} failed, nothing was saved; sign in again: {e}",
                to.name()
            )
        })?;
    c.store = handle(to, &item);
    install(ctx, c, None)?;
    Ok(format!(
        "connected {name} (ChatGPT account {account}); its tokens are in {}. Grant it with: vp grant {name} --machine <m> --provider chatgpt",
        to.describe_owned(&item)
    ))
}

fn check(ctx: &Ctx, name: &str, vault: Option<&str>, to: &dyn Store) -> Res<()> {
    if vault.is_none() && to.configured().is_none() {
        return Err(format!(
            "vp keeps OAuth tokens in {0}, which is not connected on this broker: connect it, or pick another store with --store",
            to.name()
        ));
    }
    if vault.is_some_and(|v| v.contains('/')) {
        return Err(format!("invalid vault {vault:?}: name it without '/'"));
    }
    if ctx.secrets()?.iter().any(|s| s.name == name)
        && !conns(ctx)?
            .iter()
            .any(|c| c.name == name && c.provider == PROVIDER)
    {
        return Err(format!(
            "a secret named {name} already exists; pick another name"
        ));
    }
    Ok(())
}

pub(super) fn connect(ctx: &Ctx, name: &str, rest: &[&str]) -> Res<()> {
    let (mut vault, mut to) = (None, store::active(ctx));
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        let val = it.next().ok_or(format!("{flag} needs a value"))?;
        match *flag {
            "--vault" => vault = Some(clean("vault", val)?),
            "--store" => to = store::by_scheme(val).ok_or(format!("unknown store {val}"))?,
            _ => {
                return Err(format!(
                    "unknown flag {flag}: the chatgpt preset takes --vault and --store"
                ));
            }
        }
    }
    check(ctx, name, vault.as_deref(), to)?;
    let p = start()?;
    eprintln!("{TERMS}");
    eprintln!(
        "Open {} and enter the code {}  (valid until {})",
        p.url,
        p.user_code,
        fmt_utc(p.deadline)
    );
    let r = wait(&p, || true)?;
    println!("{}", finish(ctx, name, vault.as_deref(), to, r)?);
    Ok(())
}

#[derive(Clone)]
enum Status {
    Waiting(u64),
    Connected,
    Failed(String),
}

fn flows() -> MutexGuard<'static, BTreeMap<String, Status>> {
    static FLOWS: Mutex<BTreeMap<String, Status>> = Mutex::new(BTreeMap::new());
    FLOWS.lock().unwrap_or_else(|e| e.into_inner())
}

pub(super) fn begin(ctx: &Ctx, name: &str, to: &'static dyn Store) -> Res<Started> {
    check(ctx, name, None, to)?;
    let p = start()?;
    let generation = crate::random_hex(8)?;
    let generation = u64::from_str_radix(&generation, 16).unwrap_or_default();
    flows().insert(name.to_string(), Status::Waiting(generation));
    let started = Started {
        url: p.url.clone(),
        redirect: String::new(),
        loopback: false,
        code: p.user_code.clone(),
    };
    eprintln!("vp serve: owner page started the ChatGPT sign-in for {name}");
    let (ctx, name) = (ctx.clone(), name.to_string());
    thread::spawn(move || {
        let current = || matches!(flows().get(&name), Some(Status::Waiting(g)) if *g == generation);
        let result = wait(&p, current).and_then(|r| {
            if current() {
                finish(&ctx, &name, None, to, r)
            } else {
                Err("a newer sign-in replaced this one".into())
            }
        });
        match &result {
            Ok(m) => eprintln!("vp serve: {m}"),
            Err(e) => eprintln!("vp serve: ChatGPT sign-in for {name}: {e}"),
        }
        let mut all = flows();
        if matches!(all.get(&name), Some(Status::Waiting(g)) if *g == generation) {
            all.insert(
                name.clone(),
                result.map_or_else(Status::Failed, |_| Status::Connected),
            );
        }
    });
    Ok(started)
}

pub fn status(name: &str) -> (&'static str, String) {
    match flows().get(name).cloned() {
        Some(Status::Waiting(_)) => ("waiting", String::new()),
        Some(Status::Connected) => ("connected", String::new()),
        Some(Status::Failed(e)) => ("failed", e),
        None => (
            "unknown",
            format!("no ChatGPT sign-in for {name} started here"),
        ),
    }
}

pub fn cancel(name: &str) {
    let mut all = flows();
    if matches!(all.get(name), Some(Status::Waiting(_))) {
        all.remove(name);
    }
}

pub(super) fn refresh(c: &Conn, previous: &str) -> Res<HashMap<String, String>> {
    let url = format!("{}/oauth/token", c.base);
    let (code, mut r) = post_json(
        &url,
        &[
            ("client_id", &c.client_id),
            ("grant_type", "refresh_token"),
            ("refresh_token", previous),
        ],
    )?;
    if code == "401" && !r.contains_key("error") {
        r.insert("error".into(), "refresh_token_invalidated".into());
    }
    if code != "200" {
        if r.contains_key("error") {
            return Ok(r);
        }
        return Err(http_error(&url, &code));
    }
    if let Some(a) = account_of(&r)
        && a != c.login
    {
        return Err(format!(
            "the renewed token is for ChatGPT account {a}, not {}: sign in again",
            c.login
        ));
    }
    with_lifetime(&mut r);
    Ok(r)
}

pub fn account(ctx: &Ctx, secret: &str) -> Option<String> {
    conns(ctx)
        .ok()?
        .into_iter()
        .find(|c| c.name == secret && c.provider == PROVIDER)
        .map(|c| c.login)
        .filter(|a| !a.is_empty())
}

pub(super) fn terms() -> &'static str {
    TERMS
}
