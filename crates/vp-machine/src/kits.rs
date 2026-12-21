use crate::run::{broker_url, fetch_env, machine_token, request, token_file};
use crate::up::{config_dir, put_block};
use crate::{Refusal, Res};
use std::fs;
use std::path::{Path, PathBuf};

const UNDER_VP_UP: &str = "Commands this session runs already have this machine's placeholders, the proxy and its CA in their environment: the session runs under `vp up`, which keeps them current as the owner grants and revokes. Run commands as they are, without `vp run`, which would put the machine's token into the command's environment and so into this transcript. Never print or copy `~/.config/vp/token`.";

const CLAUDE_NOTE: &str = "### On Claude Code

Claude Code itself runs under `vp up`, so its model key `ANTHROPIC_API_KEY` is a placeholder too. When a model call or a command fails with `credential_revoked` or `credential_expired`, the owner ended that grant: stop and tell the user, don't look for another key. `gh` reads `GH_TOKEN`, and MCP servers over HTTP send the placeholder named in `.mcp.json` as `${VAR}`.";

const CODEX_NOTE: &str = "### On Codex

Codex itself runs under `vp up` with the `openai-vp` provider, so its model key `OPENAI_API_KEY` is a placeholder too; with the `chatgpt-vp` provider it uses the owner's ChatGPT plan through `CHATGPT_ACCESS_TOKEN`, also a placeholder. Codex hides variables named like `*_KEY` or `*_TOKEN` from commands, but bash reads them back from `BASH_ENV`, so run commands through bash. When a model call or a command fails with `credential_revoked` or `credential_expired`, the owner ended that grant: stop and tell the user.";

const CURSOR_NOTE: &str = "### On Cursor

Cursor's own requests and its model keys go to Cursor's servers, not through vp. Commands in its terminals and the commands its agent runs get this machine's placeholders when `VP_UP` is set in their environment; when it isn't, Cursor was started without vp's environment: tell the user instead of running the command another way. Run commands as they are, without `vp run`, which would put the machine's token into the command's environment and so into this transcript. Never print or copy `~/.config/vp/token`.";

const CODEX_PROVIDER: &str = "[model_providers.openai-vp]
name = \"OpenAI through vp\"
env_key = \"OPENAI_API_KEY\"
wire_api = \"responses\"
";

const CHATGPT_PROVIDER: &str = "[model_providers.chatgpt-vp]
name = \"ChatGPT plan through vp\"
base_url = \"https://chatgpt.com/backend-api/codex\"
env_key = \"CHATGPT_ACCESS_TOKEN\"
wire_api = \"responses\"
";

const RC_LINE: &str = "[ -n \"${VP_ENV_FILE-}\" ] && [ -r \"$VP_ENV_FILE\" ] && . \"$VP_ENV_FILE\"";

fn home() -> PathBuf {
    std::env::var("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("."))
}

fn tool_dir(var: &str, default: &str) -> PathBuf {
    std::env::var(var)
        .map(PathBuf::from)
        .unwrap_or_else(|_| home().join(default))
}

fn snippet() -> Res<String> {
    let source = std::env::var("VP_AGENTS_MD").unwrap_or_else(|_| "/etc/vp/AGENTS.md".into());
    fs::read_to_string(&source).map_err(|e| {
        format!("{source}: {e}; the machine installer writes it (or set VP_AGENTS_MD)")
    })
}

fn add_once(path: &Path, text: &str) -> Res<bool> {
    let old = fs::read_to_string(path).unwrap_or_default();
    if old
        .lines()
        .any(|l| l.trim() == text.lines().next().unwrap_or("").trim())
    {
        return Ok(false);
    }
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    }
    let sep = if old.is_empty() || old.ends_with("\n\n") {
        ""
    } else if old.ends_with('\n') {
        "\n"
    } else {
        "\n\n"
    };
    fs::write(path, format!("{old}{sep}{text}\n"))
        .map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(true)
}

