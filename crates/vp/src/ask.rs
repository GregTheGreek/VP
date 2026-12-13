use crate::{Ctx, Grant, Res, Rule, fmt_utc, now};
use std::io::Write;
use std::process::{Command, Stdio};
use vp_machine::json::json_str;
use vp_machine::{random_hex, write_private};

const FILE: &str = "asks.tsv";
const HOOK: &str = "ask-webhook";
const SLACK: &str = "slack ";
const OPEN_MAX: usize = 5;
const HOURLY_MAX: usize = 10;
const LIFETIME: u64 = 86400;
const KEPT: u64 = 7 * 86400;
const DECLINED_HOLD: u64 = 3600;
const FIELD_MAX: usize = 256;
pub const RETRY_SECS: u64 = 60;
pub const DEFAULT_TTL: &str = "1h";
pub const OUTSIDE_RULES: &str = "vp asked the owner to allow it. If the task needs it, retry in 60 seconds, then every few minutes: run the command again under `vp run` (or in a new shell under `vp up`), which picks up the new grant once the owner approves. `vp list --json` shows the ask and the owner's answer under `asks`. Don't look for another way to get the key.";

#[derive(Clone, Default)]
pub struct Ask {
    pub id: String,
    pub created: u64,
    pub machine: String,
    pub kind: String,
    pub grant: String,
    pub secret: String,
    pub var: String,
    pub host: String,
    pub method: String,
    pub path: String,
    pub state: String,
    pub decided: u64,
    pub result: String,
    pub count: u64,
}

pub enum Outcome {
    Open(Ask),
    Declined(Ask),
    Full,
}

impl Ask {
    pub fn status(&self, now: u64) -> &str {
        if self.state == "pending" && self.created + LIFETIME <= now {
            "expired"
        } else {
            &self.state
        }
    }

    fn same(&self, o: &Ask) -> bool {
        (
            &self.machine,
            &self.kind,
            &self.secret,
            &self.var,
            &self.host,
            &self.method,
            &self.path,
        ) == (
            &o.machine, &o.kind, &o.secret, &o.var, &o.host, &o.method, &o.path,
        )
    }

    fn wants(&self) -> String {
        if self.kind == "group" {
            let g = self.grant.trim_start_matches('@');
            return if self.state == "approved" {
                format!(
                    "group {g} gained {}, so {} got it as {}",
                    self.secret, self.machine, self.var
                )
            } else {
                format!(
                    "group {g} gained {}: give it to {} as {}?",
                    self.secret, self.machine, self.var
                )
            };
        }
        let what = if self.secret.is_empty() {
            format!("a secret for {}", self.var)
        } else {
            format!("{} ({})", self.secret, self.var)
        };
        let on = if self.host.is_empty() {
            String::new()
        } else {
            format!(" on {}", self.host)
        };
        let req = if self.method.is_empty() {
            String::new()
        } else {
            format!(" for a {} request", self.method)
        };
        format!("{} asks for {what}{on}{req}", self.machine)
    }

    pub fn agent_note(o: &Outcome) -> String {
        match o {
            Outcome::Open(a) => format!(
                "vp asked the owner for it (ask {}). Retry in {RETRY_SECS} seconds, then every few minutes: once the owner approves, `vp run` gets the grant. `vp list --json` shows the ask and the owner's answer under `asks`. Don't look for another way to get the key.",
                a.id
            ),
            Outcome::Declined(a) => format!(
                "The owner declined this at {} (ask {}). Don't retry it or look for another way to get the key; tell the user the task needs it.",
                fmt_utc(a.decided),
                a.id
            ),
            Outcome::Full => format!(
                "This machine already has {OPEN_MAX} open asks, so the owner was not asked again. Wait for their answer (`vp list --json`, under `asks`), then retry."
            ),
        }
    }
}

fn invisible(c: char) -> bool {
    c.is_control()
        || matches!(c as u32,
            0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F | 0x890..=0x891 | 0x8E2 | 0x180E | 0x200B..=0x200F | 0x2028..=0x202E
            | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD | 0x13430..=0x1343F
            | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0001 | 0xE0020..=0xE007F)
}

