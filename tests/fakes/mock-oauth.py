#!/usr/bin/env python3
"""A fake OAuth 2 authorization server (authorization code with PKCE), for smoke.sh.

Usage: mock-oauth.py PORT [ACCESS_TOKEN_SECONDS]   (MOCK_OAUTH_BIND: address, default 127.0.0.1)

GET /authorize approves at once and redirects to redirect_uri with code and
the state as given; &deny=1 redirects with error=access_denied. It needs
response_type=code and an S256 code_challenge.

POST /token checks the code (single use), redirect_uri, client_id and the
S256 code_verifier, or the refresh token, then the client auth the client ID
asks for: pub-* sends no secret, basic-* sends Basic with MOCK-oauth-secret,
post-* sends client_secret in the body. A wrong, missing or unexpected secret
answers 401 invalid_client; a bad, used or revoked grant 400 invalid_grant.

A client ID containing -noexp gets refresh replies without expires_in.
A client ID ending -norotate gets refresh replies without refresh_token and
its refresh token stays valid, as on Google; otherwise refresh tokens rotate
and work once, as on Linear. One containing -slack gets Slack's shape: 200
with ok false on errors, tokens under authed_user. One containing -form gets
form-encoded replies.

Tokens are oa_mock_<n> and or_mock_<n>. GET /last returns the last token
request as received (headers and form); POST /revoke-all kills every refresh
token. POST /fail with client_id and mode=invalid_client (401),
mode=forbidden (403 invalid_grant, as Atlassian answers), mode=503 or mode=429
(no error field) makes that client's later /token requests answer that; an
empty mode turns it off.

GET /.well-known/oauth-authorization-server lists the endpoints, issuer
http://HOST:PORT, also under any path suffix, so an issuer with a path gets
metadata naming another issuer. POST /register (RFC 7591, JSON) registers a public client
pub-reg-<n> for the given redirect_uris. POST /device (RFC 8628) returns a
device code; GET /device/approve?user_code=… approves it, and polling
/token with the device grant answers authorization_pending until then. A
resource parameter on /authorize or /device is bound to the grant: /token must
send the same one, and the refresh tokens remember it.

It also stands in for auth.openai.com's ChatGPT device sign-in, for the Codex
client only. POST /api/accounts/deviceauth/usercode (JSON client_id) returns
a device_auth_id and a user code CGPT-<n>; GET
/api/accounts/deviceauth/approve?user_code=… approves it. POST
/api/accounts/deviceauth/token (JSON device_auth_id and user_code) answers 403
until then, and then once an authorization code with its PKCE verifier. POST
/oauth/token takes that code (form, redirect_uri ISSUER/deviceauth/callback)
or a refresh token (JSON) and answers an id_token naming the ChatGPT account
acct-mock-7f3a, an access token that is a JWT whose exp is ACCESS_TOKEN_SECONDS
ahead (its signature part is oa_mock_<n>), a rotating refresh token, and no
expires_in. A used refresh token answers 401 with error.code
refresh_token_reused, as OpenAI does.
"""
import base64
import hashlib
import json
import http.server
import os
import sys
import threading
import time
import urllib.parse

PORT = int(sys.argv[1])
LIFETIME = int(sys.argv[2]) if len(sys.argv) > 2 else 8
SECRET = "MOCK-oauth-secret"
lock = threading.Lock()
state = {"n": 0, "codes": {}, "refresh": {}, "last": {}, "fail": {}, "clients": {}, "devices": {}}
DEVICE = "urn:ietf:params:oauth:grant-type:device_code"
FAILURES = {
    "invalid_client": (401, {"error": "invalid_client", "error_description": "the client is unknown or disabled"}),
    "forbidden": (403, {"error": "invalid_grant", "error_description": "the refresh token is invalid"}),
    "503": (503, b"upstream unavailable"),
    "429": (429, b"slow down"),
}


CHATGPT_CLIENT = "app_EMoamEEZ73f0CkXaXp7hrann"
CHATGPT_ACCOUNT = "acct-mock-7f3a"


def jwt(claims, signature):
    part = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    return f"eyJhbGciOiJub25lIn0.{part}.{signature}"


