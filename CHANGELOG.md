# Changes

## 0.4.3

- Windows: updating or removing the core no longer fails with "The recorded scheduled task changed". Cores up to 0.4.2
  need the new `PitoCORE-Setup.exe` once.
- Windows: updating the core from the app no longer fails while the old core stops, and Setup repairs a core that did
  not start again after a failed update.
- An installation or update of the core that was cut short is cleaned up or recovered on the next run.
- When the task that starts the core was changed or deleted, Setup says how and offers the usual one.

## 0.4.2

- The first public release. App and core look for new versions at `PitoPotato/PitoCORE-app`.
- The old monitoring bot is gone and the core package is now named `pitocore`. Cores up to 0.4.1 refuse the new name, so
  run the installer once to update them.
- `tools/keys.ps1` keeps the signing keys in one encrypted file and restores them on another computer.

## 0.4.1

- A button in the Windows app pairs a phone with this PC, and installs, updates or starts the core on it when needed.
- The QR scanner opens again in the released Android app.
- A button on the phone's main page goes straight to the camera.
- The AI page on a phone has helper keys, and the terminal gains Shift+Tab.

## 0.4.0

- A Windows installer that needs no administrator.
- One command installs the core and all it needs on Linux, with removal and `pitocore doctor`.
- App and core find new versions at a public source and update with one press, now also for the core on Windows.
- A new Android signing key that still installs over older versions.
- An icon, a license and install guides in two languages.

## 0.3.0

- Full Docker management, with updates that go back when the new image fails.
- Backups with restic, also to another PC.
- The core and its terminal on Windows.
- Signed releases; app and core update through a server.

## 0.2.x

- The first Android and Windows apps: pairing, terminal, files, services, AI, ports, alerts.
