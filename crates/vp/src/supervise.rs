use crate::Res;
use std::process::Command;
use std::time::SystemTime;

pub fn supervise(
    component: &str,
    program: &str,
    rest: &[&str],
    env: impl Fn() -> Vec<(String, String)>,
    stamp: impl Fn() -> Option<SystemTime>,
) -> Res<()> {
    use std::os::unix::process::ExitStatusExt;
    unsafe extern "C" {
        fn kill(pid: i32, sig: i32) -> i32;
    }
    loop {
        let seen = stamp();
        let mut child = Command::new(program)
            .args(rest)
            .envs(env())
            .spawn()
            .map_err(|_| "service could not start")?;
        let status = loop {
            if let Some(s) = child
                .try_wait()
                .map_err(|_| "service could not be watched")?
            {
                break Some(s);
            }
            if stamp() != seen {
                break None;
            }
            std::thread::sleep(std::time::Duration::from_secs(1));
        };
        let Some(status) = status else {
            eprintln!("vp: its settings changed; restarting the {component}");
            unsafe {
                kill(child.id() as i32, 15);
            }
            let _ = child.wait();
            continue;
        };
        if !status.success() && !matches!(status.signal(), Some(2 | 15)) {
            return Err("service exited unexpectedly".into());
        }
        return Ok(());
    }
}
