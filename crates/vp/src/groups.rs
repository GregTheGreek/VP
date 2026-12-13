use crate::{Ctx, Grant, MachineToken, Res, Secret, ask, audit, now, store};
use vp_machine::write_private;

const GROUPS: &str = "groups.tsv";
const HOLDS: &str = "group-holds.tsv";
const USAGE: &str = "usage: vp group list | vp group add GROUP SECRET... | vp group add GROUP --from SCHEME[:PLACE] | vp group rm GROUP SECRET... | vp group delete GROUP | vp group follow GROUP [off]";

pub struct Group {
    pub name: String,
    pub follow: bool,
    pub members: Vec<String>,
}

pub struct Hold {
    pub group: String,
    pub machine: String,
    pub expires: u64,
    pub read_only: bool,
    pub granted: Vec<(String, String)>,
}

impl Hold {
    pub fn live(&self, now: u64) -> bool {
        self.expires == 0 || self.expires > now
    }
}

pub fn groups(ctx: &Ctx) -> Res<Vec<Group>> {
    ctx.read_rows(GROUPS)?
        .into_iter()
        .map(|r| match r.as_slice() {
            [name, follow, members @ ..] => Ok(Group {
                name: name.clone(),
                follow: follow == "1",
                members: members.iter().filter(|m| !m.is_empty()).cloned().collect(),
            }),
            _ => Err(format!("{GROUPS}: malformed row")),
        })
        .collect()
}

fn save_groups(ctx: &Ctx, groups: &[Group]) -> Res<()> {
    let body: String = groups
        .iter()
        .map(|g| {
            let mut row = vec![g.name.as_str(), if g.follow { "1" } else { "0" }];
            row.extend(g.members.iter().map(String::as_str));
            row.join("\t") + "\n"
        })
        .collect();
    write_private(&ctx.state.join(GROUPS), &body)
}

pub fn holds(ctx: &Ctx) -> Res<Vec<Hold>> {
    ctx.read_rows(HOLDS)?
        .into_iter()
        .map(|r| match r.as_slice() {
            [group, machine, expires, read_only, granted @ ..] if granted.len() % 2 == 0 => {
                Ok(Hold {
                    group: group.clone(),
                    machine: machine.clone(),
                    expires: expires
                        .parse()
                        .map_err(|_| format!("{HOLDS}: bad expiry"))?,
                    read_only: read_only == "1",
                    granted: granted
                        .chunks(2)
                        .map(|p| (p[0].clone(), p[1].clone()))
                        .collect(),
                })
            }
            _ => Err(format!("{HOLDS}: malformed row")),
        })
        .collect()
}

fn save_holds(ctx: &Ctx, holds: &[Hold]) -> Res<()> {
    let body: String = holds
        .iter()
        .map(|h| {
            let expires = h.expires.to_string();
            let mut row = vec![
                h.group.as_str(),
                h.machine.as_str(),
                expires.as_str(),
                if h.read_only { "1" } else { "0" },
            ];
            for (s, id) in &h.granted {
                row.extend([s.as_str(), id.as_str()]);
            }
            row.join("\t") + "\n"
        })
        .collect();
    write_private(&ctx.state.join(HOLDS), &body)
}

fn group_name(v: &str) -> Res<String> {
    let v = v.strip_prefix('@').unwrap_or(v);
    let ok = !v.is_empty()
        && v.len() <= 40
        && v.starts_with(|c: char| c.is_ascii_lowercase() || c.is_ascii_digit())
        && v.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
    if ok {
        Ok(v.to_string())
    } else {
        Err(format!(
            "invalid group name {v:?}: lowercase letters, digits and -, such as dev or marketing"
        ))
    }
}

fn find(ctx: &Ctx, name: &str) -> Res<Group> {
    let name = group_name(name)?;
    groups(ctx)?
        .into_iter()
        .find(|g| g.name == name)
        .ok_or(format!(
            "unknown group {name}; make it with vp group add {name} SECRET..."
        ))
}