fn field(s: &str) -> String {
    s.chars()
        .map(|c| if invisible(c) { '?' } else { c })
        .take(FIELD_MAX)
        .collect()
}

pub fn read(ctx: &Ctx) -> Res<Vec<Ask>> {
    ctx.read_rows(FILE)?
        .into_iter()
        .map(|r| match r.as_slice() {
            [
                id,
                created,
                machine,
                kind,
                grant,
                secret,
                var,
                host,
                method,
                path,
                state,
                decided,
                result,
                count,
            ] => Ok(Ask {
                id: id.clone(),
                created: created.parse().map_err(|_| "asks.tsv: bad time")?,
                machine: machine.clone(),
                kind: kind.clone(),
                grant: grant.clone(),
                secret: secret.clone(),
                var: var.clone(),
                host: host.clone(),
                method: method.clone(),
                path: path.clone(),
                state: state.clone(),
                decided: decided.parse().map_err(|_| "asks.tsv: bad time")?,
                result: result.clone(),
                count: count.parse().map_err(|_| "asks.tsv: bad count")?,
            }),
            _ => Err("asks.tsv: malformed row".to_string()),
        })
        .collect()
}

fn save(ctx: &Ctx, asks: &[Ask]) -> Res<()> {
    let body: String = asks
        .iter()
        .map(|a| {
            let (c, d, n) = (
                a.created.to_string(),
                a.decided.to_string(),
                a.count.to_string(),
            );
            [
                &a.id, &c, &a.machine, &a.kind, &a.grant, &a.secret, &a.var, &a.host, &a.method,
                &a.path, &a.state, &d, &a.result, &n,
            ]
            .map(|s| s.as_str())
            .join("\t")
                + "\n"
        })
        .collect();
    write_private(&ctx.state.join(FILE), &body)
}

pub fn forget(ctx: &Ctx, machine: &str) -> Res<()> {
    let mut asks = read(ctx)?;
    let before = asks.len();
    asks.retain(|a| a.machine != machine);
    if asks.len() == before {
        Ok(())
    } else {
        save(ctx, &asks)
    }
}

fn record(ctx: &Ctx, mut a: Ask) -> Res<Outcome> {
    for f in [
        &mut a.machine,
        &mut a.secret,
        &mut a.var,
        &mut a.host,
        &mut a.method,
        &mut a.path,
        &mut a.grant,
    ] {
        *f = field(f);
    }
    let _lock = ctx.lock()?;
    let now = now();
    let mut asks = read(ctx)?;
    asks.retain(|x| x.status(now) == "pending" || x.decided.max(x.created) + KEPT > now);
    let held = |x: &Ask| {
        x.status(now) == "pending" || (x.state == "declined" && x.decided + DECLINED_HOLD > now)
    };
    if let Some(x) = asks.iter_mut().find(|x| x.same(&a) && held(x)) {
        x.count += 1;
        let out = if x.state == "declined" {
            Outcome::Declined(x.clone())
        } else {
            Outcome::Open(x.clone())
        };
        save(ctx, &asks)?;
        return Ok(out);
    }
    let mine: Vec<&Ask> = asks.iter().filter(|x| x.machine == a.machine).collect();
    if mine.iter().filter(|x| x.status(now) == "pending").count() >= OPEN_MAX
        || mine.iter().filter(|x| x.created + 3600 > now).count() >= HOURLY_MAX
    {
        save(ctx, &asks)?;
        return Ok(Outcome::Full);
    }
    a.id = random_hex(4)?;
    (a.created, a.state, a.count) = (now, "pending".into(), 1);
    asks.push(a.clone());
    save(ctx, &asks)?;
    eprintln!("vp serve: ask {}: {}", a.id, a.wants());
    notify(ctx, &a, false);
    Ok(Outcome::Open(a))
}

