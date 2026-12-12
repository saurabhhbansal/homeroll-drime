# HomeRoll Drime

**Your iPhone photo library with Drime as its cloud – the way iCloud Photos works, with the look and feel of Apple's Photos app.**

This is a fork of [HomeRoll](https://github.com/silentprovider423/HomeRoll) (an Apple-Photos-style client for Immich). The interface is HomeRoll's, unchanged: the pinch-to-zoom grid, the photo flying out of its tile, the viewer, the editor, memories, search, the fast scrubber. Underneath, the Immich server is replaced by the iPhone's own Photos library plus [Drime](https://drime.cloud). On the home screen the app is called **Photos**.

<p align="center">
  <img src="docs/screenshots/1-library.png" width="160" alt="Library">
  <img src="docs/screenshots/4-years.png" width="160" alt="Years">
  <img src="docs/screenshots/2-viewer.png" width="160" alt="Viewer">
  <img src="docs/screenshots/3-editor.png" width="160" alt="Editor">
</p>

## How it works

| | |
| --- | --- |
| **Library** | Everything in the iPhone's Photos library, plus photos that only live in Drime (freed from this iPhone, from an older phone, uploaded by Drime's app). One timeline, stable IDs, no duplicates. |
| **Backup** | Originals go to `Camera uploads/<iPhone>/<Album>/IMG_1234.HEIC` for photos in one of the iPhone's albums (a photo in several albums goes to the most specific, i.e. smallest, one) and to `Camera uploads/<iPhone>/IMG_1234.HEIC` for everything else – the layout of an existing Drime library. Live Photos keep their motion (linked in Drime), edits are uploaded as `IMG_E1234.JPG` next to the original. |
| **No re-uploads** | Photos Drime's app (or this app) already uploaded are recognised by name and size in *Camera uploads*, and every file is checked against Drime by its SHA-256 before uploading. Switching from Drime's app – or another phone – costs no upload. |
| **Free Up Space** | Like *Optimize iPhone Storage*: Drime hashes its stored copy and it must equal the file on the iPhone; then the iPhone keeps a small and a screen-size preview and iOS removes the original (after asking; *Recently Deleted* keeps it 30 days). The viewer can zoom the saved preview. Sharing and saving edits use the full file. |
| **Editing** | HomeRoll's editor saves into Photos like Apple's editor: non-destructive, *Revert to Original* works, Live Photos stay live, video trims are saved in place. The new version is backed up automatically. |
| **Albums, favorites, hidden** | Real Photos albums and flags (they show in Apple's Photos too). Items freed from the iPhone keep their albums. |
| **Search** | On the iPhone, like Photos: Apple's Vision framework recognises things and scenes (≈ 1 300 kinds), reads text in pictures (Live Text) and sorts out *Receipts*, *Documents*, *Handwriting*, *Illustrations*, *QR Codes* and *Pets*. Sentences such as "kids playing in the snow" are matched with Apple's MobileCLIP-S0. |
| **People** | Faces are found by Vision and recognised with SFace (a MobileFaceNet from OpenCV Zoo) on the Neural Engine, then grouped into people. Name, merge, hide and favourite people, "Is this …?" suggestions and "Not this person" work as in Photos; what you set by hand is never undone. |
| **Analysis** | Runs at night on the charger (only the latest photos while the app is open on battery; never in Low Power Mode or when the iPhone is hot). The results – labels, text, faces, people and names – are also kept in Drime (`HomeRoll Drime/analysis-v1.lzfse`, keyed by file hash), so another iPhone or a reinstall knows everything at once. Switch it off under *Settings → On-Device Search*. |
| **Battery** | Two uploads at a time while the app is open, one in the background. Small photos are handed to iOS' background transfer service, which sends them when it suits the system – also after the app is closed. The long run happens at night when iOS schedules it (optionally only while charging); Low Power Mode pauses background backup. |

Deleting a photo works like iCloud Photos: it goes to *Recently Deleted* on the iPhone and its Drime copy to the Drime trash.

iCloud Shared Albums are view-only. Clean Up, server sharing links and the locked folder are unavailable.

## Sharing and editing

Tap Share for a file. A photo on your phone comes from Photos. For a Drime-only item, the app reuses the cached full file or downloads it. A photo removed through Free Up Space uses its backed-up edit when available. Live Photos share the still image.

Hold Share to open sharing options. **Unedited Original** selects the original version. To preserve the file bytes, keep the current format and include location and captions. These choices persist for future shares. Edits to a Drime-only item save a new photo to the iPhone.

See the [simulator walkthrough and regression checklist](docs/simulator-checks.md) for automated and device checks.

## Install

1. Download `HomeRollDrime.ipa` from the latest [Build IPA](../../actions/workflows/build.yml) run (artifact) or a [release](../../releases).
2. Install it with [SideStore](https://sidestore.io) or [AltStore](https://altstore.io). Requires iOS 26.
3. Open **Photos**, allow access to your photos, and paste a Drime personal access token: Drime → **Settings → Developers → Create token** ([direct link](https://app.drime.cloud/account-settings#developers)). The token needs read/write access to files and folders. It is kept in the iPhone's Keychain; there is no other login.

## Build

```sh
brew install xcodegen
./build-ipa.sh            # → build-ipa/HomeRollDrime.ipa
```

Or open the project in Xcode after `xcodegen generate` and run the `HomeRoll` scheme. The on-device models are not in the repository: `scripts/face-model.sh` converts SFace to Core ML and `scripts/clip-model.sh` fetches MobileCLIP-S0 (both run in CI; without them the app builds and People / sentence search stay off). Every push builds an unsigned IPA in GitHub Actions; pushing a `v*` tag attaches it to a release.

## Project layout

```
App/Drime/    Drime API, backup ledger, library catalog, media access, PhotoKit actions and edits
App/Intelligence/  on-device analysis: Vision labels and text, faces and people, MobileCLIP search, sync to Drime
App/          HomeRoll's interface (upstream), API facade in App/API/ImmichClient.swift
Share/        "Save to Drime" share extension
Widget/       Memories and featured photo widgets
```

## License

[GPL-3.0](LICENSE), like HomeRoll. Models: SFace (OpenCV Zoo, Apache-2.0), MobileCLIP (Apple, Apple Sample Code License), CLIP tokenizer merges (OpenAI, MIT). Not affiliated with Apple, Immich or Drime.
