pub mod aws;
pub mod bws;
pub mod fake;
pub mod op;
pub mod vault;

use crate::{Ctx, Res, write_private};
use std::time::{Duration, Instant};

pub trait Store: Sync {
    fn scheme(&self) -> &'static str;
    fn name(&self) -> &'static str;
    fn configured(&self) -> Option<String>;
    fn check(&self) -> Res<()>;
    fn list(&self) -> Res<Vec<(String, String)>>;
    fn check_reference(&self, reference: &str) -> Res<()> {
        if reference.is_empty() {
            Err(format!("an empty {} reference", self.name()))
        } else {
            Ok(())
        }
    }
    fn source_yaml(&self, reference: &str, indent: &str) -> Res<String>;
    fn read(&self, reference: &str) -> Res<String>;

    fn create_owned(
        &self,
        _container: Option<&str>,
        _conn: &str,
        _fields: &[(&str, &str)],
    ) -> Res<String> {
        Err(format!(
            "vp can't keep OAuth tokens in {}: it has no write access",
            self.name()
        ))
    }
    fn update_owned(
        &self,
        _item: &str,
        _conn: &str,
        _fields: &[(&str, &str)],
        _previous: Option<&str>,
    ) -> Res<()> {
        Err(format!("vp can't write to {}", self.name()))
    }
    fn delete_owned(&self, _item: &str) -> Res<()> {
        Err(format!("vp can't write to {}", self.name()))
    }
    fn describe_owned(&self, item: &str) -> String {
        format!("{} item {item}", self.name())
    }
    fn owned_ref(&self, item: &str, field: &str) -> String {
        format!("{item}/{field}")
    }
    fn split_field<'a>(&self, _reference: &'a str) -> Option<(&'a str, &'a str)> {
        None
    }
    fn join_field(&self, _item: &str, _field: &str) -> Option<String> {
        None
    }
}

pub const SETTINGS: &[(&str, &[&str])] = &[
    ("op", &["OP_SERVICE_ACCOUNT_TOKEN", "VP_OP_VAULT"]),
    (
        "bws",
        &["BWS_ACCESS_TOKEN", "VP_BWS_PROJECT", "BWS_SERVER_URL"],
    ),
    (
        "vault",
        &[
            "VAULT_ADDR",
            "VAULT_TOKEN",
            "VP_VAULT_MOUNT",
            "VAULT_NAMESPACE",
        ],
    ),
    (
        "aws",
        &[
            "VP_AWS_SM_REGION",
            "AWS_ACCESS_KEY_ID",
            "AWS_SECRET_ACCESS_KEY",
        ],
    ),
];

pub fn settings_file() -> std::path::PathBuf {
    Ctx::from_env().state.join("setup").join("stores.env")
}

pub fn saved_settings() -> Vec<(String, String)> {
    let known = |k: &str| SETTINGS.iter().any(|(_, keys)| keys.contains(&k));
    std::fs::read_to_string(settings_file())
        .unwrap_or_default()
        .lines()
        .filter_map(|l| l.split_once('='))
        .filter(|(k, _)| known(k))
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

pub fn setting(key: &str) -> Option<String> {
    match std::env::var(key) {
        Ok(v) => Some(v),
        Err(_) => saved_settings()
            .into_iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v),
    }
    .filter(|v| !v.is_empty())
}

pub fn saved_env() -> Vec<(String, String)> {
    saved_settings()
        .into_iter()
        .filter(|(k, _)| std::env::var_os(k).is_none())
        .collect()
}

pub fn cli_error(bin: &str, name: &str, install: &str, e: std::io::Error) -> String {
    if e.kind() == std::io::ErrorKind::NotFound {
        format!(
            "{name} needs its command-line tool `{bin}` on this broker, and it isn't installed: {install}"
        )
    } else {
        format!("{bin}: {e}")
    }
}

pub fn all() -> Vec<&'static dyn Store> {
    vec![
        &op::OnePassword,
        &bws::Bitwarden,
        &vault::Vault,
        &aws::SecretsManager,
        &fake::A,
        &fake::B,
        &crate::signing::GCP,
        &crate::signing::AZURE,
        &crate::signing::GITHUB_APP,
    ]
}

pub fn by_scheme(scheme: &str) -> Option<&'static dyn Store> {
    all().into_iter().find(|s| s.scheme() == scheme)
}

pub fn configured() -> Vec<&'static dyn Store> {
    all()
        .into_iter()
        .filter(|s| s.configured().is_some())
        .collect()
}

pub fn of_source(source: &str) -> Option<(&'static dyn Store, &str)> {
    let (scheme, reference) = source.split_once(':')?;
    Some((by_scheme(scheme)?, reference))
}

pub fn source(store: &dyn Store, reference: &str) -> String {
    format!("{}:{reference}", store.scheme())
}

pub fn names(src: &str, store: &dyn Store, reference: &str) -> bool {
    of_source(src).is_some_and(|(st, r)| {
        st.scheme() == store.scheme()
            && (r == reference || st.split_field(r).is_some_and(|(item, _)| item == reference))
    })
}

pub fn shown(store: &dyn Store, reference: &str) -> String {
    if reference.starts_with(&format!("{}://", store.scheme())) {
        reference.to_string()
    } else {
        source(store, reference)
    }
}

pub fn active(ctx: &Ctx) -> &'static dyn Store {
    let scheme = std::fs::read_to_string(ctx.state.join("store")).unwrap_or_default();
    by_scheme(scheme.trim()).unwrap_or(&op::OnePassword)
}

pub fn set_active(ctx: &Ctx, store: &dyn Store) -> Res<()> {
    write_private(&ctx.state.join("store"), &format!("{}\n", store.scheme()))
}

