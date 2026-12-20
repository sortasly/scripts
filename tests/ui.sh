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
if grep -qE "INTERNAL DETAIL|UNPROVEN INSTALL|"$'\033'"|╭|╰|─" "$test_dir/out.txt"; then exit 1; fi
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

# Interactive UTF-8 TTY layout: framed card with exact column widths, wrapped
# warnings, active options, private-IP hint, and aligned step outcomes.
for width in 76 44; do
  STEP_INDEX=0 STEP_TITLE='' WARNINGS=() AUTO_SKIPPED=()
  STEP_DONE_COUNT=0 STEP_SKIP_COUNT=0 STEP_NOTE_COUNT=0
  TO_RUN=(base swap verify) SKIPPED=(ssh fail2ban) STEP_TOTAL=3
  OPT_DRY_RUN=0 OPT_VERBOSE=0 OPT_SSH_KEY_ONLY=1
  OPT_LOCKDOWN_INTERFACES='eth0' OPT_SSH_ALLOW='198.51.100.10/32'
  TTY=1 USE_UNICODE=1 TERM_COLS="$width"
  PUBLIC_IP='192.168.10.25'
  exec 3>"$test_dir/tty-${width}.txt"
  banner
  ui_section 'Steps' "$C_ACCENT"
  step 'Base packages'
  detail 'VERBOSE DETAIL MUST STAY HIDDEN ON DEFAULT TTY'
  step 'Swap'
  step_skip 'Container: swap is managed by the host'
  step 'Verify'
  warn 'Verify a new SSH session before disconnecting this console.'
  step_finish
  summary
  exec 3>&1
  if grep -q 'VERBOSE DETAIL MUST STAY HIDDEN' "$test_dir/tty-${width}.txt"; then exit 1; fi
  assert grep -q '╭' "$test_dir/tty-${width}.txt"
  assert grep -q '╰' "$test_dir/tty-${width}.txt"
  assert grep -q '✔ DONE' "$test_dir/tty-${width}.txt"
  assert grep -q '– SKIP' "$test_dir/tty-${width}.txt"
  assert grep -q '! NOTE' "$test_dir/tty-${width}.txt"
  assert grep -q 'ssh-key-only' "$test_dir/tty-${width}.txt"
  assert grep -q 'Private address' "$test_dir/tty-${width}.txt"
  assert grep -qF "$LOG_FILE" "$test_dir/tty-${width}.txt"
  # Every box line (top, body rows, bottom) must match TERM_COLS exactly, and
  # wrapped step outcomes must not overflow TERM_COLS.
  box_lines=0
  while IFS= read -r line; do
    visible="${line##*$'\r'}"
    plain="$(strip_ansi "$visible")"
    case "$plain" in
      *'╭'*|*'│'*|*'╰'*)
        assert test "$(dwidth "$plain")" = "$width"
        box_lines=$((box_lines + 1))
        ;;
      *'['[0-9][0-9]'/'[0-9][0-9]']'*|'                     '*)
        assert test "$(dwidth "$plain")" -le "$width"
        ;;
    esac
  done <"$test_dir/tty-${width}.txt"
  assert test "$box_lines" = 4
done
OPT_SSH_KEY_ONLY=0 OPT_LOCKDOWN_INTERFACES='' OPT_SSH_ALLOW='' PUBLIC_IP=''
echo 'PASS: interactive UTF-8 TTY header geometry, aligned outcomes and responsive wrapping'

# Read-only --only=verify renders AUDIT mode badge and non-modifying summary line.
(
  STEP_INDEX=0 STEP_TITLE='' WARNINGS=() AUTO_SKIPPED=()
  STEP_DONE_COUNT=0 STEP_SKIP_COUNT=0 STEP_NOTE_COUNT=0
  TO_RUN=(verify) SKIPPED=(update base ssh firewall fail2ban hardening tuning swap unattended)
  STEP_TOTAL=1 OPT_DRY_RUN=0 OPT_VERBOSE=0 TTY=1 USE_UNICODE=1 TERM_COLS=76
  exec 3>"$test_dir/audit.txt"
  banner
  step 'Verify access'
  step_finish
  summary
  exec 3>&1
  assert grep -q 'AUDIT' "$test_dir/audit.txt"
  assert grep -q 'read-only compliance & drift verification' "$test_dir/audit.txt"
)
echo 'PASS: --only=verify renders AUDIT badge and read-only summary'

