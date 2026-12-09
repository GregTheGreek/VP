#!/bin/sh
set -eu
export VP_HOME=/vp/machine VP_TOKEN_FILE=/vp/machine/token XDG_CACHE_HOME=/vp-shared/cache
if [ ! -s "$VP_TOKEN_FILE" ]; then
  code=$(cat /run/secrets/vp_enroll 2>/dev/null || true)
  [ -n "$code" ] || { echo "vp sidecar: not enrolled: give it the one-time code as the vp_enroll secret" >&2; exit 1; }
  VP_ENROLL=$code install-user.sh
fi
install -m 644 /vp/machine/ca.crt /vp-shared/ca.crt
export VP_CA=/vp-shared/ca.crt
exec /vp/machine/bin/vp up --port "${VP_RELAY_PORT:-18080}" --env /vp-shared/env
