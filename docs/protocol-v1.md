# DenCam protocol v1

Current version: **1.3**. Changes since 1.0 are listed at the end.

Normative description of what travels between **DenCam Camera** (phone, TCP client) and **DenCam Studio**
(desktop, TCP server). Machine-readable message shapes are in [`protocol/schemas`](../protocol/schemas),
shared golden vectors in [`protocol/conformance`](../protocol/conformance). Every implementation runs those vectors in its unit tests.

## 1. Transport

- Studio listens on one TCP port (default **47800**, configurable). Phones always dial out; no phone ever listens.
- TLS 1.2 minimum, 1.3 preferred. Studio presents a self-signed P-256 certificate generated on first launch.
- The camera pins `SHA-256(certificate DER)`, called the **fingerprint** (64 lowercase hex). Normal CA validation is not used; the pin is mandatory. A mismatch closes the connection before any application byte is sent.
- `studioId` is the first 32 hex characters of the fingerprint. Rotating the certificate therefore means re-pairing.

### Framing

```
u32be headerLength | u32be bodyLength | header (UTF-8 JSON object) | body (raw bytes)
```

| Limit | Before WELCOME | After WELCOME |
| --- | --- | --- |
| header | 16 KiB | 1 MiB |
| body | 0 | 8 MiB |

`headerLength` of 0 or a limit violation closes the connection. Every header has a string `type`. Unknown types and unknown fields are ignored (forward compatibility).

### Channels

One TLS connection per channel, so a slow file copy cannot block control traffic:

- `control`: exactly one per camera; a new authenticated one replaces the old one.
- `preview`: JPEG frames, at most two unacknowledged frames in flight. When the link is slower than the camera, pictures are skipped, never queued.
- `transfer`: one connection per clip being uploaded.

> The transfer channel carries framed chunks over TLS rather than HTTPS requests. It gives the same resumability with one identity, one port and one parser.

## 2. Discovery

DNS-SD service `_dencam._tcp`. Instance name = Studio display name. TXT: `v=1`, `id=<first 16 hex of studioId>`. Discovery is a hint only; identity always comes from the pinned certificate. Manual `host:port` is always available.

## 3. Handshake

1. Studio → `CHALLENGE {protocol:{major,minor}, studioId, studioName, nonce}`; `nonce` = 32 random bytes, base64.
2. Camera → `HELLO {protocol, channel, deviceId, publicKey, signature, name, platform, model, osVersion, appVersion, simulated?, pairing?}`
   - `publicKey` = base64 SubjectPublicKeyInfo DER of the phone's P-256 key.
   - `deviceId` = first 32 hex of `SHA-256(SPKI DER)`; Studio recomputes it.
   - `signature` = base64 DER ECDSA-SHA256 over the UTF-8 string
     `dencam-v1\n<channel>\n<deviceId>\n<nonce>\n<fingerprint>` (no trailing newline).
   - `pairing` = `{"token": "..."}` or `{"code": "..."}`, only for enrolment, only on `control`.
3. Studio → `WELCOME {studioId, studioName, paired, heartbeatMs}` or `ERROR {code, message}` and close.

The nonce makes a captured HELLO useless later; the fingerprint inside the signature makes it useless against another Studio.
Error codes: `PROTOCOL_VERSION`, `BAD_SIGNATURE`, `NOT_PAIRED`, `PAIRING_REJECTED`, `REVOKED`, `BAD_REQUEST`.

A major version mismatch is refused with a readable message. Minor versions only add fields or actions.

## 4. Pairing

Studio creates an offer: a 128-bit token (32 hex) and an 8-character code, valid for 5 minutes, single use, discarded after 5 wrong attempts.

- **QR / link**: `dencam://pair?v=1&h=<host[,host...]>&p=<port>&fp=<fingerprint>&t=<token>&n=<percent-encoded name>`. Hosts are IPv4 or IPv6 literals or hostnames (1–8). The phone shows the Studio name and asks for approval.
- **Manual**: the user types host, port and code. The phone connects, reads the presented certificate **without sending the code**, and displays the short fingerprint (first 16 hex, grouped by 4, upper case). Studio shows the same value. Only after the user confirms the match does the phone reconnect with that fingerprint pinned and send the code.

