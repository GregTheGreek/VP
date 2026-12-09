ui_ts=http://127.0.0.1:19096
VP_OWNER=smoke-owner@github $vp serve --interval 3600 --ui 127.0.0.1:19096 2>/dev/null &
ui_ts_pid=$!
for _ in $(seq 50); do curl -s -o /dev/null $ui_ts/ && break; sleep 0.1; done
ts=(-H 'Host: broker.tail0smoke.ts.net' -H 'X-Forwarded-Proto: https' -H 'X-Forwarded-For: 100.101.102.103')
as_owner=("${ts[@]}" -H 'Tailscale-User-Login: smoke-owner@github')
sudo_check "ui tailnet: a login sent by a local process that isn't tailscaled is refused (this user, nobody)" "401 401" \
  "$(ucode "${as_owner[@]}" $ui_ts/api/state) $(sudo -n -u nobody curl -s -o /dev/null -w '%{http_code}' "${as_owner[@]}" $ui_ts/api/state 2>/dev/null || echo no-sudo)"
check "ui tailnet: a login sent by a local process grants nothing" "401 0" \
  "$(ucode "${as_owner[@]}" -H 'Origin: https://broker.tail0smoke.ts.net' -d 'secret=mock-openai-key&machine=local&host=httpbin.org&var=SMOKE_FORGED' $ui_ts/api/grant) $($vp list | awk -F'\t' '$4 == "SMOKE_FORGED" && $8 !~ /^(revoked|expired)$/' | wc -l)"
forge_and_close() {
  local body="secret=mock-openai-key&machine=local&host=httpbin.org&var=SMOKE_FORGED_CLOSE$1"
  exec 9<>/dev/tcp/127.0.0.1/19096
  printf 'POST /api/grant HTTP/1.1\r\nHost: broker.tail0smoke.ts.net\r\nX-Forwarded-For: 100.101.102.103\r\nTailscale-User-Login: smoke-owner@github\r\nOrigin: https://broker.tail0smoke.ts.net\r\nContent-Length: %d\r\n\r\n' "${#body}" >&9
  sleep 0.2
  printf '%s' "$body" >&9
  exec 9>&-
}
for n in 1 2 3; do forge_and_close $n; done
sleep 1
check "ui tailnet: a login sent by a local process that closes its socket before the answer grants nothing" "0" \
  "$($vp list | awk -F'\t' '$4 ~ /^SMOKE_FORGED_CLOSE/ && $8 !~ /^(revoked|expired)$/' | wc -l)"
(
  exec 8<>/dev/tcp/127.0.0.1/19096
  for _ in $(seq 8); do printf X >&8; sleep 1; done
) &
dribble_pid=$!
sleep 0.5
check "ui: a client dribbling one byte a second does not keep the owner page from answering" "200" \
  "$(curl -s -m 3 -o /dev/null -w '%{http_code}' $ui_ts/)"
kill $dribble_pid 2>/dev/null
ui_tsd=http://127.0.0.1:19098
[[ ${VP_NO_SUDO:-} == 1 ]] || sudo -n sh -c "echo \$\$ >/tmp/vp-smoke-relay.pid; exec python3 fakes/relay.py 19098 19096" >/dev/null 2>&1 &
for _ in $(seq 50); do curl -s -o /dev/null $ui_tsd/ && break; sleep 0.1; done
sudo_check "ui tailnet: through tailscale serve (root), VP_OWNER's login signs in, no token" "200 tailnet smoke-owner@github" \
  "$(ucode "${as_owner[@]}" $ui_tsd/api/state) $(curl -s "${as_owner[@]}" $ui_tsd/api/state | jq -r '"\(.owner.via) \(.owner.login)"')"
self_ip=$(ip -o -4 addr show scope global 2>/dev/null | awk '{split($4, a, "/"); print a[1]; exit}')
sudo_check "ui tailnet: through tailscale serve from the broker itself (loopback, its own address, no address) is refused" "401 401 401" \
  "$(ucode "${as_owner[@]/100.101.102.103/127.0.0.1}" $ui_tsd/api/state) $(ucode "${as_owner[@]/100.101.102.103/${self_ip:-127.0.0.1}}" $ui_tsd/api/state) $(ucode -H 'Host: broker.tail0smoke.ts.net' -H 'Tailscale-User-Login: smoke-owner@github' $ui_tsd/api/state)"
sudo_check "ui tailnet: another login, no login, or a Host that isn't *.ts.net is refused" "401 401 401" \
  "$(ucode "${ts[@]}" -H 'Tailscale-User-Login: mallory@github' $ui_tsd/api/state) $(ucode "${ts[@]}" $ui_tsd/api/state) $(ucode -H 'Tailscale-User-Login: smoke-owner@github' $ui_tsd/api/state)"
