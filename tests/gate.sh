#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")"

dry='' full='' base=origin/main
while (($#)); do
  case $1 in
    --dry-run) dry=1 ;;
    --full) full=1 ;;
    *) base=$1 ;;
  esac
  shift
done

./lint/no-comments.py || exit 1
below_e2e_priority=(nice -n 19)
docs_build='' docs_log=''
build_docs_beside_e2e() {
  docs_log=$(mktemp)
  (cd ../docs/site && "${below_e2e_priority[@]}" npm ci --ignore-scripts --no-fund && "${below_e2e_priority[@]}" npm run build) >"$docs_log" 2>&1 &
  docs_build=$!
}
stop_docs_build() { [[ -z $docs_build ]] || pkill -P "$docs_build" 2>/dev/null; [[ -z $docs_build ]] || kill "$docs_build" 2>/dev/null; }
trap 'stop_docs_build; exit 130' INT TERM
finish() {
  local code=$1
  if [[ -n $docs_build ]]; then
    wait "$docs_build" || { code=1; echo "gate: docs: the build failed"; }
    cat "$docs_log"
    rm -f "$docs_log"
  fi
  exit "$code"
}
status=$({
  git diff --name-status "$base"...HEAD
  git diff --name-status HEAD
  git -C .. ls-files --others --exclude-standard | awk '{ print "A\t" $0 }'
})
changed=$(cut -f2- <<<"$status" | tr '\t' '\n' | sort -u)
if [[ ! $full ]] && ! ./lint/docs-reached.sh <<<"$status"; then
  echo "gate: docs: no documentation source changed and no file was removed; not built"
elif [[ $dry ]]; then
  echo "gate: docs: locked install, source/link checks, static build and output scan"
else
  build_docs_beside_e2e
fi
if [[ $full ]]; then
  echo "gate: full coverage on openbao and hashicorp"
  [[ $dry ]] && exit 0
  ./e2e.sh
  finish $?
fi

core=(proxy grants leak)
every=(all)
stores=(oauth aws-store bws vault store-switch)
sections=() hashicorp=''
add() { sections+=("$@"); }

