#!/usr/bin/env python3
"""A local stand-in for AWS Secrets Manager, for test runs without an AWS account.

Usage: mock-aws-sm.py PORT

It speaks the service's JSON protocol over plain HTTP, so the real `aws` CLI and
iron-proxy's AWS SDK both reach it through AWS_ENDPOINT_URL_SECRETS_MANAGER, and
checks every request's SigV4 signature (service `secretsmanager`) against the one
fake key pair below, as AWS would: a bad signature or another key gets the same 400.
It answers the operations vp and iron-proxy call: ListSecrets, BatchGetSecretValue,
GetSecretValue, CreateSecret, PutSecretValue, DeleteSecret (with
ForceDeleteWithoutRecovery) and TagResource.

Secrets live in .fake-aws-sm/secrets.json (FAKE_AWS_SM_STORE), seeded with fixed
ones whose values all start with MOCK-aws so smoke.sh can check none leak. Each
call appends read, write or list to .fake-aws-sm/calls.log. A number N in
.fake-aws-sm/fail-writes refuses the next N writes, like an outage.
"""
import datetime, hashlib, hmac, json, os, secrets, sys, threading, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY_ID, SECRET_KEY = "AKIAMOCKSTANDIN00001", "MOCK-aws-standin-signing-key"
ACCOUNT, REGION = "000000000000", "us-east-1"
SMALL_PAGE_SO_CALLERS_FOLLOW_NEXT_TOKEN = 2
store_dir = os.environ.get("FAKE_AWS_SM_STORE") or os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ".fake-aws-sm")
os.makedirs(store_dir, exist_ok=True)
db_path = os.path.join(store_dir, "secrets.json")
lock = threading.Lock()

SEED = [
    ("fixture/openai", {"SecretString": "MOCK-aws-openai-\"q\"\\x"}, []),
    ("fixture/stripe", {"SecretString": json.dumps({"secret_key": "MOCK-aws-stripe-sk", "publishable_key": "pk_MOCK-aws-stripe-\u00e9"})}, [{"Key": "team", "Value": "payments"}]),
    ("fixture/nested", {"SecretString": json.dumps({"db": {"password": "MOCK-aws-nested"}, "port": 5432})}, []),
    ("fixture/cert", {"SecretBinary": "TU9DSy1hd3MtY2VydA=="}, []),
]


def now():
    return datetime.datetime.now(datetime.timezone.utc).timestamp()


def load():
    if not os.path.exists(db_path):
        db = {}
        for name, value, tags in SEED:
            db[name] = new_secret(name, value, tags)
        save(db)
    with open(db_path) as f:
        return json.load(f)


def save(db):
    with open(db_path + ".tmp", "w") as f:
        json.dump(db, f, indent=1)
    os.replace(db_path + ".tmp", db_path)


def new_secret(name, value, tags, token=None):
    arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:{name}-{secrets.token_hex(3)}"
    vid = token or str(uuid.uuid4())
    return {"ARN": arn, "Name": name, "Tags": tags, "CreatedDate": now(), "LastChangedDate": now(),
            "Versions": {vid: dict(value, Stages=["AWSCURRENT"], CreatedDate=now())}}


def called(kind):
    with open(os.path.join(store_dir, "calls.log"), "a") as f:
        f.write(kind + "\n")


def writable():
    path = os.path.join(store_dir, "fail-writes")
    try:
        n = int(open(path).read().strip() or 0)
    except (FileNotFoundError, ValueError):
        n = 0
    if n > 0:
        open(path, "w").write(str(n - 1))
        raise Fail("InternalServiceError", "mock-aws-sm: Secrets Manager is unavailable (fail-writes)", 500)


class Fail(Exception):
    def __init__(self, kind, message, status=400):
        super().__init__(message)
        self.kind, self.message, self.status = kind, message, status


def find(db, sid):
    for s in db.values():
        if sid in (s["Name"], s["ARN"]) or (sid.startswith("arn:") and s["ARN"].startswith(sid)):
            if s.get("DeletedDate"):
                raise Fail("InvalidRequestException", f"You can't perform this operation on the secret because it was marked for deletion.")
            return s
    raise Fail("ResourceNotFoundException", "Secrets Manager can't find the specified secret.")


def current(s):
    vid, v = next((vid, v) for vid, v in s["Versions"].items() if "AWSCURRENT" in v["Stages"])
    return vid, v


def value_out(s):
    vid, v = current(s)
    out = {"ARN": s["ARN"], "Name": s["Name"], "VersionId": vid, "VersionStages": v["Stages"], "CreatedDate": v["CreatedDate"]}
    for k in ("SecretString", "SecretBinary"):
        if k in v:
            out[k] = v[k]
    return out


def secret_value(body):
    v = {k: body[k] for k in ("SecretString", "SecretBinary") if k in body}
    if len(v) != 1:
        raise Fail("InvalidParameterException", "You must provide either SecretString or SecretBinary.")
    return v


