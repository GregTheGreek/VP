use crate::ui::{form, js};
use crate::{Ctx, Machine, MachineToken, Res, audit, store, write_private};
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::process::Command;
use std::time::SystemTime;

pub type Answer = Result<String, (u16, String)>;

const SECRET_SETTINGS: &[&str] = &[
    "OP_SERVICE_ACCOUNT_TOKEN",
    "BWS_ACCESS_TOKEN",
    "VAULT_TOKEN",
    "AWS_SECRET_ACCESS_KEY",
];
const OPTIONAL_SETTINGS: &[&str] = &[
    "BWS_SERVER_URL",
    "VAULT_NAMESPACE",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
];

fn dir(ctx: &Ctx) -> PathBuf {
    ctx.state.join("setup")
}

pub fn settings_changed() -> Option<SystemTime> {
    std::fs::metadata(store::settings_file())
        .and_then(|m| m.modified())
        .ok()
}

fn steps(ctx: &Ctx) -> Res<Vec<(&'static str, bool)>> {
    let machines = ctx.machines()?;
    let mut steps = vec![("keys", !ctx.secrets()?.is_empty())];
    steps.push((
        "network",
        !machines.is_empty() || dir(ctx).join("network").exists(),
    ));
    steps.push(("machine", machines.iter().any(|m| m.token_hash().is_some())));
    steps.push(("request", audit::latest().0.values().any(|t| *t > 0)));
    Ok(steps)
}

fn steps_json(steps: &[(&str, bool)]) -> String {
    let next = steps
        .iter()
        .find(|(_, done)| !done)
        .map_or("", |(id, _)| id);
    let list: Vec<String> = steps
        .iter()
        .map(|(id, done)| format!("{{\"id\":\"{id}\",\"done\":{done}}}"))
        .collect();
    format!("{{\"next\":\"{next}\",\"steps\":[{}]}}", list.join(","))
}

pub fn summary(ctx: &Ctx) -> Res<String> {
    Ok(steps_json(&steps(ctx)?))
}

fn network(listen: Option<&str>) -> String {
    let env = |k: &str| std::env::var(k).unwrap_or_default();
    let tls = std::env::var("VP_BROKER")
        .ok()
        .filter(|b| vp_machine::tls::is_tls(b));
    let sock = listen.and_then(|l| l.parse::<SocketAddr>().ok());
    let (ips, error) = match crate::tailscale::self_ips() {
        Ok(ips) => (ips, String::new()),
        Err(e) => (vec![], e),
    };
    let tailnet_ip = |ip: IpAddr| matches!(ip.to_canonical(), IpAddr::V4(a) if a.octets()[0] == 100 && a.octets()[1] & 0xc0 == 64);
    let kind = match (&tls, sock) {
        (Some(_), _) => "public",
        (None, Some(s)) if s.ip().is_loopback() => "local",
        (None, Some(s)) if tailnet_ip(s.ip()) || (s.ip().is_unspecified() && !ips.is_empty()) => {
            "tailnet"
        }
        _ => "private",
    };
    let address = tls.unwrap_or_else(|| sock.map_or(String::new(), |s| format!("http://{s}")));
    let list = format!(
        "[{}]",
        ips.iter().map(|ip| js(ip)).collect::<Vec<_>>().join(",")
    );
    format!(
        "{{\"kind\":\"{kind}\",\"address\":{},\"owner\":{},\"ui_url\":{},\"tailscale\":{{\"ips\":{list},\"error\":{}}}}}",
        js(&address),
        js(&env("VP_OWNER")),
        js(&env("VP_UI_URL")),
        js(&error)
    )
}

fn stores() -> String {
    let saved = store::saved_settings();
    let rows: Vec<String> = store::SETTINGS
        .iter()
        .filter_map(|(scheme, keys)| {
            let st = store::by_scheme(scheme)?;
            let fields: Vec<String> = keys
                .iter()
                .map(|k| {
                    let secret = SECRET_SETTINGS.contains(k);
                    let value = if secret { String::new() } else { store::setting(k).unwrap_or_default() };
                    let set = store::setting(k).is_some();
                    format!("{{\"key\":\"{k}\",\"secret\":{secret},\"optional\":{},\"value\":{},\"set\":{set}}}", OPTIONAL_SETTINGS.contains(k), js(&value))
                })
                .collect();
            Some(format!(
                "{{\"scheme\":\"{scheme}\",\"name\":{},\"connected\":{},\"installer\":{},\"saved\":{},\"fields\":[{}]}}",
                js(st.name()),
                st.configured().is_some(),
                keys.iter().any(|k| std::env::var_os(k).is_some()),
                saved.iter().any(|(k, _)| keys.contains(&k.as_str())),
                fields.join(",")
            ))
        })
        .collect();
    format!("[{}]", rows.join(","))
}

pub fn state(ctx: &Ctx, listen: Option<&str>) -> Answer {
    let steps = steps(ctx).map_err(|e| (500, e))?;
    let body = steps_json(&steps);
    Ok(format!(
        "{},\"stores\":{},\"network\":{}}}",
        &body[..body.len() - 1],
        stores(),
        network(listen)
    ))
}

fn field(f: &[(String, String)], k: &str) -> String {
    f.iter()
        .find(|(n, _)| n == k)
        .map(|(_, v)| v.trim().to_string())
        .unwrap_or_default()
}

