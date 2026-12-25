#!/usr/bin/env bash
# =============================================================================
#  ubuntu-setup.sh - Ubuntu/Debian Server Initialization Suite
#
#  Single self-contained script to bootstrap a Debian or Ubuntu machine
#  (Proxmox VM or CT, KVM guest, VPS, rack server, or laptop): system updates,
#  base utilities, login account and SSH, firewall, fail2ban, kernel/log
#  hardening, performance and power tuning, swap, unattended security updates,
#  and access verification.
#
#    curl -fsSL https://lilsnibbi.dev/scripts/ubuntu-setup.sh | sudo bash
#
#  Designed to run unattended at scale. Every step is idempotent and safe to
#  re-run. Full timestamped output and command logs are written to a log file
#  whose absolute path is always printed on error.
# =============================================================================

set -Eeuo pipefail

# Ensure sbin directories are on PATH across sudo, pct exec, cloud-init, and
# bare root shells.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

SCRIPT_VERSION="4.1.0"
SCRIPT_NAME="Ubuntu Server Setup"

# -----------------------------------------------------------------------------
# Non-interactive environment for unattended apt/dpkg runs.
# -----------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
export DEBIAN_PRIORITY=critical
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1
export UCF_FORCE_CONFOLD=1

# Keep local container workload probes bound to the local Docker socket even if
# the invoking shell exports a remote Docker context.
export DOCKER_HOST=unix:///var/run/docker.sock
unset DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH

APT_OPTS=(
  -y
  -o DPkg::Lock::Timeout=300
  -o Acquire::http::Timeout=30
  -o Acquire::https::Timeout=30
  -o Dpkg::Options::=--force-confdef
  -o Dpkg::Options::=--force-confold
)

# -----------------------------------------------------------------------------
# Options (defaults)
# -----------------------------------------------------------------------------
OPT_USERNAME="root"
OPT_SSH_PORT="22"
OPT_SSH_PORT_SET=0
SSH_LISTEN_PORTS=""
OPT_PUBKEY=""
OPT_SSH_KEY_ONLY=0
OPT_HOSTNAME=""
OPT_TIMEZONE="UTC"
OPT_TIMEZONE_SET=0
OPT_LOCAL=0
OPT_LOCKDOWN_INTERFACES=""
OPT_SSH_ALLOW=""
SSH_GUARD_PORTS=""
FIREWALL_APPLIED=0
FAIL2BAN_CONFIGURED=0
LOCAL_ACCESS_ENABLED=0
OPT_AUTO_REBOOT=""
OPT_EXCLUDE=""
OPT_ONLY=""
OPT_EXCLUDE_CLEAN=""
OPT_ONLY_CLEAN=""
ONLY_HAD_REMOVED=0
OPT_RESET_FIREWALL=0
OPT_REMOVE_SNAPD=0
OPT_DRY_RUN=0
OPT_VERBOSE=0
OPT_NO_COLOR=0

# -----------------------------------------------------------------------------
# Components, in execution order ("name:description"). Each defines fn_<name>.
# -----------------------------------------------------------------------------
COMPONENTS=(
  "update:Refresh apt indexes and upgrade without removing packages"
  "base:Install base utilities (curl, git, jq, iproute2, ...)"
  "ssh:Create the login account and set the SSH port"
  "firewall:Configure the UFW firewall"
  "fail2ban:Install and pre-configure fail2ban for SSH"
  "hardening:Kernel network hardening and journald limits"
  "tuning:Performance and power tuning: sysctl, sleep/lid, CPU governor, Wi-Fi"
  "swap:Create a swapfile when RAM is small and no swap exists"
  "unattended:Enable automatic security updates"
  "verify:Check sshd, the firewall and the login account"
)

# Software-installation components removed in v4.0.0. Accepted with a warning
# in --skip/--exclude/--only so existing unattended workflows keep passing.
REMOVED_COMPONENTS=(docker dokploy cloudflared bun)

# Private RFC1918 ranges for --local LAN SSH password login on physical
# desktops/laptops. CGNAT (100.64.0.0/10) is deliberately excluded.
LOCAL_SSH_CIDRS="10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"

# -----------------------------------------------------------------------------
# Runtime state
# -----------------------------------------------------------------------------
LOG_DIR="${SETUP_LOG_DIR:-/var/log/server-init}"
LOG_PREFIX="ubuntu-setup"
LOG_FILE=""
LOG_HINT=""
LOG_READY=0
LOG_MAX_KEEP=20
APT_UPDATED=0
CURRENT_STEP="startup"
LAST_FAILED_CMD=""
STEP_INDEX=0
STEP_TOTAL=0
TTY=0
USE_UNICODE=0
TERM_COLS=80
LABEL_W=10
CURSOR_HIDDEN=0
SPIN_CHILD_PID=""
START_TIME=$SECONDS
RAW_ARGS=""

RUN_STATE_DIR=""
FATAL_REPORTED_FILE=""
SWAPFILE_STAGING=""
WRITE_STAGING_FILE=""
SWAP_CREATED=0
SSH_BACKUP_TRACK=0
declare -a SSH_ROLLBACK_BACKUPS=()
declare -a TO_RUN=()
declare -a SKIPPED=()
declare -a DEPRECATION_WARNINGS=()

SSH_USER_HOME=""
SSH_KEY_SOURCE="none"
PUBKEY_MODE=""
PUBKEY_TARGET=""
declare -a RESOLVED_PUBKEYS=()

declare -a WARNINGS=()
declare -a AUTO_SKIPPED=()
STEP_TITLE=""
STEP_T0=0
STEP_WARNINGS=0
STEP_SKIPPED=0
STEP_SKIP_REASON=""
STEP_LIVE=0
STEP_DONE_COUNT=0
STEP_SKIP_COUNT=0
STEP_NOTE_COUNT=0

OS_ID=""
OS_BASE_ID=""
OS_CODENAME=""
OS_VERSION_ID=""
OS_PRETTY=""
ARCH=""
PUBLIC_IP=""
INSTANCE_TYPE="Unknown"
INSTANCE_PLATFORM="Unknown"

# -----------------------------------------------------------------------------
# File descriptors, terminal geometry, and adaptive ANSI styling.
#
# fd 3: normal console output (stdout)
# fd 4: log file (opened by open_log)
# fd 5: error output (stderr)
#
# Interactive UTF-8 TTYs get a framed dashboard, adaptive colors (24-bit ->
# 256-color -> 16-color), aligned status badges, and a live non-wrapping
# spinner. Non-TTY streams (pipes, CI, redirected logs) and non-UTF-8 locales
# stay clean plain ASCII with zero ANSI escapes (when non-TTY or NO_COLOR).
# -----------------------------------------------------------------------------
FDS_READY=0
init_fds() {
  [ "$FDS_READY" -eq 1 ] && return 0
  exec 3>&1 5>&2
  FDS_READY=1
}

NC='' BOLD='' DIM=''
C_TITLE='' C_ACCENT='' C_OK='' C_WARN='' C_ERR='' C_INFO='' C_MUTED='' C_RULE=''
C_BADGE_OK='' C_BADGE_INFO='' C_BADGE_WARN='' C_BADGE_ERR=''

color_depth() {
  case "${TERM:-}" in
    dumb) printf '0'; return 0 ;;
  esac
  case "${COLORTERM:-}" in
    truecolor|24bit) printf '3'; return 0 ;;
  esac
  local n=""
  if command -v tput >/dev/null 2>&1; then
    n="$(tput colors 2>/dev/null || true)"
  fi
  [[ "$n" =~ ^[0-9]+$ ]] || n=8
  if [ "$n" -ge 256 ]; then
    printf '2'
  elif [ "$n" -ge 8 ]; then
    printf '1'
  else
    printf '0'
  fi
}

supports_unicode() {
  [ "$TTY" -eq 1 ] || return 1
  case "${TERM:-}" in ''|dumb) return 1 ;; esac
  local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
  if [ -z "$loc" ] && command -v locale >/dev/null 2>&1; then
    loc="$(locale charmap 2>/dev/null || true)"
  fi
  case "$loc" in
    *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) return 0 ;;
  esac
  return 1
}

detect_width() {
  local cols=""
  if [ "$TTY" -eq 1 ]; then
    if command -v tput >/dev/null 2>&1; then
      cols="$(tput cols 2>/dev/null || true)"
    fi
    if ! [[ "$cols" =~ ^[0-9]+$ ]]; then
      cols="$(stty size </dev/tty 2>/dev/null | awk '{print $2}' || true)"
    fi
  fi
  [[ "$cols" =~ ^[0-9]+$ ]] || cols="${COLUMNS:-80}"
  [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
  [ "$cols" -ge 40 ] || cols=40
  [ "$cols" -le 96 ] || cols=96
  TERM_COLS="$cols"
}

setup_colors() {
  TTY=0
  USE_UNICODE=0
  NC='' BOLD='' DIM=''
  C_TITLE='' C_ACCENT='' C_OK='' C_WARN='' C_ERR='' C_INFO='' C_MUTED='' C_RULE=''
  C_BADGE_OK='' C_BADGE_INFO='' C_BADGE_WARN='' C_BADGE_ERR=''

  [ -t 1 ] && TTY=1
  detect_width
  if supports_unicode; then
    USE_UNICODE=1
  fi
  if [ "${NO_COLOR+x}" = x ] || [ "$OPT_NO_COLOR" -eq 1 ] || [ "$TTY" -eq 0 ]; then
    return 0
  fi

  local depth
  depth="$(color_depth)"
  [ "$depth" = "0" ] && return 0

  NC=$'\033[0m'
  BOLD=$'\033[1m'
  DIM=$'\033[2m'
  C_TITLE="$BOLD"

  case "$depth" in
    3)
      C_ACCENT=$'\033[38;2;6;182;212m'
      C_INFO=$'\033[38;2;14;165;233m'
      C_OK=$'\033[38;2;34;197;94m'
      C_WARN=$'\033[38;2;245;158;11m'
      C_ERR=$'\033[38;2;239;68;68m'
      C_MUTED=$'\033[38;2;120;134;154m'
      C_RULE=$'\033[38;2;100;116;139m'
      C_BADGE_OK=$'\033[48;2;22;163;74;38;2;255;255;255;1m'
      C_BADGE_INFO=$'\033[48;2;2;132;199;38;2;255;255;255;1m'
      C_BADGE_WARN=$'\033[48;2;217;119;6;38;2;255;255;255;1m'
      C_BADGE_ERR=$'\033[48;2;220;38;38;38;2;255;255;255;1m'
      ;;
    2)
      C_ACCENT=$'\033[38;5;38m'
      C_INFO=$'\033[38;5;39m'
      C_OK=$'\033[38;5;41m'
      C_WARN=$'\033[38;5;214m'
      C_ERR=$'\033[38;5;203m'
      C_MUTED=$'\033[38;5;245m'
      C_RULE=$'\033[38;5;240m'
      C_BADGE_OK=$'\033[48;5;35;38;5;231;1m'
      C_BADGE_INFO=$'\033[48;5;32;38;5;231;1m'
      C_BADGE_WARN=$'\033[48;5;172;38;5;231;1m'
      C_BADGE_ERR=$'\033[48;5;160;38;5;231;1m'
      ;;
    *)
      C_ACCENT=$'\033[36m'
      C_INFO=$'\033[36m'
      C_OK=$'\033[32m'
      C_WARN=$'\033[33m'
      C_ERR=$'\033[31m'
      C_MUTED=$'\033[2m'
      C_RULE=$'\033[2m'
      C_BADGE_OK=$'\033[42;30;1m'
      C_BADGE_INFO=$'\033[46;30;1m'
      C_BADGE_WARN=$'\033[43;30;1m'
      C_BADGE_ERR=$'\033[41;37;1m'
      ;;
  esac
}

# -----------------------------------------------------------------------------
# File logging
# -----------------------------------------------------------------------------
strip_ansi() { printf '%s' "$1" | sed -e $'s/\033\\[[0-9;]*[A-Za-z]//g'; }

abs_file_path() {
  local p="$1" dir base
  dir="$(cd "$(dirname "$p")" 2>/dev/null && pwd -P || true)"
  base="$(basename "$p")"
  if [ -n "$dir" ]; then
    printf '%s/%s' "${dir%/}" "$base"
  else
    printf '%s' "$p"
  fi
}