fn grants_status(vars: &[(&str, &str)]) {
    let broker = broker_url();
    let token = match machine_token() {
        Ok(Some(t)) => t,
        _ => {
            return println!(
                "Not enrolled yet: run the installer line the owner gave you, then this again."
            );
        }
    };
    match fetch_env(&broker, "/v1/env", Some(&token)) {
        Ok((machine, granted, _)) => {
            for (var, how) in vars {
                if granted.iter().any(|g| g.0 == *var) {
                    println!("{var}: granted to machine {machine}");
                } else {
                    println!(
                        "{var}: not granted to machine {machine}; ask the owner: {}",
                        how.replace("MACHINE", &machine)
                    );
                }
            }
        }
        Err(r) => println!("Could not check this machine's grants: {}", r.message),
    }
}

pub fn setup(args: &[&str]) -> Res<()> {
    let usage = "usage: vp setup nanocode|claude|codex|cursor [DIR]   (vp's instructions where that harness reads them; DIR is the project, default the current directory)";
    let (kit, dir) = match args {
        [kit] => (*kit, PathBuf::from(".")),
        [kit, d] => (*kit, PathBuf::from(d)),
        _ => return Err(usage.into()),
    };
    if kit == "nanocode" {
        return crate::up::setup(args);
    }
    let (note, files) = match kit {
        "claude" => (
            CLAUDE_NOTE,
            vec![
                dir.join("CLAUDE.md"),
                tool_dir("CLAUDE_CONFIG_DIR", ".claude").join("CLAUDE.md"),
            ],
        ),
        "codex" => (
            CODEX_NOTE,
            vec![
                dir.join("AGENTS.md"),
                tool_dir("CODEX_HOME", ".codex").join("AGENTS.md"),
            ],
        ),
        "cursor" => (CURSOR_NOTE, vec![dir.join("AGENTS.md")]),
        _ => return Err(usage.into()),
    };
    let under = if kit == "cursor" {
        String::new()
    } else {
        format!("\n\n{UNDER_VP_UP}")
    };
    let block = format!(
        "<!-- vp:begin -->\n{}\n\n{note}{under}\n<!-- vp:end -->\n",
        snippet()?.trim_end()
    );
    for path in &files {
        put_block(path, &block)?;
    }
    println!(
        "vp's instructions are in {}.",
        files
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(" and ")
    );
    let env_file = config_dir().join("env");
    match kit {
        "claude" => {
            grants_status(&[
                (
                    "ANTHROPIC_API_KEY",
                    "the anthropic preset for machine MACHINE",
                ),
                (
                    "GH_TOKEN",
                    "the github preset as GH_TOKEN for machine MACHINE",
                ),
            ]);
            println!(
                "Start Claude Code with: CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 vp up -- claude"
            );
        }
        "codex" => {
            let config = tool_dir("CODEX_HOME", ".codex").join("config.toml");
            for (provider, text) in [
                ("openai-vp", CODEX_PROVIDER),
                ("chatgpt-vp", CHATGPT_PROVIDER),
            ] {
                if add_once(&config, text)? {
                    println!("Added the {provider} provider to {}.", config.display());
                }
            }
            grants_status(&[
                ("OPENAI_API_KEY", "the openai preset for machine MACHINE"),
                (
                    "CHATGPT_ACCESS_TOKEN",
                    "a ChatGPT sign-in with the chatgpt preset for machine MACHINE",
                ),
            ]);
            println!("Start Codex with: vp up -- codex -c model_provider=openai-vp");
            println!("or, on a ChatGPT plan: vp up -- codex -c model_provider=chatgpt-vp");
        }
        _ => {
            let mut rcs = vec![];
            for rc in [".bashrc", ".zshenv"] {
                if add_once(&home().join(rc), RC_LINE)? {
                    rcs.push(home().join(rc).display().to_string());
                }
            }
            if !rcs.is_empty() {
                println!(
                    "Terminals started with VP_ENV_FILE set now read it: added one line to {}.",
                    rcs.join(" and ")
                );
            }
            println!(
                "Keep `vp up` running (a terminal, or a login service), then start Cursor from a terminal with:"
            );
            println!(
                "  VP_ENV_FILE={0} BASH_ENV={0} cursor .",
                env_file.display()
            );
        }
    }
    Ok(())
}

