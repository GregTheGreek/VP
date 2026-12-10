use crate::store::{self, Store, aws, bws, op, vault};
use crate::tailscale::Json;
use std::collections::BTreeSet;
use std::process::Command;
use vp_machine::json::json_str;
use vp_machine::run::Mode;

const SECRET: &str = "ZZ-dummy-secret-ZZ";

pub fn run(data: &[u8]) {
    static TARGET: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    match TARGET
        .get_or_init(|| {
            std::env::var("VP_FUZZ")
                .expect("set VP_FUZZ to refs, listings, json, http, names or openapi")
        })
        .as_str()
    {
        "refs" => refs(data),
        "listings" => listings(data),
        "json" => json(data),
        "http" => http(data),
        "names" => names(data),
        "openapi" => openapi(data),
        t => panic!("unknown VP_FUZZ target {t}"),
    }
}

fn refs(data: &[u8]) {
    let Ok(r) = std::str::from_utf8(data) else {
        return;
    };
    for st in store::all() {
        if st.check_reference(r).is_err() {
            continue;
        }
        if let Ok(y) = st.source_yaml(r, "  ") {
            yaml_safe(&y);
        }
        assert!(store::names(&store::source(st, r), st, r));
        if let Some((item, field)) = st.split_field(r) {
            assert_eq!(
                st.join_field(item, field).as_deref(),
                Some(r),
                "{} split/join",
                st.scheme()
            );
        }
    }
}

fn yaml_safe(y: &str) {
    let printable = |c: char| matches!(c, '\t' | '\n' | ' '..='~' | '\u{85}' | '\u{a0}'..='\u{d7ff}' | '\u{e000}'..='\u{fffd}' | '\u{10000}'..);
    assert!(
        y.chars().all(printable),
        "a character YAML forbids in {y:?}"
    );
    let (mut max_indent, mut needs_child) = (2, false);
    for (i, line) in y.lines().enumerate() {
        let indent = line.len() - line.trim_start_matches(' ').len();
        assert!(
            if i == 0 {
                indent == 0
            } else {
                indent >= 2 && indent % 2 == 0 && indent <= max_indent
            },
            "bad indentation in {line:?}"
        );
        assert!(
            !needs_child || indent == max_indent,
            "empty mapping before {line:?}"
        );
        let (key, value) = line[indent..]
            .split_once(':')
            .unwrap_or_else(|| panic!("no key in {line:?}"));
        assert!(
            key.bytes().all(|b| b.is_ascii_lowercase() || b == b'_'),
            "key {key:?}"
        );
        needs_child = value.is_empty();
        max_indent = if needs_child {
            indent + 2
        } else {
            indent.max(2)
        };
        if needs_child {
            continue;
        }
        let value = value
            .strip_prefix(' ')
            .unwrap_or_else(|| panic!("no value separator in {line:?}"));
        if value.starts_with('"') {
            let mut esc = false;
            for (j, c) in value.char_indices().skip(1) {
                match (esc, c) {
                    (true, _) => esc = false,
                    (false, '\\') => esc = true,
                    (false, '"') => assert_eq!(j, value.len() - 1, "quote inside {value:?}"),
                    _ => {}
                }
            }
            assert!(
                value.len() > 1 && value.ends_with('"') && !esc,
                "unterminated {value:?}"
            );
        } else {
            assert!(
                value
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_'),
                "bare value {value:?}"
            );
        }
    }
    assert!(!needs_child, "empty trailing mapping in {y:?}");
}

struct Gen<'a>(&'a [u8]);

impl Gen<'_> {
    fn byte(&mut self) -> u8 {
        let (b, rest) = self.0.split_first().map_or((0, &[][..]), |(b, r)| (*b, r));
        self.0 = rest;
        b
    }
    fn text(&mut self) -> String {
        const A: &[&str] = &[
            "a", "b", "/", "#", "_", " ", "-", ".", "\"", "\\", "\t", "\n", "›", "é", "✨", "{",
            "}", ":", ",", "0", "\u{1}", "op://", "%2F",
        ];
        (0..self.byte() % 8)
            .map(|_| A[self.byte() as usize % A.len()])
            .collect()
    }
    fn secret(&mut self) -> String {
        format!("{SECRET}{}", self.text())
    }
}

