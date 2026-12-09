use std::fs;
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use crate::Res;
use vp_machine::run::{broker_url, host_port, machine_token, request};

const OWNER_VP: &str = "/usr/local/bin/vp";
const DEFAULT_SECRET: &str = "anthropic";
const BROKER_STATE: &str = "/var/lib/vp";
const USAGE: &str =
    "usage: vp try [[NAME=]file:PATH | [NAME=]env:VAR] [--host HOST] [--machine NAME]
       vp try move USER@HOST [--key FILE] [--force] [--yes]";

struct Source {
    name: String,
    value: String,
    left: Option<String>,
}

pub fn run(args: &[&str]) -> Res<()> {
    match args {
        ["move", rest @ ..] => move_to(rest),
        _ => start(args),
    }
}

fn start(args: &[&str]) -> Res<()> {
    let (mut source, mut host, mut machine) = (None, None, None);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match *a {
            "--host" => {
                host = Some(
                    it.next()
                        .ok_or("--host needs a host, such as api.example.com")?
                        .to_string(),
                )
            }
            "--machine" => machine = Some(it.next().ok_or("--machine needs a name")?.to_string()),
            s if source.is_none() && !s.starts_with("--") => source = Some(s),
            _ => return Err(USAGE.into()),
        }
    }
    let source = source.map(read_source).transpose()?;
    let secret = source
        .as_ref()
        .map_or(DEFAULT_SECRET.to_string(), |s| s.name.clone());
    let broker = same_machine_broker()?;
    let ca = Path::new("/etc/vp/ca.crt");
    if fs::metadata(ca).is_err() {
        return Err(format!(
            "{} is missing, so `vp run` can't trust the proxy here: re-run the install line with --network local",
            ca.display()
        ));
    }
    let user = whoami();
    let machine = clean_name(&machine.unwrap_or_else(hostname))?;
    let set_up = setup(&broker, &secret, source.as_ref(), host.as_deref(), &machine);
    let _ = Command::new("sudo").arg("-k").status();
    let granted = set_up?;
    let nopasswd = Command::new("sudo")
        .args(["-n", "true"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success());
    let _ = Command::new("sudo").arg("-k").status();

    let mut warnings = vec!["same-machine"];
    println!();
    println!("vp try: this computer is its own broker, and machine {machine} on it.");
    println!();
    println!(
        "This is weaker than a real broker. The key is on this computer, in the broker's state (/var/lib/vp), and only the OS user boundary keeps it from your agents: the broker runs as the vp user, your agents run as {user}. Anything that runs as root, or as {user} with sudo, can read it. A real broker keeps keys on another computer, where agents never run."
    );
    if nopasswd {
        warnings.push("sudo-without-password");
        println!();
        println!(
            "Warning: {user} can run sudo without a password, so anything running as {user}, your agents included, can read the key. Use a key you can revoke, or make sudo ask for a password."
        );
    }
    if let Some(left) = source.as_ref().and_then(|s| s.left.as_ref()) {
        warnings.push(if left.starts_with("env:") {
            "key-in-env"
        } else {
            "key-file-left"
        });
        println!();
        match left.strip_prefix("env:") {
            Some(var) => println!(
                "{var} still holds the key in this shell, and agents started from it inherit it: unset {var}, and remove it from your shell profile."
            ),
            None => println!(
                "{left} still holds the key, readable by your agents as {user}: delete it once vp run works (rm {left})."
            ),
        }
    }
    println!();
    println!(
        "Granted {secret}{}: {granted}",
        host.as_ref().map_or(String::new(), |h| format!(" for {h}"))
    );
    println!(
        "Run an agent or any command with it: vp run -- claude   (vp run -- <command>; vp list shows the grants)"
    );
    println!();
    println!(
        "Move to a real broker later: install one on another computer (the install line), then run here:"
    );
    println!("  vp try move USER@BROKER");
    println!(
        "It moves the keys, grants and this machine to that broker over ssh, makes this computer one of its machines, and removes the broker and its keys from here."
    );
    println!();
    println!(
        "vp-try: ok machine={machine} secret={secret} broker={broker} warnings={}",
        warnings.join(",")
    );
    Ok(())
}

