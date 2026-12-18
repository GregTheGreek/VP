use crate::*;
use std::path::PathBuf;
use std::process::ExitCode;
use std::thread;
use std::time::Duration;

pub(crate) const USAGE: &str = "usage:
  vp secret add <name> <SCHEME:REF>
                              add a key by its password-manager reference: op://vault/item/field,
                              aws:NAME#KEY, gcp:, azure: or github-app: (see vp store list)
  vp secret list | vp secret rm <name>
                              rm also revokes its grants
  vp check [--json]           check the broker's setup, with a fix for each problem; exits 1 on failure
  vp restart [proxy|serve|all]
                              restart services (default all) to reread /etc/vp/broker.env; asks for sudo
  vp store list [SCHEME]      every field the stores can read, by reference
  vp store import <SCHEME> [off]
                              add every key in the store as a secret, then new ones each minute
  vp store places <SCHEME>    the vaults, projects, mounts or region the store can reach
  vp store use <SCHEME>       where vp connect saves new OAuth tokens (default op)
  vp store switch <SCHEME> [--vault VAULT] [--map NAME=REF]... [--dry-run]
                              move all secrets and OAuth connections to that store; grants and
                              placeholders stay (1Password: into VAULT, default $VP_OP_VAULT)
  vp machine add <name> <ip[,ip...] | any> [--grant SECRET[=PROVIDER] | --grant @GROUP]...
                              register a machine by tailnet IPs or CIDRs, or any (on a --no-tailnet
                              broker, its token alone identifies it); prints a one-time code (1h)
  vp machine key --count N [--ttl 1h] [--name-prefix swarm-] [--grant SECRET[=PROVIDER]]... [--grant-ttl D]
                              a reusable enrollment key for N self-starting machines (a swarm, CI);
                              --grant-ttl ends each one's grants D after it enrolls
  vp machine key list | vp machine key rm <id>
  vp machine list | vp machine rm <name>
  vp machine token <name> [--write FILE]
                              a new code for the machine; its old token stops working at once
  vp machine import [--tag TAG] [--name NODE]... [--prune] [--yes] [--dry-run] [FILE | -]
                              add machines from `tailscale status --json`: peers tagged TAG (default
                              $VP_IMPORT_TAG, else tag:agent) and NODEs; --prune removes the rest
  vp connect github <name> [--client-id ID] [--store SCHEME] [--vault VAULT]
                              sign in once (device flow); vp serve keeps the tokens fresh
  vp connect github --create-app --public-url URL [--listen ADDR] [--org ORG] [--name NAME]
                              one-click GitHub App setup
  vp connect oauth2 <name> [--client-id ID] [--preset linear|slack|google] [--issuer URL]
           [--auth-url URL --token-url URL] [--device [--device-url URL]] [--resource URL]
           [--scope S]... [--client-secret-stdin] [--client-auth basic|post]
           [--callback loopback|broker] [--redirect-uri URL] [--store SCHEME] [--vault VAULT]
                              sign in once with your own OAuth app (PKCE); the client secret, if
                              any, is read from stdin and never granted
  vp connect oauth2 --manifest slack
                              print a Slack app manifest for your own app
  vp connect oauth2 --receive URL [--listen ADDR] [--timeout SECONDS] [--tailnet]
                              on your computer: forward the OAuth callback to the broker's owner page
  vp connect list
  vp grant <secret>... --machine NAME [--host HOST] [--var ENV_VAR] [--method M]...
           [--path GLOB]... [--header NAME] [--ttl 30s|15m|4h|2d] [--placeholder VALUE]
           [--rate N/min] [--max-requests N]
           give the machine a placeholder that the proxy swaps for the real value on requests to
           HOST (default: the item's website) over HTTPS, or plain HTTP for http://HOST; --var
           defaults to the secret's name in capitals and replaces an earlier grant of it
  vp grant <secret> --machine NAME --provider NAME [--read-only] [any flag above]
           a built-in preset sets host, header, variable and method/path rules; --read-only
           allows only GET and HEAD
  vp grant <secret> --machine NAME --mode passthrough [--var ENV_VAR] [--ttl ...] [--unsafe-passthrough-name]
           the real value, only to `vp run`; the variable must end in _KEY, _TOKEN, _SECRET or
           _PASSWORD, or be a package index URL, unless --unsafe-passthrough-name
  vp grant @GROUP --machine NAME [--ttl D] [--read-only]
                              one grant per secret in the group; all or nothing
  vp revoke <grant-id | placeholder> | vp revoke [@GROUP] --machine NAME
                              --machine alone revokes all its grants and its token
  vp providers                the presets, with their hosts and rules
  vp preset from-openapi <FILE | https://URL> [--name NAME] [--var VAR] [--host HOST] [--allow GROUP]... [--save]
                              a preset from an OpenAPI document: reads allowed, the rest by --allow
  vp preset rm <name>         remove a saved preset
  vp group add GROUP SECRET... | vp group add GROUP --from SCHEME[:PLACE]
                              put secrets in a group; machines holding it ask before getting new ones
  vp group rm GROUP SECRET... | vp group delete GROUP
                              grants made through the group are revoked
  vp group follow GROUP [off] | vp group list
                              follow: grant secrets added later at once
  vp group leader GROUP --machine NAME --max N | vp group leader GROUP off
                              let that machine (a CI runner) enroll up to N machines holding the group
  vp allow <host>... | vp allow list | vp allow rm <host>
                              hosts reachable with no credential; public package registries are built in
  vp list [--json] [--mine]   every machine's grants; elsewhere or with --mine, this machine's
  vp ask notify [URL | --slack URL | off]
                              post each ask from a refused machine to URL (such as ntfy) or Slack
  vp audit [--json] [--grant ID|PLACEHOLDER] [--machine NAME]
                              grant changes and proxied requests, from VP_AUDIT_LOG
  vp audit export             write a JSONL snapshot to VP_AUDIT_EXPORT_DIR (and VP_AUDIT_EXPORT_TO)
  vp log <FILE>               copy stdin to stdout and FILE, rotating at $VP_LOG_MAX (64M)
  vp env <machine>            print the machine's placeholders as KEY=value lines
  vp prune [--older-than 7d]  delete old revoked and expired grants (default $VP_RETAIN)
  vp apply [--no-reload]      render iron-proxy YAML from active grants and reload
  vp serve [--interval SECS] [--listen ADDR] [--ui ADDR]
                              reload as grants expire; --listen serves machines, --ui the owner page
  vp enroll <code>            on a machine: trade its one-time code for its token
  vp run [--schema FILE] -- <cmd>
                              run cmd with its placeholders, proxy and CA
  vp up [--port N] [--env FILE] [-- <cmd>]
                              on a machine: a token-adding relay and an env file kept current
  vp setup nanocode [DIR]     write vp's instructions into DIR/AGENTS.md
  vp try [NAME=]SCHEME:REF [--host HOST] [--machine NAME]
                              on a --network local broker: add a key, enroll this computer and grant
                              it; `vp try move USER@HOST --key FILE` moves it to a real broker
  vp backup init              create the backup key pair; prints the private key once
  vp backup <FILE | ->        the whole state, encrypted to $VP_STATE/backup.pub
  vp backup run               the scheduled backup into $VP_BACKUP_DIR, then offsite (install/README.md)
  vp restore <FILE | -> --key <FILE | SCHEME:REF> [--force]
                              replace the state with a backup (stop the broker first)
  vp version                  this broker's vp version, whether automatic updates are on and whether a newer one is out
  vp update                   install the newest signed release now, roll back by itself if the broker fails its check
  vp update status            whether automatic updates are on and whether a newer release is out
  vp update on | off          turn automatic updates on or off (off by default)
  vp update back | check      go back to the install before the last update; check for a newer one
  vp update reminders on|off  the daily anonymous version check behind the reminders (on by default)";

const COMMANDS: &str = "usage: vp <command>; vp <command> --help shows its forms

Secrets:
  vp secret     add, list and remove secrets, by password-manager reference
  vp store      the password managers vp reads: list, import, switch
  vp connect    sign in once to an OAuth service; vp serve keeps the tokens fresh

Machines and grants:
  vp machine    register machines: one-time codes, enrollment keys, tailnet import
  vp grant      give a machine a placeholder that the proxy swaps for a secret
  vp revoke     take grants back
  vp group      secrets granted together
  vp providers  the built-in presets for known APIs
  vp preset     add presets from OpenAPI documents
  vp allow      hosts reachable with no credential
  vp list       every machine's grants
  vp ask        get notified when a machine asks for a secret

The broker:
  vp check      check the broker's setup
  vp audit      grant changes and proxied requests
  vp serve      the broker's service: reload as grants expire, answer machines
  vp apply      render the proxy's config and reload it
  vp prune      delete old revoked and expired grants
  vp env        print a machine's placeholders
  vp log        copy a service's log to a rotating file
  vp restart    restart the broker's services
  vp backup     encrypted backups of the broker's state
  vp restore    restore a backup
  vp version    this broker's version and update status
  vp update     install the newest release; automatic updates

On a machine:
  vp enroll     trade a one-time code for the machine's token
  vp run        run a command with its placeholders
  vp up         a relay and env file for agent harnesses
  vp setup      write vp's instructions for an agent harness
  vp try        try vp on one computer";

pub(crate) fn print_enroll(name: &str, code: &str) {
    let broker = vp_machine::run::broker_url();
    println!(
        "machine {name}: one-time enrollment code {code}, valid for 1h from its own addresses. On {name}, run:"
    );
    println!("  {}", endpoint::install_line(&broker, code));
    println!("  (or, with vp already installed: VP_BROKER={broker} vp enroll {code})");
    let pair = endpoint::pair_line(&broker);
    if !pair.is_empty() {
        println!(
            "  To keep the code out of an agent's chat, run this line on {name} yourself instead (an agent can show it to you); it asks for the code with hidden input:"
        );
        println!("    {pair}");
    }
}

pub(crate) fn run(args: &[String]) -> Res<()> {
    let ctx = Ctx::from_env();
    let a: Vec<&str> = args.iter().map(String::as_str).collect();
    if let Some(command) = help_request(&a) {
        let section = command.and_then(|c| vp_machine::cli::help_section(USAGE, c, 30));
        println!(
            "{}",
            section.unwrap_or_else(|| vp_machine::cli::help(COMMANDS, 16))
        );
        return Ok(());
    }
    let _lock = match a.as_slice() {
        ["secret", "add" | "paste" | "rm", ..]
        | ["machine", "add" | "rm" | "import" | "token" | "key", ..]
        | ["grant", ..]
        | ["group", ..]
        | ["revoke", ..]
        | ["prune", ..] => Some(ctx.lock()?),
        ["connect", "refresh" | "rm", ..] | ["allow", ..] | ["store", "use" | "switch", ..] => {
            Some(ctx.lock()?)
        }
        ["apply", ..] if std::env::var_os("VP_NO_RELOAD").is_none() => Some(ctx.lock()?),
        _ => None,
    };
    match a.as_slice() {
        ["supervise", "proxy", "--", program, rest @ ..] => supervise::supervise("proxy", program, rest, store::saved_env, setup::settings_changed),
        ["supervise", component, "--", program, rest @ ..] => supervise::supervise(component, program, rest, Vec::new, || None),
        ["version" | "--version"] => {
            println!("vp {} (broker)", env!("CARGO_PKG_VERSION"));
            println!("{}", update::Status::read(&ctx).summary());
            Ok(())
        }
        ["update", "status"] => {
            println!("{}", update::Status::read(&ctx).summary());
            Ok(())
        }
        ["restart", ..] => Err("vp restart runs as root: use the broker's /usr/local/bin/vp, which asks for sudo".into()),
        ["update", ..] => Err("vp update [on|off|back|check|reminders] runs as root: use the broker's /usr/local/bin/vp, which asks for sudo".into()),
        ["secret", "add", name, source] => {
            let name = add_secret(&ctx, name, source)?;
            secret::saved(&ctx, &name)?;
            println!("secret {name} saved");
            Ok(())
        }
        ["check", rest @ ..] => check::check(&ctx, rest),
        ["op", "list"] => catalog::store_list(&ctx, Some("op")),
        ["ask", rest @ ..] => ask::cli(&ctx, rest),
        ["store", "use", scheme] => {
            let st = store::by_scheme(scheme).ok_or(format!("unknown store {scheme}"))?;
            let label = st.configured().ok_or(format!("{} is not connected on this broker", st.name()))?;
            store::set_active(&ctx, st)?;
            println!("{} ({label}) is the active store: vp connect keeps new OAuth tokens there. Existing secrets stay where they are.", st.name());
            Ok(())
        }
        ["store", "switch", rest @ ..] => store::switch(&ctx, rest),
        ["store", "import", rest @ ..] => store::import_cli(&ctx, rest),
        ["store", "places", scheme] => store::places_cli(scheme),
        ["store", "list", scheme @ ..] if scheme.len() <= 1 => catalog::store_list(&ctx, scheme.first().copied()),
        ["secret", "list"] => {
            for s in ctx.secrets()? {
                println!("{}\t{}", s.name, s.source);
            }
            Ok(())
        }
        ["secret", "rm", name] => {
            oauth::refuse_connection(&ctx, name)?;
            let mut secrets = ctx.secrets()?;
            let gone = secrets.iter().find(|s| s.name == *name).map(|s| s.source.clone()).ok_or(format!("unknown secret {name}"))?;
            secrets.retain(|s| s.name != *name);
            let n = revoke_matching(&ctx, |g| g.secret == *name)?;
            ctx.save_secrets(&secrets)?;
            groups::forget_secret(&ctx, name)?;
            let applied = ctx.apply(true);
            secret::forget(&ctx, name, signing::credential_source(&gone))?;
            applied?;
            println!("secret {name} removed; revoked {n} active grant(s)");
            Ok(())
        }
        ["machine", "key", rest @ ..] => machine_key::command(&ctx, rest),
        ["machine", "add", name, ips, rest @ ..] => {
            let grants = machine_key::grant_flags(&ctx, rest)?;
            let name = clean("name", name)?;
            let ips = machine_ips(ips)?;
            let mut machines = ctx.machines()?;
            if let Some(m) = machines.iter_mut().find(|m| m.name == name) {
                m.ips = ips;
                let code = if m.any_address() && m.token == MachineToken::Address { Some(m.issue_enroll_code()?) } else { None };
                ctx.save_machines(&machines)?;
                for line in machine_key::grant_all(&ctx, &name, &grants, 0)? {
                    eprintln!("{line}");
                }
                ctx.apply(true)?;
                if let Some(code) = code {
                    println!("machine {name} saved; from any address it needs a token");
                    print_enroll(&name, &code);
                    return Ok(());
                }
                println!("machine {name} saved ({})", machines.iter().find(|m| m.name == name).map(Machine::token_state).unwrap_or_default());
                return Ok(());
            }
            let mut m = Machine { name: name.clone(), ips, token: MachineToken::Address };
            let code = m.issue_enroll_code()?;
            machines.push(m);
            ctx.save_machines(&machines)?;
            let granted = machine_key::grant_all(&ctx, &name, &grants, 0)?;
            ctx.apply(true)?;
            println!("machine {name} saved");
            print_enroll(&name, &code);
            for line in granted {
                println!("{line}");
            }
            Ok(())
        }
        ["machine", "import", rest @ ..] => tailscale::import(&ctx, rest),
        ["connect", "oauth2", "--receive", url, rest @ ..] => oauth::receive::receive(url, rest),
        ["connect", rest @ ..] => oauth::connect(&ctx, rest),
        ["machine", "list"] => {
            for m in ctx.machines()? {
                println!("{}\t{}\t{}", m.name, m.ips.join(","), m.token_state());
            }
            Ok(())
        }
        ["machine", "token", name, rest @ ..] => {
            let write = match rest {
                [] => None,
                ["--write", file] => Some(*file),
                _ => return Err("usage: vp machine token <name> [--write FILE]".into()),
            };
            let mut machines = ctx.machines()?;
            let m = machines.iter_mut().find(|m| m.name == *name).ok_or(format!("unknown machine {name}"))?;
            let secret = if write.is_some() { m.issue_token()? } else { m.issue_enroll_code()? };
            ctx.save_machines(&machines)?;
            if let Some(file) = write {
                write_private(&PathBuf::from(file), &format!("{secret}\n"))?;
            }
            ctx.apply(true)?;
            match write {
                Some(file) => println!("machine {name}: new token written to {file}; the old one no longer works"),
                None => print_enroll(name, &secret),
            }
            Ok(())
        }
        ["machine", "rm", name] => {
            let mut machines = ctx.machines()?;
            let before = machines.len();
            machines.retain(|m| m.name != *name);
            if machines.len() == before {
                return Err(format!("unknown machine {name}"));
            }
            forget_removed_machine(&ctx, name)?;
            ctx.save_machines(&machines)?;
            ctx.apply(true)?;
            println!("machine {name} removed; its token and its grants' placeholders are now rejected everywhere");
            Ok(())
        }
        ["group", rest @ ..] => groups::cli(&ctx, rest),
        ["grant", first, rest @ ..] if first.starts_with('@') => {
            let made = groups::grant_cli(&ctx, first, rest)?;
            for (g, replaces) in &made {
                if let Some(old) = replaces {
                    eprintln!("revoked grant {old}: this grant replaces it for {} on machine {}, so its placeholder stops working now", g.var, g.machine);
                }
                eprintln!("grant {} created: secret {} as {} for {}", g.id, g.secret, g.var, g.host);
            }
            ctx.apply(true)?;
            for (g, _) in &made {
                println!("{}={}", g.var, g.placeholder);
            }
            Ok(())
        }
        ["revoke", group, "--machine", machine] if group.starts_with('@') => {
            let n = groups::revoke(&ctx, group, machine)?;
            ctx.apply(true)?;
            println!("{machine} no longer holds group {}; revoked {n} grant(s) made through it (grants made directly stay)", &group[1..]);
            Ok(())
        }
        ["grant", first, rest @ ..] if !first.starts_with("--") => {
            let named = 1 + rest.iter().take_while(|a| !a.starts_with("--")).count();
            let secrets = &a[1..1 + named];
            let made = grant_secrets(&ctx, secrets, &rest[named - 1..])?;
            for (g, replaces) in &made {
                if let Some(old) = replaces {
                    eprintln!("revoked grant {old}: this grant replaces it for {} on machine {}, so its placeholder stops working now", g.var, g.machine);
                }
                if g.sigv4 {
                    eprintln!("Sign with {}={} and any AWS_SECRET_ACCESS_KEY; the proxy re-signs with the real key pair.", g.var, g.placeholder);
                }
                eprintln!("grant {} created: secret {} as {} for {}", g.id, g.secret, g.var, if g.passthrough { "vp run" } else { &g.host });
            }
            ctx.apply(true)?;
            for (g, _) in &made {
                if g.passthrough {
                    println!("{}: passthrough; `vp run` on machine {} gets the real value", g.var, g.machine);
                } else {
                    println!("{}={}", g.var, g.placeholder);
                }
            }
            Ok(())
        }
        ["preset", rest @ ..] => openapi::preset(&ctx, rest),
        ["providers"] => {
            presets::list(&ctx.state);
            Ok(())
        }
        ["revoke", "--machine", machine] => {
            let (n, cut) = revoke_machine(&ctx, machine)?;
            print_revoked(n);
            if cut {
                println!("machine {machine}: token revoked; it reaches nothing on the broker until `vp machine token {machine}` re-enrolls it");
            }
            Ok(())
        }
        ["revoke", key] => revoke(&ctx, |g| g.id == *key || (!key.is_empty() && g.placeholder == *key)).map(print_revoked),
        ["allow", "list"] => {
            for h in REGISTRIES {
                println!("{h}\tbuilt-in registry");
            }
            for h in ctx.allowed()? {
                println!("{h}\tvp allow");
            }
            Ok(())
        }
        ["allow", "rm", host] => {
            let mut allowed = ctx.allowed()?;
            let before = allowed.len();
            allowed.retain(|h| h != host);
            if allowed.len() == before {
                return Err(format!("{host} was not added with `vp allow`"));
            }
            ctx.save_allowed(&allowed)?;
            ctx.apply(true)?;
            println!("{host} removed; it stays reachable only if a grant names it");
            Ok(())
        }
        ["allow", hosts @ ..] if !hosts.is_empty() => {
            let mut allowed = ctx.allowed()?;
            for h in hosts {
                let h = clean("host", &h.to_ascii_lowercase())?;
                if h.contains(':') {
                    return Err(format!("vp allow {h}: name the host without a port; it is reachable on any port"));
                }
                if !REGISTRIES.contains(&h.as_str()) && !allowed.contains(&h) {
                    allowed.push(h);
                }
            }
            ctx.save_allowed(&allowed)?;
            ctx.apply(true)?;
            println!("allowed {}; no credential is swapped there", hosts.join(", "));
            Ok(())
        }
        ["audit", "export"] => audit::export(&ctx).map(|name| println!("saved {name}")),
        ["audit", flags @ ..] => audit::show(&ctx, flags),
        ["log", file] => audit::log(file),
        ["list", flags @ ..] => list::list(&ctx, flags),
        ["env", machine] => {
            let now = now();
            for g in ctx.grants()?.iter().filter(|g| g.machine == *machine && g.active(now) && !g.passthrough) {
                match vp_machine::var_problem(&g.var) {
                    Some(problem) => eprintln!("vp env: grant {} skipped: {problem}; grant it again with --var", g.id),
                    None => println!("{}={}", g.var, g.placeholder),
                }
            }
            Ok(())
        }
        ["prune", flags @ ..] => {
            let retain = match flags {
                [] => ctx.retain()?,
                ["--older-than", d] => parse_ttl(d)?,
                _ => return Err(USAGE.into()),
            };
            let n = ctx.save_pruned(ctx.grants()?, retain, &[])?;
            if n > 0 {
                ctx.apply(true)?;
            }
            println!("pruned {n} grant(s)");
            Ok(())
        }
        ["apply", flags @ ..] => {
            let reload = match flags {
                [] => true,
                ["--no-reload"] => false,
                _ => return Err(USAGE.into()),
            };
            let n = ctx.apply(reload)?;
            let reloaded = reload && std::env::var_os("VP_NO_RELOAD").is_none();
            println!("{n} active grant(s) written to {}{}", ctx.out.display(), if reloaded { ", proxy reloaded" } else { "" });
            Ok(())
        }
        ["_peer-helper"] => peer::helper(),
        ["serve", flags @ ..] => {
            if let Ok(spec) = std::env::var("VP_RUN_AS") {
                peer::run_as(&spec)?;
            }
            let mut interval = 1;
            let listen = flags.windows(2).find(|w| w[0] == "--listen").map(|w| w[1].to_string());
            let mut it = flags.iter();
            while let Some(flag) = it.next() {
                match (*flag, it.next()) {
                    ("--interval", Some(n)) => interval = n.parse().map_err(|_| "bad --interval")?,
                    ("--catalog", Some(_)) => eprintln!("vp serve: --catalog is ignored: --listen serves GET /v1/catalog now. Re-run the broker's installer to drop it."),
                    ("--listen", Some(addr)) => endpoint::serve_env(addr)?,
                    ("--ui", Some(addr)) => ui::start(addr, listen.clone())?,
                    _ => return Err(USAGE.into()),
                }
            }
            health::start()?;
            audit::start_export()?;
            serve(&ctx, interval)
        }
        ["run", rest @ ..] => vp_machine::run::run(rest),
        ["enroll", rest @ ..] => vp_machine::run::enroll(rest),
        ["try", rest @ ..] => trial::run(rest),
        ["up", rest @ ..] => vp_machine::up::up(rest),
        ["setup", rest @ ..] => vp_machine::up::setup(rest),
        ["backup", rest @ ..] => backup::backup(&ctx, rest),
        ["restore", rest @ ..] => backup::restore(&ctx, rest),
        _ => Err(USAGE.into()),
    }
}

fn help_request<'a>(args: &[&'a str]) -> Option<Option<&'a str>> {
    match args {
        ["help" | "--help" | "-h", rest @ ..] => Some(rest.first().copied()),
        [command, rest @ ..]
            if rest
                .iter()
                .take_while(|x| **x != "--")
                .any(|x| matches!(*x, "--help" | "-h")) =>
        {
            Some(Some(*command))
        }
        _ => None,
    }
}

