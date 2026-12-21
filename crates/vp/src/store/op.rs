use super::{Key, Store};
use crate::Res;
use crate::oauth::json_str;
use std::io::Write;
use std::process::{Command, Stdio};
use std::thread;

pub const OP_TAG: &str = "vp-oauth";

pub struct OnePassword;

static NEW_VAULT: std::sync::OnceLock<String> = std::sync::OnceLock::new();

fn vault() -> Option<String> {
    NEW_VAULT
        .get()
        .cloned()
        .or_else(|| crate::store::setting("VP_OP_VAULT"))
}

fn tokens_vault() -> Option<String> {
    crate::store::setting("VP_OP_TOKENS_VAULT").or_else(vault)
}

pub fn move_to_vault(new: &str) -> Res<bool> {
    if new.is_empty() || new.contains('/') || new.contains(char::is_control) {
        return Err(format!("invalid vault {new:?}: name it without '/'"));
    }
    let current = vault().unwrap_or_default();
    if current == new {
        return Ok(false);
    }
    if std::env::var_os("VP_OP_VAULT").is_some() {
        return Err(format!(
            "VP_OP_VAULT is {current} in /etc/vp/broker.env, set by the installer: change it with the install line and --store op, then run `vp store switch op` to move everything into {new}"
        ));
    }
    NEW_VAULT
        .set(new.to_string())
        .map_err(|_| "the vault is already chosen")?;
    Ok(true)
}

fn vault_of(reference: &str) -> Option<&str> {
    reference.strip_prefix("op://")?.split('/').next()
}

impl Store for OnePassword {
    fn scheme(&self) -> &'static str {
        "op"
    }
    fn name(&self) -> &'static str {
        "1Password"
    }
    fn configured(&self) -> Option<String> {
        vault()
    }
    fn check(&self) -> Res<()> {
        let vault = vault().ok_or("VP_OP_VAULT is not set")?;
        op(
            &["item", "list", "--vault", &vault, "--format", "json"],
            None,
        )
        .map(drop)
    }
    fn list(&self) -> Res<Vec<(String, String)>> {
        references(&vault().ok_or("VP_OP_VAULT is not set")?)
    }
    fn keys(&self) -> Res<Vec<Key>> {
        fields_in(&items(&vault().ok_or("VP_OP_VAULT is not set")?)?, true)
    }
    fn places(&self) -> Res<Vec<(String, String)>> {
        let out = op(&["vault", "list", "--format", "json"], None)?;
        let list = crate::tailscale::parse(&out)?;
        let crate::tailscale::Json::Arr(vaults) = list else {
            return Err("`op vault list` printed no list".into());
        };
        Ok(vaults
            .iter()
            .filter_map(|v| v.get("name").and_then(crate::tailscale::Json::str))
            .map(|n| (n.to_string(), n.to_string()))
            .collect())
    }
    fn elsewhere<'a>(&self, reference: &'a str) -> Option<&'a str> {
        let place = vault_of(reference)?;
        (!vault().is_some_and(|v| v.eq_ignore_ascii_case(place))).then_some(place)
    }
    fn owned_elsewhere(&self, item: &str) -> bool {
        vault_of(item)
            .is_some_and(|place| !tokens_vault().is_some_and(|v| v.eq_ignore_ascii_case(place)))
    }
    fn list_place(&self, place: &str) -> Res<Vec<(String, String)>> {
        references(place)
    }
    fn check_reference(&self, reference: &str) -> Res<()> {
        if reference.starts_with("op://") && reference.len() > 5 {
            Ok(())
        } else {
            Err(format!(
                "a 1Password reference looks like op://vault/item/field, not {reference:?}"
            ))
        }
    }
    fn source_yaml(&self, reference: &str, indent: &str) -> Res<String> {
        Ok(format!(
            "type: 1password\n{indent}secret_ref: {}",
            crate::q(reference)
        ))
    }
    fn read(&self, reference: &str) -> Res<String> {
        op(&["read", "--no-newline", reference], None)
    }
    fn create_owned(
        &self,
        container: Option<&str>,
        conn: &str,
        fields: &[(&str, &str)],
    ) -> Res<String> {
        let vault = match container {
            Some(v) => v.to_string(),
            None => tokens_vault().ok_or("vp keeps OAuth tokens in 1Password: set OP_SERVICE_ACCOUNT_TOKEN to a service account that can write VP_OP_TOKENS_VAULT, else VP_OP_VAULT (or pass --vault)")?,
        };
        if vault.contains('/') {
            return Err(format!("invalid vault {vault:?}: name it without '/'"));
        }
        let out = op(
            &["item", "create", "--vault", &vault, "--format", "json"],
            Some(&item_template(conn, fields)),
        )?;
        let j = crate::tailscale::parse(&out)?;
        let id = j
            .get("id")
            .and_then(|v| v.str())
            .filter(|id| !id.is_empty() && !id.contains(['/', '\t', '\n']))
            .ok_or("`op item create` printed no item ID")?;
        Ok(format!("op://{vault}/{id}"))
    }
    fn update_owned(
        &self,
        item: &str,
        conn: &str,
        fields: &[(&str, &str)],
        _previous: Option<&str>,
    ) -> Res<()> {
        let (vault, id) = split(item)?;
        op(
            &["item", "edit", id, "--vault", vault, "--format", "json"],
            Some(&item_template(conn, fields)),
        )
        .map(drop)
    }
    fn describe_owned(&self, item: &str) -> String {
        format!(
            "1Password item {}",
            item.strip_prefix("op://").unwrap_or(item)
        )
    }
    fn delete_owned(&self, item: &str) -> Res<()> {
        let (vault, id) = split(item)?;
        op(&["item", "delete", id, "--vault", vault], None).map(drop)
    }
    fn item<'a>(&self, reference: &'a str) -> &'a str {
        let Some(path) = reference.strip_prefix("op://") else {
            return reference;
        };
        match path.match_indices('/').nth(1) {
            Some((end, _)) => &reference[..5 + end],
            None => reference,
        }
    }
    fn website(&self, item: &str) -> Res<Option<String>> {
        let (vault, id) = split(item)?;
        let got = op(
            &["item", "get", id, "--vault", vault, "--format", "json"],
            None,
        )?;
        let parsed = parse_all(&got)?;
        let Some(Json::Arr(urls)) = parsed.first().and_then(|i| i.get("urls")) else {
            return Ok(None);
        };
        Ok(urls.iter().find_map(|u| match u.get("href") {
            Some(Json::Str(h)) => Some(h.clone()),
            _ => None,
        }))
    }
}

