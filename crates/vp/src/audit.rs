use crate::{Ctx, Grant, Machine, Res, fmt_utc, now};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Seek, SeekFrom, Write};
use std::net::IpAddr;
use std::os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use vp_machine::json::Json;

const EVENTS: &str = "events.tsv";
const REORDER: usize = 4096;
const LOG_MAX: &str = "64M";
const LOG_KEEP: usize = 10;

pub fn row(event: &str, g: &Grant) -> String {
    run_row(event, g, "")
}

pub fn run_row(event: &str, g: &Grant, run: &str) -> String {
    row_at(
        event,
        g,
        run,
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default(),
    )
}

fn row_at(event: &str, g: &Grant, run: &str, t: Duration) -> String {
    let (methods, paths) = crate::encode_rules(&g.rules);
    let ph = if g.placeholder.is_empty() {
        String::new()
    } else {
        crate::sha256_hex(g.placeholder.as_bytes())
    };
    let fields = [
        &g.id,
        &g.machine,
        &String::new(),
        &g.secret,
        &g.var,
        &g.host,
        &methods,
        &paths,
        &g.expires.to_string(),
        &ph,
    ];
    let run = if run.is_empty() {
        String::new()
    } else {
        format!("\t{run}")
    };
    format!(
        "{}.{:09}\t{event}\t{}{run}\n",
        t.as_secs(),
        t.subsec_nanos(),
        fields.map(|s| s.as_str()).join("\t")
    )
}

fn event_rows(ctx: &Ctx) -> Res<Vec<Vec<String>>> {
    let path = ctx.state.join(EVENTS);
    let text = match fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(vec![]),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    let whole = &text[..text.rfind('\n').map_or(0, |i| i + 1)];
    Ok(whole
        .lines()
        .filter(|l| !l.is_empty())
        .map(|l| l.split('\t').map(String::from).collect())
        .collect())
}

pub fn issued_hashes(ctx: &Ctx) -> Res<Vec<String>> {
    Ok(event_rows(ctx)?
        .into_iter()
        .filter_map(|r| r.get(11).filter(|h| h.len() == 64).cloned())
        .collect())
}

pub fn append(ctx: &Ctx, rows: &[String]) -> Res<()> {
    if rows.is_empty() {
        return Ok(());
    }
    vp_machine::append_private(&ctx.state.join(EVENTS), &rows.concat())
}

pub fn record_restart(ctx: &Ctx, by: &str) -> Res<()> {
    let t = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    append(
        ctx,
        &[format!(
            "{}.{:09}\trestarted\t\t\t{by}\t\t\t\t\t\t0\t\n",
            t.as_secs(),
            t.subsec_nanos()
        )],
    )
}

pub fn record_revoked(ctx: &Ctx, grants: &[Grant]) -> Res<()> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let ended: Vec<&Grant> = grants.iter().filter(|g| g.revoked != 0).collect();
    if ended.is_empty() {
        return Ok(());
    }
    let logged: BTreeSet<String> = event_rows(ctx)?
        .into_iter()
        .filter(|r| r.get(1).is_some_and(|e| e == "revoked"))
        .filter_map(|r| r.get(2).cloned())
        .collect();
    let missing: Vec<String> = ended
        .into_iter()
        .filter(|g| !logged.contains(&g.id))
        .map(|g| {
            row_at(
                "revoked",
                g,
                "",
                now.min(Duration::new(g.revoked, 999_999_999)),
            )
        })
        .collect();
    append(ctx, &missing)
}

#[derive(Clone)]
struct Info {
    machine: String,
    rules: String,
    expires: u64,
}

impl Info {
    fn of(g: &Grant) -> Info {
        let rules = format!(
            "{} as {} for {} {}",
            g.secret,
            g.var,
            g.host,
            crate::fmt_rules(&g.rules)
        );
        Info {
            machine: g.machine.clone(),
            rules,
            expires: g.expires,
        }
    }
}

struct Entry {
    at: (u64, u32),
    grant: String,
    machine: String,
    run: String,
    event: String,
    detail: String,
    status: String,
}

pub struct Row {
    pub time: u64,
    pub grant: String,
    pub machine: String,
    pub run: String,
    pub event: String,
    pub detail: String,
    pub status: String,
}

impl Row {
    pub fn json(&self) -> String {
        let q = vp_machine::json::json_str;
        format!(
            "{{\"time\":{},\"grant\":{},\"machine\":{},\"event\":{},\"detail\":{},\"status\":{},\"run\":{}}}",
            self.time,
            q(&self.grant),
            q(&self.machine),
            q(&self.event),
            q(&self.detail),
            q(&self.status),
            q(&self.run)
        )
    }
}

