use crate::*;
use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;

pub(crate) struct Secret {
    pub(crate) name: String,
    pub(crate) source: String,
}

pub(crate) struct Machine {
    pub(crate) name: String,
    pub(crate) ips: Vec<String>,
    pub(crate) token: MachineToken,
}

#[derive(PartialEq)]
pub(crate) enum MachineToken {
    Address,
    Revoked,
    Pending { hash: String, expires: u64 },
    Expired { hash: String, expires: u64 },
    Enrolled(String),
    Invalid(String),
}

impl MachineToken {
    pub(crate) fn parse(value: &str, now: u64) -> Self {
        match value {
            "" => Self::Address,
            "revoked" => Self::Revoked,
            v if v.len() == 64 && v.bytes().all(|b| b.is_ascii_hexdigit()) => {
                Self::Enrolled(v.into())
            }
            v => {
                if let Some((hash, expires)) =
                    v.strip_prefix("enroll:").and_then(|v| v.split_once(':'))
                    && let Ok(expires) = expires.parse::<u64>()
                    && hash.len() == 64
                    && hash.bytes().all(|b| b.is_ascii_hexdigit())
                {
                    return if expires > now {
                        Self::Pending {
                            hash: hash.into(),
                            expires,
                        }
                    } else {
                        Self::Expired {
                            hash: hash.into(),
                            expires,
                        }
                    };
                }
                Self::Invalid(v.into())
            }
        }
    }

    pub(crate) fn encoded(&self) -> String {
        match self {
            Self::Address => String::new(),
            Self::Revoked => "revoked".into(),
            Self::Pending { hash, expires } | Self::Expired { hash, expires } => {
                format!("enroll:{hash}:{expires}")
            }
            Self::Enrolled(hash) | Self::Invalid(hash) => hash.clone(),
        }
    }

    pub(crate) fn name(&self) -> &'static str {
        match self {
            Self::Address => "address",
            Self::Revoked => "revoked",
            Self::Pending { .. } => "pending",
            Self::Expired { .. } => "expired",
            Self::Enrolled(_) => "enrolled",
            Self::Invalid(_) => "invalid",
        }
    }
}

pub(crate) const ENROLL_TTL: u64 = 3600;

impl Machine {
    pub(crate) fn issue_enroll_code(&mut self) -> Res<String> {
        let code = format!("vpe_{}", random_hex(16)?);
        self.token = MachineToken::Pending {
            hash: sha256_hex(code.as_bytes()),
            expires: now() + ENROLL_TTL,
        };
        Ok(code)
    }

    pub(crate) fn issue_token(&mut self) -> Res<String> {
        let token = format!("vpm_{}", random_hex(32)?);
        self.token = MachineToken::Enrolled(sha256_hex(token.as_bytes()));
        Ok(token)
    }

    pub(crate) fn any_address(&self) -> bool {
        self.ips.iter().any(|ip| ip.ends_with("/0"))
    }

    pub(crate) fn token_hash(&self) -> Option<&str> {
        match &self.token {
            MachineToken::Enrolled(hash) => Some(hash),
            _ => None,
        }
    }

    pub(crate) fn enrollment(&self) -> Option<(&str, u64)> {
        match &self.token {
            MachineToken::Pending { hash, expires } | MachineToken::Expired { hash, expires } => {
                Some((hash, *expires))
            }
            _ => None,
        }
    }

    pub(crate) fn token_state(&self) -> String {
        match &self.token {
            MachineToken::Address => {
                "address only (no token: re-enroll with `vp machine token`)".into()
            }
            MachineToken::Revoked => "token revoked".into(),
            MachineToken::Pending { expires, .. } => {
                format!("enrollment pending until {}", fmt_utc(*expires))
            }
            MachineToken::Expired { .. } => "enrollment code expired".into(),
            MachineToken::Enrolled(_) => "token".into(),
            MachineToken::Invalid(_) => {
                "invalid credential (re-enroll with `vp machine token`)".into()
            }
        }
    }
}

#[derive(Clone)]
pub struct Rule {
    pub methods: Vec<String>,
    pub paths: Vec<String>,
}

#[derive(Clone)]
pub(crate) struct Grant {
    pub(crate) id: String,
    pub(crate) placeholder: String,
    pub(crate) secret: String,
    pub(crate) var: String,
    pub(crate) host: String,
    pub(crate) rules: Vec<Rule>,
    pub(crate) header: String,
    pub(crate) expires: u64,
    pub(crate) revoked: u64,
    pub(crate) machine: String,
    pub(crate) passthrough: bool,
    pub(crate) unsafe_name: bool,
    pub(crate) sigv4: bool,
    pub(crate) until: Vec<u64>,
    pub(crate) rate: u64,
    pub(crate) max_requests: u64,
}

#[derive(PartialEq)]
pub(crate) enum GrantStatus {
    Active,
    Revoked,
    Expired,
}

impl GrantStatus {
    pub(crate) fn name(&self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Revoked => "revoked",
            Self::Expired => "expired",
        }
    }
}

impl Grant {
    pub(crate) fn budget_key(&self) -> String {
        if self.rate == 0 && self.max_requests == 0 {
            String::new()
        } else {
            format!("{}:{}", self.id, sha256_hex(self.placeholder.as_bytes()))
        }
    }

    pub(crate) fn budget_yaml(&self, indent: &str) -> String {
        if self.rate == 0 && self.max_requests == 0 {
            String::new()
        } else {
            format!(
                "{indent}budget:\n{indent}  key: {}\n{indent}  rate: {}\n{indent}  max_requests: {}\n",
                q(&self.budget_key()),
                self.rate,
                self.max_requests
            )
        }
    }

    pub(crate) fn status(&self, now: u64) -> GrantStatus {
        if self.revoked != 0 {
            GrantStatus::Revoked
        } else if self.expires == 0 || self.expires > now {
            GrantStatus::Active
        } else {
            GrantStatus::Expired
        }
    }

    pub(crate) fn active(&self, now: u64) -> bool {
        self.status(now) == GrantStatus::Active
    }

    pub(crate) fn retained(&self, now: u64, retain: u64) -> bool {
        let ended = if self.revoked != 0 {
            self.revoked
        } else {
            self.expires
        };
        self.active(now) || ended.saturating_add(retain) > now
    }

