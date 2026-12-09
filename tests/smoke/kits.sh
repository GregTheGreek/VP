kit_dir=$PWD/.state/kits
kit_pids=()
kit_track() { kit_pids+=("$1"); echo "$1" >>"$PWD/.state/kit.pids"; }
kit_vp=$PWD/../target/release/vp
kit_mc=$PWD/../target/release/vp-machine

kit_tls_up() {
  local addr=${1:-127.0.0.1}
  kit_addr=$addr
  kit_broker=https://$addr:29194 kit_proxy=https://$addr:28943
  mkdir -p "$kit_dir" && chmod 700 "$kit_dir"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$kit_dir/server.key" -subj /CN=broker -out "$kit_dir/server.csr" 2>/dev/null
  openssl x509 -req -in "$kit_dir/server.csr" -CA .state/ca/ca.crt -CAkey .state/ca/ca.key -CAcreateserial -CAserial "$kit_dir/serial" -days 2 -sha256 \
    -extfile <(printf 'subjectAltName=IP:%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "$addr") -out "$kit_dir/server.crt" 2>/dev/null
  kit_pin=$(openssl x509 -in "$kit_dir/server.crt" -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64)
  HTTPS_PROXY=http://127.0.0.1:18781 HTTP_PROXY=http://127.0.0.1:18781 NO_PROXY=localhost,127.0.0.1 SSL_CERT_FILE=$PWD/.state/upstream/trust.pem \
    IRON_PROXY_UPSTREAM_DENY_CIDRS=169.254.169.254/32,fd00:ec2::254/128,fd20:ce::254/128 \
    IRON_MANAGEMENT_API_KEY=$(cat .state/mgmt-token) IRON_PROXY_TUNNEL_LISTEN=$addr:28943 \
    IRON_PROXY_TUNNEL_TLS_CERT="$kit_dir/server.crt" IRON_PROXY_TUNNEL_TLS_KEY="$kit_dir/server.key" \
    IRON_PROXY_HTTP_LISTEN=127.0.0.1:28181 IRON_PROXY_HTTPS_LISTEN=127.0.0.1:28544 IRON_METRICS_LISTEN=127.0.0.1:29190 IRON_MANAGEMENT_LISTEN=127.0.0.1:29192 \
    setsid .state/bin/iron-proxy -config .state/iron-proxy.yaml >"$kit_dir/proxy.log" 2>&1 &
  kit_track $!
  mkdir -p "$kit_dir/dist"
  cp "${kit_client:-$kit_mc}" "$kit_dir/dist/vp-$(uname -s | tr A-Z a-z)-$(uname -m | sed 's/amd64/x86_64/; s/arm64/aarch64/')"
  (cd "$kit_dir/dist" && sha256sum vp-* >SHA256SUMS)
  VP_DIST="$kit_dir/dist" VP_TLS_CERT="$kit_dir/server.crt" VP_TLS_KEY="$kit_dir/server.key" VP_BROKER=${kit_public_broker:-$kit_broker} VP_PROXY=${kit_public_proxy:-$kit_proxy} VP_MGMT=127.0.0.1:29192 \
    setsid "$kit_vp" serve --listen "$addr:29194" --interval 3600 >"$kit_dir/serve.log" 2>&1 &
  kit_track $!
  for _ in $(seq 60); do grep -q 'tunnel proxy starting' "$kit_dir/proxy.log" && grep -q 'env endpoint' "$kit_dir/serve.log" && break; sleep 0.25; done
}

kit_reload() { VP_MGMT=127.0.0.1:29192 "$kit_vp" apply >/dev/null; }

kit_down() {
  for p in "${kit_pids[@]}"; do kill -- -"$p" 2>/dev/null; done
  kit_pids=()
  rm -f .state/kit.pids
  sleep 0.3
  rm -rf "$kit_dir"
}

kit_machine() {
  "$kit_vp" revoke --machine "$1" >/dev/null 2>&1
  "$kit_vp" machine rm "$1" >/dev/null 2>&1
  VP_BROKER=$kit_broker VP_TLS_CERT="$kit_dir/server.crt" "$kit_vp" machine add "$1" any 2>&1 | grep -m1 -oE 'vpe_[0-9a-f]+'
}

kit_grant() {
  local machine=$1 secret=$2 var=$3 path=$4
  shift 4
  "$kit_vp" grant "$secret" --machine "$machine" --var "$var" --host httpbin.org --path "$path" "$@" 2>/dev/null | grep -m1 -oE 'ph_[A-Za-z0-9_]+'
  kit_reload
}

kit_hash() { printf '%s' "$1" | sha256sum | cut -c1-64; }

kit_received() { jq -r "(.received[\"$1\"] | values | @base64d | @base64d)" 2>/dev/null; }

kit_forget() {
  "$kit_vp" revoke --machine "$1" >/dev/null 2>&1
  "$kit_vp" machine rm "$1" >/dev/null 2>&1
}

kit_token_state() { "$kit_vp" machine list | awk -F'\t' -v m="$1" '$1 == m {print $3}'; }