pub fn show(ctx: &Ctx, flags: &[&str]) -> Res<()> {
    let (mut grant, mut machine) = (None, None);
    let mut json = false;
    let mut it = flags.iter();
    while let Some(flag) = it.next() {
        match *flag {
            "--json" => json = true,
            "--grant" => grant = Some(*it.next().ok_or("--grant needs a value")?),
            "--machine" => machine = Some(*it.next().ok_or("--machine needs a value")?),
            _ => return Err(format!("unknown flag {flag}\n{}", crate::USAGE)),
        }
    }
    let mut out = std::io::BufWriter::new(std::io::stdout().lock());
    let err = |e: std::io::Error| format!("stdout: {e}");
    if json {
        return jsonl(ctx, grant, machine, &mut out);
    }
    writeln!(out, "TIME\tGRANT\tMACHINE\tEVENT\tDETAIL\tSTATUS\tRUN").map_err(err)?;
    let mut failed = None;
    rows(ctx, grant, machine, |e| {
        if failed.is_none() {
            let line = format!(
                "{}\t{}\t{}\t{}\t{}\t{}\t{}",
                fmt_utc(e.time),
                e.grant,
                e.machine,
                e.event,
                e.detail,
                e.status,
                e.run
            );
            failed = writeln!(out, "{line}").err();
        }
    })?;
    failed.map_or(Ok(()), |e| Err(err(e)))?;
    out.flush().map_err(err)
}

fn jsonl(ctx: &Ctx, grant: Option<&str>, machine: Option<&str>, out: &mut impl Write) -> Res<()> {
    let err = |e: std::io::Error| format!("writing audit JSONL: {e}");
    let mut failed = None;
    rows(ctx, grant, machine, |row| {
        if failed.is_none() {
            failed = writeln!(out, "{}", row.json()).err();
        }
    })?;
    failed.map_or(Ok(()), |e| Err(err(e)))?;
    out.flush().map_err(err)
}

fn export_configured() -> bool {
    ["VP_AUDIT_EXPORT_DIR", "VP_AUDIT_EXPORT_TO"]
        .iter()
        .any(|key| std::env::var(key).is_ok_and(|s| !s.is_empty()))
}

pub fn start_export() -> Res<()> {
    if !export_configured() {
        return Ok(());
    }
    let seconds = std::env::var("VP_AUDIT_EXPORT_INTERVAL")
        .unwrap_or_else(|_| "3600".into())
        .parse::<u64>()
        .ok()
        .filter(|n| (1..=2592000).contains(n))
        .ok_or("VP_AUDIT_EXPORT_INTERVAL: seconds, 1 to 2592000")?;
    std::thread::spawn(move || {
        let ctx = Ctx::from_env();
        loop {
            match export(&ctx) {
                Ok(name) => eprintln!("vp audit export: saved {name}"),
                Err(e) => eprintln!("vp audit export: {e}"),
            }
            std::thread::sleep(Duration::from_secs(seconds));
        }
    });
    Ok(())
}

fn pending_marker(dir: &Path, name: &str) -> PathBuf {
    dir.join(format!(".{name}.pending"))
}

fn take_pending(dir: &Path) -> Option<String> {
    let mut names: Vec<String> = fs::read_dir(dir)
        .ok()?
        .flatten()
        .filter_map(|e| {
            Some(
                e.file_name()
                    .to_str()?
                    .strip_prefix('.')?
                    .strip_suffix(".pending")?
                    .to_string(),
            )
        })
        .collect();
    names.sort();
    let newest = names.pop();
    for name in &names {
        let _ = fs::remove_file(dir.join(name));
        let _ = fs::remove_file(pending_marker(dir, name));
    }
    newest.filter(|name| {
        let kept = dir.join(name).is_file();
        if !kept {
            let _ = fs::remove_file(pending_marker(dir, name));
        }
        kept
    })
}

fn publish(ctx: &Ctx, dir: &Path, pending: bool) -> Res<String> {
    let name = format!("audit-{}-{}.jsonl", now(), crate::random_hex(8)?);
    let temp = dir.join(format!(".{name}.tmp"));
    let marker = pending_marker(dir, &name);
    let file = dir.join(&name);
    let result = (|| -> Res<()> {
        let f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temp)
            .map_err(|_| "cannot create audit export file")?;
        let mut out = std::io::BufWriter::new(f);
        jsonl(ctx, None, None, &mut out).map_err(|_| "cannot read or write the audit snapshot")?;
        out.get_ref()
            .sync_all()
            .map_err(|_| "cannot sync audit export file")?;
        if pending {
            OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&marker)
                .map_err(|_| "cannot mark audit export file as not uploaded")?;
        }
        fs::rename(&temp, &file).map_err(|_| "cannot publish audit export file")?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
        let _ = fs::remove_file(&marker);
    }
    result.map(|()| name)
}

