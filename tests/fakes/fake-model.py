import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, SCRIPT, LOG = int(sys.argv[1]), sys.argv[2], sys.argv[3]
FIRST_REPLY_DELAY = float(sys.argv[4]) if len(sys.argv) > 4 else 0


def record(entry):
    with open(LOG, "a") as handle:
        handle.write(json.dumps(entry) + "\n")


def stream(handler, items, rid):
    events = [{"type": "response.created", "response": {"id": rid, "status": "in_progress", "output": []}}]
    for index, item in enumerate(items):
        events.append({"type": "response.output_item.added", "output_index": index, "item": item})
        events.append({"type": "response.output_item.done", "output_index": index, "item": item})
    usage = {"input_tokens": 10, "output_tokens": 10, "total_tokens": 20,
             "input_tokens_details": {"cached_tokens": 0}, "output_tokens_details": {"reasoning_tokens": 0}}
    events.append({"type": "response.completed",
                   "response": {"id": rid, "status": "completed", "output": items, "usage": usage}})
    handler.send_response(200)
    handler.send_header("content-type", "text/event-stream")
    handler.end_headers()
    for event in events:
        handler.wfile.write(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode())
    handler.wfile.flush()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        record({"method": "GET", "path": self.path, "headers": dict(self.headers)})
        body = json.dumps({"object": "list", "data": [{"id": "fake-model", "object": "model"}]}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("content-length") or 0))
        try:
            body = json.loads(raw)
        except ValueError:
            body = {"raw": raw.decode(errors="replace")}
        record({"method": "POST", "path": self.path, "headers": dict(self.headers), "body": body})
        inputs = body.get("input", []) if isinstance(body, dict) else []
        step = sum(1 for i in inputs if isinstance(i, dict) and i.get("type", "").endswith("call_output"))
        with open(SCRIPT) as handle:
            cells = json.load(handle)
        if step == 0:
            time.sleep(FIRST_REPLY_DELAY)
        if step < len(cells):
            item = {"type": "custom_tool_call", "id": f"ctc_{step}", "call_id": f"call_{step}",
                    "name": "exec", "input": cells[step], "status": "completed"}
        else:
            item = {"type": "message", "id": "msg_final", "role": "assistant", "status": "completed",
                    "content": [{"type": "output_text", "text": "done", "annotations": []}]}
        stream(self, [item], f"resp_{step}")


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
