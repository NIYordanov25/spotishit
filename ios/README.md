# iOS port

This is an initial native SwiftUI port alongside the Android source. It imports audio files from Files into a persistent local library, reads basic metadata, supports favorites, search, sequential playback, seeking, background playback and lock-screen controls.

The Android app's online catalog, extension host, streaming providers, DSP effects, lyrics, account sync and TV integration have not been ported. Android APKs and plugins cannot run directly on iOS. The local player supports formats supported by AVAudioPlayer on the device.

## Build on macOS

Install Xcode and its iOS SDK, open Xcode once to finish setup, then run from the repository root:

```bash
cd ios
bash build-ipa.sh
```

The result is `ios/build/Spotishit-unsigned.ipa`. Import it into a sideloading tool that signs apps with your Apple account and provisions the device. An unsigned IPA cannot install directly. Alternatively open `Spotishit.xcodeproj`, select your Apple development team and a unique bundle identifier under Signing & Capabilities, select your connected iPhone and Run. For a signed IPA, archive the device build in Xcode and distribute using an appropriate development or ad hoc profile. Apple account and provisioning requirements depend on the signing method.

The default bundle identifier is `com.example.spotishit`. Change it in Xcode or pass `PRODUCT_BUNDLE_IDENTIFIER=your.unique.identifier` to `xcodebuild` when signing. Free provisioning may expire and have device limits.

## Validation

Build the simulator target in Xcode and test importing an audio file, playing, seeking, liking, and restoring the library after relaunch. Test background playback and remote controls on a physical device. This project needs an Xcode build and device validation on macOS.

The repository's AGPL-3.0 license and notices remain applicable. See `../LICENSE` and `../NOTICE.md`.

## GitHub Actions alternative

If you push these changes to your own GitHub repository, run **Build iOS IPA** from the Actions tab. The macOS runner uploads the unsigned IPA as a workflow artifact. Download and sign it before installing. The workflow does not use or upload signing credentials.
