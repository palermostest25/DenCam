# Limitations

## Not proven yet

- **No physical phone has been tested.** Long recordings, heat, battery drain, real Wi-Fi, microphone sound, lens switching, autofocus and 4K are unverified on every model. See the [test plan](physical-device-test-plan.md) and the [compatibility table](compatibility.md).
- iPhone capture through the real camera has only been compiled. The Simulator has no camera, so tests there use generated frames.
- The Android test ran Camera2 and the hardware-codec path in an emulator with a generated picture at 720p30 H.264. HEVC and 4K did not run anywhere. The longest run was 30 minutes in that emulator.
- Scanning the pairing code with a real camera is untested. The iPhone reader was checked with a generated picture; pairing by link and by hand ran in the emulator and Simulator.
- Transfer speed over a real access point and with a real USB drive is unmeasured.

## By design or by platform

- **iPhone:** iOS stops the camera when DenCam is not on screen: lock, call, app switch. DenCam closes the current file the moment the switch begins and reports it, but no app can continue. The last second or so may only be finished when you return to DenCam, and is lost if iOS ends the app before that. After a restart you must unlock the phone and open DenCam.
- **Android:** after a restart you must unlock and open DenCam. Recording continues with the screen dimmed, and through a short app switch thanks to a foreground service, but some manufacturers may still stop it.
- **Sync** is software sync. Cameras start within some tens of milliseconds of each other and each phone's clock drifts slightly. It is not genlock and not frame accurate. Align with the DJ audio; check long sets at the end too.
- Exposure to 5 GHz crowds, isolation and captive portals is outside DenCam's control. Bring your own router.
- The file being written when a phone loses power is lost, up to one minute. It is marked, not hidden.
- An operator can stop only cameras that are connected. Others are shown as unconfirmed.
- Variable frame timing: phones deliver frames with small jitter and DenCam keeps the true timestamps. DaVinci Resolve reads this; a few older editors want constant frame rate.

## Not included

- Copying during a recording. Copies start after the stop, so the writer never competes with them.
- 4K60 has no validated preset. It is offered only if the phone reports support, and is untested.
- HDR, Log and RAW video.
- Countdown flash or sound cue, timeline export (FCPXML), OBS, live streaming, background-launched recording, global shortcuts.
- Studio on Intel Macs is built into the universal app, but tests ran on Apple silicon only. The Windows Arm installer is built but was never started.
- Automatic updates. Studio only shows that a new version exists, so nothing changes right before a show.