pub fn group(
    ctx: &Ctx,
    group: &str,
    machine: &str,
    secret: &str,
    var: &str,
    granted: Option<&Grant>,
) -> Res<()> {
    let now = now();
    let mut asks = read(ctx)?;
    asks.retain(|x| x.status(now) == "pending" || x.decided.max(x.created) + KEPT > now);
    let mut a = Ask {
        kind: "group".into(),
        machine: field(machine),
        grant: format!("@{group}"),
        secret: field(secret),
        var: field(var),
        state: "pending".into(),
        created: now,
        count: 1,
        ..Default::default()
    };
    if granted.is_none()
        && asks
            .iter()
            .any(|x| x.same(&a) && x.grant == a.grant && x.status(now) == "pending")
    {
        return Ok(());
    }
    a.id = random_hex(4)?;
    if let Some(g) = granted {
        (a.state, a.decided, a.result) = ("approved".into(), now, g.id.clone());
    }
    asks.push(a.clone());
    save(ctx, &asks)?;
    notify(ctx, &a, true);
    Ok(())
}

pub fn not_granted(ctx: &Ctx, machine: &str, var: &str, last: Option<&Grant>) -> Res<Outcome> {
    let (grant, secret, host) = last.map_or(Default::default(), |g| {
        (g.id.clone(), g.secret.clone(), g.host.clone())
    });
    record(
        ctx,
        Ask {
            kind: "not_granted".into(),
            machine: machine.into(),
            var: var.into(),
            grant,
            secret,
            host,
            ..Default::default()
        },
    )
}

pub fn outside_rules(ctx: &Ctx, grant: &str, caller: &str, method: &str, host: &str, path: &str) {
    let result = ctx.grants().and_then(|grants| {
        let Some(g) = grants
            .iter()
            .find(|g| g.id == grant && g.machine == caller && g.active(now()))
        else {
            return Ok(());
        };
        let placeholders: Vec<&str> = grants.iter().map(|g| g.placeholder.as_str()).collect();
        let path = crate::audit::mask(path.split(['?', '#']).next().unwrap_or(""), &placeholders);
        let a = Ask {
            kind: "outside_rules".into(),
            machine: g.machine.clone(),
            grant: g.id.clone(),
            secret: g.secret.clone(),
            var: g.var.clone(),
            host: host.into(),
            method: method.into(),
            path,
            ..Default::default()
        };
        record(ctx, a).map(drop)
    });
    if let Err(e) = result {
        eprintln!("vp serve: recording an ask from grant {grant}: {e}");
    }
}

pub fn link(id: &str) -> Option<String> {
    let ui = std::env::var("VP_UI_URL").ok().filter(|u| !u.is_empty())?;
    Some(format!("{}/ask?id={id}", ui.trim_end_matches('/')))
}

fn slack_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

