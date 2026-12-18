other_tok=$($vp machine add smoke-grp 127.0.0.2 | enroll_other)
export VP_FAKE_STORE_A=$PWD/.fake-stores/a
for i in one two three four nohost; do
  mkdir -p "$VP_FAKE_STORE_A/Grp-$i"
  printf "MOCK-fakea-grp-$i" >"$VP_FAKE_STORE_A/Grp-$i/token"
  [[ $i == nohost ]] || printf https://httpbin.org/anything/grp >"$VP_FAKE_STORE_A/Grp-$i/.website"
  $vp secret add "smoke-grp-$i" "fakea:Grp-$i/token" >/dev/null
done
active() { $vp list | awk -F'\t' -v m=smoke-grp -v v="$1" '$2 == m && $4 == v && $8 !~ /^(revoked|expired)$/' | wc -l; }
grp_ph() { $vp env smoke-grp | grep "^$1=" | cut -d= -f2; }

check "group add: made on first use, unknown secrets refused" "1 1 0" \
  "$($vp group add dev smoke-grp-one smoke-grp-two | grep -c 'group dev created: 2 secret(s) added') $($vp group add dev nope 2>&1 | grep -c 'unknown secret nope') $($vp group list | grep -c nope)"
out=$($vp grant @dev --machine smoke-grp 2>&1)
check "group grant: one grant per member, each on its item's website" "SMOKE_GRP_ONE SMOKE_GRP_TWO 2" \
  "$(grep -o '^SMOKE_GRP_[A-Z]*=' <<<"$out" | tr -d = | paste -sd' ') $(grep -c 'for httpbin.org$' <<<"$out")"
check "group grant: a member's placeholder is swapped for its real value" "200 Bearer MOCK-fakea-grp-one" "$(from_other "$(grp_ph SMOKE_GRP_ONE)")"
check "group list: members and the machines that hold it" "dev|asks before giving new secrets|smoke-grp-one,smoke-grp-two|smoke-grp|-|dev" \
  "$($vp group list | grep '^dev' | tr '\t' '|')"

out=$($vp group add dev smoke-grp-three)
ask_id=$(uapi $ui/api/state | jq -r '.asks[] | select(.kind == "group" and .secret == "smoke-grp-three" and .status == "pending") | .id')
check "group add: a new member doesn't reach a holder, which gets an ask instead" "1 0 8" \
  "$(grep -c 'smoke-grp holds group dev: it gets smoke-grp-three once you approve' <<<"$out") $(active SMOKE_GRP_THREE) ${#ask_id}"
check "group ask: approving grants it on its item's website" "approved 1 200 Bearer MOCK-fakea-grp-three" \
  "$(uapi -d "id=$ask_id&action=approve" $ui/api/ask | jq -r .status) $(active SMOKE_GRP_THREE) $(from_other "$(grp_ph SMOKE_GRP_THREE)")"

$vp group follow dev >/dev/null
out=$($vp group add dev smoke-grp-four smoke-grp-nohost)
check "group follow: a new member is granted at once; one with no host is reported, not granted" "1 1 1 0" \
  "$(grep -c 'secret smoke-grp-four as SMOKE_GRP_FOUR for httpbin.org on smoke-grp' <<<"$out") $(active SMOKE_GRP_FOUR) $(grep -c "can't get smoke-grp-nohost" <<<"$out") $(active SMOKE_GRP_NOHOST)"
check "group follow: the grant is recorded as an approved ask" "approved" \
  "$(uapi $ui/api/state | jq -r '.asks[] | select(.kind == "group" and .secret == "smoke-grp-four") | .status')"

before=$($vp list | awk -F'\t' '$8 !~ /^(revoked|expired)$/' | wc -l)
$vp group add ops smoke-grp-one smoke-grp-nohost >/dev/null
out=$($vp grant @ops --machine smoke-grp 2>&1)
check "group grant: all or nothing, naming the member with no host" "1 1 $before" \
  "$(grep -c 'nothing granted to smoke-grp' <<<"$out") $(grep -c 'smoke-grp-nohost: no host' <<<"$out") $($vp list | awk -F'\t' '$8 !~ /^(revoked|expired)$/' | wc -l)"

$vp group add apis mock-openai-key mock-github-token >/dev/null
out=$($vp grant @apis --machine smoke-grp 2>&1)
check "group grant: members named like the setup page names imported keys go to the provider their name holds" "1 1" \
  "$(grep -c 'secret mock-openai-key as OPENAI_API_KEY for api.openai.com' <<<"$out") $(grep -c 'secret mock-github-token as GITHUB_TOKEN for api.github.com' <<<"$out")"
