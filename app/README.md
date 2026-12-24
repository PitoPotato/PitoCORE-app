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

Each pairing makes two P-256 keys inside the device. The session key signs in without asking. On Android the unlock key
needs a fingerprint or PIN, enforced by the keystore. On Windows the app never asks: whoever is signed in to the Windows
account can use it. There, both keys stay in the TPM, or encrypted for that account when there is none.

## Test

`flutter test` needs no server. Set `SHOTS` to a folder to save a picture of every screen. `test/live_test.dart` runs
against a real core when `PITOCORE_LINK_FILE` names a file with a fresh pairing link and something approves it there.