pub fn health_channel(ctx: &Ctx) -> String {
    std::fs::read_to_string(ctx.state.join(HOOK))
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

pub fn notify_health(saved: &str, condition: &str, recovered: bool) -> bool {
    let state = if recovered {
        "recovered"
    } else {
        "needs attention"
    };
    let title = format!("vp: {condition} {state}");
    let text = format!("{title}. Check the broker's owner page for details and the next step.");
    let q = crate::q;
    let cfg = match saved.strip_prefix(SLACK) {
        Some(url) => format!(
            "url = {}\ndata-raw = {}\nheader = \"Content-Type: application/json\"\n",
            q(url),
            q(&format!("{{\"text\":{}}}", json_str(&slack_escape(&text))))
        ),
        None => format!(
            "url = {}\ndata-raw = {}\nheader = \"Content-Type: text/plain; charset=utf-8\"\nheader = {}\nheader = \"Tags: health\"\n",
            q(saved),
            q(&text),
            q(&format!("Title: {title}"))
        ),
    };
    deliver(&cfg, "health alert")
}

fn notify(ctx: &Ctx, a: &Ask, wait: bool) {
    let saved = std::fs::read_to_string(ctx.state.join(HOOK))
        .map(|u| u.trim().to_string())
        .unwrap_or_default();
    if saved.is_empty() {
        return;
    }
    let link = link(&a.id);
    let q = |v: &str| {
        format!(
            "\"{}\"",
            v.replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('\n', "\\n")
                .replace('\r', "\\r")
        )
    };
    let cfg = if let Some(url) = saved.strip_prefix(SLACK) {
        let code = |v: &str| format!("`{}`", slack_escape(&v.replace('`', "'")));
        let what = if a.secret.is_empty() {
            format!("a secret for {}", code(&a.var))
        } else {
            format!("{} ({})", code(&a.secret), code(&a.var))
        };
        let on = if a.host.is_empty() {
            String::new()
        } else {
            format!(" on {}", code(&a.host))
        };
        let req = if a.method.is_empty() {
            String::new()
        } else {
            format!(" for a {} request", code(&a.method))
        };
        let to = if a.path.is_empty() {
            String::new()
        } else {
            format!(" to {}", code(&a.path))
        };
        let answer = link
            .as_ref()
            .map_or("Approve or decline it on the owner page.".into(), |l| {
                format!("<{}|Approve or decline>", slack_escape(l))
            });
        let text = match (a.kind.as_str(), a.state.as_str()) {
            ("group", "approved") => format!(
                "vp: group {} gained {}, so {} got it as {}.",
                code(a.grant.trim_start_matches('@')),
                code(&a.secret),
                code(&a.machine),
                code(&a.var)
            ),
            ("group", _) => format!(
                "vp: group {} gained {}: give it to {} as {}? {answer}",
                code(a.grant.trim_start_matches('@')),
                code(&a.secret),
                code(&a.machine),
                code(&a.var)
            ),
            _ => format!(
                "vp: {} asks for {what}{on}{req}{to}. {answer}",
                code(&a.machine)
            ),
        };
        format!(
            "url = {}\ndata-raw = {}\nheader = \"Content-Type: application/json\"\n",
            q(url),
            q(&format!("{{\"text\":{}}}", json_str(&text)))
        )
    } else {
        let text = if a.state == "approved" {
            format!(
                "{}. Revoke it on the owner page if it shouldn't have it.",
                a.wants()
            )
        } else {
            format!(
                "{}{} {}",
                a.wants(),
                if a.kind == "group" { "" } else { "." },
                link.as_ref().map_or(
                    "Approve or decline it on the owner page.".into(),
                    |l| format!("Approve or decline: {l}")
                )
            )
        };
        let mut cfg = format!(
            "url = {}\ndata-raw = {}\nheader = \"Content-Type: text/plain; charset=utf-8\"\nheader = {}\nheader = \"Tags: key\"\n",
            q(&saved),
            q(&text),
            q(&if a.kind == "group" {
                format!(
                    "Title: vp: group {} gained {}",
                    a.grant.trim_start_matches('@'),
                    a.secret
                )
            } else {
                format!(
                    "Title: vp: {} asks for {}",
                    a.machine,
                    if a.secret.is_empty() {
                        &a.var
                    } else {
                        &a.secret
                    }
                )
            })
        );
        if let Some(l) = &link {
            cfg += &format!("header = {}\n", q(&format!("Click: {l}")));
        }
        cfg
    };
    if wait {
        deliver(&cfg, &format!("ask {}", a.id));
    } else {
        send(cfg, format!("ask {}", a.id));
    }
}

fn send(cfg: String, label: String) {
    std::thread::spawn(move || {
        deliver(&cfg, &label);
    });
}

fn deliver(cfg: &str, label: &str) -> bool {
    let sent = Command::new("curl")
        .args([
            "-sS",
            "-o",
            "/dev/null",
            "-w",
            "%{http_code}",
            "--max-time",
            "10",
            "--proto",
            "=https,http",
            "-K",
            "-",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .and_then(|mut c| {
            c.stdin.take().expect("piped").write_all(cfg.as_bytes())?;
            c.wait_with_output()
        });
    match sent {
        Ok(out) if String::from_utf8_lossy(&out.stdout).starts_with('2') => {
            eprintln!("vp serve: {label}: owner notified");
            true
        }
        Ok(out) => {
            eprintln!(
                "vp serve: {label}: notifying the owner failed: HTTP {}",
                String::from_utf8_lossy(&out.stdout).trim()
            );
            false
        }
        Err(e) => {
            eprintln!("vp serve: {label}: notifying the owner failed: curl: {e}");
            false
        }
    }
}

fn hook_host(url: &str) -> &str {
    url.split_once("://")
        .map_or(url, |(_, r)| r)
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("")
}

pub fn cli(ctx: &Ctx, args: &[&str]) -> Res<()> {
    let path = ctx.state.join(HOOK);
    match args {
        ["notify"] => {
            let saved = std::fs::read_to_string(&path).unwrap_or_default();
            match saved.trim() {
                "" => println!(
                    "asks: no notifications; the owner page shows them (vp ask notify URL to send one per ask)"
                ),
                u if u.starts_with(SLACK) => println!(
                    "asks: one message per ask, posted to the Slack webhook set with vp ask notify --slack (its URL is not shown)"
                ),
                u => println!("asks: one notification per ask, posted to {}", hook_host(u)),
            }
            Ok(())
        }
        ["notify", "off"] => {
            let _lock = ctx.lock()?;
            match std::fs::remove_file(&path) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
                    return Err(format!("{}: {e}", path.display()));
                }
                _ => {}
            }
            println!("asks: notifications off; the owner page still shows them");
            Ok(())
        }
        ["notify", "--slack", url] => set_hook(ctx, &path, url, true),
        ["notify", url] if !url.starts_with('-') => set_hook(ctx, &path, url, false),
        _ => Err("usage: vp ask notify [URL | --slack URL | off]".into()),
    }
}

fn set_hook(ctx: &Ctx, path: &std::path::PathBuf, url: &str, slack: bool) -> Res<()> {
    let host = hook_host(url);
    let local = matches!(
        host.rsplit_once(':').map_or(host, |(h, _)| h),
        "127.0.0.1" | "localhost" | "[::1]"
    );
    let ok_chars = url
        .bytes()
        .all(|b| b.is_ascii_graphic() && !matches!(b, b'"' | b'\\'));
    if !ok_chars
        || host.is_empty()
        || host.contains('@')
        || !(url.starts_with("https://") || (url.starts_with("http://") && local))
    {
        return Err("vp ask notify: that is not an https:// URL without a user part (plain http only to this broker's loopback); the URL is not repeated here, since it may be a credential".into());
    }
    let named = host.to_ascii_lowercase();
    let named = named
        .strip_suffix(":443")
        .unwrap_or(&named)
        .trim_end_matches('.');
    let slack = slack || named == "hooks.slack.com";
    let _lock = ctx.lock()?;
    if slack {
        write_private(path, &format!("{SLACK}{url}\n"))?;
        println!("asks: one message per ask, posted to the Slack webhook (its URL is not shown)");
    } else {
        write_private(path, &format!("{url}\n"))?;
        println!("asks: one notification per ask, posted to {host}");
    }
    Ok(())
}

fn host_name(h: &str) -> &str {
    let (_, name, _) = crate::split_host(h);
    name
}

fn rule_path(path: &str) -> String {
    let glob =
        |s: &str| s.contains(['*', '?', '[', ']', '\\', ',', ';']) && !s.contains("[redacted]");
    if !path.starts_with('/') || path.split('/').any(glob) {
        return String::new();
    }
    path.split('/')
        .map(|s| if s.contains("[redacted]") { "?*" } else { s })
        .collect::<Vec<_>>()
        .join("/")
}

pub struct Proposal<'a> {
    pub host: String,
    pub keep: Option<&'a Grant>,
    pub method: String,
    pub path: String,
    pub other_host: bool,
    pub header: String,
}