pub fn export(ctx: &Ctx) -> Res<String> {
    if !export_configured() {
        return Err("set VP_AUDIT_EXPORT_DIR or VP_AUDIT_EXPORT_TO to enable audit export".into());
    }
    let remote = match std::env::var("VP_AUDIT_EXPORT_TO") {
        Ok(to) if !to.is_empty() => Some(crate::backup::audit_url(&to)?),
        _ => None,
    };
    let dir = std::env::var("VP_AUDIT_EXPORT_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            let name = ctx.state.file_name().unwrap_or_default().to_string_lossy();
            ctx.state.with_file_name(format!("{name}-audit"))
        });
    fs::create_dir_all(&dir).map_err(|_| "cannot create audit export directory")?;
    let dir = fs::canonicalize(&dir).map_err(|_| "cannot resolve audit export directory")?;
    let state =
        fs::canonicalize(&ctx.state).map_err(|_| "cannot resolve broker state directory")?;
    if dir.starts_with(state) {
        return Err("VP_AUDIT_EXPORT_DIR must be outside the broker state directory".into());
    }
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))
        .map_err(|_| "cannot make audit export directory private")?;
    let lock = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(dir.join(".export.lock"))
        .map_err(|_| "cannot open audit export lock")?;
    lock.try_lock()
        .map_err(|_| "another audit export is running")?;
    let retry = if remote.is_some() {
        take_pending(&dir)
    } else {
        None
    };
    let name = match retry {
        Some(name) => name,
        None => publish(ctx, &dir, remote.is_some())?,
    };
    if let Some(url) = remote {
        crate::backup::upload_audit(&url, &dir.join(&name), &name)?;
        let _ = fs::remove_file(pending_marker(&dir, &name));
    }
    Ok(name)
}

pub fn rows(
    ctx: &Ctx,
    grant: Option<&str>,
    machine: Option<&str>,
    emit: impl FnMut(Row),
) -> Res<()> {
    rows_with_usage(ctx, grant, machine, emit, None)
}

#[derive(Default)]
pub struct Usage {
    as_of: u64,
    first: u64,
    last: u64,
    skipped: u64,
    partial: u64,
    files: usize,
    machines: BTreeMap<(u64, String), [u64; 4]>,
    grants: BTreeMap<(u64, String, String), [u64; 4]>,
}

impl Usage {
    pub fn new() -> Self {
        Self {
            as_of: now(),
            ..Self::default()
        }
    }

    fn note(&mut self, j: &Json, found: &[Entry]) {
        let Some((at, _)) = j.get("time").and_then(Json::str).and_then(parse_time) else {
            self.skipped += 1;
            return;
        };
        self.first = if self.first == 0 {
            at
        } else {
            self.first.min(at)
        };
        self.last = self.last.max(at);
        let today = self.as_of / 86400 * 86400;
        if at < today.saturating_sub(6 * 86400) || at > self.as_of {
            return;
        }
        let mut outcomes = BTreeMap::<&str, u8>::new();
        for e in found {
            if e.grant.is_empty() {
                continue;
            }
            let bit = match e.event.as_str() {
                "swapped" => 1,
                "rejected:outside_rules" | "not-swapped:outside-rules" => 4,
                event if event.starts_with("rejected:") => 2,
                _ => continue,
            };
            *outcomes.entry(&e.grant).or_default() |= bit;
        }
        let machine = client_of(j).unwrap_or("unattributed").to_string();
        let hour = at / 3600 * 3600;
        let add = |counts: &mut [u64; 4], bits: u8| {
            counts[0] += 1;
            for i in 0..3 {
                counts[i + 1] += u64::from(bits & (1 << i) != 0);
            }
        };
        let mut combined = 0;
        for (grant, bits) in outcomes {
            combined |= bits;
            add(
                self.grants
                    .entry((hour, machine.clone(), grant.to_string()))
                    .or_default(),
                bits,
            );
        }
        if combined != 0 {
            add(self.machines.entry((hour, machine)).or_default(), combined);
        }
    }

    pub fn json(&self) -> String {
        let counts = |c: &[u64; 4]| {
            format!(
                "\"requests\":{},\"swapped\":{},\"rejected\":{},\"outside_rules\":{}",
                c[0], c[1], c[2], c[3]
            )
        };
        let machines = self
            .machines
            .iter()
            .map(|((hour, machine), c)| {
                format!(
                    "{{\"hour\":{hour},\"machine\":{},{} }}",
                    crate::q(machine),
                    counts(c)
                )
            })
            .collect::<Vec<_>>()
            .join(",");
        let grants = self
            .grants
            .iter()
            .map(|((hour, machine, grant), c)| {
                format!(
                    "{{\"hour\":{hour},\"machine\":{},\"grant\":{},{} }}",
                    crate::q(machine),
                    crate::q(grant),
                    counts(c)
                )
            })
            .collect::<Vec<_>>()
            .join(",");
        let since = (self.as_of / 86400 * 86400).saturating_sub(6 * 86400);
        format!(
            "{{\"available\":{},\"as_of\":{},\"since\":{since},\"first\":{},\"last\":{},\"skipped\":{},\"partial\":{},\"machines\":[{machines}],\"grants\":[{grants}]}}",
            self.files != 0,
            self.as_of,
            self.first,
            self.last,
            self.skipped,
            self.partial
        )
    }
}

