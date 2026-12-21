#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

STATE=.state
mkdir -p "$STATE/bin" "$STATE/ca" "$STATE/vault"
chmod 700 "$STATE"

want="$(grep -m1 '^TAG=' ../iron-proxy/build.sh | cut -d= -f2)+$(grep -m1 '^BUILD=' ../iron-proxy/build.sh | cut -d= -f2)+$(cat ../iron-proxy/patches/*.patch | sha256sum | cut -c1-12)"
if [[ "$(cat "$STATE/bin/VERSION" 2>/dev/null)" != "$want" ]]; then
  ../iron-proxy/build.sh "$STATE/bin/iron-proxy" >"$STATE/bin/VERSION"
fi

BAO_VERSION=2.7.3
if [[ "$("$STATE/bin/bao" version 2>/dev/null | awk '{print $2}')" != "v$BAO_VERSION" ]]; then
  os=$(uname -s | tr '[:upper:]' '[:lower:]')
  arch=$(uname -m)
  case "$arch" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; esac
  tarball="openbao_${BAO_VERSION}_${os}_${arch}.tar.gz"
  case "$tarball" in
    openbao_2.7.3_linux_amd64.tar.gz) sum=131df9a21cf3dd2dff47107110b369c9974cbdaa482bcbc723b81b3403c68ecd ;;
    openbao_2.7.3_linux_arm64.tar.gz) sum=b505b07af4206fdf0e81b747fcb7e9e63f2c2b05e26ead973cce62d0ed07d0e0 ;;
    openbao_2.7.3_darwin_amd64.tar.gz) sum=fff61d45dd5ca7bbae8668fc07e9d6c7a6662e94e5cdf729b798a8cfcb3a8196 ;;
    openbao_2.7.3_darwin_arm64.tar.gz) sum=1189f85499b36c0134e8e6bf0bffe71dfe1b085ab5d223324a5bccc2a59d62f7 ;;
    *) echo "no pinned checksum for $tarball" >&2; exit 1 ;;
  esac
  dl=$(mktemp -d)
  curl -fsSL -o "$dl/$tarball" "https://github.com/openbao/openbao/releases/download/v$BAO_VERSION/$tarball"
  if command -v sha256sum >/dev/null; then check=(sha256sum -c --quiet); else check=(shasum -a 256 -c --quiet); fi
  echo "$sum  $dl/$tarball" | "${check[@]}"
  tar -xzf "$dl/$tarball" -C "$dl" bao
  mv "$dl/bao" "$STATE/bin/bao"
  rm -rf "$dl"
fi

NANOCODE_BUILD=ef8a70531bbd
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) nc_asset=nanocode-x86_64-unknown-linux-gnu.$NANOCODE_BUILD.gz nc_sum=c70124894b8e93240f0a591b44b5b1e8b1d29dbdd10e7bb890df186ddaa3ce8e ;;
  Linux-aarch64) nc_asset=nanocode-aarch64-unknown-linux-gnu.$NANOCODE_BUILD.gz nc_sum=6b063845922c8825876385ab7ab01bdedc7a6ad711e29da591f8b0497a3196b2 ;;
  *) nc_asset= ;;
esac
if [[ $nc_asset && "$(cat "$STATE/bin/nc.build" 2>/dev/null)" != "$nc_asset" ]]; then
  nc_cache="$HOME/.cache/vp/$nc_asset"
  mkdir -p "$(dirname "$nc_cache")"
  if [[ ! -f $nc_cache ]]; then
    curl -fsSL -o "$nc_cache.part" "https://github.com/nanocodexyz/nanocode/releases/download/nanocode-cli/$nc_asset" && mv "$nc_cache.part" "$nc_cache" ||
      echo "nanocode $nc_asset could not be downloaded; smoke.sh's nanocode checks will fail" >&2
  fi
  if [[ -f $nc_cache ]] && echo "$nc_sum  $nc_cache" | sha256sum -c --quiet; then
    gunzip -c "$nc_cache" >"$STATE/bin/nc" && chmod 755 "$STATE/bin/nc" && echo "$nc_asset" >"$STATE/bin/nc.build"
  else
    rm -f "$nc_cache" "$STATE/bin/nc" "$STATE/bin/nc.build"
  fi