def handle(op, body):
    db = load()
    if op == "ListSecrets":
        called("list")
        live = [s for s in db.values() if not s.get("DeletedDate")]
        start = int(body.get("NextToken") or 0)
        size = int(body.get("MaxResults") or SMALL_PAGE_SO_CALLERS_FOLLOW_NEXT_TOKEN)
        page = live[start:start + size]
        out = {"SecretList": [{k: s[k] for k in ("ARN", "Name", "Tags", "CreatedDate", "LastChangedDate")} for s in page]}
        if start + size < len(live):
            out["NextToken"] = str(start + size)
        return out
    if op == "BatchGetSecretValue":
        called("read")
        ids = body.get("SecretIdList") or []
        if not 1 <= len(ids) <= 20:
            raise Fail("InvalidParameterException", "SecretIdList must hold 1 to 20 IDs (Filters aren't supported by this stand-in).")
        out = {"SecretValues": [], "Errors": []}
        for sid in ids:
            try:
                out["SecretValues"].append(value_out(find(db, sid)))
            except Fail as e:
                out["Errors"].append({"SecretId": sid, "ErrorCode": e.kind, "Message": e.message})
        return out
    if op == "GetSecretValue":
        called("read")
        return value_out(find(db, body["SecretId"]))
    if op == "CreateSecret":
        called("write")
        writable()
        name = body["Name"]
        if name in db:
            raise Fail("ResourceExistsException", f"The operation failed because the secret {name} already exists.")
        db[name] = new_secret(name, secret_value(body), body.get("Tags") or [], body.get("ClientRequestToken"))
        save(db)
        vid, _ = current(db[name])
        return {"ARN": db[name]["ARN"], "Name": name, "VersionId": vid}
    if op == "PutSecretValue":
        called("write")
        writable()
        s = find(db, body["SecretId"])
        vid = body.get("ClientRequestToken") or str(uuid.uuid4())
        if vid in s["Versions"]:
            raise Fail("ResourceExistsException", "A version with this ClientRequestToken already exists.")
        for v in s["Versions"].values():
            v["Stages"] = ["AWSPREVIOUS"] if "AWSCURRENT" in v["Stages"] else [x for x in v["Stages"] if x != "AWSPREVIOUS"]
        s["Versions"] = {k: v for k, v in s["Versions"].items() if v["Stages"]}
        s["Versions"][vid] = dict(secret_value(body), Stages=["AWSCURRENT"], CreatedDate=now())
        s["LastChangedDate"] = now()
        save(db)
        return {"ARN": s["ARN"], "Name": s["Name"], "VersionId": vid, "VersionStages": ["AWSCURRENT"]}
    if op == "DeleteSecret":
        called("write")
        writable()
        s = find(db, body["SecretId"])
        if body.get("ForceDeleteWithoutRecovery"):
            del db[s["Name"]]
        else:
            s["DeletedDate"] = now()
        save(db)
        return {"ARN": s["ARN"], "Name": s["Name"], "DeletionDate": now()}
    if op == "TagResource":
        called("write")
        writable()
        s = find(db, body["SecretId"])
        keys = {t["Key"] for t in body["Tags"]}
        s["Tags"] = [t for t in s["Tags"] if t["Key"] not in keys] + body["Tags"]
        save(db)
        return {}
    raise Fail("UnknownOperationException", f"mock-aws-sm: unsupported operation {op}")


def check_sigv4(method, path, headers, body):
    """Raises unless the request is signed with KEY_ID/SECRET_KEY for secretsmanager."""
    auth = headers.get("authorization", "")
    if not auth.startswith("AWS4-HMAC-SHA256 "):
        raise Fail("MissingAuthenticationTokenException", "Missing Authentication Token")
    parts = dict(p.strip().split("=", 1) for p in auth.split(" ", 1)[1].split(","))
    key_id, date, region, service, _ = parts["Credential"].split("/")
    if key_id != KEY_ID:
        raise Fail("UnrecognizedClientException", "The security token included in the request is invalid.")
    if service != "secretsmanager":
        raise Fail("InvalidSignatureException", f"Credential should be scoped to correct service: 'secretsmanager', not {service}.")
    amz_date = headers["x-amz-date"]
    signed_at = datetime.datetime.strptime(amz_date, "%Y%m%dT%H%M%SZ").replace(tzinfo=datetime.timezone.utc)
    if abs(now() - signed_at.timestamp()) > 300:
        raise Fail("InvalidSignatureException", "Signature expired.")
    signed = parts["SignedHeaders"].split(";")
    canonical = "\n".join([method, path, "", *(f"{h}:{' '.join(headers.get(h, '').split())}" for h in signed), "",
                           ";".join(signed), hashlib.sha256(body).hexdigest()])
    scope = f"{date}/{region}/{service}/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    k = ("AWS4" + SECRET_KEY).encode()
    for part in (date, region, service, "aws4_request"):
        k = hmac.new(k, part.encode(), hashlib.sha256).digest()
    if not hmac.compare_digest(hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest(), parts["Signature"]):
        raise Fail("InvalidSignatureException", "The request signature we calculated does not match the signature you provided.")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        headers = {k.lower(): v for k, v in self.headers.items()}
        target = headers.get("x-amz-target", "")
        try:
            check_sigv4("POST", self.path, headers, body)
            if not target.startswith("secretsmanager."):
                raise Fail("UnknownOperationException", f"mock-aws-sm: unexpected X-Amz-Target {target!r}")
            with lock:
                out, status = handle(target.split(".", 1)[1], json.loads(body or b"{}")), 200
        except Fail as e:
            out, status = {"__type": e.kind, "message": e.message}, e.status
        except KeyError as e:
            out, status = {"__type": "InvalidParameterException", "message": f"missing {e}"}, 400
        data = json.dumps(out).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/x-amz-json-1.1")
        self.send_header("x-amzn-RequestId", str(uuid.uuid4()))
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    load()
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