Code alphabet: `23456789ABCDEFGHJKMNPQRSTVWXYZ`. Input is upper-cased and stripped of spaces and dashes.

A phone has one enrolled Studio at a time. Replacing it needs local approval and is refused while recording.

## 5. Control channel

### Camera → Studio
`CAPABILITIES`, `STATE`, `HEALTH` and one `MANIFEST` per retained session follow WELCOME, then:

- `MANIFEST` again after every finished file, so Studio can copy it while the recording continues.
- `STATE` on every change and at least once per second while recording (2 s otherwise). `seq` strictly increases per connection; older values are dropped.
- `HEALTH` every 2 s.
- `PONG {id, monoMs}` immediately on `PING {id}`.
- `ACK {commandId, accepted, code?, message?}`, then exactly one `RESULT {commandId, ok, code?, message?, data?}` for accepted commands.
- `EVENT {severity, code, message, monoMs}` for things the operator should know.

All `*MonoMs` values are the phone's monotonic clock in milliseconds. Unknown readings are `null`, never guessed.

### Recording state

`NOT_ARMED`, `PREVIEW`, `PREFLIGHT_BLOCKED`, `READY`, `START_PENDING`, `RECORDING`, `STOP_PENDING`, `FINALISING`, `COMPLETE`, `INTERRUPTED`, `ERROR`. `OFFLINE` exists only in Studio and always travels with the last known state and its age.

`RECORDING` may be reported only after the container writer accepted the first video sample. `COMPLETE` may be reported only after the last segment is finalised, hashed and journaled. Allowed transitions are in `conformance/state-machine.json`.

### Commands (Studio → camera)

`COMMAND {id, action, sessionId?, args, expiresAtMonoMs?}`. `id` is a UUID and an idempotency key: a repeated `id` returns the stored ACK/RESULT and has no other effect. Expired commands get `EXPIRED`.

| Action | args | Notes |
| --- | --- | --- |
| `ARM` / `DISARM` | | `ARM` fails with `LOCAL_CONSENT_REQUIRED` unless the app is visible and the owner enabled remote arming |
| `PREPARE` | `plannedMinutes` | RESULT data: `{ready, issues:[{code,severity,message}]}` |
| `SET_FORMAT` | `width,height,fps,codec,bitrate,audio`, `dynamicRange?` | only values from CAPABILITIES; never while recording. `dynamicRange` is `sdr` (default), `hlg` or `log`; the last two need `hevc` |
| `SET_SEGMENT` | `seconds` 15–300 | length of the files; refused while recording |
| `SET_DIRECT` | `on` | *Sending straight to Studio*; also during a recording, where the file length changes with the next take |
| `SET_CAMERA` | `lensId?`, `zoom?` | lens change refused while recording; zoom always works, on a `combined` lens across all its cameras. A change of lens without `zoom` starts at 1× |
| `SET_EXPOSURE` | `mode: auto\|locked\|manual`, `ev?`, `iso?`, `shutterUs?` | `manual` keeps the measured value of whatever is not given. The shutter never exceeds one frame |
| `SET_FOCUS` | `mode: auto\|locked\|point\|manual`, `x?`,`y?`, `distance?` | `x`,`y` 0–1 in displayed upright preview coordinates; `distance` 0 (nearest) to 1 (farthest) |
| `SET_WHITE_BALANCE` | `mode`, `temperature?` | from CAPABILITIES, `locked` keeps the present colours; `manual` with `temperature` in kelvin where `temperatureMax` is above 0 |
| `SET_TORCH` | `on` | the light next to the lens; also during a recording |
| `SET_STABILISATION` | `on` | refused while recording |
| `SET_ORIENTATION` | `degrees` 0/90/180/270 | extra clockwise rotation; refused while recording |
| `SET_NAME` | `name` | |
| `START_AT` | `sessionName`, `startAtMonoMs` | device clock deadline; past deadlines start now and are reported as late |
| `STOP` | | must name the active session |
| `PREVIEW_MODE` | `mode: off\|grid\|focus\|live`, `quality?: auto\|smooth\|saver` | see *Preview pictures* |
| `LIST_CLIPS` | | re-sends manifests |
| `TRANSFER` / `CANCEL_TRANSFER` | `clipId`, `whileRecording?`, `maxBytesPerSec?` | phone dials a `transfer` channel; see *Copying during a recording* |
| `SYNC_CUE` | `atMonoMs`, `sound` | the screen counts down and turns white for 200 ms at that moment; `sound` adds a short tone. RESULT is sent after the flash with data `{flashMonoMs}`, the measured moment |
| `DELETE_VERIFIED` | `clipIds` | phone deletes only clips it holds a VERIFIED receipt for |
| `DIAGNOSTICS` | | RESULT data: recent redacted log lines |