pub fn save_store(ctx: &Ctx, body: &str) -> Answer {
    let f = form(body);
    let scheme = field(&f, "store");
    let Some((scheme, keys)) = store::SETTINGS.iter().find(|(s, _)| *s == scheme) else {
        return Err((400, "pick op, bws, vault or aws".into()));
    };
    let st = store::by_scheme(scheme).ok_or((400, "unknown store".to_string()))?;
    if keys.iter().any(|k| std::env::var_os(k).is_some()) {
        return Err((
            409,
            format!(
                "{} is set in /etc/vp/broker.env, by the installer; change it with the install line and --store {scheme}",
                st.name()
            ),
        ));
    }
    let saved = store::saved_settings();
    let mut values = vec![];
    for k in keys.iter() {
        let mut v = field(&f, k);
        if v.is_empty() && SECRET_SETTINGS.contains(k) && f.iter().all(|(n, _)| n != k) {
            v = saved
                .iter()
                .find(|(n, _)| n == k)
                .map(|(_, v)| v.clone())
                .unwrap_or_default();
        }
        if v.contains(char::is_control) || v.len() > 4096 {
            return Err((
                400,
                format!("{k} can't hold a line break or control character"),
            ));
        }
        if v.is_empty() && !OPTIONAL_SETTINGS.contains(k) {
            return Err((400, format!("{} needs {k}", st.name())));
        }
        values.push((k.to_string(), v));
    }
    if *scheme == "aws"
        && values
            .iter()
            .filter(|(k, v)| k.starts_with("AWS_") && !v.is_empty())
            .count()
            == 1
    {
        return Err((400, "give both the AWS access key ID and its secret, or neither to use an instance role or profile".into()));
    }
    let exe = std::env::current_exe().map_err(|e| (500, e.to_string()))?;
    let out = Command::new(exe)
        .args(["store", "list", scheme])
        .envs(values.iter().cloned())
        .output()
        .map_err(|e| (500, e.to_string()))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let line = err
            .lines()
            .rev()
            .find(|l| !l.trim().is_empty())
            .unwrap_or("")
            .trim()
            .trim_start_matches("vp: ")
            .to_string();
        return Err((
            400,
            format!("{} didn't connect, so nothing was saved: {line}", st.name()),
        ));
    }
    let fields = String::from_utf8_lossy(&out.stdout)
        .lines()
        .count()
        .saturating_sub(1);
    let _lock = ctx.lock().map_err(|e| (500, e))?;
    let mut lines: Vec<String> = saved
        .into_iter()
        .filter(|(k, _)| !keys.contains(&k.as_str()))
        .map(|(k, v)| format!("{k}={v}"))
        .collect();
    lines.extend(
        values
            .iter()
            .filter(|(_, v)| !v.is_empty())
            .map(|(k, v)| format!("{k}={v}")),
    );
    write_private(&store::settings_file(), &(lines.join("\n") + "\n")).map_err(|e| (500, e))?;
    if store::active(ctx).configured().is_none() {
        store::set_active(ctx, st).map_err(|e| (500, e))?;
    }
    eprintln!(
        "vp serve: owner page: {} connected from the setup page",
        st.name()
    );
    Ok(format!("{{\"store\":\"{scheme}\",\"fields\":{fields}}}"))
}

pub fn paste(ctx: &Ctx, body: &str) -> Answer {
    let f = form(body);
    let (name, value) = (field(&f, "name"), field(&f, "value"));
    if value.is_empty() {
        return Err((400, "paste the key first".into()));
    }
    let _lock = ctx.lock().map_err(|e| (500, e))?;
    let name = crate::secret::paste_value(ctx, &name, &value)
        .map(|_| name)
        .map_err(|e| (400, e))?;
    Ok(format!("{{\"secret\":{}}}", js(&name)))
}

pub fn network_seen(ctx: &Ctx) -> Answer {
    write_private(&dir(ctx).join("network"), "seen\n").map_err(|e| (500, e))?;
    Ok("{\"network\":true}".into())
}

pub fn machine(ctx: &Ctx, body: &str, listen: Option<&str>) -> Answer {
    let f = form(body);
    let name = crate::clean("name", &field(&f, "name"))
        .map_err(|_| (400, "name the machine, such as laptop".to_string()))?;
    let address = field(&f, "address");
    let ips = crate::machine_ips(if address.is_empty() { "any" } else { &address })
        .map_err(|e| (400, e))?;
    let _lock = ctx.lock().map_err(|e| (500, e))?;
    let mut machines = ctx.machines().map_err(|e| (500, e))?;
    if machines.iter().any(|m| m.name == name) {
        return Err((
            409,
            format!("there is already a machine named {name}; pick another name"),
        ));
    }
    let mut m = Machine {
        name: name.clone(),
        ips,
        token: MachineToken::Address,
    };
    let code = m.issue_enroll_code().map_err(|e| (500, e))?;
    machines.push(m);
    ctx.save_machines(&machines).map_err(|e| (500, e))?;
    ctx.apply(true)
        .map_err(|e| (500, format!("machine {name} saved, but: {e}")))?;
    eprintln!("vp serve: machine {name}: added from the setup page");
    Ok(format!(
        "{{\"machine\":{},\"install\":{}}}",
        js(&name),
        js(&crate::ui::install_command(listen, Some(&code)))
    ))
}
