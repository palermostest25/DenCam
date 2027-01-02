# Changelog

## 1.4.0

One evening, several sets, one folder to import. **Still tested with simulated and synthetic cameras only**; Audacity ran for real. Update Studio **and the phones**.

- **Fixed: a phone could stay "not armed"** although its picture was there, so **Record all** was grey until you left the app and came back. It happened when the camera delivered its first picture very quickly, on iPhone and Android.
- **Record all turns the cameras on.** Every phone that has DenCam open is armed first. For the others Studio says what to do.
- **One MP4 per camera and set, in one folder,** ready to import: `Set 1 - Decks.mp4`, `Set 1 - Front.mp4`, `Set 1 - Audio.wav`. All files of a set begin at the same moment. They are joined without changing a picture, read back and checked. The original parts stay in `Original files`, unless you turn that off.
- **Pause between sets:** press **Pause**, get changed, press **Record set 2**. Copying goes on in the break. **Stop all** or **Finish** ends the evening.
- **Audacity:** Studio starts and stops Audacity 3 with the cameras, fetches each set, lines it up with what the phones heard, and cuts it to the length of the videos. Audacity 4 cannot be controlled; record with it, or with anything else, into a folder, and Studio finds the sets by ear.
- **Phones still record their own sound,** in every video. Studio also compares it to place the cameras more exactly than their clocks can.
- **Your way:** file names, the word for a set, what Audacity does in a break, keeping the parts, timelines or not, number of cameras next to each other, asking before a pause, arming by itself, and names for single sets.
- **Make the finished files again** with other names or offsets, and **Free up the phones** deletes what is verified from all of them at once.
- Studio keeps the computer awake while it records, copies or makes files.
- Fixed: two quick changes to a camera could open it twice at the same time, and a camera turned off while it was starting could stay on.

Recordings from older versions stay where they are; **Make one file per camera** in Sessions joins them too.

## 1.3.0

Smooth pictures in Studio, and the whole camera in your hands from the laptop. **Still tested with simulated and synthetic cameras only.**

- **Smooth previews:** the overview showed 2.5 pictures per second to spare the phones, on Windows with a further delay for drawing. It now shows up to 15, and up to 30 for the camera whose settings are open. Two pictures travel at once, they go ahead of the footage copies on the Wi-Fi, and when the network is slow Studio skips pictures instead of falling behind.
- **You choose:** **Preview pictures** in the camera settings is Automatic, Smoothest or Save power. In Automatic the overview slows to 8 per second while a phone is dimmed on its stand; the camera you open stays smooth. Studio says why when a phone sends less, and shows how many pictures arrive and how old they are. The recording is never affected.
- **0.5×, 1×, 2×, 3×** buttons for the lenses a phone has. A new lens in the list of iPhones, **Back, all lenses**, zooms across the cameras during a recording too. Most Android phones do this with their normal back camera.
- **Manual exposure** with shutter and ISO, **manual focus**, colour temperature (iPhone) and locked white balance, the phone's **light**, and **stabilisation**. Changes show in the picture while you move a slider. Studio shows what the phone really uses, also after a reconnect.
- **Video quality:** Smaller files, Standard, High or Best, with the size per hour.
- **Grid lines** in the camera settings.
- Fixed on iPhone: exposure, focus lock and white balance could stay greyed out in Studio, because the phone described its camera before it had opened.
- Fixed on Windows: Studio could close by itself while it drew the pictures of the phones. 1.2.0 has this fault too. Phones keep recording when Studio closes.
- Fixed on macOS: zoom below 1× could not be chosen for phones that offer it.

Update Studio and the phones. Install the new version over the old one; recordings, pairing and settings stay.

## 1.2.0

Made for leaving right after the set. **Still tested with simulated and synthetic cameras only.**

- **Phones with little storage:** choose a phone in Studio and turn on **Send footage straight to this Mac** (or computer). It records in full quality in files of 15 seconds, sends each one at once, and deletes it when Studio has checked its copy. If the connection stops, the phone stores the footage and catches up later. It goes first: other phones pause their copying when it falls behind.
- **All phones copy during the recording.** This is now on by default, for up to four phones at once and as fast as each one needs. The update turns it on once; you can turn it off again in Settings.
- **Ready for editing by itself:** when everything is on the drive, Studio finds the DJ recording in the folder you chose, lines it up, cuts it to the footage and writes the files for DaVinci Resolve, Final Cut Pro and Premiere Pro.
- **"You can pack up":** Studio says when all footage is on the drive and checked, and before that what is still missing.
- Fixed on Android: stopping right after a new file had begun could leave a last file with one frame and no length.
- Fixed: after deleting verified files from a phone, Studio could lose their timing, and the export for editing left them out.

Update Studio and the phones. Install the new version over the old one; recordings, pairing and settings stay.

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
