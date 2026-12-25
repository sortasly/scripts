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
for option in --skip --only --exclude --ssh-port --username --pubkey; do
  reject bash "$repo/lib/ubuntu-setup.sh" "$option"
  reject bash "$repo/lib/ubuntu-setup.sh" "$option" --dry-run
done
for value in ',' 'ssh,,base' '*' 'dockre'; do reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --skip="$value"; done
reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --skip=ssh --only=base
reject bash "$repo/lib/ubuntu-setup.sh" --dry-run --username=abcdefghijklmnopqrstuvwxyz0123456
(
  parse_args --ssh-port 2222 --skip ssh,fail2ban --username deploy -n -v
  validate_args
  assert test "$OPT_SSH_PORT" = 2222
  assert test "$OPT_USERNAME" = deploy
  assert test "$OPT_DRY_RUN" = 1
  assert test "$OPT_VERBOSE" = 1
  reject is_enabled ssh
  reject is_enabled fail2ban
)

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
assert test "$(grep -c '^  --' "$test_dir/help")" = 20
echo 'PASS: complete help and clean component list'

(
  step() { :; }
  apt_ensure_lists() { :; }
  apt_install() { shift; printf '%s\n' "$@" >"$test_dir/base-packages"; }
  parse_args --skip=ssh,firewall
  validate_args
  fn_base
  if grep -qE '^(openssh-server|openssh-client|ufw|apt-transport-https)$' "$test_dir/base-packages"; then exit 1; fi
  assert grep -qx curl "$test_dir/base-packages"
  assert grep -qx bind9-dnsutils "$test_dir/base-packages"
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
  ss() { printf 'udp UNCONN 0 0 0.0.0.0:68 0.0.0.0:*\nudp UNCONN 0 0 [::]:546 [::]:*\nudp UNCONN 0 0 0.0.0.0:123 0.0.0.0:*\nudp UNCONN 0 0 [::1]%%lo:323 [::]:*\ntcp LISTEN 0 128 [::ffff:127.0.0.1]:53 [::]:*\ntcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:*\n'; }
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
  assert grep -q '"\^runc\$";' "$test_dir/unattended"
  assert grep -q '"\^docker\[\.\]io\$";' "$test_dir/unattended"
)
echo 'PASS: generated unattended policy preserves blacklist, anchors runtime regexes and disables reboot/removal'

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

# Cloud-init forced-exit root stub detection, unblocking, and key deduplication.
(
  OPT_DRY_RUN=0
  OPT_USERNAME="$(id -un)"
  SSH_USER_HOME="$test_dir/cloud-home"
  mkdir -p "$SSH_USER_HOME/.ssh"
  cat >"$SSH_USER_HOME/.ssh/authorized_keys" <<'EOF'
no-port-forwarding,no-agent-forwarding,no-X11-forwarding,command="echo 'Please login as the user \"ubuntu\" rather than the user \"root\".';echo;sleep 10;exit 142" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyBlob12345 cloud@init
EOF
  assert test "$(ssh_count_keys)" = 0
  assert test "$(ssh_count_cloudinit_stubs)" = 1
  ssh_install_pubkey 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyBlob12345 admin@workstation'
  assert test "$(ssh_count_keys)" = 1
  assert test "$(ssh_count_cloudinit_stubs)" = 0
  assert grep -q '^# disabled cloud-init login block' "$SSH_USER_HOME/.ssh/authorized_keys"
  # Re-adding the same key blob with a different comment must not duplicate it.
  ssh_install_pubkey 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyBlob12345 admin@other-host'
  assert test "$(ssh_count_keys)" = 1
)
echo 'PASS: cloud-init forced-command root stub neutralised and identical key blobs deduplicated'

# SSH AllowUsers / DenyUsers access policy detection.
(
  reject ssh_check_user_access_policy deploy $'allowusers ubuntu root\npubkeyauthentication yes' 1
  reject ssh_check_user_access_policy deploy $'denyusers nobody deploy*\npubkeyauthentication yes' 1
  ssh_check_user_access_policy deploy $'allowusers ubuntu deploy@192.168.*\npubkeyauthentication yes' 1
  ssh_check_user_access_policy deploy $'denyusers deploy@203.0.113.9\npubkeyauthentication yes' 1
)
echo 'PASS: SSH AllowUsers and DenyUsers lockout policies detected accurately'

