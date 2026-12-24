# PitoCORE app

One Flutter app for Windows and Android. It talks to the core described in `docs/core-api.md`.

## Build

Flutter 3.50.4. The project uses no Flutter plugins, since those need Developer Mode on Windows. What the app needs
from the system goes through one channel, `pitocore/device`, written in `windows/runner/device.cpp` and
`MainActivity.kt`.

```powershell
flutter build windows
flutter build apk --target-platform android-arm64
```

These builds are signed with your own debug key. `tools/release.ps1` signs releases, see `docs/core-setup.md`.

The logo is drawn in `docs/images/icon.svg`. The icons in `android/app/src/main/res`, `windows/runner/resources`
and `assets/logo.png` are made from it.

## Layout

- `lib/core`: pairing, sign-in, requests, events, the terminal socket and port tunnels. No widgets.
- `lib/ui`: the glass look, icons, chart, editor and navigation. `term_view.dart` is the only file that knows which
  terminal package is in use.
- `lib/screens`: one file for each section. Windows of 900 pixels or wider get the desktop layout.

## Keys

Shared machines use two P-256 identity keys inside the device. Existing machines switch from their original pairing
keys when the core supports device groups and the app has an unlocked session. The session key signs in without asking. On Android the unlock key
needs a fingerprint or PIN, enforced by the keystore. On Windows the app never asks: whoever is signed in to the Windows
account can use it. There, both keys stay in the TPM, or encrypted for that account when there is none.

## Devices

Open **Thiết bị của tôi** to add or remove a device. The paired app can show a QR code or copy a link for the new app.
A Windows PC can also show its own code for a paired phone to scan. That mode needs Tailscale on the PC to find online
machines. If discovery fails, show the code on the paired app and paste its link into **Ghép máy mới** on the PC.
Keep the code and link private. A mailbox expires after five minutes. Older cores keep working with their original pairings
and join the shared list after an update and an unlock.

An offline machine receives a removal when one of your devices next reaches it. A lost device that reaches the machine
first can still sign in. File and terminal access on Android still requires a fingerprint or PIN. Windows relies on
Windows sign-in. Any device with terminal permission can add or remove devices. Use `pitocore revoke` on the machine
to remove a device there directly.

## Test

`flutter test` needs no server. Set `SHOTS` to a folder to save a picture of every screen. `test/live_test.dart` runs
against a real core when `PITOCORE_LINK_FILE` names a file with a fresh pairing link and something approves it there.

On Linux, `flutter test test/group_live_test.dart` can test both group join flows and a removal on throwaway cores.
Set `PITOCORE_GROUP_FILE` to a JSON file containing an array of two or three objects with `origin` (HTTPS) and
`pairing_link` (fresh, with terminal permission). Set `PITOCORE_GROUP_OPENSSL` to the OpenSSL executable and approve
the initial pairings as the cores receive them. The test signs with P-256 keys held in memory.
