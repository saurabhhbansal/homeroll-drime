# Handover – Photos for Drime (HomeRoll Drime)

State on 11 Dec 2026, for continuing in a new (local) Claude Code session. Read this first, then `README.md`
and `docs/apple-photos-ios26.md`.

## Goal (from the owner)

An Apple-Photos-quality iPhone app ("Photos" on the home screen) that works like iCloud Photos but with **Drime**
(lifetime plan) as the cloud: low-res previews stay on the phone, originals live in Drime. HomeRoll's original UI
(upstream: silentprovider423/HomeRoll, GPL-3.0) must stay – no compromise on look, transitions, interactions.
Requirements that were stated explicitly:

- No login screen: a Drime API token only, kept in the Keychain.
- Battery-friendly background backup that is still fast.
- Uploads organised like the existing Drime library; **never re-upload** what Drime's own app already uploaded
  (match by SHA-256 / name+size) – must also work for other people switching over.
- Home-screen name **Photos**; project name HomeRoll Drime.
- On-device intelligence (in this order): text/object search (Vision) ✅, People ✅, natural-language search
  (MobileCLIP) ✅. Clean Up: **not needed** (owner said so).
- Free Up Space with a deferred, in-app/notification confirmation, then iOS' own delete prompt ✅.
- UI matched to Photos on iOS 26 from the owner's screen recording ✅ (first pass).
- Generic UI improvements should later go upstream to HomeRoll as a PR (not done – see Open items).

## Where things are

- Branch `main` = everything (fast-forwarded from `claude/friendly-darwin-jc6ptg`, commit `f250ccc`).
- **Release tag `v2.0.0` does not exist yet**: the cloud session could not create tags. Create it on GitHub
  (Releases → new → tag `v2.0.0` on `main`, pre-release) or locally:
  `git tag -a v2.0.0 -m "Photos for Drime 2.0.0" origin/main && git push origin v2.0.0`.
  The `Build IPA` workflow attaches `HomeRollDrime.ipa` to a `v*` release.
- Latest IPA without a release: Actions → *Build IPA* run on `main` (run 48839020760) → artifact
  `HomeRollDrime-41` (≈ 115 MB, includes the three Core ML models).

## Architecture (what was built)

Upstream UI kept as is; it talks to `ImmichClient` (`App/API/ImmichClient.swift`, upstream method signatures),
which is answered **in-process** by `LocalServer` (`App/Drime/LocalServer.swift`, Immich-shaped REST paths) from
PhotoKit + Drime. No Immich server.

| Area | Files |
| --- | --- |
| Drime API (Bearer token, uploads direct/multipart, hash dedupe, verify-integrity, metadata) | `App/Drime/DrimeAPI.swift` |
| Library catalog (PhotoKit + Drime-only + freed items, stable IDs) | `App/Drime/PhotoIndex.swift`, `MediaSource.swift`, `Ledger.swift` (SQLite) |
| Albums / favourites / hidden / edits via PhotoKit | `App/Drime/PhotoActions.swift`, `PhotoEdits.swift` |
| Backup engine (BG tasks, album-folder layout, reconcile, dedupe) | `App/Backup/BackupEngine.swift`, `BackgroundUploader.swift` |
| Free Up Space + Optimize Automatically (card / notification / review → iOS prompt) | `App/Backup/FreeUp.swift`, `OptimizeStorage.swift` |
| On-device analysis: Vision labels, Live Text, categories, faces, MobileCLIP | `App/Intelligence/*` |
| Analysis copy in Drime (`HomeRoll Drime/analysis-v1.lzfse`, keyed by SHA-256) | `App/Intelligence/AnalysisFile.swift`, `VisionIndexer.swift` (VisionSync) |

Drime layout (from a live check of the owner's account: 7 365 files): `Camera uploads/<phone>/<Album>/…` for photos
in a phone album (smallest album wins), `Camera uploads/<phone>/…` otherwise. Live Photos linked, edits as
`IMG_E1234.JPG` next to the original.

Models (not in git; fetched/converted in CI, cached):
- `scripts/face-model.sh` → SFace (OpenCV Zoo, Apache-2.0) ONNX → Core ML `FaceEmbedding.mlpackage`
  (verified vs onnxruntime, cosine 0.9998).
- `scripts/clip-model.sh` → Apple MobileCLIP-S0 image/text Core ML from Hugging Face.
- `Resources/clip-merges.txt` (OpenAI CLIP BPE merges, MIT) – committed.
Without the models the app still builds; People / sentence search stay off.

## CI (GitHub Actions, macOS 26 runners, Xcode 26.4.1)

- **Build IPA** (`build.yml`): every push; artifact; attaches to `v*` releases.
- **Simulator smoke test** (`smoke.yml`, `UITests/SmokeTests.swift`): seeds photos (incl. a receipt and face
  photos), walks the app, prints screenshots as base64 between `=====BEGIN name` / `=====END` and a `=====summary`.
- **On-device analysis check** (`vision-check.yml`, `VisionCheck/`): analyzer, clustering, face model on OpenCV
  sample portraits, CLIP tokenizer vs OpenAI IDs, MobileCLIP zero-shot on sample pictures (5/5).
- **Drime live check** (`drime-live.yml`, `LiveCheck/`, `SyncCheck/`): against the owner's real account with the
  repo secret `TEST_TOKEN_DRIME`; reads `Camera uploads`, writes only in a temp folder that is trashed.
  The repo is **public**: these checks print counts/booleans only – never names, emails, file names, hashes, tokens.

Gotchas: string catalogs' source language is German – new strings are English literals (missing keys show as-is).
Swift 5 language mode. `simctl privacy grant` doesn't give full photo access on iOS 26 (the UI test taps
"Allow Full Access"). The simulator has no Neural Engine (≈ 27 s model load, 3–10 s per photo).

