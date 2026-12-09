use std::ffi::c_int;
use std::io::{BufRead, BufReader, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, UdpSocket};
use std::process::{ChildStdin, ChildStdout, Command, Stdio};
use std::sync::Mutex;
use vp_machine::peer::socket_owner;

pub fn uid(conn: &TcpStream) -> Option<u32> {
    let (peer, local) = (conn.peer_addr().ok()?, conn.local_addr().ok()?);
    match HELPER.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
        Some((ask, answer)) => {
            writeln!(ask, "{peer} {local}").ok()?;
            let mut line = String::new();
            answer.read_line(&mut line).ok()?;
            line.trim().parse().ok()
        }
        None => socket_owner(peer, local),
    }
}

static HELPER: Mutex<Option<(ChildStdin, BufReader<ChildStdout>)>> = Mutex::new(None);

pub fn run_as(spec: &str) -> Result<(), String> {
    unsafe extern "C" {
        fn setgroups(n: c_int, groups: *const u32) -> c_int;
        fn setgid(gid: u32) -> c_int;
        fn setuid(uid: u32) -> c_int;
        fn getuid() -> u32;
        fn geteuid() -> u32;
        fn getgid() -> u32;
        fn getegid() -> u32;
    }
    let bad = || format!("VP_RUN_AS={spec}: expected UID:GID");
    let (uid, gid) = spec.split_once(':').ok_or_else(bad)?;
    let (uid, gid): (u32, u32) = (
        uid.parse().map_err(|_| bad())?,
        gid.parse().map_err(|_| bad())?,
    );
    if unsafe { geteuid() } != 0 || uid == 0 {
        return Err(format!(
            "VP_RUN_AS={spec}: start vp serve as root, to run as a user other than root"
        ));
    }
    if cfg!(target_os = "macos") {
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let mut child = Command::new(exe)
            .arg("_peer-helper")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .map_err(|e| format!("starting the socket owner helper: {e}"))?;
        let pipes = (
            child.stdin.take().ok_or("no helper stdin")?,
            BufReader::new(child.stdout.take().ok_or("no helper stdout")?),
        );
        *HELPER.lock().unwrap_or_else(|e| e.into_inner()) = Some(pipes);
    }
    let dropped = unsafe { setgroups(1, &gid) == 0 && setgid(gid) == 0 && setuid(uid) == 0 };
    if !dropped
        || unsafe { (getuid(), geteuid(), getgid(), getegid()) } != (uid, uid, gid, gid)
        || unsafe { setuid(0) } == 0
    {
        return Err(format!("VP_RUN_AS={spec}: could not drop root"));
    }
    Ok(())
}

pub fn helper() -> Result<(), String> {
    let mut out = std::io::stdout().lock();
    for line in std::io::stdin().lock().lines() {
        let line = line.map_err(|e| e.to_string())?;
        let owner = line
            .split_once(' ')
            .and_then(|(p, l)| socket_owner(p.parse().ok()?, l.parse().ok()?));
        writeln!(out, "{}", owner.map_or("-".to_string(), |u| u.to_string()))
            .map_err(|e| e.to_string())?;
        out.flush().map_err(|e| e.to_string())?;
    }
    Ok(())
}

pub fn on_this_host(ip: IpAddr) -> bool {
    ip.is_loopback() || ip.is_unspecified() || UdpSocket::bind(SocketAddr::new(ip, 0)).is_ok()
}
