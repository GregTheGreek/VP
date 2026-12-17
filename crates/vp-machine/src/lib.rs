pub mod check;
pub mod cli;
pub mod json;
pub mod kits;
pub mod pair;
pub mod peer;
pub mod run;
pub mod tls;
pub mod up;

use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;

pub type Res<T> = Result<T, String>;

pub struct Refusal {
    pub status: u16,
    pub code: String,
    pub message: String,
    pub fields: Vec<(String, String)>,
}

impl Refusal {
    pub fn new(status: u16, code: &str, message: impl Into<String>) -> Refusal {
        Refusal {
            status,
            code: code.into(),
            message: message.into().trim_end().to_string(),
            fields: vec![],
        }
    }

    pub fn with(mut self, k: &str, v: &str) -> Refusal {
        if !v.is_empty() {
            self.fields.push((k.into(), v.into()));
        }
        self
    }

    pub fn json(&self) -> String {
        let mut o = format!(
            "{{\"error\":{},\"message\":{}",
            json::json_str(&self.code),
            json::json_str(&self.message)
        );
        for (k, v) in &self.fields {
            o += &format!(",{}:{}", json::json_str(k), json::json_str(v));
        }
        o + "}"
    }

    pub fn err(self) -> String {
        if json_mode() {
            self.json()
        } else {
            self.message
        }
    }
}

impl From<Refusal> for (u16, String) {
    fn from(r: Refusal) -> (u16, String) {
        (r.status, r.message + "\n")
    }
}

pub static JSON_MODE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn json_mode() -> bool {
    JSON_MODE.load(std::sync::atomic::Ordering::Relaxed)
        || std::env::var("VP_JSON").is_ok_and(|v| v == "1")
}

pub fn state_dir() -> PathBuf {
    PathBuf::from(std::env::var("VP_STATE").unwrap_or_else(|_| ".state".into()))
}

pub fn quit_when_stdout_closes() {
    let default = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let msg = info.payload_as_str().unwrap_or("");
        if msg.starts_with("failed printing to stdout") && msg.ends_with("(os error 32)") {
            std::process::exit(141);
        }
        default(info)
    }));
}

pub fn write_private(path: &PathBuf, body: &str) -> Res<()> {
    let tmp = path.with_extension("tmp");
    let err = |e: std::io::Error| format!("{}: {e}", path.display());
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).map_err(err)?;
    }
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)
        .map_err(err)?;
    f.write_all(body.as_bytes()).map_err(err)?;
    f.sync_all().map_err(err)?;
    fs::rename(&tmp, path).map_err(err)?;
    sync_parent(path).map_err(err)
}

pub fn append_private(path: &PathBuf, body: &str) -> Res<()> {
    let err = |e: std::io::Error| format!("{}: {e}", path.display());
    let mut f = fs::OpenOptions::new()
        .read(true)
        .append(true)
        .create(true)
        .mode(0o600)
        .open(path)
        .map_err(err)?;
    let created = drop_torn_tail(&mut f).map_err(err)?;
    f.write_all(body.as_bytes()).map_err(err)?;
    f.sync_all().map_err(err)?;
    if created {
        sync_parent(path).map_err(err)?;
    }
    Ok(())
}

fn drop_torn_tail(f: &mut fs::File) -> std::io::Result<bool> {
    use std::os::unix::fs::FileExt;
    let len = f.metadata()?.len();
    let mut keep = len;
    let mut last = *b"\n";
    if len > 0 {
        f.read_exact_at(&mut last, len - 1)?;
    }
    while last[0] != b'\n' && keep > 0 {
        keep -= 1;
        if keep > 0 {
            f.read_exact_at(&mut last, keep - 1)?;
        } else {
            last[0] = b'\n';
        }
    }
    if keep != len {
        f.set_len(keep)?;
        f.sync_all()?;
    }
    Ok(len == 0)
}

fn sync_parent(path: &std::path::Path) -> std::io::Result<()> {
    let dir = path
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .unwrap_or(std::path::Path::new("."));
    fs::File::open(dir)?.sync_all()
}

