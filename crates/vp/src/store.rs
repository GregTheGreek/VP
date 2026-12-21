pub mod aws;
pub mod bws;
#[cfg(feature = "fake-store")]
pub mod fake;
pub mod op;
pub mod vault;

use crate::{Ctx, Res, write_private};
use std::time::{Duration, Instant};

pub struct Key {
    pub reference: String,
    pub readable: String,
    pub id: String,
    pub entry: String,
}

pub trait Store: Sync {
    fn scheme(&self) -> &'static str;
    fn name(&self) -> &'static str;
    fn configured(&self) -> Option<String>;
    fn check(&self) -> Res<()>;
    fn list(&self) -> Res<Vec<(String, String)>>;
    fn elsewhere<'a>(&self, _reference: &'a str) -> Option<&'a str> {
        None
    }
    fn list_place(&self, _place: &str) -> Res<Vec<(String, String)>> {
        self.list()
    }
    fn check_reference(&self, reference: &str) -> Res<()> {
        if reference.is_empty() {
            Err(format!("an empty {} reference", self.name()))
        } else {
            Ok(())
        }
    }
    fn source_yaml(&self, reference: &str, indent: &str) -> Res<String>;
    fn read(&self, reference: &str) -> Res<String>;
    fn keys(&self) -> Res<Vec<Key>> {
        Ok(self
            .list()?
            .into_iter()
            .map(|(r, readable)| {
                let parts: Vec<&str> = readable.split(" › ").collect();
                let field = self.item(&r) != r || r.contains('#');
                let end = parts.len() - usize::from(field && parts.len() > 2);
                Key {
                    entry: parts[1.min(parts.len() - 1)..end].join(" / "),
                    id: r.clone(),
                    reference: r,
                    readable,
                }
            })
            .collect())
    }
    fn switchable(&self) -> bool {
        true
    }
    fn places(&self) -> Res<Vec<(String, String)>> {
        Ok(vec![])
    }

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
    fn owned_elsewhere(&self, item: &str) -> bool {
        self.elsewhere(item).is_some()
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
    fn item<'a>(&self, reference: &'a str) -> &'a str {
        self.split_field(reference)
            .map_or(reference, |(item, _)| item)
    }
    fn website(&self, _item: &str) -> Res<Option<String>> {
        Ok(None)
    }
}

pub fn item_of(source: &str) -> Option<(&'static dyn Store, &str)> {
    let (st, r) = of_source(crate::signing::credential_source(source))?;
    let item = st.item(r);
    (item != r).then_some((st, item))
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

pub fn place_setting(scheme: &str) -> Option<&'static str> {
    match scheme {
        "op" => Some("VP_OP_VAULT"),
        "bws" => Some("VP_BWS_PROJECT"),
        "vault" => Some("VP_VAULT_MOUNT"),
        "aws" => Some("VP_AWS_SM_REGION"),
        _ => None,
    }
}

const TOKENS_SETTINGS: &[(&str, &str)] = &[
    ("op", "VP_OP_TOKENS_VAULT"),
    ("bws", "VP_BWS_TOKENS_PROJECT"),
];

pub fn tokens_setting(scheme: &str) -> Option<&'static str> {
    TOKENS_SETTINGS
        .iter()
        .find(|(s, _)| *s == scheme)
        .map(|(_, k)| *k)
}

pub fn places_cli(scheme: &str) -> Res<()> {
    let st = by_scheme(scheme).ok_or(format!("unknown store {scheme}"))?;
    for (value, label) in st.places()? {
        println!("{value}\t{label}");
    }
    Ok(())
}

pub fn settings_file() -> std::path::PathBuf {
    Ctx::from_env().state.join("setup").join("stores.env")
}