while IFS= read -r f; do
  [[ -n $f ]] || continue
  case $f in
    docs/site/*) ;;
    *.md | LICENSE | THIRD_PARTY_NOTICES | fuzz/* | .github/* | NOTICE) ;;
    tests/smoke/lib.sh | tests/smoke.sh | tests/e2e.sh | tests/parallel.py | tests/gate.sh | tests/setup.sh | tests/start.sh | tests/fakes/upstream.py | Cargo.lock)
      add "${every[@]}"; hashicorp=1 ;;
    tests/smoke/[0-9][0-9]-*.sh)
      s=${f#tests/smoke/[0-9][0-9]-}; add "${s%.sh}"
      case $s in vault.sh | aws-store.sh | store-switch.sh) hashicorp=1 ;; esac ;;
    tests/probes/syscall-trace.c) add grant-faults ;;
    tests/smoke/nanocode.sh | tests/fakes/relay.py | tests/fakes/fake-model.py | crates/vp-machine/src/up.rs | crates/vp/src/peer.rs | crates/vp-machine/src/peer.rs) add nanocode notailnet ;;
    tests/vm/notailnet.sh | crates/vp-machine/src/tls.rs) add notailnet ;;
    kits/mcp/* | tests/fakes/mcp-upstream.py) add mcp ;;
    tests/smoke/kits.sh | kits/* | crates/vp-machine/src/kits.rs) add harnesses devcontainer actions sandboxes groups ;;
    crates/vp/src/endpoint.rs | crates/vp-machine/src/run.rs) add runtime install nanocode notailnet harnesses actions sandboxes mcp run-identity groups ;;
    crates/vp/src/session.rs | tests/probes/run-identity.py) add run-identity runtime machine-client log ui nanocode notailnet ;;
    crates/vp-machine/src/lib.rs) add names machine-client nanocode grant-faults ;;
    crates/vp-machine/src/pair.rs) add pair machine-client ;;
    crates/vp-machine/src/check.rs) add check machine-client ;;
    crates/vp-machine/src/*) add machine-client ;;
    crates/vp/src/secret.rs) add secret-source ;;
    crates/vp/src/machine_key.rs) add machine-key groups ;;
    crates/vp/src/groups.rs) add groups ask ui-grant machine-key ;;
    crates/vp/src/check.rs) add check ;;
    crates/vp/src/supervise.rs) add ui setup ;;
    crates/vp/src/audit.rs) add log ask run-identity ui ui-machines grant-faults ;;
    tests/smoke/usage.py) add ui log ;;
    crates/vp/src/backup.rs) add backup placeholder ;;
    crates/vp/src/catalog.rs) add catalog ;;
    crates/vp/src/list.rs) add list ask ;;
    crates/vp/src/ask.rs) add ask list ui groups ;;
    crates/vp/src/trial.rs | tests/vm/try-vm.sh) add try ;;
    crates/vp/src/presets.rs) add presets aws-preset rules preset-refusals ui signing ;;
    crates/vp/src/openapi.rs) add presets aws-preset rules preset-refusals ui ;;
    crates/vp/src/signing.rs | tests/signing/*) add signing ;;
    crates/vp/src/tailscale.rs | tests/fakes/fake-tailscale) add import ui-tailnet ui-machines ;;
    crates/vp/src/ui.rs | crates/vp/src/ui/*) add ui ui-tailnet ui-grant ui-machines names ask oauth2 groups ;;
    crates/vp/src/oauth.rs | crates/vp/src/oauth/* | tests/fakes/mock-github.py | tests/fakes/mock-oauth.py) add "${stores[@]}" oauth2 backup; hashicorp=1 ;;
    crates/vp/src/store.rs) add "${stores[@]}" catalog ui-grant signing; hashicorp=1 ;;
    crates/vp/src/store/fake.rs) add "${stores[@]}" catalog ui-grant; hashicorp=1 ;;
    crates/vp/src/store/op.rs | tests/fakes/fake-op) add oauth catalog ui-grant store-switch ;;
    crates/vp/src/store/bws.rs | tests/fakes/fake-bws) add bws store-switch ;;
    crates/vp/src/store/vault.rs) add vault store-switch; hashicorp=1 ;;
    crates/vp/src/store/aws.rs | tests/fakes/mock-aws-sm.* | tests/probes/sigv4-verify.py) add aws-store aws-preset store-switch; hashicorp=1 ;;
    Cargo.toml | crates/*/Cargo.toml) add catalog ;;
    crates/vp/src/fuzz.rs) ;;
    crates/vp/src/main.rs | crates/vp/src/lib.rs | crates/vp/src/cli.rs | crates/vp/src/grants.rs | crates/vp/src/proxy_config.rs) add allowlist list rules names placeholder upgrade grant-faults signing run-identity groups ;;
    iron-proxy/*) add rules presets aws-preset allowlist bws notailnet mcp signing run-identity ;;
    install/iron-proxy.base.yaml) add rules presets aws-preset allowlist bws notailnet mcp ;;
    install/machine.sh) add list nanocode ;;
    install/* | release/* | tests/vm/* | tests/installer/* | tests/lint/* | tests/soak/* | tests/vp.schema | .gitignore | .agents/*) ;;
    *) add "${every[@]}"; hashicorp=1 ;;
  esac
done <<<"$changed"

if ((${#sections[@]} == 0)); then
  echo "gate: no change reaches the e2e suite; comments check passed"
  finish 0
fi
profiles=(openbao)
[[ $hashicorp ]] && profiles+=(hashicorp)
if [[ " ${sections[*]} " == *" all "* ]]; then
  run=()
else
  run=($(printf '%s\n' "${core[@]}" "${sections[@]}" | awk '!seen[$0]++'))
fi
echo "gate: ${profiles[*]}: ${run[*]:-every section}"
[[ $dry ]] && exit 0
./e2e.sh "${profiles[@]}" "${run[@]}"
finish $?