    pub(crate) fn denial(&self) -> (&'static str, String) {
        let (reason, at) = if self.revoked != 0 {
            ("revoked", self.revoked)
        } else {
            ("expired", self.expires)
        };
        let ask = grant_link(&self.machine, &self.secret)
            .map_or("Ask the owner for a new grant.".into(), |l| {
                format!("Grant it again: {l}")
            });
        let msg = format!(
            "Credential {} (grant {}, machine {}) was {reason} at {}. {ask}",
            self.var,
            self.id,
            self.machine,
            fmt_utc(at)
        );
        (reason, msg)
    }

    pub(crate) fn paused_message(&self) -> String {
        format!(
            "Credential {} (grant {}, machine {}) is paused: the broker's proxy refused its config, so it refuses every credential until the owner fixes it (`vp apply` shows why).",
            self.var, self.id, self.machine
        )
    }

    pub(crate) fn outside_rules_message(&self) -> String {
        let ask = grant_link(&self.machine, &self.secret)
            .map_or(format!("If the task needs it, ask the owner for a grant of secret {} that covers this request.", self.secret), |_| ask::OUTSIDE_RULES.to_string());
        format!(
            "Credential {} (grant {}, machine {}) works only for {} at {}. This request is outside those rules, so the proxy refused it. {ask}",
            self.var,
            self.id,
            self.machine,
            list::plain_rules(self),
            self.host
        )
    }

    pub(crate) fn wrong_machine_message(&self) -> String {
        format!(
            "Credential {} (grant {}) is bound to machine {} and can't be used from this address or without that machine's token. Use it on machine {2} under `vp run`, or ask the owner to grant secret {} to this machine.",
            self.var, self.id, self.machine, self.secret
        )
    }
}

#[derive(Clone)]
pub(crate) struct Ctx {
    pub(crate) state: PathBuf,
    pub(crate) base: PathBuf,
    pub(crate) out: PathBuf,
    pub(crate) mgmt: String,
}

impl Ctx {
    pub(crate) fn from_env() -> Ctx {
        let var = |k: &str, d: &str| std::env::var(k).unwrap_or_else(|_| d.to_string());
        let state = PathBuf::from(var("VP_STATE", ".state"));
        let out = std::env::var("VP_OUT")
            .map(PathBuf::from)
            .unwrap_or_else(|_| state.join("iron-proxy.yaml"));
        Ctx {
            base: var("VP_BASE", "iron-proxy.base.yaml").into(),
            out,
            mgmt: var("VP_MGMT", "127.0.0.1:9092"),
            state,
        }
    }

