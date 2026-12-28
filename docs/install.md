# Installing PitoCORE step by step

[Tiếng Việt](install.vi.md)

You need a [Tailscale](https://tailscale.com) account (the free plan is enough). Every machine and phone that uses
PitoCORE must be signed in to the same tailnet.

## 1. A Linux machine

It needs systemd and Python 3.11 or later from the distribution: Ubuntu, Debian, Fedora, RHEL and relatives, Arch,
openSUSE, on x86_64 or 64-bit ARM. Sign in as the normal account that will use PitoCORE, not root, and run:

```sh
curl -fsSL https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh | bash
```

The installer:

1. Finds out what is missing and **prints the full list** of packages, files, services and ports. It starts after your `y`.
2. Installs what is missing: Python, tmux, restic, Tailscale.
3. If the machine is not on Tailscale yet, prints an address. Open it in a browser to sign in.
4. Installs the core, starts it with the machine and opens an HTTPS address that exists only inside your tailnet.
5. Prints a QR code to pair a device.

To look first and change nothing:

```sh
curl -fsSLO https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh
bash install.sh --dry-run
```

| Option | Meaning |
|---|---|
| `--lang vi` or `--lang en` | Language |
| `--yes` | Accept the list without asking |
| `--with-docker` | Also install Docker. Members of the `docker` group are as powerful as root |
| `--no-pair` | Do not pair a device yet |

**If it says HTTPS is off for your tailnet:** open the [Tailscale DNS page](https://login.tailscale.com/admin/dns), turn
on **MagicDNS**, press **Enable HTTPS** at the bottom, and run it again.

## 2. The app on Windows

1. Get `PitoCORE-Setup.exe` from [Releases](https://github.com/PitoPotato/PitoCORE-app/releases/latest) and open it.
2. Windows may say "Windows protected your PC", because the installer has no paid code-signing certificate. Press
   **More info**, then **Run anyway**.
3. Pick a language, press **Next**, then **Install**. No administrator is needed.

PitoCORE is then in the Start menu and in Settings, Apps. If you use the unpacked copy, Setup closes it, keeps your paired
machines and moves the start-with-Windows entry over. You can delete the old folder whenever you like.

### Control this PC too

Tick **Control this PC too (install the core)** in Setup. A separate window says exactly what it will do and asks first:
install Python and Tailscale if they are missing, add a task that starts the core when you sign in, and open a Tailscale
Serve address. You can run Setup again later to add this. The PC must be on and signed in to be controlled.

## 3. The app on Android

1. Open [Releases](https://github.com/PitoPotato/PitoCORE-app/releases/latest) on the phone and get `PitoCORE.apk`.
2. Open the file. Android asks to allow installs from the browser: allow it, then press **Install**.
3. The phone needs the Tailscale app switched on, and a screen lock with a PIN or fingerprint.

## 4. Pair a device

1. In the app choose **Pair a new machine** and scan the QR code, or paste the `pitocore://pair` link. It lasts 5 minutes.
2. App and machine both show six digits. If they match, type `yes` on the machine.

**Windows PC:** open PitoCORE on the PC, press **Pair a new machine**, choose
**Let a phone control this PC** and scan the code. No command is needed. If the core is missing, off or old, the app has a button for it there.

To pair another device with a Linux machine later:

```sh
~/.local/share/pitocore-venv/bin/pitocore pair --allow control,files,terminal,agents,ports
```

List only the permissions you want to give. `terminal` lets the device do whatever this Linux account can do. See and
revoke devices with `pitocore devices` and `pitocore revoke ID`.

### Add a device to all machines at once

Once one device is paired with your machines, a new device needs a single approval to use all of them.

- **Add a phone:** on a paired device open **My devices**, **Add device**, **Show QR code**. Scan the code with the
  new phone, then press **Approve** on the paired device.
- **Add a PC:** on the new PC choose **Use machines already paired** to show a code. Scan it with a paired phone, then press **Approve**.
- **Add a machine:** pair it with one device as above. Your other devices find it by themselves.

Devices paired before this feature do this once with each other and keep their machines. Every core must be a version
with this feature; a machine with an older core is marked **Core needs an update**.

**A lost device:** open **My devices** on another device and press **Remove**. A machine that is off learns of this only when
one of your devices connects to it again. Until then the lost device can still sign in there. On Android, files and the
terminal also need the fingerprint or screen lock. On Windows the app does not ask.

A device with terminal access can add and remove the others, so approve only your own devices.

## 5. Update

- **App**: it tells you about a new version. Press **Update now** and it downloads, checks the signature,
  installs and opens again. Android always asks once more; no app may skip that.
- **Core**: one button in the update part of **System**. If the new version does not start, the old one returns.
- **All machines**: update the app on the device in your hand first. Then **Update all**, on Home or in **Settings**,
  **Updates**, updates the core of every machine and the app on every Windows PC. The device needs control and terminal
  permission there. Machines that are offline or busy are left as they are and say why. An app with unsaved work stays
  open. Phones, and an app that runs from the ZIP, are updated on the device itself.

The app looks when it opens and every few hours. You can switch that off or change the source there. Only releases signed
with the PitoCORE release key can be installed.

## 6. Remove

- **Linux**: `bash install.sh uninstall`. Settings and data stay; add `--delete-data` to delete them too.
- **Windows**: Settings, Apps, PitoCORE, Uninstall. It asks whether to remove the core and the settings.
- **Android**: like any other app.

Removing the app does not revoke its key on the machine. Use `pitocore revoke` when you give up a device for good.

## Troubleshooting

Run this on the machine. It checks everything, changes nothing and prints the fix under each problem:

```sh
~/.local/share/pitocore-venv/bin/pitocore doctor
```

| What you see | Try |
|---|---|
| The app cannot find the machine | Switch Tailscale on at both ends, same tailnet |
| The terminal says tmux is missing | Run the installer again |
| The pairing code has expired | Run `pair` again |
| Play Protect does not allow the install on Android | Update again, let the scan finish and allow it. The app is not on Google Play, so Android asks more |
| Android says the package conflicts | The installed copy is not from these releases: remove it and install again |
| The core does not run | `journalctl --user -u pitocore.service -n 50` |