# Hostname /etc/hosts idempotent replacement and FQDN short-alias emission.
(
  OPT_DRY_RUN=0
  HOSTS_FILE="$test_dir/hosts"
  printf '127.0.0.1\tlocalhost\n127.0.1.1\told-host\n' >"$HOSTS_FILE"
  host_name() { echo "$OPT_HOSTNAME"; }
  OPT_HOSTNAME="node01.lab.internal"
  configure_hostname
  assert test "$(grep -c '^127\.0\.1\.1' "$HOSTS_FILE")" = 1
  assert grep -qE '^127\.0\.1\.1[[:space:]]+node01\.lab\.internal node01$' "$HOSTS_FILE"
  OPT_HOSTNAME="node02"
  configure_hostname
  assert test "$(grep -c '^127\.0\.1\.1' "$HOSTS_FILE")" = 1
  assert grep -qE '^127\.0\.1\.1[[:space:]]+node02$' "$HOSTS_FILE"
)
echo 'PASS: /etc/hosts updates replace stale 127.0.1.1 lines in place and include FQDN short alias'

# Swap skips unsupported RAM/network filesystems before allocation.
(
  step() { :; }
  STEP_SKIPPED=0 STEP_SKIP_REASON=""
  in_container() { return 1; }
  swapon() { return 0; }
  awk() {
    if [ "${2:-}" = /proc/meminfo ]; then echo 2048; else command awk "$@"; fi
  }
  df() { printf 'Avail\n20480\n'; }
  findmnt() { echo overlay; }
  OPT_DRY_RUN=0
  fn_swap
  assert test "$STEP_SKIPPED" = 1
  assert grep -q 'overlay' <<<"$STEP_SKIP_REASON"
)
echo 'PASS: swap skips unsupported overlay/RAM filesystems cleanly'

# Multi-source --pubkey: @file / path, github:USER, https:// URL, and fail-closed rejection.
(
  key1='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeyOneBlob111111 user1@host'
  key2='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeyTwoBlob222222 user2@host'
  printf '# team keys\r\n%s\r\n\r\n%s\r\n' "$key1" "$key2" >"$test_dir/team.pub"

  parse_args --pubkey="@$test_dir/team.pub"
  validate_args
  assert test "$PUBKEY_MODE" = file
  assert test "${#RESOLVED_PUBKEYS[@]}" = 2

  parse_args --pubkey="$test_dir/team.pub"
  validate_args
  assert test "$PUBKEY_MODE" = file
  assert test "${#RESOLVED_PUBKEYS[@]}" = 2

  parse_args --pubkey=github:octocat
  validate_args
  assert test "$PUBKEY_MODE" = url
  assert test "$PUBKEY_TARGET" = 'https://github.com/octocat.keys'

  for bad_pubkey in \
      'http://example.com/keys' \
      'https://' \
      'github:' \
      'github:-bad' \
      'github:bad--user' \
      "@$test_dir/missing.pub" \
      '/nonexistent/keys.pub'; do
    OPT_PUBKEY="$bad_pubkey"
    reject validate_pubkey_arg
  done

  printf '<html>not a key</html>\n' >"$test_dir/html.pub"
  OPT_PUBKEY="@$test_dir/html.pub"
  reject validate_pubkey_arg

  curl() { printf '%s\n%s\n' "$key1" "$key2"; }
  fetch_remote_pubkeys 'https://github.com/octocat.keys'
  assert test "${#RESOLVED_PUBKEYS[@]}" = 2

  OPT_DRY_RUN=0
  OPT_USERNAME="$(id -un)"
  SSH_USER_HOME="$test_dir/multi-home"
  OPT_PUBKEY='github:octocat'
  ssh_setup_keys
  assert test "$(ssh_count_keys)" = 2

  curl() { printf '<html>error page</html>\n'; }
  reject fetch_remote_pubkeys 'https://example.com/keys'
)
echo 'PASS: multi-source --pubkey (@file, github:USER, https://) validates and fails closed'

