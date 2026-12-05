#!/usr/bin/env bash
# Deterministic console and file-logging fixtures. No host configuration changes.
set -Eeuo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1090
source <(sed '/^main "\$@"$/d' "$repo/lib/ubuntu-setup.sh")
exec 3>&1 4>/dev/null 5>&2
FDS_READY=1
trap - ERR
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT
LOG_DIR="$test_dir/logs"
assert() { "$@" || { printf 'Assertion failed: %s\n' "$*" >&2; exit 1; }; }
probe=lxc probe_rc=0
systemd-detect-virt() {
  if [ "${1:-}" = --container ]; then
    case "$probe" in lxc|docker|podman|systemd-nspawn|wsl) return 0 ;; *) return 1 ;; esac
  fi
  printf '%s\n' "$probe"
  return "$probe_rc"
}
cat() {
  case "${1:-}" in
    /sys/class/dmi/id/sys_vendor) echo ExampleCloud ;;
    /sys/class/dmi/id/product_name) echo 'Virtual Server' ;;
    *) command cat "$@" ;;
  esac
}
for probe in lxc docker kvm wsl none unknown; do
  case "$probe" in none) probe_rc=1 ;; unknown) probe_rc=2 ;; *) probe_rc=0 ;; esac
  detect_instance
  case "$probe" in
    lxc) assert test "$INSTANCE_TYPE" = 'CT / system container'; assert test "$INSTANCE_PLATFORM" = lxc ;;
    docker) assert test "$INSTANCE_TYPE" = Container ;;
    kvm) assert test "$INSTANCE_TYPE" = 'VM / virtual machine'; assert test "$INSTANCE_PLATFORM" = 'ExampleCloud Virtual Server / kvm' ;;
    wsl) assert test "$INSTANCE_TYPE" = 'WSL / Linux subsystem' ;;
    none) assert test "$INSTANCE_TYPE" = 'Bare metal'; assert test "$INSTANCE_PLATFORM" = 'ExampleCloud Virtual Server' ;;
    unknown) assert test "$INSTANCE_TYPE" = Unknown ;;
  esac
done
echo 'PASS: CT, VM, container, WSL, bare-metal and unknown classification'

hostname() { echo ct-gateway-01; }
uname() { echo 6.8.12-4-pve; }
OS_PRETTY='Debian GNU/Linux 12 (bookworm)' ARCH=amd64
TO_RUN=(base swap verify) SKIPPED=(ssh fail2ban)
STEP_TOTAL=3 OPT_DRY_RUN=1 TTY=0 OPT_VERBOSE=0
probe=lxc probe_rc=0

open_log
assert test -n "$LOG_FILE"
assert test "${LOG_FILE#/}" != "$LOG_FILE"
assert test -f "$LOG_FILE"

STEP_INDEX=0 STEP_TITLE='' WARNINGS=() AUTO_SKIPPED=()
STEP_DONE_COUNT=0 STEP_SKIP_COUNT=0 STEP_NOTE_COUNT=0
exec 3>"$test_dir/out.txt"
banner
ui ""
ui "Steps"
step 'Base packages'
detail 'INTERNAL DETAIL MUST STAY IN LOG FILE'
ok 'UNPROVEN INSTALL SUCCESS MUST STAY IN LOG FILE'
step Swap
step_skip 'Container: swap is managed by the host'
step Verify
warn 'Check provider firewall access before disconnecting.'
step_finish
summary
exec 3>&1

# Non-TTY output stays clean ASCII with no ANSI escapes and no leaked details.
if grep -qE 'INTERNAL DETAIL|UNPROVEN INSTALL|\x1b|╭|╰|─' "$test_dir/out.txt"; then exit 1; fi
assert test "$(grep -c 'disconnecting' "$test_dir/out.txt")" = 1
assert grep -q 'SKIP' "$test_dir/out.txt"
assert grep -q 'PLAN' "$test_dir/out.txt"
assert grep -q 'NOTE' "$test_dir/out.txt"
assert grep -q 'Debian GNU/Linux' "$test_dir/out.txt"
assert grep -qF "$LOG_FILE" "$test_dir/out.txt"
# Detailed lines must be recorded in the log file.
assert grep -q 'INTERNAL DETAIL MUST STAY IN LOG FILE' "$LOG_FILE"
assert grep -q 'UNPROVEN INSTALL SUCCESS MUST STAY IN LOG FILE' "$LOG_FILE"
echo 'PASS: clean ASCII console output, preview labels, single warning summary and file logging'

# Transaction warnings must still be visible when emitted by a subshell.
exec 3>"$test_dir/subshell.txt"
(warn 'Rollback information survives')
exec 3>&1
assert grep -q 'Rollback information survives' "$test_dir/subshell.txt"
echo 'PASS: subshell recovery messages remain visible'

# Fatal error must write to the log file and report its full absolute path on stderr.
if (
  exec 5>"$test_dir/err.txt"
  die 'Simulated catastrophic failure' 42
) >"$test_dir/err-out.txt" 2>&1; then
  echo 'die unexpectedly exited 0' >&2
  exit 1
fi
assert grep -q 'Simulated catastrophic failure' "$test_dir/err.txt"
assert grep -qF "$LOG_FILE" "$test_dir/err.txt"
assert grep -q 'FATAL:.*Simulated catastrophic failure' "$LOG_FILE"
echo 'PASS: fatal errors record to log file and show full absolute path'
