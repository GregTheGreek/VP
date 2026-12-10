use crate::presets::{self, PRESETS, SAVED};
use crate::tailscale::{self, Json};
use crate::{Ctx, Res};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Read;
use std::process::{Command, Stdio};

const USAGE: &str = "usage: vp preset from-openapi <FILE | https://URL> [--name NAME] [--var VAR] [--host HOST] [--allow GROUP]... [--save]
       vp preset rm <NAME>";
const MAX_DOCUMENT: u64 = 64 << 20;
const MAX_OPERATIONS: usize = 20_000;
const METHODS: &[&str] = &["get", "head", "post", "put", "patch", "delete"];
const ADMIN_WORDS: &[&str] = &[
    "admin",
    "admins",
    "administration",
    "billing",
    "member",
    "members",
    "membership",
    "memberships",
    "collaborator",
    "collaborators",
    "invitation",
    "invitations",
    "invite",
    "invites",
    "key",
    "keys",
    "apikey",
    "apikeys",
    "token",
    "tokens",
    "hook",
    "hooks",
    "webhook",
    "webhooks",
    "secret",
    "secrets",
    "permission",
    "permissions",
    "role",
    "roles",
    "sso",
    "scim",
    "saml",
    "oauth",
    "authorization",
    "authorizations",
    "credential",
    "credentials",
    "audit",
    "payout",
    "payouts",
    "transfer",
    "transfers",
    "refund",
    "refunds",
    "protection",
    "variable",
    "variables",
    "env",
    "envs",
    "dotenv",
];

fn is_admin(word: &str) -> bool {
    ADMIN_WORDS.contains(&word) || ["key", "token", "secret"].iter().any(|w| word.contains(w))
}

pub fn preset(ctx: &Ctx, args: &[&str]) -> Res<()> {
    match args {
        ["from-openapi", source, rest @ ..] => from_openapi(ctx, source, rest),
        ["rm", name] => {
            let path = ctx
                .state
                .join(SAVED)
                .join(presets::saved_name(name).ok_or(format!("no saved preset {name}"))?);
            fs::remove_file(&path).map_err(|e| format!("no saved preset {name}: {e}"))?;
            let _ = fs::remove_dir(ctx.state.join(SAVED));
            println!(
                "removed saved preset {name}; grants made from it keep their rules until revoked"
            );
            Ok(())
        }
        _ => Err(USAGE.into()),
    }
}

pub struct Options<'a> {
    pub host: Option<&'a str>,
    pub name: Option<&'a str>,
    pub var: Option<&'a str>,
    pub allow: Vec<&'a str>,
    pub source: &'a str,
}

fn from_openapi(ctx: &Ctx, source: &str, rest: &[&str]) -> Res<()> {
    let mut o = Options {
        host: None,
        name: None,
        var: None,
        allow: vec![],
        source,
    };
    let mut save = false;
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        if *flag == "--save" {
            save = true;
            continue;
        }
        let val = *it.next().ok_or(format!("{flag} needs a value\n{USAGE}"))?;
        match *flag {
            "--name" => o.name = Some(val),
            "--var" => o.var = Some(val),
            "--host" => o.host = Some(val),
            "--allow" => o.allow.push(val),
            _ => return Err(format!("unknown flag {flag}\n{USAGE}")),
        }
    }
    let doc = read_source(source)?;
    let out = generate(&doc, &o)?;
    for note in &out.notes {
        eprintln!("vp: {note}");
    }
    print!("{}", out.text);
    if !save {
        eprintln!(
            "vp: printed only; --save keeps it as provider {} for vp grant --provider",
            out.name
        );
        return Ok(());
    }
    let saved = presets::parse_saved(&out.name, &out.text)?;
    let dir = ctx.state.join(SAVED);
    fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    vp_machine::write_private(&dir.join(&saved.name), &out.text)?;
    eprintln!(
        "vp: saved provider {0}; grant it with vp grant SECRET --machine NAME --provider {0}",
        saved.name
    );
    Ok(())
}

