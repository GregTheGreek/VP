use std::net::{IpAddr, SocketAddr};

#[cfg(target_os = "linux")]
pub fn socket_owner(peer: SocketAddr, local: SocketAddr) -> Option<u32> {
    let hex = |a: SocketAddr| {
        let words: Vec<[u8; 4]> = match a.ip() {
            IpAddr::V4(ip) => vec![ip.octets()],
            IpAddr::V6(ip) => ip
                .octets()
                .chunks(4)
                .map(|c| [c[0], c[1], c[2], c[3]])
                .collect(),
        };
        let ip: String = words
            .iter()
            .map(|w| format!("{:08X}", u32::from_ne_bytes(*w)))
            .collect();
        format!("{ip}:{:04X}", a.port())
    };
    let table = if peer.is_ipv4() {
        "/proc/net/tcp"
    } else {
        "/proc/net/tcp6"
    };
    let (want_local, want_remote) = (hex(peer), hex(local));
    std::fs::read_to_string(table)
        .ok()?
        .lines()
        .skip(1)
        .find_map(|row| {
            let f: Vec<&str> = row.split_whitespace().collect();
            (f.len() > 9 && f[9] != "0" && f[1] == want_local && f[2] == want_remote)
                .then(|| f[7].parse().ok())
                .flatten()
        })
}

