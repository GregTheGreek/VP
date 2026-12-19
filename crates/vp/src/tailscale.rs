use crate::{Ctx, Machine, MachineToken, Res, clean};
use std::io::Read;

pub(crate) enum Json {
    Scalar,
    Bool(bool),
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
}

impl Json {
    pub(crate) fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Obj(kv) => kv.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
    pub(crate) fn str(&self) -> Option<&str> {
        match self {
            Json::Str(s) => Some(s),
            _ => None,
        }
    }
}

struct Parser<'a> {
    s: &'a [u8],
    i: usize,
    depth: usize,
}

const MAX_DEPTH: usize = 512;

impl Parser<'_> {
    fn err<T>(&self, what: &str) -> Res<T> {
        Err(format!("invalid JSON at byte {}: {what}", self.i))
    }
    fn ws(&mut self) {
        while self.s.get(self.i).is_some_and(|c| c.is_ascii_whitespace()) {
            self.i += 1;
        }
    }
    fn eat(&mut self, c: u8) -> bool {
        self.ws();
        let hit = self.s.get(self.i) == Some(&c);
        self.i += usize::from(hit);
        hit
    }
    fn value(&mut self) -> Res<Json> {
        if self.depth == MAX_DEPTH {
            return self.err("nested too deeply");
        }
        self.depth += 1;
        let v = self.nested();
        self.depth -= 1;
        v
    }
    fn nested(&mut self) -> Res<Json> {
        self.ws();
        let lit = |p: &mut Self, w: &str, v: Json| {
            if p.s[p.i..].starts_with(w.as_bytes()) {
                p.i += w.len();
                Ok(v)
            } else {
                p.err("unexpected token")
            }
        };
        match self.s.get(self.i) {
            None => self.err("unexpected end of input"),
            Some(b'{') => {
                self.i += 1;
                let mut kv = vec![];
                if self.eat(b'}') {
                    return Ok(Json::Obj(kv));
                }
                loop {
                    self.ws();
                    let k = self.string()?;
                    if !self.eat(b':') {
                        return self.err("expected ':'");
                    }
                    kv.push((k, self.value()?));
                    if self.eat(b'}') {
                        return Ok(Json::Obj(kv));
                    }
                    if !self.eat(b',') {
                        return self.err("expected ',' or '}'");
                    }
                }
            }
            Some(b'[') => {
                self.i += 1;
                let mut v = vec![];
                if self.eat(b']') {
                    return Ok(Json::Arr(v));
                }
                loop {
                    v.push(self.value()?);
                    if self.eat(b']') {
                        return Ok(Json::Arr(v));
                    }
                    if !self.eat(b',') {
                        return self.err("expected ',' or ']'");
                    }
                }
            }
            Some(b'"') => Ok(Json::Str(self.string()?)),
            Some(b't') => lit(self, "true", Json::Bool(true)),
            Some(b'f') => lit(self, "false", Json::Bool(false)),
            Some(b'n') => lit(self, "null", Json::Scalar),
            Some(_) => {
                let start = self.i;
                while self
                    .s
                    .get(self.i)
                    .is_some_and(|c| matches!(c, b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9'))
                {
                    self.i += 1;
                }
                let n = std::str::from_utf8(&self.s[start..self.i])
                    .ok()
                    .and_then(|t| t.parse::<f64>().ok());
                n.map(|_| Json::Scalar)
                    .map_or_else(|| self.err("unexpected token"), Ok)
            }
        }
    }
    fn hex4(&mut self) -> Res<u32> {
        let h = self
            .s
            .get(self.i..self.i + 4)
            .and_then(|h| std::str::from_utf8(h).ok());
        let n = h
            .and_then(|h| u32::from_str_radix(h, 16).ok())
            .map_or_else(|| self.err("bad \\u escape"), Ok)?;
        self.i += 4;
        Ok(n)
    }
    fn string(&mut self) -> Res<String> {
        if self.s.get(self.i) != Some(&b'"') {
            return self.err(if self.i < self.s.len() {
                "expected string"
            } else {
                "unexpected end of input"
            });
        }
        self.i += 1;
        let mut out = vec![];
        loop {
            let Some(&c) = self.s.get(self.i) else {
                return self.err("unterminated string");
            };
            self.i += 1;
            match c {
                b'"' => {
                    return String::from_utf8(out).map_or_else(|_| self.err("invalid UTF-8"), Ok);
                }
                b'\\' => {
                    let Some(&e) = self.s.get(self.i) else {
                        return self.err("unterminated string");
                    };
                    self.i += 1;
                    let ch = match e {
                        b'"' | b'\\' | b'/' => e as char,
                        b'b' => '\u{8}',
                        b'f' => '\u{c}',
                        b'n' => '\n',
                        b'r' => '\r',
                        b't' => '\t',
                        b'u' => {
                            let mut n = self.hex4()?;
                            if (0xD800..0xDC00).contains(&n) && self.s[self.i..].starts_with(b"\\u")
                            {
                                self.i += 2;
                                let lo = self.hex4()?;
                                n = 0x10000
                                    + ((n - 0xD800) << 10)
                                    + (lo.wrapping_sub(0xDC00) & 0x3FF);
                            }
                            char::from_u32(n).unwrap_or('\u{FFFD}')
                        }
                        _ => return self.err("bad escape"),
                    };
                    out.extend_from_slice(ch.encode_utf8(&mut [0; 4]).as_bytes());
                }
                c if c < 0x20 => return self.err("control character in string"),
                c => out.push(c),
            }
        }
    }
}

pub(crate) fn parse(text: &str) -> Res<Json> {
    let mut p = Parser {
        s: text.as_bytes(),
        i: 0,
        depth: 0,
    };
    let v = p.value()?;
    p.ws();
    if p.i != p.s.len() {
        return p.err("trailing data");
    }
    Ok(v)
}

fn node_name(node: &Json) -> String {
    let dns = node
        .get("DNSName")
        .and_then(Json::str)
        .and_then(|d| d.split('.').next())
        .unwrap_or("");
    let raw = if dns.is_empty() {
        node.get("HostName").and_then(Json::str).unwrap_or("")
    } else {
        dns
    };
    let name: String = raw
        .to_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' {
                c
            } else {
                '-'
            }
        })
        .collect();
    if name.trim_matches('-').is_empty() {
        "node".into()
    } else {
        name
    }
}