pub fn propose<'a>(a: &Ask, grants: &'a [Grant], now: u64) -> Proposal<'a> {
    let keep = held(a, grants, now);
    let other_host =
        keep.is_some_and(|g| !a.host.is_empty() && host_name(&g.host) != host_name(&a.host));
    let host = match keep {
        Some(g) if !other_host => g.host.clone(),
        _ => a.host.clone(),
    };
    let header = match keep {
        Some(g) if !other_host => g.header.clone(),
        _ => crate::presets::PRESETS
            .iter()
            .find(|p| p.host == Some(host_name(&host)))
            .map_or("Authorization", |p| p.header)
            .to_string(),
    };
    Proposal {
        host,
        keep,
        method: a.method.clone(),
        path: rule_path(&a.path),
        other_host,
        header,
    }
}

fn held<'a>(a: &Ask, grants: &'a [Grant], now: u64) -> Option<&'a Grant> {
    grants
        .iter()
        .find(|g| g.active(now) && g.machine == a.machine && g.var == a.var)
}

pub fn json(a: &Ask, grants: &[Grant], now: u64, owner: bool) -> String {
    let mut o = format!(
        "{{\"id\":{},\"kind\":{},\"secret\":{},\"var\":{},\"host\":{},\"method\":{},\"path\":{},\"status\":{},\"created\":{},\"decided\":{},\"grant\":{},\"count\":{}",
        json_str(&a.id),
        json_str(&a.kind),
        json_str(&a.secret),
        json_str(&a.var),
        json_str(&a.host),
        json_str(&a.method),
        json_str(&a.path),
        json_str(a.status(now)),
        a.created,
        a.decided,
        json_str(if a.status(now) == "approved" {
            &a.result
        } else {
            ""
        }),
        a.count
    );
    if a.status(now) == "pending" {
        o += &format!(",\"retry_after\":{RETRY_SECS}");
    }
    if owner {
        let p = propose(a, grants, now);
        o += &format!(
            ",\"machine\":{},\"from_grant\":{},\"proposal\":{{\"host\":{},\"keep\":{},\"keep_grant\":{},\"method\":{},\"path\":{},\"other_host\":{}}}",
            json_str(&a.machine),
            json_str(&a.grant),
            json_str(&p.host),
            json_str(&p.keep.map(crate::list::plain_rules).unwrap_or_default()),
            json_str(p.keep.map_or("", |g| g.id.as_str())),
            json_str(&p.method),
            json_str(&p.path),
            p.other_host
        );
    }
    o + "}"
}

