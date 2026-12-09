#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH" BOXD_TOKEN="${BOXD_TOKEN:-${BOXD_API_KEY:-}}"
[[ -n "$BOXD_TOKEN" ]] || { echo "set BOXD_TOKEN or BOXD_API_KEY to a boxd API key" >&2; exit 1; }
command -v boxd >/dev/null || { echo "install the boxd CLI first" >&2; exit 1; }

sfx=${VP_VMS:-$(openssl rand -hex 3)}
broker=vp-bkbroker-$sfx store=vp-bkstore-$sfx
tmp=$(mktemp -d)
on() { local m=$1; shift; boxd machine exec "$m" -- bash -c "$*" 2>&1; }
down() {
  rm -rf "$tmp"
  if [[ "${KEEP:-}" == 1 ]]; then echo "VMs kept: VP_VMS=$sfx ./vm/backup-offsite-vm.sh to reuse them"; return; fi
  for m in $broker $store; do boxd machine rm "$m" -y >/dev/null 2>&1; done
}
trap down EXIT

echo "VMs: $broker $store"
source ./vm/boxd-vms.sh
vms_new --delete-after 3h $broker $store && wg_star $broker $store || exit 1
ip_of() { vm_ip "$1" || exit 1; }
bip=$(ip_of $broker) && sip=$(ip_of $store) || exit 1
echo "WireGuard IPs: broker $bip, store $sip"

fail=0
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: expected '$2', got '$3'"; fail=1; fi
}
has() {
  if [[ "$3" == *"$2"* ]]; then echo "PASS  $1"; else echo "FAIL  $1: no '$2' in: $(tail -c 600 <<<"$3")"; fail=1; fi
}
page() { on $broker "curl -s -H \"Authorization: Bearer \$(sudo cat /var/lib/vp/ui-token)\" http://127.0.0.1:9095/api/state" | jq -c .backup; }
setenv() {
  local kv k
  for kv in "$@"; do
    k=${kv%%=*}
    on $broker "sudo sed -i '/^$k=/d' /etc/vp/broker.env; printf '%s\n' $(printf '%q' "$kv") | sudo tee -a /etc/vp/broker.env >/dev/null"
  done
}
backups_here() { on $broker "sudo ls /var/lib/vp-backups" | grep -E '^broker-' | paste -sd' '; }
backups_there() { on $store "sudo ls ~vpstore/vp-backups 2>/dev/null" | grep -E '^broker-' | paste -sd' '; }
runs() { on $broker "sudo grep -cE '^vp backup run: .* ok: broker-|^vp: backup run FAILED' /var/lib/vp/vp.log"; }
wait_run() {
  for _ in $(seq 60); do
    [[ $(on $broker "sudo awk -F'\t' '\$1 == \"finished\" {print \$2}' /var/lib/vp/backup.status 2>/dev/null") -gt $1 ]] 2>/dev/null && return
    sleep 2
  done
}
vmnow() { on $broker "date +%s"; }

(cd .. && git ls-files -co --exclude-standard -z | tar --null -T - -czf "$tmp/repo.tgz")
size=$(wc -c <"$tmp/repo.tgz")
for _ in 1 2 3 4; do
  boxd machine cp "$tmp/repo.tgz" "$broker:/tmp/repo.tgz" >/dev/null 2>&1
  [[ "$(on $broker "wc -c </tmp/repo.tgz" | tail -1)" == "$size" ]] && break
done
on $broker "rm -rf ~/vp && mkdir -p ~/vp && tar -xzf /tmp/repo.tgz -C ~/vp && for i in 1 2 3; do
  ~/vp/install/broker.sh --ip $bip >/tmp/broker-install.log 2>&1 && break; echo \"broker.sh failed (try \$i): \$(tail -3 /tmp/broker-install.log)\"; done; cat /tmp/broker-install.log" >"$tmp/broker.out"
sed -n '/^The broker is running/,$p' "$tmp/broker.out" | sed 's/^/  | /'
check "install: backup timer enabled and active; no renewal trigger (vp-backup.path)" "enabled active not-found" \
  "$(on $broker "systemctl is-enabled vp-backup.timer; systemctl is-active vp-backup.timer; systemctl is-enabled vp-backup.path" | paste -sd' ')"
check "install: backup key pair created; the private key root-only, outside the state" "400 root yes" \
  "$(on $broker "sudo stat -c '%a %U' /etc/vp/backup.key; sudo test -f /var/lib/vp/backup.crt && echo yes" | paste -sd' ')"
wait_run 0
check "install: the first backup ran right away" "yes" "$([[ $(backups_here | wc -w) -ge 1 ]] && echo yes)"
check "install: vp.log stays the vp user's, and vp serve never restarted" "vp NRestarts=0" \
  "$(on $broker "sudo stat -c %U /var/lib/vp/vp.log; systemctl show vp.service -p NRestarts" | paste -sd' ')"
check "owner page: backups work but stay on the broker, and the key is still there" '"local" "/etc/vp/backup.key"' \
  "$(page | jq -c '.state, .key' | paste -sd' ')"

