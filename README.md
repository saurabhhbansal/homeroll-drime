<div align="center">
  <img src="DrimeApp/Assets.xcassets/AppIcon.appiconset/CloudRoll.png" alt="CloudRoll icon" width="112" height="112">
  <h1>CloudRoll</h1>
  <p>HomeRoll’s native iPhone interface with Drime backup.</p>
  <p>
    <a href="https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ci.yml"><img alt="iOS build and tests" src="https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ci.yml/badge.svg"></a>
    <a href="https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ipa.yml"><img alt="Unsigned device IPA" src="https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ipa.yml/badge.svg"></a>
    <a href="project.yml"><img alt="iOS 26 and later" src="https://img.shields.io/badge/iOS-26%2B-147D73"></a>
    <a href="LICENSE"><img alt="GPL 3.0 license" src="https://img.shields.io/badge/license-GPL--3.0-394867"></a>
  </p>
</div>

CloudRoll uses HomeRoll’s original library grid, viewer, collections, search, editor and navigation. The storage adapter reads the local Photos library and verified Drime archive. The backup panel controls original-file backup, HEIC optimization and restoration. Hidden uses a separate encrypted vault.

## What you can do

| | |
| --- | --- |
| **Back up and restore** | Save original PhotoKit resources in Drime, verify each resource with SHA-256, and restore or share the archived files. |
| **Optimize storage** | Create and verify a smaller HEIC for eligible stills. Review the savings and approve a separate Photos removal request. |
| **Archive privately** | Encrypt media and metadata on your device, unlock with biometrics, and use a recovery code to regain access on another device. |
| **Browse your library** | Use the HomeRoll grid and zoom viewer, navigate collections, and view supported local or archived media. |

## Get CloudRoll

CloudRoll targets **iOS 26 or later**. The [IPA workflow](https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ipa.yml) packages the device build, SHA-256 checksum and build metadata as an Actions artifact. **The IPA is unsigned and requires signing before installation.**

To build and run from source on a Mac with Xcode and the iOS 26 SDK:

```sh
git clone https://github.com/saurabhhbansal/homeroll-drime.git
cd homeroll-drime
./scripts/generate-project.sh
open CloudRoll.xcodeproj
```

Choose the **CloudRoll** scheme, select your signing team and run on your iPhone. Use a bundle identifier you control if needed. Run `./build-ipa.sh` to compile and package a local unsigned device IPA in `artifacts/`. GitHub Actions uses Xcode 26.4.1 on the hosted macOS 26 image.

## Set up your library

1. **Connect to Drime.** Create a personal token in Drime under **Settings → Developers** with the file and folder permissions CloudRoll needs. In **Backup & Storage**, choose a dedicated Drime folder and enter the token. CloudRoll stores it in the device-only Keychain.
2. **Back up your originals.** Grant Photos access, then select **Back Up Accessible Originals** or choose items from Library. Automatic backup is opt-in while the app is active. Drime traffic defaults to Wi-Fi, and iCloud original retrieval requires separate consent.
3. **Review storage savings.** On an eligible archived still, choose **Create Optimized Copy**. Review the savings, then choose whether to request removal in Photos. If removal is declined or fails, both copies remain accessible in Photos.
4. **Restore or share.** Use **Restore Original to Photos** or **Share Original Files** on an archived item. Restoration creates a new Photos asset and preserves supported resources, date, location, favorite and editable album membership.

## Use Hidden

Open **Collections → Hidden**, save the recovery code somewhere separate from your phone, and confirm it. With Hidden unlocked, use **Hide Privately** from the library viewer or **Import From System Picker** inside Hidden. Picker representations whose original fidelity cannot be established are labeled and remain ineligible for source removal.

CloudRoll uses client-side encryption for Hidden media and metadata. Viewing requires a connection, and still-image previews are limited to originals up to 32 MiB. Exporting files or creating a readable normal copy requires confirmation and fresh biometric authentication. Earlier copies in Drime, iCloud, on other devices, or in Recently Deleted can remain accessible and require separate cleanup.

## Verification and development

Run `swift test` for the portable suite. The [simulator workflow](https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/ios-ci.yml) also builds the app and runs UI tests. For an opt-in live Drime check, set `CLOUDROLL_DRIME_TEST_TOKEN` in your local environment and run `swift test --filter testLiveDrimeWithDisposableFolder`. It uploads two synthetic files to a disposable folder. Maintainers can also run the [manual Drime smoke workflow](https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/drime-smoke.yml) on the default branch using the dedicated test-only `TEST_TOKEN_DRIME` secret. Never use your personal app token in that workflow.

- [Architecture and upstream integration](docs/DRIME-ARCHITECTURE.md)
- [Archive format, encryption and recovery](docs/DRIME-SECURITY.md)
- [Verification results, device checklist and current limitations](docs/DRIME-QA.md)

## Service-dependent features

The HomeRoll screens retain local browsing, metadata search, favorites, album browsing and the native editing tools. The Drime adapter can save rendered edits as separate files. Face recognition, semantic search, server transcoding, partner libraries, server-generated share links, and the original Immich-side extensions require capabilities outside the current adapter. Some album, caption and edit metadata changes are session-local in this build.

## Credits and license

CloudRoll is a fork of [HomeRoll](https://github.com/silentprovider423/HomeRoll). Its native interface comes from HomeRoll 1.0.35. The app builds the upstream `App/` and `Resources/` trees, with a Drime catalog adapter and a backup engine in place of the original service client. The app’s interface can browse local photos before connecting to Drime. The `homeroll-audited` tag pins the upstream revision. CloudRoll is distributed under [GPL-3.0](LICENSE).
