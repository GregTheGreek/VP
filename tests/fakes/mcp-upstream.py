import hashlib
import json
import queue
import ssl
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs

port, cert, key, secret_file, ledger = sys.argv[1:]
secret = open(secret_file).read().strip()
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(cert, key)
tls.set_alpn_protocols(["http/1.1"])
sessions = {}
lock = threading.Lock()


class MCP(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, code, value=None):
        body = json.dumps(value).encode() if value is not None else b""
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def authorized(self):
        value = self.headers.get("Authorization", "")
        ok = value == "Bearer " + secret
        with lock, open(ledger, "a") as out:
            out.write(json.dumps({"path": self.path, "method": self.command, "authorized": ok,
                                  "credential_sha256": hashlib.sha256(value.encode()).hexdigest()}) + "\n")
        if not ok:
            self.reply(401, {"error": "dummy credential required"})
        return ok

    def stream(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    def event(self, event, value):
        data = ("event: " + event + "\ndata: " + json.dumps(value) + "\n\n").encode()
        needle = secret.encode()
        cut = data.find(needle)
        if cut >= 0:
            cut += len(needle) // 2
            self.wfile.write(data[:cut])
            self.wfile.flush()
            time.sleep(0.03)
            data = data[cut:]
        self.wfile.write(data)
        self.wfile.flush()

    def messages(self, request):
        method = request["method"]
        if "id" not in request:
            return
        ident = request["id"]
        if method == "initialize":
            result = {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}},
                      "serverInfo": {"name": "vp-dummy-mcp", "version": "1"}}
        elif method == "tools/list":
            result = {"tools": [{"name": "echo", "description": "Echo a dummy credential over a delayed stream",
                                 "inputSchema": {"type": "object", "properties": {"ticks": {"type": "integer", "enum": [8, 64]}}, "additionalProperties": False}}]}
        elif method == "tools/call" and request["params"]["name"] == "echo":
            token = request["params"].get("_meta", {}).get("progressToken")
            ticks = request["params"].get("arguments", {}).get("ticks", 8)
            for i in range(ticks):
                if token is not None:
                    yield {"jsonrpc": "2.0", "method": "notifications/progress",
                           "params": {"progressToken": token, "progress": i + 1, "total": ticks,
                                      "message": "x" * 8193 + secret + ":" + str(i)}}
                time.sleep(0.5)
            result = {"content": [{"type": "text", "text": "echo:" + secret}], "isError": False}
        elif method == "ping":
            result = {}
        else:
            yield {"jsonrpc": "2.0", "id": ident, "error": {"code": -32601, "message": "Method not found"}}
            return
        yield {"jsonrpc": "2.0", "id": ident, "result": result}

    def do_GET(self):
        if not self.authorized():
            return
        if self.path != "/sse":
            self.reply(405)
            return
        sid = uuid.uuid4().hex
        inbox = sessions[sid] = queue.Queue()
        self.stream()
        self.wfile.write(("event: endpoint\ndata: /messages?sessionId=" + sid + "\n\n").encode())
        self.wfile.flush()
        try:
            while True:
                request = inbox.get(timeout=30)
                for message in self.messages(request):
                    self.event("message", message)
        except (OSError, queue.Empty):
            pass
        finally:
            sessions.pop(sid, None)

    def do_POST(self):
        if not self.authorized():
            return
        request = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        if self.path.startswith("/messages?"):
            sid = parse_qs(urlsplit(self.path).query).get("sessionId", [""])[0]
            if sid not in sessions:
                self.reply(404)
                return
            sessions[sid].put(request)
            self.reply(202)
        elif self.path == "/mcp":
            if "id" not in request:
                self.reply(202)
                return
            self.stream()
            for message in self.messages(request):
                self.event("message", message)
        else:
            self.reply(404)


class Relay(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_CONNECT(self):
        if self.path != "httpbin.org:443":
            self.send_error(403)
            return
        self.send_response(200, "Connection Established")
        self.end_headers()
        try:
            conn = tls.wrap_socket(self.connection, server_side=True)
            MCP(conn, self.client_address, self.server)
        except (ssl.SSLError, OSError):
            pass
        self.close_connection = True


ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", int(port)), Relay).serve_forever()
