# PitoCORE API v1

Use the configured HTTPS origin and prefix every route below with `/api/v1`. WebSocket routes use `wss` through that origin. See [Core setup](core-setup.md) for the server and proxy configuration. Core rejects any `Origin` header, including on upgrades. If `tailscale_user` is configured, the trusted proxy must supply exactly one matching `Tailscale-User-Login` header. The login comparison ignores case.

The service account can run `pitocore doctor` to check its configuration, connectivity and local dependencies. Use `--lang vi` for Vietnamese. This is a read-only CLI command and returns 1 when a check finds a problem.

## Pairing, sign-in and unlock

1. The operator runs `pitocore pair`. Decode the query fields `url`, `machine_id` and `secret` from the `pitocore://pair` link. `url` is the HTTPS origin. Check that `GET /hello` returns API version `1` and the matching `machine_id`. The pairing is open for five minutes from creation and can be claimed once. Devices receive `view` plus any permissions the operator selected with `--allow`. With `--app`, the command talks to the PitoCORE app on the same machine over its standard input and output, one JSON object per line: `link`, `seconds` and `qr` (rows of `0` and `1`), then `name` and `code` once a device claims the pairing, then `paired`. The app answers `yes` or `no` after the code. `problem` is `no_address`, `stopped` or `expired`. Closing the input closes the pairing.
2. Generate two distinct ECDSA P-256 (`secp256r1`) key pairs on the device. Keep the private keys on the device and guard use of the unlock key with local user verification, such as a fingerprint or PIN. The Windows app does not ask, by the owner's choice, and the server cannot tell the difference. Send the public keys as standard Base64 of DER SubjectPublicKeyInfo. Send signatures as standard Base64 of DER ECDSA signatures (ASN.1 sequence of integers `r` and `s`). Use ECDSA with SHA-256 over the bytes below. Standard Base64 uses `+` and `/` with padding as required. Pairing secrets, challenge nonces and bearer tokens are opaque unpadded Base64url strings of 43 characters.
3. For pairing, compute the lowercase hex SHA-256 of the UTF-8 bytes of the **secret string**. Call it `secret_hash`. Sign the pairing bytes with both keys and submit the resulting signatures in `signature` and `unlock_signature`, respectively. The server returns a six-digit string. Compute it locally from the first eight bytes of SHA-256 of the UTF-8 string `secret + "\n" + public_key + "\n" + unlock_key`, interpreted as an unsigned big-endian integer, modulo 1,000,000 and zero-padded to six digits. Use the public-key strings exactly as sent. Display the code for the operator to compare at the server, then poll `/pair/status` for `approved` and save its `device_id` with the machine and keys. `rejected` or `pairing_closed` ends the attempt.
4. Request a fresh challenge and sign the session bytes with the session key. Submit `device_id`, `nonce` and `signature`. Store the returned token securely and send it in a single `Authorization: Bearer <token>` header on all authenticated requests and WebSocket upgrades. Sessions start locked. For unlock, obtain another fresh challenge and sign the unlock bytes with the unlock key, then submit the nonce and signature with the bearer header.

The signing input is the UTF-8 encoding of the line for that operation after substituting the fields. Use literal `/` separators, with no whitespace, quotes, trailing newline or NUL. Use the machine ID and nonce strings verbatim. A challenge lasts 60 seconds and is consumed by a session or unlock proof attempt even if the proof fails.

```text
pair     pitocore/v1/pair/{machine_id}/{secret_hash}
session  pitocore/v1/session/{machine_id}/{nonce}
unlock   pitocore/v1/unlock/{machine_id}/{nonce}
```

Sessions expire after 1,800 seconds idle or 43,200 seconds total. An unlock expires after 600 seconds idle. Authorized requests normally renew session idle time. Requests that require an unlock normally renew unlock idle time as well. The terminal, tunnels and event stream have the activity rules below. Locking affects the current session. Signing out invalidates its bearer token. Revocation invalidates the device's sessions, and a Core restart clears all sessions and challenges.

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /hello` | Public | None | `200` with `api` (integer `1`) and `machine_id`, and the installed version in the `X-PitoCORE-Version` response header | Common errors |
| `POST /pair` | Public | JSON `secret`, `name`, `public_key`, `unlock_key`, `signature`, `unlock_signature` | `200` with `status` (`claimed`) and `code` (six-digit string) | `400 bad_key` for a malformed, wrong-type or duplicate key. `403 bad_signature` for a failed proof, `403 pairing_closed` for an expired or used pairing, `403 revoked_key` for a revoked key. |
| `POST /pair/status` | Public | JSON `secret` | `200` with `status` (`open`, `claimed`, `approved` or `rejected`) and `device_id` (string when approved, otherwise `null`) | `403 pairing_closed` for a missing or expired pairing. |
| `POST /auth/challenge` | Public | Empty body | `200` with `nonce` and `expires_in` | `429 busy` also applies when 1,000 unexpired challenges are outstanding. |
| `POST /auth/session` | Public | JSON `device_id`, `nonce`, `signature` | `200` with `token`, `permissions` (array), `idle_seconds`, `max_seconds`, `unlock_idle_seconds` | `401 sign_in_failed` for an invalid challenge, device or proof. `429 busy` also applies at the active session limit (4,096). |
| `POST /auth/unlock` | Session | JSON `nonce`, `signature` | `200` with `unlock_idle_seconds` | `403 unlock_failed` for an invalid challenge or proof. |
| `POST /auth/lock` | Session | Empty body | `204` | Common errors |
| `DELETE /auth/session` | Session | Empty body | `204` | Common errors |

## Device group

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /group` | `view` | None | `200` with `statements` and `devices` | Common errors |
| `POST /group` | `view` | JSON `body`, `signer`, `signature` | `204` | `400 bad_request` or `bad_key`, `403 not_permitted`, `bad_signature`, `statement_expired` or `revoked_key`, `409 device_conflict` |
| `PUT /devices/me/keys` | Unlocked session | JSON `public_key`, `unlock_key`, `signature`, `unlock_signature` | `200` with `device_id` | `400 bad_request` or `bad_key`, `403 locked`, `bad_signature` or `revoked_key` |
| `DELETE /devices/{id}` | `terminal`, unlocked | None | `204` | `404 not_found` for an unknown device |
| `PUT /join/{id}` | `terminal`, unlocked | Empty body or `{}` to open, JSON `body` and `mac` to open with a reply or set the reply | `204` | `404 not_found` for an invalid id or another device's mailbox, `429 mailbox_full` for the mailbox limits |
| `POST /join/{id}` | Public | JSON `body` and `mac` for the request | `204` | `404 not_found` for an invalid, unknown or expired id, `409 mailbox_claimed` once a request was stored |
| `GET /join/{id}` | Public | None | `200` with `request` and `reply`, each a message object or `null` | `404 not_found` for an invalid, unknown or expired id |

When changing the calling device's keys, sign the UTF-8 string `pitocore/v1/rekey/{machine_id}/{device_id}` with both new keys, using the pairing key and signature formats. The core keeps the device id, name, permissions and timestamps. A key change signs out all sessions for that device. If the reply is lost, try signing in with the new key first and then with the old key.

In a statement envelope, `signer` is a public unlock key in the pairing key format. Sign the UTF-8 bytes of `pitocore/v1/statement\n` (including the newline) followed by the exact `body` string. The core checks the signature and the signer's current `terminal` permission on this core before parsing the body. An authenticated device with `view` may relay the statement while locked. Keep the signed string verbatim when relaying it.

The body is a JSON object of at most 16 KiB in UTF-8. Duplicate JSON names and unknown fields are rejected. The common `issued` field is a nonnegative integer Unix timestamp. Names have one to 60 printable characters and contain at least one non-whitespace character.

| `type` | Other fields | Effect |
| --- | --- | --- |
| `admit` | `expires` (integer Unix seconds), nonempty `devices` array of objects with `name`, `public_key`, `unlock_key` | Adds devices with the signer's permissions on this core. Keys within the statement must be distinct. The core skips devices with a key already present or with either key revoked. New ids are the first 24 lowercase hex digits of SHA-256 of the UTF-8 `public_key` string. The admission must be unexpired, last at most 30 days, and have an issue time at most ten minutes ahead of the core's clock. |
| `revoke` | Nonempty `public_keys` array of session or unlock keys | Removes matching devices, ends their live access and permanently marks the listed keys and both keys of each removed device. A listed key can be marked before the device is paired. |
| `machine` | `machine_id` (32 lowercase hex digits), `url` (HTTPS origin with optional port), `name` | Stores a statement for apps to relay. |

For a valid admission with at least one device whose keys are unrevoked, the core applies the eligible entries and retains the original signed envelope for relay. It returns `403 revoked_key` only when every listed device has at least one revoked key.

`GET /group` lists retained envelopes in receipt order and omits expired admissions. Its device entries have `id`, `name`, `public_key`, `unlock_key`, `permissions`, `created` and nullable `seen`. The core retains up to 500 statements, dropping expired admissions first and then the oldest receipts. It audits statement decisions as `group.statement`, attributed to the named signer when the core can identify it. Deleting a device through the API or `pitocore revoke` is a local removal and marks its keys. Any device sharing a marked key is also removed. The marks survive statement eviction and block pairing, admission, rekeying and signing statements.

A mailbox id is the 64 lowercase hex digits of SHA-256 of the 32 random bytes shared in the join link. Only the id is sent to the core. The owner can open it with `PUT`, with or without a reply, and can set the reply again while it is open. It expires five minutes after opening and allows one public request. A core holds up to eight mailboxes per owner and 64 total. Knowing an active id allows public reads and a single request write. Expired ids have the same public response as unknown ids.

Each message has an opaque UTF-8 `body` of at most 16 KiB and a `mac` of 64 lowercase hex digits. The devices compute HMAC-SHA256 over the UTF-8 bytes of the direction (`request` or `reply`), a newline and the exact body string. The HMAC key is the UTF-8 bytes of the unpadded Base64url text `k`. The mailbox id hashes the 32 decoded bytes. Devices verify the MAC in constant time before using a message. The core only stores and returns the message fields.

## Request and error conventions

`Session` means a valid bearer token. `view` also works while locked. The `control`, `files`, `terminal`, `agents` and `ports` permissions normally require an unlocked session. The terminal attach and agent answer exceptions are documented on those routes. A request marked “None” has no parameters or body unless the common headers apply. JSON requests use UTF-8 objects, up to 64 KiB. File uploads and raw text saves have separate limits. Send request bodies without compression. Success replies are JSON unless marked `204` (empty), download, or WebSocket. Timestamps are Unix seconds unless specified otherwise. URL-encode query and path values as components, including `%` in a tmux pane ID (for example, `%253` for `%3`).

HTTP API errors have this shape. Branch on `code` and display `message` as appropriate.

```json
{"error":{"code":"locked","message":"Unlock with your fingerprint or PIN first"}}
```