pub fn saved_settings() -> Vec<(String, String)> {
    let known = |k: &str| {
        SETTINGS.iter().any(|(_, keys)| keys.contains(&k))
            || TOKENS_SETTINGS.iter().any(|(_, t)| *t == k)
    };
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
        #[cfg(feature = "fake-store")]
        &fake::A,
        #[cfg(feature = "fake-store")]
        &fake::B,
        #[cfg(feature = "fake-store")]
        &fake::FIXTURES,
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

pub fn settled(st: &dyn Store, reference: &str, to: &dyn Store) -> bool {
    st.scheme() == to.scheme() && to.elsewhere(reference).is_none()
}

pub fn owned_settled(st: &dyn Store, item: &str, to: &dyn Store) -> bool {
    st.scheme() == to.scheme() && !to.owned_elsewhere(item)
}

pub fn save_setting(key: &str, value: &str) -> Res<()> {
    let mut lines: Vec<String> = saved_settings()
        .into_iter()
        .filter(|(k, _)| k != key)
        .map(|(k, v)| format!("{k}={v}"))
        .collect();
    lines.push(format!("{key}={value}"));
    write_private(&settings_file(), &(lines.join("\n") + "\n"))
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

const IMPORTING: &str = "import";
const IMPORTED: &str = "imported";
const LISTED: &str = "listed";
const MISSING: &str = "missing";

fn lines_of(ctx: &Ctx, file: &str) -> Vec<String> {
    std::fs::read_to_string(ctx.state.join(file))
        .unwrap_or_default()
        .lines()
        .filter(|l| !l.is_empty())
        .map(str::to_string)
        .collect()
}

fn write_lines(ctx: &Ctx, file: &str, lines: &[String]) -> Res<()> {
    if lines_of(ctx, file) == lines {
        return Ok(());
    }
    write_private(
        &ctx.state.join(file),
        &lines.iter().map(|l| format!("{l}\n")).collect::<String>(),
    )
}

pub fn importing(ctx: &Ctx) -> Vec<&'static dyn Store> {
    let on = lines_of(ctx, IMPORTING);
    all()
        .into_iter()
        .filter(|s| on.iter().any(|o| o == s.scheme()))
        .collect()
}

pub fn set_importing(ctx: &Ctx, store: &dyn Store, on: bool) -> Res<()> {
    let mut schemes: Vec<String> = lines_of(ctx, IMPORTING)
        .into_iter()
        .filter(|s| s != store.scheme())
        .collect();
    if on {
        schemes.push(store.scheme().to_string());
    }
    write_private(
        &ctx.state.join(IMPORTING),
        &schemes.iter().map(|s| format!("{s}\n")).collect::<String>(),
    )
}

fn import_name(readable: &str) -> String {
    let parts: Vec<&str> = readable.split(" › ").collect();
    let kept = if parts.len() > 1 {
        &parts[1..]
    } else {
        &parts[..]
    };
    let mut name = String::new();
    for c in kept.join(" ").chars() {
        if c.is_ascii_alphanumeric() {
            name.push(c.to_ascii_lowercase());
        } else if !name.ends_with('-') {
            name.push('-');
        }
    }
    let name = name.trim_matches('-');
    if name.is_empty() {
        "secret".into()
    } else {
        name.to_string()
    }
}

#[derive(Default)]
pub struct Synced {
    pub added: Vec<String>,
    pub followed: Vec<String>,
    pub followed_entry: Vec<String>,
    pub missing: Vec<String>,
    pub removed: Vec<String>,
}

impl Synced {
    fn changes(&self, store: &dyn Store) -> Vec<String> {
        let name = store.name();
        let mut out: Vec<String> = self
            .followed
            .iter()
            .map(|f| format!("secret {f}: renamed in {name}, followed"))
            .collect();
        out.extend(self.followed_entry.iter().cloned());
        out.extend(self.missing.iter().map(|s| {
            format!("secret {s}: gone from {name}; kept, marked missing, while grants use it")
        }));
        out.extend(
            self.removed
                .iter()
                .map(|s| format!("secret {s}: gone from {name}, and no grant uses it; removed")),
        );
        out
    }
}

pub fn missing(ctx: &Ctx) -> Vec<(String, u64)> {
    lines_of(ctx, MISSING)
        .iter()
        .filter_map(|l| l.split_once('\t'))
        .map(|(n, t)| (n.to_string(), t.parse().unwrap_or(0)))
        .collect()
}

pub fn entry_of(source: &str) -> String {
    let src = crate::signing::credential_source(source);
    match of_source(src) {
        Some((st, r)) => {
            let item = st.item(r);
            let item = if item == r {
                r.split_once('#').map_or(r, |(i, _)| i)
            } else {
                item
            };
            self::source(st, item)
        }
        None => src.to_string(),
    }
}

pub fn entry_titles(ctx: &Ctx) -> Vec<(String, String)> {
    lines_of(ctx, LISTED)
        .iter()
        .filter_map(|l| {
            let r: Vec<&str> = l.split('\t').collect();
            (r.len() == 5 && !r[4].is_empty()).then(|| (entry_of(r[2]), r[4].to_string()))
        })
        .collect()
}

pub fn unmark(ctx: &Ctx, secret: &str) -> Res<()> {
    let marks: Vec<String> = lines_of(ctx, MISSING)
        .into_iter()
        .filter(|l| l.split('\t').next() != Some(secret))
        .collect();
    write_lines(ctx, MISSING, &marks)
}

pub fn missing_note(ctx: &Ctx, secret: &str) -> Option<String> {
    missing(ctx).iter().any(|(n, _)| n == secret).then(|| {
        let from = ctx
            .secrets()
            .ok()
            .and_then(|all| {
                let s = all.into_iter().find(|s| s.name == secret)?;
                let (st, _) = of_source(crate::signing::credential_source(&s.source))?;
                Some(st.name())
            })
            .unwrap_or("its store");
        format!(
            "secret {secret} is gone from {from}: its grants fail until it is back there; once no grant uses it, vp removes it"
        )
    })
}

fn sync_removed(
    ctx: &Ctx,
    store: &dyn Store,
    keys: &[Key],
    done: &mut Vec<String>,
    synced: &mut Synced,
) -> Res<bool> {
    let label = store.configured().unwrap_or_default().replace('\t', " ");
    let rows: Vec<Vec<String>> = lines_of(ctx, LISTED)
        .iter()
        .map(|l| l.split('\t').map(str::to_string).collect())
        .filter(|r: &Vec<String>| r.len() >= 4)
        .collect();
    let seen_before = rows.iter().any(|r| r[0] == store.scheme());
    let before: Vec<(String, String)> = if seen_before {
        rows.iter()
            .filter(|r| r[0] == store.scheme() && r[1] == label)
            .map(|r| (r[2].clone(), r[3].clone()))
            .collect()
    } else {
        done.iter()
            .filter(|s| {
                of_source(s).is_some_and(|(st, r)| {
                    st.scheme() == store.scheme() && st.elsewhere(r).is_none()
                })
            })
            .map(|s| (s.clone(), s.clone()))
            .collect()
    };
    let now_listed: Vec<(String, &str)> = keys
        .iter()
        .map(|k| (source(store, &k.reference), k.id.as_str()))
        .collect();
    let listed = |src: &str| now_listed.iter().any(|(s, _)| s == src);
    let owned = crate::oauth::owned_secrets(ctx)?;
    let mut secrets = ctx.secrets()?;
    let mut marks = missing(ctx);
    let mut followed = vec![];
    for (src, id) in before.iter().filter(|(s, _)| !listed(s)) {
        done.retain(|s| s != src);
        let renamed = now_listed
            .iter()
            .find(|(s, i)| i == id && s != src)
            .map(|(s, _)| s.clone());
        for s in secrets.iter_mut().filter(|s| {
            !owned.contains(&s.name) && crate::signing::credential_source(&s.source) == src
        }) {
            match &renamed {
                Some(new) => {
                    s.source = s.source.replacen(src.as_str(), new, 1);
                    synced.followed.push(format!(
                        "{} ({} -> {})",
                        s.name,
                        shown_source(src),
                        shown_source(new)
                    ));
                    followed.push(s.name.clone());
                    marks.retain(|(n, _)| *n != s.name);
                }
                None if !marks.iter().any(|(n, _)| *n == s.name) => {
                    marks.push((s.name.clone(), crate::now()));
                    synced.missing.push(s.name.clone());
                }
                None => {}
            }
        }
    }
    let now = crate::now();
    let grants = ctx.grants()?;
    let mut gone = vec![];
    marks.retain(|(name, _)| {
        let Some(s) = secrets.iter().find(|s| s.name == *name) else {
            return false;
        };
        let src = crate::signing::credential_source(&s.source);
        if !of_source(src).is_some_and(|(st, _)| st.scheme() == store.scheme()) {
            return true;
        }
        if listed(src) {
            return false;
        }
        if grants.iter().any(|g| g.secret == *name && g.active(now)) {
            return true;
        }
        gone.push(name.clone());
        false
    });
    secrets.retain(|s| !gone.contains(&s.name));
    synced.missing.retain(|n| !gone.contains(n));
    if !gone.is_empty() || !followed.is_empty() {
        ctx.save_secrets(&secrets)?;
    }
    for name in &gone {
        crate::groups::forget_secret(ctx, name)?;
    }
    synced.removed = gone;
    let marks: Vec<String> = marks.iter().map(|(n, t)| format!("{n}\t{t}")).collect();
    write_lines(ctx, MISSING, &marks)?;
    let mut rows: Vec<String> = rows
        .into_iter()
        .filter(|r| r[0] != store.scheme())
        .map(|r| r.join("\t"))
        .collect();
    rows.extend(keys.iter().map(|k| {
        format!(
            "{}\t{label}\t{}\t{}\t{}",
            store.scheme(),
            source(store, &k.reference),
            k.id,
            k.entry.replace('\t', " ")
        )
    }));
    write_lines(ctx, LISTED, &rows)?;
    if followed
        .iter()
        .any(|n| grants.iter().any(|g| g.secret == *n && g.active(now)))
    {
        ctx.apply(true)?;
    }
    Ok(seen_before)
}

fn shown_source(src: &str) -> String {
    of_source(src).map_or(src.to_string(), |(st, r)| shown(st, r))
}

pub fn import(ctx: &Ctx, store: &dyn Store) -> Res<Synced> {
    let keys = store.keys()?;
    let _lock = ctx.lock()?;
    let mut done = lines_of(ctx, IMPORTED);
    let mut synced = Synced::default();
    let seen_before = sync_removed(ctx, store, &keys, &mut done, &mut synced)?;
    let keys: Vec<(String, String)> = keys
        .into_iter()
        .map(|k| (k.reference, k.readable))
        .collect();
    let secrets = ctx.secrets()?;
    let mut names: Vec<String> = secrets.iter().map(|s| s.name.clone()).collect();
    let mut added = vec![];
    for (reference, readable) in keys {
        let src = source(store, &reference);
        if done.contains(&src) {
            continue;
        }
        if secrets
            .iter()
            .any(|s| crate::signing::credential_source(&s.source) == src)
        {
            done.push(src);
            continue;
        }
        let base = import_name(&readable);
        let name = (1..)
            .map(|n| {
                if n == 1 {
                    base.clone()
                } else {
                    format!("{base}-{n}")
                }
            })
            .find(|n| !names.contains(n))
            .expect("a free name");
        match crate::add_secret(ctx, &name, &src) {
            Ok(name) => {
                names.push(name.clone());
                added.push(name);
                done.push(src);
            }
            Err(e) => eprintln!(
                "vp: importing {} from {}: {e}",
                shown(store, &reference),
                store.name()
            ),
        }
    }
    write_lines(ctx, IMPORTED, &done)?;
    let before = ctx.grants()?.len();
    for name in added.iter().filter(|_| seen_before) {
        match crate::follow_entry(ctx, name) {
            Ok(lines) => synced.followed_entry.extend(lines),
            Err(e) => synced.followed_entry.push(format!(
                "{name}: giving it to its entry's machines failed: {e}"
            )),
        }
    }
    if ctx.grants()?.len() != before {
        ctx.apply(true)?;
    }
    synced.added = added;
    Ok(synced)
}

pub fn import_cli(ctx: &Ctx, args: &[&str]) -> Res<()> {
    let usage = "usage: vp store import <SCHEME> [off]";
    let (scheme, on) = match args {
        [s] => (*s, true),
        [s, "off"] => (*s, false),
        _ => return Err(usage.into()),
    };
    let st = by_scheme(scheme).ok_or(format!("unknown store {scheme}"))?;
    if !on {
        let _lock = ctx.lock()?;
        set_importing(ctx, st, false)?;
        println!(
            "{}: no longer imported; the secrets already imported stay",
            st.name()
        );
        return Ok(());
    }
    st.configured()
        .ok_or(format!("{} is not connected on this broker", st.name()))?;
    {
        let _lock = ctx.lock()?;
        set_importing(ctx, st, true)?;
    }
    let synced = import(ctx, st)?;
    println!(
        "{}: {} key(s) imported{}; vp serve syncs it every minute",
        st.name(),
        synced.added.len(),
        if synced.added.is_empty() {
            String::new()
        } else {
            format!(" ({})", synced.added.join(", "))
        }
    );
    for line in synced.changes(st) {
        println!("{line}");
    }
    Ok(())
}

pub fn import_all(ctx: &Ctx) {
    for st in importing(ctx) {
        if st.configured().is_none() {
            continue;
        }
        match import(ctx, st) {
            Ok(synced) => {
                if !synced.added.is_empty() {
                    eprintln!(
                        "vp serve: imported {} from {}",
                        synced.added.join(", "),
                        st.name()
                    );
                }
                for line in synced.changes(st) {
                    eprintln!("vp serve: {line}");
                }
            }
            Err(e) => eprintln!("vp serve: importing from {}: {e}", st.name()),
        }
    }
}

fn named(target: &[(String, String)], name: &str) -> Option<String> {
    let same = |n: &str| n.eq_ignore_ascii_case(name);
    let whole = target.iter().find(|(_, n)| same(match_key(n)));
    let fields: Vec<_> = target
        .iter()
        .filter(|(_, n)| {
            match_key(n)
                .rsplit_once(" › ")
                .is_some_and(|(h, _)| same(h))
        })
        .collect();
    whole
        .or(match fields[..] {
            [one] => Some(one),
            _ => None,
        })
        .map(|(r, _)| r.clone())
}

fn match_key(readable: &str) -> &str {
    readable
        .split_once(" › ")
        .map_or(readable, |(_, rest)| rest)
}

pub fn switch(ctx: &Ctx, args: &[&str]) -> Res<()> {
    let usage = "usage: vp store switch <SCHEME> [--vault VAULT] [--map NAME=REF]... [--dry-run]";
    let (to, rest) = args.split_first().ok_or(usage)?;
    let to = by_scheme(to).ok_or(format!("unknown store {to}"))?;
    let (mut maps, mut dry, mut vault) = (vec![], false, None);
    let mut it = rest.iter();
    while let Some(f) = it.next() {
        match *f {
            "--dry-run" => dry = true,
            "--vault" if to.scheme() == "op" => {
                let v = it.next().ok_or(usage)?;
                vault = op::move_to_vault(v)?.then_some(*v);
            }
            "--map" => {
                let (n, r) = it.next().and_then(|m| m.split_once('=')).ok_or(usage)?;
                to.check_reference(r)?;
                maps.push((n.to_string(), r.to_string()));
            }
            _ => return Err(usage.into()),
        }
    }
    let label = to
        .configured()
        .ok_or(format!("{} is not connected on this broker", to.name()))?;
    let target = to.list()?;
    let mut places: Vec<(String, Vec<(String, String)>)> = vec![];
    let owned = crate::oauth::owned_secrets(ctx)?;
    let mut secrets = ctx.secrets()?;
    let (mut moves, mut missing, mut local) = (vec![], vec![], vec![]);
    for s in secrets.iter_mut().filter(|s| !owned.contains(&s.name)) {
        let (signing, underlying) = if crate::signing::is_source(&s.source) {
            let (scheme, reference) = s.source.split_once(':').expect("signing source");
            (format!("{scheme}:"), reference)
        } else {
            (String::new(), s.source.as_str())
        };
        if matches!(underlying.split_once(':'), Some(("file" | "env", _))) {
            let new = maps
                .iter()
                .find(|(n, _)| *n == s.name)
                .map(|(_, r)| r.clone())
                .or_else(|| named(&target, &s.name));
            match new {
                Some(new) => {
                    crate::oauth::refuse_owned_field(ctx, &s.name, &source(to, &new))?;
                    moves.push(format!(
                        "secret {}: {underlying} (on this broker) -> {}",
                        s.name,
                        shown(to, &new)
                    ));
                    local.push((s.name.clone(), underlying.to_string()));
                    s.source = signing + &source(to, &new);
                }
                None => missing.push(format!("{} (kept on this broker)", s.name)),
            }
            continue;
        }
        let Some((from, r)) = of_source(underlying) else {
            continue;
        };
        if settled(from, r, to) || !from.switchable() {
            continue;
        }
        let new = match maps.iter().find(|(n, _)| *n == s.name) {
            Some((_, r)) => Some(r.clone()),
            None => {
                let (item, field) = from.split_field(r).map_or((r, None), |(i, f)| (i, Some(f)));
                let listing = match from.elsewhere(r) {
                    Some(place) => {
                        if !places.iter().any(|(p, _)| p == place) {
                            let l = from.list_place(place).map_err(|e| format!("{} can't list {place}, where secret {} is, to match it by name: {e}\nName its new field with --map {}=REF. Nothing changed.", from.name(), s.name, s.name))?;
                            places.push((place.to_string(), l));
                        }
                        places
                            .iter()
                            .find(|(p, _)| p == place)
                            .map(|(_, l)| l.clone())
                    }
                    None => cached_list(from).ok(),
                };
                let key = listing.and_then(|l| l.into_iter().find(|(x, _)| x == item));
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
            "{} ({label}) has no field matching {}. Add them there (a key kept on this broker goes in an item named like its secret, with one field), or name one with --map NAME=REF (`vp store list {}`). Nothing changed.",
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
    if let Some(v) = vault {
        save_setting("VP_OP_VAULT", v)?;
    }
    ctx.apply(true).map_err(|e| format!("{e}\nThe old store items are kept until a reload succeeds: run `vp store switch {}` again then, and it deletes them.", to.scheme()))?;
    crate::oauth::collect_old(ctx)?;
    for (name, old) in &local {
        crate::secret::forget(ctx, name, old)?;
    }
    println!(
        "switched to {} ({label}): {} secret(s) and {} connection(s) moved; grants, placeholders and machines are unchanged, and the proxy reloaded",
        to.name(),
        moves.len(),
        conns.len()
    );
    Ok(())
}
