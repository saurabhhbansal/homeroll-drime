# Handover – Fotos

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
- Home-screen name **Photos**; the project is called **Fotos** (before: HomeRoll Drime). Since 1.0 project, scheme, targets, links
  (`fotos://`) and new Workers (`fotos-agents`) say Fotos. **These keep "homeroll" because data and connections depend on them:** bundle IDs and
  what is derived from them (background tasks, the upload session, the log), app group, Keychain, the marks of saved edits, the assistants' file
  formats, header and `service`. The old URL scheme and old Workers are still accepted. The Drime folder is `Fotos` for new accounts; an existing
  `HomeRoll Drime` stays in use (`AppFolder`) and may be renamed only once every version in use is 1.0 or later, because an older one would
  make a second folder.
- On-device intelligence (in this order): text/object search (Vision) ✅, People ✅, natural-language search
  (MobileCLIP) ✅. Clean Up: see below.
- Free Up Space with a deferred, in-app/notification confirmation, then iOS' own delete prompt ✅.
- UI matched to Photos on iOS 26 from the owner's screen recording ✅ (first pass).
- Generic UI improvements should later go upstream to HomeRoll as a PR (not done – see Open items).

## Where things are

- Branch `main` = everything (fast-forwarded from `claude/friendly-darwin-jc6ptg`, commit `f250ccc`).
- **What's New in Fotos** (`WhatsNew.swift`): the page Apple's Photos shows after an update, once per version, and all of them behind the profile picture. Its texts are the short,
  simple list of changes in `Resources/whats-new.json`: **every version gets an entry before its release** (up to four things, only what people notice, no fixes; `check-whats-new.py` fails
  without it). The full list goes into the release's notes.
- **Versions** (from 1.0): `MARKETING_VERSION` and, for a beta, its number in `FOTOS_BETA` (project.yml; empty = finished version). The build number
  only ever goes up (1.0 is build 9, 1.1 build 10; before it the names went up to 2.1.0 beta 8). Tags: `v1.0`, `v1.1-beta.2`. Finished versions are normal
  releases, betas pre-releases. What's New has both: entries of betas carry `"beta": true` and are only shown in betas; the finished version
  sums them up in an entry of its own.
- **Update notice** (`UpdateCheck`, rules in `AppVersion.swift`, `scripts/check-version.swift`): asks GitHub's list of releases at the start and after
  6 hours. Finished versions hear of finished ones only, betas of both; a release counts once its `.ipa` is attached and if it is newer than
  25 Dec 2026, 12:00 UTC. Shown as a mark on the profile picture, a row in the menu and in red on About Fotos.
- **Log** (`PerfLog`, `ProblemReport`): everything that goes through `Log.note` is also kept on the iPhone, cleaned of names, files, addresses and keys
  (`LogText.clean`, `scripts/check-log.swift`), with the time of day, hangs, memory, heat, refused Drime requests, "The last run ended while the app
  was in front", and iOS' crash reports with their stack. Share Log makes one text file with the app's state on top. The addresses in a stack
  are read with the symbols of that release (`Fotos-symbols.zip`): `atos -arch arm64 -o … -l 0x0 <offset>`.
- Releases: tag on `main`. *Build IPA* attaches `Fotos.ipa` to it (up to 2.0.11 the file was called `HomeRollDrime.ipa`).
  Then update the website (`fotos-website`: `src/release.py`, deploy).