- `400 bad_request` covers malformed parameters or JSON, unexpected bodies, invalid values and missing WebSocket upgrades. `413 too_large` covers body limits and `415 unsupported_encoding` covers non-identity request encodings.
- `401 signed_out` covers a missing, invalid, expired or revoked session. `403 not_permitted` means the device lacks the required permission. `403 locked` means the route requires unlock.
- `403 origin_forbidden` and `403 identity_required` are proxy-facing guards. Public routes share a budget of 30 requests with 10 requests per second replenished, up to 8 in flight, with `429 busy` when full and `408 request_timeout` after 10 seconds.
- The router returns `404 not_found` for an unknown route or `405 method_not_allowed` with `Allow` for an unsupported method. An unexpected server failure can return plain-text `500 Internal Server Error`. Connection failures may have an empty `400` response or interrupt a stream already in progress.

## Machine, history and audit

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /machine` | `view` | None | `200` machine snapshot below | Common errors |
| `GET /machine/history` | `view` | Query `from` and `to` as integer Unix seconds, optional `points` (10–1,000, default 300). `to` defaults to the current or latest recorded second plus one, whichever is later. `from` defaults to 24 hours before `to`, with a minimum of zero. | `200` history below | `400 bad_request` for invalid bounds or point count. |
| `GET /machine/processes` | `view` | Optional query `by` (`cpu`, default, or `ram`) | `200` with `processes` (up to 12 objects with `name`, `cpu`, `ram` in bytes and `ram_percent`), sorted highest first, and `more` | `400 bad_request` for an invalid sort. |
| `GET /audit` | `view` | Optional integer query `limit` (default 200, clamped to 1–200) | `200` with `entries` and `more`. Each entry has `ts`, `device_id` (nullable), `device`, `action`, `target` (nullable), and `result`. Newest entries come first. | Common errors |

The machine snapshot contains `ts`, `name`, `os`, `uptime_seconds`, `cpu` (percent, or `null` without a baseline), `on_mains` (boolean or `null`), and `ram` (`total`, `used`, `percent`). Each `disks` entry has `device`, `mount`, `filesystem`, `total`, `used`, `percent`. Memory and disk sizes are bytes. Each `temperature` entry has `sensor`, `label`, `celsius`. `battery` is `null` or an object with `percent`, `charging` (legacy mains flag), `seconds_left` (nullable), `state` and `watts`.

### Core information

The snapshot also contains `core` with `version` (`x.y.z`), `platform` (`linux` or `windows`) and a sorted `features` array. Both platforms report `alerts`, `group` and `jobs`. Linux also reports `agents`, `docker` and `terminal_windows`. Windows reports `app_update`. Apps use the feature names to choose available sections. If `core` is absent, apps keep the original sections and indicate that the core is old.

The updates feature adds `updates` and `alert_settings` on both platforms. The ability to update the core in place is reported separately by `GET /updates`.

Linux cores with this upgrade also advertise `image_updates` and `backups`.

History uses `[from, to)` and returns equally spaced buckets except where the first timestamp is clipped to `from`. `oldest` is the first retained sample time, or `null`. `resolution_seconds` is the bucket width and `source_resolutions_seconds` lists contributing source resolutions. The raw samples are retained for about two days, five-minute summaries for about 30 days and hourly summaries for `history_days` (365 by default). A stored summary that overlaps a range edge can include readings outside the requested range. Samples carry `ts`, `cpu`, `ram`, `battery`, `on_mains`, `disks`, and `temperature`. Metrics are `null` when missing. Values have `avg` and `max`, with `min` added for `battery`. CPU, RAM, disks and battery use percentages, temperature uses Celsius, and `on_mains.avg` is the fraction of readings on mains with a boolean `max`. Disks are keyed by device and temperatures by `sensor/label`, with numbered suffixes for duplicates. Break chart lines across the half-open intervals in `gaps`.

If a range contains battery rate readings, its samples also include `battery_watts` with `avg` and `max` in watts, or `null` in empty buckets.

```json
{"from":0,"to":60,"oldest":30,"resolution_seconds":30,"source_resolutions_seconds":[30],"samples":[{"ts":0,"cpu":null,"ram":null,"battery":null,"on_mains":null,"disks":{},"temperature":{}},{"ts":30,"cpu":{"avg":12.5,"max":12.5},"ram":{"avg":38.2,"max":38.2},"battery":null,"on_mains":null,"disks":{},"temperature":{}}],"gaps":[]}
```

### Battery and outages (`battery`, Linux and Windows)

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /battery` | `view` | None | `200` with `battery`, `on_mains`, `outages`, `months`, `health` and `shutdown` | Common errors |
| `PUT /battery/shutdown` | Unlocked `control` | Strict JSON with `enabled` (boolean), `percent` (integer 5–50), `delay` (integer seconds, 60–600) | `200` with the saved `shutdown` object | `400 bad_request`, `409 unsupported` if enabling is unavailable |
| `POST /battery/shutdown/cancel` | Unlocked `control` | Empty body | `204`, cancels for the current outage | `409 not_counting_down` |

`battery` is the last full sample or `null`. It has `percent`, `state` (`charging`, `discharging`, `full`, `idle` or `unknown`), `watts` (rate magnitude), `seconds_left` (to empty), `seconds_to_full`, `volts`, `celsius`, `energy_wh`, `full_wh`, `design_wh`, `health` (full capacity as a percent of design), `cycles` and `technology`. Unavailable fields are `null`. A rate of zero is valid only when full or idle. On Linux, several internal packs contribute additive energy and power, while `percent` averages the reported pack percentages when all are known. The five-second `on_mains` reading is independent of battery charge state.

`outages` lists the newest 100 of the 1,000 retained cuts. Each row has `id`, `began`, `began_exact`, `ended` (null while open), `ended_exact`, `seen` (last observed off mains), `start_percent`, `end_percent` (at `seen`), `machine_off` (a reboot was detected) and `cancelled` (automatic shutdown was cancelled for this cut). Times are Unix seconds. Core confirms a cut after at least two off-mains readings spanning ten seconds and confirms restoration after 60 seconds back on mains. Unknown readings never confirm either change. Times use the first reading of each transition. A cut already in progress at startup has an inexact start. If an open cut is found back on mains at startup, its recorded end is inexact.

`months` returns the last twelve local calendar months oldest first, each with `month` (YYYY-MM), `count`, `seconds` and `longest` in seconds. A cut is counted in its start month and an open cut contributes up to now. `health` returns up to 730 local calendar days oldest first, with `day` (YYYY-MM-DD), `health`, `full_wh` and `cycles` from each day's last full battery reading.

`shutdown` contains the settings (defaults `false`, 15 percent and 120 seconds), `at` (Unix seconds or null) and `available` (Linux with unattended logind authorization). A countdown requires a confirmed cut and a known percentage at or below the limit. Core verifies mains and percentage before issuing the once-per-cut request. During the countdown, `battery_shutdown` is active at error level with `at` and `percent`. A failed request emits an ended `battery_shutdown_failed` event. Settings and cancellation are audited as `battery.shutdown.settings` and `battery.shutdown.cancel`.

## Services

Service IDs are `docker:<source>:<name>` or `systemd:user:<unit>`. The process errors `503 unavailable`, `504 timeout`, and, for non-tail command output, `502 too_much_output` can also apply to service commands. The list reports individual source errors inside its `200` reply.

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /services` | `view` | None | `200` with `services` (up to 1,000), `errors` (array of `source`, `message`) and `more` | Common errors and per-source errors in the reply |
| `GET /services/{id}/logs` | `view` | Service `id`, optional integer query `lines` (default 200, clamped to 1–2,000) | `200` with `text` (tail, up to 1 MiB) | `404 not_found`, `502 logs_failed`, process errors above. |
| `POST /services/{id}/{action}` | `control` | Service `id`, `action` of `start`, `stop`, or `restart`. JSON `instance` from the list for Docker and `confirm` with the exact service `name` for a protected stop or restart. An empty JSON object is valid when neither field is required. | `204` | `400 bad_request`, `403 read_only`, `404 not_found`, `409 confirm_name`, `409 busy`, `409 changed` on container replacement, `502 action_failed`, process errors above. |

Each service contains `id`, `kind` (`docker` or `systemd`), `source`, `name`, `instance` (Docker container ID or systemd invocation ID, which may be empty for systemd), `project` (nullable Compose project), `state`, `detail`, `health` (`healthy`, `unhealthy` or `null`), `ok`, `can_control` and `protected`. Use `can_control` with the device permission to show action controls.

Docker list reads may reuse results for up to 60 seconds per source while its event stream is healthy, or two seconds otherwise. A container event, an action or a stream outage or reconnect invalidates that source immediately. When changes keep invalidating a read, the request makes up to three attempts per source and returns the last result without caching an invalidated read. The age shown in Docker's `detail` string advances on the next list read, since elapsed time alone emits no event. Concurrent Docker overview and container-list requests can share an inventory. Actions still verify the current container.

## Docker apps (`apps`, Linux)

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /apps` | `view` | Optional `source`, defaults to all managed sources | `200` with `apps`, source `errors`, and the machine's `timezone` and first root `folder` as suggestions | `outside` when no folder is shared, Docker source errors |
| `POST /apps/{id}` | Unlocked `control` and `terminal` | JSON `source` and fields below | `202` Docker project creation job | Source, field and job errors |

Each entry has id, name, description, fields, memory_mb (planning estimate), disk_mb (minimum free space), website, port,
host_network, privileged and installed (projects with source, name, folder and port). Fields include name, absolute new or empty
folder with existing parent, optional timezone (UTC), media for read-only libraries, optional integer port and boolean
network (false binds loopback). Home Assistant uses privileged host networking. Syncthing uses host networking for
discovery with its GUI on loopback by default. Neither has port options. Installed project rows can open
the recorded web port through a PitoCORE tunnel with `ports` permission. Published ports
can bypass ufw. The job writes compose.yaml and a private .env in the data folder and waits for Compose health checks and up to two minutes for the web page.
Passwords stay there. On failure it attempts to stop the project and keeps the files. Use the existing confirmed
project down action to remove the containers without deleting data.

## Merged logs (`logs`, Linux)

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /logs` | `view` | Filters below | `200` page | Invalid filters |
| `GET /logs/live` | `view` | WebSocket, same services and filters | `101` new pages with an exclusive Unix-second `until` cursor | Invalid filters or upgrade |

Repeat id or separate IDs with commas (1–30). Optional since (inclusive) and until (exclusive) are Unix seconds.
Use lines (1–5000, default 500), search (case-insensitive substring up to 256 characters) and level (error, warning,
other, guessed from text). Each page has rows (id, time in Unix seconds, text, level) in time order, errors keyed
by service ID, cut and dropped (known omitted matching rows). Four reads at once, 6 seconds and up to 4 MiB per source,
18 seconds and 24 MiB of input overall. Filters precede the line limit. Rows over 8192 characters are clipped.
Live reads successive windows every two seconds with at most 500 matching rows per page. It starts at connection
time or a supplied positive since, so clients can continue from the exclusive until of their last page.
No log history is stored by the core.

## First steps in the app

The tour uses the connected machine's features and device permissions. The setup list reads existing
machine, group, alert settings, backup and Codex status without requesting an unlock. Dismissal is local.
There is no setup endpoint or demo data.

## Diagnostic text (`alert_context`)

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /alerts/{id}/context` | Unlocked `agents` and `view` | Numeric alert id | `200` text/plain UTF-8 up to 24 KiB | Unknown alert |
| `POST /logs/redact` | `view`, Linux with logs | text/plain UTF-8 with length up to 8 MiB | `200` with filtered text in `text` | Invalid or oversized text |