fn no_secret(what: &str, out: &str) {
    assert!(!out.contains(SECRET), "{what} shows the secret: {out:?}");
}

fn checked(what: &str, r: Result<Vec<(String, String)>, String>) {
    match r {
        Ok(refs) => refs
            .iter()
            .for_each(|(a, b)| no_secret(what, &format!("{a}\t{b}"))),
        Err(e) => no_secret(what, &e),
    }
}

fn listings(data: &[u8]) {
    let mut g = Gen(data);
    let n = g.byte() % 5;
    let cut = g.byte() as usize;
    let mut docs: Vec<(&str, String)> = vec![];

    let items: Vec<String> = (0..n)
        .map(|_| {
            let fields: Vec<String> = (0..g.byte() % 4)
                .map(|_| {
                    let (label, section, value) = (g.text(), g.text(), g.secret());
                    let kind = if g.byte() % 3 == 0 { "DATE" } else { "CONCEALED" };
                    format!(
                        r#"{{"id":{},"label":{},"type":"{kind}","value":{},"reference":{},"section":{{"label":{}}}}}"#,
                        json_str(&label), json_str(&label), json_str(&value), json_str(&format!("op://v/{}/{label}", g.text())), json_str(&section)
                    )
                })
                .collect();
            let tags = if g.byte() % 4 == 0 { r#"["vp-oauth"]"# } else { "[]" };
            format!(r#"{{"title":{},"tags":{tags},"vault":{{"name":{}}},"fields":[{}]}}"#, json_str(&g.text()), json_str(&g.text()), fields.join(","))
        })
        .collect();
    docs.push(("op", items.join("\n")));

    let secrets: Vec<String> = (0..n)
        .map(|i| {
            let id = format!("b1a2c3d4-000{i}-4a5b-8c6d-7e8f9a0b1c2d");
            format!(
                r#"{{"id":"{id}","key":{},"note":{},"value":{}}}"#,
                json_str(&g.text()),
                json_str(&g.text()),
                json_str(&g.secret())
            )
        })
        .collect();
    docs.push(("bws", format!("[{}]", secrets.join(","))));

    let names: Vec<String> = (0..n).map(|_| g.text()).collect();
    let listed: Vec<String> = names
        .iter()
        .map(|nm| format!(r#"{{"Name":{},"Tags":[]}}"#, json_str(nm)))
        .collect();
    docs.push((
        "aws-names",
        format!(r#"{{"SecretList":[{}]}}"#, listed.join(",")),
    ));
    let values: Vec<String> = names
        .iter()
        .map(|nm| {
            let s = if g.byte() % 2 == 0 {
                g.secret()
            } else {
                let kv: Vec<String> = (0..g.byte() % 3)
                    .map(|_| format!("{}:{}", json_str(&g.text()), json_str(&g.secret())))
                    .collect();
                format!("{{{}}}", kv.join(","))
            };
            format!(
                r#"{{"Name":{},"SecretString":{}}}"#,
                json_str(nm),
                json_str(&s)
            )
        })
        .collect();
    docs.push((
        "aws",
        format!(r#"{{"SecretValues":[{}]}}"#, values.join(",")),
    ));

    let kv: Vec<String> = (0..n)
        .map(|_| format!("{}:{}", json_str(&g.text()), json_str(&g.secret())))
        .collect();
    docs.push((
        "vault",
        format!(
            r#"{{"data":{{"data":{{{}}},"metadata":{{"version":{}}}}}}}"#,
            kv.join(","),
            g.byte()
        ),
    ));
    let keys: Vec<String> = (0..n).map(|_| json_str(&g.text())).collect();
    docs.push((
        "vault-list",
        format!(r#"{{"data":{{"keys":[{}]}}}}"#, keys.join(",")),
    ));

    let status = [200, 200, 404, 403, 500][g.byte() as usize % 5];
    let field = g.text();
    for (what, doc) in &docs {
        let mut cuts = vec![doc.as_str()];
        if let Some((i, _)) = doc.char_indices().nth(cut % (doc.chars().count() + 1)) {
            cuts.push(&doc[..i]);
        }
        for d in cuts {
            match *what {
                "op" => checked("op listing", op::references_in(d, false)),
                "bws" => checked("bws listing", bws::references_in("p", d)),
                "aws-names" => checked(
                    "aws names",
                    aws::names_in(d).map(|v| v.into_iter().map(|n| (n, String::new())).collect()),
                ),
                "aws" => checked("aws listing", aws::references_in("r", d)),
                "vault-list" => checked(
                    "vault list",
                    vault::keys_in(status, d, "m", "")
                        .map(|v| v.into_iter().map(|k| (k, String::new())).collect()),
                ),
                _ => match vault::data_in(status, d, "m", "p") {
                    Ok((data, _)) => {
                        if let Err(e) = vault::field_of(&data, "m/p", &field) {
                            no_secret("vault field error", &e);
                        }
                    }
                    Err(e) => no_secret("vault read error", &e),
                },
            }
        }
    }
}

fn json(data: &[u8]) {
    let Ok(s) = std::str::from_utf8(data) else {
        return;
    };
    let _ = crate::tailscale::parse(s);
    let _ = op::parse_all(s);
    let _ = vp_machine::json::Json::parse(s);
    let lit = json_str(s);
    assert!(
        matches!(crate::tailscale::parse(&lit), Ok(Json::Str(x)) if x == s),
        "tailscale::parse {lit}"
    );
    assert!(
        matches!(op::parse_all(&lit).as_deref(), Ok([op::Json::Str(x)]) if x == s),
        "op::parse_all {lit}"
    );
    assert!(
        matches!(vp_machine::json::Json::parse(&lit), Some(vp_machine::json::Json::Str(x)) if x == s),
        "machine json {lit}"
    );
    let raw = format!("\"{s}\"");
    if let (Ok(Json::Str(a)), Ok([op::Json::Str(b)]), Some(vp_machine::json::Json::Str(c))) = (
        crate::tailscale::parse(&raw),
        op::parse_all(&raw).as_deref(),
        vp_machine::json::Json::parse(&raw),
    ) {
        assert!(
            a == *b && *b == c,
            "parsers disagree on {raw:?}: {a:?} {b:?} {c:?}"
        );
    }
}

fn http(data: &[u8]) {
    let Ok(s) = std::str::from_utf8(data) else {
        return;
    };
    let _ = crate::presented_token(s);
    let _ = crate::base64_decode(s);
    let _ = crate::ui::form(s);
    let _ = crate::parse_ttl(s);
    let (a, b) = s.split_once('\u{0}').unwrap_or((s, ""));
    let _ = crate::decode_rules(a, b);
    let tok: String = s.chars().filter(|c| c.is_ascii_graphic()).collect();
    if !tok.is_empty() {
        assert_eq!(
            crate::presented_token(&format!(
                "GET / HTTP/1.1\r\nAuthorization: Bearer {tok}\r\n\r\n"
            ))
            .as_deref(),
            Some(tok.as_str())
        );
    }
}

fn names(data: &[u8]) {
    let Some((&sel, rest)) = data.split_first() else {
        return;
    };
    let Ok(s) = std::str::from_utf8(rest) else {
        return;
    };
    if sel % 2 == 0 {
        var_name(s)
    } else {
        placeholder(s, sel % 4 == 3)
    }
}

fn exports(shell: &str, name: &str) -> bool {
    !name.contains('=')
        && Command::new(shell)
            .args([
                "-c",
                r#"export "$0=v" 2>/dev/null && exec /usr/bin/env"#,
                name,
            ])
            .output()
            .is_ok_and(|o| {
                o.status.success()
                    && o.stdout
                        .split(|b| *b == b'\n')
                        .any(|l| l == format!("{name}=v").as_bytes())
            })
}

fn var_name(s: &str) {
    if s.contains('\0') || s.len() > 140 {
        return;
    }
    let ok = vp_machine::var_problem(s).is_none();
    let exported = exports("bash", s) && exports("sh", s);
    assert!(
        !ok || exported,
        "vp accepts {s:?}, which a shell does not export"
    );
    let vp_own =
        vp_machine::RUN_VARS.contains(&s) || s.starts_with("VP_") || vp_machine::hijacks(s);
    assert!(
        ok || !exported || vp_own || s.len() > 128,
        "shells export {s:?}, which vp refuses"
    );
    if !ok {
        return;
    }
    let up = s.to_ascii_uppercase();
    let shaped = vp_machine::PASSTHROUGH_NAMES.contains(&up.as_str())
        || ["_KEY", "_TOKEN", "_SECRET", "_PASSWORD"]
            .iter()
            .any(|x| up.len() > x.len() && up.ends_with(x));
    assert_eq!(
        vp_machine::passthrough_problem(s).is_none(),
        shaped,
        "passthrough shape of {s:?}"
    );
    let ph = "ph_0123456789abcdef01234567";
    let body = format!(
        "machine\tm\n{s}\tproxy\t{}\n",
        vp_machine::run::hex(ph.as_bytes())
    );
    let (_, granted, _) = vp_machine::run::parse_env(&body).expect("parses");
    assert!(
        granted.len() == 1 && granted[0].0 == s && granted[0].1 == (Mode::Proxy, ph.to_string()),
        "/v1/env: {granted:?}"
    );
    assert_eq!(
        format!("{s}={ph}").split_once('='),
        Some((s, ph)),
        "vp env line"
    );
}

fn on_record(placeholder: &str) -> crate::Grant {
    crate::Grant {
        id: "g".into(),
        placeholder: placeholder.into(),
        secret: "s".into(),
        var: "V".into(),
        host: "h".into(),
        rules: vec![],
        header: "Authorization".into(),
        expires: 0,
        revoked: 0,
        machine: "m".into(),
        passthrough: false,
        sigv4: false,
        unsafe_name: false,
        until: vec![],
        rate: 0,
        max_requests: 0,
    }
}

fn placeholder(s: &str, sigv4: bool) {
    let mut parts = s.split('\0');
    let p = parts.next().unwrap_or("");
    let others: Vec<crate::Grant> = parts.take(3).map(on_record).collect();
    let none = BTreeSet::new();
    if crate::placeholder_problem(p, sigv4, &others, &none).is_none() {
        let body = if sigv4 {
            p.strip_prefix("AKIAVP")
        } else {
            p.strip_prefix("ph_")
        }
        .expect("prefix");
        let allowed = |c: u8| {
            c.is_ascii_uppercase()
                || c.is_ascii_digit()
                || (!sigv4 && (c.is_ascii_lowercase() || c == b'_' || c == b'-'))
        };
        assert!(
            body.bytes().all(allowed)
                && if sigv4 {
                    body.len() == 14
                } else {
                    (24..=128).contains(&body.len())
                },
            "shape {p:?}"
        );
        for o in &others {
            assert!(
                o.placeholder.is_empty()
                    || !(o.placeholder.contains(p) || p.contains(&o.placeholder)),
                "{p:?} overlaps {:?}",
                o.placeholder
            );
        }
        assert_eq!(
            crate::ui::form(&format!("k={p}")),
            vec![("k".to_string(), p.to_string())],
            "form decoding changes {p:?}"
        );
        assert_eq!(
            crate::q(p),
            format!("\"{p}\""),
            "YAML quoting changes {p:?}"
        );
        assert!(
            sigv4 || crate::base64_decode(p).is_none(),
            "{p:?} decodes as base64"
        );
        let issued: BTreeSet<String> = [crate::sha256_hex(p.as_bytes())].into();
        assert!(
            crate::placeholder_problem(p, sigv4, &[], &issued).is_some(),
            "{p:?} issued twice"
        );
    }
    let r = crate::new_placeholder(sigv4).expect("random");
    assert_eq!(r.len(), if sigv4 { 20 } else { 27 }, "random {r:?}");
}

fn openapi(data: &[u8]) {
    let mut g = Gen(data);
    let mut ops: Vec<(String, String)> = vec![];
    let mut base = None;
    let doc = if g.byte() % 4 == 0 {
        String::from_utf8_lossy(g.0).into_owned()
    } else {
        const SEG: &[&str] = &[
            "v1",
            "{id}",
            "{a}.json",
            "keys",
            "users",
            "x{b}y",
            "..",
            "",
            "hooks",
            "a b",
            "%2F",
            "*",
            "2010-04-01",
            "{",
            "}",
            "variables",
            "apitokens",
            "{id}",
            "repos",
        ];
        const VERB: &[&str] = &[
            "get", "head", "post", "put", "patch", "delete", "options", "trace",
        ];
        let paths: Vec<String> = (0..g.byte() % 8)
            .map(|_| {
                let path: String = (0..g.byte() % 4)
                    .map(|_| format!("/{}", SEG[g.byte() as usize % SEG.len()]))
                    .collect();
                let path = if path.is_empty() { g.text() } else { path };
                let verbs: Vec<String> = (0..g.byte() % 3)
                    .map(|_| {
                        let verb = VERB[g.byte() as usize % VERB.len()];
                        ops.push((path.clone(), verb.to_uppercase()));
                        let tag = if g.byte() % 2 == 0 {
                            format!(r#","tags":[{}]"#, json_str(&g.text()))
                        } else {
                            String::new()
                        };
                        format!(r#"{}:{{"summary":"x"{tag}}}"#, json_str(verb))
                    })
                    .collect();
                format!("{}:{{{}}}", json_str(&path), verbs.join(","))
            })
            .collect();
        let scheme = match g.byte() % 4 {
            0 => format!(
                r#"{{"type":"apiKey","in":"header","name":{}}}"#,
                json_str(&g.text())
            ),
            1 => r#"{"type":"apiKey","in":"query","name":"k"}"#.to_string(),
            2 => r#"{"type":"http","scheme":"bearer"}"#.to_string(),
            _ => "7".to_string(),
        };
        let server = match g.byte() % 4 {
            0 => (String::new(), Some("")),
            1 => ("/v2".to_string(), Some("/v2")),
            2 => ("/api/0/".to_string(), Some("/api/0")),
            _ => (g.text(), None),
        };
        base = server.1;
        format!(
            r#"{{"openapi":"3.0.0","servers":[{{"url":{}}}],"components":{{"securitySchemes":{{"s":{scheme}}}}},"paths":{{{}}}}}"#,
            json_str(&format!("https://api.ex{}.com{}", g.text(), server.0)),
            paths.join(",")
        )
    };
    let o = crate::openapi::Options {
        host: None,
        name: Some("fuzzed"),
        var: None,
        allow: vec![],
        source: "f.json",
    };
    let Ok(out) = crate::openapi::generate(&doc, &o) else {
        return;
    };
    let (mut rules, mut picks) = (vec![], vec![]);
    for line in out.text.lines() {
        if let Some(rule) = line.strip_prefix("rule ") {
            let f: Vec<&str> = rule.split(' ').collect();
            assert_eq!(f.len(), 3, "rule line {line:?}");
            assert!(
                f[1] == "GET,HEAD" && !f[0].contains('/'),
                "without --allow, a rule allows only reads of an ordinary group: {line:?}"
            );
            rules.extend(f[2].split(',').map(|p| (f[1], p)));
        }
        if let Some(pick) = line.strip_prefix("pick ") {
            let f: Vec<&str> = pick.split(' ').collect();
            picks.extend(f[2].split(',').map(|p| (f[1], p)));
        }
        if let Some(paths) = line
            .strip_prefix("rule ")
            .or(line.strip_prefix("pick "))
            .and_then(|r| r.rsplit(' ').next())
        {
            for p in paths.split(',') {
                assert!(crate::clean("path", p).is_ok(), "path {p:?} in {line:?}");
            }
        }
    }
    let shared = |a: &str, b: &str| a.split(',').any(|m| b.split(',').any(|n| m == n));
    for (pm, pick) in &picks {
        let filled = pick.replace("?*", "x").replace('*', "x");
        for (rm, rule) in &rules {
            assert!(
                !(shared(rm, pm) && proxy_matches(rule, &filled)),
                "rule {rule} ({rm}) lets through {filled}, a filled-in listed path ({pm} {pick})\n{}",
                out.text
            );
        }
    }
    for (_, rule) in &rules {
        let deeper = format!("{}/zzz", rule.replace("?*", "x").replace('*', "x"));
        for (_, other) in &rules {
            assert!(
                other.split('/').count() >= deeper.split('/').count()
                    || !proxy_matches(other, &deeper),
                "rule {other} opens {deeper}, a path below the document's {rule}\n{}",
                out.text
            );
        }
    }
    if let Some(base) = base {
        for (path, method) in &ops {
            let filled: String = path
                .split('/')
                .map(|seg| {
                    match seg
                        .split_once('{')
                        .and_then(|(a, b)| Some((a, b.split_once('}')?)))
                    {
                        Some((a, (_, b))) if !b.contains(['{', '}']) => format!("{a}x{b}"),
                        _ => seg.to_string(),
                    }
                })
                .collect::<Vec<_>>()
                .join("/");
            let segs: Vec<&str> = filled.split('/').skip(1).collect();
            let clean = filled.starts_with('/')
                && segs.iter().all(|s| {
                    !s.is_empty()
                        && *s != "."
                        && *s != ".."
                        && s.bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b"-._".contains(&b))
                });
            let admin = segs
                .iter()
                .any(|s| ["keys", "hooks", "variables", "apitokens"].contains(s));
            if !clean || !(admin || !["GET", "HEAD"].contains(&method.as_str())) {
                continue;
            }
            let url = format!("{base}{filled}");
            for (rm, rule) in &rules {
                assert!(
                    !(shared(rm, method) && proxy_matches(rule, &url)),
                    "rule {rule} ({rm}) lets {method} {url} through, an administrative or write call\n{}",
                    out.text
                );
            }
        }
    }
    match crate::presets::parse_saved("fuzzed", &out.text) {
        Ok(s) => {
            assert!(
                s.rules.iter().all(|r| r.methods == ["GET", "HEAD"]),
                "a saved rule allows more than reads"
            );
            let p = crate::Grant {
                rules: s.rules.clone(),
                host: s.host.clone(),
                ..on_record("ph_fuzzfuzzfuzzfuzzfuzzfuzz")
            };
            assert!(crate::rules_yaml(&p, "").is_ok());
        }
        Err(e) => assert!(
            !out.text.contains("\nrule ") && e.contains("allows nothing"),
            "generated preset doesn't read back: {e}\n{}",
            out.text
        ),
    }
}

fn proxy_matches(pattern: &str, path: &str) -> bool {
    fn seg(p: &[u8], s: &[u8]) -> bool {
        match p.split_first() {
            None => s.is_empty(),
            Some((b'*', rest)) => (0..=s.len()).any(|k| seg(rest, &s[k..])),
            Some((b'?', rest)) => !s.is_empty() && seg(rest, &s[1..]),
            Some((c, rest)) => s.first() == Some(c) && seg(rest, &s[1..]),
        }
    }
    let (base, subtree) = pattern
        .strip_suffix("/*")
        .map_or((pattern, false), |b| (b, true));
    let want: Vec<&str> = base.split('/').collect();
    let mut got: Vec<&str> = path.split('/').collect();
    if subtree && got.len() > want.len() {
        got.truncate(want.len());
    }
    got.len() == want.len()
        && want
            .iter()
            .zip(&got)
            .all(|(w, g)| !(g.is_empty() && !w.is_empty()) && seg(w.as_bytes(), g.as_bytes()))
}
