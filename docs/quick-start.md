# Quick start

Allow an evening for this the first time. After that, a gig setup is: router on, open DenCam on each phone, open Studio.

## 1. Network

1. Put a charged battery in the travel router, for example a Nighthawk M2, and turn it on. No SIM is needed.
2. In its admin page turn on Wi-Fi, use the 5 GHz band, and turn **off** client/AP isolation. Do not use its guest network.
3. Join the laptop and every phone to this Wi-Fi. If a phone complains that there is no internet, tell it to stay connected.

## 2. Studio on the laptop

1. [Install Studio](installation.md#studio-on-a-mac) and open it.
2. On macOS allow notifications and, if asked, access to the local network. On Windows set this Wi-Fi to **Private**.
3. Click "Choose where to save footage" and pick your external SSD. DenCam creates its own `DenCam` folder there. APFS or exFAT is best.

4. In **Settings > After a recording** choose the folder in which Rekordbox saves its recordings. You find it in the preferences of Rekordbox.

## 3. Android phones

1. [Install the APK](installation.md#android-phone) and open DenCam.
2. Give the camera a name such as Decks, allow the camera, tap **Finish setup**.
3. In Studio choose **Add camera**. On the phone open **Setup > Scan code** and scan it. Check that both show the same Studio ID, then tap **Pair**.

## 4. iPhone

1. [Sign and install the app](installation.md#iphone) with Feather or Xcode. You do this about once a year.
2. Open DenCam and go through the setup. Tap **Allow** for camera and local network.
3. Pair it the same way as the Android phones.

## 5. A phone with a broken screen

Read the battery warning in the [headless guide](headless-phone.md) first. Then connect it by USB to a computer that is already authorised for debugging:

```sh
cd tools/headless-pixel
./headless.sh install DenCam-1.3.0-android.apk
./headless.sh open     # unlock in the mirror window, allow permissions, finish setup
./headless.sh pair     # paste the link from Studio > Add camera > Copy link
```

## 6. A phone with little storage

Click its picture in Studio and turn on **Send footage straight to this Mac**. The footage then lives on your drive only, so connect the drive before you record. Keep this phone close to the router.

## 7. First test

1. Put each phone on its stand, connect power, open DenCam and tap **Dim for the stand**.
2. In Studio press **Check cameras** and fix what it lists.
3. Press **Record all** and wait until every tile shows a red REC. Record two minutes with music playing.
4. During the recording, turn the router off for one minute. The tiles go offline. Turn it on again: they return and show that recording never stopped.
5. Press **Stop all**. Watch **Transfers** until every clip is verified, then play the files from the SSD.

If this works, continue with the [physical test plan](physical-device-test-plan.md). It includes a two-hour run, which no phone has passed yet.

## 8. The show

Use the [field guide](field-guide.md) as a checklist and keep [troubleshooting](troubleshooting.md) on the laptop.
