#!/usr/bin/env bash
set -euo pipefail
usage="usage: install/macos-release.sh STAGE KEY PUBLISHED VERSION SITE RELEASE_PUB"
stage=$(cd "${1:?$usage}" && pwd) key=${2:?$usage} published=${3:?$usage} version=${4:?$usage} site=${5:?$usage} pin=${6:?$usage}
here=$(cd "$(dirname "$0")" && pwd)
rcodesign_version=0.29.0
rcodesign_sha() {
  case $1 in
  x86_64) echo dbe85cedd8ee4217b64e9a0e4c2aef92ab8bcaaa41f20bde99781ff02e600002 ;;
  aarch64) echo 4af92c87ddf52f5f2d1258a3b4e56c7dcb8f1b2468df744976c5f139e031961f ;;
  esac
}
secrets=(VP_MACOS_APP_P12_B64 VP_MACOS_INSTALLER_P12_B64 VP_MACOS_P12_PASSWORD VP_MACOS_NOTARY_ISSUER VP_MACOS_NOTARY_KEY_ID VP_MACOS_NOTARY_P8_B64)
signed=1
for s in "${secrets[@]}"; do [[ -n ${!s:-} ]] || signed=; done
if [[ -z $signed ]]; then
  [[ -n ${VP_MACOS_UNSIGNED:-} ]] ||
    { echo "macOS signing needs ${secrets[*]} (release/README.md, Signed Mac installer); VP_MACOS_UNSIGNED=1 publishes unsigned macOS builds and installer instead" >&2; exit 1; }
  echo "macOS builds and installer left unsigned (no Developer ID secrets)" >&2
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 700 "$work"
darwin=(vp-darwin-arm64 vp-darwin-x86_64 vp-broker-darwin-arm64 vp-broker-darwin-x86_64 iron-proxy-darwin-arm64 iron-proxy-darwin-x86_64)
identifier() { case $1 in vp-broker-*) echo com.gregthegreek.vp.broker ;; vp-*) echo com.gregthegreek.vp.machine ;; iron-proxy-*) echo com.gregthegreek.vp.iron-proxy ;; esac; }

if [[ -n $signed ]]; then
  arch=$(uname -m)
  [[ -n $(rcodesign_sha "$arch") && $(uname -s) == Linux ]] || { echo "macos-release.sh signs on Linux x86_64 or aarch64, not $(uname -sm)" >&2; exit 1; }
  cache=${XDG_CACHE_HOME:-$HOME/.cache}/vp-build/rcodesign-$rcodesign_version-$arch
  if [[ ! -x $cache/rcodesign ]]; then
    echo "downloading rcodesign $rcodesign_version"
    curl -sSfL --retry 5 -o "$work/rcodesign.tgz" \
      "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign%2F$rcodesign_version/apple-codesign-$rcodesign_version-$arch-unknown-linux-musl.tar.gz"
    [[ $(sha256sum "$work/rcodesign.tgz" | cut -d' ' -f1) == "$(rcodesign_sha "$arch")" ]] || { echo "rcodesign $rcodesign_version: checksum mismatch" >&2; exit 1; }
    mkdir -p "$cache" && tar -xzf "$work/rcodesign.tgz" -C "$cache" --strip-components=1
  fi
  rcodesign() { "$cache/rcodesign" "$@"; }
  (umask 077
    printf %s "$VP_MACOS_APP_P12_B64" | base64 -d >"$work/app.p12"
    printf %s "$VP_MACOS_INSTALLER_P12_B64" | base64 -d >"$work/installer.p12"
    printf %s "$VP_MACOS_P12_PASSWORD" >"$work/p12-password"
    printf %s "$VP_MACOS_NOTARY_P8_B64" | base64 -d >"$work/notary.p8")
  rcodesign encode-app-store-connect-api-key -o "$work/notary.json" "$VP_MACOS_NOTARY_ISSUER" "$VP_MACOS_NOTARY_KEY_ID" "$work/notary.p8" >/dev/null
  notarize() { rcodesign notary-submit --api-key-file "$work/notary.json" --max-wait-seconds 3600 "$@" >"$work/notary.log" 2>&1 || { tail -40 "$work/notary.log" >&2; exit 1; }; }

  mkdir "$work/built"
  for f in "${darwin[@]}"; do
    cp "$stage/dist/$f" "$work/built/$f"
    echo "signing $f"
    rcodesign sign --p12-file "$work/app.p12" --p12-password-file "$work/p12-password" --code-signature-flags runtime \
      --binary-identifier "$(identifier "$f")" "$stage/dist/$f" >"$work/sign.log" 2>&1 || { cat "$work/sign.log" >&2; exit 1; }
    python3 -I "$here/macho-unsigned.py" "$stage/dist/$f" "$work/built/$f"
  done
  python3 -I - "$work/binaries.zip" "$stage/dist" "${darwin[@]}" <<'EOF'
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    for name in sys.argv[3:]:
        info = zipfile.ZipInfo(f"vp/{name}", (1980, 1, 1, 0, 0, 0))
        info.external_attr = 0o100755 << 16
        z.writestr(info, open(os.path.join(sys.argv[2], name), "rb").read(), zipfile.ZIP_DEFLATED)
