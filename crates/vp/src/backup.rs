use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};

use crate::{Ctx, Res, fmt_utc, now, write_private};

const MAGIC: &str = "vp-backup 1";
const SEALED: &[u8] = b"vp-backup-xwing 1\n";
const PUBLIC: &str = "backup.pub";
const LEGACY_CERT: &str = "backup.crt";
const KEY_PREFIX: &str = "vp-backup-key-1:";
const STATUS: &str = "backup.status";
const KEEP: usize = 48;
const STALE: u64 = 86400;

pub fn backup(ctx: &Ctx, args: &[&str]) -> Res<()> {
    match args {
        ["init"] => init(ctx),
        ["run"] => run(ctx),
        [out] if !out.starts_with("--") => write(ctx, out),
        _ => Err(crate::USAGE.into()),
    }
}

fn log(msg: &str) {
    eprintln!("vp backup run: {} {msg}", fmt_utc(now()));
}

fn run(ctx: &Ctx) -> Res<()> {
    let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let dir = var("VP_BACKUP_DIR").map(PathBuf::from).unwrap_or_else(|| {
        let name = ctx
            .state
            .file_name()
            .map_or(".state".into(), |n| n.to_string_lossy().into_owned());
        ctx.state.with_file_name(format!("{name}-backups"))
    });
    let keep = var("VP_BACKUP_KEEP").map_or(Some(KEEP), |k| {
        k.parse().ok().filter(|k| (1..=1000).contains(k))
    });
    let to = var("VP_BACKUP_TO");
    let mut status = read_status(ctx);
    status.insert("started".into(), now().to_string());
    status.insert("to".into(), to.as_deref().map(shown).unwrap_or_default());
    let mut errors = vec![];
    if keep.is_none() {
        errors.push("VP_BACKUP_KEEP: a number of backups, 1 to 1000".to_string());
    }
    if let Some(keep) = keep {
        let name = format!("broker-{}.vpbak", stamp(now()));
        let file = dir.join(&name);
        match local(ctx, &dir, &file, keep) {
            Err(e) => errors.push(e),
            Ok(()) => {
                status.insert("file".into(), name.clone());
                if let Some(to) = &to {
                    match offsite(to, &file, &dir, &name, keep) {
                        Ok(()) => log(&format!("copied {name} to {}", shown(to))),
                        Err(e) => errors.push(format!("copying to {} failed: {e}", shown(to))),
                    }
                }
            }
        }
    }
    let error = errors.join("; ").replace(['\t', '\n'], " ");
    status.insert("finished".into(), now().to_string());
    if error.is_empty() {
        status.insert("ok".into(), now().to_string());
    }
    status.insert("error".into(), error.clone());
    let body: String = ["started", "finished", "ok", "file", "to", "error"]
        .iter()
        .filter_map(|k| status.get(*k).map(|v| format!("{k}\t{v}\n")))
        .collect();
    write_private(&ctx.state.join(STATUS), &body)?;
    if !error.is_empty() {
        return Err(format!("backup run FAILED: {error}"));
    }
    log(&format!("ok: {}", status["file"]));
    Ok(())
}

fn local(ctx: &Ctx, dir: &Path, file: &Path, keep: usize) -> Res<()> {
    let err = |e: std::io::Error| format!("{}: {e}", dir.display());
    fs::create_dir_all(dir).map_err(err)?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).map_err(err)?;
    if fs::canonicalize(dir).map_err(err)?.starts_with(
        fs::canonicalize(&ctx.state).map_err(|e| format!("{}: {e}", ctx.state.display()))?,
    ) {
        return Err("VP_BACKUP_DIR is inside the state directory: every backup would carry the ones before it".into());
    }
    write(ctx, &file.display().to_string())?;
    let mut names: Vec<String> = fs::read_dir(dir)
        .map_err(err)?
        .filter_map(|e| e.ok()?.file_name().into_string().ok())
        .filter(|n| is_backup(n))
        .collect();
    names.sort();
    for old in &names[..names.len().saturating_sub(keep)] {
        fs::remove_file(dir.join(old)).map_err(err)?;
        log(&format!("removed {old} (VP_BACKUP_KEEP={keep})"));
    }
    Ok(())
}

