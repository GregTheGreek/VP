use crate::{Ctx, Grant, Machine, Res, fmt_utc, now, presets};
use vp_machine::json::json_str;

pub fn list(ctx: &Ctx, flags: &[&str]) -> Res<()> {
    let (mut json, mut mine) = (false, false);
    for f in flags {
        match *f {
            "--json" => json = true,
            "--mine" => mine = true,
            _ => return Err("usage: vp list [--json] [--mine]".into()),
        }
    }
    let on_broker = ["grants.tsv", "secrets.tsv"]
        .iter()
        .any(|f| ctx.state.join(f).exists());
    if mine || !on_broker {
        return vp_machine::run::list_mine(json);
    }
    if json {
        crate::JSON_MODE.store(true, std::sync::atomic::Ordering::Relaxed);
    }
    owner(ctx, json)
}

fn owner(ctx: &Ctx, json: bool) -> Res<()> {
    let now = now();
    let grants = ctx.grants()?;
    let asks = crate::ask::visible(ctx, None)?;
    if json {
        let rows: Vec<String> = grants.iter().map(|g| grant_json(g, now, true)).collect();
        let asks: Vec<String> = asks
            .iter()
            .map(|a| crate::ask::json(a, &grants, now, true))
            .collect();
        println!(
            "{{\"view\":\"owner\",\"grants\":[{}],\"asks\":[{}]}}",
            rows.join(","),
            asks.join(",")
        );
        return Ok(());
    }
    use std::io::IsTerminal;
    if std::io::stderr().is_terminal() {
        eprintln!(
            "# The owner's view on the broker: every machine's grants. A machine's own view: `vp list --mine` there."
        );
    }
    println!("ID\tMACHINE\tSECRET\tVAR\tMODE\tHOST\tRULES\tSTATUS");
    for g in &grants {
        let mode = if g.sigv4 {
            "proxy:sigv4"
        } else {
            crate::mode_name(g)
        };
        let rules = if g.passthrough {
            "-".into()
        } else {
            crate::fmt_rules(&g.rules) + &limits(g)
        };
        println!(
            "{}\t{}\t{}\t{}\t{mode}\t{}\t{rules}\t{}",
            g.id,
            g.machine,
            g.secret,
            g.var,
            g.host,
            crate::fmt_status(g, now)
        );
    }
    for a in asks.iter().filter(|a| a.status(now) == "pending") {
        let what = if a.secret.is_empty() {
            a.var.clone()
        } else {
            format!("{} as {}", a.secret, a.var)
        };
        let req = if a.method.is_empty() {
            "vp run".to_string()
        } else {
            format!("{} {}{}", a.method, a.host, a.path)
        };
        let review = crate::ask::link(&a.id).map_or(String::new(), |l| format!("; review: {l}"));
        eprintln!(
            "# pending ask {}: {} asks for {what} ({req}, {} time(s)){review}",
            a.id, a.machine, a.count
        );
    }
    Ok(())
}

const REMOVED: &str = "removed.tsv";

pub(crate) fn removed(ctx: &Ctx, name: &str) -> Res<()> {
    let mut rows: Vec<(String, String)> = ctx
        .read_rows(REMOVED)?
        .into_iter()
        .filter_map(|r| Some((r.first()?.clone(), r.get(1)?.clone())))
        .filter(|(n, _)| n != name)
        .collect();
    rows.push((name.to_string(), now().to_string()));
    crate::write_private(
        &ctx.state.join(REMOVED),
        &rows
            .iter()
            .map(|(n, t)| format!("{n}\t{t}\n"))
            .collect::<String>(),
    )
}

fn removed_at(ctx: &Ctx, name: &str) -> Res<u64> {
    Ok(ctx
        .read_rows(REMOVED)?
        .iter()
        .filter(|r| r.first().is_some_and(|n| n == name))
        .filter_map(|r| r.get(1)?.parse().ok())
        .max()
        .unwrap_or(0))
}

