#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH"
vault=${VP_TS_VAULT:?set VP_TS_VAULT to the 1Password vault that holds the Tailscale auth key}

if [[ -z "${TS_AUTHKEY_FILE:-}" ]]; then
  command -v op >/dev/null || { echo "install the 1Password CLI (2.18+) first" >&2; exit 1; }
  [[ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]] || { echo "set OP_SERVICE_ACCOUNT_TOKEN" >&2; exit 1; }
  id=${VP_TS_ITEM:-$(op item list --vault "$vault" --format json | python3 -c 'import json,sys
hits=[i for i in json.load(sys.stdin) if "tailscale" in i["title"].lower()]
print(hits[0]["id"] if len(hits)==1 else "")')}
  [[ -n "$id" ]] || { echo "no single item with Tailscale in its title in vault $vault (or set VP_TS_ITEM)" >&2; exit 1; }
  refs=$(op item get "$id" --vault "$vault" --format json | python3 -c 'import json,sys
f=[x for x in json.load(sys.stdin).get("fields",[]) if str(x.get("value","")).startswith("tskey-")]
print("\n".join(x["reference"] for x in sorted(f, key=lambda x: x.get("label",""))))')
  [[ -n "$refs" ]] || { echo "item $id in $vault has no field holding a tskey- value" >&2; exit 1; }
  d=$(mktemp -d) && chmod 700 "$d"
  trap 'rm -rf "$d"' EXIT
  (umask 077; : >"$d/key")
  while read -r ref; do
    (umask 077; op read --no-newline "$ref" >>"$d/key" && echo >>"$d/key") || { echo "op read failed for $ref" >&2; exit 1; }
  done <<<"$refs"
  chmod 600 "$d/key"
  export TS_AUTHKEY_FILE=$d/key
fi
./vm/multivm.sh
