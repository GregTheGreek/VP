import base64
import concurrent.futures
import datetime
import http.server
import json
import os
from pathlib import Path
import re
import shutil
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse

import jwt
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

ROOT = Path.cwd()
STATE = ROOT / ".state/e2e/signing"
CLIENTS = Path(sys.argv[1]).resolve()
VP = ROOT.parent / "target/release/vp"
PROXY = ROOT / ".state/bin/iron-proxy"
TTL = 12
COUNTS = {scheme: 0 for scheme in ("gcp", "azure", "github-app")}
TOKENS = {}
REQUESTS = []
LOCK = threading.Lock()
FAILED = set()
REDIRECT = set()
DELAYS = {}
PROCESSES = []
OUTPUTS = []
FAILURES = 0
KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)


def check(label, condition):
    global FAILURES
    print(f"{'PASS' if condition else 'FAIL'}  signing: {label}", flush=True)
    FAILURES += not condition


def run(args, env=None, cwd=ROOT, ok=True):
    result = subprocess.run([str(a) for a in args], cwd=cwd, env=env or ENV, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=90)
    text = result.stdout.decode(errors="replace")
    OUTPUTS.append(text)
    if ok and result.returncode:
        raise RuntimeError(f"{Path(str(args[0])).name} failed ({result.returncode}): {text[:1200]}")
    return result.returncode, text