- **1.0** is the first finished version. The betas before it were called 0.1.0, 2.0.x and 2.1.0 beta 1–8.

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
| Analysis copy in Drime (`analysis-v1.lzfse` in the app's folder, keyed by SHA-256) | `App/Intelligence/AnalysisFile.swift`, `VisionIndexer.swift` (VisionSync) |

Drime layout (from a live check of the owner's account: 7 365 files): `Camera uploads/<phone>/<Album>/…` for photos
in a phone album (smallest album wins), `Camera uploads/<phone>/…` otherwise. Live Photos linked, edits as
`IMG_E1234.JPG` next to the original.

Models (not in git; fetched/converted in CI, cached):
- `scripts/face-model.sh` → GhostFaceNetV1 1.3-1 (MIT) → Core ML `FaceIdentity.mlpackage`, and SFace (OpenCV Zoo,
  Apache-2.0) → `FaceEmbedding.mlpackage`, the fallback when the first one is missing or does not load.
- `scripts/clip-model.sh` → Apple MobileCLIP-S0 image/text Core ML from Hugging Face.
- `Resources/clip-merges.txt` (OpenAI CLIP BPE merges, MIT) – committed.
Without the models the app still builds; People / sentence search stay off.

## CI (GitHub Actions, macOS 26 runners, Xcode 26.4.1)

- **Build IPA** (`build.yml`): every push; artifact; attaches to `v*` releases.
- **Does it compile** (`compile.yml`, `scripts/compile.sh`): only builds the app and its test code, once as the simulator tests do and once with
  Xcode 27 for a real iPhone; minutes instead of a whole test run. By hand for any branch (`branch`), meant for code pushed with `[skip ci]`
  before it joins a combined test. Runs no check and no test. `codemagic.yaml` is the same on Codemagic, by hand only (250 free minutes a month).
- **Simulator tests** (`smoke.yml`): one build, then five Macs at the same time: `checks` (rules and pictures without a simulator), `walkthrough`
  (`UITests/SmokeTests.swift`: seeds photos incl. a receipt and face photos, walks the app, prints screenshots as base64 between `=====BEGIN name`
  / `=====END` and a `=====summary`) and `tests` in four parts (`WorkTests`, `SyncedHiddenTests`, `StressTests`: the app used fast, interrupted and at
  random). The app writes memory, hangs and living objects to `/tmp/hr-stress.json` (`App/Testing/StressReport.swift`, debug + simulator only; `Alive`
  counts a class). `HR_TEST_HIDDEN_MANY=300` hides hundreds of freed photos. Random numbers, the number of actions and the photos' order are fixed.
- **What a failure means** is on the summary page of the run (`scripts/test-report.py`): `APP BUG` (crash, freeze, memory, or a failed check of `HiddenSelfTest`, i.e. a photo could be lost; never forgiven), `FAILED` (twice in a
  row, so it can be repeated), `UNSTABLE` (failed, then passed on the same build: a warning, to be looked into), `TEST MACHINE` (simulator or Xcode gave up).
  One freeze of 4 to 8 s that does not come back on the second try is `UNSTABLE`, not `APP BUG`. A walkthrough whose simulator gave up before the library was seen starts once more by itself.
  A report `ExcUserFault_…` without the app's code in it is no crash: iOS notes it about its own XPC code when a widget of an unsigned build starts.
- **Not run again**: files that have passed once (`scripts/tested-already.sh`, by git tree: a merge to main), changes of texts only, and runs overtaken by a newer push.
  *Run workflow* always runs. Merge once the branch is green, else both runs do the work.
- **What the runs of 11 to 26 Dec 2026 say** (1,394 runs, 417 test logs): 264 reports of the app or its widget, 262 of them iOS' own note, which nine times stopped a job in which every test had
  passed; the two real crashes were on 12 Dec. `testHidingWithDrime` failed 6 times in 92 and never passed on the same commit: believe it. The walkthrough failed 66 times in 218. A fresh simulator is at a load of up to 370 in
  its first minutes. **Open**: in 2 of 20 first starts the Library stayed empty for more than a minute after "Allow" (buttons there, no photos, no month asked for in the log after `index built … items=207`).
  Probably `LocalServer.handle` waits in `PhotoIndex.settled()` for a second build while a finished index is there. `testAFirstStart` now waits longer and says in words if it stays empty (UNSTABLE when the second try shows it).
- **Writing a stress test**: the analysis of the photos is off there (it kept the Mac at a load of 150 to 330: lost touches, seconds per lookup). Repeat until every case had
  its turn, not more. While a context menu is open, XCTest waits 60 s before and after every touch.
- **On-device analysis check** (`vision-check.yml`, `VisionCheck/`): analyzer, clustering, face model on OpenCV
  sample portraits, CLIP tokenizer vs OpenAI IDs, MobileCLIP zero-shot on sample pictures (5/5).
- **Drime live check** (`drime-live.yml`, `LiveCheck/`, `SyncCheck/`): against the owner's real account with the
  repo secret `TEST_TOKEN_DRIME`; reads `Camera uploads`, writes only in a temp folder that is trashed.
  The repo is **public**: these checks print counts/booleans only – never names, emails, file names, hashes, tokens.

Gotchas: the app is **English only** (the owner's wish, 22 Dec 2026): the string catalogs hold `en` and nothing else; many keys are still German, they are only IDs. New strings are English literals
  (missing keys show as-is). `Kategorie/…` tags and enum raw values such as "Alle" are stored names, never shown without `L()`/`displayName`. `scripts/check-english.py` (smoke workflow) guards this.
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
  **Adding photos** (`AlbumPosts`, 26 Dec 2026): PhotoKit has no way without a page of Apple's, so Apple's picker is followed by Apple's sheet
  "Add to Shared Album" with the album chosen. iOS uploads, also with the app closed, and reports no progress: the line "Adding 3 of 8 …" compares
  the album's count with the one before (`AlbumPostRules`) and goes after 15 minutes at the latest. Not tried with a real iCloud Shared Album yet.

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
git clone https://github.com/saurabhhbansal/fotos && cd fotos
brew install xcodegen && scripts/face-model.sh && scripts/clip-model.sh   # models (Python 3.11 venvs)
xcodegen generate && open Fotos.xcodeproj                                 # scheme "Fotos"
```

Then start Claude Code in the repo and point it at this file. With Xcode locally you can build and run on the
simulator/device directly instead of waiting for CI.

## 19 Dec 2026 (local session, Windows – not compiled locally)

- **Tab bar is the system one now** (`RootView`): `TabView` with Library / Collections and Search as `Tab(role: .search)`;
  `tabBarMinimizeBehavior(.onScrollUp)` in Library (the grid starts at the newest end, so scrolling up = to older photos);
  Years/Months/All is the `tabViewBottomAccessory` (inline next to the minimized circle). Selection and Reorder hide the
  bar with `toolbarVisibility(.hidden, for: .tabBar)`; spring loading is the tab bar's own. Search uses the native
  `.searchable(text:tokens:)` field of the search tab. The hand-made `BottomBar`/`TabSwitcher`/`SpringLoadWindow` are gone.
  Check on a device: minimizing follows the UIKit grid's scroll view; Months/Years no longer force the minimized bar.
- **Free Up Space leaves a compressed copy in Photos** (`App/Backup/StandIn.swift`, `BackupRecord.standIn`): 2048 px
  HEIC / 720p video with date, place, favorite, hidden and albums. Previews of freed items come from it (no OfflineStore
  copy). The ledger keeps the copies out of the backup and the index; deleting the item deletes the copy. Items freed
  by earlier builds are migrated by OfflineSync (photos from their stored preview, videos from the kept small copy or the
  Drime original on Wi-Fi; items that fail are skipped until the next launch). Copies are named "… (Drime preview).heic"
  (`StandIn.marker`): backup and the stem matcher skip them even before the ledger knows them and after a reinstall.
  After a reinstall `BackupEngine.adoptStandIns` turns each marked copy back into a freed item (stem + capture time →
  Drime original; record key "freed/<copy lid>"), so nothing shows twice. Free Up removes only items whose copy was
  made. With iCloud Photos' Optimize Storage iOS may offload a copy (README tells users to keep originals).
- **Hidden** is the app's own (`App/Backup/PrivateHide.swift`, flag `ItemExtra.hidden`): Apple's Hidden album is
  locked and PhotoKit withholds it, so hiding never sets `PHAsset.isHidden`. Hide = `BackupEngine.backUpNow` → FreeUp
  `prepare` (Drime proves the SHA-256, previews stored) → removed from Photos with no compressed copy (a freed item's copy
  is removed too). Not provable now → hidden in the app at once, stays in Photos; `finishPending` retries when the Hidden
  album opens. Many leave in parts of `PrivateHide.batch` (one iOS question each; 6 proofs at a time; a proof is kept, so
  the next run only asks Drime again). Two rounds: what is ready leaves first, what takes longer comes after (`quickLimit`,
  `idleLimit`); `HideWatch` knows the step of each photo and why the last try failed, shown at the bottom of Hidden. A run survives leaving the page; `resume` goes on at start, return to the front and
  at night (proves only: iOS can ask only in front), at most every 10 min, not after "Don't Allow" (`hidden.unfinished`).
  `Progress` feeds the bar in Hidden. Free Up and `StandIn.migrate` skip hidden items. Unhide = flag off, `PHAsset.isHidden` cleared; a freed
  item then follows Optimize (`OptimizeStorage.wouldFree`): freed → compressed copy now (`StandIn.migrate(only:)`), else
  the photo is made again from all its files (record re-keyed to the new localID, same assetID). Bursts and RAW + JPEG are
  always put back. Hidden by a version before `PhotoParts`: an edited photo gets its edit as a `PHContentEditingOutput`
  (one iOS refuses is kept in `hidden.missingEdits` and tried again when the app is in front, `retryEdits`), edited
  videos/Live Photos get the compressed copy.
  - **All files of a photo** (`PhotoParts`, `BackupRecord.files`/`.frames`): the backup keeps original, motion and edited
    version only. Hide uploads the rest first (`BackupEngine.backUpParts`): every frame of a burst, the RAW, Adjustments,
    the edited motion …, named `<photo>-<SHA-256 prefix>.<ext>`, noted in the record *before* each upload (entry 0) so none
    ever shows as a photo of its own. Each is proven like the original. Unhide creates one asset with all resources by
    file URL (`data:` is refused for several resources) and all frames in one change: by the burst ID in their maker note
    Photos groups them as a burst again. They get a new ID each time (`BurstID`, 36 bytes per file; `BackupRecord.burstIDs`
    says which one the files in Drime have, `FreeUp.localHash(as:)` compares with it): with the old one, about one burst in
    four had no frame that stands for it and showed nowhere in Photos while the removed burst was in Recently Deleted, and
    neither a new date nor a favorite brought it back. `PhotoParts.tidy` then trashes these files in Drime, each only once Photos holds the same bytes,
    and the record is like one never hidden. Removing the photo that stands for a burst removes all its frames: so a burst
    is hidden, shown and deleted as one, whichever frame was chosen, and only with access to all photos.
  - **Photos can switch to another frame of a burst at any time** (seconds after it was made, too). For PhotoKit that is
    another asset. The item keeps its ID in the app, so also its hidden flag, caption and people: `PhotoIndex.movedBursts`
    in the catalog, `PhotoParts.predecessor` when a new record is made. Hide flags the IDs of all frames.
  - **What does not come back**: which frames were picked by hand (`burstSelectionTypes` is read-only), the date added, the
    place in an album sorted by hand, the burst ID. `Adjustments.plist` is written anew by Photos; the edit in it is the same and can be
    reverted. After a reinstall or on another iPhone, the files of a hidden burst or RAW are single hidden photos.
  - **What may leave Photos** (Hide, Free Up, Optimize): only when Drime proved every file – original, motion and edit
    (`BackupRecord.proven`) – and holds it now: Hide asks Drime again each time, trash included, `FreeUp.remove` right
    before the removal. Gone from Drime → Hide uploads it again (`backUpAgain`) or it stays. Free Up and Optimize
    leave bursts and RAW + JPEG alone (`FreeUp.complete`): the backup has one of their files only. The snapshot is saved before iOS' prompt, so a photo
    whose removal the app could not note is found again (`HiddenRules.leftUnnoted`).
  - **Which photo is hidden**: `Ledger.isHidden` / `HiddenRules`, by its own ID or any of its files in Drime
    (`drime-<entry>`). Set the flag only with `Ledger.setHidden`: it also keeps the time.
  - **The list in Drime** (`HiddenSync`): `Camera uploads/drime-photos-hidden.json`, version 2 = what version 1 had
    (entry IDs, SHA-256) plus `marks` with the time of each hide and unhide. Every write is a read first; all copies are
    combined and per photo the later change counts, in doubt it stays hidden (`HiddenState`). Read before a listing is
    shown (`hidden.listRead`, cleared by `Ledger.reset`; the first listing fails without it), at most every 10 minutes
    when the app returns, and after each change. A copy that can't be read is never trashed.
  - **Out of sight**: `PrivacyShield` covers the app while it is not in front and a protected album is unlocked; widget,
    launch snapshot, memories, People and Optimize's review leave hidden photos out. What is made from a hidden photo is
    hidden, too (`PrivateHide.inherit`).
  - Tests: `scripts/check-backup.swift` (rules, two iPhones), `UITests/SyncedHiddenTests.swift` with `App/Testing`
    (real Photos library of the simulator, a Drime inside the app).
- **Offline**: previews are only for items without any copy in Photos (`CatalogItem.needsPreview`; counted and downloaded by the same rule). Small ones load by themselves, large ones are kept when a photo is opened, within a limit set by itself; there is no page and no bulk download any more. Limits chosen in an earlier version (`offline.keepLarge`, `offline.previewGB`) still count.
- **Info panel** (`App/Viewer/StorageCard.swift`): two places side by side, this iPhone and Drime, each with what it holds and its size; green check = the original is safe in Drime.
- **Background backup**: background runs hand plain photos/videos to the background URLSession without waiting
  (`BackgroundUploader.HandedOff`), `adopt` records them and sets Drime metadata.

## Shared albums through Drime (21 Dec 2026, `App/Sharing/`)

Albums shared between people who use this app, with Drime's own accounts and permissions (no extra server).

- **Where**: an album is a folder `Shared/<name>` in the app's folder in the owner's Drime, shared by e-mail with
  `file-entries/{id}/share` (view = view+download, add = view+edit+download). It is outside "Camera uploads", so the
  backup's listing never sees it. Members find it with `drive/file-entries?sharedOnly=true`.
- **Photos are copies**: `file-entries/duplicate` with `destinationId`, 20 files per call (Drime answers in order; sizes are
  compared, else no notes), one by one where it refuses that; the backup is never moved or shared. An item not in Drime yet goes through `BackupEngine.backUpNow` first. A copy that lands elsewhere is trashed
  again. If Drime refuses a member's copy into the owner's folder, the file is uploaded into it instead.
- **A shared copy is never a backup**: it has the same SHA-256, so `DrimeAPI.existing` asks `SharedAlbums.holds` (hook
  `isSharedCopy`, set in `FotosApp.init`) and ignores matches inside shared folders. Without this, deleting an album
  could take a photo's only "backup" with it. Do not remove it.
- **Notes** (`SharedManifest`): each person writes only `drime-photos-album-<user id>.json`; readers merge all of them
  (order-independent). They carry capture time, length and Live Photo pairs. Folder name = album name, folder content =
  album content; notes are optional and untrusted (size limits, ranges, odd entries skipped).
- **In the app**: `SharedAlbums.catalog()` is merged into `PhotoIndex.sharedItems/sharedAlbums` (IDs `sharedfile-…`,
  `drimeshare-…`), so the rules of the iCloud Shared Albums apply (not in timeline, counts, backup, analysis, Free Up).
  `AlbumScreen` shows them; `sharedAlbumSteps` adds the sheets. Cache: `Application Support/Drime/shared-albums.json`
  (per account, removed on Disconnect).
- **A library album** (`AlbumShare.swift`): "Share" asks first – link, people or copies. Link and people use one shared album with copies
  (`Album.source`, `Album.copied`; only what is missing is added, so an interrupted copy goes on). Link = Drime's `shareable-link` on that
  folder, page `https://dri.me/<hash>`; `PUT` replaces all settings. Albums made for a link carry no notes: its visitors see every file.
- **Nothing on screen waits for `PhotoIndex`** after a change here (`publish`): with a big library or a running backup that hung "New Shared Album".
- **Copies of a big album** (`ShareService`): free space is checked first, the screen stays on, a lost connection or an app in the
  background only pauses it, files from 16 MB go on where they stopped (`RemoteFile`). iOS still pauses it while the app is in the background.
- **Checks**: `scripts/check-sharing.swift` (smoke workflow) and read-only/temp-folder steps in `LiveCheck`. Nothing in
  CI invites anybody. **Not yet tried with two real accounts**: invitation mail, a member adding (copy or upload),
  the `users`/`permissions` fields of a listed folder (undocumented; the app says so when they are missing).

## The menu under the profile picture (1.0)

Under the name the Drime address with a small button that refreshes the library. If there is a newer version, a notice (`UpdateBanner`). Then
one row per subject, every setting in exactly one place: **Backup** (`BackupPage`: switch, when, background, notifications,
what holds it back, Recent Activity) · **Storage** (`StoragePage`: Drime bar, clips, Optimize, Free Up, previews) ·
**Search & People** (`SearchAnalysisPage`) · **AI** (`AgentPage`: assistants, what they may do, photo editing) · view options ·
**About Fotos** (`AboutPage`: icon and version, Support and GitHub as glass buttons, What's New, Share Log, developer) · **Disconnect Drime…**, always last
("Disconnect and Erase Previews" is the former Sign Out). Shared albums are managed in Albums only. The status line of the Library opens
`BackupView`, the same `BackupPage` in a sheet. What needs explaining has an ⓘ: texts in `InfoTopic.points` (short points, never
paragraphs), rows with `InfoToggle` / `InfoLabel`. A new setting gets its place in one of these pages and, if its name is not enough, an ⓘ.
Sections below that say "Backup & Offline" mean these pages.

## Backup & Offline (items 13, 15, 16, 26, 29)

- **What is pending** comes from one place: `BackupPlan.make` (PhotoKit, off the main thread) applies `BackupRules.need`.
  The run uploads that list and `BackupEngine.pending` counts it. Left out: compressed copies (also ones the ledger does
  not know), shared albums, freed items. A changed modification date without a rendered edit is only noted.
- **Failures** keep their reason in `Application Support/Drime/backup-issues.json` (`BackupIssues`), shown in
  `NotBackedUpPage`. Automatic runs retry after 15 min, 1 h, 4 h, 16 h, then daily; `startNow()` (Back Up Now, Retry All)
  tries everything. Four network/server/storage failures in a row end the run. `BackupEngine.export` gives up when PhotoKit
  delivers nothing for 5 minutes. With the app open, `BackgroundUploader.takeBack` reclaims uploads iOS has not begun.
- **Page**: `BackupView` = header, backup (switch, one choice for Wi-Fi/charger), storage (Optimize, Free Up Space, previews with their state), details; the rest is one level down
  (`FreeUpPage`, `SearchAnalysisPage`, `BackgroundPage`). **Rule: what the app can decide itself gets no row**, explanations go behind the ⓘ (`HelpTopic`), a footer only for what must be read first.
- **Large previews**: `PreviewPolicy` decides, `OfflineStore.tidy` removes, `OfflineSync.tidy` triggers (at most every 6 h).
  Optimize no longer makes previews for waiting items, only right before they are removed.
- **Temp files**: `TempFiles.sweep`, by age, so files still in use stay.
- `scripts/check-backup.swift` checks `BackupRules` and `PreviewPolicy` without a simulator (also in smoke.yml).
- To check on a device: the review from Backup & Offline, a backup with items only in iCloud, haptics after Back Up Now.

## Catalog: one item per photo (21 Dec 2026)

- The rules (what is a compressed copy, which original it belongs to, Live Photo motion, counting) are pure functions in
  `App/Drime/CatalogRules.swift`, tested by `scripts/check-catalog.swift` (Linux or macOS, first step of the smoke test).
- **Compressed copies** ("… (Drime preview)", also "(1)", "2", copies of copies and files Drime's own app uploaded) never
  show next to their original. `PhotoIndex.build` (`CopyLinks`) matches them with the iPhone's originals, records and Drime
  files by name stem + capture moment, and corrects the ledger (`Built.repairs`, saved only if the record did not change
  meanwhile): lost link, app ended before Free Up saved, original back from Recently Deleted, reinstall (replaces the old
  `adoptStandIns`; the record keeps the file's ID `drime-<entry>`). Further copies and twin records are kept on the item
  (`CatalogItem.copies/twins/copyEntries`): favorite and delete include them. Nothing is deleted automatically; the info
  panel lists a leftover copy. A copy without any original shows on its own and is not backed up.
- Original names come from `PHAssetResource` (slow), so they are read once, only for items modified since 17 Dec 2026 that
  could be a copy or are not backed up, and kept in the table `name` of `library.sqlite`: 150 per build, the rest after it.
- `StandIn.migrate` runs once at a time (two parallel runs made two copies of the same items).
- Same moment = within 2 s, or shifted by a real UTC offset including the half- and quarter-hour ones: whole hours only
  missed files whose local time was stored as UTC in e.g. a +5:30 zone.
- **Live Photo motion** in Drime folds into its still across folders and as IMG_E… (≤ 5 s apart, ≤ 30 MB); without a
  capture time (`CloudItem.dated`) only same folder + name and ≤ 12 MB. Real videos sharing the counter stay videos.
- **Counts and "Photos in Drime"** come from `PhotoIndex.counts` (one per build). The size is the sum of the listed media
  files in "Camera uploads", not the account's usage.
- Deleting an item keeps a Drime file another shown item uses (duplicates in Photos share one file).
- Limits on purpose: a copy matched by name only (no capture time) is folded on screen but neither linked in the ledger nor
  deleted with the item; a clip trimmed from a copy and a duplicate with its own edit stay items of their own; records are
  corrected for a missing original only with full access to Photos.

## 22 Dec 2026: Library (grid, start, scale control)

- **Pictures in the grid** (`App/Core/ImageLoader.swift`, `MicroThumbs.swift`, `TileFile.swift`): a tile shows a 64 px picture
  in the frame it appears (`Application Support/microthumbs/`, 8 KB per item, at most 30 000 items, excluded from
  backup), then Photos' small version, then the sharp one. All loading runs through `ImageLoader`: one shared, cancellable
  job per picture on its own queues, each with a time limit. PhotoKit gives no callback for some cancelled or suspended
  requests; waiting for one without a limit is what left the grid grey after a long time in the background. Never wait for
  PhotoKit in a bare continuation again: `OneAnswer` (MediaSource). `restartAll` runs when the app returns, then
  `.retryPictures` makes tiles that had given up ask again. Above 5000 pt/s (`rushing`) tiles show the 64 px picture only.
- **First frame** (`App/Library/LaunchSnapshot.swift`): `Application Support/launch.plist` holds the month list, the newest
  rows and the first screen as JPEGs; read synchronously in `TimelineStore.init`, replaced row by row once the index is
  built. Written when the app leaves the front, 12 s after a start and after index changes. Hidden items are never
  written; the first screen is checked against Photos before it is drawn (hidden or deleted meanwhile), the rest after.
- Both files are derived data: deleting them loses nothing. They are cleared with `ImageCache.purge()` (Disconnect).
- **Header text** is an own object (`GridCaption`): as `@State` of the Library it configured every visible tile per row.
- **Years/Months/All** (`ScalePill`/`ScaleTabBar` in RootView) is a real `UITabBar` with words as item pictures: iOS draws the glass
  and the lens. The system fixes its glass at 62 pt high, 21 pt in from each side, so it is laid out at that size and scaled to the folded bar (48 pt).
  The SwiftUI bar's own glass only carries the fold and then steps back (`folded`). Tapping the selected item: `.scaleReselected`, `.scrollToNewest`, `.collectionsReselected`.
- Check on a device: speed limit for `rushing`, return after hours in the background, time to first frame.

## Editor (item 19, rewritten)

- **Parts** (`App/Editor/`): `EditState` (settings, Foundation only), `CropMath` and `DialScale` (pure maths, undo history,
  Auto), `EditRenderer` (Core Image, one shared context), `EditModel` = `EditSession` (load, preview, save), `EditorView`
  (controls), `EditorStage` (picture), `CropCanvas`, `TickDial`, `MarkupEditor`, `VideoTrimView` (`EditVideo`: player, filmstrip,
  export). Videos open in the same editor, on the Video tab.
- **Preview**: one render at a time, always with the newest settings (`EditSession.render`). `interacting` = a finger is down:
  smaller pictures, one undo step at the end. Rendering runs on `EditWork`'s own queue, Vision on `VisionWork`; never on
  Swift's shared pool. Faces for Portrait are looked for once and kept in `DepthMaps`.
- **Crop** is a frame over the turned photo (`CropSpace`: tilt, perspective, turns, fit). The crop view shows it as a layer
  transform and `EditRenderer.place` calculates the same thing, so change both together. `scripts/check-editor.swift` tests the
  maths; with `-D RENDER` on a Mac also real pixels (CI step "Check editor pictures").
- **Saved edits**: photo adjustment data is still format "1"; new fields are Optional. `geometryVersion == nil` = saved up to
  2.0.11, drawn with `savedGeometry` until Crop is opened. `colorVersion == nil` = warmth/tint were the wrong way round; their
  sign is changed while decoding so the photo keeps its look. Videos: "2" = all settings; "1" only noted a cut and opens
  as rendered. Adjustment data we cannot decode is not claimed as ours, so an earlier edit is never lost.
- **HDR photos** (`HDREdit`): the editor calculates with, and shows, the ordinary picture. On saving, `HDRShine` (how much brighter the original is, from its gain map) goes through the same
  Clean Up, Portrait, turns and crop and is written as the new file's gain map; ink does not glow. Live Photos: the still picture Photos rendered is replaced by one with HDR (`liveStill`), and if
  Photos refuses it, its own is saved. SDR still: another key frame, High-Key Light Mono. `check-editor.swift` `hdr()` (macOS), `HiddenSelfTest.hdrLive`.
- **Limits**: a filtered video is saved as Rec. 709; only cut or muted videos are copied
  without encoding. A new Live Photo key frame saves a still. Photographic Styles saved earlier that used warmth/tint look
  different when saved again.

- **Looks like Photos** (measured in the owner's recordings, 402 × 874 pt; the recordings stay private): Cancel and Done stand beside
  the camera (28 pt high, `EditorView.beside`), the tab's tools at y 63–107, the photo from 116 to 652, 131 pt of controls
  (`EditorView.pane`, the same in every tab so the photo stays where it is), the tab bar 62 pt high, 29 above the edge. The name of what
  is being set lies on the photo. Tabs: photo Adjust, Filters, Crop, Tools; video Video, Adjust, Filters, Crop. Portrait and Live
  stand where Photos has them. A photo taken with Photographic Styles (`EditSession.hasStyles`: the file names a
  `styledeltamap`) has Styles instead of Filters, like in Photos; the other one of the two is in the "…" menu. System glass wherever there is a control for it.
- **Portrait, Styles, Live** (`PortraitPane.swift`, `StylesPane.swift`, `LivePane`): the aperture ruler ends in OFF; the lamps stand in
  a row and rise onto the wheel only under a finger; Styles is a strip with the chosen one under the dot, "Customize" a field
  for Tone and Color and the Palette below it (tap the photo to go back). The styles themselves are our own rendering.
  Tests: `HR_EDIT_SAMPLE=1` makes up depth, motion and styles, `HR_EDIT_LINGER=2.5` keeps what only a finger shows for a picture.
- **Opening and closing**: `EditorHome` (environment, set by the viewer) says where the photo lies in the viewer; `EditorView.flight`
  scales the stage from there. The viewer's page keeps its place below the editor.
- **Video**: `VideoTrim.speed` (nil = as recorded; slo-mo clips: speed of the slow part) becomes a `SlowMo` over the whole clip and is
  saved with fewer pictures a second. `MiniPlayer` plays in the other tabs, the stage shows the player while playing or scrubbing.
- **Menus** (`AssetMenu`, `AssetMenuUIKit`, `AssetGridScreen.pageMenu`, `albumMenu`, `libraryMenu`): Photos' rows in Photos' order; what
  only this app has is under *More* or after them.

### AI editing with the owner's own key (23 Dec 2026)

- **Tools** tab, each tool on a page of its own (`EditTools.swift`): ✕ goes back to how it was, ✓ keeps it.
- **Extend and Reframe**: the frame may leave the photo (`CropSpace.margin`), Reframe also changes the perspective with one finger. What is
  still inside the photo is only cropped, without AI. Otherwise the photo is laid on a grey canvas of the frame's size and sent
  with a mask of the free part (`AIPicture.job(_:canvas:…)`). The patch then has a `canvas` (`AICanvas`): `AIPicture.laid` makes a new
  base of that size, with the photo's own pixels on top, and the geometry starts again from nothing (`EditState.canvasSize`).
  Portrait is applied before such patches, its tab is hidden then. The answer is laid under the photo, so faces never change.
- **Clean Up**: tap (`ThingFinder`), brush or circle, then *Clean Up*; or type what should
  change, for the marks or without marks for the whole photo. Nothing is sent before the button: every edit costs the owner money.
- `AIEdit.swift` (Foundation only: services, models, which part is sent, requests, answers, error texts; `scripts/check-ai.swift`),
  `AIPatches.swift` (masks, putting the answer into the photo; same check with `-D RENDER` on a Mac), `AIEditor.swift` (key in the
  Keychain `ai.key.*`, UserDefaults `ai.service`/`ai.quality`, network, settings page under Account → AI Editing).
- **A cleaned part is part of the photo.** All effects run over it (`EditRenderer.patched` comes first), so what stands out is the filling itself: `AIPicture.toned` carries the light
  of the photo over from the rim (the model fills wider than the marks, there both show the same), `grain`/`grained` give it the photo's grain, and patches made on the iPhone are in Display P3.
  `AIPatch.removed` (nothing was put in its place): `EditRenderer.depth` also takes the thing out of the depth map, the matte and the faces, so aperture, focus and light no longer see it.
  Older edits have none of these fields and keep their look. Order with Extend/Reframe: Clean Up, Portrait, canvas.
- **Auto** (`AutoTone`, `EditRenderer.autoValues`): kind of light first (night, high-key, sunset, haze), then only what is wrong; Apple's `autoAdjustmentFilters` has a say in shadows, vibrance
  and skin. Always for the photo without what was cleaned up. The checks job saves `auto-…` (before, Apple's, ours) to look at.
- **Another key photo** switches Portrait off (its depth belongs to the photo itself), it is back with the photo.
- The answer becomes `EditState.patches` (area, strokes) plus a JPEG in `Application Support/Drime/ai-edits/`, laid over the unedited
  photo before everything else (`EditRenderer.patched`), only inside the marks. Such edits are written with format version "2"
  (`PhotoEdits.patchedVersion`). If a file is missing (new iPhone) the settings do not count as ours: the finished photo is edited
  on, *Revert to Original* still works. Never delete files of saved edits: a duplicate made in Photos may use the same one.
- Google's newest models take a real mask (`imageMetadata`, v1beta), the older ones a second, black and white picture. OpenAI gets a PNG with a hole.
- **OpenRouter and Custom** (26 Dec 2026): `AIService.graded` = the app knows the models (Fast / High Quality); the other two have one model the owner picks (`AIOwn`, `AIModel`,
  UserDefaults `ai.openRouter.model`, `ai.custom.address`, `ai.custom.model`, Keychain `ai.key.openRouter`, `ai.key.custom`). OpenRouter has its own format (`/api/v1/images`), the marks go along as a second
  picture; `AIModel.openRouter` offers only models that take two pictures and know `AIRegion.common`. Custom is OpenAI's `/images/edits`. Servers disagree about the mask: OpenAI changes what is
  see-through, LocalAI and stable-diffusion.cpp what is white, vLLM-Omni wants it as `mask_image`. `AIMask.both` is right for all of them, so its colours must never be multiplied with alpha. Tried on a real stable-diffusion.cpp server (SD 1.5): with it the marks change, with OpenAI's mask everything but the marks. A server that refuses the
  extra fields is asked once more with only what OpenAI knows (`AIJob.plain`). An answer in another shape is refused (`AIJob.strict`).
- The owner's server: `AIAddress` allows http only in their own network; a key belongs to the address it was saved with, both go together (`setServer`), and `AIEdit.mayGo` keeps requests on that host and port.
- Model names are in `AIService.models` (newest first, an older one behind it); they get old. `HR_TEST_AI=sample` (DEBUG): the app answers itself, nothing is sent.
- **Not tested with a real key yet** (none was available): requests and answers follow the documentation of December 2026.

## Captions (24 Dec 2026)

`App/Viewer/VideoCaptions.swift`: the bubble in the playback bar. iOS' `SpeechTranscriber` writes them on the iPhone (the language's model
comes from Apple the first time); kept in memory only. Holding the button chooses the language (`captions.language`). A video that
lies only in Drime is loaded for it. Simulators have no speech model: there only the message can be tested.

## Viewer (22 Dec 2026)

- **Stage** (`App/Viewer/ViewerStage.swift`): pages, the flight from/to the grid tile, the info and the pull to close
  are UIKit layers moved by transforms and render-server springs; `ViewerView` only draws the bars. Every movement can be
  caught where it is (`layer.presentation()`). Original, analysis, neighbour pages and info wait for `stage.landed`. The
  tile comes from `app.zoomRect`; without one (grids that call `app.open` without a rect) the viewer fades.
  `CADisableMinimumFrameDurationOnPhone` lets our own animations run at 120 Hz.
- **Video scrubbing** (`VideoState`, `SeekChaser` in `ViewerFit.swift`): one seek at a time, newest target next, exact when the
  finger rests. The bar drags the playhead from where it is; only a quick tap jumps.
- **Spatial scenes**: Apple's maker is not public on iOS (`Spatial3DImage` is visionOS only). `SpatialScene.swift` takes the
  depth from a portrait's own map, else from Depth Anything V2 Small (`scripts/depth-model.sh`, 19 MB, Apache-2.0,
  optional), else subject + ground; the subject mask is Vision's. `SpatialFill.swift` (pure Swift, `scripts/check-spatial.swift`)
  splits the photo into subject and a background continued behind it; `SpatialShader.swift` is Metal source compiled on
  the device (Xcode 26 needs an extra toolchain download for `.metal` files). On/off is one state for the whole viewer.
- Pure geometry for all of this is in `ViewerFit.swift`, checked by `scripts/check-viewer.swift`.
- Vision and Core ML only through `VisionWork.run`, never from `Task`/`Task.detached`.

## 22 Dec 2026: Collections (items 8, 9, 10, 12, 16, 23, 24, 25)

- **One page for every collection**: `AssetGridScreen` (`App/Collections/CollectionGrid.swift`) – key photo with title, count
  and dates (`PhotoGrid.header`), the Library's grid, order/filter menu, selection. Albums add `AlbumGridActions`; what a
  person may do in a shared album comes from `SharedAlbums`.
- **Back swipe**: never hide the navigation bar or the system's back button on a pushed page; that switches off the swipe.
  The only exceptions are a running action and the selection.
- **Zoom**: a tile is a `CollectionTile` whose picture carries `.tilePicture(radius:)` (`CollectionZoom.swift`); a stack
  offers it by a destination for `CollectionLink` plus `.environment(\.collectionSpace, …)`, otherwise the tile pushes.
  Headers, list rows and pills push. `ZoomReturns` builds a tile anew when its page is gone, because iOS 26 can leave it
  invisible after an interactive swipe (Apple forums 796805, 807715) – remove it once Apple has fixed that.
- **Photos from small rows and grids** (Featured, Duplicates, Large Videos, search) fly from their tile through
  `PhotoTiles`; the big grids answer through `GridController`.
- **Featured Photos**: the row holds what is left of 12 random photos. Its page (`FeaturedPage`) adds up to 200 from the whole library, other ones every
  day (`FeaturedRules`, checked by `scripts/check-collections.swift`), without screenshots, documents and what the row leaves out as well.
- **Sections**: the page and "Reorder" read one list (`SectionOrder`, checked by `scripts/check-collections.swift`). Drime's
  folders are a tile under Albums; the section is never shown (its switch in Reorder went on 23 Dec 2026); it can still be pinned.
- **Recently Deleted**: `TrashStore` lists Drime's trash ahead (first page at once, then four at a time), in memory only.
- **The locked folder is gone.** It never could hold anything: it needed Immich's PIN session. A row that still said
  "locked" would show in the Library, never nowhere. Hidden is something else and unchanged.
- Check on a device: tile after a fast or cancelled back swipe, pinch in an album (tile size, not closing the page),
  swipe down in a memory, look of the pills in Media Types.

## People (item 11)

Numbers, licences and limits: `docs/people-quality.md`. Photos' own People cannot be read by any public API.

- **Models** (`FaceModel` in `DetectedFace.swift`): thresholds belong to a model, the model's ID is stored with every vector,
  vectors of two models are never compared. nil = SFace (everything stored up to 2.0.11). A new model gets a new ID in `all`.
- **Changing the model** needs no `VisionAnalyzer.version` bump: `outdated(for:)` makes a face due, the faces-only pass
  makes new vectors (named people first; 300 photos a day on battery, the rest on the charger). A photo keeps its people
  meanwhile. When ≤ 2 % are left, unnamed groups are formed anew once (`analysis.regrouped`). Until 75 % of the known
  faces have new vectors no new people are created, else everybody would appear twice.
- **Kept always**: names, favourites, key photos, hidden people, faces put by hand, "Not this person". `FaceStore.put` keeps a
  face's ID by its place and keeps faces with a person even when a pass misses them. Unnamed groups keep their ID by majority.
- **Coverage**: `VisionAnalyzer.findFaces`; raise `facePass` to look for faces again without repeating text and labels. Photos
  only in Drime are looked at again once their preview is on the iPhone; nothing is downloaded for it.
- **Names from contacts**: `ContactMatcher` (maths, tested), `ContactNaming` (contacts, answers). `PersonRecord.autoContact` marks a
  name nobody confirmed, `notContacts` the refused ones. Neither they nor an unconfirmed name go into the copy in Drime
  (`forCopy`). Switch: People › … › Names from Contacts.
- **Sync**: vectors of the new model are under `v`, not `e`: versions up to 2.0.11 compare every `e` and could crash on 512 numbers.
- Check on a device: time per photo at 2560 px, faces found in group photos, the first night after the update.

## 22 Dec 2026: AI assistants / MCP (item 27)

- **Contract first**: `docs/mcp-format.md` (tools, files in Drime, changes, the Worker's HTTP API, what may be said about privacy); user page
  `docs/mcp.md`; tool list `Resources/agent-tools.json`, shared by app and Worker. Two ways: server in the app (`AgentServer`, port 8765, only on screen)
  and a Worker in the user's own Cloudflare account (`worker/`, see below). No hosted service, nothing is sold.
- **Rules without iOS** in `App/MCP`: `AgentModels`, `AgentApply`, `AgentDuplicates`, `AgentCatalog`, `AgentExport`, `AgentFiles`, `AgentTools`, `MCPJSON`,
  `MCPCore`, `Cloudflare`, `AgentConsent` – Foundation only, checked on Linux by `scripts/check-mcp.swift` (its file list is in `smoke.yml`; add new files there).
- **App side**: `AgentCenter` (switches `agents.*`, sync, proposals, links), `AgentAdapter` (library), `AgentDrive` (folder `AI Assistants/`),
  `AgentOriginals` (files behind download links), `AgentWorker`, pages `AgentPage`, `AgentWorkerPage`, `AgentActivity`. State in `Application Support/Drime/agent/`.
- **Never weaken**: no tool deletes; hidden, deleted and shared-album items do not exist for agents, also behind an old link; `AgentLibraryAdapter.exists`
  is the one check for that. Without "Share Locations" the app hands out no file with a place in it; when in doubt it refuses.
- Every way to narrow what is shared calls `endLinks()` and an urgent export. A new switch has to do the same.
- `AgentConfig.donate`: the donate page of the website, with UPI and Ko-fi (row "Support the Developer"; hidden while empty).
- Simulator: `HR_AGENTS_DEMO=1` puts a proposal and two entries into the history.
- Not tried on a device: local-network prompt, Wi-Fi server, `CGImageDestinationCopyImageSource` without GPS for HEIC, video export for sharing, anything with Drime.

## Sign in with Drime (OAuth)

Drime's rules: https://docs.drime.cloud/oauth. The client ID
(public, no secret) is `DrimeOAuth.registeredClientID` in `App/Drime/OAuthCore.swift`, registered as "Fotos" (until 22 Dec 2026 "Photo Library Backup"). Empty
would mean access token only. Debug builds take `DRIME_OAUTH_CLIENT_ID` from the environment (the smoke test does). Until Drime's
review at most 25 people can sign in; the access token has no such limit.

- **Registering**: a desktop or mobile app (no secret), redirect `http://127.0.0.1/oauth/callback`, reach "The whole Drive", scopes
  `files.write folders.write sharing.write`. `analytics.read` (optional) is only for the space used (`DrimeAPI.usage`, Backup page); without it the app does not ask, and a refusal `invalid_scope` signs in without it. Drime
  refuses names containing "Drime".
- **Sign-in** (`DrimeSignIn`, `OAuthLoopback`): Drime's page in the system's sheet, the answer on 127.0.0.1, PKCE. One valid callback;
  the listener is open only during a sign-in, and is opened again on the same port when the user comes back from another app.
- **Tokens** (`OAuthKeeper`): one Keychain item `oauth-tokens` next to `personal-access-token`. One renewal at a time in the whole
  app, 5 minutes ahead or after a 401, stored before it is used. Killed between Drime's answer and storing: the next renewal uses
  the old refresh token, Drime answers `invalid_grant`, the app says "Reconnect Drime". Never touch the ledger for that.
- **Never put a bearer token into anything that is sent later.** Requests go through `DrimeAPI.send`, `fetch` or `upload(_:body:on:)`;
  they renew. `accountSession` means the account and connection and does not change with a renewal.
- **Background uploads** with a sign-in carry no token: file to Drime's storage (`presignedUpload`, an hour), then `register` when the
  app hears of it. Only then does the ledger know the item. Too late: new address, up to three times, else the item stays
  due without a failure noted. With an access token everything is sent as before.
- **Videos in the viewer** that are only in Drime load through `App/Drime/RemoteFile.swift`: 512 KB pieces, six at a time, into
  `Caches/streams/<hash>.part` (+ `.map`), ahead of the picture (256 MB, 64 on mobile data, 16 in Low Data Mode); complete files move to the
  originals cache. A lost connection pauses it, a storage address that ran out (24 h) is asked for again. `scripts/check-stream.swift` plays
  one from a slow and broken server. Other places (stills, AirPlay, private albums) use the storage address (`lastingStream`).
- **Share extension** never renews. It uses the app's token while that is good, else the file goes to `share-inbox` in the app group
  (`ShareInbox`), and `ShareInboxSender` sends it when the app opens or iOS wakes it. Files for another account stay there.
- **Accounts** (`DrimeConnection.signIn`): same `users/me` id → everything is kept, the access token leaves the Keychain last. Another
  account → refused, "Disconnect first". That path never calls `logout` or `Ledger.reset`.
- **Disconnect** revokes the refresh token (kept as `oauth-revocation` until Drime heard it). Drime then ends the sign-in on all
  devices of that account that use this app. After a refused sign-in only the new access token is revoked, for that reason.
- Check: `scripts/check-oauth.swift` (fake server; on a Mac also the real listener).
- Check on a device: the whole sign-in, also with a password manager and with Safari's "Not Secure Connection Warning" on; a night
  of background uploads; sharing from another app after an hour; a video paused for over an hour; Disconnect.

## 22 Dec 2026: The Worker and the website

- **One-tap setup** (`App/MCP/Cloudflare.swift`, `AgentCloudflare`, `AgentServerPage`, `App/Login/CloudflareSignIn`; rules in docs/mcp-format.md, 8a): the app uploads
  `Resources/agent-server.js` into the user's account. **After every change in `worker/src` or `wrangler.jsonc`: `npm run app-bundle` there and commit the file**; CI and check-mcp refuse a stale one.
  Never weaken: the access to Cloudflare stays in memory and is never in a text or a log; no Worker without our tag is overwritten or removed; a migration already applied is never sent again.
- **"Set Up with Cloudflare" needs an OAuth client.** Until `AgentConfig.cloudflareClientID` is set, the page offers the token way only. Cloudflare dashboard → Manage Account → OAuth clients → Create client:
  name `Fotos`; response type `code`; grant type `authorization_code`; token authentication method `none`; scope `workers-scripts.admin`; redirect URLs
  `http://127.0.0.1:52741/oauth/callback`, `http://127.0.0.1:52742/oauth/callback`, `http://127.0.0.1:52743/oauth/callback` (exactly these: `Cloudflare.ports`). A new client works only for members
  of the account it was made in. For everybody it must be made public, which needs a logo, a website and a TXT record on that website's domain (not possible with github.io) and cannot be undone.
  The TXT records for it are in the zone `fotos.cc.cd`.
- `OAuthSheet` is the sign-in sheet for Drime, for Cloudflare and for the server's own access to Drime.
- **The server's own sign-in at Drime** (docs/mcp-format.md, 7): a second Drime client, `AgentConfig.registeredDrimeServerClientID` = `foto_86a06ef1c60a99d5`. Registered as "Fotos AI Assistants",
  desktop or mobile app (no secret), redirect `http://127.0.0.1/oauth/callback`, reach "The whole Drive" (originals lie outside the app's folder), scope `files.write` only. Empty = only a pasted token is
  offered. Debug builds take `DRIME_SERVER_OAUTH_CLIENT_ID`. Drime's limit of 25 people before its review counts for this client too; pasting a token has none.
  **Never use the app's own client for it**: Drime ends everything a client holds for a user when a refresh token comes twice, and that would sign the phone out.
  App: `ServerSignIn` (asks, does not redeem), `AgentConsent` (rules), `AgentCenter.attach/allowServer/keepSignIn`. Worker: `Connection.access` is the only place that renews.
- One Drime user, two servers or two iPhones with this client: ending one sign-in ends the other's, too. The other one then shows "Allow Again".
- To try with real accounts: the button in the setup, by hand and on a server connected with a token; another Drime account (text, then again with the right one); an assistant after more than an hour, and a
  download link made before that; "Disconnect" and "Remove Server" (is it gone under Devices & apps, and is the phone still signed in?); ending it in Drime → the notice and "Allow Again"; "Update Server"
  from the version before, with its pasted token.
- **A new `workers.dev` address reaches Cloudflare's places one after the other**: after a first good answer the next question can still get a 404 that is not ours. `AgentWorker.unheard` tells
  the two apart (our refusals carry a code); such answers are asked again (`Cloudflare.pauses`, `lagging`, `AgentWorker.reached`). The owner's first set-up failed on this on 22 Dec 2026, "try again" worked.
- Not looked at closely on a real account: does `GET /accounts` answer with only this permission (else add `account-settings.read` / `account_settings` read),
  the redirect addresses with a port, how "no workers.dev subdomain yet" is answered, how long a new address takes.
- **`worker/`**: the server for the user's own Cloudflare account, TypeScript, no runtime dependency, made for the free plan. "Deploy to Cloudflare" copies **only this folder**,
  as it is on `main`, into the user's GitHub and Cloudflare accounts: so it must stay complete in itself, and a push to `main` changes what new users get (not what others have).
- `src/index.ts` only routes, limits and streams files (10 ms of CPU). `connection.ts` is the one Durable Object: keys, encrypted access to Drime, renewal, links, limits. `catalog.ts` reads
  the files in Drime and lays queued changes over them; `tools.ts` has the tools, `mcp.ts` the protocol. Limits that shape it: 50 outgoing requests per call (a download costs two), 128 MB.
- **Never weaken**: the Drime token goes to `app.drime.cloud` only, never to the address it redirects to; errors for agents are `Problem`s, anything else becomes one plain sentence;
  nothing is logged; tokens and links are only stored encrypted with the key that opens them. `Connection`'s tables: only additive changes, `migrations` in `wrangler.jsonc` never edited.
- The tool list is a copy: change `Resources/agent-tools.json`, then copy it to `worker/src/`. `test/fixture` comes from the app's exporter
  (`check-mcp export worker/test/fixture`); `smoke.yml` fails when it is out of date, `worker.yml` runs the Worker's tests. Neither deploys.
- Not tried: a real Cloudflare account, the deploy page, a real Drime (paging, `Range` at its storage, trashed files).
- **Website:** `https://fotos.saurabhbansal.dev`, in the owner's private repository `fotos-website` (a Cloudflare Worker `fotos-site` with static pages). It
  holds the download (`/download/Fotos.ipa`, passed on from the newest release) and `source.json` for signer apps, written by `src/release.py` – **run it after every release**.
  The first address, `fotos.cc.cd`, forwards there with all its pages; its DNS is at Cloudflare and the name is renewed yearly at DNSHE. The pictures in `docs/images` come from the website.
- **Live Photo clips without their photo** (`ClipCheck`, `ClipsPage`): movies only in Drime that Apple marked as the motion of a Live Photo, with no photo to pair them with
  (left over from shared albums, for example). They are neither in the library nor under Videos, but on Backup & Offline → Drime → Live Photo Clips, where they can be deleted or shown as videos again.
  The answer per file is kept in `ItemExtra.motion`; no answer from Drime is never taken as a "no". Nothing is deleted on its own.

## 23 Dec 2026: Background work, status, notifications, status widget (`LongWork`, `WorkStatus`, `BackgroundPage`)

- **One place says what the app is doing:** `WorkStatus.current` reads the jobs themselves (hiding, backup, freeing, uploads
  at iOS, checking, previews, analysis). Shown under "Library" (important ones at once and while scrolling; the others after
  a second and only in place of the item count; a tap opens Backup & Offline), in the Live Activity and on the widget.
  `lockTitle`: where others can read it, nothing says that photos are being *hidden*; never names or pictures.
- **Leaving the app:** `LongWork.begin(items)` (≥ 10 items, app in front, switch "Continue in Background") submits a
  `BGContinuedProcessingTask` (iOS 26); iOS shows it as a Live Activity with progress and Stop. While `granted`, uploads run as
  with the app open (`LongWork.inFrontOrGranted`). Its identifier must begin with the *installed* bundle ID, which SideStore
  and AltStore change: `LongWork.taskID` is made at run time, `BGTaskSchedulerPermittedIdentifiers` holds
  `org.homeroll.drime.*`. Not permitted or not taken → never submitted / no crash, and the app shows its own Live Activity
  (`WorkAttributes`, `Widget/StatusWidgets.swift`), which turns to "Open the app to continue" when iOS stops the app.
  The simulator always goes this second way. **Not seen on a real iPhone yet**: Background Activity says "iOS Lets
  Backups Continue: Yes / No" after the first try.
- Hiding: Drime is asked and photos are proven in the background, the removal itself needs iOS' question, i.e. the app in
  front → notification "N Photos Need Your OK".
- **Notifications** (`Notices`, off until switched on): backup finished with the app closed, photos need an OK, Drime full,
  and after two days with ≥ 10 photos still waiting. All removed when the app opens.
- `BackgroundHistory` (UserDefaults `backup.history`, last 40): every wake-up and what it saved, listed in Background Activity.
- Status widget `backup` (Home and Lock Screen): `BackupGlance`, `backup.json` in the app group (not in the folder `widget`,
  which `WidgetFeeder` clears).
- **Not used:** PhotoKit's background upload extension (iOS 26.1+). It sends the bare file to one fixed host and wants the
  resumable-upload protocol there; Drime takes uploads through one-time storage addresses plus a second call to register them.
- New UserDefaults keys: `backup.continue`, `backup.continueWorks`, `backup.notify`, `backup.notifiedProblem`,
  `backup.savedAway`, `backup.history`.

## 26 Dec 2026: The check for new photos goes on after leaving the app

- Before: only a backup of 10 or more items that had already begun uploading asked iOS for more time. A check still running (the list from Drime alone
  can take two minutes) or a small backup was cut off about 30 s after leaving, and photos taken meanwhile were not noticed.
- `LongWork.carryOn()` asks for the continued processing task when a run is still going after 3 s, and once more when the app is being left
  (scene no longer active, not yet in the background: iOS takes it only then). The backup that follows the check runs under the same task.
  A check that ends sooner asks for nothing. Without iOS' consent it is the ~30 s as before, and no Live Activity of the app's own for a mere check (`quiet`).
- `LibraryWatcher` also listens while the app works on after being left: a photo taken then joins the run.
- Limits: iOS decides, may end it at any time, and shows its Live Activity; nothing runs once the work is done (then only the wake-ups iOS picks);
  swiping the app away ends everything. **Not seen on a real iPhone yet** (the simulator has no continued processing): Recent Activity must say "Continued After Leaving".

## 23 Dec 2026: Browse only (backup off, e.g. on an iPad)

- `BackupEngine.browse()`: with the backup off, Drime is still listed (app opened, every 15 minutes at most, same Wi-Fi rule),
  so the other device's photos show. Nothing is uploaded. Without access to Photos the library holds only Drime's photos.
- The first-start sheet offers "Just Browse My Drime Photos"; connecting later under Backup & Offline shows that sheet
  instead of switching the backup on. Not seen on a real iPad yet.

## 23 Dec 2026: Assistants can check a person's group

- Tool `review_person` (docs/mcp-format.md, 3 and 5.2): looks inside a group, photos that do not fit, photos missing from it, people who may be the same. Numbers only, no vectors.
  Made by `App/Intelligence/PeopleFit.swift` (checked by `peopleFitChecks` in `VisionCheck`), turned into `AgentFit` in `AgentAdapter.fits` (kept until faces, groups or visible photos change).
  The in-app server answers from the snapshot, the Worker from `agent-fits-v1-…` in Drime. The user's own server needs "Update Server" once for the new tool.
- It changes nothing by itself; the assistant then uses `remove_from_person`, `add_to_person` (with `from_person`) and `merge_people`, each with Undo in the app.

## 23 Dec 2026: Assistants organise people, undo for everything applied

- Tools `create_person`, `add_to_person`, `remove_from_person`, `merge_people`, `hide_person`, search filter `unknown_faces`, up to 1000 items in a call (docs/mcp-format.md, 3 and 6.2).
  The face logic is `App/Intelligence/PeopleEdits.swift`, checked by `VisionCheck` (`peopleEditsChecks`); `AgentApply` only knows results, so `check-mcp` runs without it.
- Undo of people: before each change `PeopleEdits.Undo` is written to `Application Support/Drime/agent/people/<id>.json` (at most 1000 files), the undo operation only holds the ID.
  A face or a person changed since is left alone. An album made by an assistant is removed only while name and members are its own; iOS asks.
- **After this update a server in the user's own Cloudflare account needs "Update Server"** to know the new tools.

## 23 Dec 2026: After the test of beta 2

- **Names of stored previews** (`OfflineStore.name`) take the version from the catalog (`CatalogItem.token`), never only from
  `ImageCache.hash`: that one is filled by what the library shows, so after a start it knows no hidden photo. Up to 2.1.0 (5)
  every preview of a hidden, freed photo was dropped without a word, and none of them could leave Photos ("Photos didn't
  deliver a picture"). `HideTrouble.save` now says when storing fails. `FreeUp.keepPreviews` is the only place that makes them.
  Test: `HiddenSelfTest.freedBefore` (`ImageCache.forgetShown` stands for a restart).
- **Hiding many** (`PrivateHide`): five photos are checked at once and every check has an end (Drime 240 s, reading back from iCloud 90 s without progress). What gave no answer is tried last
  next time (UserDefaults `hidden.slow`). `FreeUp.prove` tells "not there" from "no answer". Proven photos go straight to iOS' question.
  Before, `waitsForConnectivity` with URLSession's resource limit let one request wait for a day.
- **Grey buttons after Face ID** came from `.privacySensitive()`: iOS redacts such views while the app is inactive, as it is during Face ID. Do not put it on views behind the lock again.
- **Texts:** catalog keys must not have positions (`%1$lld`): iOS asks for `%lld … %@`, finds nothing and showed the German source text. `check-english.py` refuses them.
- **Autoplay** also decides in the viewer (videos, the short motion of Live Photos). **HDR** (`HDRPhoto`, `scripts/check-hdr.swift` on macOS; the simulator never applies gain maps): an "HDR" mark in the info panel says that the original with its brightness is shown; only originals have it, not previews from Drime.
- Drime's page is called Account; Advanced and Help are gone, Share Performance Log is its last button. Shared albums can be deleted from Collections and the list, too.

## 23 Dec 2026: After the test of beta 3

- **Why hiding stood still** ("Moving 3 …", 220 or 640 before): iOS' question for a part came only when *every* photo of it was checked, so the few slowest kept all others in Photos,
  and closing the app meanwhile started the wait again. Measured with the owner's account (counts only): Drime confirms a photo in 0.6 s, no refusals, limit 10 000 requests;
  but it reads the whole file: 35–90 s for 0.8–4.5 GB, and **from about 5 GB on its server gives up after 120 s (504), every time**. Such a video could never leave. Listing the library (asked for before every larger hide, with the bar at 0) took 133 s.
- Now: no listing. First round 45 s per photo, then iOS' question for all that are ready. Second round for the rest: as long as something moves (`HideWatch.moves`). Whatever fails is left alone for 6 h (`hidden.slowAt`) unless somebody taps Try Again. After ten in a row that lead nowhere the rest is not tried.
- **Very large videos**: when Drime gives up on a file of 1 GB or more, Hide reads it back from Drime in pieces (`DrimeAPI.readBack`, not on mobile data) and compares it itself
  (`FreeUp.confirmed`); that proof is kept, later its entry and SHA-256 in Drime's list are enough. Free Up Space does not do this: such a video stays on the iPhone.
- **What is asked before an original leaves Photos**: once per photo that Drime's copy has the same content (`verify-integrity`; the SHA-256 in Drime's list is only what the uploader said).
  After that only whether the file is still there (`FreeUp.holds`: entry and SHA-256 in Drime's list, and Drime's trash). The iPhone's file is not read again when this app sent it (`BackupRecord.sent`).
- Files are hashed as PhotoKit hands them out (`BackupEngine.read`): no copy on the disk (a 14 GB video did not fit twice), and a request that takes too long is really cancelled.
- **Share Performance Log** has a line every 30 s without progress (what it waits for) and the reasons at the end (`hide: …`), without names.

## 24 Dec 2026: Save to Device, editor and stress tests (beta 6)

- **Save to Device** (`App/Backup/SaveToDevice.swift`): the original of an item that is only in Drime goes back into Photos and takes the place of its compressed copy (iOS asks before that copy is deleted; after "Don't Allow" it stays, still known as a copy). It stays the same item here, nothing is uploaded again. `BackupRecord.kept` (optional) says when it was saved.
  Free Up Space and Optimize Storage leave it alone for `SaveToDevice.rest` (7 days after saving or the last edit), then offer it like any other. An edit made in Apple Photos is noticed and backed up as usual, the unedited original stays in Drime. Hidden items are left out: in Photos everybody would see them. **Remove from Device** backs up an edit first, then frees the original again.
- **Editor**: `EditModel` (state, undo, preview) and `EditorStage`/`CropCanvas` (picture, frame) are apart from the controls (`EditorView`, `EditTools`). The crop frame is only there on the Crop page (`idle` elsewhere). Marks of Clean Up stay until the cleaned picture is drawn (`drawn()`).
- **Stress tests** (`UITests/StressTests.swift`, in `smoke.yml`): `StressReport` divides every freeze of the main thread into its own time (`busy` + `waited` for locks and other processes), `disk` (the simulator's own files being read in) and time in which the overloaded Mac gave it no processor; only its own time counts against the limit of 4 s.
  `hangs.txt` of the artifact holds the main thread's stack of long ones. Do not start `sample` on the Mac meanwhile: it took a minute each time and made the Mac slower.
- **Not on the main thread**, found that way: `Activity.request` and `ActivityAuthorizationInfo` (`LongWork.show`), the widget's file and reload (`WorkStatus.publish`), the group's folder (`AppGroup.container`, asked for once). Each waits for another process.
- A picture that is cut off by `clipped`/`clipShape` still takes taps outside its tile: `AssetThumb` and `PersonThumb` switch that off for the image.
- A stall inside iOS' own keyboard queue, or while the share sheet asks iCloud Drive, is written down but not counted (`waitsForIOS`).

## 24 Dec 2026: iOS 27 (`docs/ios27.md`)

- **Built with Xcode 27** (runner `xcode-27`), runs from iOS 26 on. New interfaces sit behind `#if canImport(MediaIntelligence)` (the iOS 27 SDK is there)
  and `if #available(iOS 27, *)`; the smoke and stress tests still build with Xcode 26 and so test the way iOS 26 takes.
- **People** (`ApplePeople`, `AppleGroups`, `FaceStore.usesApple`): on iOS 27 Media Intelligence finds the faces and groups them. `AppleGroups.assign` only decides which group is which
  person from before; faces placed by hand never move. Groups of one photo are shown too: the owner wants to see the raw result. Assistants get people from 3 photos on.
  In this mode people are neither read from nor written to Drime, and Contacts don't name them: **a name given on iOS 27 is lost with a reinstall** (open item).
  Media Intelligence does not work in a simulator; only `scripts/check-people-groups.swift` tests the rules.
- **Captions** (`PhotosCaptions`): `ItemExtra.captionInPhotos` is what both sides had when they last agreed; `CaptionMerge` decides. The newer change in Photos wins, a caption written here is
  never lost to an empty one there. Looked through with the app opened, at most every ten minutes.
- **At night on the processor** (`Processors`): iOS 27 refuses the Neural Engine in the background; its entitlement is not given to sideloaded apps.
- **Not tried on a device yet:** all of the above.

## 24 Dec 2026: After the test of beta 7 (for beta 8)

- **Large videos said nothing while they were hidden.** Progress, the line under Library and the Live Activity began only from 20 items on. Now (`PrivateHide.Progress`):
  Try Again shows the card at once, everything else after 3 s; the last three items appear with what is being done (`HideTrouble.doing`) and how far it is; `fraction` never goes back.
  After 8 s iOS is asked to let it go on in the background, also for one item. At the end the card says how it went (`Progress.result`).
  Try Again while an automatic run was on its way (which leaves out what failed in the last 6 h) was swallowed: it is a run of its own now. A run cut off by leaving the app goes on at the next start, not 6 h later.
- **Live Activity with an error**: iOS ends a continued processing task whose progress stands still, and shows that as failed. Drime needs up to two minutes for one large video, so the
  progress now always creeps on (each job gives up by itself after `idleLimit`), and when iOS takes the time back it says "Paused".
- **Very large files are compared by the storage's checksum** (`StoredSum`, `DrimeAPI.storedTag`, `FreeUp.compared`): the ETag of Drime's storage is the MD5 of the file, or of the parts' MD5s.
  Made again from the original in Photos, it proves the copy without Drime's server (which gives up from about 5 GB on) and without loading GBs back. Checked in `LiveCheck`. Reading back stays as the last way, for Hide only.
  Free Up Space uses it, too: videos above 5 GB can leave the iPhone now.
- **Hidden and Recently Deleted lock when their page is left** (`LockGate`), not only when the app is. A Face ID question still open then is withdrawn. A photo, slideshow or sheet above the page does not count as leaving.
- **Shorter settings** (asked for by the owner): no page for previews, one row for the AI key, Appearance as one row, no counters nobody can act on. `ai.quality` is chosen in the editor only.
- **AI key page**: a row that disappears together with its focused text field leaves the keyboard's space empty. The key's row now only changes inside, after the keyboard has gone (`HR_TEST_AI=key` tests it).
- **Hidden photos and People**: hidden photos are taken out of Apple's face data and counted nowhere, but who is in them stays in `faces-apple.sqlite`. Unhidden, the photo is looked at again and its faces go back to the same people, names and corrections included (`FaceStore.forget(faces: false)`, matched by place in `put`).
- **Two groups for the same person** (iOS 27): `DetectedFace.apple`, Apple's name of a face, was missing from the `CodingKeys` and so gone after every restart. Photos added later no longer met the
  older ones in `AppleGroups.assign` and became somebody new. It is stored now; `FaceStore.nameFaces` finds the names of the older faces again by their place, once (`analysis.appleNames`), and what
  belongs together joins (`AppleGroups.keepNames`: a name is never lost, two different names stay two people). A group merged by hand stays merged however much it grows.
- **Thumbnails without the face**: Apple documents face boxes from the top left. Whether an iOS version does so is measured on the owner's photos: `settleBoxes` compares some boxes with Vision's
  (`FaceBoxes`, at least 6 clear votes, 80 %) per iOS version (`analysis.appleBoxes`) and turns them if needed (`fromTop`). Not confirmed on a device yet; the log says "face boxes count from the …".
- **Own look at a few faces of everybody** (`lookAtPeople`, iOS 27): four per person, 400 photos a day on battery. Gives the thumbnail a face that Vision sees too, and a vector of this app's model
  to compare groups. It never changes Apple's grouping; it feeds "Review More Photos", "Merge with Person" and the assistants' scores.
- **Review More Photos** is a grid: groups and single faces that may be this person (`PeopleSuggestions.review`). Tapped ones join; "None of These" is remembered (`PersonRecord.notPeople`).
- **Albums**: Drime's folders are not listed in Personal (asked for twice by the owner; they are reached by pinning Folders). No line under the last row (`LinedRows`).
- **Segmented glass**: never `.glassEffect(.regular.interactive())` on a system control, it takes some of its taps.
- **Two bars at the bottom of the Library**: `RootView.folded` no longer depends on selecting or the tab. Coming back it was false for one update, iOS showed its tab bar and left it there.
- **Storage in Drime** (`DrimeSpaceBar`): one bar like iPhone Storage, photos in colour, everything else in Drime grey, out of the plan. Drime's `available` (`user/space-usage`) is the size
  of the plan, not what is free (checked in `LiveCheck`): added to `used` it showed a plan that was too large, and told assistants and album sharing too much free space. Sizes here count 1 TB as 1024 GB, as Drime does.
- **Clean Up on the iPhone** (`CleanModel`, `scripts/inpaint-model.py`): LaMa (big-lama, Apache-2.0) as a Core ML model of 52 MB, 512 × 512, Fourier steps as matrix products so that the GPU runs them.
  Used without a key, and chosen in the menu next to Fast and High Quality (`ai.here`). Marks that lie apart are filled one after the other (`CleanStroke.groups`), each with its surroundings at up to 512 pixels:
  sharp for small things, softer for very large ones. It removes; it cannot make what is described. First and last layers stay in 16 bits, else the colours shift. The build step compares it with the original network.
- **Overloaded services** (503, asked for by the owner): `AIEdit.step` asks again after a moment, then the next model of `AIService.models`; a wrong key or a refusal ends at once. The marks stay, and "Use On Device" is offered.
- **Suggestions** (`MagicBrush.distractions`): people far behind the main one or cut off at the side, small things that stand out. Drawn by `GlowLayer`; a tap marks one. A guess, nothing is removed by itself.
- **Brush**: what a rough stroke mostly covers is taken as a whole (`MagicBrush.fit`); only the part of the photo on screen is looked at, so zooming in finds small things. A short stroke on something large stays a stroke.
- **Portrait and Live pages** laid out after Apple's pictures of the editor (measured there, sizes in the code): tabs in Photos' order; the tab's name is a yellow switch (`tag`); Portrait has its two pages top left
  (`LightWheel`, `ApertureDial` with a dot over the camera's own aperture, `DepthMaps.aperture`), the focus frame stays; Live has the sound button and the frame viewer (`LivePane`). A frame is only looked at (`EditSession.peek`)
  until "Make Key Photo". With another key photo it stays a Live Photo (`PhotoEdits.saveLive(key:)`: that frame is returned for the `.photo` frame). Not possible with PhotoKit: trimming the motion, so there are no yellow handles.
  `HR_EDIT_SAMPLE=1` gives any photo depth and motion in tests. Saving a real Live Photo with a new key photo has not been tried on a device yet.

## 25 Dec 2026: iPad and iPhone Duo

- **One codebase for iPhone, iPad and iPhone Duo** (owner's rule): no separate targets or copies of a page. A bug found on one of them is looked for on the others too.
- **What decides**: size classes and the window (`AppWindow`), never the screen, an orientation or a layout per pose. `AppModel.sidebar` = regular width on an iPad; `AppModel.barsAtSide` =
  iOS 27.1 puts the bars at the side (`toolbarVerticalEdge`); either one = `freeScale`: the system's bars stay on screen and Years · Months · All is a control of its own (`FreeScale`). Everywhere else
  the Library keeps its folding bar (`LibraryScaleBar`) and its own header.
- **Sidebar** (`App/Collections/Sidebar.swift`): sections of the `TabView` placed `.sidebarOnly`. The selection remembers place and ID, not the title. A window that becomes narrow carries the open page on into Collections.
  `CollectionsFeed` fills the one `CollectionsModel`; with a sidebar the root view runs it, otherwise Collections.
- **Library** sits in a `NavigationStack` for the system's bar; on other iPhones that bar is hidden. The grid keeps clear of sidebar and side bars, its tile rects are window coordinates.
- **Another width means other columns**: `GridCollectionView.stood` remembers the photo in the middle (or the end) and goes back to it.
- **Viewer**: iPad windows from 700 pt: all buttons in the top bar (`wideBar`), the info is a card over the photo (`InfoGeometry(card:)`), as in Photos on iPad. An open iPhone Duo in landscape: the info stands beside the photo (`InfoGeometry(beside:)`). Swiping goes on in both.
- **Sizes of self-drawn bars**: `BarSize`, measured on Photos (iOS 26): 44 pt at the top, 48 pt at the bottom, 28 pt from the edges, symbols 21/22 pt medium. `.buttonStyle(.glass)` adds 7 pt around its label and 5 pt of empty room beside a circle. Typed captions are saved before the photo changes.
- **Texts**: "iPhone" reads "iPad" there through the string catalog (`scripts/ipad-words.py`; run it after adding such a text, the smoke test checks it).
- **Not seen on a real iPad or iPhone Duo yet.** Pictures of every page in every pose: branch `claude/test-devices` (never merged).

## 25 Dec 2026: Search for serious bugs (backup, hide, free up, viewer, editor, analysis, assistants)

- **Live Photos in halves**: a record counts as backed up only with picture and motion in Drime; missing motions are sent later. A file in Drime's trash is no backup.
- **Background time**: the next run is asked for first; photos and short videos go first (`BackupRules.forShortTime`); analysis ends when iOS says so. The copy of the analysis in Drime is written at most once a day or after 100 photos.
- **Photos never answers for ever**: `PhotosAnswer` / `OneAnswer` with a time limit; `MediaSource.write` can be cancelled and notices a standstill.
- **Free Up Space** asks iOS in parts (`FreeUp.part`), so that a nearly full iPhone and a "Don't Allow" cost only one part.
- **Editor**: Done without a change takes back only what this app had set; an edit made in Apple's Photos stays.
- Looked at and left: resuming multipart uploads after a wake-up, reading the ledger off the main thread at launch.

## 26 Dec 2026: Towns and countries (`PlaceNames`, `Resources/places.bin`)

- `city` and `country` were empty since the move away from Immich, whose server filled them in. So Trips, trip and city memories, places in Search and
  the town above a photo never showed. `PhotoIndex` fills them in with every build from the coordinates; nothing is stored in the ledger.
- **On the iPhone, not with Apple's geocoder**: that one is sent every location and stops apps that ask much (Apple names no number; developers report 50 a minute). The list is GeoNames' towns from
  5 000 people on (64 813, 1.5 MB, CC BY 4.0: keep the credit in the README), made by `scripts/places.py`. The town whose edge is nearest wins, up to 40 km; up to 200 km the country only.
  The country is that town's, so near a border it can be the neighbour's (1.8 % of 12 000 villages tried that are not in the list).
- **Trips** (`TripRules`, `scripts/check-trips.swift`), the owner's rule: also in the home country, but not around home, judged by how often photos are taken
  there and by distance, not by city or state (Chandigarh, Panchkula and Mohali are home; Amritsar is a trip). Home = most days with photos, plus 40 km; a second
  home needs photos in 6 months and a fifth of the days. Named after the town at home, the country abroad.
- Photos that are only in Drime and were never freed by this app have no coordinates, so no place.
- Assistants do not get these names; locations have their own switch there.
- **Checks**: `scripts/check-places.swift`; the smoke test seeds a day in Rome (`scripts/place-photos.swift`).

## 26 Dec 2026: "Sync to Drime" for iCloud Shared Albums (`AlbumSync`, `AlbumSyncPage`, `AlbumSyncRules`)

- **What it is**: in the menu of an album made in Apple's Photos. The review selects everything the first time; what is left out is remembered.
  All in Drime → "Unsync" instead. Everything selected → new photos follow by themselves; otherwise a notification offers them once.
- **Not without the iPhone**: PhotoKit gives apps no address of a shared photo, and Drime takes no address to fetch from. Each file
  is a temporary one, removed after its upload; nothing is kept as a preview or added to the library.
- **Where**: `Synced Albums/<album>` in the app's folder, outside "Camera uploads". `fotos-album-sync.json` in each folder carries the choices
  (a reinstall and other devices read it). On the iPhone: `album-sync.json`.
- **Never a backup**: `SharedAlbums.holds` also asks `AlbumSync.holds`, else Unsync could take a photo's only "backup" with it. Do not remove it.
- **Nothing is removed because it is missing in iCloud** (deleted, left, Shared Albums switched off). Such photos show from Drime
  (`catalog`), in their album or one of its name. Only the review and Unsync remove copies, to Drime's trash. A folder
  deleted in Drime ends that album's sync.
- **New identifiers** (another iPhone, Shared Albums off and on): photos are found again by name and capture time.
- **When**: with the app open, for as long as iOS allows after that (`LongWork`), in the short refreshes and at night, by the rules of the backup
  for Wi-Fi, charging and pause, also with the backup off.
- **Checks**: `scripts/check-album-sync.swift` and a made-up album in the smoke test. **Not yet tried with a real Shared Album.**

## 26 Dec 2026: "Restore Originals" (issue 82; `RestoreOriginals`, `RestoreRules`, `RestorePage`)

- **What it is**: the way out of the app, or to a new phone. In the menu under the profile picture; a notice has to be accepted. Decided by the
  owner: photos removed from this iPhone by default, other devices on request, Shared Albums only when they were synced and are gone from iCloud
  (ticked by default), 10 GB stay free (5 at least), Wi-Fi and charger as in the backup, nothing is deleted in Drime.
- **One photo's way back** is that of Save to Device (`PrivateHide.bring`). An original counts when the file from Drime had the right checksum and Photos
  hands out the same bytes. Bursts and Apple's Hidden album can't be compared; there iOS' word counts.
- **Small copies** can't leave one by one, because iOS asks each time. They are collected (`restore.json`) and the owner removes all that are ready with a button,
  as often as they like, also while the restore runs (the owner's decision). They land in Apple's Recently Deleted, which no app can empty: the page says so, because only that frees the space.
  A small copy edited in Photos stays.
- **Hidden photos** are made hidden in the same step. A locked Hidden album is out of reach of apps, so `restore.json` remembers them: they would
  come again with every restore, and Hide would take them out again. While it is locked they are in no album of this app (the notice says so).
- **While it is active** (paused, too) nothing leaves Photos: Free Up Space, Optimize, Hide's removal and `StandIn.migrate` check `active`. Backup, album sync,
  previews and analysis rest only while it `running`. Optimize Storage is turned off at the start.
- **What is left** is read from the library each time. Too large for the space: skipped, and the restore stays open. Failed: shown as such, never as finished.
- **Remade albums** get no ledger record: the copy in `Synced Albums` is never a backup. Their photos are backed up like new ones.
- **Checks**: `scripts/check-restore.swift`, two steps in `HiddenSelfTest`, the page in the smoke test. **Not yet tried on a real iPhone**, nor with a
  locked Hidden album or iCloud Photos. Try it with a few photos first.

## Backup folder (26 Dec 2026, `App/Backup/BackupPlace.swift`, `FolderPicker.swift`, `App/Drime/BackupLocation.swift`)

- **Where**: `Camera uploads/<device>` as before, or any folder chosen in Backup or before the first backup (level by level, or a typed path).
  A device folder in "Camera uploads" is still `backup.deviceFolder`; anything else is kept by Drime's ID (`backup.location`), so renaming or moving it is
  harmless. Deleted: the backup stops and says so, nothing goes elsewhere. Not offered: the app's own folder, folders of other people, the top of the Drive.
- **Sorting** (`backup.folders`): by album (as before), by month (`2026/09`, Drime's "Organize by month") or none, for new files only. A first
  backup into a folder with year folders goes on by month.
- **Listing**: "Camera uploads" and every folder ever used, any depth and layout. The list is also in Drime (`drime-photos-folders.json`) for other devices and
  reinstalls. A device with an older version lists "Camera uploads" only. The hidden list stays in "Camera uploads". `CloudItem.folder` is a path from the top of the Drive for files elsewhere.
- **Workspaces**: the folder can be in another workspace (`BackupLocation.workspace`). `DrimeAPI.workspaces` holds the personal one and all with a backup folder; the search by
  content and the trash go through each (Free Up Space relies on that). Without a choice everything stays in the personal one. The list needs the scope `workspaces.read`, part of
  every sign-in; it has to be ticked for the app at Drime (Developers → Permissions). Until then Drime answers `invalid_scope` and the sign-in goes on without it (`DrimeOAuth.attempts`).
  Who signed in before gets a button in the picker to sign in once more. Access tokens can
  read it already. Other members see what is in a workspace; the picker asks. In Recently Deleted, only files from backup folders show from there. The hidden list, analysis and shared albums stay personal.
- **Restore Originals** counts the folder chosen now as this iPhone's; other chosen folders are listed under their path like other devices (`RestoreRules.device`).
- Tests: `scripts/check-location.swift`, `HiddenSelfTest.otherFolder`.

## 26 Dec 2026: Empty Library on the first start

- **Seen**: in the saved logs of 117 first starts on test Macs, 25 waited 0.6 s to over a minute for their first photos after "Allow"; two were still
  empty when the test ended. In the 23 that recovered, the first month was asked for only once a second "index built" had appeared.
- **Why**: Photos reports a change about a second after access was given, which starts a second build of `PhotoIndex`. Every request waited for it
  (`settled()`), although the first build was done and had the photos.
- **Now**: a month nothing is shown of, and the month list while it is empty, are answered from the finished build (`answersNow`, `atOnce`). Not when
  something was hidden, deleted or disconnected since that build (`Ledger.takenAway`): then it waits as before, so nothing taken away comes back.
  The next build corrects the rest (`version`). Everything else still waits for fresh data.
- **Open**: why the second build is slow at times (seen on overloaded Macs). The log line "index built" now ends with the seconds it took.
- **Check**: `WorkTests.testPhotosWhileTheLibraryIsReadAgain` (`HR_SLOW_INDEX`: the second build takes two minutes).

## 26 Dec 2026: Duplicates (`Duplicates`, `DuplicateRules` in `CatalogRules.swift`)

- The page was always empty: `ImmichClient.duplicates()` returned `[]` since the app has no Immich server.
- **What counts**: photos and videos in Photos that are the same file to the last byte, by the backup's SHA-256 or by reading them (only those of the same shape,
  second and sizes). Not pictures that only look alike: Merge deletes, and a series is no duplicate. The app's own "Duplicate" writes a new file, so it is not one either.
- **Merge** reads every file again, gives the kept copy the albums, captions, favorite and place of the others, then `Actions.delete`: iOS asks, Recently Deleted keeps them.
  A file in Drime that the kept copy needs stays. A copy with versions of its own in Drime is not offered.
- **Checks**: `scripts/check-catalog.swift`, `UITests/DuplicatesTests.swift` (`HR_TEST_DUPLICATES=1` adds two copies). Not seen on a real iPhone yet.

## 26 Dec 2026: Exclude an album from All Photos (`LeftOut`, `ExcludedAlbums`)

- A tick in the menu of every own album ("…" and holding it). Its photos leave the Library tab (All, Months, Years, its filters and the item count) and what
  the app picks by itself: memories (not those somebody made), "On This Day" notifications, Featured, Recent Days, widgets. They stay in their albums, search,
  Favorites, People, Map, Trips, categories, the photo picker and the backup. Nothing is hidden or moved, Apple's Photos still shows them.
- **One excluded album is enough**, whatever other albums a photo is in. The members are those of the album's page (`Albums.members`), freed ones included; a deleted album
  leaves nothing out. The Android app follows the same rules.
- **How**: `PhotoIndex.leftOut`, found with every build and right after a tap (`findLeftOut`). `TimelineStore` still loads everything (`buckets`, `allLoaded`); the Library uses
  `shownBuckets`, `shownLoaded`, `gridCells`, `days`. **A new screen of the Library has to use those**, everything else `allLoaded`.
- **Kept** in UserDefaults on this device: `album.excluded` (album IDs) and `album.excluded.months` (numbers for the first frame). Not passed on to other devices: album IDs differ there.
- **Checks**: `scripts/check-collections.swift`, `UITests/ExcludedAlbumTests.swift` (`HR_TEST_EXCLUDED=1` makes an album of three photos). Not seen on a real iPhone yet.

## 26 Dec 2026: Screen Recordings was always empty (issue 96)

- Photos tells for videos on the iPhone (`.videoScreenRecording`); freed ones keep it in their snapshot (`screenRecording`); those freed
  earlier and those only in Drime are known by iOS' file names (`CatalogRules.isScreenRecording`). Tags are made anew with every build of
  the index, so recordings already backed up appear at the first start.
- **ProRes and Imports** (`FileMarks`, `FileMarkRules`): Apple gives apps neither a subtype nor a smart album, so each file is looked into
  once: the codec of a video, the camera's maker of a photo or video. On the iPhone without downloads, otherwise a few kilobytes from Drime on
  Wi-Fi with the app open, one a second. The answers are in `file-marks.json`.
- **Imports means "not shot with an iPhone or iPad"** (the owner's rule), not Apple's own list: another maker's camera or phone, or a file that names
  no camera (WhatsApp, the web, scans). Screenshots and screen recordings stay out. A photo from another iPhone is not recognised, and an
  iPhone photo that lost its camera data on the way counts.
- **Checks**: `scripts/check-file-marks.swift`, on files Apple's own writers make. Not yet seen with a real ProRes video.