pub fn member_var(ctx: &Ctx, secret: &str) -> String {
    match crate::presets::find(&ctx.state, secret) {
        Ok(p) if p.host.is_some() => p.var.to_string(),
        _ => secret.to_uppercase().replace('-', "_"),
    }
}

fn member_flags(
    ctx: &Ctx,
    known: &[Secret],
    seen: &mut Vec<(String, Option<String>)>,
    secret: &str,
    hold: &Hold,
) -> Res<Vec<String>> {
    let mut flags = vec!["--machine".to_string(), hold.machine.clone()];
    match crate::presets::find(&ctx.state, secret) {
        Ok(p) if p.host.is_some() => flags.extend(["--provider".into(), secret.into()]),
        _ => match crate::item_website(known, secret, seen) {
            Some(host) => flags.extend(["--host".into(), host]),
            None => {
                return Err(format!(
                    "no host: no provider preset is named {secret} and its item names no website; grant it on its own with vp grant {secret} --machine {} --host HOST",
                    hold.machine
                ));
            }
        },
    }
    if hold.expires > 0 {
        let left = hold.expires.saturating_sub(now());
        if left == 0 {
            return Err(format!(
                "{}'s hold on group {} has expired",
                hold.machine, hold.group
            ));
        }
        flags.extend(["--ttl".into(), format!("{left}s")]);
    }
    if hold.read_only {
        flags.push("--read-only".into());
    }
    Ok(flags)
}

fn add_member_grant(
    ctx: &Ctx,
    grants: &mut Vec<Grant>,
    known: &[Secret],
    seen: &mut Vec<(String, Option<String>)>,
    secret: &str,
    hold: &Hold,
) -> Res<(Grant, Option<String>)> {
    let flags = member_flags(ctx, known, seen, secret, hold)?;
    let flags: Vec<&str> = flags.iter().map(String::as_str).collect();
    crate::add_grant(ctx, grants, secret, &flags, None, None)
}

pub fn grant(
    ctx: &Ctx,
    group: &str,
    machine: &str,
    ttl: Option<u64>,
    read_only: bool,
) -> Res<Vec<(Grant, Option<String>)>> {
    let g = find(ctx, group)?;
    if g.members.is_empty() {
        return Err(format!(
            "group {} has no secrets yet; add some with vp group add {} SECRET...",
            g.name, g.name
        ));
    }
    let mut hold = Hold {
        group: g.name.clone(),
        machine: machine.to_string(),
        expires: ttl.map_or(0, |t| now() + t),
        read_only,
        granted: vec![],
    };
    let known = ctx.secrets()?;
    let (mut seen, mut grants) = (vec![], ctx.grants()?);
    let (mut made, mut problems): (Vec<(Grant, Option<String>)>, Vec<String>) = (vec![], vec![]);
    for s in &g.members {
        match add_member_grant(ctx, &mut grants, &known, &mut seen, s, &hold) {
            Ok(m) => made.push(m),
            Err(e) => problems.push(format!("{s}: {}", e.lines().next().unwrap_or(""))),
        }
    }
    for (i, (a, _)) in made.iter().enumerate() {
        if let Some((b, _)) = made[..i].iter().find(|(b, _)| b.var == a.var) {
            problems.push(format!(
                "{} and {} would both set {}, so one would replace the other",
                b.secret, a.secret, a.var
            ));
        }
    }
    if !problems.is_empty() {
        return Err(format!(
            "group {}: nothing granted to {machine}:\n  {}",
            g.name,
            problems.join("\n  ")
        ));
    }
    let rows: Vec<String> = made.iter().map(|(m, _)| audit::row("issued", m)).collect();
    ctx.save_pruned(grants, ctx.retain()?, &rows)?;
    hold.granted = made
        .iter()
        .map(|(m, _)| (m.secret.clone(), m.id.clone()))
        .collect();
    let mut all = holds(ctx)?;
    all.retain(|h| !(h.group == g.name && h.machine == machine));
    all.push(hold);
    save_holds(ctx, &all)?;
    Ok(made)
}

