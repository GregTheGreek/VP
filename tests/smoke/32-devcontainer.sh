. ./smoke/kits.sh
dc_docker=(docker)
docker info >/dev/null 2>&1 || dc_docker=(sudo -n docker)
if ! "${dc_docker[@]}" info >/dev/null 2>&1; then
  echo "SKIP  devcontainer: no Docker daemon this user can reach (start dockerd, or run where docker works)"
else
  dk() { "${dc_docker[@]}" "$@"; }
  dc_gw=$(dk network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')
  dc_target=$(uname -m)-unknown-linux-musl
  (cd .. && rustup target add "$dc_target" >/dev/null 2>&1; env "CC_${dc_target//-/_}=gcc" cargo build --quiet --release --locked --target "$dc_target" --bin vp-machine) >"$kit_dir.musl.log" 2>&1
  kit_client=../target/$dc_target/release/vp-machine
  check "devcontainer: a static machine client builds for the containers, as release builds are" "static" \
    "$(file -L "$kit_client" 2>&1 | grep -oE 'static(-pie)? linked' | cut -d' ' -f1 | sed 's/-pie//')"
  kit_tls_up "$dc_gw"
  dc_swap() { kit_hash "$(dk exec "$@" | kit_received Authorization)"; }
  dc=$kit_dir/dc && rm -rf "$dc" && mkdir -p "$dc"
  dc_clean() {
    dk rm -f vp-kit-sidecar vp-kit-agent vp-kit-dev >/dev/null 2>&1
    dk volume rm -f vp-kit-machine vp-kit-shared vp-kit-dev >/dev/null 2>&1
  }
  dc_clean

  dk build -q -t vp-kit-sidecar -f ../kits/devcontainer/compose/Dockerfile.sidecar ../kits >"$dc/build.log" 2>&1
  printf 'FROM alpine:3\nRUN apk add --no-cache curl jq\nUSER 1000\n' | dk build -q -t vp-kit-agent - >>"$dc/build.log" 2>&1
  dc_code=$(kit_machine dc-sidecar)
  printf '%s\n' "$dc_code" >"$dc/vp-enroll-code" && chmod 644 "$dc/vp-enroll-code"
  dc_ph=$(kit_grant dc-sidecar mock-openai-key OPENAI_API_KEY '/anything/dc/*')
  dk run -d --name vp-kit-sidecar -e VP_BROKER="$kit_broker" -e VP_PIN="$kit_pin" \
    -v "$dc/vp-enroll-code:/run/secrets/vp_enroll:ro" -v vp-kit-machine:/vp -v vp-kit-shared:/vp-shared vp-kit-sidecar >/dev/null
  for _ in $(seq 100); do dk exec vp-kit-sidecar test -s /vp-shared/env 2>/dev/null && break; sleep 0.2; done
  dk run -d --name vp-kit-agent --user 1000 --network container:vp-kit-sidecar -e ENV=/vp-shared/env \
    -v vp-kit-shared:/vp-shared:ro vp-kit-agent sleep 600 >/dev/null
  dc_tok=$(dk exec vp-kit-sidecar cat /vp/machine/token 2>/dev/null)
  dc_tok=${dc_tok:-no-token-read}
  check "devcontainer: the sidecar builds, enrolls with the one-time code and runs vp up" "token dc-sidecar" \
    "$(kit_token_state dc-sidecar | cut -d' ' -f1) $(dk logs vp-kit-sidecar 2>&1 | grep -o 'machine dc-sidecar' | head -1 | cut -d' ' -f2)"
  check "devcontainer: a request from the agent container, which holds only the env file of placeholders, is swapped (compared by hash)" \
    "$(kit_hash "Bearer $real_openai")" \
    "$(dc_swap vp-kit-agent sh -c '. /vp-shared/env; curl -s -X POST -H "Authorization: Bearer $OPENAI_API_KEY" https://httpbin.org/anything/dc/x')"
  check "devcontainer: the agent container's env file holds its placeholder and no machine token" "1 0" \
    "$(dk exec vp-kit-agent grep -c "^export OPENAI_API_KEY='$dc_ph'$" /vp-shared/env) $(dk exec vp-kit-agent grep -cF "$dc_tok" /vp-shared/env)"
  check "devcontainer: the machine token is in neither container's configured environment nor the agent's process environment" "0 0 0" \
    "$(dk inspect vp-kit-sidecar -f '{{json .Config.Env}}' | grep -cF "$dc_tok") $(dk inspect vp-kit-agent -f '{{json .Config.Env}}' | grep -cF "$dc_tok") $(dk exec vp-kit-agent sh -c '. /vp-shared/env; env' | grep -cF "$dc_tok")"
  check "devcontainer: the agent container can't read the token: the sidecar's volume isn't mounted there" "missing" \
    "$(dk exec vp-kit-agent sh -c 'ls /vp/machine/token 2>/dev/null || echo missing')"
  check "devcontainer: neither image's layers hold the machine token or the enrollment code" "0 0" \
    "$(dk save vp-kit-sidecar vp-kit-agent | grep -caF -e "$dc_tok" -e "$dc_code") $(dk history --no-trunc vp-kit-sidecar | grep -cF -e "$dc_tok" -e "$dc_code")"
  dk restart vp-kit-sidecar >/dev/null
  for _ in $(seq 100); do dk logs vp-kit-sidecar 2>&1 | grep -c 'vp up: machine' | grep -q 2 && break; sleep 0.2; done
  dk rm -f vp-kit-agent >/dev/null
  dk run -d --name vp-kit-agent --user 1000 --network container:vp-kit-sidecar -v vp-kit-shared:/vp-shared:ro vp-kit-agent sleep 600 >/dev/null
  check "devcontainer: after a restart the sidecar keeps its enrollment from its volume and requests are still swapped" "$(kit_hash "Bearer $real_openai")" \
    "$(sleep 1; dc_swap vp-kit-agent sh -c '. /vp-shared/env; curl -s -X POST -H "Authorization: Bearer $OPENAI_API_KEY" https://httpbin.org/anything/dc/x')"
  $vp revoke "$dc_ph" >/dev/null && kit_reload
  check "devcontainer: a revoke reaches the agent container: the old placeholder is refused and drops out of the env file" "credential_revoked 0" \
    "$(dk exec vp-kit-agent sh -c "curl -s -X POST -H 'Authorization: Bearer $dc_ph' -x \"\$(. /vp-shared/env; echo \$HTTPS_PROXY)\" --cacert /vp-shared/ca.crt https://httpbin.org/anything/dc/x" | jq -r .error) $(sleep 3; dk exec vp-kit-agent grep -c OPENAI_API_KEY /vp-shared/env)"

  printf 'FROM alpine:3\nRUN apk add --no-cache bash curl jq ca-certificates && adduser -D -u 1000 dev\nCOPY devcontainer/feature/ /tmp/feature/\nCOPY install-user.sh /tmp/feature/install-user.sh\nRUN cd /tmp/feature && BROKER=%s PIN=%s _REMOTE_USER=dev ./install.sh && rm -rf /tmp/feature\nENV BASH_ENV=/vp/env VP_ENV_FILE=/vp/env\nENTRYPOINT ["/usr/local/share/vp-devcontainer/start"]\n' \
    "$kit_broker" "$kit_pin" >"$dc/Dockerfile.feature"
  dk build -q -t vp-kit-dev -f "$dc/Dockerfile.feature" ../kits >>"$dc/build.log" 2>&1
  dk run -d --name vp-kit-dev -v vp-kit-dev:/vp vp-kit-dev sleep 600 >/dev/null
  dev() { dk exec -u dev vp-kit-dev "$@"; }
  dev_code=$(kit_machine dc-dev)
  dev_ph=$(kit_grant dc-dev mock-github-token GITHUB_TOKEN '/anything/dc/*')
  dev_out=$(dev vp-devcontainer enroll "$dev_code" 2>&1)
  echo "$dev_out" >"$dc/dev-enroll.log"
  dev_tok=$(dk exec -u 0 vp-kit-dev cat /vp/machine/token 2>/dev/null)
  dev_tok=${dev_tok:-no-token-read}
  check "devcontainer feature: the image builds with the feature, the remote user's vp-devcontainer enroll CODE enrolls and vp up starts as the vp user" "token 1 vp" \
    "$(kit_token_state dc-dev | cut -d' ' -f1) $(grep -c 'this container is a vp machine' <<<"$dev_out") $(dk exec -u 0 vp-kit-dev sh -c 'stat -c %U /proc/$(cat /vp/up.pid)' 2>/dev/null)"
  check "devcontainer feature: bash as the remote user gets the real value swapped in (compared by hash)" "$(kit_hash "Bearer $real_github")" \
    "$(dc_swap -u dev vp-kit-dev bash -c 'curl -s -X POST -H "Authorization: Bearer $GITHUB_TOKEN" https://httpbin.org/anything/dc/x')"
  check "devcontainer feature: the remote user can't read the machine token, and the one-time code is gone from the inbox" "denied absent" \
    "$(dev cat /vp/machine/token >/dev/null 2>&1 && echo readable || echo denied) $(dk exec -u 0 vp-kit-dev sh -c 'test -e /vp/inbox/code && echo present || echo absent')"
  check "devcontainer feature: another user in the container is refused by vp up's relay" "relay_refused" \
    "$(dk exec -u nobody vp-kit-dev sh -c '. /vp/env; curl -s -m 10 "$VP_UP/v1/catalog"' | jq -r .error 2>/dev/null)"
  check "devcontainer feature: the token is in neither the image's layers nor the container's environment" "0 0 0" \
    "$(dk save vp-kit-dev | grep -caF -e "$dev_tok" -e "$dev_code") $(dk inspect vp-kit-dev -f '{{json .Config.Env}}' | grep -cF "$dev_tok") $(dev bash -c env | grep -cF "$dev_tok")"
  dk restart vp-kit-dev >/dev/null && dev vp-devcontainer up >/dev/null 2>&1
  check "devcontainer feature: after a restart, the entrypoint starts vp up again from the enrollment in the volume" "$(kit_hash "Bearer $real_github")" \
    "$(dc_swap -u dev vp-kit-dev bash -c 'curl -s -X POST -H "Authorization: Bearer $GITHUB_TOKEN" https://httpbin.org/anything/dc/x')"
  check "devcontainer: no real value in either container or volume" "0" \
    "$(for c in vp-kit-sidecar vp-kit-agent vp-kit-dev; do dk exec -u 0 $c sh -c 'grep -rlaF -e "$1" -e "$2" /vp /vp-shared /home /tmp 2>/dev/null' _ "$real_openai" "$real_github"; done | wc -l)"
  dc_clean
  dk rmi -f vp-kit-sidecar vp-kit-agent vp-kit-dev >/dev/null 2>&1
  kit_forget dc-sidecar
  kit_forget dc-dev
  kit_down
fi
