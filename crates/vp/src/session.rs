use crate::{
    Ctx, Machine, Refusal, Res, now, presented_token, q, random_hex, sha256_hex, write_private,
};
use std::net::IpAddr;

const FILE: &str = "runs.tsv";
const LIMIT: usize = 1024;
const MACHINE_LIMIT: usize = 64;

struct Session {
    id: String,
    hash: String,
    machine: String,
    parent: String,
    expires: u64,
}

fn sessions(ctx: &Ctx) -> Res<Vec<Session>> {
    ctx.read_rows(FILE)?
        .into_iter()
        .map(|r| match r.as_slice() {
            [id, hash, machine, parent, expires] => Ok(Session {
                id: id.clone(),
                hash: hash.clone(),
                machine: machine.clone(),
                parent: parent.clone(),
                expires: expires.parse().map_err(|_| "runs.tsv: bad expiry")?,
            }),
            _ => Err("runs.tsv: malformed row".into()),
        })
        .collect()
}

fn active(s: &Session, machines: &[Machine]) -> bool {
    s.expires > now()
        && machines
            .iter()
            .any(|m| m.name == s.machine && m.token_hash() == Some(s.parent.as_str()))
}

fn save(ctx: &Ctx, all: &[Session]) -> Res<()> {
    write_private(
        &ctx.state.join(FILE),
        &all.iter()
            .map(|s| {
                format!(
                    "{}\t{}\t{}\t{}\t{}\n",
                    s.id, s.hash, s.machine, s.parent, s.expires
                )
            })
            .collect::<String>(),
    )
}

pub(crate) fn clients(ctx: &Ctx, machines: &[Machine]) -> Res<String> {
    let sessions = sessions(ctx)?;
    Ok(machines
        .iter()
        .filter_map(Machine::token_hash)
        .map(q)
        .chain(sessions.iter().filter(|s| active(s, machines)).map(|s| {
            let ips = &machines
                .iter()
                .find(|m| m.name == s.machine)
                .expect("active machine")
                .ips;
            format!(
                "{{sha256: {}, parent: {}, client: {}, run: {}, expires_at: {}, allow_from: [{}]}}",
                q(&s.hash),
                q(&s.parent),
                q(&s.machine),
                q(&s.id),
                s.expires,
                ips.iter().map(|ip| q(ip)).collect::<Vec<_>>().join(", ")
            )
        }))
        .collect::<Vec<_>>()
        .join(", "))
}

pub(crate) fn caller(ctx: &Ctx, peer: IpAddr, token: &str) -> Result<(Machine, String), Refusal> {
    let fail = |_| {
        Refusal::new(
            500,
            "broker_error",
            "broker: unreadable run state; tell the owner",
        )
    };
    let machines = ctx.machines().map_err(fail)?;
    let hash = sha256_hex(token.as_bytes());
    let s = sessions(ctx)
        .map_err(fail)?
        .into_iter()
        .find(|s| s.hash == hash && active(s, &machines))
        .ok_or_else(|| {
            Refusal::new(
                401,
                "run_expired",
                "this run session ended or its machine credential changed; start a new vp run",
            )
        })?;
    let m = machines
        .into_iter()
        .find(|m| m.name == s.machine)
        .expect("active machine");
    if !m.ips.iter().any(|ip| crate::catalog::ip_matches(ip, peer)) {
        return Err(Refusal::new(
            403,
            "credential_wrong_machine",
            "this run session works only from its machine's addresses",
        ));
    }
    Ok((m, s.id))
}

pub(crate) fn owned(ctx: &Ctx, held: &[Machine], id: &str) -> Result<String, Refusal> {
    let fail = |_| {
        Refusal::new(
            500,
            "broker_error",
            "broker: unreadable run state; tell the owner",
        )
    };
    let machines = ctx.machines().map_err(fail)?;
    sessions(ctx).map_err(fail)?.into_iter()
        .find(|s| s.id == id && active(s, &machines) && held.iter().any(|m| m.name == s.machine && m.token_hash() == Some(s.parent.as_str())))
        .map(|s| s.id)
        .ok_or_else(|| Refusal::new(401, "run_expired", "this run session ended or belongs to another machine credential; start a new vp run"))
}

