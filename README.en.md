<h1 align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-dark.png">
<img src="docs/images/logo-light.png" width="380" alt="PitoCORE">
</picture></h1>
<p align="center">Control your servers and PCs from your phone or Windows, over your own Tailscale network.<br>
<a href="README.md">Tiếng Việt</a> · <a href="docs/install.en.md">Install guide</a> · <a href="CHANGELOG.md">Changes</a></p>

## What it does

- **Terminal** sessions that survive a lost connection or a closed app and are shared between devices.
- **AI**: see what Claude Code and Codex are doing on the machine and be told when they need you.
- **Files**: browse, edit, upload, download, trash.
- **Docker**: containers, Compose, images, logs, and updates that go back by themselves when the new image fails.
- **Monitoring**: CPU, memory, disks, services, open ports, alerts.
- **Backups** with restic, which can go to another PC of yours.
- **Updates itself**: the app tells you about a new version and one press installs it.

The app's own text is in Vietnamese for now. The installers and `pitocore doctor` speak English too.

## Two parts

| Part | Where | What for |
|---|---|---|
| **App** | Windows 10 or later, Android 11 or later | The screen you use |
| **Core** | The machine you control: Linux with systemd, or Windows | Takes orders from paired apps |

The machine opens no port to the internet. App and core meet inside your tailnet. Every device has its own key and you
approve it on the machine. There is no PitoCORE server in between and nothing is collected.

## Quick start

1. On the Linux machine, as your normal account. It lists everything it will install before it asks you:

   ```sh
   curl -fsSL https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh | bash
   ```

2. Get the app from [Releases](https://github.com/PitoPotato/PitoCORE-app/releases/latest): `PitoCORE-Setup.exe` for Windows,
   `PitoCORE.apk` for Android.
3. Open the app, choose **Ghép máy mới** (pair a machine) and scan the QR code from step 1.

Every step in detail, the core on Windows, updating, removing and troubleshooting: [docs/install.en.md](docs/install.en.md).

## License

Source-available for noncommercial use under [PolyForm Noncommercial 1.0.0](LICENSE).

- You may use, change and share it for noncommercial purposes.
- Whatever you share or build from PitoCORE must carry this license and the credit line in [NOTICE](NOTICE).
- Commercial use needs permission first.

Libraries and fonts by others keep their own licenses: [THIRD_PARTY.md](THIRD_PARTY.md).

## Development

`app/` is the Flutter app and `core/pitocore` the Python core. See [docs/core-api.md](docs/core-api.md) for the API,
[app/README.md](app/README.md) for building the app and [docs/core-setup.md](docs/core-setup.md) for packaging a
release.