# Multi-byte UTF-8 truncation and width calculation remain intact even under LC_ALL=C.
(
  USE_UNICODE=1
  LC_ALL=C
  sample='gw-01 · Debian — ⠋ running'
  assert test "$(dwidth "$sample")" = 26
  trunc="$(truncate_text "$sample" 10)"
  assert test "$(dwidth "$trunc")" = 10
  assert grep -q '·' <<<"$trunc"
)
echo 'PASS: multi-byte UTF-8 width and truncation stay intact under C locale'

# Non-UTF-8 locale disables Unicode even on a TTY; NO_COLOR suppresses escapes.
(
  TTY=1 LC_ALL=C LANG=C LC_CTYPE=''
  if supports_unicode; then exit 1; fi
  TTY=1 LC_ALL=en_US.UTF-8 TERM=xterm-256color
  assert supports_unicode
  TTY=1 TERM=dumb
  if supports_unicode; then exit 1; fi
  NO_COLOR=1 setup_colors
  assert test -z "$C_OK"
  assert test -z "$NC"
)
echo 'PASS: locale Unicode gating and NO_COLOR handling'

# Verbose mode prints nested detail/ok/warn entries under the active step.
STEP_INDEX=0 STEP_TITLE='' WARNINGS=() AUTO_SKIPPED=()
STEP_DONE_COUNT=0 STEP_SKIP_COUNT=0 STEP_NOTE_COUNT=0
STEP_TOTAL=1 OPT_DRY_RUN=0 OPT_VERBOSE=1 TTY=1 USE_UNICODE=1 TERM_COLS=80
exec 3>"$test_dir/verbose.txt"
step 'System update'
detail 'Verbose detail line'
ok 'Verbose ok line'
warn 'Verbose warning line'
step_finish
exec 3>&1
assert grep -q '│  · Verbose detail line' "$test_dir/verbose.txt"
assert grep -q '│  ✔ Verbose ok line' "$test_dir/verbose.txt"
assert grep -q '│  ! Verbose warning line' "$test_dir/verbose.txt"
OPT_VERBOSE=0 TTY=0 USE_UNICODE=0
echo 'PASS: verbose mode nests detail, ok and warning lines under each step'

# Live TTY spinner logs command output, preserves exit codes, and restores cursor.
STEP_INDEX=1 STEP_TOTAL=1 STEP_TITLE='Base packages' STEP_T0=$SECONDS
TTY=1 USE_UNICODE=1 TERM_COLS=72 OPT_VERBOSE=0 OPT_DRY_RUN=0
exec 3>"$test_dir/spin.txt"
assert spin 'Fast passing command' bash -c 'echo spin-stdout-marker'
spin_rc=0
spin 'Failing spinner command' bash -c 'echo spin-fail-marker; exit 17' || spin_rc=$?
clear_progress
exec 3>&1
assert test "$spin_rc" = 17
assert test "$CURSOR_HIDDEN" = 0
assert grep -q 'spin-stdout-marker' "$LOG_FILE"
assert grep -q 'spin-fail-marker' "$LOG_FILE"
assert grep -q 'exited 17' "$LOG_FILE"
STEP_TITLE='' TTY=0 USE_UNICODE=0
echo 'PASS: live spinner preserves exit codes, logs output and restores cursor'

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
assert test "$(awk '/Error log/ {print $NF}' "$test_dir/err.txt")" = "$LOG_FILE"
echo 'PASS: fatal errors record to log file and show full absolute path'