EOF
  echo "notarizing the macOS builds"
  notarize --wait "$work/binaries.zip"
  sums=$stage/install/broker-builds.sha256
  for f in "${darwin[@]}"; do
    awk -v f="$f" -v s="$(sha256sum "$stage/dist/$f" | cut -d' ' -f1)" '$2 == f { $1 = s; print $1 "  " $2; next } { print }' "$sums" >"$work/sums"
    cat "$work/sums" >"$sums"
  done
fi

root=$work/pkg
mkdir -p "$root/release/install" "$root/release/dist" "$work/pages"
install -m 755 "$here/macos-postinstall.sh" "$root/postinstall"
printf '%s\n' "$site" >"$root/site"
printf '%s\n' "$pin" >"$root/release.pub"
printf 'key %s\npublished %s\n' "$key" "$published" >"$root/release.info"
cp "$stage/LICENSE" "$stage/THIRD_PARTY_NOTICES" "$root/release/"
cp "$stage/install/broker-macos.sh" "$stage/install/update.sh" "$stage/install/broker-builds.sha256" "$root/release/install/"
cp "$stage/install/iron-proxy.base.yaml" "$root/release/install/"
for f in "${darwin[@]}" vp-linux-x86_64 vp-linux-aarch64; do cp "$stage/dist/$f" "$root/release/dist/"; done
chmod 755 "$root"/release/dist/* "$root"/release/install/*.sh
cat >"$work/pages/welcome.html" <<EOF
<html><body style="font-family: -apple-system, sans-serif">
<p>This installs the <b>vp broker</b> $version on this Mac: two background services (vp.proxy and vp.serve), hourly backups and a daily update check, a hidden _vp user that runs them, and the <code>vp</code> command.</p>
<p>When it finishes, your browser opens vp's setup page on this Mac. It connects your password manager and walks you through the rest.</p>
<p>To remove it later, run <code>/usr/local/lib/vp/broker-macos.sh --uninstall</code> in Terminal.</p>
</body></html>
EOF
cat >"$work/pages/conclusion.html" <<EOF
<html><body style="font-family: -apple-system, sans-serif">
<p>The vp broker is running. Your browser has opened its setup page; finish setting up vp there.</p>
<p>If the page didn't open, open Terminal and run: <code>open "http://127.0.0.1:9095/setup#token=\$(sudo cat /var/lib/vp/ui-token)"</code></p>
</body></html>
EOF
pkg=$stage/dist/vp-macos.pkg
python3 -I "$here/macos-pkg.py" --identifier com.gregthegreek.vp.broker --version "$version" --title "vp broker $version" --min-os 11.0 \
  --created "$(date -u -d "@$published" +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -r "$published" +%Y-%m-%dT%H:%M:%S)" \
  --resources "$work/pages" "$root" "$pkg"
if [[ -n $signed ]]; then
  echo "signing and notarizing vp-macos.pkg"
  rcodesign sign --p12-file "$work/installer.p12" --p12-password-file "$work/p12-password" "$pkg" >"$work/sign.log" 2>&1 || { cat "$work/sign.log" >&2; exit 1; }
  notarize --staple "$pkg"
fi
echo "built dist/vp-macos.pkg ($(du -k "$pkg" | cut -f1) KB)"
