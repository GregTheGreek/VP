$vp revoke --machine nt-any >/dev/null 2>&1; $vp machine rm nt-any >/dev/null 2>&1
nt=$PWD/.state/notailnet
rm -rf "$nt" && mkdir -p "$nt" && chmod 700 "$nt"
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$nt/server.key" -subj /CN=broker -out "$nt/server.csr" 2>/dev/null
openssl x509 -req -in "$nt/server.csr" -CA .state/ca/ca.crt -CAkey .state/ca/ca.key -CAcreateserial -CAserial "$nt/serial" -days 2 -sha256 \
  -extfile <(printf 'subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n') -out "$nt/server.crt" 2>/dev/null
nt_pids=()
HTTPS_PROXY=http://127.0.0.1:18781 HTTP_PROXY=http://127.0.0.1:18781 NO_PROXY=localhost,127.0.0.1 SSL_CERT_FILE=$PWD/.state/upstream/trust.pem \
  IRON_PROXY_UPSTREAM_DENY_CIDRS=169.254.169.254/32,fd00:ec2::254/128,fd20:ce::254/128 \
  IRON_MANAGEMENT_API_KEY=$(cat .state/mgmt-token) IRON_PROXY_TUNNEL_LISTEN=127.0.0.1:18943 \
  IRON_PROXY_TUNNEL_TLS_CERT="$nt/server.crt" IRON_PROXY_TUNNEL_TLS_KEY="$nt/server.key" \
  IRON_PROXY_HTTP_LISTEN=127.0.0.1:18181 IRON_PROXY_HTTPS_LISTEN=127.0.0.1:18544 IRON_METRICS_LISTEN=127.0.0.1:19190 IRON_MANAGEMENT_LISTEN=127.0.0.1:19192 \
  setsid .state/bin/iron-proxy -config .state/iron-proxy.yaml >"$nt/proxy.log" 2>&1 &
nt_pids+=($!)
VP_TLS_CERT="$nt/server.crt" VP_TLS_KEY="$nt/server.key" VP_BROKER=https://127.0.0.1:19194 VP_PROXY=https://127.0.0.1:18943 VP_MGMT=127.0.0.1:19192 \
  setsid $vp serve --listen 127.0.0.1:19194 --interval 3600 >"$nt/serve.log" 2>&1 &
nt_pids+=($!)
for _ in $(seq 40); do grep -q 'tunnel proxy starting' "$nt/proxy.log" && grep -q 'env endpoint' "$nt/serve.log" && break; sleep 0.25; done
nt_reload() { VP_MGMT=127.0.0.1:19192 $vp apply >/dev/null; }
nt_stop() { for p in "${nt_pids[@]}"; do kill -- -"$p" 2>/dev/null; done; nt_pids=(); }

check "no-tailnet: vp serve refuses a public or every-address bind without TLS" "1" \
  "$(env -u VP_TLS_CERT -u VP_TLS_KEY -u VP_BROKER $vp serve --listen 0.0.0.0:19195 --interval 3600 2>&1 | grep -c 'needs TLS')"
check "no-tailnet: behind NAT, vp serve on a private address refuses plain HTTP while VP_BROKER announces https" "1" \
  "$(env -u VP_TLS_CERT -u VP_TLS_KEY VP_BROKER=https://203.0.113.7:9094 timeout 5 $vp serve --listen 127.0.0.1:19195 --interval 3600 2>&1 | grep -c 'VP_BROKER on https, needs TLS')"
VP_BROKER=https://127.0.0.1:19194 VP_TLS_CERT="$nt/server.crt" $vp machine add nt-any any >"$nt/add" 2>&1
nt_code=$(grep -m1 -oE 'vpe_[0-9a-f]+' "$nt/add")
check "no-tailnet: vp machine add NAME any prints an install line and a pairing line, both pinning the broker's key, and only the install line holds the code" "1 1" \
  "$(grep "curl -sS --pinnedpubkey 'sha256//" "$nt/add" | grep -c "Bearer $nt_code") $(grep "curl -sS --pinnedpubkey 'sha256//" "$nt/add" | grep "/v1/install?pair" | grep -vc vpe_)"