pub(crate) fn render_machine(ctx: &Ctx, machines: &[Machine], json: bool) -> Res<String> {
    let names: Vec<&str> = machines.iter().map(|m| m.name.as_str()).collect();
    let (now, retain) = (now(), ctx.retain()?);
    let gone: Vec<(&str, u64)> = names
        .iter()
        .map(|n| Ok((*n, removed_at(ctx, n)?)))
        .collect::<Res<_>>()?;
    let ended_at = |g: &Grant| if g.revoked != 0 { g.revoked } else { g.expires };
    let current = |g: &Grant| {
        gone.iter()
            .any(|(n, t)| *n == g.machine && (g.active(now) || ended_at(g) > *t))
    };
    let grants: Vec<Grant> = ctx
        .grants()?
        .into_iter()
        .filter(|g| current(g) && g.retained(now, retain))
        .collect();
    let (active, ended): (Vec<&Grant>, Vec<&Grant>) = grants.iter().partition(|g| g.active(now));
    let secrets = ctx.secrets()?;
    let first = names.first().copied().unwrap_or("");
    let available: Vec<(String, String)> = secrets
        .iter()
        .filter(|s| !active.iter().any(|g| g.secret == s.name))
        .map(|s| {
            (
                s.name.clone(),
                crate::grant_link(first, &s.name).unwrap_or_default(),
            )
        })
        .collect();
    let machine = names.join(",");
    let asks = crate::ask::visible(ctx, Some(&names))?;
    if json {
        let granted: Vec<String> = grants.iter().map(|g| grant_json(g, now, false)).collect();
        let avail: Vec<String> = available
            .iter()
            .map(|(name, link)| {
                let mut o = format!("{{\"name\":{},\"kind\":\"secret\"", json_str(name));
                if !link.is_empty() {
                    o += &format!(",\"grant_link\":{}", json_str(link));
                }
                o + "}"
            })
            .collect();
        return Ok(format!(
            "{{\"view\":\"machine\",\"machine\":{},\"granted\":[{}],\"available\":[{}],\"asks\":[{}]}}\n",
            json_str(&machine),
            granted.join(","),
            avail.join(","),
            asks.iter()
                .map(|a| crate::ask::json(a, &[], now, false))
                .collect::<Vec<_>>()
                .join(",")
        ));
    }
    let mut out = format!(
        "This machine's view: machine {machine}, as the broker sees it. Only its own grants; never values.\n\nGranted to this machine:\n"
    );
    let row = |g: &Grant| {
        vec![
            g.var.clone(),
            g.secret.clone(),
            where_(g),
            plain_rules(g),
            expiry(g, now),
        ]
    };
    let head = || {
        vec![
            "VAR".into(),
            "SECRET".into(),
            "PROVIDER / HOST".into(),
            "ALLOWED".into(),
            "EXPIRES".into(),
        ]
    };
    if active.is_empty() {
        out += "  (none)\n";
    } else {
        out += &table(
            std::iter::once(head())
                .chain(active.iter().map(|g| row(g)))
                .collect(),
        );
    }
    if !ended.is_empty() {
        out += "\nEnded (they fail with credential_revoked or credential_expired):\n";
        out += &table(
            std::iter::once(head())
                .chain(ended.iter().map(|g| row(g)))
                .collect(),
        );
    }
    if !asks.is_empty() {
        out += "\nAsked the owner for (retry once one is approved; don't retry a declined one):\n";
        let rows = asks.iter().map(|a| {
            let req = if a.method.is_empty() {
                "vp run".to_string()
            } else {
                format!("{} {}{}", a.method, a.host, a.path)
            };
            vec![
                a.var.clone(),
                if a.secret.is_empty() {
                    "-".into()
                } else {
                    a.secret.clone()
                },
                req,
                a.status(now).to_string(),
            ]
        });
        out += &table(
            std::iter::once(vec![
                "VAR".into(),
                "SECRET".into(),
                "REQUEST".into(),
                "ANSWER".into(),
            ])
            .chain(rows)
            .collect(),
        );
    }
    out += "\nCould ask the owner for (names only; say which secret, host and what for):\n";
    if available.is_empty() {
        out += "  (nothing else)\n";
    } else {
        let rows = available.iter().map(|(n, link)| {
            let what = if link.is_empty() {
                "not granted".into()
            } else {
                format!("not granted. Grant link for the owner: {link}")
            };
            vec![n.clone(), what]
        });
        out += &table(
            std::iter::once(vec!["NAME".into(), "STATUS".into()])
                .chain(rows)
                .collect(),
        );
    }
    Ok(out)
}

