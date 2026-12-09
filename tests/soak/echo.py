#!/usr/bin/env python3
"""The soak test's upstream: an HTTPS echo on the broker that says which secret it received.

Usage: echo.py BIND_IP VAULT_DIR CERT KEY LOG

It reads the mock vault (again whenever a value is unknown, as vm/soak.sh adds secrets), and answers each request with
{"got": NAME}: the vault secret whose value arrived in Authorization (Bearer) or
X-Api-Key, "placeholder" for a ph_ value (not swapped), "none" or "other". It never
returns or logs a value. One line per request goes to LOG, timed on the broker's clock:
TIME  METHOD  PATH  GOT
"""
import http.server
import json
import os
import ssl
import sys
import time

bind, vault, cert, key, log_path = sys.argv[1:6]
names = {}


def scan():
    for f in os.listdir(vault):
        with open(os.path.join(vault, f)) as fh:
            names[fh.read()] = f


scan()
log = open(log_path, "a", buffering=1)


class Echo(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        value = self.headers.get("X-Api-Key") or self.headers.get("Authorization") or ""
        value = value.removeprefix("Bearer ")
        if value and not value.startswith("ph_") and value not in names:
            scan()
        got = names.get(value) or ("placeholder" if value.startswith("ph_") else "none" if not value else "other")
        log.write(f"{time.time():.3f}\t{self.command}\t{self.path}\t{got}\n")
        body = json.dumps({"got": got}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = answer

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer((bind, 443), Echo)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
server.socket = ctx.wrap_socket(server.socket, server_side=True)
server.daemon_threads = True
server.serve_forever()