    pub(crate) fn read_rows(&self, file: &str) -> Res<Vec<Vec<String>>> {
        let path = self.state.join(file);
        let text = match fs::read_to_string(&path) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(vec![]),
            Err(e) => return Err(format!("{}: {e}", path.display())),
        };
        Ok(text
            .lines()
            .filter(|l| !l.is_empty())
            .map(|l| l.split('\t').map(String::from).collect())
            .collect())
    }

    pub(crate) fn secrets(&self) -> Res<Vec<Secret>> {
        self.read_rows("secrets.tsv")?
            .into_iter()
            .map(|r| match r.as_slice() {
                [name, source] => Ok(Secret {
                    name: name.clone(),
                    source: source.clone(),
                }),
                _ => Err("secrets.tsv: malformed row".into()),
            })
            .collect()
    }

    pub(crate) fn grants(&self) -> Res<Vec<Grant>> {
        self.read_rows("grants.tsv")?
            .into_iter()
            .map(|r| match r.as_slice() {
                [
                    id,
                    ph,
                    secret,
                    _agent,
                    var,
                    host,
                    methods,
                    paths,
                    header,
                    expires,
                    rest @ ..,
                ] if rest.len() <= 10 => Ok(Grant {
                    id: id.clone(),
                    placeholder: ph.clone(),
                    secret: secret.clone(),
                    var: var.clone(),
                    host: host.clone(),
                    until: added_until(rest)?,
                    rules: decode_rules(methods, paths)
                        .and_then(|base| {
                            Some(
                                base.into_iter()
                                    .chain(match rest.get(5..8) {
                                        Some([t, m, p]) if !t.is_empty() => decode_rules(m, p)?,
                                        _ => vec![],
                                    })
                                    .collect(),
                            )
                        })
                        .ok_or("grants.tsv: bad rules")?,
                    header: header.clone(),
                    expires: expires.parse().map_err(|_| "grants.tsv: bad expiry")?,
                    revoked: rest
                        .first()
                        .map_or(Ok(0), |r| r.parse())
                        .map_err(|_| "grants.tsv: bad revoked")?,
                    machine: rest.get(1).cloned().unwrap_or_default(),
                    passthrough: rest.get(2).is_some_and(|m| m == "passthrough"),
                    unsafe_name: rest.get(4).is_some_and(|u| u == "unsafe-name"),
                    sigv4: rest.get(3).is_some_and(|p| p == "sigv4"),
                    rate: rest
                        .get(8)
                        .map_or(Ok(0), |v| v.parse())
                        .map_err(|_| "grants.tsv: bad rate")?,
                    max_requests: rest
                        .get(9)
                        .map_or(Ok(0), |v| v.parse())
                        .map_err(|_| "grants.tsv: bad max requests")?,
                }),
                _ => Err("grants.tsv: malformed row".into()),
            })
            .collect::<Res<Vec<Grant>>>()
            .map(|gs| revoke_replaced(gs.into_iter().map(drop_ended_rules).collect()))
    }

    pub(crate) fn machines(&self) -> Res<Vec<Machine>> {
        self.read_rows("machines.tsv")?
            .into_iter()
            .map(|r| match r.as_slice() {
                [name, ips, token @ ..] if token.len() <= 1 => Ok(Machine {
                    name: name.clone(),
                    ips: ips.split(',').map(String::from).collect(),
                    token: MachineToken::parse(token.first().map_or("", String::as_str), now()),
                }),
                _ => Err("machines.tsv: malformed row".into()),
            })
            .collect()
    }

    pub(crate) fn save_machines(&self, machines: &[Machine]) -> Res<()> {
        let body: String = machines
            .iter()
            .map(|m| {
                [m.name.clone(), m.ips.join(","), m.token.encoded()]
                    .join("\t")
                    .trim_end()
                    .to_string()
                    + "\n"
            })
            .collect();
        write_private(&self.state.join("machines.tsv"), &body)
    }

    pub(crate) fn caller(
        &self,
        peer: std::net::IpAddr,
        head: &str,
        enrolling: bool,
    ) -> Result<Vec<Machine>, Refusal> {
        if !enrolling && let Some(token) = presented_token(head).filter(|t| t.starts_with("vpr_")) {
            return session::caller(self, peer, &token).map(|(m, _)| vec![m]);
        }
        let machines = self.machines().map_err(|_| {
            Refusal::new(
                500,
                "broker_error",
                "broker: unreadable state; tell the owner",
            )
        })?;
        let presented = presented_token(head).map(|t| sha256_hex(t.as_bytes()));
        let presented = presented.as_deref();
        let now = now();
        let from = peer.to_string();
        let code = |m: &Machine| {
            m.enrollment()
                .is_some_and(|(h, exp)| Some(h) == presented && exp > now)
        };
        let held = |m: &Machine| {
            presented.is_some()
                && (m.token_hash() == presented || m.enrollment().map(|e| e.0) == presented)
        };
        let (here, elsewhere): (Vec<Machine>, Vec<Machine>) = machines.into_iter().partition(|m| {
            if m.any_address() {
                held(m)
            } else {
                m.ips.iter().any(|ip| catalog::ip_matches(ip, peer))
            }
        });
        let mine = |m: &Machine| {
            m.token == MachineToken::Address
                || (presented.is_some() && m.token_hash() == presented)
                || (enrolling && code(m))
        };
        if here.iter().any(mine) {
            return Ok(here.into_iter().filter(mine).collect());
        }
        if let Some(m) = elsewhere.iter().find(|m| {
            presented.is_some()
                && (m.token_hash() == presented || m.enrollment().map(|e| e.0) == presented)
        }) {
            let msg = format!(
                "{peer} is not an address of machine {}, whose credential this is; it works only from that machine's addresses. Run this on machine {0}, or ask the owner to register this machine with `vp machine add`.",
                m.name
            );
            return Err(Refusal::new(403, "credential_wrong_machine", msg)
                .with("machine", &m.name)
                .with("from", &from));
        }
        let Some(m) = here.first() else {
            if elsewhere.iter().any(Machine::any_address)
                && matches!(endpoint::tls_config(), Ok(Some(_)))
            {
                let (code, sent) = if presented.is_none() {
                    ("no_token", "no machine token")
                } else {
                    ("bad_token", "a machine token the broker doesn't know")
                };
                let msg = format!(
                    "{peer} sent {sent}. This broker knows machines by their token alone: `vp` reads it from $VP_TOKEN, $VP_TOKEN_FILE or ~/.config/vp/token. Ask the owner for this machine's token (`vp machine token NAME --write FILE` on the broker)."
                );
                return Err(Refusal::new(401, code, msg).with("from", &from));
            }
            let msg = format!(
                "{peer} is not a registered machine. On the broker, run `vp machine add <name> {peer}` (or `vp machine import` for tag:agent nodes), then try again. Ask the owner to do that."
            );
            return Err(Refusal::new(403, "not_registered", msg).with("from", &from));
        };
        let reenroll = format!("the owner re-enrolls it with `vp machine token {}`", m.name);
        let refuse = |status, code, msg: String| {
            Err(Refusal::new(status, code, msg)
                .with("machine", &m.name)
                .with("from", &from))
        };
        let why = match m.enrollment() {
            _ if m.token == MachineToken::Revoked => return refuse(403, "token_revoked", format!("machine {}'s token was revoked; {reenroll}. Ask the owner whether it should be.", m.name)),
            Some((h, exp)) if Some(h) == presented && exp <= now => "an enrollment code that expired".to_string(),
            Some((h, _)) if Some(h) == presented => "its enrollment code, which only enrolls: run `vp enroll CODE` (the installer does)".to_string(),
            Some(_) if presented.is_none() => "no token, and it is not enrolled yet: run the installer or `vp enroll` with its code".to_string(),
            _ if presented.is_some() => "a wrong token, or a code that was already used".to_string(),
            _ => "no token. `vp` reads it from $VP_TOKEN, $VP_TOKEN_FILE or ~/.config/vp/token (`vp enroll` writes it)".to_string(),
        };
        let code = if presented.is_none() {
            "no_token"
        } else {
            "bad_token"
        };
        refuse(
            401,
            code,
            format!(
                "{peer} is machine {}, but the request carried {why}. If the token is lost, {reenroll}.",
                m.name
            ),
        )
    }

    pub(crate) fn allowed(&self) -> Res<Vec<String>> {
        Ok(self
            .read_rows("allowed.tsv")?
            .into_iter()
            .filter_map(|r| r.into_iter().next())
            .collect())
    }

    pub(crate) fn save_allowed(&self, hosts: &[String]) -> Res<()> {
        write_private(
            &self.state.join("allowed.tsv"),
            &hosts.iter().map(|h| format!("{h}\n")).collect::<String>(),
        )
    }

    pub(crate) fn save_secrets(&self, secrets: &[Secret]) -> Res<()> {
        let body: String = secrets
            .iter()
            .map(|s| format!("{}\t{}\n", s.name, s.source))
            .collect();
        write_private(&self.state.join("secrets.tsv"), &body)
    }

    pub(crate) fn save_grants(&self, grants: &[Grant]) -> Res<()> {
        let deadlines = endpoint::leave_deadlines(self)?;
        let body: String = grants
            .iter()
            .map(|g| {
                let deadline = deadlines
                    .iter()
                    .find(|(m, _)| *m == g.machine)
                    .map(|(_, t)| *t);
                let cap = |t: u64| deadline.map_or(t, |d| if t == 0 { d } else { t.min(d) });
                let until = |i: usize| g.until.get(i).copied().unwrap_or(0);
                let until = |i: usize| match until(i) {
                    0 => 0,
                    t => cap(t),
                };
                let expires = if g.revoked == 0 {
                    cap(g.expires)
                } else {
                    g.expires
                };
                let (base, added): (Vec<_>, Vec<_>) = g
                    .rules
                    .iter()
                    .enumerate()
                    .partition(|(i, _)| until(*i) == 0);
                let rules =
                    |v: &[(usize, &Rule)]| v.iter().map(|(_, r)| (*r).clone()).collect::<Vec<_>>();
                let (methods, paths) = encode_rules(&rules(&base));
                let placement = if g.sigv4 { "sigv4" } else { "header" };
                let mut row = [
                    &g.id,
                    &g.placeholder,
                    &g.secret,
                    &String::new(),
                    &g.var,
                    &g.host,
                    &methods,
                    &paths,
                    &g.header,
                    &expires.to_string(),
                    &g.revoked.to_string(),
                    &g.machine,
                    &mode_name(g).to_string(),
                    &placement.to_string(),
                ]
                .map(|s| s.as_str())
                .join("\t");
                if g.unsafe_name || !added.is_empty() || g.rate != 0 || g.max_requests != 0 {
                    row += if g.unsafe_name { "\tunsafe-name" } else { "\t" };
                }
                if !added.is_empty() {
                    let (m, p) = encode_rules(&rules(&added));
                    row += &format!(
                        "\t{}\t{m}\t{p}",
                        added
                            .iter()
                            .map(|(i, _)| until(*i).to_string())
                            .collect::<Vec<_>>()
                            .join(",")
                    );
                } else if g.rate != 0 || g.max_requests != 0 {
                    row += "\t\t\t";
                }
                if g.rate != 0 || g.max_requests != 0 {
                    row += &format!("\t{}\t{}", g.rate, g.max_requests);
                }
                row + "\n"
            })
            .collect();
        write_private(&self.state.join("grants.tsv"), &body)
    }

    pub(crate) fn retain(&self) -> Res<u64> {
        parse_ttl(&std::env::var("VP_RETAIN").unwrap_or_else(|_| DEFAULT_RETAIN.into()))
            .map_err(|e| format!("VP_RETAIN: {e}"))
    }

    pub(crate) fn save_pruned(
        &self,
        grants: Vec<Grant>,
        retain: u64,
        ahead: &[String],
    ) -> Res<usize> {
        let now = now();
        self.record_issued(&grants)?;
        audit::append(self, ahead)?;
        let (kept, dropped): (Vec<Grant>, Vec<Grant>) =
            grants.into_iter().partition(|g| g.retained(now, retain));
        audit::record_revoked(self, &dropped)?;
        self.save_grants(&kept)?;
        if let Err(e) = audit::record_revoked(self, &kept) {
            let reload = self
                .apply(true)
                .err()
                .map(|r| format!("\n{r}"))
                .unwrap_or_default();
            return Err(format!(
                "the change is saved, but its revoked record was not appended: {e}; the next grant write retries it{reload}"
            ));
        }
        Ok(dropped.len())
    }

    pub(crate) fn issued(&self, grants: &[Grant]) -> Res<BTreeSet<String>> {
        let path = self.state.join(ISSUED);
        let text = match fs::read_to_string(&path) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
            Err(e) => return Err(format!("{}: {e}", path.display())),
        };
        let held = grants
            .iter()
            .filter(|g| !g.placeholder.is_empty())
            .map(|g| sha256_hex(g.placeholder.as_bytes()));
        Ok(text
            .lines()
            .map(String::from)
            .chain(held)
            .chain(audit::issued_hashes(self)?)
            .collect())
    }

    pub(crate) fn record_issued(&self, grants: &[Grant]) -> Res<()> {
        self.record_hashes(
            grants
                .iter()
                .filter(|g| !g.placeholder.is_empty())
                .map(|g| sha256_hex(g.placeholder.as_bytes())),
        )
    }

    pub(crate) fn record_hashes(&self, hashes: impl IntoIterator<Item = String>) -> Res<()> {
        let path = self.state.join(ISSUED);
        let known = fs::read_to_string(&path).unwrap_or_default();
        let known: BTreeSet<&str> = known.lines().collect();
        let new: BTreeSet<String> = hashes
            .into_iter()
            .filter(|h| !known.contains(h.as_str()))
            .collect();
        if new.is_empty() {
            return Ok(());
        }
        append_private(
            &path,
            &new.into_iter().map(|h| h + "\n").collect::<String>(),
        )
    }

    pub(crate) fn lock(&self) -> Res<fs::File> {
        let path = self.state.join(".lock");
        let err = |e: std::io::Error| format!("{}: {e}", path.display());
        fs::create_dir_all(&self.state).map_err(err)?;
        let f = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(&path)
            .map_err(err)?;
        f.lock().map_err(err)?;
        Ok(f)
    }

    pub(crate) fn token(&self) -> Res<String> {
        if let Ok(t) = std::env::var("IRON_MANAGEMENT_API_KEY") {
            return Ok(t);
        }
        let path = self.state.join("mgmt-token");
        fs::read_to_string(&path)
            .map(|t| t.trim().to_string())
            .map_err(|e| format!("{}: {e}", path.display()))
    }

    pub(crate) fn reload_pending(&self) -> bool {
        self.state.join(RELOAD_PENDING).exists()
    }

    pub(crate) fn rendered_ids(&self) -> Res<BTreeSet<(String, bool)>> {
        let (now, retain) = (now(), self.retain()?);
        let grants = self
            .grants()?
            .into_iter()
            .filter(|g| g.retained(now, retain))
            .flat_map(|g| {
                [
                    (g.id.clone(), g.active(now)),
                    (format!("rules {} {}", g.id, g.rules.len()), true),
                ]
            });
        let machines = self.machines()?.into_iter().map(|m| {
            (
                format!(
                    "machine {} {} {}",
                    m.name,
                    m.ips.join(","),
                    m.token.encoded()
                ),
                true,
            )
        });
        Ok(grants.chain(machines).collect())
    }
}

