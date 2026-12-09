. ./smoke/kits.sh
kit_tls_up 127.0.0.1
hv_cache=${XDG_CACHE_HOME:-$HOME/.cache}/vp/harness
if [[ ! -x $hv_cache/node_modules/.bin/claude || ! -x $hv_cache/node_modules/.bin/codex ]]; then
  mkdir -p "$hv_cache"
  npm i --no-audit --no-fund --prefix "$hv_cache" @anthropic-ai/claude-code@2.1.331 @openai/codex@0.172.0 >"$kit_dir/npm.log" 2>&1
fi
hv_claude=$hv_cache/node_modules/.bin/claude hv_codex=$hv_cache/node_modules/.bin/codex
real_anthropic=$(cat .state/vault/mock-anthropic-key)

hv_install() {
  local name=$1 h=$kit_dir/$1
  rm -rf "$h" && mkdir -p "$h/home" "$h/proj"
  env -u VP_TOKEN_FILE VP_BROKER=$kit_broker VP_PIN=$kit_pin VP_ENROLL=$(kit_machine "$name") VP_HOME=$h/home/.local/share/vp HOME=$h/home \
    ../kits/install-user.sh >"$h/install.log" 2>&1
}
hv_env() {
  local h=$kit_dir/$1
  shift
  env -i PATH="$h/home/.local/share/vp/bin:$PATH" HOME="$h/home" LANG=C.UTF-8 TERM=dumb "$@"
}
hv_up_wait() { for _ in $(seq 100); do [[ -s $1 ]] && break; sleep 0.1; done; }
hv_audit() { sleep 1; VP_AUDIT_LOG="$kit_dir/proxy.log" $vp audit --grant "$1" | awk -F'\t' -v e="$2" '$4 == e {print $4, $6; exit}'; }

hv_install hv-claude
cl_ph=$($vp grant mock-anthropic-key --machine hv-claude --provider anthropic 2>/dev/null | grep -m1 -oE 'ph_[A-Za-z0-9_]+')
cl_gh=$($vp grant mock-github-token --machine hv-claude --var GH_TOKEN --host httpbin.org --path '/anything/gh/*' 2>/dev/null | grep -m1 -oE 'ph_[A-Za-z0-9_]+')
cl_mcp=$($vp grant mock-openai-key --machine hv-claude --var MCP_TOKEN --host httpbin.org --path '/anything/mcp/*' 2>/dev/null | grep -m1 -oE 'ph_[A-Za-z0-9_]+')
kit_reload
cl_setup=$(cd "$kit_dir/hv-claude/proj" && hv_env hv-claude vp setup claude 2>&1)
check "kits: vp setup claude writes vp's instructions into the project's and the user's CLAUDE.md and finds the anthropic grant" "2 2 1" \
  "$(grep -l 'On Claude Code' "$kit_dir/hv-claude/proj/CLAUDE.md" "$kit_dir/hv-claude/home/.claude/CLAUDE.md" | wc -l) $(grep -c 'credential_revoked' "$kit_dir/hv-claude/proj/CLAUDE.md" "$kit_dir/hv-claude/home/.claude/CLAUDE.md" | awk -F: '{s += ($2 > 0)} END {print s}') $(grep -c '^ANTHROPIC_API_KEY: granted' <<<"$cl_setup")"
check "kits: vp setup claude prints the one command that starts Claude Code under vp" "1" "$(grep -c 'vp up -- claude' <<<"$cl_setup")"
cat >"$kit_dir/hv-claude/session.mjs" <<'EOF'
import { existsSync } from "node:fs";
import { createHash } from "node:crypto";
const [, , mark] = process.argv;
const messages = async () => {
  const r = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: { "x-api-key": process.env.ANTHROPIC_API_KEY, "anthropic-version": "2023-06-01", "content-type": "application/json" },
    body: JSON.stringify({ model: "claude-haiku-5-5", max_tokens: 8, messages: [{ role: "user", content: "hi" }] }),
  });
  const body = await r.json().catch(() => ({}));
  return `${r.status} ${body.error?.type ?? body.error ?? ""}`;
};
const echo = async (path, token) => {
  const r = await fetch(`https://httpbin.org/anything/${path}`, { method: "POST", headers: { authorization: `Bearer ${token}` } });
  const j = await r.json();
  const real = Buffer.from(Buffer.from(j.received.Authorization, "base64").toString(), "base64").toString();
  return createHash("sha256").update(real).digest("hex");
};
console.log("MSG " + (await messages()));
console.log("GH " + (await echo("gh/repos", process.env.GH_TOKEN)));
console.log("MCP " + (await echo("mcp/rpc", process.env.MCP_TOKEN)));
while (!existsSync(mark)) await new Promise((r) => setTimeout(r, 100));
console.log("AFTER " + (await messages()));
EOF
rm -f "$kit_dir/hv-claude/revoked"
(cd "$kit_dir/hv-claude/proj" && hv_env hv-claude CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 timeout --foreground 120 vp up -- node "$kit_dir/hv-claude/session.mjs" "$kit_dir/hv-claude/revoked" >"$kit_dir/hv-claude/session.out" 2>"$kit_dir/hv-claude/session.err") &
cl_session=$!
for _ in $(seq 200); do grep -q '^MCP ' "$kit_dir/hv-claude/session.out" 2>/dev/null && break; sleep 0.1; done
check "kits: under vp up, Claude Code's model call carries the placeholder and the proxy swaps it (a mock key, so Anthropic answers 401)" "MSG 401 authentication_error|swapped 401" \
  "$(grep '^MSG ' "$kit_dir/hv-claude/session.out")|$(hv_audit "$cl_ph" swapped)"
