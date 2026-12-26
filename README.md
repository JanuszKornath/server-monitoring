# Useful beforehand
## Install Midnight Commander

```
sudo apt install mc
```

## Configure Postfix
### Install Postfix
```
sudo apt update
sudo apt install postfix mailutils libsasl2-modules -y
```
```
sudo nano /etc/postfix/main.cf
# gmail
relayhost = [smtp.gmail.com]:587

smtp_use_tls = yes
smtp_tls_security_level = encrypt
smtp_tls_CAfile = /etc/ssl/certs/ca-certificates.crt

smtp_sasl_auth_enable = yes
smtp_sasl_password_maps = hash:/etc/postfix/sasl_passwd
smtp_sasl_security_options = noanonymous
smtp_sasl_tls_security_options = noanonymous
```
```
sudo nano /etc/postfix/sasl_passwd
[smtp.gmail.com]:587 smth@gmail.com:APP_PASSWORD
sudo chmod 600 /etc/postfix/sasl_passwd
sudo postmap /etc/postfix/sasl_passwd
sudo systemctl restart postfix
sudo systemctl status postfix
```

### Set alias for root
```
sudo nano /etc/aliases
sudo newaliases
```

# Configuration

Server-specific values (Docker directory, thresholds, recipients, …) do not
belong in the scripts but in `/etc/server-monitoring/`. An update is then just a
matter of copying the new script over the old one; nothing has to be entered by
hand again.

```
/etc/server-monitoring/
├── common.conf                # shared by all scripts, e.g. MAIL_TO
├── auto-update.conf
├── disk_usage.conf
├── rsnapshot-error-mail.conf
└── smart-check.conf
```

A different directory can be set with the environment variable
`SERVER_MONITORING_CONFIG_DIR`, e.g. for a test run.

Every file is optional. Without one, the scripts behave exactly as before:
built-in defaults, mail to `root`. Commented templates for all files are in
[`config/`](config/):

```
sudo mkdir -p /etc/server-monitoring
sudo cp config/common.conf.example /etc/server-monitoring/common.conf
sudo cp config/disk_usage.conf.example /etc/server-monitoring/disk_usage.conf
sudo chown root:root /etc/server-monitoring/*.conf
sudo chmod 600 /etc/server-monitoring/*.conf
```

Values are applied in this order, later ones win:

1. default in the script
2. `common.conf`
3. the script's own file, e.g. `disk_usage.conf`
4. environment variable, e.g. `MAIL_MODE=reboot` in the crontab

The files are read as shell code (`source`) with root privileges. A file that
is not owned by root, or that is writable by group or others, is ignored with a
warning on stderr and in syslog (tag `server-monitoring`); the script then
continues with the remaining values. A non-numeric value where a number is
expected (e.g. `THRESHOLD`) is replaced by the default, also with a warning.

## Recipients

All scripts send to `MAIL_TO` (default `root`). It may hold several
recipients, separated by spaces or commas, and can be set once in
`common.conf` or per script:

```
MAIL_TO="monitoring"                         # local alias
MAIL_TO="admin@example.de, ops@example.de"   # several addresses
```

A local alias keeps the recipient list in one place per server. With Postfix:

```
# /etc/aliases
monitoring: root, admin@example.de, ops@example.de
```
```
sudo newaliases
```

## Notifications via ntfy (optional)