pub fn rows_with_usage(
    ctx: &Ctx,
    grant: Option<&str>,
    machine: Option<&str>,
    mut emit: impl FnMut(Row),
    mut usage: Option<&mut Usage>,
) -> Res<()> {
    let grants = ctx.grants()?;
    let grant = grant.map(|k| {
        grants
            .iter()
            .find(|g| !k.is_empty() && g.placeholder == k)
            .map_or(k, |g| g.id.as_str())
    });
    let machines = ctx.machines()?;
    let (mut events, info) = timeline(ctx, &grants)?;
    let keep = |e: &Entry| {
        let g = info.get(&e.grant);
        grant.is_none_or(|id| e.grant == id)
            && machine.is_none_or(|m| e.machine == m || g.is_some_and(|g| g.machine == m))
    };
    let mut to_row = |e: Entry| {
        emit(Row {
            time: e.at.0,
            grant: e.grant,
            machine: e.machine,
            run: e.run,
            event: e.event,
            detail: e.detail,
            status: e.status,
        })
    };
    events.retain(|e| keep(e));
    events.sort_by_key(|e| e.at);
    let mut events = events.into_iter().peekable();
    let mut emit_request = |e: Entry, to_row: &mut dyn FnMut(Entry)| {
        while let Some(ev) = events.next_if(|ev| ev.at <= e.at) {
            to_row(ev);
        }
        to_row(e);
    };

    let placeholders: Vec<&str> = grants.iter().map(|g| g.placeholder.as_str()).collect();
    let mut pending: BTreeMap<((u64, u32), u64), Entry> = BTreeMap::new();
    let mut seq = 0u64;
    let mut found = vec![];
    let mut line = vec![];
    let mut identities = BTreeSet::new();
    for (path, f) in open_logs(&audit_log(ctx))? {
        let meta = f
            .metadata()
            .map_err(|e| format!("{}: {e}", path.display()))?;
        if !identities.insert((meta.dev(), meta.ino())) {
            continue;
        }
        if let Some(u) = usage.as_deref_mut() {
            u.files += 1;
        }
        let mut r = BufReader::with_capacity(1 << 16, std::io::Read::take(f, meta.len()));
        loop {
            line.clear();
            if r.read_until(b'\n', &mut line)
                .map_err(|e| format!("{}: {e}", path.display()))?
                == 0
            {
                break;
            }
            let Ok(text) = std::str::from_utf8(&line) else {
                continue;
            };
            if !text.contains("\"msg\":\"request\"") {
                continue;
            }
            if !line.ends_with(b"\n") {
                if let Some(u) = usage.as_deref_mut() {
                    u.partial += 1;
                }
                continue;
            }
            let Some(j) = Json::parse(text.trim_end()) else {
                if let Some(u) = usage.as_deref_mut() {
                    u.skipped += 1;
                }
                continue;
            };
            if j.get("msg").and_then(Json::str) != Some("request") {
                continue;
            }
            requests(&j, &machines, &placeholders, &mut found);
            if let Some(u) = usage.as_deref_mut() {
                u.note(&j, &found);
            }
            for e in found.drain(..).filter(|e| keep(e)) {
                pending.insert((e.at, seq), e);
                seq += 1;
            }
            while pending.len() > REORDER {
                let (_, e) = pending.pop_first().expect("non-empty");
                emit_request(e, &mut to_row);
            }
        }
    }
    while let Some((_, e)) = pending.pop_first() {
        emit_request(e, &mut to_row);
    }
    events.for_each(to_row);
    Ok(())
}

fn audit_log(ctx: &Ctx) -> PathBuf {
    std::env::var("VP_AUDIT_LOG")
        .map(Into::into)
        .unwrap_or_else(|_| ctx.state.join("audit.log"))
}

