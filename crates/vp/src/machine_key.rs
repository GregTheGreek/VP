use crate::{
    Ctx, Machine, MachineToken, Res, fmt_utc, now, presets, random_hex, sha256_hex, write_private,
};

const FILE: &str = "machine-keys.tsv";
const MAX_COUNT: u64 = 1000;

pub struct Key {
    id: String,
    hash: String,
    prefix: String,
    left: u64,
    expires: u64,
    grants: Vec<String>,
    grant_ttl: u64,
}

fn keys(ctx: &Ctx) -> Res<Vec<Key>> {
    ctx.read_rows(FILE)?
        .into_iter()
        .map(|r| match r.as_slice() {
            [id, hash, prefix, left, expires, grants, rest @ ..] if rest.len() <= 1 => Ok(Key {
                id: id.clone(),
                hash: hash.clone(),
                prefix: prefix.clone(),
                left: left
                    .parse()
                    .map_err(|_| format!("{FILE}: malformed count"))?,
                expires: expires
                    .parse()
                    .map_err(|_| format!("{FILE}: malformed expiry"))?,
                grants: grants
                    .split(',')
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .collect(),
                grant_ttl: rest
                    .first()
                    .map_or(Ok(0), |t| t.parse())
                    .map_err(|_| format!("{FILE}: malformed grant ttl"))?,
            }),
            _ => Err(format!("{FILE}: malformed row")),
        })
        .collect()
}

fn save(ctx: &Ctx, keys: &[Key]) -> Res<()> {
    let body: String = keys
        .iter()
        .map(|k| {
            format!(
                "{}\t{}\t{}\t{}\t{}\t{}\t{}\n",
                k.id,
                k.hash,
                k.prefix,
                k.left,
                k.expires,
                k.grants.join(","),
                k.grant_ttl
            )
        })
        .collect();
    write_private(&ctx.state.join(FILE), &body)
}

pub fn grant_spec(ctx: &Ctx, spec: &str) -> Res<String> {
    if spec.starts_with('@') {
        return crate::groups::check(ctx, spec).map_err(|e| format!("--grant {spec}: {e}"));
    }
    let (secret, provider) = match spec.split_once('=') {
        Some(pair) => pair,
        None => (
            spec,
            presets::named_in(&ctx.state, spec).map_or(spec, |p| p.name),
        ),
    };
    if !ctx.secrets()?.iter().any(|s| s.name == secret) {
        return Err(format!(
            "--grant {spec}: unknown secret {secret}; add it with `vp secret add {secret} REF`, a reference into your password manager"
        ));
    }
    let preset = presets::find(&ctx.state, provider).map_err(|e| match spec.contains('=') {
        true => format!("--grant {spec}: {e}"),
        false => format!("--grant {spec}: no provider preset matches {secret}, so name one: --grant {secret}=PROVIDER (`vp providers` lists them)"),
    })?;
    if preset.host.is_none() {
        return Err(format!(
            "--grant {spec}: the {provider} preset has no host of its own, and --grant can't name one; add the machine without --grant, then vp grant {secret} --machine NAME --provider {provider} --host HOST"
        ));
    }
    Ok(format!("{secret}={provider}"))
}

pub fn grant_all(ctx: &Ctx, machine: &str, specs: &[String], ttl: u64) -> Res<Vec<String>> {
    let mut lines = vec![];
    for spec in specs {
        if let Some(group) = spec.strip_prefix('@') {
            for (g, _) in
                crate::groups::grant(ctx, group, machine, (ttl > 0).then_some(ttl), false)?
            {
                lines.push(format!(
                    "grant {} created: secret {} as {} for {} (group {group})",
                    g.id, g.secret, g.var, g.host
                ));
            }
            continue;
        }
        let (secret, provider) = spec.split_once('=').ok_or(format!("bad grant {spec}"))?;
        let ttl = format!("{ttl}s");
        let mut args = vec!["--machine", machine, "--provider", provider];
        if ttl != "0s" {
            args.extend(["--ttl", ttl.as_str()]);
        }
        let (g, _) = crate::grant(ctx, secret, &args)?;
        let host = g.host.clone();
        lines.push(format!(
            "grant {} created: secret {secret} as {} for {host} ({provider} preset)",
            g.id, g.var
        ));
    }
    Ok(lines)
}