fn is_backup(n: &str) -> bool {
    n.starts_with("broker-") && n.ends_with(".vpbak") && !n.contains('/')
}

fn stamp(t: u64) -> String {
    let d: String = fmt_utc(t).chars().filter(char::is_ascii_digit).collect();
    format!("{}T{}Z", &d[..8], &d[8..14])
}

fn shown(to: &str) -> String {
    match to.strip_prefix("sh:") {
        Some(cmd) => format!("sh:{} …", cmd.split_whitespace().next().unwrap_or("")),
        None => to.to_string(),
    }
}

fn offsite(to: &str, file: &Path, dir: &Path, name: &str, keep: usize) -> Res<()> {
    if let Some(cmd) = to.strip_prefix("sh:") {
        let mut sh = Command::new("sh");
        sh.args(["-c", cmd])
            .env("VP_BACKUP_FILE", file)
            .env("VP_BACKUP_DIR", dir)
            .stdin(Stdio::null());
        return exec(&mut sh);
    }
    if let Some(rest) = to.strip_prefix("s3://") {
        let region = std::env::var("AWS_REGION")
            .or_else(|_| std::env::var("AWS_DEFAULT_REGION"))
            .unwrap_or_else(|_| "us-east-1".into());
        return s3(
            &format!("https://s3.{region}.amazonaws.com/{rest}"),
            file,
            name,
            keep,
        );
    }
    if to.starts_with("https://") || to.starts_with("http://") {
        return s3(to, file, name, keep);
    }
    let (host, path) = match to.split_once(':') {
        Some((h, p)) if !to.starts_with('/') && !h.is_empty() && !h.starts_with('-') => (Some(h), if p.is_empty() { "." } else { p }),
        _ if to.starts_with('/') => (None, to),
        _ => return Err("VP_BACKUP_TO: expected HOST:DIR, /DIR, https://HOST/BUCKET[/PREFIX], s3://BUCKET[/PREFIX] or sh:COMMAND".into()),
    };
    let q = format!("'{}'", path.replace('\'', "'\\''"));
    let script = format!(
        "set -e; mkdir -p {q}; cd {q}; cat >.{name}.tmp; mv .{name}.tmp {name}; \
         ls | grep -xE 'broker-[0-9TZ]*\\.vpbak' | sort -r | tail -n +{} | while read -r f; do rm -f -- \"$f\"; echo \"removed $f (VP_BACKUP_KEEP={keep})\"; done",
        keep + 1
    );
    let input = fs::File::open(file).map_err(|e| format!("{}: {e}", file.display()))?;
    let mut cmd = Command::new(if host.is_some() { "ssh" } else { "sh" });
    let config = std::env::var_os("HOME")
        .map(|h| Path::new(&h).join(".ssh/config"))
        .filter(|c| c.exists());
    if let (Some(_), Some(c)) = (host, &config) {
        cmd.arg("-F").arg(c);
    }
    match host {
        Some(h) => cmd.args([h, &script]),
        None => cmd.args(["-c", &script]),
    };
    exec(cmd.stdin(input))
}

fn exec(cmd: &mut Command) -> Res<()> {
    let prog = cmd.get_program().to_string_lossy().into_owned();
    let out = cmd.output().map_err(|e| format!("{prog}: {e}"))?;
    let text = String::from_utf8_lossy(&out.stdout) + String::from_utf8_lossy(&out.stderr);
    for l in text.lines().filter(|l| !l.trim().is_empty()) {
        eprintln!("  {l}");
    }
    if out.status.success() {
        return Ok(());
    }
    let last = text
        .lines()
        .rfind(|l| !l.trim().is_empty())
        .unwrap_or("no output");
    Err(format!("{prog} ({}): {last}", out.status))
}

