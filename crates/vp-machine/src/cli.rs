use crate::{Refusal, Res, json_mode, run};
use std::process::ExitCode;

const USAGE: &str = "usage (this machine's client for the broker):
  vp run [--schema FILE] -- <cmd>
                     run cmd with this machine's placeholders (and passthrough values) and the
                     proxy and CA set for that process only
  vp up [--port N] [--env FILE] [-- <cmd>]
                     a loopback relay that adds this machine's token, and an env file
                     (~/.config/vp/env) of its placeholders, proxy and CA kept current; with a
                     command, run it with BASH_ENV set to that file (for agent harnesses such
                     as nanocode: vp up -- nc hand ...)
  vp setup nanocode|claude|codex|cursor [DIR]
                     write vp's instructions where that harness reads them (DIR is the project
                     or the nanocode brain's workspace; default the current directory) and say
                     how to start it under vp
  vp leave [--after DURATION]
                     revoke this machine's own token and grants on the broker and delete the
                     token; with --after (such as 6h), have the broker do it then, even if this
                     machine is gone (a machine that lives for one job, such as a CI runner)
  vp group enroll GROUP | vp group remove MACHINE
                     on a machine the owner made a group leader: enroll a new machine that holds
                     GROUP (prints its name and a one-time code for vp enroll), or remove one it
                     enrolled
  vp list [--json]   what the broker has granted this machine, its rules in plain words and expiry,
                     and what else it could ask the owner for (names only)
  vp enroll <code> [--after DURATION]
                     trade the one-time code (or machine key) the owner gave for this machine's
                     token, kept in $VP_TOKEN_FILE (default ~/.config/vp/token); the installer runs
                     it. --after (such as 6h) has the broker set the leave deadline in the same
                     step, as vp leave --after does
  vp pair            the same, asking for the code with hidden input, so it never lands in shell
                     history or an agent's chat
  vp check [--json]  whether this machine is set up: its token, the broker, the CA, the proxy and
                     its grants, each problem with the next step; exits 1 if one failed
  vp version         this machine client's version; after the owner upgrades the broker, re-run
                     the installer line it prints to match it
Errors print as one JSON object on stderr with --json or VP_JSON=1. To change what this
machine may use, ask the owner.";

pub fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let a: Vec<&str> = args.iter().map(String::as_str).collect();
    let result: Res<()> = match a.as_slice() {
        ["run", rest @ ..] => run::run(rest),
        ["enroll", rest @ ..] => run::enroll(rest),
        ["pair", rest @ ..] => crate::pair::pair(rest),
        ["check", rest @ ..] => crate::check::check(rest),
        ["up", rest @ ..] => crate::up::up(rest),
        ["setup", rest @ ..] => crate::kits::setup(rest),
        ["leave", rest @ ..] => crate::kits::leave(rest),
        ["group", rest @ ..] => crate::kits::group(rest),
        ["list", flags @ ..] => match flags {
            [] | ["--mine"] => run::list_mine(false),
            ["--json"] | ["--json", "--mine"] | ["--mine", "--json"] => run::list_mine(true),
            _ => Err("usage: vp list [--json]".into()),
        },
        ["version" | "--version"] => {
            println!("vp {} (machine client)", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        ["help" | "--help" | "-h"] => {
            println!("{USAGE}");
            Ok(())
        }
        [cmd, ..] if !cmd.starts_with('-') => Err(format!(
            "{cmd}: not a command on this machine. This is the machine client: run, up, setup, list, check, enroll, pair, leave and group. What this machine may use is the owner's to change, on the broker.\n{USAGE}"
        )),
        _ => Err(USAGE.into()),
    };
    match result {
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