pub(crate) const ISSUED: &str = "placeholders.issued";

pub(crate) const RELOAD_PENDING: &str = "reload.pending";

pub(crate) const DEFAULT_RETAIN: &str = "7d";

pub(crate) fn mode_name(g: &Grant) -> &'static str {
    if g.passthrough {
        "passthrough"
    } else {
        "proxy"
    }
}

pub fn encode_rules(rules: &[Rule]) -> (String, String) {
    let col = |f: fn(&Rule) -> &Vec<String>| {
        rules
            .iter()
            .map(|r| f(r).join(","))
            .collect::<Vec<_>>()
            .join(";")
    };
    (col(|r| &r.methods), col(|r| &r.paths))
}

pub fn decode_rules(methods: &str, paths: &str) -> Option<Vec<Rule>> {
    let list = |s: &str| {
        if s.is_empty() {
            vec![]
        } else {
            s.split(',').map(String::from).collect()
        }
    };
    let (m, p): (Vec<&str>, Vec<&str>) = (methods.split(';').collect(), paths.split(';').collect());
    (m.len() == p.len()).then(|| {
        m.iter()
            .zip(&p)
            .map(|(m, p)| Rule {
                methods: list(m),
                paths: list(p),
            })
            .collect()
    })
}

pub fn fmt_rules(rules: &[Rule]) -> String {
    let or_any = |v: &[String]| {
        if v.is_empty() {
            "*".to_string()
        } else {
            v.join(",")
        }
    };
    rules
        .iter()
        .map(|r| format!("{} {}", or_any(&r.methods), or_any(&r.paths)))
        .collect::<Vec<_>>()
        .join("; ")
}