check "kits: Claude Code's gh and an MCP server over HTTP get their placeholders swapped for the real values (compared by hash)" \
  "$(kit_hash "Bearer $real_github") $(kit_hash "Bearer $real_openai")" \
  "$(sed -n 's/^GH //p' "$kit_dir/hv-claude/session.out") $(sed -n 's/^MCP //p' "$kit_dir/hv-claude/session.out")"
$vp revoke "$cl_ph" >/dev/null
kit_reload
touch "$kit_dir/hv-claude/revoked"
wait $cl_session
check "kits: a revoke during a Claude Code session makes its next model call fail with credential_revoked" "AFTER 403 credential_revoked" \
  "$(grep '^AFTER ' "$kit_dir/hv-claude/session.out")"
if [[ -x $hv_claude ]]; then
  cl_ph=$($vp grant mock-anthropic-key --machine hv-claude --provider anthropic 2>/dev/null | grep -m1 -oE 'ph_[A-Za-z0-9_]+')
  kit_reload
  cl_real=$(cd "$kit_dir/hv-claude/proj" && hv_env hv-claude CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 timeout --foreground 90 vp up -- "$hv_claude" -p "say hi" 2>&1)
  check "kits: the real Claude Code (2.1.331) under vp up sends the placeholder as x-api-key and the proxy swaps it" "swapped 401" "$(hv_audit "$cl_ph" swapped)"
  $vp revoke "$cl_ph" >/dev/null
  kit_reload
  cl_real=$(cd "$kit_dir/hv-claude/proj" && hv_env hv-claude CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 timeout --foreground 90 vp up -- env ANTHROPIC_API_KEY="$cl_ph" "$hv_claude" -p "say hi" 2>&1)
  echo "$cl_real" >"$kit_dir/hv-claude/claude-after.out"
  check "kits: after a revoke, the real Claude Code still holding the old placeholder fails with credential_revoked (Claude prints the refusal's message; the audit has the code)" "API Error: 403 rejected:revoked 403" \
    "$(grep -o 'API Error: 403' <<<"$cl_real" | head -1) $(sleep 1; VP_AUDIT_LOG="$kit_dir/proxy.log" $vp audit --grant "$cl_ph" | awk -F'\t' '$5 ~ /POST api.anthropic.com\/v1\/messages/ {print $4, $6}' | tail -1)"
else
  check "kits: the pinned Claude Code was installed for the real-harness check" "installed" "missing ($(tail -1 "$kit_dir/npm.log" 2>/dev/null))"
fi
check "kits: no real value or machine token in Claude Code's project, config or output" "" \
  "$(grep -rlaF -e "$real_anthropic" -e "$real_github" -e "$real_openai" -e "$(cat "$kit_dir/hv-claude/home/.local/share/vp/token" 2>/dev/null || echo none)" "$kit_dir/hv-claude/proj" "$kit_dir/hv-claude/home/.claude" "$kit_dir/hv-claude/session.out" | paste -sd' ')"
kit_forget hv-claude

hv_install hv-codex
cx_ph=$($vp grant mock-openai-key --machine hv-codex --provider openai 2>/dev/null | grep -m1 -oE 'ph_[A-Za-z0-9_]+')
kit_reload
cx_setup=$(cd "$kit_dir/hv-codex/proj" && hv_env hv-codex vp setup codex 2>&1; cd "$kit_dir/hv-codex/proj" && hv_env hv-codex vp setup codex >/dev/null 2>&1)
check "kits: vp setup codex writes AGENTS.md for the project and ~/.codex, adds the openai-vp provider once, and finds the openai grant" "2 1 1 1" \
  "$(grep -l 'On Codex' "$kit_dir/hv-codex/proj/AGENTS.md" "$kit_dir/hv-codex/home/.codex/AGENTS.md" | wc -l) $(grep -c '^\[model_providers.openai-vp\]$' "$kit_dir/hv-codex/home/.codex/config.toml") $(grep -c '^OPENAI_API_KEY: granted' <<<"$cx_setup") $(grep -c 'vp up -- codex -c model_provider=openai-vp' <<<"$cx_setup")"