# Read-only --only=verify skips mutating preflight actions and detects sysctl drift.
(
  parse_args --only=verify
  validate_args
  plan_components
  assert is_verify_only

  OPT_DRY_RUN=1
  detect_os() { OS_ID=ubuntu OS_BASE_ID=ubuntu OS_CODENAME=noble OS_PRETTY='Ubuntu 24.04'; }
  discover_ssh_ports() { SSH_LISTEN_PORTS=22 OPT_SSH_PORT=22; }
  banner() { :; }
  wait_for_system_ready() { die 'verify-only waited for apt lock'; }
  ensure_clock() { die 'verify-only mutated clock/NTP'; }
  bootstrap_packages() { die 'verify-only attempted package bootstrap'; }
  preflight

  drift_warnings=()
  warn() { drift_warnings+=("$*"); }
  in_container() { return 1; }
  SYSCTL_PROC_ROOT="$test_dir/proc-sys"
  SYSCTL_DROPIN_DIR="$test_dir/sysctl.d"
  mkdir -p "$SYSCTL_PROC_ROOT/net/ipv4" "$SYSCTL_PROC_ROOT/net/core" "$SYSCTL_DROPIN_DIR"
  printf '1\n' >"$SYSCTL_PROC_ROOT/net/ipv4/tcp_syncookies"
  printf '8192\n' >"$SYSCTL_PROC_ROOT/net/core/somaxconn"
  printf 'net.ipv4.tcp_syncookies = 1\n' >"$SYSCTL_DROPIN_DIR/99-zzz-server-init-hardening.conf"
  printf 'net.core.somaxconn = 4096\n' >"$SYSCTL_DROPIN_DIR/99-zzz-server-init-tuning.conf"
  verify_sysctl_drift
  assert test "${#drift_warnings[@]}" = 0

  printf '0\n' >"$SYSCTL_PROC_ROOT/net/ipv4/tcp_syncookies"
  printf '128\n' >"$SYSCTL_PROC_ROOT/net/core/somaxconn"
  verify_sysctl_drift
  assert test "${#drift_warnings[@]}" = 2
)
echo 'PASS: read-only --only=verify skips mutating preflight and detects live sysctl drift'

