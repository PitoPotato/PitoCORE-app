<h1 align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-dark.png">
<img src="docs/images/logo-light.png" width="380" alt="PitoCORE">
</picture></h1>
<p align="center"><b>Your Linux servers and Windows PCs, in your pocket.</b><br>
Terminal, files, Docker, backups, monitoring and AI, from Android or Windows,<br>over your own Tailscale network.</p>
<p align="center">
<a href="https://github.com/PitoPotato/PitoCORE-app/releases/latest"><img src="https://img.shields.io/github/v/release/PitoPotato/PitoCORE-app?label=release&color=f97316" alt="Latest release"></a>
<img src="https://img.shields.io/badge/apps-Android%20%7C%20Windows-3b82f6" alt="Apps for Android and Windows">
<img src="https://img.shields.io/badge/controls-Linux%20%7C%20Windows-14b8a6" alt="Controls Linux and Windows">
<a href="LICENSE"><img src="https://img.shields.io/badge/license-PolyForm%20Noncommercial-64748b" alt="PolyForm Noncommercial license"></a></p>
<p align="center"><a href="https://github.com/PitoPotato/PitoCORE-app/releases/latest">Download</a> · <a href="docs/install.md">Install guide</a> · <a href="CHANGELOG.md">Changes</a> · <a href="README.vi.md">Tiếng Việt</a></p>

<p align="center"><img src="docs/images/wide-overview.webp" width="860" alt="The overview of a server in the Windows app"></p>

PitoCORE is a small service for each machine you own and one app to control them all. There is no PitoCORE server in
between, no PitoCORE account and nothing is collected: the app talks straight to your machines inside your tailnet.

## Screenshots

| Home | Alerts | Terminal | Docker | Codex chat |
|---|---|---|---|---|
| <img src="docs/images/phone-home.webp" width="160" alt="Home page with all machines"> | <img src="docs/images/phone-alerts.webp" width="160" alt="Alerts of all machines and a daily report"> | <img src="docs/images/phone-terminal.webp" width="160" alt="Terminal on the phone"> | <img src="docs/images/phone-docker.webp" width="160" alt="Docker containers"> | <img src="docs/images/phone-ai.webp" width="160" alt="A chat with Codex that asks before it runs a command"> |

<p align="center"><img src="docs/images/wide-styles.webp" width="860" alt="The home page in the four styles: water glass, color tiles, one sheet and minimal"></p>

<p align="center"><img src="docs/images/wide-files.webp" width="425" alt="Editing a file in the Windows app"> <img src="docs/images/wide-docker.webp" width="425" alt="Docker in the Windows app"></p>
<p align="center"><img src="docs/images/wide-ai.webp" width="425" alt="The AI page with Claude and Codex and what is left of each plan"> <img src="docs/images/wide-chat.webp" width="425" alt="A Codex chat with access, model and effort under the text box"></p>
<p align="center"><img src="docs/images/wide-battery.webp" width="640" alt="The battery page with charge, wear, the past day and power cuts"> <img src="docs/images/phone-battery.webp" width="185" alt="The battery page on the phone"></p>

The screenshots show made-up machines and data.

## What it does

- **Terminal.** Sessions survive a lost connection or a closed app, and you can continue on another device. They run in
  tmux on Linux and in the core on Windows. The phone gets a row of helper keys.
- **AI.** Two buttons, Claude and Codex, show what is left of each plan. Chat with Codex on your own machine, sorted by
  project folder: live answers, commands and file changes. It works in the folder you pick and asks you before it goes
  further. Turn on Claude Remote Control for a folder and talk to Claude in the Claude app. Both use your own account on
  that machine.
- **Ask about an alert.** Review what will be sent, with private details hidden, then let Codex look at it read-only.
- **Files.** Browse, search, edit with colours for code, upload, download, and on Linux a trash to undo a delete. A
  Windows PC shares your user folder, or every built-in drive if you turn that on at the PC.
- **Docker.** Containers, Compose projects, images and logs. An image update goes back by itself when the new version
  does not become healthy. Install nine ready-made apps such as Immich, Jellyfin and Nextcloud on a Linux server.
- **Logs.** Search Docker and system services together and follow new lines.
- **Automatic fixes.** Start a crashed container again or clean a nearly full disk, and tell you about it. Everything is
  off until you turn it on.
- **Your look.** Four styles for the whole app, a layout for each part and fine-tuning down to how a reading is drawn. The app
  asks once, and everything can be changed later under **Settings**, **Appearance**.
- **Android widget.** CPU, memory, disk, temperature and alerts on the home screen, in four sizes and four styles.
- **Monitoring.** CPU, memory, temperature and disks with up to a year of history, services, open ports and processes.
- **Battery and power cuts.** For a machine with a battery, such as a laptop used as a server: charge, time left, power draw and
  wear, and every power cut with its length. On Linux it can shut down safely before the battery is empty, once you allow
  it there and turn it on.
