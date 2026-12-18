use crate::{Refusal, Res, json_mode, run};
use std::process::ExitCode;

const USAGE: &str = "usage (this machine's client for the broker):
  vp run [--schema FILE] -- <cmd>
                     run cmd with this machine's placeholders, proxy and CA
  vp up [--port N] [--env FILE] [-- <cmd>]
                     a relay that adds this machine's token, and an env file (~/.config/vp/env)
                     kept current; with a command, run it with BASH_ENV set to that file
  vp setup nanocode|claude|codex|cursor [DIR]
                     write vp's instructions where that harness reads them
  vp leave [--after DURATION]
                     revoke this machine's token and grants, now or after DURATION (such as 6h)
  vp group enroll GROUP | vp group remove MACHINE
                     on a group leader: enroll a machine that holds GROUP, or remove one
  vp list [--json]   this machine's grants and rules, and what else it could ask for
  vp enroll <code> [--after DURATION]
                     trade the owner's one-time code (or machine key) for this machine's token
  vp pair            the same, asking for the code with hidden input
  vp check [--json]  check this machine's setup, with a fix for each problem; exits 1 on failure
  vp version         this client's version
Errors print as JSON on stderr with --json or VP_JSON=1. To change what this machine may use,
ask the owner.";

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
            println!("{}", help(USAGE, 21));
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

const HELP_PIPED_WIDTH: usize = 80;
const HELP_SIGNATURE_INDENT: usize = 11;

pub fn help(usage: &str, column: usize) -> String {
    render_help(parse_help(usage), column, help_width())
}

pub fn help_section(usage: &str, command: &str, column: usize) -> Option<String> {
    let mut blocks = parse_help(usage).into_iter();
    let heading = blocks.next()?;
    let entries: Vec<HelpBlock> = blocks
        .filter(|b| matches!(b, HelpBlock::Entry(e) if e.signature.split_whitespace().nth(1) == Some(command)))
        .collect();
    if entries.is_empty() {
        return None;
    }
    let blocks = std::iter::once(heading).chain(entries).collect();
    Some(render_help(blocks, column, help_width()))
}

fn help_width() -> usize {
    let columns = std::env::var("COLUMNS")
        .ok()
        .and_then(|c| c.trim().parse::<usize>().ok())
        .filter(|&c| c > 0);
    columns
        .or_else(stdout_terminal_width)
        .unwrap_or(HELP_PIPED_WIDTH)
}

fn stdout_terminal_width() -> Option<usize> {
    use std::io::IsTerminal;
    #[cfg(target_os = "linux")]
    const TIOCGWINSZ: std::ffi::c_ulong = 0x5413;
    #[cfg(not(target_os = "linux"))]
    const TIOCGWINSZ: std::ffi::c_ulong = 0x4008_7468;
    unsafe extern "C" {
        fn ioctl(fd: i32, request: std::ffi::c_ulong, ...) -> i32;
    }
    if !std::io::stdout().is_terminal() {
        return None;
    }
    let mut size = [0u16; 4];
    let ok = unsafe { ioctl(1, TIOCGWINSZ, size.as_mut_ptr()) } == 0;
    (ok && size[1] > 0).then_some(size[1] as usize)
}

struct HelpEntry {
    signature: String,
    description: String,
    indent: Option<usize>,
}

enum HelpBlock {
    Heading(String),
    Blank,
    Paragraph(String),
    Entry(HelpEntry),
}

fn append(text: &mut String, more: &str) {
    if !text.is_empty() && !more.is_empty() {
        text.push(' ');
    }
    text.push_str(more);
}

fn parse_help(usage: &str) -> Vec<HelpBlock> {
    let mut blocks: Vec<HelpBlock> = Vec::new();
    for line in usage.lines() {
        let body = line.trim_start();
        let indent = line.len() - body.len();
        if blocks.is_empty() {
            blocks.push(HelpBlock::Heading(body.into()));
            continue;
        }
        if body.is_empty() {
            blocks.push(HelpBlock::Blank);
            continue;
        }
        if indent == 2 && body.starts_with("vp ") {
            let (signature, description) = body.split_once("  ").unwrap_or((body, ""));
            blocks.push(HelpBlock::Entry(HelpEntry {
                signature: signature.into(),
                description: description.trim_start().into(),
                indent: None,
            }));
            continue;
        }
        match blocks.last_mut() {
            Some(HelpBlock::Paragraph(text)) if indent == 0 => append(text, body),
            Some(HelpBlock::Entry(entry)) if indent > 0 && body.starts_with('[') => {
                append(&mut entry.signature, body)
            }
            Some(HelpBlock::Entry(entry)) if indent > 0 => {
                append(&mut entry.description, body);
                entry.indent.get_or_insert(indent);
            }
            _ => blocks.push(HelpBlock::Paragraph(body.into())),
        }
    }
    blocks
}

fn render_help(blocks: Vec<HelpBlock>, column: usize, width: usize) -> String {
    let mut out: Vec<String> = Vec::new();
    for block in blocks {
        match block {
            HelpBlock::Heading(text) => out.push(text),
            HelpBlock::Blank => out.push(String::new()),
            HelpBlock::Paragraph(text) => out.extend(wrap(&words(&text), 0, 0, width)),
            HelpBlock::Entry(entry) => {
                let mut lines = wrap(
                    &signature_atoms(&entry.signature),
                    2,
                    HELP_SIGNATURE_INDENT,
                    width,
                );
                let indent = entry.indent.unwrap_or(column);
                let mut description = wrap(&words(&entry.description), indent, indent, width);
                if let ([only], Some(first)) = (lines.as_mut_slice(), description.first_mut())
                    && only.len() + 2 <= indent
                {
                    *first = format!("{only}{}", &first[only.len()..]);
                    lines.clear();
                }
                out.extend(lines);
                out.extend(description);
            }
        }
    }
    out.join("\n")
}

fn words(text: &str) -> Vec<&str> {
    text.split_whitespace().collect()
}

fn signature_atoms(signature: &str) -> Vec<&str> {
    let mut atoms = Vec::new();
    let mut depth = 0i32;
    let mut start = None;
    for (i, c) in signature.char_indices() {
        match c {
            '[' | '<' => depth += 1,
            ']' | '>' => depth -= 1,
            ' ' if depth <= 0 => {
                if let Some(s) = start.take() {
                    atoms.push(&signature[s..i]);
                }
                continue;
            }
            _ => {}
        }
        start.get_or_insert(i);
    }
    if let Some(s) = start {
        atoms.push(&signature[s..]);
    }
    atoms
}

fn wrap(atoms: &[&str], first: usize, rest: usize, width: usize) -> Vec<String> {
    let mut lines = Vec::new();
    let mut line = String::new();
    let mut indent = first;
    for atom in atoms {
        let len = line.chars().count();
        if len > indent && len + 1 + atom.chars().count() > width {
            lines.push(std::mem::take(&mut line));
            indent = rest;
        }
        if line.is_empty() {
            line = " ".repeat(indent);
        } else {
            line.push(' ');
        }
        line.push_str(atom);
    }
    if !line.is_empty() {
        lines.push(line);
    }
    lines
}