prune_old_logs() {
  local dir="$1" prefix="$2" keep="$3"
  local -a files=()
  local f total remove_count i
  for f in "${dir}/${prefix}-"*.log; do
    [ -f "$f" ] || continue
    files+=("$f")
  done
  total=${#files[@]}
  if [ "$total" -le "$keep" ]; then
    return 0
  fi
  remove_count=$((total - keep))
  for ((i = 0; i < remove_count; i++)); do
    rm -f -- "${files[$i]}" 2>/dev/null || true
  done
}

open_log() {
  [ "$LOG_READY" -eq 1 ] && return 0
  local ts candidate="" tmp_base
  ts="$(date -u '+%Y%m%d-%H%M%S')"

  if [ -n "$LOG_DIR" ] && [ ! -L "$LOG_DIR" ]; then
    if mkdir -p "$LOG_DIR" 2>/dev/null; then
      if [ "$(id -u)" -eq 0 ]; then
        chmod 0750 "$LOG_DIR" 2>/dev/null || true
      fi
    fi
    if [ -d "$LOG_DIR" ] && [ ! -L "$LOG_DIR" ] && [ -w "$LOG_DIR" ]; then
      candidate="${LOG_DIR%/}/${LOG_PREFIX}-${ts}-$$.log"
      if ! (umask 077; set -o noclobber; : >"$candidate") 2>/dev/null; then
        candidate="$(mktemp "${LOG_DIR%/}/${LOG_PREFIX}-${ts}-XXXXXX.log" 2>/dev/null || true)"
      fi
      if [ -n "$candidate" ]; then
        prune_old_logs "$LOG_DIR" "$LOG_PREFIX" "$LOG_MAX_KEEP"
      fi
    fi
  fi

  if [ -z "$candidate" ]; then
    tmp_base="${TMPDIR:-/tmp}"
    candidate="$(mktemp "${tmp_base%/}/server-init-${LOG_PREFIX}-${ts}-XXXXXX.log" 2>/dev/null || true)"
  fi

  if [ -n "$candidate" ] && [ -f "$candidate" ] && [ ! -L "$candidate" ]; then
    LOG_FILE="$(abs_file_path "$candidate")"
    LOG_HINT="$LOG_FILE"
    exec 4>>"$LOG_FILE"
    LOG_READY=1
  else
    LOG_FILE=""
    LOG_HINT="stderr (could not create log file)"
    exec 4>&2
    LOG_READY=0
  fi
}

ensure_log() {
  [ "$LOG_READY" -eq 1 ] && return 0
  open_log
}

log() {
  [ "$LOG_READY" -eq 1 ] || return 0
  printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&4 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# Console output helpers, layout geometry, and live progress
# -----------------------------------------------------------------------------
ui() { printf '%s\n' "$*" >&3; }

err_ui() {
  if [ "$FDS_READY" -eq 1 ]; then
    printf '%s\n' "$*" >&5
  else
    printf '%s\n' "$*" >&2
  fi
}

# Count visible screen columns for plain text (no ANSI escapes). Works under
# both C and UTF-8 locales by folding multi-byte UI glyphs to single bytes.
dwidth() {
  local s="$1"
  s="${s//·/.}"
  s="${s//—/-}"
  s="${s//–/-}"
  s="${s//…/.}"
  s="${s//✔/+}"
  s="${s//✖/x}"
  s="${s//○/o}"
  s="${s//▸/>}"
  s="${s//─/-}"
  s="${s//━/=}"
  s="${s//│/|}"
  s="${s//╭/+}"
  s="${s//╮/+}"
  s="${s//╰/+}"
  s="${s//╯/+}"
  s="${s//⠋/*}"
  s="${s//⠙/*}"
  s="${s//⠹/*}"
  s="${s//⠸/*}"
  s="${s//⠼/*}"
  s="${s//⠴/*}"
  s="${s//⠦/*}"
  s="${s//⠧/*}"
  s="${s//⠇/*}"
  s="${s//⠏/*}"
  printf '%s' "${#s}"
}

# Remove one trailing Unicode character without splitting multi-byte UTF-8
# sequences even when LC_CTYPE is C/POSIX. Writes result to REPLY.
pop_last_glyph() {
  local s="$1" probe="─" last ord=0
  if [ -z "$s" ]; then
    REPLY=""
    return 0
  fi
  if [ "${#probe}" -eq 1 ]; then
    REPLY="${s%?}"
    return 0
  fi
  while [ -n "$s" ]; do
    last="${s: -1}"
    s="${s%?}"
    LC_ALL=C printf -v ord '%d' "'$last" 2>/dev/null || ord=0
    if [ "$ord" -lt 128 ] || [ "$ord" -gt 191 ]; then
      break
    fi
  done
  REPLY="$s"
}

# Slice leading prefix of $1 fitting within $2 display columns without splitting
# multi-byte UTF-8 characters. Writes prefix to REPLY.
slice_cols() {
  local s="$1" max="$2" probe="─" ord=0
  if [ "$max" -le 0 ] || [ -z "$s" ]; then
    REPLY=""
    return 0
  fi
  if [ "$(dwidth "$s")" -le "$max" ]; then
    REPLY="$s"
    return 0
  fi
  if [ "${#probe}" -eq 1 ]; then
    local out="${s:0:$max}"
    while [ "$(dwidth "$out")" -gt "$max" ] && [ -n "$out" ]; do
      out="${out%?}"
    done
    REPLY="$out"
    return 0
  fi
  # Under byte-oriented locales, cap at max*4 bytes, clean any trailing partial
  # UTF-8 lead/continuation sequence, then trim whole glyphs to column budget.
  local byte_cap=$((max * 4))
  local out="$s"
  if [ "${#s}" -gt "$byte_cap" ]; then
    out="${s:0:$byte_cap}"
    local next_byte="${s:$byte_cap:1}"
    LC_ALL=C printf -v ord '%d' "'$next_byte" 2>/dev/null || ord=0
    if [ "$ord" -ge 128 ] && [ "$ord" -le 191 ]; then
      pop_last_glyph "$out"
      out="$REPLY"
    fi
  fi
  while [ "$(dwidth "$out")" -gt "$max" ] && [ -n "$out" ]; do
    pop_last_glyph "$out"
    out="$REPLY"
  done
  REPLY="$out"
}

repeat_str() {
  local ch="$1" n="$2" i out=""
  for ((i = 0; i < n; i++)); do
    out+="$ch"
  done
  printf '%s' "$out"
}

truncate_text() {
  local text="$1" max="$2" ell="..." ell_w=3 REPLY=""
  if [ "$USE_UNICODE" -eq 1 ]; then
    ell="…"
    ell_w=1
  fi
  if [ "$(dwidth "$text")" -le "$max" ]; then
    printf '%s' "$text"
    return 0
  fi
  if [ "$max" -le "$ell_w" ]; then
    slice_cols "$text" "$max"
    printf '%s' "$REPLY"
    return 0
  fi
  local limit=$((max - ell_w))
  slice_cols "$text" "$limit"
  printf '%s%s' "$REPLY" "$ell"
}

pluralize() {
  local n="$1" singular="$2" plural="${3:-${2}s}"
  if [ "$n" -eq 1 ]; then
    printf '%s %s' "$n" "$singular"
  else
    printf '%s %s' "$n" "$plural"
  fi
}

# Greedy word wrap to a column budget (one output line per wrapped line).
# Always run inside a process substitution so set -f never leaks to the caller.
wrap_text() {
  set -f
  local width="$1"; shift
  [ "$width" -ge 12 ] || width=12
  local line="" word chunk REPLY=""
  # shellcheck disable=SC2048,SC2086
  for word in $*; do
    if [ "$(dwidth "$word")" -gt "$width" ]; then
      [ -z "$line" ] || { printf '%s\n' "$line"; line=""; }
      while [ "$(dwidth "$word")" -gt "$width" ]; do
        slice_cols "$word" "$width"
        chunk="$REPLY"
        [ -n "$chunk" ] || chunk="${word:0:1}"
        printf '%s\n' "$chunk"
        word="${word#"$chunk"}"
      done
    fi
    if [ -z "$line" ]; then
      line="$word"
    elif [ $(( $(dwidth "$line") + 1 + $(dwidth "$word") )) -le "$width" ]; then
      line="$line $word"
    else
      printf '%s\n' "$line"
      line="$word"
    fi
  done
  [ -n "$line" ] && printf '%s\n' "$line"
  return 0
}

hide_cursor() {
  if [ "$TTY" -eq 1 ] && [ "$CURSOR_HIDDEN" -eq 0 ] && [ "$FDS_READY" -eq 1 ]; then
    printf '\033[?25l' >&3 2>/dev/null || true
    CURSOR_HIDDEN=1
  fi
  return 0
}

show_cursor() {
  if [ "$CURSOR_HIDDEN" -eq 1 ]; then
    if [ "$FDS_READY" -eq 1 ]; then
      printf '\033[?25h' >&3 2>/dev/null || true
    else
      printf '\033[?25h' 2>/dev/null || true
    fi
    CURSOR_HIDDEN=0
  fi
  return 0
}

clear_progress() {
  if [ "$STEP_LIVE" -eq 1 ]; then
    if [ "$TTY" -eq 1 ]; then
      printf '\r\033[2K' >&3
    fi
    STEP_LIVE=0
  fi
  return 0
}

ui_section() {
  local title="$1" col="${2:-$C_ACCENT}"
  ui ""
  if [ "$USE_UNICODE" -eq 1 ]; then
    local title_w used fill
    title_w="$(dwidth "$title")"
    used=$(( 2 + title_w + 1 ))
    fill=$(( TERM_COLS - used ))
    [ "$fill" -ge 3 ] || fill=3
    printf '  %b%s%b %b%s%b\n' \
      "${col}${BOLD}" "$title" "$NC" \
      "$C_RULE" "$(repeat_str "─" "$fill")" "$NC" >&3
  else
    ui "${col}${BOLD}${title}${NC}"
  fi
}

err_section() {
  local title="$1" col="${2:-$C_ERR}"
  err_ui ""
  if [ "$USE_UNICODE" -eq 1 ]; then
    local prefix="✖ ${title}" prefix_w used fill
    prefix_w="$(dwidth "$prefix")"
    used=$(( 2 + prefix_w + 1 ))
    fill=$(( TERM_COLS - used ))
    [ "$fill" -ge 3 ] || fill=3
    err_ui "$(printf '  %b%s%b %b%s%b' \
      "${col}${BOLD}" "$prefix" "$NC" \
      "$C_RULE" "$(repeat_str "─" "$fill")" "$NC")"
  else
    err_ui "${col}${BOLD}${title}${NC}"
  fi
}

kv() {
  local label="$1" value="$2" col="${3:-}"
  local indent="  "
  [ "$USE_UNICODE" -eq 1 ] && indent="    "
  local avail=$(( TERM_COLS - ${#indent} - LABEL_W - 2 ))
  [ "$avail" -ge 20 ] || avail=20
  local first=1 out
  if [ "$TTY" -eq 1 ] && [ "$(dwidth "$value")" -gt "$avail" ]; then
    while IFS= read -r out; do
      if [ "$first" -eq 1 ]; then
        printf '%s%b%-*s%b  %b%s%b\n' "$indent" "$C_MUTED" "$LABEL_W" "$label" "$NC" "$col" "$out" "$NC" >&3
        first=0
      else
        printf '%s%*s  %b%s%b\n' "$indent" "$LABEL_W" "" "$col" "$out" "$NC" >&3
      fi
    done < <(wrap_text "$avail" "$value")
  else
    printf '%s%b%-*s%b  %b%s%b\n' "$indent" "$C_MUTED" "$LABEL_W" "$label" "$NC" "$col" "$value" "$NC" >&3
  fi
  log "[info] ${label}: $(strip_ansi "$value")"
}

# Print a key-value row without wrapping (for file paths and copyable commands).
kv_raw() {
  local label="$1" value="$2" col="${3:-}"
  local indent="  "
  [ "$USE_UNICODE" -eq 1 ] && indent="    "
  printf '%s%b%-*s%b  %b%s%b\n' "$indent" "$C_MUTED" "$LABEL_W" "$label" "$NC" "$col" "$value" "$NC" >&3
  log "[info] ${label}: $(strip_ansi "$value")"
}

kv_note() {
  local value="$1" col="${2:-$C_MUTED}"
  local indent="  "
  [ "$USE_UNICODE" -eq 1 ] && indent="    "
  local avail=$(( TERM_COLS - ${#indent} - LABEL_W - 2 ))
  [ "$avail" -ge 20 ] || avail=20
  local out
  if [ "$TTY" -eq 1 ] && [ "$(dwidth "$value")" -gt "$avail" ]; then
    while IFS= read -r out; do
      printf '%s%*s  %b%s%b\n' "$indent" "$LABEL_W" "" "$col" "$out" "$NC" >&3
    done < <(wrap_text "$avail" "$value")
  else
    printf '%s%*s  %b%s%b\n' "$indent" "$LABEL_W" "" "$col" "$value" "$NC" >&3
  fi
  log "[info]   $(strip_ansi "$value")"
}

err_kv() {
  local label="$1" value="$2" col="${3:-}"
  local indent="  "
  [ "$USE_UNICODE" -eq 1 ] && indent="    "
  local avail=$(( TERM_COLS - ${#indent} - LABEL_W - 2 ))
  [ "$avail" -ge 20 ] || avail=20
  local first=1 out
  if [ "$TTY" -eq 1 ] && [ "$(dwidth "$value")" -gt "$avail" ]; then
    while IFS= read -r out; do
      if [ "$first" -eq 1 ]; then
        err_ui "$(printf '%s%b%-*s%b  %b%s%b' "$indent" "$C_MUTED" "$LABEL_W" "$label" "$NC" "$col" "$out" "$NC")"
        first=0
      else
        err_ui "$(printf '%s%*s  %b%s%b' "$indent" "$LABEL_W" "" "$col" "$out" "$NC")"
      fi
    done < <(wrap_text "$avail" "$value")
  else
    err_ui "$(printf '%s%b%-*s%b  %b%s%b' "$indent" "$C_MUTED" "$LABEL_W" "$label" "$NC" "$col" "$value" "$NC")"
  fi
}

err_kv_raw() {
  local label="$1" value="$2" col="${3:-}"
  local indent="  "
  [ "$USE_UNICODE" -eq 1 ] && indent="    "
  err_ui "$(printf '%s%b%-*s%b  %b%s%b' "$indent" "$C_MUTED" "$LABEL_W" "$label" "$NC" "$col" "$value" "$NC")"
}

info() { detail "$@"; }

verbose_line() {
  local tag="$1" glyph="$2" col="$3" msg="$4"
  clear_progress
  if [ "$USE_UNICODE" -eq 1 ]; then
    local avail=$(( TERM_COLS - 18 ))
    [ "$avail" -ge 20 ] || avail=20
    local first=1 out
    while IFS= read -r out; do
      if [ "$first" -eq 1 ]; then
        printf '             %b│%b  %b%s%b %s\n' "$C_RULE" "$NC" "$col" "$glyph" "$NC" "$out" >&3
        first=0
      else
        printf '             %b│%b    %s\n' "$C_RULE" "$NC" "$out" >&3
      fi
    done < <(wrap_text "$avail" "$msg")
  else
    printf '          %b%-4s%b  %s\n' "$col" "$tag" "$NC" "$msg" >&3
  fi
}

detail() {
  log "[detail] $*"
  if [ "$OPT_VERBOSE" -eq 1 ]; then
    verbose_line "info" "·" "$C_MUTED" "$*"
  fi
  return 0
}

ok() {
  log "[ok] $*"
  if [ "$OPT_VERBOSE" -eq 1 ]; then
    verbose_line "ok" "✔" "$C_OK" "$*"
  fi
  return 0
}

step_skip() {
  STEP_SKIPPED=1
  STEP_SKIP_REASON="$*"
  AUTO_SKIPPED+=("${STEP_TITLE:-$CURRENT_STEP}: $*")
  log "[skip] ${STEP_TITLE:-$CURRENT_STEP}: $*"
  return 0
}

warn() {
  log "[warn] $*"
  # Subshell transactions (such as SSH rollback) cannot update parent arrays,
  # so print their warnings immediately.
  if [ "${BASHPID:-$$}" != "$$" ]; then
    clear_progress
    if [ "$TTY" -eq 1 ]; then
      local indent="  " lead="WARN  " lead_w=6
      if [ "$USE_UNICODE" -eq 1 ]; then
        indent="    "
        lead="! WARN  "
        lead_w=8
      fi
      local avail=$(( TERM_COLS - ${#indent} - lead_w ))
      [ "$avail" -ge 20 ] || avail=20
      local first=1 out
      while IFS= read -r out; do
        if [ "$first" -eq 1 ]; then
          printf '%s%b%s%b%s\n' "$indent" "${C_WARN}${BOLD}" "$lead" "$NC" "$out" >&3
          first=0
        else
          printf '%s%*s%s\n' "$indent" "$lead_w" "" "$out" >&3
        fi
      done < <(wrap_text "$avail" "$*")
    else
      printf '  %bWARN%b  %s\n' "$C_WARN" "$NC" "$*" >&3
    fi
  else
    WARNINGS+=("${STEP_TITLE:-Preflight}: $(strip_ansi "$*")")
    if [ "$OPT_VERBOSE" -eq 1 ]; then
      verbose_line "warn" "!" "$C_WARN" "$*"
    fi
  fi
  return 0
}

add_deprecation_warning() {
  local msg="$1" existing
  for existing in ${DEPRECATION_WARNINGS[@]+"${DEPRECATION_WARNINGS[@]}"}; do
    [ "$existing" = "$msg" ] && return 0
  done
  DEPRECATION_WARNINGS+=("$msg")
}

flush_deprecation_warnings() {
  local msg
  for msg in ${DEPRECATION_WARNINGS[@]+"${DEPRECATION_WARNINGS[@]}"}; do
    warn "$msg"
  done
  DEPRECATION_WARNINGS=()
}

render_warnings() {
  [ "${#WARNINGS[@]}" -gt 0 ] || return 0
  ui_section "Warnings (${#WARNINGS[@]})" "$C_WARN"
  local indent="  "
  [ "$USE_UNICODE" -eq 1 ] && indent="    "
  local avail=$(( TERM_COLS - ${#indent} - 3 ))
  [ "$avail" -ge 20 ] || avail=20
  local item first out src rest
  for item in "${WARNINGS[@]}"; do
    if [ "$TTY" -eq 1 ]; then
      first=1
      while IFS= read -r out; do
        if [ "$first" -eq 1 ]; then
          if [[ "$out" == *": "* ]]; then
            src="${out%%: *}"
            rest="${out#*: }"
            printf '%s%b!%b  %b%s:%b %s\n' \
              "$indent" "${C_WARN}${BOLD}" "$NC" \
              "$C_WARN" "$src" "$NC" "$rest" >&3
          else
            printf '%s%b!%b  %s\n' "$indent" "${C_WARN}${BOLD}" "$NC" "$out" >&3
          fi
          first=0
        else
          printf '%s   %s\n' "$indent" "$out" >&3
        fi
      done < <(wrap_text "$avail" "$item")
    else
      printf '  %b!%b %s\n' "$C_WARN" "$NC" "$item" >&3
    fi
  done
}

render_log_tail() {
  [ -n "$LOG_FILE" ] && [ -r "$LOG_FILE" ] && [ -s "$LOG_FILE" ] || return 0
  local lines shown line
  lines="$(wc -l <"$LOG_FILE" 2>/dev/null | tr -d '[:space:]' || echo 0)"
  [[ "$lines" =~ ^[0-9]+$ ]] || lines=0
  [ "$lines" -gt 1 ] || return 0
  shown="$lines"
  [ "$shown" -le 20 ] || shown=20
  err_ui ""
  if [ "$USE_UNICODE" -eq 1 ]; then
    err_ui "    ${C_MUTED}Last $(pluralize "$shown" "log line"):${NC}"
    while IFS= read -r line || [ -n "$line" ]; do
      err_ui "    ${C_RULE}│${NC} ${C_MUTED}${line}${NC}"
    done < <(tail -n "$shown" "$LOG_FILE" 2>/dev/null || true)
  else
    err_ui "${C_MUTED}Last $(pluralize "$shown" "log line"):${NC}"
    tail -n "$shown" "$LOG_FILE" 2>/dev/null | sed 's/^/  /' >&5 || true
  fi
  err_ui ""
}

SPIN_FRAMES_UNICODE=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
SPIN_FRAMES_ASCII=('|' '/' '-' '\')

spin_draw() {
  local frame="$1" prefix="$2" title="$3" submsg="$4" elapsed="$5"
  local status_txt="RUN " time_txt=""
  [ -n "$elapsed" ] && [ "$elapsed" -ge 2 ] && time_txt="$(fmt_secs "$elapsed")"

  local indent="  " glyph_gap="" sep=" - "
  if [ "$USE_UNICODE" -eq 1 ]; then
    indent="    "
    glyph_gap=" "
    sep=" · "
  fi

  local msg="$title"
  if [ -n "$submsg" ]; then
    if [ -n "$msg" ]; then
      msg="${msg}${sep}${submsg}"
    else
      msg="$submsg"
    fi
  fi

  local fixed_w=$(( ${#indent} + ${#prefix} + 2 + 1 + ${#glyph_gap} + 4 + 2 ))
  local time_w=0
  [ -n "$time_txt" ] && time_w=$(( ${#time_txt} + 2 ))
  local budget=$(( TERM_COLS - fixed_w - time_w ))
  [ "$budget" -ge 12 ] || budget=12

  local shown_msg shown_w pad
  shown_msg="$(truncate_text "$msg" "$budget")"
  if [ -n "$time_txt" ]; then
    shown_w="$(dwidth "$shown_msg")"
    pad=$(( TERM_COLS - fixed_w - shown_w - ${#time_txt} ))
    [ "$pad" -ge 2 ] || pad=2
    printf '\r\033[2K%s%b%s%b  %b%s%s%s%b  %s%*s%b%s%b' \
      "$indent" "$C_MUTED" "$prefix" "$NC" \
      "$C_INFO" "$frame" "$glyph_gap" "$status_txt" "$NC" \
      "$shown_msg" "$pad" "" "$C_MUTED" "$time_txt" "$NC" >&3
  else
    printf '\r\033[2K%s%b%s%b  %b%s%s%s%b  %s' \
      "$indent" "$C_MUTED" "$prefix" "$NC" \
      "$C_INFO" "$frame" "$glyph_gap" "$status_txt" "$NC" \
      "$shown_msg" >&3
  fi
  STEP_LIVE=1
}

preflight_status() {
  [ "$TTY" -eq 1 ] && [ "$OPT_VERBOSE" -eq 0 ] && [ "$OPT_DRY_RUN" -eq 0 ] || return 0
  local frame="·"
  [ "$USE_UNICODE" -eq 1 ] || frame="*"
  spin_draw "$frame" "[pre]  " "Preflight" "$1" ""
}

render_step_outcome() {
  local idx="$1" total="$2" status="$3" glyph="$4" col="$5" title="$6" extra_plain="$7" extra_col="$8" timing_str="$9"
  local prefix
  prefix="$(printf '[%02d/%02d]' "$idx" "$total")"

  if [ "$USE_UNICODE" -eq 1 ]; then
    local base_w=$(( 4 + ${#prefix} + 2 + 1 + 1 + 4 + 2 ))
    local title_w extra_w left_w timing_w=0 pad
    title_w="$(dwidth "$title")"
    extra_w="$(dwidth "$extra_plain")"
    left_w=$(( base_w + title_w + extra_w ))
    [ -n "$timing_str" ] && timing_w="$(dwidth "$timing_str")"

    if [ "$TTY" -eq 1 ] && [ -n "$extra_plain" ] \
        && [ $(( left_w + (timing_w > 0 ? timing_w + 2 : 0) )) -gt "$TERM_COLS" ]; then
      local title_left=$(( base_w + title_w ))
      if [ -n "$timing_str" ]; then
        pad=$(( TERM_COLS - title_left - timing_w ))
        if [ "$pad" -ge 2 ]; then
          printf '    %b%s%b  %b%s %-4s%b  %s%*s%b%s%b\n' \
            "$C_MUTED" "$prefix" "$NC" \
            "$col" "$glyph" "$status" "$NC" \
            "$title" "$pad" "" "$C_MUTED" "$timing_str" "$NC" >&3
        else
          printf '    %b%s%b  %b%s %-4s%b  %s  %b(%s)%b\n' \
            "$C_MUTED" "$prefix" "$NC" \
            "$col" "$glyph" "$status" "$NC" \
            "$title" "$C_MUTED" "$timing_str" "$NC" >&3
        fi
      else
        printf '    %b%s%b  %b%s %-4s%b  %s\n' \
          "$C_MUTED" "$prefix" "$NC" \
          "$col" "$glyph" "$status" "$NC" \
          "$title" >&3
      fi
      local note_text="$extra_plain" note_avail=$(( TERM_COLS - base_w )) note_line
      note_text="${note_text# — }"
      note_text="${note_text# - }"
      note_text="${note_text# }"
      [ "$note_avail" -ge 16 ] || note_avail=16
      while IFS= read -r note_line; do
        printf '%*s%b%s%b\n' "$base_w" "" "$extra_col" "$note_line" "$NC" >&3
      done < <(wrap_text "$note_avail" "$note_text")
      return 0
    fi

    if [ -n "$timing_str" ]; then
      pad=$(( TERM_COLS - left_w - timing_w ))
      if [ "$pad" -ge 2 ]; then
        printf '    %b%s%b  %b%s %-4s%b  %s%b%s%b%*s%b%s%b\n' \
          "$C_MUTED" "$prefix" "$NC" \
          "$col" "$glyph" "$status" "$NC" \
          "$title" "$extra_col" "$extra_plain" "$NC" \
          "$pad" "" "$C_MUTED" "$timing_str" "$NC" >&3
      else
        printf '    %b%s%b  %b%s %-4s%b  %s%b%s%b  %b(%s)%b\n' \
          "$C_MUTED" "$prefix" "$NC" \
          "$col" "$glyph" "$status" "$NC" \
          "$title" "$extra_col" "$extra_plain" "$NC" \
          "$C_MUTED" "$timing_str" "$NC" >&3
      fi
    else
      printf '    %b%s%b  %b%s %-4s%b  %s%b%s%b\n' \
        "$C_MUTED" "$prefix" "$NC" \
        "$col" "$glyph" "$status" "$NC" \
        "$title" "$extra_col" "$extra_plain" "$NC" >&3
    fi
  else
    local timing_suffix=""
    [ -n "$timing_str" ] && timing_suffix=" (${timing_str})"
    printf '  %b%s%b %b%-5s%b %s%b%s%b%b%s%b\n' \
      "$C_MUTED" "$prefix" "$NC" \
      "$col" "$status" "$NC" \
      "$title" "$extra_col" "$extra_plain" "$NC" \
      "$C_MUTED" "$timing_suffix" "$NC" >&3
  fi
}

mark_step_failed() {
  show_cursor
  clear_progress
  [ -n "$STEP_TITLE" ] || return 0
  local elapsed=$((SECONDS - STEP_T0)) timing=""
  [ "$elapsed" -ge 1 ] && timing="$(fmt_secs "$elapsed")"
  render_step_outcome "$STEP_INDEX" "$STEP_TOTAL" "FAIL" "✖" "$C_ERR" "$STEP_TITLE" "" "" "$timing"
  STEP_TITLE=""
}

die() {
  local msg="$1" rc="${2:-1}"
  init_fds
  ensure_log
  log "FATAL: step=${CURRENT_STEP} rc=${rc} message=$(strip_ansi "$msg")"
  # Inside a subshell transaction (e.g. ssh_configure), defer final error
  # rendering to the parent shell so rollback traps finish and log first.
  if [ -n "$FATAL_REPORTED_FILE" ] && [ "${BASHPID:-$$}" != "$$" ]; then
    printf '%s\n' "$msg" >"$FATAL_REPORTED_FILE" 2>/dev/null || true
    exit "$rc"
  fi
  show_cursor
  if [ "${BASHPID:-$$}" = "$$" ]; then
    mark_step_failed
  else
    clear_progress
  fi
  if [ "$OPT_VERBOSE" -eq 0 ] && [ "${BASHPID:-$$}" = "$$" ]; then
    render_warnings
  fi
  err_section "ERROR" "$C_ERR"
  err_kv "Step" "$CURRENT_STEP" "$C_ERR"
  err_kv "Message" "$msg" "$C_ERR"
  render_log_tail
  err_kv_raw "Error log" "${LOG_FILE:-$LOG_HINT}" "$BOLD"
  err_ui ""
  exit "$rc"
}

step() {
  step_finish
  STEP_INDEX=$((STEP_INDEX + 1))
  CURRENT_STEP="$1"
  STEP_TITLE="$1"
  STEP_T0=$SECONDS
  STEP_WARNINGS=${#WARNINGS[@]}
  STEP_SKIPPED=0
  STEP_SKIP_REASON=""
  log "=== STEP ${STEP_INDEX}/${STEP_TOTAL}: $1 ==="
  local prefix
  prefix="$(printf '[%02d/%02d]' "$STEP_INDEX" "$STEP_TOTAL")"
  if [ "$TTY" -eq 1 ] && [ "$OPT_VERBOSE" -eq 0 ] && [ "$OPT_DRY_RUN" -eq 0 ]; then
    local frame="⠋"
    [ "$USE_UNICODE" -eq 1 ] || frame="*"
    spin_draw "$frame" "$prefix" "$1" "" ""
  elif [ "$OPT_DRY_RUN" -eq 0 ] || [ "$OPT_VERBOSE" -eq 1 ]; then
    if [ "$USE_UNICODE" -eq 1 ]; then
      printf '    %b%s%b  %b▸ RUN %b  %s\n' "$C_MUTED" "$prefix" "$NC" "$C_INFO" "$NC" "$1" >&3
    else
      printf '  %b%s%b %bRUN  %b %s\n' "$C_MUTED" "$prefix" "$NC" "$C_INFO" "$NC" "$1" >&3
    fi
  fi
}

step_finish() {
  [ -n "$STEP_TITLE" ] || return 0
  local elapsed=$((SECONDS - STEP_T0)) status="DONE" glyph="✔" col="$C_OK"
  local timing="" extra_plain="" extra_col=""
  local step_warn_count=$(( ${#WARNINGS[@]} - STEP_WARNINGS ))
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    status="PLAN"
    glyph="○"
    col="$C_INFO"
  elif [ "$elapsed" -ge 1 ]; then
    timing="$(fmt_secs "$elapsed")"
  fi
  if [ "$STEP_SKIPPED" -eq 1 ]; then
    status="SKIP"
    glyph="–"
    col="$C_MUTED"
    STEP_SKIP_COUNT=$((STEP_SKIP_COUNT + 1))
    if [ -n "$STEP_SKIP_REASON" ]; then
      if [ "$USE_UNICODE" -eq 1 ]; then
        extra_plain=" — $STEP_SKIP_REASON"
      else
        extra_plain=" - $STEP_SKIP_REASON"
      fi
      extra_col="$C_MUTED"
    fi
  elif [ "$step_warn_count" -gt 0 ]; then
    status="NOTE"
    glyph="!"
    col="$C_WARN"
    STEP_DONE_COUNT=$((STEP_DONE_COUNT + 1))
    STEP_NOTE_COUNT=$((STEP_NOTE_COUNT + 1))
    extra_plain=" ($(pluralize "$step_warn_count" warning))"
    extra_col="$C_WARN"
  else
    STEP_DONE_COUNT=$((STEP_DONE_COUNT + 1))
  fi
  clear_progress
  render_step_outcome "$STEP_INDEX" "$STEP_TOTAL" "$status" "$glyph" "$col" "$STEP_TITLE" "$extra_plain" "$extra_col" "$timing"
  STEP_TITLE=""
  return 0
}

# -----------------------------------------------------------------------------
# Error handling and cleanup
# -----------------------------------------------------------------------------
on_error() {
  local rc=$1 line=$2 cmd="${3:-unknown}" src="${4:-ubuntu-setup.sh}" src_name subshell_msg=""
  src_name="${src##*/}"
  trap - ERR
  if [ "${BASHPID:-$$}" != "$$" ]; then
    log "ERROR: subshell exit=${rc} line=${line} source=${src_name} cmd=${cmd}"
    exit "$rc"
  fi
  init_fds
  ensure_log
  show_cursor
  mark_step_failed
  if [ -n "$FATAL_REPORTED_FILE" ] && [ -s "$FATAL_REPORTED_FILE" ]; then
    subshell_msg="$(cat "$FATAL_REPORTED_FILE" 2>/dev/null || true)"
  else
    log "FATAL: step=${CURRENT_STEP} exit=${rc} line=${line} source=${src_name} cmd=${cmd}"
  fi
  if [ "$OPT_VERBOSE" -eq 0 ]; then
    render_warnings
  fi
  err_section "ERROR" "$C_ERR"
  err_kv "Step" "$CURRENT_STEP" "$C_ERR"
  if [ -n "$subshell_msg" ]; then
    err_kv "Message" "$subshell_msg" "$C_ERR"
  else
    if [ "$cmd" = 'return "$rc"' ] && [ -n "$LAST_FAILED_CMD" ]; then
      cmd="$LAST_FAILED_CMD"
    fi
    err_kv "Exit" "${rc} at ${src_name}:${line}" "$C_ERR"
    err_kv "Command" "$cmd" "$C_MUTED"
  fi
  render_log_tail
  err_kv_raw "Error log" "${LOG_FILE:-$LOG_HINT}" "$BOLD"
  err_ui ""
  exit "$rc"
}
trap 'on_error $? $LINENO "$BASH_COMMAND" "${BASH_SOURCE[0]:-ubuntu-setup.sh}"' ERR

stop_spin_child() {
  if [ -n "${SPIN_CHILD_PID:-}" ]; then
    if command -v pkill >/dev/null 2>&1; then
      pkill -TERM -P "$SPIN_CHILD_PID" 2>/dev/null || true
    fi
    kill "$SPIN_CHILD_PID" 2>/dev/null || true
    wait "$SPIN_CHILD_PID" 2>/dev/null || true
    SPIN_CHILD_PID=""
  fi
}

on_interrupt() {
  local sig="$1" rc="$2"
  trap - INT TERM ERR
  stop_spin_child
  show_cursor
  clear_progress
  log "INTERRUPTED: signal=${sig} step=${CURRENT_STEP}"
  err_section "INTERRUPTED (${sig})" "$C_WARN"
  err_kv "Step" "$CURRENT_STEP" "$C_WARN"
  [ -n "${LOG_FILE:-}" ] && err_kv_raw "Log" "$LOG_FILE" "$C_MUTED"
  err_ui ""
  exit "$rc"
}

cleanup() {
  if [ "${BASHPID:-$$}" = "$$" ]; then
    stop_spin_child
    show_cursor
    [ -n "${WRITE_STAGING_FILE:-}" ] && rm -f -- "$WRITE_STAGING_FILE" 2>/dev/null || true
    [ -n "${SWAPFILE_STAGING:-}" ] && rm -f -- "$SWAPFILE_STAGING" 2>/dev/null || true
    [ -n "$RUN_STATE_DIR" ] && rm -rf -- "$RUN_STATE_DIR" 2>/dev/null || true
  fi
  return 0
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Command execution and shared helpers
# -----------------------------------------------------------------------------

# Route command output to the log file (FD 4) and close internal setup FDs
# (3, 4, 5, 9) when invoking external binaries so child daemons cannot inherit
# them or hold the setup lock after exit. Mocked shell functions keep FD access.
call_logged() {
  if [ "$(type -t "$1" 2>/dev/null || true)" = "file" ]; then
    "$@" >&4 2>&1 3>&- 4>&- 5>&- 9>&-
  else
    "$@" >&4 2>&1
  fi
}

run() {
  local rc=0
  LAST_FAILED_CMD=""
  log "+ $*"
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    log "  (dry-run: not executed)"
    return 0
  fi
  call_logged "$@" || rc=$?
  if [ "$rc" -ne 0 ]; then
    LAST_FAILED_CMD="$*"
    log "  ! exited $rc"
  fi
  return "$rc"
}

run_sh() {
  local rc=0
  LAST_FAILED_CMD=""
  log "+ bash -c: $1"
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    log "  (dry-run: not executed)"
    return 0
  fi
  call_logged bash -c "$1" || rc=$?
  if [ "$rc" -ne 0 ]; then
    LAST_FAILED_CMD="bash -c $1"
    log "  ! exited $rc"
  fi
  return "$rc"
}

run_spin() {
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "$1 (dry-run)"
    log "+ ${*:2}"
    return 0
  fi
  spin "$@"
}

# Run a long command with full output captured to the log file and an animated,
# non-wrapping progress line on interactive terminals.
spin() {
  local msg="$1"; shift
  local rc=0 started=$SECONDS elapsed=0
  LAST_FAILED_CMD=""
  log "+ $*"

  if [ "$TTY" -eq 0 ] || [ "$OPT_VERBOSE" -eq 1 ]; then
    detail "$msg"
    call_logged "$@" || rc=$?
    elapsed=$((SECONDS - started))
    if [ "$rc" -eq 0 ]; then
      [ "$elapsed" -ge 5 ] && log "[done] $msg (${elapsed}s)"
    else
      LAST_FAILED_CMD="$*"
      log "  ! exited $rc ($msg)"
    fi
    return "$rc"
  fi

  log "[detail] $msg"
  local prefix title clock_t0 frame_count i=0 display_elapsed
  if [ -n "$STEP_TITLE" ]; then
    prefix="$(printf '[%02d/%02d]' "$STEP_INDEX" "$STEP_TOTAL")"
    title="$STEP_TITLE"
    clock_t0="$STEP_T0"
  else
    prefix="[pre]  "
    title=""
    clock_t0="$started"
  fi
  if [ "$USE_UNICODE" -eq 1 ]; then
    frame_count=${#SPIN_FRAMES_UNICODE[@]}
  else
    frame_count=${#SPIN_FRAMES_ASCII[@]}
  fi

  hide_cursor
  ( trap - ERR; call_logged "$@" ) &
  SPIN_CHILD_PID=$!
  while kill -0 "$SPIN_CHILD_PID" 2>/dev/null; do
    display_elapsed=$((SECONDS - clock_t0))
    if [ "$USE_UNICODE" -eq 1 ]; then
      spin_draw "${SPIN_FRAMES_UNICODE[$((i % frame_count))]}" "$prefix" "$title" "$msg" "$display_elapsed"
    else
      spin_draw "${SPIN_FRAMES_ASCII[$((i % frame_count))]}" "$prefix" "$title" "$msg" "$display_elapsed"
    fi
    i=$((i + 1))
    sleep 0.15 2>/dev/null || sleep 1
  done
  wait "$SPIN_CHILD_PID" || rc=$?
  SPIN_CHILD_PID=""
  show_cursor

  elapsed=$((SECONDS - started))
  if [ "$rc" -eq 0 ]; then
    [ "$elapsed" -ge 5 ] && log "[done] $msg (${elapsed}s)"
  else
    LAST_FAILED_CMD="$*"
    log "  ! exited $rc ($msg)"
  fi
  return "$rc"
}

retry() {
  local max=3 n=1 rc=0
  while :; do
    rc=0
    call_logged "$@" || rc=$?
    [ "$rc" -eq 0 ] && return 0
    if [ "$n" -ge "$max" ]; then
      log "  ! giving up after $n attempts (rc=$rc): $*"
      return "$rc"
    fi
    log "  ! attempt $n failed (rc=$rc), retry in $((n * 5))s: $*"
    sleep $((n * 5))
    n=$((n + 1))
  done
}

apt_install() {
  local label="$1"; shift
  log "packages: $*"
  run_spin "Installing $label" retry apt-get install "${APT_OPTS[@]}" "$@"
}

apt_update() {
  run_spin "Refreshing package indexes" retry apt-get update "${APT_OPTS[@]}" -o APT::Update::Error-Mode=any
  local rc=$?
  [ "$rc" -eq 0 ] && APT_UPDATED=1
  return "$rc"
}

apt_ensure_lists() {
  [ "$APT_UPDATED" -eq 1 ] && return 0
  apt_update
}

have() { command -v "$1" >/dev/null 2>&1; }

host_name() {
  hostname 2>/dev/null || uname -n 2>/dev/null || cat /etc/hostname 2>/dev/null || echo unknown
}

in_container() {
  [ -e /.dockerenv ] || [ -e /run/.containerenv ] || [ -e /run/systemd/container ] \
    || systemd-detect-virt --container >/dev/null 2>&1
}

# Preserve existing container/panel hosts from automatic firewall baseline edits.
has_container_workloads() {
  [ -f /etc/pterodactyl/config.yml ] && return 0
  have docker || return 1
  if [ "$(type -t docker 2>/dev/null || true)" = "file" ]; then
    local docker_bin
    docker_bin="$(type -P docker 2>/dev/null || true)"
    case "$docker_bin" in
      ''|/mnt/*) return 1 ;;
    esac
    [ -S /var/run/docker.sock ] || return 1
  fi
  local containers swarm
  containers="$(docker ps -aq 2>/dev/null)" || return 0
  [ -n "$containers" ] && return 0
  swarm="$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)" || return 0
  [ "$swarm" != inactive ]
}

# Require affirmative bare-metal detection before trusting chassis information:
# containers can expose their host's DMI. Missing/failed probes fail closed.
is_local_computer() {
  [ ! -e /.dockerenv ] && [ ! -e /run/.containerenv ] \
    && [ ! -e /run/systemd/container ] || return 1
  have systemd-detect-virt || return 1
  local virt rc chassis
  if virt="$(systemd-detect-virt 2>/dev/null)"; then return 1; else rc=$?; fi
  [ "$rc" -eq 1 ] && [ "$virt" = "none" ] || return 1

  chassis="$(hostnamectl chassis 2>/dev/null || true)"
  case "$chassis" in
    server|vm|container|embedded|handset|tablet) return 1 ;;
  esac
  chassis="$(cat /sys/class/dmi/id/chassis_type 2>/dev/null || true)"
  case "$chassis" in
    3|4|5|6|7|8|9|10|13|14) return 0 ;;
    '')
      chassis="$(hostnamectl chassis 2>/dev/null || true)"
      case "$chassis" in desktop|laptop) return 0 ;; esac ;;
  esac
  return 1
}

local_access_enabled() { [ "$LOCAL_ACCESS_ENABLED" -eq 1 ]; }

resolve_local_access() {
  LOCAL_ACCESS_ENABLED=0
  [ "$OPT_LOCAL" -eq 1 ] || return 0
  if is_local_computer; then
    LOCAL_ACCESS_ENABLED=1
    detail "Local LAN SSH access enabled for this physical laptop/desktop"
  else
    warn "Local access ignored: this is not a confirmed physical laptop/desktop."
  fi
}

backup_file() {
  local f="$1"
  [ -f "$f" ] || return 0
  local b
  b="${f}.bak-$(date +%Y%m%d-%H%M%S)"
  run cp -a "$f" "$b"
  if [ "$OPT_DRY_RUN" -eq 0 ] && [ "$SSH_BACKUP_TRACK" -eq 1 ] && [ -e "$b" ]; then
    SSH_ROLLBACK_BACKUPS+=("$b")
  fi
  log "backup: $f -> $b"
}

# Write a file atomically only when its content or mode would change.
# Stages into a hidden dotfile beside the destination so .d directory scanners
# (apt.conf.d, sudoers.d, sshd_config.d, sysctl.d, systemd) never parse staging
# files if a run is interrupted mid-write.
write_file() {
  local path="$1" mode="$2" content="$3" cur_mode=""
  [ ! -L "$path" ] || die "Refusing to replace symlinked configuration: $path"
  if [ -f "$path" ] && [ -r "$path" ]; then
    cur_mode="$(stat -c %a "$path" 2>/dev/null || true)"
    if printf '%s\n' "$content" | cmp -s - "$path" 2>/dev/null \
        && [[ "$cur_mode" =~ ^[0-7]+$ ]] && [[ "$mode" =~ ^[0-7]+$ ]] \
        && [ "$((8#$cur_mode))" -eq "$((8#$mode))" ]; then
      log "unchanged: $path"
      return 1
    fi
  fi
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    log "would write: $path"
    return 0
  fi
  log "writing: $path"
  local dir base tmp
  dir="$(dirname "$path")"
  base="$(basename "$path")"
  mkdir -p "$dir" || die "Could not create directory for $path"
  tmp="$(mktemp "${dir}/.${base}.tmp.XXXXXX")" || die "Could not stage $path"
  WRITE_STAGING_FILE="$tmp"
  if ! printf '%s\n' "$content" >"$tmp" || ! chmod "$mode" "$tmp" \
      || ! mv -f -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    WRITE_STAGING_FILE=""
    die "Could not write $path"
  fi
  WRITE_STAGING_FILE=""
  return 0
}

resolve_user_home() {
  [ -n "$SSH_USER_HOME" ] && return 0
  SSH_USER_HOME="$(getent passwd "$OPT_USERNAME" 2>/dev/null | cut -d: -f6 || true)"
  if [ -z "$SSH_USER_HOME" ] && [ "$OPT_DRY_RUN" -eq 1 ]; then
    SSH_USER_HOME="/home/$OPT_USERNAME"
  fi
  return 0
}

ssh_authorized_keys_path() {
  printf '%s/.ssh/authorized_keys' "$SSH_USER_HOME"
}

SSH_PUBKEY_RE='^[[:space:]]*((([^[:space:]"]|"([^"\\]|\\.)*")+)[[:space:]]+)?((ssh-(rsa|ed25519|dss)|ecdsa-sha2-|sk-)[A-Za-z0-9@.-]*[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?)$'
SSH_CLOUDINIT_STUB_RE='command="[^"]*Please login as the (user|admin) '

ssh_count_keys() {
  local f n
  f="$(ssh_authorized_keys_path)"
  [ -f "$f" ] && [ -r "$f" ] || { echo 0; return 0; }
  n="$(grep -Ev '^[[:space:]]*(#|$)' "$f" 2>/dev/null \
    | grep -Ev "$SSH_CLOUDINIT_STUB_RE" \
    | grep -cE "$SSH_PUBKEY_RE" || true)"
  echo "${n:-0}"
}

ssh_count_cloudinit_stubs() {
  local f n
  f="$(ssh_authorized_keys_path)"
  [ -f "$f" ] && [ -r "$f" ] || { echo 0; return 0; }
  n="$(grep -Ev '^[[:space:]]*(#|$)' "$f" 2>/dev/null \
    | grep -cE "$SSH_CLOUDINIT_STUB_RE" || true)"
  echo "${n:-0}"
}

parse_pubkey_lines() {
  local source_label="$1" line
  RESOLVED_PUBKEYS=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    if [[ "$line" =~ $SSH_CLOUDINIT_STUB_RE ]]; then
      die "Refusing forced-exit stub key in $source_label."
    fi
    if ! [[ "$line" =~ $SSH_PUBKEY_RE ]]; then
      die "Invalid OpenSSH public key entry in $source_label."
    fi
    RESOLVED_PUBKEYS+=("$line")
  done
  [ "${#RESOLVED_PUBKEYS[@]}" -gt 0 ] || die "No OpenSSH public keys found in $source_label."
}

validate_pubkey_arg() {
  PUBKEY_MODE=""
  PUBKEY_TARGET=""
  RESOLVED_PUBKEYS=()
  [ -n "$OPT_PUBKEY" ] || return 0

  if [[ "$OPT_PUBKEY" = *$'\n'* || "$OPT_PUBKEY" = *$'\r'* ]] \
      || [[ "$OPT_PUBKEY" =~ ^[[:space:]]*# ]]; then
    die "--pubkey does not look like an OpenSSH public key"
  fi

  case "$OPT_PUBKEY" in
    http://*)
      die "--pubkey URLs must use https:// (refusing unencrypted http://)."
      ;;
    https://*)
      if ! [[ "$OPT_PUBKEY" =~ ^https://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?(/[^[:space:]\"\'<>]*)?$ ]]; then
        die "Invalid --pubkey HTTPS URL: $OPT_PUBKEY"
      fi
      PUBKEY_MODE="url"
      PUBKEY_TARGET="$OPT_PUBKEY"
      ;;
    github:*)
      local gh_user="${OPT_PUBKEY#github:}"
      if [ -z "$gh_user" ] || [[ "$gh_user" == *--* ]] \
          || ! [[ "$gh_user" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?$ ]]; then
        die "Invalid GitHub username in --pubkey (expected github:USERNAME)."
      fi
      PUBKEY_MODE="url"
      PUBKEY_TARGET="https://github.com/${gh_user}.keys"
      ;;
    @*|/*|./*|../*)
      local key_file="$OPT_PUBKEY" sz=""
      [[ "$key_file" == @* ]] && key_file="${key_file#@}"
      if [ -z "$key_file" ] || [ ! -f "$key_file" ] || [ ! -r "$key_file" ]; then
        die "--pubkey file does not exist or is not readable: ${key_file:-$OPT_PUBKEY}"
      fi
      sz="$(wc -c <"$key_file" 2>/dev/null | tr -d '[:space:]' || echo 0)"
      if ! [[ "$sz" =~ ^[0-9]+$ ]] || [ "$sz" -gt 65536 ]; then
        die "--pubkey file exceeds 64 KiB limit: $key_file"
      fi
      PUBKEY_MODE="file"
      PUBKEY_TARGET="$key_file"
      parse_pubkey_lines "$key_file" <"$key_file"
      ;;
    *)
      if ! [[ "$OPT_PUBKEY" =~ $SSH_PUBKEY_RE ]]; then
        die "--pubkey does not look like an OpenSSH public key (or @file, github:USER, https://URL)"
      fi
      PUBKEY_MODE="inline"
      PUBKEY_TARGET="inline"
      RESOLVED_PUBKEYS=("$OPT_PUBKEY")
      ;;
  esac
}

fetch_remote_pubkeys() {
  local url="$1" payload=""
  have curl || die "curl is required to fetch --pubkey from $url."
  payload="$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 20 --max-filesize 65536 "$url" 2>/dev/null)" \
    || die "Could not fetch SSH public key(s) from $url."
  parse_pubkey_lines "$url" <<<"$payload"
}
usage_opt() {
  local flag="$1" desc="$2"
  printf '  %b%-35s%b %s\n' "$C_INFO" "$flag" "$NC" "$desc" >&3
}

usage() {
  init_fds
  setup_colors
  ui "${C_TITLE}${SCRIPT_NAME}${NC} ${C_MUTED}v${SCRIPT_VERSION}${NC}"
  ui "${C_MUTED}Unattended Debian/Ubuntu bootstrap for VPSs, VMs, CTs, servers, and laptops.${NC}"
  ui ""
  ui "${C_ACCENT}${BOLD}Usage${NC}"
  ui "  sudo bash ubuntu-setup.sh [options]"
  ui ""
  ui "${C_ACCENT}${BOLD}Selection & mode${NC}"
  usage_opt "--skip=a,b" "Skip components (see --list)."
  usage_opt "--only=a,b" "Run only named components (--only=verify audits)."
  usage_opt "--list" "List skippable components and exit."
  usage_opt "--dry-run" "Preview without applying changes."
  ui ""
  ui "${C_ACCENT}${BOLD}Access & SSH${NC}"
  usage_opt "--username=NAME" "Login account (default: root)."
  usage_opt "--pubkey=KEY" "Add SSH key (inline, @file, github:USER, https://...)."
  usage_opt "--ssh-key-only" "Require SSH keys; disable SSH passwords."
  usage_opt "--ssh-port=N" "Change SSH port (default: preserve existing)."
  usage_opt "--local" "Allow LAN SSH passwords on physical desktops/laptops."
  ui ""
  ui "${C_ACCENT}${BOLD}Public-interface lockdown${NC}"
  usage_opt "--lockdown-interface=IFACE[,IFACE]" "Block public ingress before container NAT."
  usage_opt "--ssh-allow=CIDR[,CIDR]|none" "IPv4 SSH sources for lockdown mode."
  ui ""
  ui "${C_ACCENT}${BOLD}Host & maintenance${NC}"
  usage_opt "--hostname=NAME" "Set system hostname and /etc/hosts entry."
  usage_opt "--timezone=TZ|keep" "Set timezone (default: UTC; 'keep' preserves)."
  usage_opt "--auto-reboot=HH:MM" "Schedule unattended security reboot time."
  usage_opt "--remove-snapd" "Purge snapd and pin against reinstallation."
  usage_opt "--reset-firewall" "Reset UFW rules before applying firewall baseline."
  ui ""
  ui "${C_ACCENT}${BOLD}Output & info${NC}"
  usage_opt "--verbose" "Print nested per-step details on the console."
  usage_opt "--no-color" "Disable ANSI color output."
  usage_opt "--help" "Show this help."
  usage_opt "--version" "Show version."
  ui ""
  ui "${C_ACCENT}${BOLD}Examples${NC}"
  ui "  sudo bash ubuntu-setup.sh --dry-run"
  ui "  sudo bash ubuntu-setup.sh --skip=ssh,fail2ban"
  ui ""
  ui "${C_MUTED}Logs: /var/log/server-init/ubuntu-setup-<timestamp>-<pid>.log (or /tmp fallback).${NC}"
  exit 0
}

list_components() {
  init_fds
  setup_colors
  ui "${C_TITLE}${SCRIPT_NAME}${NC} ${C_MUTED}v${SCRIPT_VERSION}${NC}"
  ui "${C_ACCENT}${BOLD}Skippable components${NC} ${C_MUTED}(in execution order)${NC}"
  ui ""
  local entry name desc avail out first
  avail=$(( TERM_COLS - 16 ))
  [ "$avail" -ge 24 ] || avail=24
  for entry in "${COMPONENTS[@]}"; do
    name="${entry%%:*}"
    desc="${entry#*:}"
    if [ "$TTY" -eq 1 ] && [ "$(dwidth "$desc")" -gt "$avail" ]; then
      first=1
      while IFS= read -r out; do
        if [ "$first" -eq 1 ]; then
          printf '  %b%-12s%b  %s\n' "${C_INFO}${BOLD}" "$name" "$NC" "$out" >&3
          first=0
        else
          printf '  %-12s  %s\n' "" "$out" >&3
        fi
      done < <(wrap_text "$avail" "$desc")
    else
      printf '  %b%-12s%b  %s\n' "${C_INFO}${BOLD}" "$name" "$NC" "$desc" >&3
    fi
  done
  ui ""
  ui "${C_ACCENT}${BOLD}Usage${NC}"
  ui "  sudo bash ubuntu-setup.sh --skip=ssh,fail2ban"
  ui ""
  ui "${C_MUTED}Shared prerequisites (curl, CA certificates) are checked before components run.${NC}"
  exit 0
}

is_removed_component() {
  local target="$1" item
  for item in "${REMOVED_COMPONENTS[@]}"; do
    [ "$item" = "$target" ] && return 0
  done
  return 1
}

parse_args() {
  local arg opt value has_eq
  RAW_ARGS="$*"
  while [ $# -gt 0 ]; do
    arg="$1"
    has_eq=0
    if [[ "$arg" == --*=* ]]; then
      has_eq=1
      opt="${arg%%=*}"
      value="${arg#*=}"
      if [ -z "$value" ]; then
        init_fds
        setup_colors
        die "Option requires a value: $opt"
      fi
    else
      opt="$arg"
      value=""
    fi

    case "$arg" in
      --help|-h)             usage ;;
      --list)                list_components ;;
      --version|-V)          echo "$SCRIPT_NAME v$SCRIPT_VERSION"; exit 0 ;;
      --ssh-key-only)        OPT_SSH_KEY_ONLY=1; shift; continue ;;
      --local)               OPT_LOCAL=1; shift; continue ;;
      --ui-public)
        add_deprecation_warning "Option '--ui-public' was removed with software installation; ignoring."
        shift; continue
        ;;
      --reinstall-dokploy)
        add_deprecation_warning "Option '--reinstall-dokploy' was removed with software installation; ignoring."
        shift; continue
        ;;
      --reset-firewall)      OPT_RESET_FIREWALL=1; shift; continue ;;
      --remove-snapd)        OPT_REMOVE_SNAPD=1; shift; continue ;;
      --dry-run|-n)          OPT_DRY_RUN=1; shift; continue ;;
      --verbose|-v)          OPT_VERBOSE=1; shift; continue ;;
      --no-color)            OPT_NO_COLOR=1; shift; continue ;;
    esac

    case "$opt" in
      --username|--ssh-port|--pubkey|--hostname|--timezone|--ui|--ui-allow|--base|--lockdown-interface|--ssh-allow|--auto-reboot|--skip|--exclude|--only)
        if [ "$has_eq" -eq 0 ]; then
          if [ $# -lt 2 ] || [ -z "${2:-}" ] || [[ "${2:-}" == --* ]]; then
            init_fds
            setup_colors
            die "Option requires a value: $opt"
          fi
          value="$2"
          shift
        fi
        ;;
      *)
        init_fds
        setup_colors
        die "Unknown option: $arg (run with --help)"
        ;;
    esac

    case "$opt" in
      --username)            OPT_USERNAME="$value" ;;
      --ssh-port)            OPT_SSH_PORT="$value"; OPT_SSH_PORT_SET=1 ;;
      --pubkey)              OPT_PUBKEY="$value" ;;
      --hostname)            OPT_HOSTNAME="$value" ;;
      --timezone)            OPT_TIMEZONE="$value"; OPT_TIMEZONE_SET=1 ;;
      --ui)
        if [ "$value" = "local" ]; then
          OPT_LOCAL=1
          add_deprecation_warning "Option '--ui=local' is deprecated; use '--local' for LAN SSH access."
        else
          add_deprecation_warning "Option '--ui=${value}' was removed with software installation; ignoring."
        fi
        ;;
      --ui-allow)
        add_deprecation_warning "Option '--ui-allow' was removed with software installation; ignoring."
        ;;
      --base)
        add_deprecation_warning "Option '--base' is ignored; ubuntu-setup.sh is self-contained."
        ;;
      --lockdown-interface)  OPT_LOCKDOWN_INTERFACES="$value" ;;
      --ssh-allow)           OPT_SSH_ALLOW="$value" ;;
      --auto-reboot)         OPT_AUTO_REBOOT="$value" ;;
      --skip|--exclude)      OPT_EXCLUDE="${OPT_EXCLUDE:+$OPT_EXCLUDE,}$value" ;;
      --only)                OPT_ONLY="${OPT_ONLY:+$OPT_ONLY,}$value" ;;
    esac
    shift
  done
}

validate_args() {
  local name known entry

  if ! [[ "$OPT_SSH_PORT" =~ ^[0-9]{1,5}$ ]] || [ "$((10#$OPT_SSH_PORT))" -lt 1 ] || [ "$((10#$OPT_SSH_PORT))" -gt 65535 ]; then
    die "--ssh-port must be a number between 1 and 65535 (got: $OPT_SSH_PORT)"
  fi
  OPT_SSH_PORT="$((10#$OPT_SSH_PORT))"

  if [ -n "$OPT_HOSTNAME" ] && { [ "${#OPT_HOSTNAME}" -gt 253 ] \
      || ! [[ "$OPT_HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]; }; then
    die "--hostname must be a valid hostname"
  fi

  if [ "${#OPT_USERNAME}" -gt 32 ] || ! [[ "$OPT_USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    die "--username must be a valid Linux user name up to 32 characters (got: $OPT_USERNAME)"
  fi

  validate_pubkey_arg

  if [ -n "$OPT_EXCLUDE" ] && [ -n "$OPT_ONLY" ]; then
    die "--skip/--exclude and --only cannot be combined"
  fi

  OPT_EXCLUDE_CLEAN=""
  OPT_ONLY_CLEAN=""
  ONLY_HAD_REMOVED=0

  if [ -n "$OPT_EXCLUDE" ]; then
    [[ "$OPT_EXCLUDE" =~ ^[a-z][a-z0-9]*(,[a-z][a-z0-9]*)*$ ]] || die "Component lists must be comma-separated names"
    for name in ${OPT_EXCLUDE//,/ }; do
      known=0
      for entry in "${COMPONENTS[@]}"; do
        [ "${entry%%:*}" = "$name" ] && known=1 && break
      done
      if [ "$known" -eq 1 ]; then
        OPT_EXCLUDE_CLEAN="${OPT_EXCLUDE_CLEAN:+$OPT_EXCLUDE_CLEAN,}$name"
      elif is_removed_component "$name"; then
        add_deprecation_warning "Component '$name' was removed; ignoring in --skip."
      else
        die "Unknown component: '$name' (run with --list)"
      fi
    done
  fi

  if [ -n "$OPT_ONLY" ]; then
    [[ "$OPT_ONLY" =~ ^[a-z][a-z0-9]*(,[a-z][a-z0-9]*)*$ ]] || die "Component lists must be comma-separated names"
    for name in ${OPT_ONLY//,/ }; do
      known=0
      for entry in "${COMPONENTS[@]}"; do
        [ "${entry%%:*}" = "$name" ] && known=1 && break
      done
      if [ "$known" -eq 1 ]; then
        OPT_ONLY_CLEAN="${OPT_ONLY_CLEAN:+$OPT_ONLY_CLEAN,}$name"
      elif is_removed_component "$name"; then
        ONLY_HAD_REMOVED=1
        add_deprecation_warning "Component '$name' was removed; ignoring in --only."
      else
        die "Unknown component: '$name' (run with --list)"
      fi
    done
  fi

  if [ "$OPT_SSH_KEY_ONLY" -eq 1 ]; then
    is_enabled ssh || die "--ssh-key-only requires the ssh component."
    [ -n "$OPT_PUBKEY" ] || die "--ssh-key-only requires --pubkey."
    [ "$OPT_LOCAL" -eq 0 ] || die "--ssh-key-only cannot enable local password access."
  fi

  if [ "$OPT_TIMEZONE_SET" -eq 1 ] && [ "$OPT_TIMEZONE" != "keep" ]; then
    if [[ "$OPT_TIMEZONE" == /* || "$OPT_TIMEZONE" == *..* ]] \
       || [ ! -f "/usr/share/zoneinfo/$OPT_TIMEZONE" ] \
       || [ "$(head -c 4 "/usr/share/zoneinfo/$OPT_TIMEZONE" 2>/dev/null || true)" != "TZif" ]; then
      die "Unknown timezone: $OPT_TIMEZONE (or 'keep' to leave it alone)"
    fi
  fi

  if [ -n "$OPT_AUTO_REBOOT" ] && ! [[ "$OPT_AUTO_REBOOT" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    die "--auto-reboot must be a 24-hour time such as 03:30 (got: $OPT_AUTO_REBOOT)"
  fi

  if [ -n "$OPT_LOCKDOWN_INTERFACES" ]; then
    [[ "$OPT_LOCKDOWN_INTERFACES" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]*(,[a-zA-Z0-9][a-zA-Z0-9_.:-]*)*$ ]] \
      || die "--lockdown-interface must name the public network interface(s)."
    local iface
    for iface in ${OPT_LOCKDOWN_INTERFACES//,/ }; do
      [ "$iface" != lo ] && [ "${#iface}" -le 15 ] \
        || die "Invalid lockdown interface: $iface"
    done
    is_enabled firewall || die "Lockdown requires the firewall component."
    is_enabled verify || die "Lockdown requires the verify component."
    [ -n "$OPT_SSH_ALLOW" ] || die "Lockdown requires --ssh-allow=IPv4/CIDR or --ssh-allow=none."
    if [ "$OPT_SSH_ALLOW" != none ]; then
      validate_ipv4_list "$OPT_SSH_ALLOW" "--ssh-allow"
      case ",$OPT_SSH_ALLOW," in *,0.0.0.0/0,*) die "Lockdown SSH cannot allow the entire internet." ;; esac
    fi
  elif [ -n "$OPT_SSH_ALLOW" ]; then
    die "--ssh-allow requires --lockdown-interface."
  fi
}

validate_ipv4_list() {
  local list="$1" label="$2" cidr
  [[ "$list" =~ ^[0-9./]+(,[0-9./]+)*$ ]] || die "$label requires IPv4 addresses/CIDRs."
  for cidr in ${list//,/ }; do
    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/([0-9]|[12][0-9]|3[0-2]))?$ ]] \
      && is_ipv4 "${cidr%/*}" || die "Invalid $label entry: $cidr"
    [ "${cidr##*/}" != 0 ] || die "$label cannot allow the entire internet."
  done
}

ipv4_in_cidr() {
  local address="$1" cidr="$2" prefix=32 value=0 network=0 octet
  is_ipv4 "$address" || return 1
  [[ "$cidr" != */* ]] || prefix="${cidr##*/}"
  for octet in ${address//./ }; do value=$(( (value << 8) | 10#$octet )); done
  local base="${cidr%/*}"
  for octet in ${base//./ }; do network=$(( (network << 8) | 10#$octet )); done
  [ $((value >> (32 - prefix))) -eq $((network >> (32 - prefix))) ]
}

is_enabled() {
  local name="$1" candidate
  if [ -n "$OPT_ONLY" ]; then
    for candidate in ${OPT_ONLY_CLEAN//,/ }; do
      [ "$candidate" = "$name" ] && return 0
    done
    return 1
  fi
  for candidate in ${OPT_EXCLUDE_CLEAN//,/ }; do
    [ "$candidate" = "$name" ] && return 1
  done
  return 0
}

is_verify_only() {
  [ "${#TO_RUN[@]}" -eq 1 ] && [ "${TO_RUN[0]}" = "verify" ]
}

plan_components() {
  local entry name
  TO_RUN=()
  SKIPPED=()
  for entry in "${COMPONENTS[@]}"; do
    name="${entry%%:*}"
    if is_enabled "$name"; then TO_RUN+=("$name"); else SKIPPED+=("$name"); fi
  done
  STEP_TOTAL=${#TO_RUN[@]}
  if [ "$STEP_TOTAL" -eq 0 ]; then
    if [ -n "$OPT_ONLY" ] && [ "$ONLY_HAD_REMOVED" -eq 1 ]; then
      return 0
    fi
    die "Every component was excluded; nothing to do."
  fi
}

# =============================================================================
# Preflight, banner, and summary
# =============================================================================
detect_os() {
  [ -r /etc/os-release ] || die "Cannot read /etc/os-release; this is not a supported system."
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_BASE_ID="$OS_ID"
  OS_CODENAME="${VERSION_CODENAME:-}"
  OS_VERSION_ID="${VERSION_ID:-}"
  OS_PRETTY="${PRETTY_NAME:-$OS_ID $OS_VERSION_ID}"
  ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"

  case "$OS_ID" in
    debian|ubuntu) ;;
    *)
      case " ${ID_LIKE:-} " in
        *" debian "*|*" ubuntu "*)
          warn "Untested distribution '$OS_ID'; continuing because it is Debian-based."
          OS_BASE_ID=debian
          case " ${ID_LIKE:-} " in *" ubuntu "*) OS_BASE_ID=ubuntu ;; esac
          OS_CODENAME="${UBUNTU_CODENAME:-${DEBIAN_CODENAME:-$OS_CODENAME}}"
          ;;
        *)
          die "Only Debian and Ubuntu are supported. Detected: $OS_PRETTY"
          ;;
      esac
      ;;
  esac

  if [ -z "$OS_CODENAME" ] && have lsb_release; then
    OS_CODENAME="$(lsb_release -cs 2>/dev/null || true)"
    case "$OS_CODENAME" in n/a|unknown) OS_CODENAME="" ;; esac
  fi
  if [ -z "$OS_CODENAME" ] && [ -r /etc/debian_version ]; then
    OS_CODENAME="$(awk -F/ '/^[a-zA-Z][a-zA-Z0-9_-]*(\/|$)/ {print tolower($1); exit}' /etc/debian_version 2>/dev/null || true)"
  fi

  [ -n "$OS_CODENAME" ] || die "Could not determine the distribution codename (VERSION_CODENAME)."
}

wait_for_system_ready() {
  [ "$OPT_DRY_RUN" -eq 0 ] || return 0

  local waited=0 timeout=300
  while apt_lock_held; do
    if [ "$waited" -eq 0 ]; then
      detail "Waiting for another package manager to release the apt lock"
    fi
    preflight_status "Waiting for apt lock (${waited}s/${timeout}s)"
    if [ "$waited" -ge "$timeout" ]; then
      die "Package manager still busy after ${timeout}s. Let it finish before retrying."
    fi
    sleep 5
    waited=$((waited + 5))
  done
  [ "$waited" -gt 0 ] && detail "apt lock released after ${waited}s"
  return 0
}

apt_lock_held() {
  local -a locks=()
  local lf
  for lf in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock; do
    [ -e "$lf" ] && locks+=("$lf")
  done
  if have fuser && [ "${#locks[@]}" -gt 0 ]; then
    fuser "${locks[@]}" >/dev/null 2>&1 && return 0
  fi
  if have pgrep; then
    pgrep -x apt-get >/dev/null 2>&1 && return 0
    pgrep -x dpkg >/dev/null 2>&1 && return 0
    pgrep -x apt >/dev/null 2>&1 && return 0
    pgrep -a -f 'unattended-upgrade' 2>/dev/null \
      | grep -Eq '(^|[[:space:]]|/)unattended-upgrade([[:space:]]|$)' && return 0
  fi
  return 1
}

ensure_clock() {
  if in_container; then
    detail "Container detected; the clock belongs to the host"
    return 0
  fi

  [ "$OPT_DRY_RUN" -eq 0 ] || { detail "Would verify time synchronisation"; return 0; }

  if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo no)" = "yes" ]; then
    detail "Clock synchronised ($(date -u '+%Y-%m-%dT%H:%M:%SZ'))"
    return 0
  fi

  if ! have chronyd && ! have ntpd; then
    run timedatectl set-ntp true || true
    run systemctl enable --now systemd-timesyncd.service || true
  fi

  local waited=0
  while [ "$waited" -lt 20 ]; do
    [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo no)" = "yes" ] && break
    preflight_status "Waiting for clock sync (${waited}s/20s)"
    sleep 2
    waited=$((waited + 2))
  done

  if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo no)" = "yes" ]; then
    ok "Time synchronisation active ($(date -u '+%Y-%m-%dT%H:%M:%SZ') UTC)"
  else
    warn "The clock is not synchronised. TLS, certificate issuance and token validation may fail until it is."
    detail "Check 'timedatectl status' and that UDP 123 is allowed outbound"
  fi
}

bootstrap_packages() {
  local -a missing=()
  have curl || missing+=(curl)
  [ -f /etc/ssl/certs/ca-certificates.crt ] || missing+=(ca-certificates)

  if [ ${#missing[@]} -eq 0 ]; then
    detail "Prerequisites present (curl, ca-certificates)"
    return 0
  fi
  apt_ensure_lists || die "apt-get update failed. Check network and mirror configuration."
  apt_install "prerequisites (${missing[*]})" "${missing[@]}" \
    || die "Could not install ${missing[*]}."
  ok "Prerequisites installed: ${missing[*]}"
}

ssh_socket_managed() {
  systemctl is-enabled ssh.socket >/dev/null 2>&1 \
    || [ "$(systemctl show ssh.socket -p ActiveState --value 2>/dev/null || true)" = "active" ]
}

discover_ssh_ports() {
  local configured="" socket_ports="" current_port="" active_ports="" ignored
  if have sshd; then
    [ "$OPT_DRY_RUN" -eq 0 ] && ! is_verify_only && mkdir -p /run/sshd 2>/dev/null || true
    configured="$(sshd -T 2>/dev/null | awk '
      $1 == "port" && $2 ~ /^[0-9]+$/ { ports[$2] = 1 }
      $1 == "listenaddress" {
        has_la = 1
        ep = $2
        if (ep ~ /^\[.*\]:[0-9]+$/ || ep ~ /^[^:]+:[0-9]+$/) {
          sub(/^.*:/, "", ep)
          la_ports[ep] = 1
        } else {
          has_bare_la = 1
        }
      }
      END {
        if (!has_la || has_bare_la) {
          for (p in ports) out[p] = 1
        }
        for (p in la_ports) out[p] = 1
        for (p in out) print p
      }
    ' | sort -nu || true)"
  fi
  if have systemctl; then
    socket_ports="$(systemctl show ssh.socket -p Listen --value 2>/dev/null | awk '
      { for (i = 2; i <= NF; i++) if ($i == "(Stream)") {
          endpoint = $(i - 1)
          if (endpoint ~ /^(\[.*\]|[^:]+):[0-9]+$/) {
            sub(/^.*:/, "", endpoint)
            print endpoint
          } else if (endpoint ~ /^[0-9]+$/) {
            print endpoint
          }
      }}' | sort -nu || true)"
  fi
  if [ -n "${SSH_CONNECTION:-}" ]; then
    read -r ignored ignored ignored current_port <<<"$SSH_CONNECTION"
    [[ "$current_port" =~ ^[0-9]+$ ]] || current_port=""
  fi
  local ignore_opt_port=0
  if [ "$OPT_SSH_PORT_SET" -eq 1 ] && [ "$STEP_TOTAL" -gt 0 ] && ! is_enabled ssh; then
    ignore_opt_port=1
    warn "--ssh-port=${OPT_SSH_PORT} ignored because the 'ssh' component is skipped; preserving existing SSH listening port(s)."
  fi
  if [ "$OPT_SSH_PORT_SET" -eq 0 ] || [ "$ignore_opt_port" -eq 1 ]; then
    SSH_GUARD_PORTS="$(printf '%s\n%s\n%s\n' "$configured" "$socket_ports" "$current_port" \
      | sed '/^$/d' | sort -nu)"
    [ -n "$SSH_GUARD_PORTS" ] || SSH_GUARD_PORTS="22"
    active_ports="$configured"
    if [ -n "$socket_ports" ] && ssh_socket_managed; then
      active_ports="$socket_ports"
    fi
    SSH_LISTEN_PORTS="${active_ports:-$current_port}"
    [ -n "$SSH_LISTEN_PORTS" ] || SSH_LISTEN_PORTS="22"
    OPT_SSH_PORT="${SSH_LISTEN_PORTS%%$'\n'*}"
  else
    SSH_GUARD_PORTS="$(printf '%s\n%s\n%s\n%s\n' "$configured" "$socket_ports" "$current_port" "$OPT_SSH_PORT" \
      | sed '/^$/d' | sort -nu)"
    SSH_LISTEN_PORTS="$OPT_SSH_PORT"
  fi
}

check_mirror_dns() {
  [ "$OPT_DRY_RUN" -eq 0 ] || return 0
  have getent || return 0
  local -a hosts=()
  local h
  while IFS= read -r h; do
    [ -n "$h" ] && hosts+=("$h")
  done < <(awk '
    /^[ \t]*#/ { next }
    {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^https?:\/\/[^\/: \t]+/) {
          u = $i
          sub(/^https?:\/\//, "", u)
          sub(/[\/:].*$/, "", u)
          if (u != "" && !seen[u]++) print u
        }
      }
    }
  ' /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null || true)

  if [ "${#hosts[@]}" -eq 0 ]; then
    if [ "$OS_BASE_ID" = "ubuntu" ]; then
      hosts=(archive.ubuntu.com ports.ubuntu.com security.ubuntu.com)
    else
      hosts=(deb.debian.org security.debian.org)
    fi
  fi

  for h in "${hosts[@]}"; do
    if getent hosts "$h" >/dev/null 2>&1; then
      return 0
    fi
  done
  warn "DNS lookups for APT mirrors (${hosts[*]}) failed. Network problems are likely."
}

verify_clock_readonly() {
  in_container && return 0
  [ "$OPT_DRY_RUN" -eq 0 ] || return 0
  have timedatectl || return 0
  if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo yes)" = "no" ]; then
    warn "System clock is not NTP-synchronised (check 'timedatectl status')."
  fi
}

preflight() {
  CURRENT_STEP="preflight"

  if [ "$OPT_DRY_RUN" -eq 0 ]; then
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash ubuntu-setup.sh"
  fi

  detect_os
  if [ "$OPT_DRY_RUN" -eq 0 ] && [ ! -d /run/systemd/system ]; then
    die "A running systemd instance is required. Run this inside the target VM or systemd CT."
  fi

  discover_ssh_ports
  if [ -n "$OPT_LOCKDOWN_INTERFACES" ]; then lockdown_preflight; fi

  banner
  flush_deprecation_warnings
  preflight_status "Checking access, network, and prerequisites"
  resolve_local_access

  if in_container; then
    detail "Container detected ($(systemd-detect-virt --container 2>/dev/null || echo unknown)); host-owned settings will be skipped"
  fi

  if is_verify_only; then
    verify_clock_readonly
    clear_progress
    return 0
  fi

  check_mirror_dns

  wait_for_system_ready
  ensure_clock
  bootstrap_packages

  if [ -n "$OPT_LOCKDOWN_INTERFACES" ]; then
    preflight_status "Configuring public ingress lockdown"
    configure_ingress_guard
  fi
  clear_progress
}

detect_instance() {
  INSTANCE_TYPE="Unknown"
  INSTANCE_PLATFORM="Unknown"
  local virt rc=0 vendor model
  if virt="$(systemd-detect-virt 2>/dev/null)"; then
    case "$virt" in
      lxc|lxc-libvirt) INSTANCE_TYPE="CT / system container" ;;
      docker|podman|container-other|systemd-nspawn|openvz) INSTANCE_TYPE="Container" ;;
      wsl) INSTANCE_TYPE="WSL / Linux subsystem" ;;
      *)
        if systemd-detect-virt --container >/dev/null 2>&1; then
          INSTANCE_TYPE="Container"
        else
          INSTANCE_TYPE="VM / virtual machine"
        fi
        ;;
    esac
    INSTANCE_PLATFORM="$virt"
  else
    rc=$?
    if [ "$rc" -eq 1 ] && [ "$virt" = none ]; then
      INSTANCE_TYPE="Bare metal"
    elif [ -e /.dockerenv ]; then
      INSTANCE_TYPE="Container"
      INSTANCE_PLATFORM="Docker"
    elif [ -e /run/.containerenv ]; then
      INSTANCE_TYPE="Container"
      INSTANCE_PLATFORM="Podman"
    fi
  fi
  case "$INSTANCE_TYPE" in
    'Bare metal'|'VM / virtual machine')
      vendor="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)"
      model="$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
      case "$vendor" in ''|'To Be Filled By O.E.M.'|'Default string') vendor='' ;; esac
      case "$model" in ''|'To Be Filled By O.E.M.'|'Default string') model='' ;; esac
      if [ "$virt" = none ]; then virt=''; fi
      if [ -n "$vendor$model" ]; then
        INSTANCE_PLATFORM="${vendor}${vendor:+ }${model}${virt:+ / $virt}"
      fi
      ;;
  esac
}

banner() {
  local mem_total disk_free skip_list="" mod_list="" name
  local mode="APPLY" mode_col="$C_OK" mode_badge="$C_BADGE_OK"
  local host_str platform_str cpus plan_str
  mem_total="$(awk '/MemTotal/ {printf "%.1f GiB", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo unknown)"
  disk_free="$(df -Ph / 2>/dev/null | awk 'NR==2 {print $4 " free / " $2}' || echo unknown)"
  cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo '?')"
  host_str="$(host_name)"
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    mode="DRY-RUN"
    mode_col="$C_INFO"
    mode_badge="$C_BADGE_INFO"
  elif is_verify_only; then
    mode="AUDIT"
    mode_col="$C_INFO"
    mode_badge="$C_BADGE_INFO"
  fi
  detect_instance
  if [ -n "$INSTANCE_PLATFORM" ] && [ "$INSTANCE_PLATFORM" != "Unknown" ] && [ "$INSTANCE_PLATFORM" != "$INSTANCE_TYPE" ]; then
    platform_str="${INSTANCE_TYPE} (${INSTANCE_PLATFORM})"
  else
    platform_str="${INSTANCE_TYPE}"
  fi

  for name in ${SKIPPED[@]+"${SKIPPED[@]}"}; do
    skip_list="${skip_list}${skip_list:+, }$name"
  done

  local sep=" | "
  [ "$USE_UNICODE" -eq 1 ] && sep=" · "
  local -a mods=()
  [ "$OPT_SSH_KEY_ONLY" -eq 1 ] && mods+=("ssh-key-only")
  [ "$OPT_LOCAL" -eq 1 ] && mods+=("local-lan-ssh")
  if [ -n "$OPT_LOCKDOWN_INTERFACES" ]; then
    mods+=("lockdown=${OPT_LOCKDOWN_INTERFACES} (ssh=${OPT_SSH_ALLOW})")
  fi
  [ -n "$OPT_AUTO_REBOOT" ] && mods+=("auto-reboot=${OPT_AUTO_REBOOT}")
  [ "$OPT_RESET_FIREWALL" -eq 1 ] && mods+=("reset-firewall")
  [ "$OPT_REMOVE_SNAPD" -eq 1 ] && mods+=("remove-snapd")
  for name in ${mods[@]+"${mods[@]}"}; do
    mod_list="${mod_list}${mod_list:+$sep}$name"
  done

  if [ "$USE_UNICODE" -eq 1 ]; then
    local inner=$(( TERM_COLS - 4 ))
    local content_w=$(( inner - 4 ))
    local badge_text=" ${mode} "
    [ -n "$mode_badge" ] || badge_text="[${mode}]"
    local badge_w
    badge_w="$(dwidth "$badge_text")"

    local title_plain="${SCRIPT_NAME}" ver_plain="v${SCRIPT_VERSION}"
    local title_w ver_w left_w max_left gap rule_top
    title_w="$(dwidth "$title_plain")"
    ver_w="$(dwidth "$ver_plain")"
    left_w=$(( title_w + 2 + ver_w ))
    max_left=$(( content_w - badge_w - 1 ))
    rule_top="$(repeat_str "─" "$inner")"

    ui ""
    printf '  %b╭%s╮%b\n' "$C_RULE" "$rule_top" "$NC" >&3
    if [ "$left_w" -le "$max_left" ]; then
      gap=$(( content_w - left_w - badge_w ))
      printf '  %b│%b  %b%s%b  %b%s%b%*s%b%s%b  %b│%b\n' \
        "$C_RULE" "$NC" \
        "$C_TITLE" "$title_plain" "$NC" \
        "$C_MUTED" "$ver_plain" "$NC" \
        "$gap" "" \
        "$mode_badge" "$badge_text" "$NC" \
        "$C_RULE" "$NC" >&3
    else
      local left_fit
      left_fit="$(truncate_text "${title_plain} ${ver_plain}" "$max_left")"
      gap=$(( content_w - $(dwidth "$left_fit") - badge_w ))
      [ "$gap" -ge 1 ] || gap=1
      printf '  %b│%b  %b%s%b%*s%b%s%b  %b│%b\n' \
        "$C_RULE" "$NC" \
        "$C_TITLE" "$left_fit" "$NC" \
        "$gap" "" \
        "$mode_badge" "$badge_text" "$NC" \
        "$C_RULE" "$NC" >&3
    fi

    local sub_plain="${host_str} · ${OS_PRETTY}"
    local sub_fit sub_pad
    sub_fit="$(truncate_text "$sub_plain" "$content_w")"
    sub_pad=$(( content_w - $(dwidth "$sub_fit") ))
    [ "$sub_pad" -ge 0 ] || sub_pad=0
    printf '  %b│%b  %b%s%b%*s  %b│%b\n' \
      "$C_RULE" "$NC" \
      "$C_ACCENT" "$sub_fit" "$NC" \
      "$sub_pad" "" \
      "$C_RULE" "$NC" >&3
    printf '  %b╰%s╯%b\n' "$C_RULE" "$rule_top" "$NC" >&3

    local ssh_ports_str="${SSH_LISTEN_PORTS:-$OPT_SSH_PORT}"
    ssh_ports_str="${ssh_ports_str//$'\n'/, }"
    log "[info] Host: ${host_str} | ${OS_PRETTY} | ${platform_str}"
    ui_section "Overview" "$C_ACCENT"
    kv "Instance" "$platform_str"
    kv "Hardware" "kernel $(uname -r) · ${ARCH} · ${mem_total} RAM · ${cpus} CPUs"
    kv "Storage" "$disk_free"
    plan_str="${#TO_RUN[@]} of ${#COMPONENTS[@]} components · account ${OPT_USERNAME} · SSH ${ssh_ports_str} · tz ${OPT_TIMEZONE}"
    [ -n "$OPT_HOSTNAME" ] && plan_str="${plan_str} · host ${OPT_HOSTNAME}"
    kv "Plan" "$plan_str"
    if [ -n "$mod_list" ]; then
      kv "Options" "$mod_list" "$C_INFO"
    fi
    if [ -n "$skip_list" ]; then
      kv "Skipped" "$skip_list" "$C_MUTED"
    fi
    kv_raw "Log" "${LOG_FILE:-$LOG_HINT}" "$C_MUTED"
  else
    local ssh_ports_str="${SSH_LISTEN_PORTS:-$OPT_SSH_PORT}"
    ssh_ports_str="${ssh_ports_str//$'\n'/, }"
    ui "${BOLD}${SCRIPT_NAME} v${SCRIPT_VERSION}${NC} ${mode_col}[${mode}]${NC}"
    kv "Host" "${host_str} | ${OS_PRETTY} | ${platform_str}"
    kv "System" "kernel $(uname -r) | ${ARCH} | ${mem_total} RAM | ${cpus} CPUs | ${disk_free}"
    plan_str="${#TO_RUN[@]}/${#COMPONENTS[@]} components | account=${OPT_USERNAME} | ssh=${ssh_ports_str} | tz=${OPT_TIMEZONE}"
    [ -n "$OPT_HOSTNAME" ] && plan_str="${plan_str} | host=${OPT_HOSTNAME}"
    kv "Plan" "$plan_str"
    if [ -n "$mod_list" ]; then
      kv "Options" "$mod_list" "$C_INFO"
    fi
    if [ -n "$skip_list" ]; then
      kv "Skipped" "$skip_list" "$C_MUTED"
    fi
    kv_raw "Log" "${LOG_FILE:-$LOG_HINT}" "$C_MUTED"
  fi
}

fmt_secs() {
  local s="$1"
  if [ "$s" -ge 60 ]; then
    printf '%dm %02ds' $((s / 60)) $((s % 60))
  else
    printf '%ds' "$s"
  fi
}

summary() {
  local elapsed=$((SECONDS - START_TIME)) status_label="COMPLETE" status_glyph="✔" col="$C_OK" skip_list="" item
  local warn_str
  warn_str="$(pluralize "${#WARNINGS[@]}" warning)"
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    status_label="PREVIEW"
    status_glyph="○"
    col="$C_INFO"
  elif [ "${#WARNINGS[@]}" -gt 0 ]; then
    status_glyph="!"
    col="$C_WARN"
  fi

  if [ "$OPT_VERBOSE" -eq 0 ]; then
    render_warnings
  fi

  ui_section "Summary" "$col"
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    if [ "$USE_UNICODE" -eq 1 ]; then
      kv "Status" "${status_glyph} ${status_label} · ${STEP_DONE_COUNT} planned, ${STEP_SKIP_COUNT} auto-skipped, ${warn_str} · $(fmt_secs "$elapsed")" "${col}${BOLD}"
      kv "Changes" "None (dry-run — no system changes were applied)" "$C_INFO"
    else
      kv "Status" "${status_label} (${STEP_DONE_COUNT} planned, ${STEP_SKIP_COUNT} auto-skipped, ${warn_str}) in $(fmt_secs "$elapsed")" "$col"
      kv "Changes" "None (dry-run)" "$C_INFO"
    fi
  else
    if [ "$USE_UNICODE" -eq 1 ]; then
      kv "Status" "${status_glyph} ${status_label} · ${STEP_DONE_COUNT} done, ${STEP_SKIP_COUNT} skipped, ${warn_str} · $(fmt_secs "$elapsed")" "${col}${BOLD}"
      if is_verify_only; then
        kv "Changes" "None (read-only compliance & drift verification)" "$C_INFO"
      fi
    else
      kv "Status" "${status_label} ($(pluralize "$STEP_TOTAL" step): ${STEP_DONE_COUNT} done, ${STEP_SKIP_COUNT} skipped, ${warn_str}) in $(fmt_secs "$elapsed")" "$col"
      if is_verify_only; then
        kv "Changes" "None (read-only verification)" "$C_INFO"
      fi
    fi
  fi
  for item in ${SKIPPED[@]+"${SKIPPED[@]}"}; do
    skip_list="${skip_list}${skip_list:+, }$item"
  done
  if [ -n "$skip_list" ]; then
    kv "Excluded" "$skip_list" "$C_MUTED"
  fi
  if [ "$OPT_DRY_RUN" -eq 0 ] && [ -n "$PUBLIC_IP" ]; then
    kv_raw "SSH" "ssh -p ${OPT_SSH_PORT} ${OPT_USERNAME}@${PUBLIC_IP}" "$C_INFO"
    if is_private_ip "$PUBLIC_IP"; then
      if [ "$USE_UNICODE" -eq 1 ]; then
        kv_note "Private address — reachable from this network only"
      else
        kv_note "Private address - reachable from this network only"
      fi
    fi
    if [ -n "$OPT_LOCKDOWN_INTERFACES" ] && [ "$OPT_SSH_ALLOW" = "none" ]; then
      kv_note "Public SSH is blocked by ingress lockdown (--ssh-allow=none)" "$C_WARN"
    fi
  fi
  if [ "$OPT_DRY_RUN" -eq 0 ] && [ -f /var/run/reboot-required ]; then
    kv "Reboot" "Recommended (/var/run/reboot-required is present)" "$C_WARN"
  fi
  kv_raw "Log" "${LOG_FILE:-$LOG_HINT}" "$C_MUTED"
  if [ "$TTY" -eq 1 ]; then ui ""; fi
  log "RESULT: success steps=${STEP_TOTAL} done=${STEP_DONE_COUNT} skipped=${STEP_SKIP_COUNT} warnings=${#WARNINGS[@]} elapsed=${elapsed}s"
}

is_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local octet
  local -a octets
  IFS=. read -r -a octets <<<"$1"
  for octet in "${octets[@]}"; do
    [[ "$octet" = 0 || "$octet" != 0* ]] && [ "$((10#$octet))" -le 255 ] || return 1
  done
}

meta_get() {
  local out
  out="$(curl -4fsS --noproxy '*' --connect-timeout 1 --max-time 2 "$@" 2>/dev/null | tr -d '[:space:]' || true)"
  is_ipv4 "$out" && printf '%s' "$out"
  return 0
}

detect_public_ip() {
  local ip="" route_ip="" token="" imds_rc=0

  route_ip="$(ip -4 route get 1.1.1.1 2>/dev/null \
    | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}' || true)"
  if ! is_ipv4 "$route_ip"; then
    route_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi

  # When the host's outbound route already uses a public IPv4, return immediately
  # without probing link-local cloud metadata endpoints.
  if is_ipv4 "$route_ip" && ! is_private_ip "$route_ip"; then
    printf '%s' "$route_ip"
    return 0
  fi

  # Only probe 169.254.169.254 on non-container NATed hosts, and abort further
  # probes immediately if the metadata address fails to connect or times out.
  if ! in_container && have curl; then
    token="$(curl -4fsS --noproxy '*' --connect-timeout 1 --max-time 2 -X PUT \
      -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
      http://169.254.169.254/latest/api/token 2>/dev/null)" || imds_rc=$?
    if [ "$imds_rc" -ne 7 ] && [ "$imds_rc" -ne 28 ]; then
      if [ -n "$token" ]; then
        ip="$(meta_get -H "X-aws-ec2-metadata-token: $token" \
          http://169.254.169.254/latest/meta-data/public-ipv4)"
      fi
      [ -n "$ip" ] || ip="$(meta_get http://169.254.169.254/latest/meta-data/public-ipv4)"
      [ -n "$ip" ] || ip="$(meta_get -H 'Metadata-Flavor: Google' \
        http://169.254.169.254/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip)"
      [ -n "$ip" ] || ip="$(meta_get -H 'Metadata: true' \
        'http://169.254.169.254/metadata/instance/network/interface/0/ipv4/ipAddress/0/publicIpAddress?api-version=2021-02-01&format=text')"
      [ -n "$ip" ] || ip="$(meta_get http://169.254.169.254/hetzner/v1/metadata/public-ipv4)"
      [ -n "$ip" ] || ip="$(meta_get http://169.254.169.254/metadata/v1/interfaces/public/0/ipv4/address)"
    fi
  fi

  [ -n "$ip" ] || ip="$route_ip"
  is_ipv4 "$ip" && printf '%s' "$ip"
  return 0
}

is_private_ip() {
  case "$1" in
    10.*|192.168.*|127.*|169.254.*) return 0 ;;
    172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
    *) return 1 ;;
  esac
}

# =============================================================================
# Component 1: update - Refresh apt indexes and apply upgrades
# =============================================================================
configure_timezone() {
  [ -n "$OPT_TIMEZONE" ] && [ "$OPT_TIMEZONE" != "keep" ] || return 0

  local current
  current="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  if [ "$current" = "$OPT_TIMEZONE" ]; then
    detail "Timezone already $OPT_TIMEZONE"
  elif [ ! -f "/usr/share/zoneinfo/$OPT_TIMEZONE" ]; then
    detail "No zoneinfo on this image; leaving the timezone as ${current:-unknown}"
  elif run timedatectl set-timezone "$OPT_TIMEZONE"; then
    ok "Timezone set to $OPT_TIMEZONE"
  else
    warn "Could not set the timezone to $OPT_TIMEZONE."
  fi
  return 0
}

configure_hostname() {
  [ -n "$OPT_HOSTNAME" ] || return 0
  local hosts_file="${HOSTS_FILE:-/etc/hosts}"
  local short_host="${OPT_HOSTNAME%%.*}"
  local hosts_names="$OPT_HOSTNAME"
  if [ "$short_host" != "$OPT_HOSTNAME" ]; then
    hosts_names="${OPT_HOSTNAME} ${short_host}"
  fi

  if [ "$OPT_HOSTNAME" = "$(host_name)" ]; then
    detail "Hostname already $OPT_HOSTNAME"
  elif [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would set hostname to $OPT_HOSTNAME"
  else
    if ! run hostnamectl set-hostname "$OPT_HOSTNAME"; then
      run hostname "$OPT_HOSTNAME" || true
      write_file /etc/hostname 0644 "$OPT_HOSTNAME" || true
    fi
    ok "Hostname set to $OPT_HOSTNAME"
    if in_container; then
      detail "In a container the host may reset the hostname on restart"
    fi
  fi

  if ! awk -v host="$OPT_HOSTNAME" -v short="$short_host" '
    /^[ \t]*#/ { next }
    $1 == "127.0.1.1" {
      for (i = 2; i <= NF; i++) {
        if ($i == host) has_host = 1
        if ($i == short) has_short = 1
      }
      lines++
    }
    END { exit(lines == 1 && has_host && has_short ? 0 : 1) }
  ' "$hosts_file" 2>/dev/null; then
    if [ "$OPT_DRY_RUN" -eq 1 ]; then
      detail "Would set 127.0.1.1 $hosts_names in $hosts_file"
    elif [ -L "$hosts_file" ]; then
      warn "Refusing to modify symlinked $hosts_file."
    elif [ -w "$hosts_file" ]; then
      local updated_hosts
      updated_hosts="$(awk -v entry="127.0.1.1\t${hosts_names}" '
        $1 == "127.0.1.1" {
          if (!replaced) { print entry; replaced = 1 }
          next
        }
        { print }
        END { if (!replaced) print entry }
      ' "$hosts_file" 2>/dev/null)" \
        && printf '%s\n' "$updated_hosts" >"$hosts_file" \
        || warn "Could not update $hosts_file for $OPT_HOSTNAME."
    else
      warn "$hosts_file is not writable; skipped adding $OPT_HOSTNAME."
    fi
  fi
  return 0
}

fn_update() {
  step "System update"

  configure_timezone
  configure_hostname

  apt_ensure_lists || die "apt-get update failed. Check network and mirror configuration."

  local upgrade_opts=("${APT_OPTS[@]}" --with-new-pkgs --no-remove)
  local pending
  pending="$(apt-get -s upgrade "${upgrade_opts[@]}" 2>/dev/null | grep -c '^Inst ' || true)"
  if [ "${pending:-0}" -gt 0 ]; then
    detail "$pending package(s) to upgrade"
  fi

  run_spin "Upgrading packages (this can take several minutes)" \
    retry apt-get upgrade "${upgrade_opts[@]}" \
    || die "Package upgrade failed."

  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would upgrade ${pending:-0} pending package(s)"
  elif [ "${pending:-0}" -gt 0 ]; then
    ok "System packages upgraded"
  else
    ok "System already up to date"
  fi

  if [ -f /var/run/reboot-required ]; then
    warn "A reboot is required to finish applying kernel or library updates."
  fi
}

# =============================================================================
# Component 2: base - Install base utilities
# =============================================================================
fn_base() {
  step "Base packages"

  apt_ensure_lists || die "apt-get update failed. Check network and mirror configuration."

  local dns_pkg="bind9-dnsutils"
  if have apt-cache \
      && ! apt-cache show bind9-dnsutils >/dev/null 2>&1 \
      && apt-cache show dnsutils >/dev/null 2>&1; then
    dns_pkg="dnsutils"
  fi

  local pkgs=(
    ca-certificates curl wget gnupg lsb-release
    git unzip tar jq
    iproute2 net-tools "$dns_pkg" psmisc
    sudo
    htop rsync
  )
  if is_enabled ssh; then pkgs+=(openssh-server openssh-client); fi
  if is_enabled firewall; then pkgs+=(ufw); fi

  apt_install "base packages (${#pkgs[@]})" "${pkgs[@]}" || die "Failed to install base packages."
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would ensure ${#pkgs[@]} base packages are installed"
  else
    ok "Base packages installed"
  fi
}

# =============================================================================
# Component 3: ssh - Create login account and configure SSH
# =============================================================================
ssh_resolve_home() {
  resolve_user_home
  [ -n "$SSH_USER_HOME" ] || die "Could not resolve the home directory of '$OPT_USERNAME'."
}

ssh_create_user() {
  if [ "$OPT_USERNAME" = "root" ]; then
    ssh_resolve_home
    return 0
  fi

  if id -u "$OPT_USERNAME" >/dev/null 2>&1; then
    ok "User '$OPT_USERNAME' already exists"
  else
    run useradd --create-home --shell /bin/bash "$OPT_USERNAME" \
      || die "Failed to create user '$OPT_USERNAME'."
    ok "Created user '$OPT_USERNAME'"
  fi

  run usermod -aG sudo "$OPT_USERNAME" || true
  local sudoers="/etc/sudoers.d/90-${OPT_USERNAME}-init"
  write_file "$sudoers" 0440 "$OPT_USERNAME ALL=(ALL:ALL) NOPASSWD:ALL" || true
  if [ "$OPT_DRY_RUN" -eq 0 ] && [ -f "$sudoers" ]; then
    if have visudo; then
      if ! call_logged visudo -cf "$sudoers"; then
        run rm -f "$sudoers"
        die "The generated sudoers file was rejected by visudo and has been removed."
      fi
    else
      warn "visudo is unavailable, so the sudoers drop-in could not be validated."
    fi
  fi
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would configure passwordless sudo for '$OPT_USERNAME'"
  else
    ok "Passwordless sudo configured for '$OPT_USERNAME'"
  fi

  ssh_resolve_home
}

ssh_install_pubkey() {
  local pubkey="$1"
  local dir="$SSH_USER_HOME/.ssh"
  local file="$dir/authorized_keys"

  [ ! -L "$dir" ] && [ ! -L "$file" ] || die "Refusing to change symlinked SSH key paths."

  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would install public key into $file"
    return 0
  fi

  local user_group="" is_root=0
  if [ "$(id -u)" -eq 0 ] && [ "${OSTYPE:-}" != "msys" ] && [ "${OSTYPE:-}" != "cygwin" ]; then
    is_root=1
    user_group="$(id -gn "$OPT_USERNAME")"
  fi
  mkdir -p "$dir"
  chmod 700 "$dir"
  if [ "$is_root" -eq 1 ]; then
    chown "$OPT_USERNAME:$user_group" "$dir"
  fi

  local key_type="" key_blob="" has_opts=0
  if [[ "$pubkey" =~ $SSH_PUBKEY_RE ]]; then
    [ -n "${BASH_REMATCH[1]:-}" ] && has_opts=1
    read -r key_type key_blob _ <<<"${BASH_REMATCH[5]}"
  else
    read -r key_type key_blob _ <<<"$pubkey"
  fi

  local tmp stub_disabled=0 already_present=0
  tmp="$(mktemp "${dir}/.authorized_keys.tmp.XXXXXX")" || die "Could not stage $file"
  WRITE_STAGING_FILE="$tmp"
  chmod 600 "$tmp" || { rm -f -- "$tmp"; WRITE_STAGING_FILE=""; die "Could not secure $file"; }
  if [ "$is_root" -eq 1 ]; then
    chown "$OPT_USERNAME:$user_group" "$tmp" || { rm -f -- "$tmp"; WRITE_STAGING_FILE=""; die "Could not set owner on $file"; }
  fi

  if [ -f "$file" ]; then
    if [ -s "$file" ]; then
      # Neutralise cloud-init forced-exit root lockout stubs that match the
      # exact key being explicitly authorised, so sshd does not stop on the
      # earlier forced-command entry.
      if [ -n "$key_type" ] && [ -n "$key_blob" ] \
          && grep -Eq "$SSH_CLOUDINIT_STUB_RE" "$file" 2>/dev/null; then
        local line
        while IFS= read -r line || [ -n "$line" ]; do
          if [[ "$line" != \#* ]] && [[ "$line" =~ $SSH_CLOUDINIT_STUB_RE ]] \
              && [[ "$line" == *"$key_type $key_blob"* ]]; then
            printf '# disabled cloud-init login block by ubuntu-setup.sh: %s\n' "$line" >>"$tmp"
            stub_disabled=1
          else
            printf '%s\n' "$line" >>"$tmp"
          fi
        done <"$file"
      else
        cat "$file" >"$tmp"
      fi
    fi

    if grep -qxF "$pubkey" "$tmp" 2>/dev/null; then
      already_present=1
    elif [ "$has_opts" -eq 0 ] && [ -n "$key_type" ] && [ -n "$key_blob" ] \
        && awk -v kt="$key_type" -v kb="$key_blob" '
          /^[ \t]*(#|$)/ { next }
          $1 == kt && $2 == kb { found = 1; exit }
          END { exit(found ? 0 : 1) }
        ' "$tmp" 2>/dev/null; then
      already_present=1
    fi
  fi

  if [ "$already_present" -eq 1 ] && [ "$stub_disabled" -eq 0 ] && [ -f "$file" ]; then
    rm -f -- "$tmp"
    WRITE_STAGING_FILE=""
    chmod 600 "$file"
    if [ "$is_root" -eq 1 ]; then
      chown "$OPT_USERNAME:$user_group" "$file"
    fi
    detail "Public key already present in authorized_keys"
    return 0
  fi

  if [ "$already_present" -eq 0 ]; then
    if [ -s "$tmp" ] && [ -n "$(tail -c 1 "$tmp")" ]; then
      printf '\n' >>"$tmp"
    fi
    printf '%s\n' "$pubkey" >>"$tmp"
  fi

  if ! mv -f -- "$tmp" "$file"; then
    rm -f -- "$tmp"
    WRITE_STAGING_FILE=""
    die "Could not update $file"
  fi
  WRITE_STAGING_FILE=""
  if [ "$stub_disabled" -eq 1 ]; then
    detail "Disabled matching cloud-init forced-command login block in $file"
  fi
}

ssh_setup_keys() {
  local existing
  existing="$(ssh_count_keys)"

  if [ -n "$OPT_PUBKEY" ]; then
    if [ "$OPT_DRY_RUN" -eq 1 ] && [ "$PUBKEY_MODE" = "url" ]; then
      SSH_KEY_SOURCE="provided"
      detail "Would fetch and install public key(s) from $PUBKEY_TARGET into $(ssh_authorized_keys_path)"
      return 0
    fi
    local -a keys_to_install=()
    if [ "${#RESOLVED_PUBKEYS[@]}" -gt 0 ]; then
      keys_to_install=("${RESOLVED_PUBKEYS[@]}")
    else
      keys_to_install=("$OPT_PUBKEY")
    fi
    local k
    for k in "${keys_to_install[@]}"; do
      ssh_install_pubkey "$k"
    done
    SSH_KEY_SOURCE="provided"
    if [ "$OPT_DRY_RUN" -eq 1 ]; then
      detail "Would install $(pluralize "${#keys_to_install[@]}" "supplied public key") for '$OPT_USERNAME'"
    elif [ "${#keys_to_install[@]}" -eq 1 ]; then
      ok "Installed the supplied public key for '$OPT_USERNAME'"
    else
      ok "Installed ${#keys_to_install[@]} supplied public keys for '$OPT_USERNAME'"
    fi
    return 0
  fi

  if [ "$existing" -gt 0 ]; then
    SSH_KEY_SOURCE="existing"
    ok "'$OPT_USERNAME' already has $existing authorized key(s); keeping them"
    return 0
  fi

  SSH_KEY_SOURCE="none"
  detail "No authorized keys for '$OPT_USERNAME' and no --pubkey given; leaving authentication as it is"
  return 0
}

ssh_neutralise_conflicts() {
  local ours="$1"
  local f
  for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
    [ -f "$f" ] || continue
    [ "$f" = "$ours" ] && continue
    if grep -qiE '^[[:space:]]*(port([[:space:]]+|=)|listenaddress([[:space:]]+|=)(\[[^]]+\]|[^[:space:]:]+):[0-9]+([[:space:]]|$))' "$f" 2>/dev/null; then
      backup_file "$f"
      run sed -i -E \
        -e 's~^[[:space:]]*([Pp][Oo][Rr][Tt]([[:space:]]+|=))~# disabled by ubuntu-setup.sh: \1~' \
        -e 's~^([[:space:]]*[Ll][Ii][Ss][Tt][Ee][Nn][Aa][Dd][Dd][Rr][Ee][Ss][Ss]([[:space:]]+|=))\[([^]]+)\]:[0-9]+([[:space:]]|$)~\1\3\4~' \
        -e 's~^([[:space:]]*[Ll][Ii][Ss][Tt][Ee][Nn][Aa][Dd][Dd][Rr][Ee][Ss][Ss]([[:space:]]+|=))([^[:space:]:]+):[0-9]+([[:space:]]|$)~\1\3\4~' \
        "$f"
      detail "Neutralised overlapping directives in $f"
    fi
  done
}

ssh_ensure_include() {
  local main=/etc/ssh/sshd_config
  if [ ! -f "$main" ]; then
    warn "/etc/ssh/sshd_config is missing; is openssh-server installed?"
    return 0
  fi
  if [ ! -r "$main" ] && [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Cannot inspect $main without root privileges (dry-run)"
    return 0
  fi
  local inc_state=0
  inc_state="$(awk '
    BEGIN { seen_top = 0; seen_other = 0; seen_match = 0; bad = 0 }
    /^[ \t]*(#|$)/ { next }
    {
      has_inc = 0
      if (tolower($1) == "include") {
        for (i = 2; i <= NF; i++) {
          if ($i ~ /^#/) break
          if ($i == "/etc/ssh/sshd_config.d/*.conf") has_inc = 1
        }
      }
      if (has_inc) {
        if (!seen_other && !seen_match && !seen_top) {
          seen_top = 1
        } else {
          bad = 1
        }
        next
      }
      if (tolower($1) == "match") seen_match = 1
      seen_other = 1
    }
    END {
      if (seen_top && !bad) print "clean"
      else if (seen_top) print "keep_top"
      else print "prepend"
    }
  ' "$main" 2>/dev/null || echo prepend)"
  if [ "$inc_state" = "clean" ]; then
    return 0
  fi
  backup_file "$main"
  if [ "$OPT_DRY_RUN" -eq 0 ]; then
    local mode updated add_top=0
    if [ "$inc_state" = "keep_top" ]; then add_top=1; fi
    mode="$(stat -c %a "$main" 2>/dev/null || echo 644)"
    updated="$(awk -v add_top="$add_top" '
      BEGIN {
        if (!add_top) {
          print "Include /etc/ssh/sshd_config.d/*.conf"
          print ""
        }
        seen_top = 0; seen_other = 0; seen_match = 0
      }
      {
        raw = $0
        if (raw ~ /^[ \t]*(#|$)/) { print raw; next }
        has_inc = 0
        if (tolower($1) == "include") {
          for (i = 2; i <= NF; i++) {
            if ($i ~ /^#/) break
            if ($i == "/etc/ssh/sshd_config.d/*.conf") has_inc = 1
          }
        }
        if (has_inc) {
          if (add_top && !seen_other && !seen_match && !seen_top) {
            seen_top = 1
            print raw
          } else {
            line = raw
            sub(/^[ \t]+/, "", line)
            if (tolower(line) ~ /^include[ \t]+\/etc\/ssh\/sshd_config\.d\/\*\.conf([ \t]*#.*|[ \t]*)$/) {
              print "# disabled duplicate/misplaced Include by ubuntu-setup.sh: " raw
            } else {
              out = ""; comment = ""
              for (i = 2; i <= NF; i++) {
                if ($i ~ /^#/) {
                  for (j = i; j <= NF; j++) comment = (comment ? comment " " : "") $j
                  break
                }
                if ($i != "/etc/ssh/sshd_config.d/*.conf") out = (out ? out " " : "") $i
              }
              if (out != "") print "Include " out (comment ? " " comment : "")
              else print "# disabled duplicate/misplaced Include by ubuntu-setup.sh: " raw
            }
          }
          next
        }
        if (tolower($1) == "match") seen_match = 1
        seen_other = 1
        print raw
      }
    ' "$main")"
    write_file "$main" "0${mode#0}" "$updated" || true
  fi
  detail "Added the sshd_config.d Include directive"
}

ssh_apply_socket_port() {
  systemctl list-unit-files ssh.socket >/dev/null 2>&1 || return 0
  ssh_socket_managed || return 0

  local dir=/etc/systemd/system/ssh.socket.d
  local streams="" ep host has_wildcard=0 explicit_hosts=""
  streams="$(systemctl show ssh.socket -p Listen --value 2>/dev/null | awk '
    { for (i = 2; i <= NF; i++) if ($i == "(Stream)") print $(i - 1) }' || true)"

  if [ -z "$streams" ] && [ -f "$dir/10-port.conf" ]; then
    streams="$(awk -F= '/^[ \t]*ListenStream[ \t]*=/ {
      val = $2; gsub(/^[ \t]+|[ \t]+$/, "", val); if (val != "") print val
    }' "$dir/10-port.conf" 2>/dev/null || true)"
  fi

  while IFS= read -r ep; do
    [ -n "$ep" ] || continue
    case "$ep" in
      0.0.0.0:*|\[::\]:*|'*':*)
        has_wildcard=1
        ;;
      \[*\]:*)
        host="${ep%]:*}]"
        explicit_hosts="${explicit_hosts}${explicit_hosts:+$'\n'}${host}"
        ;;
      *:*)
        host="${ep%:*}"
        explicit_hosts="${explicit_hosts}${explicit_hosts:+$'\n'}${host}"
        ;;
      *)
        has_wildcard=1
        ;;
    esac
  done <<<"$streams"

  local listen_lines=""
  if [ "$has_wildcard" -eq 0 ] && [ -n "$explicit_hosts" ]; then
    while IFS= read -r host; do
      [ -n "$host" ] || continue
      listen_lines="${listen_lines}ListenStream=${host}:${OPT_SSH_PORT}"$'\n'
    done < <(printf '%s\n' "$explicit_hosts" | awk '!seen[$0]++')
    listen_lines="${listen_lines%$'\n'}"
  else
    listen_lines="ListenStream=${OPT_SSH_PORT}"
  fi

  local other
  for other in "$dir"/*.conf /run/systemd/system/ssh.socket.d/*.conf; do
    [ -f "$other" ] || continue
    [ "$other" = "$dir/10-port.conf" ] && continue
    if [[ "${other##*/}" > "10-port.conf" ]] && grep -qE '^[[:space:]]*ListenStream=' "$other" 2>/dev/null; then
      warn "ssh.socket drop-in $other sorts after 10-port.conf and sets ListenStream; it may override port $OPT_SSH_PORT."
    fi
  done

  local content
  content="$(printf '[Socket]\nListenStream=\n%s' "$listen_lines")"
  write_file "$dir/10-port.conf" 0644 "$content" || true
  run systemctl daemon-reload
  detail "ssh.socket configured to listen on port $OPT_SSH_PORT"
  return 0
}

ssh_restart() {
  local unit="ssh"
  systemctl list-unit-files ssh.service >/dev/null 2>&1 || unit="sshd"

  if ssh_socket_managed; then
    run systemctl restart ssh.socket || die "Could not restart ssh.socket."
    run systemctl restart "$unit" || die "Could not restart $unit."
  else
    run systemctl restart "$unit" || die "sshd failed to restart. Existing sessions stay open; fix the config before disconnecting."
  fi

  if [ "$OPT_DRY_RUN" -eq 0 ] && ! systemctl is-active --quiet "$unit" \
     && ! ssh_socket_managed; then
    die "sshd is not running after the restart. Do not close this session."
  fi
}

ssh_local_config() {
  local enabled="$1" user="$2"
  awk -v enabled="$enabled" -v user="$user" -v cidrs="$LOCAL_SSH_CIDRS" '
    function emit() {
      if (enabled != 1 || emitted) return
      print "# BEGIN setup.sh local SSH"
      print "Match User " user " Address " cidrs
      print "    PasswordAuthentication yes"
      print "    AuthenticationMethods publickey password"
      print "    PubkeyAuthentication yes"
      print "    PermitEmptyPasswords no"
      if (user == "root") print "    PermitRootLogin yes"
      print "Match all"
      print "# END setup.sh local SSH"
      emitted=1
    }
    $0 == "# BEGIN setup.sh local SSH" { if (inside) exit 65; inside=1; next }
    $0 == "# END setup.sh local SSH" { if (!inside) exit 65; inside=0; next }
    inside { next }
    tolower($1) == "match" { emit() }
    { print }
    END { if (inside) exit 65; emit() }
  '
}

ssh_configure() (
  local ours=/etc/ssh/sshd_config.d/00-server-init.conf
  local auth=/etc/ssh/sshd_config.d/00-server-init-auth.conf
  local main=/etc/ssh/sshd_config
  local socket_dir=/etc/systemd/system/ssh.socket.d
  local snapshot="" committed=0 restarting=0 had_socket_dir=0 ufw_rule_added=0
  local f i content err rc=0 restore_failed=0 main_mode
  local -a paths=()
  if [ "$OPT_SSH_PORT_SET" -eq 0 ]; then
    detail "Preserving existing SSH listening configuration"
  fi
  if [ "$OPT_DRY_RUN" -eq 0 ]; then
    mkdir -p /run/sshd
    if ! err="$(sshd -t 2>&1)"; then
      die "Existing sshd configuration is invalid; SSH was not changed: $err"
    fi
    if [ -d "$socket_dir" ]; then had_socket_dir=1; fi
    for f in /etc/ssh /etc/ssh/sshd_config.d "$socket_dir"; do
      [ ! -L "$f" ] || die "Refusing to modify symlinked SSH directory: $f"
    done
    paths=("$main" "$ours" "$auth" "$socket_dir/10-port.conf")
    for f in /etc/ssh/sshd_config.d/*.conf; do
      [ -f "$f" ] && [ "$f" != "$ours" ] && [ "$f" != "$auth" ] && paths+=("$f")
    done
    for f in "${paths[@]}"; do
      [ ! -L "$f" ] || die "Refusing to rewrite symlinked SSH configuration: $f"
    done
    snapshot="$(mktemp -d)"
    SSH_BACKUP_TRACK=1
    for i in "${!paths[@]}"; do
      f="${paths[$i]}"
      if [ -e "$f" ]; then cp -p "$f" "$snapshot/$i"; fi
    done
    trap '
      rc=$?
      trap - EXIT ERR INT TERM
      if [ "$committed" -eq 0 ]; then
        restore_failed=0
        for i in "${!paths[@]}"; do
          f="${paths[$i]}"
          if [ -e "$snapshot/$i" ]; then
            cp -p "$snapshot/$i" "$f" || restore_failed=1
          else
            rm -f "$f" || restore_failed=1
          fi
        done
        for f in ${SSH_ROLLBACK_BACKUPS[@]+"${SSH_ROLLBACK_BACKUPS[@]}"}; do
          rm -f -- "$f" 2>/dev/null || true
        done
        if [ "$had_socket_dir" -eq 0 ] && [ -d "$socket_dir" ]; then
          rmdir "$socket_dir" 2>/dev/null || true
        fi
        if [ "$ufw_rule_added" -eq 1 ] && have ufw; then
          call_logged ufw delete allow "${OPT_SSH_PORT}/tcp" || true
        fi
        if [ "$restore_failed" -eq 1 ]; then
          warn "SSH rollback was incomplete. Recovery copies are in $snapshot; keep this session open."
          exit 1
        fi
        if [ "$restarting" -eq 1 ]; then
          call_logged systemctl daemon-reload || true
          if ssh_socket_managed; then
            call_logged systemctl restart ssh.socket || true
          fi
          call_logged systemctl restart ssh || call_logged systemctl restart sshd || true
        fi
        warn "SSH configuration restored after failure. Keep this session open and verify access."
      fi
      rm -r -- "$snapshot"
      exit "$rc"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
  fi

  if [ "$OPT_SSH_PORT_SET" -eq 1 ] || [ "$OPT_SSH_KEY_ONLY" -eq 1 ]; then
    ssh_ensure_include
  fi
  if [ "$OPT_SSH_PORT_SET" -eq 1 ]; then
    ssh_neutralise_conflicts "$ours"
  fi

  if [ "$OPT_SSH_KEY_ONLY" -eq 1 ]; then
    write_file "$auth" 0644 '# Managed by ubuntu-setup.sh. Explicit --ssh-key-only policy.
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthenticationMethods publickey
PermitRootLogin prohibit-password' || true
  fi

  content="$(cat <<CONF
# Managed by ubuntu-setup.sh - do not edit by hand.
#
# Other Port directives were disabled to avoid accumulating old listeners.

Port $OPT_SSH_PORT
CONF
)"

  if [ "$OPT_SSH_PORT_SET" -eq 1 ]; then write_file "$ours" 0644 "$content" || true; fi

  if [ "$OPT_DRY_RUN" -eq 0 ]; then
    content="$(ssh_local_config "$LOCAL_ACCESS_ENABLED" "$OPT_USERNAME" <"$main")" \
      || die "Malformed managed local SSH block; refusing to change it."
    if ! printf '%s\n' "$content" | cmp -s - "$main"; then
      main_mode="$(stat -c %a "$main" 2>/dev/null || echo 644)"
      write_file "$main" "0${main_mode#0}" "$content" || true
    fi
    if ! err="$(sshd -t 2>&1)"; then die "Generated sshd configuration is invalid: $err"; fi
    if local_access_enabled; then
      ssh_validate_local_policy
    fi
    if [ "$OPT_SSH_KEY_ONLY" -eq 1 ]; then ssh_validate_key_policy; fi
    detail "sshd configuration validated"
  elif local_access_enabled; then
    detail "Would enable RFC1918 SSH password login for '$OPT_USERNAME'"
  fi

  if [ "$OPT_SSH_PORT_SET" -eq 1 ]; then
    if have ufw && ufw status 2>/dev/null | grep -qi '^Status: active'; then
      if ! ufw status 2>/dev/null | grep -qE "(^|[[:space:]])${OPT_SSH_PORT}/tcp[[:space:]]+ALLOW"; then
        run ufw allow "${OPT_SSH_PORT}/tcp" comment SSH \
          || die "Could not allow the new SSH port before restarting sshd."
        if [ "$OPT_DRY_RUN" -eq 0 ]; then ufw_rule_added=1; fi
      fi
    fi
    ssh_apply_socket_port
  fi
  if [ "$OPT_DRY_RUN" -eq 0 ]; then
    local changed=0
    for i in "${!paths[@]}"; do
      f="${paths[$i]}"
      if [ -e "$snapshot/$i" ]; then
        cmp -s "$snapshot/$i" "$f" || changed=1
      elif [ -e "$f" ]; then
        changed=1
      fi
    done
    if [ "$changed" -eq 0 ] && { systemctl is-active --quiet ssh || systemctl is-active --quiet sshd || systemctl is-active --quiet ssh.socket; }; then
      committed=1
      detail "SSH configuration unchanged; no restart needed"
      return 0
    fi
  fi
  restarting=1
  ssh_restart
  if [ "$OPT_DRY_RUN" -eq 0 ] && [ "$OPT_SSH_PORT_SET" -eq 1 ] && ssh_socket_managed; then
    local actual_listen
    actual_listen="$(systemctl show ssh.socket -p Listen --value 2>/dev/null || true)"
    if [ -n "$actual_listen" ] && ! grep -qE ":${OPT_SSH_PORT}([[:space:]]|$)" <<<"$actual_listen"; then
      die "ssh.socket is not listening on port $OPT_SSH_PORT after restart (Listen=$actual_listen); another drop-in may override 10-port.conf."
    fi
  fi
  committed=1
)

# Check sshd -T output for AllowUsers/DenyUsers/AllowGroups/DenyGroups rules
# that unconditionally exclude $1. When $3 is 1, fail fatally (triggering SSH
# rollback inside ssh_configure); otherwise emit a warning.
ssh_check_user_access_policy() {
  local target_user="$1" effective="$2" strict="${3:-0}"
  local line tok pat host_part matched=0 has_allow=0 msg=""

  while IFS= read -r line; do
    set -f
    # shellcheck disable=SC2086
    for tok in ${line#denyusers }; do
      [[ "$tok" == !* ]] && continue
      if [[ "$tok" == *@* ]]; then
        host_part="${tok#*@}"
        [ "$host_part" = "*" ] || continue
        pat="${tok%%@*}"
      else
        pat="$tok"
      fi
      # shellcheck disable=SC2053
      if [[ "$target_user" == $pat ]]; then
        msg="Existing SSH DenyUsers policy blocks '$target_user'."
        break 2
      fi
    done
    set +f
  done < <(grep -E '^denyusers ' <<<"$effective" || true)
  set +f

  if [ -z "$msg" ]; then
    while IFS= read -r line; do
      set -f
      # shellcheck disable=SC2086
      for tok in ${line#allowusers }; do
        has_allow=1
        [[ "$tok" == !* ]] && continue
        pat="${tok%%@*}"
        # shellcheck disable=SC2053
        if [[ "$target_user" == $pat ]]; then
          matched=1
        fi
      done
      set +f
    done < <(grep -E '^allowusers ' <<<"$effective" || true)
    set +f
    if [ "$has_allow" -eq 1 ] && [ "$matched" -eq 0 ]; then
      msg="Existing SSH AllowUsers policy excludes '$target_user'."
    fi
  fi

  local user_groups="" grp
  if [ -z "$msg" ] && id -Gn "$target_user" >/dev/null 2>&1; then
    user_groups="$(id -Gn "$target_user" 2>/dev/null || true)"
    if [ -n "$user_groups" ]; then
      while IFS= read -r line; do
        set -f
        # shellcheck disable=SC2086
        for tok in ${line#denygroups }; do
          [[ "$tok" == !* ]] && continue
          # shellcheck disable=SC2086
          for grp in $user_groups; do
            # shellcheck disable=SC2053
            if [[ "$grp" == $tok ]]; then
              msg="Existing SSH DenyGroups policy blocks '$target_user' (group '$grp')."
              break 3
            fi
          done
        done
        set +f
      done < <(grep -E '^denygroups ' <<<"$effective" || true)
      set +f

      if [ -z "$msg" ]; then
        has_allow=0
        matched=0
        while IFS= read -r line; do
          set -f
          # shellcheck disable=SC2086
          for tok in ${line#allowgroups }; do
            has_allow=1
            [[ "$tok" == !* ]] && continue
            # shellcheck disable=SC2086
            for grp in $user_groups; do
              # shellcheck disable=SC2053
              if [[ "$grp" == $tok ]]; then
                matched=1
              fi
            done
          done
          set +f
        done < <(grep -E '^allowgroups ' <<<"$effective" || true)
        set +f
        if [ "$has_allow" -eq 1 ] && [ "$matched" -eq 0 ]; then
          msg="Existing SSH AllowGroups policy excludes '$target_user'."
        fi
      fi
    fi
  fi

  if [ -n "$msg" ]; then
    if [ "$strict" -eq 1 ]; then
      die "$msg"
    else
      warn "$msg"
    fi
  fi
}

ssh_validate_key_policy() {
  local addr effective root_policy connection="${SSH_CONNECTION:-}"
  for addr in 198.51.100.1 10.0.0.1 2001:db8::1 ${connection%% *}; do
    effective="$(sshd -T -C "user=$OPT_USERNAME,addr=$addr,host=$addr" 2>&1)" \
      || die "Could not evaluate key-only SSH policy: $effective"
    grep -qx 'pubkeyauthentication yes' <<<"$effective" \
      && grep -qx 'passwordauthentication no' <<<"$effective" \
      && grep -qx 'kbdinteractiveauthentication no' <<<"$effective" \
      && grep -qx 'authenticationmethods publickey' <<<"$effective" \
      || die "Existing SSH configuration overrides the requested key-only policy for $addr."
    ssh_check_user_access_policy "$OPT_USERNAME" "$effective" 1
    root_policy="$(sshd -T -C "user=root,addr=$addr,host=$addr" 2>&1)" \
      || die "Could not evaluate root SSH policy."
    grep -qEx 'permitrootlogin (prohibit-password|without-password)' <<<"$root_policy" \
      && grep -qx 'pubkeyauthentication yes' <<<"$root_policy" \
      && grep -qx 'authenticationmethods publickey' <<<"$root_policy" \
      || die "Existing SSH configuration prevents root key access at $addr."
    ssh_check_user_access_policy "root" "$root_policy" 1
  done
}

ssh_validate_local_policy() {
  local addr effective
  for addr in 10.0.0.1 172.16.0.1 192.168.0.1; do
    effective="$(sshd -T -C "user=$OPT_USERNAME,addr=$addr,host=$addr" 2>&1)" \
      || die "Could not evaluate local SSH policy: $effective"
    if ! grep -qx 'passwordauthentication yes' <<<"$effective" \
       || ! grep -qx 'authenticationmethods publickey password' <<<"$effective" \
       || ! grep -qx 'pubkeyauthentication yes' <<<"$effective" \
       || ! grep -qx 'permitemptypasswords no' <<<"$effective"; then
      die "An existing Match rule overrides the LAN SSH exception for $addr."
    fi
    if [ "$OPT_USERNAME" = root ] && ! grep -qx 'permitrootlogin yes' <<<"$effective"; then
      die "An existing Match rule blocks root LAN SSH login."
    fi
    ssh_check_user_access_policy "$OPT_USERNAME" "$effective" 1
  done
}

# Keep previously installed managed ingress-lockdown and fail2ban configs in
# sync when --ssh-port changes on targeted reruns (e.g. --only=ssh,verify).
sync_managed_ssh_port() {
  local ingress_script=/usr/local/sbin/server-init-ingress
  if [ -z "$OPT_LOCKDOWN_INTERFACES" ] && [ -f "$ingress_script" ] \
      && grep -q 'Managed by ubuntu-setup.sh' "$ingress_script" 2>/dev/null; then
    local updated_ingress
    updated_ingress="$(awk -v p="$(printf 'PORTS=%q' "$OPT_SSH_PORT")" '
      /^PORTS=/ && !done { print p; done = 1; next }
      { print }
    ' "$ingress_script" 2>/dev/null || true)"
    if [ -n "$updated_ingress" ] && write_file "$ingress_script" 0755 "$updated_ingress"; then
      run systemctl reload-or-restart server-init-ingress.service \
        || die "Could not update persistent ingress guard for SSH port $OPT_SSH_PORT."
      run "$ingress_script" --check \
        || die "Updated ingress guard failed verification for SSH port $OPT_SSH_PORT."
      ok "Updated persistent ingress lockdown for SSH port $OPT_SSH_PORT"
    fi
  fi

  local f2b_jail=/etc/fail2ban/jail.d/90-server-init.local
  if ! is_enabled fail2ban && [ -f "$f2b_jail" ] \
      && grep -q '^# Managed by ubuntu-setup.sh' "$f2b_jail" 2>/dev/null; then
    local updated_jail
    updated_jail="$(awk -v p="port     = ${OPT_SSH_PORT}" '
      /^port[ \t]*=/ && !done { print p; done = 1; next }
      { print }
    ' "$f2b_jail" 2>/dev/null || true)"
    if [ -n "$updated_jail" ] && write_file "$f2b_jail" 0644 "$updated_jail"; then
      if systemctl is-active --quiet fail2ban; then
        run systemctl restart fail2ban || warn "Updated $f2b_jail to port $OPT_SSH_PORT, but fail2ban failed to restart."
      fi
      detail "Updated fail2ban SSH jail port to $OPT_SSH_PORT"
    fi
  fi
}

fn_ssh() {
  step "SSH access"
  if ! have sshd || ! have visudo; then
    apt_ensure_lists || die "Could not refresh SSH dependency indexes."
    apt_install "SSH and sudo" openssh-server openssh-client sudo || die "Could not install SSH dependencies."
  fi
  if [ -n "$OPT_PUBKEY" ] && [ "$OPT_DRY_RUN" -eq 0 ]; then
    if [ "$PUBKEY_MODE" = "url" ]; then
      detail "Fetching SSH public key(s) from $PUBKEY_TARGET"
      fetch_remote_pubkeys "$PUBKEY_TARGET"
    elif [ "${#RESOLVED_PUBKEYS[@]}" -eq 0 ]; then
      RESOLVED_PUBKEYS=("$OPT_PUBKEY")
    fi
    local k pubkey_check
    for k in "${RESOLVED_PUBKEYS[@]}"; do
      pubkey_check="$k"
      if [[ "$k" =~ $SSH_PUBKEY_RE ]]; then
        pubkey_check="${BASH_REMATCH[5]}"
      fi
      call_logged ssh-keygen -lf /dev/stdin <<<"$pubkey_check" \
        || die "A supplied public key failed cryptographic validation."
    done
  fi
  ssh_create_user
  ssh_setup_keys
  if [ -n "$RUN_STATE_DIR" ]; then
    FATAL_REPORTED_FILE="${RUN_STATE_DIR}/fatal"
    rm -f -- "$FATAL_REPORTED_FILE"
  fi
  ssh_configure
  FATAL_REPORTED_FILE=""

  if [ "$OPT_SSH_PORT_SET" -eq 1 ]; then
    SSH_LISTEN_PORTS="$OPT_SSH_PORT"
    SSH_GUARD_PORTS="$OPT_SSH_PORT"
    if [ "$OPT_DRY_RUN" -eq 0 ]; then
      if [ -n "$OPT_LOCKDOWN_INTERFACES" ]; then
        configure_ingress_guard
      else
        sync_managed_ssh_port
      fi
    fi
  fi

  local ssh_ports_str="${SSH_LISTEN_PORTS:-$OPT_SSH_PORT}"
  ssh_ports_str="${ssh_ports_str//$'\n'/, }"

  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would configure sshd on port(s) $ssh_ports_str for '$OPT_USERNAME'"
    return 0
  fi

  local pw_status=""
  if have passwd; then
    pw_status="$(passwd -S "$OPT_USERNAME" 2>/dev/null | awk '{print $2}' || true)"
  fi

  if local_access_enabled; then
    ok "sshd port(s) $ssh_ports_str: LAN password login enabled for '$OPT_USERNAME'"
    if [ "$pw_status" != P ]; then
      warn "'$OPT_USERNAME' needs an unlocked password: run 'sudo passwd $OPT_USERNAME'. No password was set or unlocked by setup."
    fi
  elif [ "$OPT_SSH_KEY_ONLY" -eq 1 ]; then
    ok "sshd listening on port(s) $ssh_ports_str (keys required; root keys permitted)"
  else
    ok "sshd listening on port(s) $ssh_ports_str (system authentication preserved)"
  fi

  if [ "$pw_status" = L ] && have sshd \
      && sshd -T -C "user=$OPT_USERNAME,addr=127.0.0.1,host=127.0.0.1" 2>/dev/null | grep -qx 'usepam no'; then
    warn "sshd has 'UsePAM no' while '$OPT_USERNAME' is locked in /etc/shadow; OpenSSH rejects even key login until UsePAM yes is enabled or a password is set."
  fi

  if [ "$OPT_SSH_KEY_ONLY" -eq 1 ]; then
    warn "SSH now requires keys; root key login remains available. Keep this session and provider console access until a new $OPT_USERNAME login works."
  fi

  if [ "$OPT_SSH_PORT_SET" -eq 1 ]; then
    warn "SSH now listens on port $OPT_SSH_PORT. Verify a new session works before closing this one."
  fi
}

# =============================================================================
# Component 4: firewall - Configure UFW and public-interface ingress lockdown
# =============================================================================
normalize_ssh_ip() {
  local addr="${1%%%*}"
  case "$addr" in
    ::[fF][fF][fF][fF]:*)
      local v4="${addr#::[fF][fF][fF][fF]:}"
      if is_ipv4 "$v4"; then
        addr="$v4"
      fi
      ;;
  esac
  printf '%s' "$addr"
}

lockdown_preflight() {
  local iface source cidr local_address local_iface allowed=0
  have ip || die "ip (iproute2) is required to inspect --lockdown-interface."
  for iface in ${OPT_LOCKDOWN_INTERFACES//,/ }; do
    ip link show dev "$iface" >/dev/null 2>&1 || die "Lockdown interface does not exist: $iface"
  done
  if [ -n "${SSH_CONNECTION:-}" ]; then
    source="$(normalize_ssh_ip "${SSH_CONNECTION%% *}")"
    local_address="$(awk '{print $3}' <<<"$SSH_CONNECTION")"
    local_address="$(normalize_ssh_ip "$local_address")"
    local_iface="$(ip -o address show | awk -v address="$local_address" '
      {split($4, a, "/"); if (a[1] == address) {split($2, device, "@"); print device[1]; exit}}')"
    if [ -n "$local_iface" ]; then
      case ",$OPT_LOCKDOWN_INTERFACES," in
        *,"$local_iface",*) ;;
        *) allowed=1 ;;
      esac
    fi
    if [ "$OPT_SSH_ALLOW" != none ]; then
      for cidr in ${OPT_SSH_ALLOW//,/ }; do
        if ipv4_in_cidr "$source" "$cidr"; then allowed=1; fi
      done
    fi
    [ "$allowed" -eq 1 ] || die "Current SSH source $source is not allowed by lockdown. Use a matching IPv4 allowlist, a verified private interface or the provider console."
  else
    warn "Lockdown cannot verify the current SSH source. Keep provider console access; only the configured IPv4 sources can open SSH sessions."
  fi
  detail "Public ingress lockdown: $OPT_LOCKDOWN_INTERFACES; SSH sources: $OPT_SSH_ALLOW"
}

configure_ingress_guard() {
  local script=/usr/local/sbin/server-init-ingress body unit
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would install persistent ingress lockdown before starting services"
    return 0
  fi
  if ! have iptables || ! have ip6tables || ! have iptables-restore || ! have ip6tables-restore; then
    apt_ensure_lists || die "Could not refresh ingress firewall dependencies."
    apt_install "ingress firewall" iptables || die "Could not install ingress firewall tools."
  fi
  local guard_ports_clean
  guard_ports_clean="$(printf '%s\n' "${SSH_GUARD_PORTS:-$OPT_SSH_PORT}" | sed '/^$/d' | paste -sd' ' -)"
  body="$(printf '#!/usr/bin/env bash\nset -euo pipefail\nINTERFACES=%q\nALLOW=%q\nPORTS=%q\n' \
    "$OPT_LOCKDOWN_INTERFACES" "$OPT_SSH_ALLOW" "${guard_ports_clean:-$OPT_SSH_PORT}")
$(cat <<'SCRIPT'
# Managed by ubuntu-setup.sh. --check verifies without altering live rules.
mode="${1:-apply}"
[[ "$mode" = apply || "$mode" = --check ]] || exit 64
unique_ifaces=()
for iface in ${INTERFACES//,/ }; do
  seen=0
  for u in ${unique_ifaces[@]+"${unique_ifaces[@]}"}; do
    [ "$u" = "$iface" ] && seen=1 && break
  done
  [ "$seen" -eq 0 ] && unique_ifaces+=("$iface")
done
rule() {
  expected=$((expected + 1))
  if [ "$mode" = --check ]; then
    "$tool" -w 10 -t mangle -C SERVER-INIT-IN "$@"
  else
    printf -- '-A SERVER-INIT-IN'
    printf ' %s' "$@"
    printf '\n'
  fi
}
rules() {
  local cidr port
  rule -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  rule -m conntrack --ctstate INVALID -j DROP
  if [ "$family" = 4 ]; then
    rule -p udp --sport 67 --dport 68 -j RETURN
    rule -p icmp -j RETURN
    if [ "$ALLOW" != none ]; then
      for cidr in ${ALLOW//,/ }; do
        for port in $PORTS; do
          rule -p tcp -s "$cidr" --dport "$port" -m addrtype --dst-type LOCAL -j RETURN
        done
      done
    fi
  else
    rule -p udp --sport 547 --dport 546 -j RETURN
    rule -p ipv6-icmp -j RETURN
  fi
  rule -j DROP
}
prerouting_exact() {
  local tool="$1" expected_n="${#unique_ifaces[@]}"
  local -a pr_rules=()
  local line idx total=0 iface
  while IFS= read -r line; do
    [[ "$line" == "-A PREROUTING "* ]] || continue
    pr_rules+=("$line")
    case "$line" in
      *" -j SERVER-INIT-IN") total=$((total + 1)) ;;
    esac
  done < <("$tool" -w 10 -t mangle -S PREROUTING 2>/dev/null || true)

  [ "$total" -eq "$expected_n" ] || return 1
  [ "${#pr_rules[@]}" -ge "$expected_n" ] || return 1
  for idx in "${!unique_ifaces[@]}"; do
    iface="${unique_ifaces[$idx]}"
    [ "${pr_rules[$idx]}" = "-A PREROUTING -i $iface -j SERVER-INIT-IN" ] || return 1
  done
  return 0
}
sync_prerouting() {
  local tool="$1" expected_n="${#unique_ifaces[@]}"
  local -a pr_rules=()
  local line idx
  prerouting_exact "$tool" && return 0
  # Insert desired jumps at position 1 before removing stale or lower jumps so
  # locked-down interfaces never experience an unprotected gap.
  for ((idx = expected_n - 1; idx >= 0; idx--)); do
    "$tool" -w 10 -t mangle -I PREROUTING 1 -i "${unique_ifaces[$idx]}" -j SERVER-INIT-IN
  done
  while IFS= read -r line; do
    [[ "$line" == "-A PREROUTING "* ]] || continue
    pr_rules+=("$line")
  done < <("$tool" -w 10 -t mangle -S PREROUTING)
  for ((idx = ${#pr_rules[@]} - 1; idx >= expected_n; idx--)); do
    case "${pr_rules[$idx]}" in
      *" -j SERVER-INIT-IN")
        "$tool" -w 10 -t mangle -D PREROUTING $((idx + 1))
        ;;
    esac
  done
}
apply_family() {
  local tool="$1" restore="$2" family="$3" expected=0 count
  if [ "$mode" = --check ]; then
    rules
    count="$("$tool" -w 10 -t mangle -S SERVER-INIT-IN | grep -c '^-A ')"
    [ "$count" -eq "$expected" ]
    prerouting_exact "$tool"
    return 0
  fi
  {
    printf '*mangle\n:SERVER-INIT-IN - [0:0]\n-F SERVER-INIT-IN\n'
    rules
    printf 'COMMIT\n'
  } | "$restore" --wait 10 --noflush
  sync_prerouting "$tool"
}
apply_family iptables iptables-restore 4
if [ -s /proc/net/if_inet6 ] || [ -d /proc/sys/net/ipv6 ]; then
  apply_family ip6tables ip6tables-restore 6
fi
SCRIPT
)"
  write_file "$script" 0755 "$body" || true
  unit="$(cat <<UNIT
[Unit]
Description=Block public service ingress before Docker destination translation
DefaultDependencies=no
After=local-fs.target systemd-modules-load.service
Before=network-pre.target docker.service ssh.service ssh.socket shutdown.target
Wants=network-pre.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$script
ExecReload=$script

[Install]
WantedBy=multi-user.target
RequiredBy=docker.service ssh.service ssh.socket
UNIT
)"
  write_file /etc/systemd/system/server-init-ingress.service 0644 "$unit" || true
  run systemctl daemon-reload
  run systemctl enable server-init-ingress.service || die "Could not enable ingress firewall persistence."
  run systemctl reload-or-restart server-init-ingress.service || die "Ingress lockdown failed; do not proceed with installation."
  run "$script" --check || die "Ingress lockdown rules did not verify."
  ok "Public interfaces restricted; only allowlisted IPv4 SSH, established replies and network control traffic permitted"
}

fn_firewall() {
  step "Firewall (UFW)"

  if [ "$OPT_RESET_FIREWALL" -eq 0 ] && has_container_workloads; then
    step_skip "Existing container host: firewall policy preserved"
    return 0
  fi

  if [ "$OPT_RESET_FIREWALL" -eq 0 ]; then
    if ! have ss; then
      apt_ensure_lists || true
      apt_install "iproute2" iproute2 || die "iproute2 (ss) is required to check existing listeners before enabling UFW."
    fi
    local listeners port protocol
    listeners="$(ss -H -lntu 2>/dev/null | awk '{print $1, $5}' || true)"
    while read -r protocol port; do
      [ -n "$port" ] || continue
      case "$port" in
        127.*|\[::1\]:*|\[::1%*\]:*|\[::1\]%*:*|::1:*|::1%*:*|\[::[fF][fF][fF][fF]:127.*\]:*|\[::[fF][fF][fF][fF]:127.*\]%*:*)
          continue
          ;;
      esac
      port="${port##*:}"
      case "$protocol:$port" in udp:68|udp:546|udp:123) continue ;; esac
      case "$port" in 22|"$OPT_SSH_PORT") continue ;; esac
      if printf '%s\n' "${SSH_GUARD_PORTS:-}" | grep -qx "$port"; then continue; fi
      step_skip "Existing service on port $port: firewall policy preserved"
      return 0
    done <<<"$listeners"
  fi

  if ! have ufw; then
    apt_ensure_lists || true
    apt_install "ufw" ufw || die "Could not install ufw."
  fi

  local ufw_fail="UFW could not apply its rules. If a host firewall guards this machine (a Proxmox container, say), re-run with --skip=firewall."

  if [ "$OPT_RESET_FIREWALL" -eq 1 ]; then
    run_sh "ufw --force reset" || die "$ufw_fail"
    if [ "$OPT_DRY_RUN" -eq 1 ]; then
      detail "Would reset existing UFW rules (--reset-firewall)"
    else
      warn "Existing UFW rules were wiped by --reset-firewall."
    fi
  fi

  if ! ufw status 2>/dev/null | grep -qi '^Status: active'; then
    run_sh "ufw default deny incoming" || die "$ufw_fail"
    run_sh "ufw default allow outgoing"
  fi

  local ssh_port cidr net iface ssh_rules_added=0
  for ssh_port in ${SSH_GUARD_PORTS:-$OPT_SSH_PORT}; do
    if [ -n "$OPT_LOCKDOWN_INTERFACES" ]; then
      if [ "$OPT_SSH_ALLOW" != none ]; then
        for cidr in ${OPT_SSH_ALLOW//,/ }; do
          run ufw allow from "$cidr" to any port "$ssh_port" proto tcp comment SSH || die "$ufw_fail"
          ssh_rules_added=$((ssh_rules_added + 1))
        done
      fi
      for net in /sys/class/net/*; do
        [ -d "$net" ] || continue
        iface="${net##*/}"
        [[ "$iface" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]*$ ]] || continue
        case "$iface" in
          lo|docker0|docker_gwbridge|veth*|br-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]|virbr*|cni*|flannel*|cali*|tunl*) continue ;;
        esac
        case ",$OPT_LOCKDOWN_INTERFACES," in
          *,"$iface",*) continue ;;
        esac
        run ufw allow in on "$iface" to any port "$ssh_port" proto tcp comment SSH || die "$ufw_fail"
        ssh_rules_added=$((ssh_rules_added + 1))
      done
    else
      run ufw allow "${ssh_port}/tcp" comment SSH || die "$ufw_fail"
      ssh_rules_added=$((ssh_rules_added + 1))
    fi
  done
  if [ "$ssh_rules_added" -gt 0 ]; then
    ok "Existing SSH listening ports allowed"
  else
    detail "No SSH allow rules added (--ssh-allow=none with no private interfaces)"
  fi

  run_sh "ufw --force enable" || die "$ufw_fail"
  FIREWALL_APPLIED=1
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would enable UFW"
  else
    ok "UFW enabled"
  fi

  if [ -n "$OPT_LOCKDOWN_INTERFACES" ]; then
    detail "Public container ports are blocked by the separate ingress guard"
  fi
}

# =============================================================================
# Component 5: fail2ban - Install and configure fail2ban for SSH
# =============================================================================
fn_fail2ban() {
  step "fail2ban"

  local -a f2b_pkgs=(fail2ban python3-systemd)
  if ! have nft && ! have iptables; then
    f2b_pkgs+=(nftables)
  fi
  apt_ensure_lists || die "apt-get update failed. Check network and mirror configuration."
  if ! apt_install "fail2ban" "${f2b_pkgs[@]}"; then
    if [ "$OS_BASE_ID" = "ubuntu" ] && have apt-cache && ! apt-cache show fail2ban >/dev/null 2>&1; then
      die "Could not install fail2ban (package not found; enable Ubuntu's 'universe' repository or re-run with --skip=fail2ban)."
    fi
    die "Could not install fail2ban."
  fi

  if [ -f /etc/fail2ban/jail.local ] && ! grep -q '^# Managed by ' /etc/fail2ban/jail.local 2>/dev/null; then
    detail "Existing fail2ban policy preserved"
    return 0
  fi
  local jail=/etc/fail2ban/jail.d/90-server-init.local
  local ssh_ports banaction_lines="" content
  ssh_ports="$(printf '%s\n' "${SSH_LISTEN_PORTS:-$OPT_SSH_PORT}" | sed '/^$/d' | sort -nu | paste -sd, -)"
  if ! have iptables && have nft; then
    banaction_lines=$'\nbanaction = nftables\nbanaction_allports = nftables[type=allports]'
  fi
  content="$(cat <<CONF
# Managed by ubuntu-setup.sh (Ubuntu Server Setup).

[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 4
ignoreip = 127.0.0.1/8 ::1${banaction_lines}

[sshd]
enabled  = true
backend  = systemd
port     = ${ssh_ports}
maxretry = 3
bantime  = 1h

[recidive]
enabled  = true
backend  = auto
logpath  = /var/log/fail2ban.log
bantime  = 1w
findtime = 1d
maxretry = 5
CONF
)"

  write_file "$jail" 0644 "$content" || true
  if [ -f /etc/fail2ban/jail.local ] && grep -q '^# Managed by ' /etc/fail2ban/jail.local 2>/dev/null; then
    run rm -f /etc/fail2ban/jail.local
  fi

  run touch /var/log/fail2ban.log
  run chmod 0640 /var/log/fail2ban.log || true
  if getent group adm >/dev/null 2>&1; then
    run chown root:adm /var/log/fail2ban.log || true
  fi

  run systemctl enable fail2ban || die "Could not enable fail2ban."
  if run systemctl restart fail2ban; then
    FAIL2BAN_CONFIGURED=1
    if [ "$OPT_DRY_RUN" -eq 0 ]; then
      local attempt
      for attempt in {1..10}; do
        if call_logged timeout 3 fail2ban-client status sshd; then
          if ! call_logged timeout 3 fail2ban-client status recidive; then
            warn "fail2ban recidive jail is not active; check /var/log/fail2ban.log and 'journalctl -u fail2ban'."
          fi
          ok "fail2ban SSH jail is active"
          return 0
        fi
        sleep 1
      done
      die "fail2ban started but its SSH jail is unavailable. See 'journalctl -u fail2ban'."
    fi
  else
    die "fail2ban failed to start. See 'journalctl -u fail2ban'."
  fi
}

# =============================================================================
# Component 6: hardening - Kernel network hardening and journald limits
# =============================================================================
fn_hardening() {
  step "Kernel and log hardening"

  harden_sysctl
  cap_journal
  lock_root_password
}

sysctl_file_value() {
  local file="$1" key="$2"
  awk -F= -v k="$key" '
    /^[ \t]*(#|;|\[|$)/ { next }
    {
      lhs = $1; gsub(/^[ \t-]+|[ \t]+$/, "", lhs)
      if (lhs == k) {
        rhs = $0; sub(/^[^=]*=/, "", rhs); sub(/[ \t]*[#;].*$/, "", rhs); gsub(/^[ \t]+|[ \t]+$/, "", rhs)
        last = rhs
      }
    }
    END { if (last != "") print last }
  ' "$file" 2>/dev/null || true
}

# Return 0 if key should be set to floor, or 1 if a higher value already exists.
sysctl_should_set_floor() {
  local key="$1" floor="$2" own_old="$3" own_new="$4"
  local cur="" f val="" max="$floor" best_file=""
  cur="$(cat "/proc/sys/${key//./\/}" 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ "$cur" =~ ^[0-9]+$ ]] && [ "$cur" -gt "$max" ]; then
    max="$cur"
  fi
  for f in /usr/lib/sysctl.d/*.conf /run/sysctl.d/*.conf /etc/sysctl.d/*.conf /etc/sysctl.conf; do
    [ -f "$f" ] && [ -r "$f" ] || continue
    [ "$f" = "$own_old" ] && continue
    [ "$f" = "$own_new" ] && continue
    val="$(sysctl_file_value "$f" "$key")"
    if [[ "$val" =~ ^[0-9]+$ ]] && [ "$val" -gt "$max" ]; then
      max="$val"
      best_file="$f"
    fi
  done
  if [ "$max" -gt "$floor" ]; then
    detail "Keeping higher existing $key ($max > $floor${best_file:+ from $best_file})"
    if [ -n "$best_file" ] && [[ "$cur" =~ ^[0-9]+$ ]] && [ "$cur" -lt "$max" ] && have sysctl; then
      run sysctl -w "${key}=${max}" || true
    fi
    return 1
  fi
  return 0
}

warn_sysctl_overrides() {
  local path="$1" conf="$2"
  local own_base="${path##*/}"
  local -a keys=() vals=()
  local line key val check_file fval i

  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*([a-z0-9_.]+)[[:space:]]*=[[:space:]]*(.+)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    val="${val%"${val##*[![:space:]]}"}"
    keys+=("$key")
    vals+=("$val")
  done <<<"$conf"
  [ "${#keys[@]}" -gt 0 ] || return 0

  local -a candidates=()
  [ -f /etc/sysctl.conf ] && candidates+=(/etc/sysctl.conf)
  local dir cf
  for dir in /etc/sysctl.d /run/sysctl.d /usr/lib/sysctl.d; do
    for cf in "$dir"/*.conf; do
      [ -f "$cf" ] || continue
      LC_ALL=C awk -v a="${cf##*/}" -v b="$own_base" 'BEGIN { exit(a > b ? 0 : 1) }' || continue
      candidates+=("$cf")
    done
  done

  for check_file in ${candidates[@]+"${candidates[@]}"}; do
    [ -r "$check_file" ] || continue
    for i in "${!keys[@]}"; do
      key="${keys[$i]}"
      val="${vals[$i]}"
      fval="$(sysctl_file_value "$check_file" "$key")"
      if [ -n "$fval" ] && [ "$fval" != "$val" ]; then
        warn "$check_file sets '$key = $fval', which may override '$key = $val' in $path on sysctl reload."
      fi
    done
  done
}

apply_sysctl_dropin() {
  local path="$1" old_path="$2" conf="$3" ok_msg="$4" ct_msg="$5" fail_msg="$6" already_msg="$7"
  local removed_old=0
  if [ -n "$old_path" ] && [ -f "$old_path" ]; then
    run rm -f "$old_path"
    removed_old=1
  fi

  warn_sysctl_overrides "$path" "$conf"

  local changed=0
  if write_file "$path" 0644 "$conf"; then
    changed=1
  fi

  if [ "$changed" -eq 1 ] || [ "$removed_old" -eq 1 ]; then
    if ! have sysctl; then
      warn "sysctl (procps) is unavailable; wrote $path for boot."
      return 0
    fi
    if run sysctl -p "$path"; then
      ok "$ok_msg"
    elif in_container; then
      detail "$ct_msg"
    else
      warn "$fail_msg"
    fi
  else
    detail "$already_msg"
  fi
}

sysctl_key_supported() {
  [ ! -d /proc/sys ] || [ -e "/proc/sys/${1//./\/}" ]
}

harden_sysctl() {
  local ipv6_conf="" extra_net="" extra_kern="" extra_fs=""
  if [ -d /proc/sys/net/ipv6 ]; then
    ipv6_conf="
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0"
  fi
  if sysctl_key_supported net.ipv4.tcp_rfc1337; then
    extra_net=$'\nnet.ipv4.tcp_rfc1337 = 1'
  fi
  if sysctl_key_supported kernel.dmesg_restrict; then
    extra_kern=$'\nkernel.dmesg_restrict = 1'
  fi
  if sysctl_key_supported fs.protected_fifos; then
    extra_fs="${extra_fs}"$'\nfs.protected_fifos = 2'
  fi
  if sysctl_key_supported fs.protected_regular; then
    extra_fs="${extra_fs}"$'\nfs.protected_regular = 2'
  fi
  if sysctl_key_supported fs.suid_dumpable; then
    extra_fs="${extra_fs}"$'\nfs.suid_dumpable = 0'
  fi

  local conf
  conf="$(cat <<CONF
# Managed by ubuntu-setup.sh (Ubuntu Server Setup).
# Deliberately absent: net.ipv4.ip_forward - container runtimes manage it.

net.ipv4.tcp_syncookies = 1${extra_net}

net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2

net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0

net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0

net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0${ipv6_conf}

net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1

kernel.kptr_restrict = 2${extra_kern}

fs.protected_symlinks = 1
fs.protected_hardlinks = 1${extra_fs}
CONF
)"

  if in_container; then
    conf="$(printf '%s\n' "$conf" | sed '/^kernel\./d; /^fs\./d')"
  fi

  apply_sysctl_dropin \
    /etc/sysctl.d/99-zzz-server-init-hardening.conf \
    /etc/sysctl.d/99-server-init-hardening.conf \
    "$conf" \
    "Kernel network hardening applied" \
    "Kernel hardening applied where the container is allowed to; the rest is the host's" \
    "Some sysctl settings were rejected by this kernel; see ${LOG_HINT}." \
    "Kernel hardening already in place"
}

cap_journal() {
  local conf
  conf="$(cat <<'CONF'
# Managed by ubuntu-setup.sh (Ubuntu Server Setup).
[Journal]
SystemMaxUse=500M
SystemMaxFileSize=50M
SystemKeepFree=1G
MaxRetentionSec=1month
CONF
)"

  if write_file /etc/systemd/journald.conf.d/99-server-init.conf 0644 "$conf"; then
    if run systemctl restart systemd-journald; then
      ok "Journal capped at 500 MB, one month retention"
    else
      warn "Could not restart systemd-journald; journal limits written for next boot."
    fi
  else
    detail "Journal limits already in place"
  fi
}

lock_root_password() {
  detail "Root password preserved for console/rescue access"
}

# =============================================================================
# Component 7: tuning - Performance, power, CPU governor, Wi-Fi, and boot wait
# =============================================================================
fn_tuning() {
  step "Performance tuning"

  tune_sysctl
  tune_power
  tune_cpu_governor
  tune_wifi_power
  tune_network_wait_online
  tune_ubuntu_noise
  tune_remove_snapd
}

tune_sysctl() {
  local old_conf=/etc/sysctl.d/98-server-init-tuning.conf
  local new_conf=/etc/sysctl.d/99-zzz-server-init-tuning.conf
  local bbr="" bbr_mods="" mod="" fq_ok=0
  local is_ct=0
  if in_container; then is_ct=1; fi

  if [ "$is_ct" -eq 0 ]; then
    run modprobe tcp_bbr || true
    run modprobe sch_fq || true
    local bbr_avail=0
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
      bbr_avail=1
    elif [ "$OPT_DRY_RUN" -eq 1 ] && have modinfo && modinfo tcp_bbr >/dev/null 2>&1; then
      bbr_avail=1
    fi
    if [ "$bbr_avail" -eq 1 ] \
        && [ -e /proc/sys/net/core/default_qdisc ] \
        && [ -e /proc/sys/net/ipv4/tcp_congestion_control ] \
        && { [ "$OPT_DRY_RUN" -eq 1 ] || { [ -w /proc/sys/net/core/default_qdisc ] && [ -w /proc/sys/net/ipv4/tcp_congestion_control ]; }; }; then
      if [ "$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || true)" = "fq" ] \
          || grep -qw sch_fq /proc/modules 2>/dev/null \
          || grep -q 'sch_fq\.ko' "/lib/modules/$(uname -r)/modules.builtin" 2>/dev/null \
          || { [ "$OPT_DRY_RUN" -eq 1 ] && have modinfo && modinfo sch_fq >/dev/null 2>&1; }; then
        fq_ok=1
      elif [ "$OPT_DRY_RUN" -eq 0 ] && have sysctl && call_logged sysctl -w net.core.default_qdisc=fq; then
        fq_ok=1
      fi
      if [ "$fq_ok" -eq 1 ]; then
        bbr="

# BBR congestion control with fair queueing.
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr"
        for mod in tcp_bbr sch_fq; do
          if grep -qw "$mod" /proc/modules 2>/dev/null \
              || { have modinfo && modinfo "$mod" >/dev/null 2>&1; }; then
            bbr_mods="${bbr_mods}${bbr_mods:+$'\n'}${mod}"
          fi
        done
      else
        detail "sch_fq qdisc is not available in this kernel; keeping the default congestion control"
      fi
    else
      detail "BBR is not available in this kernel; keeping the default congestion control"
    fi
  fi

  if [ -n "$bbr_mods" ]; then
    write_file /etc/modules-load.d/99-server-init-bbr.conf 0644 \
      "# Managed by ubuntu-setup.sh (Ubuntu Server Setup)."$'\n'"$bbr_mods" || true
  fi

  local conf="# Managed by ubuntu-setup.sh (Ubuntu Server Setup).
# Performance tuning, safe on any host: VM, laptop, rack server."
  local entry key floor
  for entry in \
    "net.core.somaxconn:4096" \
    "net.ipv4.tcp_max_syn_backlog:4096" \
    "fs.inotify.max_user_watches:524288" \
    "fs.inotify.max_user_instances:512" \
    "vm.max_map_count:262144"; do
    key="${entry%%:*}"
    floor="${entry#*:}"
    if [ "$is_ct" -eq 1 ]; then
      case "$key" in fs.*|vm.*) continue ;; esac
    fi
    if sysctl_should_set_floor "$key" "$floor" "$old_conf" "$new_conf"; then
      conf="${conf}"$'\n'"${key} = ${floor}"
    fi
  done
  conf="${conf}${bbr}"

  apply_sysctl_dropin \
    "$new_conf" \
    "$old_conf" \
    "$conf" \
    "Network and limit tuning applied" \
    "Tuning applied where the container is allowed to; the rest is the host's" \
    "Some tuning sysctls were rejected by this kernel; see ${LOG_HINT}." \
    "Tuning sysctls already in place"
}

tune_power() {
  if in_container; then
    detail "Container detected; power management belongs to the host"
    return 0
  fi

  local target mask_failed=0
  for target in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
    run systemctl stop "$target" || true
    run systemctl reset-failed "$target" || true
    if [ "$(readlink "/etc/systemd/system/$target" 2>/dev/null || true)" = /dev/null ]; then
      detail "$target already masked"
    else
      if ! run systemctl mask "$target"; then
        warn "Could not mask $target."
        mask_failed=1
        continue
      fi
    fi
    if [ "$OPT_DRY_RUN" -eq 0 ] \
        && [ "$(readlink "/etc/systemd/system/$target" 2>/dev/null || true)" != /dev/null ]; then
      warn "$target mask could not be verified."
      mask_failed=1
    fi
  done
  if [ "$mask_failed" -eq 0 ]; then
    detail "Sleep, suspend and hibernate targets masked"
  fi

  local conf
  conf="$(cat <<'CONF'
# Managed by ubuntu-setup.sh (Ubuntu Server Setup).
# Prevent lid close or idle timeouts from suspending this machine.
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
CONF
)"
  if write_file /etc/systemd/logind.conf.d/99-server-init.conf 0644 "$conf"; then
    if [ "$OPT_DRY_RUN" -eq 0 ] \
        && [ "$(systemctl show -p CanReload --value systemd-logind.service 2>/dev/null || echo no)" = "yes" ] \
        && run systemctl reload systemd-logind.service; then
      ok "Lid-close and idle sleep disabled in logind (active policy reloaded)"
    else
      ok "Lid-close and idle sleep disabled in logind (takes effect after reboot)"
    fi
  else
    detail "Lid and idle settings already in place"
  fi

  local legacy_unit legacy_file
  for legacy_unit in homelab-cpu-power.service homelab-wifi-power.service; do
    if [ -f "/etc/systemd/system/$legacy_unit" ]; then
      run systemctl disable "$legacy_unit" || true
      run rm -f "/etc/systemd/system/$legacy_unit"
    fi
  done
  for legacy_file in \
    /etc/systemd/logind.conf.d/99-homelab-power.conf \
    /etc/udev/rules.d/99-homelab-wifi-power.rules \
    /usr/local/sbin/homelab-power-apply; do
    [ -f "$legacy_file" ] && run rm -f "$legacy_file"
  done
  return 0
}

tune_cpu_governor() {
  if in_container; then
    detail "Container detected; the CPU governor belongs to the host"
    return 0
  fi

  local script=/usr/local/sbin/cpu-performance-governor
  local body
  body="$(cat <<'SCRIPT'
#!/usr/bin/env bash
# Managed by ubuntu-setup.sh. Sets every writable cpufreq policy that offers
# performance and verifies the resulting sysfs value. Exits 0 cleanly when no
# cpufreq policies are exposed or when firmware/hypervisor locks scaling.
set -Eeuo pipefail
shopt -s nullglob

policies=(/sys/devices/system/cpu/cpufreq/policy*)
if ((${#policies[@]} == 0)); then
  exit 0
fi

for policy in "${policies[@]}"; do
  name="${policy##*/}"
  available="$(cat "$policy/scaling_available_governors" 2>/dev/null || true)"
  [[ " $available " == *' performance '* ]] || continue
  before="$(cat "$policy/scaling_governor" 2>/dev/null || true)"
  if [[ "$before" == performance ]]; then
    continue
  fi
  if ! (printf 'performance\n' >"$policy/scaling_governor") 2>/dev/null; then
    printf 'cpu-performance-governor: %s: kernel/firmware refused performance governor (kept %s)\n' "$name" "${before:-unknown}" >&2
    continue
  fi
  after="$(cat "$policy/scaling_governor" 2>/dev/null || true)"
  if [[ "$after" != performance ]]; then
    printf 'cpu-performance-governor: %s: requested performance, kernel kept %s\n' "$name" "${after:-unknown}" >&2
  fi
done
SCRIPT
)"
  write_file "$script" 0755 "$body" || true

  local unit
  unit="$(cat <<UNIT
[Unit]
Description=Set available CPU policies to performance
After=systemd-udev-settle.service ondemand.service power-profiles-daemon.service tlp.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$script

[Install]
WantedBy=multi-user.target
UNIT
)"
  write_file /etc/systemd/system/cpu-performance-governor.service 0644 "$unit" || true

  run systemctl daemon-reload || true
  if [ "$(systemctl is-enabled cpu-performance-governor.service 2>/dev/null || true)" != enabled ]; then
    run systemctl enable cpu-performance-governor.service || warn "Could not enable cpu-performance-governor.service."
  fi
  if run systemctl restart cpu-performance-governor.service; then
    if [ "$OPT_DRY_RUN" -eq 1 ]; then
      detail "Would verify CPU cpufreq performance governor"
    elif compgen -G '/sys/devices/system/cpu/cpufreq/policy*' >/dev/null; then
      local pol total_pol=0 perf_pol=0 offered_pol=0 avail cur_gov
      for pol in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$pol" ] || continue
        total_pol=$((total_pol + 1))
        avail="$(cat "$pol/scaling_available_governors" 2>/dev/null || true)"
        if [[ " $avail " == *' performance '* ]]; then offered_pol=$((offered_pol + 1)); fi
        cur_gov="$(cat "$pol/scaling_governor" 2>/dev/null || true)"
        if [ "$cur_gov" = "performance" ]; then perf_pol=$((perf_pol + 1)); fi
      done
      if [ "$perf_pol" -gt 0 ] && [ "$perf_pol" -eq "$offered_pol" ]; then
        ok "CPU governor set to performance and verified ($perf_pol/$total_pol policies; re-applied at boot)"
      elif [ "$perf_pol" -gt 0 ]; then
        warn "CPU governor set to performance on $perf_pol/$total_pol policies; remaining policies refused or lack performance."
      elif [ "$offered_pol" -gt 0 ]; then
        warn "cpufreq policies refused the performance governor (locked by firmware or hypervisor)."
      else
        detail "cpufreq policies do not offer performance governor; boot service installed for hardware portability"
      fi
    else
      detail "No cpufreq policies exposed on this host; boot service installed for hardware portability"
    fi
  else
    warn "Could not set the performance CPU governor."
  fi
}

tune_wifi_power() {
  if in_container; then
    detail "Container detected; Wi-Fi power management belongs to the host"
    return 0
  fi

  local has_wifi=0 net
  for net in /sys/class/net/*; do
    if [ -d "$net/wireless" ] || [ -d "$net/phy80211" ]; then
      has_wifi=1
      break
    fi
  done

  if [ "$has_wifi" -eq 1 ] && ! have iw; then
    apt_ensure_lists || true
    apt_install "iw (Wi-Fi power management)" iw \
      || warn "Could not install iw; Wi-Fi power saving will be skipped until iw is installed."
  fi

  local script=/usr/local/sbin/server-init-wifi-power
  local body
  body="$(cat <<'SCRIPT'
#!/usr/bin/env bash
# Managed by ubuntu-setup.sh. Disables Wi-Fi power saving on all wireless
# interfaces and verifies the result via iw. Exits 0 cleanly when no wireless
# interface is present or when drivers/virtual interfaces refuse power_save.
set -Eeuo pipefail
shopt -s nullglob

ifaces=()
for net in /sys/class/net/*; do
  if [[ -d "$net/wireless" || -d "$net/phy80211" ]]; then
    ifaces+=("${net##*/}")
  fi
done

if ((${#ifaces[@]} == 0)); then
  exit 0
fi

if ! command -v iw >/dev/null 2>&1; then
  printf 'server-init-wifi-power: iw is missing; skipping Wi-Fi power save configuration\n' >&2
  exit 0
fi

for iface in "${ifaces[@]}"; do
  # Skip interfaces that vanished during udev interface renaming.
  [[ -d "/sys/class/net/$iface/wireless" || -d "/sys/class/net/$iface/phy80211" ]] || continue
  info_out="$(iw dev "$iface" info 2>/dev/null || true)"
  if [[ -n "$info_out" && "$info_out" != *'type managed'* ]]; then
    continue
  fi
  before="$(iw dev "$iface" get power_save 2>/dev/null || true)"
  if [[ "$before" == *'Power save: off'* ]]; then
    continue
  fi
  if ! iw dev "$iface" set power_save off 2>/dev/null; then
    printf 'server-init-wifi-power: %s: driver refused power_save off; keeping current setting\n' "$iface" >&2
    continue
  fi
  after="$(iw dev "$iface" get power_save 2>/dev/null || true)"
  if [[ "$after" != *'Power save: off'* ]]; then
    printf 'server-init-wifi-power: %s: verification returned: %s\n' "$iface" "${after:-unknown}" >&2
  fi
done
exit 0
SCRIPT
)"
  write_file "$script" 0755 "$body" || true

  local unit
  unit="$(cat <<UNIT
[Unit]
Description=Disable Wi-Fi power saving on wireless interfaces
After=network.target

[Service]
Type=oneshot
ExecStart=$script

[Install]
WantedBy=multi-user.target
UNIT
)"
  write_file /etc/systemd/system/server-init-wifi-power.service 0644 "$unit" || true

  local udev_rule='ACTION=="add|move", SUBSYSTEM=="net", ENV{DEVTYPE}=="wlan", TAG+="systemd", ENV{SYSTEMD_WANTS}+="server-init-wifi-power.service"'
  write_file /etc/udev/rules.d/99-server-init-wifi-power.rules 0644 "$udev_rule" || true

  if [ -d /etc/NetworkManager ]; then
    write_file /etc/NetworkManager/conf.d/99-server-init-wifi-powersave.conf 0644 \
      '# Managed by ubuntu-setup.sh (Ubuntu Server Setup).
[connection]
wifi.powersave = 2' || true
  fi

  run systemctl daemon-reload || true
  if have udevadm; then
    run udevadm control --reload-rules || true
  fi
  if [ "$(systemctl is-enabled server-init-wifi-power.service 2>/dev/null || true)" != enabled ]; then
    run systemctl enable server-init-wifi-power.service || warn "Could not enable server-init-wifi-power.service."
  fi
  if [ "$has_wifi" -eq 1 ]; then
    if run "$script"; then
      local wifi_ok=1 verified_count=0 iface_path iface_name info_out
      if [ "$OPT_DRY_RUN" -eq 0 ]; then
        if ! have iw; then
          wifi_ok=0
        else
          for iface_path in /sys/class/net/*; do
            [ -d "$iface_path/wireless" ] || [ -d "$iface_path/phy80211" ] || continue
            iface_name="${iface_path##*/}"
            info_out="$(iw dev "$iface_name" info 2>/dev/null || true)"
            if [ -n "$info_out" ] && [[ "$info_out" != *'type managed'* ]]; then
              continue
            fi
            verified_count=$((verified_count + 1))
            if ! iw dev "$iface_name" get power_save 2>/dev/null | grep -q 'Power save: off'; then
              wifi_ok=0
            fi
          done
        fi
      fi
      if [ "$OPT_DRY_RUN" -eq 1 ]; then
        ok "Wi-Fi power saving disabled and verified (re-applied at boot and hotplug)"
      elif [ "$wifi_ok" -eq 1 ] && [ "$verified_count" -gt 0 ]; then
        ok "Wi-Fi power saving disabled and verified (re-applied at boot and hotplug)"
      elif [ "$wifi_ok" -eq 1 ] && [ "$verified_count" -eq 0 ]; then
        detail "No managed Wi-Fi interfaces present; power-save boot service and udev rule installed"
      else
        warn "Wi-Fi power saving could not be disabled or verified on one or more interfaces; see ${LOG_HINT}."
      fi
    else
      warn "Could not disable Wi-Fi power saving on one or more interfaces; see ${LOG_HINT}."
    fi
  else
    detail "No wireless interfaces present; Wi-Fi power-save boot service and udev rule installed"
  fi
}

WAIT_ONLINE_UNIT="systemd-networkd-wait-online.service"

wait_online_dropin_path() {
  printf '%s\n' "${WAIT_ONLINE_DROPIN:-/etc/systemd/system/systemd-networkd-wait-online.service.d/99-server-init.conf}"
}

wait_online_unit_enabled() {
  have systemctl || return 1
  local state="" load_state=""
  if ! state="$(systemctl is-enabled "$WAIT_ONLINE_UNIT" 2>/dev/null)"; then
    return 1
  fi
  case "$state" in
    enabled|enabled-runtime|'') ;;
    *) return 1 ;;
  esac
  load_state="$(systemctl show -p LoadState --value "$WAIT_ONLINE_UNIT" 2>/dev/null || true)"
  case "$load_state" in
    not-found|masked|masked-runtime|error) return 1 ;;
  esac
  return 0
}

resolve_wait_online_bin() {
  local dropin line sec val tok rest bin="" seen_section=0 in_service=0 skip=0 matched_kv=0
  dropin="$(wait_online_dropin_path)"

  local section_re='^[[:space:]]*\[([^]]+)\][[:space:]]*$'
  local exec_re='^[[:space:]]*ExecStart[[:space:]]*=[[:space:]]*(.*)$'
  local prefix_re='^[-@:+!]+(.*)$'
  local quoted_re='^"([^"]+)"'
  local path_kv_re='(^|[[:space:]{;])path=(/[^[:space:];}]+)'
  local bin_re='^/[A-Za-z0-9._/-]+$'

  if have systemctl; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      if [[ "$line" == "# /"* ]]; then
        seen_section=1
        in_service=0
        if [ "$line" = "# $dropin" ]; then
          skip=1
        else
          skip=0
        fi
        continue
      fi
      [ "$skip" -eq 0 ] || continue
      if [[ "$line" =~ $section_re ]]; then
        seen_section=1
        sec="${BASH_REMATCH[1],,}"
        if [ "$sec" = "service" ]; then
          in_service=1
        else
          in_service=0
        fi
        continue
      fi
      if [ "$seen_section" -eq 0 ] || [ "$in_service" -eq 1 ]; then
        if [[ "$line" =~ $exec_re ]]; then
          val="${BASH_REMATCH[1]}"
          val="${val%"${val##*[![:space:]]}"}"
          if [ -z "$val" ]; then
            bin=""
            continue
          fi
          if [[ "$val" =~ $prefix_re ]]; then
            val="${BASH_REMATCH[1]}"
          fi
          if [[ "$val" =~ $quoted_re ]]; then
            tok="${BASH_REMATCH[1]}"
          else
            tok="${val%%[[:space:]]*}"
          fi
          if [[ "$tok" =~ $bin_re ]]; then
            bin="$tok"
          fi
        fi
      fi
    done < <(systemctl cat "$WAIT_ONLINE_UNIT" 2>/dev/null || true)

    if [ -z "$bin" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        rest="$line"
        matched_kv=0
        while [[ "$rest" =~ $path_kv_re ]]; do
          matched_kv=1
          tok="${BASH_REMATCH[2]}"
          if [[ "$tok" =~ $bin_re ]]; then
            bin="$tok"
          fi
          rest="${rest#*"path=${tok}"}"
        done
        if [ "$matched_kv" -eq 0 ]; then
          val="${line#"${line%%[![:space:]]*}"}"
          if [[ "$val" =~ $prefix_re ]]; then
            val="${BASH_REMATCH[1]}"
          fi
          if [[ "$val" =~ $quoted_re ]]; then
            tok="${BASH_REMATCH[1]}"
          else
            tok="${val%%[[:space:];\}]*}"
          fi
          if [[ "$tok" =~ $bin_re ]]; then
            bin="$tok"
          fi
        fi
      done < <(systemctl show -p ExecStart --value "$WAIT_ONLINE_UNIT" 2>/dev/null || true)
    fi
  fi

  if [ -n "$bin" ]; then
    printf '%s\n' "$bin"
    return 0
  fi

  local fallbacks="${WAIT_ONLINE_FALLBACKS:-/usr/lib/systemd/systemd-networkd-wait-online:/lib/systemd/systemd-networkd-wait-online}"
  local candidate first_fallback=""
  local -a candidates=()
  IFS=':' read -r -a candidates <<<"$fallbacks"
  for candidate in "${candidates[@]}"; do
    [ -n "$candidate" ] || continue
    [ -n "$first_fallback" ] || first_fallback="$candidate"
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  for candidate in "${candidates[@]}"; do
    [ -n "$candidate" ] || continue
    if [ -e "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  printf '%s\n' "${first_fallback:-/usr/lib/systemd/systemd-networkd-wait-online}"
}

tune_network_wait_online() {
  if in_container; then
    detail "Container detected; skipping $WAIT_ONLINE_UNIT boot tuning"
    return 0
  fi

  if ! wait_online_unit_enabled; then
    detail "$WAIT_ONLINE_UNIT is not enabled; skipping boot-stall drop-in"
    return 0
  fi

  local wait_bin dropin conf
  wait_bin="$(resolve_wait_online_bin)"
  dropin="$(wait_online_dropin_path)"
  conf="# Managed by ubuntu-setup.sh (Ubuntu Server Setup).
[Service]
ExecStart=
ExecStart=${wait_bin} --any --timeout=30"

  if write_file "$dropin" 0644 "$conf"; then
    if run systemctl daemon-reload; then
      ok "Capped $WAIT_ONLINE_UNIT boot wait at 30s (--any interface)"
    else
      warn "Wrote $dropin, but systemctl daemon-reload failed."
    fi
  else
    detail "$WAIT_ONLINE_UNIT boot-stall drop-in already in place"
  fi
}

tune_ubuntu_noise() {
  [ "$OS_ID" = "ubuntu" ] || return 0

  if systemctl cat apport.service >/dev/null 2>&1; then
    run systemctl disable --now apport.service || true
    run systemctl reset-failed apport.service || true
    if [ -f /etc/default/apport ]; then
      run sed -i 's/^enabled=.*/enabled=0/' /etc/default/apport
    fi
    detail "apport crash reporting disabled"
  fi

  if [ -f /etc/default/motd-news ]; then
    run sed -i 's/^ENABLED=.*/ENABLED=0/' /etc/default/motd-news
  fi
  run systemctl stop motd-news.timer motd-news.service || true
  run systemctl reset-failed motd-news.timer motd-news.service || true
  if [ "$(readlink /etc/systemd/system/motd-news.timer 2>/dev/null || true)" != /dev/null ]; then
    run systemctl mask motd-news.timer || true
  fi
  if have pro; then
    run pro config set apt_news=false || true
  fi
  detail "MOTD news and apt advertisements disabled"
  return 0
}

tune_remove_snapd() {
  [ "$OPT_REMOVE_SNAPD" -eq 1 ] || return 0

  if ! have snap && ! dpkg-query -W snapd >/dev/null 2>&1; then
    detail "snapd is not installed"
    return 0
  fi

  if [ "$OPT_DRY_RUN" -eq 0 ] && have snap; then
    local pass s snaps prev_count=0 cur_count
    for ((pass = 1; pass <= 10; pass++)); do
      snaps="$(snap list 2>/dev/null | awk 'NR>1 {print $1}' || true)"
      [ -n "$snaps" ] || break
      cur_count="$(printf '%s\n' "$snaps" | wc -l)"
      [ "$pass" -gt 1 ] && [ "$cur_count" -ge "$prev_count" ] && break
      prev_count="$cur_count"
      for s in $snaps; do
        case "$s" in snapd|bare|core*) continue ;; esac
        run snap remove --purge "$s" || true
      done
      for s in $snaps; do
        case "$s" in snapd|bare|core*) run snap remove --purge "$s" || true ;; esac
      done
    done
  fi

  run systemctl disable --now snapd.socket snapd.service snapd.seeded.service snapd.apparmor.service || true
  if [ "$OPT_DRY_RUN" -eq 0 ] && have findmnt; then
    local mp
    while IFS= read -r mp; do
      [ -n "$mp" ] || continue
      run umount -lf "$mp" || true
    done < <(findmnt -rn -o TARGET 2>/dev/null | grep -E '^/snap(/|$)' | sort -r || true)
  fi
  if run_spin "Removing snapd" retry apt-get purge "${APT_OPTS[@]}" snapd; then
    write_file /etc/apt/preferences.d/nosnap.pref 0644 '# Managed by ubuntu-setup.sh (Ubuntu Server Setup).
Package: snapd
Pin: release a=*
Pin-Priority: -10' || true
    run rm -rf /snap /var/snap /var/lib/snapd /root/snap
    ok "snapd removed and pinned against reinstallation"
  else
    warn "Could not remove snapd; continuing with it installed."
  fi
}

# =============================================================================
# Component 8: swap - Create swapfile when RAM is small and no swap exists
# =============================================================================
fn_swap() {
  step "Swap"

  if in_container; then
    step_skip "Container: swap is managed by the host"
    return 0
  fi

  if [ -e /swapfile ] || [ -L /swapfile ] || { [ -f /etc/fstab ] && grep -qE '^[[:space:]]*/swapfile([[:space:]]|$)' /etc/fstab; }; then
    step_skip "Existing swapfile or fstab entry preserved"
    return 0
  fi

  local existing
  existing="$(swapon --show --noheadings 2>/dev/null | wc -l || true)"
  if [ "${existing:-0}" -gt 0 ]; then
    step_skip "Swap already configured"
    return 0
  fi

  local mem_mb size_mb
  mem_mb="$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)"
  if [ "$mem_mb" -ge 8192 ]; then
    step_skip "${mem_mb} MiB RAM; no swapfile needed"
    return 0
  fi
  size_mb=$((mem_mb < 2048 ? 2048 : mem_mb))

  local avail_mb
  avail_mb="$(df --output=avail -m / 2>/dev/null | tail -n1 | tr -d ' ' || true)"
  [[ "$avail_mb" =~ ^[0-9]+$ ]] || avail_mb=0
  if [ "$avail_mb" -lt $((size_mb + 2048)) ]; then
    warn "Not enough free disk space for a ${size_mb} MB swapfile; skipping."
    return 0
  fi

  local fstype=""
  if have findmnt; then
    fstype="$(findmnt -no FSTYPE / 2>/dev/null || true)"
  fi
  if [ -z "$fstype" ]; then
    fstype="$(df -PT / 2>/dev/null | awk 'NR==2 {print $2}' || true)"
  fi
  case "$fstype" in
    zfs|overlay|overlayfs|tmpfs|ramfs|nfs|nfs4|cifs|smb3|9p|fuse*)
      step_skip "${fstype} root filesystem does not support swapfiles"
      return 0
      ;;
  esac

  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would create a ${size_mb} MB swapfile at /swapfile"
    return 0
  fi

  (umask 077; set -o noclobber; : >/swapfile) || die "Could not safely create /swapfile."
  SWAPFILE_STAGING="/swapfile"
  if [ "$fstype" = btrfs ]; then
    if ! have chattr || ! run chattr +C /swapfile; then
      run rm -f /swapfile
      SWAPFILE_STAGING=""
      warn "Could not set NOCOW (+C) on btrfs for /swapfile; continuing without swap."
      return 0
    fi
  fi
  if ! run_spin "Creating a ${size_mb} MB swapfile" \
      dd if=/dev/zero of=/swapfile bs=1M count="$size_mb" status=none \
      || ! run chmod 600 /swapfile; then
    run rm -f /swapfile
    SWAPFILE_STAGING=""
    warn "Could not allocate swap; continuing without it."
    return 0
  fi

  if ! run mkswap /swapfile || ! run swapon /swapfile; then
    run rm -f /swapfile
    SWAPFILE_STAGING=""
    warn "This filesystem refused a swapfile; continuing without swap."
    return 0
  fi
  SWAPFILE_STAGING=""
  SWAP_CREATED=1

  if ! grep -qE '^[[:space:]]*/swapfile([[:space:]]|$)' /etc/fstab 2>/dev/null; then
    local fstab_line='/swapfile none swap sw 0 0'
    if [ -s /etc/fstab ] && [ -n "$(tail -c 1 /etc/fstab 2>/dev/null || true)" ]; then
      fstab_line=$'\n'"$fstab_line"
    fi
    run_sh "printf '%s\n' $(printf '%q' "$fstab_line") >> /etc/fstab"
  fi
  apply_sysctl_dropin \
    /etc/sysctl.d/99-zzz-server-init-swap.conf \
    /etc/sysctl.d/99-swap.conf \
    "vm.swappiness = 10
vm.vfs_cache_pressure = 50" \
    "Swap tuning applied" \
    "Swap tuning written" \
    "Could not apply the swappiness settings." \
    "Swap tuning already in place"

  ok "${size_mb} MB swapfile active"
}

unattended_validate_dry_run() {
  wait_for_system_ready
  call_logged unattended-upgrade --dry-run --debug
}

# =============================================================================
# Component 9: unattended - Enable automatic security updates
# =============================================================================
fn_unattended() {
  step "Automatic security updates"

  apt_ensure_lists || die "apt-get update failed. Check network and mirror configuration."
  apt_install "unattended-upgrades" unattended-upgrades apt-listchanges || {
    die "Could not install the selected unattended-upgrades component."
  }

  local origins
  if [ "$OS_BASE_ID" = "ubuntu" ]; then
    origins='        "origin=Ubuntu,archive=${distro_codename}-security";
        "origin=UbuntuESMApps,archive=${distro_codename}-apps-security";
        "origin=UbuntuESM,archive=${distro_codename}-infra-security";'
  else
    origins='        "origin=Debian,codename=${distro_codename},label=Debian-Security";
        "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";'
  fi
  origins="${origins//\$\{distro_codename\}/$OS_CODENAME}"

  local reboot_policy
  if [ -n "$OPT_AUTO_REBOOT" ]; then
    reboot_policy="// Reboot inside the window given by --auto-reboot.
Unattended-Upgrade::Automatic-Reboot \"true\";
Unattended-Upgrade::Automatic-Reboot-WithUsers \"true\";
Unattended-Upgrade::Automatic-Reboot-Time \"${OPT_AUTO_REBOOT}\";"
  else
    reboot_policy='// Never reboot on its own; pass --auto-reboot=HH:MM to allow it.
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Automatic-Reboot-WithUsers "false";'
  fi

  local conf
  conf="$(cat <<CONF
// Managed by ubuntu-setup.sh (Ubuntu Server Setup).
// Security updates only, container runtimes left alone.

#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
$origins
};

Unattended-Upgrade::Package-Blacklist {
        "^docker-ce$";
        "^docker-ce-cli$";
        "^containerd[.]io$";
        "^docker-buildx-plugin$";
        "^docker-compose-plugin$";
        "^docker[.]io$";
        "^containerd$";
        "^runc$";
};

$reboot_policy

Unattended-Upgrade::MinimalSteps "true";
Unattended-Upgrade::InstallOnShutdown "false";

Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
Unattended-Upgrade::Remove-New-Unused-Dependencies "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";

Unattended-Upgrade::OnlyOnACPower "false";
Unattended-Upgrade::Skip-Updates-On-Metered-Connections "true";

Dpkg::Options {
        "--force-confdef";
        "--force-confold";
};

Unattended-Upgrade::SyslogEnable "true";
CONF
)"

  write_file /etc/apt/apt.conf.d/52-server-init 0644 "$conf" || true

  local periodic
  periodic="$(cat <<'CONF'
// Managed by ubuntu-setup.sh (Ubuntu Server Setup).
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
CONF
)"
  write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 "$periodic" || true

  if [ "$OPT_DRY_RUN" -eq 0 ]; then
    if retry unattended_validate_dry_run; then
      detail "Configuration validated with a dry run"
    else
      die "'unattended-upgrade --dry-run' reported a problem."
    fi
  fi

  run systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer \
    || die "Could not enable automatic security updates and their timers."
  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would enable automatic security updates${OPT_AUTO_REBOOT:+ (auto-reboot at $OPT_AUTO_REBOOT)}"
  elif [ -n "$OPT_AUTO_REBOOT" ]; then
    ok "Security updates applied automatically; reboots at ${OPT_AUTO_REBOOT} when needed"
  else
    ok "Security updates applied automatically; reboots stay manual"
    detail "Kernel patches need a reboot; --auto-reboot=HH:MM schedules one"
  fi
}

# =============================================================================
# Component 10: verify - Check sshd, firewall, fail2ban, and authorized_keys
# =============================================================================
fn_verify() {
  step "Verify access"

  if [ "$OPT_DRY_RUN" -eq 1 ]; then
    detail "Would verify sshd, the firewall and the account's authorized_keys"
    return 0
  fi

  local check_ssh=0
  if is_enabled ssh; then
    check_ssh=1
  elif have sshd && { [ -f /etc/ssh/sshd_config.d/00-server-init.conf ] \
      || [ -f /etc/ssh/sshd_config.d/00-server-init-auth.conf ] \
      || ssh_socket_managed \
      || systemctl is-enabled ssh >/dev/null 2>&1 \
      || systemctl is-enabled sshd >/dev/null 2>&1 \
      || systemctl is-active --quiet ssh \
      || systemctl is-active --quiet sshd; }; then
    check_ssh=1
  fi

  if [ "$check_ssh" -eq 1 ]; then
    run sshd -t || die "Final SSH configuration validation failed. Keep this session open."
    if have ss; then
      local port attempt listening
      for port in ${SSH_LISTEN_PORTS:-$OPT_SSH_PORT}; do
        listening=0
        for attempt in 1 2 3 4 5; do
          if run_sh "ss -ltnH 'sport = :${port}' | grep -q ."; then
            listening=1
            break
          fi
          sleep 0.3 2>/dev/null || sleep 1
        done
        [ "$listening" -eq 1 ] \
          || die "Nothing is listening on SSH port $port. Keep this session open and check 'systemctl status ssh'."
      done
    else
      warn "ss (iproute2) is unavailable; skipped live SSH port listener check."
    fi
    if [ "$OPT_SSH_KEY_ONLY" -eq 1 ] \
        || { is_verify_only && [ -f /etc/ssh/sshd_config.d/00-server-init-auth.conf ]; }; then
      ssh_validate_key_policy
    elif local_access_enabled; then
      ssh_validate_local_policy
    elif is_verify_only && [ -f /etc/ssh/sshd_config ] \
        && grep -q '^# BEGIN setup.sh local SSH$' /etc/ssh/sshd_config 2>/dev/null; then
      local saved_user="$OPT_USERNAME" local_block_user=""
      local_block_user="$(awk '
        $0 == "# BEGIN setup.sh local SSH" { inside = 1; next }
        $0 == "# END setup.sh local SSH" { inside = 0; next }
        inside && tolower($1) == "match" && tolower($2) == "user" { print $3; exit }
      ' /etc/ssh/sshd_config 2>/dev/null || true)"
      if [ -n "$local_block_user" ]; then
        OPT_USERNAME="$local_block_user"
        ssh_validate_local_policy
        OPT_USERNAME="$saved_user"
      fi
    else
      local verify_eff=""
      verify_eff="$(sshd -T -C "user=$OPT_USERNAME,addr=127.0.0.1,host=127.0.0.1" 2>/dev/null || true)"
      [ -n "$verify_eff" ] && ssh_check_user_access_policy "$OPT_USERNAME" "$verify_eff" 0
    fi
    ok "SSH listening ports and configuration verified"
  else
    detail "sshd not installed or active; skipping SSH listener verification"
  fi

  if have ufw && run_sh "ufw status | grep -qi '^Status: active'"; then
    detail "UFW active"
  else
    [ "$FIREWALL_APPLIED" -eq 0 ] || die "UFW was configured but is no longer active."
    detail "UFW not active"
  fi

  if [ -n "$OPT_LOCKDOWN_INTERFACES" ] || [ -f /etc/systemd/system/server-init-ingress.service ]; then
    run systemctl is-active --quiet server-init-ingress.service \
      && run /usr/local/sbin/server-init-ingress --check \
      || die "Persistent public ingress protection failed final verification."
    if [ "$check_ssh" -eq 1 ] && [ -r /usr/local/sbin/server-init-ingress ]; then
      local guard_allow="" guard_ports="" p
      guard_allow="$(awk -F= '/^ALLOW=/ {val=$2; gsub(/["'\''[:space:]]/, "", val); print val; exit}' /usr/local/sbin/server-init-ingress 2>/dev/null || true)"
      guard_ports="$(awk '/^PORTS=/ {sub(/^PORTS=/, ""); gsub(/\\n/, " "); gsub(/[^0-9]+/, " "); print; exit}' /usr/local/sbin/server-init-ingress 2>/dev/null || true)"
      if [ -n "$guard_allow" ] && [ "$guard_allow" != "none" ]; then
        for p in ${SSH_LISTEN_PORTS:-$OPT_SSH_PORT}; do
          if ! [[ " $guard_ports " == *" $p "* ]]; then
            if [ -n "$OPT_LOCKDOWN_INTERFACES" ] || [ "$OPT_SSH_PORT_SET" -eq 1 ]; then
              die "Persistent ingress guard PORTS ($guard_ports) does not allow active SSH port $p."
            else
              warn "Persistent ingress guard PORTS ($guard_ports) does not include SSH port $p."
            fi
          fi
        done
      fi
    fi
  fi

  if [ "$FAIL2BAN_CONFIGURED" -eq 1 ] \
      || { have fail2ban-client && [ -f /etc/fail2ban/jail.d/90-server-init.local ]; }; then
    run timeout 5 fail2ban-client status sshd || die "The fail2ban SSH jail is unavailable."
    if ! call_logged timeout 5 fail2ban-client status recidive; then
      warn "The fail2ban recidive jail is unavailable."
    fi
    if [ "$check_ssh" -eq 1 ] && [ -r /etc/fail2ban/jail.d/90-server-init.local ]; then
      local f2b_ports="" fp
      f2b_ports="$(awk -F= '/^[ \t]*port[ \t]*=/ {val=$2; gsub(/[,[:space:]]+/, " ", val); print val; exit}' /etc/fail2ban/jail.d/90-server-init.local 2>/dev/null || true)"
      if [ -n "$f2b_ports" ]; then
        for fp in ${SSH_LISTEN_PORTS:-$OPT_SSH_PORT}; do
          if ! [[ " $f2b_ports " == *" $fp "* ]]; then
            warn "fail2ban SSH jail ports (${f2b_ports# }) do not include active SSH port $fp."
          fi
        done
      fi
    fi
  elif have fail2ban-client && systemctl is-active --quiet fail2ban; then
    run timeout 5 fail2ban-client ping || die "fail2ban is active but did not respond to ping."
  fi

  if [ "$SWAP_CREATED" -eq 1 ] && have swapon; then
    if [ -z "$(swapon --show --noheadings 2>/dev/null || true)" ]; then
      die "Swapfile was created during setup but no active swap was detected."
    fi
  fi

  verify_sysctl_drift
  verify_managed_units
  verify_authorized_keys
}

verify_sysctl_drift() {
  local proc_root="${SYSCTL_PROC_ROOT:-/proc/sys}"
  local dropin_dir="${SYSCTL_DROPIN_DIR:-/etc/sysctl.d}"
  [ -d "$proc_root" ] || return 0
  local is_ct=0
  if in_container; then is_ct=1; fi

  local dropin line key expected proc_path live_val is_floor
  for dropin in \
      "${dropin_dir}/99-zzz-server-init-hardening.conf" \
      "${dropin_dir}/99-zzz-server-init-tuning.conf" \
      "${dropin_dir}/99-zzz-server-init-swap.conf"; do
    [ -f "$dropin" ] && [ -r "$dropin" ] || continue
    while IFS= read -r line; do
      [[ "$line" =~ ^[[:space:]]*([a-z0-9_.]+)[[:space:]]*=[[:space:]]*(.+)$ ]] || continue
      key="${BASH_REMATCH[1]}"
      expected="${BASH_REMATCH[2]}"
      expected="${expected%"${expected##*[![:space:]]}"}"
      proc_path="${proc_root}/${key//./\/}"
      [ -r "$proc_path" ] || continue
      if [ "$is_ct" -eq 1 ] && [ ! -w "$proc_path" ]; then
        continue
      fi
      live_val="$(tr -s '[:space:]' ' ' <"$proc_path" 2>/dev/null || true)"
      live_val="${live_val#"${live_val%%[![:space:]]*}"}"
      live_val="${live_val%"${live_val##*[![:space:]]}"}"
      [ -n "$live_val" ] || continue

      is_floor=0
      case "$key" in
        net.core.somaxconn|net.ipv4.tcp_max_syn_backlog|fs.inotify.max_user_watches|fs.inotify.max_user_instances|vm.max_map_count)
          is_floor=1
          ;;
      esac
      if [ "$is_floor" -eq 1 ] && [[ "$live_val" =~ ^[0-9]+$ ]] && [[ "$expected" =~ ^[0-9]+$ ]]; then
        if [ "$live_val" -lt "$expected" ]; then
          warn "Kernel sysctl drift: '$key' is $live_val (expected >= $expected from ${dropin##*/})."
        fi
      elif [ "$live_val" != "$expected" ]; then
        warn "Kernel sysctl drift: '$key' is '$live_val' (expected '$expected' from ${dropin##*/})."
      fi
    done <"$dropin"
  done
}

verify_wait_online_dropin() {
  local dropin expected_bin line sec val perm=""
  local seen_service=0 in_service=0 cleared=0 cmd=""
  dropin="$(wait_online_dropin_path)"

  if [ -L "$dropin" ]; then
    warn "$WAIT_ONLINE_UNIT drop-in is a symlink ($dropin)."
    return 0
  fi
  if [ ! -f "$dropin" ] || [ ! -r "$dropin" ]; then
    warn "$WAIT_ONLINE_UNIT is enabled without boot-stall drop-in ($dropin)."
    return 0
  fi

  perm="$(stat -c '%a' "$dropin" 2>/dev/null || true)"
  if [[ "$perm" =~ ^[0-7]+$ ]] && (( (8#$perm & 022) != 0 )); then
    warn "$WAIT_ONLINE_UNIT drop-in $dropin has unsafe permissions ($perm; expected 0644)."
  fi

  expected_bin="$(resolve_wait_online_bin)"
  local comment_re='^[[:space:]]*([#;]|$)'
  local section_re='^[[:space:]]*\[([^]]+)\][[:space:]]*$'
  local exec_re='^[[:space:]]*ExecStart[[:space:]]*=[[:space:]]*(.*)$'

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ $comment_re ]]; then
      continue
    fi
    if [[ "$line" =~ $section_re ]]; then
      sec="${BASH_REMATCH[1],,}"
      if [ "$sec" = "service" ]; then
        seen_service=1
        in_service=1
      else
        in_service=0
      fi
      continue
    fi
    if [ "$in_service" -eq 1 ] && [[ "$line" =~ $exec_re ]]; then
      val="${BASH_REMATCH[1]}"
      val="${val%"${val##*[![:space:]]}"}"
      if [ -z "$val" ]; then
        cleared=1
        cmd=""
      elif [ -z "$cmd" ]; then
        cmd="$val"
      else
        cmd="${cmd}"$'\n'"$val"
      fi
    fi
  done <"$dropin"

  if [ "$seen_service" -ne 1 ] || [ "$cleared" -ne 1 ] \
      || [ "$cmd" != "${expected_bin} --any --timeout=30" ]; then
    warn "$WAIT_ONLINE_UNIT drop-in drift in $dropin (expected 'ExecStart=' then 'ExecStart=${expected_bin} --any --timeout=30')."
    return 0
  fi

  if [ "$(systemctl show -p NeedDaemonReload --value "$WAIT_ONLINE_UNIT" 2>/dev/null || echo no)" = "yes" ]; then
    warn "$WAIT_ONLINE_UNIT has unapplied unit changes on disk (run 'systemctl daemon-reload')."
  fi
}

verify_managed_units() {
  if [ -f /etc/apt/apt.conf.d/52-server-init ] && have systemctl; then
    local unit
    for unit in unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer; do
      if ! systemctl is-enabled "$unit" >/dev/null 2>&1; then
        warn "Automatic security updates unit '$unit' is disabled."
      fi
    done
  fi

  if ! in_container; then
    if [ -f /etc/systemd/logind.conf.d/99-server-init.conf ] && [ -d /etc/systemd/system ]; then
      local target
      for target in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
        if [ "$(readlink "/etc/systemd/system/$target" 2>/dev/null || true)" != "/dev/null" ]; then
          warn "Power target '$target' is not masked (/etc/systemd/system/$target)."
        fi
      done
    fi
    if [ -f /etc/systemd/system/cpu-performance-governor.service ] && have systemctl; then
      if [ "$(systemctl is-enabled cpu-performance-governor.service 2>/dev/null || true)" != "enabled" ]; then
        warn "cpu-performance-governor.service is disabled."
      fi
    fi
    if wait_online_unit_enabled; then
      verify_wait_online_dropin
    fi
  fi
}

verify_authorized_keys() {
  local f perm owner count ssh_dir dir_owner dir_perm home_owner home_perm strict_modes="yes"

  resolve_user_home
  if [ -z "$SSH_USER_HOME" ]; then
    detail "Home directory for '$OPT_USERNAME' is unknown; skipping the key check"
    return 0
  fi
  f="$(ssh_authorized_keys_path)"
  ssh_dir="$SSH_USER_HOME/.ssh"

  if [ -L "$ssh_dir" ] || [ -L "$f" ]; then
    [ "$OPT_SSH_KEY_ONLY" -eq 0 ] || die "Key-only SSH path is symlinked: $f"
    warn "SSH key path is a symlink ($f); sshd may refuse it."
    return 0
  fi

  count="$(ssh_count_keys)"
  if [ ! -s "$f" ] || [ "${count:-0}" -eq 0 ]; then
    local stubs
    stubs="$(ssh_count_cloudinit_stubs)"
    [ "$OPT_SSH_KEY_ONLY" -eq 0 ] || die "Key-only SSH is enabled but '$OPT_USERNAME' has no usable authorized_keys."
    if [ "${stubs:-0}" -gt 0 ]; then
      warn "$f only contains cloud-init forced-exit stub(s); direct SSH key login as '$OPT_USERNAME' is blocked until --pubkey is supplied or $f is updated."
    else
      detail "No authorized_keys for '$OPT_USERNAME'; sshd falls back to whatever it was already configured to accept"
    fi
    return 0
  fi

  if have sshd && sshd -T -C "user=$OPT_USERNAME,addr=127.0.0.1,host=127.0.0.1" 2>/dev/null | grep -qx 'strictmodes no'; then
    strict_modes="no"
  fi

  owner="$(stat -c '%U' "$f" 2>/dev/null || true)"
  perm="$(stat -c '%a' "$f" 2>/dev/null || true)"
  dir_owner="$(stat -c '%U' "$ssh_dir" 2>/dev/null || true)"
  dir_perm="$(stat -c '%a' "$ssh_dir" 2>/dev/null || true)"
  home_owner="$(stat -L -c '%U' "$SSH_USER_HOME" 2>/dev/null || true)"
  home_perm="$(stat -L -c '%a' "$SSH_USER_HOME" 2>/dev/null || true)"

  if [ -n "$owner" ] && [ "$owner" != "$OPT_USERNAME" ]; then
    [ "$OPT_SSH_KEY_ONLY" -eq 0 ] || die "Key-only SSH account has an unexpected authorized_keys owner: $owner."
    warn "$f is owned by '$owner', not '$OPT_USERNAME'; sshd will ignore it."
  elif [ -n "$perm" ] && [ "$perm" != "600" ] && [ "$perm" != "400" ]; then
    [ "$OPT_SSH_KEY_ONLY" -eq 0 ] || die "Key-only SSH account has unexpected authorized_keys permissions: $perm."
    warn "$f is mode $perm; sshd may refuse to read it. Expected 600."
  elif [ "$strict_modes" = "yes" ] && [ -n "$dir_owner" ] && [ "$dir_owner" != "$OPT_USERNAME" ] && [ "$dir_owner" != root ]; then
    [ "$OPT_SSH_KEY_ONLY" -eq 0 ] || die "Key-only SSH directory $ssh_dir has unexpected owner: $dir_owner."
    warn "$ssh_dir is owned by '$dir_owner'; sshd StrictModes will refuse keys."
  elif [ "$strict_modes" = "yes" ] && [[ "$dir_perm" =~ ^[0-7]+$ ]] && (( (8#$dir_perm & 022) != 0 )); then
    [ "$OPT_SSH_KEY_ONLY" -eq 0 ] || die "Key-only SSH directory $ssh_dir has unsafe permissions ($dir_perm; group/other writable)."
    warn "$ssh_dir is mode $dir_perm (group/world writable); sshd StrictModes will refuse keys."
  elif [ "$strict_modes" = "yes" ] && [ -n "$home_owner" ] && [ "$home_owner" != "$OPT_USERNAME" ] && [ "$home_owner" != root ]; then
    [ "$OPT_SSH_KEY_ONLY" -eq 0 ] || die "Key-only SSH home directory $SSH_USER_HOME has unexpected owner: $home_owner."
    warn "$SSH_USER_HOME is owned by '$home_owner'; sshd StrictModes will refuse keys."
  elif [ "$strict_modes" = "yes" ] && [[ "$home_perm" =~ ^[0-7]+$ ]] && (( (8#$home_perm & 022) != 0 )); then
    [ "$OPT_SSH_KEY_ONLY" -eq 0 ] || die "Key-only SSH home directory $SSH_USER_HOME has unsafe permissions ($home_perm; group/other writable)."
    warn "$SSH_USER_HOME is mode $home_perm (group/world writable); sshd StrictModes will refuse keys."
  else
    ok "$count authorized key(s) in place for '$OPT_USERNAME'"
  fi
  return 0
}

# =============================================================================
# Main
# =============================================================================
main() {
  init_fds
  parse_args "$@"
  setup_colors

  trap 'on_interrupt INT 130' INT
  trap 'on_interrupt TERM 143' TERM
  if [ "$TTY" -eq 1 ]; then
    trap 'detect_width' WINCH
  fi

  validate_args
  if [ "$OPT_DRY_RUN" -eq 0 ]; then
    [ "$(id -u)" -eq 0 ] || die "Must run as root."
    have flock || die "flock (util-linux) is required to prevent concurrent setup runs."
    [ ! -L /run/server-init.lock ] || die "Refusing a symlinked setup lock."
    exec 9>/run/server-init.lock
    flock -n 9 || die "Another setup run is already active."
  fi

  open_log
  RUN_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/server-init-state.XXXXXX" 2>/dev/null || true)"
  log "$SCRIPT_NAME v$SCRIPT_VERSION starting; args: $RAW_ARGS"

  # Disconnect stdin now that the script is parsed so child commands cannot
  # consume a piped invocation (curl ... | sudo bash).
  exec </dev/null

  plan_components
  if [ "$STEP_TOTAL" -eq 0 ] && [ "$ONLY_HAD_REMOVED" -eq 1 ]; then
    flush_deprecation_warnings
    warn "No active components remain to run; all requested components were removed."
    if [ "$OPT_VERBOSE" -eq 0 ]; then
      render_warnings
    fi
    ui_section "Summary" "$C_WARN"
    kv "Status" "NO-OP (all requested components were removed)" "$C_WARN"
    kv_raw "Log" "${LOG_FILE:-$LOG_HINT}" "$C_MUTED"
    if [ "$TTY" -eq 1 ]; then ui ""; fi
    log "RESULT: noop warnings=${#WARNINGS[@]}"
    exit 0
  fi

  preflight
  resolve_user_home

  ui_section "Steps" "$C_ACCENT"
  local name
  for name in "${TO_RUN[@]}"; do
    "fn_${name}"
  done
  step_finish

  if [ "$OPT_DRY_RUN" -eq 0 ]; then
    PUBLIC_IP="$(detect_public_ip)"
  fi

  CURRENT_STEP="summary"
  summary
}

main "$@"
