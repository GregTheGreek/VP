use super::{Key, Store};
use crate::Res;
use crate::oauth::json_str;
use crate::tailscale::Json;
use std::io::Write;
use std::process::{Command, Stdio};

const OWNED: &str = "vp-oauth";
const MAX_PATHS: usize = 5000;

pub struct Vault;

impl Store for Vault {
    fn scheme(&self) -> &'static str {
        "vault"
    }
    fn name(&self) -> &'static str {
        "Vault"
    }
    fn configured(&self) -> Option<String> {
        let m = mount()?;
        Some(format!(
            "{} mount {m}",
            crate::store::setting("VAULT_ADDR").unwrap_or_default()
        ))
    }
    fn places(&self) -> Res<Vec<(String, String)>> {
        let (status, body) = call("GET", "sys/internal/ui/mounts", None)?;
        let j = ok(status, &body, "listing the mounts this token can use")?;
        let Some(Json::Obj(mounts)) = j.get("data").and_then(|d| d.get("secret")) else {
            return Ok(vec![]);
        };
        let mut out: Vec<(String, String)> = mounts
            .iter()
            .filter(|(_, m)| {
                m.get("type").and_then(Json::str) == Some("kv")
                    && m.get("options")
                        .and_then(|o| o.get("version"))
                        .and_then(Json::str)
                        == Some("2")
            })
            .map(|(path, _)| path.trim_matches('/').to_string())
            .filter(|p| !p.is_empty())
            .map(|p| (p.clone(), p))
            .collect();
        out.sort();
        Ok(out)
    }
    fn check(&self) -> Res<()> {
        list_dir(&mount().ok_or("VP_VAULT_MOUNT is not set")?, "").map(drop)
    }
    fn list(&self) -> Res<Vec<(String, String)>> {
        let m = mount().ok_or("VP_VAULT_MOUNT is not set")?;
        let (mut out, mut dirs) = (vec![], vec![String::new()]);
        while let Some(dir) = dirs.pop() {
            for key in list_dir(&m, &dir)? {
                let full = format!("{dir}{key}");
                if full == format!("{OWNED}/") || key.contains(['\t', '\n', '\r', '#']) {
                    continue;
                }
                if key.ends_with('/') {
                    dirs.push(full);
                } else {
                    out.push((
                        format!("{m}/{full}"),
                        [m.as_str()]
                            .into_iter()
                            .chain(full.split('/'))
                            .collect::<Vec<_>>()
                            .join(" › "),
                    ));
                }
                if out.len() + dirs.len() > MAX_PATHS {
                    return Err(format!(
                        "more than {MAX_PATHS} paths under {m}; point VP_VAULT_MOUNT at a smaller mount"
                    ));
                }
            }
        }
        out.sort();
        Ok(out)
    }
    fn keys(&self) -> Res<Vec<Key>> {
        let mut out = vec![];
        for (path, readable) in self.list()? {
            let r = parse(&path)?;
            if let (Json::Obj(fields), _) = read_data(&r.mount, &r.path)? {
                for (field, value) in fields {
                    if matches!(value, Json::Str(_)) && !field.contains(['\t', '\n', '\r', '#']) {
                        let key = format!("{path}#{field}");
                        out.push(Key {
                            reference: key.clone(),
                            readable: format!("{readable} › {field}"),
                            id: key,
                            entry: r.path.clone(),
                        });
                    }
                }
            }
        }
        Ok(out)
    }
    fn check_reference(&self, reference: &str) -> Res<()> {
        parse(reference).map(drop)
    }
    fn source_yaml(&self, reference: &str, indent: &str) -> Res<String> {
        let r = parse(reference)?;
        let mut out = format!(
            "type: vault_kv\n{indent}mount: {}\n{indent}path: {}",
            crate::q(&r.mount),
            crate::q(&r.path)
        );
        if let Some(f) = &r.field {
            out += &format!("\n{indent}json_key: {}", crate::q(f));
        }
        Ok(out)
    }
    fn read(&self, reference: &str) -> Res<String> {
        let r = parse(reference)?;
        let field = r.field.ok_or(format!(
            "vault:{reference} names no field; name one: vault:MOUNT/PATH#FIELD"
        ))?;
        let (data, _) = read_data(&r.mount, &r.path)?;
        field_of(&data, reference, &field)
    }
    fn create_owned(
        &self,
        container: Option<&str>,
        conn: &str,
        fields: &[(&str, &str)],
    ) -> Res<String> {
        let m = match container {
            Some(c) => c.trim_matches('/').to_string(),
            None => mount().ok_or("vp keeps OAuth tokens in Vault: set VP_VAULT_MOUNT to a KV v2 mount its token can write (or pass --vault MOUNT)")?,
        };
        let item = format!("{m}/{OWNED}/{conn}-{}", crate::random_hex(4)?);
        write(&item, conn, fields, Some(0))?;
        Ok(item)
    }
    fn update_owned(
        &self,
        item: &str,
        conn: &str,
        fields: &[(&str, &str)],
        previous: Option<&str>,
    ) -> Res<()> {
        let r = parse(item)?;
        let (data, version) = read_data(&r.mount, &r.path)?;
        if let Some(p) = previous
            && field_of(&data, item, "refresh_token").ok().as_deref() != Some(p)
        {
            return Err(format!(
                "{item} no longer holds the refresh token this renewal replaces"
            ));
        }
        write(item, conn, fields, Some(version))
    }
    fn delete_owned(&self, item: &str) -> Res<()> {
        let r = parse(item)?;
        let (status, body) = call("DELETE", &format!("{}/metadata/{}", r.mount, r.path), None)?;
        ok(status, &body, &format!("deleting {item}")).map(drop)
    }
    fn describe_owned(&self, item: &str) -> String {
        format!("Vault secret {item}")
    }
    fn owned_ref(&self, item: &str, field: &str) -> String {
        format!("{item}#{field}")
    }
    fn split_field<'a>(&self, reference: &'a str) -> Option<(&'a str, &'a str)> {
        reference.split_once('#')
    }
    fn join_field(&self, item: &str, field: &str) -> Option<String> {
        let r = format!("{item}#{field}");
        parse(&r).is_ok().then_some(r)
    }
}

