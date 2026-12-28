# Changes

## 1.1.0

- Update every machine from one device. "Update all" on Home and in Settings, under Updates, updates the cores of all paired
  machines at the same time, and this device last. Machines can be left out. One that is offline, busy or lacks permission says
  why and stops no other.
- The PitoCORE app on a Windows PC can be updated from another device too. An open app closes and opens again, a closed one stays
  closed, and unsaved work stops the update. The core of the PC checks the signature and restores the previous app on failure.
- Update the app on the device you press the button on by hand first. A phone always updates itself, since Android asks to
  confirm, and an app on Windows that runs from the ZIP is still updated by hand.
- A core on Linux with systemd older than 254, such as Debian 12, can be updated from the app. Up to 1.0.0 it could not, so run
  the install command once more on such a machine.

## 1.0.0

- A machine with a battery has a Battery page: charge, time left, power draw, wear against the design, voltage and charge
  cycles, as far as the machine reports them, with the level over the past day to year and the wear over time.
- Power cuts are recorded with their start, end, length and battery use, and summed up by month. The notice tells the length
  and the battery level when power is back. A phone that was offline gets the whole cut in one notice.
- Machines whose mains adapter has a name other than AC no longer report false or endless power cuts.
- Safe shutdown at a chosen battery level during a power cut, with time to cancel. Off by default, Linux only. The Linux
  machine first has to allow the core to power off, see [docs/core-setup.md](docs/core-setup.md).
- Update the app and the core together: the Battery page needs both at 1.0.0.

## 0.9.2

- Access, model and reasoning effort each have their own button under the text box of a Codex chat.
- Codex chats have the approval modes of the Codex app: read only, ask me, approve for me and full access. Full access asks
  for confirmation and needs terminal permission.
- Update the app and the core together: a core older than 0.9.2 only offers read only and ask me.

## 0.9.0

- Choose how the app looks. Four styles for the whole app: water glass, color tiles, one sheet and minimal. Then a layout for
  each part: Home, Overview, Docker, the sidebar, Files, Terminal, AI, Alerts and System. Any layout goes with any style.
- The app asks once, step by step and with a drawing of each choice, before it opens for the first time or after this
  update. Everything can be changed later in Settings, under Appearance, which now also holds the colors.
- Fine-tuning, next to the styles in Settings, for the small things: readings as water orbs, rings, dials, columns, segments,
  bars, a line of the past or only numbers, apart for Home and Overview; what Home shows; how AI usage, containers, small
  charts and icons are drawn; corners, spacing, background and shadows. Each choice has a sample.
- Home and Overview are redesigned. Home shows what needs you, every machine, open AI sessions and what is left of the AI
  plans. Overview shows the readings, long-term monitoring, containers with their memory and terminal sessions.
- The sidebar shows icons, icons with names, or a bar at the bottom of the window.
- Marking all alerts as read and clearing them is at the top of the Alerts page.
- The current machine has a card of its own in the Windows sidebar, apart from the sections of that machine.
- "Pair a new machine" on Windows holds both directions: pairing with a PC or server, and letting a phone control this PC.
- The app and the core do less while idle. The core asks Docker, tmux and the update source less often. A minimized or hidden
  Windows app stops refreshing its pages and asks each machine once a minute, and live logs catch up when shown again.
- Files ending in `.dpapi` count as sensitive and ask before they open.

## 0.8.0

- New Android widget in four sizes (2x1, 4x1, 2x2, 4x2) and four styles: rings, pulse, water tubes and water orbs. Choose
  the size, then what it shows (overview, one reading with its last hour, or alerts), then the style, with a live preview.
  Hold a widget to change it later. Widgets already on the home screen keep their place and machine.
- The AI page opens on two large buttons, Claude and Codex, each with what is left of its plan. Conversations, settings
  and folders come after choosing one. Plan usage is shown on Windows as well as Linux.
- Codex conversations are grouped by project folder. Add and name folders, search, rename and archive conversations.
- A Codex chat folds finished work into one line with its time, lists the changed files with their lines, and keeps
  model, effort and access next to the text box.
- Reach every built-in drive of a Windows PC (C:, D: and so on), not only your user folder. It is off until you turn it on
  under "Let a phone control this PC", or with `pitocore drives on`.
- Pairing a phone with a Windows PC now offers the AI permission. It was missing, so Codex and Claude stayed blocked.
- Change what a paired device may do without pairing again: in the Windows app under "Let a phone control this PC", or
  with `pitocore allow`.
- Project folders, the new Codex pages, usage on Windows, permission changes and all drives need this version of the core.

## 0.7.0

- Chat with Codex in the app, on Linux and Windows machines: conversations with folder and state, live answers, commands
  and file changes, files and images, and approval of what it wants to do. Choose model, effort and read-only or edit
  access. Needs Codex signed in on the machine.
- Turn on Claude Remote Control for a folder and talk to Claude on that machine from the Claude app. The trust and
  consent questions of Claude are answered by you in the terminal.
- Ask Codex about an alert. You review and edit a filtered excerpt before it goes through your own Codex to OpenAI, and
  the conversation stays read-only until you change access in chat.
- Install nine packaged Docker apps on managed Linux sources. Review network access and data folders before installing.
- Search Docker and system service logs together, follow new lines and open a service around an alert. Review filtered
  logs before copying or sharing them.
- Turn on automatic fixes for a Linux machine: start crashed containers, restart unhealthy ones and clean a nearly
  full disk. Every rule is off at first, and each fix is reported as a notification.
- Put a resizable widget on the Android home screen with CPU, RAM, disk, temperature and alerts. Tall widgets show
  several machines.
- Follow first steps before pairing, tour the pages of the first connected machine and review unfinished setup on Home.
- Report a problem from the app. The report hides private details, and you read and edit it before sharing. The app now
  records why its last run ended.
- The AI screen no longer opens Claude Code and Codex in a terminal. Use the Terminal screen for that.
- The AI screen shows Claude Code plan usage on Linux even without the status line hook. It keeps the last reading when a
  refresh fails.
- All of this except the widget, first steps and report needs this version of the core.

## 0.6.0

- The app speaks 12 languages. New installations start in English; change it in Settings, Display. An app that was used in
  Vietnamese stays in Vietnamese.
- Setup starts in English when Windows is neither in English nor in Vietnamese.
- Choose notifications for each machine on Android and Windows, catch up after a disconnect, hear when things are back to
  normal and send a test. Android asks once about notifications while the app is closed and helps check permission,
  battery limits and autostart.
- The core adds recovery thresholds, temporary muting of resource alerts, power and battery alerts, Docker changes,
  containers that must always run, machine starts and a daily 24-hour report. Needs this version of the core.
- See the state of the monitoring, process IDs, container restart counts and logs of the last hour.

## 0.5.0

- One approval lets a new device use every machine, and one removal takes it off all of them. New machines appear on
  your other devices. Needs this version of the core.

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