pub fn cached_list(store: &dyn Store) -> Result<Vec<(String, String)>, String> {
    const TTL: Duration = Duration::from_secs(60);
    type Cache = Vec<(
        &'static str,
        String,
        Instant,
        Result<Vec<(String, String)>, String>,
    )>;
    static CACHE: std::sync::Mutex<Cache> = std::sync::Mutex::new(vec![]);
    let label = store.configured().unwrap_or_default();
    let mut cache = CACHE.lock().unwrap_or_else(|e| e.into_inner());
    cache.retain(|(s, l, at, _)| !(*s == store.scheme() && (at.elapsed() > TTL || *l != label)));
    if !cache.iter().any(|(s, ..)| *s == store.scheme()) {
        let r = store.list();
        if let Err(e) = &r {
            eprintln!("vp serve: {}: {e}", store.name());
        }
        cache.push((store.scheme(), label, Instant::now(), r));
    }
    cache
        .iter()
        .find(|(s, ..)| *s == store.scheme())
        .map(|(.., r)| r.clone())
        .expect("just filled")
}

fn match_key(readable: &str) -> &str {
    readable
        .split_once(" › ")
        .map_or(readable, |(_, rest)| rest)
}

pub fn switch(ctx: &Ctx, args: &[&str]) -> Res<()> {
    let usage = "usage: vp store switch <SCHEME> [--map NAME=REF]... [--dry-run]";
    let (to, rest) = args.split_first().ok_or(usage)?;
    let to = by_scheme(to).ok_or(format!("unknown store {to}"))?;
    let label = to
        .configured()
        .ok_or(format!("{} is not connected on this broker", to.name()))?;
    let (mut maps, mut dry) = (vec![], false);
    let mut it = rest.iter();
    while let Some(f) = it.next() {
        match *f {
            "--dry-run" => dry = true,
            "--map" => {
                let (n, r) = it.next().and_then(|m| m.split_once('=')).ok_or(usage)?;
                to.check_reference(r)?;
                maps.push((n.to_string(), r.to_string()));
            }
            _ => return Err(usage.into()),
        }
    }
    let target = to.list()?;
    let owned = crate::oauth::owned_secrets(ctx)?;
    let mut secrets = ctx.secrets()?;
    let (mut moves, mut missing) = (vec![], vec![]);
    for s in secrets.iter_mut().filter(|s| !owned.contains(&s.name)) {
        let (signing, underlying) = if crate::signing::is_source(&s.source) {
            let (scheme, reference) = s.source.split_once(':').expect("signing source");
            (format!("{scheme}:"), reference)
        } else {
            (String::new(), s.source.as_str())
        };
        let Some((from, r)) = of_source(underlying) else {
            continue;
        };
        if from.scheme() == to.scheme() {
            continue;
        }
        let new = match maps.iter().find(|(n, _)| *n == s.name) {
            Some((_, r)) => Some(r.clone()),
            None => {
                let (item, field) = from.split_field(r).map_or((r, None), |(i, f)| (i, Some(f)));
                let key = cached_list(from)
                    .ok()
                    .and_then(|l| l.into_iter().find(|(x, _)| x == item));
                let key = key.map(|(_, n)| field.map_or(n.clone(), |f| format!("{n} › {f}")));
                key.and_then(|k| {
                    let k = match_key(&k);
                    target
                        .iter()
                        .find(|(_, n)| match_key(n) == k)
                        .map(|(x, _)| x.clone())
                        .or_else(|| {
                            let (head, f) = k.rsplit_once(" › ")?;
                            let x = target.iter().find(|(_, n)| match_key(n) == head)?;
                            to.join_field(&x.0, f).filter(|r| to.read(r).is_ok())
                        })
                })
            }
        };
        match new {
            Some(new) => {
                crate::oauth::refuse_owned_field(ctx, &s.name, &source(to, &new))?;
                moves.push(format!(
                    "secret {}: {} -> {}",
                    s.name,
                    shown(from, r),
                    shown(to, &new)
                ));
                s.source = signing + &source(to, &new);
            }
            None => missing.push(format!("{} ({})", s.name, shown(from, r))),
        }
    }
    if !missing.is_empty() {
        return Err(format!(
            "{} has no field matching {}. Add them there, or name one with --map NAME=REF (`vp store list {}`). Nothing changed.",
            to.name(),
            missing.join(", "),
            to.scheme()
        ));
    }
    for m in &moves {
        println!("{m}");
    }
    let conns = crate::oauth::pending_moves(ctx, to)?;
    for c in &conns {
        println!(
            "connection {c}: its tokens move into a new {} item",
            to.name()
        );
    }
    if dry {
        println!("dry run: nothing changed");
        return Ok(());
    }
    crate::oauth::move_to(ctx, to)?;
    let fresh = ctx.secrets()?;
    for s in secrets.iter_mut() {
        if let Some(f) = fresh
            .iter()
            .find(|f| f.name == s.name && owned.contains(&s.name))
        {
            s.source = f.source.clone();
        }
    }
    ctx.save_secrets(&secrets)?;
    set_active(ctx, to)?;
    ctx.apply(true).map_err(|e| format!("{e}\nThe old store items are kept until a reload succeeds: run `vp store switch {}` again then, and it deletes them.", to.scheme()))?;
    crate::oauth::collect_old(ctx)?;
    println!(
        "switched to {} ({label}): {} secret(s) and {} connection(s) moved; grants, placeholders and machines are unchanged, and the proxy reloaded",
        to.name(),
        moves.len(),
        conns.len()
    );
    Ok(())
}