fn distinct_vars(ctx: &Ctx, specs: &[String]) -> Res<()> {
    let mut seen: Vec<(&str, &str)> = vec![];
    for spec in specs.iter().filter(|s| !s.starts_with('@')) {
        let provider = spec.split_once('=').map_or(spec.as_str(), |(_, p)| p);
        let var = presets::find(&ctx.state, provider)?.var;
        if let Some((_, first)) = seen.iter().find(|(v, _)| *v == var) {
            return Err(format!(
                "--grant {first} and --grant {spec} would both set {var}, so one would replace the other; give each variable one grant"
            ));
        }
        seen.push((var, spec));
    }
    Ok(())
}

pub fn grant_flags(ctx: &Ctx, rest: &[&str]) -> Res<Vec<String>> {
    let mut specs = vec![];
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        match (*flag, it.next()) {
            ("--grant", Some(spec)) => specs.push(grant_spec(ctx, spec)?),
            _ => {
                return Err(format!(
                    "unknown option {flag}: vp machine add NAME IPS [--grant SECRET[=PROVIDER]]..."
                ));
            }
        }
    }
    distinct_vars(ctx, &specs)?;
    Ok(specs)
}

pub fn command(ctx: &Ctx, rest: &[&str]) -> Res<()> {
    match rest {
        ["list"] => {
            let now = now();
            for k in keys(ctx)? {
                let state = if k.left == 0 {
                    "used up".to_string()
                } else if k.expires <= now {
                    "expired".to_string()
                } else {
                    format!("{} left until {}", k.left, fmt_utc(k.expires))
                };
                println!(
                    "{}\t{}*\t{state}\t{}",
                    k.id,
                    k.prefix,
                    if k.grants.is_empty() {
                        "-".to_string()
                    } else {
                        k.grants.join(",")
                    }
                );
            }
            Ok(())
        }
        ["rm", id] => {
            let mut all = keys(ctx)?;
            let before = all.len();
            all.retain(|k| k.id != *id);
            if all.len() == before {
                return Err(format!("unknown machine key {id}"));
            }
            save(ctx, &all)?;
            println!(
                "machine key {id} removed: it enrolls no more machines. Machines it enrolled keep working until you revoke them (vp revoke --machine NAME)"
            );
            Ok(())
        }
        _ => create(ctx, rest),
    }
}

fn create(ctx: &Ctx, rest: &[&str]) -> Res<()> {
    const USE: &str = "usage: vp machine key --count N [--ttl 1h] [--name-prefix PREFIX] [--grant SECRET[=PROVIDER]]... [--grant-ttl D]";
    let (mut count, mut ttl, mut prefix, mut grants, mut grant_ttl) =
        (None, 3600, "swarm-".to_string(), vec![], 0);
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        let val = it.next().ok_or(format!("{flag} needs a value; {USE}"))?;
        match *flag {
            "--count" => {
                count = Some(
                    val.parse::<u64>()
                        .ok()
                        .filter(|n| (1..=MAX_COUNT).contains(n))
                        .ok_or(format!("--count {val}: a number from 1 to {MAX_COUNT}"))?,
                )
            }
            "--ttl" => ttl = crate::parse_ttl(val)?,
            "--name-prefix" => prefix = crate::clean("name", val)?,
            "--grant" => grants.push(grant_spec(ctx, val)?),
            "--grant-ttl" => grant_ttl = crate::parse_ttl(val)?,
            _ => return Err(format!("unknown option {flag}; {USE}")),
        }
    }
    distinct_vars(ctx, &grants)?;
    let count = count.ok_or(format!(
        "--count is required: how many machines this key may enroll; {USE}"
    ))?;
    let key = format!("vpk_{}", random_hex(24)?);
    let id = random_hex(4)?;
    let mut all = keys(ctx)?;
    all.push(Key {
        id: id.clone(),
        hash: sha256_hex(key.as_bytes()),
        prefix: prefix.clone(),
        left: count,
        expires: now() + ttl,
        grants: grants.clone(),
        grant_ttl,
    });
    save(ctx, &all)?;
    let broker = vp_machine::run::broker_url();
    let granted = match (grants.is_empty(), grant_ttl) {
        (true, _) => "nothing (grant each machine yourself)".to_string(),
        (false, 0) => grants.join(", "),
        (false, t) => format!(
            "{}, each grant ending {t}s after its machine enrolls",
            grants.join(", ")
        ),
    };
    println!(
        "machine key {id}: enrolls up to {count} machine(s), named {prefix}1, {prefix}2 and on, until {}, each granted: {granted}",
        fmt_utc(now() + ttl)
    );
    println!(
        "Each machine gets its own token; the key itself reaches nothing else. Keep it out of logs and chats; vp machine key rm {id} stops it."
    );
    println!("key: {key}");
    println!("On each machine, with the key in $VP_MACHINE_KEY:");
    println!(
        "  {}",
        crate::endpoint::install_line(&broker, "$VP_MACHINE_KEY").replace(
            "'Authorization: Bearer $VP_MACHINE_KEY'",
            "\"Authorization: Bearer $VP_MACHINE_KEY\""
        )
    );
    println!("  (or, with vp already installed: VP_BROKER={broker} vp enroll \"$VP_MACHINE_KEY\")");
    Ok(())
}