pub const RUN_VARS: &[&str] = &[
    "HTTPS_PROXY",
    "https_proxy",
    "HTTP_PROXY",
    "http_proxy",
    "NO_PROXY",
    "no_proxy",
    "VP_CATALOG",
    "VP_TOKEN",
    "NODE_USE_ENV_PROXY",
    "NODE_EXTRA_CA_CERTS",
    "DENO_CERT",
    "SSL_CERT_FILE",
    "REQUESTS_CA_BUNDLE",
    "CURL_CA_BUNDLE",
    "GIT_SSL_CAINFO",
    "AWS_CA_BUNDLE",
    "CODEX_CA_CERTIFICATE",
];

pub const SHELL_VARS: &[&str] = &[
    "_",
    "BASHOPTS",
    "BASH_VERSINFO",
    "EUID",
    "PPID",
    "SHELLOPTS",
    "UID",
];

pub const HIJACK_VARS: &[&str] = &[
    "PATH",
    "HOME",
    "SHELL",
    "ENV",
    "BASH_ENV",
    "BASH_LOADABLES_PATH",
    "BASH_XTRACEFD",
    "BASH_COMPAT",
    "PROMPT_COMMAND",
    "PS1",
    "PS2",
    "PS3",
    "PS4",
    "IFS",
    "CDPATH",
    "FPATH",
    "ZDOTDIR",
    "HISTFILE",
    "INPUTRC",
    "GLOBIGNORE",
    "EXECIGNORE",
    "EDITOR",
    "VISUAL",
    "FCEDIT",
    "PAGER",
    "MANPAGER",
    "BROWSER",
    "LESSOPEN",
    "LESSCLOSE",
    "SUDO_ASKPASS",
    "SSH_ASKPASS",
    "SSH_ASKPASS_REQUIRE",
    "SSH_AUTH_SOCK",
    "GCONV_PATH",
    "LOCPATH",
    "NLSPATH",
    "HOSTALIASES",
    "RES_OPTIONS",
    "LOCALDOMAIN",
    "GLIBC_TUNABLES",
    "NODE_OPTIONS",
    "NODE_PATH",
    "NODE_REPL_EXTERNAL_MODULE",
    "NODE_TLS_REJECT_UNAUTHORIZED",
    "ELECTRON_RUN_AS_NODE",
    "DENO_DIR",
    "DENO_TLS_CA_STORE",
    "JAVA_TOOL_OPTIONS",
    "_JAVA_OPTIONS",
    "JDK_JAVA_OPTIONS",
    "JAVA_OPTS",
    "JAVA_HOME",
    "CLASSPATH",
    "MAVEN_OPTS",
    "GRADLE_OPTS",
    "GRADLE_USER_HOME",
    "SBT_OPTS",
    "GEM_HOME",
    "GEM_PATH",
    "BUNDLE_GEMFILE",
    "PHPRC",
    "PHP_INI_SCAN_DIR",
    "GOFLAGS",
    "GOTOOLCHAIN",
    "GOROOT",
    "GOPATH",
    "GOENV",
    "GOEXPERIMENT",
    "GODEBUG",
    "GOINSECURE",
    "GONOSUMDB",
    "GONOSUMCHECK",
    "GOSUMDB",
    "GOPRIVATE",
    "GONOPROXY",
    "RUSTC",
    "RUSTC_WRAPPER",
    "RUSTC_WORKSPACE_WRAPPER",
    "RUSTDOC",
    "RUSTFLAGS",
    "RUSTDOCFLAGS",
    "RUSTUP_HOME",
    "RUSTUP_TOOLCHAIN",
    "CARGO_HOME",
    "CARGO_BUILD_RUSTC",
    "CARGO_BUILD_RUSTC_WRAPPER",
    "CARGO_BUILD_RUSTFLAGS",
    "CARGO_HTTP_CAINFO",
    "CC",
    "CXX",
    "AR",
    "LD",
    "CFLAGS",
    "CXXFLAGS",
    "CPPFLAGS",
    "LDFLAGS",
    "MAKE",
    "MAKEFLAGS",
    "YARN_RC_FILENAME",
    "PIP_CONFIG_FILE",
    "PIP_CERT",
    "PIP_TRUSTED_HOST",
    "UV_CONFIG_FILE",
    "UV_INSECURE_HOST",
    "SSL_CERT_DIR",
    "SSLKEYLOGFILE",
    "OPENSSL_CONF",
    "OPENSSL_MODULES",
    "OPENSSL_ENGINES",
    "CURL_HOME",
    "WGETRC",
    "NETRC",
    "GRPC_DEFAULT_SSL_ROOTS_FILE_PATH",
    "HTTPLIB2_CA_CERTS",
    "NIX_SSL_CERT_FILE",
    "SOCKS_SERVER",
    "SOCKS5_SERVER",
    "KUBECONFIG",
    "DOCKER_HOST",
    "DOCKER_CONFIG",
    "DOCKER_CERT_PATH",
    "AWS_CONFIG_FILE",
    "AWS_SHARED_CREDENTIALS_FILE",
    "AWS_ENDPOINT_URL",
    "BOTO_CONFIG",
    "CLOUDSDK_CONFIG",
    "GNUPGHOME",
];