struct Ref {
    mount: String,
    path: String,
    field: Option<String>,
}

fn mount() -> Option<String> {
    crate::store::setting("VP_VAULT_MOUNT")
        .map(|m| m.trim_matches('/').to_string())
        .filter(|m| !m.is_empty())
}

fn parse(reference: &str) -> Res<Ref> {
    let bad = || {
        format!(
            "a Vault reference looks like vault:MOUNT/PATH#FIELD (vault:secret/openai#api_key), not {reference:?}"
        )
    };
    let (p, field) = match reference.split_once('#') {
        Some((p, f)) if !f.is_empty() && !f.contains(['#', '\t', '\n', '\r']) => {
            (p, Some(f.to_string()))
        }
        Some(_) => return Err(bad()),
        None => (reference, None),
    };
    if p.starts_with('/')
        || p.ends_with('/')
        || p.contains("//")
        || p.contains(['\t', '\n', '\r', '?', '%'])
        || p.split('/').any(|s| s == "." || s == "..")
    {
        return Err(bad());
    }
    let (mount, path) = match mount().filter(|m| p.starts_with(&format!("{m}/"))) {
        Some(m) => (p[..m.len()].to_string(), p[m.len() + 1..].to_string()),
        None => p
            .split_once('/')
            .map(|(m, r)| (m.to_string(), r.to_string()))
            .ok_or_else(bad)?,
    };
    if path.is_empty() {
        return Err(bad());
    }
    Ok(Ref { mount, path, field })
}

fn list_dir(mount: &str, dir: &str) -> Res<Vec<String>> {
    let (status, body) = call("LIST", &format!("{mount}/metadata/{dir}"), None)?;
    keys_in(status, &body, mount, dir)
}

pub(crate) fn keys_in(status: u16, body: &str, mount: &str, dir: &str) -> Res<Vec<String>> {
    if status == 404 {
        return Ok(vec![]);
    }
    let j = ok(status, body, &format!("listing {mount}/{dir}"))?;
    match j.get("data").and_then(|d| d.get("keys")) {
        Some(Json::Arr(keys)) => Ok(keys
            .iter()
            .filter_map(|k| k.str().map(String::from))
            .collect()),
        _ => Ok(vec![]),
    }
}

fn read_data(mount: &str, path: &str) -> Res<(Json, u64)> {
    let (status, body) = call("GET", &format!("{mount}/data/{path}"), None)?;
    data_in(status, &body, mount, path)
}

pub(crate) fn data_in(status: u16, body: &str, mount: &str, path: &str) -> Res<(Json, u64)> {
    if status == 404 {
        return Err(format!("Vault has no secret {mount}/{path}"));
    }
    let mut j = ok(status, body, &format!("reading {mount}/{path}"))?;
    let version = body
        .rsplit_once("\"metadata\":")
        .and_then(|(_, m)| m.split_once("\"version\":"))
        .and_then(|(_, v)| v.trim_start().split(|c: char| !c.is_ascii_digit()).next())
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let data = take(&mut j, "data").and_then(|mut d| take(&mut d, "data"));
    match data {
        Some(d @ Json::Obj(_)) => Ok((d, version)),
        _ => Err(format!(
            "Vault secret {mount}/{path} has no data (deleted?)"
        )),
    }
}

fn take(j: &mut Json, key: &str) -> Option<Json> {
    match j {
        Json::Obj(kv) => kv
            .iter()
            .position(|(k, _)| k == key)
            .map(|i| kv.swap_remove(i).1),
        _ => None,
    }
}