fn split(item: &str) -> Res<(&str, &str)> {
    item.strip_prefix("op://")
        .and_then(|r| r.split_once('/'))
        .ok_or(format!("not a 1Password item: {item}"))
}

fn item_template(conn: &str, fields: &[(&str, &str)]) -> String {
    let mut out: Vec<String> = fields
        .iter()
        .map(|(id, v)| {
            format!(
                r#"{{"id":{0},"label":{0},"type":"CONCEALED","value":{1}}}"#,
                json_str(id),
                json_str(v)
            )
        })
        .collect();
    let note = format!(
        "Written by vp (vault proxy) for its OAuth connection {conn}. vp serve replaces the tokens when they near expiry and grants read the credential field only. Don't edit it; `vp connect rm {conn}` deletes it."
    );
    out.push(format!(r#"{{"id":"notesPlain","label":"notesPlain","type":"STRING","purpose":"NOTES","value":{}}}"#, json_str(&note)));
    format!(
        r#"{{"title":{},"category":"API_CREDENTIAL","tags":["{OP_TAG}"],"fields":[{}]}}"#,
        json_str(&format!("vp-oauth-{conn}")),
        out.join(",")
    )
}

fn items(vault: &str) -> Res<String> {
    let list = op(
        &["item", "list", "--vault", vault, "--format", "json"],
        None,
    )?;
    if parse_all(&list)?
        .iter()
        .all(|v| matches!(v, Json::Arr(a) if a.is_empty()))
    {
        return Ok(String::new());
    }
    op(
        &["item", "get", "-", "--vault", vault, "--format", "json"],
        Some(&list),
    )
}

fn references(vault: &str) -> Res<Vec<(String, String)>> {
    references_in(&items(vault)?)
}

pub(crate) fn references_in(items: &str) -> Res<Vec<(String, String)>> {
    Ok(fields_in(items, false)?
        .into_iter()
        .map(|k| (k.reference, k.readable))
        .collect())
}

fn fields_in(items: &str, keys: bool) -> Res<Vec<Key>> {
    let mut refs = vec![];
    for item in parse_all(items)?.iter().flat_map(|v| {
        if let Json::Arr(a) = v {
            a.iter().collect()
        } else {
            vec![v]
        }
    }) {
        let Some(Json::Arr(fields)) = item.get("fields") else {
            continue;
        };
        if matches!(item.get("tags"), Some(Json::Arr(t)) if t.iter().any(|t| matches!(t, Json::Str(s) if s == OP_TAG)))
        {
            continue;
        }
        let text = |v: Option<&Json>| match v {
            Some(Json::Str(s)) => s
                .chars()
                .map(|c| if c.is_control() { ' ' } else { c })
                .collect(),
            _ => String::new(),
        };
        let item_name = [
            text(item.get("vault").and_then(|v| v.get("name"))),
            text(item.get("title")),
        ];
        for f in fields {
            if keys && matches!(f.get("purpose"), Some(Json::Str(p)) if p == "NOTES") {
                continue;
            }
            let date = matches!(f.get("type"), Some(Json::Str(t)) if t == "DATE");
            let set = matches!(f.get("value"), Some(Json::Str(v)) if !v.is_empty() && !(date && v == "0"));
            if let (Some(Json::Str(r)), true) = (f.get("reference"), set)
                && !r.contains(['\t', '\n', '\r'])
            {
                let section = text(f.get("section").and_then(|s| s.get("label")));
                let parts = item_name
                    .iter()
                    .cloned()
                    .chain([section, text(f.get("label"))]);
                let id = [
                    item.get("id"),
                    f.get("section").and_then(|s| s.get("id")),
                    f.get("id"),
                ]
                .map(&text);
                let id = if id[0].is_empty() || id[2].is_empty() {
                    r.clone()
                } else {
                    id.join("/")
                };
                refs.push(Key {
                    reference: r.clone(),
                    readable: parts
                        .filter(|p| !p.is_empty())
                        .collect::<Vec<_>>()
                        .join(" › "),
                    id,
                    entry: item_name[1].clone(),
                });
            }
        }
    }
    refs.sort_by(|a, b| (&a.reference, &a.readable).cmp(&(&b.reference, &b.readable)));
    refs.dedup_by(|a, b| a.reference == b.reference && a.readable == b.readable);
    Ok(refs)
}

pub fn op(args: &[&str], stdin: Option<&str>) -> Res<String> {
    let bin = std::env::var("VP_OP").unwrap_or_else(|_| "op".into());
    let mut child = Command::new(&bin)
        .args(args)
        .envs(crate::store::saved_env())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| {
            crate::store::cli_error(
                &bin,
                "1Password",
                "install the 1Password CLI, https://developer.1password.com/docs/cli/get-started/",
                e,
            )
        })?;
    let input = stdin.unwrap_or("").to_string();
    let mut pipe = child.stdin.take();
    let writer = thread::spawn(move || pipe.as_mut().map(|p| p.write_all(input.as_bytes())));
    let out = child
        .wait_with_output()
        .map_err(|e| format!("{bin}: {e}"))?;
    writer.join().ok();
    if !out.status.success() {
        return Err(format!(
            "`{bin} {}` failed: {}",
            args[..2].join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    String::from_utf8(out.stdout).map_err(|_| format!("{bin}: output is not UTF-8"))
}

pub(crate) enum Json {
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
    Other,
}

impl Json {
    fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Obj(o) => o.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
}

pub(crate) fn parse_all(s: &str) -> Res<Vec<Json>> {
    let mut p = Parser {
        s: s.as_bytes(),
        i: 0,
    };
    let mut out = vec![];
    loop {
        p.ws();
        if p.i == p.s.len() {
            return Ok(out);
        }
        out.push(p.value()?);
    }
}

struct Parser<'a> {
    s: &'a [u8],
    i: usize,
}

impl Parser<'_> {
    fn ws(&mut self) {
        while self.s.get(self.i).is_some_and(u8::is_ascii_whitespace) {
            self.i += 1;
        }
    }

    fn eat(&mut self, c: u8) -> bool {
        self.ws();
        let hit = self.s.get(self.i) == Some(&c);
        self.i += usize::from(hit);
        hit
    }

    fn expect(&mut self, c: u8) -> Res<()> {
        if self.eat(c) {
            Ok(())
        } else {
            Err(format!(
                "op output: expected '{}' at byte {}",
                c as char, self.i
            ))
        }
    }

    fn value(&mut self) -> Res<Json> {
        self.ws();
        match self.s.get(self.i) {
            Some(b'{') => {
                self.i += 1;
                let mut o = vec![];
                if self.eat(b'}') {
                    return Ok(Json::Obj(o));
                }
                loop {
                    self.ws();
                    let k = self.string()?;
                    self.expect(b':')?;
                    o.push((k, self.value()?));
                    if !self.eat(b',') {
                        self.expect(b'}')?;
                        return Ok(Json::Obj(o));
                    }
                }
            }
            Some(b'[') => {
                self.i += 1;
                let mut a = vec![];
                if self.eat(b']') {
                    return Ok(Json::Arr(a));
                }
                loop {
                    a.push(self.value()?);
                    if !self.eat(b',') {
                        self.expect(b']')?;
                        return Ok(Json::Arr(a));
                    }
                }
            }
            Some(b'"') => self.string().map(Json::Str),
            Some(_) => {
                let start = self.i;
                while self
                    .s
                    .get(self.i)
                    .is_some_and(|c| c.is_ascii_alphanumeric() || b"+-.".contains(c))
                {
                    self.i += 1;
                }
                let lit = std::str::from_utf8(&self.s[start..self.i]).unwrap_or("");
                if matches!(lit, "true" | "false" | "null") || lit.parse::<f64>().is_ok() {
                    Ok(Json::Other)
                } else {
                    Err(format!("op output: unexpected input at byte {start}"))
                }
            }
            None => Err("op output: unexpected end".into()),
        }
    }

    fn string(&mut self) -> Res<String> {
        if self.s.get(self.i) != Some(&b'"') {
            return Err(format!("op output: expected a string at byte {}", self.i));
        }
        self.i += 1;
        let mut out = String::new();
        loop {
            let start = self.i;
            while self
                .s
                .get(self.i)
                .is_some_and(|c| *c != b'"' && *c != b'\\')
            {
                self.i += 1;
            }
            out += std::str::from_utf8(&self.s[start..self.i])
                .map_err(|_| "op output: invalid UTF-8")?;
            match self.s.get(self.i) {
                Some(b'"') => {
                    self.i += 1;
                    return Ok(out);
                }
                Some(_) => {
                    let c = *self.s.get(self.i + 1).ok_or("op output: unexpected end")?;
                    self.i += 2;
                    match c {
                        b'n' => out.push('\n'),
                        b't' => out.push('\t'),
                        b'r' => out.push('\r'),
                        b'b' => out.push('\u{8}'),
                        b'f' => out.push('\u{c}'),
                        b'u' => {
                            let mut cp = self.hex4()?;
                            if (0xD800..0xDC00).contains(&cp)
                                && self.s.get(self.i..self.i + 2) == Some(b"\\u")
                            {
                                self.i += 2;
                                cp = 0x10000
                                    + ((cp - 0xD800) << 10)
                                    + (self.hex4()?.wrapping_sub(0xDC00) & 0x3FF);
                            }
                            out.push(char::from_u32(cp).unwrap_or('\u{FFFD}'));
                        }
                        c => out.push(c as char),
                    }
                }
                None => return Err("op output: unterminated string".into()),
            }
        }
    }

    fn hex4(&mut self) -> Res<u32> {
        let h = self
            .s
            .get(self.i..self.i + 4)
            .and_then(|h| std::str::from_utf8(h).ok())
            .and_then(|h| u32::from_str_radix(h, 16).ok());
        self.i += 4;
        h.ok_or("op output: bad \\u escape".into())
    }
}
