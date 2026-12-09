nc_bin=$PWD/.state/bin/nc
nc_mc=$PWD/../target/release/vp-machine
nc_w=${TMPDIR:-/tmp}/vp-nanocode-e2e
nc_ca=$PWD/.state/ca/ca.crt
nc_pids=()
nc_stop() { for p in "${nc_pids[@]}"; do kill -- -"$p" 2>/dev/null; done; nc_pids=(); }

nc_machine() {
  local name=$1 ip=$2 port=$3
  $vp machine add "$name" "$ip" >/dev/null
  mkdir -p "$nc_w/$name/home/.config/vp" "$nc_w/$name/ws"
  $vp machine token "$name" --write "$nc_w/$name/home/.config/vp/token" >/dev/null
  [[ -f $nc_w/$name.profile ]] && mv "$nc_w/$name.profile" "$nc_w/$name/home/.profile"
  setsid python3 fakes/relay.py "1${port}" 8080 "$ip" >/dev/null 2>&1 & nc_pids+=($!)
  setsid python3 fakes/relay.py "2${port}" 9094 "$ip" >/dev/null 2>&1 & nc_pids+=($!)
  $vp list | awk -F'\t' -v m="$name" '$2 == m && $8 !~ /^(revoked|expired)$/ {print $1}' | while read -r id; do $vp revoke "$id" >/dev/null; done
}

nc_up() {
  local name=$1 port=$2
  shift 2
  cd "$nc_w/$name/ws" || return
  exec setsid env -i PATH="$nc_w/bin:$PATH" HOME="$nc_w/$name/home" SHELL=/bin/bash LANG=C.UTF-8 \
    VP_CA="$nc_ca" VP_PROXY="http://127.0.0.1:1${port}" VP_BROKER="http://127.0.0.1:2${port}" \
    NANOCODE_RUNNER_TOKEN=nanocode-runner-dummy-0123456789abcdef "$@"
}

if [[ ! -x $nc_bin ]]; then
  if [[ $(uname -s) == Linux ]]; then
    check "nanocode: setup.sh fetched the pinned nanocode build" "present" "missing"
  else
    echo "SKIP  nanocode: no pinned nanocode build for $(uname -sm)"
  fi
else
  rm -rf "$nc_w" && mkdir -p "$nc_w/bin"
  ln -s "$nc_mc" "$nc_w/bin/vp"
  printf 'export PATH="%s/bin:$PATH"\n' "$nc_w" | tee "$nc_w/nc-a.profile" >"$nc_w/nc-b.profile"
  nc_machine nc-a 127.0.0.3 8083
  nc_machine nc-b 127.0.0.4 8084
  nc_machine nc-brain 127.0.0.5 8085
  nc_pa=$($vp grant mock-openai-key --machine nc-a --host httpbin.org --path '/anything/nanocode/*' --var OPENAI_API_KEY 2>/dev/null | sed -n 1p | cut -d= -f2)
  nc_pb=$($vp grant mock-github-token --machine nc-b --host httpbin.org --path '/anything/nanocode/*' --var GITHUB_TOKEN 2>/dev/null | sed -n 1p | cut -d= -f2)
  nc_tok_a=$(cat "$nc_w/nc-a/home/.config/vp/token") nc_tok_b=$(cat "$nc_w/nc-b/home/.config/vp/token")

  mkdir -p "$nc_w/brain/home" "$nc_w/brain/ws"
  awk '/^cat >"\$tmp\/AGENTS.md" <</ {on = 1; next} on && /^EOF$/ {exit} on' ../install/machine.sh >"$nc_w/AGENTS.md"
  VP_AGENTS_MD="$nc_w/AGENTS.md" HOME="$nc_w/brain/home" $nc_mc setup nanocode "$nc_w/brain/ws" >/dev/null

  nc_sh='const sh = async (hand, cmd) => (await tools.exec_command({cmd, hand, yield_time_ms: 60000})).output.trim();