fn read_input(src: Option<&str>) -> Res<String> {
    match src {
        Some("-") => {
            let mut s = String::new();
            std::io::stdin()
                .read_to_string(&mut s)
                .map_err(|e| format!("stdin: {e}"))?;
            Ok(s)
        }
        Some(path) => std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}")),
        None => {
            let me = std::env::var("USER").unwrap_or_else(|_| "the vp user".into());
            let set = std::env::var("VP_TAILSCALE").unwrap_or_else(|_| "tailscale".into());
            let mut clis = vec![set.as_str()];
            if cfg!(target_os = "macos") && set != MAC_APP_CLI {
                clis.push(MAC_APP_CLI);
            }
            let mut tried = vec![];
            for bin in clis {
                match running(
                    std::process::Command::new(bin)
                        .args(["status", "--json"])
                        .stdin(std::process::Stdio::null())
                        .output(),
                ) {
                    Ok(json) => return Ok(json),
                    Err(why) => tried.push(format!("`{bin} status --json`: {why}")),
                }
            }
            Err(format!(
                "tailscale status --json: Tailscale is not running for vp (ran as {me}: {}); start Tailscale and log in, or set VP_TAILSCALE to the tailscale CLI this broker uses",
                tried.join("; ")
            ))
        }
    }
}

const MAC_APP_CLI: &str = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";

