# Third-party software

| Component | Used in | Licence |
| --- | --- | --- |
| Kotlin, kotlinx.coroutines, kotlinx.serialization | Android | Apache 2.0 |
| AndroidX, Jetpack Compose, Material 3 | Android | Apache 2.0 |
| ZXing core | Android, QR codes | Apache 2.0 |
| Swift Crypto, Swift Certificates, Swift ASN.1 | macOS, iPhone | Apache 2.0 |
| .NET runtime | Windows | MIT |
| Windows App SDK, WinUI 3 | Windows | Microsoft Software License Terms (redistributable) |
| QRCoder | Windows | MIT |
| NAudio | Windows, reading audio files | MIT |

Exact versions are pinned in `apps/android-camera/app/build.gradle.kts`, `shared/swift-core/Package.resolved` and the Windows project files.

Only for building or testing, not shipped: Gradle (Apache 2.0), XcodeGen (MIT), Inno Setup (Inno Setup licence), Python with cryptography, jsonschema and pytest,
FFmpeg (LGPL/GPL, called as a separate program), scrcpy (Apache 2.0, used by the headless helper).
