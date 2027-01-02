# Release process

## Make a release

1. Set the version in `VERSION` and add a `## <version>` section to `CHANGELOG.md`. Say plainly what was tested on physical phones.
2. Push to `main` and wait until Android, Apple, Windows and Protocol are green. If anything around Audacity changed, also run **Real Audacity** by hand: it records with the real program on both systems.
3. `git tag v$(cat VERSION) && git push origin v$(cat VERSION)`

The release workflow checks tag, version and changelog, runs every build and test again from that commit, and publishes the files with `SHA256SUMS`.
If one job fails nothing is published. Fix it, then move to a new patch version. Never replace files of a published release.

| File | Signed by |
| --- | --- |
| `DenCam-*-android.apk` | the DenCam Android key |
| `DenCam-*-ios-unsigned.ipa`, `…xcarchive.zip` | nobody; every owner signs it |
| `DenCamStudio-*-macos-universal.dmg` | ad hoc, or Developer ID and notarised when configured |
| `DenCamStudio-*-windows-*-setup.exe` | nobody, or your certificate when configured |

## Signing

Secrets go into **GitHub > Settings > Secrets and variables > Actions**. Never put them into the repository, an issue or a chat.

### Android

`ANDROID_KEYSTORE_BASE64` and `ANDROID_KEYSTORE_PASSWORD`. **Back up the keystore.** Without it no update can be installed over an
existing app, and phones would have to be uninstalled, which deletes recordings on them. For local builds create `apps/android-camera/keystore.properties`:

```
storeFile=/safe/place/dencam-release.jks
storePassword=…
keyAlias=dencam
keyPassword=…
```

### iPhone

The release adds `ios-source.json`, which Feather and AltStore read. Signing happens on the owner's iPhone or Mac: see [Installation](installation.md#iphone). Before a gig season, sign again and note the new date.

### macOS

Needs a "Developer ID Application" certificate from the paid Apple membership.

| Secret | Content |
| --- | --- |
| `MACOS_CERTIFICATE`, `MACOS_CERTIFICATE_PASSWORD` | `.p12` export as base64, and its password |
| `MACOS_IDENTITY` | for example `Developer ID Application: Name (ABCDE12345)` |
| `NOTARY_KEY`, `NOTARY_KEY_ID`, `NOTARY_ISSUER` | App Store Connect API key (`.p8` text) |

Locally: set `MACOS_IDENTITY`, and `NOTARY_KEY` to the path of the `.p8`, then run `./scripts/build-macos.sh`.

### Windows

`WINDOWS_PFX` (base64) and `WINDOWS_PFX_PASSWORD` sign the app and both installers with a time stamp.

## Compatibility

A minor protocol version may only add optional fields or actions. Anything else needs a new major version and a plan for updating phones and
laptop together. Stored files (journal, sessions, pairing, checkpoints) must stay readable; the tests load old samples.