pub(crate) fn grant_link(machine: &str, secret: &str) -> Option<String> {
    let ui = std::env::var("VP_UI_URL").ok().filter(|u| !u.is_empty())?;
    let enc = |s: &str| {
        s.bytes()
            .map(|b| {
                if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
                    (b as char).to_string()
                } else {
                    format!("%{b:02X}")
                }
            })
            .collect::<String>()
    };
    let secret = if secret.is_empty() {
        String::new()
    } else {
        format!("&secret={}", enc(secret))
    };
    Some(format!(
        "{}/grant?machine={}{secret}",
        ui.trim_end_matches('/'),
        enc(machine)
    ))
}

pub(crate) fn machine_ips(ips: &str) -> Res<Vec<String>> {
    let ips: Vec<String> = if ips == "any" {
        vec!["0.0.0.0/0".into(), "::/0".into()]
    } else {
        ips.split(',').map(str::trim).map(String::from).collect()
    };
    for ip in &ips {
        let (addr, len) = ip.split_once('/').unwrap_or((ip, ""));
        let addr: std::net::IpAddr = addr.parse().map_err(|_| format!("invalid IP {ip:?}"))?;
        let max = if addr.is_ipv4() { 32 } else { 128 };
        if !len.is_empty() && !len.parse::<u8>().is_ok_and(|l| l <= max) {
            return Err(format!("invalid CIDR {ip:?}"));
        }
    }
    Ok(ips)
}

pub(crate) fn add_secret(ctx: &Ctx, name: &str, source: &str) -> Res<String> {
    let (name, source) = (clean("name", name)?, clean("source", source)?);
    let source = if source.starts_with("op://") {
        format!("op:{source}")
    } else {
        source
    };
    oauth::refuse_connection(ctx, &name)?;
    if signing::is_source(&source)
        && ctx
            .grants()?
            .iter()
            .any(|g| g.secret == name && g.active(now()) && (g.passthrough || g.sigv4))
    {
        return Err("revoke passthrough and SigV4 grants before using a signing source".into());
    }
    if matches!(
        signing::credential_source(&source).split_once(':'),
        Some(("file" | "env", _))
    ) {
        return Err(format!(
            "{source}: vp hands out keys from a password manager only. Save the key in one (1Password, Bitwarden Secrets Manager, Vault or OpenBao, AWS Secrets Manager), then add its reference: vp secret add {name} op:op://vault/item/field"
        ));
    }
    match store::of_source(&source) {
        Some((store, r)) => store.check_reference(r)?,
        None => {
            let stores: Vec<String> = store::all()
                .iter()
                .map(|s| format!("{}:REF ({})", s.scheme(), s.name()))
                .collect();
            return Err(format!(
                "unsupported source {source}: use {}",
                stores.join(", ")
            ));
        }
    }
    oauth::refuse_owned_field(ctx, &name, signing::credential_source(&source))?;
    let mut secrets = ctx.secrets()?;
    let replaced = secrets
        .iter()
        .find(|s| {
            s.name == name
                && signing::credential_source(&s.source) != signing::credential_source(&source)
        })
        .map(|s| s.source.clone());
    secrets.retain(|s| s.name != name);
    secrets.push(Secret {
        name: name.clone(),
        source,
    });
    ctx.save_secrets(&secrets)?;
    store::unmark(ctx, &name)?;
    if let Some(old) = replaced {
        secret::forget(ctx, &name, signing::credential_source(&old))?;
    }
    Ok(name)
}

pub(crate) fn follow_entry(ctx: &Ctx, secret: &str) -> Res<Vec<String>> {
    let known = ctx.secrets()?;
    let Some(new) = known.iter().find(|s| s.name == secret) else {
        return Ok(vec![]);
    };
    let entry = store::entry_of(&new.source);
    let siblings: Vec<String> = known
        .iter()
        .filter(|s| s.name != secret && store::entry_of(&s.source) == entry)
        .map(|s| s.name.clone())
        .collect();
    if siblings.is_empty() {
        return Ok(vec![]);
    }
    let mut out = groups::follow_entry(ctx, secret, &siblings)?;
    let now = now();
    let mut grants = ctx.grants()?;
    let var = secret.to_uppercase().replace('-', "_");
    let (mut rows, mut done): (Vec<String>, Vec<String>) = (vec![], vec![]);
    let templates: Vec<Grant> = grants
        .iter()
        .filter(|g| g.active(now) && siblings.contains(&g.secret) && !g.sigv4)
        .cloned()
        .collect();
    for t in templates {
        if done.contains(&t.machine)
            || grants
                .iter()
                .any(|g| g.active(now) && g.machine == t.machine && g.secret == secret)
        {
            continue;
        }
        done.push(t.machine.clone());
        if grants
            .iter()
            .any(|g| g.active(now) && g.machine == t.machine && g.var == var)
        {
            out.push(format!(
                "{} holds {}, but already has a grant setting {var}, so it doesn't get {secret}; grant it on its own",
                t.machine, t.secret
            ));
            continue;
        }
        let mut flags = vec![
            "--machine".to_string(),
            t.machine.clone(),
            "--var".into(),
            var.clone(),
        ];
        if t.passthrough {
            flags.extend(["--mode".into(), "passthrough".into()]);
        } else {
            flags.extend([
                "--host".into(),
                t.host.clone(),
                "--header".into(),
                t.header.clone(),
            ]);
        }
        if t.expires > 0 {
            flags.extend([
                "--ttl".into(),
                format!("{}s", t.expires.saturating_sub(now).max(1)),
            ]);
        }
        let flags: Vec<&str> = flags.iter().map(String::as_str).collect();
        let rules = (!t.passthrough).then(|| t.rules.clone());
        match add_grant(ctx, &mut grants, secret, &flags, rules, None) {
            Ok((g, _)) => {
                rows.push(audit::row("issued", &g));
                out.push(format!(
                    "grant {} created: secret {secret} as {} for {} on {}, which holds {} from the same entry",
                    g.id, g.var, g.host, g.machine, t.secret
                ));
            }
            Err(e) => out.push(format!(
                "{} holds {}, but can't get {secret}: {}",
                t.machine,
                t.secret,
                e.lines().next().unwrap_or("")
            )),
        }
    }
    if !rows.is_empty() {
        ctx.save_pruned(grants, ctx.retain()?, &rows)?;
    }
    Ok(out)
}

pub(crate) fn grant(ctx: &Ctx, secret: &str, rest: &[&str]) -> Res<(Grant, Option<String>)> {
    grant_with(ctx, secret, rest, None, None)
}

