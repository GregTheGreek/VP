use std::fs::File;
use std::io::{BufRead, BufReader, IsTerminal, Read, Write};
use std::process::{Command, Stdio};

use crate::Res;

pub fn pair(args: &[&str]) -> Res<()> {
    if !args.is_empty() {
        return Err("usage: vp pair   (asks for the pairing code the broker printed, with hidden input; never pass it as an argument)".into());
    }
    let code = read_code()?;
    let code = code.trim();
    if code.is_empty() {
        return Err("no pairing code entered: nothing changed".into());
    }
    crate::run::enroll(&[code])
}

fn read_code() -> Res<String> {
    if !std::io::stdin().is_terminal() {
        if let Ok(tty) = File::options().read(true).write(true).open("/dev/tty") {
            return prompt(tty);
        }
        let mut code = String::new();
        std::io::stdin()
            .read_to_string(&mut code)
            .map_err(|e| format!("stdin: {e}"))?;
        return Ok(code);
    }
    let tty = File::options()
        .read(true)
        .write(true)
        .open("/dev/tty")
        .map_err(|e| format!("/dev/tty: {e}"))?;
    prompt(tty)
}

fn prompt(tty: File) -> Res<String> {
    let stty = |arg: &str| {
        Command::new("stty")
            .arg(arg)
            .stdin(tty.try_clone().map(Stdio::from).unwrap_or(Stdio::null()))
            .status()
    };
    write!(&tty, "Pairing code from the broker (input hidden): ")
        .map_err(|e| format!("/dev/tty: {e}"))?;
    stty("-echo").map_err(|e| format!("stty: {e}"))?;
    let mut code = String::new();
    let read = BufReader::new(&tty).read_line(&mut code);
    let _ = stty("echo");
    let _ = writeln!(&tty);
    read.map_err(|e| format!("/dev/tty: {e}"))?;
    Ok(code)
}