fn grant_json(g: &Grant, now: u64, owner: bool) -> String {
    let list = |v: &[String]| v.iter().map(|s| json_str(s)).collect::<Vec<_>>().join(",");
    let rules: Vec<String> = if g.passthrough {
        vec![]
    } else {
        g.rules
            .iter()
            .map(|r| {
                format!(
                    "{{\"methods\":[{}],\"paths\":[{}]}}",
                    list(&r.methods),
                    list(&r.paths)
                )
            })
            .collect()
    };
    let status = g.status(now).name();
    let ended = if g.revoked != 0 {
        g.revoked
    } else if g.expires != 0 && g.expires <= now {
        g.expires
    } else {
        0
    };
    let num = |t: u64| {
        if t == 0 {
            "null".to_string()
        } else {
            t.to_string()
        }
    };
    let mode = if g.sigv4 {
        "proxy:sigv4"
    } else {
        crate::mode_name(g)
    };
    let mut o = format!(
        "{{\"grant_id\":{},\"var\":{},\"secret\":{},\"mode\":{},\"provider\":{},\"host\":{},\"rules\":[{}],\"allowed\":{},\"status\":{},\"expires_at\":{},\"ended_at\":{},\"expires\":{}",
        json_str(&g.id),
        json_str(&g.var),
        json_str(&g.secret),
        json_str(mode),
        provider(g).map_or("null".into(), json_str),
        json_str(&g.host),
        rules.join(","),
        json_str(&plain_rules(g)),
        json_str(status),
        num(g.expires),
        num(ended),
        json_str(&expiry(g, now))
    );
    if owner {
        o += &format!(",\"machine\":{}", json_str(&g.machine));
    }
    o += &format!(
        ",\"rate\":{},\"max_requests\":{}",
        num(g.rate),
        num(g.max_requests)
    );
    o + "}"
}

fn provider(g: &Grant) -> Option<&'static str> {
    presets::PRESETS
        .iter()
        .find(|p| {
            if g.sigv4 {
                p.sigv4
            } else {
                p.host == Some(g.host.as_str())
            }
        })
        .map(|p| p.name)
}

fn where_(g: &Grant) -> String {
    match (g.passthrough, provider(g)) {
        (true, _) => "passthrough (real value, vp run only)".into(),
        (false, Some(p)) => format!("{p}: {}", g.host),
        (false, None) => g.host.clone(),
    }
}

pub(crate) fn plain_rules(g: &Grant) -> String {
    if g.passthrough {
        return "anything: vp run gets the real value".into();
    }
    let rule = |r: &crate::Rule| {
        let methods = if r.methods.is_empty() {
            "any method".into()
        } else {
            r.methods.join(" or ")
        };
        let path = |p: &String| match p.strip_suffix("/*") {
            Some("") => "any path".to_string(),
            Some(base) => format!("{base} and below"),
            None => p.clone(),
        };
        let paths = if r.paths.is_empty() {
            "any path".into()
        } else {
            r.paths.iter().map(path).collect::<Vec<_>>().join(" or ")
        };
        format!("{methods} on {paths}")
    };
    g.rules.iter().map(rule).collect::<Vec<_>>().join("; or ") + &limits(g)
}

fn limits(g: &Grant) -> String {
    let rate = if g.rate == 0 {
        String::new()
    } else {
        format!("; limit {}/min", g.rate)
    };
    let total = if g.max_requests == 0 {
        String::new()
    } else {
        format!("; limit {} requests total", g.max_requests)
    };
    rate + &total
}

fn expiry(g: &Grant, now: u64) -> String {
    match g.status(now) {
        crate::GrantStatus::Revoked => format!("revoked {}", fmt_utc(g.revoked)),
        crate::GrantStatus::Expired => format!("expired {}", fmt_utc(g.expires)),
        crate::GrantStatus::Active if g.expires == 0 => "never".into(),
        crate::GrantStatus::Active => {
            format!("{} ({})", fmt_utc(g.expires), crate::fmt_status(g, now))
        }
    }
}

fn table(rows: Vec<Vec<String>>) -> String {
    let n = rows.iter().map(Vec::len).max().unwrap_or(0);
    let widths: Vec<usize> = (0..n)
        .map(|i| {
            rows.iter()
                .filter_map(|r| r.get(i))
                .map(|c| c.chars().count())
                .max()
                .unwrap_or(0)
        })
        .collect();
    let mut out = String::new();
    for r in &rows {
        let cells: Vec<String> = r
            .iter()
            .enumerate()
            .map(|(i, c)| {
                if i + 1 == r.len() {
                    c.clone()
                } else {
                    format!("{c:<w$}", w = widths[i])
                }
            })
            .collect();
        out += &format!("  {}\n", cells.join("  "));
    }
    out
}
