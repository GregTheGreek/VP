#!/usr/bin/env python3
"""A tiny stand-in for github.com's OAuth endpoints, for smoke.sh.

Usage: mock-github.py PORT [ACCESS_TOKEN_SECONDS]   (MOCK_GITHUB_BIND: address, default 127.0.0.1)

Device flow: the first poll answers authorization_pending, the next one
approves. Tokens are ghu_mock_<n> / ghr_mock_<n>. Like GitHub App user tokens,
every refresh returns a new refresh token and invalidates the old one, so a
reused refresh token gets bad_refresh_token.

GET /user answers login mock-octocat for a ghu_mock_ token, like the GitHub API.

App manifest flow: POST /settings/apps/new redirects to the manifest's
redirect_url with code mc_<n>; POST /app-manifests/<code>/conversions answers
like the GitHub API (slug, client_id, and secrets vp must discard). GET
/last-manifest returns the last manifest posted.
"""
import json
import http.server
import os
import sys
import urllib.parse

PORT = int(sys.argv[1])
LIFETIME = int(sys.argv[2]) if len(sys.argv) > 2 else 8
state = {"n": 0, "refresh": None, "polls": 0, "manifest": "", "codes": set()}


def tokens():
    state["n"] += 1
    n = state["n"]
    state["refresh"] = f"ghr_mock_{n}"
    return {
        "access_token": f"ghu_mock_{n}",
        "expires_in": LIFETIME,
        "refresh_token": state["refresh"],
        "refresh_token_expires_in": 15897600,
        "token_type": "bearer",
    }


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/last-manifest":
            self.reply(200, state["manifest"].encode(), "application/json")
        elif self.path == "/user" and self.headers.get("Authorization", "").startswith("Bearer ghu_mock_"):
            self.reply(200, b'{"login":"mock-octocat","id":1}', "application/json")
        else:
            self.send_error(404)

    def reply(self, code, body, ctype, extra=()):
        self.send_response(code)
        for k, v in extra:
            self.send_header(k, v)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        form = dict(urllib.parse.parse_qsl(self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()))
        path, _, query = self.path.partition("?")
        if path == "/settings/apps/new":
            state["manifest"] = form["manifest"]
            code = f"mc{len(state['codes']) + 1}"
            state["codes"].add(code)
            st = urllib.parse.parse_qs(query).get("state", [""])[0]
            to = json.loads(form["manifest"])["redirect_url"] + f"?code={code}&state={st}"
            self.reply(302, b"", "text/plain", [("Location", to)])
            return
        if path.startswith("/app-manifests/") and path.endswith("/conversions"):
            code = path.split("/")[2]
            if code not in state["codes"]:
                self.reply(404, b'{"message":"Not Found"}', "application/json")
                return
            state["codes"].discard(code)
            name = json.loads(state["manifest"])["name"]
            body = {"id": 4242, "slug": name, "client_id": "Iv23.mockclient", "client_secret": "MOCK-SECRET",
                    "pem": "-----BEGIN RSA PRIVATE KEY-----MOCK", "webhook_secret": "MOCK-HOOK",
                    "html_url": f"https://github.com/apps/{name}"}
            self.reply(201, json.dumps(body).encode(), "application/json")
            return
        if self.path == "/login/device/code":
            reply = {"device_code": "dev_mock", "user_code": "MOCK-1234", "expires_in": 60, "interval": 1,
                     "verification_uri": f"http://127.0.0.1:{PORT}/login/device"}
        elif self.path == "/login/oauth/access_token" and form.get("grant_type", "").endswith("device_code"):
            state["polls"] += 1
            reply = tokens() if state["polls"] > 1 else {"error": "authorization_pending"}
        elif self.path == "/login/oauth/access_token" and form.get("grant_type") == "refresh_token":
            ok = form.get("refresh_token") == state["refresh"]
            reply = tokens() if ok else {"error": "bad_refresh_token"}
        else:
            self.send_error(404)
            return
        body = urllib.parse.urlencode(reply).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/x-www-form-urlencoded")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer((os.environ.get("MOCK_GITHUB_BIND", "127.0.0.1"), PORT), Handler).serve_forever()
