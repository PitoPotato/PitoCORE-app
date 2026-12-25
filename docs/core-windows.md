# Set up PitoCORE on Windows 11

## Before you start

Use the Windows account whose files and terminal you want to manage. Open PowerShell as
that user. You need Python 3.11 or later, Tailscale signed in on the PC and the phone, and a
copy of this repository. The core listens on the PC's loopback address. Tailscale Serve
provides the private HTTPS address the phone uses. Limit tailnet access to the people and
devices you intend to have access.

## Set up and pair

From the repository folder, preview the setup with `-WhatIf`. Run the second command to
create the per-user Python environment, write the initial settings and pair the phone.

```powershell
.\core\deploy\windows\setup.ps1 -WhatIf
.\core\deploy\windows\setup.ps1
```

The script asks before installing the core, enabling Tailscale Serve, and creating a
sign-in task. It lists existing Serve listeners and picks a separate HTTPS port.
Tailscale may ask you to enable HTTPS or to have the tailnet owner enable it. Approve
the sign-in task if you want the core available after you sign in to Windows. If you
skip the task, start the core from PowerShell and leave that window running.
If you skip Serve, finish configuring a private HTTPS origin and set `public_url`
before pairing. [Tailscale Serve reference](https://tailscale.com/docs/reference/tailscale-cli/serve)

```powershell
$pcPython = "$env:LOCALAPPDATA\PitoCORE\windows-setup\venv\Scripts\python.exe"
& $pcPython -m pitocore check
& $pcPython -m pitocore serve
```

Press Ctrl+C in that PowerShell window to stop the core. The Windows app pairs a phone under
**Pair a new machine**, **Let a phone control this PC**. To pair from a second window instead,
run the following command. Scan the QR code or paste the pairing link into the app. Check
the six digits on both screens, then type `yes` in PowerShell. The link expires after five
minutes. Use fewer permissions if the phone only needs to view the machine.

```powershell
$pcPython = "$env:LOCALAPPDATA\PitoCORE\windows-setup\venv\Scripts\python.exe"
& $pcPython -m pitocore pair --allow control,files,terminal,agents
& $pcPython -m pitocore devices
& $pcPython -m pitocore allow DEVICE_ID control,files,terminal,agents
& $pcPython -m pitocore revoke DEVICE_ID
& $pcPython -m pitocore drives
```

`allow` replaces everything the device may do with the list you give. `agents` lets it read and continue your
Codex conversations and use Claude Remote Control. The app has the same choices under **Devices paired with this PC**.

The settings are in `%APPDATA%\PitoCORE\core\config.toml`. The paired devices, history and
audit records are in `%LOCALAPPDATA%\PitoCORE\core`. Setup protects the settings folder,
and the core protects its data folder. Windows grants access to the signed-in user, SYSTEM,
and local administrators. The core repairs overly broad permissions on its own folders
and files. If protection fails, check the owner and permissions in Windows Explorer under
**Properties → Security**. Use a dedicated folder for core files.

Setup starts with your user folder as the file root. To restrict file access, change
`roots` to the directories the app may use, then restart the core. Windows paths in
TOML can use forward slashes, for example `roots = ["D:/Documents"]`.

Run `pitocore drives on` as the Windows account running the core to add all fixed local
drive roots. Run `pitocore drives off` to go back to the configured roots. A drive root
you added to `roots` yourself stays available. The choice starts off and is saved with
the core's private data across updates. Both changes apply without a restart. Fixed
drives appear and disappear as Windows reports them. Network, removable, optical and RAM
drives are excluded.

The app runs the local command `pitocore drives --app` to read one JSON object with
`all` and `places`. Only the local command changes the choice. File access uses the
Windows account's existing rights. Private core data and settings, the managed core
installation, the recycle bin and staging files are hidden. Junctions and cloud
placeholders are blocked, and sensitive files still require confirmation. Trash and
local port tunnels are currently unavailable on Windows.

## Terminal and screen

The terminal uses PowerShell 7 when available, otherwise Windows PowerShell. It loads
the usual PowerShell profile. Command Prompt is also available. A session keeps running when the phone disconnects, with
recent output available when it reconnects. Stopping the core, signing out of Windows
or rebooting the PC ends its sessions and their Windows processes. Pair only devices
you trust with the Windows account's shell access.

File roots apply to new terminal start folders and AI projects. Running shells and
processes keep the Windows account's rights, including the ability to run local
administration commands if the account can run them.

If another device opens the same terminal session, it takes over the connection.
The previous device shows a message and waits for you to reconnect manually.

Install RustDesk on Windows and open it until its ID appears. Install RustDesk on the
Android phone too. On the machine overview in PitoCORE, tap **View screen**. Finish
authorization in RustDesk itself. [RustDesk client setup](https://rustdesk.com/docs/en/client/)

## Wake-on-LAN

1. Connect the PC by Ethernet. Keep another paired machine running on the same home
   network, with a core that supports Wake-on-LAN and a paired device allowed to control it.
2. In the PC's BIOS or UEFI, enable Wake-on-LAN. The name and the power states it supports
   vary by manufacturer. Use the PC manufacturer's steps.
3. In Windows, open **Device Manager → Network adapters**. Open the Ethernet adapter's
   properties. Under **Advanced**, enable **Wake on Magic Packet** if available. Under
   **Power Management**, allow that network adapter to wake the computer. Availability
   depends on the adapter and driver. Start by trying sleep before testing a full shutdown.
4. Open the PC in PitoCORE once while it is awake, so the app remembers its wired adapter.
   Put the PC to sleep. When it is unreachable, tap **Wake this machine**. The app asks the other
   paired machine to send the wake packet and waits up to three minutes for the PC's core
   to respond. If Windows boots to a sign-in screen, sign in to start the per-user core.

## Keep another machine's backups on this PC

Add two lines to `%APPDATA%\PitoCORE\core\config.toml`, then restart the sign-in task
recorded in `setup.json`:

```toml
backup_store = "D:/PitoCORE-backup"
backup_store_min_free_gb = 20
```

Use a new or empty folder. The core creates it, limits access to this Windows account,
SYSTEM and administrators, and refuses new data when the drive has less free space than the
limit. Pair the phone with this PC, then add the PC as a backup place on the other machine
in the app. Files that the sender deletes are held for 30 days.

To stop receiving, remove the two lines and restart the task. This keeps the backups. Delete
the folder only when you no longer need any copy in it. Setup's `-Remove` keeps the folder,
and also keeps `config.toml` because it was edited.

## Remove setup

Preview removal from the same account. Then run `-Remove` to remove the recorded startup
task, Tailscale Serve route and setup environment. Review any entries the script reports as
changed. The default keeps paired devices, history and audit data. Add `-DeleteData` only
if you want to erase the data folder created by this setup.

```powershell
.\core\deploy\windows\setup.ps1 -Remove -WhatIf
.\core\deploy\windows\setup.ps1 -Remove
```

To undo any part by hand, first open
`%LOCALAPPDATA%\PitoCORE\windows-setup\setup.json` locally. It records the task name
in `task`, the HTTPS port in `servePort`, and the core loopback port in `corePort`.

- **Sign-in task.** Open Task Scheduler, find the recorded task in **Task Scheduler Library**,
  and check that its action runs the PitoCORE `venv\Scripts\pythonw.exe`.
  End and delete that task.
- **Serve route.** Run `tailscale serve status` and verify the recorded HTTPS port
  has only the PitoCORE route and points to its recorded loopback port. Run
  `tailscale serve --https=PORT off`, with the recorded HTTPS port in place of `PORT`.
- **Core installation.** Stop the task or press Ctrl+C in the window running the core.
  Remove the `windows-setup` folder under `%LOCALAPPDATA%\PitoCORE` once you no longer
  need the setup record. Keep `core` under `%LOCALAPPDATA%\PitoCORE` to retain paired
  devices and history. To reinstall with fresh settings, first move your existing
  `config.toml` somewhere private.

## Update or run without prompts

Run the same setup command from an updated checkout. To install a specific local
wheel or source tree, pass its path with `-Package`. Close a manually started core
first. The script stops an enabled recorded task, installs into the same venv path,
then checks the core and its local `/hello` endpoint. It restores the previous venv
if validation fails. Existing settings, paired devices, and the Serve route stay in place.
The sign-in task can run on battery, has no time limit, ignores a second launch, and
retries failures up to three times. Approve the task settings when upgrading an older setup
to apply these defaults.

For a run without prompts, specify each of the three approvals. Use `:$false` to decline
an individual change. Pair separately afterward so you can compare the six-digit code.
Enable HTTPS certificates in Tailscale first if the script will add a Serve route.

```powershell
.\core\deploy\windows\setup.ps1 -ApproveInstall -ApproveSignIn -ApproveServe
```

An update that was cut short leaves a `previous-venv` folder. Run the setup again: it goes back to
the environment that works and continues from there. An installation that did not finish is removed
and started again.

If the recorded sign-in task runs another program or as another account, the script says so and asks
before it puts the usual task back. Without prompts it ends with code 3; add `-ReplaceTask` to allow
it. The changed task is kept as `changed-task-DATE.xml` in `windows-setup`. `-CheckTask` only names
what is different and changes nothing.
