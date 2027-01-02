# Limitations

## Not proven yet

- **No physical phone has been tested.** Long recordings, heat, battery drain, real Wi-Fi, microphone sound, lens switching, autofocus and 4K are unverified on every model. See the [test plan](physical-device-test-plan.md) and the [compatibility table](compatibility.md).
- iPhone capture through the real camera has only been compiled. The Simulator has no camera, so tests there use generated frames.
- The Android test ran Camera2 and the codec path in an emulator with a generated picture at 720p30 H.264. HEVC, HDR, Log and 4K were only compiled or checked with generated frames. The longest run was 30 minutes in that emulator.
- Copying during a recording was tested with simulators only. Real phones share heat, storage and radio between both jobs. It is on by default; turn it off in Settings if a phone gets hot or drops frames.
- Sending straight to Studio was tested with simulators, an Android emulator and generated frames, not on a phone that is really short of space.
- Audacity 3.7.9 was controlled for real on Windows and macOS, with a virtual sound card: recording, stopping and fetching. Nobody has run it for a whole evening. Lining up by ear was tested with generated music and files from simulated phones, not with a real room.
- Joining was tested with files from the iPhone recorder (on a Mac, generated pictures), the Android emulator and FFmpeg, not with files from a real phone.
- DaVinci Resolve, Final Cut Pro and Premiere Pro were not available to import the exported timelines. The files were checked against Apple's FCPXML definition and with OpenTimelineIO.
- OBS was tested with OBS Studio 32 on Linux: login, recording, scenes and the picture. OBS on Mac and Windows uses the same connection.
- Signing with Feather was checked with its signing engine and a self-made certificate, not on an iPhone.
- Scanning the pairing code with a real camera is untested. The iPhone reader was checked with a generated picture; pairing by link and by hand ran in the emulator and Simulator.
- Transfer speed over a real access point and with a real USB drive is unmeasured.

## By design or by platform

- **iPhone:** iOS stops the camera when DenCam is not on screen: lock, call, app switch. DenCam closes the current file the moment the switch begins and reports it, but no app can continue. The last second or so may only be finished when you return to DenCam, and is lost if iOS ends the app before that. After a restart you must unlock the phone and open DenCam.
- **Android:** after a restart you must unlock and open DenCam. Recording continues with the screen dimmed, and through a short app switch thanks to a foreground service, but some manufacturers may still stop it.
- **Sync** is software sync. Cameras start within some tens of milliseconds of each other and each phone's clock drifts slightly. It is not genlock and not frame accurate. Align with the DJ audio; check long sets at the end too.
- The **sync cue** is a white flash and a beep on the laptop and phones. It helps to line up angles by eye. The flash time is when the screen was told to turn white; the panel follows a few milliseconds later.
- **Clean sound:** lining up by ear needs the phones to hear the music. If they do not, the sound is placed by the clock, and Studio says so. Studio starts Audacity at about the same time as the cameras; what matters is the comparison afterwards, not the start.
- **Audacity 4** has no remote control, so Studio cannot run it. Use the folder with it.
- **Finished files** take the space of the footage once more, unless you turn off **Keep the original parts too**. At the joins the phone's own sound can have a tiny gap of a few hundredths of a second; the clean sound has none.
- Crowded 5 GHz bands, isolation and captive portals are outside DenCam's control. Bring your own router.
- The file being written when a phone loses power is lost, up to one minute, or 15 seconds with the shortest file length. It is marked, not hidden.
- An operator can stop only cameras that are connected. Others are shown as unconfirmed.
- Variable frame timing: phones deliver frames with small jitter and DenCam keeps the true timestamps. DaVinci Resolve reads this; a few older editors want constant frame rate.

- **Camera controls** depend on the phone: Studio shows only what the phone reports. Android has no colour temperature in kelvin here, only presets and a lock. Zooming across lenses while recording can show a small jump where one camera takes over from the next, and some phones do not offer every format on the joined lens.
- **Previews** share the Wi-Fi with the footage copies. On a crowded 2.4 GHz network they get smaller and slower first.
- **Live pictures for OBS** are previews up to 1280 × 720 with some delay. They are made for a stream with modest demands. The full quality is only in the recording.
- **Volume keys** start and stop only on Android and only while DenCam is on screen. iOS does not offer this to apps.
- **HDR (HLG) and Apple Log** are offered only where the phone reports them, and need HEVC. Log needs grading. Mixing SDR, HDR and Log angles costs time in the edit.

- **A phone that sends straight to Studio** has no second copy: once a file is verified, your drive holds the only one. Make a backup at home. If the connection or the drive is gone for longer than the phone has room, its recording still ends.
- It sends finished files, not a live stream. That is on purpose: a live stream loses picture whenever the Wi-Fi does, files do not.

## Not possible

- Starting a recording while DenCam is not open, or opening by itself after a restart. Android and iOS forbid camera use from the background.
- RAW video. No phone in this class gives it to an app for hours, and the files would not fit.

## Not included

- 4K60 has no validated preset. It is offered only if the phone reports support, and is untested.
- Updates are never installed without your click, so nothing changes right before a show.