$vp revoke @apis --machine smoke-grp >/dev/null 2>&1
$vp group delete apis >/dev/null
check "ui group grant: a refused group grant names every member's problem" "2" \
  "$(uapi -d 'group=ops&machine=smoke-grp' $ui/api/grant | jq -r .error | grep -cE 'nothing granted to smoke-grp|smoke-grp-nohost: no host')"

$vp grant smoke-grp-two --machine smoke-grp >/dev/null 2>&1
$vp group rm dev smoke-grp-one smoke-grp-two >/dev/null
check "group rm: revokes grants made through the group; a direct grant stays" "0 1" "$(active SMOKE_GRP_ONE) $(active SMOKE_GRP_TWO)"
check "revoke @group: the machine's group grants go, the direct one stays" "0 0 1" \
  "$($vp revoke @dev --machine smoke-grp >/dev/null; active SMOKE_GRP_THREE) $(active SMOKE_GRP_FOUR) $(active SMOKE_GRP_TWO)"

$vp group rm dev smoke-grp-nohost >/dev/null
$vp machine add smoke-grp-ui any >/dev/null
check "ui group grant: the owner page grants a whole group" "SMOKE_GRP_THREE SMOKE_GRP_FOUR" \
  "$(uapi -d 'group=dev&machine=smoke-grp-ui' $ui/api/grant | jq -r '[.grants[].var] | join(" ")')"
check "machine add --grant @group: grants the group to the new machine" "2" \
  "$($vp machine add smoke-grp-b any --grant @dev 2>&1 | grep -c '(group dev)$')"
$vp secret rm smoke-grp-four >/dev/null
check "secret rm: the secret leaves every group" "smoke-grp-three" "$($vp group list | awk -F'\t' '$1 == "dev" {print $3}')"
check "owner page: creates a group, then deletes it" "1 smoke-grp-one,smoke-grp-three 1 0" \
  "$(uapi -d 'action=add&group=uigrp&secret=smoke-grp-one&secret=smoke-grp-three' $ui/api/group | jq -r .message | grep -c 'group uigrp created: 2 secret(s) added') $($vp group list | awk -F'\t' '$1 == "uigrp" {print $3}') $(uapi -d 'action=delete&group=uigrp' $ui/api/group | jq -r .message | grep -c 'group uigrp deleted') $($vp group list | grep -c '^uigrp')"

check "owner page: a group name with spaces and capitals is shown as typed, keyed by its slug" "1 Personal assistants|smoke-grp-one 1" \
  "$(uapi -d 'action=add&group=Personal%20assistants&secret=smoke-grp-one' $ui/api/group | jq -r .message | grep -c 'group Personal assistants (personal-assistants) created') $(uapi $ui/api/state | jq -r '.groups[] | select(.name == "personal-assistants") | "\(.title)|\(.members | join(","))"') $($vp group list | awk -F'\t' '$1 == "personal-assistants" && $6 == "Personal assistants"' | wc -l)"
check "group names: the key and the name, in any case, reach the same group; a different name with the same slug gets its own key" "smoke-grp-one,smoke-grp-three 1 Personal assistants!" \
  "$($vp group add 'personal ASSISTANTS' smoke-grp-three >/dev/null; $vp group list | awk -F'\t' '$1 == "personal-assistants" {print $3}') $($vp group add 'Personal assistants!' smoke-grp-one | grep -c 'created') $($vp group list | awk -F'\t' '$1 == "personal-assistants-2" {print $6}')"
check "group names: vp grant and vp revoke take the key or the name" "1 0" \
  "$($vp grant @personal-assistants --machine smoke-grp 2>&1 | grep -c 'SMOKE_GRP_ONE=') $($vp revoke '@Personal assistants' --machine smoke-grp >/dev/null; active SMOKE_GRP_ONE)"
$vp group delete 'Personal assistants!' >/dev/null
$vp group delete personal-assistants >/dev/null
check "group names: deleting groups drops their names too" "0 0" \
  "$($vp group list | grep -c personal-assistants) $(uapi $ui/api/state | jq '[.groups[] | select(.title != .name)] | length')"