pub(crate) fn grant_with(
    ctx: &Ctx,
    secret: &str,
    rest: &[&str],
    given: Option<Vec<Rule>>,
    id: Option<String>,
) -> Res<(Grant, Option<String>)> {
    let mut grants = ctx.grants()?;
    let made = add_grant(ctx, &mut grants, secret, rest, given, id)?;
    ctx.save_pruned(grants, ctx.retain()?, &[audit::row("issued", &made.0)])?;
    Ok(made)
}

pub(crate) fn grant_secrets(
    ctx: &Ctx,
    secrets: &[&str],
    rest: &[&str],
) -> Res<Vec<(Grant, Option<String>)>> {
    let mut picked: Vec<&str> = vec![];
    for s in secrets {
        if !picked.contains(s) {
            picked.push(s);
        }
    }
    let several = picked.len() > 1;
    if several && rest.iter().any(|f| matches!(*f, "--var" | "--placeholder")) {
        return Err("--var and --placeholder name one grant's variable and placeholder: grant several secrets without them, and each gets its own variable, the secret's name in capitals".into());
    }
    let infer = !rest.iter().any(|f| matches!(*f, "--host" | "--provider"))
        && !rest.windows(2).any(|w| w == ["--mode", "passthrough"]);
    let known = ctx.secrets()?;
    let mut websites: Vec<(String, Option<String>)> = vec![];
    let mut grants = ctx.grants()?;
    let (mut made, mut rows) = (vec![], vec![]);
    for secret in picked {
        let mut flags: Vec<String> = rest.iter().map(|f| f.to_string()).collect();
        if several {
            flags.extend(["--var".into(), secret.to_uppercase().replace('-', "_")]);
        }
        if infer && let Some(host) = item_website(&known, secret, &mut websites) {
            flags.extend(["--host".into(), host]);
        }
        let flags: Vec<&str> = flags.iter().map(String::as_str).collect();
        let (g, replaces) = add_grant(ctx, &mut grants, secret, &flags, None, None)
            .map_err(|e| if several { format!("{secret}: {e}") } else { e })?;
        rows.push(audit::row("issued", &g));
        made.push((g, replaces));
    }
    ctx.save_pruned(grants, ctx.retain()?, &rows)?;
    Ok(made)
}

pub(crate) fn item_website(
    known: &[Secret],
    secret: &str,
    seen: &mut Vec<(String, Option<String>)>,
) -> Option<String> {
    let s = known.iter().find(|s| s.name == secret)?;
    let (st, item) = store::item_of(&s.source)?;
    let key = store::source(st, item);
    if let Some((_, host)) = seen.iter().find(|(k, _)| *k == key) {
        return host.clone();
    }
    let host = st
        .website(item)
        .ok()
        .flatten()
        .and_then(|url| website_host(&url));
    seen.push((key, host.clone()));
    host
}

pub(crate) fn website_host(url: &str) -> Option<String> {
    let url = url.trim();
    let rest = match url.split_once("://") {
        Some((scheme, rest))
            if scheme.eq_ignore_ascii_case("https") || scheme.eq_ignore_ascii_case("http") =>
        {
            rest
        }
        Some(_) => return None,
        None => url,
    };
    let authority = rest.split(['/', '?', '#']).next()?;
    let host = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    let host = host
        .strip_suffix(":443")
        .unwrap_or(host)
        .to_ascii_lowercase();
    (!host.is_empty() && !openapi::internal(&host) && clean("host", &host).is_ok()).then_some(host)
}

pub(crate) fn website_of(ctx: &Ctx, secret: &str) -> Res<Option<String>> {
    Ok(item_website(&ctx.secrets()?, secret, &mut vec![]))
}

