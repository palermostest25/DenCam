# Working on DenCam

DenCam records live events that cannot be repeated. Recording integrity beats every other concern.

## Rules that must survive any change

- Recording never depends on the network. No heartbeat, timeout or disconnect may stop or alter a take.
- `RECORDING` is reported only after the writer accepted a real frame, `COMPLETE` only after every file is finalised, hashed and journaled.
- Never overwrite a finished file, delete unverified footage, or change resolution, frame rate or codec on your own.
- Unknown values are `null` and shown as unknown. Never estimate a reading and present it as measured.
- Simulated cameras always carry the `SIMULATED` flag, visibly. Simulator results are not evidence about real phones.
- No app updates, installs or restarts by itself.

## Layout

| Path | What |
| --- | --- |
| `docs/protocol-v1.md`, `protocol/` | The contract. Change it first, then every implementation, then the vectors |
| `tools/dencam_ref/` | Reference Studio and simulated camera in Python. Test tooling only, never shipped |
| `shared/swift-core/` | `DenCamCore` (protocol, storage), `DenCamStudioKit` (macOS), `DenCamCameraKit` (iOS) |
| `apps/*` | The apps. UI is thin; logic lives in the core of each platform |

## Test commands

```sh
pip install -r tools/requirements.txt && python -m pytest tools/tests   # protocol reference; needs ffmpeg
(cd shared/swift-core && swift test)                                    # Mac: everything. Linux: portable part
dotnet test apps/windows-studio/tests/DenCam.Core.Tests                 # any OS
(cd apps/android-camera && ./gradlew testDebugUnitTest lintRelease)
./tools/android_emulator_test.sh                                        # Linux with KVM
python tools/ios_e2e.py                                                 # Mac, after ./scripts/build-ios.sh
python tools/macos_ui_test.py "build/macos/DenCam Studio.app" out       # Mac, after ./scripts/build-macos.sh
./scripts/windows-ui-test.ps1 -App publish/x64/DenCamStudio.exe         # Windows desktop session
python tools/make_vectors.py; python tools/make_examples.py             # after a protocol change
```

CI runs all of these. Fix a failure at its cause; do not loosen the test.

## Conventions

- `VERSION` is the single version for all apps. Releases: `docs/release-process.md`.
- Studio texts and behaviour match on macOS and Windows; the phone apps match each other.
- Never commit keys, certificates, profiles, pairing links or footage.
