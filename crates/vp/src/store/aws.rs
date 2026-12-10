use super::Store;
use crate::Res;
use crate::oauth::json_str;
use crate::tailscale::{Json, parse};
use std::io::Write;
use std::process::{Command, Stdio};
use std::thread;

const TAG: &str = "vp-oauth";
const BATCH_GET_MAX_SECRETS: usize = 20;

pub struct SecretsManager;

fn region() -> Option<String> {
    crate::store::setting("VP_AWS_SM_REGION")
}

fn detected_region() -> Option<String> {
    let valid = |r: &str| {
        let r = r.trim();
        (!r.is_empty()
            && r.len() < 32
            && r.bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-'))
        .then(|| r.to_string())
    };
    let run = |cmd: &mut Command| {
        cmd.stderr(Stdio::null())
            .output()
            .ok()
            .filter(|o| o.status.success())
            .and_then(|o| String::from_utf8(o.stdout).ok())
    };
    let from_env = ["AWS_REGION", "AWS_DEFAULT_REGION"]
        .iter()
        .find_map(|k| std::env::var(k).ok().and_then(|r| valid(&r)));
    let from_cli = || {
        let bin = std::env::var("VP_AWS").unwrap_or_else(|_| "aws".into());
        run(Command::new(bin)
            .args(["configure", "get", "region"])
            .envs(crate::store::saved_env()))
        .and_then(|r| valid(&r))
    };
    let from_instance = || {
        let imds = std::env::var("VP_AWS_IMDS").unwrap_or_else(|_| "http://169.254.169.254".into());
        let token = run(Command::new("curl").args([
            "-sf",
            "--max-time",
            "1",
            "-X",
            "PUT",
            "-H",
            "X-aws-ec2-metadata-token-ttl-seconds: 60",
            &format!("{imds}/latest/api/token"),
        ]))?;
        run(Command::new("curl").args([
            "-sf",
            "--max-time",
            "1",
            "-H",
            &format!("X-aws-ec2-metadata-token: {}", token.trim()),
            &format!("{imds}/latest/meta-data/placement/region"),
        ]))
        .and_then(|r| valid(&r))
    };
    from_env.or_else(from_cli).or_else(from_instance)
}

fn split(reference: &str) -> (&str, Option<&str>) {
    match reference.split_once('#') {
        Some((id, key)) => (id, Some(key)),
        None => (reference, None),
    }
}

impl Store for SecretsManager {
    fn scheme(&self) -> &'static str {
        "aws"
    }
    fn name(&self) -> &'static str {
        "AWS Secrets Manager"
    }
    fn configured(&self) -> Option<String> {
        region()
    }
    fn check(&self) -> Res<()> {
        aws(&["list-secrets", "--max-results", "1"], None).map(drop)
    }
    fn places(&self) -> Res<Vec<(String, String)>> {
        Ok(detected_region()
            .map(|r| vec![(r.clone(), r)])
            .unwrap_or_default())
    }
    fn list(&self) -> Res<Vec<(String, String)>> {
        let region = region().ok_or("VP_AWS_SM_REGION is not set")?;
        let listed = aws(&["list-secrets"], None)?;
        let names = names_in(&listed)?;
        let mut refs = vec![];
        for chunk in names.chunks(BATCH_GET_MAX_SECRETS) {
            let mut args = vec!["batch-get-secret-value", "--secret-id-list"];
            args.extend(chunk.iter().map(String::as_str));
            refs.extend(references_in(&region, &aws(&args, None)?)?);
        }
        refs.sort();
        Ok(refs)
    }
    fn check_reference(&self, reference: &str) -> Res<()> {
        let (id, key) = split(reference);
        let id_ok = !id.is_empty()
            && id
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "/_+=.@-:".contains(c));
        if id_ok && key.is_none_or(|k| !k.is_empty()) {
            Ok(())
        } else {
            Err(format!(
                "an AWS Secrets Manager reference looks like aws:SECRET_NAME or aws:SECRET_NAME#KEY (the name or ARN), not {reference:?}"
            ))
        }
    }
    fn source_yaml(&self, reference: &str, indent: &str) -> Res<String> {
        let (id, key) = split(reference);
        let region = id
            .strip_prefix("arn:")
            .and_then(|a| a.split(':').nth(2))
            .map(String::from)
            .or_else(region);
        let mut out = format!("type: aws_sm\n{indent}secret_id: {}", crate::q(id));
        if let Some(r) = region {
            out += &format!("\n{indent}region: {}", crate::q(&r));
        }
        if let Some(k) = key {
            out += &format!("\n{indent}json_key: {}", crate::q(k));
        }
        Ok(out)
    }
    fn read(&self, reference: &str) -> Res<String> {
        let (id, key) = split(reference);
        let got = parse(&aws(&["get-secret-value", "--secret-id", id], None)?)?;
        let value = got.get("SecretString").and_then(Json::str).ok_or(format!(
            "AWS secret {id} holds no string (a binary secret?)"
        ))?;
        let Some(key) = key else {
            return Ok(value.to_string());
        };
        let fields = parse(value)
            .map_err(|_| format!("AWS secret {id} is not JSON, so it has no key {key}"))?;
        fields
            .get(key)
            .and_then(Json::str)
            .map(String::from)
            .ok_or(format!("AWS secret {id} has no string key {key}"))
    }
    fn create_owned(
        &self,
        container: Option<&str>,
        conn: &str,
        fields: &[(&str, &str)],
    ) -> Res<String> {
        if container.is_some() {
            return Err("--vault is for 1Password; AWS Secrets Manager names vp's secrets vp-oauth-<name>-<hex>".into());
        }
        if region().is_none() {
            return Err("vp keeps OAuth tokens in AWS Secrets Manager: set VP_AWS_SM_REGION, with AWS credentials that can create secrets named vp-oauth-*".into());
        }
        let name = format!("vp-oauth-{conn}-{}", crate::random_hex(3)?);
        let note = format!(
            "Written by vp (vault proxy) for its OAuth connection {conn}. vp serve replaces both tokens every few hours and grants read the credential key. Don't edit it; `vp connect rm {conn}` deletes it."
        );
        let tags = format!("Key={TAG},Value={conn}");
        aws(
            &[
                "create-secret",
                "--name",
                &name,
                "--description",
                &note,
                "--tags",
                &tags,
                "--secret-string",
                "file:///dev/stdin",
            ],
            Some(&value(fields)),
        )?;
        Ok(name)
    }
    fn update_owned(
        &self,
        item: &str,
        _conn: &str,
        fields: &[(&str, &str)],
        _previous: Option<&str>,
    ) -> Res<()> {
        aws(
            &[
                "put-secret-value",
                "--secret-id",
                item,
                "--secret-string",
                "file:///dev/stdin",
            ],
            Some(&value(fields)),
        )
        .map(drop)
    }
    fn delete_owned(&self, item: &str) -> Res<()> {
        aws(
            &[
                "delete-secret",
                "--secret-id",
                item,
                "--force-delete-without-recovery",
            ],
            None,
        )
        .map(drop)
    }
    fn describe_owned(&self, item: &str) -> String {
        format!("AWS Secrets Manager secret {item}")
    }
    fn owned_ref(&self, item: &str, field: &str) -> String {
        format!("{item}#{field}")
    }
}

