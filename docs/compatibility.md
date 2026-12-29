# Compatibility

"Automated" means simulators, emulators or generated frames in CI. It says nothing about a real sensor, heat or battery.

| | Minimum | Automated | Physical |
| --- | --- | --- | --- |
| Android camera | 13 (API 33), Camera2, H.264 hardware encoder | Android 15 emulator, 720p30 H.264 | none |
| iPhone camera | iOS 17, arm64 | iOS 26 Simulator with generated frames, 1080p30 H.264 | none |
| macOS Studio | macOS 15, Apple silicon or Intel | macOS 26 on Apple silicon; start and connection on macOS 15 with Intel | none |
| Windows Studio | Windows 11 x64 or Arm64 | Windows Server 2025 x64 and Windows 11 Arm64 | none |

## Phones to test

| Phone | Status | Watch for |
| --- | --- | --- |
| Google Pixel 7, broken display | pending | battery condition first; whether capture works at all; USB launch after a restart |
| Nothing Phone (2a) | pending | battery manager, 4K30 HEVC heat |
| Samsung Galaxy A27 | pending | background limits, which lenses Camera2 offers |
| iPhone | pending | signing, 4K30, calls and Focus |

Record results in this table with date, app version, OS version and format. A phone is gig-ready only when the two-hour test passed in the format you use.

## Versions

| App version | Protocol | Works with |
| --- | --- | --- |
| 1.2.x | 1.2 | every 1.x app |
| 1.1.x | 1.1 | every 1.x app |
| 1.0.x | 1.0 | every 1.x app |

Within protocol major version 1, old and new apps work together: unknown fields are ignored, and Studio offers the 1.1 functions (sync cue, copying during a recording, file length, HDR, OBS pictures) only for phones that list them. Sending straight to Studio needs 1.2 on both sides. A different major version is
refused with a message that says which side to update. Pairing, sessions and footage survive every update inside a major version.