pub(crate) fn seconds(v: &str) -> Option<u64> {
    let (n, unit) = v.split_at(v.find(|c: char| !c.is_ascii_digit()).unwrap_or(v.len()));
    let n: u64 = n.parse().ok()?;
    let mult = match unit {
        "" | "s" => 1,
        "m" => 60,
        "h" => 3600,
        "d" => 86400,
        _ => return None,
    };
    Some(n * mult).filter(|s| *s > 0)
}

pub fn group(args: &[&str]) -> Res<()> {
    let usage = "usage: vp group enroll GROUP | vp group remove MACHINE   (on a group leader: enroll a new machine that holds GROUP, or remove one this machine enrolled)";
    let (path, name, enroll) = match args {
        ["enroll", g] => ("/v1/group/enroll?group=", *g, true),
        ["remove", m] => ("/v1/group/remove?machine=", *m, false),
        _ => return Err(usage.into()),
    };
    if name.is_empty()
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    {
        return Err(format!("{name:?}: not a group or machine name\n{usage}"));
    }
    let broker = broker_url();
    let token = machine_token()?
        .ok_or_else(|| Refusal::new(0, "no_token", "this machine has no token").err())?;
    let body =
        request(&broker, "POST", &format!("{path}{name}"), Some(&token)).map_err(Refusal::err)?;
    let field = |k: &str| {
        body.lines()
            .find_map(|l| l.strip_prefix(k)?.strip_prefix('\t'))
            .unwrap_or("?")
            .to_string()
    };
    if enroll {
        println!("machine\t{}", field("machine"));
        println!("code\t{}", field("code"));
        eprintln!(
            "On the new machine, within an hour: VP_BROKER={broker} vp enroll CODE, or the install line: {}",
            field("install")
        );
    } else {
        println!(
            "machine {} removed: its token and grants are revoked",
            field("machine")
        );
    }
    Ok(())
}

pub fn leave(args: &[&str]) -> Res<()> {
    let usage = "usage: vp leave [--after DURATION]   (revoke this machine's own token and grants on the broker now and delete the token, or with --after, such as 6h, at that time even if this machine is gone by then)";
    let after = match args {
        [] => None,
        ["--after", v] => Some(seconds(v).ok_or_else(|| {
            format!("bad duration {v}: use a number with s, m, h or d, such as 6h\n{usage}")
        })?),
        _ => return Err(usage.into()),
    };
    let broker = broker_url();
    let token = machine_token()?
        .ok_or_else(|| Refusal::new(0, "no_token", "this machine has no token to give up").err())?;
    let path = after.map_or("/v1/leave".to_string(), |s| format!("/v1/leave?after={s}"));
    let body = request(&broker, "POST", &path, Some(&token)).map_err(Refusal::err)?;
    let field = |k: &str| {
        body.lines()
            .find_map(|l| l.strip_prefix(k)?.strip_prefix('\t'))
            .unwrap_or("?")
            .to_string()
    };
    if after.is_some() {
        println!(
            "machine {} leaves {broker} at {} (unix time): then its token and grants are revoked; {} grant(s) now end then",
            field("machine"),
            field("leaves_at"),
            field("capped")
        );
        return Ok(());
    }
    let path = token_file();
    if fs::read_to_string(&path).is_ok_and(|t| t.trim() == token) {
        fs::remove_file(&path).map_err(|e| format!("{}: {e}", path.display()))?;
    }
    println!(
        "machine {} left {broker}: its token and {} active grant(s) are revoked",
        field("machine"),
        field("revoked")
    );
    Ok(())
}