fn s3(url: &str, file: &Path, name: &str, keep: usize) -> Res<()> {
    let bad = || "expected http(s)://HOST/BUCKET[/PREFIX]".to_string();
    let (scheme, rest) = url.split_once("://").ok_or_else(bad)?;
    let (host, path) = rest.split_once('/').ok_or_else(bad)?;
    let path = path.trim_matches('/');
    let (bucket, prefix) = path.split_once('/').unwrap_or((path, ""));
    if !matches!(scheme, "http" | "https") || host.is_empty() || bucket.is_empty() {
        return Err(bad());
    }
    let base = format!("{scheme}://{host}/{bucket}");
    let key = |n: &str| {
        if prefix.is_empty() {
            n.to_string()
        } else {
            format!("{prefix}/{n}")
        }
    };
    curl(&[
        "-T",
        &file.display().to_string(),
        &format!("{base}/{}", key(name)),
    ])?;
    let enc: String = key("br")
        .bytes()
        .map(|b| {
            if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
                (b as char).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect();
    let list = curl(&[&format!("{base}?list-type=2&prefix={enc}")])?;
    let mut keys: Vec<&str> = list
        .split("<Key>")
        .skip(1)
        .filter_map(|s| Some(s.split_once("</Key>")?.0))
        .filter(|k| k.strip_prefix(&key("")).is_some_and(is_backup))
        .collect();
    keys.sort();
    for old in &keys[..keys.len().saturating_sub(keep)] {
        curl(&["-X", "DELETE", &format!("{base}/{old}")])?;
        log(&format!(
            "removed {old} from {base} (VP_BACKUP_KEEP={keep})"
        ));
    }
    Ok(())
}

pub fn audit_url(to: &str) -> Res<String> {
    let url = if let Some(rest) = to.strip_prefix("s3://") {
        let region = std::env::var("AWS_REGION")
            .or_else(|_| std::env::var("AWS_DEFAULT_REGION"))
            .unwrap_or_else(|_| "us-east-1".into());
        format!("https://s3.{region}.amazonaws.com/{rest}")
    } else {
        to.to_string()
    };
    let invalid = "VP_AUDIT_EXPORT_TO: expected https://HOST/BUCKET[/PREFIX] or s3://BUCKET[/PREFIX] (HTTP only on loopback), without credentials, query or fragment";
    let (scheme, rest) = url.split_once("://").ok_or(invalid)?;
    let (host, path) = rest.split_once('/').ok_or(invalid)?;
    let loopback = host
        .split(':')
        .next()
        .is_some_and(|h| matches!(h, "localhost" | "127.0.0.1"))
        || host.starts_with("[::1]:")
        || host == "[::1]";
    if host.is_empty()
        || path.trim_matches('/').is_empty()
        || !matches!(scheme, "https" | "http")
        || (scheme == "http" && !loopback)
        || url
            .chars()
            .any(|c| c.is_control() || c.is_whitespace() || "@?#\\\"".contains(c))
    {
        return Err(invalid.into());
    }
    Ok(url)
}

pub fn upload_audit(url: &str, file: &Path, name: &str) -> Res<()> {
    curl(&["--proto", "=https,http", "-T", &file.display().to_string(), &format!("{}/{name}", url.trim_end_matches('/'))])
        .map(|_| ())
        .map_err(|_| "audit upload failed; the completed local snapshot is retained; check the destination and AWS credentials".into())
}

fn curl(args: &[&str]) -> Res<String> {
    let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let q = |v: &str| format!("\"{}\"", v.replace('\\', "\\\\").replace('"', "\\\""));
    let (Some(id), Some(secret)) = (var("AWS_ACCESS_KEY_ID"), var("AWS_SECRET_ACCESS_KEY")) else {
        return Err("set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY".into());
    };
    let region = var("AWS_REGION")
        .or_else(|| var("AWS_DEFAULT_REGION"))
        .unwrap_or_else(|| "us-east-1".into());
    let mut cfg = format!(
        "user = {}\naws-sigv4 = {}\nheader = \"x-amz-content-sha256: UNSIGNED-PAYLOAD\"\n",
        q(&format!("{id}:{secret}")),
        q(&format!("aws:amz:{region}:s3"))
    );
    if let Some(t) = var("AWS_SESSION_TOKEN") {
        cfg += &format!("header = {}\n", q(&format!("x-amz-security-token: {t}")));
    }
    let mut child = Command::new("curl")
        .args([
            "-sS",
            "--fail-with-body",
            "--retry",
            "3",
            "--max-time",
            "600",
            "-w",
            "\n%{http_code}",
            "-K",
            "-",
        ])
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("running curl: {e}"))?;
    child
        .stdin
        .take()
        .expect("piped")
        .write_all(cfg.as_bytes())
        .map_err(|e| format!("curl: {e}"))?;
    let out = child.wait_with_output().map_err(|e| format!("curl: {e}"))?;
    let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
    let (body, status) = stdout
        .rsplit_once('\n')
        .map_or((String::new(), ""), |(b, s)| (b.to_string(), s.trim()));
    if out.status.success() && status.starts_with('2') {
        return Ok(body);
    }
    let tag = |t: &str| {
        Some(
            body.split_once(&format!("<{t}>"))?
                .1
                .split_once(&format!("</{t}>"))?
                .0
                .to_string(),
        )
    };
    let why = match String::from_utf8_lossy(&out.stderr).lines().next() {
        Some(line) => line.to_string(),
        None if out.status.success() => format!("unexpected HTTP status {status}"),
        None => "failed".to_string(),
    };
    Err(match (tag("Code"), tag("Message")) {
        (Some(c), m) => format!("{why} {c}: {}", m.unwrap_or_default()),
        _ => why,
    })
}

fn read_status(ctx: &Ctx) -> HashMap<String, String> {
    fs::read_to_string(ctx.state.join(STATUS))
        .unwrap_or_default()
        .lines()
        .filter_map(|l| {
            l.split_once('\t')
                .map(|(k, v)| (k.to_string(), v.to_string()))
        })
        .collect()
}

pub struct Status {
    pub state: &'static str,
    pub ok: u64,
    pub finished: u64,
    pub file: String,
    pub to: String,
    pub error: String,
    pub key: String,
    pub legacy: bool,
}

pub fn status(ctx: &Ctx) -> Status {
    let s = read_status(ctx);
    let n = |k: &str| s.get(k).and_then(|v| v.parse().ok()).unwrap_or(0);
    let (ok, finished) = (n("ok"), n("finished"));
    let error = s.get("error").cloned().unwrap_or_default();
    let legacy = !ctx.state.join(PUBLIC).exists() && ctx.state.join(LEGACY_CERT).exists();
    let state = if !ctx.state.join(PUBLIC).exists() && !legacy {
        "off"
    } else if !error.is_empty() {
        "failed"
    } else if ok == 0 {
        "never"
    } else if now().saturating_sub(ok) > STALE {
        "stale"
    } else if s.get("to").is_none_or(|t| t.is_empty()) {
        "local"
    } else {
        "ok"
    };
    let get = |k: &str| s.get(k).cloned().unwrap_or_default();
    let key = std::env::var("VP_BACKUP_KEY")
        .ok()
        .filter(|k| Path::new(k).exists())
        .unwrap_or_default();
    Status {
        state,
        ok,
        finished,
        file: get("file"),
        to: get("to"),
        error,
        key,
        legacy,
    }
}

fn init(ctx: &Ctx) -> Res<()> {
    use x_wing::{Decapsulator, Generate, KeyExport};
    let public = ctx.state.join(PUBLIC);
    if public.exists() {
        return Err(format!(
            "{} exists: backups already go to its key",
            public.display()
        ));
    }
    let secret = x_wing::DecapsulationKey::try_generate().map_err(|e| format!("random: {e}"))?;
    let hex = |b: &[u8]| b.iter().map(|b| format!("{b:02x}")).collect::<String>();
    write_private(
        &public,
        &format!("{}\n", hex(&secret.encapsulation_key().to_bytes())),
    )?;
    let legacy = ctx.state.join(LEGACY_CERT);
    let replaced = legacy.exists();
    if replaced {
        fs::remove_file(&legacy).map_err(|e| format!("{}: {e}", legacy.display()))?;
    }
    println!("{KEY_PREFIX}{}", hex(secret.as_bytes()));
    eprintln!(
        "Backups are now encrypted to {} (X-Wing: ML-KEM-768 and X25519). The line above is the only copy of the backup key: save it in your password manager now. `vp restore` needs it, and this broker can't read its own backups.",
        public.display()
    );
    if replaced {
        eprintln!(
            "Backups made before now still need the old backup key; keep it until they have expired."
        );
    }
    Ok(())
}

fn seal(public: &str, plain: Vec<u8>) -> Res<Vec<u8>> {
    use x_wing::{Encapsulate, TryKeyInit};
    let bytes = unhex(public.trim()).ok_or("backup.pub: not a backup key")?;
    let public = x_wing::EncapsulationKey::new_from_slice(&bytes)
        .map_err(|_| "backup.pub: not a backup key")?;
    let (ct, shared) = public.encapsulate();
    let mut out = [SEALED, ct.as_slice()].concat();
    let mut body = plain;
    aead(&shared)?
        .seal_in_place_append_tag(
            ring::aead::Nonce::assume_unique_for_key([0; 12]),
            ring::aead::Aad::from(&out),
            &mut body,
        )
        .map_err(|_| "encrypting the backup failed")?;
    out.extend(body);
    Ok(out)
}

fn open(key: &str, data: &[u8]) -> Res<Vec<u8>> {
    use x_wing::Decapsulate;
    let wrong = "wrong key, or the file was changed or cut short";
    let seed: [u8; 32] = key
        .strip_prefix(KEY_PREFIX)
        .and_then(unhex)
        .and_then(|b| b.try_into().ok())
        .ok_or("--key: not a backup key (it starts with vp-backup-key-1:)")?;
    let secret = x_wing::DecapsulationKey::from(seed);
    let head = SEALED.len() + x_wing::CIPHERTEXT_SIZE;
    if data.len() < head + 16 {
        return Err(wrong.into());
    }
    let ct = x_wing::Ciphertext::try_from(&data[SEALED.len()..head]).map_err(|_| wrong)?;
    let shared = secret.decapsulate(&ct);
    let mut body = data[head..].to_vec();
    let plain = aead(&shared)?
        .open_in_place(
            ring::aead::Nonce::assume_unique_for_key([0; 12]),
            ring::aead::Aad::from(&data[..head]),
            &mut body,
        )
        .map_err(|_| wrong)?;
    Ok(plain.to_vec())
}

fn aead(shared: &[u8]) -> Res<ring::aead::LessSafeKey> {
    ring::aead::UnboundKey::new(&ring::aead::AES_256_GCM, shared)
        .map(ring::aead::LessSafeKey::new)
        .map_err(|_| "backup key: bad length".into())
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    (s.len().is_multiple_of(2) && s.is_ascii())
        .then(|| {
            (0..s.len())
                .step_by(2)
                .map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok())
                .collect()
        })
        .flatten()
}