cx_env=$(cd "$kit_dir/hv-codex/proj" && hv_env hv-codex timeout --foreground 30 vp up -- bash -c 'echo "$OPENAI_API_KEY ${CODEX_CA_CERTIFICATE:+ca} ${HTTPS_PROXY%%:*}"' 2>/dev/null)
check "kits: under vp up, Codex gets its placeholder, CODEX_CA_CERTIFICATE and the relay as its proxy" "$cx_ph ca http" "$cx_env"
if [[ -x $hv_codex ]]; then
  (cd "$kit_dir/hv-codex/proj" && git init -q . && hv_env hv-codex timeout --foreground 90 vp up -- "$hv_codex" exec -c model_provider=openai-vp --skip-git-repo-check "say hi" >"$kit_dir/hv-codex/codex.out" 2>&1)
  check "kits: the real Codex (0.172.0) under vp up, with the openai-vp provider, sends the placeholder and the proxy swaps it (a mock key, so OpenAI answers 401)" "swapped 401" "$(hv_audit "$cx_ph" swapped)"
else
  check "kits: the pinned Codex was installed for the real-harness check" "installed" "missing ($(tail -1 "$kit_dir/npm.log" 2>/dev/null))"
fi
check "kits: no real value or machine token in Codex's project, config or output" "" \
  "$(grep -rlaF -e "$real_openai" -e "$(cat "$kit_dir/hv-codex/home/.local/share/vp/token")" "$kit_dir/hv-codex/proj" "$kit_dir/hv-codex/home/.codex" "$kit_dir/hv-codex/codex.out" 2>/dev/null | paste -sd' ')"
kit_forget hv-codex

hv_install hv-cursor
cu_ph=$($vp grant mock-github-token --machine hv-cursor --var GITHUB_TOKEN --host httpbin.org --path '/anything/cursor/*' 2>/dev/null | grep -m1 -oE 'ph_[A-Za-z0-9_]+')
kit_reload
cu_setup=$(cd "$kit_dir/hv-cursor/proj" && hv_env hv-cursor vp setup cursor 2>&1; cd "$kit_dir/hv-cursor/proj" && hv_env hv-cursor vp setup cursor >/dev/null 2>&1)
check "kits: vp setup cursor writes the project's AGENTS.md and one line in ~/.bashrc and ~/.zshenv, once" "1 1 1 1" \
  "$(grep -c 'On Cursor' "$kit_dir/hv-cursor/proj/AGENTS.md") $(grep -c VP_ENV_FILE "$kit_dir/hv-cursor/home/.bashrc") $(grep -c VP_ENV_FILE "$kit_dir/hv-cursor/home/.zshenv") $(grep -c 'BASH_ENV=' <<<"$cu_setup")"
setsid env -i PATH="$kit_dir/hv-cursor/home/.local/share/vp/bin:$PATH" HOME="$kit_dir/hv-cursor/home" vp up --env "$kit_dir/hv-cursor/home/.config/vp/env" >"$kit_dir/hv-cursor/up.log" 2>&1 &
kit_track $!
hv_up_wait "$kit_dir/hv-cursor/home/.config/vp/env"
cu_call='curl -s -X POST -H "Authorization: Bearer $GITHUB_TOKEN" https://httpbin.org/anything/cursor/x | jq -r ".received.Authorization | @base64d | @base64d"'
cu_vars=(VP_ENV_FILE="$kit_dir/hv-cursor/home/.config/vp/env" BASH_ENV="$kit_dir/hv-cursor/home/.config/vp/env")
check "kits: a Cursor terminal (interactive bash that reads ~/.bashrc) and a Cursor agent command (non-interactive bash that reads BASH_ENV) both get the real value swapped in (compared by hash)" \
  "$(kit_hash "Bearer $real_github") $(kit_hash "Bearer $real_github")" \
  "$(kit_hash "$(hv_env hv-cursor "${cu_vars[@]}" bash -i -c "$cu_call" 2>/dev/null)") $(kit_hash "$(hv_env hv-cursor "${cu_vars[@]}" bash -c "$cu_call")")"
check "kits: neither Cursor shell has the machine token in its environment" "0 0" \
  "$(hv_env hv-cursor "${cu_vars[@]}" bash -i -c 'env' 2>/dev/null | grep -cF "$(cat "$kit_dir/hv-cursor/home/.local/share/vp/token")") $(hv_env hv-cursor "${cu_vars[@]}" bash -c 'env' | grep -cF "$(cat "$kit_dir/hv-cursor/home/.local/share/vp/token")")"
kit_forget hv-cursor
kit_down
