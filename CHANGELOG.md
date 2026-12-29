# Changelog

## 1.1.1

Every planned function is now in. **Still tested with simulated and synthetic cameras only**, except OBS, which ran for real. Run the physical test plan with your own phones before a gig.

- **iPhone without a Mac:** a source for Feather and AltStore, and a guide for making your own certificate files on any computer.
- **Sync cue:** a countdown, then a white flash and a beep on the laptop and all phones, stored as a marker.
- **Export for editing:** timelines for DaVinci Resolve, Final Cut Pro (multicam) and Premiere Pro with all angles and the DJ recording in place.
- **OBS:** starts and stops with the cameras, switches scenes, and gets live pictures from every phone.
- **Copy during a recording:** optional, limited in speed. The phone refuses when it is hot, low on battery or has dropped a frame.
- **HDR (HLG) and Apple Log** where the phone supports them.
- **Setups:** save and restore the names, lenses, zoom and formats of all cameras.
- **File length** from 15 seconds to 5 minutes, a framing window for a second screen, global shortcuts, adjustable alerts, warnings for a weak connection, slow copies and a laptop on battery.
- **Volume keys** on Android start and stop a phone with a broken screen, with vibration as the answer.
- **Phone logs** say when frames were lost and how hot the phone was. The iPhone no longer counts some lost frames twice.
- **Updates:** Studio downloads a new version and checks it when you ask. Phones can check too. Nothing installs by itself.

Version 1.0 and 1.1 apps work together. Install the new version over the old one; recordings, pairing and settings stay.

## 1.0.0

First release. **Tested with simulated and synthetic cameras only.** Run the physical test plan with your own phones before a gig.

- Camera apps for Android and iPhone: local recording in independently playable one-minute files, crash recovery, stand mode, pairing by QR code or by hand, export.
- Studio for macOS and Windows: live grid, preflight, group start and stop, alerts, resumable verified copies to an external drive, master audio import and alignment.
- Protocol version 1 with mutual authentication over TLS on the local network.

The Android app is signed. The iPhone app is unsigned and must be signed with your own Apple team. The Studio installers are not signed by a publisher certificate; the installation guide shows the official steps to open them.
