use std::net::TcpStream;
use std::time::Duration;

use vp_machine::check::{Check, fail, ok, report, warn};

use crate::{Ctx, Res, backup, now, store};

fn answers(addr: &str) -> bool {
    use std::net::ToSocketAddrs;
    addr.to_socket_addrs().is_ok_and(|mut a| {
        a.any(|a| TcpStream::connect_timeout(&a, Duration::from_secs(3)).is_ok())
    })
}

pub fn check(ctx: &Ctx, args: &[&str]) -> Res<()> {
    let as_json = match args {
        [] => false,
        ["--json"] => true,
        _ => return Err("usage: vp check [--json]".into()),
    };
    let mut checks: Vec<Check> = vec![];
    checks.push(if answers(&ctx.mgmt) {
        ok("proxy", "the proxy is running")
    } else {
        fail(
            "proxy",
            format!("nothing answers on {}", ctx.mgmt),
            "vp restart proxy",
        )
    });
    let broker = vp_machine::run::broker_url();
    let endpoint = vp_machine::run::host_port(&broker).to_string();
    checks.push(if answers(&endpoint) {
        ok("endpoint", format!("machines reach the broker at {broker}"))
    } else {
        warn("endpoint", format!("{broker} doesn't answer from here"), "expected behind a NAT that doesn't loop back; otherwise vp restart serve, and forward that port to this computer")
    });
    for st in store::configured() {
        let label = st.configured().unwrap_or_default();
        checks.push(match st.check() {
            Ok(()) => ok("store", format!("{} ({label}) answers", st.name())),
            Err(e) => fail(
                "store",
                format!("{} ({label}): {e}", st.name()),
                "fix what it says; the broker tries again within a minute, so it needs no restart",
            ),
        });
    }
    let secrets = ctx.secrets()?;
    if secrets.is_empty() {
        checks.push(warn(
            "secrets",
            "no secret yet",
            "save the key in your password manager, then vp secret add anthropic op:op://vault/item/field (vp store list shows the references)",
        ));
    }
    for s in &secrets {
        let scheme = crate::signing::credential_source(&s.source)
            .split_once(':')
            .map_or("", |(s, _)| s);
        let name = s.name.as_str();
        checks.push(match (scheme, store::of_source(&s.source)) {
            ("file" | "env", _) => fail("secret", format!("{name}: kept on this broker ({}), not in a password manager", s.source), format!("save the key in your password manager, then point {name} at it: vp secret add {name} REF, or vp store switch SCHEME for every such secret at once (it matches them by name)")),
            (_, Some((st, r))) if st.configured().is_some() => match st.read(r) {
                Ok(_) => ok("secret", format!("{name}: {} returns it", st.name())),
                Err(e) => fail("secret", format!("{name}: {}: {e}", st.name()), format!("fix the reference with vp secret add {name} …, or the store's access")),
            },
            (_, Some((st, _))) => ok("secret", format!("{name}: in {}, read by the proxy on first use (vp audit shows store_unavailable if that fails)", st.name())),
            _ => fail("secret", format!("{name}: unsupported source {}", s.source), format!("vp secret add {name} REF, a reference into your password manager")),
        });
    }
    let (now, machines, grants) = (now(), ctx.machines()?, ctx.grants()?);
    let enrolled = machines.iter().filter(|m| m.token_hash().is_some()).count();
    checks.push(match (machines.len(), enrolled) {
        (0, _) => warn("machines", "no machine yet", "vp machine add laptop any (or its tailnet IP); it prints the line to run there"),
        (n, 0) => warn("machines", format!("{n} machine(s), none enrolled yet"), "run the line vp machine add printed on the machine, or vp machine token NAME for a new one"),
        (n, e) => ok("machines", format!("{e} of {n} machine(s) enrolled")),
    });
    let active: Vec<_> = grants.iter().filter(|g| g.active(now)).collect();
    let orphans: Vec<&str> = active
        .iter()
        .filter(|g| !machines.iter().any(|m| m.name == g.machine))
        .map(|g| g.id.as_str())
        .collect();
    checks.push(match (active.len(), orphans.is_empty()) {
        (0, _) => warn(
            "grants",
            "no active grant",
            "vp grant SECRET --machine NAME --provider PROVIDER",
        ),
        (_, false) => warn(
            "grants",
            format!(
                "grant(s) {} name a machine that no longer exists",
                orphans.join(", ")
            ),
            "vp revoke ID",
        ),
        (n, true) => ok("grants", format!("{n} active grant(s)")),
    });
    let b = backup::status(ctx);
    checks.push(match b.state {
        "ok" => ok("backups", "backups run and are copied off this computer"),
        "local" => warn("backups", "backups run, but stay on this computer", "set VP_BACKUP_TO (install/README.md, Backups), and keep the backup key off this computer"),
        "failed" => fail("backups", format!("the last backup failed: {}", b.error), "see vp.log; fix VP_BACKUP_TO or its credentials"),
        "stale" => warn("backups", "no backup in a while", "check vp-backup.timer"),
        "off" => warn("backups", "backups are off", "vp backup init (as the vp user), then save the key it prints in your password manager"),
        state => warn("backups", format!("backups: {state}"), "they start within the hour after install"),
    });
    if b.legacy {
        checks.push(warn("backup key", "backups use the old P-256 key, which a quantum computer could break", "vp backup init (as the vp user), then save the key it prints in your password manager; keep the old key until the backups made with it have expired"));
    }
    if !b.key.is_empty() {
        checks.push(warn(
            "backup key",
            format!("{} is still on this broker", b.key),
            format!(
                "save it in your password manager, then sudo shred -u {}",
                b.key
            ),
        ));
    }
    report("broker", &checks, as_json)
}