fn write(ctx: &Ctx, out: &str) -> Res<()> {
    let public = fs::read_to_string(ctx.state.join(PUBLIC)).ok();
    let cert = ctx.state.join(LEGACY_CERT);
    if public.is_none() && !cert.exists() {
        return Err(
            "no backup key: run `vp backup init` once and save the key it prints in your password manager"
                .into(),
        );
    }
    let (archive, files) = {
        let _lock = ctx.lock()?;
        snapshot(&ctx.state)?
    };
    let enc = match public {
        Some(public) => seal(&public, archive)?,
        None => openssl(
            &[
                "cms",
                "-encrypt",
                "-binary",
                "-aes-256-gcm",
                "-outform",
                "DER",
                &cert.display().to_string(),
            ],
            Some(archive),
        )?,
    };
    if out == "-" {
        std::io::stdout()
            .write_all(&enc)
            .map_err(|e| format!("stdout: {e}"))?;
    } else {
        let tmp = format!("{out}.tmp");
        let err = |e: std::io::Error| format!("{out}: {e}");
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(err)?;
        f.write_all(&enc).map_err(err)?;
        fs::rename(&tmp, out).map_err(err)?;
    }
    eprintln!(
        "backup: {files} files, {} bytes encrypted, written to {out}",
        enc.len()
    );
    Ok(())
}

