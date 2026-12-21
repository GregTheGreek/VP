use super::Store;
use crate::Res;
use crate::oauth::json_str;
use crate::tailscale::{Json, parse};
use std::process::Command;

const OWNED: &str = "vp-oauth";

pub struct Bitwarden;

fn project() -> Option<String> {
    crate::store::setting("VP_BWS_PROJECT")
}

fn tokens_project() -> Res<String> {
    let main = connected()?;
    match crate::store::setting("VP_BWS_TOKENS_PROJECT") {
        None => Ok(main),
        Some(p) if is_uuid(&p) => Ok(p),
        Some(p) => Err(format!("VP_BWS_TOKENS_PROJECT is {p:?}, not a project ID")),
    }
}

fn connected() -> Res<String> {
    if crate::store::setting("BWS_ACCESS_TOKEN").is_none() {
        return Err(
            "BWS_ACCESS_TOKEN is not set: set it to the broker's machine account access token"
                .into(),
        );
    }
    let p = project()
        .ok_or("VP_BWS_PROJECT is not set: set it to the ID of the project vp lists and writes")?;
    if is_uuid(&p) {
        Ok(p)
    } else {
        Err(format!("VP_BWS_PROJECT is {p:?}, not a project ID"))
    }
}

fn is_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 36
        && b.iter().enumerate().all(|(i, c)| {
            if [8, 13, 18, 23].contains(&i) {
                *c == b'-'
            } else {
                c.is_ascii_hexdigit()
            }
        })
}

fn split(reference: &str) -> Res<(&str, Option<&str>)> {
    let (id, key) = match reference.split_once('/') {
        Some((id, key)) => (id, Some(key)),
        None => (reference, None),
    };
    let key_ok = key
        .is_none_or(|k| !k.is_empty() && k.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'));
    if is_uuid(id) && key_ok {
        Ok((id, key))
    } else {
        Err(format!(
            "a Bitwarden reference is a secret's ID, bws:<uuid> (from `vp store list bws`), not {reference:?}"
        ))
    }
}

impl Store for Bitwarden {
    fn scheme(&self) -> &'static str {
        "bws"
    }
    fn name(&self) -> &'static str {
        "Bitwarden"
    }
    fn configured(&self) -> Option<String> {
        connected().ok()
    }
    fn places(&self) -> Res<Vec<(String, String)>> {
        let Json::Arr(projects) = parse(&bws(&["project", "list"])?)? else {
            return Err("`bws project list` printed no list".into());
        };
        Ok(projects
            .iter()
            .filter_map(|p| {
                let id = p.get("id").and_then(Json::str).filter(|id| is_uuid(id))?;
                let name = p.get("name").and_then(Json::str).unwrap_or(id);
                Some((id.to_string(), name.replace(|c: char| c.is_control(), " ")))
            })
            .collect())
    }
    fn check(&self) -> Res<()> {
        project_name(&connected()?).map(drop)
    }
    fn list(&self) -> Res<Vec<(String, String)>> {
        let project = connected()?;
        let name = project_name(&project)?;
        references_in(&name, &bws(&["secret", "list", &project])?)
    }
    fn check_reference(&self, reference: &str) -> Res<()> {
        split(reference).map(drop)
    }
    fn source_yaml(&self, reference: &str, indent: &str) -> Res<String> {
        let (id, key) = split(reference)?;
        let json_key = key.map_or(String::new(), |k| {
            format!("\n{indent}json_key: {}", crate::q(k))
        });
        Ok(format!(
            "type: bitwarden\n{indent}secret_id: {}{json_key}",
            crate::q(id)
        ))
    }
    fn read(&self, reference: &str) -> Res<String> {
        let (id, key) = split(reference)?;
        let value = secret_value(id)?;
        let Some(key) = key else { return Ok(value) };
        let fields = parse(&value)
            .map_err(|_| format!("Bitwarden secret {id} is not one of vp's OAuth items"))?;
        fields
            .get(key)
            .and_then(Json::str)
            .map(str::to_string)
            .ok_or(format!("Bitwarden secret {id} has no {key}"))
    }
    fn create_owned(
        &self,
        container: Option<&str>,
        conn: &str,
        fields: &[(&str, &str)],
    ) -> Res<String> {
        let project = match container {
            Some(p) if is_uuid(p) => p.to_string(),
            Some(p) => return Err(format!("{p:?} is not a Bitwarden project ID")),
            None => tokens_project().map_err(|e| format!("vp keeps OAuth tokens in Bitwarden: {e}; its machine account needs write access"))?,
        };
        let key = format!("{OWNED}-{conn}");
        let out = bws(&[
            "secret",
            "create",
            &key,
            &value(fields),
            &project,
            "--note",
            &note(conn),
        ])?;
        let id = parse(&out)?
            .get("id")
            .and_then(Json::str)
            .filter(|id| is_uuid(id))
            .map(str::to_string);
        id.ok_or("`bws secret create` printed no secret ID".into())
    }
    fn update_owned(
        &self,
        item: &str,
        _conn: &str,
        fields: &[(&str, &str)],
        _previous: Option<&str>,
    ) -> Res<()> {
        let (id, _) = split(item)?;
        bws(&["secret", "edit", id, "--value", &value(fields)]).map(drop)
    }
    fn owned_elsewhere(&self, item: &str) -> bool {
        let (Ok((id, _)), Ok(want)) = (split(item), tokens_project()) else {
            return false;
        };
        let project = bws(&["secret", "get", id]).and_then(|out| parse(&out));
        project.is_ok_and(|p| {
            p.get("projectId")
                .and_then(Json::str)
                .is_some_and(|p| !p.eq_ignore_ascii_case(&want))
        })
    }
    fn delete_owned(&self, item: &str) -> Res<()> {
        let (id, _) = split(item)?;
        bws(&["secret", "delete", id]).map(drop)
    }
    fn describe_owned(&self, item: &str) -> String {
        format!("Bitwarden secret {item}")
    }
}