pub(crate) fn add_grant(
    ctx: &Ctx,
    grants: &mut Vec<Grant>,
    secret: &str,
    rest: &[&str],
    given: Option<Vec<Rule>>,
    id: Option<String>,
) -> Res<(Grant, Option<String>)> {
    let Some(found) = ctx.secrets()?.into_iter().find(|s| s.name == secret) else {
        return Err(format!(
            "unknown secret {secret}; add it with `vp secret add`"
        ));
    };
    if let Some(note) = crate::store::missing_note(ctx, secret) {
        return Err(note);
    }
    oauth::refuse_owned_field(ctx, secret, signing::credential_source(&found.source))?;
    let mut machine = None;
    let (mut host, mut var, mut header, mut ttl, mut placeholder) = (None, None, None, None, None);
    let (mut passthrough, mut read_only, mut provider, mut unsafe_name) =
        (false, false, None, false);
    let (mut methods, mut paths) = (vec![], vec![]);
    let (mut rate, mut max_requests) = (0, 0);
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        if *flag == "--read-only" {
            read_only = true;
            continue;
        }
        if *flag == "--unsafe-passthrough-name" {
            unsafe_name = true;
            continue;
        }
        let val = it.next().ok_or(format!("{flag} needs a value"))?;
        match *flag {
            "--provider" => provider = Some(presets::find(&ctx.state, val)?),
            "--machine" => machine = Some(clean("machine", val)?),
            "--host" => host = Some(clean("host", val)?),
            "--var" => var = Some(clean("var", val)?),
            "--header" => header = Some(clean("header", val)?),
            "--method" => methods.push(clean("method", &val.to_uppercase())?),
            "--path" => paths.push(clean("path", val)?),
            "--ttl" => ttl = Some(parse_ttl(val)?),
            "--rate" => {
                rate = positive_limit(
                    val.strip_suffix("/min")
                        .ok_or("--rate: use N/min with a positive integer N")?,
                )?
            }
            "--max-requests" => max_requests = positive_limit(val)?,
            "--placeholder" => placeholder = Some(clean("placeholder", val)?),
            "--mode" => {
                passthrough = match *val {
                    "proxy" => false,
                    "passthrough" => true,
                    _ => return Err(format!("bad --mode {val}: use proxy or passthrough")),
                }
            }
            _ => return Err(format!("unknown flag {flag}\n{USAGE}")),
        }
    }
    if passthrough && (rate != 0 || max_requests != 0) {
        return Err("--rate and --max-requests are for proxied grants, not passthrough".into());
    }
    if passthrough
        && (host.is_some()
            || header.is_some()
            || !methods.is_empty()
            || !paths.is_empty()
            || provider.is_some()
            || read_only)
    {
        return Err("--host, --method, --path, --header, --provider and --read-only are for proxied grants, not passthrough".into());
    }
    if read_only && !methods.is_empty() {
        return Err(
            "--read-only sets the methods (GET, HEAD); drop --method or --read-only".into(),
        );
    }
    let sigv4 = provider.is_some_and(|p| p.sigv4);
    if signing::is_source(&found.source) && (passthrough || sigv4) {
        return Err(
            "signing sources require a proxied header grant, never passthrough or SigV4".into(),
        );
    }
    if let Some(p) = provider.filter(|p| matches!(p.name, "gcp" | "azure" | "github-app"))
        && !found.source.starts_with(&format!("{}:", p.name))
    {
        return Err(format!(
            "the {} preset requires a {}: signing source",
            p.name, p.name
        ));
    }
    if sigv4 && header.is_some() {
        return Err("--header: AWS grants are SigV4-signed, not swapped in a header".into());
    }
    let read = || vec!["GET".to_string(), "HEAD".to_string()];
    let rules = match (given, provider) {
        (Some(r), _) => r,
        (None, Some(p)) => p.rules(methods, paths, read_only)?,
        (None, None) => vec![Rule {
            methods: if read_only { read() } else { methods },
            paths,
        }],
    };
    let host = if passthrough {
        Some(String::new())
    } else {
        host.or_else(|| provider.and_then(|p| p.host).map(String::from))
    };
    let (Some(machine), Some(host)) = (machine, host) else {
        let hint = if provider.is_some() {
            " (this provider has no default host: name the service endpoint, such as s3.us-east-1.amazonaws.com)"
        } else {
            " (or --provider; a password-manager item's website names the host when it has one)"
        };
        return Err(format!("--machine and --host are required{hint}\n{USAGE}"));
    };
    if let Some(bound) = oauth::resource_host(ctx, secret)? {
        let (_, h, _) = split_host(&host);
        if passthrough || !h.eq_ignore_ascii_case(&bound) {
            return Err(format!(
                "{secret}'s token is limited to {bound} (vp connect oauth2 --resource): grant it with --host {bound}"
            ));
        }
    }
    if !ctx.machines()?.iter().any(|m| m.name == machine) {
        return Err(format!(
            "unknown machine {machine}; add it with `vp machine add`"
        ));
    }
    if sigv4 {
        let s = ctx
            .secrets()?
            .into_iter()
            .find(|s| s.name == secret)
            .expect("checked above");
        if source_yaml(&s, "")?.contains("json_key:") {
            return Err(format!(
                "secret {secret} picks one field ({}); an AWS key grant needs the whole JSON secret with AccessKeyId and SecretAccessKey: add it without the field (vault:MOUNT/PATH, aws:SECRET_ID) or from a file",
                s.source
            ));
        }
    }
    let var = match var.or(provider.map(|p| p.var.to_string())) {
        Some(v) => vp_machine::var_problem(&v).map_or(Ok(v), Err)?,
        None => {
            let v = secret.to_uppercase().replace('-', "_");
            if let Some(problem) = vp_machine::var_problem(&v) {
                return Err(format!(
                    "secret {secret} names no usable variable ({problem}); name one with --var"
                ));
            }
            v
        }
    };
    if unsafe_name && !passthrough {
        return Err("--unsafe-passthrough-name is for passthrough grants: a proxied grant puts only a placeholder in its variable".into());
    }
    if passthrough
        && !unsafe_name
        && let Some(problem) = vp_machine::passthrough_problem(&var)
    {
        return Err(problem);
    }
    let issued = ctx.issued(grants)?;
    let placeholder =
        match placeholder {
            Some(_) if passthrough => return Err(
                "--placeholder: a passthrough grant hands out the real value, not a placeholder"
                    .into(),
            ),
            None if passthrough => String::new(),
            Some(p) => placeholder_problem(&p, sigv4, grants, &issued).map_or(Ok(p), Err)?,
            None => loop {
                let p = new_placeholder(sigv4)?;
                if placeholder_problem(&p, sigv4, grants, &issued).is_none() {
                    break p;
                }
            },
        };
    let g = Grant {
        id: match id {
            Some(id) => id,
            None => random_hex(4)?,
        },
        placeholder,
        secret: secret.to_string(),
        var,
        host,
        rules,
        header: header
            .or(provider.map(|p| p.header.to_string()))
            .unwrap_or_else(|| "Authorization".into()),
        expires: ttl.map_or(0, |t| now() + t),
        revoked: 0,
        machine,
        passthrough,
        sigv4,
        unsafe_name,
        until: vec![],
        rate,
        max_requests,
    };
    let now_ = now();
    let mut replaces = None;
    for o in grants
        .iter_mut()
        .filter(|o| o.active(now_) && o.machine == g.machine && o.var == g.var)
    {
        o.revoked = now_;
        replaces = Some(o.id.clone());
    }
    grants.push(g.clone());
    Ok((g, replaces))
}

pub(crate) fn added_until(rest: &[String]) -> Res<Vec<u64>> {
    let Some([until, methods, _]) = rest.get(5..8) else {
        return Ok(vec![]);
    };
    if until.is_empty() {
        return Ok(vec![]);
    }
    let added: Vec<u64> = until
        .split(',')
        .map(|t| {
            t.parse()
                .map_err(|_| "grants.tsv: bad rule expiry".to_string())
        })
        .collect::<Res<_>>()?;
    if added.len() != methods.split(';').count() || added.contains(&0) {
        return Err("grants.tsv: bad rule expiry".into());
    }
    Ok(added)
}

pub(crate) fn positive_limit(value: &str) -> Res<u64> {
    value
        .parse()
        .ok()
        .filter(|n| *n > 0 && value.bytes().all(|b| b.is_ascii_digit()))
        .ok_or("request limit: expected a positive integer fitting u64".into())
}

pub(crate) fn drop_ended_rules(mut g: Grant) -> Grant {
    if g.until.is_empty() {
        return g;
    }
    let now = now();
    let base = g.rules.len() - g.until.len();
    let mut until = vec![0; base];
    until.extend(g.until.iter().copied());
    let kept: Vec<(Rule, u64)> = g
        .rules
        .into_iter()
        .zip(until)
        .filter(|(_, t)| *t == 0 || *t > now)
        .collect();
    g.until = kept.iter().map(|(_, t)| *t).collect();
    g.rules = kept.into_iter().map(|(r, _)| r).collect();
    g
}

pub(crate) fn revoke_replaced(mut grants: Vec<Grant>) -> Vec<Grant> {
    let now = now();
    for i in 0..grants.len() {
        let (g, later) = grants[i..].split_first_mut().expect("in range");
        if g.active(now)
            && later
                .iter()
                .any(|n| n.machine == g.machine && n.var == g.var)
        {
            g.revoked = now;
        }
    }
    grants
}