pub(crate) fn field_of(data: &Json, what: &str, field: &str) -> Res<String> {
    match data.get(field) {
        Some(Json::Str(v)) if !v.is_empty() => Ok(v.clone()),
        Some(_) => Err(format!(
            "Vault secret {what}: field {field} is empty or not a string"
        )),
        None => Err(format!("Vault secret {what} has no field {field}")),
    }
}

fn write(item: &str, conn: &str, fields: &[(&str, &str)], cas: Option<u64>) -> Res<()> {
    let r = parse(item)?;
    let data: Vec<String> = fields
        .iter()
        .filter(|(_, v)| !v.is_empty())
        .map(|(k, v)| format!("{}:{}", json_str(k), json_str(v)))
        .collect();
    let options = cas.map_or(String::new(), |v| format!("\"options\":{{\"cas\":{v}}},"));
    let (status, body) = call(
        "POST",
        &format!("{}/data/{}", r.mount, r.path),
        Some(&format!("{{{options}\"data\":{{{}}}}}", data.join(","))),
    )?;
    ok(status, &body, &format!("writing {item}"))?;
    let note = format!(
        "Written by vp (vault proxy) for its OAuth connection {conn}. vp serve replaces both tokens every few hours; grants read the credential field. Don't edit it; `vp connect rm {conn}` deletes it."
    );
    let meta = format!(
        "{{\"custom_metadata\":{{\"vp\":\"oauth\",\"connection\":{},\"note\":{}}}}}",
        json_str(conn),
        json_str(&note)
    );
    let (status, body) = call(
        "POST",
        &format!("{}/metadata/{}", r.mount, r.path),
        Some(&meta),
    )?;
    ok(status, &body, &format!("marking {item} as vp's")).map(drop)
}

fn ok(status: u16, body: &str, what: &str) -> Res<Json> {
    if (200..300).contains(&status) {
        return if body.trim().is_empty() {
            Ok(Json::Obj(vec![]))
        } else {
            crate::tailscale::parse(body)
        };
    }
    let errors = match crate::tailscale::parse(body)
        .ok()
        .as_ref()
        .and_then(|j| j.get("errors"))
    {
        Some(Json::Arr(e)) => e
            .iter()
            .filter_map(|e| e.str())
            .collect::<Vec<_>>()
            .join("; "),
        _ => String::new(),
    };
    Err(format!(
        "{what}: HTTP {status}{}",
        if errors.is_empty() {
            String::new()
        } else {
            format!(": {errors}")
        }
    ))
}

fn encode(path: &str) -> String {
    path.bytes()
        .map(|b| {
            if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
                (b as char).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect()
}

fn call(method: &str, path: &str, body: Option<&str>) -> Res<(u16, String)> {
    let addr = crate::store::setting("VAULT_ADDR").ok_or("VAULT_ADDR is not set")?;
    let token = crate::store::setting("VAULT_TOKEN").ok_or("VAULT_TOKEN is not set")?;
    let s = |v: &str| {
        format!(
            "\"{}\"",
            v.replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('\n', "\\n")
                .replace('\r', "\\r")
        )
    };
    let mut cfg = format!(
        "url = {}\nrequest = {}\nheader = {}\nsilent\nshow-error\nmax-time = 15\nwrite-out = \"\\n%{{http_code}}\"\n",
        s(&format!(
            "{}/v1/{}",
            addr.trim_end_matches('/'),
            encode(path)
        )),
        s(method),
        s(&format!("X-Vault-Token: {token}"))
    );
    for (var, line) in [("VAULT_NAMESPACE", "header"), ("VAULT_CACERT", "cacert")] {
        if let Some(v) = crate::store::setting(var) {
            let v = if line == "header" {
                format!("X-Vault-Namespace: {v}")
            } else {
                v
            };
            cfg += &format!("{line} = {}\n", s(&v));
        }
    }
    if let Some(b) = body {
        cfg += &format!(
            "header = \"Content-Type: application/json\"\ndata-binary = {}\n",
            s(b)
        );
    }
    let mut child = Command::new("curl")
        .args(["-K", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("running curl: {e}"))?;
    child
        .stdin
        .take()
        .expect("piped")
        .write_all(cfg.as_bytes())
        .map_err(|e| format!("curl: {e}"))?;
    let out = child.wait_with_output().map_err(|e| format!("curl: {e}"))?;
    let text = String::from_utf8_lossy(&out.stdout).to_string();
    let (body, code) = text.rsplit_once('\n').unwrap_or(("", &text));
    match code.trim().parse::<u16>() {
        Ok(c) if c != 0 => Ok((c, body.to_string())),
        _ => Err(format!(
            "Vault at {addr}: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        )),
    }
}
