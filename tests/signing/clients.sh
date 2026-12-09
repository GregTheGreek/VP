#!/usr/bin/env bash
set -euo pipefail
root=${VP_SIGNING_CLIENTS:-$HOME/.cache/vp/signing-clients}
mkdir -p "$root"
exec 8>"$root/setup.lock"
flock 8
if [[ ! -x "$root/venv/bin/az" ]]; then
  uv venv "$root/venv" >&2
  uv pip install --python "$root/venv/bin/python" 'azure-cli==2.93.0' 'google-cloud-storage==3.17.2' 'PyJWT==2.15.1' 'cryptography==50.0.2' >&2
fi
if [[ ! -x "$root/google-cloud-sdk/bin/gcloud" ]]; then
  case $(uname -m) in x86_64) arch=x86_64 ;; aarch64 | arm64) arch=arm ;; *) exit 2 ;; esac
  curl -fsSL "https://dl.google.com/dl/cloudsdk/channels/rapid/downloads/google-cloud-cli-594.0.1-linux-$arch.tar.gz" | tar -xz -C "$root"
fi
if [[ ! -f "$root/node_modules/@octokit/rest/dist-src/index.js" ]]; then
  npm install --prefix "$root" --no-audit --no-fund --ignore-scripts '@octokit/rest@22.0.1' >&2
fi
printf '%s\n' "$root"