on $broker "sudo install -m 644 /etc/vp/backup.key /tmp/k.pem" >/dev/null
boxd machine cp "$broker:/tmp/k.pem" "$tmp/backup.key" >/dev/null 2>&1
on $broker "sudo shred -u /tmp/k.pem /etc/vp/backup.key" >/dev/null
check "key moved off the broker: the page stops warning" "1 \"\"" \
  "$(grep -c 'BEGIN PRIVATE KEY' "$tmp/backup.key") $(page | jq -c .key)"

pub=$(on $broker "sudo cat /etc/vp/backup/.ssh/id_ed25519.pub")
on $store "id vpstore >/dev/null 2>&1 || sudo useradd -m -s /bin/bash vpstore
  sudo -u vpstore sh -c 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf \"%s\n\" \"$pub\" >~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys'
  command -v sshd >/dev/null || { sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server; } >/dev/null 2>&1
  sudo systemctl unmask ssh.socket >/dev/null 2>&1; sudo systemctl enable --now ssh >/dev/null 2>&1 ||
    { sudo mkdir -p /run/sshd && sudo /usr/sbin/sshd; }; sleep 1; echo \"sshd: \$(sudo ss -ltnH 'sport = :22' | wc -l) listener(s)\"" | sed 's/^/  | store ssh: /'
s3key=AKVPBACKUP s3secret=$(openssl rand -hex 16)
on $store "for _ in 1 2 3 4 5; do [ -x ~/rclone ] && break
    curl -fsSL --retry 3 -o /tmp/rc.zip https://downloads.rclone.org/rclone-current-linux-amd64.zip &&
    python3 -c 'import zipfile,sys; z=zipfile.ZipFile(\"/tmp/rc.zip\"); n=[x for x in z.namelist() if x.endswith(\"/rclone\")][0]; open(sys.argv[1],\"wb\").write(z.read(n))' ~/rclone && chmod +x ~/rclone; sleep 3; done
  mkdir -p ~/s3/vpbak && (setsid nohup ~/rclone serve s3 --auth-key $s3key,$s3secret --addr $sip:9000 ~/s3 >/tmp/rclone.log 2>&1 </dev/null &)
  sleep 2; ~/rclone version | head -1" | sed 's/^/  | store s3: /'

on $broker "sudo mkdir -p /etc/systemd/system/vp-backup.timer.d && printf '%s\n' '[Timer]' 'OnCalendar=' 'OnCalendar=*:*:0/20' \
  'RandomizedDelaySec=0' 'AccuracySec=1s' | sudo tee /etc/systemd/system/vp-backup.timer.d/e2e.conf >/dev/null &&
  sudo systemctl daemon-reload && sudo systemctl restart vp-backup.timer" >/dev/null
setenv "VP_BACKUP_TO=vpstore@$sip:vp-backups" VP_BACKUP_KEEP=3
before=$(runs)
echo "waiting 90 s for scheduled runs"
sleep 90
after=$(runs)
check "schedule: the timer ran backups by itself (at least 3 in 90 s)" "yes" "$([[ $((after - before)) -ge 3 ]] && echo yes || echo "$((after - before)) runs")"
on $broker "sudo grep -E '^vp backup run: .* ok: |^vp: backup run FAILED' /var/lib/vp/vp.log | tail -4" | sed 's/^/  | vp.log: /'
here=$(backups_here) there=$(backups_there)
check "retention: the broker keeps the newest VP_BACKUP_KEEP=3" "3" "$(wc -w <<<"$here")"
check "offsite: the store holds the same 3 backups" "$here" "$there"
check "retention: older backups were pruned on both sides" "yes" \
  "$(on $broker "sudo grep -c 'removed broker-.* (VP_BACKUP_KEEP=3)' /var/lib/vp/vp.log" | awk '{print ($1 >= 4) ? "yes" : $1}')"
check "owner page: OK, with the newest file and where it went" "\"ok\" \"${there##* }\" \"vpstore@$sip:vp-backups\"" \
  "$(page | jq -c '.state, .file, .to' | paste -sd' ')"

on $broker "sudo systemctl stop vp-backup.timer" >/dev/null
on $broker "sudo -u vp sh -c 'umask 077; echo MOCK-e2e-\$(openssl rand -hex 8) >/var/lib/vp/vault/mock-e2e'
  vp secret add mock-e2e file:/var/lib/vp/vault/mock-e2e >/dev/null; vp machine add laptop 10.9.9.9 >/dev/null
  vp grant mock-e2e --machine laptop --host api.example.com >/dev/null 2>&1; vp list" | cut -f1-9 >"$tmp/list"
t=$(vmnow); on $broker "sudo systemctl start vp-backup.service" >/dev/null; wait_run "$t"
newest=$(backups_there | awk '{print $NF}')