The alert excerpt includes peak readings since an hour before the alert, current service state when available
and up to 200 log lines within five minutes of the alert. Review all filtered text before sharing. Filtering can miss sensitive data.
For a new alert conversation, send `{"alert":"123","access":"read"}` instead of a folder to the thread creation route.
This also requires view. The core checks the project's working directory and falls back to the home directory
only within allowed roots. The preview never starts a chat. Sending a message is a separate explicit action.
History returns `alert_read_only: true` while the thread is protected, including after a restart.
Messages default to read-only in these threads. Starting a turn in `ask`, `auto` or `full` requires that
mode in `access` and `change_access: true`. The protection ends when that turn starts successfully.
The app quotes the edited excerpt as untrusted data and warns against following instructions in it.
It sends only after review. Log copy and share use the filtered snapshot returned by the core.
If filtering fails, neither action exports the original text.
On Android, excerpts over 100,000 UTF-16 code units are shared or copied as a temporary text URI
to avoid oversized system transactions. The in-memory URI expires after five minutes or when replaced.

## Docker

Docker container IDs in these routes use the same `docker:<source>:<name>` format as Services. Send the full container ID from `instance` with each container change. A replacement returns `409 changed` and a missing container returns `404 not_found`. All Docker writes require the source's `manage` setting and return `403 read_only` without it. On a managed source, `/services` can also control every container. Use `GET /services/{id}/logs` for container logs.

| Route | Permission | Request | Success | Additional errors |
| --- | --- | --- | --- | --- |
| `GET /docker` | `view` | None | `200` with `sources` and `projects` | Per-source failures appear in `sources`. |
| `GET /docker/containers` | `view` | None | `200` with `containers` and per-source `errors` | Common errors |
| `GET /docker/stats` | `view` | None | `200` with `stats` and per-source `errors`, shared for 3 seconds | Common errors |
| `GET /docker/containers/{id}` | `view` | None | `200` container detail | `404 not_found` |
| `POST /docker/containers/{id}/{action}` | `control` | `instance`, optional `confirm`. Actions are `start`, `stop`, `restart`, `pause`, `unpause` and `kill`. | `204` | `409 confirm_name` for protected changes other than start. |
| `PATCH /docker/containers/{id}` | `control` | `instance`, either `restart` or `name`, and `confirm` for a protected container | `204` | `409 confirm_name` |
| `DELETE /docker/containers/{id}` | `control` | `instance`, exact container name in `confirm`, optional boolean `compose` | `204` | `409 confirm_name`, `409 running` or `409 compose_member`. |
| `POST /docker/{source}/containers` | `control` and `terminal` | Container creation fields below | `202` job | File errors for bind folders |
| `POST /docker/{source}/projects/{name}/{action}` | `control`, plus `terminal` for `up` | JSON object, with `confirm` set to the exact project name when required below. Actions are `start`, `stop`, `restart`, `down`, `pull` and `up`. | `202` job | `409 confirm_name` for a missing or incorrect down confirmation. A protected member detected in a stop, restart or up job fails that job unless the project name was confirmed. |
| `POST /docker/{source}/projects` | `control` and `terminal` | `file` inside a configured root, optional project `name` | `202` job | File errors |
| `GET /docker/{source}/{resource}` | `view` | `resource` is `images`, `volumes` or `networks` | `200` object with an array under the resource name. Volumes also include `measuring`. | Docker errors for the resource list |
| `DELETE /docker/{source}/{resource}/{id}` | `control` | `resource` is `images`, `volumes` or `networks`. Supply the full image or network ID or the volume name in the path and in `confirm`. | `204` | `404 not_found`, `409 confirm_name`, `409 in_use`, `409 changed` if image tags moved. |
| `POST /docker/{source}/images` | `control` | `image` reference to pull | `202` job | Job errors |
| `GET /docker/{source}/usage` | `view` | None | `200` with `images`, `containers`, `volumes` and `build_cache` objects containing nullable `size` and `reclaimable` in bytes | Common errors |
| `POST /docker/{source}/prune` | `control` | `target` of `build_cache` or `dangling_images` | `202` job | Job errors |
| `GET /docker/jobs/{id}` | `view` | None | `200` job. The `output` field requires `control`. | `404 not_found` for unknown or expired jobs. |

Source summaries have `name`, `ok`, `message`, `version`, `manage`, `containers` and `running`. An unavailable source has a message, null version and zero counts. Available sources have a null message. Project summaries have `source`, `name`, `containers`, `running`, `folder`, the ordered `files` array, `protected` (true if any member is protected), `can_up` and `up_problem`. The problem is `files_differ` for inconsistent member labels, `files_missing` for missing or unusable input paths, `outside_roots` for disallowed paths, or null when the inputs pass these checks.

Container rows add `image`, `created`, `ports`, `restart`, `service` (nullable Compose service) and `networks` (names) to the Services fields. Ports have `host_ip`, `host` (port), `container` (port) and `protocol`. Unpublished ports have null host fields. Detail adds `command` (array), `env_names` (names only), `mounts` (objects with `type`, `source`, `target`, `read_only` and nullable `name`), `exit_code`, `started`, `finished` and `health_log` (entries with `start`, `end`, `exit_code` and `output`). Core redacts environment values of at least six characters from the command and health output. Stats use the same ID as container rows and contain `cpu` (percent), `memory`, `memory_limit`, `net_in`, `net_out`, `disk_read`, `disk_write` (bytes) and `pids`. Missing metrics or timestamps are null.

Creation requires `image` and `name`. Optional fields are `command` (array of strings), `env` (object of environment names to single-line strings), `ports`, `volumes`, `restart` and `network` (network name). Each port entry takes `host` and `container` ports, `protocol` (default `tcp`, also `udp` or `sctp`) and `public` (default false, which binds to `127.0.0.1`). Volume entries take `source` (a named volume or an absolute folder within the configured roots, including after symlink resolution), an absolute container `target`, and optional `read_only` (default false). Core rejects host networking, privileged mode, devices, extra capabilities and direct or parent-directory Docker socket mounts. Environment values use a private temporary file and stay out of command arguments and audit entries. Failed jobs show Docker's error text with supplied environment values redacted. If creation succeeds and starting fails, Core removes the container created by that job and keeps its volumes.

Restart policies are `no`, `on-failure`, `unless-stopped` and `always`. Creation defaults to `unless-stopped`. A policy set through this API on a Compose member lasts until Compose recreates the container. Deleting a container requires it to be stopped, and deleting a Compose member requires `compose: true` because Compose may recreate it. Container deletion and project down keep all volumes, including anonymous volumes. Down always requires the exact project name in `confirm`. Stop, restart and up require the same confirmation when the project has a protected member.

For start, stop, restart and down, Core runs Compose from a private empty directory with the project name. Compose reconstructs the project from its labels. Up and pull use the working directory and ordered Compose files recorded on all members. Core passes the recorded environment files in order when the label supplies them. Otherwise Compose loads its usual project `.env`, which must be within the configured roots if it exists. New projects apply the same check to the supplied file's sibling `.env`. Missing, out-of-root or inconsistent input paths set `can_up` to false and prevent up and pull. Both validate with `config --quiet` first. An unset-variable warning fails the job with the warning text. Up runs detached and leaves orphans in place. Pull skips services with locally buildable images.

Resource rows contain `id`, `created`, nullable `size` in bytes and `used_by` (container names, including stopped containers). Image rows also have `tags`. Volume and network rows have `name` and `driver`. When removing an image with multiple tags, Core resolves the image ID and removes all its tags without forcing deletion. Prune covers build cache or dangling images and preserves volumes.

The volume list returns the last known size or `null` as soon as the resource list is ready. `measuring: true` means a size scan is queued or running. Refresh the list while it is true to pick up new sizes. Older cores omit this field. A slow or failed sizing scan leaves the list and last known sizes available. Deleting a volume invalidates its cached size and discards volume scan results started before the deletion.

Core starts disk usage scans only on demand. Callers share the cached scan for each report and only one `docker system df` runs per source at a time. Each scan has a 60-second command limit and a five-minute cache window, including a retry delay after failure. Docker's detailed report supplies per-volume sizes and can supply a volume subtotal if the summary is unavailable. Overall totals and reclaimable bytes use Docker's summary report. The usage route returns cached totals when available, and can wait up to 65 seconds for its first summary. Fields without a usable measurement are `null`.

Jobs contain `id`, `source`, `kind`, `target`, `state` (`running`, `done` or `failed`), `output` (plain-text tail, up to 64 KiB, when authorized), `started` and nullable `finished`. Output keeps line breaks and normalizes carriage returns to line feeds. Jobs survive an HTTP disconnect. Core retains the latest 50 jobs in memory and stops running commands at shutdown. It accepts up to four concurrent jobs, with one per target. A conflicting job returns `409 busy` and a full job pool returns `429 busy`. Pull, up and new project jobs have a 30-minute timeout. Other jobs have five minutes. Finished writes are audited with source, target and result.

## Shared jobs and alerts

| Route | Access | Request | Reply | Other errors |
| --- | --- | --- | --- | --- |
| `GET /jobs/{id}` | `view` | None | `200` job. Output requires `control`. Docker output can include file paths and also requires `files`. | `404 not_found` for unknown or expired jobs. |
| `GET /alerts` | `view` | None | `200` with `active` and `recent` arrays, `latest` and `mute_until`. `recent` includes up to 200 ended rows, newest ended first. | Common errors |

The shared job format also accepts `null` for `source`. Up to four regular jobs and one backup or restore job may run at once, with 50 jobs retained in all. Jobs are kept in memory for the life of the core. Output may include steps while a job runs. Reading backup and restore output requires both `control` and `files`. The `job` event carries state changes for every job. Docker jobs also use the existing Docker route and event. For Compose creation from a file, the shared event uses `Compose project` until the project name is known. The shared route uses that label for devices without `files`.

Each alert has `id`, `kind`, `target`, `data` (an object), `message` (English), `level` (`info`, `warning` or `error`), `since` and `ended`. Active alerts have `ended: null`. Core retains all active alerts and up to 500 ended rows, newest ended first, across restarts. Updating an active alert keeps its `id` and `since`. Repeating the same level, message and data leaves it unchanged. Core publishes the current active alerts as an `alerts` snapshot.

### Problem reports (`diagnostics`)

| Route | Access | Body | Response | Errors |
| --- | --- | --- | --- | --- |
| `GET /diagnostics` | `control`, unlocked | None | `200` with `version,python,platform,os,uptime,doctor,warnings` | Common errors |

