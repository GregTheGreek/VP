#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
user=${_REMOTE_USER:-root}
[ "$user" != root ] || { echo "vp feature: the remote user is root, so nothing could keep the machine token from the agent; set remoteUser to a normal user" >&2; exit 1; }
if ! id vp >/dev/null 2>&1; then
  if command -v useradd >/dev/null; then useradd -r -M -d /vp -s /usr/sbin/nologin vp; else adduser -S -D -H -h /vp vp; fi
fi
share=/usr/local/share/vp-devcontainer
install -d -m 755 "$share"
install -m 755 "$here/install-user.sh" "$here/start" "$share/"
install -m 755 "$here/vp-devcontainer" /usr/local/bin/vp-devcontainer
printf 'VP_BROKER=%s\nVP_PIN=%s\nVP_AGENT_UID=%s\n' "${BROKER:-}" "${PIN:-}" "$(id -u "$user")" >"$share/broker"
install -d -o vp -m 755 /vp
install -d -o "$user" -m 733 /vp/inbox