fn running(out: std::io::Result<std::process::Output>) -> Result<String, String> {
    let out = out.map_err(|e| match e.kind() {
        std::io::ErrorKind::NotFound => "no such file".to_string(),
        _ => e.to_string(),
    })?;
    let stderr = String::from_utf8_lossy(&out.stderr);
    let stderr = stderr.split_whitespace().collect::<Vec<_>>().join(" ");
    match out.status.code() {
        Some(0) => {}
        Some(127) => return Err("command not found".into()),
        _ => return Err(format!("{}: {stderr}", out.status)),
    }
    let text = String::from_utf8(out.stdout).map_err(|_| "output is not UTF-8".to_string())?;
    let state = parse(&text)
        .ok()
        .and_then(|j| j.get("BackendState").and_then(Json::str).map(String::from));
    match state {
        Some(state) if state != "Running" => Err(format!("BackendState {state}")),
        _ => Ok(text),
    }
}

pub const DEFAULT_TAG: &str = "tag:agent";

pub(crate) fn env_tag() -> String {
    std::env::var("VP_IMPORT_TAG").unwrap_or_else(|_| DEFAULT_TAG.into())
}

pub(crate) struct Node {
    pub machine: Machine,
    pub is_self: bool,
    pub tags: Vec<String>,
    pub os: String,
    pub online: bool,
}

fn nodes(src: Option<&str>, label: &str) -> Res<Vec<Node>> {
    let status = parse(&read_input(src)?).map_err(|e| format!("{label}: {e}"))?;
    if !matches!(status, Json::Obj(_))
        || (status.get("Self").is_none() && status.get("Peer").is_none())
    {
        return Err(format!(
            "{label}: not `tailscale status --json` output (no Self or Peer)"
        ));
    }
    if let Some(state) = status
        .get("BackendState")
        .and_then(Json::str)
        .filter(|s| *s != "Running")
    {
        return Err(format!(
            "{label}: Tailscale is not running (BackendState {state}); run `tailscale up` and log in"
        ));
    }

    let mut raw: Vec<(&Json, bool)> = status.get("Self").into_iter().map(|n| (n, true)).collect();
    match status.get("Peer") {
        Some(Json::Obj(peers)) => raw.extend(peers.iter().map(|(_, v)| (v, false))),
        None | Some(Json::Scalar | Json::Bool(_)) => {}
        Some(_) => return Err(format!("{label}: Peer is not an object")),
    }
    let mut all: Vec<Node> = vec![];
    for (node, is_self) in raw {
        let ips: Vec<String> = match node.get("TailscaleIPs") {
            Some(Json::Arr(a)) => a.iter().filter_map(Json::str).map(String::from).collect(),
            _ => vec![],
        };
        if ips.is_empty() {
            continue;
        }
        for ip in &ips {
            ip.parse::<std::net::IpAddr>()
                .map_err(|_| format!("{label}: invalid TailscaleIPs entry {ip:?}"))?;
        }
        let base = node_name(node);
        let mut name = base.clone();
        let mut n = 2;
        while all.iter().any(|o| o.machine.name == name) {
            name = format!("{base}-{n}");
            n += 1;
        }
        let tags = match node.get("Tags") {
            Some(Json::Arr(t)) => t.iter().filter_map(Json::str).map(String::from).collect(),
            _ => vec![],
        };
        let os = node.get("OS").and_then(Json::str).unwrap_or("").to_string();
        let online = matches!(node.get("Online"), Some(Json::Bool(true)));
        all.push(Node {
            machine: Machine {
                name: clean("name", &name)?,
                ips,
                token: MachineToken::Address,
            },
            is_self,
            tags,
            os,
            online,
        });
    }
    Ok(all)
}

pub(crate) fn unregistered(ctx: &Ctx) -> Res<Vec<Node>> {
    let tag = env_tag();
    if tag.is_empty() {
        return Err("no machine tag is set (VP_IMPORT_TAG is empty), so the page lists no peers; add machines with `vp machine import --name`".into());
    }
    let machines = ctx.machines()?;
    let mut all = nodes(None, "tailscale status --json")?;
    all.retain(|n| {
        !n.is_self && n.tags.contains(&tag) && !machines.iter().any(|m| m.name == n.machine.name)
    });
    Ok(all)
}

