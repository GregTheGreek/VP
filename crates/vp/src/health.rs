use crate::{Ctx, Res};
use std::collections::{BTreeMap, BTreeSet};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;
use vp_machine::json::json_str as js;
use vp_machine::write_private;

fn interval() -> Res<Duration> {
    let value = std::env::var("VP_HEALTH_INTERVAL").unwrap_or_else(|_| "60".into());
    let seconds = value
        .parse::<u64>()
        .ok()
        .filter(|n| (1..=86400).contains(n))
        .ok_or("VP_HEALTH_INTERVAL: seconds, 1 to 86400")?;
    Ok(Duration::from_secs(seconds))
}

#[derive(Default)]
struct Told {
    channel: String,
    failed: BTreeSet<String>,
}

impl Told {
    fn path(ctx: &Ctx) -> std::path::PathBuf {
        ctx.state.join("health-told")
    }

    fn load(ctx: &Ctx) -> Told {
        let text = std::fs::read_to_string(Told::path(ctx)).unwrap_or_default();
        let mut lines = text.lines();
        Told {
            channel: lines.next().unwrap_or_default().into(),
            failed: lines.map(String::from).collect(),
        }
    }

    fn render(&self) -> String {
        std::iter::once(self.channel.as_str())
            .chain(self.failed.iter().map(String::as_str))
            .collect::<Vec<_>>()
            .join("\n")
    }

    fn save(&self, ctx: &Ctx) {
        let path = Told::path(ctx);
        if self.channel.is_empty() {
            let _ = std::fs::remove_file(&path);
        } else if let Err(e) = write_private(&path, &(self.render() + "\n")) {
            eprintln!("vp serve: health: remembering which alerts the owner has: {e}");
        }
    }

    fn announce(&mut self, ctx: &Ctx, channel: &str, checks: &BTreeMap<String, (String, bool)>) {
        let before = self.render();
        let id = if channel.is_empty() {
            String::new()
        } else {
            crate::sha256_hex(channel.as_bytes())
        };
        if self.channel != id {
            *self = Told {
                channel: id,
                failed: BTreeSet::new(),
            };
        }
        if !channel.is_empty() {
            self.failed.retain(|key| checks.contains_key(key));
            for (key, (label, failed)) in checks {
                if *failed == self.failed.contains(key) {
                    continue;
                }
                if !crate::ask::notify_health(channel, label, !failed) {
                    break;
                }
                if *failed {
                    self.failed.insert(key.clone());
                } else {
                    self.failed.remove(key);
                }
            }
        }
        if self.render() != before {
            self.save(ctx);
        }
    }
}

pub fn start() -> Res<()> {
    let every = interval()?;
    std::thread::spawn(move || {
        let ctx = Ctx::from_env();
        let mut told = Told::load(&ctx);
        loop {
            let channel = crate::ask::health_channel(&ctx);
            if !channel.is_empty() {
                let (_, checks) = collect(&ctx);
                told.announce(&ctx, &channel, &checks);
            } else {
                told.announce(&ctx, "", &BTreeMap::new());
            }
            std::thread::sleep(every);
        }
    });
    Ok(())
}

pub fn snapshot(ctx: &Ctx) -> String {
    collect(ctx).0
}

