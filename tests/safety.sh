#!/usr/bin/env bash
# No host configuration changes. Run: bash tests/safety.sh
set -Eeuo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1090
source <(sed '/^main "\$@"$/d' "$repo/lib/ubuntu-setup.sh")
exec 3>&1 4>/dev/null 5>&2
FDS_READY=1
trap - ERR
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT
export SETUP_LOG_DIR="$test_dir/logs"
detail() { :; }
ok() { :; }
warn() { :; }
die() { printf 'expected rejection: %s\n' "$*" >&2; exit 1; }
assert() { "$@" || { printf 'Assertion failed: %s\n' "$*" >&2; exit 1; }; }
reject() { if ("$@") >"$test_dir/rejection" 2>&1; then echo "Unexpected success: $*" >&2; exit 1; fi; }

for value in 0 65536 9999999999999999999999999999999 abc; do
  reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --ssh-port="$value"
done
for value in "bad';touch /tmp/injected;#" '-host' 'host..name' 'host/name'; do
  reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --hostname="$value"
done
for value in ',' 'ssh,,base' '*'; do reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --only="$value"; done
for option in --skip= --ui= --only= --exclude= --base= --pubkey=; do reject bash "$repo/lib/ubuntu-setup.sh" --dry-run "$option"; done
for value in ',' 'ssh,,base' '*' 'dockre'; do reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --skip="$value"; done
reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --skip=ssh --only=base

# Removed software components and legacy module/UI flags are warned and ignored
# so existing unattended workflows keep passing.
(
  parse_args --skip=docker,ssh --skip=fail2ban --exclude=bun,dokploy,cloudflared --ui=tunnel --ui-public --reinstall-dokploy --ui-allow=192.168.1.0/24 --base=https://example.com/scripts
  validate_args
  plan_components
  assert test "${#SKIPPED[@]}" = 2
  assert test "${#TO_RUN[@]}" = 8
  for name in ssh fail2ban; do reject is_enabled "$name"; done
  assert is_enabled verify
  assert test "${#DEPRECATION_WARNINGS[@]}" -ge 5
)
(
  parse_args --ui=local
  validate_args
  assert test "$OPT_LOCAL" = 1
  assert test "${#DEPRECATION_WARNINGS[@]}" = 1
)
(
  parse_args --only=dokploy,bun
  validate_args
  plan_components
  assert test "$STEP_TOTAL" = 0
  assert test "$ONLY_HAD_REMOVED" = 1
)
(
  out="$(bash "$repo/lib/ubuntu-setup.sh" --dry-run --only=dokploy 2>&1)"
  assert grep -q 'NO-OP' <<<"$out"
  assert grep -q "Component 'dokploy' was removed" <<<"$out"
)
echo 'PASS: removed software components and flags warn and keep workflows passing'

# Failing runs must write to a log file and print its full path on stderr.
(
  if out="$(bash "$repo/lib/ubuntu-setup.sh" --dry-run --ssh-port=0 2>&1)"; then
    echo 'Unexpected success for invalid --ssh-port=0' >&2
    exit 1
  fi
  log_path="$(awk '/Error log/ {print $NF}' <<<"$out")"
  assert test -n "$log_path"
  assert test "${log_path#/}" != "$log_path"
  assert test -f "$log_path"
  assert grep -q 'FATAL:' "$log_path"
)
echo 'PASS: error logging writes to a file and shows its full path on failure'

bash "$repo/lib/ubuntu-setup.sh" --list >"$test_dir/list"
for entry in "${COMPONENTS[@]}"; do
  assert grep -qE "^[[:space:]]+${entry%%:*}[[:space:]]" "$test_dir/list"
done
for removed in docker dokploy cloudflared bun; do
  if grep -qE "^[[:space:]]+${removed}[[:space:]]" "$test_dir/list"; then exit 1; fi
done
bash "$repo/lib/ubuntu-setup.sh" --help >"$test_dir/help"
assert test "$(grep -c '^  --' "$test_dir/help")" = 12
echo 'PASS: compact help and clean component list'

(
  step() { :; }
  apt_ensure_lists() { :; }
  apt_install() { shift; printf '%s\n' "$@" >"$test_dir/base-packages"; }
  parse_args --skip=ssh,firewall
  validate_args
  fn_base
  if grep -qE '^(openssh-server|openssh-client|ufw)$' "$test_dir/base-packages"; then exit 1; fi
  assert grep -qx curl "$test_dir/base-packages"
  OPT_EXCLUDE='' OPT_EXCLUDE_CLEAN=''
  fn_base
  for package in openssh-server openssh-client ufw; do assert grep -qx "$package" "$test_dir/base-packages"; done
)
echo 'PASS: skipped SSH/UFW packages stay out of base installation; defaults retain them'

