use crate::{Ctx, Res, now, q};
use std::net::IpAddr;

pub fn store_list(ctx: &Ctx, scheme: Option<&str>) -> Res<()> {
    let stores = match scheme {
        Some(s) => {
            let store = crate::store::by_scheme(s)
                .ok_or(format!("unknown store {s}; known: {}", known()))?;
            if store.configured().is_none() {
                return Err(format!(
                    "{} is not connected on this broker{}",
                    store.name(),
                    hint(store)
                ));
            }
            vec![store]
        }
        None => crate::store::configured(),
    };
    if stores.is_empty() {
        return Err(format!(
            "no store is connected on this broker{}",
            hint(&crate::store::op::OnePassword)
        ));
    }
    let (secrets, active) = (ctx.secrets()?, crate::store::active(ctx).scheme());
    println!("REFERENCE\tITEM\tSECRET");
    let mut n = 0;
    for store in stores {
        let mark = if store.scheme() == active {
            ", active"
        } else {
            ""
        };
        eprintln!(
            "# {} ({}{mark})",
            store.name(),
            store.configured().unwrap_or_default()
        );
        for (r, item) in store.list()? {
            let added = secrets
                .iter()
                .find(|s| crate::store::names(&s.source, store, &r));
            println!(
                "{}\t{item}\t{}",
                crate::store::shown(store, &r),
                added.map_or("-", |s| s.name.as_str())
            );
            n += 1;
        }
    }
    eprintln!("{n} field(s). Add one: vp secret add <name> '<reference>'");
    Ok(())
}

fn known() -> String {
    crate::store::all()
        .iter()
        .map(|s| s.scheme())
        .collect::<Vec<_>>()
        .join(", ")
}

fn hint(store: &dyn crate::store::Store) -> String {
    if store.scheme() == "op" {
        ": set VP_OP_VAULT to the service account's vault and OP_SERVICE_ACCOUNT_TOKEN to its token"
            .into()
    } else {
        String::new()
    }
}

pub(crate) fn serve(ctx: &Ctx, remote: IpAddr, head: &str) -> (u16, String) {
    let caller = ctx.caller(remote, head, false);
    let name = caller
        .as_ref()
        .ok()
        .and_then(|m| m.first())
        .map(|m| m.name.clone())
        .unwrap_or_default();
    let refuse = |r: crate::Refusal| {
        (
            r.status,
            if crate::endpoint::wants_json(head) {
                r.json() + "\n"
            } else {
                r.message.clone() + "\n"
            },
            0,
        )
    };
    let (status, body, entries) = match caller {
        Ok(_) => match render(ctx, &name) {
            Ok((body, n)) => (200, body, n),
            Err(e) => refuse(crate::Refusal::new(
                500,
                "broker_error",
                format!("broker: {e}; tell the owner"),
            )),
        },
        Err(r) => refuse(r),
    };
    if !name.is_empty() {
        crate::audit::seen(&name, now());
    }
    eprintln!(
        "{{\"time\":{},\"event\":\"catalog\",\"remote\":\"{remote}\",\"machine\":{},\"status\":{status},\"entries\":{entries}}}",
        now(),
        q(&name)
    );
    (status, body)
}

fn render(ctx: &Ctx, machine: &str) -> Res<(String, usize)> {
    let (secrets, grants, now) = (ctx.secrets()?, ctx.grants()?, now());
    let mut rows: Vec<(String, String)> = secrets
        .iter()
        .map(|s| {
            let var = grants
                .iter()
                .find(|g| g.secret == s.name && g.machine == machine && g.active(now))
                .map(|g| &g.var);
            let not_granted = || {
                crate::grant_link(machine, &s.name).map_or("not granted".into(), |l| {
                    format!("not granted. Grant it: {l}")
                })
            };
            (
                s.name.clone(),
                var.map_or_else(not_granted, |v| format!("granted as {v}")),
            )
        })
        .collect();
    rows.sort();
    let mut body = format!(
        "# Secrets on this broker, by name only, for machine {machine}.\n# To use one you lack, ask the owner for a grant: name the secret, the host and what for.\nNAME\tSTATUS\n"
    );
    for (name, status) in &rows {
        body += &format!("{name}\t{status}\n");
    }
    Ok((body, rows.len()))
}

pub(crate) fn ip_matches(entry: &str, ip: IpAddr) -> bool {
    let (addr, len) = entry.split_once('/').unwrap_or((entry, ""));
    let (net, ip, bits) = match (addr.parse::<IpAddr>(), ip) {
        (Ok(IpAddr::V4(n)), IpAddr::V4(i)) => {
            (u128::from(n.to_bits()), u128::from(i.to_bits()), 32)
        }
        (Ok(IpAddr::V6(n)), IpAddr::V6(i)) => (n.to_bits(), i.to_bits(), 128),
        _ => return false,
    };
    let len = if len.is_empty() {
        bits
    } else {
        len.parse().unwrap_or(u32::MAX)
    };
    len <= bits && (len == 0 || (net ^ ip) >> (bits - len) == 0)
}