fn collect(ctx: &Ctx) -> (String, BTreeMap<String, (String, bool)>) {
    let mut checks = BTreeMap::new();
    let (reloaded, outcome) = crate::last_reload();
    let mut error = outcome.error().to_string();
    let reachable = ctx
        .mgmt
        .parse::<SocketAddr>()
        .map_err(|e| e.to_string())
        .and_then(|a| {
            TcpStream::connect_timeout(&a, Duration::from_secs(1)).map_err(|e| e.to_string())
        });
    if let Err(e) = reachable {
        error = format!("proxy management API at {}: {e}", ctx.mgmt);
    }
    let proxy_ok = matches!(outcome, crate::ReloadOutcome::Live) && error.is_empty();
    checks.insert(
        "proxy".into(),
        ("Proxy configuration or connection".into(), !proxy_ok),
    );
    let proxy = format!(
        "{{\"ok\":{proxy_ok},\"state\":{},\"reloaded\":{reloaded},\"error\":{}}}",
        js(outcome.name()),
        js(&error)
    );

    type Checked = (&'static str, std::time::Instant, String, String, usize);
    static STORES: std::sync::Mutex<Vec<Checked>> = std::sync::Mutex::new(vec![]);
    let active = crate::store::active(ctx).scheme();
    let handles = crate::oauth::handles(ctx).unwrap_or_default().join(" ");
    let mut stores = vec![];
    let mut op = r#"{"connected":false,"vault":"","error":""}"#.to_string();
    for st in crate::store::configured() {
        let label = st.configured().unwrap_or_default();
        let tokens = crate::store::tokens_setting(st.scheme())
            .and_then(crate::store::setting)
            .unwrap_or_default();
        let key = format!("{label}\t{tokens}\t{}\t{handles}", st.scheme() == active);
        let mut cache = STORES.lock().unwrap_or_else(|e| e.into_inner());
        let ttl = interval().unwrap_or(Duration::from_secs(60));
        cache.retain(|(s, t, l, ..)| !(*s == st.scheme() && (t.elapsed() >= ttl || *l != key)));
        if !cache.iter().any(|(s, ..)| *s == st.scheme()) {
            let unmoved = if st.scheme() == active {
                crate::oauth::pending_moves(ctx, st).map_or(0, |m| m.len())
            } else {
                0
            };
            cache.push((
                st.scheme(),
                std::time::Instant::now(),
                key,
                st.check().err().unwrap_or_default(),
                unmoved,
            ));
        }
        let (e, unmoved) = cache
            .iter()
            .find(|(s, ..)| *s == st.scheme())
            .map(|c| (c.3.clone(), c.4))
            .unwrap_or_default();
        checks.insert(
            format!("store:{}", st.scheme()),
            (format!("{} store", st.name()), !e.is_empty()),
        );
        if st.scheme() == "op" {
            op = format!(
                "{{\"connected\":{},\"vault\":{},\"error\":{}}}",
                e.is_empty(),
                js(&label),
                js(&e)
            );
        }
        stores.push(format!(
            "{{\"scheme\":{},\"name\":{},\"label\":{},\"active\":{},\"error\":{},\"tokens\":{},\"unmoved\":{unmoved}}}",
            js(st.scheme()),
            js(st.name()),
            js(&label),
            st.scheme() == active,
            js(&e),
            js(&tokens)
        ));
    }

    checks.insert(
        "oauth:state".into(),
        ("OAuth connection state".into(), false),
    );
    let oauth: Vec<String> = match crate::oauth::health(ctx) {
        Ok(all) => all.iter().map(|h| {
            let identity = crate::sha256_hex(h.name.as_bytes());
            checks.insert(format!("oauth:{}", h.name), (format!("OAuth connection {}", &identity[..12]), !h.error.is_empty()));
            format!(
                "{{\"name\":{},\"login\":{},\"expires\":{},\"error\":{},\"code\":{},\"dead\":{},\"since\":{},\"reconnect\":{}}}",
                js(&h.name), js(&h.login), h.expires, js(&h.error), js(&h.code), h.dead, h.since, h.reconnect
            )
        }).collect(),
        Err(_) => {
            checks.insert("oauth:state".into(), ("OAuth connection state".into(), true));
            vec![]
        }
    };
    let backup = crate::backup::status(ctx);
    checks.insert(
        "backup".into(),
        (
            "Scheduled backups".into(),
            matches!(backup.state, "failed" | "stale" | "never"),
        ),
    );
    let waiting: Vec<String> = crate::oauth::waiting(ctx).iter().map(|n| js(n)).collect();
    (
        format!(
            "{{\"proxy\":{proxy},\"op\":{op},\"stores\":[{}],\"oauth\":[{}],\"oauth_waiting\":[{}]}}",
            stores.join(","),
            oauth.join(","),
            waiting.join(",")
        ),
        checks,
    )
}
