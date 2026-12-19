# Maintenance and validation

User commands and defaults: [README.md](README.md).

## CLI compatibility

The entire suite lives in a single self-contained file, `lib/ubuntu-setup.sh`.
The primary CLI uses `--skip` for component selection and `--local` for LAN SSH
access on physical desktops/laptops. Existing unattended workflows continue to
work:

- `--exclude` aliases `--skip`; `--only` remains available for targeted runs.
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

- `safety.sh`: CLI validation, deprecated component/flag handling, error log
  file output and full path reporting, atomic/failed writes, symlinks, firewall
  preservation, rescue passwords, unified power configuration, Bash syntax, and
  truncated-download safety.
- `ui.sh`: instance classification, plain ASCII non-TTY output, interactive
  UTF-8 TTY box geometry and responsive wrapping, locale/`NO_COLOR` gating,
  verbose nesting, live spinner exit/cursor handling, warning summaries,
  subshell recovery messages, and fatal error file logging.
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
  exit even under `|| true`. It stages beside the destination and atomically
  renames; symlinked destination files are refused.
- `flock` serialises modifying runs. APT waits for dpkg locks without stopping
  another updater. Setup never waits for its own cloud-init parent.
- Explicit SSH changes snapshot configuration and restore it after validation
  or restart failure. Provider firewalls and actual remote login are outside
  these checks. Default runs retain ports and socket bind addresses.
- `--ssh-key-only` disables password/keyboard-interactive SSH while retaining
  root public-key login (`prohibit-password`), PAM, and the console password.
  Existing conflicting policies fail validation.
- `--lockdown-interface` installs a separate mangle/PREROUTING guard before
  component installations. It filters both host and forwarded traffic on the
  named interfaces. Address-family transactions are separate; existing
  connections and network control traffic remain allowed. Private interfaces
  are untouched. Reloading guards avoids restarting dependent services.
- Existing container workloads and unfamiliar listeners (including ports 80 and
  443) prevent automatic firewall baseline changes.
- Root password locking is never inferred from key-file presence.