fn snapshot(state: &Path) -> Res<(Vec<u8>, usize)> {
    let mut out = format!("{MAGIC}\t{}\n", now()).into_bytes();
    let mut count = 0;
    let mut dirs = vec![PathBuf::new()];
    let err = |p: &Path, e: std::io::Error| format!("{}: {e}", p.display());
    while let Some(rel) = dirs.pop() {
        let dir = state.join(&rel);
        let mut entries = fs::read_dir(&dir)
            .and_then(|d| d.collect::<Result<Vec<_>, _>>())
            .map_err(|e| err(&dir, e))?;
        entries.sort_by_key(|e| e.file_name());
        for e in entries {
            let rel = rel.join(e.file_name());
            let name = rel.display().to_string();
            let rotated = name
                .rsplit_once('.')
                .is_some_and(|(log, n)| log.ends_with(".log") && n.parse::<u64>().is_ok());
            if name == "bin"
                || name == "setup"
                || name == ".lock"
                || name == STATUS
                || name.ends_with(".tmp")
                || rotated
            {
                continue;
            }
            let meta = e.metadata().map_err(|x| err(&e.path(), x))?;
            if meta.is_dir() {
                dirs.push(rel);
                continue;
            }
            if !meta.is_file() {
                continue;
            }
            if name.contains(['\t', '\n']) {
                return Err(format!("{}: unsupported file name", e.path().display()));
            }
            let mut body = fs::read(e.path()).map_err(|x| err(&e.path(), x))?;
            if name.ends_with(".log") {
                body.truncate(body.iter().rposition(|b| *b == b'\n').map_or(0, |i| i + 1));
            }
            out.extend(
                format!(
                    "{}\t{:o}\t{name}\n",
                    body.len(),
                    meta.permissions().mode() & 0o777
                )
                .as_bytes(),
            );
            out.extend(body);
            count += 1;
        }
    }
    Ok((out, count))
}