fn log_files(log: &Path) -> Res<Vec<PathBuf>> {
    let dir = log
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let name = log
        .file_name()
        .map(|n| format!("{}.", n.to_string_lossy()))
        .unwrap_or_default();
    let mut rotated: Vec<(u64, PathBuf)> = match fs::read_dir(dir) {
        Ok(d) => d
            .filter_map(|e| e.ok())
            .filter_map(|e| {
                let n = e
                    .file_name()
                    .to_string_lossy()
                    .strip_prefix(&name)?
                    .parse()
                    .ok()?;
                Some((n, e.path()))
            })
            .collect(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => vec![],
        Err(e) => return Err(format!("{}: {e}", dir.display())),
    };
    rotated.sort_by_key(|a| std::cmp::Reverse(a.0));
    let mut out: Vec<PathBuf> = rotated.into_iter().map(|(_, p)| p).collect();
    if log.exists() {
        out.push(log.to_path_buf());
    }
    Ok(out)
}

fn open_logs(log: &Path) -> Res<Vec<(PathBuf, File)>> {
    for _ in 0..10 {
        let paths = log_files(log)?;
        let opened: Vec<_> = paths
            .iter()
            .filter_map(|p| File::open(p).ok().map(|f| (p.clone(), f)))
            .collect();
        let same = |(p, f): &(PathBuf, File)| {
            let (a, b) = (fs::metadata(p), f.metadata());
            a.ok()
                .zip(b.ok())
                .is_some_and(|(a, b)| a.ino() == b.ino() && a.dev() == b.dev())
        };
        if opened.len() == paths.len() && opened.iter().all(same) && log_files(log)? == paths {
            if paths.is_empty() {
                eprintln!(
                    "vp audit: no proxy log at {} (set VP_AUDIT_LOG); showing grant events only",
                    log.display()
                );
            }
            return Ok(opened);
        }
    }
    Err(format!(
        "{}: rotated while being opened, ten times in a row",
        log.display()
    ))
}

pub fn log(file: &str) -> Res<()> {
    let max = crate::parse_size(&std::env::var("VP_LOG_MAX").unwrap_or_else(|_| LOG_MAX.into()))?;
    let keep = match std::env::var("VP_LOG_KEEP") {
        Ok(k) => k
            .parse::<usize>()
            .ok()
            .filter(|k| *k >= 1)
            .ok_or("VP_LOG_KEEP: a number of files, at least 1")?,
        Err(_) => LOG_KEEP,
    };
    let path = PathBuf::from(file);
    let err = |e: std::io::Error| format!("{file}: {e}");
    let open = || {
        OpenOptions::new()
            .read(true)
            .append(true)
            .create(true)
            .mode(0o600)
            .open(&path)
            .map_err(err)
    };
    let mut f = open()?;
    let mut size = f.metadata().map_err(err)?.len();
    let mut last = *b"\n";
    if size > 0 && f.read_at(&mut last, size - 1).map_err(err)? == 1 && last[0] != b'\n' {
        f.write_all(b"\n").map_err(err)?;
        size += 1;
    }
    let (mut input, mut out) = (std::io::stdin().lock(), std::io::stdout());
    let (mut line, mut echo) = (vec![], true);
    loop {
        line.clear();
        if input
            .read_until(b'\n', &mut line)
            .map_err(|e| format!("stdin: {e}"))?
            == 0
        {
            return Ok(());
        }
        echo = echo && out.write_all(&line).and_then(|_| out.flush()).is_ok();
        if size > 0 && size + line.len() as u64 > max {
            let nth = |i: usize| PathBuf::from(format!("{file}.{i}"));
            let gone = |r: std::io::Result<()>| {
                r.or_else(|e| {
                    if e.kind() == std::io::ErrorKind::NotFound {
                        Ok(())
                    } else {
                        Err(e)
                    }
                })
            };
            gone(fs::remove_file(nth(keep))).map_err(err)?;
            for i in (1..keep).rev() {
                gone(fs::rename(nth(i), nth(i + 1))).map_err(err)?;
            }
            fs::rename(&path, nth(1)).map_err(err)?;
            f = open()?;
            size = 0;
        }
        f.write_all(&line).map_err(err)?;
        size += line.len() as u64;
    }
}

struct Latest {
    used: BTreeMap<String, u64>,
    seen: BTreeMap<String, u64>,
}

static LATEST: Mutex<Latest> = Mutex::new(Latest {
    used: BTreeMap::new(),
    seen: BTreeMap::new(),
});
const FOLLOW_TAIL: u64 = 64 << 20;

fn bump(map: &mut BTreeMap<String, u64>, key: &str, t: u64) {
    match map.get_mut(key) {
        Some(v) => *v = (*v).max(t),
        None => drop(map.insert(key.to_string(), t)),
    }
}

pub fn used(id: &str, t: u64) {
    bump(
        &mut LATEST.lock().unwrap_or_else(|e| e.into_inner()).used,
        id,
        t,
    );
}

pub fn seen(machine: &str, t: u64) {
    bump(
        &mut LATEST.lock().unwrap_or_else(|e| e.into_inner()).seen,
        machine,
        t,
    );
}

pub fn latest() -> (BTreeMap<String, u64>, BTreeMap<String, u64>) {
    let l = LATEST.lock().unwrap_or_else(|e| e.into_inner());
    (l.used.clone(), l.seen.clone())
}

pub fn follow() {
    std::thread::spawn(|| {
        if let Err(e) = follow_log(&Ctx::from_env()) {
            eprintln!("vp serve: following the proxy log stopped: {e}");
        }
    });
}

fn follow_log(ctx: &Ctx) -> Res<()> {
    for r in event_rows(ctx)? {
        if let [at, event, id, machine, ..] = r.as_slice()
            && let (Ok(t), "released") =
                (at.split('.').next().unwrap_or("").parse(), event.as_str())
        {
            used(id, t);
            seen(machine, t);
        }
    }
    let path = audit_log(ctx);
    let since = now();
    let machines_tsv = ctx.state.join("machines.tsv");
    let (mut machines_at, mut machines) = (None, vec![]);
    let mut cur: Option<(BufReader<File>, (u64, u64))> = None;
    let (mut line, mut found, mut first) = (vec![], vec![], true);
    loop {
        let at = fs::metadata(&machines_tsv).and_then(|m| m.modified()).ok();
        if at != machines_at {
            match ctx.machines() {
                Ok(m) => machines = m,
                Err(e) => eprintln!("vp serve: {e}; last seen keeps the machines read before"),
            }
            machines_at = at;
        }
        if cur.is_none() {
            if let Ok(f) = File::open(&path) {
                let meta = f
                    .metadata()
                    .map_err(|e| format!("{}: {e}", path.display()))?;
                let mut r = BufReader::with_capacity(1 << 16, f);
                if first && meta.len() > FOLLOW_TAIL {
                    r.seek(SeekFrom::Start(meta.len() - FOLLOW_TAIL))
                        .map_err(|e| format!("{}: {e}", path.display()))?;
                    r.read_until(b'\n', &mut vec![])
                        .map_err(|e| format!("{}: {e}", path.display()))?;
                }
                cur = Some((r, (meta.dev(), meta.ino())));
            }
            first = false;
        }
        if let Some((r, id)) = cur.as_mut() {
            let mut drain = |r: &mut BufReader<File>, line: &mut Vec<u8>| -> Res<()> {
                while r
                    .read_until(b'\n', line)
                    .map_err(|e| format!("{}: {e}", path.display()))?
                    > 0
                {
                    if line.ends_with(b"\n") {
                        note(ctx, since, line, &machines, &mut found);
                        line.clear();
                    }
                }
                Ok(())
            };
            drain(r, &mut line)?;
            match fs::metadata(&path) {
                Ok(m) if (m.dev(), m.ino()) == *id => {
                    if m.len() < r.stream_position().unwrap_or(0) {
                        r.seek(SeekFrom::Start(0))
                            .map_err(|e| format!("{}: {e}", path.display()))?;
                        line.clear();
                    }
                }
                _ => {
                    drain(r, &mut line)?;
                    line.clear();
                    cur = None;
                    continue;
                }
            }
        }
        std::thread::sleep(Duration::from_secs(1));
    }
}

fn note(ctx: &Ctx, since: u64, line: &[u8], machines: &[Machine], found: &mut Vec<Entry>) {
    let Ok(text) = std::str::from_utf8(line) else {
        return;
    };
    if !text.contains("\"msg\":\"request\"") {
        return;
    }
    let Some(j) = Json::parse(text.trim_end()) else {
        return;
    };
    let Some((t, _)) = j.get("time").and_then(Json::str).and_then(parse_time) else {
        return;
    };
    let remote = j
        .get("audit")
        .and_then(|a| a.get("remote_addr"))
        .and_then(Json::str)
        .unwrap_or("");
    if let Some(name) =
        client_of(&j).or_else(|| registered(remote_host(remote), machines).map(|m| m.name.as_str()))
    {
        seen(name, t);
    }
    requests(&j, machines, &[], found);
    let field = |k: &str| {
        j.get("audit")
            .and_then(|a| a.get(k))
            .and_then(Json::str)
            .unwrap_or("")
    };
    for e in found.drain(..) {
        match e.event.as_str() {
            "swapped" => used(&e.grant, t),
            "rejected:outside_rules" if t >= since => crate::ask::outside_rules(
                ctx,
                &e.grant,
                &e.machine,
                field("method"),
                field("host"),
                field("path"),
            ),
            _ => {}
        }
    }
}

fn timeline(ctx: &Ctx, grants: &[Grant]) -> Res<(Vec<Entry>, BTreeMap<String, Info>)> {
    let mut info: BTreeMap<String, Info> =
        grants.iter().map(|g| (g.id.clone(), Info::of(g))).collect();
    let mut out = vec![];
    let mut revoked = BTreeMap::new();
    for r in event_rows(ctx)? {
        let [
            at,
            event,
            id,
            machine,
            agent,
            secret,
            var,
            host,
            methods,
            paths,
            expires,
            tail @ ..,
        ] = r.as_slice()
        else {
            return Err(format!("{EVENTS}: malformed row"));
        };
        let (secs, nanos) = at.split_once('.').unwrap_or((at, "0"));
        let at = secs
            .parse()
            .ok()
            .zip(nanos.parse().ok())
            .ok_or(format!("{EVENTS}: bad time"))?;
        let g = Grant {
            id: id.clone(),
            placeholder: String::new(),
            secret: secret.clone(),
            var: var.clone(),
            host: host.clone(),
            rules: crate::decode_rules(methods, paths).ok_or(format!("{EVENTS}: bad rules"))?,
            header: String::new(),
            expires: expires
                .parse()
                .map_err(|_| format!("{EVENTS}: bad expiry"))?,
            revoked: 0,
            machine: machine.clone(),
            passthrough: false,
            sigv4: false,
            unsafe_name: false,
            until: vec![],
            rate: 0,
            max_requests: 0,
        };
        let i = info.entry(id.clone()).or_insert_with(|| Info::of(&g));
        let detail = match event.as_str() {
            "issued" => i.rules.clone(),
            "widened" => format!(
                "{secret} as {var} for {host} {} until {}",
                crate::fmt_rules(&g.rules),
                fmt_utc(g.expires)
            ),
            "released" => format!("{secret} as {var}"),
            "restarted" => format!("from the owner page by {agent}"),
            _ => "-".into(),
        };
        if event == "revoked" {
            revoked.insert(id.clone(), at.0);
        }
        let run = tail.get(1).cloned().unwrap_or_default();
        out.push(Entry {
            at,
            grant: id.clone(),
            machine: machine.clone(),
            run,
            event: event.clone(),
            detail,
            status: "-".into(),
        });
    }
    let lifecycle = |at: u64, id: &str, i: &Info, event: &str| Entry {
        at: (at, 0),
        grant: id.into(),
        machine: i.machine.clone(),
        run: String::new(),
        event: event.into(),
        detail: "-".into(),
        status: "-".into(),
    };
    let unlogged: Vec<&Grant> = grants
        .iter()
        .filter(|g| g.revoked != 0 && !revoked.contains_key(&g.id))
        .collect();
    for g in unlogged {
        revoked.insert(g.id.clone(), g.revoked);
        out.push(lifecycle(g.revoked, &g.id, &info[&g.id], "revoked"));
    }
    let now = now();
    for (id, i) in &info {
        let ended_first = revoked.get(id).is_some_and(|r| *r < i.expires);
        if i.expires != 0 && i.expires <= now && !ended_first {
            out.push(lifecycle(i.expires, id, i, "expired"));
        }
    }

    Ok((out, info))
}

fn requests(j: &Json, machines: &[Machine], placeholders: &[&str], out: &mut Vec<Entry>) {
    let Some(at) = j.get("time").and_then(Json::str).and_then(parse_time) else {
        return;
    };
    let a = j.get("audit");
    let field = |k: &str| a.and_then(|a| a.get(k)).and_then(Json::str).unwrap_or("");
    let remote = field("remote_addr");
    let caller = client_of(j).map_or_else(|| caller_machine(remote, machines), String::from);
    let run = annotation(j, "run").unwrap_or("");
    let detail = format!(
        "{} {}{}",
        field("method"),
        field("host"),
        mask(field("path"), placeholders)
    );
    let status = match a.and_then(|a| a.get("status_code")) {
        Some(Json::Num(n)) if *n > 0.0 => format!("{n}"),
        _ => field("action").to_string(),
    };
    let mut push = |grant: &str, event: String| {
        out.push(Entry {
            at,
            grant: grant.into(),
            machine: caller.clone(),
            run: run.into(),
            event,
            detail: detail.clone(),
            status: status.clone(),
        })
    };
    for t in j.get("request_transforms").map_or(&[][..], Json::arr) {
        let Some(ann) = t.get("annotations") else {
            continue;
        };
        let s = |k: &str| ann.get(k).and_then(Json::str);
        match t.get("name").and_then(Json::str) {
            Some("deny_tokens") => {
                if let (Some(id), Some(reason)) = (s("token_id"), s("reason")) {
                    push(id, format!("rejected:{reason}"));
                }
            }
            Some("aws_auth") => {
                if let Some(id) = s("id") {
                    push(
                        id,
                        s("rejected").map_or("swapped".into(), |r| format!("rejected:{r}")),
                    );
                }
                for id in ann
                    .get("unmatched")
                    .map_or(&[][..], Json::arr)
                    .iter()
                    .filter_map(Json::str)
                {
                    push(id, "not-swapped:outside-rules".into());
                }
            }
            Some("secrets") => {
                for rec in ann.get("swapped").map_or(&[][..], Json::arr) {
                    if let Some(id) = rec.get("id").and_then(Json::str) {
                        push(id, "swapped".into());
                    }
                }
                for id in ann
                    .get("unmatched")
                    .map_or(&[][..], Json::arr)
                    .iter()
                    .filter_map(Json::str)
                {
                    push(id, "not-swapped:outside-rules".into());
                }
                if let Some(id) = s("rejected_id") {
                    push(
                        id,
                        format!("rejected:{}", s("reject_reason").unwrap_or("required")),
                    );
                }
            }
            _ => {}
        }
    }
}

fn client_of(j: &Json) -> Option<&str> {
    annotation(j, "client")
}

fn annotation<'a>(j: &'a Json, key: &str) -> Option<&'a str> {
    [
        j.get("request_transforms"),
        j.get("tunnel").and_then(|t| t.get("request_transforms")),
    ]
    .into_iter()
    .flatten()
    .flat_map(Json::arr)
    .find_map(|t| t.get("annotations")?.get(key)?.str())
}

