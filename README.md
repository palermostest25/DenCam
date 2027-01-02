# DenCam

Turn old phones into cameras for DJ sets, controlled from one laptop. Every phone records locally in full quality. The
laptop shows live previews, starts and stops all angles together, warns you about problems, and copies the footage to
your drive while you play. Everything stays on your own Wi-Fi: no cloud, account or internet needed.

| App | Runs on | Built with |
| --- | --- | --- |
| DenCam Camera | Android 13 or newer | Kotlin, Compose, Camera2, MediaCodec |
| DenCam Camera | iPhone, iOS 17 or newer | Swift, SwiftUI, AVFoundation |
| DenCam Studio | macOS 15 or newer | Swift, SwiftUI, Network.framework |
| DenCam Studio | Windows 11 | C#, WinUI 3 |

> **Status:** all four apps are built and tested automatically with simulated or synthetic cameras.
> **No physical phone has passed the acceptance test yet.** Do the [physical test plan](docs/physical-device-test-plan.md) before you rely on DenCam at a gig.

## Start here

1. [Quick start](docs/quick-start.md): from download to the first test recording
2. [Installation](docs/installation.md): every platform in detail, including signing the iPhone app
3. [Field guide](docs/field-guide.md): the checklist for the night
4. [Troubleshooting](docs/troubleshooting.md): one page, works offline, print it

Downloads are on the [releases page](https://github.com/palermostest25/DenCam/releases/latest).

## What it does

- Live grid of all angles, a large framing window per camera, one check of every phone before you start
- Start and stop together, with global shortcuts while Rekordbox is in front, or with the volume keys of an Android phone
- 1080p and 4K, H.264 and HEVC, HDR and Apple Log where the phone supports it. Saved setups for a whole stage
- An evening with several sets: pause, get changed, go on. Everything ends up in one folder, one MP4 per camera and set, all starting at the same moment
- Starts and stops Audacity with the cameras and cuts its clean sound to every set, or finds the sets in any recording by ear. The phones always record sound too
- Sync cue, timelines for DaVinci Resolve, Final Cut Pro and Premiere Pro
- Verified copies to your drive during the set, so little is left to wait for after it. Studio tells you when you can pack up
- A mode for phones with little storage: footage goes straight to the laptop and stays on the phone only while the connection is down
- OBS: starts together with the cameras and gets their pictures for a live stream

## What you can rely on

- A lost Wi-Fi connection, a closed laptop or a crashed Studio does not stop a recording.
- Footage is written in one-minute files that each play on their own. A crash costs at most the current file.
- "REC" is shown only after the phone has written real frames, and goes stale when a phone goes silent.
- Copies, Audacity, OBS, shortcuts and exports are extras. If one fails, the recording does not notice.
- A copy counts as verified only after its checksum matches on the drive. Nothing is deleted from a phone unless you ask or choose to send its footage straight to Studio, and then only verified files.

What it does not do is in [Limitations](docs/limitations.md).

## Build it yourself

Needs a clean clone and the tools listed in [Installation](docs/installation.md#build-from-source).

```sh
git clone https://github.com/palermostest25/DenCam && cd DenCam
(cd apps/android-camera && ./gradlew assembleDebug)                  # Android, any OS
./scripts/build-macos.sh                                             # macOS Studio, on a Mac
DEVELOPMENT_TEAM=ABCDE12345 ./scripts/build-ios.sh                   # iPhone, on a Mac with your team
dotnet publish apps/windows-studio/src/DenCam.Studio -c Release -r win-x64 -p:Platform=x64 -o publish/x64   # Windows
```

## Repository

`apps/` the four apps, `shared/swift-core/` Swift code used by both Apple apps, `protocol/` schemas, examples and test
vectors, `tools/` reference implementation, simulator and test drivers, `docs/` everything else.
[Architecture](docs/architecture.md) and [Protocol](docs/protocol-v1.md) explain how it fits together. MIT licensed;
[third-party software](docs/third-party.md).