fn setup(
    broker: &str,
    secret: &str,
    source: Option<&Source>,
    host: Option<&str>,
    machine: &str,
) -> Res<String> {
    let providers = String::from_utf8_lossy(&owner(&["providers"], None)?).into_owned();
    let preset = providers
        .lines()
        .skip(1)
        .map(|l| l.split('\t').collect::<Vec<_>>())
        .find(|c| c.first() == Some(&secret));
    match (&preset, host) {
        (None, None) => {
            return Err(format!(
                "{secret} is not one of vp's providers (vp providers): name the host it is sent to with --host HOST"
            ));
        }
        (Some(c), None) if c.get(1) == Some(&"(--host required)") => {
            return Err(format!(
                "the {secret} provider has no fixed host: name it with --host HOST"
            ));
        }
        _ => {}
    }
    let known = String::from_utf8_lossy(&owner(&["machine", "list"], None)?).into_owned();
    let existing = known.lines().any(|l| l.split('\t').next() == Some(machine));
    if existing {
        let mine = machine_token()
            .ok()
            .flatten()
            .and_then(|t| request(broker, "GET", "/v1/env", Some(&t)).ok())
            .is_some_and(|b| b.lines().next() == Some(&format!("machine\t{machine}")));
        if !mine {
            return Err(format!(
                "machine {machine} is already registered on this broker, and this computer's token isn't its: pick another name with --machine NAME"
            ));
        }
    }
    let secrets = String::from_utf8_lossy(&owner(&["secret", "list"], None)?).into_owned();
    let had_secret = match secrets
        .lines()
        .map(|l| l.split('\t').collect::<Vec<_>>())
        .find(|c| c.first() == Some(&secret))
    {
        Some(c) if c.get(1) == Some(&format!("file:{BROKER_STATE}/vault/{secret}").as_str()) => {
            true
        }
        Some(c) => {
            return Err(format!(
                "secret {secret} already exists on this broker ({}), and vp try would replace it: name the key you give it something else, such as {secret}-try=file:PATH",
                c.get(1).unwrap_or(&"another source")
            ));
        }
        None => false,
    };

    let done = (|| -> Res<String> {
        match source {
            Some(s) => {
                owner(&["secret", "paste", secret], Some(s.value.as_bytes()))?;
            }
            None => {
                eprintln!(
                    "No key given (vp try NAME=file:PATH or NAME=env:VAR): paste the {secret} key instead."
                );
                owner(&["secret", "paste", secret], None)?;
            }
        }
        let added = if existing {
            None
        } else {
            Some(owner(&["machine", "add", machine, "any"], None)?)
        };
        let mut grant = vec!["grant", secret, "--machine", machine];
        if preset.is_some() {
            grant.extend(["--provider", secret]);
        }
        if let Some(h) = host {
            grant.extend(["--host", h]);
        }
        let granted = String::from_utf8_lossy(&owner(&grant, None)?)
            .trim()
            .to_string();
        let issued = match added {
            Some(out) => out,
            None => owner(&["machine", "token", machine], None)?,
        };
        let code = enroll_code(&String::from_utf8_lossy(&issued))
            .ok_or("the broker printed no enrollment code")?;
        vp_machine::run::enroll(&[&code])?;
        Ok(granted)
    })();
    if done.is_err() {
        if !existing {
            let _ = owner(&["machine", "rm", machine], None);
        }
        if !had_secret {
            let _ = owner(&["secret", "rm", secret], None);
        }
        if had_secret {
            eprintln!(
                "vp try: undone; the machine it added is gone, and secret {secret} keeps the key you gave it now"
            );
        } else {
            eprintln!("vp try: undone; nothing it added is left on the broker");
        }
    }
    done
}

