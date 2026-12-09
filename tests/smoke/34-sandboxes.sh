. ./smoke/kits.sh
kit_public_broker=https://127.0.0.1:39194 kit_public_proxy=https://127.0.0.1:38943
kit_tls_up 127.0.0.1
sb=$kit_dir/sandboxes && rm -rf "$sb" && mkdir -p "$sb"

sb_start() {
  local name=$1 addr=$2 secret=$3 h=$sb/$1
  rm -rf "$h" && mkdir -p "$h"
  setsid python3 fakes/relay.py 39194 29194 "$addr" >/dev/null 2>&1 & kit_track $!
  setsid python3 fakes/relay.py 38943 28943 "$addr" >/dev/null 2>&1 & kit_track $!
  sb_relays=("${kit_pids[@]: -2}")
  for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/38943) 2>/dev/null && break; sleep 0.1; done
  env -i PATH="$PATH" HOME="$h" VP_TOKEN_SECRET="$secret" sh -c \
    'VP_BROKER=$1 VP_PIN=$2 VP_ENROLL=$VP_TOKEN_SECRET ../kits/install-user.sh' _ "$kit_public_broker" "$kit_pin" >"$h/install.log" 2>&1
  env -i PATH="$h/.local/share/vp/bin:$PATH" HOME="$h" timeout --foreground 30 vp up -- bash -c \
    'curl -s -m 20 -X POST -H "Authorization: Bearer $STRIPE_SECRET_KEY" https://httpbin.org/anything/sandbox/x' >"$h/call.json" 2>"$h/up.log"
}
sb_stop() { for p in "${sb_relays[@]}"; do kill -- -"$p" 2>/dev/null; done; sleep 0.3; }
sb_got() { kit_hash "$(kit_received Authorization <"$sb/$1/call.json")"; }

check "sandboxes: behind NAT, the broker announces its public address and the installer line names it" "1" \
  "$(VP_BROKER=$kit_public_broker VP_TLS_CERT="$kit_dir/server.crt" $vp machine add sb-probe any 2>&1 | grep -c "https://127.0.0.1:39194/v1/install | sh")"
kit_forget sb-probe
sb_code=$(kit_machine sb-1)
sb_ph=$(kit_grant sb-1 mock-stripe-key STRIPE_SECRET_KEY '/anything/sandbox/*')
sb_real=$(cat .state/vault/mock-stripe-key)
env -i PATH="$PATH" HOME="$sb/enroll" VP_BROKER=$kit_broker VP_PIN=$kit_pin VP_ENROLL=$sb_code VP_HOME="$sb/enroll/vp" ../kits/install-user.sh >/dev/null 2>&1
sb_tok=$(cat "$sb/enroll/vp/token")
rm -rf "$sb/enroll"
sb_start start-1 127.0.0.2 "$sb_tok"
sb_stop
check "sandboxes: a fresh sandbox at one address installs vp from the machine token kept as a sandbox secret and gets its request swapped (compared by hash)" \
  "$(kit_hash "Bearer $sb_real")" "$(sb_got start-1)"
sb_start start-2 127.0.0.3 "$sb_tok"
sb_stop
check "sandboxes: the next start, with an empty disk and a new address, keeps its enrollment: same token, same machine, swapped again" \
  "$(kit_hash "Bearer $sb_real") sb-1" \
  "$(sb_got start-2) $(VP_AUDIT_LOG="$kit_dir/proxy.log" $vp audit --grant "$sb_ph" | awk -F'\t' '$4 == "swapped" {print $3}' | sort -u | paste -sd' ')"
sb_start start-env 127.0.0.2 "$sb_tok"
sb_env=$(env -i PATH="$sb/start-env/.local/share/vp/bin:$PATH" HOME="$sb/start-env" VP_MACHINE_TOKEN="$sb_tok" timeout --foreground 30 vp up -- env 2>/dev/null)
sb_stop
check "sandboxes: the agent under vp up never sees the machine token, though the sandbox keeps it as a secret in every process's environment" "1 0" \
  "$(grep -c '^STRIPE_SECRET_KEY=ph_' <<<"$sb_env") $(grep -cF "$sb_tok" <<<"$sb_env")"
check "sandboxes: the proxy swapped for the sandbox from both of its addresses, naming it by its token" "127.0.0.2 sb-1|127.0.0.3 sb-1" \
  "$(jq -rR 'fromjson? | select(.audit.path == "/anything/sandbox/x" and .audit.status_code == 200) | (.audit.remote_addr | split(":")[0]) + " " + .tunnel.request_transforms[1].annotations.client' "$kit_dir/proxy.log" 2>/dev/null | sort -u | paste -sd'|')"
check "sandboxes: the token never reaches the command's environment, the env file or the sandbox's output" "0" \
  "$(grep -rlaF "$sb_tok" "$sb/start-2/.config" "$sb/start-2/call.json" "$sb/start-2/up.log" 2>/dev/null | wc -l)"
sb_start start-3 127.0.0.4 "vpm_$(printf '0%.0s' {1..64})"
sb_stop
check "sandboxes: a sandbox with a made-up token gets no install and no swap" "401 absent" \
  "$(grep -oE 'HTTP 401' "$sb/start-3/install.log" | cut -d' ' -f2) $([[ -s $sb/start-3/call.json ]] && echo present || echo absent)"
$vp revoke --machine sb-1 >/dev/null 2>&1 && kit_reload
sb_start start-4 127.0.0.5 "$sb_tok"
sb_stop
check "sandboxes: after vp revoke --machine, the next start is refused" "401 absent" \
  "$(grep -oE 'HTTP 401' "$sb/start-4/install.log" | cut -d' ' -f2) $([[ -s $sb/start-4/call.json ]] && echo present || echo absent)"
check "sandboxes: no real value on any sandbox's disk" "" "$(grep -rlaF "$sb_real" "$sb" | paste -sd' ')"
kit_forget sb-1
kit_down