OPT_HOSTNAME=valid-host.example OPT_SSH_PORT=00022 OPT_EXCLUDE='' OPT_ONLY=''
validate_args
assert test "$OPT_SSH_PORT" = 22
OPT_ONLY=fail2ban
validate_args
OPT_ONLY='' OPT_ONLY_CLEAN=''
assert is_ipv4 255.255.255.255
reject is_ipv4 999.1.1.1
OPT_PUBKEY=$'ssh-ed25519 AAAA\nssh-rsa BBBB'
reject validate_args
OPT_PUBKEY=''
echo 'PASS: input rejection and port normalisation'

reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --lockdown-interface=eth0
reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --ssh-allow=192.0.2.1
reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --lockdown-interface=lo --ssh-allow=none
for value in 0.0.0.0/0 192.0.2.1/0 256.1.1.1 1.2.3.4/33 ::1 '192.0.2.1;bad'; do
  reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --lockdown-interface=eth0 --ssh-allow="$value"
done
for value in firewall verify; do
  reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --lockdown-interface=eth0 --ssh-allow=none --skip="$value"
done
reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --ssh-key-only
reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --ssh-key-only --username=deploy
reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --ssh-key-only --username=deploy --pubkey='ssh-ed25519 AAAA' --local
assert ipv4_in_cidr 192.0.2.23 192.0.2.0/24
assert ipv4_in_cidr 192.0.2.23 192.0.2.23
reject ipv4_in_cidr 192.0.3.1 192.0.2.0/24
reject ipv4_in_cidr 2001:db8::1 192.0.2.0/24
echo 'PASS: explicit ingress/key-only input validation and SSH source membership'

(
  have() { return 0; }
  sshd() { printf 'port 22\n'; }
  systemctl() {
    case "$1" in
      show) printf '0.0.0.0:2222 (Stream)\n' ;;
      is-enabled) return 0 ;;
    esac
  }
  SSH_CONNECTION='192.0.2.2 40000 198.51.100.1 2200'
  OPT_SSH_PORT=22 OPT_SSH_PORT_SET=0
  discover_ssh_ports
  assert test "$SSH_LISTEN_PORTS" = 2222
  assert test "$OPT_SSH_PORT" = 2222
  for port in 22 2200 2222; do
    assert grep -qx "$port" <<<"$SSH_GUARD_PORTS"
  done
)
echo 'PASS: existing socket and current-session SSH ports retained without configuring SSH'

(
  step() { :; }
  has_container_workloads() { return 1; }
  have() { return 0; }
  ss() { printf 'udp UNCONN 0 0 0.0.0.0:68 0.0.0.0:*\nudp UNCONN 0 0 [::]:546 [::]:*\nudp UNCONN 0 0 0.0.0.0:123 0.0.0.0:*\ntcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:*\n'; }
  ufw() { echo 'Status: inactive'; }
  run() { printf '%s\n' "$*" >>"$test_dir/firewall-commands"; }
  run_sh() { run "$@"; }
  OPT_SSH_PORT=22 OPT_LOCKDOWN_INTERFACES=eth0 OPT_SSH_ALLOW=192.0.2.1/32
  fn_firewall
  assert test "$FIREWALL_APPLIED" = 1
  assert grep -q 'ufw allow from 192.0.2.1/32 to any port 22' "$test_dir/firewall-commands"
  if grep -qE 'docker_gwbridge|docker0|allow (22|80|443)/' "$test_dir/firewall-commands"; then exit 1; fi
  FIREWALL_APPLIED=0
  ss() { printf 'tcp LISTEN 0 128 0.0.0.0:80 0.0.0.0:*\n'; }
  fn_firewall
  assert test "$FIREWALL_APPLIED" = 0
  ss() { printf 'tcp LISTEN 0 128 0.0.0.0:8006 0.0.0.0:*\n'; }
  fn_firewall
  assert test "$FIREWALL_APPLIED" = 0
)
echo 'PASS: DHCP/NTP do not skip fresh-host firewall; existing web and other services preserve policy'

