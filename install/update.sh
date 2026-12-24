#!/bin/bash
set -uo pipefail
conf=${VP_UPDATE_DIR:-/etc/vp/update}
work=${VP_UPDATE_WORK:-/var/lib/vp-update}
state=/var/lib/vp
status=$state/update.status
lockfile=$state/.lock

os=$(uname -s)
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin

die() { echo "vp update: $*" >&2; exit 1; }
[[ $(id -u) == 0 ]] || die "run it as root (vp update does, through sudo)"
if [[ -z ${VP_UPDATE_RUNNING:-} ]]; then
  install -d -m 700 "$work"
  copy=$(mktemp "$work/run.XXXXXX") && cat "$0" >"$copy" || die "could not copy itself into $work"
  VP_UPDATE_RUNNING=$copy VP_UPDATE_OWNER=1 exec perl -MFcntl=:flock -e 'open(my $f, ">>", shift) or die "$!\n"; flock($f, LOCK_EX) or die "$!\n"; exit(system(@ARGV) >> 8)' "$work/lock" bash "$copy" "$@"
fi
self=$VP_UPDATE_RUNNING
cd /
if [[ ${VP_UPDATE_OWNER:-} == 1 ]]; then trap 'rm -f "$self"' EXIT; export VP_UPDATE_OWNER=0; fi
if [[ $os == Darwin ]]; then p=private/; else p=; fi
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -c1-64; }
site() { cat "$conf/site" 2>/dev/null; }
proto() { case $(site) in http://127.0.0.1:* | http://localhost:*) echo '=http,https' ;; *) echo '=https' ;; esac; }
pinned() { [[ -s $conf/release.pub && -s $conf/site ]]; }
auto() { [[ $(cat "$conf/auto" 2>/dev/null) == on ]]; }
get() { curl -sSL --proto "$(proto)" --proto-redir "$(proto)" "$@"; }
again() { echo "curl -fsSL https://vp.gregthegreek.com/install | sh"; }
reminders() { [[ $(cat "$conf/reminders" 2>/dev/null) != off ]]; }
installed() { awk -v f="${1:-1}" '{ print $f }' "$conf/installed" 2>/dev/null; }
st() { awk -F'\t' -v k="$1" '$1 == k { print $2; exit }' "$work/status" 2>/dev/null; }
field() { awk -v k="$1" '$1 == k { print $2; exit }' "$2"; }
now() { date -u +%s; }
say_status() {
  local tmp
  tmp=$(mktemp "$work/update.status.XXXXXX") || return 0
  {
    printf 'auto\t%s\n' "$(auto && echo on || echo off)"
    printf 'reminders\t%s\n' "$(reminders && echo on || echo off)"
    printf 'pinned\t%s\n' "$(pinned && echo 1 || echo 0)"
    printf 'installed\t%s\n' "$(installed 1)"
    [[ ! -f $work/status ]] || cat "$work/status"
  } >"$tmp"
  chown "$(owner_of_state)" "$tmp" && chmod 640 "$tmp" && mv -f "$tmp" "$status" || rm -f "$tmp"
}
remember() {
  local k=$1 v
  v=$(printf %s "$2" | LC_ALL=C tr -d '\000-\037\177' | cut -c1-400)
  install -d -m 700 "$work"
  { grep -v "^$k	" "$work/status" 2>/dev/null; printf '%s\t%s\n' "$k" "$v"; } >"$work/status.new"
  mv -f "$work/status.new" "$work/status"
}

verified() {
  local dir=$1
  sed '/^-----BEGIN SSH SIGNATURE-----$/,$d' "$dir/latest" >"$dir/manifest"
  sed -n '/^-----BEGIN SSH SIGNATURE-----$/,$p' "$dir/latest" >"$dir/sig"
  cut -d' ' -f1-2 "$conf/release.pub" | signed_by "$dir" &&
    [[ $(sed -n 1p "$dir/manifest") == "vp-release-manifest 1" ]]
}
signed_by() {
  sed 's/^/vp-release /' >"$1/signers"
  ssh-keygen -Y verify -f "$1/signers" -I vp-release -n vp-release -s "$1/sig" <"$1/manifest" >/dev/null 2>&1
}
release_keys_of() { sed -n "/^release_keys='/,/'\$/p" "$1" | sed "s/^release_keys='//; s/'\$//" | cut -d' ' -f1-2; }

check() {
  local dir=$1 code published key
  pinned || { echo "this broker was installed from a clone, so it has no pinned release key to check updates against" >&2; return 1; }
  code=$(get --max-time 20 -o "$dir/latest" -w '%{http_code}' "$(site)/latest/download/manifest" 2>"$dir/curl.err") || code=
  if [[ $code != 200 ]]; then
    remember error "could not reach $(site) (${code:-$(tail -c 200 "$dir/curl.err")})"
    remember checked "$(now)"
    return 1
  fi
  verified "$dir" || { remember error "$(site) served a release that isn't signed with a pinned release key; ignored"; remember checked "$(now)"; return 1; }
  published=$(field published "$dir/manifest") key=$(field key "$dir/manifest")
  [[ $published =~ ^[0-9]+$ && $key =~ ^[0-9a-f]+$ ]] || { remember error "the signed release has no key or published time"; return 1; }
  remember checked "$(now)"
  remember error ""
  remember latest "$key"
  remember version "$(field version "$dir/manifest")"
  remember published "$published"
  if [[ $key != "$(installed 1)" && $published -gt $(installed 2 | grep -E '^[0-9]+$' || echo 0) ]]; then
    remember newer 1
  else
    remember newer 0
  fi
}

failed_before() { grep -qxF "$1" "$conf/failed" 2>/dev/null; }

download() {
  local dir=$1 a o sum path got version
  version=$(field version "$dir/manifest")
  [[ $version =~ ^[0-9A-Za-z.+-]+$ ]] || { echo "the signed release names no version"; return 1; }
  if [[ $os == Darwin ]]; then o=darwin a=$([[ $(sysctl -n hw.optional.arm64 2>/dev/null) == 1 ]] && echo arm64 || echo x86_64)
  else o=linux a=$(uname -m); [[ $a != arm64 ]] || a=aarch64; fi
  mkdir -p "$dir/install" "$dir/dist"
  awk -v o="$o" -v a="$a" '$1 ~ /^[0-9a-f]+$/ && length($1) == 64 &&
    ($2 ~ /^(LICENSE|THIRD_PARTY_NOTICES|install\/iron-proxy\.base\.yaml|install\/get\.sh|install\/broker\.sh|install\/broker-macos\.sh|install\/broker-builds\.sha256|install\/update\.sh)$/ ||
     $2 ~ /^dist\/vp-(linux|darwin)-[a-z0-9_]+$/ || $2 == "dist/vp-broker-" o "-" a || $2 == "dist/iron-proxy-" o "-" a) { print $1, $2 }' \
    "$dir/manifest" >"$dir/files"
  while read -r sum path; do
    code=$(get --max-time 300 --retry 3 -o "$dir/$path" -w '%{http_code}' "$(site)/download/v$version/${path##*/}") || code=
    [[ $code == 200 ]] || { echo "$(site)/download/v$version/${path##*/}: HTTP ${code:-no answer}"; return 1; }
    got=$(sha "$dir/$path")
    [[ $got == "$sum" ]] || { echo "$path has sha256 $got, but the signed release lists $sum"; return 1; }
  done <"$dir/files"
  for path in install/broker.sh install/broker-macos.sh install/update.sh LICENSE THIRD_PARTY_NOTICES; do
    [[ -f $dir/$path ]] || { echo "the signed release has no $path"; return 1; }
  done
  chmod 755 "$dir/install/broker.sh" "$dir/install/broker-macos.sh" "$dir/install/update.sh"
}

env_get() { sed -n "s/^$1=//p" /etc/vp/broker.env 2>/dev/null | tail -1 | tr -d "'\""; }
snapshot_paths() {
  echo usr/local/lib/vp usr/local/bin/vp ${p}etc/vp ${p}var/lib/vp
  if [[ $os == Darwin ]]; then (cd / && ls Library/LaunchDaemons/vp.*.plist 2>/dev/null)
  else (cd / && ls etc/systemd/system/vp*.service etc/systemd/system/vp*.timer 2>/dev/null); fi
}
snapshot() {
  tar -czpf "$work/snapshot.tgz.new" -C / --exclude=${p}etc/vp/update --exclude="${p}var/lib/vp/audit.log*" --exclude="${p}var/lib/vp/vp.log*" \
    --exclude=${p}var/lib/vp/update.status --exclude=${p}var/lib/vp/.lock $(snapshot_paths) 2>"$work/snapshot.err"
  (($? <= 1)) && gzip -t "$work/snapshot.tgz.new" && mv -f "$work/snapshot.tgz.new" "$work/snapshot.tgz" || { cat "$work/snapshot.err"; return 1; }
  cp "$conf/installed" "$work/snapshot.installed" 2>/dev/null
  return 0
}
owner_of_state() { stat -c %u:%g "$state" 2>/dev/null || stat -f %u:%g "$state"; }

services() {
  local what=$1 l
  if [[ $os == Darwin ]]; then
    for l in vp.proxy vp.serve vp.backup vp.awake; do
      launchctl bootout "system/$l" 2>/dev/null
      if [[ $what == start && -f /Library/LaunchDaemons/$l.plist ]]; then
        launchctl enable "system/$l"; launchctl bootstrap system "/Library/LaunchDaemons/$l.plist"
      fi
    done
  else
    if [[ $what == stop ]]; then systemctl stop vp.service vp-proxy.service
    else systemctl daemon-reload; systemctl restart vp-proxy.service vp.service vp-backup.timer; fi
  fi
}

restore() {
  local only=()
  [[ -f $work/snapshot.tgz ]] || { echo "no snapshot to go back to"; return 1; }
  if [[ $1 == programs ]]; then
    tar -tzf "$work/snapshot.tgz" | grep -E "^(usr/local/lib/vp(/|\$)|usr/local/bin/vp\$|${p}etc/vp/iron-proxy\.base\.yaml\$|etc/systemd/system/vp|Library/LaunchDaemons/vp\.)" >"$work/members" ||
      { echo "the snapshot holds no programs"; return 1; }
    only=(--no-recursion -T "$work/members")
  fi
  services stop
  rm -rf /usr/local/lib/vp /usr/local/bin/vp
  if [[ $1 == all ]]; then
    find /etc/vp -mindepth 1 -maxdepth 1 ! -name update -exec rm -rf {} +
    find /var/lib/vp -mindepth 1 -maxdepth 1 ! -name 'audit.log*' ! -name 'vp.log*' ! -name update.status ! -name .lock -exec rm -rf {} +
  fi
  if [[ $os == Darwin ]]; then rm -f /Library/LaunchDaemons/vp.proxy.plist /Library/LaunchDaemons/vp.serve.plist /Library/LaunchDaemons/vp.backup.plist /Library/LaunchDaemons/vp.awake.plist
  else rm -f /etc/systemd/system/vp.service /etc/systemd/system/vp-proxy.service /etc/systemd/system/vp-backup.service /etc/systemd/system/vp-backup.timer; fi
  tar -xzpf "$work/snapshot.tgz" -C / ${only[@]+"${only[@]}"} || return 1
  [[ ! -f $work/snapshot.installed ]] || cp "$work/snapshot.installed" "$conf/installed"
  services start
}

as_vp() { if [[ $os == Darwin ]]; then sudo -u _vp "$@"; else sudo -u vp "$@"; fi; }
inventory() {
  as_vp /usr/local/bin/vp machine list | cut -f1 | sed 's/^/machine /' | sort
  [[ ! -e /var/lib/vp/grants.tsv ]] || as_vp awk -F'\t' -v now="$1" '$11 == "0" && ($10 == "0" || $10 + 0 > now) { print "grant " $1 }' /var/lib/vp/grants.tsv | sort
}
kept() {
  local after
  after=$(inventory 0)
  [[ -z $(comm -23 <(grep '^grant ' "$1") <(grep '^grant ' <<<"$after")) ]] &&
    [[ $(grep '^machine ' "$1") == "$(grep '^machine ' <<<"$after")" ]]
}
proxy_answers() {
  local addr=$1 tls=$2
  if [[ -n $tls ]]; then
    openssl s_client -connect "$addr:8080" -CAfile /var/lib/vp/ca/ca.crt -verify_return_error </dev/null >/dev/null 2>&1
  else
    [[ $(curl -s --max-time 5 -o /dev/null -w '%{http_code}' -x "http://$addr:8080" http://vp-health.invalid/) =~ ^[1-5][0-9][0-9]$ ]]
  fi
}
healthy() {
  local want=$1 addr ui tls scheme t restarts first_restarts=
  addr=$(env_get VP_ADDR) ui=$(env_get VP_UI_ADDR) tls=$(env_get VP_TLS_CERT)
  scheme=http; [[ -z $tls ]] || scheme=https
  for t in $(seq 60); do
    sleep 1
    if [[ $os == Darwin ]]; then
      launchctl print system/vp.proxy >/dev/null 2>&1 && launchctl print system/vp.serve >/dev/null 2>&1 || continue
    else
      systemctl is-active --quiet vp-proxy.service vp.service || continue
      restarts=$(systemctl show -p NRestarts --value vp-proxy.service vp.service | awk '{ n += $1 } END { print n + 0 }')
      [[ -n ${first_restarts:-} ]] || first_restarts=$restarts
      [[ $restarts == "$first_restarts" ]] || { echo "the services restarted after the update"; return 1; }
      ((t >= 10)) || continue
    fi
    proxy_answers "$addr" "$tls" || continue
    curl -s --max-time 5 -H "Authorization: Bearer $(as_vp cat /var/lib/vp/ui-token 2>/dev/null)" "http://$ui:9095/api/state" | grep -q '"proxy":{"ok":true' || continue
    [[ $(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' "$scheme://$addr:9094/v1/env") =~ ^(200|401|403)$ ]] || continue
    kept "$want" || { echo "the machines or active grants differ from before the update"; return 1; }
    return 0
  done
  echo "the broker didn't pass its health check within 60 seconds (services, a request through the proxy, the proxy taking vp's config, the machine endpoint)"
  return 1
}

switch() {
  local dir=$1 key=$2 want=$work/inventory args=() a log=$work/last.log installer pin
  pin=$(cat "$conf/release.pub")
  if [[ -f $dir/install/get.sh ]]; then
    pin=$(release_keys_of "$dir/install/get.sh")
    signed_by "$dir" <<<"$pin" || { echo "the release's install/get.sh doesn't list the key that signed it, so its release keys can't be adopted"; return 1; }
  fi
  inventory "$(now)" >"$want" || { echo "could not list the broker's machines; nothing changed"; return 1; }
  snapshot >"$log.snapshot" || { echo "could not snapshot the running broker, so nothing changed: $(tail -1 "$log.snapshot")"; return 1; }
  while IFS= read -r a; do [[ -z $a ]] || args+=("$a"); done <"$conf/args"
  installer=$dir/install/broker.sh
  [[ $os != Darwin ]] || { installer=$dir/install/broker-macos.sh; args+=(--no-open); }
  echo "== $(date -u) installing broker-$key" >"$log"
  if VP_UPDATING=1 VP_UPDATE_PIN="$pin" VP_UPDATE_SITE="$(site)" VP_UPDATE_MANIFEST="$dir/manifest" \
    VP_AGAIN="$(again) -s --" "$installer" --dist "$dir/dist" ${args[@]+"${args[@]}"} </dev/null >>"$log" 2>&1 &&
    healthy "$want" >>"$log" 2>&1; then
    echo "== healthy" >>"$log"
    return 0
  fi
  tail -1 "$log"
  echo "== rolling back" >>"$log"
  restore all >>"$log" 2>&1 && healthy "$want" >>"$log" 2>&1 && return 2
  return 3
}

apply() {
  local dir c
  dir=$(mktemp -d "$work/stage.XXXXXX")
  apply_in "$dir"; c=$?
  rm -rf "$dir"
  return $c
}
apply_in() {
  local dir=$1 key out code
  check "$dir" || { echo "$(st error)"; return 1; }
  key=$(field key "$dir/manifest")
  [[ $(st newer) == 1 ]] || { echo "up to date (broker-$(installed 1))"; return 0; }
  failed_before "$key" && { echo "broker-$key failed its health check here before; waiting for a newer release"; return 0; }
  out=$(download "$dir") || { remember result "download of broker-$key failed: $out"; remember at "$(now)"; echo "$out"; return 1; }
  trap '' HUP INT TERM
  out=$(locked switch "$dir" "$key"); code=$?
  remember at "$(now)"
  case $code in
  0) remember result "updated to broker-$key"; remember newer 0; echo "updated to broker-$key" ;;
  2) echo "$key" >>"$conf/failed"; remember result "broker-$key failed its health check and was rolled back: $out"; echo "broker-$key failed its health check; rolled back to broker-$(installed 1): $out" ;;
  1) remember result "broker-$key not installed: $out"; echo "broker-$key not installed: $out" ;;
  *) echo "$key" >>"$conf/failed"; remember result "broker-$key failed and the rollback failed too: $out (see $work/last.log)"; echo "broker-$key failed, and so did the rollback; see $work/last.log" ;;
  esac
  return $((code == 0 ? 0 : 1))
}

back() {
  local want=$work/inventory
  inventory "$(now)" >"$want" || { echo "could not list the broker's machines; nothing changed"; return 1; }
  restore programs && healthy "$want"
}

locked() {
  as_vp sh -c 'umask 077; [ -e "$1" ] || [ -L "$1" ] || : >>"$1"' sh "$lockfile" 2>/dev/null
  perl -e 'use Fcntl qw(:flock O_RDONLY O_NOFOLLOW O_NONBLOCK); sub refuse { print "@_\n"; exit 1 } my $p = shift; sysopen(my $f, $p, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or refuse("$p: $!"); -f $f or refuse("$p is not a plain file"); flock($f, LOCK_EX) or refuse("$!"); my $r = system(@ARGV); exit($r == -1 ? 1 : $r & 127 ? 3 : $r >> 8)' "$lockfile" bash "$self" locked "$@"
}

install -d -m 700 "$work"
install -d -m 755 "$conf"
case "${1:-} ${2:-}" in
"locked switch"*) switch "$3" "$4"; exit ;;
"tick "*)
  reminders || auto || { say_status; exit 0; }
  if auto; then apply >/dev/null 2>&1; else d=$(mktemp -d "$work/check.XXXXXX"); check "$d" >/dev/null 2>&1; rm -rf "$d"; fi
  say_status ;;
"check "*)
  d=$(mktemp -d "$work/check.XXXXXX"); check "$d"; c=$?; rm -rf "$d"; say_status
  ((c == 0)) || die "$(st error)"
  if [[ $(st newer) == 1 ]]; then
    echo "a newer vp is out: $(st version) (broker-$(st latest)); this broker runs broker-$(installed 1)"
  else
    echo "up to date: broker-$(installed 1)"
  fi ;;
