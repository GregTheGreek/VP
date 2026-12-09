use std::fs::{self, File};
use std::io::{BufRead, BufReader, IsTerminal, Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};

use crate::{Ctx, Res, now, write_private};

pub fn check_file(ctx: &Ctx, name: &str, path: &str) -> Res<()> {
    let fix =
        format!("Run `vp secret paste {name}`, which stores the key where the proxy reads it");
    if let Some(own) = broker_own(ctx, path) {
        return Err(format!(
            "{path} is the broker's own file under {own}, not a key: a secret can't read it. {fix}."
        ));
    }
    if let Some(dir) = hidden_from_proxy(path) {
        return Err(format!(
            "the proxy can't read {path}: its service hides {dir} from it. {fix}."
        ));
    }
    File::open(path)
        .and_then(|mut f| f.read(&mut [0; 1]))
        .map(drop)
        .map_err(|e| {
            let user = Command::new("id")
                .arg("-un")
                .output()
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .unwrap_or_default();
            format!("the proxy can't read {path} ({e}); it reads files as {user}. {fix}.")
        })
}

fn broker_own(ctx: &Ctx, path: &str) -> Option<String> {
    let real = |p: &Path| fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    let path = real(Path::new(path));
    let state = real(&ctx.state);
    if path.starts_with(&state) && !path.starts_with(real(&ctx.state.join("vault"))) {
        return Some(state.display().to_string());
    }
    let etc = real(Path::new("/etc/vp"));
    path.starts_with(&etc).then(|| etc.display().to_string())
}

pub fn forget(ctx: &Ctx, name: &str, source: &str) -> Res<()> {
    let Ok(vault) = fs::canonicalize(ctx.state.join("vault")) else {
        return Ok(());
    };
    let pasted = vault.join(name);
    if source.strip_prefix("file:") == Some(&*pasted.to_string_lossy()) {
        match fs::remove_file(&pasted) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
                return Err(format!("{}: {e}", pasted.display()));
            }
            _ => {}
        }
    }
    Ok(())
}

pub fn refuse_pasted_alias(ctx: &Ctx, name: &str, source: &str) -> Res<()> {
    let (Some(path), Ok(vault)) = (
        source.strip_prefix("file:"),
        fs::canonicalize(ctx.state.join("vault")),
    ) else {
        return Ok(());
    };
    let Ok(real) = fs::canonicalize(path) else {
        return Ok(());
    };
    let Some(owner) = real
        .strip_prefix(&vault)
        .ok()
        .and_then(|f| f.to_str())
        .filter(|f| *f != name && !f.contains('/'))
    else {
        return Ok(());
    };
    let pasted = format!("file:{}", vault.join(owner).display());
    if ctx
        .secrets()?
        .iter()
        .any(|s| s.name == owner && crate::signing::credential_source(&s.source) == pasted)
    {
        return Err(format!(
            "{path} is secret {owner}'s pasted key, which `vp secret rm {owner}` deletes: give {name} its own with `vp secret paste {name}`"
        ));
    }
    Ok(())
}

fn hidden_from_proxy(path: &str) -> Option<&'static str> {
    let out = Command::new("systemctl")
        .args(["show", "vp-proxy", "-p", "ProtectHome", "-p", "PrivateTmp"])
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let set = |key: &str, hiding: &[&str]| {
        text.lines()
            .any(|l| l.strip_prefix(key).is_some_and(|v| hiding.contains(&v)))
    };
    let home = set("ProtectHome=", &["yes", "tmpfs"]);
    let tmp = set("PrivateTmp=", &["yes", "disconnected"]);
    let path = Path::new(path);
    [
        ("/home", home),
        ("/root", home),
        ("/run/user", home),
        ("/tmp", tmp),
        ("/var/tmp", tmp),
    ]
    .into_iter()
    .find(|(dir, hidden)| *hidden && path.starts_with(dir))
    .map(|(dir, _)| dir)
}

pub fn saved(ctx: &Ctx, name: &str) -> Res<()> {
    let now = now();
    if ctx
        .grants()?
        .iter()
        .any(|g| g.secret == name && g.active(now))
    {
        ctx.apply(true)?;
    }
    Ok(())
}

pub fn paste(ctx: &Ctx, name: &str) -> Res<String> {
    if name.is_empty()
        || name.starts_with('.')
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return Err(format!(
            "invalid name: {name:?}: a pasted secret's name is letters, digits, . _ and -, such as anthropic"
        ));
    }
    crate::oauth::refuse_connection(ctx, name)?;
    paste_value(ctx, name, &read_value(name)?)
}

pub fn paste_value(ctx: &Ctx, name: &str, value: &str) -> Res<String> {
    if name.is_empty()
        || name.starts_with('.')
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return Err(format!(
            "invalid name: {name:?}: a pasted secret's name is letters, digits, . _ and -, such as anthropic"
        ));
    }
    crate::oauth::refuse_connection(ctx, name)?;
    let value = value.trim_matches(|c: char| c.is_whitespace());
    if value.is_empty() {
        return Err(format!("no key entered for {name}: nothing saved"));
    }
    let dir = ctx.state.join("vault");
    fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let path = fs::canonicalize(&dir)
        .map_err(|e| format!("{}: {e}", dir.display()))?
        .join(name);
    write_private(&path, value)?;
    let name = crate::add_secret(ctx, name, &format!("file:{}", path.display()))?;
    saved(ctx, &name)?;
    Ok(format!(
        "secret {name} saved: pasted into {}, which only the broker reads",
        path.display()
    ))
}

fn read_value(name: &str) -> Res<String> {
    if !std::io::stdin().is_terminal() {
        let mut value = String::new();
        std::io::stdin()
            .read_to_string(&mut value)
            .map_err(|e| format!("stdin: {e}"))?;
        return Ok(value);
    }
    let tty = File::options()
        .read(true)
        .write(true)
        .open("/dev/tty")
        .map_err(|e| format!("/dev/tty: {e}"))?;
    let stty = |arg: &str| {
        Command::new("stty")
            .arg(arg)
            .stdin(tty.try_clone().map(Stdio::from).unwrap_or(Stdio::null()))
            .status()
    };
    write!(&tty, "Paste the key for {name} (input hidden): ")
        .map_err(|e| format!("/dev/tty: {e}"))?;
    stty("-echo").map_err(|e| format!("stty: {e}"))?;
    let mut value = String::new();
    let read = BufReader::new(&tty).read_line(&mut value);
    let _ = stty("echo");
    let _ = writeln!(&tty);
    read.map_err(|e| format!("/dev/tty: {e}"))?;
    Ok(value)
}
