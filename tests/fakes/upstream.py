import base64
import gzip
import http.client
import json
import socket
import ssl
import sys
import threading
import time
import urllib.parse
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, cert, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
ECHOED = {"httpbin.org", "postman-echo.com", "chatgpt.com"}
ECHO_PATHS = {"/get", "/post", "/put", "/patch", "/delete", "/headers"}
LANDED = []
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(cert, key)
tls.set_alpn_protocols(["http/1.1"])


def pipe(a, b):
    try:
        while data := a.recv(65536):
            b.sendall(data)
    except OSError:
        pass
    finally:
        for s in (a, b):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def encoded_forms(credential):
    return b"\n".join([
        base64.b64encode(credential),
        base64.b64encode(b"x" + credential),
        base64.b64encode(b"xx" + credential),
        base64.urlsafe_b64encode(b"Bearer " + credential),
        credential.hex().encode(),
        credential.hex().upper().encode(),
        "".join("\\u%04x" % c for c in credential).encode(),
        "".join("%%%02X" % c for c in credential).encode(),
    ])


def answer(handler, scheme, host):
    n = int(handler.headers.get("Content-Length") or 0)
    raw = handler.rfile.read(n) if n else b""
    target = urllib.parse.urlsplit(handler.path)
    path = target.path or "/"
    query = target.query
    if not target.netloc:
        path, _, query = handler.path.partition("?")
    try:
        parsed = json.loads(raw) if raw else None
    except ValueError:
        parsed = None
    received = {k: base64.b64encode(base64.b64encode(v.encode("latin-1"))).decode() for k, v in handler.headers.items()}
    body = json.dumps({
        "args": dict(urllib.parse.parse_qsl(query)),
        "data": raw.decode("utf-8", "replace"),
        "headers": dict(handler.headers.items()),
        "received": received,
        "json": parsed,
        "method": handler.command,
        "origin": handler.client_address[0],
        "url": f"{scheme}://{host}{path}" + (f"?{query}" if query else ""),
    }).encode()
    codex = host.partition(":")[0] == "chatgpt.com" and path.startswith("/backend-api/codex/")
    if not (path == "/anything" or path.startswith("/anything/") or path in ECHO_PATHS or codex):
        handler.send_response(404)
        handler.send_header("Content-Length", "0")
        handler.end_headers()
        return
    form = path.rstrip("/").rsplit("/", 1)[-1]
    credential = handler.headers.get("Authorization", "").partition(" ")[2].encode("latin-1")
    if form == "redirect":
        handler.send_response(307)
        handler.send_header("Location", f"{scheme}://{host}{path.rstrip('/').rsplit('/', 1)[0]}/landed")
        handler.send_header("Content-Length", "0")
        handler.end_headers()
        return
    if form == "landed":
        LANDED.append(handler.headers.get("Authorization", ""))
    if form == "landed-count":
        body = str(len(LANDED)).encode()
        handler.send_response(200)
        handler.send_header("Content-Type", "text/plain")
        handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        handler.wfile.write(body)
        return
    if form == "trailer":
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Transfer-Encoding", "chunked")
        handler.send_header("Trailer", "X-Echo")
        handler.end_headers()
        handler.wfile.write(b"2\r\n{}\r\n0\r\nX-Echo: %s\r\n\r\n" % credential)
        return
    if form == "trailer-undeclared":
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Transfer-Encoding", "chunked")
        handler.end_headers()
        handler.wfile.write(b"2\r\n{}\r\n0\r\nX-Echo: %s\r\n\r\n" % credential)
        return
    if form == "zlib-in-gzip":
        body = gzip.compress(zlib.compress(body, 5))
        handler.send_response(200)
        handler.send_header("Content-Encoding", "gzip")
        handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        handler.wfile.write(body)
        return
    if form == "header-name":
        handler.send_response(200)
        handler.send_header("X-Echo-" + credential.decode("latin-1"), "1")
        handler.send_header("Content-Length", "2")
        handler.end_headers()
        handler.wfile.write(b"{}")
        return
    if form == "encoded" or form.startswith("split-"):
        body = encoded_forms(credential)
        handler.send_response(200)
        handler.send_header("Content-Type", "text/plain")
        if form == "encoded":
            handler.send_header("Content-Length", str(len(body)))
            handler.end_headers()
            handler.wfile.write(body)
            return
        cut = int(form[len("split-"):])
        handler.send_header("Transfer-Encoding", "chunked")
        handler.send_header("Connection", "close")
        handler.end_headers()
        handler.close_connection = True
        for piece in (body[:cut], body[cut:]):
            if piece:
                handler.wfile.write(b"%x\r\n%s\r\n" % (len(piece), piece))
                handler.wfile.flush()
                time.sleep(0.05)
        handler.wfile.write(b"0\r\n\r\n")
        return
    if form in ("base64-wrapped", "mixed-case"):
        if form == "base64-wrapped":
            body = base64.encodebytes(b"x" * 50 + credential)
        else:
            body = b"\n".join([
                "".join(("%%%02X" if i % 2 else "%%%02x") % c for i, c in enumerate(credential)).encode(),
                "".join(("%02X" if i % 2 else "%02x") % c for i, c in enumerate(credential)).encode(),
            ])
        handler.send_response(200)
        handler.send_header("Content-Type", "text/plain")
        handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        handler.wfile.write(body)
        return
    if form == "base64-wrapped-json":
        body = json.dumps({"raw": base64.encodebytes(b"x" * 50 + credential).decode()}).encode()
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        handler.wfile.write(body)
        return
    if form == "base64-start-then-line-breaks":
        handler.send_response(200)
        handler.send_header("Content-Type", "text/plain")
        handler.send_header("Transfer-Encoding", "chunked")
        handler.end_headers()
        piece = base64.b64encode(credential)[:8] + b"\n" * 1000000
        handler.wfile.write(b"%x\r\n%s\r\n" % (len(piece), piece))
        handler.wfile.flush()
        time.sleep(5)
        handler.wfile.write(b"0\r\n\r\n")
        return
    if form == "gzip-twice":
        body = gzip.compress(gzip.compress(body))
        handler.send_response(200)
        handler.send_header("Content-Encoding", "gzip")
        handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        handler.wfile.write(body)
        return
    handler.send_response(200)
    handler.send_header("Content-Type", "application/json")
    if form == "gzip":
        body = gzip.compress(body)
        handler.send_header("Content-Encoding", "gzip")
    elif form == "brotli":
        handler.send_header("Content-Encoding", "br")
    if form == "chunked":
        handler.send_header("Transfer-Encoding", "chunked")
        handler.end_headers()
        for i in range(0, len(body), 7):
            piece = body[i:i + 7]
            handler.wfile.write(b"%x\r\n%s\r\n" % (len(piece), piece))
            handler.wfile.flush()
        handler.wfile.write(b"0\r\n\r\n")
        return
    handler.send_header("Content-Length", str(len(body)))
    handler.end_headers()
    handler.wfile.write(body)


