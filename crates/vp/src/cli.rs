use crate::*;
use std::path::PathBuf;
use std::process::ExitCode;
use std::thread;
use std::time::Duration;

pub(crate) const USAGE: &str = "usage:
  vp secret add <name> <SCHEME:REF>   a key in your password manager, by reference, such as
                              op://vault/item/field (1Password) or aws:NAME#KEY; `vp store list` shows them
                              gcp:REF, azure:REF and github-app:REF mint broker-only short-lived tokens
  vp secret list
  vp check [--json]           whether this broker is set up: the proxy, the machine endpoint, each
                              connected store, each secret's source, machines, grants and backups,
                              each problem with the next step; exits 1 if one failed
  vp restart [proxy|serve|all]   restart the broker's services (default all), so they read
                              /etc/vp/broker.env again, then run vp check; asks for sudo
  vp secret rm <name>         remove it and revoke its active grants (they fail loudly)
  vp store list [SCHEME]      every field the connected stores can read, by reference
                              (`vp op list`: 1Password's); the active store is marked
  vp store import <SCHEME> [off]
                              add every key that store holds as a secret, named from its item and field,
                              and keep adding new ones every minute (the setup page turns this on)
  vp store places <SCHEME>    the vaults, projects, mounts or region the store's credentials reach,
                              which the setup page fills in by itself
  vp store use <SCHEME>       where vp connect keeps new OAuth tokens (default op, 1Password)
  vp store switch <SCHEME> [--vault VAULT] [--map NAME=REF]... [--dry-run]
                              move every secret and OAuth connection to that store while vp
                              serve runs; grants, placeholders and machines stay as they are. A key
                              still kept on this broker moves to the item named like its secret;
                              1Password: into VAULT (saved as VP_OP_VAULT), default VP_OP_VAULT
  vp machine add <name> <ip[,ip...] | any>   the machine's tailnet IPs (or CIDRs), or any address
                              (with --no-tailnet: its token alone identifies it); prints a one-time
                              enrollment code (1h) that the machine trades for its own token
                              --grant SECRET[=PROVIDER] (repeatable) also grants it, with the provider
                              preset whose name is a word of the secret's (openai-api-key: openai)
                              unless PROVIDER says otherwise;
                              --grant @GROUP grants the group
  vp machine key --count N [--ttl 1h] [--name-prefix swarm-] [--grant SECRET[=PROVIDER]]... [--grant-ttl D]
                              a reusable enrollment key for machines that start themselves (a swarm,
                              CI jobs): each use enrolls one new machine, PREFIX1, PREFIX2..., with its
                              own token and those grants, until N have or the key expires
                              (--grant-ttl: each machine's grants end D after it enrolls)
  vp machine key list | vp machine key rm <id>
  vp machine list | vp machine rm <name>
  vp machine token <name> [--write FILE]
                              re-enroll: a new code (the old token stops working at once); with
                              --write, a token straight into FILE (the broker's own machine)
  vp machine import [--tag TAG] [--name NODE]... [--prune] [--yes] [--dry-run] [FILE | -]
                              add or update machines from `tailscale status --json`: peers tagged
                              TAG (default $VP_IMPORT_TAG, else tag:agent) and NODEs; never the
                              broker itself. --tag '' imports only NODEs. Registered machines that
                              no longer match are listed and kept; --prune removes them
                              New machines are listed and added only after a prompt, or with
                              --yes; without a terminal or --yes it adds none and fails
  vp connect github <name> [--client-id ID] [--store SCHEME] [--vault VAULT]
                              sign in once (device flow); the tokens go to an item in the active
                              store (or SCHEME; 1Password: in VAULT, default $VP_OP_VAULT) and
                              vp serve keeps them fresh there
  vp connect github --create-app --public-url URL [--listen ADDR] [--org ORG] [--name NAME]
                              one-click GitHub App setup (app-manifest flow)
  vp connect oauth2 <name> [--client-id ID] [--preset linear|slack|google] [--issuer URL]
           [--auth-url URL --token-url URL] [--device [--device-url URL]] [--resource URL]
           [--scope S]... [--client-secret-stdin] [--client-auth basic|post]
           [--callback loopback|broker] [--redirect-uri URL] [--store SCHEME] [--vault VAULT]
                              sign in once with your own OAuth app (authorization code + PKCE);
                              the browser comes back to --redirect-uri (default
                              http://127.0.0.1:8790/callback; paste its address if it doesn't
                              load) or to VP_UI_URL/oauth/<name>/callback (--callback broker).
                              The client secret, if the app has one, is read from stdin and
                              kept in the connection's store item, never granted.
                              --issuer reads the server's endpoints from its metadata, and
                              without --client-id registers vp there (RFC 7591) when it offers
                              that. --device signs in with a code on any device instead of a
                              redirect. --resource limits the token to that API (RFC 8707)
  vp connect oauth2 --manifest slack
                              print the Slack app manifest for your own app (PKCE, rotation,
                              user scopes, localhost redirect)
  vp connect oauth2 --receive URL [--listen ADDR] [--timeout SECONDS] [--tailnet]
                              run on the owner's machine: forward the loopback callback to
                              the owner page URL, with VP_UI_TOKEN or a token read from stdin;
                              --tailnet uses the local Tailscale login instead. Listens only
                              on loopback (default localhost:8790), exits after one handoff
                              or 300 seconds; the broker keeps the verifier and tokens
  vp connect list
  vp grant <secret>... --machine NAME [--host HOST] [--var ENV_VAR] [--method M]...
           [--path GLOB]... [--header NAME] [--ttl 30s|15m|4h|2d] [--placeholder VALUE]
           [--rate N/min] [--max-requests N]
           the real value is swapped in only over HTTPS on HOST's port 443; HOST:PORT
           (api.example.com:8443) names another port; http://HOST[:PORT] opts into plain
           HTTP, which sends the real value unencrypted (default port 80). --var is a
           shell variable name (letters, digits, _); without it, the preset's or the
           secret's name in capitals. A grant for a variable the machine already has
           revokes the old grant. --placeholder: ph_ and 24+ of A-Z a-z 0-9 _ -, hard
           to guess and never issued before (default: random). Without --host or
           --provider, the host is the website saved on the secret's password-manager item
           (1Password). Several secrets, such as an item's fields, make one grant each,
           saved together, each in its own variable (the secret's name in capitals)
  vp grant <secret> --machine NAME --provider NAME [--read-only] [any flag above]
           a built-in preset fills in host, header or signing, variable and narrow
           method/path rules; --read-only keeps GET and HEAD; explicit flags win
  vp providers                the presets, with their hosts, placement and rules
  vp preset from-openapi <FILE | https://URL> [--name NAME] [--var VAR] [--host HOST] [--allow GROUP]... [--save]
                              a preset from an OpenAPI document (JSON): reads allowed, writes, deletes
                              and administrative paths listed for --allow; --save adds it to vp providers
  vp preset rm <name>         remove a saved preset
  vp grant <secret> --machine NAME --mode passthrough [--var ENV_VAR] [--ttl ...] [--unsafe-passthrough-name]
           the real value, released only to `vp run` on that machine. The variable must end in
           _KEY, _TOKEN, _SECRET or _PASSWORD, or be a package index URL; any other name needs
           --unsafe-passthrough-name (CLI only), because programs may run what it holds
  vp group add GROUP SECRET... | vp group add GROUP --from SCHEME[:PLACE]
                              put secrets in a named group, such as dev or marketing (made on first
                              use); --from adds, once, the secrets this broker has from that vault,
                              project, mount or region. A machine that holds the group gets a new
                              secret only once you approve its ask, unless the group follows
  vp group rm GROUP SECRET... | vp group delete GROUP
                              take secrets out (or delete the group): the grants made through the
                              group are revoked; grants made directly stay
  vp group follow GROUP [off] | vp group list
                              follow: a secret added later is granted at once, audited and notified
  vp group leader GROUP --machine NAME --max N | vp group leader GROUP off
                              let that machine (a CI runner) enroll up to N machines at once that hold
                              the group, with vp group enroll GROUP, and remove the ones it enrolled;
                              it can't change the group
  vp grant @GROUP --machine NAME [--ttl D] [--read-only]
                              one grant per secret in the group, each to its provider preset's host
                              or its item's website; all or nothing. --grant @GROUP on vp machine add
                              and vp machine key does the same
  vp revoke @GROUP --machine NAME   the grants the machine got through the group
  vp revoke <grant-id | placeholder> | vp revoke --machine NAME   (the machine's grants and token)
  vp allow <host>...          make exact hosts reachable with no credential (a registry's CDN,
                              a git host); the public package registries are built in
  vp allow list | vp allow rm <host>
  vp list [--json] [--mine]   on the broker, the owner's view: every machine's grants; on any
                              other machine (or with --mine), this machine's view from the broker: its
                              grants with their rules and expiry, and what else it could ask for
  vp ask notify [URL | --slack URL | off]
                              post one notification per ask (a machine refused as not_granted or
                              credential_outside_rules asks the owner) to URL, such as an ntfy topic,
                              or as a Slack message to a Slack incoming webhook (--slack, or any
                              hooks.slack.com URL);
                              the owner page shows asks either way
  vp audit [--json] [--grant ID|PLACEHOLDER] [--machine NAME]
                              timeline of grant issues, revokes, expiries and proxied
                              requests (swapped or rejected), from VP_AUDIT_LOG and its
                              rotated files (VP_AUDIT_LOG.1 newest)
  vp audit export            write a full JSONL snapshot to VP_AUDIT_EXPORT_DIR and optionally
                              VP_AUDIT_EXPORT_TO (S3-compatible); vp serve schedules opt-in exports
  vp log <FILE>               copy stdin to stdout and FILE, rotating FILE at $VP_LOG_MAX (64M)
                              and keeping $VP_LOG_KEEP (10) rotated files; start.sh and the broker's
                              services pipe the proxy's and vp serve's logs through it
  vp env <machine>            print the machine's proxied placeholders as KEY=value lines
  vp prune [--older-than 7d]  delete grants revoked or expired longer ago (default $VP_RETAIN)
  vp apply [--no-reload]      render iron-proxy YAML from active grants and reload
  vp serve [--interval SECS] [--listen ADDR] [--ui ADDR]
                              re-render and reload whenever a grant expires; with --listen,
                              answer `vp run`, `vp list` and GET /v1/catalog (names only) from
                              registered machines; with --ui, serve the owner's web page
                              (loopback or tailnet address only)
  vp enroll <code>            on a machine: trade its one-time code for its token, kept in
                              $VP_TOKEN_FILE (default ~/.config/vp/token); the installer runs it
  vp run [--schema FILE] -- <cmd>
                              run cmd with its placeholders (and passthrough values) and the
                              proxy and CA set for that process only
  vp up [--port N] [--env FILE] [-- <cmd>]
                              on a machine: a loopback relay that adds its token, and an env file
                              of its placeholders, proxy and CA kept current; with a command, run
                              it with BASH_ENV set to that file (vp up -- nc hand ...)
  vp setup nanocode [DIR]     write vp's instructions into DIR/AGENTS.md, the nanocode brain's
                              workspace (default the current directory)
  vp try [NAME=]SCHEME:REF [--host HOST] [--machine NAME]
                              as the user agents run as, on a broker installed with --network local:
                              add the key by reference, enroll this computer and grant it; `vp try move USER@HOST --key FILE` moves it all to a real broker
  vp backup init              create the backup key pair (post-quantum); prints the private key once, for your
                              password manager; the broker keeps only $VP_STATE/backup.pub
  vp backup <FILE | ->        the whole state, encrypted to $VP_STATE/backup.pub; safe while `vp serve` runs
  vp backup run               the scheduled backup: into $VP_BACKUP_DIR, keep the newest $VP_BACKUP_KEEP (48),
                              then copy offsite with $VP_BACKUP_COPY (a shell command) and/or to
                              $VP_BACKUP_S3 (http(s)://HOST/BUCKET[/PREFIX]); see install/README.md
  vp restore <FILE | -> --key <FILE | SCHEME:REF> [--force]
                              replace the state with a backup (stop the broker first; --force
                              when the state isn't empty, which is kept aside)
  vp version                  this broker's vp version, whether automatic updates are on and whether a newer one is out
  vp update [on | off]        turn automatic updates on or off (off by default)
  vp update now | back | check   update now; go back to the install before the last update; check for a newer one
  vp update reminders on|off  the daily anonymous version check behind the reminders (on by default)";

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
        ["update"] | ["update", "status"] => {
            println!("{}", update::Status::read(&ctx).summary());
            Ok(())
        }
        ["restart", ..] => Err("vp restart runs as root: use the broker's /usr/local/bin/vp, which asks for sudo".into()),
        ["update", ..] => Err("vp update on|off|now|back|check|reminders run as root: use the broker's /usr/local/bin/vp, which asks for sudo".into()),
        ["help" | "--help" | "-h"] => {
            println!("{USAGE}");
            Ok(())
        }
        [_, ..] if a.iter().any(|x| matches!(*x, "--help" | "-h")) => {
            println!("{USAGE}");
            Ok(())
        }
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
