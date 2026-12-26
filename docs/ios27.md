# What iOS 27 offers this app

Read from Apple's documentation (every page of PhotoKit, Media Intelligence, Vision, Core Image, Image Playground,
Foundation Models, SwiftUI, AVKit, Background Tasks … that says "27.x", the update pages and the release notes) in December 2026.
The app runs from iOS 26.0 on; everything here sits behind `if #available(iOS 27, *)` with the older way next to it.
Building needs Xcode 27 (GitHub runner `xcode-27`).

## Used

| What | Where |
| --- | --- |
| `FaceGroupAnalyzer` (Media Intelligence): finds and groups faces | People, `ApplePeople`, `AppleGroups` |
| `PHAssetChangeRequest.caption`, `PHAsset.extendedMetadata`: captions are the same in Photos and here | `PhotosCaptions`, `CaptionMerge` |
| `GenerateIterativeSegmentationRequest`: cuts out exactly what is tapped | Clean Up, `ThingFinder` |
| Image Playground with `creationStrategy = .editExisting`: describe a change without a key, saved as a new photo | Clean Up without a key, `Playground` |
| `HighlightAnalysisRequest`: the good part of a video | Memories, `VideoHighlights` |
| `PHAssetResource.dataSize` instead of an undocumented key | `ResourceSize` |
| Not a feature but a rule: no Neural Engine in the background | `Processors` (night analysis on the processor) |
| `photosSharedAlbumPostingSheet`: adds photos to an iCloud Shared Album (iOS 26: `postToPhotosSharedAlbumSheet`) | `AlbumPosts` |

## Next, in this order

1. **Backup by iOS itself.** An extension (`PHBackgroundResourceUploadJobExtension`) hands photos to iOS, which uploads them with
   the app closed. It fits Drime's upload addresses (each is good for an hour; a late job gets a new one). Works on devices only,
   needs an extension of its own, and touches the backup's heart: a version of its own, next to the present way at first.
2. **Siri and Apple Intelligence.** The `.photos` app schemas ("show my photos from …", "add this to the album …"), entities in Spotlight.
3. **Search in your own words, descriptions of photos.** The on-device language model takes pictures now (`Attachment`).
4. Smaller: `PHAssetChangeRequest.rating`, keywords, `timeZone` (27.3), `setLivePhotoVideoPlaybackEnabled`; `KeyFrameAnalysisRequest` for
   the pictures of videos; `PHPhotoLibraryPersistentChangesObserver`, `skipsDisplaySizeImage`; `configureForResumableExport`.

There is no public interface to Apple's own Clean Up, Extend or Spatial Reframing. "Save to Device" is the way to them.

## Looked at, not needed

- Private Cloud Compute: needs an entitlement Apple grants on request.
- Core AI: only worth it for a new model; the present Core ML ones stay.
- `PHSharedAlbumCreationViewController`: makes iCloud Shared Albums; the app shares through Drime.
- iPhone Duo's hinge and reserved regions: the system's own bars and containers adapt by themselves (see HANDOVER, iPad and iPhone Duo).
- New bar controls (`toolbarMinimizationBehavior`, `visibilityPriority`, `ToolbarOverflowMenu`): only where Photos shows the same.
