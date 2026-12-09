use std::path::PathBuf;

use crate::json::json_str;
use crate::run::{broker_url, connect, host_port, machine_token, request};
use crate::{Res, state_dir};

pub struct Check {
    pub name: &'static str,
    pub status: &'static str,
    pub detail: String,
    pub next: String,
}

pub fn ok(name: &'static str, detail: impl Into<String>) -> Check {
    Check {
        name,
        status: "ok",
        detail: detail.into(),
        next: String::new(),
    }
}

pub fn warn(name: &'static str, detail: impl Into<String>, next: impl Into<String>) -> Check {
    Check {
        name,
        status: "warn",
        detail: detail.into(),
        next: next.into(),
    }
}

pub fn fail(name: &'static str, detail: impl Into<String>, next: impl Into<String>) -> Check {
    Check {
        name,
        status: "fail",
        detail: detail.into(),
        next: next.into(),
    }
}

pub fn report(view: &str, checks: &[Check], as_json: bool) -> Res<()> {
    let failed = checks.iter().any(|c| c.status == "fail");
    if as_json {
        let rows: Vec<String> = checks
            .iter()
            .map(|c| {
                format!(
                    "{{\"name\":{},\"status\":{},\"detail\":{},\"next\":{}}}",
                    json_str(c.name),
                    json_str(c.status),
                    json_str(&c.detail),
                    json_str(&c.next)
                )
            })
            .collect();
        println!(
            "{{\"view\":{},\"ok\":{},\"checks\":[{}]}}",
            json_str(view),
            !failed,
            rows.join(",")
        );
    } else {
        for c in checks {
            println!(
                "{:<4}  {}: {}{}",
                c.status,
                c.name,
                c.detail,
                if c.next.is_empty() {
                    String::new()
                } else {
                    format!(". Next: {}", c.next)
                }
            );
        }
        println!(
            "{}",
            if failed {
                "vp check: something above failed; its Next says what to do"
            } else {
                "vp check: ok"
            }
        );
    }
    if failed {
        std::process::exit(1);
    }
    Ok(())
}

pub fn check(args: &[&str]) -> Res<()> {
    let as_json = match args {
        [] => false,
        ["--json"] => true,
        _ => return Err("usage: vp check [--json]".into()),
    };
    let broker = broker_url();
    let proxy = std::env::var("VP_PROXY").unwrap_or_else(|_| "http://127.0.0.1:8080".into());
    let ca = std::env::var("VP_CA")
        .map(PathBuf::from)
        .unwrap_or_else(|_| state_dir().join("ca/ca.crt"));
    let mut checks = vec![];
    let token = machine_token().ok().flatten();
    checks.push(match &token {
        Some(_) => ok("token", "this machine has its token"),
        None => fail(
            "token",
            "this machine has no token",
            "pair it: run the pairing line `vp machine add` printed on the broker, or `vp pair`",
        ),
    });
    checks.push(match request(&broker, "GET", "/v1/env", token.as_deref()) {
        Ok(body) => match body
            .lines()
            .next()
            .and_then(|l| l.strip_prefix("machine\t"))
        {
            Some(name) => ok("broker", format!("{broker} knows this machine as {name}")),
            None => fail(
                "broker",
                format!("{broker} answered, but not as a vp broker"),
                "check VP_BROKER",
            ),
        },
        Err(e) => fail(
            "broker",
            e.message.clone(),
            "ask the owner: the broker may be down, or this machine not enrolled",
        ),
    });
    checks.push(match std::fs::read_to_string(&ca) {
        Ok(_) => ok("ca", format!("the proxy CA is at {}", ca.display())),
        Err(e) => fail(
            "ca",
            format!("{}: {e}", ca.display()),
            "re-run the installer line, which installs it",
        ),
    });
    checks.push(match connect(host_port(&proxy)) {
        Ok(_) => ok("proxy", format!("{proxy} answers")),
        Err(e) => fail(
            "proxy",
            format!("{proxy}: {e}"),
            "ask the owner whether the broker is running and reachable from here",
        ),
    });
    if let Some(t) = &token {
        checks.push(
            match request(&broker, "GET", "/v1/list?format=json", Some(t)) {
                Ok(body) if body.contains("\"granted\":[]") => warn(
                    "grants",
                    "nothing is granted to this machine yet",
                    "ask the owner to grant this machine a secret on the broker",
                ),
                Ok(body) => ok(
                    "grants",
                    format!(
                        "{} grant(s); `vp list` shows them",
                        body.matches("\"grant_id\"").count()
                    ),
                ),
                Err(e) => fail("grants", e.message.clone(), "ask the owner"),
            },
        );
    }
    report("machine", &checks, as_json)
}