# systemd-networkd-wait-online boot-stall drop-in: container/disabled skips,
# dynamic binary resolution, idempotency, no service restart, and verify audit.
(
  assert test "$(wait_online_dropin_path)" = '/etc/systemd/system/systemd-networkd-wait-online.service.d/99-server-init.conf'

  OPT_DRY_RUN=0
  WAIT_ONLINE_DROPIN="$test_dir/wait-online.d/99-server-init.conf"
  systemctl_calls=()
  unit_state="enabled"
  unit_state_rc=0
  unit_load="loaded"
  need_reload="no"
  unit_cat_body=$'# /lib/systemd/system/systemd-networkd-wait-online.service\n[Unit]\nDescription=Wait for Network to be Configured\n[Service]\nType=oneshot\nExecStart=-/lib/systemd/systemd-networkd-wait-online --timeout=120\n[Install]\nWantedBy=network-online.target'
  unit_show_exec=""
  have() { [ "$1" = systemctl ] || command -v "$1" >/dev/null 2>&1; }
  systemctl() {
    systemctl_calls+=("$*")
    case "$1" in
      is-enabled)
        [ -n "$unit_state" ] && printf '%s\n' "$unit_state"
        return "$unit_state_rc"
        ;;
      cat)
        [ -n "$unit_cat_body" ] || return 1
        printf '%s\n' "$unit_cat_body"
        return 0
        ;;
      show)
        case "$*" in
          *'LoadState'*) printf '%s\n' "$unit_load" ;;
          *'ExecStart'*) printf '%s\n' "$unit_show_exec" ;;
          *'NeedDaemonReload'*) printf '%s\n' "$need_reload" ;;
        esac
        return 0
        ;;
      daemon-reload) return 0 ;;
      restart|reload|start|stop) die "Unexpected service action: systemctl $*" ;;
      *) return 0 ;;
    esac
  }
  audit_warnings=()
  warn() { audit_warnings+=("$*"); }

  # 1. Container hosts skip tuning and verify without writing or warning.
  in_container() { return 0; }
  tune_network_wait_online
  assert test ! -e "$WAIT_ONLINE_DROPIN"
  assert test "${#systemctl_calls[@]}" = 0
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 0

  # 2. Non-container hosts skip when unit is missing, disabled, masked, or static.
  in_container() { return 1; }
  for bad_case in 'not-found:1:not-found' 'disabled:1:loaded' 'masked:1:masked' 'static:0:loaded'; do
    IFS=':' read -r unit_state unit_state_rc unit_load <<<"$bad_case"
    systemctl_calls=()
    tune_network_wait_online
    assert test ! -e "$WAIT_ONLINE_DROPIN"
    verify_managed_units
    assert test "${#audit_warnings[@]}" = 0
  done

  # 3. Enabled unit before drop-in exists: verify warns; tuning writes exact
  #    drop-in and reloads systemd once without restarting the service.
  unit_state="enabled" unit_state_rc=0 unit_load="loaded"
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 1
  audit_warnings=()

  systemctl_calls=()
  tune_network_wait_online
  assert test -f "$WAIT_ONLINE_DROPIN"
  expected_dropin=$'# Managed by ubuntu-setup.sh (Ubuntu Server Setup).\n[Service]\nExecStart=\nExecStart=/lib/systemd/systemd-networkd-wait-online --any --timeout=30'
  assert test "$(cat "$WAIT_ONLINE_DROPIN")" = "$expected_dropin"
  assert grep -qx 'daemon-reload' < <(printf '%s\n' "${systemctl_calls[@]}")

  # 4. Idempotent rerun (even when systemctl cat now includes our drop-in):
  #    no rewrite and no second daemon-reload; verify passes cleanly.
  unit_cat_body="${unit_cat_body}"$'\n\n'"# ${WAIT_ONLINE_DROPIN}"$'\n'"${expected_dropin}"
  systemctl_calls=()
  tune_network_wait_online
  if grep -qx 'daemon-reload' < <(printf '%s\n' "${systemctl_calls[@]}"); then
    die 'Unchanged wait-online drop-in triggered systemctl daemon-reload'
  fi
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 0

  # 5. Upstream path migration (/lib -> /usr/lib) is picked up despite existing
  #    99-server-init.conf block in systemctl cat.
  unit_cat_body=$'# /usr/lib/systemd/system/systemd-networkd-wait-online.service\n[Service]\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online\n\n'"# ${WAIT_ONLINE_DROPIN}"$'\n'"${expected_dropin}"
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 1
  audit_warnings=()
  systemctl_calls=()
  tune_network_wait_online
  assert grep -qx 'ExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=30' "$WAIT_ONLINE_DROPIN"
  assert grep -qx 'daemon-reload' < <(printf '%s\n' "${systemctl_calls[@]}")
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 0

  # 6. Fallback resolution via systemctl show and filesystem fallback paths.
  unit_cat_body=""
  unit_show_exec='{ path=/opt/systemd/systemd-networkd-wait-online ; argv[]=/opt/systemd/systemd-networkd-wait-online ; ignore_errors=no }'
  assert test "$(resolve_wait_online_bin)" = '/opt/systemd/systemd-networkd-wait-online'

  unit_show_exec=""
  mkdir -p "$test_dir/fallback-lib"
  printf '#!/bin/sh\nexit 0\n' >"$test_dir/fallback-lib/systemd-networkd-wait-online"
  chmod 0755 "$test_dir/fallback-lib/systemd-networkd-wait-online"
  WAIT_ONLINE_FALLBACKS="$test_dir/missing-usr/systemd-networkd-wait-online:$test_dir/fallback-lib/systemd-networkd-wait-online"
  assert test "$(resolve_wait_online_bin)" = "$test_dir/fallback-lib/systemd-networkd-wait-online"
  unset WAIT_ONLINE_FALLBACKS

  # 7. Drift cases in verify_managed_units: missing ExecStart= reset, wrong
  #    flags, NeedDaemonReload=yes, and symlinked drop-in.
  unit_cat_body=$'[Service]\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online'
  printf '[Service]\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=30\n' >"$WAIT_ONLINE_DROPIN"
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 1
  audit_warnings=()

  printf '[Service]\nExecStart=\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online --timeout=120\n' >"$WAIT_ONLINE_DROPIN"
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 1
  audit_warnings=()

  printf '[Service]\nExecStart=\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=30\n' >"$WAIT_ONLINE_DROPIN"
  need_reload="yes"
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 1
  need_reload="no"
  audit_warnings=()

  rm -f "$WAIT_ONLINE_DROPIN"
  printf '[Service]\nExecStart=\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=30\n' >"$test_dir/wait-target.conf"
  ln -s "$test_dir/wait-target.conf" "$WAIT_ONLINE_DROPIN"
  verify_managed_units
  assert test "${#audit_warnings[@]}" = 1

  # 8. fn_tuning invokes tune_network_wait_online.
  called_wait_online=0
  step() { :; }
  tune_sysctl() { :; }
  tune_power() { :; }
  tune_cpu_governor() { :; }
  tune_wifi_power() { :; }
  tune_ubuntu_noise() { :; }
  tune_remove_snapd() { :; }
  tune_network_wait_online() { called_wait_online=1; }
  fn_tuning
  assert test "$called_wait_online" = 1
)
echo 'PASS: systemd-networkd-wait-online drop-in resolution, idempotency and verify drift checks'

unset -f have
have() { command -v "$1" >/dev/null 2>&1; }
for file in "$repo/lib/ubuntu-setup.sh" "$repo"/tests/*.sh; do bash -n "$file"; done
assert test "$(tail -n 1 "$repo/lib/ubuntu-setup.sh")" = 'main "$@"'
head -n -2 "$repo/lib/ubuntu-setup.sh" >"$test_dir/truncated.sh"
out="$(bash "$test_dir/truncated.sh" --dry-run 2>&1 || true)"
assert test -z "$out"
echo 'PASS: syntax check and truncated-download safety (main runs only at EOF)'
