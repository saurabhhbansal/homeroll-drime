<div align="center">
  <img src="DrimeApp/Assets.xcassets/AppIcon.appiconset/CloudRoll.png" alt="HomeRoll Drime project icon" width="112" height="112">
  <h1>HomeRoll for Drime</h1>
  <p>HomeRoll’s native iPhone interface with Drime backup.</p>
  <p>
    <a href="https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ci.yml"><img alt="iOS build and tests" src="https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ci.yml/badge.svg"></a>
    <a href="https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ipa.yml"><img alt="Unsigned device IPA" src="https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ipa.yml/badge.svg"></a>
    <a href="project.yml"><img alt="iOS 26 and later" src="https://img.shields.io/badge/iOS-26%2B-147D73"></a>
    <a href="LICENSE"><img alt="GPL 3.0 license" src="https://img.shields.io/badge/license-GPL--3.0-394867"></a>
  </p>
</div>

HomeRoll for Drime keeps HomeRoll’s native library, collections, search, editor, viewer, login, and backup screens. Local Photos and verified Drime archives feed the HomeRoll library. The app appears as **HomeRoll** on your iPhone.

| Feature | Behavior |
| --- | --- |
| **Backup** | Saves original PhotoKit resources and asset metadata to Drime. Each resource and the archive manifest are verified with SHA-256. |
| **Free Up Space** | Uses HomeRoll’s existing age and favorite filters. Before asking iOS to remove a source, the app downloads the archived resources and compares them with the current originals. Both the HomeRoll confirmation and Apple’s confirmation are required. |
| **Hidden** | Opens a previously configured encrypted vault from HomeRoll’s original Hidden collection. Supported still images are decrypted in memory after biometric authentication. |
| **Share extension and widgets** | The original surfaces are included. The share extension backs up representations provided by other apps to the normal archive. Both extensions require correct app group provisioning. |

## Install

[Download the latest beta IPA](https://github.com/saurabhhbansal/homeroll-drime/releases). The device build requires **iOS 26 or later** and must be signed before installation. The [IPA workflow](https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ipa.yml) includes the IPA, its SHA-256 checksum, and build metadata.

To build and run from source on a Mac with Xcode and the iOS 26 SDK:

```sh
git clone https://github.com/saurabhhbansal/homeroll-drime.git
cd homeroll-drime
./scripts/generate-project.sh
open CloudRoll.xcodeproj
```

Choose the **CloudRoll** scheme, select your signing team and run on your iPhone. Use a bundle identifier you control if needed. Run `./build-ipa.sh` to compile and package a local unsigned device IPA in `artifacts/`. GitHub Actions uses Xcode 26.4.1 on the hosted macOS 26 image.

## Set up your library

1. Create a personal API token in Drime under **Settings → Developers** with access to the files and folders for backup.
2. In HomeRoll’s existing sign-in form, enter `https://app.drime.cloud` as the server, your Drime account email, and the personal API token in the **Password** field. The app stores the token in the device-only Keychain.
3. Use HomeRoll’s original backup prompt and grant the Photos access you want. Backups go to **CloudRoll Library → Originals** in your Drime account. Automatic backups run when the app is active and enabled. The Drime connection defaults to Wi-Fi.
4. To free space, use the original **Free Up Space** controls in Backup. When iCloud Photos is enabled, Apple syncs approved deletions to iCloud Photos and other devices. Recently Deleted retention still applies.

To retrieve every archived resource for an item, use the existing share options, select **Unmodified Original**, and keep the other sharing options at their defaults. The share sheet receives the verified files with their original names.

## Scope of the upstream UI beta

- The archive and HEIC engines remain in source. The upstream screens provide Free Up Space and standard sharing. HEIC proxy creation and full multi-resource restoration to Photos have no controls in this beta.
- Hidden can open an existing vault on a phone with the vault key. New vault provisioning, entry of the recovery code, private resource export, and private source cleanup have no controls in this beta. Existing still-image previews are limited to supported originals up to 32 MiB.
- The Locked Folder PIN flow and Drime-independent server features such as partner libraries, face recognition, server transcoding, and generated share links lack server support. Some album, caption, and edit metadata changes are session-local.
- App extensions rely on Apple signing and the shared app group. A sideloading configuration can affect extension and Keychain availability.

## Verification and development

Run `swift test` for the portable suite. The [simulator workflow](https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ci.yml) also builds the app and runs UI tests. For an opt-in live Drime check, set `CLOUDROLL_DRIME_TEST_TOKEN` in your local environment and run `swift test --filter testLiveDrimeWithDisposableFolder`. It uploads two synthetic files to a disposable folder. Maintainers can also run the [manual Drime smoke workflow](https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/drime-smoke.yml) on the default branch using the dedicated test-only `TEST_TOKEN_DRIME` secret. Never use your personal app token in that workflow.

- [Architecture and upstream integration](docs/DRIME-ARCHITECTURE.md)
- [Archive format, encryption and recovery](docs/DRIME-SECURITY.md)
- [Verification results, device checklist and current limitations](docs/DRIME-QA.md)

## Credits and license

The native interface comes from [HomeRoll 1.0.35](https://github.com/silentprovider423/HomeRoll). The `homeroll-audited` tag pins the upstream revision. See [GPL-3.0](LICENSE) for the source license.