def chatgpt_tokens():
    state["n"] += 1
    n = state["n"]
    refresh = f"or_mock_{n}"
    state["refresh"][refresh] = {"client_id": CHATGPT_CLIENT, "scope": "", "resource": ""}
    return {"id_token": jwt({"https://api.openai.com/auth": {"chatgpt_account_id": CHATGPT_ACCOUNT}}, "id"),
            "access_token": jwt({"exp": int(time.time()) + LIFETIME}, f"oa_mock_{n}"),
            "refresh_token": refresh}


def chatgpt_post(handler, raw):
    base = f"http://{handler.headers.get('Host')}"
    json_body = handler.headers.get("Content-Type", "").startswith("application/json")
    try:
        body = json.loads(raw) if json_body else dict(urllib.parse.parse_qsl(raw, keep_blank_values=True))
    except ValueError:
        body = {}
    with lock:
        if handler.path == "/oauth/token":
            state["last"] = {"headers": {k: v for k, v in handler.headers.items()}, "form": body, "json": json_body}
        if body.get("client_id") != CHATGPT_CLIENT:
            return 400, {"error": {"code": "invalid_client", "message": "unknown client"}}
        if handler.path == "/api/accounts/deviceauth/usercode":
            state["n"] += 1
            n = state["n"]
            state["devices"][f"dauth_mock_{n}"] = {"client_id": CHATGPT_CLIENT, "user_code": f"CGPT-{n:04d}", "approved": False,
                                                   "scope": "", "resource": ""}
            return 200, {"device_auth_id": f"dauth_mock_{n}", "user_code": f"CGPT-{n:04d}", "interval": "1"}
        if body.get("grant_type") == "refresh_token":
            held = state["refresh"].pop(body.get("refresh_token", ""), None)
            if held is None or not json_body:
                return 401, {"error": {"code": "refresh_token_reused", "message": "this refresh token was already used"}}
            return 200, chatgpt_tokens()
        code = state["codes"].pop(body.get("code", ""), None)
        if body.get("grant_type") != "authorization_code" or code is None or code["client_id"] != CHATGPT_CLIENT:
            return 400, {"error": "invalid_grant", "error_description": "the code is unknown or used"}
        if body.get("redirect_uri") != base + "/deviceauth/callback" or s256(body.get("code_verifier", "")) != code["challenge"]:
            return 400, {"error": "invalid_grant", "error_description": "wrong redirect_uri or code_verifier"}
        return 200, chatgpt_tokens()


def chatgpt_device_token(raw):
    try:
        body = json.loads(raw)
    except ValueError:
        body = {}
    with lock:
        dev = state["devices"].get(body.get("device_auth_id", ""))
        if dev is None or dev["user_code"] != body.get("user_code"):
            return 404, {"error": {"code": "not_found", "message": "unknown device authorization"}}
        if not dev["approved"]:
            return 403, {"error": {"code": "deviceauth_authorization_pending", "message": "pending"}}
        del state["devices"][body["device_auth_id"]]
        state["n"] += 1
        verifier = f"ov_mock_{state['n']}_" + "v" * 43
        code = f"oc_mock_{state['n']}"
        state["codes"][code] = {"client_id": CHATGPT_CLIENT, "redirect_uri": "", "challenge": s256(verifier),
                                "scope": "", "resource": ""}
        return 200, {"authorization_code": code, "code_verifier": verifier, "code_challenge": s256(verifier)}


def s256(verifier):
    return base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")


def issue(client_id, scope, resource=""):
    state["n"] += 1
    n = state["n"]
    refresh = f"or_mock_{n}"
    state["refresh"][refresh] = {"client_id": client_id, "scope": scope, "resource": resource}
    return {"access_token": f"oa_mock_{n}", "token_type": "Bearer", "expires_in": LIFETIME,
            "refresh_token": refresh, "scope": scope}