Besides mail, every script can push its messages to an
[ntfy](https://ntfy.sh) server. ntfy is optional: as long as it is not
configured, nothing changes.

```
# /etc/server-monitoring/common.conf
NOTIFY="mail ntfy"                       # mail | ntfy | "mail ntfy"
NTFY_URL="https://ntfy.example.de"
NTFY_TOPIC="server"
NTFY_TOKEN="tk_..."                      # only if the server requires auth
NTFY_MIN_PRIORITY=1                      # no ntfy below this priority
MAIL_MIN_PRIORITY=1                      # no mail below this priority
NTFY_INFO_TOPIC=""                       # optional topic for non-critical messages
NTFY_INFO_MAX_PRIORITY=3                 # up to this priority, use NTFY_INFO_TOPIC
```

`NOTIFY` can also be set per script, e.g. only `smart-check.conf` with
`NOTIFY="mail ntfy"`. Messages are sent as JSON with `curl` (timeout 10 s); the
token is passed as a bearer header via a file descriptor, so it does not show up
in the process list. Keep `common.conf` at `chmod 600` because of the token.

ntfy never breaks a script:

- `NTFY_URL` or `NTFY_TOPIC` missing, `curl` not installed, or an unknown
  channel in `NOTIFY`: warning, ntfy is skipped, mail as usual.
- Server unreachable or returns an error: warning (stderr and syslog), the
  script carries on.
- If sending to ntfy fails, the message is sent by mail instead, so it is not
  lost — even if `mail` is not in `NOTIFY` or the priority is below
  `MAIL_MIN_PRIORITY`.

Priorities and tags:

| Script | Message | Priority |
|---|---|---|
| `smart-check.sh` | `KRITISCH` | 5 urgent |
| `smart-check.sh` | `WARNUNG` | 4 high |
| `smart-check.sh` | `HINWEIS` | 3 default |
| `smart-check.sh` | daily report without findings | 2 low |
| `auto-update_debian.sh` | reboot required | 4 high |
| `auto-update_debian.sh` | updates installed | 3 default |
| `disk_usage.sh` | threshold exceeded | 5 urgent |
| `rsnapshot-error-mail.sh` | new errors in the log | 5 urgent |

`NTFY_MIN_PRIORITY` and `MAIL_MIN_PRIORITY` filter each channel independently.
`NTFY_MIN_PRIORITY=3` suppresses the daily SMART report without findings on
ntfy; the mail still goes out if `mail` is in `NOTIFY` and `MAIL_MIN_PRIORITY`
allows it.

To get everything on ntfy but only critical findings by mail:

```
NOTIFY="mail ntfy"
MAIL_MIN_PRIORITY=5    # mail only for SMART KRITISCH, full disk, rsnapshot errors
```

To keep informational messages out of the alert topic, set `NTFY_INFO_TOPIC`.
Messages up to `NTFY_INFO_MAX_PRIORITY` (default 3) then go there instead of
`NTFY_TOPIC` — for example the SMART report with `HINWEIS`, whose unchanged
`UDMA_CRC_Error_Count` would otherwise show up in the alert topic every day.
`NTFY_MIN_PRIORITY` is applied first, so with `NTFY_MIN_PRIORITY=3` the daily
report without findings (2) still goes nowhere:

```
NTFY_TOPIC="homelab-alerts"
NTFY_INFO_TOPIC="homelab-info"
NTFY_MIN_PRIORITY=3
```

A message that both thresholds filter out goes nowhere — deliberately. A
filtered message is not a failure and does not trigger the mail fallback. ntfy shows the plain
text summary only — the HTML SMART report stays a mail. Messages longer than
about 3800 bytes are shortened at a line boundary.

`MAIL_MODE` of `auto-update_debian.sh` applies to ntfy as well: with
`reboot`, ntfy only reports pending reboots.

# auto-update_debian.sh

Installs APT, Snap and Docker updates and reports by mail to `MAIL_TO`
(default `root`) what was installed. By default the mail is only sent when something actually happened or
a reboot is pending — a run without updates stays silent. With `MAIL_MODE=reboot`
you only get a mail when a reboot is required (see below).

For Docker the script looks for `docker-compose.yml` in `DOCKER_DIR` itself and
up to two directory levels below it, pulls the images and restarts the stacks. Only what was
really recreated is counted.

## Configure

In `/etc/server-monitoring/auto-update.conf` (template:
[`config/auto-update.conf.example`](config/auto-update.conf.example)):

```
DOCKER_DIR="/srv/docker"      # path to the Docker projects
MAIL_MODE="all"               # when to send a mail: all | reboot
MAIL_TO="root"                # only if different from common.conf
```

`MAIL_MODE` controls when a mail is sent:

| Value    | Mail is sent …                                                  |
|----------|-----------------------------------------------------------------|
| `all`    | after every run that installed updates, or if a reboot is pending (default) |
| `reboot` | only if a reboot is required                                    |

`MAIL_MODE` can also be set in the crontab; that takes precedence over the
config file:

```
0 15 */4 * * MAIL_MODE=reboot /usr/local/bin/auto-update.sh >> /var/log/auto-update.log 2>&1
```

An invalid value is logged and treated as `all`.

If `/var/run/reboot-required` exists, the mail also points out the pending
reboot. The reboot itself is not performed.

## Make script executable

In this repository the script is named `auto-update_debian.sh`; under
`/usr/local/bin` it is deployed as `auto-update.sh`.

```
chmod +x /usr/local/bin/auto-update.sh
```
## Implement cronjob
```
sudo crontab -e
```
```
MAILTO=""
#Serverupdates machen
0 15 */4 * * /usr/local/bin/auto-update.sh >> /var/log/auto-update.log 2>&1
```

Every output line is prefixed by the script itself with a timestamp in the
format `[YYYY-MM-DD HH:MM:SS]`, so the log file stays readable across runs.
Nothing further is needed in the crontab.

## Set logrotation

```
sudo nano /etc/logrotate.d/auto-update
```
```
/var/log/auto-update.log {
    su root adm
    weekly
    rotate 5
    maxsize 1M
    compress
    delaycompress
    missingok
    notifempty
    create 640 root adm
}
```

The cron job appends to the log with `>>` and exits, so no process keeps the
file open — plain rotation is enough, `copytruncate` is not needed.

## Restart services after updates (recommended)

The script installs updates but does not restart anything. A running daemon
keeps the old binaries and libraries in memory until it is restarted, so a
security fix is only in effect once the affected services have been restarted.

`needrestart` hooks into APT and does exactly that after every
`apt-get upgrade`/`dist-upgrade` — whether it is triggered by this script,
`unattended-upgrades` or by hand.

- **Debian** does not install it by default.
- **Ubuntu** server installs ship it and restart automatically from the APT
  hook. Minimal images and LXC templates may lack it — check with
  `dpkg -s needrestart`.

### Install

```
sudo apt install needrestart -y
echo "\$nrconf{restart} = 'a';" | sudo tee /etc/needrestart/conf.d/50-autorestart.conf
sudo needrestart -r a
```

`'a'` restarts automatically; without it needrestart only asks or lists. On
Ubuntu the file merely pins what the APT hook does anyway. The last line
restarts everything that is already running outdated code right now.

### Exceptions

- **Proxmox VE / PBS:** Proxmox packages restart their own services during the
  update. Automatic restarts of `pve-cluster` or `corosync` are risky,
  especially in a cluster — use `'l'` (list only) there instead of `'a'`.
- **Services that must not be interrupted:** only exclude a service if even a
  restart of a few seconds really hurts. The default is fine for most — the
  script runs at a fixed, quiet time, and many services (e.g. Plex) bundle most
  of their libraries and are restarted by their own package updates anyway.
  An excluded service keeps running outdated code after a security update
  until it is restarted by hand, so weigh that against the interruption.
  Example, with `<service>` as the systemd unit name:
  ```
  echo '$nrconf{override_rc}{qr(^<service>)} = 0;' | sudo tee /etc/needrestart/conf.d/60-exclude.conf
  ```
- **Docker hosts:** nothing to do. The default configuration already excludes
  `docker` (`qr(^docker) => 0` in `/etc/needrestart/needrestart.conf`), so
  needrestart never restarts the Docker daemon and with it all containers.

### Not covered

- **Kernel updates** still need a reboot; the mail of this script points that
  out.
- The script discards the output of `apt-get`, so which services were
  restarted does not show up in the mail or in `/var/log/auto-update.log`.

# disk_usage.sh

Checks the usage of all mount points and sends a mail as soon as one exceeds
the threshold. The mount points are determined via `df`; `tmpfs`, `udev`,
`overlay` and loop devices (`/dev/loop*`, e.g. snap packages) are left out.

The alert names the mount point, the device behind it (`/dev/sdb1`), and the
physical disk the device sits on (`/dev/sdb`) — LVM and device-mapper layers
are resolved via `lsblk`, so `/dev/mapper/pbs-root` is reported as `/dev/sda`.
The disk line is omitted where it adds nothing: whole-disk devices, and mounts
with no block device behind them (ZFS, NFS, FUSE).

Every run is logged, even when no mail was necessary — the log file is
therefore a continuous record of usage, not just an error log.

Mail is sent through `sendmail -t` and retried on failure.
The subject starts with `KRITISCH` and the mail carries `X-Priority: 1` and
`Importance: High`, matching priority 5 (urgent) on ntfy.

## Configure

In `/etc/server-monitoring/disk_usage.conf` (template:
[`config/disk_usage.conf.example`](config/disk_usage.conf.example)):

```
THRESHOLD=90                         # threshold in percent
THRESHOLDS=(["/"]=85)                # optional: different threshold per mount point
MAIL_TO="root"                       # only if different from common.conf
LOGFILE="/var/log/disk_usage.log"
MAX_RETRIES=3                        # send attempts
RETRY_INTERVAL=60                    # seconds between attempts

WHITELIST=("/" "/boot" "/var")       # always monitored, if present
BLACKLIST=("/snap" "/run" "/tmp" "/etc/pve" "/sys/firmware/efi/efivars")    # never monitored
```

`THRESHOLDS`, `WHITELIST` and `BLACKLIST` are bash arrays and can therefore only
be set in the config file, not as environment variables. Setting `WHITELIST` or
`BLACKLIST` replaces the default list completely.

`THRESHOLDS` overrides `THRESHOLD` for individual mount points, e.g. to warn
early about a small root partition while large data disks may fill up further.
Write the mount point exactly as `df` shows it; the entry applies only to that
mount point, not to anything mounted below it. Set it without `declare` — a
`declare -A` in the config file would have no effect. An override also takes
precedence over a `THRESHOLD` set as an environment variable.

The blacklist beats the whitelist: a mount point listed in both is not
monitored. Blacklist entries also cover everything below them, so `/snap`
excludes `/snap/core22/1234` as well. Whitelist paths that do not exist on the
host are skipped silently.

A whitelist entry that is not a mount point of its own (`/var` on a system
without a separate `/var` partition) resolves to the filesystem containing it
and is reported once, under that filesystem's actual mount point.

`/etc/pve` (the Proxmox VE cluster filesystem, a FUSE mount) and
`/sys/firmware/efi/efivars` (UEFI NVRAM, an efivarfs mount) are excluded by
default: neither reports a meaningful capacity, so their usage percentage is
not an actionable signal.

## Make script executable
```
chmod +x /usr/local/bin/disk_usage.sh
```
## Implement cronjob
```
sudo crontab -e
```
```
MAILTO=""
#Auslastung der Festplatten messen
30 4 * * * /usr/local/bin/disk_usage.sh 2>&1
```

## Set logrotation

```
sudo nano /etc/logrotate.d/disk_usage
```
```
/var/log/disk_usage.log {
    su root adm
    weekly
    rotate 5
    maxsize 1M
    compress
    delaycompress
    missingok
    notifempty
    create 640 root adm
}
```

`maxsize` instead of `size`: `size` is mutually exclusive with the time
directives — with `size 1M` the `weekly` above would be ignored and the log
would rotate purely by size. `maxsize 1M` keeps the weekly rotation and adds an
early rotation as soon as the log exceeds 1 MB in between.

`su root adm` tells logrotate which user/group to rotate as. Debian and Ubuntu
both already set a global `su` in `/etc/logrotate.conf` — Debian `su root adm`,
Ubuntu `su root syslog`, because `/var/log` is owned by `root:syslog` there — so
on a stock system the line is belt-and-braces. It overrides the global default
for this one block, which is harmless: rotation runs as `root` either way, and
the group of the new log file is pinned by `create 640 root adm` regardless.

The line becomes mandatory where *no* `su` is set at all and `/var/log` is
writable by a group other than `root` (a trimmed `logrotate.conf`, or a distro
that ships none). Logrotate then refuses the file with *"parent directory has
insecure permissions"* — any `su` directive switches that check off.

# rsnapshot-error-mail.sh

Scans the rsnapshot log for `ERROR` lines and sends a mail when it finds any.
Only what is new **since the last run** is reported, so a one-off error lands
in the mailbox exactly once instead of again on every following run.

The backup level (`ALPHA`, `BETA`, …) is taken from the last `started` line of
the log (the field right before `started`) and appears in the subject; if it cannot be determined it reads
`UNKNOWN`. The mail also carries the last 20 log lines.

If the log does not exist, the script exits silently.

## Configure

In `/etc/server-monitoring/rsnapshot-error-mail.conf` (template:
[`config/rsnapshot-error-mail.conf.example`](config/rsnapshot-error-mail.conf.example)):

```
LOG_FILE="/var/log/rsnapshot.log"     # "logfile" in /etc/rsnapshot.conf
STATEFILE="/var/tmp/rsnapshot_check.state"
MAIL_TO="root"                        # only if different from common.conf
```

## Make script executable

```
chmod +x /usr/local/bin/rsnapshot-error-mail.sh
```

## Implement cronjob

The job belongs **after** the rsnapshot run, otherwise it inspects the log
before the backup has written to it.

```
sudo crontab -e
```
```
MAILTO=""
#rsnapshot-Log auf Fehler prüfen
30 3 * * * /usr/local/bin/rsnapshot-error-mail.sh
```

Progress is tracked by position in the log: the state file records up to which
line the log was read, plus a checksum of exactly that line. If something else
is found there on the next run, the log was rotated and it is read from the
start. Every log line is therefore examined exactly once — there is no window
boundary an error could fall between.

The first run after the switch from the earlier timestamp-based state file
reports the errors currently in the log once.

The state file lives under `/var/tmp`. If the system cleans out `/var/tmp` the
marker is lost and the next run reports all errors in the log again. To avoid
that, set `STATEFILE` to a path under `/var/lib` in the config file.

Not covered: errors written after the last check and rotated away before the
next one are no longer in the current log. The check job should therefore sit
closer in time to the backup than to the log rotation.

# smart-check.sh

Reads the SMART values of all disks and sends an HTML report to `MAIL_TO`
(default `root`). The
subject reflects the finding, so a failing disk does not look like an ordinary
daily report in the inbox.

## Install smartmontools

```
sudo apt install smartmontools -y
```

## Make script executable

```
chmod +x /usr/local/bin/smart-check.sh
```

## Configure

Optional, in `/etc/server-monitoring/smart-check.conf` (template:
[`config/smart-check.conf.example`](config/smart-check.conf.example)):

```
DATA_DIR="/var/lib/smart-summary"     # history and latches
HISTORY_RUNS=7                        # runs in the history window
CLEAR_RUNS=3                          # clean runs that lift a latch
MAIL_TO="root"                        # only if different from common.conf
```

## Implement cronjob

The script needs root privileges, otherwise `smartctl` reads nothing. The
cronjob therefore belongs in root's crontab.

```
sudo crontab -e
```
```
MAILTO=""
#SMART-Werte der Platten prüfen
0 6 * * * /usr/local/bin/smart-check.sh
```

A **daily** run is the assumption the assessment is built on: the history
window spans 7 runs, so one week, and the persistence rule takes effect after
3 runs, so three days. Checking less often stretches these periods
accordingly.

## Assessment

The status names below are the literal values the script writes into the mail.

| Attribute | WARNUNG | KRITISCH |
|---|---|---|
| SMART overall-health | – | `FAILED` |
| `Reallocated_Sector_Ct` (5) | from 1 | above 50, or growth of 10 or more within the window |
| `Current_Pending_Sector` (197) | from 1 | above 10, or above 0 in 3 consecutive runs |
| `Offline_Uncorrectable` (198) | from 1 | above 10, or above 0 in 3 consecutive runs |
| `Reported_Uncorrect` (187) | from 1 | above 10, or growth of 5 or more within the window |
| `Command_Timeout` (188) | from 1 | above 10, or growth of 5 or more within the window |
| `UDMA_CRC_Error_Count` (199) | growth since the last run | never |

`KRITISCH` means "replace the disk", `WARNUNG` means "keep an eye on it". A
single pending sector often disappears by itself once the sector is written to
again — it only becomes critical when it stays, or when many accumulate.

`UDMA_CRC_Error_Count` does not count media errors but transfer errors on the
SATA bus: cable, connector, backplane. The remedy is reseating, not replacing.
The counter is never reset, which is why only growth warns; an old, unchanged
value appears as a mere notice.

On a critical finding the mail additionally carries `X-Priority: 1` and
`Importance: High`.

## Critical latch

A finding that was once critical stays critical until it is demonstrably
resolved. Without that, a disk would become unremarkable again merely because
the triggering growth scrolled out of the history window.

The latch is lifted in three ways:

1. **Replacement.** History and latch are keyed by serial number, not by
   kernel name. A new disk therefore starts with a clean state.
2. **Values back to normal.** Once all triggering attributes read 0 for 3
   consecutive runs, the latch lifts itself. Monotonic counters such as
   `Reallocated_Sector_Ct` never reach 0 again — those latches deliberately do
   not expire on their own.
3. **Acknowledgement** after a repair, see below.

```
sudo /usr/local/bin/smart-check.sh --status            # show latches in place
sudo /usr/local/bin/smart-check.sh --clear /dev/sda    # after replacement or repair
sudo /usr/local/bin/smart-check.sh --clear-all
sudo /usr/local/bin/smart-check.sh --help
```

`--clear` also accepts the kernel name (`sda`) or the serial number, and finds
an already removed disk through the stored serial. It is not a mute switch: if
the values are still critical, the next run sets the latch again right away.

## Data directory

History and latches live under `/var/lib/smart-summary`, per disk as
`<serial>.history` and `<serial>.state`. The directory is created on the first
run. State files of removed disks stay behind and can be deleted by hand when
no longer wanted.