fn read_source(arg: &str) -> Res<Source> {
    let (name, spec) = match arg.split_once('=') {
        Some((n, s)) if !n.contains(':') => (n.to_string(), s),
        _ => (DEFAULT_SECRET.to_string(), arg),
    };
    if name.is_empty()
        || name.starts_with('.')
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return Err(format!(
            "invalid secret name {name:?}: letters, digits, . _ and -, not starting with ."
        ));
    }
    let (value, left) = if let Some(path) = spec.strip_prefix("file:") {
        let path = match path.strip_prefix("~/") {
            Some(rest) => std::env::var("HOME")
                .map(|h| format!("{h}/{rest}"))
                .unwrap_or(path.to_string()),
            None => path.to_string(),
        };
        (
            fs::read_to_string(&path).map_err(|e| format!("{path}: {e}"))?,
            path,
        )
    } else if let Some(var) = spec.strip_prefix("env:") {
        (
            std::env::var(var).map_err(|_| format!("env:{var}: {var} is not set in this shell"))?,
            format!("env:{var}"),
        )
    } else {
        return Err(format!(
            "{spec}: vp try starts from file:PATH or env:VAR; add a password manager later with the install line's --store"
        ));
    };
    let value = value.trim().to_string();
    if value.is_empty() {
        return Err(format!("{spec} is empty: nothing saved"));
    }
    Ok(Source {
        name,
        value,
        left: Some(left),
    })
}

fn same_machine_broker() -> Res<String> {
    let broker = broker_url();
    let host = host_port(&broker)
        .rsplit_once(':')
        .map_or(host_port(&broker), |(h, _)| h);
    if !matches!(
        host.trim_matches(['[', ']']),
        "127.0.0.1" | "localhost" | "::1"
    ) {
        return Err(format!(
            "this broker is at {broker}, not on this computer: vp try sets up a same-machine broker (the install line with --network local)"
        ));
    }
    if Command::new("id")
        .arg("-u")
        .output()
        .is_ok_and(|o| o.stdout.trim_ascii() == b"0")
    {
        return Err(
            "run vp try as the user your agents run as, not as root: root reads the broker's keys"
                .into(),
        );
    }
    let state = PathBuf::from(BROKER_STATE);
    match fs::read_dir(&state) {
        Err(e) if e.kind() == ErrorKind::PermissionDenied => Ok(broker),
        Err(e) if e.kind() == ErrorKind::NotFound => Err(format!(
            "no broker on this computer ({} is missing): run the install line with --network local first",
            state.display()
        )),
        Err(e) => Err(format!("{}: {e}", state.display())),
        Ok(_) => Err(format!(
            "the broker's state, {}, is readable by {}: your agents could read its keys. vp try needs the broker under its own OS user (the install line with --network local)",
            state.display(),
            whoami()
        )),
    }
}

fn whoami() -> String {
    std::env::var("USER")
        .or_else(|_| std::env::var("LOGNAME"))
        .unwrap_or_else(|_| "you".into())
}

fn hostname() -> String {
    Command::new("hostname")
        .arg("-s")
        .output()
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|h| !h.is_empty())
        .unwrap_or_else(|| "this-computer".into())
}

fn clean_name(raw: &str) -> Res<String> {
    let n: String = raw
        .to_ascii_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' {
                c
            } else {
                '-'
            }
        })
        .collect();
    let n = n.trim_matches('-').chars().take(40).collect::<String>();
    if n.is_empty() {
        return Err(format!("invalid machine name {raw:?}"));
    }
    Ok(n)
}

fn enroll_code(out: &str) -> Option<String> {
    let i = out.find("vpe_")?;
    let code: String = out[i..]
        .chars()
        .take_while(|c| c.is_ascii_alphanumeric() || *c == '_')
        .collect();
    (code.len() > 4).then_some(code)
}

fn owner(args: &[&str], input: Option<&[u8]>) -> Res<Vec<u8>> {
    let mut child = Command::new(OWNER_VP)
        .args(args)
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::inherit()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|e| format!("{OWNER_VP}: {e}"))?;
    if let Some(b) = input {
        let mut stdin = child.stdin.take().ok_or("no stdin")?;
        stdin
            .write_all(b)
            .map_err(|e| format!("vp {}: {e}", args[..2.min(args.len())].join(" ")))?;
    }
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(format!(
            "vp {} failed on the broker",
            args[..2.min(args.len())].join(" ")
        ));
    }
    Ok(out.stdout)
}