boxd machine cp "$tmp/backup.key" "$store:/tmp/backup.key" >/dev/null 2>&1
boxd machine cp iron-proxy.base.yaml "$store:/tmp/iron-proxy.base.yaml" >/dev/null 2>&1
on $broker "sudo cp /usr/local/lib/vp/vp /tmp/vp && sudo chmod 755 /tmp/vp" >/dev/null
boxd machine cp "$broker:/tmp/vp" "$tmp/vp" >/dev/null 2>&1 && boxd machine cp "$tmp/vp" "$store:/tmp/vp" >/dev/null 2>&1
on $store "chmod +x /tmp/vp; sudo cp ~vpstore/vp-backups/$newest /tmp/newest.vpbak; sudo chmod 644 /tmp/newest.vpbak
  cd /tmp && VP_STATE=/tmp/restored VP_NO_RELOAD=1 VP_BASE=/tmp/iron-proxy.base.yaml ./vp restore /tmp/newest.vpbak --key /tmp/backup.key" >"$tmp/restore.out"
sed 's/^/  | /' "$tmp/restore.out"
check "restore from the ssh copy: same grants as the broker" "" \
  "$(diff "$tmp/list" <(on $store "cd /tmp && VP_STATE=/tmp/restored ./vp list" | cut -f1-9))"

setenv "VP_BACKUP_TO=http://$sip:9000/vpbak/broker1" "AWS_ACCESS_KEY_ID=$s3key" "AWS_SECRET_ACCESS_KEY=$s3secret"
for _ in 1 2 3 4; do t=$(vmnow); on $broker "sudo systemctl start vp-backup.service" >/dev/null; wait_run "$t"; sleep 1; done
objects=$(on $store "ls ~/s3/vpbak/broker1" | grep -E '^broker-' | paste -sd' ')
check "S3: the bucket keeps the newest VP_BACKUP_KEEP=3" "3" "$(wc -w <<<"$objects")"
check "S3: the same newest backups as the broker" "$(backups_here)" "$objects"
check "owner page: OK, copied to the bucket" "\"ok\" \"http://$sip:9000/vpbak/broker1\"" "$(page | jq -c '.state, .to' | paste -sd' ')"
newest=${objects##* }
on $store "curl -sS --fail -o /tmp/s3.vpbak --aws-sigv4 aws:amz:us-east-1:s3 --user $s3key:$s3secret -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' \
  http://$sip:9000/vpbak/broker1/$newest && cd /tmp && rm -rf /tmp/r2 && VP_STATE=/tmp/r2 VP_NO_RELOAD=1 VP_BASE=/tmp/iron-proxy.base.yaml ./vp restore /tmp/s3.vpbak --key /tmp/backup.key" >"$tmp/s3restore.out"
check "S3: a backup downloaded from the bucket restores" "1" "$(grep -c '^restored' "$tmp/s3restore.out")"
check "S3: same grants as the broker" "" "$(diff <(on $broker "vp list" | cut -f1-9) <(on $store "cd /tmp && VP_STATE=/tmp/r2 ./vp list" | cut -f1-9))"

setenv "AWS_SECRET_ACCESS_KEY=wrong"
t=$(vmnow); on $broker "sudo systemctl start vp-backup.service" >/dev/null; wait_run "$t"
check "S3 failure: the unit failed" "failed" "$(on $broker "systemctl is-failed vp-backup.service")"
has "S3 failure: vp.log says why" "vp: backup run FAILED: copying to http://$sip:9000/vpbak/broker1 failed: curl: (22) The requested URL returned error: 403 SignatureDoesNotMatch" \
  "$(on $broker "sudo tail -3 /var/lib/vp/vp.log")"
check "S3 failure: the owner page shows it, with the reason" '"failed" true' \
  "$(page | jq -c '.state, (.error | contains("SignatureDoesNotMatch"))' | paste -sd' ')"
setenv "VP_BACKUP_TO=vpstore@$sip:vp-backups"
on $store "sudo truncate -s 0 ~vpstore/.ssh/authorized_keys" >/dev/null
t=$(vmnow); on $broker "sudo systemctl start vp-backup.service" >/dev/null; wait_run "$t"
has "ssh failure: the owner page shows it, with the reason" "\"failed\" \"copying to vpstore@$sip:vp-backups failed: ssh (exit status: 255): vpstore@$sip: Permission denied (publickey" \
  "$(page | jq -c '.state, .error' | paste -sd' ')"
on $store "printf '%s\n' '$pub' | sudo tee ~vpstore/.ssh/authorized_keys >/dev/null" >/dev/null
t=$(vmnow); on $broker "sudo systemctl start vp-backup.service" >/dev/null; wait_run "$t"
check "recovery: the next good run clears it, on the page and in the unit" '"ok" "" not-failed' \
  "$(page | jq -c '.state, .error' | paste -sd' ') $(on $broker "systemctl is-failed --quiet vp-backup.service || echo not-failed")"

[[ $fail == 0 ]] || { echo; echo "broker vp.log:"; on $broker "sudo grep 'backup' /var/lib/vp/vp.log | tail -15"; }
exit $fail
