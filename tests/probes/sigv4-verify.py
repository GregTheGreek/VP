#!/usr/bin/env python3
"""Checks a SigV4 signature as AWS would, from httpbin's echo of the request.

Usage: sigv4-verify.py SECRET_ACCESS_KEY BODY < httpbin-echo.json
Prints the access key ID the request was signed with and `valid` or `invalid`.
"""
import hashlib, hmac, json, sys, urllib.parse

secret, body = sys.argv[1], sys.argv[2].encode()
echo = json.load(sys.stdin)
headers = {k.lower(): v.strip() for k, v in echo["headers"].items()}
auth = dict(p.strip().split("=", 1) for p in headers["authorization"].split(" ", 1)[1].split(","))
key_id, date, region, service, _ = auth["Credential"].split("/")
signed = auth["SignedHeaders"].split(";")
url = urllib.parse.urlsplit(echo["url"])
query = "&".join(sorted(urllib.parse.quote(k, safe="-_.~") + "=" + urllib.parse.quote(v, safe="-_.~")
                        for k, v in urllib.parse.parse_qsl(url.query, keep_blank_values=True)))
canonical = "\n".join([echo["method"], url.path, query, *(f"{h}:{headers[h]}" for h in signed), "",
                       ";".join(signed), hashlib.sha256(body).hexdigest()])
scope = f"{date}/{region}/{service}/aws4_request"
to_sign = "\n".join(["AWS4-HMAC-SHA256", headers["x-amz-date"], scope, hashlib.sha256(canonical.encode()).hexdigest()])
k = ("AWS4" + secret).encode()
for part in (date, region, service, "aws4_request"):
    k = hmac.new(k, part.encode(), hashlib.sha256).digest()
ok = hmac.compare_digest(hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest(), auth["Signature"])
print(key_id, "valid" if ok else "invalid")
