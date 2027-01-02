# Installation

Files are on the [releases page](https://github.com/palermostest25/DenCam/releases/latest). `SHA256SUMS` lists their checksums:
`shasum -a 256 -c SHA256SUMS --ignore-missing` on a Mac, `Get-FileHash <file>` on Windows.

## Android phone

1. Open the releases page on the phone and download `DenCam-<version>-android.apk`.
2. Open the file. Android asks once to allow installs from your browser or file app. Allow it, then turn that permission off again afterwards if you like.
3. Open DenCam and follow the setup.

Play Protect may say it does not know the developer, because DenCam is not in the Play Store. Updating works the same way
and keeps recordings and pairing. Do not uninstall first: that deletes recordings that are still on the phone.

Some manufacturers stop apps aggressively. On Samsung add DenCam under **Settings > Battery > Background usage limits > Never
sleeping apps**. On Nothing set **App battery usage** for DenCam to **Unrestricted**. DenCam keeps the screen on while armed, so this only matters as a second safety net.

## iPhone

The release contains an **unsigned** app. An iPhone only runs apps signed with a certificate that covers that phone. You have two ways. Neither needs App Store review.

| | Needs | Good for |
| --- | --- | --- |
| **Feather** on the iPhone | a `.p12` certificate and a `.mobileprovision` that lists this iPhone | installing and updating without a Mac |
| **Xcode** | a Mac and the paid Apple Developer membership | having no other app involved |

### With Feather (no Mac)

[Feather](https://github.com/claration/Feather) signs and installs apps on the iPhone itself. If you already use it for other apps, your certificate works for DenCam too: skip to step 5.

With your own paid Apple Developer membership you make the two files once a year, on any computer:

1. Make a key and a request. `openssl` is on every Mac and Linux, and in Git Bash on Windows:

   ```sh
   openssl req -new -newkey rsa:2048 -nodes -keyout dencam.key -out dencam.csr -subj "/CN=DenCam"
   ```

2. At [developer.apple.com/account](https://developer.apple.com/account) open **Certificates**, add an **Apple Distribution** certificate, upload `dencam.csr`, and download `distribution.cer`.
3. There, add the iPhone under **Devices** (its UDID is shown by Finder, iTunes or the Apple Devices app when you click the serial number). Under **Identifiers** add an App ID: either a wildcard `*`, or an explicit one that you then also enter in Feather. Under **Profiles** create an **Ad Hoc** profile with that App ID, certificate and iPhone, and download it.
4. Turn the certificate into a `.p12`. It asks for a new password, which Feather asks for once:

   ```sh
   openssl x509 -inform der -in distribution.cer -out distribution.pem
   openssl pkcs12 -export -inkey dencam.key -in distribution.pem -out dencam.p12
   ```

   Keep `dencam.key` and `dencam.p12` to yourself. Whoever has them can sign apps in your name.
5. In Feather import the `.p12` and the `.mobileprovision` under **Certificates**.
6. In Feather add this source. It always lists the newest version:

   ```
   https://github.com/palermostest25/DenCam/releases/latest/download/ios-source.json
   ```

   Or open `DenCam-<version>-ios-unsigned.ipa` from the releases page in Feather.
7. Sign and install it. Leave Feather's options alone: no tweaks, and always the same bundle ID. An Ad Hoc profile needs no Developer Mode; a development profile does.

To update, sign and install the new version over the old one with the same certificate team and bundle ID. Recordings and pairing stay. Deleting the app deletes recordings that are still on the phone.

**Before a gig, know whose certificate it is.** Certificates that are shared or sold online are regularly revoked by Apple. DenCam then stops opening, without warning, maybe that evening. Use your own membership for anything that matters.
Free Apple IDs work with other tools but expire after seven days.

If this certificate has no right to use the Keychain, DenCam keeps its key in a protected file instead. Nothing else changes.

### With Xcode

#### Once

1. In Xcode open **Settings > Accounts** and sign in. Note your team ID from [developer.apple.com/account](https://developer.apple.com/account) under Membership.
2. Connect the iPhone by USB and tap Trust. On the iPhone turn on **Settings > Privacy & Security > Developer Mode** and restart it. The switch appears after the phone was connected to Xcode once.
3. Get the source and tell it who you are. The bundle ID must be unique to you:

   ```sh
   git clone https://github.com/palermostest25/DenCam && cd DenCam
   printf 'DEVELOPMENT_TEAM = ABCDE12345\nDENCAM_BUNDLE_ID = com.example.dencam\n' > apps/ios-camera/Local.xcconfig
   ```

#### Install

```sh
./scripts/install-xcodegen.sh
tools/.xcodegen/bin/xcodegen generate --spec apps/ios-camera/project.yml
open apps/ios-camera/DenCam.xcodeproj
```

Choose your iPhone at the top, set **Product > Scheme > Edit Scheme > Run > Release**, press Run. Xcode registers the phone and creates the profile. Unplug it when DenCam has opened.

#### Or make a signed file for registered phones

```sh
DEVELOPMENT_TEAM=ABCDE12345 IOS_EXPORT=release-testing ./scripts/build-ios.sh
```

This creates `dist/DenCam-<version>-ios.ipa` for every iPhone registered in your account. Install it with Apple Configurator, or
in Xcode under **Window > Devices and Simulators > Installed Apps > +**. `IOS_EXPORT=debugging` makes a development build,
`app-store-connect` one for TestFlight. No private key ever leaves your Mac.

### Expiry

Development and ad hoc profiles last up to one year. DenCam shows the exact date in **Setup > Diagnostics** and warns 30 days
before. Afterwards the app does not open. Sign and install again *over* the old one; recordings and pairing stay. Check the date a week before every gig.

## Studio on a Mac

1. Open `DenCamStudio-<version>-macos-universal.dmg` and drag DenCam Studio to Applications.
2. If the release is not notarised (see its notes), macOS stops the first start. Compare the checksum, then use Apple's own way: **System Settings > Privacy & Security > Open Anyway**. Do not turn Gatekeeper off.
3. Allow notifications. If macOS asks about devices on the local network or incoming connections, allow both.

After updating an app that is not notarised, macOS may ask once whether Studio may use its key in the login keychain. Choose **Always Allow**. Choosing Deny means the phones cannot connect.

This is all it takes; you do not need to sign the Mac app yourself. With your own Developer ID certificate you can build a notarised one: see [Release process](release-process.md#signing).

## Studio on Windows

1. Run `DenCamStudio-<version>-windows-x64-setup.exe`, or `arm64` on an Arm laptop. Keep the firewall option selected: it allows only DenCam, only on private networks, only from the local subnet.
2. The installer is not signed with a publisher certificate, so SmartScreen shows "Windows protected your PC". Compare the checksum. If it matches, choose **More info > Run anyway**. Do not turn SmartScreen off. Smart App Control, where it is on, blocks unsigned apps entirely; use another laptop or build with your own certificate.
3. Set the camera Wi-Fi to **Private**: Settings > Network & internet > Wi-Fi > (network) properties.

Updates install over the old version and keep pairing, sessions and settings. Settings > Updates can download, check and open the installer for you. Studio never installs anything by itself, and not at all while a recording or copy is running.

## Going back to an older version

Studio: install the older version over the new one. Settings from a newer version load as far as the old one knows them. Copy
the data folder first: `~/Library/Containers/app.dencam.studio/Data/Library/Application Support/DenCam Studio` or `%LOCALAPPDATA%\DenCam Studio`.
Android refuses downgrades without uninstalling, which deletes recordings on the phone. Copy or export them first.

## Build from source

| Target | Needs | Commands |
| --- | --- | --- |
| Android | JDK 21, Android SDK (`ANDROID_HOME`) | `cd apps/android-camera && ./gradlew testDebugUnitTest assembleDebug` |
| macOS | Mac with Xcode 26 | `./scripts/build-macos.sh` → `build/macos/DenCam Studio.app`, `dist/*.dmg` |
| iPhone | Mac with Xcode 26 | `./scripts/build-ios.sh` → unsigned; with `DEVELOPMENT_TEAM` → signed |
| Windows | Windows 11, .NET 10 SDK | `dotnet publish apps/windows-studio/src/DenCam.Studio -c Release -r win-x64 -p:Platform=x64 -o publish/x64` |
| Windows installer | also Inno Setup 6 | `iscc /DVersion=1.4.0 /DArch=x64 /DSource=%CD%\publish\x64 /O%CD%\dist apps\windows-studio\installer\DenCamStudio.iss` |

All start with `git clone https://github.com/palermostest25/DenCam && cd DenCam`. For a signed Android build see [Release process](release-process.md#android).