type Files = Vec<(PathBuf, u32, Vec<u8>)>;

fn parse(mut b: &[u8]) -> Res<(u64, Files)> {
    let bad = || "not a vp backup (or an unsupported version)".to_string();
    let line = |b: &mut &[u8]| -> Res<String> {
        let i = b.iter().position(|c| *c == b'\n').ok_or_else(bad)?;
        let l = String::from_utf8(b[..i].to_vec()).map_err(|_| bad())?;
        *b = &b[i + 1..];
        Ok(l)
    };
    let head = line(&mut b)?;
    let taken = head
        .strip_prefix(&format!("{MAGIC}\t"))
        .and_then(|t| t.parse().ok())
        .ok_or_else(bad)?;
    let mut files = vec![];
    while !b.is_empty() {
        let l = line(&mut b)?;
        let mut f = l.splitn(3, '\t');
        let (Some(len), Some(mode), Some(path)) = (f.next(), f.next(), f.next()) else {
            return Err(bad());
        };
        let len: usize = len.parse().map_err(|_| bad())?;
        let mode = u32::from_str_radix(mode, 8).map_err(|_| bad())?;
        let path = PathBuf::from(path);
        if path.as_os_str().is_empty()
            || !path.components().all(|c| matches!(c, Component::Normal(_)))
            || len > b.len()
        {
            return Err(bad());
        }
        files.push((path, mode, b[..len].to_vec()));
        b = &b[len..];
    }
    Ok((taken, files))
}