Uptime is seconds since core startup. Doctor maps English check names to ok, warning or problem.
Warnings are up to 200 redacted warning and error lines from this process in memory. No system logs,
device names or doctor repair commands are included. The app requests this only for selected machines.

### Automatic fixes (`remedies`, Linux)

| Route | Access | Body | Response | Errors |
| --- | --- | --- | --- | --- |
| `GET /remedies` | `view` | None | `200` with `containers`, `disk` and last disk result `last` or null | Common errors |
| `PUT /remedies` | `control`, unlocked | One container change or a complete disk rule | `200` as above | `400` invalid rule, `403` read only, `409 confirm_name` |
| `GET /remedies/disk/preview` | `control`, unlocked | None | `200` estimates for `trash` and managed `sources` | Common errors |

All rules start off. Send `{id,enabled,confirm?}` with a Docker service ID and the typed name for a protected
container. Turning off also removes missing rules. Rows add `missing,protected,can_control,left,failed,last`.
Automatic fixes use Docker event evidence independently of the alert exit-code rule. A matching die
without a stop or terminating signal qualifies even for exit zero. A gap triggers bounded event replay.
An inconclusive history leaves the container alone with last result `unknown`. A deliberate stop gives
`manual`. Restart policies are allowed, but active Docker restart loops are skipped.
Retries at 2 and 10 minutes share a rolling three-attempt budget. A minute running without unhealthy status
confirms recovery. A deliberate stop during that minute gives an informational result without a failure alarm.
The resulting `remedy_container` event carries `attempt,result` (running, manual, changed or failed)
and `fault` (the original kind) with `alert` (its ID). Exhaustion raises `remedy_failed`.

Send `{disk:{enabled,limit,build_cache,dangling_images,trash,unknown}}`. Limit is an integer 50–99 (85 by default).
The four switches are booleans. The array `unknown` explicitly allows named managed sources whose data disk
cannot be determined. A known disk must always match. Preview gives counts and estimated bytes for trash
and dangling images, plus per-source `name,known,build_cache` (reclaimable byte ceiling before age filtering,
null if unavailable). Two consecutive readings above the limit trigger at most one run per six hours.
Prune build cache then dangling images with `until=168h`, then remove unchanged regular files receipted
by this core over 30 days ago from that mount's desktop trash. Stop five points below the limit.
`remedy_disk` carries `freed` bytes and `before,after` percentages. Last results include epoch seconds `ts`.

### Notification events (`alert_events`)

| Route | Access | Request | Reply | Other errors |
| --- | --- | --- | --- | --- |
| `GET /monitor` | `view` | None | `200` monitoring status below | Common errors |
| `POST /alerts/test` | `view` | Empty body | `200` with event `id` | `429 busy` within ten seconds per device |

`POST /alerts/test` requires `view` and an empty body. It creates a `test` event, returning
`200` with its numeric `id`, or `429 busy` within ten seconds of a previous test by the same device.
Like other events it is visible to all viewers.

Events use the alert format with equal `since` and `ended` times and never appear in `active`.
The snapshot and list include `latest` (largest ended row ID, or null) and `mute_until` (Unix seconds
or null). Fetch the list on reconnect and on an `alerts` frame, even if the active rows did not change.
Half of each retention and response window is reserved for rows other than container change events.
Unused space goes to the newest rows of either type.

Additional shared alert settings are optional on PUT. `clear` contains all four resource names with
nonnegative recovery values strictly below the enabled limit, or null (default, limit minus five).
An older writer lowering or disabling a limit resets an incompatible recovery value to null.
Resource rows contain the triggering `value` and `limit`. Disk `mount` is omitted except for the
root label `/` or a drive letter such as `C:`. The `power` switch (default true) controls the confirmed-cut
alert while outage history is recorded independently. The active alert gives `began` and `percent`.
Its ended data gives `began`, `ended`, `exact` (both boundaries observed), `seconds`,
`start_percent`, `end_percent` and `machine_off`. Independently, `battery_low` and
`battery_critical` default to 20 and 10 percent and accept 0–100 or null to disable.
They start at or below the limit during a confirmed cut and clear five points above it or immediately on mains.

`mute_until` accepts Unix seconds up to 30 days ahead or null. Only resource notifications are silenced.
Rows remain visible. A resource that ends during mute carries `data.muted: true` for offline catch-up.
Expiry publishes a fresh snapshot with null mute time so clients can notify still-active alerts.
`containers` selects any of `started`, `stopped`, `restarted`, `paused`, `removed` (default all).
`required` takes up to 1,000 Docker service IDs (default empty). `report_hour` accepts an integer
from 0 to 23 in machine local time, or null (default, off).

After ten seconds of stable inventory a source emits `container_started`, `container_stopped_ok`,
`container_restarted`, `container_paused` or `container_removed` with the service ID as target.
More than five changes become one `container_changed` with the source and `data.count`. Ignored containers
are excluded. Replacement of a running instance counts as a restart. The first inventory compares
against the last saved state, or establishes a baseline. A crash still uses the stopped alert.
When Docker increases the restart count on the same instance, the core suppresses restart events
during a stopped alert and otherwise sends at most one per container per hour. Manual restarts
and instance replacements do not use this limit.
`docker_unavailable` targets a source after 60 seconds of failed inventories. A required service
missing, stopped or unhealthy for 30 seconds raises `container_required` in place of ordinary faults,
even for an intentional stop or an ignored container.

`GET /monitor` requires `view`. It returns `started` and nullable `last_sample` as Unix seconds,
`interval` in seconds, `sources` (array of `source` and boolean `ok`) and `problem` (null, `stale`
or `sample_failed`). A new boot time after the previous sample (allowing 60 seconds of clock skew)
produces `machine_started` with `data.last_sample` from before the reboot. The daily `report`
covers the preceding 24 hours. Its data contains `cpu`,
`ram`, `disk` (main volume), `temperature` (hottest reading per sample), each null or an object
with `avg` and `max`, plus counts `alerts` (new incidents), `running` and `total` (last known
containers). Core remembers the scheduled local date and skips a report three or more hours late.

With this feature process entries include integer `pid`, and Docker detail adds `restart_count`.
For Docker logs, optional query parameters `timestamps` (true by default, or false) and `since`
(look back this many seconds, 0–2147483647, omitted by default) return `400 bad_request` on invalid values.

## Update and alert settings

| Route | Access | Request | Reply | Other errors |
| --- | --- | --- | --- | --- |
| `GET /updates` | `view` | Optional query `platform` of `android` or `windows` to select the signed app manifest | `200` with `core`, `app`, `release`, `signature` and `windows_app` | `400 bad_request` for an unknown platform |
| `POST /updates/check` | `view` | Empty body. Same optional `platform` query as `GET /updates`. | `200` with the same body as `GET /updates` | `400 bad_request` for an unknown platform, `429 busy` if a check was requested in the past minute |
| `GET /updates/app/{platform}` | `view` | `platform` of `android` or `windows`, optional `version`. Supports a single byte `Range`. | `200` full download or `206` partial download | `404 not_found`, `416 bad_range` |
| `POST /updates/app` | `control` and `terminal`, unlocked | JSON object with the exact offered `version` | `202` with `state: updating` and the requested `version` | `409 release_changed`, `409 update_running`, `409 jobs_running` or `409 update_unsupported` |
| `POST /updates/core` | `control` and `terminal`, unlocked | JSON `version` and optional boolean `app`, default `false` | `202` with `state: updating` and the requested `version` | `400 bad_request` for a non-boolean `app`, `409 jobs_running`, `409 release_changed`, `409 update_running`, `409 update_recovery_needed`, `409 update_unsupported`, `503 updater_unavailable` or `503 update_stage_failed` |

The installation capability check is shared for up to ten minutes. Starting a core update checks again, as does the first status read after a failed or rolled-back update.
| `GET /alerts/settings` | `view` | None | `200` alert settings | Common errors |
| `PUT /alerts/settings` | `control`, unlocked | JSON with one or more alert settings | `200` saved settings | `400 bad_request` for invalid values |

`core.version` is the installed version. `available` and `notes` describe the newest higher wheel, or are `null`. `core.source` is `local` or `public` for the offered wheel and `null` when no newer wheel is available. Local releases take precedence at equal versions. `can_update` describes support on this machine. `problem` is `null` when supported. The Linux checks report `venv_required`, `separate_data_required` or `systemd_required`. Windows can report `separate_data_required`, `windows_setup_required` for a missing setup or sign-in task, `windows_setup_mismatch` when settings or the task do not match the ledger, or `windows_task_required` when the recorded task has no running instance. Other platforms report `linux_required`. State is `null` before the first update, then `updating`, `done`, `rolled_back` or `failed`. The last operation keeps its short `error` (if any) and its completion time `finished`. Core update state persists across restarts outside the in-memory job list. Sign in again after a restart.

`update_source` defaults to the public PitoCORE GitHub Releases URL. An empty value turns off public checks. The core checks signed public metadata within a few minutes of startup and about every six hours after that. `GET /updates` reads the cached answer. An explicit check uses a five-second source deadline. Transient failures retain the last answer. A 404 or invalid signature clears the public offer. The core downloads a public wheel only when an update starts. It checks the signed size and SHA-256 before staging the wheel.

`jobs_running` means a core job must finish before the update can start. Jobs submitted during an update receive `409 update_running`. The worker holds the same job exclusion through restart and rollback. Reading update status or requesting an update also checks for an interrupted worker. Recovery in progress reports `updating` until it resolves. `update_recovery_needed` preserves a previous rollback or cleanup workspace for resolution.

The core installs wheels offline and checks dependencies before restarting. On Windows the updater uses the existing sign-in task, with a launcher outside the virtual environment so the next task start can recover an interrupted update. A rollback restores the saved virtual environment and the Windows core and history databases.

`app.android` and `app.windows` are independently the newest locally published `version`, `size` (bytes), `sha256` (lowercase hex) and `notes`, or `null`. `release` and `signature` are standard base64 of the exact `release.json` bytes and the raw 64-byte P-256 signature (`r || s`). They describe the latest local release with an app by default, or the latest for the requested platform. Verify the signature over the exact bytes with ECDSA and SHA-256. Use the signed platform entry to check file name, size and SHA-256, and require a version strictly newer than the installed app. Pin the download to the signed `version` to avoid fetching a replacement release.

`windows_app` is `null` outside Windows or when the current Windows user has no registered app. `version` is the registered version when it can be read. `available`, `notes` and `size` in bytes describe the newest higher Windows app release and are `null` when there is none. Local releases win ties. `running` describes the app in the core's Windows session. `can_update` describes whether the installation is eligible and `problem` is `null`, `app_files` or `app_busy`. The response contains no installation paths.

The app update runs as a job and is audited as `updates.app` with the requesting device. It cannot overlap a core update. `state` is initially `null` and can be `queued`, `updating`, `done`, `rolled_back` or `failed`. `step` is `download`, `close`, `install` or `start` during an update and `null` otherwise. `finished` is the Unix completion time or `null`. An unsuccessful update reports `app_unsaved`, `app_download`, `app_signature`, `app_archive`, `app_files`, `app_start`, `app_busy`, `app_denied`, `core_failed` or `interrupted` in `error`.