OPT_DRY_RUN=0
write_file "$test_dir/config" 0600 original
assert test "$(stat -c %a "$test_dir/config")" = 600
if write_file "$test_dir/config" 0600 original; then die 'Unchanged write reported changed'; fi
chmod 666 "$test_dir/config"
write_file "$test_dir/config" 0600 original
assert test "$(stat -c %a "$test_dir/config")" = 600
ln -s "$test_dir/config" "$test_dir/link"
reject write_file "$test_dir/link" 0600 replacement
assert test "$(cat "$test_dir/config")" = original
(
  mv() { return 1; }
  if (write_file "$test_dir/config" 0600 replacement || true); then exit 1; fi
)
assert test "$(cat "$test_dir/config")" = original
OPT_DRY_RUN=1
write_file "$test_dir/missing" 0644 preview
assert test ! -e "$test_dir/missing"
echo 'PASS: atomic writes, symlink refusal, failed-write preservation and dry-run'

OPT_USERNAME=deploy
passwd() { die 'Password mutation attempted'; }
lock_root_password
unset -f passwd
echo 'PASS: rescue password preserved'

(
  apt_lock_held() { return 0; }
  sleep() { :; }
  systemctl() { echo unexpected-stop >>"$test_dir/stop"; }
  OPT_DRY_RUN=1
  wait_for_system_ready
  OPT_DRY_RUN=0
  reject wait_for_system_ready
  assert test ! -e "$test_dir/stop"
)
echo 'PASS: package contention times out without killing an updater; preview never waits'

(
  step() { :; }
  OPT_DRY_RUN=1 OS_BASE_ID=ubuntu OS_CODENAME=noble
  apt_ensure_lists() { :; }
  apt_install() { :; }
  write_file() { if [ "$1" = /etc/apt/apt.conf.d/52-server-init ]; then printf '%s\n' "$3" >"$test_dir/unattended"; fi; }
  fn_unattended
  assert grep -q 'archive=noble-security' "$test_dir/unattended"
  if grep -q '^#clear Unattended-Upgrade::Package-Blacklist' "$test_dir/unattended"; then exit 1; fi
  assert grep -q 'Automatic-Reboot "false"' "$test_dir/unattended"
  assert grep -q 'Remove-Unused-Dependencies "false"' "$test_dir/unattended"
)
echo 'PASS: generated unattended policy preserves blacklist and disables reboot/removal'

(
  in_container() { return 0; }
  write_file() { printf '%s\n' "$3" >>"$test_dir/sysctls"; }
  run() { [ "$1" != modprobe ] || die 'CT attempted to load a host module'; }
  harden_sysctl
  tune_sysctl
  if grep -qE '^(fs|kernel|vm)\.' "$test_dir/sysctls"; then exit 1; fi
  assert grep -q '^net\.' "$test_dir/sysctls"
)
echo 'PASS: CT configuration excludes host-owned sysctls and module loading'

(
  OPT_DRY_RUN=1
  in_container() { return 1; }
  write_file() { printf '%s\n' "$1" >>"$test_dir/power-files"; return 0; }
  run() { printf '%s\n' "$*" >>"$test_dir/power-cmds"; return 0; }
  systemctl() { return 1; }
  tune_power
  tune_cpu_governor
  tune_wifi_power
  assert grep -qx '/etc/systemd/logind.conf.d/99-server-init.conf' "$test_dir/power-files"
  assert grep -qx '/usr/local/sbin/cpu-performance-governor' "$test_dir/power-files"
  assert grep -qx '/etc/systemd/system/cpu-performance-governor.service' "$test_dir/power-files"
  assert grep -qx '/usr/local/sbin/server-init-wifi-power' "$test_dir/power-files"
  assert grep -qx '/etc/systemd/system/server-init-wifi-power.service' "$test_dir/power-files"
  assert grep -qx '/etc/udev/rules.d/99-server-init-wifi-power.rules' "$test_dir/power-files"
  assert grep -q 'systemctl mask sleep.target' "$test_dir/power-cmds"
)
echo 'PASS: unified power management (lid/sleep, CPU governor, Wi-Fi) applies on non-container hosts'

unset -f have
have() { command -v "$1" >/dev/null 2>&1; }
for file in "$repo/lib/ubuntu-setup.sh" "$repo"/tests/*.sh; do bash -n "$file"; done
assert test "$(tail -n 1 "$repo/lib/ubuntu-setup.sh")" = 'main "$@"'
head -n -2 "$repo/lib/ubuntu-setup.sh" >"$test_dir/truncated.sh"
out="$(bash "$test_dir/truncated.sh" --dry-run 2>&1 || true)"
assert test -z "$out"
echo 'PASS: syntax check and truncated-download safety (main runs only at EOF)'
