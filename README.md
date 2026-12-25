# Ubuntu Server Setup

Self-contained unattended Debian/Ubuntu bootstrap for VPSs, VMs, systemd CTs,
rack servers, and laptops. Run as root. No flags are required:

```bash
curl -fsSL https://lilsnibbi.dev/scripts/ubuntu-setup.sh | sudo bash
```

From a checkout: `sudo bash lib/ubuntu-setup.sh`. Preview with `--dry-run`.

Every run writes full timestamped output and command logs to
`/var/log/server-init/ubuntu-setup-<timestamp>-<pid>.log` (or a secure `/tmp`
fallback when `/var/log/server-init` is not writable). Up to 20 recent logs are
retained automatically. On any error, the script prints the last 20 log lines
and the full path to the log file on standard error.

Interactive UTF-8 terminals display a framed overview header, adaptive colors
(honouring `NO_COLOR` and `--no-color`), aligned per-step outcomes (`DONE`,
`PLAN`, `SKIP`, `NOTE`, `FAIL`) with timings, live non-wrapping spinners during
long operations, wrapped grouped warnings, and a final summary. Non-TTY streams
and non-UTF-8 locales automatically fall back to clean plain ASCII with no ANSI
escapes. Pass `--verbose` to print nested per-step detail lines on the console
as well.

List everything you can skip:

```bash
curl -fsSL https://lilsnibbi.dev/scripts/ubuntu-setup.sh | bash -s -- --list
```

Skip selected components, fetch keys from GitHub, or audit an existing host:

```bash
curl -fsSL https://lilsnibbi.dev/scripts/ubuntu-setup.sh | sudo bash -s -- --skip=ssh,fail2ban
curl -fsSL https://lilsnibbi.dev/scripts/ubuntu-setup.sh | sudo bash -s -- --pubkey=github:YOUR_GITHUB_USER --ssh-key-only
curl -fsSL https://lilsnibbi.dev/scripts/ubuntu-setup.sh | sudo bash -s -- --only=verify
```

## Defaults

- Preserve existing SSH authentication, listening ports, keys, and root
  password. The account defaults to `root`; no keys or passwords are generated.
- Upgrade packages without removals or forced early phased updates. Upgrades
  can restart services; run during an appropriate maintenance window.
- Preserve firewall policy on existing container hosts and hosts with additional
  listening services. Otherwise configure UFW, retaining existing rules and
  active defaults.
- Preserve existing swapfiles, package blacklists, and operator-owned fail2ban
  `jail.local` policies. Never lock the root rescue password.
- Set UTC (unless `--timezone` overrides it), enable security updates (automatic
  rebooting off by default), and apply unified power and boot tuning on
  non-container hosts: disable lid/idle sleep in logind (reloaded immediately
  where systemd supports live logind reload, otherwise active after reboot),
  mask suspend/hibernate targets, set available CPU governors to `performance`
  at boot, disable Wi-Fi power saving on wireless interfaces via systemd, udev,
  and NetworkManager (no-op on machines without cpufreq or Wi-Fi hardware), and
  cap enabled `systemd-networkd-wait-online.service` boot waits to 30 seconds on
  `--any` online interface via a systemd drop-in without modifying Netplan YAML.

One modifying run executes at a time via `flock`. Package contention times out
without killing another updater. Failed configuration writes stop the run
instead of silently reporting success.

## Options

Options that take a value accept either `--option=VALUE` or `--option VALUE`.

| Option | Purpose |
| :--- | :--- |
| `--skip=a,b` | Skip any components listed by `--list`. Repeated lists combine. |
| `--only=a,b` | Run only the named components (`--only=verify` runs a read-only compliance & drift audit). |
| `--list` | List every skippable component and exit without changing the host. |
| `--dry-run`, `-n` | Preview without applying provisioning commands. |
| `--username=NAME` | Login account; default `root`. New accounts receive passwordless sudo. |
| `--pubkey=SOURCE` | Validate and install SSH key(s): inline `"ssh-..."`, `@/path/file` (or `/path/file`), `github:USER`, or `https://...`. |
| `--ssh-port=N` | Change the SSH port (and sync managed lockdown/fail2ban rules); otherwise preserve existing ports. |
| `--ssh-key-only` | Require a supplied key; disable SSH passwords, retain root key login. |
| `--local` | Allow LAN (RFC1918) SSH passwords on confirmed physical desktops/laptops. |
| `--lockdown-interface=IFACE[,IFACE]` | Block public service ingress on named interfaces before container NAT. |
| `--ssh-allow=CIDR[,CIDR]\|none` | IPv4 SSH source allowlist for lockdown; `none` blocks public SSH too. |
| `--hostname=NAME` | Set system hostname and update `127.0.1.1` in `/etc/hosts` (with FQDN short alias). |
| `--timezone=TZ\|keep` | Set a validated TZif timezone (default `UTC`, or `keep` to preserve current). |
| `--auto-reboot=HH:MM` | Enable automatic unattended-upgrades reboot at a 24-hour time (e.g. `03:30`). |
| `--remove-snapd` | Purge `snapd` during `tuning` and pin APT against reinstallation. |
| `--reset-firewall` | Force-reset UFW rules before applying baseline firewall policy. |
| `--verbose`, `-v` | Print nested per-step details on the console in addition to the log file. |
| `--no-color` | Disable ANSI colors (also honours `NO_COLOR`). |
| `--help`, `-h` | Show usage. |
| `--version`, `-V` | Show version. |

Older flags and removed software components (`docker`, `dokploy`, `cloudflared`,
`bun`, `--ui=*`, `--ui-allow`, `--ui-public`, `--reinstall-dokploy`, `--base=*`)
are warned and ignored so existing unattended workflows continue to pass. See
[compatibility](INFO.md#cli-compatibility).

A new non-root account needs a supplied key or a separately set password before
login. After an explicit port change, verify a new SSH session before
disconnecting; provider firewalls must also permit it.

## Dedicated server public-interface lockdown

To restrict public interfaces before container NAT while allowing only a fixed
admin IPv4 source for SSH:

```bash
sudo bash lib/ubuntu-setup.sh \
  --lockdown-interface=PUBLIC_INTERFACE \
  --ssh-allow=YOUR_ADMIN_PUBLIC_IPV4/32 \
  --skip=ssh,tuning
```

Add `--dry-run` to preview first. `ip -br address` helps identify interfaces;
include every interface carrying public traffic, including IPv6. For no public
SSH, use `--ssh-allow=none` from the provider console or after establishing
private management.

## Components

Execution order: `update`, `base`, `ssh`, `firewall`, `fail2ban`, `hardening`,
`tuning`, `swap`, `unattended`, `verify`. Use `--list` for descriptions.

Skipping `ssh` or `firewall` also omits OpenSSH or UFW from the base package
installation. Prerequisites (`curl`, CA certificates) precede components,
including partial runs. CTs need systemd; optional kernel and hardware settings
are applied only where supported.

See [INFO.md](INFO.md) for testing and implementation boundaries.