Session rules: `START_AT` for the session already recording is accepted without effect; for another session → `SESSION_ACTIVE`; for one that already ended → `SESSION_CLOSED`. `STOP` for a different session → `WRONG_SESSION`; for one already finished → accepted without effect. The RESULT of `STOP` is `ok:false` when the session did not end as `COMPLETE`. A session belongs to the Studio that started it.

**Loss of the control channel never stops a recording.**

### Preview pictures

| Mode | `auto` | `smooth` | `saver` |
| --- | --- | --- | --- |
| `grid`, every camera in the overview | 15 per second, 640 wide | 30, 960 | 5, 480 |
| `focus`, the camera someone looks at | 30, 960 | 30, 1280 | 12, 640 |
| `live`, for OBS | 30, 1280 | 30, 1280 | 15, 960 |

These are upper limits. The recorder comes first, so the phone goes lower by itself: when hot, for 20 seconds after a dropped frame, when the network is slow, and in `auto` for `grid` while its screen is dimmed. `STATE.preview` reports the limits in force as `fps` and `width`, and `limited` says why in words, or is `null`. Sizes are approximate, because phones scale in whole steps.

### Camera controls

`CAPABILITIES.controls` says what the open lens can do: `isoMin`/`isoMax`, `shutterMinUs`/`shutterMaxUs`, `temperatureMin`/`temperatureMax` (0 = not available), `manualFocus`, `torch`, `stabilisation`. A phone sends CAPABILITIES again when its camera has opened, because some phones know these values only then.
`STATE.controls` is what the camera is set to. `iso` and `shutterUs` are the values the camera reports now, also in automatic exposure, or `null`.

Each lens has a `factor`: its zoom 1 compared with the main camera, for example 0.5 for an ultra-wide. Shown zoom = `zoom` × `factor`. A lens with `combined: true` changes between the cameras behind it while zooming, also during a recording.

### Liveness and clocks

Studio pings about every 1.5 s. No traffic for 5 s = stale, 12 s = offline. A phone that hears nothing for 15 s reconnects with exponential backoff (0.5 s to 15 s, ±20 % jitter). Studio estimates `offset = phoneMono − studioMono` from the lowest-RTT sample of the last 16 pings; uncertainty is RTT/2. This is best-effort software sync, not genlock.

## 6. Clips

`MANIFEST` lists the finalised clips of one session: `clipId` (UUID), `seq`, `file` (`^[0-9]{6}\.mp4$`), `bytes`, `sha256`, timing, format. Finalised entries never change. Damaged tails are listed under `corrupt`, never as clips. `gapBeforeUs` is the measured distance between the expected and actual first frame of a segment.

## 7. Transfer channel

### Copying during a recording

The operator can turn it off in Studio. Without `whileRecording: true` the phone refuses `TRANSFER` with `RECORDING` while recording.
With it, the recorder still has priority and the phone alone decides:

- It sends at most `maxBytesPerSec` on average, in chunks of at most 512 KiB.
- It refuses with `RECORDER_PRIORITY`, or closes a running upload, while it is hot (`serious` or worse), below 20 % battery without charging, not in state `RECORDING`, less than 10 s into the take, or within 60 s after a dropped frame or a recorder stall.
- `STATE.transfers.held` carries the reason in words, or `null`.

Studio waits 30 s after `RECORDER_PRIORITY` or a connection closed during a recording and does not count it as a failed copy.

### Sending straight to Studio

For a phone with little storage. The phone keeps the setting (`STATE.direct`); its owner or Studio can change it.

- The phone still records complete files, at full quality, into its own storage. Files are at most 15 seconds long; `STATE.segmentSeconds` reports the length in use.
- After the `VERIFIED` receipt for a clip is journaled, the phone deletes that clip by itself and sends `MANIFEST` again. Without a receipt nothing is deleted, so a lost link only means that files collect on the phone until it is back.
- Copying gives way to the recorder only in the first 10 seconds and while the recording ends, at `critical` heat, and for 10 seconds after a dropped frame. The last two do not apply when less than 3 minutes of storage are left, because a full phone ends the take.
- `estimatedMinutesRemaining` is how long the phone could go on without Studio.
- Studio requests these clips first. When more than 30 seconds of footage wait on such a phone, copies from other phones pause until it has caught up. After `RECORDER_PRIORITY` or a lost connection it asks again after 3 seconds.
- A verified clip that the running session's manifest still lists 20 seconds later means that the receipt got lost. Studio requests it again and answers with `VERIFIED` once it has checked its own file.

Studio keeps the entries of clips that later manifests no longer list: they are the only record of their timing.

### Messages

```
camera → UPLOAD_BEGIN  {sessionId, clipId, bytes, sha256}
studio → UPLOAD_STATUS {clipId, offset}            contiguous bytes already durable and re-validated
camera → CHUNK         {clipId, offset, sha256} + body (≤ 4 MiB)
studio → CHUNK_ACK     {clipId, offset}            next expected offset, sent after flush to disk
camera → UPLOAD_END    {clipId}
studio → VERIFIED      {clipId, sha256}            only after whole-file hash, container check and atomic rename
studio → UPLOAD_ERROR  {clipId, code, message, retryable}
```

Studio accepts an upload only when that camera's manifest contains the clip with the same size and hash **and** Studio requested it. Chunks must arrive at the expected offset; anything else is `BAD_OFFSET`. A failed chunk hash is `CHUNK_HASH` and leaves the durable offset untouched. The file is written as `<name>.part` beside a `<name>.part.json` checkpoint holding per-chunk hashes; after a crash the staged chunks are re-hashed and truncated at the first mismatch. Existing finished files are never overwritten.

File names are built by Studio from IDs and sanitised labels: characters outside `[A-Za-z0-9_-]` become `-`, runs collapse, ends are trimmed, 48 characters maximum, empty becomes `untitled`.

## 8. Versions

A minor version only adds fields, values for new fields, or actions. Peers ignore what they do not know, so 1.0 to 1.3 work together.
Studio offers a new function only when the phone lists it in `CAPABILITIES.features`.

| Version | Added |
| --- | --- |
| 1.3 | Features `manual-camera`, `preview-quality`; actions `SET_TORCH`, `SET_STABILISATION`; mode `manual` for exposure, focus and white balance; `quality` for `PREVIEW_MODE`; `factor` and `combined` for lenses; more `controls`; `STATE.controls`; `STATE.preview.quality`, `fps`, `width`, `limited`; two pictures in flight |
| 1.2 | Feature `direct`; action `SET_DIRECT`; `STATE.direct` |
| 1.1 | `CAPABILITIES.features` (`cue`, `copy-while-recording`, `segment-length`, `live-preview`, `diagnostics`); actions `SYNC_CUE`, `SET_SEGMENT`; `dynamicRange` in formats and clips, `dynamicRanges` in capabilities; preview mode `live`; `whileRecording` and `maxBytesPerSec` for `TRANSFER`; `STATE.segmentSeconds`, `STATE.transfers.held` |
