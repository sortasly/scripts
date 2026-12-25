# Maintenance and validation

User commands and defaults: [README.md](README.md).

## CLI compatibility

The entire suite lives in a single self-contained file, `lib/ubuntu-setup.sh`.
The primary CLI uses `--skip` for component selection and `--local` for LAN SSH
access on physical desktops/laptops. Existing unattended workflows continue to
work:

- `--exclude` aliases `--skip`; `--only` remains available for targeted runs.
- Value options accept both `--option=VALUE` and `--option VALUE`; short flags
  `-h`, `-V`, `-n`, and `-v` alias `--help`, `--version`, `--dry-run`, and
  `--verbose`.
- Removed software components (`docker`, `dokploy`, `cloudflared`, `bun`) are
  warned and ignored in `--skip`, `--exclude`, and `--only`. An `--only` list
  containing only removed components logs a warning and exits 0 as a no-op.
- Legacy UI/installer/module flags (`--ui=*`, `--ui-allow=*`, `--ui-public`,
  `--reinstall-dokploy`, `--base=*`) are warned and ignored. `--ui=local` maps
  to `--local` with a deprecation warning.
- Existing hostname/timezone, auto-reboot, snapd removal, firewall reset,
  verbose, and colour options remain supported.

Mixed skip/only selection and unknown component typos are still rejected.
Repeated skip lists combine so a later argument cannot silently re-enable a
step.

## Checks

Run on Linux:

```bash
bash tests/safety.sh
bash tests/ui.sh
sudo bash tests/local-ssh.sh
sudo bash tests/ingress.sh
sudo bash tests/ssh-login.sh
shellcheck -S warning -e SC2034,SC1090 lib/ubuntu-setup.sh tests/*.sh
git diff --check
```

- `safety.sh`: CLI validation (`--opt=val` and `--opt val`), multi-source
  `--pubkey` (`@file`/path, `github:USER`, `https://`, fail-closed HTML/HTTP
  rejection), read-only `--only=verify` preflight and sysctl drift detection,
  deprecated component/flag handling, error log file output and full path
  reporting, atomic/hidden-dotfile/failed writes, symlinks, interface-scoped
  IPv6 loopback firewall preservation, cloud-init root forced-command stub
  neutralisation and key deduplication, `AllowUsers`/`DenyUsers` lockout checks,
  `/etc/hosts` FQDN/idempotent updates, swap filesystem guards, anchored
  unattended-upgrades blacklists, rescue passwords, unified power configuration,
  `systemd-networkd-wait-online` boot-stall drop-in and drift checks, Bash
  syntax, and truncated-download safety.
- `ui.sh`: instance classification, plain ASCII non-TTY output, interactive
  UTF-8 TTY box geometry and responsive step/warning wrapping, `--only=verify`
  `AUDIT` mode framing, multi-byte UTF-8 width and truncation safety under `C`
  and UTF-8 locales, `NO_COLOR` gating, verbose nesting, live spinner
  exit/cursor handling, warning summaries, subshell recovery messages, and fatal
  error file logging.
- `local-ssh.sh`: real OpenSSH policy checks in a mount namespace; hardware
  gating, LAN scope, key appends, retained ports/socket addresses, reruns,
  dry-run, and rollback. Requires root, OpenSSH, and mount namespaces.
- `ingress.sh`: public interface filtering, SSH allowlists, translated ports,
  internal traffic, outbound replies, failed updates, and rule drift. Requires
  root, iproute2, iptables, curl, Python, and namespaces. IPv6 tests explicitly
  skip when the kernel disables IPv6.
- `ssh-login.sh`: actual root command execution with an RSA-4096 key and
  rejection of a password-only client. Uses isolated account files with PAM
  disabled; production PAM/account behaviour still requires a target login test.

Systemd service operations are mocked; `ssh-login.sh` starts its own isolated
sshd. Tests do not change host configuration.

## Implementation boundaries

- `ubuntu-setup.sh` is self-contained with `main "$@"` as its final line, so a
  truncated `curl | bash` stream exits without executing any provisioning steps,
  and there is no secondary module fetch or version-skew window on deploy.
- Every run writes timestamped logs to
  `/var/log/server-init/ubuntu-setup-<timestamp>-<pid>.log` (or a `mktemp` file
  in `${TMPDIR:-/tmp}` when `/var/log/server-init` is unavailable), keeping up
  to 20 recent files. `SETUP_LOG_DIR` overrides the directory. Any fatal error
  prints the last 20 log lines (when present) and the full absolute log path to
  standard error.
- `write_file` returns 0 for changed content, 1 for unchanged. Real failures
  exit even under `|| true`. It stages into a hidden dotfile beside the
  destination (`.<name>.tmp.XXXXXX`, ignored by `.d` scanners if interrupted)
  and atomically renames; symlinked destination files are refused.
- `flock` serialises modifying runs. APT waits for dpkg locks and running
  `unattended-upgrade` runs without stopping another updater. Setup never waits
  for its own cloud-init parent.
- Base utilities stick to `main`-pocket packages (`bind9-dnsutils` rather than
  obsolete `universe` transitional packages) so minimal Ubuntu images without
  `universe` succeed cleanly.
- Explicit SSH changes snapshot configuration and restore it after validation
  or restart failure. Provider firewalls and actual remote login are outside
  these checks. Default runs retain ports and socket bind addresses. Explicit
  `--ssh-port` changes also update any existing managed `server-init-ingress`
  guard and `90-server-init.local` fail2ban jail on targeted reruns.
- `--ssh-key-only` disables password/keyboard-interactive SSH while retaining
  root public-key login (`prohibit-password`), PAM, and the console password.
  Existing conflicting policies (including `AllowUsers`, `DenyUsers`,
  `AllowGroups`, and `DenyGroups` exclusions) fail validation and trigger
  rollback. Cloud-init `Please login as the user ...` forced-exit stubs are not
  counted as usable keys and are automatically neutralised when the matching
  key is explicitly authorised via `--pubkey`.
- `--pubkey` accepts an inline OpenSSH key, a readable local key file (`@path`
  or `/path`, `./path`, `../path`, max 64 KiB), `github:<username>`, or an
  `https://` key URL (cleartext `http://` is refused). Every non-comment line
  must match OpenSSH public-key syntax and pass `ssh-keygen -lf` before any key
  is installed or `sshd` is reconfigured.
- `--only=verify` runs in read-only `AUDIT` mode: preflight skips package
  bootstrap, `apt` lock waiting, and NTP service mutation, while `verify`
  checks persisted SSH policies (`00-server-init-auth.conf` and local LAN SSH
  blocks), active listeners, `authorized_keys` `StrictModes`, UFW/ingress rules,
  fail2ban jails and port coverage, live `/proc/sys` drift against managed
  `sysctl.d` drop-ins, sleep target masks, `systemd-networkd-wait-online`
  boot-stall drop-ins, and `unattended-upgrades` timers.
- `--lockdown-interface` installs a separate mangle/PREROUTING guard before
  component installations. It filters both host and forwarded traffic on the
  named interfaces. Address-family transactions are separate; existing
  connections and network control traffic remain allowed. Private interfaces
  are untouched. Reloading guards avoids restarting dependent services.
- Existing container workloads and unfamiliar listeners (including ports 80 and
  443) prevent automatic firewall baseline changes.
- Root password locking is never inferred from key-file presence.