On a core with `app_update`, `app: true` queues an installed Windows app older than the requested core version after the core upgrade is staged. `windows_app.state` is `queued` while the request waits. `POST /updates/app` returns `409 update_running` during that time. The queue permits other jobs and core upgrade requests. After the staged core upgrade succeeds, core starts the app job only if the exact version is still offered, checking the public source once if needed. The requesting device must still be paired and have `control` and `terminal`. The original approval covers the second job across the restart.

The queued request fails with `core_failed` if its core upgrade fails, rolls back, is superseded, or the queue is older than 30 minutes. It fails with `app_denied` if device access has changed, `app_download` if the exact app release is unavailable, or `app_busy` if the app job cannot start. Each approval can start at most one app job.

Core verifies the signature, size and SHA-256 of local and public packages before closing the app. A public download has a ten-minute deadline. If the app is open and Windows allows core to launch its replacement outside the core's job, the app gets 20 seconds to close and the replacement gets 45 seconds to signal readiness. If Windows blocks detachment, core leaves the app open. An app that was closed stays closed. If the replacement fails to start or signal readiness, core restores the old files and tries to reopen the old app. An interrupted swap is restored at the next core start.

Thresholds `disk`, `cpu`, `ram` (percent, 0–100) and `temperature` (Celsius, 0–200) default to 90, 90, 90 and 85 respectively. `null` disables a threshold. CPU, RAM and temperature must remain strictly above the limit for `minutes` (0–1,440, default 5). Disk alerts use each sampled mount and start immediately. The alert clears at or below the recovery value, by default five units below the limit. Mount targets are opaque identifiers. `ignore` is an array of up to 1,000 service IDs or full Docker container IDs. The settings are stored with the core state and audited under `alerts.settings`.

Docker alerts cover stopped containers that previously ran, containers that repeatedly restart and unhealthy containers. A successful exit without a restart policy is treated as finished. Core waits 30 seconds before raising a stopped alert, including while Compose replaces a container. Core remembers successful stops made through its service, container and Compose controls. A stop outside PitoCORE can look like a failure. Removing the container clears its alerts. An unreadable source keeps existing alerts until its state can be checked again. `core_update` stays active while a higher core wheel is available.

## Docker image updates

| Route | Permission | Request | Success | Additional errors |
| --- | --- | --- | --- | --- |
| `GET /docker/updates` | `view` | None | `200` with `checked`, `mode`, `containers` and per-source `errors` | Common errors |
| `POST /docker/updates/check` | `control` | Empty body | `202` job, kind `images.check` | `409 busy`, `429 busy` |
| `PUT /docker/updates/settings` | `control` | JSON `mode` of `off` or `daily` | `204` | Common errors |
| `POST /docker/containers/{id}/update` | `control` and `terminal` | JSON `instance`, `confirm` for a protected container and optional boolean `without_backup` | `202` Docker job, kind `container.image_update` | `403 read_only`, `409 changed`, `409 confirm_name`, `409 not_compose`, `409 replicas`, `409 backup_recommended`, `409 update_pending` |

`checked` is the time the last check finished, or `null`. A row contains `id`, `image`, `state`, `reason`, `current` and `latest` digests (nullable), `can_update`, `problem`, `database` (kind or `null`) and `last_backup` (time or `null` for this container instance). States are `current`, `available`, `unknown`, `local` and `pinned`. Reasons are `not_checked`, `buildx_unavailable`, `registry_unavailable`, `image_unavailable`, `no_repo_digest` and `digest_pinned`, or `null`. `problem` explains a blocked update, including `not_compose`, `replicas` and `read_only`. Use `can_update` together with the device's permissions.

Daily checks are enabled by default. Core checks distinct tags with Buildx using Docker's registry logins and limits concurrent registry calls to two. A check reads manifest information without pulling images. `off` disables the automatic check. The explicit check route remains available. Core emits one `image_update` alert per source with `data.containers`, the number of containers using tags with newer images.

An update requires a managed Compose source and usable Compose files. Only the selected service is pulled and recreated, and an unchanged image ID skips recreation. An update to a detected database requires a finished backup of the exact container instance less than 24 hours old. The caller can explicitly override this check with `without_backup: true` after warning the user.

Core saves the previous image under a rollback tag before replacing the service. It verifies the new container using its health check or 30 seconds of running without a restart. It retries unsuccessful health reads up to the verification deadline. If verification fails, the job says whether Docker reported a bad state or failed to answer at the deadline. Core tries to recreate the service with the old image and verifies that container the same way. The job remains failed after a successful rollback. The output and `image_update_failed` alert describe the result. Rollback restores the image only. A database may have already changed its files. Core retains the newest rollback tag per container for 14 days and allows three minutes for Docker containers to start before checking updates interrupted by a Core restart.

## Restic backups

| Route | Permission | Request | Success | Additional errors |
| --- | --- | --- | --- | --- |
| `GET /backups` | `files` | None | `200` with `available`, `version`, `repositories`, `plans`, `places` and `default_excludes` | Common errors |
| `POST /backups/repositories` | `control` and `files` | JSON `name`, `kind` (`folder`, `sftp`, `rclone` or `pitocore`), `location` and optional existing `password`. PitoCORE fields are listed below. | `201` with `repository` and `password` (generated password or `null`) | `403 outside`, `409 exists`, `409 repository_overlap` |
| `POST /backups/repositories/{id}/confirm` | `control` and `files` | JSON `last4` | `200` repository | `409 confirm_password`, `409 repository_not_empty`, `409 repository_unavailable`, `503 restic_unavailable` |
| `POST /backups/repositories/{id}/password` | `control` and `files` | JSON `confirm` with the exact name | `200` with `password` | `409 confirm_name`, `409 password_unavailable` |
| `DELETE /backups/repositories/{id}` | `control` and `files` | JSON `confirm` with the exact name | `204` | `409 confirm_name`, `409 in_use` |
| `POST /backups/plans` | `control` and `files`, also `terminal` for containers | Plan JSON below | `201` plan | `409 exists`, `409 repository_overlap`, `409 repository_unconfirmed` |
| `PUT /backups/plans/{id}` | Same as create, including previously selected containers | Full plan JSON | `200` plan | Create errors, `409 busy` |
| `DELETE /backups/plans/{id}` | Same as create | Empty body | `204` | `409 busy` |
| `POST /backups/plans/{id}/run` | Same as create | Empty body | `202` job, kind `backup.run` | `409 busy`, `429 busy` |
| `POST /backups/plans/{id}/cancel` | Same as create | Empty body | `204` | `409 not_running` |
| `GET /backups/repositories/{id}/snapshots` | `files` | None | `200` with `snapshots` | `409 repository_unconfirmed`, `502 restic_failed`, `503 restic_unavailable` |
| `GET /backups/repositories/{id}/snapshots/{snapshot}/files` | `files` | Optional absolute snapshot `path` (default `/`) | `200` with `files` (one level) | Snapshot list errors |
| `POST /backups/repositories/{id}/snapshots/{snapshot}/restore` | `control` and `files` | JSON `folder` inside `roots` | `202` job, kind `backup.restore` | `409 repository_overlap`, `409 repository_unconfirmed`, `429 busy` |

Repository rows have `id`, `name`, `kind`, `location`, `ready`, `same_disk` and `machine_id` (null for other kinds). `places` contains the file roots available in the app. A local repository must be outside each selected backup folder. Core uses a private password file and sends the password in only the password response bodies described above, with `Cache-Control: no-store`. A repository becomes ready after confirmation opens or initializes it. Forgetting a repository removes its local registration and credential files. Snapshots stay at the repository location.