pub fn grant_cli(ctx: &Ctx, group: &str, rest: &[&str]) -> Res<Vec<(Grant, Option<String>)>> {
    const USE: &str = "usage: vp grant @GROUP --machine NAME [--ttl D] [--read-only]: each secret in the group goes to its provider preset's host or its item's website";
    let (mut machine, mut ttl, mut read_only) = (None, None, false);
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        match *flag {
            "--read-only" => read_only = true,
            "--machine" => machine = Some(*it.next().ok_or(USE)?),
            "--ttl" => ttl = Some(crate::parse_ttl(it.next().ok_or(USE)?)?),
            f => {
                return Err(format!(
                    "{f}: a group grant takes only --machine, --ttl and --read-only; {USE}"
                ));
            }
        }
    }
    let machine = machine.ok_or(USE)?;
    if !ctx.machines()?.iter().any(|m| m.name == machine) {
        return Err(format!(
            "unknown machine {machine}; add it with `vp machine add`"
        ));
    }
    grant(ctx, group, machine, ttl, read_only)
}

pub fn check(ctx: &Ctx, spec: &str) -> Res<String> {
    find(ctx, spec).map(|g| format!("@{}", g.name))
}

pub fn grant_member(
    ctx: &Ctx,
    group: &str,
    machine: &str,
    secret: &str,
) -> Res<(Grant, Option<String>)> {
    let g = find(ctx, group)?;
    if !g.members.iter().any(|m| m == secret) {
        return Err(format!("{secret} is no longer in group {}", g.name));
    }
    let now = now();
    let mut all = holds(ctx)?;
    let hold = all
        .iter_mut()
        .find(|h| h.group == g.name && h.machine == machine && h.live(now))
        .ok_or(format!("{machine} no longer holds group {}", g.name))?;
    let (known, mut grants) = (ctx.secrets()?, ctx.grants()?);
    let made = add_member_grant(ctx, &mut grants, &known, &mut vec![], secret, hold)?;
    ctx.save_pruned(grants, ctx.retain()?, &[audit::row("issued", &made.0)])?;
    hold.granted.retain(|(s, _)| s != secret);
    hold.granted.push((secret.to_string(), made.0.id.clone()));
    save_holds(ctx, &all)?;
    Ok(made)
}

fn live_holders(ctx: &Ctx, group: &str) -> Res<Vec<String>> {
    let (now, machines) = (now(), ctx.machines()?);
    Ok(holds(ctx)?
        .into_iter()
        .filter(|h| {
            h.group == group
                && h.live(now)
                && machines
                    .iter()
                    .any(|m| m.name == h.machine && m.token != MachineToken::Revoked)
        })
        .map(|h| h.machine)
        .collect())
}

fn joined(ctx: &Ctx, g: &Group, added: &[String]) -> Res<Vec<String>> {
    let mut out = vec![];
    for machine in live_holders(ctx, &g.name)? {
        for secret in added {
            if !g.follow {
                ask::group(
                    ctx,
                    &g.name,
                    &machine,
                    secret,
                    &member_var(ctx, secret),
                    None,
                )?;
                out.push(format!(
                    "{machine} holds group {}: it gets {secret} once you approve the ask on the owner page",
                    g.name
                ));
                continue;
            }
            match grant_member(ctx, &g.name, &machine, secret) {
                Ok((made, _)) => {
                    ask::group(ctx, &g.name, &machine, secret, &made.var, Some(&made))?;
                    out.push(format!(
                        "grant {} created: secret {secret} as {} for {} on {machine}, which holds group {}",
                        made.id, made.var, made.host, g.name
                    ));
                }
                Err(e) => out.push(format!(
                    "{machine} holds group {} but can't get {secret}: {}",
                    g.name,
                    e.lines().next().unwrap_or("")
                )),
            }
        }
    }
    Ok(out)
}

