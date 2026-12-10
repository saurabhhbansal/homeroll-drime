# CloudRoll · homeroll-drime

CloudRoll is a native iOS 26+ photo client for a personal Drime account. It backs up PhotoKit resource bytes to Drime, supports deliberate HEIC optimization in Apple Photos, and has a biometrically locked, client-encrypted Hidden vault.

**Build and hardware status:** the portable core has been exercised on Linux. An iOS simulator/device build and live Drime session still need verification. The local checkout includes the GitHub Actions definitions and does not contain an IPA.

## Build and install

1. On macOS, install Xcode with the iOS 26 SDK. The workflows select Xcode 26.4.1 on the GitHub-hosted `macos-26` image.
2. Run `scripts/generate-project.sh` and open `CloudRoll.xcodeproj`. Select the CloudRoll scheme. To install directly from Xcode, select your signing team and an iOS 26+ device. Set a bundle identifier you control if needed.
3. Run `./build-ipa.sh` for a device compilation with code signing disabled. The script packages the iphoneos app in `artifacts/` and emits a SHA-256 and build metadata. An unsigned IPA must be signed before installation. Development signing, ad hoc distribution and sideload tools have their own device, certificate and expiry limits.

GitHub Actions runs simulator tests on pushes and PRs. Run **Unsigned iOS device IPA** manually, or push a version tag to make an Actions artifact with the unsigned archive. CI requires no Drime or signing secrets. Distribution signing can be configured locally in Xcode. Use a distinct bundle ID and review signing, Drime OAuth and GPL obligations before distribution.

## Personal use

- In **Backup & Storage**, use a personal token from Drime **Settings → Developers** for your own account. Choose a dedicated folder before connecting and keep it under your control. Use the token permissions needed for listing, reading, creating and uploading files/folders. CloudRoll stores the token in the device-only Keychain.
- Allow access to Photos, then use **Back Up Accessible Originals** or select a subset from Library. Automatic backup is an opt-in while the app is active. Wi-Fi is the default for Drime traffic. iCloud retrieval requires separate consent. Resume via Backup & Storage after pausing.
- Open an archived still to create a smaller HEIC in Photos. Review the savings and confirm removal in a separate step. If removal fails or is declined, both copies remain. You can review the pending replacement from Photo Actions. Source and proxy appear as a single item in CloudRoll on that device.
- Use **Share Original Files** or **Restore Original to Photos** from an archived item's menu. These actions verify full resource bytes. Restoring creates a new Apple Photos asset. CloudRoll restores supported resources, location, capture date, favorite and editable albums. Read-only albums and internal Apple Photos data may be unavailable.
- Set up **Hidden** under Collections. Save and confirm the generated recovery code. To archive a Library item privately, unlock Hidden, then use **Hide Privately** in the viewer. CloudRoll quarantines the item on this device and archives each resource. Previously uploaded normal copies can remain readable in Drime and on other devices. Check the cleanup status inside Hidden.
- For Apple Hidden items, use **Import From System Picker** in CloudRoll's Hidden tab. The system handles access. CloudRoll labels picker representations and asks you to keep originals whose fidelity it cannot establish. CloudRoll never enumerates Apple Hidden. When iOS grants access to a verified full source, Hidden can request its removal after you approve it. Recently Deleted and iCloud Photos retention/sync still apply.
- Hidden needs an internet connection. Private stills up to 32 MiB can be viewed from the original bytes, downsampled for display in RAM. Private video playback is deferred. A separate biometric prompt and confirmation are required to export files or create a normal archive copy. The latter preserves the encrypted copy.

## Tests and source

Run portable tests with `swift test`. For a personal live contract test, supply `CLOUDROLL_DRIME_TEST_TOKEN` in a local environment only and run `swift test --filter testLiveDrimeWithDisposableFolder`. The test creates a dedicated folder with two synthetic files and leaves it in Drime for inspection. Do not use a production token or real photos for that test.

- [Architecture and HomeRoll integration](docs/DRIME-ARCHITECTURE.md)
- [Format, security and recovery](docs/DRIME-SECURITY.md)
- [Verification and device QA](docs/DRIME-QA.md)
- [GPL-3.0](LICENSE)

CloudRoll retains HomeRoll's upstream history and reuses its UIKit layout and zoom components. The audited upstream source is available at `homeroll-audited`. Publish the corresponding source alongside any distributed build.
