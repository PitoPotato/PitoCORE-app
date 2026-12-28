# Set up PitoCORE on Linux

Run the installer as the Linux account that will run Core and own its tmux sessions.
It supports systemd distributions that use apt, dnf, pacman or zypper on x86_64 and aarch64.

```sh
curl -fsSL https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh | bash
```

The installer lists its changes and asks before using sudo. It needs Python 3.11 or
newer with `venv` and tmux 3.2 or newer. Core uses tmux's `-T` option to request
colour, clipboard and synchronized redraws on its own client. The installer uses
Restic 0.17 or newer from the distribution when available. Otherwise it verifies
and installs a private copy of Restic 0.18.1 and adds it to the service's search path.

Tailscale sign-in may open a link to complete in your browser. Enable MagicDNS and
choose **HTTPS Certificates → Enable HTTPS** on the [tailnet DNS page](https://login.tailscale.com/admin/dns).
The installer asks before granting this account permission to manage Serve. A new
installation chooses a free loopback port and a free Serve HTTPS port starting at
8445. When the service answers, scan the QR code and compare the pairing code.

Pass options after `bash -s --`. Use `--dry-run` to see the plan, `--yes` to approve
it, `--lang en` or `--lang vi` to choose the language, and `--no-pair` to skip
the QR code. For a signed release folder on disk, use `--from DIR`. Python
dependencies still come from PyPI. Docker is optional. Use `--with-docker` to
include it in the plan. Members of the Docker group have root-equivalent access.

Rerun the installer to repair or update Core. Its data and paired devices stay
in place. It keeps the previous Python environment until the new service answers
`/hello`. Existing settings are backed up before adding a missing `public_url`.
The installer records its changes in `~/.local/share/.pitocore-linux`.

```sh
~/.local/share/pitocore-venv/bin/pitocore doctor
~/.local/share/pitocore-venv/bin/pitocore pair
curl -fsSL https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh | bash -s -- uninstall
```

`doctor --lang vi` prints Vietnamese check results. Its output omits machine and
device identities. It returns exit code 1 if it finds a problem. Uninstall uses the
ledger and leaves distribution packages, Tailscale, Docker and tmux sessions
in place. Add `--delete-data` and type `DELETE` at the terminal to delete the
settings and default data directory, including paired devices. A custom data
directory requires separate removal.

## Manual setup from a checkout

Use the Linux account that will own the user service and tmux sessions. PitoCORE
requires Python 3.11 or later. Install tmux 3.2 or later if you plan to use the terminal.
Tailscale must already be signed in on this machine, and the client devices must
have access to it on your tailnet.

### Install and configure

From the checkout, create the virtual environment and copy the example settings.
Run these commands as the account that will run PitoCORE.

```sh
cd core
mkdir -p "$HOME/.local/share" "$HOME/.config/pitocore" "$HOME/.config/systemd/user"
python3 -m venv "$HOME/.local/share/pitocore-venv"
"$HOME/.local/share/pitocore-venv/bin/python" -m pip install '.[core]'
cp -n config.example.toml "$HOME/.config/pitocore/config.toml"
cp deploy/pitocore.service "$HOME/.config/systemd/user/pitocore.service"
```

Edit `~/.config/pitocore/config.toml`. An empty file also works. Choose the file
roots you want the apps to browse. If the data directory already exists, give it
mode `0700` and make sure your account owns it. A missing data directory is
created automatically.

Uncomment the Docker entries for the sockets this account can already access.
The system Docker socket and the rootless socket are separate sources. Access to
the system Docker socket carries elevated privileges, so only enable it for an
account you already trust with that access. To display user services, list their
canonical `.service` names under `units`. Add service IDs to `control` if you
want to allow changes and to `protected` if you want a typed confirmation for
stop and restart.

Set `manage = true` in each Docker source you want the app to manage. The
default is false. A managed source allows unlocked devices with `control` to
change all its containers and manage projects, images, volumes and networks.
Creating containers and bringing up Compose projects also requires `terminal`.
Configure `roots` to include the bind folders and the working directories,
Compose files and environment files needed for project up or pull. Core uses
the Compose labels to find the existing project inputs. Container deletion and
project down keep volumes, including anonymous volumes.

```sh
"$HOME/.local/share/pitocore-venv/bin/pitocore" check
systemctl --user daemon-reload
systemctl --user enable --now pitocore.service
systemctl --user status pitocore.service
curl http://127.0.0.1:8765/api/v1/hello
```

Use your configured port in the `curl` command. If you set `tailscale_user`,
verify `/hello` through Tailscale after the next step. The loopback request
will return HTTP 403 unless it carries the matching header. For service errors
use `journalctl --user -u pitocore.service -n 50`. If the service should run
while the account is signed out or start at boot, enable lingering for that
account with `loginctl enable-linger "$USER"` if your system allows it.

## Publish on the tailnet and pair

Run `tailscale serve status` to see which ports are already in use. Pick a free
HTTPS port for PitoCORE. The example uses 8445. If that port already serves
something, pick a different free port and use it throughout these steps. Tailscale
Serve may require an administrator depending on how Tailscale was configured.

```sh
tailscale serve status
tailscale serve --bg --https=8445 http://127.0.0.1:8765
tailscale serve status
```

Use the printed HTTPS origin, including the port, as `public_url` in the
settings. Narrow tailnet access to the intended users and devices. If you set
`tailscale_user`, use the login as Tailscale sends it in
`Tailscale-User-Login`. That setting supplements device authentication. Restart
the user service after editing settings.

```sh
systemctl --user restart pitocore.service
"$HOME/.local/share/pitocore-venv/bin/pitocore" pair
```

Scan the printed QR code in the client or open the printed `pitocore://pair`
link. Pairing requires `public_url`, and the secret is valid for five minutes. Compare the
six digits shown on the client and on the server, then type `yes` on the server
if they match. The client polls until the server approves or rejects the claim.
Keep the link and secret private during pairing. The link carries the origin as
`url`, the machine ID as `machine_id`, and the one-time `secret`.

A new device can view by default. To give it more permissions, start pairing
with `pair --allow control,files,terminal,agents,ports`, listing only the permissions needed.
Those permissions also require a device unlock. Terminal access gives the
device the same shell access as the service's Linux account.

List devices, replace what one may do, or revoke it from the same account.

```sh
"$HOME/.local/share/pitocore-venv/bin/pitocore" devices
"$HOME/.local/share/pitocore-venv/bin/pitocore" allow DEVICE_ID control,files,terminal,agents,ports
"$HOME/.local/share/pitocore-venv/bin/pitocore" revoke DEVICE_ID
```

## Update and remove

After updating the checkout, repeat the virtual environment's pip install
command from `core`. Copy the unit again if it changed, then run
`systemctl --user daemon-reload` and `systemctl --user restart pitocore.service`.
Paired devices are stored in the data directory. Apps sign in again after a
restart.

When PitoCORE starts a new tmux server, it uses a separate systemd user scope.
Stopping or restarting the API detaches its clients while the scoped server and
its panes stay running. An existing tmux server stays where it was started.
If user scopes are unavailable, PitoCORE starts tmux directly and `pitocore check`
warns that stopping the API can end those sessions. Sign in again and attach to
the same session ID to continue a surviving session.

To remove the API, run `tailscale serve status` and confirm which HTTPS port
forwards to the PitoCORE loopback address. If it is 8445, run
`tailscale serve --https=8445 off`. Otherwise substitute the confirmed PitoCORE port.
Then disable and remove the user unit.

```sh
systemctl --user disable --now pitocore.service
rm "$HOME/.config/systemd/user/pitocore.service"
systemctl --user daemon-reload
```

Remove `~/.local/share/pitocore-venv` when it is no longer needed. Keep the
settings and data directory if you plan to reinstall with the same paired
devices. Deleting the data directory permanently removes paired devices,
machine history, and the audit log. End any surviving tmux sessions separately
when their work is finished.

## Docker image updates and restic backups

Image checks use Docker Buildx and the registry credentials of the Linux
account that runs Core. Use the Docker section to check now or turn off the
daily check. Each update is started by the person using the app. Pair the
device with `control` and `terminal` to update a managed Compose service.
The Compose files and environment files must be available in `roots`. Review
the service's health check before relying on automatic image rollback.

Core keeps a rollback tag in `pitocore-rollback/` for up to 14 days. Leave
that tag in place during the retention window. Rollback recreates the service
with the saved image. If a database has changed its files, restore data from
a known good dump as a separate operation.

The backup section requires Restic 0.17 or newer in the Core service's
`PATH`. Use `pitocore doctor` to verify the version the service uses. Before scheduling
a backup, unlock the app with `control` and `files`, choose a destination,
and confirm the last four characters of the repository password. For plans
that save containers, give the device `terminal` as well. Keep a copy of the
password away from the machine.

- For a local repository, prepare an existing directory outside the folders
  to be saved. A new repository needs an empty directory. If it lies outside
  `roots`, put its exact absolute path in `backup_folders`. A repository on
  the same physical disk shares the disk's failure risk.
- For SFTP, use `sftp:backup-host:/path/to/repo` or
  `sftp:account@backup-host:/path/to/repo`. Configure keys, host verification
  and any custom SSH port in the service account's SSH setup. The connection
  runs in batch mode and requires an existing trusted host key.
- For rclone, install rclone separately and configure the remote in the
  service account before entering `rclone:backup-remote:path/to/repo`.

The scheduler uses the server's local clock. An overdue slot at startup is
eligible five minutes after start. Backup and restore jobs share one slot
with a 12-hour limit. Retention applies to snapshots of that plan. The first
successful backup and subsequent weekly maintenance run prune and a 5% data
check. This needs read, write and delete access to the repository. Core uses
Restic's ordinary stale-lock check before a backup.

PostgreSQL, MySQL and MariaDB backups require the matching dump utility in
the running container and a database login that can dump its contents.
Core uses the credentials available in the container. Separate mounts are
stored as tar files. Files copied from a running database of another kind
may be inconsistent.

Restore a snapshot to a fresh folder inside `roots`. Open or inspect the
restored files there. Run a database import or extract a mount archive
yourself when the destination is ready.

See the [Buildx inspection reference](https://docs.docker.com/reference/cli/docker/buildx/imagetools/inspect/)
and [Restic repository setup](https://restic.readthedocs.io/en/v0.18.1/030_preparing_a_new_repo.html).

## Receive backups on a PC

Set a dedicated absolute folder in the receiving Core's configuration. The parent must exist.
Core can create the store folder or initialize an empty one. Use a local filesystem and keep
the folder outside application file roots and other services' data. Give the Core's account
write access and keep other local accounts from modifying it.

```toml
backup_store = "D:/PitoCORE-Backups"
backup_store_min_free_gb = 20
```

On Linux, use a Linux absolute path. The reserve is in GiB and applies to incoming data.
Reads and deletes continue below the reserve. The receiver uses the Core's existing loopback
listener and Tailscale Serve HTTPS origin. The same optional Tailscale login check applies
to the sender as to other callers. Restic only needs to be installed on the Linux sender.

Pair the app with both machines and grant it `control` and `files` for setup. On the sender,
go to **Backups → Choose backup destination → Choose machine**, pick the receiving PC and confirm the repository
password. The app shows the free space and passes the issued store credential directly to
the sender. Keep the repository password in a separate safe place.

The sender uses Restic's REST backend through a private local Unix socket. Core forwards
those requests to the receiver's configured HTTPS origin with certificate verification and
redirects disabled. The sender checks the receiving machine's ID before sending repository requests.
If the PC is unavailable, the plan waits and probes at roughly 15-minute intervals. Scheduled
copies that were missed during the outage merge into one run. A finished copy stays current
while interrupted prune or check work is retried.

The receiving PC keeps deleted repository blobs in `<client>/holding/<UTC-date>/<type>/`
for at least 30 days and checks for expiry daily. A held file begins with its original SHA-256
name. For recovery after a compromise, revoke the sender in the PC's **Backup storage**
panel and preserve the live repository and its holding folder. Work in a separate recovery
copy and verify it with `restic check` before restoring. Held data still uses disk space.

Backup plans start with exclusions for `.cache`, `.npm`, `node_modules`, `.venv`, `__pycache__`,
`.vscode-server` and `snap`. Edit that list in the plan. If a selected folder contains the
Core's data directory, Core saves an SQLite copy of its database as `pitocore.db` in a separate
snapshot. The remaining private data and any local receiving store are excluded from folder copies.

## File editing and uploads

The file API stays inside the configured `roots`. `GET /api/v1/files/text?path=…` returns a
text preview and its content version. When `cut` is false, save with `PUT /api/v1/files/text`
and the JSON fields `path`, `version`, `text`, and optional `reveal`. For an edit larger
than the 64 KiB JSON limit, send UTF-8 as `Content-Type: text/plain` and pass `path`,
`version`, and optional `reveal=true` in the query. Editable text is limited to
512 KiB. A stale version returns 409. Reload and compare before saving again.
Saves preserve Unix mode bits and existing line endings, including the final
newline when present. An in-root symbolic link edits its target.

To rename or move an item, send `PATCH /api/v1/files/item` with `path` and at least
one of `name` or the destination `folder`. Moves on the same filesystem keep an
existing destination intact and return 409 when the name is taken. Use
`DELETE /api/v1/files/item?path=…` to send an item to desktop trash. Moving or
trashing a symbolic link acts on the link itself. Configured roots are protected.
Set `reveal: true` in the move JSON or `reveal=true` in the trash query for sensitive
items. Saves, moves, trash and uploads are audited.

On the same mount, trash uses `${XDG_DATA_HOME:-$HOME/.local/share}/Trash`.
For another mount, it uses `.Trash-$uid` at that mount's root. The trash
directories must be private, owned by the service account, and accessible on
that mount. If safe trash is unavailable, deletion fails and the original stays
in place. Use the desktop trash to recover trashed items. [Freedesktop Trash Specification](https://specifications.freedesktop.org/trash/latest/)

With both `files` and `terminal`, upload to `PUT /api/v1/files/content` with
`pane` and `name` in the query. Use the pane ID (for example `%3`, URL-encoded).
This saves under `~/Downloads/PitoCORE`, which must be inside a configured root,
and pastes the shell-quoted path without Enter. Quoting a name with a line break
uses the dollar-single-quote syntax supported by Bash. If the pane closes or
no longer accepts input, the upload response includes the saved path and
`pasted: false`.

## Localhost pages

Pair with `--allow ports` and unlock to use `GET /api/v1/ports`. This lists
readable processes owned by the Core account that listen on `127.0.0.1`,
`0.0.0.0`, `::1` or `::`, excluding Core itself. Each port is listed once.
The tunnel connects over loopback in the listener's address family, preferring IPv4.
Connect to `GET /api/v1/ports/{port}/tunnel` with a WebSocket and carry raw TCP
in binary frames. The device can forward a port on its own loopback through
that socket. Each device can have 64 connections across its sign-ins.
Only bytes sent by the device refresh the unlock, and no tunnel can outlive
the session maximum. Locking or revoking the device closes its tunnels.

## Automatic battery shutdown on Linux

Automatic shutdown is off by default. It is available only when logind authorizes the
Core account to power off without an interactive prompt. If the distribution already
allows it, no additional rule is needed. An administrator can otherwise create a
root-owned `/etc/polkit-1/rules.d/49-pitocore-poweroff.rules` with the rule below.
Replace `pitocore-user` with the exact Linux login that runs Core.

```javascript
polkit.addRule(function (action, subject) {
    if (action.id === "org.freedesktop.login1.power-off" &&
        subject.user === "pitocore-user") {
        return polkit.Result.YES;
    }
});
```

This grants ordinary power-off to processes running as that user. Separate actions
for other logged-in sessions or ignoring inhibitors keep the distribution's policy.
Remove that rules file to revoke this grant. Core caches the capability answer
for up to three minutes. [systemd-logind authorization](https://www.freedesktop.org/software/systemd/man/latest/org.freedesktop.login1.html) · [polkit rules](https://polkit.pages.freedesktop.org/polkit/polkit.8.html)

## Machine history and terminal

`GET /api/v1/machine/history` accepts `from` and `to` as Unix seconds and uses
the half-open interval `[from, to)`. The default covers the last 24 hours.
`points` is an upper limit from 10 to 1000 and defaults to 300. Each sample
uses the same timestamp for all metrics and includes `avg` and `max` when
there is data. Battery also has `min`, and the mains average is the share of
samples taken while plugged in. Missing metrics are `null`. Use `gaps` to
break chart lines and `resolution_seconds` to interpret the buckets. Stored
roll-ups that overlap a range edge can include measurements just outside it.

History is stored in `history.db` in the data directory. Raw samples are kept
for 48 hours, five-minute roll-ups for 30 days, and hourly roll-ups for
`history_days`. Small clock corrections pause recording until the last saved
timestamp has passed. A correction greater than two sampling intervals removes
future samples and records a gap.

Terminal session, window, and pane IDs carry their tmux prefixes `$`, `@`, and
`%`. URL-encode the IDs when putting them into paths. Terminals can be
reopened within 60 seconds of a drop using the same valid session token.
Tmux redraws the screen. Each connection that drops expired input sends a
`{"locked":true}` frame and then `{"locked":false}` after the device unlocks
again. Ending a session that still has a running program requires its name.
Use the session end action to close its last window. The session list reports
active tmux bell flags and program exits observed while listing sessions.

## Agent controls

Set `claude` and `codex` to their absolute executable paths if they live
outside `~/.local/bin`. From the same Linux account that runs the core, run
`pitocore agents install` and review the changes before confirming. Open
`/hooks` in Codex to review and trust the new hook definitions. Use
`pitocore agents uninstall` to remove the PitoCORE definitions. The installer
keeps backups alongside the files it changes.
Keep the core's installation path and Python environment in place across
updates to preserve that trust.

Pair a device with `--allow agents` to use the agent API. For remote approvals,
keep its `/api/v1/events` connection open. A locked device with the `agents`
permission receives the request ID, agent and kind. Unlock it to read the
details, allow a request or submit answers. The Android notification can deny
while locked. It opens the app for approval, where the person unlocks and
reviews the details. The `terminal` answer also works while locked and
releases the request to the terminal. Codex prompts and Claude questions
go straight to the terminal when an attached tmux client has been active at
the keyboard in the last 60 seconds.

Requests expire after two minutes. If the last authorized listener disconnects,
an already-waiting request gives it up to 15 seconds to reconnect, within
the original two-minute limit. Revocation or loss of permission ends that
wait immediately. A new request goes straight to the agent's usual permission
flow when no authorized listener is connected. The request's
`input` field is escaped JSON text. Display it as text so that control
characters stay visible. The usage view names Codex rolling windows by their
duration and can show a percentage when the reset time is unavailable.

Supply the last event `counter` as `after` and the last `stream` ID as
`stream` when reconnecting. A `reset` frame provides current snapshots when
the retained events can no longer cover the cursor.

## Publish and apply a release

On the Windows build PC, load the existing Flutter and Android SDK environment
and run `tools/release.ps1 -NotesFile <Vietnamese notes file> -Python <build Python>`.
The Python environment needs pip and the build backend already available. The
script checks the three version declarations, builds the wheel, Android ARM64
APK, Windows ZIP and `PitoCORE-Setup.exe`, adds `install.sh`, and writes a complete
`x.y.z` folder under `-OutDir`. The Windows installer needs NSIS 3, found by itself or
given with `-Makensis`.
The default output is `Downloads\PitoCORE-releases`. The script publishes
nothing. The first run creates a P-256 release key protected for the current
Windows account under `%APPDATA%\PitoCORE-release`. Both apps receive its public
point at build time. Keep access to this Windows account and its release key.
Losing the key requires installing the next Windows app by hand. The same first run
creates the Android signing key there. Releases up to 0.3.0 carried the build PC's debug
key, so the script also writes a lineage in which the debug key hands over to the new
one. Android then installs the new version over the old one.

Keep a copy of the keys away from this PC, and out of the repository. `tools\keys.ps1` puts the release key, the Android
key with its password, the lineage and the old debug key into one file, encrypted with a password you type (OpenPGP,
AES-256, by the GnuPG in Git for Windows). It opens the file again to compare every key, and `-Server <ssh host>` also
sends it to a server of your own. Nobody can open the file without the password.

```powershell
powershell -ExecutionPolicy Bypass -File tools\keys.ps1 -OldKey "$env:ANDROID_USER_HOME\debug.keystore"
powershell -ExecutionPolicy Bypass -File tools\keys.ps1 -Restore "$env:USERPROFILE\PitoCORE-keys\PitoCORE-keys-DATE.zip.gpg"
```

The second command puts the keys back for the signed-in Windows account, and never over keys that are already there.
Without the release key the next Windows app must be installed by hand. Without the Android key, Android refuses the
next version until the app is removed and paired again. The old debug key is needed only to write a new lineage.

To publish on GitHub, create a release whose tag is `v` and the version, such as `v0.4.0`, attach every file of
the folder and mark it as the latest. Apps and cores look at `release.json` there. The address of the
repository is in one place: `python tools/repository.py <address>` changes it everywhere.

Copy the folder to the service account through an operator-controlled channel
and run `pitocore release add <folder>` from the configured virtual environment.
The command checks the fixed artifact names, sizes and SHA-256 digests, then
publishes the folder in the private data directory and retains the newest
three versions. Use `pitocore release list` to see what is available. This CLI
is the trust boundary for core wheels. Import only releases you built or
otherwise verified. App installations verify the manifest signature with
their compiled-in key.

Core self-update works on Windows installations made by `setup.ps1` and on Linux. Linux needs a
virtual environment separate from its data,
running as the main process of `pitocore.service` under the user systemd
manager. That manager needs `systemd-run --collect`. Before 1.1.0 it also had to be systemd 254 or later.
The updater uses the venv's base interpreter and leaves the venv at its original
path. It needs space beside the venv for a complete copy and space in the data
directory for the wheel and SQLite backup. It installs from the wheel offline,
checks dependencies, verifies the installed version, and restarts the service.
The preflight check imports the core and reads its settings, so a down Docker
daemon does not block a core update. Wait for any running jobs to finish first.
The updater allows up to two minutes for the previous main process to stop,
then up to 45 seconds for the new process to answer `/hello` with the configured
identity header. It watches the new main process for another ten seconds.

An interrupted service update normally rolls back from systemd's stop hook.
If the hook cannot run, the core checks at startup, when an update is viewed
or requested, and about once a minute. A newly queued update gets time to start.
Resolved work directories are removed. A host failure that makes the venv unable to start before this check
can require restoring the saved environment by hand. After rollback failure,
check the `updates/status.json` file in the private data folder for the work
directory beside the venv. The SQLite backup `pitocore-before-update.db` is
for the operator. Rollback keeps the live database, including pairing, settings
and audit entries. Core updates should therefore preserve the previous version's
ability to read data it may encounter during a rollback.

On Android, enable background notifications in **Settings > Notifications** if you
want updates, alerts and AI requests with the app closed. Android must allow
notifications. The app keeps one quiet notification with a **Turn off** action and
provides a shortcut to system battery settings. Android controls restart after a
reboot or an app update, and a system force-stop can require opening the app
again. Windows continues to use the tray when enabled. Install the Windows app
in a directory this user can update, with a writable parent directory for the
temporary ZIP extraction and the previous copy.
The helper waits for the running app to exit before replacing its files. It
keeps a complete previous bundle until the new app draws its first frame. If
replacement or startup fails, it restores the previous files and relaunches
the old version. If restoration itself fails, it launches the saved bundle.

## Windows 11

For the Windows core, user setup and Wake-on-LAN, see [Set up PitoCORE on Windows](core-windows.md).