fi

if aws=$(command -v aws); then
  ln -sf "$aws" "$STATE/bin/aws"
elif [[ $(uname -s) == Linux ]]; then
  awsroot="$HOME/.cache/vp/aws-cli"
  if [[ ! -x "$awsroot/bin/aws" ]]; then
    tmp=$(mktemp -d)
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o "$tmp/awscli.zip"
    unzip -q "$tmp/awscli.zip" -d "$tmp"
    "$tmp/aws/install" -i "$awsroot/dist" -b "$awsroot/bin" >/dev/null
    rm -rf "$tmp"
  fi
  ln -sf "$awsroot/bin/aws" "$STATE/bin/aws"
fi

VAULT_VERSION=2.2.2
if [[ "$("$STATE/bin/vault" version 2>/dev/null | awk '{print $2}')" != "v$VAULT_VERSION" ]]; then
  os=$(uname -s | tr '[:upper:]' '[:lower:]')
  arch=$(uname -m)
  case "$arch" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; esac
  zip="vault_${VAULT_VERSION}_${os}_${arch}.zip"
  case "$zip" in
    vault_2.2.2_linux_amd64.zip) sum=5700edf139113609962fe371af7d2a53de8ecb720d545dc39b43de204515d3c4 ;;
    vault_2.2.2_linux_arm64.zip) sum=78634c8672601ad1ca9b27f24e76c54224d12521c59ece957ab8d23976ddca12 ;;
    vault_2.2.2_darwin_amd64.zip) sum=57ce53e10b266d2c1c2c3646813e434777e9bddb4e5377e7e1250e85ca98a2f9 ;;
    vault_2.2.2_darwin_arm64.zip) sum=75843ff0559dfa4d69bfde073f98caaa22674c27fd80446d092ad2069d7f25f8 ;;
    *) echo "no pinned checksum for $zip" >&2; exit 1 ;;
  esac
  dl=$(mktemp -d)
  curl -fsSL -o "$dl/$zip" "https://releases.hashicorp.com/vault/$VAULT_VERSION/$zip"
  if command -v sha256sum >/dev/null; then check=(sha256sum -c --quiet); else check=(shasum -a 256 -c --quiet); fi
  echo "$sum  $dl/$zip" | "${check[@]}"
  unzip -oq "$dl/$zip" vault -d "$dl"
  mv "$dl/vault" "$STATE/bin/vault"
  rm -rf "$dl"
fi

if [[ ! -f "$STATE/ca/ca.key" ]]; then
  openssl genrsa -out "$STATE/ca/ca.key" 4096 2>/dev/null
  openssl req -x509 -new -nodes -key "$STATE/ca/ca.key" -sha256 -days 365 \
    -subj "/CN=vp test CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign" \
    -out "$STATE/ca/ca.crt"
  chmod 600 "$STATE/ca/ca.key"
fi

up=$STATE/upstream
if ! openssl x509 -in "$up/leaf.crt" -noout -ext subjectAltName 2>/dev/null | grep -q chatgpt.com; then
  mkdir -p "$up"
  openssl req -x509 -new -nodes -newkey rsa:2048 -keyout "$up/ca.key" -sha256 -days 365 \
    -subj "/CN=vp test upstream CA" -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign" -out "$up/ca.crt" 2>/dev/null
  openssl req -new -nodes -newkey rsa:2048 -keyout "$up/leaf.key" -subj "/CN=httpbin.org" -out "$up/leaf.csr" 2>/dev/null
  openssl x509 -req -in "$up/leaf.csr" -CA "$up/ca.crt" -CAkey "$up/ca.key" -CAcreateserial -days 365 -sha256 \
    -extfile <(printf 'subjectAltName=DNS:httpbin.org,DNS:postman-echo.com,DNS:chatgpt.com\nextendedKeyUsage=serverAuth\n') \
    -out "$up/leaf.crt" 2>/dev/null
  chmod 600 "$up/ca.key" "$up/leaf.key"
