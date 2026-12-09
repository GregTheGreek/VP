ts=$(mktemp)
ts_status() {
  cat <<JSON
{"BackendState": "Running", "MagicDNSSuffix": "tail1a2b3.ts.net",
 "Self": {"HostName": "broker", "DNSName": "smoke-ts-broker.tail1a2b3.ts.net.", "Tags": ["tag:agent"], "TailscaleIPs": ["100.101.102.103", "fd7a:115c:a1e0::1"]},
 "Peer": {"nodekey:2222": {"HostName": "Smoke VM", "DNSName": "smoke-ts-vm.tail1a2b3.ts.net.", "Tags": $2, "TailscaleIPs": ["$1", "fd7a:115c:a1e0::2"], "Online": true},
          "nodekey:4444": {"HostName": "Owner Laptop", "DNSName": "smoke-ts-laptop.tail1a2b3.ts.net.", "TailscaleIPs": ["100.101.102.104", "fd7a:115c:a1e0::4"]},
          "nodekey:3333": {"HostName": "pending", "DNSName": "smoke-ts-pending.tail1a2b3.ts.net.", "Tags": ["tag:agent"], "TailscaleIPs": null}}}
JSON
}
ts_list() { $vp machine list | awk '/^smoke-ts-/ {print $1}' | sort | paste -sd,; }
ts_status 127.0.0.2 '["tag:agent"]' >"$ts"
check "import: --dry-run lists the new machine and changes nothing" "1 " \
  "$($vp machine import --dry-run "$ts" | grep -c '^  smoke-ts-vm') $(ts_list)"
noyes=$($vp machine import "$ts" 2>&1 </dev/null); noyes_rc=$?
check "import: no terminal and no --yes adds nothing and fails" "1 " "$((noyes_rc != 0)) $(ts_list)"
check "import: the refusal lists the new machine and names --yes" "1 1" \
  "$(grep -c '^  smoke-ts-vm' <<<"$noyes") $(grep -c 'rerun with --yes' <<<"$noyes")"
check "import: prompt answered n adds nothing" "1 " \
  "$(printf 'n\n' | script -qec "$vp machine import $ts" /dev/null | grep -c 'Add them? \[y/N\]') $(ts_list)"
imported=$(printf 'y\n' | script -qec "$vp machine import $ts" /dev/null)
check "import: only the tag:agent peer is added (not the tagged broker, not the untagged laptop)" "added smoke-ts-vm" \
  "$(grep -o 'added  *smoke-ts-[a-z]*' <<<"$imported" | awk '{print $1, $2}' | paste -sd,)"
other_tok=$(enroll_other <<<"$imported")
check "import: the new machine enrolls with the code import printed" "vpm_" "${other_tok:0:4}"
check "import: registry after import" "smoke-ts-vm" "$(ts_list)"
ph=$($vp grant mock-openai-key --machine smoke-ts-vm --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
check "import: grant on imported machine works from its IP" "200 Bearer $real_openai" "$(from_other "$ph")"
check "import: an IP change applies without --yes, and is printed" "updated smoke-ts-vm" \
  "$(ts_status 127.0.0.3 '["tag:agent"]' | $vp machine import - | awk '$1 == "updated" {print $1, $2}')"
check "import: changed IP updates allow_from" "1" "$(grep -c 'allow_from: \["127.0.0.3", "fd7a:115c:a1e0::2"\]' .state/iron-proxy.yaml)"
check "import: old IP rejected after update" "403 credential_wrong_machine" "$(from_other "$ph")"
$vp machine add smoke-ts-broker 100.101.102.103 >/dev/null
untag=$(ts_status 127.0.0.2 '["tag:other"]' | $vp machine import - 2>&1 >/dev/null)
check "import: an untagged machine is reported, not dropped silently" "1" "$(grep -c 'smoke-ts-vm is no longer tagged tag:agent; it stays registered' <<<"$untag")"
check "import: a registered broker is reported too" "1" "$(grep -c 'smoke-ts-broker is this broker' <<<"$untag")"
check "import: without --prune both stay registered" "smoke-ts-broker,smoke-ts-vm" "$(ts_list)"
check "import: VP_IMPORT_TAG picks another tag" "updated smoke-ts-vm" \
  "$(ts_status 127.0.0.2 '["tag:other"]' | VP_IMPORT_TAG=tag:other $vp machine import - 2>/dev/null | awk '$1 == "updated" {print $1, $2}')"
check "import: grant works again at the re-imported IP" "200 Bearer $real_openai" "$(from_other "$ph")"
check "import: --prune removes what no longer matches" "removed smoke-ts-broker,removed smoke-ts-vm" \
  "$(ts_status 127.0.0.2 '[]' | $vp machine import --prune - | awk '$1 == "removed" {print $1, $2}' | sort | paste -sd,)"
check "import: after --prune" "" "$(ts_list)"
check "import: pruned machine's placeholder fails closed" "403" "$(from_other "$ph" | cut -d' ' -f1)"
check "import: no tag and no --name is refused" "1" "$($vp machine import --tag '' "$ts" 2>&1 | grep -c 'name the nodes to import with --name')"
check "import: no tag imports only --name nodes" "added smoke-ts-laptop" \
  "$(VP_IMPORT_TAG= $vp machine import --yes --name smoke-ts-laptop "$ts" | awk '$1 == "added" {print $1, $2}' | paste -sd,)"
check "import: --name of the broker is refused" "1" "$($vp machine import --name smoke-ts-broker "$ts" 2>&1 | grep -c 'that is this broker')"
check "import: --name of an unknown node is refused" "1" "$($vp machine import --name smoke-ts-nope "$ts" 2>&1 | grep -c 'no node with that name')"
check "import: malformed JSON fails" "1" "$(echo '{"Peer": {' | $vp machine import - 2>&1 | grep -c 'invalid JSON')"
ts_status 127.0.0.2 '["tag:agent"]' | $vp machine import --yes - >/dev/null 2>&1
$vp grant mock-openai-key --machine smoke-ts-vm --var SMOKE_PRUNE_KEY --host httpbin.org >/dev/null 2>&1
ts_status 127.0.0.2 '[]' | $vp machine import --prune - >/dev/null 2>&1
check "import: --prune revokes a pruned machine's grants, as vp machine rm does, so a node re-imported under its name can't use them" "0" \
  "$($vp list --json | jq '[.grants[] | select(.machine == "smoke-ts-vm" and .status == "active")] | length')"
$vp revoke --machine smoke-ts-vm >/dev/null 2>&1
for m in $($vp machine list | awk '/^smoke-ts-/ {print $1}'); do $vp machine rm "$m" >/dev/null; done; rm -f "$ts"