pub(crate) fn add(ctx: &Ctx, name: &str) -> Res<(String, String)> {
    let tag = env_tag();
    let mut machines = ctx.machines()?;
    if machines.iter().any(|m| m.name == name) {
        return Err(format!("{name} is already registered"));
    }
    let all = nodes(None, "tailscale status --json")?;
    let node = match all.into_iter().find(|n| n.machine.name == name) {
        None => {
            return Err(format!(
                "no machine named {name} on the tailnet (with a Tailscale address)"
            ));
        }
        Some(n) if n.is_self => {
            return Err(format!(
                "{name} is this broker, which is never added as a machine"
            ));
        }
        Some(n) if tag.is_empty() || !n.tags.contains(&tag) => {
            return Err(format!(
                "{name} is not tagged {}; only tagged machines can be added here",
                if tag.is_empty() { DEFAULT_TAG } else { &tag }
            ));
        }
        Some(n) => n,
    };
    eprintln!(
        "vp serve: added machine {}\t{} from the owner page",
        node.machine.name,
        node.machine.ips.join(",")
    );
    let name = node.machine.name.clone();
    let mut m = node.machine;
    let code = m.issue_enroll_code()?;
    machines.push(m);
    ctx.save_machines(&machines)?;
    ctx.apply(true)?;
    Ok((name, code))
}

pub(crate) fn status() -> Res<Vec<Node>> {
    nodes(None, "tailscale status --json")
}

pub(crate) fn self_ips() -> Res<Vec<String>> {
    Ok(status()?
        .into_iter()
        .find(|n| n.is_self)
        .map(|n| n.machine.ips)
        .unwrap_or_default())
}