pub(crate) fn names_in(listed: &str) -> Res<Vec<String>> {
    let listed = parse(listed)?;
    let names = array(listed.get("SecretList"))
        .iter()
        .filter(|s| {
            !array(s.get("Tags"))
                .iter()
                .any(|t| t.get("Key").and_then(Json::str) == Some(TAG))
        })
        .filter_map(|s| s.get("Name").and_then(Json::str))
        .filter(|n| !n.contains(['#', '\t', '\n', '\r']))
        .map(String::from)
        .collect();
    Ok(names)
}

pub(crate) fn references_in(region: &str, got: &str) -> Res<Vec<(String, String)>> {
    let got = parse(got)?;
    let mut refs = vec![];
    for v in array(got.get("SecretValues")) {
        let (Some(name), Some(value)) = (
            v.get("Name").and_then(Json::str),
            v.get("SecretString").and_then(Json::str),
        ) else {
            continue;
        };
        match parse(value) {
            Ok(Json::Obj(fields)) => {
                for (key, v) in &fields {
                    if v.str().is_some_and(|s| !s.is_empty())
                        && !key.is_empty()
                        && !key.contains(['\t', '\n', '\r'])
                    {
                        refs.push((
                            format!("{name}#{key}"),
                            format!("{region} › {name} › {key}"),
                        ));
                    }
                }
            }
            _ if value.is_empty() || value.trim_start().starts_with('{') => {}
            _ => refs.push((name.to_string(), format!("{region} › {name}"))),
        }
    }
    Ok(refs)
}

fn value(fields: &[(&str, &str)]) -> String {
    let kv: Vec<String> = fields
        .iter()
        .map(|(k, v)| format!("{}:{}", json_str(k), json_str(v)))
        .collect();
    format!("{{{}}}", kv.join(","))
}

fn array(v: Option<&Json>) -> &[Json] {
    match v {
        Some(Json::Arr(a)) => a,
        _ => &[],
    }
}

fn aws(args: &[&str], stdin: Option<&str>) -> Res<String> {
    let bin = std::env::var("VP_AWS").unwrap_or_else(|_| "aws".into());
    let mut cmd = Command::new(&bin);
    cmd.arg("secretsmanager")
        .args(args)
        .args(["--output", "json"])
        .env("AWS_PAGER", "")
        .envs(crate::store::saved_env());
    if let Some(r) = region() {
        cmd.args(["--region", &r]);
    }
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| {
            crate::store::cli_error(
                &bin,
                "AWS Secrets Manager",
                "install the AWS CLI, https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html",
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
            "`aws secretsmanager {}` failed: {}",
            args[0],
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    String::from_utf8(out.stdout).map_err(|_| format!("{bin}: output is not UTF-8"))
}