check "no-tailnet: on an https broker, vp machine add never prints an unpinned install line, even with only the installed wrapper's environment" "0" \
  "$(env -u VP_TLS_CERT -u VP_TLS_KEY VP_BROKER=https://127.0.0.1:19194 $vp machine add nt-pin any 2>&1 | grep 'curl .*https://' | grep -vc pinnedpubkey)"
$vp machine rm nt-pin >/dev/null 2>&1
nt_ph=$($vp grant mock-openai-key --machine nt-any --var OPENAI_API_KEY --host httpbin.org --path '/anything/openai/*' --ttl 10m 2>/dev/null | grep -m1 -oE 'ph_[A-Za-z0-9_]+')
nt_reload
nt_env=(env VP_BROKER=https://127.0.0.1:19194 VP_PROXY=https://127.0.0.1:18943 VP_CA="$PWD/.state/ca/ca.crt" VP_TOKEN_FILE="$nt/token")
check "no-tailnet: plain HTTP to the TLS endpoint and proxy gets no answer" "000 000" \
  "$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:19194/v1/env) $(curl -s -m 5 -x http://127.0.0.1:18943 -o /dev/null -w '%{http_code}' https://httpbin.org/get)"
check "no-tailnet: enroll over TLS, pinned to the broker's CA" "1" "$("${nt_env[@]}" $vp enroll "$nt_code" 2>&1 | grep -c 'this is machine nt-any')"
nt_dist=${VP_DIST:-../target/release/dist}; nt_stub=
[[ -f $nt_dist/SHA256SUMS ]] || { mkdir -p "$nt_dist" && echo "$(printf '0%.0s' {1..64})  vp-linux-x86_64" >"$nt_dist/SHA256SUMS" && nt_stub=1; }
nt_pin=$(curl -s -m 5 --cacert .state/ca/ca.crt -H "Authorization: Bearer $(cat "$nt/token")" https://127.0.0.1:19194/v1/install | sed -n "s/^pin='\(.*\)'$/\1/p")
check "no-tailnet: the installer's upgrade line pins the broker's key, so a computer rebuilt without /etc/vp/ca.crt reinstalls with its token alone" "$(openssl x509 -in "$nt/server.crt" -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64) 200 000" \
  "$nt_pin $(curl -s -m 5 --pinnedpubkey "sha256//$nt_pin" -k -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(cat "$nt/token")" https://127.0.0.1:19194/v1/install) $(curl -s -m 5 --pinnedpubkey 'sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' -k -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(cat "$nt/token")" https://127.0.0.1:19194/v1/install)"
[[ -n $nt_stub ]] && rm -f "$nt_dist/SHA256SUMS" && rmdir "$nt_dist" 2>/dev/null
nt_dist=${VP_DIST:-../target/release/dist}; nt_stub=
[[ -f $nt_dist/SHA256SUMS ]] || { mkdir -p "$nt_dist" && echo "$(printf '0%.0s' {1..64})  vp-linux-x86_64" >"$nt_dist/SHA256SUMS" && nt_stub=1; }
check "no-tailnet: the installer names the proxy the broker announces in VP_PROXY, else the endpoint's host on 8080" \
  'proxy=${VP_PROXY:-https://127.0.0.1:18943} proxy=${VP_PROXY:-http://127.0.0.1:8080}' \
  "$(curl -s -m 5 --cacert .state/ca/ca.crt -H "Authorization: Bearer $(cat "$nt/token")" https://127.0.0.1:19194/v1/install | grep '^proxy=') $(curl -s -m 5 -H "Authorization: Bearer $(cat "$VP_TOKEN_FILE")" http://127.0.0.1:9094/v1/install | grep '^proxy=')"
[[ -n $nt_stub ]] && rm -f "$nt_dist/SHA256SUMS" && rmdir "$nt_dist" 2>/dev/null
check "no-tailnet: the TLS endpoint names nobody without the token, a wrong one is refused" "401 no_token 401 bad_token" \
  "$(curl -s -m 5 --cacert .state/ca/ca.crt -H 'Accept: application/json' -w ' %{http_code}' -o "$nt/r" https://127.0.0.1:19194/v1/env | tr -d ' ') $(jq -r .error "$nt/r") $(curl -s -m 5 --cacert .state/ca/ca.crt -H 'Accept: application/json' -H 'Authorization: Bearer vpm_wrong' -o "$nt/r" -w '%{http_code}' https://127.0.0.1:19194/v1/env) $(jq -r .error "$nt/r")"
check "no-tailnet: the no-token refusal doesn't name the any-address machine" "0" "$(grep -c nt-any "$nt/r")"
check "no-tailnet: from an address no machine has, the TLS endpoint asks for the token and never suggests registering that address" "401 no_token 0" \
  "$(curl -s -m 5 --interface 127.0.0.2 --cacert .state/ca/ca.crt -H 'Accept: application/json' -o "$nt/r" -w '%{http_code}' https://127.0.0.1:19194/v1/env) $(jq -r .error "$nt/r") $(grep -c 'machine add' "$nt/r")"
check "no-tailnet: vp run swaps over the TLS proxy, and the token stays out of the command's environment" "Bearer $real_openai 0" \
  "$(cd / && "${nt_env[@]}" "$OLDPWD/$vp" run -- sh -c 'curl -s -X POST -H "Authorization: Bearer $OPENAI_API_KEY" https://httpbin.org/anything/openai/x | jq -r "(.received.Authorization | values | @base64d | @base64d)"; env | grep -cF "$(cat "$VP_TOKEN_FILE")"' 2>/dev/null | paste -sd' ')"
head -c 1500000 /dev/urandom | base64 -w0 >"$nt/up.txt"
nt_upload() {
  local code
  code=$(cd / && "${nt_env[@]}" timeout 20 "$OLDPWD/$vp" run -- sh -c 'curl -s -m 15 -o "$1" -w "%{http_code}" -X POST --data-binary @"$2" -H "Authorization: Bearer $OPENAI_API_KEY" https://httpbin.org/anything/openai/up' sh "$nt/up.out" "$nt/up.txt" 2>/dev/null)
  jq -j .data "$nt/up.out" 2>/dev/null | cmp -s - "$nt/up.txt" && echo "$code whole" || echo "$code cut"
  rm -f "$nt/up.out"
}
check "no-tailnet: a 2 MB upload through vp run's TLS relay arrives whole, five times running" "200 whole|200 whole|200 whole|200 whole|200 whole" \
  "$(nt_upload)|$(nt_upload)|$(nt_upload)|$(nt_upload)|$(nt_upload)"
check "no-tailnet: the placeholder over the TLS proxy without the machine token is refused" "credential_no_client_credential" \
  "$(curl -s -m 20 --proxy-cacert .state/ca/ca.crt --cacert .state/ca/ca.crt -x https://127.0.0.1:18943 -X POST -H "Authorization: Bearer $nt_ph" https://httpbin.org/anything/openai/x | jq -r .error)"
check "no-tailnet: the audit names the machine by its token, not its address" "nt-any" \
  "$(VP_AUDIT_LOG="$nt/proxy.log" $vp audit --grant "$nt_ph" | awk -F'\t' '$4 == "swapped" {print $3}' | sort -u | paste -sd' ')"
$vp revoke "$nt_ph" >/dev/null
nt_reload
check "no-tailnet: revoked placeholder fails loudly over TLS" "credential_revoked" \
  "$(cd / && "${nt_env[@]}" "$OLDPWD/$vp" run -- sh -c "curl -s -X POST -H 'Authorization: Bearer $nt_ph' https://httpbin.org/anything/openai/x" 2>/dev/null | jq -r .error)"
check "no-tailnet: an address-registered machine's token works on the TLS endpoint too" "machine" \
  "$(curl -s -m 5 --cacert .state/ca/ca.crt https://127.0.0.1:19194/v1/env -H "Authorization: Bearer $(cat "$VP_TOKEN_FILE")" | head -1 | cut -f1)"
check "no-tailnet: an any-address machine doesn't claim other addresses: unregistered, wrong token, owner page" "403 127.0.0.2 is not a registered machine. 403 not_registered 200" \
  "$(env_status) $(curl -s --interface 127.0.0.2 -H 'Accept: application/json' -H 'Authorization: Bearer vpm_wrong' -w '%{http_code} ' -o "$nt/r" http://127.0.0.1:9094/v1/env; jq -r .error "$nt/r") $(curl -s -o /dev/null -w '%{http_code}' --interface 127.0.0.2 -H "Authorization: Bearer $ui_tok" "$ui/api/state")"
check "no-tailnet: the any-address machine's token works from any address, here 127.0.0.2" "machine nt-any" \
  "$(curl -s --interface 127.0.0.2 -H "Authorization: Bearer $(cat "$nt/token")" http://127.0.0.1:9094/v1/env | head -1 | tr '\t' ' ')"
rm -f "$nt/flood"
python3 - >"$nt/flood" <<'EOF' &
import socket, time
ports = {19194: 72, 18943: 136}
socks = {p: [socket.create_connection(("127.0.0.1", p), timeout=5, source_address=("127.0.0.3", 0)) for _ in range(n)] for p, n in ports.items()}
start = time.monotonic()
def closed(s):
    s.setblocking(False)
    try:
        while s.recv(4096):
            pass
        return True
    except BlockingIOError:
        return False
    except OSError:
        return True
def report():
    print(" ".join(str(sum(map(closed, socks[p]))) for p in ports), flush=True)
time.sleep(1)
report()
time.sleep(max(0, start + 6.5 - time.monotonic()))
report()
EOF
nt_flood_pid=$!
for _ in $(seq 40); do [[ -s $nt/flood ]] && break; sleep 0.1; done
nt_real="$(curl -s -m 5 --cacert .state/ca/ca.crt -H "Authorization: Bearer $(cat "$nt/token")" https://127.0.0.1:19194/v1/env | head -1 | cut -f1) $(curl -s -m 5 --proxy-cacert .state/ca/ca.crt --cacert .state/ca/ca.crt -x https://127.0.0.1:18943 -o /dev/null -w '%{http_code}' https://httpbin.org/get)"
wait "$nt_flood_pid"
check "no-tailnet: 72 idle connections to the TLS endpoint (64 may wait to authenticate) and 136 to the proxy (128): the 8 oldest of each are closed at once, a machine still gets through, and the rest are closed by the 5 s deadline to authenticate" "8 8|machine 200|72 136" \
  "$(head -1 "$nt/flood")|$nt_real|$(sed -n 2p "$nt/flood")"
check "no-tailnet: vp grant refuses an http:// host, and still takes https" "refused granted" \
  "$(VP_BROKER=https://127.0.0.1:19194 $vp grant mock-openai-key --machine nt-any --var NT_PLAIN --host http://nt-plain.example >/dev/null 2>&1 && echo granted || echo refused) $(VP_BROKER=https://127.0.0.1:19194 $vp grant mock-openai-key --machine nt-any --var NT_TLS --host nt-tls.example --ttl 1m >/dev/null 2>&1 && echo granted || echo refused)"
nt_alone="$(curl -s -m 3 --interface 127.0.0.3 --cacert .state/ca/ca.crt -H "Authorization: Bearer $(cat "$nt/token")" https://127.0.0.1:19194/v1/env | head -1 | cut -f1) $(curl -s -m 3 --interface 127.0.0.3 --proxy-cacert .state/ca/ca.crt --cacert .state/ca/ca.crt -x https://127.0.0.1:18943 -o /dev/null -w '%{http_code}' https://httpbin.org/get)"
python3 - <<'EOF' &
import socket, threading, time
end = time.monotonic() + 14
def hold(port):
    while time.monotonic() < end:
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=2, source_address=("127.0.0.3", 0))
        except OSError:
            time.sleep(0.01)
            continue
        s.settimeout(max(0.1, end - time.monotonic()))
        try:
            s.recv(1)
        except OSError:
            pass
        s.close()
for port, n in ((19194, 40), (18943, 72)):
    for _ in range(n):
        threading.Thread(target=hold, args=(port,), daemon=True).start()
time.sleep(14)
EOF
nt_hold_pid=$!
sleep 2
nt_shared=$(for _ in $(seq 5); do
  curl -s -m 3 --interface 127.0.0.3 --cacert .state/ca/ca.crt -H "Authorization: Bearer $(cat "$nt/token")" https://127.0.0.1:19194/v1/env | head -1 | cut -f1
  curl -s -m 3 --interface 127.0.0.3 --proxy-cacert .state/ca/ca.crt --cacert .state/ca/ca.crt -x https://127.0.0.1:18943 -o /dev/null -w '%{http_code}\n' https://httpbin.org/get
  sleep 1
done | sort | uniq -c | awk '{print $2 "x" $1}' | sort | paste -sd' ')
wait "$nt_hold_pid"
check "no-tailnet: a machine behind a forward that gives every caller one address still gets through while anyone keeps reopening connections from that address" "machine 200|200x5 machinex5" "$nt_alone|$nt_shared"
nt_squat() {
  python3 -I - "$1" "$PWD/.state/ca/ca.crt" "$(cat "$nt/token")" <<'EOF'
import base64, socket, ssl, sys, threading, time
how, ca, token = sys.argv[1:]
ctx = ssl.create_default_context(cafile=ca)
ctx.check_hostname = False
def tunnel(src):
    return ctx.wrap_socket(socket.create_connection(("127.0.0.1", 18943), timeout=5, source_address=(src, 0)), server_hostname="127.0.0.1")
def basic(user, secret):
    return base64.b64encode(f"{user}:{secret}".encode()).decode()
def machine():
    try:
        s = tunnel("127.0.0.2")
        s.sendall(f"CONNECT httpbin.org:443 HTTP/1.1\r\nHost: httpbin.org:443\r\nProxy-Authorization: Basic {basic('vp', token)}\r\n\r\n".encode())
        s.settimeout(4)
        answer = s.recv(64).split(b" ")
        s.close()
        return answer[1].decode() if len(answer) > 1 else "closed"
    except OSError:
        return "closed"
held = []
def squat(i):
    try:
        if how == "bogus":
            s = tunnel("127.0.0.3")
            s.sendall(f"CONNECT httpbin.org:443 HTTP/1.1\r\nHost: httpbin.org:443\r\nProxy-Authorization: Basic {basic('vp', f'bogus{i}')}\r\n\r\n".encode())
        else:
            s = tunnel(f"127.0.1.{i // 60 + 1}")
            s.sendall(b"\x05")
        held.append(s)
    except OSError:
        pass
before = machine()
threads = [threading.Thread(target=squat, args=(i,)) for i in range(600)]
for t in threads:
    t.start()
for t in threads:
    t.join()
time.sleep(7)
during = machine()
for s in held:
    s.close()
print(before, during)
EOF
}
check "no-tailnet: 600 tunnel connections from one address, each with a different made-up Proxy-Authorization, never lock a machine with a real token out of the proxy" "200 200" "$(nt_squat bogus)"
check "no-tailnet: 600 tunnel connections that send one SOCKS byte and wait, from 10 addresses, never lock a machine with a real token out of the proxy" "200 200" "$(nt_squat socks)"
nt_slots() {
  python3 -I - "$PWD/.state/ca/ca.crt" "$(cat "$nt/token")" <<'EOF'
import base64, socket, ssl, struct, sys, time
ca, token = sys.argv[1:]
ctx = ssl.create_default_context(cafile=ca)
ctx.check_hostname = False
auth = base64.b64encode(f"vp:{token}".encode()).decode()
connect = f"CONNECT httpbin.org:443 HTTP/1.1\r\nHost: httpbin.org:443\r\nProxy-Authorization: Basic {auth}\r\n\r\n".encode()
def tunnel():
    return ctx.wrap_socket(socket.create_connection(("127.0.0.1", 18943), timeout=5), server_hostname="127.0.0.1")
def open_tunnel():
    s = tunnel()
    s.sendall(connect)
    s.settimeout(4)
    try:
        return s, s.recv(64).startswith(b"HTTP/1.1 200")
    except OSError:
        return s, False
def hold(n):
    got = [open_tunnel() for _ in range(n)]
    ok = sum(1 for _, up in got if up)
    for s, _ in got:
        s.close()
    time.sleep(1)
    return ok
for i in range(150):
    s, _ = open_tunnel()
    if i % 2:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    s.close()
time.sleep(1)
print(hold(70), hold(64))
EOF
}
check "no-tailnet: after 150 tunnels opened and closed or reset, a real token still holds exactly its 64 proxy slots (the 65th is closed), and gets all 64 again once they close" "64 64" "$(nt_slots)"
nt_lockout() {
  python3 -I - "$PWD/.state/ca/ca.crt" "$(cat "$nt/token")" "$PWD/.state/.lock" "$1" <<'EOF'
import socket, ssl, subprocess, sys, threading, time
ca, token, lock, route = sys.argv[1:]
method, path = route.split(" ", 1)
ctx = ssl.create_default_context(cafile=ca)
ctx.check_hostname = False
held = []
def squat(i):
    try:
        s = ctx.wrap_socket(socket.create_connection(("127.0.0.1", 19194), timeout=5), server_hostname="127.0.0.1")
        who = "" if path.endswith("?pair") else f"Authorization: Bearer vpe_made_up_{i}\r\n"
        s.sendall(f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n{who}Content-Length: 0\r\n\r\n".encode())
        held.append(s)
    except OSError:
        pass
def machine():
    try:
        s = ctx.wrap_socket(socket.create_connection(("127.0.0.1", 19194), timeout=5), server_hostname="127.0.0.1")
        s.sendall(f"GET /v1/env HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\n\r\n".encode())
        s.settimeout(3)
        got = b""
        while b"\r\n" not in got:
            more = s.recv(64)
            if not more:
                break
            got += more
        return "machine" if got.startswith(b"HTTP/1.1 200") else "refused"
    except OSError:
        return "refused"
before = machine()
holder = subprocess.Popen(["flock", lock, "sleep", "9"])
time.sleep(1)
threads = [threading.Thread(target=squat, args=(i,)) for i in range(300)]
for t in threads:
    t.start()
    time.sleep(0.01)
for t in threads:
    t.join()
time.sleep(1)
def blocked():
    n = 0
    for c in held:
        c.setblocking(False)
        try:
            if c.recv(1):
                continue
        except ssl.SSLWantReadError:
            n += 1
        except OSError:
            pass
    return n
waiting = blocked()
during = machine()
holder.wait()
time.sleep(3)
after = machine()
for s in held:
    s.close()
print(waiting, before, during, after)
EOF
}
check "no-tailnet: 300 unauthenticated POST /v1/enroll, each with a different made-up code, while another process holds the state lock, never lock a machine with a real token out of the broker" "0 machine machine machine" "$(nt_lockout "POST /v1/enroll")"
nt_dist=${VP_DIST:-../target/release/dist}; nt_stub=
[[ -f $nt_dist/SHA256SUMS ]] || { mkdir -p "$nt_dist" && echo "$(printf '0%.0s' {1..64})  vp-linux-x86_64" >"$nt_dist/SHA256SUMS" && nt_stub=1; }
check "no-tailnet: 300 unauthenticated GET /v1/install?pair from one address, while another process holds the state lock, are answered at once instead of holding their slots until it lets go" "0 machine machine machine" "$(nt_lockout "GET /v1/install?pair")"
[[ -n $nt_stub ]] && rm -f "$nt_dist/SHA256SUMS" && rmdir "$nt_dist" 2>/dev/null
check "no-tailnet: 300 unauthenticated POST /v1/run, each with a different made-up token, while another process holds the state lock, never lock a machine with a real token out of the broker" "0 machine machine machine" "$(nt_lockout "POST /v1/run")"
$vp revoke --machine nt-any >/dev/null 2>&1
$vp machine rm nt-any >/dev/null
nt_stop