lead_tok=$($vp machine add smoke-lead any | grep -m1 -oE 'vpe_[0-9a-f]+' |
  { read -r c; curl -s -X POST -H "Authorization: Bearer $c" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}'; })
lead() { VP_TOKEN=$lead_tok VP_TOKEN_FILE=/nonexistent ../target/release/vp-machine group "$@" 2>&1; }
led_grants() { $vp list | awk -F'\t' -v m="$1" '$2 == m && $8 !~ /^(revoked|expired)$/' | wc -l; }
$vp group add ci smoke-grp-three >/dev/null
check "group leader: a machine that isn't the group's leader enrolls nothing" "1 0" \
  "$(lead enroll ci | grep -c 'is not the leader of group ci') $($vp machine list | grep -c '^smoke-lead-ci-')"
$vp group leader ci --machine smoke-lead --max 2 >/dev/null
one=$(VP_BROKER=http://localhost:9094 lead enroll ci)
code=$(awk -F'\t' '$1 == "code" {print $2}' <<<"$one")
led_tok=$(curl -s -X POST -H "Authorization: Bearer $code" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}')
check "group leader: enrolls a machine that holds the group, with its own one-time code and token" "smoke-lead-ci-1 vpe vpm 1" \
  "$(awk -F'\t' '$1 == "machine" {print $2}' <<<"$one") ${code:0:3} ${led_tok:0:3} $(led_grants smoke-lead-ci-1)"
check "group leader: the install line it prints names the broker as the leader reached it" "1" \
  "$(grep -c "Bearer $code' http://localhost:9094/v1/install | sh" <<<"$one")"
check "group leader: the enrolled machine's placeholder is swapped" "1" \
  "$(VP_TOKEN=$led_tok VP_TOKEN_FILE=/nonexistent ../target/release/vp-machine list --json 2>/dev/null | jq '[.granted[]? | select(.status == "active" and .var == "SMOKE_GRP_THREE")] | length')"
lead enroll ci >/dev/null
check "ui: the owner page shows the group's leader, its cap and the machines it enrolled" "smoke-lead 2 smoke-lead-ci-1,smoke-lead-ci-2" \
  "$(uapi $ui/api/state | jq -r '.groups[] | select(.name == "ci") | "\(.leader) \(.max) \(.led | join(","))"')"
check "group leader: --max caps its machines at once" "1 2" \
  "$(lead enroll ci | grep -c 'its limit') $($vp machine list | grep -c '^smoke-lead-ci-')"
check "group leader: removes only machines it enrolled" "1 1 1" \
  "$(lead remove smoke-grp-b | grep -c 'removes only its own') $($vp machine list | grep -c '^smoke-grp-b') $(lead remove smoke-lead | grep -c 'removes only its own')"
check "ui remove: the owner page removes a machine a leader enrolled; an unknown name is 404" "smoke-lead-ci-2 0 0 404" \
  "$(uapi -d name=smoke-lead-ci-2 $ui/api/machine/remove | jq -r .machine) $($vp machine list | grep -c '^smoke-lead-ci-2') $(led_grants smoke-lead-ci-2) $(uapi -o /dev/null -w '%{http_code}' -d name=smoke-lead-nope $ui/api/machine/remove)"
lead enroll ci >/dev/null
lead remove smoke-lead-ci-1 >/dev/null
check "group leader: a removed machine is gone, its grants revoked, and its slot free again" "0 0 smoke-lead-ci-1" \
  "$($vp machine list | grep -c '^smoke-lead-ci-1') $(led_grants smoke-lead-ci-1) $(lead enroll ci | awk -F'\t' '$1 == "machine" {print $2}')"
$vp group leader ci off >/dev/null
check "group leader off: the leader enrolls nothing more" "1" "$(lead enroll ci | grep -c 'is not the leader of group ci')"
$vp group leader ci --machine smoke-lead --max 2 >/dev/null
$vp grant @dev --machine smoke-lead >/dev/null 2>&1
dev_holds() { uapi $ui/api/state | jq -r '[.groups[] | select(.name == "dev") | .holders[] | select(. == "smoke-lead")] | length'; }
held=$(dev_holds)
check "ui remove: removing an enrolled leader that holds a group revokes its grants and token, drops its role and holding, and keeps the machines it enrolled" \
  "1 smoke-lead 0 0 401 null 0 1" \
  "$held $(uapi -d name=smoke-lead $ui/api/machine/remove | jq -r .machine) $($vp machine list | awk '$1 == "smoke-lead"' | wc -l) $(led_grants smoke-lead) $(env_status "$lead_tok" 127.0.0.1 | cut -d' ' -f1) $(uapi $ui/api/state | jq -r '.groups[] | select(.name == "ci") | .leader') $(dev_holds) $($vp machine list | grep -c '^smoke-lead-ci-1')"
for m in $($vp machine list | cut -f1 | grep '^smoke-lead'); do $vp revoke --machine "$m" >/dev/null 2>&1; $vp machine rm "$m" >/dev/null 2>&1; done
$vp group delete ci >/dev/null 2>&1

for m in smoke-grp smoke-grp-b smoke-grp-ui; do $vp revoke --machine $m >/dev/null 2>&1; $vp machine rm $m >/dev/null 2>&1; done
for g in dev ops; do $vp group delete $g >/dev/null 2>&1; done
for i in one two three nohost; do $vp secret rm "smoke-grp-$i" >/dev/null 2>&1; done
rm -rf "$VP_FAKE_STORE_A"/Grp-*