class Echo(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle_one_request(self):
        self.raw_requestline = self.rfile.readline(65537)
        if not self.raw_requestline or not self.parse_request():
            self.close_connection = True
            return
        answer(self, "https", self.server_host)

    def log_message(self, *args):
        pass


class Relay(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_CONNECT(self):
        host, _, target_port = self.path.rpartition(":")
        self.send_response(200, "Connection Established")
        self.end_headers()
        if host in ECHOED:
            try:
                conn = tls.wrap_socket(self.connection, server_side=True)
            except (ssl.SSLError, OSError):
                self.close_connection = True
                return
            echo = Echo.__new__(Echo)
            echo.server_host = host
            Echo.__init__(echo, conn, self.client_address, self.server)
        else:
            try:
                upstream = socket.create_connection((host, int(target_port)), timeout=30)
            except OSError:
                self.close_connection = True
                return
            upstream.settimeout(None)
            t = threading.Thread(target=pipe, args=(upstream, self.connection), daemon=True)
            t.start()
            pipe(self.connection, upstream)
            t.join()
        self.close_connection = True

    def forward(self):
        target = urllib.parse.urlsplit(self.path)
        if target.hostname in ECHOED:
            answer(self, "http", target.netloc)
            return
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else None
        conn = http.client.HTTPConnection(target.hostname, target.port or 80, timeout=30)
        path = target.path + (f"?{target.query}" if target.query else "")
        headers = {k: v for k, v in self.headers.items() if k.lower() not in ("proxy-connection", "connection")}
        conn.request(self.command, path or "/", body, headers)
        resp = conn.getresponse()
        data = resp.read()
        self.send_response(resp.status, resp.reason)
        for k, v in resp.getheaders():
            if k.lower() not in ("transfer-encoding", "connection", "content-length"):
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_OPTIONS = forward

    def log_message(self, *args):
        pass


ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", port), Relay).serve_forever()