## Verified

- Builds on every push; smoke walkthrough passes (grid, open/close, editor saves into Photos, search finds the
  seeded receipt by its text and under Receipts).
- Live Drime: upload/dedupe/verify/multipart/metadata; analysis copy round trip (7 365 and 30 000 photos;
  vectors survive 8-bit packing with cosine ≥ 0.9996).

## Since v2 (12 Dec)

- GitHub issues #1–#4 addressed: Drime files that are another form of an iPhone photo (edited/converted by Drime's
  app, `IMG_E1234`, HEIC→JPG; same stem + same capture moment) are matched to it (`BackupRecord.alternates`), so
  they no longer show twice or cause the original to upload again; photos Drime has only in another form are kept
  as backed up but never freed (`alternateOnly`). Backup status separates new originals from Live Photo motion /
  edits. Settings totals explained (analysis: whole library / this iPhone / only in Drime; offline previews counted
  among items not on the iPhone only).
- Free Up Space keeps a small 540p copy of each video (`VideoCopies`, toggle in Settings) and only removes an item
  once its thumbnail and preview are stored; videos stream from Drime when online, the small copy plays offline.
- `CLAUDE.md`: the rule that updates must keep the owner's data.
- Viewer: the "fitted photo" (scaled between the bars) is gone – the photo always fits the whole screen with the
  bars over it, fitted to the loaded picture's real aspect ratio. Viewing/zooming never downloads a Drime
  original (`OriginalImages` only for photos on this iPhone). Sharing prepares files two at a time with a
  progress sheet and Cancel; the Drime originals cache is ≤ 500 MB and ≤ 24 h, share folders go when the sheet closes.

- iCloud Shared Albums (view-only): Collections → "Shared Albums" (after Albums). `PhotoIndex` fetches the
  `.albumCloudShared` collections once per build into `sharedItems`/`sharedAlbums` – never in `items`/`months`,
  so the timeline, counts, backup, analysis, Free Up and badges never see them; `MediaSource` keeps their PHAssets
  and allows the network for them. LocalServer: `albums?shared=true`, `albums/<id>`, `albumIds` search; every write
  to them throws `Failure.readOnly`. Viewer/menus: share, info, "Save to Library" (a copy becomes the owner's own).

## Open items (next steps)

1. **People shows no person in the simulator test** (summary: 30 analyzed, 5 faces, 0 people). The face model
   passes on macOS. Check whether faces get embeddings in the simulator build (is `FaceEmbedding.mlmodelc` in the
   simulator app bundle? `FaceDetected.usable` / quality threshold on the cropped test portraits? cluster needs
   ≥ 3 photos – the test seeds 4 crops of one portrait). Log `faces with vectors` in the summary to tell.
2. **Review the UI screenshots** of the last smoke run (viewer inline info `4a-info`, Months/Years, Collections,
   account sheet, Search start page) – the four agents' work compiled but was not yet visually checked.
3. Things the agents left: staged editor entry (now one cross-fade),
   paging while info is open, "Ask Siri" in the menu; the presenting side of the viewer transition
   (grid dims without scaling, tab bar morphs into the toolbar) is in Library/RootView.
4. On a real iPhone: backup into album folders without re-uploads, a night on the charger (analysis, People,
   search quality), Optimize Automatically (card → review → iOS prompt), battery use.
5. **Upstream PR** to silentprovider423/HomeRoll with the generic UI improvements (tab bar follows scroll, header
   item count/date range, bar geometry, Collections metrics and palette menu, Months/Years, search as a tab,
   viewer fit/inline info). Needs a fork + access; keep Drime-specific code out.
6. Localisation: add the new English strings to the catalogs (agents listed: "Type to Create", "Account", "Clear",
   "Show More", "Show Less", "%@ Photos, %@ Videos", "Trips in %@", "%@ in the winter", "Me and %@",
   "Start Slideshow", "Add To", "Album…", "Adjust Info", "Delete Photo", …).

## Continuing locally

```bash
git clone https://github.com/saurabhhbansal/homeroll-drime && cd homeroll-drime
brew install xcodegen && scripts/face-model.sh && scripts/clip-model.sh   # models (Python 3.11 venvs)
xcodegen generate && open HomeRollDrime.xcodeproj                         # scheme "HomeRoll"
```

Then start Claude Code in the repo and point it at this file. With Xcode locally you can build and run on the
simulator/device directly instead of waiting for CI.