fn caller_machine(remote: &str, machines: &[Machine]) -> String {
    let host = remote_host(remote);
    registered(host, machines).map_or_else(
        || {
            if host.is_empty() {
                "-".into()
            } else {
                host.into()
            }
        },
        |m| m.name.clone(),
    )
}

fn remote_host(remote: &str) -> &str {
    remote
        .rsplit_once(':')
        .map_or(remote, |(h, _)| h)
        .trim_matches(['[', ']'])
}

fn registered<'a>(host: &str, machines: &'a [Machine]) -> Option<&'a Machine> {
    let Ok(addr) = host.parse::<IpAddr>() else {
        return None;
    };
    let addr = canonical(addr);
    let contains = |cidr: &str| {
        let (net, len) = cidr.split_once('/').unwrap_or((cidr, ""));
        let Ok(net) = net.parse::<IpAddr>() else {
            return false;
        };
        let (a, n, bits) = match (addr, canonical(net)) {
            (IpAddr::V4(a), IpAddr::V4(n)) => {
                (u128::from(u32::from(a)), u128::from(u32::from(n)), 32)
            }
            (IpAddr::V6(a), IpAddr::V6(n)) => (u128::from(a), u128::from(n), 128),
            _ => return false,
        };
        let len = len.parse::<u32>().unwrap_or(bits).min(bits);
        len == 0 || (a >> (bits - len)) == (n >> (bits - len))
    };
    machines
        .iter()
        .filter(|m| !m.any_address())
        .find(|m| m.ips.iter().any(|ip| contains(ip)))
}