pub(crate) fn command(ctx: &Ctx, peer: IpAddr, head: &str, query: &str) -> Result<String, Refusal> {
    let fail = |_| {
        Refusal::new(
            503,
            "run_unavailable",
            "the broker could not activate this run session; no new lease was issued; tell the owner",
        )
    };
    let identify = || {
        let token = presented_token(head).unwrap_or_default();
        if !token.starts_with("vpm_") {
            return Err(Refusal::new(
                401,
                "enrollment_required",
                "vp run needs an enrolled machine token for run attribution; ask the owner for vp machine token NAME, then run vp enroll CODE",
            ));
        }
        ctx.caller(peer, head, false)?
            .into_iter()
            .find(|m| m.token_hash() == Some(sha256_hex(token.as_bytes()).as_str()))
            .ok_or_else(|| {
                Refusal::new(
                    401,
                    "enrollment_required",
                    "vp run needs this machine's enrolled token; run vp enroll CODE",
                )
            })
    };
    identify()?;
    let _lock = ctx.lock().map_err(fail)?;
    let machine = identify()?;
    if std::env::var_os("VP_NO_RELOAD").is_some() {
        return Err(fail(String::new()));
    }
    let machines = ctx.machines().map_err(fail)?;
    let mut all = sessions(ctx).map_err(fail)?;
    all.retain(|s| active(s, &machines));
    let param = |key: &str| {
        query
            .split('&')
            .find_map(|p| p.strip_prefix(key)?.strip_prefix('='))
            .unwrap_or("")
    };
    let action = param("action");
    let id = param("id");
    let expires = now() + vp_machine::run::RUN_LEASE;
    let mut issued = String::new();
    let mut previous_expiry = None;
    let id = match action {
        "" if query.is_empty() => {
            if all.len() >= LIMIT {
                return Err(Refusal::new(
                    429,
                    "run_limit",
                    "too many active run sessions; wait for a run to end",
                ));
            }
            if all.iter().filter(|s| s.machine == machine.name).count() >= MACHINE_LIMIT {
                return Err(Refusal::new(
                    429,
                    "run_limit",
                    "too many active run sessions on this machine; wait for a run to end",
                ));
            }
            issued = format!("vpr_{}", random_hex(32).map_err(fail)?);
            let id = random_hex(8).map_err(fail)?;
            all.push(Session {
                id: id.clone(),
                hash: sha256_hex(issued.as_bytes()),
                machine: machine.name.clone(),
                parent: machine.token_hash().expect("enrolled").into(),
                expires,
            });
            id
        }
        "renew" | "close" => {
            let i = all
                .iter()
                .position(|s| {
                    s.id == id
                        && s.machine == machine.name
                        && Some(s.parent.as_str()) == machine.token_hash()
                })
                .ok_or_else(|| {
                    Refusal::new(
                        401,
                        "run_expired",
                        "this run session ended; start a new vp run",
                    )
                })?;
            if action == "close" {
                all.remove(i);
            } else {
                previous_expiry = Some(all[i].expires);
                all[i].expires = expires;
            }
            id.to_string()
        }
        _ => {
            return Err(Refusal::new(
                400,
                "bad_request",
                "use POST /v1/run or action=renew|close&id=RUN",
            ));
        }
    };
    save(ctx, &all).map_err(fail)?;
    let activate = || {
        let body = format!("clients_sha256: [{}]", clients(ctx, &machines)?);
        crate::proxy_update(&ctx.mgmt, &ctx.token()?, Some(&body))
    };
    if activate().is_err() {
        match (previous_expiry, all.iter_mut().find(|s| s.id == id)) {
            (Some(expiry), Some(s)) => s.expires = expiry,
            _ => all.retain(|s| s.id != id),
        }
        let _ = save(ctx, &all);
        let _ = activate();
        return Err(fail(String::new()));
    }
    Ok(format!(
        "run\t{id}\ntoken\t{issued}\nlease\t{}\n",
        vp_machine::run::RUN_LEASE
    ))
}
