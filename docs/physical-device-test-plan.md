# Physical device test plan

Automated tests cannot show that a real phone records reliably. DenCam is ready for a gig only when **your** phones pass this plan in the formats you use. Film a neutral scene or people who agreed.

Write down for each run: date, DenCam version, phone, OS version, format, power, router, distance, result. Keep the Studio report and phone log of every failure.

## Before you start

- Look at each battery. Bent or swollen: stop, replace it first. Never leave the first long runs unattended, and keep phones off soft or flammable surfaces.
- Use an empty folder on the SSD you take to gigs.
- `ffmpeg` on the laptop makes checking easier: `./tools/check-footage.sh <session folder>`

## A. Each phone alone, about 30 minutes

| # | Do | Pass when |
| --- | --- | --- |
| A1 | Install, set up, pair by QR code with no internet on the router | Live picture in Studio |
| A2 | Remove the camera, pair again by hand | The IDs match, it connects |
| A3 | Record 3 minutes at 1080p30 H.264 with music, stop, copy | All files play with sound; `check-footage.sh` reports no gaps or errors |
| A4 | Repeat for each lens you will use, and for 4K30 HEVC | Same. The format on the tile is the one in the file |
| A5 | Rotate the phone, tap to focus, change zoom, exposure and white balance | Picture and file match what you set |
| A6 | Force-stop the app after 2.5 minutes of recording, open it again | Two finished files play, the third is marked, nothing records by itself |
| A7 | Restart the phone, unlock, open DenCam | It returns to Studio without pairing |
| A8 | Unplug power for 20 minutes while recording | Battery warning is right, recording continues |
| A9 | Fill the storage until about 3 GB are free, then check cameras | Studio refuses with a clear message; an active recording ends cleanly before the phone is full |

**iPhone too:** lock it while recording; take a phone call; open Control Center; deny Camera, then Local Network, and allow them again in Settings; play music in another app. Each time the state must be honest and finished files must play.

**Android too:** dim it, then switch apps for one minute; turn on battery saver; start another camera app.

**Phone with a broken screen too:** follow the [headless guide](headless-phone.md), restart it, and bring it back using only USB and the script.

## B. Two hours, all cameras

1. Four phones on stands and power, gig formats, router at gig distance, music playing. Note battery and temperature state.
2. Check cameras, record all, 120 minutes at least. Also record the master in Rekordbox.
3. At 20 minutes: router off for **5 minutes**. At 50 minutes: quit Studio and open it again. At 80 minutes: put the laptop to sleep for 2 minutes.
4. Stop all, copy everything, run `check-footage.sh`.

Pass when: no recording stopped unreported; tiles went offline within about 12 seconds and came back with the true duration; every file plays; no missing frames between files
and at most 0.1 % dropped inside them; duration matches the clock; no phone reached "critical" heat; battery did not fall while on power. Run it once more in 4K30 before using 4K at a gig.

## C. Copying

| # | Do | Pass when |
| --- | --- | --- |
| C1 | Pull the SSD during a copy, wait, plug it back in | Copying stops with an alert and continues; verified files stay |
| C2 | Connect a different drive at the same place | Nothing is written to it |
| C3 | Wi-Fi off during a copy; quit Studio during a copy; close DenCam during a copy | It continues where it was |
| C4 | Export on the phone and import the folder in Studio | Files are checked, duplicates are skipped |
| C5 | Delete verified from one phone | Only verified files are gone, the space is free |
| C6 | Time the copy of the two-hour session | Note Mb/s: it tells you how long to stay after a gig |

## D. Sync

Clap or flash a light in view of all cameras at the start and the end of the two hours. Line up the angles with the master, then compare the clap in an editor. Note the error at both ends.

## E. Installing

Fresh install and update on a clean Mac and Windows laptop, following only the installation guide. Pairing and sessions must survive the update. Check that alerts appear while Rekordbox is in front and do not take its focus.

## Result

Add a row per phone to [compatibility](compatibility.md). A failure in A3, A6 or B means: do not use this phone at a gig until it is fixed and B passed again.