pub fn valid(ctx: &Ctx, presented: &str) -> bool {
    let hash = sha256_hex(presented.as_bytes());
    keys(ctx).is_ok_and(|ks| {
        ks.iter()
            .any(|k| k.hash == hash && k.left > 0 && k.expires > now())
    })
}

pub fn known(ctx: &Ctx, presented: &str) -> bool {
    let hash = sha256_hex(presented.as_bytes());
    let Ok(ks) = keys(ctx) else { return true };
    ks.iter().any(|k| k.hash == hash)
}

pub fn enroll(ctx: &Ctx, presented: &str, after: Option<u64>) -> Res<Option<(String, String)>> {
    let hash = sha256_hex(presented.as_bytes());
    let mut all = keys(ctx)?;
    let Some(k) = all.iter_mut().find(|k| k.hash == hash) else {
        return Ok(None);
    };
    if k.left == 0 || k.expires <= now() {
        return Err(format!(
            "machine key {} is {}; ask the owner for a new one (vp machine key)",
            k.id,
            if k.left == 0 { "used up" } else { "expired" }
        ));
    }
    for spec in &k.grants {
        grant_spec(ctx, spec).map_err(|e| format!("machine key {} can't make its grants ({e}); nothing was enrolled. Ask the owner to fix the secret or make a new key", k.id))?;
    }
    let mut machines = ctx.machines()?;
    let n = (1..)
        .find(|n| {
            !machines
                .iter()
                .any(|m| m.name == format!("{}{n}", k.prefix))
        })
        .unwrap_or(1);
    let name = format!("{}{n}", k.prefix);
    let mut m = Machine {
        name: name.clone(),
        ips: vec!["0.0.0.0/0".into(), "::/0".into()],
        token: MachineToken::Address,
    };
    let token = m.issue_token()?;
    machines.push(m);
    k.left -= 1;
    let (id, grants, grant_ttl) = (k.id.clone(), k.grants.clone(), k.grant_ttl);
    save(ctx, &all)?;
    ctx.save_machines(&machines)?;
    let granted = match after {
        Some(after) => crate::endpoint::set_leave_deadline(ctx, &name, after)
            .and_then(|_| grant_all(ctx, &name, &grants, grant_ttl)),
        None => grant_all(ctx, &name, &grants, grant_ttl),
    };
    match granted {
        Ok(lines) => {
            for line in lines {
                eprintln!("vp serve: machine key {id}: {line}");
            }
            Ok(Some((name, token)))
        }
        Err(e) => match undo_enroll(ctx, &name, &id) {
            Ok(()) => Err(format!(
                "machine key {id} couldn't finish enrolling {name} ({e}); nothing was enrolled, and the key keeps its slot"
            )),
            Err(u) => Err(format!(
                "machine key {id} couldn't finish enrolling {name} ({e}) and couldn't undo the enrollment ({u}); {name} exists with a token nobody received, so remove it: vp machine rm {name}"
            )),
        },
    }
}

fn undo_enroll(ctx: &Ctx, name: &str, key_id: &str) -> Res<()> {
    crate::forget_removed_machine(ctx, name)?;
    let mut machines = ctx.machines()?;
    machines.retain(|m| m.name != name);
    ctx.save_machines(&machines)?;
    let mut all = keys(ctx)?;
    if let Some(k) = all.iter_mut().find(|k| k.id == key_id) {
        k.left += 1;
        save(ctx, &all)?;
    }
    Ok(())
}