"on "*)
  pinned || die "this broker was installed from a clone, so it has no pinned release key to check updates against; install it with the install line ($(again)) to use automatic updates"
  echo on >"$conf/auto"
  remember result ""
  say_status
  echo "Automatic updates are on. Once a day this broker checks $(site) and installs a newer release signed with a pinned release key,"
  echo "then checks itself with a request through the proxy and rolls back on its own if that fails. Off: vp update off.  Now: vp update." ;;
"off "*)
  rm -f "$conf/auto"
  say_status
  echo "Automatic updates are off. vp still says when a newer release is out (vp update reminders off stops that)." ;;
" " | "now "*)
  apply; c=$?; say_status; exit $c ;;
"back "*)
  [[ -f $work/snapshot.tgz ]] || die "there is no earlier install to go back to"
  rm -f "$conf/auto"
  trap '' HUP INT TERM
  out=$(locked back 2>&1); c=$?
  if ((c == 0)); then remember result "went back to broker-$(installed 1) by hand; automatic updates turned off"; else remember result "going back failed: $out"; fi
  remember at "$(now)"
  say_status
  ((c == 0)) || die "going back failed: $out"
  echo "Back on broker-$(installed 1). Automatic updates are off, so it stays there; vp update on turns them on again." ;;
"locked back") back ;;
"reminders on") rm -f "$conf/reminders"; say_status; echo "vp says when a newer release is out (one anonymous check a day)." ;;
"reminders off") echo off >"$conf/reminders"; say_status; echo "No more version checks or reminders$(auto && echo "; automatic updates stay on and still check daily")." ;;
"status "*) say_status; cat "$status" ;;
*) echo "usage: vp update [on | off | back | check | status | reminders on|off]" >&2; exit 2 ;;
esac
