# Security

## What is protected

DenCam assumes that others may share the Wi-Fi and can read, change or replay traffic. They must not be able to see previews,
control a camera, upload files, or learn a pairing code.

| Threat | Measure |
| --- | --- |
| Someone pretends to be Studio | The phone pins the SHA-256 fingerprint of Studio's certificate, taken from the QR code or compared by you. A mismatch ends the connection before any data |
| Someone pretends to be a phone | Every phone has its own P-256 key. It signs a fresh random challenge, the channel and Studio's fingerprint on every connection |
| Replay or relay of a login | The challenge is new each time and the signature names the Studio |
| Guessing the pairing code | Single use, five minutes, five attempts. By hand, the code is sent only after you confirmed the Studio ID |
| Harmful file names or uploads | Studio builds every path itself, accepts only clips it asked for, and checks size and hashes against the manifest |
| Oversized or malformed messages | Fixed limits, small before login. Violations close the connection |
| A lost phone | **Remove camera** in Studio closes its connections and refuses its key |

Studio listens on one TCP port (47800 by default). Phones listen on none. There is no web interface, cloud service, account or analytics.
If you turn on **Offer camera pictures to OBS**, Studio also serves previews on this computer only (`127.0.0.1`), to programs that know the random address. The network cannot reach it.
The only internet requests go to GitHub: Studio's check for a new release when you open Settings, which you can turn off, a download you ask for, and **Check for updates** on a phone. Downloads are compared with the published checksum before they are opened.

## Where keys live

| | |
| --- | --- |
| Android | Android Keystore, not exportable |
| iPhone | Keychain, this device only; a protected file if the signing certificate allows no Keychain |
| macOS | login keychain |
| Windows | encrypted with DPAPI for the current user |
| OBS password | macOS Keychain, or DPAPI on Windows; never in the settings file |

Footage is **not encrypted** on the phones by DenCam or on the drive. Phones encrypt their storage themselves. Encrypt the drive if you need that.

## Limits

- The preview and recordings are visible to anyone with access to the unlocked laptop.
- A phone can be paired by anyone who can open DenCam on it. Use a screen lock where possible.
- Someone on the Wi-Fi can disturb the network. Recordings continue without it.
- Discovery (Bonjour) shows Studio's name to the local network. It carries no trust.

## Reports and secrets

Logs contain camera names, addresses and events, never keys, codes or video. The repository must never contain certificates,
profiles, keystores, passwords or footage. Please report a vulnerability through GitHub's private vulnerability reporting, not in a public issue.