pub(crate) fn print_revoked(n: usize) {
    println!("revoked {n} grant(s)");
}

pub(crate) fn serve(ctx: &Ctx, interval: u64) -> Res<()> {
    let mut applied = ctx.rendered_ids()?;
    let mut oauth_failed = std::collections::HashMap::new();
    let mut tokens_changed = oauth::any(ctx);
    eprintln!("vp serve: watching {} grant(s)", applied.len());
    thread::spawn(|| {
        let ctx = Ctx::from_env();
        loop {
            store::import_all(&ctx);
            thread::sleep(Duration::from_secs(60));
        }
    });
    if let Some(r) = update::Status::read(ctx).reminder() {
        eprintln!("vp serve: {r}");
    }
    loop {
        thread::sleep(Duration::from_secs(interval));
        if let Err(e) = endpoint::leave_due(ctx) {
            eprintln!("vp serve: {e}");
        }
        match oauth::refresh_due(ctx, &mut oauth_failed) {
            Ok(changed) => tokens_changed |= changed,
            Err(e) => eprintln!("vp serve: {e}"),
        }
        let current = match ctx.rendered_ids() {
            Ok(c) => c,
            Err(e) => {
                eprintln!("vp serve: {e}");
                continue;
            }
        };
        if current == applied && !tokens_changed && !ctx.reload_pending() {
            continue;
        }
        match ctx.lock().and_then(|_lock| ctx.apply(true)) {
            Ok(n) => {
                for (id, active) in applied.difference(&current) {
                    if *active && !id.contains(' ') {
                        eprintln!("vp serve: grant {id} no longer active");
                    }
                }
                eprintln!("vp serve: reloaded with {n} active grant(s)");
                applied = current;
                tokens_changed = false;
            }
            Err(e) => eprintln!("vp serve: {e}; retrying"),
        }
    }
}

pub fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) if json_mode() => {
            eprintln!(
                "{}",
                if e.starts_with('{') {
                    e
                } else {
                    Refusal::new(1, "vp_error", e).json()
                }
            );
            ExitCode::FAILURE
        }
        Err(e) => {
            eprintln!("vp: {e}");
            ExitCode::FAILURE
        }
    }
}
