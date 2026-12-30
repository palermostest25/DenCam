# Physical device test plan

Automated tests cannot show that a real phone records reliably. DenCam is ready for a gig only when **your** phones pass this plan in the formats you use.
It is one evening plus the two-hour run: every function comes up once, in an order that needs no going back. Film a neutral scene or people who agreed.

Write down once: date, DenCam version, router, laptop. Per phone: model, OS version, format, power, result. For every failure keep **Studio > Diagnostics > Save report**, which includes the logs of connected phones.

## Before you start

- Look at each battery. Bent or swollen: stop, replace it first. Never leave long runs unattended, and keep phones off soft or flammable surfaces.
- Use an empty folder on the SSD you take to gigs. Install `ffmpeg` on the laptop: `./tools/check-footage.sh <session folder>` then checks all files at once.
- Install everything from the release, following only the [installation guide](installation.md). If 1.0 is installed, install over it: pairing must survive.

## 1. Set up, all phones together

| # | Do | Pass when |
| --- | --- | --- |
| 1 | Pair three phones by QR code, one by hand, with no internet on the router | Live pictures; the IDs matched |
| 2 | Open each camera's settings: every zoom button and lens, focus by click and by hand, manual exposure, white balance, light, stabilisation, all four video qualities. Open one in its own window. Note the pictures per second and their age, with the phone dimmed too | Picture follows at once and is smooth |
| 3 | Set the gig format on each phone, **Setups > Save current setup**, change something, apply the setup | Everything is back |
| 4 | **Check cameras** | No "Must fix" |
| 5 | iPhone: Setup > Diagnostics | Signing date is after your next gig |

## 2. A short take that tries the functions

Play music with a clear beat, and record it in Rekordbox. In Settings turn on **Global shortcuts**, check that **Copy finished files during a recording** is on, and choose the folder of your Rekordbox recordings. Set the file length to 15 seconds on one phone. Turn on **Send footage straight to this Mac** for the phone with little storage and note its free space. If you use OBS, turn on the connection, **Start and stop the OBS recording** and **Offer camera pictures**, then **Add scenes to OBS**.

| # | Do | Pass when |
| --- | --- | --- |
| 6 | With Rekordbox in front, press the start shortcut | All tiles show REC; OBS records; Rekordbox keeps its focus after |
| 7 | **Sync cue**, with all cameras seeing the laptop | All screens flash and beep together |
| 8 | Wait 3 minutes | The 15-second files get verified while REC continues, with no dropped frames |
| 8a | Look at the phone with little storage, then take it out of Wi-Fi reach for 3 minutes and bring it back | Free space stays level; its files collect while it is away and leave after it is back; REC never stops |
| 9 | Lock the iPhone, and open it again. Start it again from its settings | "Interrupted", honestly; the others go on |
| 10 | Force-stop DenCam on one Android phone, open it again | Finished files are there, the last one is marked, nothing records by itself |
| 11 | Stop with the shortcut, confirm, wait for "verified" | OBS stopped too |
| 12 | Save the Rekordbox recording and wait for **You can pack up**. Note how long it took. Open the newest file in `exports` in your editor | All angles in place; the flash is on the same frame, give or take one, in each |
| 13 | `check-footage.sh` on the session, and play one file per phone with sound | No errors. Format, HDR and orientation are what you chose |

## 3. Things that go wrong

| # | Do | Pass when |
| --- | --- | --- |
| 14 | iPhone, while recording: take a call; then open Control Center | The state is honest and finished files play |
| 15 | Android, while recording: dim, switch apps for one minute, come back | It never stopped |
| 16 | Android: Setup > **Volume keys**, hold up, wait for the long vibration, hold down | It recorded and saved, with two short vibrations |
| 17 | During a copy: pull the SSD, plug it back in; Wi-Fi off and on; quit and reopen Studio | Copying continues where it was. A different drive gets nothing written |
| 18 | Restart each phone, unlock, open DenCam | Back in Studio without pairing |
| 19 | Phone with a broken screen: restart, bring it back with USB and the [headless guide](headless-phone.md) only | Live picture in Studio |
| 20 | Export on one phone and import the folder in Studio; then **Delete verified from phone** | Duplicates are skipped; only verified files are gone |

## 4. Two hours, all cameras

1. Phones on stands and power, gig formats, router at gig distance, music playing, OBS and copying during the recording as you want to use them at the gig. Note battery and heat.
2. Record all for at least 120 minutes, with the master in Rekordbox. **Sync cue** at the start and just before the end.
3. At 20 minutes: router off for **5 minutes**. At 50: quit Studio and open it again. At 80: laptop asleep for 2 minutes. At 100: one phone off power for the last 20 minutes.
4. Stop all, copy everything and note the speed: it tells you how long to stay after a gig. Run `check-footage.sh`, line up, export.

Pass when:

- no recording stopped unreported, and every file plays
- tiles went offline within about 12 seconds and came back with the true duration
- nothing is missing between files, and at most 0.1 % of frames were dropped inside them
- no phone reached "critical" heat, and batteries held while on power
- both flashes line up in the editor. Note the error at the end

If a phone dropped frames, run it again with copying during the recording off, or at 1080p30, before you judge the phone.

## Result

Add a row per phone to [compatibility](compatibility.md). A failure in 10, 13 or part 4 means: do not use this phone at a gig until it is fixed and part 4 passed again.
