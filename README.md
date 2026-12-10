# Snorlaxd

Snorlaxd is a Linux media automation script and watcher. The installer separates
shared program files from configuration and runtime data that belong to one
server.

## Install from GitHub

Run this on the server:

```bash
curl -fsSL https://raw.githubusercontent.com/alittler/Snorlaxd/main/install.sh | bash
```

The installer downloads the matching source archive, checks the platform and
required commands, then uses `sudo` when system directories need elevated
permissions. If `inotifywait` is missing, it runs `apt-get update` and installs
`inotify-tools` on Debian/Ubuntu before configuring the systemd service. The
watcher checks for `inotifywait` again when it starts. Other Linux distributions
need `inotify-tools` installed with their package manager. The installer enables
the systemd service, but does not start it automatically. Daily Snorlaxd
update checks are enabled by default; Linux package upgrades are not automatic.

Install other runtime tools separately as needed: FileBot for sorting, `curl`
and `jq` for qBittorrent/media-server API actions, and Python 3 with `requests`
and `ffprobe` for subtitle audits. `smartmontools` enables optional SMART disk
health reporting. The installer reports missing optional tools; it does not
install those packages or FileBot.

## Updates and notifications

The main menu's **Mounted Drives & Pipeline** section shows the detected Linux
distribution. The **Software Updates** section shows the number of available
Linux package updates and whether a Snorlaxd update is available. The Snorlaxd
count checks GitHub without installing anything. The Software Updates page
shows the installed abbreviated commit ID, last-updated time, daily
auto-update state, and update counts. The status bar shows Snorlaxd update
availability. Linux package updates use apt on
Debian/Ubuntu, dnf or yum on Fedora/RHEL-family distributions, pacman on Arch,
apk on Alpine, and zypper on openSUSE. They run only when explicitly requested;
the updater does not reboot the server. Linux and combined updates can be
launched as a systemd background job from the menu, so they continue if the
terminal closes; the menu prints a
`journalctl` command for following the job's output. A separate boot-time check
compares the installed commit hash to GitHub and reports available Snorlaxd
updates without installing them. You can also run that check from the Software
Updates menu.

The qBittorrent Downloads submenu contains options to add an HTTP(S) torrent
URL or magnet link and to download a test torrent. Library & Folder Maintenance
contains the option to permanently clear the configured Finished folder; it
requires typing the full folder path to confirm, and the folder itself is kept.

Diagnostics includes a read-only Storage & Pipeline Health Check. It checks
filesystem capacity (warning at 85%, critical at 95% by default), configured
tracked mounts, available SMART and filesystem scrub status, qBittorrent stalled
downloads, configured Plex/Jellyfin APIs, and the latest FileBot sort result.
Checks run every 15 minutes from a systemd timer and retain 30 days of storage
samples to estimate time to full. NTFY alerts are rate-limited to once per 24
hours while an issue persists, but a Root critical-full alert is sent immediately
even if that cooldown is active. A recovery notice is sent when checks become
healthy. SMART and scrub checks only report status; they do not start tests or
scrubs. Live sorting is paused if Root has less than 5 GiB free, while cleanup
and administrative controls remain available. Configure
`SNORLAXD_STORAGE_WARN_PERCENT`, `SNORLAXD_STORAGE_CRITICAL_PERCENT`,
`SNORLAXD_ROOT_MIN_FREE_GIB`, and
`SNORLAXD_HEALTH_ALERT_COOLDOWN_HOURS` in `config.env` to change these defaults.
GFS state backups are stored root-only in `/var/backups/snorlaxd`: 25 daily,
12 weekly, and 12 monthly archives. The installer enables a daily systemd
timer, and Configuration & Backups offers manual backup and snapshot listing.
The archives include the server's `config.env` and should be treated as
secret-bearing data.

Set `NTFY_TOPIC` in `/var/lib/snorlaxd/config.env` to receive NTFY messages for
health alerts, update installations, or update failures. Set `NTFY_SERVER` to
use a self-hosted NTFY server. No message is sent for an update check when
Snorlaxd is already current.

Review `/var/lib/snorlaxd/config.env` and set server-specific paths and API
credentials before starting the service:

```bash
sudoedit /var/lib/snorlaxd/config.env
sudo systemctl start snorlaxd.service
```

To install from a checkout, run `./install.sh`. Available options:

```text
--install-dir DIR  Shared application files (default: /opt/snorlaxd)
--state-dir DIR    Server configuration and runtime files (default: /var/lib/snorlaxd)
--user USER        Service account (default: invoking user)
--no-service       Install files without creating or enabling a systemd unit
```

Re-running the installer updates shared program files. It does not replace an
existing `config.env` or delete runtime data.

## Preview local edits on AndrewNAS

Save your edits, then run `./preview.sh` from your Mac in the checkout. It syncs
the preview scripts and required modules to `/tmp/snorlaxd-preview` on
AndrewNAS, then launches them using the server's existing `/var/lib/snorlaxd`
configuration. On the Software Updates page, the update status shows the live
installation versus GitHub; a separate line shows the local preview source
commit and marks uncommitted edits. In the preview, `[RR]` exits the remote
menu and reruns `./preview.sh` locally to resync and relaunch. `[GP]` is available
when launched through `./preview.sh` and asks the Mac checkout to push to the
configured Git upstream. If local changes exist, it shows `git status` and asks
before staging and committing all listed changes; you provide the commit
message. Declining cancels without committing or pushing. A preview launched
manually over SSH cannot commit or push the Mac checkout.
The preview version combines the Git commit count with a fingerprint of the
files being previewed, so edits change it before they are committed. The version
and abbreviated source commit appear on the Software Updates page, and the
version is also shown on the preview's main menu. `[00]` exits. Other menu
actions can affect the server.

## Shared files and server-specific files

Shared files are installed under `/opt/snorlaxd` and the `/usr/local/bin/snorlaxd`
command wrapper. They are updated from GitHub during installation.

Keep `/var/lib/snorlaxd` server-specific and out of Git. It contains:

- `config.env`: server paths, credentials, and service settings. Created with
  mode `0600`; edit this file for each server.
- `exclude-list.txt`: FileBot sorting/exclusion history.
- `subtitle-audit.txt`: generated list of foreign-movie subtitle status. The
  audit updates it when run; set `SUBTITLE_TRACKING_FILE` to change its path.
- `snorlaxd.log`, `filebot_amc.log`, and `watcher.log`: runtime logs.
- Other runtime metadata, config test backups, or backup files generated by the
  script.
- GFS snapshots are stored separately in `/var/backups/snorlaxd`, outside this
  state directory.

The Mounted Drives & Pipeline header discovers unique, currently mounted
filesystems referenced by the configured media and download paths. It displays
the target host, available and used space on the `Root` filesystem, then the
configured media mountpoints. Paths that are not mounted are omitted.

Back up this state directory separately for each server. The installer preserves
its contents and repairs ownership for the service account.

The source repository ignores `config.env`, logs, and `.snorlaxd/` runtime
directories so host-specific configuration and history are not accidentally
committed.