- **Notifications.** Choose for each machine what your phone or PC tells you: high CPU, memory, disk or temperature, power
  and battery, containers that stop, fail or change, new versions, backups, a machine that disconnects or starts, and a
  daily report. The limits are yours, alerts can be muted for a while, and Android gets them with the app closed if you
  allow it.
- **Backups.** Plans with [restic](https://restic.net), encrypted, kept on a disk or sent to another PC of yours. That PC
  holds backup data for 30 days after a server asks to delete it.
- **Ports.** Open a web page that only listens on the server through a private tunnel in the app.
- **Many machines.** Approve a new phone or PC once and it can use all your machines. Remove it once and it is off all of
  them. Wake a sleeping PC through another machine at home.
- **Updates.** The app finds new versions of itself and of the core, checks their signature and installs them with one
  press. **Update all** does it for every machine from one device, the app on a Windows PC included. A version that does
  not start goes back to the old one.
- **12 languages.** English, 简体中文, हिन्दी, Español, العربية, Français, Português, Русский, Bahasa Indonesia, Deutsch,
  日本語 and Tiếng Việt. Change it in **Settings**, **Display**.

## How it fits together

```mermaid
flowchart LR
    phone["Android app"]
    pc["Windows app"]
    subgraph tailnet["Your tailnet"]
        linux["Core on a Linux server"]
        win["Core on a Windows PC"]
    end
    phone -- "HTTPS, Tailscale only" --> linux
    phone --> win
    pc --> linux
    pc --> win
    linux -- "backups" --> win
```

| Part | Where it runs | What it does |
|---|---|---|
| **App** | Windows 10 (1809) or later, Android 11 or later | The screen you use |
| **Core** | The machine you control: Linux with systemd (x86_64 or 64-bit ARM), or Windows | Takes orders from the devices you paired |

You need a [Tailscale](https://tailscale.com) account. The free plan is enough.

## Quick start

1. **On the Linux server**, as your normal account. It lists everything it will install before it asks you:

   ```sh
   curl -fsSL https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh | bash
   ```

2. **Get the app** from [Releases](https://github.com/PitoPotato/PitoCORE-app/releases/latest): `PitoCORE-Setup.exe` for
   Windows, `PitoCORE.apk` for Android. Switch Tailscale on.
3. **Pair.** Choose **Pair a new machine** in the app, scan the QR code from step 1 and compare the six digits.

To control a Windows PC, tick **Control this PC too** in Setup, or press **Pair a new machine** and choose **Let a phone control this PC** in the Windows app.

The [install guide](docs/install.md) has every step, updating, removing and troubleshooting. If something does not work,
`pitocore doctor` on the machine checks everything and prints the fix.

## Security

- The core listens on the machine itself only. Tailscale Serve gives it an HTTPS address inside your tailnet, and no port
  is opened to the internet.
- Being in the tailnet is not enough. Each device has its own keys, made on the device, and you approve it by comparing six digits.
- You choose what a device may do: watch, control, files, terminal, AI and ports are separate permissions. Only the PC
  itself can open all its drives to your devices.
- On Android, files, terminal and other powerful actions ask for your fingerprint or PIN. On Windows, being signed in to
  Windows is enough.
- App and core install only releases signed with the PitoCORE release key.

A device with terminal permission can do whatever your account on that machine can do. Pair only your own devices. Please
report a security problem privately with
[Report a vulnerability](https://github.com/PitoPotato/PitoCORE-app/security/advisories/new), not in a public issue.

## Good to know

- Notifications come straight from your machines, without a Google push service. For that Android keeps a quiet notification
  while the app is connected, and some phones, such as Xiaomi, need autostart allowed. The app helps you check.
- A machine that is switched off cannot send anything. The app tells you when it loses the connection.
- The installers have no paid code-signing certificate and the app is not on Google Play, so Windows and Android warn
  when you install it. Every release has `SHA256SUMS` to check a download.
- What you write to Codex goes from your machine to OpenAI under your account, and Claude Remote Control goes through
  Anthropic. PitoCORE sends them nothing unless you use these features.
- There is no iPhone, macOS or Linux desktop app.
- The translations were made with AI. If a text sounds wrong in your language, an issue or a pull request for
  `app/assets/i18n` is very welcome.

## Take part

Questions, bugs and ideas go to [Issues](https://github.com/PitoPotato/PitoCORE-app/issues). **Settings**, **Report a
problem** in the app writes a report with private details hidden. Read it before you post it. For code and translations read
[CONTRIBUTING.md](CONTRIBUTING.md).

`app/` is the Flutter app and `core/pitocore` the Python core. See [docs/core-api.md](docs/core-api.md) for the API,
[app/README.md](app/README.md) for building the app and [docs/core-setup.md](docs/core-setup.md) for the details of the
core and for packaging a release.

## License

Source-available for noncommercial use under [PolyForm Noncommercial 1.0.0](LICENSE).

- You may use, change and share it for noncommercial purposes.
- Whatever you share or build from PitoCORE must carry this license and the credit line in [NOTICE](NOTICE).
- Commercial use needs permission first.

Libraries and fonts by others keep their own licenses: [THIRD_PARTY.md](THIRD_PARTY.md).