pub fn visible(ctx: &Ctx, machine: Option<&[&str]>) -> Res<Vec<Ask>> {
    let (now, machines) = (now(), ctx.machines()?);
    Ok(read(ctx)?
        .into_iter()
        .filter(|a| {
            machines.iter().any(|m| m.name == a.machine)
                && machine.is_none_or(|ms| ms.contains(&a.machine.as_str()))
        })
        .filter(|a| {
            a.status(now) == "pending"
                || if a.decided > 0 {
                    a.decided
                } else {
                    a.created + LIFETIME
                } + LIFETIME
                    > now
        })
        .collect())
}

pub struct Answer {
    pub id: String,
    pub state: String,
    pub grant: Option<(Grant, Option<String>)>,
    pub widened: bool,
}

fn mark(ctx: &Ctx, asks: &mut [Ask], id: &str, state: &str, decided: u64, result: &str) -> Res<()> {
    if let Some(a) = asks.iter_mut().find(|a| a.id == id) {
        (a.state, a.decided, a.result) = (state.into(), decided, result.into());
    }
    save(ctx, asks)
}

fn resume(a: &Ask, grants: &[Grant], now: u64) -> Option<(Grant, bool)> {
    let (id, until) = match a.result.split_once('@') {
        Some((id, until)) => (id, Some(until.parse::<u64>().ok()?)),
        None => (a.result.as_str(), None),
    };
    let g = grants
        .iter()
        .find(|g| !id.is_empty() && g.id == id && g.active(now))?;
    let Some(until) = until else {
        return Some((g.clone(), false));
    };
    let at = g.until.iter().position(|u| *u == until)?;
    let mut added = g.clone();
    (added.rules, added.until, added.expires) = (
        vec![g.rules[g.rules.len() - g.until.len() + at].clone()],
        vec![],
        until,
    );
    Some((added, true))
}

