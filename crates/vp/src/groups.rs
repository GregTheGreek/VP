use crate::{Ctx, Grant, Machine, MachineToken, Res, Secret, ask, audit, now, store};
use vp_machine::write_private;

const GROUPS: &str = "groups.tsv";
const TITLES: &str = "group-titles.tsv";
const HOLDS: &str = "group-holds.tsv";
const LEADERS: &str = "group-leaders.tsv";
const LED: &str = "group-led.tsv";
const USAGE: &str = "usage: vp group list | vp group add GROUP SECRET... | vp group add GROUP --from SCHEME[:PLACE] | vp group rm GROUP SECRET... | vp group delete GROUP | vp group follow GROUP [off] | vp group leader GROUP --machine NAME --max N | vp group leader GROUP off";

pub struct Group {
    pub name: String,
    pub title: String,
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

impl Group {
    pub fn label(&self) -> String {
        if self.title == self.name {
            self.name.clone()
        } else {
            format!("{} ({})", self.title, self.name)
        }
    }
}

pub fn groups(ctx: &Ctx) -> Res<Vec<Group>> {
    let titles = ctx.read_rows(TITLES)?;
    ctx.read_rows(GROUPS)?
        .into_iter()
        .map(|r| match r.as_slice() {
            [name, follow, members @ ..] => Ok(Group {
                name: name.clone(),
                title: titles
                    .iter()
                    .find(|t| t.len() == 2 && t[0] == *name)
                    .map_or(name.clone(), |t| t[1].clone()),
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
    let titles: String = groups
        .iter()
        .filter(|g| g.title != g.name)
        .map(|g| format!("{}\t{}\n", g.name, g.title))
        .collect();
    write_private(&ctx.state.join(TITLES), &titles)?;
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

const KEY_MAX: usize = 40;
const TITLE_MAX: usize = 60;

fn title_of(spec: &str) -> Res<String> {
    let spec = spec.strip_prefix('@').unwrap_or(spec);
    let title = spec.split_whitespace().collect::<Vec<_>>().join(" ");
    if title.is_empty() || title.chars().count() > TITLE_MAX || title.contains(char::is_control) {
        return Err(format!(
            "invalid group name {spec:?}: up to {TITLE_MAX} characters, such as Personal assistants or dev"
        ));
    }
    Ok(title)
}

fn same_title(a: &str, b: &str) -> bool {
    a.to_lowercase() == b.to_lowercase()
}

fn position(gs: &[Group], title: &str) -> Option<usize> {
    gs.iter()
        .position(|g| g.name == title)
        .or_else(|| gs.iter().position(|g| same_title(&g.title, title)))
}

fn new_key(gs: &[Group], title: &str) -> String {
    let mut slug = String::new();
    for c in title.chars() {
        if c.is_ascii_alphanumeric() {
            slug.push(c.to_ascii_lowercase());
        } else if !slug.is_empty() && !slug.ends_with('-') {
            slug.push('-');
        }
    }
    let slug = slug.trim_end_matches('-');
    let slug = if slug.is_empty() { "group" } else { slug };
    let fit = |base: &str, suffix: &str| {
        let mut base = base[..base.len().min(KEY_MAX - suffix.len())].to_string();
        while base.ends_with('-') {
            base.pop();
        }
        base + suffix
    };
    (1..)
        .map(|n| {
            fit(
                slug,
                &if n == 1 {
                    String::new()
                } else {
                    format!("-{n}")
                },
            )
        })
        .find(|k| !gs.iter().any(|g| g.name == *k))
        .expect("a free key")
}

fn find(ctx: &Ctx, spec: &str) -> Res<Group> {
    let title = title_of(spec)?;
    let mut gs = groups(ctx)?;
    match position(&gs, &title) {
        Some(i) => Ok(gs.swap_remove(i)),
        None => Err(format!(
            "unknown group {title}; make it with vp group add {} SECRET...",
            if title.contains(' ') {
                format!("{title:?}")
            } else {
                title.clone()
            }
        )),
    }
}

fn at(gs: &[Group], spec: &str) -> Res<usize> {
    let title = title_of(spec)?;
    position(gs, &title).ok_or(format!("unknown group {title}"))
}

fn key_of(ctx: &Ctx, spec: &str) -> Res<String> {
    let title = title_of(spec)?;
    let gs = groups(ctx)?;
    Ok(position(&gs, &title).map_or(title, |i| gs[i].name.clone()))
}

pub fn member_var(ctx: &Ctx, secret: &str) -> String {
    match crate::presets::named_in(&ctx.state, secret) {
        Some(p) if p.host.is_some() => p.var.to_string(),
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
    match crate::presets::named_in(&ctx.state, secret) {
        Some(p) if p.host.is_some() => flags.extend(["--provider".into(), p.name.into()]),
        _ => match crate::item_website(known, secret, seen) {
            Some(host) => flags.extend(["--host".into(), host]),
            None => {
                return Err(format!(
                    "no host: no provider preset matches {secret} and its item names no website; grant it on its own with vp grant {secret} --machine {} --host HOST",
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
            g.label(),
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
                    g.label()
                ));
                continue;
            }
            match grant_member(ctx, &g.name, &machine, secret) {
                Ok((made, _)) => {
                    ask::group(ctx, &g.name, &machine, secret, &made.var, Some(&made))?;
                    out.push(format!(
                        "grant {} created: secret {secret} as {} for {} on {machine}, which holds group {}",
                        made.id, made.var, made.host, g.label()
                    ));
                }
                Err(e) => out.push(format!(
                    "{machine} holds group {} but can't get {secret}: {}",
                    g.label(),
                    e.lines().next().unwrap_or("")
                )),
            }
        }
    }
    Ok(out)
}

pub fn follow_entry(ctx: &Ctx, secret: &str, siblings: &[String]) -> Res<Vec<String>> {
    let mut gs = groups(ctx)?;
    let mut joined_to = vec![];
    for g in gs.iter_mut().filter(|g| {
        !g.members.iter().any(|m| m == secret) && g.members.iter().any(|m| siblings.contains(m))
    }) {
        g.members.push(secret.to_string());
        joined_to.push(g.name.clone());
    }
    if joined_to.is_empty() {
        return Ok(vec![]);
    }
    save_groups(ctx, &gs)?;
    let mut out = vec![];
    for g in gs.iter().filter(|g| joined_to.contains(&g.name)) {
        out.push(format!(
            "group {}: {secret} joined, with the rest of its entry",
            g.label()
        ));
        for machine in live_holders(ctx, &g.name)? {
            match grant_member(ctx, &g.name, &machine, secret) {
                Ok((made, _)) => out.push(format!(
                    "grant {} created: secret {secret} as {} for {} on {machine}, which holds group {}",
                    made.id, made.var, made.host, g.label()
                )),
                Err(e) => out.push(format!(
                    "{machine} holds group {} but can't get {secret}: {}",
                    g.label(),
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
    let name = key_of(ctx, group)?;
    if !holds(ctx)?
        .iter()
        .any(|h| h.group == name && h.machine == machine)
    {
        return Err(format!("{machine} doesn't hold group {name}"));
    }
    revoke_through(ctx, &name, Some(machine), None)
}

pub struct Leader {
    pub group: String,
    pub machine: String,
    pub max: u64,
}

pub fn leaders(ctx: &Ctx) -> Res<Vec<Leader>> {
    ctx.read_rows(LEADERS)?
        .into_iter()
        .map(|r| match r.as_slice() {
            [group, machine, max] => Ok(Leader {
                group: group.clone(),
                machine: machine.clone(),
                max: max.parse().map_err(|_| format!("{LEADERS}: bad max"))?,
            }),
            _ => Err(format!("{LEADERS}: malformed row")),
        })
        .collect()
}

fn save_leaders(ctx: &Ctx, all: &[Leader]) -> Res<()> {
    let body: String = all
        .iter()
        .map(|l| format!("{}\t{}\t{}\n", l.group, l.machine, l.max))
        .collect();
    write_private(&ctx.state.join(LEADERS), &body)
}

pub fn led(ctx: &Ctx) -> Res<Vec<[String; 3]>> {
    ctx.read_rows(LED)?
        .into_iter()
        .map(|r| match r.as_slice() {
            [group, leader, machine] => Ok([group.clone(), leader.clone(), machine.clone()]),
            _ => Err(format!("{LED}: malformed row")),
        })
        .collect()
}

fn save_led(ctx: &Ctx, rows: &[[String; 3]]) -> Res<()> {
    let body: String = rows.iter().map(|r| r.join("\t") + "\n").collect();
    write_private(&ctx.state.join(LED), &body)
}

pub fn leader_enroll(ctx: &Ctx, leader: &str, group: &str) -> Res<(String, String)> {
    let g = find(ctx, group)?;
    let l = leaders(ctx)?
        .into_iter()
        .find(|l| l.group == g.name && l.machine == leader)
        .ok_or(format!(
            "{leader} is not the leader of group {}; the owner makes it one with vp group leader {} --machine {leader} --max N",
            g.name, g.name
        ))?;
    let mut machines = ctx.machines()?;
    let mut rows = led(ctx)?;
    rows.retain(|r| machines.iter().any(|m| m.name == r[2]));
    let mine = rows
        .iter()
        .filter(|r| r[0] == g.name && r[1] == leader)
        .count() as u64;
    if mine >= l.max {
        return Err(format!(
            "{leader} already has {mine} machine(s) in group {}, its limit; remove one with vp group remove NAME first",
            g.name
        ));
    }
    let prefix = format!("{leader}-{}-", g.name);
    let n = (1..)
        .find(|n| !machines.iter().any(|m| m.name == format!("{prefix}{n}")))
        .expect("a free name");
    let name = crate::clean("name", &format!("{prefix}{n}"))?;
    let mut m = Machine {
        name: name.clone(),
        ips: vec!["0.0.0.0/0".into(), "::/0".into()],
        token: MachineToken::Address,
    };
    let code = m.issue_enroll_code()?;
    machines.push(m);
    ctx.save_machines(&machines)?;
    if let Err(e) = grant(ctx, &g.name, &name, None, false) {
        machines.retain(|m| m.name != name);
        ctx.save_machines(&machines)?;
        return Err(e);
    }
    rows.push([g.name.clone(), leader.to_string(), name.clone()]);
    save_led(ctx, &rows)?;
    Ok((name, code))
}

pub fn leader_remove(ctx: &Ctx, leader: &str, machine: &str) -> Res<()> {
    if !led(ctx)?.iter().any(|r| r[1] == leader && r[2] == machine) {
        return Err(format!(
            "{machine} is not a machine {leader} enrolled; a group leader removes only its own"
        ));
    }
    crate::remove_machine(ctx, machine)
}

pub fn forget_machine(ctx: &Ctx, machine: &str) -> Res<()> {
    let mut ls = leaders(ctx)?;
    if ls.iter().any(|l| l.machine == machine) {
        ls.retain(|l| l.machine != machine);
        save_leaders(ctx, &ls)?;
    }
    let mut rows = led(ctx)?;
    if rows.iter().any(|r| r[1] == machine || r[2] == machine) {
        rows.retain(|r| r[1] != machine && r[2] != machine);
        save_led(ctx, &rows)?;
    }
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
            let (all, now, ls) = (holds(ctx)?, now(), leaders(ctx)?);
            for g in groups(ctx)? {
                let leader = ls
                    .iter()
                    .find(|l| l.group == g.name)
                    .map_or("-".to_string(), |l| {
                        format!("led by {} (up to {} at once)", l.machine, l.max)
                    });
                let holders: Vec<&str> = all
                    .iter()
                    .filter(|h| h.group == g.name && h.live(now))
                    .map(|h| h.machine.as_str())
                    .collect();
                println!(
                    "{}\t{}\t{}\t{}\t{leader}\t{}",
                    g.name,
                    if g.follow {
                        "gives new secrets right away"
                    } else {
                        "asks before giving new secrets"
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
                    },
                    g.title
                );
            }
            Ok(())
        }
        ["add" | "rm" | "delete" | "follow", ..] => {
            println!("{}", edit(ctx, args)?);
            Ok(())
        }
        ["leader", group, "--machine", machine, "--max", max] => {
            let g = find(ctx, group)?;
            let max: u64 = max
                .parse()
                .ok()
                .filter(|n| (1..=1000).contains(n))
                .ok_or(format!("--max {max}: a number from 1 to 1000"))?;
            if !ctx
                .machines()?
                .iter()
                .any(|m| m.name == *machine && m.token != MachineToken::Revoked)
            {
                return Err(format!(
                    "unknown machine {machine}; add it with vp machine add"
                ));
            }
            let mut ls = leaders(ctx)?;
            ls.retain(|l| l.group != g.name);
            ls.push(Leader {
                group: g.name.clone(),
                machine: machine.to_string(),
                max,
            });
            save_leaders(ctx, &ls)?;
            println!(
                "{machine} leads group {}: with its own token it can enroll up to {max} machine(s) at once that hold the group (vp group enroll {} on {machine}) and remove the ones it enrolled. It can't change the group. vp group leader {} off stops it.",
                g.name, g.name, g.name
            );
            Ok(())
        }
        ["leader", group, "off"] => {
            let name = key_of(ctx, group)?;
            let mut ls = leaders(ctx)?;
            let before = ls.len();
            ls.retain(|l| l.group != name);
            if ls.len() == before {
                return Err(format!("group {name} has no leader"));
            }
            save_leaders(ctx, &ls)?;
            let left: Vec<String> = led(ctx)?
                .into_iter()
                .filter(|r| r[0] == name)
                .map(|r| r[2].clone())
                .collect();
            println!(
                "group {name} has no leader now: it enrolls and removes nothing more. {}",
                if left.is_empty() {
                    "It left no machines behind.".to_string()
                } else {
                    format!(
                        "The machines it enrolled keep working until you remove them (vp machine rm NAME): {}",
                        left.join(", ")
                    )
                }
            );
            Ok(())
        }
        _ => Err(USAGE.into()),
    }
}

pub fn edit(ctx: &Ctx, args: &[&str]) -> Res<String> {
    match args {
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
            let mut gs = groups(ctx)?;
            let i = at(&gs, group)?;
            let g = &mut gs[i];
            let (name, label) = (g.name.clone(), g.label());
            let leaving: Vec<String> = secrets
                .iter()
                .filter(|s| g.members.iter().any(|m| m == *s))
                .map(|s| s.to_string())
                .collect();
            if let Some(s) = secrets.iter().find(|s| !leaving.iter().any(|l| l == *s)) {
                return Err(format!("{s} is not in group {label}; nothing changed"));
            }
            g.members.retain(|m| !leaving.contains(m));
            save_groups(ctx, &gs)?;
            let n = revoke_through(ctx, &name, None, Some(&leaving))?;
            ctx.apply(true)?;
            Ok(format!(
                "group {label}: removed {}; revoked {n} grant(s) made through the group (grants made directly stay)",
                leaving.join(", ")
            ))
        }
        ["delete", group] => {
            let mut gs = groups(ctx)?;
            let g = gs.remove(at(&gs, group)?);
            save_groups(ctx, &gs)?;
            let n = revoke_through(ctx, &g.name, None, None)?;
            ctx.apply(true)?;
            Ok(format!(
                "group {} deleted; revoked {n} grant(s) made through it (grants made directly stay)",
                g.label()
            ))
        }
        ["follow", group, rest @ ..] if rest.is_empty() || rest == ["off"] => {
            let mut gs = groups(ctx)?;
            let i = at(&gs, group)?;
            let g = &mut gs[i];
            let name = g.label();
            g.follow = rest.is_empty();
            save_groups(ctx, &gs)?;
            Ok(if rest.is_empty() {
                format!(
                    "group {name}: a secret you add to it later goes right away to every machine that has the group, each grant audited and notified"
                )
            } else {
                format!(
                    "group {name}: a secret you add to it later waits for your approval on each machine that has the group"
                )
            })
        }
        _ => Err(USAGE.into()),
    }
}

fn add(ctx: &Ctx, group: &str, secrets: &[String]) -> Res<String> {
    let title = title_of(group)?;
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
    let found = position(&gs, &title);
    let created = found.is_none();
    let name = match found {
        Some(i) => gs[i].name.clone(),
        None => {
            let name = new_key(&gs, &title);
            gs.push(Group {
                name: name.clone(),
                title,
                follow: false,
                members: vec![],
            });
            name
        }
    };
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
    let mut out = vec![format!(
        "group {}{}: {} secret(s) added ({}), {} in all",
        g.label(),
        if created { " created" } else { "" },
        added.len(),
        if added.is_empty() {
            "-".into()
        } else {
            added.join(", ")
        },
        g.members.len()
    )];
    out.extend(notes);
    Ok(out.join("\n"))
}