check "ui tailnet: the header means nothing without VP_OWNER" "401" "$(ucode "${as_owner[@]}" $ui/api/state)"
tsip=$(ip -o -4 addr show 2>/dev/null | awk '{split($4, a, "/"); split(a[1], o, ".")} o[1] == 100 && o[2] >= 64 && o[2] < 128 {print a[1]; exit}')
if [[ -n $tsip ]]; then
  VP_OWNER=smoke-owner@github $vp serve --interval 3600 --ui "$tsip:19097" 2>/dev/null &
  ui_ip_pid=$!
  for _ in $(seq 50); do curl -s -o /dev/null "http://$tsip:19097/" && break; sleep 0.1; done
  check "ui tailnet: the header means nothing on a tailnet-address listener, the token still works" "401 200" \
    "$(ucode "${as_owner[@]}" "http://$tsip:19097/api/state") $(ucode -H "Authorization: Bearer $ui_tok" "http://$tsip:19097/api/state")"
  kill $ui_ip_pid
else
  echo "SKIP  ui tailnet: the header means nothing on a tailnet-address listener (no 100.64.0.0/10 address here)"
fi
check "ui tailnet: the token still works, and says so" "token smoke-owner@github|token " \
  "$(uapi $ui_ts/api/state | jq -r '"\(.owner.via) \(.owner.login)"')|$(uapi $ui/api/state | jq -r '"\(.owner.via) \(.owner.login)"')"
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/tailnet/*' 2>/dev/null | cut -d= -f2)
id_ts=$($vp audit --grant "$ph" | awk -F'\t' 'NR == 2 {print $2}')
sudo_check "ui tailnet: a cross-site POST, or one with no Origin, is refused and revokes nothing" "403 403 403 active" \
  "$(ucode "${as_owner[@]}" -H 'Sec-Fetch-Site: cross-site' -H 'Origin: https://evil.example' -d "grant=$id_ts" $ui_tsd/api/revoke) $(ucode "${as_owner[@]}" -H 'Origin: http://broker.tail0smoke.ts.net.evil.example' -d "grant=$id_ts" $ui_tsd/api/revoke) $(ucode "${as_owner[@]}" -d "grant=$id_ts" $ui_tsd/api/revoke) $(uapi $ui/api/state | jq -r --arg id "$id_ts" '.grants[] | select(.id == $id) | .state')"
sudo_check "ui tailnet: a cross-site grant is refused" "403" \
  "$(ucode "${as_owner[@]}" -H 'Sec-Fetch-Site: cross-site' -d 'secret=mock-openai-key&machine=local&host=httpbin.org' $ui_tsd/api/grant)"
ts_grant() { $vp audit --grant "$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/tailnet/*' --var "SMOKE_TS$1" 2>/dev/null | cut -d= -f2)" | awk -F'\t' 'NR == 2 {print $2}'; }
id_ts2=$(ts_grant 2) id_ts3=$(ts_grant 3)
sudo_check "ui tailnet: a same-origin POST revokes (Origin, or Sec-Fetch-Site)" '{"revoked":1} {"revoked":1}' \
  "$(curl -s "${as_owner[@]}" -H 'Origin: https://broker.tail0smoke.ts.net' -d "grant=$id_ts" $ui_tsd/api/revoke) $(curl -s "${as_owner[@]}" -H 'Sec-Fetch-Site: same-origin' -d "grant=$id_ts2" $ui_tsd/api/revoke)"
sudo_check "ui tailnet: the bearer token needs no same-origin check" '{"revoked":1}' "$(uapi -H 'Origin: https://evil.example' -d "grant=$id_ts3" $ui_tsd/api/revoke)"
$vp machine add smoke-ui-tagged 127.0.0.3 >/dev/null
sudo_check "ui tailnet: a registered machine behind tailscale serve (X-Forwarded-For) is refused, header or token" "403 403" \
  "$(ucode "${as_owner[@]/100.101.102.103/127.0.0.3}" $ui_tsd/api/state) $(ucode "${ts[@]/100.101.102.103/127.0.0.3}" -H "Authorization: Bearer $ui_tok" $ui_ts/api/state)"
$vp machine rm smoke-ui-tagged >/dev/null
kill $ui_ts_pid
[[ ${VP_NO_SUDO:-} == 1 ]] || sudo -n kill "$(cat /tmp/vp-smoke-relay.pid 2>/dev/null)" 2>/dev/null