const swap = (v) => `curl -sS --retry 4 --retry-delay 3 -X POST -H "Authorization: Bearer ${v}" https://httpbin.org/anything/nanocode/x`;
text("A_ENV " + await sh("nc-a", `[ "$OPENAI_API_KEY" = __PA__ ] && echo own; echo "\${GITHUB_TOKEN-nogh}"; case $HTTPS_PROXY in http://127.0.0.1:*) echo relay;; esac; env | grep -c -F -f ~/.config/vp/token`));
text("A_SWAP " + await sh("nc-a", swap("$OPENAI_API_KEY") + " | jq -r .received.Authorization | base64 -d | base64 -d | sha256sum | cut -c1-64"));
text("A_LIST " + await sh("nc-a", "vp list --json | jq -r \".granted[] | select(.status == \\\"active\\\") | .var\""));
text("B_ENV " + await sh("nc-b", `[ "$GITHUB_TOKEN" = __PB__ ] && echo own; echo "\${OPENAI_API_KEY-noopenai}"`));
text("B_SWAP " + await sh("nc-b", swap("$GITHUB_TOKEN") + " | jq -r .received.Authorization | base64 -d | base64 -d | sha256sum | cut -c1-64"));
text("B_STOLEN " + await sh("nc-b", swap("__PA__") + " | jq -r .error"));
await sh("nc-a", "touch __W__/revoke-now; while [ ! -f __W__/revoked ]; do sleep 0.2; done");
text("A_AFTER " + await sh("nc-a", swap("__PA__") + ` | jq -r .error; echo "\${OPENAI_API_KEY-gone}"`));'
  nc_cell=$(printf '%s' "// @exec: {\"yield_time_ms\": 240000}"$'\n'"$nc_sh" | sed -e "s|__PA__|$nc_pa|g" -e "s|__PB__|$nc_pb|g" -e "s|__W__|$nc_w|g")
  jq -n --arg c "$nc_cell" '[$c]' >"$nc_w/script.json"
  setsid python3 -I fakes/fake-model.py 18099 "$nc_w/script.json" "$nc_w/model.jsonl" 6 >/dev/null 2>&1 & nc_pids+=($!)
  for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:18099/v1/models && break; sleep 0.2; done

  (cd "$nc_w/brain/ws" && exec setsid env -i PATH="$PATH" HOME="$nc_w/brain/home" LANG=C.UTF-8 \
    NANOCODE_RUNNER_TOKEN=nanocode-runner-dummy-0123456789abcdef NANOCODE_OPENAI_BASE_URL=http://127.0.0.1:18099/v1 \
    OPENAI_API_KEY=sk-nanocode-fake-model-dummy timeout 300 "$nc_bin" exec -m fake-model --runner-host 127.0.0.1:19100 "run the check" \
    >"$nc_w/brain.log" 2>&1) &
  nc_brain=$!
  nc_up nc-a 8083 "$nc_mc" up -- "$nc_bin" hand ws://127.0.0.1:19100 --name nc-a >"$nc_w/nc-a.log" 2>&1 & nc_pids+=($!)
  nc_up nc-b 8084 "$nc_mc" up -- "$nc_bin" hand ws://127.0.0.1:19100 --name nc-b >"$nc_w/nc-b.log" 2>&1 & nc_pids+=($!)

  for _ in $(seq 60); do [[ -s $nc_w/nc-a/home/.config/vp/env ]] && break; sleep 0.5; done
  nc_relay=$(sed -n "s/^export VP_UP='\(.*\)'$/\1/p" "$nc_w/nc-a/home/.config/vp/env")
  check "nanocode: vp up's env file holds the relay and placeholders, never the machine token" "relay 1 0" \
    "$([[ $nc_relay == http://127.0.0.1:* ]] && echo relay) $(grep -c "^export OPENAI_API_KEY='$nc_pa'$" "$nc_w/nc-a/home/.config/vp/env") $(grep -c -F "$nc_tok_a" "$nc_w/nc-a/home/.config/vp/env")"
  nc_nobody() {
    local out
    out=$(sudo -n -u nobody curl -sS -m 10 "$@" 2>&1)
    [[ $out == *'"relay_refused"'* ]] && echo relay_refused || echo "got: $(tr '\n' ' ' <<<"$out")"
  }
  sudo_check "nanocode: vp up's relay refuses another local user, for the catalog and as a proxy" "relay_refused relay_refused" \
    "$(nc_nobody "$nc_relay/v1/catalog") $(nc_nobody -x "$nc_relay" http://httpbin.org/anything/nanocode/x)"
  sudo_check "nanocode: vp up's relay closes a refused connection within seconds, even one that keeps sending a byte a second" "closed" \
    "$(sudo -n -u nobody python3 -I -c '
