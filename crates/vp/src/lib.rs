#![cfg_attr(fuzzing, allow(dead_code, unused))]

mod ask;
mod audit;
mod backup;
mod catalog;
mod check;
pub mod cli;
mod endpoint;
#[cfg(fuzzing)]
pub mod fuzz;
mod grants;
mod groups;
mod health;
mod list;
mod machine_key;
mod oauth;
mod openapi;
mod peer;
mod presets;
mod proxy_config;
mod secret;
mod session;
mod setup;
mod signing;
mod store;
mod supervise;
mod tailscale;
mod trial;
mod ui;
mod update;

use std::time::{SystemTime, UNIX_EPOCH};

use cli::{USAGE, print_enroll};
use grants::*;
use proxy_config::*;
use vp_machine::{JSON_MODE, Refusal, Res, append_private, json_mode, random_hex, write_private};

fn parse_size(s: &str) -> Res<u64> {
    let (num, unit) = s.split_at(s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len()));
    let mult = match unit {
        "" => 1,
        "K" | "k" => 1 << 10,
        "M" | "m" => 1 << 20,
        "G" | "g" => 1 << 30,
        _ => 0,
    };
    num.parse::<u64>()
        .ok()
        .map(|n| n * mult)
        .filter(|n| *n > 0)
        .ok_or(format!("bad size {s:?}: use bytes or 64K, 64M, 2G"))
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let mut msg = data.to_vec();
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&(data.len() as u64 * 8).to_be_bytes());
    for chunk in msg.chunks(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[4 * i],
                chunk[4 * i + 1],
                chunk[4 * i + 2],
                chunk[4 * i + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let mut v = h;
        for i in 0..64 {
            let [a, b, c, d, e, f, g, hh] = v;
            let t1 = hh
                .wrapping_add(e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25))
                .wrapping_add((e & f) ^ (!e & g))
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let t2 = (a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22))
                .wrapping_add((a & b) ^ (a & c) ^ (b & c));
            v = [t1.wrapping_add(t2), a, b, c, d.wrapping_add(t1), e, f, g];
        }
        for i in 0..8 {
            h[i] = h[i].wrapping_add(v[i]);
        }
    }
    h.iter().map(|x| format!("{x:08x}")).collect()
}

pub(crate) fn base64_decode(s: &str) -> Option<Vec<u8>> {
    let (mut out, mut acc, mut bits) = (vec![], 0u32, 0);
    for c in s.trim_end_matches('=').bytes() {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        acc = (acc << 6 | u32::from(v)) & 0xffff;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
        }
    }
    Some(out)
}

pub(crate) fn presented_token(head: &str) -> Option<String> {
    let value = head.lines().skip(1).find_map(|l| {
        l.split_once(':')
            .filter(|(k, _)| k.eq_ignore_ascii_case("authorization"))
            .map(|(_, v)| v.trim())
    })?;
    let (scheme, cred) = value.split_once(' ')?;
    if scheme.eq_ignore_ascii_case("bearer") {
        Some(cred.trim().to_string())
    } else if scheme.eq_ignore_ascii_case("basic") {
        Some(
            String::from_utf8(base64_decode(cred.trim())?)
                .ok()?
                .split_once(':')?
                .1
                .to_string(),
        )
    } else {
        None
    }
}

pub(crate) fn parse_ttl(s: &str) -> Res<u64> {
    let (n, unit) = s.split_at(s.char_indices().last().map_or(0, |(i, _)| i));
    let mult = match unit {
        "s" => 1,
        "m" => 60,
        "h" => 3600,
        "d" => 86400,
        _ => return Err(format!("bad --ttl {s}: use 30s, 15m, 4h or 2d")),
    };
    n.parse::<u64>()
        .ok()
        .filter(|n| *n > 0)
        .and_then(|n| n.checked_mul(mult))
        .ok_or(format!("bad --ttl {s}"))
}

fn fmt_utc(t: u64) -> String {
    let (days, secs) = ((t / 86400) as i64, t % 86400);
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!(
        "{y:04}-{m:02}-{d:02} {:02}:{:02}:{:02} UTC",
        secs / 3600,
        secs / 60 % 60,
        secs % 60
    )
}

fn fmt_status(g: &Grant, now: u64) -> String {
    match g.status(now) {
        GrantStatus::Revoked => "revoked".into(),
        GrantStatus::Expired => "expired".into(),
        GrantStatus::Active if g.expires == 0 => "never".into(),
        GrantStatus::Active => {
            let left = g.expires - now;
            format!("in {}h{:02}m{:02}s", left / 3600, left / 60 % 60, left % 60)
        }
    }
}

fn clean(name: &str, v: &str) -> Res<String> {
    let list_field = matches!(name, "method" | "path");
    if v.is_empty() || v.contains(char::is_control) || (list_field && v.contains([',', ';'])) {
        return Err(format!("invalid {name}: {v:?}"));
    }
    if name == "path" && !v.starts_with('/') {
        return Err(format!(
            "invalid path: {v:?}: paths start with /, such as /v1/*"
        ));
    }
    if name == "host" && v.contains(['*', '?', '[', '\\']) {
        return Err(format!(
            "invalid host: {v:?}: wildcards are not allowed, name the exact host"
        ));
    }
    if name == "host" {
        let (plain, host, port) = split_host(v);
        if plain && vp_machine::tls::is_tls(&vp_machine::run::broker_url()) {
            return Err(format!(
                "invalid host: {v:?}: this broker runs without a tailnet (--no-tailnet), so it doesn't swap a real value into plain HTTP across the internet; use an https host"
            ));
        }
        let port_ok = port.is_none_or(|p| {
            !p.is_empty()
                && p.bytes().all(|b| b.is_ascii_digit())
                && !p.starts_with('0')
                && p.parse::<u16>().is_ok()
        });
        if host.is_empty() || host.contains([':', ' ', '/', '@']) || host.ends_with('.') || !port_ok
        {
            return Err(format!(
                "invalid host: {v:?}: name the host, such as api.example.com, or host:port for a port other than 443; http://host[:port] swaps over plain HTTP"
            ));
        }
    }
    if name == "header"
        && !v
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b))
    {
        return Err(format!(
            "invalid header: {v:?}: a header name is letters, digits and !#$%&'*+-.^_`|~, such as X-Api-Key"
        ));
    }
    Ok(v.to_string())
}