fn shq(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

struct Ssh {
    host: String,
    ctl: PathBuf,
}

impl Ssh {
    fn cmd(&self, tty: bool, remote: &str) -> Command {
        let mut c = Command::new("ssh");
        c.args(["-o", "ControlMaster=auto", "-o", "ControlPersist=120", "-o"])
            .arg(format!("ControlPath={}", self.ctl.display()));
        if tty {
            c.arg("-t");
        }
        c.arg(&self.host).arg("--").arg(remote);
        c
    }

    fn out(&self, remote: &str, input: Option<&[u8]>) -> Res<String> {
        let mut child = self
            .cmd(false, remote)
            .stdin(if input.is_some() {
                Stdio::piped()
            } else {
                Stdio::inherit()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .map_err(|e| format!("ssh: {e}"))?;
        if let Some(b) = input {
            child
                .stdin
                .take()
                .ok_or("no stdin")?
                .write_all(b)
                .map_err(|e| format!("ssh {}: {e}", self.host))?;
        }
        let out = child.wait_with_output().map_err(|e| e.to_string())?;
        if !out.status.success() {
            return Err(format!("ssh {} failed", self.host));
        }
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    }
}

impl Drop for Ssh {
    fn drop(&mut self) {
        let _ = Command::new("ssh")
            .args(["-o"])
            .arg(format!("ControlPath={}", self.ctl.display()))
            .args(["-O", "exit", &self.host])
            .stderr(Stdio::null())
            .stdout(Stdio::null())
            .status();
        if let Some(dir) = self.ctl.parent() {
            let _ = fs::remove_dir_all(dir);
        }
    }
}

const RESTORE: &str = r#"set -eu
d=$1 force=$2 machine=$3 addr=$4
touched= finished=
revert() {
  rm -rf "$d"
  [ -n "$touched" ] || return 0
  if [ -z "$finished" ]; then
    aside=
    for a in /var/lib/vp.pre-restore-*; do
      [ -e "$a" ] || continue
      case "$before" in *"$a"*) ;; *) aside=$a ;; esac
    done
    if [ -n "$aside" ]; then
      rm -rf /var/lib/vp
      mv "$aside" /var/lib/vp
    fi
  fi
  systemctl start vp-proxy.service vp.service
}
trap revert EXIT
trap 'exit 1' HUP INT TERM
[ -f /etc/vp/broker.env ] && [ -x /usr/local/lib/vp/vp ] || { echo "no broker installed here" >&2; exit 3; }
if [ -z "$force" ] && { [ -s /var/lib/vp/secrets.tsv ] || [ -s /var/lib/vp/machines.tsv ]; }; then
  echo "this broker already has secrets or machines; vp try move --force replaces them (they are kept aside in /var/lib/vp.pre-restore-*)" >&2
  exit 3
fi
before=$(ls -d /var/lib/vp.pre-restore-* 2>/dev/null || true)
touched=1
systemctl stop vp.service vp-proxy.service
vp() { env VP_STATE=/var/lib/vp VP_BASE=/etc/vp/iron-proxy.base.yaml VP_NO_RELOAD=1 /usr/local/lib/vp/vp "$@"; }
vp restore "$d/backup" --key "$d/key" --force
vp machine add "$machine" "$addr"
rm -f /var/lib/vp/ui-token /var/lib/vp/ca/ca.srl
(umask 077; openssl rand -hex 24 >/var/lib/vp/mgmt-token)
(umask 077; openssl genrsa -out /var/lib/vp/ca/ca.key 4096 2>/dev/null)
openssl req -x509 -new -nodes -key /var/lib/vp/ca/ca.key -sha256 -days 3650 -subj "/CN=vp CA ($(hostname))" \
  -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' -out /var/lib/vp/ca/ca.crt
chown -R vp:vp /var/lib/vp
chmod 644 /var/lib/vp/ca/ca.crt
install -m 400 -o root -g root "$d/key" /etc/vp/backup.key.from-try
finished=1
"#;

const HOLD: &str = r#"set -eu
remove=$1
units= removing= b=
resume() {
  [ -z "$b" ] || rm -f "$b"
  [ -z "$removing" ] || return 0
  if [ -d /var/lib/vp.moving ] && [ ! -e /var/lib/vp ]; then mv /var/lib/vp.moving /var/lib/vp; fi
  [ -z "$units" ] || systemctl start $units
}
trap resume EXIT
trap 'exit 1' HUP INT TERM
[ ! -e /var/lib/vp.moving ] || { echo "/var/lib/vp.moving is left from an earlier move: move it back to /var/lib/vp or remove it" >&2; exit 3; }
for u in vp-backup.timer vp-update.timer vp-proxy.service vp.service; do
  if systemctl is-active --quiet "$u"; then units="$units $u"; fi
done
systemctl stop vp-backup.timer vp-update.timer vp-backup.service 2>/dev/null || true
systemctl stop vp.service vp-proxy.service
if [ -e /var/lib/vp/.lock ]; then flock /var/lib/vp/.lock mv /var/lib/vp /var/lib/vp.moving; else mv /var/lib/vp /var/lib/vp.moving; fi
b=$(mktemp)
(cd / && sudo -u vp env VP_STATE=/var/lib/vp.moving VP_BASE=/etc/vp/iron-proxy.base.yaml /usr/local/lib/vp/vp backup -) >"$b"
wc -c <"$b"
cat "$b"
exec >&2
rm -f "$b"
b=
read -r answer || exit 1
[ "$answer" = remove ] || exit 1
removing=1
sh -c "$remove"
"#;

const REMOVE_LINUX: &str = r#"systemctl disable --now vp-proxy.service vp.service vp-backup.timer vp-update.timer >/dev/null 2>&1 || true
systemctl stop vp-backup.service vp-update.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/vp-proxy.service /etc/systemd/system/vp.service /etc/systemd/system/vp-backup.service /etc/systemd/system/vp-backup.timer /etc/systemd/system/vp-update.service /etc/systemd/system/vp-update.timer
systemctl daemon-reload
find /var/lib/vp/vault /var/lib/vp.moving/vault -type f -exec shred -u {} + 2>/dev/null || true
rm -rf /var/lib/vp /var/lib/vp.* /var/lib/vp-backups /var/lib/vp-update /etc/vp /usr/local/lib/vp /usr/local/bin/vp
userdel vp 2>/dev/null || true
[ ! -e /var/lib/vp ] && [ ! -e /var/lib/vp.moving ] && [ ! -e /etc/vp ] && [ ! -e /usr/local/lib/vp ]
"#;

struct Hold(std::process::Child);

impl Hold {
    fn start() -> Res<(Hold, Vec<u8>)> {
        let mut child = Command::new("sudo")
            .args(["sh", "-c", HOLD, "sh", REMOVE_LINUX])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .map_err(|e| format!("sudo: {e}"))?;
        let mut out = std::io::BufReader::new(child.stdout.take().ok_or("no stdout")?);
        let hold = Hold(child);
        let failed =
            "backing up this computer's broker failed; it was started again and nothing moved";
        let mut size = String::new();
        std::io::BufRead::read_line(&mut out, &mut size).map_err(|_| failed)?;
        let mut backup = vec![0; size.trim().parse().map_err(|_| failed)?];
        std::io::Read::read_exact(&mut out, &mut backup).map_err(|_| failed)?;
        Ok((hold, backup))
    }

    fn remove(mut self) -> bool {
        self.0
            .stdin
            .take()
            .is_some_and(|mut s| s.write_all(b"remove\n").is_ok())
            && self.0.wait().is_ok_and(|s| s.success())
    }
}

impl Drop for Hold {
    fn drop(&mut self) {
        drop(self.0.stdin.take());
        let _ = self.0.wait();
    }
}

fn move_to(args: &[&str]) -> Res<()> {
    let moved = move_steps(args);
    let _ = Command::new("sudo").arg("-k").status();
    moved
}

fn seen_from(remote: &str) -> Option<String> {
    let refusal = request(remote, "GET", "/v1/env", None).err()?;
    let first = refusal.message.split_whitespace().next()?.to_string();
    first.parse::<std::net::IpAddr>().is_ok().then_some(first)
}

fn move_steps(args: &[&str]) -> Res<()> {
    let (mut host, mut key, mut force, mut yes) = (None, None, false, false);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match *a {
            "--key" => key = Some(*it.next().ok_or("--key needs the backup key file")?),
            "--force" => force = true,
            "--yes" => yes = true,
            h if host.is_none() && !h.starts_with('-') => host = Some(h),
            _ => return Err(USAGE.into()),
        }
    }
    let host = host.ok_or(USAGE)?;
    let local = same_machine_broker()?;
    let token = machine_token()?.ok_or("this computer has no machine token: run vp try first")?;
    let machine = request(&local, "GET", "/v1/env", Some(&token))
        .map_err(|r| r.err())?
        .lines()
        .next()
        .and_then(|l| l.strip_prefix("machine\t"))
        .map(str::to_string)
        .ok_or("this computer's broker doesn't know its token: run vp try again first")?;
    let dir = std::env::temp_dir().join(format!("vp-move-{}", vp_machine::random_hex(8)?));
    fs::create_dir(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let ssh = Ssh {
        host: host.to_string(),
        ctl: dir.join("ssh"),
    };

    let probe = ssh.out("uname -s; cat /usr/local/bin/vp 2>/dev/null || true", None)?;
    if probe.lines().next() != Some("Linux") {
        return Err(format!(
            "{host} is not Linux: vp try move moves to a Linux broker for now; on a Mac, restore by hand (install/README.md, Restore)"
        ));
    }
    let remote = probe
        .split(|c: char| c.is_whitespace() || c == '"')
        .filter_map(|w| w.strip_prefix("VP_BROKER="))
        .find(|u| u.starts_with("http") && !u.contains("127.0.0.1") && !u.contains("localhost") && !u.contains('@'))
        .map(str::to_string)
        .ok_or(format!("{host} has no broker installed, or only a same-machine one: install one there with the install line first"))?;
    if remote.starts_with("https://") {
        return Err(format!(
            "{host}'s broker is at {remote}, without a tailnet: vp try move doesn't re-issue its TLS certificate yet; restore by hand (install/README.md, Restore), then re-run its install line"
        ));
    }
    let local_addr = vp_machine::run::connect(host_port(&remote))
        .and_then(|c| c.local_addr())
        .map_err(|e| format!("this computer can't reach the broker at {remote}: {e}"))?
        .ip()
        .to_string();
    let addr = seen_from(&remote).unwrap_or(local_addr);
    if !yes {
        eprint!(
            "Move this computer's keys, grants and machines to the broker at {remote} ({host}), bind machine {machine} there to {addr}, and remove the broker from here? [y/N] "
        );
        let mut answer = String::new();
        let tty =
            fs::File::open("/dev/tty").map_err(|_| "no terminal to confirm on: pass --yes")?;
        std::io::BufRead::read_line(&mut std::io::BufReader::new(tty), &mut answer)
            .map_err(|e| e.to_string())?;
        if !matches!(answer.trim(), "y" | "Y" | "yes") {
            return Err("nothing moved".into());
        }
    }
    let key = match key {
        Some(k) => fs::read(k).map_err(|e| format!("{k}: {e}"))?,
        None => {
            let out = Command::new("sudo")
                .args(["cat", "/etc/vp/backup.key"])
                .stderr(Stdio::inherit())
                .output()
                .map_err(|e| e.to_string())?;
            if !out.status.success() || out.stdout.is_empty() {
                return Err("the backup key isn't in /etc/vp/backup.key: pass the copy you saved with --key FILE".into());
            }
            out.stdout
        }
    };

    eprintln!(
        "vp try move: stopping this computer's broker and backing it up; agents here have no proxy until the move ends, and it starts again if the move stops"
    );
    let (hold, backup) = Hold::start()?;
    let rdir = ssh
        .out("umask 077 && d=$(mktemp -d) && (nohup sh -c 'sleep 900; rm -rf \"$1\"' sh \"$d\" >/dev/null 2>&1 </dev/null &) && echo \"$d\"", None)?
        .trim()
        .to_string();
    if rdir.is_empty() || rdir.contains('\'') {
        return Err(format!("{host}: mktemp gave no directory"));
    }
    let upload = ssh
        .out(&format!("umask 077 && cat >{}/key", shq(&rdir)), Some(&key))
        .and_then(|_| {
            ssh.out(
                &format!("umask 077 && cat >{}/backup", shq(&rdir)),
                Some(&backup),
            )
        });
    if let Err(e) = upload {
        let _ = ssh.out(&format!("rm -rf {}", shq(&rdir)), None);
        return Err(e);
    }
    eprintln!("vp try move: restoring it on {host} ({remote}); sudo there may ask for a password");
    let status = ssh
        .cmd(
            true,
            &format!(
                "sudo sh -c {} sh {} {} {} {}",
                shq(RESTORE),
                shq(&rdir),
                if force { "1" } else { "''" },
                shq(&machine),
                shq(&addr)
            ),
        )
        .status()
        .map_err(|e| format!("ssh: {e}"))?;
    if !status.success() {
        let _ = ssh.out(&format!("rm -rf {}", shq(&rdir)), None);
        return Err(format!(
            "the restore on {host} failed; nothing changed here"
        ));
    }

    let mut seen: Option<String> = None;
    for _ in 0..30 {
        if let Ok(body) = request(&remote, "GET", "/v1/env", Some(&token)) {
            seen = body
                .lines()
                .next()
                .and_then(|l| l.strip_prefix("machine\t"))
                .map(str::to_string);
            if seen.is_some() {
                break;
            }
        }
        std::thread::sleep(std::time::Duration::from_secs(1));
    }
    seen.ok_or(format!(
        "the broker at {remote} holds the restored state now, with machine {machine} bound to {addr}, but it doesn't answer this computer's token from here. This computer still has its own broker; nothing changed here. On {host}, run `vp machine add {machine} <this computer's address as that broker sees it>` (or `vp machine add {machine} any`), then run vp try move {host} --force again"
    ))?;
    let script = request(&remote, "GET", "/v1/install", Some(&token)).map_err(|r| r.err())?;

    eprintln!(
        "vp try move: {remote} has the state; removing the broker and its keys from this computer"
    );
    if !hold.remove() {
        return Err("removing this computer's broker failed: the state is safe on the new broker; remove /var/lib/vp, /var/lib/vp.moving and /etc/vp by hand".into());
    }
    eprintln!("vp try move: installing {remote}'s machine client here");
    let mut sh = Command::new("sh")
        .env_remove("VP_BROKER")
        .env_remove("VP_PROXY")
        .env_remove("VP_CA")
        .env_remove("VP_STATE")
        .stdin(Stdio::piped())
        .spawn()
        .map_err(|e| format!("sh: {e}"))?;
    sh.stdin
        .take()
        .ok_or("no stdin")?
        .write_all(script.as_bytes())
        .map_err(|e| e.to_string())?;
    if !sh.wait().is_ok_and(|s| s.success()) {
        return Err(format!(
            "the machine install from {remote} failed; retry it with: curl -sS -H \"Authorization: Bearer $(cat ~/.config/vp/token)\" {remote}/v1/install | sh"
        ));
    }
    println!(
        "Machine {machine} is bound to {addr} on {remote}. That broker has a new proxy CA, owner token and management token; backups there still encrypt to your backup key, kept on it as /etc/vp/backup.key.from-try: save it, then delete it there."
    );
    println!("vp-try-move: ok machine={machine} broker={remote} address={addr}");
    Ok(())
}