fi
for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
  [[ -f $f ]] && { cat "$f" "$up/ca.crt" >"$up/trust.pem"; break; }
done

write_secret() {
  [[ -f "$STATE/vault/$1" ]] && return
  printf '%s' "$2-$(openssl rand -hex 8)" >"$STATE/vault/$1"
  chmod 600 "$STATE/vault/$1"
}
write_secret mock-openai-key "sk-MOCK-openai"
write_secret mock-github-token "ghp_MOCK"
write_secret mock-webhook-secret "whsec_MOCK"
write_secret mock-anthropic-key "sk-ant-MOCK"
write_secret mock-stripe-key "sk_test_MOCK"
[[ -f "$STATE/vault/mock-aws-key" ]] || {
  printf '{"AccessKeyId":"AKIAMOCK%s","SecretAccessKey":"MOCK%s"}' "$(openssl rand -hex 6 | tr a-f A-F)" "$(openssl rand -hex 18)" >"$STATE/vault/mock-aws-key"
  chmod 600 "$STATE/vault/mock-aws-key"
}

[[ -f "$STATE/bao-token" ]] || { printf 'fixture-bao-%s' "$(openssl rand -hex 12)" >"$STATE/bao-token"; chmod 600 "$STATE/bao-token"; }
[[ -f "$STATE/mgmt-token" ]] || { openssl rand -hex 24 >"$STATE/mgmt-token"; chmod 600 "$STATE/mgmt-token"; }

[[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
if [[ ${VP_E2E_PREBUILT:-} != 1 ]]; then cargo build --quiet --release --locked --features vp/fake-store --manifest-path ../Cargo.toml; fi
vp=../target/release/vp
[[ -x $vp && -x ../target/release/vp-machine ]] || { echo "missing prebuilt vp or vp-machine" >&2; exit 1; }

if [[ ! -f "$STATE/secrets.tsv" ]]; then
  export VP_NO_RELOAD=1
  $vp secret add mock-openai-key fixture:vault/mock-openai-key >/dev/null
  $vp secret add mock-github-token fixture:vault/mock-github-token >/dev/null
  $vp machine add local 127.0.0.1 >/dev/null
  $vp grant mock-openai-key --machine local --var OPENAI_API_KEY --host httpbin.org \
    --path '/anything/openai/*' --placeholder ph_fixture_openai_7f3a9c4e8b21d605 >/dev/null
  $vp grant mock-github-token --machine local --var GITHUB_TOKEN --host httpbin.org \
    --method GET --path '/anything/github/*' --placeholder ph_fixture_github_2b81d4c7a90e3f16 >/dev/null
fi
[[ -f "$STATE/machine-token" ]] || VP_NO_RELOAD=1 $vp machine token local --write "$STATE/machine-token" >/dev/null
for name in mock-anthropic-key mock-stripe-key mock-aws-key; do
  grep -q "^$name	" "$STATE/secrets.tsv" || VP_NO_RELOAD=1 $vp secret add $name fixture:vault/$name >/dev/null
done
if ! grep -q '^mock-webhook-secret' "$STATE/secrets.tsv"; then
  export VP_NO_RELOAD=1
  $vp secret add mock-webhook-secret fixture:vault/mock-webhook-secret >/dev/null
  $vp grant mock-webhook-secret --machine local --var WEBHOOK_SECRET --mode passthrough >/dev/null 2>&1
fi

echo "Ready. Start the proxy with ./start.sh, then run programs with ../target/release/vp run -- <cmd>."
