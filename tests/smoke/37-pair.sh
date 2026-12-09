added=$($vp machine add smoke-pair any)
code=$(grep -o 'vpe_[0-9a-f]*' <<<"$added" | head -1)
check "pair: vp machine add prints a line without the code that asks for it" "1 0" \
  "$(grep -c "curl -sS 'http://127.0.0.1:9094/v1/install?pair' | sh" <<<"$added") $(grep "install?pair" <<<"$added" | grep -c vpe_)"
dist=${VP_DIST:-../target/release/dist}; stub_dist=
[[ -f $dist/SHA256SUMS ]] || { mkdir -p "$dist" && echo "$(printf '0%.0s' {1..64})  vp-linux-x86_64" >"$dist/SHA256SUMS" && stub_dist=1; }
script=$(curl -s --interface 127.0.0.2 'http://127.0.0.1:9094/v1/install?pair')
[[ -n $stub_dist ]] && rm -f "$dist/SHA256SUMS" && rmdir "$dist" 2>/dev/null
check "pair: the pairing installer answers any address, with no credential in it" "1 1" \
  "$(grep -cx "pair='1'" <<<"$script") $(grep -cx 'cred=${VP_ENROLL:-}' <<<"$script")"
check "pair: the plain installer, the client build and the CA still need a credential" "403 403 403" \
  "$(for p in install 'vp?build=linux-x86_64' ca.crt; do curl -s -o /dev/null -w '%{http_code} ' --interface 127.0.0.2 "http://127.0.0.1:9094/v1/$p"; done | xargs)"
check "pair: run where nobody can type, the pairing installer stops and says to run it in a terminal" "1" \
  "$(f=$(mktemp); printf '%s\n' "$script" >"$f"; setsid -w sh "$f" 2>&1 </dev/null | grep -c 'run it in your own terminal, not through an agent'; rm -f "$f")"
check "pair: vp pair takes no code as an argument" "1" "$(../target/release/vp-machine pair "$code" 2>&1 | grep -c 'never pass it as an argument')"
pair_tok=$(mktemp)
check "pair: vp pair reads the code without a terminal from stdin and enrolls" "1 vpm" \
  "$(VP_TOKEN_FILE=$pair_tok setsid -w ../target/release/vp-machine pair <<<"$code" 2>&1 | grep -c 'enrolled: this is machine smoke-pair') $(cut -c1-3 "$pair_tok")"
rm -f "$pair_tok"
$vp machine rm smoke-pair >/dev/null