def client_auth(headers, form):
    basic = headers.get("Authorization", "")
    if basic.startswith("Basic "):
        try:
            cid, _, secret = base64.b64decode(basic[6:]).decode().partition(":")
        except ValueError:
            return None, "invalid_client"
        cid, secret = urllib.parse.unquote_plus(cid), urllib.parse.unquote_plus(secret)
        if form.get("client_id", cid) != cid:
            return None, "invalid_client"
        return cid, None if cid.startswith("basic-") and secret == SECRET else "invalid_client"
    cid = form.get("client_id", "")
    if cid.startswith("post-"):
        return cid, None if form.get("client_secret") == SECRET else "invalid_client"
    if cid.startswith("pub-"):
        return cid, None if "client_secret" not in form else "invalid_client"
    return cid, "invalid_client"


def grant(form, cid):
    kind = form.get("grant_type")
    if kind == "authorization_code":
        code = state["codes"].pop(form.get("code", ""), None)
        if code is None:
            return None, "the code is unknown or used"
        if code["client_id"] != cid or code["redirect_uri"] != form.get("redirect_uri"):
            return None, "the code was issued to another client or redirect_uri"
        if s256(form.get("code_verifier", "")) != code["challenge"]:
            return None, "the code_verifier does not match the code_challenge"
        if form.get("resource", "") != code["resource"]:
            return None, "the resource does not match the authorization"
        return issue(cid, code["scope"], code["resource"]), None
    if kind == DEVICE:
        dev = state["devices"].get(form.get("device_code", ""))
        if dev is None or dev["client_id"] != cid:
            return None, "the device code is unknown or used"
        if not dev["approved"]:
            return None, "authorization_pending"
        if form.get("resource", "") != dev["resource"]:
            return None, "the resource does not match the authorization"
        del state["devices"][form["device_code"]]
        return issue(cid, dev["scope"], dev["resource"]), None
    if kind == "refresh_token":
        held = state["refresh"].get(form.get("refresh_token", ""))
        if held is None or held["client_id"] != cid:
            return None, "the refresh token is unknown, used or revoked"
        if form.get("resource", held["resource"]) != held["resource"]:
            return None, "the resource does not match the refresh token"
        if cid.endswith("-norotate"):
            state["n"] += 1
            reply = {"access_token": f"oa_mock_{state['n']}", "token_type": "Bearer", "expires_in": LIFETIME,
                     "scope": held["scope"]}
        else:
            del state["refresh"][form["refresh_token"]]
            reply = issue(cid, held["scope"], held["resource"])
        if "-noexp" in cid:
            del reply["expires_in"]
        return reply, None
    return None, "unsupported grant_type"


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, code, body, ctype="application/json", extra=()):
        if isinstance(body, dict):
            body = json.dumps(body).encode()
        self.send_response(code)
        for k, v in extra:
            self.send_header(k, v)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path, _, query = self.path.partition("?")
        q = dict(urllib.parse.parse_qsl(query))
        if path.startswith("/.well-known/oauth-authorization-server"):
            base = f"http://{self.headers.get('Host')}"
            self.reply(200, {"issuer": base, "authorization_endpoint": base + "/authorize", "token_endpoint": base + "/token",
                             "registration_endpoint": base + "/register", "device_authorization_endpoint": base + "/device",
                             "code_challenge_methods_supported": ["S256"]})
            return
        if path in ("/device/approve", "/api/accounts/deviceauth/approve"):
            with lock:
                hit = [d for d in state["devices"].values() if d["user_code"] == q.get("user_code")]
                for d in hit:
                    d["approved"] = True
            self.reply(200 if hit else 404, {"approved": bool(hit)})
            return
        if path == "/last":
            with lock:
                self.reply(200, state["last"])
            return
        if path != "/authorize":
            self.send_error(404)
            return
        to = q.get("redirect_uri", "")
        if not to.startswith(("http://", "https://")) or not q.get("client_id"):
            self.reply(400, {"error": "invalid_request", "error_description": "client_id and redirect_uri are required"})
            return
        out = {}
        if q.get("deny") == "1":
            out["error"] = "access_denied"
        elif q.get("response_type") != "code" or q.get("code_challenge_method") != "S256" or not q.get("code_challenge"):
            out["error"] = "invalid_request"
        else:
            with lock:
                state["n"] += 1
                code = f"oc_mock_{state['n']}"
                state["codes"][code] = {"client_id": q["client_id"], "redirect_uri": to,
                                        "challenge": q["code_challenge"], "scope": q.get("scope", ""),
                                        "resource": q.get("resource", "")}
            out["code"] = code
        if "state" in q:
            out["state"] = q["state"]
        sep = "&" if "?" in to else "?"
        self.reply(302, b"", "text/plain", [("Location", to + sep + urllib.parse.urlencode(out))])

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        if self.path == "/register":
            try:
                meta = json.loads(raw)
            except ValueError:
                meta = {}
            uris = meta.get("redirect_uris")
            if not isinstance(uris, list) or not uris or meta.get("token_endpoint_auth_method") != "none":
                self.reply(400, {"error": "invalid_client_metadata", "error_description": "redirect_uris and auth method none are required"})
                return
            with lock:
                state["n"] += 1
                cid = f"pub-reg-{state['n']}"
                state["clients"][cid] = uris
                state["last"] = {"register": meta}
            self.reply(201, {"client_id": cid, "redirect_uris": uris, "token_endpoint_auth_method": "none"})
            return
        if self.path in ("/api/accounts/deviceauth/usercode", "/oauth/token"):
            self.reply(*chatgpt_post(self, raw))
            return
        if self.path == "/api/accounts/deviceauth/token":
            self.reply(*chatgpt_device_token(raw))
            return
        form = dict(urllib.parse.parse_qsl(raw, keep_blank_values=True))
        if self.path == "/device":
            with lock:
                cid, bad = client_auth(self.headers, form)
                if bad:
                    self.reply(401, {"error": bad})
                    return
                state["n"] += 1
                n = state["n"]
                state["devices"][f"od_mock_{n}"] = {"client_id": cid, "user_code": f"MOCK-{n:04d}", "approved": False,
                                                   "scope": form.get("scope", ""), "resource": form.get("resource", "")}
            base = f"http://{self.headers.get('Host')}"
            self.reply(200, {"device_code": f"od_mock_{n}", "user_code": f"MOCK-{n:04d}", "verification_uri": base + "/device/approve",
                             "expires_in": 120, "interval": 1})
            return
        if self.path == "/revoke-all":
            with lock:
                state["refresh"].clear()
            self.reply(200, {"revoked": True})
            return
        if self.path == "/fail":
            mode = form.get("mode", "")
            if mode and mode not in FAILURES:
                self.reply(400, {"error": f"modes: {' '.join(FAILURES)}"})
                return
            with lock:
                state["fail"][form.get("client_id", "")] = mode
            self.reply(200, {"fail": mode})
            return
        if self.path != "/token":
            self.send_error(404)
            return
        with lock:
            state["last"] = {"headers": {k: v for k, v in self.headers.items()}, "form": form}
            basic = self.headers.get("Authorization", "")
            who = form.get("client_id") or (basic.startswith("Basic ") and base64.b64decode(basic[6:]).decode().partition(":")[0])
            fail = state["fail"].get(who or "", "")
        if fail:
            status, body = FAILURES[fail]
            self.reply(status, body, "application/json" if isinstance(body, dict) else "text/plain")
            return
        with lock:
            cid, bad = client_auth(self.headers, form)
            status, body = 200, None
            if bad:
                status, body = 401, {"error": bad, "error_description": "client authentication failed"}
            else:
                body, why = grant(form, cid)
                if why == "authorization_pending":
                    status, body = 400, {"error": "authorization_pending"}
                elif why:
                    status, body = 400, {"error": "invalid_grant", "error_description": why}
        cid = cid or ""
        if "-slack" in cid:
            if status != 200:
                status, body = 200, {"ok": False, "error": body["error"]}
            else:
                user = dict(body, id="U0MOCK", token_type="user")
                body = {"ok": True, "app_id": "A0MOCK", "team": {"id": "T0MOCK", "name": "mock"}, "authed_user": user}
        if "-form" in cid:
            flat = {k: v for k, v in body.items() if not isinstance(v, dict)}
            self.reply(status, urllib.parse.urlencode(flat).encode(), "application/x-www-form-urlencoded")
        else:
            self.reply(status, body)

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer((os.environ.get("MOCK_OAUTH_BIND", "127.0.0.1"), PORT), Handler).serve_forever()