pub fn import(ctx: &Ctx, args: &[&str]) -> Res<()> {
    let usage = "usage: vp machine import [--tag TAG] [--name NODE]... [--prune] [--yes] [--dry-run] [FILE | -]";
    let (mut dry, mut prune, mut yes, mut tag, mut names, mut src) =
        (false, false, false, None, vec![], None);
    let mut it = args.iter();
    while let Some(&a) = it.next() {
        match a {
            "--dry-run" => dry = true,
            "--prune" => prune = true,
            "--yes" | "-y" => yes = true,
            "--tag" => tag = Some(it.next().ok_or(usage)?.to_string()),
            "--name" => names.push(it.next().ok_or(usage)?.to_lowercase()),
            f if src.is_none() && (f == "-" || !f.starts_with('-')) => src = Some(f),
            _ => return Err(usage.into()),
        }
    }
    let tag = tag.unwrap_or_else(env_tag);
    if !tag.is_empty() && !tag.starts_with("tag:") {
        return Err(format!(
            "--tag {tag:?}: a Tailscale tag looks like tag:agent (or pass --tag '' to import only --name nodes)"
        ));
    }
    if tag.is_empty() && names.is_empty() {
        return Err(format!(
            "no tag configured (--tag '' or VP_IMPORT_TAG=''): name the nodes to import with --name\n{usage}"
        ));
    }
    let label = src.map_or("tailscale status --json", |s| {
        if s == "-" { "stdin" } else { s }
    });
    let nodes = nodes(src, label).map_err(|e| {
        if src.is_none() && e.contains("Tailscale is not running for vp") {
            format!("{e}. Or pass its output: `tailscale status --json | vp machine import -`")
        } else {
            e
        }
    })?;

    let all: Vec<(Machine, bool, bool)> = nodes
        .into_iter()
        .map(|n| {
            let selected = !n.is_self
                && ((!tag.is_empty() && n.tags.contains(&tag)) || names.contains(&n.machine.name));
            (n.machine, n.is_self, selected)
        })
        .collect();
    for n in &names {
        match all.iter().find(|(m, ..)| &m.name == n) {
            None => {
                return Err(format!(
                    "{label}: --name {n}: no node with that name and a Tailscale IP"
                ));
            }
            Some((_, true, _)) => {
                return Err(format!(
                    "--name {n}: that is this broker, which is never imported as a machine"
                ));
            }
            Some(_) => {}
        }
    }
    let rule = match (tag.is_empty(), names.is_empty()) {
        (true, _) => format!("named with --name ({})", names.join(", ")),
        (false, true) => format!("tagged {tag}"),
        (false, false) => format!("tagged {tag} or named with --name ({})", names.join(", ")),
    };

    let mut machines = ctx.machines()?;
    let mut changed = false;
    let mut new: Vec<Machine> = vec![];
    for (w, ..) in all.iter().filter(|(_, _, sel)| *sel) {
        match machines.iter_mut().find(|m| m.name == w.name) {
            Some(m) if m.ips == w.ips => println!("unchanged {}\t{}", w.name, w.ips.join(",")),
            Some(m) => {
                println!(
                    "updated   {}\t{} -> {}",
                    w.name,
                    m.ips.join(","),
                    w.ips.join(",")
                );
                m.ips = w.ips.clone();
                changed = true;
            }
            None => new.push(Machine {
                name: w.name.clone(),
                ips: w.ips.clone(),
                token: MachineToken::Address,
            }),
        }
    }
    let skipped = all
        .iter()
        .filter(|(_, is_self, sel)| !is_self && !sel)
        .count();
    println!("skipped   this broker and {skipped} other node(s) not {rule}");

    let stale: Vec<(String, bool)> = machines
        .iter()
        .filter_map(|m| {
            all.iter()
                .find(|(n, _, sel)| {
                    !sel && (n.name == m.name || n.ips.iter().any(|ip| m.ips.contains(ip)))
                })
                .map(|(_, is_self, _)| (m.name.clone(), *is_self))
        })
        .collect();
    for (name, is_self) in &stale {
        let why = if *is_self {
            "is this broker".to_string()
        } else {
            format!("is no longer {rule}")
        };
        if prune {
            println!(
                "removed   {name}\t{why}; its grants' placeholders are now rejected everywhere"
            );
        } else {
            eprintln!(
                "warning: registered machine {name} {why}; it stays registered and its grants keep working. Remove it with `vp machine rm {name}`, or rerun with --prune"
            );
        }
    }
    if prune && !stale.is_empty() {
        machines.retain(|m| !stale.iter().any(|(n, _)| *n == m.name));
        changed = true;
    }

    let list: String = new
        .iter()
        .map(|m| format!("  {}\t{}\n", m.name, m.ips.join(",")))
        .collect();
    let mut refused = None;
    let mut codes = vec![];
    if !new.is_empty() {
        let ok = if dry {
            print!("new machines (dry run, not added):\n{list}");
            false
        } else if yes {
            true
        } else if let Some(answer) = ask(&format!(
            "{} new machine(s) to register; each can then be granted secrets:\n{list}Add them? [y/N] ",
            new.len()
        )) {
            let ok = matches!(answer.trim(), "y" | "Y" | "yes" | "YES" | "Yes");
            if !ok {
                println!("not added: {} new machine(s)", new.len());
            }
            ok
        } else {
            refused = Some(format!(
                "{} new machine(s) not added, because there is no terminal to confirm them:\n{list}Check the list, then rerun with --yes to add them.",
                new.len()
            ));
            false
        };
        if ok {
            for mut m in new {
                println!("added     {}\t{}", m.name, m.ips.join(","));
                codes.push((m.name.clone(), m.issue_enroll_code()?));
                machines.push(m);
            }
            changed = true;
        }
    }
    if dry {
        println!("dry run: nothing saved");
    } else if changed {
        if prune {
            for (name, _) in &stale {
                crate::forget_removed_machine(ctx, name)?;
            }
        }
        ctx.save_machines(&machines)?;
        ctx.apply(true)?;
    }
    for (name, code) in codes {
        crate::print_enroll(&name, &code);
    }
    refused.map_or(Ok(()), Err)
}

fn ask(prompt: &str) -> Option<String> {
    use std::io::{BufRead, IsTerminal, Write};
    if !std::io::stderr().is_terminal() {
        return None;
    }
    let mut tty = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open("/dev/tty")
        .ok()?;
    tty.write_all(prompt.as_bytes()).ok()?;
    let mut answer = String::new();
    std::io::BufReader::new(tty).read_line(&mut answer).ok()?;
    Some(answer)
}