fn read_source(source: &str) -> Res<String> {
    let mut raw = vec![];
    if source.starts_with("https://") {
        let mut child = Command::new("curl")
            .args([
                "-sS",
                "--fail",
                "-L",
                "--proto",
                "=https",
                "--proto-redir",
                "=https",
                "--max-time",
                "120",
            ])
            .args(["--max-filesize", &MAX_DOCUMENT.to_string(), "--", source])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("running curl: {e}"))?;
        child
            .stdout
            .take()
            .expect("piped")
            .take(MAX_DOCUMENT + 1)
            .read_to_end(&mut raw)
            .map_err(|e| format!("{source}: {e}"))?;
        if raw.len() as u64 > MAX_DOCUMENT {
            let _ = child.kill();
        }
        let out = child.wait_with_output().map_err(|e| format!("curl: {e}"))?;
        if raw.len() as u64 <= MAX_DOCUMENT && !out.status.success() {
            return Err(format!(
                "{source}: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
    } else if source.contains("://") {
        return Err(format!("{source}: only https:// URLs, or a file"));
    } else {
        fs::File::open(source)
            .and_then(|f| f.take(MAX_DOCUMENT + 1).read_to_end(&mut raw))
            .map_err(|e| format!("{source}: {e}"))?;
    }
    if raw.len() as u64 > MAX_DOCUMENT {
        return Err(format!("{source}: larger than {} MiB", MAX_DOCUMENT >> 20));
    }
    String::from_utf8(raw).map_err(|_| format!("{source}: not UTF-8"))
}

pub struct Generated {
    pub name: String,
    pub text: String,
    pub notes: Vec<String>,
}

pub fn generate(doc: &str, o: &Options) -> Res<Generated> {
    if !doc.trim_start().starts_with('{') {
        return Err("not a JSON document: vp reads OpenAPI as JSON only. Convert YAML outside vp first, such as with yq -o=json . spec.yaml > spec.json".into());
    }
    let doc = tailscale::parse(doc)?;
    let swagger2 = doc.get("swagger").and_then(Json::str) == Some("2.0");
    if !swagger2
        && !doc
            .get("openapi")
            .and_then(Json::str)
            .is_some_and(|v| v.starts_with("3."))
    {
        return Err(
            "not an OpenAPI 3 or Swagger 2.0 document (no openapi or swagger version)".into(),
        );
    }
    let (host, base) = server(&doc, swagger2)?;
    let host = match o.host {
        Some(h) => crate::clean("host", h).map_err(|e| format!("--host: {e}"))?,
        None if internal(&host) => {
            return Err(format!(
                "the document's server {host} is a loopback, private or link-local address; name the host you mean with --host"
            ));
        }
        None => host,
    };
    let header = auth_header(&doc, swagger2)?;
    let name = match o.name {
        Some(n) => n.to_string(),
        None => host
            .split(':')
            .next()
            .unwrap_or("")
            .rsplit('.')
            .nth(1)
            .unwrap_or("")
            .to_string(),
    };
    if presets::saved_name(&name).is_none() {
        return Err(format!(
            "preset name {name:?}: lowercase letters, digits and -, starting with a letter; name it with --name"
        ));
    }
    if PRESETS.iter().any(|p| p.name == name) {
        return Err(format!(
            "{name} is a built-in preset; name this one with --name"
        ));
    }
    let var = o.var.map_or_else(
        || format!("{}_API_KEY", name.to_uppercase().replace('-', "_")),
        String::from,
    );
    if let Some(problem) = vp_machine::var_problem(&var) {
        return Err(format!("--var {var}: {problem}"));
    }
    let docs = if o.source.starts_with("https://")
        && !o.source.contains(char::is_whitespace)
        && !o.source.contains(char::is_control)
    {
        o.source.to_string()
    } else {
        "openapi-file".to_string()
    };
    let Some(Json::Obj(paths)) = doc.get("paths") else {
        return Err("the document has no paths".into());
    };
    let mut groups: BTreeMap<(String, String), BTreeSet<String>> = BTreeMap::new();
    let (mut skipped, mut operations) = (vec![], 0);
    for (raw, item) in paths {
        let Json::Obj(ops) = item else { continue };
        let pattern = match pattern(&base, raw) {
            Ok(p) => p,
            Err(why) => {
                skipped.push(format!("{raw:?} ({why})"));
                continue;
            }
        };
        for (method, op) in ops.iter().filter(|(m, _)| METHODS.contains(&m.as_str())) {
            operations += 1;
            if operations > MAX_OPERATIONS {
                return Err(format!("more than {MAX_OPERATIONS} operations"));
            }
            let tag = match op.get("tags") {
                Some(Json::Arr(t)) => t.first().and_then(Json::str).unwrap_or(""),
                _ => "",
            };
            let literal = raw.split('/').filter(|s| !s.is_empty() && !s.contains('{'));
            let topic = literal.clone().find(|s| !is_version(s));
            let mut group = slug(tag);
            if group.is_empty() {
                group = topic.map(slug).unwrap_or_default();
            }
            if group.is_empty() {
                group = "root".into();
            }
            let admin = words(tag)
                .chain(literal.flat_map(words))
                .any(|w| is_admin(&w));
            let method = method.to_uppercase();
            let (label, methods) = match (admin, method.as_str()) {
                (true, _) => (format!("{group}/admin"), method),
                (false, "DELETE") => (format!("{group}/delete"), method),
                (false, "GET" | "HEAD") => (group, "GET,HEAD".to_string()),
                (false, _) => (group, method),
            };
            groups
                .entry((label, methods))
                .or_default()
                .insert(pattern.clone());
        }
    }
    let labels: BTreeSet<&str> = groups.keys().map(|(l, _)| l.as_str()).collect();
    if let Some(unknown) = o.allow.iter().find(|a| !labels.contains(**a)) {
        return Err(format!(
            "--allow {unknown}: no such group; the groups are {}",
            labels.into_iter().collect::<Vec<_>>().join(", ")
        ));
    }
    let mut text = format!("preset {name}\nhost {host}\nheader {header}\nvar {var}\ndocs {docs}\n");
    let (allowed, listed): (Vec<_>, Vec<_>) = groups.iter().partition(|((label, methods), _)| {
        methods == "GET,HEAD" && !label.contains('/') || o.allow.contains(&label.as_str())
    });
    let line = |kind: &str, label: &str, methods: &str, paths: &[&String]| {
        format!(
            "{kind} {label} {methods} {}\n",
            paths
                .iter()
                .map(|p| p.as_str())
                .collect::<Vec<_>>()
                .join(",")
        )
    };
    let (mut rules, mut picks, mut overlapping) = (String::new(), String::new(), vec![]);
    for ((label, methods), paths) in &allowed {
        let (kept, dropped): (Vec<&String>, Vec<&String>) = paths.iter().partition(|p| {
            !listed
                .iter()
                .any(|((_, m), qs)| shares_method(methods, m) && qs.iter().any(|q| overlaps(p, q)))
        });
        if !kept.is_empty() {
            rules += &line("rule", label, methods, &kept);
        }
        if !dropped.is_empty() {
            picks += &line("pick", &format!("{label}/overlap"), methods, &dropped);
            overlapping.extend(dropped);
        }
    }
    for ((label, methods), paths) in &listed {
        picks += &line("pick", label, methods, &paths.iter().collect::<Vec<_>>());
    }
    let offered: BTreeSet<&str> = listed.iter().map(|((l, _), _)| l.as_str()).collect();
    text += &rules;
    text += &picks;
    let mut notes = vec![];
    if !overlapping.is_empty() {
        notes.push(format!(
            "left out {} allowed path(s) that also match a listed one, since the proxy has no deny rules (pick lines GROUP/overlap; edit the file to allow one): {}",
            overlapping.len(),
            overlapping.iter().take(5).map(|p| p.as_str()).collect::<Vec<_>>().join(", ")
        ));
    }
    if !skipped.is_empty() {
        notes.push(format!(
            "left out {} path(s) vp can't match exactly: {}",
            skipped.len(),
            skipped
                .iter()
                .take(5)
                .cloned()
                .collect::<Vec<_>>()
                .join(", ")
        ));
    }
    if !offered.is_empty() {
        notes.push(format!(
            "not allowed (pick lines): {}; allow a group with --allow GROUP",
            offered.into_iter().collect::<Vec<_>>().join(", ")
        ));
    }
    Ok(Generated { name, text, notes })
}

pub(crate) fn internal(host: &str) -> bool {
    let name = host.split(':').next().unwrap_or("").to_ascii_lowercase();
    if ["localhost", "local", "internal", "home.arpa"]
        .iter()
        .any(|s| name == *s || name.ends_with(&format!(".{s}")))
        || !name.contains('.')
    {
        return true;
    }
    let numeric = name
        .bytes()
        .all(|b| b.is_ascii_hexdigit() || b == b'.' || b == b'x');
    match name.parse::<std::net::Ipv4Addr>() {
        Ok(ip) => {
            let [a, b, ..] = ip.octets();
            ip.is_loopback()
                || ip.is_private()
                || ip.is_link_local()
                || ip.is_unspecified()
                || ip.is_broadcast()
                || a == 0
                || (a == 100 && (64..128).contains(&b))
        }
        Err(_) => numeric && name.ends_with(|c: char| c.is_ascii_digit()),
    }
}

fn shares_method(a: &str, b: &str) -> bool {
    a.split(',').any(|m| b.split(',').any(|n| m == n))
}

pub fn overlaps(a: &str, b: &str) -> bool {
    let split = |p: &str| -> (Vec<Vec<char>>, bool) {
        let (base, sub) = p.strip_suffix("/*").map_or((p, false), |b| (b, true));
        (base.split('/').map(|s| s.chars().collect()).collect(), sub)
    };
    let ((x, xsub), (y, ysub)) = (split(a), split(b));
    let lengths_meet =
        x.len() == y.len() || (xsub && y.len() >= x.len()) || (ysub && x.len() >= y.len());
    lengths_meet
        && x.iter()
            .zip(&y)
            .all(|(s, t)| s.is_empty() == t.is_empty() && segments_meet(s, t))
}

fn segments_meet(a: &[char], b: &[char]) -> bool {
    let mut seen = vec![None; (a.len() + 1) * (b.len() + 1)];
    fn go(a: &[char], b: &[char], i: usize, j: usize, seen: &mut Vec<Option<bool>>) -> bool {
        let key = i * (b.len() + 1) + j;
        if let Some(v) = seen[key] {
            return v;
        }
        let v = (i == a.len() && j == b.len())
            || (i < a.len() && a[i] == '*' && go(a, b, i + 1, j, seen))
            || (j < b.len() && b[j] == '*' && go(a, b, i, j + 1, seen))
            || (i < a.len()
                && j < b.len()
                && match (a[i], b[j]) {
                    ('*', '*') => false,
                    ('*', _) => go(a, b, i, j + 1, seen),
                    (_, '*') => go(a, b, i + 1, j, seen),
                    (x, y) => (x == '?' || y == '?' || x == y) && go(a, b, i + 1, j + 1, seen),
                });
        seen[key] = Some(v);
        v
    }
    go(a, b, 0, 0, &mut seen)
}

fn server(doc: &Json, swagger2: bool) -> Res<(String, String)> {
    let url = if swagger2 {
        let schemes: Vec<&str> = match doc.get("schemes") {
            Some(Json::Arr(s)) => s.iter().filter_map(Json::str).collect(),
            _ => vec![],
        };
        if !schemes.is_empty() && !schemes.contains(&"https") {
            return Err("the API isn't served over https".into());
        }
        let host = doc
            .get("host")
            .and_then(Json::str)
            .ok_or("the document names no host")?;
        format!(
            "https://{host}{}",
            doc.get("basePath").and_then(Json::str).unwrap_or("")
        )
    } else {
        let first = match doc.get("servers") {
            Some(Json::Arr(s)) => s.first(),
            _ => None,
        };
        let first = first.ok_or("the document names no server")?;
        let mut url = first
            .get("url")
            .and_then(Json::str)
            .ok_or("the first server has no url")?
            .to_string();
        if let Some(Json::Obj(vars)) = first.get("variables") {
            for (k, v) in vars {
                let default = v
                    .get("default")
                    .and_then(Json::str)
                    .ok_or(format!("server variable {k} has no default"))?;
                url = url.replace(&format!("{{{k}}}"), default);
            }
        }
        url
    };
    let rest = url.strip_prefix("https://").ok_or(format!(
        "server {url:?}: vp swaps only into https APIs with an absolute URL"
    ))?;
    let (host, base) = rest.split_once('/').map_or((rest, ""), |(h, b)| (h, b));
    let host = host.to_ascii_lowercase();
    let host = host.strip_suffix(":443").unwrap_or(&host).to_string();
    crate::clean("host", &host).map_err(|e| format!("server {url:?}: {e}"))?;
    let base = format!("/{}", base.trim_end_matches('/'));
    let base = base.trim_end_matches('/').to_string();
    if !base.is_empty() && pattern("", &base).map_err(|e| format!("server {url:?}: {e}"))? != base {
        return Err(format!(
            "server {url:?}: a base path vp can't match exactly"
        ));
    }
    Ok((host, base))
}

fn auth_header(doc: &Json, swagger2: bool) -> Res<String> {
    let schemes = if swagger2 {
        doc.get("securityDefinitions")
    } else {
        doc.get("components").and_then(|c| c.get("securitySchemes"))
    };
    let Some(Json::Obj(schemes)) = schemes else {
        return Ok("Authorization".into());
    };
    let wanted = match doc.get("security") {
        Some(Json::Arr(reqs)) => reqs.iter().find_map(|r| match r {
            Json::Obj(kv) => kv.first().map(|(k, _)| k.as_str()),
            _ => None,
        }),
        _ => None,
    };
    let Some((name, scheme)) = schemes
        .iter()
        .find(|(k, _)| Some(k.as_str()) == wanted)
        .or(schemes.first())
    else {
        return Ok("Authorization".into());
    };
    match scheme.get("type").and_then(Json::str) {
        Some("apiKey") => match scheme.get("in").and_then(Json::str) {
            Some("header") => {
                let h = scheme.get("name").and_then(Json::str).unwrap_or("");
                crate::clean("header", h).map_err(|e| format!("security scheme {name}: {e}"))
            }
            other => Err(format!(
                "security scheme {name} sends the key in the {}, and vp swaps only headers",
                other.unwrap_or("unknown place")
            )),
        },
        _ => Ok("Authorization".into()),
    }
}

fn pattern(base: &str, raw: &str) -> Result<String, String> {
    if !raw.starts_with('/') || raw.len() > 512 {
        return Err("not a path".into());
    }
    let mut out = String::from(base);
    let segments: Vec<&str> = raw[1..].split('/').collect();
    for (i, seg) in segments.iter().enumerate() {
        if seg.is_empty() && i + 1 != segments.len() || *seg == "." || *seg == ".." {
            return Err("an empty or dot segment".into());
        }
        let mut s = String::new();
        let mut rest = *seg;
        while let Some((lit, after)) = rest.split_once('{') {
            let (var, after) = after.split_once('}').ok_or("an unclosed {")?;
            if var.is_empty() || var.contains('{') {
                return Err("a template vp can't match".into());
            }
            s += &literal(lit)?;
            s.push('*');
            rest = after;
        }
        if rest.contains('}') {
            return Err("a stray }".into());
        }
        s += &literal(rest)?;
        if s == "*" {
            s = "?*".into();
        }
        out.push('/');
        out += &s;
    }
    Ok(out)
}

fn literal(s: &str) -> Result<String, String> {
    let ok = s
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b"-._~!$&'()+=:@%".contains(&b));
    if !ok {
        return Err("a character outside a plain path".into());
    }
    Ok(s.to_string())
}

fn words(s: &str) -> impl Iterator<Item = String> + '_ {
    let mut spaced = String::new();
    let mut prev_lower = false;
    for c in s.chars() {
        if c.is_ascii_uppercase() && prev_lower {
            spaced.push(' ');
        }
        prev_lower = c.is_ascii_lowercase() || c.is_ascii_digit();
        spaced.push(if c.is_ascii_alphanumeric() {
            c.to_ascii_lowercase()
        } else {
            ' '
        });
    }
    spaced
        .split(' ')
        .filter(|w| !w.is_empty())
        .map(String::from)
        .collect::<Vec<_>>()
        .into_iter()
}

fn is_version(s: &str) -> bool {
    let v = s
        .strip_prefix('v')
        .unwrap_or(s)
        .trim_end_matches(|c: char| c.is_ascii_lowercase());
    s == "api"
        || !v.is_empty()
            && v.bytes()
                .all(|b| b.is_ascii_digit() || b == b'-' || b == b'.')
}

fn slug(s: &str) -> String {
    let w: Vec<String> = words(s).collect();
    let mut out = w.join("-");
    out.truncate(40);
    out.trim_end_matches('-').to_string()
}