fn canonical(a: IpAddr) -> IpAddr {
    match a {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(a, IpAddr::V4),
        v4 => v4,
    }
}

pub(crate) fn mask(path: &str, placeholders: &[&str]) -> String {
    let mut s = path.to_string();
    for p in placeholders.iter().filter(|p| !p.is_empty()) {
        s = s.replace(p, "ph_***");
    }
    let mut out = String::new();
    let mut rest = s.as_str();
    let token_char = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '-';
    while let Some(i) = rest.find("ph_") {
        out += &rest[..i + 3];
        let tail = &rest[i + 3..];
        let end = tail.find(|c| !token_char(c)).unwrap_or(tail.len());
        let starts_token = !out[..out.len() - 3].ends_with(token_char);
        if starts_token && end > 0 {
            out += "***";
        } else {
            out += &tail[..end];
        }
        rest = &tail[end..];
    }
    out + rest
}

fn parse_time(s: &str) -> Option<(u64, u32)> {
    let num = |r: std::ops::Range<usize>| s.get(r)?.parse::<i64>().ok();
    let (y, mo, d, h, mi, se) = (
        num(0..4)?,
        num(5..7)?,
        num(8..10)?,
        num(11..13)?,
        num(14..16)?,
        num(17..19)?,
    );
    let mut rest = &s[19..];
    let mut nanos = 0u32;
    if let Some(frac) = rest.strip_prefix('.') {
        let n = frac
            .find(|c: char| !c.is_ascii_digit())
            .unwrap_or(frac.len());
        nanos = format!("{:0<9}", &frac[..n.min(9)]).parse().ok()?;
        rest = &frac[n..];
    }
    let offset = match rest {
        "Z" | "z" => 0,
        o if o.len() == 6 => {
            let sign = if o.starts_with('-') { -1 } else { 1 };
            sign * (o[1..3].parse::<i64>().ok()? * 3600 + o[4..6].parse::<i64>().ok()? * 60)
        }
        _ => return None,
    };
    let y = if mo <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if mo > 2 { mo - 3 } else { mo + 9 }) + 2) / 5 + d - 1;
    let days = era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468;
    u64::try_from(days * 86400 + h * 3600 + mi * 60 + se - offset)
        .ok()
        .map(|t| (t, nanos))
}