pub(crate) fn references_in(name: &str, listed: &str) -> Res<Vec<(String, String)>> {
    let text = |v: Option<&Json>| {
        v.and_then(Json::str)
            .unwrap_or("")
            .chars()
            .map(|c| if c.is_control() { ' ' } else { c })
            .collect::<String>()
    };
    let Json::Arr(all) = parse(listed)? else {
        return Err("`bws secret list` printed no list".into());
    };
    let mut refs = vec![];
    for s in &all {
        let (id, key) = (text(s.get("id")), text(s.get("key")));
        if key.starts_with(OWNED) || text(s.get("note")).starts_with(OWNED) {
            continue;
        }
        if is_uuid(&id) && !text(s.get("value")).is_empty() {
            refs.push((id, format!("{name} › {key}")));
        }
    }
    refs.sort();
    Ok(refs)
}

fn value(fields: &[(&str, &str)]) -> String {
    format!(
        "{{{}}}",
        fields
            .iter()
            .map(|(k, v)| format!("{}:{}", json_str(k), json_str(v)))
            .collect::<Vec<_>>()
            .join(",")
    )
}

fn note(conn: &str) -> String {
    format!(
        "{OWNED}: written by vp (vault proxy) for its OAuth connection {conn}. vp serve replaces both tokens every few hours and grants read the credential. Don't edit it; `vp connect rm {conn}` deletes it."
    )
}

fn project_name(id: &str) -> Res<String> {
    let out = bws(&["project", "get", id])?;
    let name = parse(&out)?
        .get("name")
        .and_then(Json::str)
        .map(|n| n.replace(|c: char| c.is_control(), " "));
    name.ok_or("`bws project get` printed no name".into())
}

fn secret_value(id: &str) -> Res<String> {
    let out = bws(&["secret", "get", id])?;
    let v = parse(&out)?
        .get("value")
        .and_then(Json::str)
        .map(str::to_string);
    v.filter(|v| !v.is_empty())
        .ok_or(format!("Bitwarden secret {id} is empty"))
}

fn bws(args: &[&str]) -> Res<String> {
    let bin = std::env::var("VP_BWS").unwrap_or_else(|_| "bws".into());
    let out = Command::new(&bin)
        .args(args)
        .args(["--output", "json", "--color", "no"])
        .envs(crate::store::saved_env())
        .output()
        .map_err(|e| {
            crate::store::cli_error(
                &bin,
                "Bitwarden",
                "install bws from https://github.com/bitwarden/sdk-sm/releases?q=bws into /usr/local/bin",
                e,
            )
        })?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let err: String = err
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .chars()
            .take(300)
            .collect();
        return Err(format!("`bws {}` failed: {err}", args[..2].join(" ")));
    }
    String::from_utf8(out.stdout).map_err(|_| format!("{bin}: output is not UTF-8"))
}