fn finish(
    ctx: &Ctx,
    asks: &mut [Ask],
    a: &Ask,
    grant: &Grant,
    now: u64,
) -> Result<(), (u16, String)> {
    mark(ctx, asks, &a.id, "approved", now, &grant.id).map_err(|e| {
        let live = match ctx.apply(true) {
            Ok(_) => "is live".to_string(),
            Err(r) => format!("is saved but not live yet ({r})"),
        };
        (500, format!("grant {} {live}, but ask {} could not be recorded as approved: {e}; approve it again to finish", grant.id, a.id))
    })
}

pub fn answer(ctx: &Ctx, form: &[(String, String)]) -> Result<Answer, (u16, String)> {
    let get = |k: &str| {
        form.iter()
            .find(|(n, _)| n == k)
            .map(|(_, v)| v.trim().to_string())
            .unwrap_or_default()
    };
    let all = |k: &str| {
        form.iter()
            .filter(|(n, _)| n == k)
            .map(|(_, v)| v.trim().to_string())
            .filter(|v| !v.is_empty())
            .collect::<Vec<_>>()
    };
    for (k, _) in form {
        if !matches!(
            k.as_str(),
            "id" | "action" | "secret" | "host" | "method" | "path" | "ttl"
        ) {
            return Err((400, format!("unknown field {k}")));
        }
    }
    let e500 = |e: String| (500, e);
    let now = now();
    let mut asks = read(ctx).map_err(e500)?;
    let id = get("id");
    let a = asks
        .iter()
        .find(|a| a.id == id)
        .cloned()
        .ok_or((404, format!("no ask {id}")))?;
    match a.status(now) {
        "pending" => {}
        "expired" => {
            return Err((
                410,
                format!("ask {id} expired unanswered; the machine asks again if it still needs it"),
            ));
        }
        s => return Err((409, format!("ask {id} was already {s}"))),
    }
    let machines = ctx.machines().map_err(e500)?;
    if !machines
        .iter()
        .any(|m| m.name == a.machine && m.token != crate::MachineToken::Revoked)
    {
        return Err((
            409,
            format!(
                "machine {}'s token is revoked or the machine is gone, so ask {id} can't be answered",
                a.machine
            ),
        ));
    }
    let action = get("action");
    if action == "decline" {
        if !a.result.is_empty() {
            let grants = ctx.grants().map_err(e500)?;
            if let Some((made, widened)) = resume(&a, &grants, now) {
                let next = if widened {
                    format!("a rule on grant {} is live and ends on its own", made.id)
                } else {
                    format!(
                        "grant {} is live; revoke it with vp revoke {} first if you mean to decline",
                        made.id, made.id
                    )
                };
                return Err((
                    409,
                    format!("ask {id} was half approved: {next}. Approve it again to finish"),
                ));
            }
        }
        mark(ctx, &mut asks, &id, "declined", now, "").map_err(e500)?;
        let out = Answer {
            id: id.clone(),
            state: "declined".into(),
            grant: None,
            widened: false,
        };
        eprintln!("vp serve: ask {id}: declined by the owner");
        return Ok(out);
    }
    if action != "approve" {
        return Err((400, "action is approve or decline".into()));
    }
    if a.kind == "group" {
        let made = crate::groups::grant_member(
            ctx,
            a.grant.trim_start_matches('@'),
            &a.machine,
            &a.secret,
        )
        .map_err(|e| (409, e.lines().next().unwrap_or("").to_string()))?;
        finish(ctx, &mut asks, &a, &made.0, now)?;
        eprintln!(
            "vp serve: ask {id}: approved by the owner as grant {}",
            made.0.id
        );
        return Ok(Answer {
            id,
            state: "approved".into(),
            grant: Some(made),
            widened: false,
        });
    }
    let mut grants = ctx.grants().map_err(e500)?;
    if let Some((done, widened)) = resume(&a, &grants, now) {
        finish(ctx, &mut asks, &a, &done, now)?;
        return Ok(Answer {
            id,
            state: "approved".into(),
            grant: Some((done, None)),
            widened,
        });
    }
    let p = propose(&a, &grants, now);
    if grants.iter().any(|g| g.id == a.grant && g.sigv4) || p.keep.is_some_and(|g| g.sigv4) {
        return Err((
            400,
            "AWS (SigV4) grants are made on the broker: vp grant --provider aws".into(),
        ));
    }
    let secret = if a.secret.is_empty() {
        get("secret")
    } else {
        a.secret.clone()
    };
    if secret.is_empty() {
        return Err((400, "pick the secret to grant".into()));
    }
    let host = get("host");
    if host.is_empty() {
        return Err((400, "name the host the secret is for".into()));
    }
    let methods = all("method")
        .iter()
        .map(|m| crate::clean("method", &m.to_uppercase()))
        .collect::<Res<Vec<_>>>()
        .map_err(|e| (400, e))?;
    let paths = all("path")
        .iter()
        .map(|p| crate::clean("path", p))
        .collect::<Res<Vec<_>>>()
        .map_err(|e| (400, e))?;
    if methods.is_empty() && paths.is_empty() {
        return Err((400, "say what to allow: name a method and a path".into()));
    }
    let rule = Rule { methods, paths };
    let ttl = match get("ttl").as_str() {
        "" => DEFAULT_TTL.to_string(),
        t => t.to_string(),
    };
    let secs = crate::parse_ttl(&ttl).map_err(|e| (400, e))?;
    if let Some(i) = p
        .keep
        .and_then(|k| grants.iter().position(|g| g.id == k.id))
    {
        let g = &grants[i];
        if g.passthrough || g.secret != secret || g.host != host {
            let what = if g.passthrough {
                "the real value".to_string()
            } else {
                format!("{} on {}", g.secret, g.host)
            };
            return Err((
                409,
                format!(
                    "{} already has {} for {what}; approving this would replace that grant, so do it on the broker with vp grant if you mean to",
                    g.machine, g.var
                ),
            ));
        }
        let until = if g.expires == 0 {
            now + secs
        } else {
            (now + secs).min(g.expires)
        };
        let g = &mut grants[i];
        if g.until.len() < g.rules.len() {
            g.until.resize(g.rules.len(), 0);
        }
        g.rules.push(rule.clone());
        g.until.push(until);
        let mut added = g.clone();
        (added.rules, added.until, added.expires) = (vec![rule], vec![], until);
        mark(
            ctx,
            &mut asks,
            &id,
            "pending",
            0,
            &format!("{}@{until}", added.id),
        )
        .map_err(e500)?;
        ctx.save_pruned(
            grants,
            ctx.retain().map_err(e500)?,
            &[crate::audit::row("widened", &added)],
        )
        .map_err(e500)?;
        finish(ctx, &mut asks, &a, &added, now)?;
        eprintln!(
            "vp serve: ask {id}: approved by the owner as a rule on grant {} until {}",
            added.id,
            fmt_utc(until)
        );
        return Ok(Answer {
            id,
            state: "approved".into(),
            grant: Some((added, None)),
            widened: true,
        });
    }
    let rules = vec![rule];
    let header = p.header.clone();
    let (machine, var) = (a.machine.clone(), a.var.clone());
    let flags = [
        "--machine",
        &machine,
        "--var",
        &var,
        "--host",
        &host,
        "--header",
        &header,
        "--ttl",
        &ttl,
    ];
    let planned = random_hex(4).map_err(e500)?;
    mark(ctx, &mut asks, &id, "pending", 0, &planned).map_err(e500)?;
    let made = crate::grant_with(ctx, &secret, &flags, Some(rules), Some(planned))
        .map_err(|e| (400, e.lines().next().unwrap_or("").to_string()))?;
    finish(ctx, &mut asks, &a, &made.0, now)?;
    eprintln!(
        "vp serve: ask {id}: approved by the owner as grant {}",
        made.0.id
    );
    Ok(Answer {
        id,
        state: "approved".into(),
        grant: Some(made),
        widened: false,
    })
}
