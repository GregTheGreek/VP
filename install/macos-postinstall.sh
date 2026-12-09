#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
release=$here/release
site=$(cat "$here/site")
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin HOME=/var/root
cd /

args=()
if [[ -f /etc/vp/update/args ]]; then
  while IFS= read -r a; do [[ -z $a ]] || args+=("$a"); done </etc/vp/update/args
fi
chmod 755 "$release"/install/*.sh
VP_INSTALLER=pkg VP_UPDATE_PIN="$(cat "$here/release.pub")" VP_UPDATE_SITE="$site" \
  VP_UPDATE_MANIFEST="$here/release.info" VP_AGAIN="curl -fsSL https://raw.githubusercontent.com/GregTheGreek/VP/main/install/get.sh | sh -s --" \
  "$release/install/broker-macos.sh" --dist "$release/dist" --yes ${args[@]+"${args[@]}"} </dev/null

user=$(stat -f %Su /dev/console)
[[ -n $user && $user != root && $user != loginwindow ]] || exit 0
uid=$(id -u "$user")
ui=$(sed -n 's/^VP_UI_ADDR=//p' /etc/vp/broker.env | tail -1 | tr -d "'\"")
page=http://${ui:-127.0.0.1}:9095/setup#token=$(cat /var/lib/vp/ui-token)
opener=$(launchctl asuser "$uid" sudo -u "$user" mktemp -d)
printf '<meta http-equiv="refresh" content="0;url=%s">\n' "$page" |
  launchctl asuser "$uid" sudo -u "$user" sh -c 'umask 077 && cat >"$1/vp-setup.html"' sh "$opener"
launchctl asuser "$uid" sudo -u "$user" open "$opener/vp-setup.html" || true
(sleep 60; rm -rf "$opener") </dev/null >/dev/null 2>&1 &