pub(crate) fn placeholder_problem(
    p: &str,
    sigv4: bool,
    grants: &[Grant],
    issued: &BTreeSet<String>,
) -> Option<String> {
    let (body, bits, shape) = if sigv4 {
        let body = p.strip_prefix("AKIAVP").filter(|b| {
            b.len() == 14
                && b.bytes()
                    .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit())
        });
        (
            body,
            70.0,
            "an AWS grant's placeholder is AKIAVP and 14 characters of A-Z 0-9, shaped like an access key ID",
        )
    } else {
        let body = p.strip_prefix("ph_").filter(|b| {
            (24..=128).contains(&b.len())
                && b.bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
        });
        (
            body,
            96.0,
            "a placeholder is ph_ and 24 to 128 characters of A-Z a-z 0-9 _ -",
        )
    };
    let Some(body) = body else {
        return Some(format!("invalid --placeholder: {shape}"));
    };
    if body.starts_with("withheld_") {
        return Some(
            "invalid --placeholder: ph_withheld_ is what vp run hands out for withheld variables"
                .into(),
        );
    }
    let classes = [
        (u8::is_ascii_lowercase as fn(&u8) -> bool, 26.0),
        (u8::is_ascii_uppercase, 26.0),
        (u8::is_ascii_digit, 10.0),
        (|c| !c.is_ascii_alphanumeric(), 2.0),
    ];
    let alphabet: f64 = classes
        .iter()
        .filter(|(is, _)| body.bytes().any(|c| is(&c)))
        .map(|(_, n)| n)
        .sum();
    let counts = body.bytes().fold([0usize; 256], |mut n, c| {
        n[c as usize] += 1;
        n
    });
    let distinct = counts.iter().filter(|n| **n > 0).count();
    if body.len() as f64 * alphabet.log2() < bits
        || distinct < 8
        || counts.iter().any(|n| n * 3 > body.len())
    {
        return Some("--placeholder is too easy to guess: use more characters, mixed, few repeated (or leave it out for a random one)".into());
    }
    const LOOKALIKES: &[&str] = &[
        "sk_live",
        "sk_test",
        "rk_live",
        "rk_test",
        "pk_live",
        "sk-",
        "ghp_",
        "gho_",
        "ghs_",
        "ghu_",
        "ghr_",
        "github_pat",
        "xoxb-",
        "xoxp-",
        "xoxa-",
        "glpat-",
        "AKIA",
        "ASIA",
        "AIza",
        "npm_",
        "vpm_",
        "vpe_",
    ];
    if let Some(l) = LOOKALIKES.iter().find(|l| body.contains(*l)) {
        return Some(format!(
            "invalid --placeholder: it holds {l}, which reads as a real credential's prefix"
        ));
    }
    if issued.contains(&sha256_hex(p.as_bytes())) {
        return Some(format!(
            "placeholder {p} was already issued; placeholders are never reused"
        ));
    }
    if let Some(g) = grants.iter().find(|g| {
        !g.placeholder.is_empty() && (g.placeholder.contains(p) || p.contains(&g.placeholder))
    }) {
        return Some(format!(
            "--placeholder overlaps grant {}'s placeholder: the proxy finds placeholders by substring, so neither may contain the other",
            g.id
        ));
    }
    None
}

pub(crate) fn new_placeholder(sigv4: bool) -> Res<String> {
    if !sigv4 {
        return Ok(format!("ph_{}", random_hex(12)?));
    }
    const A: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    let mut out = String::from("AKIAVP");
    while out.len() < 20 {
        let hex = random_hex(16)?;
        for b in (0..hex.len())
            .step_by(2)
            .filter_map(|i| u8::from_str_radix(&hex[i..i + 2], 16).ok())
            .filter(|b| *b < 252)
        {
            if out.len() < 20 {
                out.push(A[b as usize % 36] as char);
            }
        }
    }
    Ok(out)
}

pub(crate) fn revoke(ctx: &Ctx, matches: impl Fn(&Grant) -> bool) -> Res<usize> {
    let removed = revoke_matching(ctx, matches)?;
    if removed == 0 {
        return Err("no matching active grant".into());
    }
    ctx.apply(true)?;
    Ok(removed)
}

pub(crate) fn revoke_machine(ctx: &Ctx, name: &str) -> Res<(usize, bool)> {
    let mut machines = ctx.machines()?;
    let cut = match machines.iter_mut().find(|m| m.name == name) {
        Some(m) if m.token != MachineToken::Revoked => {
            m.token = MachineToken::Revoked;
            true
        }
        _ => false,
    };
    if cut {
        ctx.save_machines(&machines)?;
        ask::forget(ctx, name)?;
        eprintln!("vp: machine {name}: token revoked");
    }
    let n = revoke_matching(ctx, |g| g.machine == name)?;
    endpoint::forget_leave_deadline(ctx, name)?;
    groups::forget_machine(ctx, name)?;
    if n == 0 && !cut {
        return Err("no matching active grant or machine token".into());
    }
    ctx.apply(true)?;
    Ok((n, cut))
}

pub(crate) fn remove_machine(ctx: &Ctx, name: &str) -> Res<()> {
    let mut machines = ctx.machines()?;
    let before = machines.len();
    machines.retain(|m| m.name != name);
    if machines.len() == before {
        return Err(format!("unknown machine {name}"));
    }
    forget_removed_machine(ctx, name)?;
    ctx.save_machines(&machines)
}

pub(crate) fn forget_removed_machine(ctx: &Ctx, name: &str) -> Res<()> {
    revoke_matching(ctx, |g| g.machine == name)?;
    list::removed(ctx, name)?;
    let mut installs = endpoint::installs(ctx)?;
    installs.retain(|(n, _)| n != name);
    endpoint::save_installs(ctx, &installs)?;
    endpoint::forget_leave_deadline(ctx, name)?;
    groups::forget_machine(ctx, name)?;
    ask::forget(ctx, name)
}

pub(crate) fn revoke_matching(ctx: &Ctx, matches: impl Fn(&Grant) -> bool) -> Res<usize> {
    let mut grants = ctx.grants()?;
    let now = now();
    let mut n = 0;
    for g in grants.iter_mut().filter(|g| g.active(now) && matches(g)) {
        g.revoked = now;
        n += 1;
    }
    if n == 0 {
        return Ok(0);
    }
    ctx.save_pruned(grants, ctx.retain()?, &[])?;
    Ok(n)
}