fn revoke_through(
    ctx: &Ctx,
    group: &str,
    machine: Option<&str>,
    secrets: Option<&[String]>,
) -> Res<usize> {
    let mut all = holds(ctx)?;
    let mut ids = vec![];
    for h in all
        .iter_mut()
        .filter(|h| h.group == group && machine.is_none_or(|m| h.machine == m))
    {
        h.granted.retain(|(s, id)| {
            let leaving = secrets.is_none_or(|ss| ss.contains(s));
            if leaving {
                ids.push(id.clone());
            }
            !leaving
        });
    }
    if secrets.is_none() {
        all.retain(|h| !(h.group == group && machine.is_none_or(|m| h.machine == m)));
    }
    save_holds(ctx, &all)?;
    crate::revoke_matching(ctx, |g| ids.contains(&g.id))
}

pub fn revoke(ctx: &Ctx, group: &str, machine: &str) -> Res<usize> {
    let name = group_name(group)?;
    if !holds(ctx)?
        .iter()
        .any(|h| h.group == name && h.machine == machine)
    {
        return Err(format!("{machine} doesn't hold group {name}"));
    }
    revoke_through(ctx, &name, Some(machine), None)
}

pub fn forget_machine(ctx: &Ctx, machine: &str) -> Res<()> {
    let mut all = holds(ctx)?;
    let before = all.len();
    all.retain(|h| h.machine != machine);
    if all.len() == before {
        return Ok(());
    }
    save_holds(ctx, &all)
}

pub fn forget_secret(ctx: &Ctx, secret: &str) -> Res<()> {
    let mut gs = groups(ctx)?;
    if !gs.iter().any(|g| g.members.iter().any(|m| m == secret)) {
        return Ok(());
    }
    for g in &mut gs {
        g.members.retain(|m| m != secret);
    }
    save_groups(ctx, &gs)?;
    let mut all = holds(ctx)?;
    for h in &mut all {
        h.granted.retain(|(s, _)| s != secret);
    }
    save_holds(ctx, &all)
}

fn from_place(spec: &str, known: &[Secret]) -> Res<(Vec<String>, usize)> {
    let (scheme, place) = spec.split_once(':').unwrap_or((spec, ""));
    let st = store::by_scheme(scheme).ok_or(format!("--from {spec}: unknown store {scheme}"))?;
    let keys = if place.is_empty() {
        st.list()?
    } else {
        st.list_place(place)?
    };
    let mut names = vec![];
    let mut missing = 0;
    for (reference, _) in keys {
        let src = store::source(st, &reference);
        match known
            .iter()
            .find(|s| crate::signing::credential_source(&s.source) == src)
        {
            Some(s) if !names.contains(&s.name) => names.push(s.name.clone()),
            Some(_) => {}
            None => missing += 1,
        }
    }
    Ok((names, missing))
}

