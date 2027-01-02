# Architecture

```
 phone                                              laptop
 ┌──────────────────────────────┐                   ┌─────────────────────────────┐
 │ camera ─► segment recorder ─► files + journal    │ Studio core                 │
 │    └────► preview (JPEG)     │   TLS, phone      │  cameras, sessions, alerts  │
 │ controller (only owner of    │   dials out       │  transfer queue ─► drive    │
 │   camera and session state)  │ ────────────────► │ native UI                   │
 │ network client (replaceable) │  control/preview/ │                             │
 └──────────────────────────────┘  transfer         └─────────────────────────────┘
```

## Decisions

**Phones dial out, Studio listens.** Phones never open a port. Studio is the one address to find, and iOS and Android restrict listening apps.

**The recorder does not know about the network.** The controller owns camera, recorder and session. The network client hands it commands and carries its reports. Closing every socket changes nothing in the recorder. Tests cut the connection in the middle of a take on every platform.

**One framing, three connections.** Control, preview and each transfer use separate TLS connections with the same simple frame format, so a large copy cannot delay a stop command. The original plan suggested HTTPS uploads. Framed chunks over the same pinned TLS give the same resume behaviour with one port, one identity and one parser in all four apps.

**Studio decides nothing about truth.** It shows what a phone last said and how old that is. Duration comes from the phone. A phone silent for 5 seconds is stale, for 12 seconds offline.

## Recording

| | Android | iPhone |
| --- | --- | --- |
| Capture | Camera2 | AVCaptureSession data outputs |
| Encoder | MediaCodec, one continuous stream | AVAssetWriter, one writer per file |
| New file | at a keyframe, muxer swapped; encoder never stops | next writer is opened ahead; frame N ends one file, frame N+1 starts the next |
| Audio | cut at the same time as the video | cut at the exact sample |

A session is a folder with an append-only `journal.jsonl`. Each event is flushed before it counts as having happened. A file is written as
`000001.partial`, finalised, hashed, renamed to `000001.mp4`, then journaled. On launch the store replays the journal and checks the
folder: complete unlisted files are adopted, incomplete ones are renamed to `.corrupt` and reported, and a session without an end becomes `INTERRUPTED`.
Nothing starts recording again by itself.

## Start together

Studio measures each phone's clock with pings and keeps the sample with the shortest round trip. `START_AT` carries a deadline
in the phone's own monotonic time, about 1.5 seconds ahead. Each phone reports the timestamp of its first written frame. Studio
stores the difference and its uncertainty in `session.json`. Wall clocks are never used.

## Copying

Studio requests a clip, the phone dials a transfer connection, and Studio answers with the offset it already has. Chunks of up to 4 MiB carry a hash.
Studio flushes each chunk and its checkpoint before it acknowledges. The file stays `.part` until its size, whole hash and MP4 structure are right.
It is then renamed, never over an existing file. Only then does the phone get a receipt, and only clips with a receipt can be deleted through DenCam.

The destination is recognised by a marker file with a random ID, not by its path. If another drive appears under the same path, copying stops.

```
<chosen folder>/DenCam/2026-12-28 19.30 Perth DJ Hub/
  Set 1 - Decks.mp4             one file per camera and set, ready to import
  Set 1 - Audio.wav             the clean sound, cut to the same length
  Set 2 - Decks.mp4 …
  Edit files/                   timelines
  Original files/
    Set 1/session.json          cameras, offsets, gaps
    Set 1/cameras/01-Decks/000001.mp4 … camera-manifest.json
    Sound/                      the untouched recordings
```

**During a recording** copying is on by default. Studio asks only for finished files, and the phone decides. It sends pieces of at most 512 KiB at a limited rate, and refuses while it is hot, low on battery, starting or stopping, or if a frame was dropped in the last minute.

**A phone with little storage** (`direct`) records files of at most 15 seconds and deletes each one after its receipt. Its copies go first; when more than 30 seconds of footage wait on it, the other phones pause until it has caught up. Studio keeps the timing of deleted files, because its record is then the only one.

## Events and finished files

An event is one evening. Every start in it is the next set; **Pause** ends a set and leaves the event open, **Stop all** and **Finish** end both. On disk a set is a session like before, so nothing changes for the phones or the protocol.

Once a set is verified, Studio works through it, never while something records: it compares what the phones heard, fixes the common start, joins each camera's files, and cuts the clean sound. Joining copies the encoded pictures and sound into a new MP4 without decoding them (`Joiner`), reads the result back from the drive and compares its hash and number of pictures. Every picture keeps its time; gaps stay gaps. Nothing is overwritten.

## Audacity

Studio talks to Audacity 3 through `mod-script-pipe`. Almost every command ends a running recording, so during a take Studio sends only the record command itself, every ten seconds, which Audacity ignores while it records. Studio remembers the clock time of the start and which clips existed before; afterwards it exports the new clips. If Audacity fails, that is an alert. The cameras never wait for it.

## Editors and OBS

The export builds one timeline from `session.json` and the verified copies: angles as tracks or a multicam clip, the clean sound, markers for the sync cue and for gaps. It writes FCPXML and Premiere XML into `Edit files/` and never touches the footage.

Studio talks to OBS over its own WebSocket. Pictures for OBS are the previews, served on `127.0.0.1` with a random key in the address. Neither OBS nor the picture feed can delay or stop a recording.

## Aligning by ear

Both sounds are reduced to a loudness-change curve at 200 values per second. The first three minutes of a camera are compared with the whole master by cross-correlation.
A weak match is rejected, not guessed. If the take is longer than ten minutes, the last file is matched too, which gives the clock drift. Original files are never changed.

## Shared code

macOS and iOS share a Swift package. Windows and Android implement the protocol on their own. All of them run the same vectors in
`protocol/conformance`, and the Studios and phone apps are tested against a third implementation in Python (`tools/dencam_ref`).