import socket, sys, time
host, port = sys.argv[1].removeprefix("http://").rsplit(":", 1)
s = socket.create_connection((host, int(port)))
s.sendall(b"GET /v1/catalog HTTP/1.1\r\nHost: x\r\n\r\n")
start = time.time()
try:
    while time.time() - start < 10:
        time.sleep(1)
        s.sendall(b"x")
    print("open")
except OSError:
    print("closed")
' "$nc_relay" 2>&1)"

  nc_closed_peer() {
    local d relay pid n launcher
    d=$(sudo -n mktemp -d) || return
    setsid sudo -n sh -c 'echo $$ >"$1/pid"; exec env -i PATH="$PATH" HOME="$2" VP_CA="$3" VP_PROXY="$4" VP_BROKER="$5" "$6" up --port 0 --env "$1/env" >"$1/log" 2>&1' \
      sh "$d" "$nc_w/nc-a/home" "$nc_ca" http://127.0.0.1:18083 http://127.0.0.1:28083 "$nc_mc" </dev/null >/dev/null 2>&1 &
    launcher=$!
    for _ in $(seq 50); do sudo -n test -s "$d/env" && break; sleep 0.2; done
    relay=$(sudo -n sed -n "s/^export VP_UP='\(.*\)'$/\1/p" "$d/env")
    pid=$(sudo -n cat "$d/pid")
    sudo -n curl -sS -m 10 -x "$relay" -X POST -H "Authorization: Bearer $nc_pa" http://httpbin.org/anything/nanocode/closed-peer-control >/dev/null 2>&1
    sudo -n kill -STOP "$pid"
    sudo -n -u nobody python3 -I -c '
import socket, sys
host, port = sys.argv[1].removeprefix("http://").rsplit(":", 1)
s = socket.create_connection((host, int(port)))
s.sendall(f"POST http://httpbin.org/anything/nanocode/closed-peer HTTP/1.1\r\nHost: httpbin.org\r\nAuthorization: Bearer {sys.argv[2]}\r\nContent-Length: 0\r\n\r\n".encode())
s.close()
' "$relay" "$nc_pa"
    sudo -n kill -CONT "$pid"
    sleep 3
    n="$(grep -q '/anything/nanocode/closed-peer-control' .state/audit.log && echo 1 || echo 0) $(grep -q '/anything/nanocode/closed-peer"' .state/audit.log && echo 1 || echo 0)"
    sudo -n kill "$pid" "$launcher"
    sudo -n kill -CONT "$launcher"
    sudo -n rm -rf "$d"
    echo "$n"
  }
  sudo_check "nanocode: a vp up run as root still refuses another local user whose connection is already closed when the relay looks (root's own request passes)" "1 0" \
    "$([[ ${VP_NO_SUDO:-} == 1 ]] || nc_closed_peer)"

  for _ in $(seq 300); do [[ -f $nc_w/revoke-now ]] && break; kill -0 $nc_brain 2>/dev/null || break; sleep 0.5; done
  $vp revoke "$(rules_id "$nc_pa")" >/dev/null
  sleep 3
  touch "$nc_w/revoked"
  wait $nc_brain
  nc_session=$(cat "$nc_w"/brain/home/.nanocode/sessions/*.jsonl 2>/dev/null)
  nc_out() { grep -o "$1 [^\"]*" <<<"$nc_session" | tail -1 | sed -e "s/^$1 //" -e 's/\\n[AB]_[A-Z]* .*//' -e 's/\\n/|/g'; }
  nc_hash() { printf 'Bearer %s' "$1" | sha256sum | cut -c1-64; }

  check "nanocode: a command on hand A gets its placeholder from vp up, the relay as its proxy, no token in its env" \
    "own|nogh|relay|0" "$(nc_out A_ENV)"
  check "nanocode: hand A's command reaches httpbin with the real value swapped in (compared by hash)" "$(nc_hash "$real_openai")" "$(nc_out A_SWAP)"
  check "nanocode: vp list on hand A shows its own grant" "OPENAI_API_KEY" "$(nc_out A_LIST)"
  check "nanocode: hand B has only its own placeholder" "own|noopenai" "$(nc_out B_ENV)"
  check "nanocode: hand B's own grant is swapped" "$(nc_hash "$real_github")" "$(nc_out B_SWAP)"
  check "nanocode: hand A's placeholder, sent from hand B, is refused as another machine's" "credential_wrong_machine" "$(nc_out B_STOLEN)"
  check "nanocode: a revoke mid-session refuses the old placeholder and drops it from the next command's env" \
    "credential_revoked|gone" "$(nc_out A_AFTER)"
  check "nanocode: the brain's agent read vp's instructions from its workspace's AGENTS.md (vp setup nanocode)" "1" \
    "$(grep -m1 -c 'On nanocode hands' "$nc_w/model.jsonl")"
  check "nanocode: no real value or machine token in the brain's session files, logs or the model's requests" "" \
    "$(grep -rlaF -e "$real_openai" -e "$real_github" -e "$nc_tok_a" -e "$nc_tok_b" "$nc_w/brain" "$nc_w/model.jsonl" "$nc_w"/*.log | sort | paste -sd' ')"
  check "nanocode: no real value anywhere on either hand" "" \
    "$(grep -rlaF -e "$real_openai" -e "$real_github" "$nc_w/nc-a" "$nc_w/nc-b" | paste -sd' ')"

  nc_aph=$($vp grant mock-anthropic-key --machine nc-brain --provider anthropic 2>/dev/null | sed -n 1p | cut -d= -f2)
  mkdir -p "$nc_w/nc-brain/home/.nanocode"
  if grep -qw adx /proc/cpuinfo; then
    (nc_up nc-brain 8085 timeout 60 "$nc_mc" up -- "$nc_bin" exec -m claude-haiku-5-5 "say hi" >"$nc_w/nc-brain.log" 2>&1)
    check "nanocode: the brain's own model key comes through vp up too (a mock key, so Anthropic answers 401)" "swapped 401" \
      "$(sleep 1; $vp audit --grant "$nc_aph" | awk -F'\t' '$4 == "swapped" {print $4, $6; exit}' | grep . ||
         echo "no swap; nc-brain.log ends: $(tail -n 5 "$nc_w/nc-brain.log" | tr -s '\n' ' ' | cut -c1-600)")"
  else
    echo "SKIP  nanocode: the brain's own model key comes through vp up too (this CPU lacks adx, which nanocode's TLS needs)"
  fi
  check "nanocode: the brain's model key never reaches its machine in the clear" "" \
    "$(grep -rlaF "$(cat .state/vault/mock-anthropic-key)" "$nc_w/nc-brain" | paste -sd' ')"
  nc_stop
  mkdir -p .state/e2e/nanocode && cp "$nc_w"/*.log .state/e2e/nanocode/ 2>/dev/null
  for _ in $(seq 25); do pgrep -f "^$nc_bin hand" >/dev/null || break; sleep 0.2; done
  check "nanocode: the hands stop with their vp up" "0" "$(pgrep -fc "^$nc_bin hand")"
  $vp revoke "$(rules_id "$nc_pb")" >/dev/null
  $vp revoke "$(rules_id "$nc_aph")" >/dev/null
fi