pub fn cli(ctx: &Ctx, args: &[&str]) -> Res<()> {
    match args {
        [] | ["list"] => {
            let (all, now) = (holds(ctx)?, now());
            for g in groups(ctx)? {
                let holders: Vec<&str> = all
                    .iter()
                    .filter(|h| h.group == g.name && h.live(now))
                    .map(|h| h.machine.as_str())
                    .collect();
                println!(
                    "{}\t{}\t{}\t{}",
                    g.name,
                    if g.follow {
                        "follows new secrets"
                    } else {
                        "asks before granting new secrets"
                    },
                    if g.members.is_empty() {
                        "-".into()
                    } else {
                        g.members.join(",")
                    },
                    if holders.is_empty() {
                        "-".into()
                    } else {
                        holders.join(",")
                    }
                );
            }
            Ok(())
        }
        ["add", group, "--from", spec] => {
            let known = ctx.secrets()?;
            let (names, missing) = from_place(spec, &known)?;
            if missing > 0 {
                eprintln!(
                    "{missing} key(s) in {spec} aren't secrets on this broker yet, so they were left out: vp store import {} adds them",
                    spec.split(':').next().unwrap_or(spec)
                );
            }
            if names.is_empty() {
                return Err(format!(
                    "{spec} holds no secret this broker has; nothing changed"
                ));
            }
            add(ctx, group, &names)
        }
        ["add", group, secrets @ ..] if !secrets.is_empty() => {
            let names: Vec<String> = secrets.iter().map(|s| s.to_string()).collect();
            add(ctx, group, &names)
        }
        ["rm", group, secrets @ ..] if !secrets.is_empty() => {
            let name = group_name(group)?;
            let mut gs = groups(ctx)?;
            let g = gs
                .iter_mut()
                .find(|g| g.name == name)
                .ok_or(format!("unknown group {name}"))?;
            let leaving: Vec<String> = secrets
                .iter()
                .filter(|s| g.members.iter().any(|m| m == *s))
                .map(|s| s.to_string())
                .collect();
            if let Some(s) = secrets.iter().find(|s| !leaving.iter().any(|l| l == *s)) {
                return Err(format!("{s} is not in group {name}; nothing changed"));
            }
            g.members.retain(|m| !leaving.contains(m));
            save_groups(ctx, &gs)?;
            let n = revoke_through(ctx, &name, None, Some(&leaving))?;
            ctx.apply(true)?;
            println!(
                "group {name}: removed {}; revoked {n} grant(s) made through the group (grants made directly stay)",
                leaving.join(", ")
            );
            Ok(())
        }
        ["delete", group] => {
            let name = group_name(group)?;
            let mut gs = groups(ctx)?;
            let before = gs.len();
            gs.retain(|g| g.name != name);
            if gs.len() == before {
                return Err(format!("unknown group {name}"));
            }
            save_groups(ctx, &gs)?;
            let n = revoke_through(ctx, &name, None, None)?;
            ctx.apply(true)?;
            println!(
                "group {name} deleted; revoked {n} grant(s) made through it (grants made directly stay)"
            );
            Ok(())
        }
        ["follow", group, rest @ ..] if rest.is_empty() || rest == ["off"] => {
            let name = group_name(group)?;
            let mut gs = groups(ctx)?;
            let g = gs
                .iter_mut()
                .find(|g| g.name == name)
                .ok_or(format!("unknown group {name}"))?;
            g.follow = rest.is_empty();
            save_groups(ctx, &gs)?;
            if rest.is_empty() {
                println!(
                    "group {name}: a secret added to it is granted at once to every machine that holds it, each grant audited and notified"
                );
            } else {
                println!(
                    "group {name}: a secret added to it waits for your approval on each machine that holds it"
                );
            }
            Ok(())
        }
        _ => Err(USAGE.into()),
    }
}

fn add(ctx: &Ctx, group: &str, secrets: &[String]) -> Res<()> {
    let name = group_name(group)?;
    let known = ctx.secrets()?;
    if let Some(s) = secrets
        .iter()
        .find(|s| !known.iter().any(|k| k.name == **s))
    {
        return Err(format!(
            "unknown secret {s}; add it with vp secret add, or vp store import; nothing changed"
        ));
    }
    let mut gs = groups(ctx)?;
    let created = !gs.iter().any(|g| g.name == name);
    if created {
        gs.push(Group {
            name: name.clone(),
            follow: false,
            members: vec![],
        });
    }
    let g = gs.iter_mut().find(|g| g.name == name).expect("just added");
    let mut added = vec![];
    for s in secrets {
        if !g.members.contains(s) && !added.contains(s) {
            added.push(s.clone());
        }
    }
    g.members.extend(added.iter().cloned());
    save_groups(ctx, &gs)?;
    let g = gs.into_iter().find(|g| g.name == name).expect("saved");
    let notes = joined(ctx, &g, &added)?;
    if g.follow && !notes.is_empty() {
        ctx.apply(true)?;
    }
    println!(
        "group {name}{}: {} secret(s) added ({}), {} in all",
        if created { " created" } else { "" },
        added.len(),
        if added.is_empty() {
            "-".into()
        } else {
            added.join(", ")
        },
        g.members.len()
    );
    for n in notes {
        println!("{n}");
    }
    Ok(())
}