#[cfg(target_os = "macos")]
pub fn socket_owner(peer: SocketAddr, local: SocketAddr) -> Option<u32> {
    use std::ffi::{c_char, c_int, c_void};
    unsafe extern "C" {
        fn sysctlbyname(
            name: *const c_char,
            old: *mut c_void,
            oldlen: *mut usize,
            new: *mut c_void,
            newlen: usize,
        ) -> c_int;
    }
    const XSO_SOCKET: u32 = 0x1;
    const XSO_INPCB: u32 = 0x10;
    let name = c"net.inet.tcp.pcblist_n";
    let mut len = 0usize;
    if unsafe {
        sysctlbyname(
            name.as_ptr(),
            std::ptr::null_mut(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    } != 0
    {
        return None;
    }
    len *= 2;
    let mut buf = vec![0u8; len];
    if unsafe {
        sysctlbyname(
            name.as_ptr(),
            buf.as_mut_ptr().cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    } != 0
    {
        return None;
    }
    buf.truncate(len);
    let u32_at = |at: usize| {
        buf.get(at..at + 4)
            .map(|b| u32::from_ne_bytes([b[0], b[1], b[2], b[3]]))
    };
    let port_at = |at: usize| {
        buf.get(at..at + 2)
            .map(|b| u16::from_be_bytes([b[0], b[1]]))
    };
    let addr_at = |at: usize, v4: bool| -> Option<IpAddr> {
        let b: [u8; 16] = buf.get(at..at + 16)?.try_into().ok()?;
        Some(if v4 {
            IpAddr::from([b[12], b[13], b[14], b[15]])
        } else {
            IpAddr::from(b)
        })
    };
    let round = |n: usize| (n + 7) & !7;
    let mut at = round(u32_at(0)? as usize);
    let mut matched = false;
    while let (Some(item), Some(kind)) = (u32_at(at), u32_at(at + 4)) {
        let item = item as usize;
        if item < 8 {
            return None;
        }
        match kind {
            XSO_INPCB if item >= 80 => {
                let v4 = buf.get(at + 44).is_some_and(|f| f & 0x1 != 0);
                let fport = port_at(at + 16)?;
                let lport = port_at(at + 18)?;
                let (faddr, laddr) = (addr_at(at + 48, v4)?, addr_at(at + 64, v4)?);
                matched =
                    SocketAddr::new(laddr, lport) == peer && SocketAddr::new(faddr, fport) == local;
            }
            XSO_SOCKET if item >= 68 && matched => return u32_at(at + 64),
            _ => {}
        }
        at += round(item);
    }
    None
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub fn socket_owner(_: SocketAddr, _: SocketAddr) -> Option<u32> {
    None
}

#[cfg(target_os = "linux")]
pub fn held_by_user(peer: SocketAddr, local: SocketAddr, uid: u32) -> bool {
    socket_owner(peer, local) == Some(uid)
}

#[cfg(target_os = "macos")]
pub fn held_by_user(peer: SocketAddr, local: SocketAddr, uid: u32) -> bool {
    use std::ffi::{c_int, c_void};
    unsafe extern "C" {
        fn proc_listpids(kind: u32, info: u32, buf: *mut c_void, size: c_int) -> c_int;
        fn proc_pidinfo(
            pid: c_int,
            flavor: c_int,
            arg: u64,
            buf: *mut c_void,
            size: c_int,
        ) -> c_int;
        fn proc_pidfdinfo(
            pid: c_int,
            fd: c_int,
            flavor: c_int,
            buf: *mut c_void,
            size: c_int,
        ) -> c_int;
    }
    const PROC_UID_ONLY: u32 = 4;
    const PROC_PIDLISTFDS: c_int = 1;
    const PROC_PIDFDSOCKETINFO: c_int = 3;
    const PROX_FDTYPE_SOCKET: u32 = 2;
    const SOCKINFO_TCP: i32 = 2;
    const SOCKET_FDINFO_SIZE: usize = 792;
    fn listing(fill: impl Fn(*mut c_void, c_int) -> c_int, unit: usize) -> Vec<u8> {
        let mut size = fill(std::ptr::null_mut(), 0).max(0) as usize * 2 + unit * 64;
        loop {
            let mut buf = vec![0u8; size];
            let got = fill(buf.as_mut_ptr().cast(), size as c_int);
            if got <= 0 {
                return vec![];
            }
            if (got as usize) + unit <= size {
                buf.truncate(got as usize - got as usize % unit);
                return buf;
            }
            size *= 2;
        }
    }
    let i32_at = |b: &[u8], at: usize| i32::from_ne_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]);
    let addr_at = |b: &[u8], at: usize, v4: bool| -> IpAddr {
        let a: [u8; 16] = b[at..at + 16].try_into().unwrap_or([0; 16]);
        if v4 {
            IpAddr::from([a[12], a[13], a[14], a[15]])
        } else {
            IpAddr::from(a)
        }
    };
    let port_of = |raw: i32| u16::from_be(raw as u16);
    let pids = listing(
        |buf, size| unsafe { proc_listpids(PROC_UID_ONLY, uid, buf, size) },
        4,
    );
    pids.chunks_exact(4)
        .map(|p| i32::from_ne_bytes([p[0], p[1], p[2], p[3]]))
        .filter(|&pid| pid > 0)
        .any(|pid| {
            let fds = listing(
                |buf, size| unsafe { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf, size) },
                8,
            );
            fds.chunks_exact(8)
                .filter(|f| u32::from_ne_bytes([f[4], f[5], f[6], f[7]]) == PROX_FDTYPE_SOCKET)
                .any(|f| {
                    let fd = i32::from_ne_bytes([f[0], f[1], f[2], f[3]]);
                    let mut info = vec![0u8; SOCKET_FDINFO_SIZE];
                    let got = unsafe {
                        proc_pidfdinfo(
                            pid,
                            fd,
                            PROC_PIDFDSOCKETINFO,
                            info.as_mut_ptr().cast(),
                            SOCKET_FDINFO_SIZE as c_int,
                        )
                    };
                    if got as usize != SOCKET_FDINFO_SIZE || i32_at(&info, 256) != SOCKINFO_TCP {
                        return false;
                    }
                    let v4 = info[288] & 0x1 != 0;
                    let held =
                        SocketAddr::new(addr_at(&info, 312, v4), port_of(i32_at(&info, 268)));
                    let toward =
                        SocketAddr::new(addr_at(&info, 296, v4), port_of(i32_at(&info, 264)));
                    held == peer && toward == local
                })
        })
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub fn held_by_user(_: SocketAddr, _: SocketAddr, _: u32) -> bool {
    false
}
