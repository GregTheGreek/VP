install_traffic() {
  awk -v host="$1" -v start="$2" 'NR > start && index($0, "\"host\":\"" host "\"") {found=1} END {exit !found}' .state/audit.log
}
install() {
  local name=$1 host=$2 dir before out
  shift 2
  if ! command -v "$name" >/dev/null; then echo "SKIP  install: $name (not installed)"; return; fi
  dir=$(mktemp -d) before=$(wc -l <.state/audit.log)
  out=$(cd "$dir" && env XDG_CACHE_HOME="$dir/.c" npm_config_cache="$dir/.c/npm" npm_config_store_dir="$dir/.c/pnpm" \
    BUN_INSTALL_CACHE_DIR="$dir/.c/bun" UV_CACHE_DIR="$dir/.c/uv" PIP_NO_CACHE_DIR=1 CARGO_HOME="$dir/.c/cargo" \
    GOMODCACHE="$dir/.c/go" GOFLAGS=-modcacherw VP_CA="$here/.state/ca/ca.crt" VP_SCHEMA="$here/vp.schema" \
    timeout 300 "$here/$vp" run -- "$@" 2>&1)
  local code=$?
  wait_until 10 install_traffic "$host" "$before"
  if [[ $code != 0 ]]; then out="exit $code: $(tail -1 <<<"$out")"
  elif install_traffic "$host" "$before"; then out="ok via $host"
  else out="never reached $host through the proxy"; fi
  check "install: $name" "ok via $host" "$out"
  rm -rf "$dir"
}
install "pip" files.pythonhosted.org pip install -q --target t six
install "uv" files.pythonhosted.org uv pip install -q --target t six
install "npm" registry.npmjs.org npm install --no-audit --no-fund is-number
install "pnpm" registry.npmjs.org pnpm add is-number
install "bun" registry.npmjs.org bun add is-number
install "cargo" static.crates.io sh -c 'cargo new -q x && cd x && echo "itoa = \"1\"" >>Cargo.toml && cargo fetch -q'
PATH=$PATH:$(ls -d ~/.cache/vp/go*/bin 2>/dev/null | tail -1) \
  install "go" proxy.golang.org sh -c 'go mod init x 2>/dev/null && go get golang.org/x/text@v0.14.0'
check "install: a placeholder sent to a registry is refused" "rejected:outside_rules registry.npmjs.org" \
  "$($vp run -- curl -s -o /dev/null -H 'Authorization: Bearer ph_fixture_github_2b81d4c7a90e3f16' https://registry.npmjs.org/is-number
     sleep 1; $vp audit --grant ph_fixture_github_2b81d4c7a90e3f16 | tail -1 | awk -F'\t' '{split($5, d, "[ /]"); print $4, d[2]}')"

ph=$($vp grant mock-github-token --machine local --var REGISTRY_TOKEN --host httpbin.org \
  --path '/anything/registry/*' 2>/dev/null | cut -d= -f2)
reg=$(mktemp -d)
printf '%s\n' 'registry=https://httpbin.org/anything/registry/npm/' '//httpbin.org/anything/registry/npm/:_authToken=${REGISTRY_TOKEN}' >"$reg/.npmrc"
(cd "$reg" && REGISTRY_TOKEN=$ph VP_CA="$here/.state/ca/ca.crt" timeout 60 "$here/$vp" run -- npm view is-number version >/dev/null 2>&1)
(cd "$reg" && VP_CA="$here/.state/ca/ca.crt" timeout 60 "$here/$vp" run -- \
  pip download -q --no-cache-dir -d x --index-url "https://__token__:$ph@httpbin.org/anything/registry/pypi/simple/" six >/dev/null 2>&1)
rm -rf "$reg"
sleep 1
swapped() { $vp audit --grant "$ph" | awk -F'\t' -v p="$1" '$4 == "swapped" && index($5, p)' | wc -l | grep -q '^[1-9]' && echo swapped || echo "not swapped"; }
check "private registry: npm's Bearer token swapped" "swapped" "$(swapped /anything/registry/npm/is-number)"
check "private registry: pip's Basic auth (index URL) swapped" "swapped" "$(swapped /anything/registry/pypi/simple/six/)"
revoke_smoke_local