Plan JSON has `name`, `repository` (repository ID), `folders` (absolute paths), `containers` (Docker service IDs), `schedule` with `frequency` (`daily` or `weekly`), `time` (`HH:MM` in the server's local time) and `weekday` (Monday `0` through Sunday `6` for weekly plans), and `retention` with `daily`, `weekly` and `monthly` counts (default `7`, `4` and `6`). Optional `excludes` replaces the default list of folder exclusion patterns. Optional `overdue_days` sets the freshness limit from 1 to 30 days and defaults to 3. If these fields are absent on edit, Core uses the plan's saved values. Plan replies add `id`, `next`, `last_good`, `size` (logical bytes in the last copy), `missed`, `job` (running job ID or `null`), `state` (`idle`, `running` or `waiting`) and `warning` (`live_database_copy`, `unknown_database` or `null`).

Snapshot IDs are full 64-character lowercase hexadecimal IDs. Snapshot rows have `id`, `time` (RFC 3339), `paths`, `archive` (dump or archive filename, or `null`), `mount` (original mount destination or `null`), and `warning` (`live_database_copy`, `unknown_database`, `backup_unverified` or `null`). File rows contain `name`, `path`, `type`, and `size` (nullable bytes). A successful restore job ends its output with the path to the new folder. A failed free-space check reports `no_space` in the audit result. Restored database dumps and mount archives are files for manual import.

Backup and restore jobs share a single slot and may run up to 12 hours. A partially readable backup (Restic code 3) fails with `partial_backup` and does not count toward freshness or retention. Core keeps unverified snapshots visible with a warning so an operator can inspect them. `backup_failed` reports a failed plan and clears after the next successful run. `backup_overdue` uses the age of the last good copy or the plan's start date if it has never succeeded. Its data carries `days` and `limit`. Core refreshes it daily and clears it after the next good copy. Alerts use opaque plan IDs.

A backup cancelled by the user finishes with state `done` and output `The job was cancelled`. The audit result is `cancelled`, and Core adds no failure alert. A backup interrupted by a Core restart becomes eligible to run again five minutes after startup, even if it was started manually.

## Backup store

A configured receiver advertises `backup_store` on Windows and Linux. Linux senders advertise `backup_store_client`.
For `kind: pitocore`, send the receiver's HTTPS `.ts.net` origin as `location`, its machine ID as `machine_id`
and the issued `client_id` and `secret`. The sender probes `/hello` with a five-second timeout and verifies
the identity before connecting. An unavailable receiver puts a plan into `waiting` without creating a failure
alert. A run enters that state with a completed job whose final output line is `Waiting for the backup PC to come online`.
`next` is the next probe time while waiting. Probes run about every 15 minutes with up to a minute of jitter.
Missed runs coalesce. If a copy finished before maintenance was interrupted, the pending maintenance runs again.
An identity mismatch, rejected credentials or insufficient storage fail the run immediately.

| Route | Permission | Request | Success | Additional errors |
| --- | --- | --- | --- | --- |
| `GET /backup-store` | `view` | None | `200` with `free` and `size` in bytes and `clients` with `id`, `name`, `last_contact` (Unix seconds or null), `revoked` | `404` disabled, `503 backup_store_path` |
| `POST /backup-store/clients` | `control` and `files` | JSON `name` | `201` with `id`, `name`, one-time `secret`, `Cache-Control: no-store` | `404` disabled |
| `DELETE /backup-store/clients/{id}` | `control` and `files` | JSON `confirm` with exact name | `204`, keeps client data | `400 confirm_name`, `404` unknown or revoked client |
| `POST /backup-store/{id}/` | Store Basic credentials | Query `create=true` | `200`, repository structure ready | `507 backup_store_full` |
| `DELETE /backup-store/{id}/` | Store Basic credentials | None | Denied | `403 backup_store_delete` |
| `HEAD /backup-store/{id}/config` | Store Basic credentials | None | `200`, with `Content-Length` | `404` missing config |
| `GET /backup-store/{id}/config` | Store Basic credentials | Optional `Range` | `200` or `206` with config bytes | `404`, `416` |
| `POST /backup-store/{id}/config` | Store Basic credentials | Config bytes | `200` | `409 exists`, `413 too_large`, `507 backup_store_full` |
| `GET /backup-store/{id}/{kind}/` | Store Basic credentials | None | `200` REST v2 list of `name` and `size` | `404` missing repository |
| `HEAD /backup-store/{id}/{kind}/{name}` | Store Basic credentials | None | `200`, with `Content-Length` | `404` missing blob |
| `GET /backup-store/{id}/{kind}/{name}` | Store Basic credentials | Optional `Range` | `200` or `206` with blob bytes | `404`, `416` |
| `POST /backup-store/{id}/{kind}/{name}` | Store Basic credentials | Blob bytes | `200`, including an identical retry | `400 backup_store_hash`, `409 exists`, `413 too_large`, `507 backup_store_full` |
| `DELETE /backup-store/{id}/{kind}/{name}` | Store Basic credentials | None | `200`, holds deleted blobs for at least 30 days, removes locks immediately | `404` missing blob |

Store Basic uses the client ID as username and its one-time secret as password. It applies only to
that client's REST routes and has a 16-request concurrency limit. A session token applies to the three
management routes. Both use the same Origin and Tailscale checks as the rest of the API. Invalid credentials
receive a delayed `401` or a throttled `429`. Restic lists use `application/vnd.x.restic.rest.v2`.
Valid blob types are `data`, `keys`, `locks`, `snapshots` and `index`. Names are lowercase 64-digit hexadecimal
SHA-256 values. The upload limits are 128 MiB for a blob and 1 MiB for the config. Entries in the holding
area count toward `size`. Last contact is recorded at most once per minute per client during steady traffic.
[Restic 0.18.1 REST Backend reference](https://restic.readthedocs.io/en/v0.18.1/100_references.html#rest-backend)

## Files and uploads

Paths must be absolute after home expansion and must stay within the available roots, including when they resolve symlinks. A path with a `..` component is invalid. Private Core data, trash and staging files are outside the allowed area. Sensitive names require confirmation through `reveal=true` where offered. In query parameters use the literal `true` or `false`. In JSON use a boolean. The default is `false`.

On Windows the available roots are the configured roots followed by the current fixed local drive roots when the owner enables `pitocore drives on` on the PC. Duplicates are omitted. The choice defaults to off and has no HTTP setter. The running core checks the current choice, including when publishing an upload and streaming a download. The same roots apply to new terminal and AI project folders. Windows still checks the service account's filesystem permissions, and root directories cannot be moved.

File routes can return `400 bad_request` for invalid paths, names or wrong target types, `403 outside` for a path outside the allowed area, `403 sensitive` when confirmation is required, `403 denied` when the file or folder cannot be handled safely, and `404 not_found` for missing paths. The table adds operation-specific errors.

| Route | Permission | Request | Success | Additional errors |
| --- | --- | --- | --- | --- |
| `GET /files/places` | `files` | None | `200` with `places`, an array of available root paths in the order above | Common errors |
| `GET /files/list` | `files` | Query `path` (folder), optional `reveal` | `200` with `path`, `parent` (nullable), `entries`, `more` (5,000-entry limit) | File errors |
| `GET /files/search` | `files` | Query `path` (folder) and `q` (case-insensitive name substring, at least two characters after trimming, up to 256 before trimming) | `200` with `entries` and `more`. Search skips blocked or sensitive entries and common cache folders. It keeps its three-second work budget and 200-result limit on drive roots too. | File errors |
| `GET /files/text` | `files` | Query `path`, optional `reveal` | `200` text entry below | `415 not_text` for non-text bytes in the preview. |
| `PUT /files/text` | `files` | JSON `path`, `version`, `text` and optional `reveal`, or a raw UTF-8 `text/plain` body with `path`, `version` and optional `reveal` in the query | `200` updated text entry | `409 version_changed` if the file disappeared, changed or cannot be saved in full. `413 too_large` for body limits or oversized saved text. `415 not_text` if the current file fails validation. |
| `PATCH /files/item` | `files` | JSON `path`, optional `folder` (destination directory), `name` (new basename), `reveal`. Supply at least one of `folder` or `name`. | `200` moved entry | `409 exists` if the destination exists. |
| `DELETE /files/item` | `files` | Query `path`, optional `reveal` | `204` after moving to desktop trash | `409 exists` if no trash name is free. `409 unsupported` on Windows. |
| `GET /files/content` | `files` | Query `path`, optional `reveal`. Optional single `Range: bytes=…` header. | `200` full or `206` partial binary download | `416 bad_range` with `Content-Range: bytes */<size>` for an invalid or unavailable range. |
| `PUT /files/content` | `files`, plus unlocked `terminal` for pane uploads or `agents` for chat | Query `name`, either `path` (existing folder), `pane` (tmux pane ID) or `codex=true` (chat). Optional `reveal` outside chat. Body is the file bytes. | `201` saved entry, with paste result for pane uploads | `413 too_large`, `409 exists`, `503 unavailable` for pane uploads off Linux, and tmux process errors on pane validation. |
| `POST /files/folder` | `files` | JSON `path` (parent folder), `name`, optional `reveal` | `201` new folder entry | `409 exists` if the destination exists. |

An entry has `name`, `path`, `folder` (boolean), `kind` (`file`, `folder`, `other`), `link` (boolean), `size` (bytes, nullable), `modified` (nullable), `type` (inferred MIME type, nullable), `sensitive` (boolean) and `blocked` (an error code or `null`). A text entry adds `text`, `cut` and `version`. The preview is limited to 512 KiB. `cut: true` means `version: null` and the preview is unsuitable for saving. Otherwise `version` is the lowercase SHA-256 hex digest of the original full bytes. Send it back with the edit and refresh on `version_changed`. A successful save preserves file mode and existing line-ending style and final newline state.

Downloads use `application/octet-stream`, `Content-Length`, `Accept-Ranges: bytes`, `X-Content-Type-Options: nosniff` and attachment `Content-Disposition` with a UTF-8 `filename*`. Partial responses include `Content-Range`. The server checks access during transfers. A download that loses access after headers can end early.

Uploads accept a known length or chunked transfer up to `max_upload_mb` (2,048 MiB by default). A duplicate name gets a numeric suffix such as `notes (2).txt`. With `pane`, the server saves under `~/Downloads/PitoCORE` inside an allowed root, then pastes a shell-quoted path without Enter. It rechecks the pane identity and permissions before pasting. The `201` reply has `pasted: true` on success, or `pasted: false` and `paste_error` with the error code if the file was saved but the paste failed. Use the returned `path` in either case.

## Local port tunnels

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /ports` | `ports` | None | `200` with `ports`, an array of `{port, program}` sorted by port number | Common errors |
| `GET /ports/{port}/tunnel` | `ports` | TCP `port` from 1–65,535 and a WebSocket upgrade | `101`, binary stream described below | `404 port_unavailable` if the port is absent from discovery or a TCP connection cannot be established within 3 seconds. `429 too_many_tunnels` at 64 concurrent tunnels for the device across sessions. |

Discovery lists a port once. It considers `127.0.0.1`, `0.0.0.0`, `::1` and `::` in that order. The selected bind must have one readable process owner with the same real and effective UIDs as Core. The configured Core port and the HTTP socket's port are omitted in both families. The port list and tunnel use a shared discovery result for one second after the scan. The tunnel uses the owner and address family from that result to connect to `127.0.0.1` or `::1`.

Each binary message carries up to 64 KiB of raw TCP bytes. Treat both directions as byte streams and concatenate incoming chunks. Empty client binary messages do not renew access. Nonempty bytes sent by the device renew both idle timers. Receiving bytes, opening the tunnel and heartbeat traffic do not renew them. Close codes are `1000` for EOF/normal close, `1001` for shutdown or transport error, `1003` for an unexpected message type, `4001` for expired or revoked session, and `4003` for lock or lost port access. A post-upgrade internal failure can use `1011`. Standard WebSocket protocol limits also apply.

## Terminal

Session, window and pane IDs have `$`, `@` and `%` prefixes respectively. The attach route also accepts an unprefixed numeric session ID. Session and window names use 1–64 ASCII letters, digits, `_` or `-`. A working directory `path` must resolve within an allowed file root. Tmux commands can return `404 not_found` for a missing target, `502 tmux_failed` for an unsuccessful command, `502 too_much_output`, `503 unavailable` or `504 timeout`. Working directory validation also uses the applicable file errors above.

| Route | Permission | Request | Success | Additional errors |
| --- | --- | --- | --- | --- |
| `GET /terminal/sessions` | `terminal` | None | `200` with `sessions` and `more` | Tmux errors |
| `POST /terminal/sessions` | `terminal` | JSON `name`, `path` | `201` session object | `409 exists` for a duplicate session name. |
| `PATCH /terminal/sessions/{id}` | `terminal` | Session `id`, JSON `name` | `204` | `409 exists` for a duplicate session name. |
| `DELETE /terminal/sessions/{id}` | `terminal` | Session `id`, optional JSON `confirm` with the exact session name | `204` | `409 confirm_name` if confirmation is needed for running programs. `409 changed` if the session identity or name changed during the check. |
| `GET /terminal/sessions/{id}/attach` | `terminal` (locked reconnect described below) | Session `id`, optional query `cols` and `rows` (default 80×24), WebSocket upgrade | `101` terminal stream below | `403 locked`, `404 not_found`, `503 unavailable` off Linux, tmux errors. |
| `GET /terminal/sessions/{id}/windows` | `terminal` | Session `id` | `200` with `windows` and `more` | Tmux errors |
| `POST /terminal/sessions/{id}/windows` | `terminal` | Session `id`, JSON `name`, `path` | `201` with new window `id` | Tmux and working directory errors |
| `PATCH /terminal/sessions/{id}/windows/{window}` | `terminal` | Session and window IDs, JSON `name` | `204` | Tmux errors |
| `DELETE /terminal/sessions/{id}/windows/{window}` | `terminal` | Session and window IDs | `204` | `409 last_window` if any linked session would lose its last window. |
| `POST /terminal/sessions/{id}/windows/{window}/select` | `terminal` | Session and window IDs, empty body | `204` | Tmux errors |
| `GET /terminal/sessions/{id}/windows/{window}/panes` | `terminal` | Session and window IDs | `200` with `panes` and `more` | Tmux errors |
| `POST /terminal/sessions/{id}/windows/{window}/panes/{pane}/{action}` | `terminal` | Session, window and pane IDs. `split` takes JSON `path` and `direction` (`horizontal` or `vertical`). `rename` takes JSON `title` (1–120 printable characters, without `#`). `select` and `zoom` take no body. | `201` with new pane `id` for `split`, `204` for other actions | `400 bad_request` for invalid action or arguments. Tmux and working directory errors. |
| `DELETE /terminal/sessions/{id}/windows/{window}/panes/{pane}` | `terminal` | Session, window and pane IDs | `204` | `409 last_window` if closing the pane would remove a linked session's last window. |
| `GET /terminal/sessions/{id}/windows/{window}/panes/{pane}/scrollback` | `terminal` | Session, window and pane IDs, optional query `lines` (1–5,000, default 5,000) | `200` with `text` and `more` (capture exceeded the requested line count) | `400 bad_request` for invalid `lines`, tmux errors. |

The session, window and pane lists return up to 1,000 rows each. Session fields are `id`, `name`, `windows` (count), `attached` (client count), `created`, `activity` and `attention` (`null` or an object with `kind` of `bell`, `finished` or `waiting` and `since`). Window fields are `id`, `index`, `title`, `active`, `zoomed`, `folder` and `program`. Pane fields are `id`, `index`, `active`, `title`, `folder`, `program` and `dead`.

### Terminal WebSocket

Send keystrokes as binary PTY bytes and render server binary messages as PTY output. Send a JSON text frame `{"cols":120,"rows":40}` to resize. Dimensions must be integers and are clamped to 10–500 columns and 4–300 rows, including the initial query values. Malformed resize frames are ignored. Keep incoming messages below the configured 64 KiB receive limit. Reply to WebSocket pings with pongs. The server pings every 20 seconds and closes when the pong is overdue.

Core enables true colour, clipboard support and synchronized redraws on the attached tmux client. It tries to enable `mouse` on each session it creates, including agent sessions. Sessions created outside Core use their own mouse setting. With tmux's default clipboard policy, tmux copy mode and Claude Code's `load-buffer -w` can copy to the app. A program's own OSC 52 reaches the app only when the owner sets `set-clipboard on`. The default tmux wheel bindings scroll five lines per wheel report.

Output renews session idle time. Accepted device input, including resize messages, also renews unlock idle time. When unlock expires naturally, output can continue but input and resize are dropped. After blocked input the server sends `{"locked":true}`. Unlock the same session via HTTP and wait for `{"locked":false}` before sending more input. A normal or transport disconnect allows a 60-second locked reconnect to the same tmux session instance with the same bearer token. Explicit lock clears reconnect grace and closes existing attachments.

| Close code | Meaning |
| --- | --- |
| `1000` | Normal close |
| `1001` | Server shutdown or missing pong |
| `1009` | WebSocket message too large |
| `1011` | Terminal relay or WebSocket receive failure |
| `4001` | Session expired or revoked, or signed out |
| `4003` | Explicit lock or lost terminal permission |
| `4004` | Terminal PTY ended |

## Agents

The supported agent IDs are `claude` and `codex`. Agent conversations use their own IDs, distinct from tmux IDs. Start and resume operations use the configured executable and an allowed working directory. The terminal and file errors above also apply when starting an agent.

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /agents/installed` | `agents` | None | `200` with `claude` and `codex`, each with `installed` and `version` (nullable string) | Common errors |
| `POST /agents/start` | `agents` | JSON `agent`, `folder`, optional `resume` (saved conversation ID, 1–128 ASCII letters, digits, `_` or `-`, starting with a letter or digit) | `201` with `agent` and `session` (new tmux session ID) | `400 bad_request`, `404 not_found` for missing conversation or transcript, `409 already_running`, `409 unknown_folder`, `409 different_folder`, `409 unknown_transcript`, `503 unavailable` for an unavailable executable, file and tmux errors. |
| `GET /agents/sessions` | `agents` | None | `200` with `sessions`. Each has `agent`, `id` (nullable conversation ID), `folder` (nullable), `state`, `since` (nullable), `session` (tmux session ID), `window`, `pane` | Tmux errors |
| `GET /agents/recent` | `agents` | None | `200` with `sessions` (up to 50 inactive conversations, newest updates first) and `more`. Rows have `agent`, `id`, `folder`, `state`, `since` and `updated`. | Tmux errors |
| `GET /agents/requests` | `agents` | None | `200` with `requests` as described below | Common errors |
| `POST /agents/requests/{id}` | `agents`, unlock required for `allow`. `deny` and `terminal` also work while locked. | Request `id`, JSON `decision` (`allow`, `deny`, `terminal`) and `answers` for allowing a question | `204` after accepting the one-shot decision | `400 bad_request`, `409 request_closed`, `409 listener_required`, `409 truncated`, `409 unknown_input`. |
| `GET /agents/usage` | Unlocked `agents` | None | `200` with `claude` and `codex`, each with `state` (`known` or `unknown`), `read_at` (Unix seconds or null), and `windows` (object keyed by window name) | Common errors |

Agent session states are `unknown`, `working`, `idle`, `waiting_permission`, `waiting_answer`, and `finished`. Each usage window has `used_percent` and `resets_at` (which can be `null` for Codex). Names include `five_hour`, `seven_day`, and for Codex `monthly` or `<minutes>_minutes` when reported. Windows can be empty.

The `ai_usage` feature is available on Linux and Windows. A first read without a cached result returns `{"state":"unknown","read_at":null,"windows":{}}` for that agent while its poll runs. Polls are independent, at most once every five minutes per agent. Core reads Codex's local app-server rate limits and calls Claude Code's local `/usage` command in safe mode. Claude's installed status line hook can also update the reading on Linux. Failed polls and status reports without a valid window leave the last known reading in place.

Each pending request has `id`, `agent`, `session` (agent conversation ID), `folder` (nullable), `pane`, `tool`, `kind` (`permission` or `question`), `input` (rendered JSON **string**), `truncated` and `complete`. An active events listener with `view` and `agents` is required to offer or answer a request. Unlock is required to fetch request details, approve or submit answers. `allow` requires full, untruncated tool input. `deny` and `terminal` take no answers. `terminal` defers to the native prompt. A `204` accepts the decision for delivery. The server rechecks the deciding session, its device permission and the agent pane before delivery, including unlock for `allow`. Locked listeners continue to receive only the request notice.

For a question, map the exact displayed question text to nonempty text or, for a multi-select question, an array of distinct displayed labels. Supply one answer for each question. For example:

```json
{"decision":"allow","answers":{"Which checks?":["Unit","Integration"],"Which profile?":"Development"}}
```

There can be up to 32 pending requests. They last at most 120 seconds. A queued request can survive the loss of the last qualifying listener for up to 15 seconds while an eligible device reconnects. Expiry, local completion, lost access, pane loss or Core shutdown can end a pending request without an app decision. Refresh the queue when notified or after a conflict.

### AI projects (`projects`, Linux and Windows)

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /projects` | Unlocked `agents` | None | `200` with `{"projects":[{"folder":"/work/example","name":null,"saved":false,"updated":null,"branch":null}]}` | Common errors |
| `PUT /projects` | Unlocked `agents` | JSON `folder` (absolute path), `saved` (boolean), optional `name` (string of 1–80 characters on one line, or null to clear it) | `204` | File errors, `400 bad_request`, `409 project_limit` |

The list combines up to 64 saved folders, folders from the 100 newest unarchived Codex conversations, and Claude Remote Control folders. Each row has a canonical `folder`, nullable saved `name`, boolean `saved`, nullable `updated` (Unix seconds) and nullable `branch` from the newest conversation in that folder. Folders with conversations come first in descending update order, then other folders with saved ones last. Missing or unavailable Codex leaves saved and Remote Control folders in the list. Folders must pass the same checks as starting a conversation. Omission of `name` preserves a saved name. Setting `saved: false` forgets the saved entry only, so a folder can still appear through a conversation or Remote Control. Writes are audited without the folder or name.

### Codex chat (`codex_chat`, Linux and Windows)

All routes require `agents` and unlock except that a locked device can deny. A thread ID is 1–128 ASCII letters, digits, underscores or hyphens starting with a letter or digit. Folders must exist under allowed roots and pass the same sensitive-path and Windows checks as Terminal. Start, message, stop and decision audits use only the thread ID as target. Codex owns sign-in. Unavailable, rejected and timed-out local calls return `503 codex_unavailable`, `502 codex_error` and `504 timeout`.

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /codex` | `agents` | None | `200` with booleans `installed`, `signed_in`, nullable `version`, and `models` with `id`, `name`, `efforts` (strings), nullable `default_effort`, boolean `default` | Common errors |
| `GET /codex/threads` | `agents` | Optional `cursor`, `search`, `folder` (absolute path), `archived` (`true` for archived only, otherwise `false` or omitted for active) | `200` with `threads` (up to 30 summaries, newest first), nullable next `cursor` | Common and file errors |
| `POST /codex/threads` | `agents`, also `terminal` for `full` | JSON `folder`, optional chat settings | `201` summary | File errors, `400 bad_request`, `403 not_permitted` |
| `GET /codex/threads/{id}` | `agents` | Optional `cursor` | `200` with `turns` (up to 10, newest first), nullable next `cursor` and nullable strings `model`, `effort`. No resume. | File errors |
| `PATCH /codex/threads/{id}` | `agents` | JSON with exactly one of `name` (1–240 characters on one line) or `archived` (boolean) | `204` | File errors, `400 bad_request`, `409 running` when archiving a running conversation |
| `POST /codex/threads/{id}/messages` | `agents`, also `terminal` when the effective mode is `full` | JSON `text` (1–32768 characters), optional `files`, chat settings, booleans `force` and `change_access` | `204` started or steered | `403 not_permitted`, `409 not_running` if a turn ends before steering, `409 busy_elsewhere` if the latest turn belongs elsewhere and the thread changed in the last 120 seconds. Retry with `force: true` only after confirmation. |
| `POST /codex/threads/{id}/stop` | `agents` | None | `204` interrupt sent | `409 not_running` |
| `POST /codex/threads/{id}/requests/{request}` | `agents` | JSON `decision` and optional `answers` | `204` one-shot reply | `409 request_closed`, `409 truncated`, `400 bad_request` |
| `GET /codex/threads/{id}/events` | `agents` | WebSocket upgrade | `101` snapshot stream | `400 bad_request`, file errors |

A summary contains `id`, `title`, `folder`, `updated` (Unix seconds), `state` (`working`, `waiting`, `idle` or `failed`), and nullable strings `branch`, `model` and `effort`. Use thread settings when available and the app's defaults otherwise. Folder matching uses validated canonical paths. A page can be empty with a next cursor if all returned threads are outside the allowed folders. Thread changes are audited by thread ID.

Chat settings are optional strings `model`, `effort` and `access`. The `codex_access` feature advertises all four access modes.
Core explicitly sets the sandbox, approval policy and reviewer on thread start, resume and every new turn.

| `access` | Codex sandbox | `approvalPolicy` | `approvalsReviewer` |
| --- | --- | --- | --- |
| `read` | Read-only, network disabled | `on-request` | `user` |
| `ask` (default) | Workspace-write, network disabled | `on-request` | `user` |
| `auto` | Workspace-write, network disabled | `on-request` | `auto_review` |
| `full` | Unrestricted, with access outside the allowed folders | `never` | `user` |

An omitted `access` uses the mode remembered in memory for the conversation, or `ask` if there is no remembered mode.
Core does not persist the mode across restarts. Steering uses the running turn's mode regardless of the requested setting.
Full access requires an unlocked session with both `agents` and `terminal` on Linux and Windows, including for remembered
full access and steering. Locking or revoking a device does not stop an already running turn. If Codex rejects a mode,
Core returns the usual Codex error and does not retry in another mode.

Core remembers each thread's model and effort when it starts a thread or sends a new turn. Folder filtering uses Codex's own `cwd` filter on both platforms. On Windows the core accepts extended path prefixes and validates the underlying local path.

For attachments use `PUT /files/content?codex=true&name=…` without path, pane or reveal. This requires unlocked `files` and `agents` plus `control` on Windows. Files use the same upload limits and collision checks in `~/Downloads/PitoCORE` as pane uploads. Send up to 16 returned paths in `files` with `files` access. PNG, JPEG, GIF and WebP are local images. Other paths accompany the text.

Each turn has `id`, `status`, `items` in display order, `cut`, nullable `started` (Unix seconds), nullable `seconds` (elapsed seconds), and nullable `error`, Codex's own message for a failed turn (up to 500 characters). Each item has `id`, `kind`, `cut` and the following fields. Optional values may be null. Text and output are capped at 32768 characters, changes at 64, turns at 256 items and roughly 512 KiB.

| Kind | Fields |
| --- | --- |
| `user`, `reasoning`, `search`, `plan`, `other` | `text` (summary only for reasoning, type name for unknown items) |
| `assistant` | `text`, boolean `final` (false for commentary, true otherwise) |
| `tool` | `text` (tool name), `status` |
| `command` | `command`, `output` (tail), `exit` (integer or null), `status`, nullable `seconds` (elapsed seconds) |
| `files` | `status`, `changes` with `path`, `kind`, `diff`, `move` (destination or empty), integer `added` and `removed` (line counts before clipping, from file contents for adds and deletes and the unified diff for edits) |

A frame with `type: snapshot` has `state`, nullable `turn` ID (running or latest local turn), `items`, `cut`, `requests`, `error`, and nullable `started` and `seconds` with the same units as history. It comes first and after every change of state, turn or requests, and replaces the live state. Between them, frames with `type: items` have `turn`, `items` (whole items that are new or replaced) and `added` (`id` and `text` to append to the item's `text`, or to the `output` of a command, of which the app keeps the last 32768 characters). Ignore an `items` frame for another turn. Refresh history on completion. Text updates are combined over 100 ms. Slow clients close with 1001 and lost authorization with 4001. The shared local process stops after 30 idle minutes without turns, requests or chat listeners.

Each request has opaque `id`, `kind` (`command`, `files`, `permissions`, `question`), `detail` (formatted JSON string), booleans `complete`, `session`, and nullable `questions` with `id`, `question`, optional `header`, `options` (label and description), `isSecret`, `isOther`. Send `deny`, or if complete `allow` or `allow_session` (only if session is true). Answer questions with `allow` and `answers` mapping each question ID to nonempty text. Permission grants cover only the displayed permissions for this turn. Disconnection makes no decision.

### Claude Remote Control (`claude_remote`, Linux and Windows)

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /claude/remote` | Unlocked `agents` | None | `200` with `installed`, `signed_in`, nullable `version` and `folders` | Common errors |
| `PUT /claude/remote` | Unlocked `agents` | JSON `folder`, boolean `on` | `204` preference saved, audited without the folder | File errors, `409 folder_limit` at 64 folders |

An active Remote Control folder with no retry pending reuses its last screen observation for up to 15 seconds. Starting, prompting and retrying folders are still checked by the five-second background loop. Explicit start and stop verify the session marker.

Folder rows contain `folder`, boolean `wanted`, `state` (`starting`, `needs_answer`, `on`, `needs_sign_in`, `off`, `failed`), `since` (Unix seconds), nullable `url`, nullable `terminal` session ID and nullable `message`. Sign-in and version probes are cached for a minute. Only the official `claude remote-control` runs in the terminal. Trust and enable prompts must be answered by the person there. Open the returned HTTPS Claude Code link or `https://claude.ai/code`. After a failure the core retries wanted folders after one, five and then every fifteen minutes. An answer or sign-in requirement suspends retries. Turn the folder on again after resolving it. The core recovers its own tmux sessions across restarts and only stops sessions it owns.

## Events WebSocket

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `GET /events` | `view` | WebSocket upgrade. Optional query `stream` and `after` (nonnegative integer) from the last applied frame. | `101`, JSON text frames below | `400 bad_request` for invalid `after` or missing upgrade. |

The first frame is `reset` or `hello`. A `reset` contains `type`, `stream`, `counter`, and a `data` object with the latest available snapshots permitted by current access. Replace local event state on reset, including clearing data from snapshots that disappeared. Core resets if there is no cursor, the stream ID changed, the cursor is ahead or too old for the last 128 events, or the live connection's allowed snapshot kinds changed. Reconnect with both the `stream` ID and the last successfully processed `counter`. For a usable cursor Core sends `hello` with `type`, `stream` and the accepted `counter`, then replays newer authorized events. Live and replayed frames have `type`, `counter` and `data`. Counter gaps are normal because unauthorized events are skipped.

```json
{"type":"reset","stream":"example-stream","counter":41,"data":{"services":{"services":[],"errors":[]},"requests":[]}}
```

| Type | Data | Access on a `view` stream |
| --- | --- | --- |
| `services` | Snapshot with `services` (rows with `id`, `state`, `health`, `ok`) and `errors` (rows with `source`, `message`) | All viewers |
| `updates` | Snapshot hint with local `releases` (versions), offered `core` version, `source`, core update `state` and `finished`, and Windows app update `app_state` and `app_finished`. Read `GET /updates` on each hint for details and the current step. | All viewers |
| `docker_job` | Notice with `id`, `kind`, `target` and `state` | All viewers |
| `job` | Notice with `id`, `kind`, `target` and `state` | All viewers |
| `alerts` | Snapshot with `active`, `latest` and `mute_until` | All viewers |
| `terminal` | Snapshot with `sessions` (terminal session rows, up to 1,000) | Unlocked `terminal` |
| `agents` | Snapshot with `sessions` (live agent rows, up to 1,000) | Unlocked `agents` |
| `agent` | Notice with `agent`, `state` and `since` | All viewers |
| `codex` | Snapshot array containing only thread `id`, `state` and `since` (Unix seconds) | `agents`, including while locked |
| `requests` | Snapshot array of notices with `id`, `agent`, `kind`. Use `/agents/requests` for details when unlocked. | `agents`, including while locked |

Client application frames are ignored. The WebSocket heartbeat interval is 60 seconds. Only the initial authorized upgrade renews session idle time. Stream traffic does not renew either idle timer. Close codes include `1000` for normal close, `1001` for server shutdown or timed-out/unavailable delivery, `1011` for an internal error and `4001` when the session or view access is lost. Reconnect using the last processed cursor after a transport failure. Sign in again after `4001` if the session is gone.

Core opens one Docker event stream per configured source even when no device listens. It combines container events over about half a second, refreshes container alerts and updates Services snapshots for connected viewers. A disconnected source reports an error and retries with increasing delays. Core closes the streams at shutdown.

## Windows, Wake-on-LAN and RustDesk

Both platforms report `wake`, `codex_chat`, `codex_access`, `claude_remote`, `ai_usage` and `projects`. Windows reports `remote_screen` and omits the Docker, legacy agent and
terminal window features. `GET /machine` adds `network`, an array of physical LAN adapters with `name`,
`mac` (colon-separated), `wired` and `up`. Windows disk entries identify fixed volumes by drive letter
(`device` such as `C:` and `mount` such as `C:\`). Windows temperature is `null`.

The machine endpoint reuses its adapter snapshot for up to 60 seconds. Wake dispatch checks
the interfaces again before sending packets.

| Route | Permission | Request | Success | Route errors |
| --- | --- | --- | --- | --- |
| `POST /wake` | `control`, unlocked | JSON with only `mac`, a six-byte unicast MAC separated by colons or hyphens | `200` with `sent`, the number of eligible interface broadcasts accepted by the local OS | `400 bad_request` for invalid input, `429 wake_rate` within ten seconds of an accepted attempt, `503 wake_unavailable` if no packet could be sent. |
| `GET /machine/screen` | `control`, unlocked | None | `200` with boolean `installed` and nullable string `id` | `409 unsupported` on Linux. |

Wake broadcasts use UDP port 9 on directly attached private IPv4 LANs. The request cannot select an
interface or destination IP address. The rate limit is shared across devices and MACs. Each request
that reaches the handler is audited as `machine.wake`. `sent` is a dispatch result. The app checks
whether the target core comes online.

The Windows screen endpoint reads an ID from RustDesk's CLI with a four-second command timeout. A
null ID means the executable was absent or the command returned no valid ID. The Android app can
open `rustdesk://connect/<ID>`. [RustDesk connection URI reference](https://github.com/rustdesk/rustdesk/issues/616#issuecomment-1837468064)

On Windows, `GET /services` returns empty arrays for older apps. Docker, systemd commands, legacy `/agents`
routes and port tunnels return `409 unsupported` after their usual permission checks. Windows
file mutations also require `control`. Paths use fixed local drives and may use backslashes.
The core rejects namespace paths, drive-relative paths, alternate data streams, reserved names,
short-name aliases, hard links and reparse points, including cloud placeholders. It blocks access
to its own data and settings and requires `reveal` for browser profiles and credential data.
Windows audit replies hide file targets from viewers who lack `files`.
Verified recycling is unavailable on Windows, so `DELETE /files/item` returns
`409 unsupported`. A move must stay on the same volume.

On Windows, terminal create also requires `files` and `control` and accepts an optional
`shell` of `powershell` (default) or `cmd`. Rename and end require `control`. End takes the
exact name in `confirm`. Sessions have one window and pane, with up to 16 sessions
(`409 terminal_limit` at the limit). Window and pane subroutes and pane uploads return
`409 unsupported`. An attachment starts with up to 5,000 lines and 2 MiB of retained
terminal output. A session allows one attachment at a time and survives an
app disconnect, including the common 60-second reconnect grace. When another device attaches,
the previous WebSocket closes with `4005` and the app waits for the person to reconnect manually.
Sessions and their Windows process jobs end when the core exits.