pub fn restore(ctx: &Ctx, args: &[&str]) -> Res<()> {
    let (mut input, mut key, mut force) = (None, None, false);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match *a {
            "--key" => key = Some(*it.next().ok_or("--key needs a value")?),
            "--force" => force = true,
            a if input.is_none() && (a == "-" || !a.starts_with("--")) => input = Some(a),
            _ => return Err(crate::USAGE.into()),
        }
    }
    let input = input.ok_or(crate::USAGE)?;
    let key = key.ok_or("--key KEY: the backup key `vp backup init` printed, in a file or as a password manager reference such as op:op://vault/item/field")?;
    let data = if input == "-" {
        let mut d = vec![];
        std::io::stdin()
            .read_to_end(&mut d)
            .map_err(|e| format!("stdin: {e}"))?;
        d
    } else {
        fs::read(input).map_err(|e| format!("{input}: {e}"))?
    };
    let plain = if data.starts_with(SEALED) {
        let value = match crate::store::of_source(key) {
            Some((store, reference)) if !Path::new(key).exists() => store.read(reference)?,
            _ => fs::read_to_string(key).map_err(|e| format!("{key}: {e}"))?,
        };
        open(value.trim(), &data).map_err(|e| format!("cannot decrypt {input}: {e}"))?
    } else {
        openssl(
            &[
                "cms", "-decrypt", "-binary", "-inform", "DER", "-inkey", key,
            ],
            Some(data),
        )
        .map_err(|e| {
            format!("cannot decrypt {input}: wrong key, or the file was changed or cut short\n{e}")
        })?
    };
    let (taken, files) = parse(&plain)?;

    let sibling = |suffix: &str| {
        let name = ctx
            .state
            .file_name()
            .map_or(".state".into(), |n| n.to_string_lossy().into_owned());
        ctx.state.with_file_name(format!("{name}.{suffix}"))
    };
    let tmp = sibling("restoring");
    let err = |p: &Path, e: std::io::Error| format!("{}: {e}", p.display());
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).map_err(|e| err(&tmp, e))?;
    let sync_dir = |dir: &Path| {
        fs::File::open(dir)
            .and_then(|d| d.sync_all())
            .map_err(|e| err(dir, e))
    };
    let mut dirs = std::collections::BTreeSet::from([tmp.clone()]);
    for (rel, mode, body) in &files {
        let path = tmp.join(rel);
        if let Some(dir) = path.parent() {
            fs::create_dir_all(dir).map_err(|e| err(dir, e))?;
            dirs.insert(dir.to_path_buf());
        }
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(*mode)
            .open(&path)
            .map_err(|e| err(&path, e))?;
        f.write_all(body).map_err(|e| err(&path, e))?;
        f.sync_all().map_err(|e| err(&path, e))?;
    }
    let mut carried = std::collections::BTreeSet::new();
    let _lock = if ctx.state.exists() {
        Some(ctx.lock()?)
    } else {
        None
    };
    let mut aside = None;
    if ctx.state.exists() {
        let current: Vec<String> = fs::read_dir(&ctx.state)
            .map_err(|e| err(&ctx.state, e))?
            .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().into_owned()))
            .filter(|n| n != "bin" && n != ".lock")
            .collect();
        if !current.is_empty() && !force {
            let _ = fs::remove_dir_all(&tmp);
            return Err(format!(
                "{} already holds a broker's state; stop that broker and pass --force to replace it (the current state is kept aside)",
                ctx.state.display()
            ));
        }
        if !current.is_empty() {
            carried = ctx.grants().and_then(|g| ctx.issued(&g)).map_err(|e| {
                let _ = fs::remove_dir_all(&tmp);
                format!("cannot read the placeholders the current state issued ({e}), so the restore could let one be issued again; nothing was changed. Fix that file, or move {} aside yourself and restore into an empty directory", ctx.state.display())
            })?;
        }
        aside = Some((unused(&sibling, now()), current.is_empty()));
    }
    let staged = Ctx {
        state: tmp.clone(),
        base: ctx.base.clone(),
        out: ctx.out.clone(),
        mgmt: ctx.mgmt.clone(),
    };
    let stage = staged
        .record_hashes(carried)
        .and_then(|_| staged.record_issued(&staged.grants()?))
        .and_then(|_| {
            fs::set_permissions(&tmp, fs::Permissions::from_mode(0o700)).map_err(|e| err(&tmp, e))
        })
        .and_then(|_| dirs.iter().try_for_each(|d| sync_dir(d)));
    if let Err(e) = stage {
        let _ = fs::remove_dir_all(&tmp);
        return Err(format!(
            "cannot stage the restored state ({e}); nothing was changed"
        ));
    }
    if let Some((old, empty)) = &aside {
        let kept = ["bin", "setup"];
        let swap = || -> Res<()> {
            fs::rename(&ctx.state, old).map_err(|e| err(&ctx.state, e))?;
            for name in kept {
                if old.join(name).exists() {
                    fs::rename(old.join(name), tmp.join(name))
                        .map_err(|e| err(&old.join(name), e))?;
                }
            }
            fs::rename(&tmp, &ctx.state).map_err(|e| err(&tmp, e))
        };
        if let Err(e) = swap() {
            for name in kept {
                if tmp.join(name).exists() && !old.join(name).exists() {
                    let _ = fs::rename(tmp.join(name), old.join(name));
                }
            }
            if !ctx.state.exists() {
                let _ = fs::rename(old, &ctx.state);
            }
            let _ = fs::remove_dir_all(&tmp);
            return Err(format!(
                "{e}; the restore was undone and the current state is unchanged"
            ));
        }
        if *empty {
            let _ = fs::remove_dir_all(old);
        } else {
            eprintln!("the previous state is kept in {}", old.display());
        }
    } else {
        fs::rename(&tmp, &ctx.state).map_err(|e| err(&tmp, e))?;
    }
    if let Some(parent) = ctx.state.parent().filter(|p| !p.as_os_str().is_empty()) {
        sync_dir(parent)?;
    }

    let (grants, now) = (ctx.grants()?, now());
    let lines = |f: &str| fs::read_to_string(ctx.state.join(f)).map_or(0, |t| t.lines().count());
    println!(
        "restored {} files from a backup taken {}",
        files.len(),
        fmt_utc(taken)
    );
    println!(
        "{} grant(s) ({} active), {} machine(s), {} secret(s), {} grant event(s), {} proxy log line(s)",
        grants.len(),
        grants.iter().filter(|g| g.active(now)).count(),
        ctx.machines()?.len(),
        ctx.secrets()?.len(),
        lines("events.tsv"),
        lines("audit.log")
    );
    for note in crate::oauth::restore_notes(ctx, taken)? {
        println!("{note}");
    }
    if let Err(e) = ctx.apply(false) {
        eprintln!("vp: rendering the proxy config: {e}");
    }
    println!("Start the broker (./start.sh), or run `vp apply` if its proxy is already running.");
    Ok(())
}

fn unused(sibling: &dyn Fn(&str) -> PathBuf, at: u64) -> PathBuf {
    let mut path = sibling(&format!("pre-restore-{at}"));
    let mut n = 0;
    while path.exists() {
        n += 1;
        path = sibling(&format!("pre-restore-{at}-{n}"));
    }
    path
}

fn openssl(args: &[&str], input: Option<Vec<u8>>) -> Res<Vec<u8>> {
    let mut child = Command::new("openssl")
        .args(args)
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("running openssl: {e}"))?;
    let feeder = input.map(|data| {
        let mut stdin = child.stdin.take().expect("piped");
        std::thread::spawn(move || stdin.write_all(&data))
    });
    let out = child
        .wait_with_output()
        .map_err(|e| format!("openssl: {e}"))?;
    if let Some(f) = feeder {
        let _ = f.join();
    }
    if !out.status.success() {
        let msg = String::from_utf8_lossy(&out.stderr);
        return Err(format!(
            "openssl {}: {}",
            args[0],
            msg.lines().next().unwrap_or("failed")
        ));
    }
    Ok(out.stdout)
}