def vp(*args, ok=True):
    return run([VP, *args], ok=ok)[1]


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, value):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_CONNECT(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.flush()
        try:
            conn = TLS.wrap_socket(self.connection, server_side=True)
            API(conn, self.client_address, self.server)
        except (ssl.SSLError, OSError):
            pass
        self.close_connection = True

    def do_POST(self):
        scheme = self.path.lstrip("/")
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if scheme not in COUNTS:
            REQUESTS.append(("unapproved", self.command, self.path, 0))
            self.reply(400, {"error": "unapproved destination"})
            return
        form = urllib.parse.parse_qs(data.decode()) if scheme != "github-app" else {}
        try:
            if scheme == "gcp":
                assert form["grant_type"] == ["urn:ietf:params:oauth:grant-type:jwt-bearer"]
                claims = jwt.decode(form["assertion"][0], KEY.public_key(), algorithms=["RS256"], audience=TOKEN_URL + "/gcp")
                assert claims["iss"] == "vp-signing@example.iam.gserviceaccount.com"
                assert claims["scope"] == "https://www.googleapis.com/auth/cloud-platform"
                assert 0 < claims["exp"] - time.time() <= 3600
            elif scheme == "azure":
                assert form == {"grant_type": ["client_credentials"], "client_id": ["vp-client"], "client_secret": ["MOCK-signing-azure-secret"], "scope": ["https://management.azure.com/.default"]}
            else:
                claims = jwt.decode(self.headers["Authorization"].removeprefix("Bearer "), KEY.public_key(), algorithms=["RS256"], options={"verify_aud": False})
                assert claims["iss"] == "12345"
                assert 0 < claims["exp"] - time.time() <= 600
                assert -90 < claims["iat"] - time.time() <= 0
        except Exception:
            self.reply(401, {"error": "invalid assertion"})
            return
        with LOCK:
            COUNTS[scheme] += 1
            n = COUNTS[scheme]
            failed = scheme in FAILED
            redirect = scheme in REDIRECT
            delay = DELAYS.get(scheme, 0)
        time.sleep(delay)
        if redirect:
            self.send_response(302)
            self.send_header("Location", TOKEN_URL + "/trap")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if failed:
            self.reply(400, {"error": "MOCK-signing-azure-secret", "key": PRIVATE})
            return
        token = f"MOCK-signing-{scheme}-{n}-" + os.urandom(12).hex()
        expires = time.time() + TTL
        with LOCK:
            TOKENS[token] = (scheme, expires, n)
        if scheme == "github-app":
            self.reply(201, {"token": token, "expires_at": datetime.datetime.fromtimestamp(expires, datetime.timezone.utc).isoformat()})
        else:
            self.reply(200, {"access_token": token, "expires_in": TTL, "token_type": "Bearer"})

    def do_GET(self):
        REQUESTS.append(("unapproved", self.command, self.path, 0))
        self.reply(400, {})


class API(Handler):
    def authorized(self):
        auth = self.headers.get("Authorization", "")
        token = auth.split(" ", 1)[-1]
        if auth.startswith("Basic "):
            token = base64.b64decode(token).decode().split(":", 1)[-1]
        with LOCK:
            entry = TOKENS.get(token)
            if entry is not None and entry[1] > time.time():
                REQUESTS.append((entry[0], self.command, self.path, entry[2]))
                return entry[0]
        self.reply(401, {"error": "invalid or expired token"})
        return None

    def handle_api(self):
        scheme = self.authorized()
        if not scheme:
            return
        if self.path.startswith("/repo.git/"):
            if scheme != "github-app":
                self.reply(403, {})
                return
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            parsed = urllib.parse.urlsplit(self.path)
            env = {**os.environ, "GIT_PROJECT_ROOT": str(STATE / "upstream"), "GIT_HTTP_EXPORT_ALL": "1", "PATH_INFO": parsed.path, "QUERY_STRING": parsed.query, "REQUEST_METHOD": self.command, "CONTENT_TYPE": self.headers.get("Content-Type", ""), "CONTENT_LENGTH": str(len(body)), "REMOTE_USER": "vp-signing", "REMOTE_ADDR": self.client_address[0]}
            result = subprocess.run(["git", "http-backend"], input=body, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            headers, data = result.stdout.split(b"\r\n\r\n", 1)
            self.send_response(200)
            for line in headers.decode().splitlines():
                key, value = line.split(":", 1)
                if key.lower() != "status":
                    self.send_header(key, value.strip())
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        elif self.path.startswith("/storage/v1/b"):
            self.reply(200, {"kind": "storage#buckets", "items": [{"name": "vp-signing-bucket", "kind": "storage#bucket"}]})
        elif self.path.startswith("/subscriptions"):
            self.reply(200, {"value": [{"subscriptionId": "vp-signing", "displayName": "vp-signing"}]})
        elif self.path == "/installation/repositories":
            self.reply(200, {"total_count": 1, "repositories": [{"id": 123, "full_name": "vp-signing/repo"}]})
        elif self.path == "/echo":
            self.reply(200, {"authorization": self.headers.get("Authorization")})
        else:
            self.reply(200, {"ok": True, "scheme": scheme})

    do_GET = handle_api
    do_POST = handle_api


def start(args, env, log):
    stream = open(STATE / log, "w")
    process = subprocess.Popen([str(a) for a in args], cwd=ROOT, env=env, stdout=stream, stderr=subprocess.STDOUT)
    PROCESSES.append((process, stream))
    return process


def wait_port(port):
    for _ in range(100):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError(f"port {port} unavailable")


def child(*args, ok=True):
    return run([VP, "run", "--", *args], env=MACHINE, cwd=STATE / "machine", ok=ok)


def request(scheme, path="/ok", method="GET", token=None, options=(), ok=True):
    host = {"gcp": "storage.googleapis.com", "azure": "management.azure.com", "github-app": "api.github.com"}[scheme]
    return child("curl", "-sS", *options, "-X", method, "-H", "Authorization: Bearer " + (token or PLACEHOLDERS[scheme]), "https://" + host + path, ok=ok)[1]


def grant_for(scheme, tag):
    text = vp("grant", scheme, "--machine", "signing", "--var", f"SIGNING_{tag}_{scheme.upper().replace('-', '_')}", "--host", HOSTS[scheme], "--ttl", "10m")
    return re.search(r"ph_[A-Za-z0-9_-]+", text)[0]


shutil.rmtree(STATE, ignore_errors=True)
(STATE / "vault").mkdir(parents=True, mode=0o700)
(STATE / "machine").mkdir()
(STATE / "ca").mkdir()
for name in ("ca.crt", "ca.key"):
    shutil.copy(ROOT / ".state/ca" / name, STATE / "ca" / name)
ENV = {k: v for k, v in os.environ.items() if k not in ("VP_TOKEN", "VP_TOKEN_FILE", "VP_NO_RELOAD", "VP_TLS_CERT", "VP_TLS_KEY", "VP_REAL_OP", "VP_REAL_BWS", "OP_SERVICE_ACCOUNT_TOKEN", "BWS_ACCESS_TOKEN", "GH_TOKEN", "GITHUB_TOKEN")}
ENV.update(VP_STATE=str(STATE), VP_BASE=str(STATE / "base.yaml"), VP_OUT=str(STATE / "proxy.yaml"), VP_MGMT="127.0.0.1:40192", VP_BROKER="http://127.0.0.1:40194", VP_PROXY="http://127.0.0.1:40080", VP_CA=str(STATE / "ca/ca.crt"), VP_UI_URL="http://127.0.0.1:40195")
ENV.update(VP_FAKE_STORE_A=str(STATE / "vault/fakea"), VP_FAKE_STORE_B=str(STATE / "vault/fakeb"))
PRIVATE = KEY.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()).decode()
credentials = {
    "gcp": {"type": "service_account", "client_email": "vp-signing@example.iam.gserviceaccount.com", "private_key": PRIVATE, "token_uri": "https://oauth2.googleapis.com/token", "scopes": ["https://www.googleapis.com/auth/cloud-platform"]},
    "azure": {"tenant_id": "vp-tenant", "client_id": "vp-client", "client_secret": "MOCK-signing-azure-secret", "scope": "https://management.azure.com/.default"},
    "github-app": {"app_id": "12345", "installation_id": "67890", "private_key": PRIVATE},
}
for scheme, credential in credentials.items():
    file = STATE / "vault" / (scheme + ".json")
    file.write_text(json.dumps(credential))
    file.chmod(0o600)
    for store in ("fakea", "fakeb"):
        item = STATE / "vault" / store / scheme
        item.mkdir(parents=True)
        (item / "credential").write_text(json.dumps(credential))
base = (ROOT / "iron-proxy.base.yaml").read_text().replace('"127.0.0.1:8080"', '"127.0.0.1:40080"').replace('"127.0.0.1:18080"', '"127.0.0.1:40180"').replace('"127.0.0.1:18443"', '"127.0.0.1:40443"').replace('"127.0.0.1:9090"', '"127.0.0.1:40190"').replace('"127.0.0.1:9092"', '"127.0.0.1:40192"').replace('".state/ca/', '"' + str(STATE / "ca") + "/")
(STATE / "base.yaml").write_text(base)
(STATE / "mgmt-token").write_text("vp-signing-management")
TOKEN_SERVER = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
TOKEN_URL = f"http://127.0.0.1:{TOKEN_SERVER.server_port}"
threading.Thread(target=TOKEN_SERVER.serve_forever, daemon=True).start()
TLS = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", STATE / "vault/tls.key", "-subj", "/CN=signing", "-out", STATE / "leaf.csr"])
(STATE / "extensions").write_text("subjectAltName=DNS:storage.googleapis.com,DNS:management.azure.com,DNS:api.github.com,DNS:github.com\nextendedKeyUsage=serverAuth\n")
run(["openssl", "x509", "-req", "-in", STATE / "leaf.csr", "-CA", STATE / "ca/ca.crt", "-CAkey", STATE / "ca/ca.key", "-CAcreateserial", "-days", "2", "-extfile", STATE / "extensions", "-out", STATE / "leaf.crt"])
TLS.load_cert_chain(STATE / "leaf.crt", STATE / "vault/tls.key")
UPSTREAM = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=UPSTREAM.serve_forever, daemon=True).start()
PLACEHOLDERS = {}
HOSTS = {"gcp": "storage.googleapis.com", "azure": "management.azure.com", "github-app": "api.github.com"}
try:
    ENV["VP_NO_RELOAD"] = "1"
    vp("machine", "add", "signing", "127.0.0.1")
    vp("machine", "token", "signing", "--write", str(STATE / "machine/token"))
    hosts = HOSTS
    for scheme in COUNTS:
        vp("secret", "add", scheme, scheme + ":file:" + str(STATE / "vault" / (scheme + ".json")))
        text = vp("grant", scheme, "--machine", "signing", "--provider", scheme, "--host", hosts[scheme], "--ttl", "10m")
        PLACEHOLDERS[scheme] = re.search(r"ph_[A-Za-z0-9_-]+", text)[0]
        check(scheme + " refuses passthrough", "never passthrough" in vp("grant", scheme, "--machine", "signing", "--mode", "passthrough", ok=False))
        check(scheme + " refuses SigV4", "never passthrough" in vp("grant", scheme, "--machine", "signing", "--provider", "aws", "--host", hosts[scheme], ok=False))
    vp("grant", "github-app", "--machine", "signing", "--var", "SIGNING_GIT", "--host", "github.com", "--ttl", "10m")
    grants = (STATE / "grants.tsv").read_text().splitlines()
    git_placeholder = next(row.split("\t")[1] for row in grants if row.split("\t")[4] == "SIGNING_GIT")
    ENV.pop("VP_NO_RELOAD")
    broker_env = {**ENV, "IRON_MANAGEMENT_API_KEY": "vp-signing-management", "HTTPS_PROXY": f"http://127.0.0.1:{UPSTREAM.server_port}", "HTTP_PROXY": f"http://127.0.0.1:{UPSTREAM.server_port}", "NO_PROXY": "localhost,127.0.0.1", "SSL_CERT_FILE": str(STATE / "ca/ca.crt"), "IRON_PROXY_UPSTREAM_DENY_CIDRS": "169.254.169.254/32,fd00:ec2::254/128,fd20:ce::254/128"}
    for scheme in COUNTS:
        broker_env["VP_SIGNING_" + scheme.upper().replace("-", "_") + "_TOKEN_URL"] = TOKEN_URL + "/" + scheme
    start([PROXY, "-config", STATE / "proxy.yaml"], broker_env, "proxy.log")
    wait_port(40192)
    start([VP, "serve", "--listen", "127.0.0.1:40194", "--interval", "3600"], ENV, "serve.log")
    wait_port(40194)
    MACHINE = {**ENV, "VP_TOKEN_FILE": str(STATE / "machine/token"), "CLOUDSDK_CONFIG": str(STATE / "machine/gcloud"), "AZURE_CONFIG_DIR": str(STATE / "machine/azure"), "GH_CONFIG_DIR": str(STATE / "machine/gh"), "GH_PROMPT_DISABLED": "1", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}
    check("gcloud CLI uses supported access-token override", "vp-signing-bucket" in child(CLIENTS / "google-cloud-sdk/bin/gcloud", "storage", "buckets", "list", "--project", "vp-signing", "--format=value(name)")[1])
    check("Google Storage SDK uses placeholder credentials", "sdk-ok" in child(sys.executable, ROOT / "signing/clients.py", "gcp")[1])
    check("az CLI uses explicit supported Authorization header", "vp-signing" in child(CLIENTS / "venv/bin/az", "rest", "--method", "get", "--url", "https://management.azure.com/subscriptions?api-version=2022-12-01", "--headers", "Authorization=Bearer " + PLACEHOLDERS["azure"])[1])
    check("Azure SDK token credential carries placeholder", "sdk-ok" in child(sys.executable, ROOT / "signing/clients.py", "azure")[1])
    check("gh CLI uses GH_TOKEN placeholder without live connection", "vp-signing/repo" in child("gh", "api", "installation/repositories", "--jq", ".repositories[0].full_name")[1])
    check("official Octokit SDK uses placeholder installation token", "sdk-ok" in child("node", ROOT / "signing/clients.js", CLIENTS)[1])
    (STATE / "upstream").mkdir()
    run(["git", "init", "--bare", STATE / "upstream/repo.git"])
    run(["git", "--git-dir", STATE / "upstream/repo.git", "config", "http.receivepack", "true"])
    basic = base64.b64encode(("x-access-token:" + git_placeholder).encode()).decode()
    git_args = ["git", "-c", "credential.helper=", "-c", "http.proxyAuthMethod=basic", "-c", "http.extraHeader=Authorization: Basic " + basic]
    child(*git_args, "clone", "https://github.com/repo.git", "clone")
    (STATE / "machine/clone/proof").write_text("installation token push\n")
    child("git", "-C", "clone", "add", "proof")
    child("git", "-C", "clone", "-c", "user.name=Signing smoke", "-c", "user.email=signing@example.invalid", "commit", "-m", "proof")
    child(*git_args, "-C", "clone", "push", "origin", "HEAD:main")
    check("git HTTPS clone and push use placeholder Basic auth", run(["git", "--git-dir", STATE / "upstream/repo.git", "show", "main:proof"])[1] == "installation token push\n")
    for scheme in COUNTS:
        check(scheme + " signed token reaches API", json.loads(request(scheme))["scheme"] == scheme)
        before = COUNTS[scheme]
        request(scheme)
        check(scheme + " caches valid tokens", COUNTS[scheme] == before)
    check("token echoed by upstream is swapped back", PLACEHOLDERS["gcp"] in request("gcp", "/echo"))
    before = dict(COUNTS)
    time.sleep(TTL + 1)
    for scheme in COUNTS:
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            results = list(pool.map(lambda _: request(scheme), range(6)))
        check(scheme + " renews expired tokens once for concurrent clients", COUNTS[scheme] == before[scheme] + 1 and all(json.loads(r).get("ok") for r in results))
    with LOCK:
        FAILED.update(COUNTS)
    time.sleep(TTL + 1)
    for scheme in COUNTS:
        result = request(scheme)
        check(scheme + " refuses expired token during issuer failure", json.loads(result).get("error") == "credential_store_unavailable")
    with LOCK:
        FAILED.clear()
    time.sleep(1.1)
    for scheme in COUNTS:
        check(scheme + " recovers after issuer outage", json.loads(request(scheme)).get("ok") is True)
    race = {scheme: grant_for(scheme, "RACE") for scheme in COUNTS}
    queue = {scheme: grant_for(scheme, "QUEUE") for scheme in COUNTS}
    with LOCK:
        DELAYS.update({scheme: 3 for scheme in COUNTS})
    before = dict(COUNTS)
    with concurrent.futures.ThreadPoolExecutor(max_workers=2 * len(COUNTS)) as pool:
        abandoned = {scheme: pool.submit(request, scheme, "/ok", "GET", race[scheme], ["--max-time", "0.5"], False) for scheme in COUNTS}
        time.sleep(0.3)
        waiting = {scheme: pool.submit(request, scheme, "/ok", "GET", race[scheme]) for scheme in COUNTS}
        results = {scheme: waiting[scheme].result() for scheme in COUNTS}
    for scheme in COUNTS:
        check(scheme + " mint survives a client that gives up, so a waiting client is served", json.loads(results[scheme]).get("ok") is True and COUNTS[scheme] == before[scheme] + 1)
    with LOCK:
        FAILED.update(COUNTS)
    before = dict(COUNTS)
    started = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=4 * len(COUNTS)) as pool:
        queued = {scheme: [pool.submit(request, scheme, "/ok", "GET", queue[scheme]) for _ in range(4)] for scheme in COUNTS}
        refused = {scheme: [json.loads(f.result()).get("error") for f in queued[scheme]] for scheme in COUNTS}
    elapsed = time.monotonic() - started
    for scheme in COUNTS:
        check(scheme + " failed mint backs off from its completion, so queued clients do not each retry the issuer", COUNTS[scheme] == before[scheme] + 1 and set(refused[scheme]) == {"credential_store_unavailable"})
    check("queued clients wait for one slow failing mint, not one each", elapsed < 3 + 3 + 3)
    with LOCK:
        FAILED.clear()
        DELAYS.clear()
    check("anonymous request never receives injected token", child("curl", "-sS", "https://storage.googleapis.com/ok")[1].find("invalid or expired") >= 0)
    check("signing placeholder remains bound to its host", json.loads(request("azure", token=PLACEHOLDERS["gcp"])).get("error") == "credential_outside_rules")
    incoming = []
    parse_request = Handler.parse_request
    def count_incoming(handler):
        incoming.append(handler.server)
        return parse_request(handler)
    Handler.parse_request = count_incoming
    try:
        code, text = child("curl", "-sS", "--interface", "127.0.0.2", "-H", "Authorization: Bearer " + PLACEHOLDERS["gcp"], "https://storage.googleapis.com/ok", ok=False)
    finally:
        Handler.parse_request = parse_request
    check("signing placeholder remains bound to its machine at CONNECT without upstream or issuer traffic", code == 56 and "CONNECT tunnel failed, response 403" in text and not incoming)
    limited = re.search(r"ph_[A-Za-z0-9_-]+", vp("grant", "gcp", "--machine", "signing", "--var", "SIGNING_LIMITED", "--host", hosts["gcp"], "--method", "GET", "--path", "/limited", "--max-requests", "1", "--ttl", "10m"))[0]
    check("signing grant still enforces method and path", json.loads(request("gcp", "/limited", "POST", limited)).get("error") == "credential_outside_rules")
    check("signing request budget permits its first call", json.loads(request("gcp", "/limited", token=limited)).get("ok") is True)
    check("signing request budget refuses the next call", json.loads(request("gcp", "/limited", token=limited)).get("error") == "credential_max_requests")
    expires = re.search(r"ph_[A-Za-z0-9_-]+", vp("grant", "gcp", "--machine", "signing", "--var", "SIGNING_EXPIRES", "--host", hosts["gcp"], "--ttl", "1s"))[0]
    time.sleep(2)
    check("signing grant expiry is enforced without broker refresh", json.loads(request("gcp", token=expires)).get("error") == "credential_expired")
    store_placeholders = {}
    for scheme in COUNTS:
        vp("secret", "add", "store-" + scheme, scheme + ":fakea:" + scheme + "/credential")
        store_placeholders[scheme] = re.search(r"ph_[A-Za-z0-9_-]+", vp("grant", "store-" + scheme, "--machine", "signing", "--var", "SIGNING_STORE_" + scheme.upper().replace("-", "_"), "--host", hosts[scheme], "--ttl", "10m"))[0]
        check(scheme + " reads broker credential through store wrapper", json.loads(request(scheme, token=store_placeholders[scheme])).get("ok") is True)
    vp("store", "switch", "fakeb")
    for scheme in COUNTS:
        check(scheme + " preserves signing wrapper when stores migrate", scheme + ":fakeb:" + scheme + "/credential" in vp("secret", "list") and json.loads(request(scheme, token=store_placeholders[scheme])).get("ok") is True)
    (STATE / "oauth.tsv").write_text("owned\tgithub\thttp://127.0.0.1\tclient\tfakea:opaque-owned-id\t0\t0\t0\n")
    before = (STATE / "secrets.tsv").read_bytes()
    refused = []
    for scheme in COUNTS:
        code, text = run([VP, "secret", "add", "alias-" + scheme, scheme + ":fakea:opaque-owned-id/refresh_token"], ok=False)
        refused.append(code != 0 and "inside OAuth connection owned's store item" in text)
        code, text = run([VP, "store", "switch", "fakea", "--map", "store-" + scheme + "=opaque-owned-id/refresh_token", "--dry-run"], ok=False)
        refused.append(code != 0 and "inside OAuth connection owned's store item" in text)
    check("opaque OAuth-owned items cannot be aliased through any signing wrapper or store migration", all(refused) and before == (STATE / "secrets.tsv").read_bytes())
    (STATE / "oauth.tsv").unlink()
    for scheme, bad in (("gcp", {"token_uri": TOKEN_URL + "/trap"}), ("azure", {"tenant_id": "../trap"}), ("github-app", {"installation_id": "../trap"}), ("gcp", {"private_key": "MOCK-signing-private-key-invalid"})):
        name = "bad-" + scheme
        file = STATE / "vault" / name
        file.write_text(json.dumps({**credentials[scheme], **bad}))
        vp("secret", "add", name, scheme + ":file:" + str(file))
        ph = re.search(r"ph_[A-Za-z0-9_-]+", vp("grant", name, "--machine", "signing", "--var", "SIGNING_BAD_" + scheme.upper().replace("-", "_"), "--host", hosts[scheme], "--ttl", "10m"))[0]
        before = dict(COUNTS)
        label = " rejects malformed signing key without exposing it" if "private_key" in bad else " credential cannot choose an unapproved issuer destination"
        check(scheme + label, json.loads(request(scheme, token=ph)).get("error") == "credential_store_unavailable" and before == COUNTS)
    with LOCK:
        REDIRECT.update(COUNTS)
    vp("apply")
    for scheme in COUNTS:
        check(scheme + " refuses issuer redirects", json.loads(request(scheme)).get("error") == "credential_store_unavailable")
    with LOCK:
        REDIRECT.clear()
    check("no credential-selected or redirected destination was contacted", not any(r[0] == "unapproved" for r in REQUESTS))
    vp("revoke", PLACEHOLDERS["gcp"])
    check("revoked signing grant fails at existing gate", json.loads(request("gcp")).get("error") == "credential_revoked")
    public_files = [p for p in STATE.rglob("*") if p.is_file() and "vault" not in p.relative_to(STATE).parts and "upstream" not in p.relative_to(STATE).parts and "ca" not in p.relative_to(STATE).parts]
    exposed = b"\n".join(p.read_bytes() for p in public_files) + "\n".join(OUTPUTS).encode()
    check("private keys, client secrets and minted tokens never reach machine, config, logs or errors", not any(part.encode() in exposed for part in PRIVATE.splitlines()[1:-1]) and b"MOCK-signing-" not in exposed and all(token.encode() not in exposed for token in TOKENS))
except Exception as error:
    check(str(error), False)
finally:
    for process, stream in reversed(PROCESSES):
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        stream.close()
    TOKEN_SERVER.shutdown()
    UPSTREAM.shutdown()
    shutil.rmtree(STATE, ignore_errors=True)
sys.exit(1 if FAILURES else 0)