pub const HIJACK_PREFIXES: &[&str] = &[
    "LD_",
    "DYLD_",
    "GIT_",
    "PYTHON",
    "PERL",
    "RUBY",
    "CGO_",
    "NPM_CONFIG_",
    "XDG_",
    "AWS_ENDPOINT_URL_",
    "BASH_FUNC_",
];

pub fn hijacks(name: &str) -> bool {
    let up = name.to_ascii_uppercase();
    HIJACK_VARS.contains(&up.as_str())
        || HIJACK_PREFIXES.iter().any(|p| up.starts_with(p))
        || up.ends_with("_PROXY")
}

pub const PASSTHROUGH_SUFFIXES: &[&str] = &["_KEY", "_TOKEN", "_SECRET", "_PASSWORD"];

pub const PASSTHROUGH_NAMES: &[&str] = &[
    "PIP_INDEX_URL",
    "PIP_EXTRA_INDEX_URL",
    "UV_INDEX_URL",
    "UV_EXTRA_INDEX_URL",
    "UV_DEFAULT_INDEX",
    "GOPROXY",
];

pub fn passthrough_problem(name: &str) -> Option<String> {
    let up = name.to_ascii_uppercase();
    if PASSTHROUGH_NAMES.contains(&up.as_str())
        || PASSTHROUGH_SUFFIXES
            .iter()
            .any(|s| up.len() > s.len() && up.ends_with(s))
    {
        return None;
    }
    Some(format!(
        "{name} would hold the real value, and only names shaped like a credential may: ending in _KEY, _TOKEN, _SECRET or _PASSWORD, or a package index URL ({}). A program may run, load or trust what any other variable holds, so the real value could run as code. Use such a name, or, only if every program on the machine reads {name} as nothing but a credential, grant it on the broker with vp grant --unsafe-passthrough-name",
        PASSTHROUGH_NAMES.join(", ")
    ))
}

pub fn var_problem(name: &str) -> Option<String> {
    let posix = name
        .bytes()
        .next()
        .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_');
    if !posix || name.len() > 128 {
        Some(format!(
            "{name:?} is not a valid variable name: use letters, digits and _, not starting with a digit, such as STRIPE_SECRET_KEY"
        ))
    } else if SHELL_VARS.contains(&name) {
        Some(format!(
            "{name} is one bash sets itself, so programs started from bash never see the grant's value; pick another variable name"
        ))
    } else if RUN_VARS.contains(&name) || name.starts_with("VP_") {
        Some(format!(
            "{name} is set by vp run itself (the proxy, its CA and vp's own VP_* variables); pick another variable name"
        ))
    } else if hijacks(name) {
        Some(format!(
            "{name} changes what a program runs, loads or trusts, or where it connects (shell, loader, runtime, compiler, git, TLS or proxy settings), so a secret's value doesn't belong in it; pick another variable name"
        ))
    } else {
        None
    }
}

pub fn holding_token(token: &str) -> Vec<std::ffi::OsString> {
    let token = token.trim();
    std::env::vars_os()
        .filter(|(_, v)| !token.is_empty() && v.to_str().is_some_and(|v| v.trim() == token))
        .map(|(k, _)| k)
        .collect()
}

pub fn random_hex(bytes: usize) -> Res<String> {
    let mut buf = vec![0u8; bytes];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut buf))
        .map_err(|e| format!("/dev/urandom: {e}"))?;
    Ok(buf.iter().map(|b| format!("{b:02x}")).collect())
}
