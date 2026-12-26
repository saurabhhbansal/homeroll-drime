# Photos regression walkthrough

Every branch push that changes the app runs [Simulator tests](https://github.com/saurabhhbansal/fotos/actions/workflows/smoke.yml) on a fresh iOS 26 iPhone simulator. To repeat a run, choose **Run workflow** on GitHub or run the following from a checkout with GitHub CLI.

```sh
gh workflow run smoke.yml --ref "$(git branch --show-current)"
gh run list --workflow smoke.yml --limit 3
gh run watch RUN_ID --exit-status
gh run download RUN_ID --pattern 'simulator-walkthrough-*' --dir /tmp/photostest-RUN_ID
```

Run in dark mode with seeded media only. The test waits for the system prompt before granting access to the disposable simulator library. Check first-launch permission prompts separately on a device. The simulator imports a 15-second portrait clip with a clock, colored end bands and a quiet audio track. A tall PNG goes into the Drime originals cache without being imported into Photos. Simulated cloud items, private album unlocks and the two-item Trash fixture are confined to debug simulator launches. No Drime account is used in the simulator.

CI keeps screenshots and a summary for 14 days. If available, review `selection.mp4` for the glass button transition and any overlap with the tabs. The Print screenshots step also includes compressed JPEGs. On failure, read the summary page of the run first: it says whether it was the app, a check or the test machine (see HANDOVER, CI). Then look at the first failing assertion and the screenshot before it.

## Checks for every iteration

| Area | Automated checks | Inspect in the screenshots |
| --- | --- | --- |
| Library and viewer | Enter and cancel selection. Open a grid cell and find Edit. | 2–4a. Check that Select changes into a single Close button, selection actions replace the tabs, and the original row comes back. Check the newest row, the transition from its tile, the ordinary photo at normal width and inline info. |
| PhotoKit editing | Wait for a rendered image. Apply Auto and confirm the viewer returns. | 5–7. Check the edit, save prompt and return to the same library position. |
| Bottom controls | Check short drags and bottom bounce. Scroll away, reverse a little, visit Years and Months, return to All, tap the compact Library button, then reselect Library on the tab bar. Check the collapsed and expanded states. | 7a–8b. Check a single floating row. Library shrinks, the middle expands to Years, Months and All, and Search stays on the right. Look for a second tint, clipping, stacked controls or overlap with the last row. |
| Search and People | Run analysis. Tap Search once, type without tapping the field, search for text and a receipt, open Collections and record the person count. | 9–11. Confirm a receipt result and a person tile with the four matching portraits. Check the back path and keyboard. |
| Private albums | Pin Hidden and Recently Deleted. Check that the gate initially conceals the album. Tap View Album for simulated authentication and check Hidden. | 10a-locked and 10a-hidden. Check that no private content shows through the gate. |
| Recently Deleted | Verify two tiles and no per-row Recover button. Open one, cancel recovery and then recover it. Select the other, open More, cancel permanent deletion and verify the tile remains. Recover via More and check the empty state. | 10a-trash series. Check the thumbnail grid, preview, count, menu, confirmation and empty state. Never confirm permanent deletion against live media in this test. |
| Portrait video | Check both colored ends. After three seconds pause, toggle sound, tap to seek, drag back while paused, reverse the sound toggle, resume and tap into and out of full screen. | 12–12c. Check one glass playback row above the filmstrip, a changed playhead, the sound icon and no controls over full-screen playback. Check the optional 12b-scrubbing snapshot for the expanded time display. Verify actual sound separately on a device. |
| Tall Drime photo | Tap twice and check controls hide and return. Measure the two colored ends in all three screenshots. Exercise 160 layout cases using the production geometry. | 13–13b. Both colored ends should be visible, fit should expand on tap and restore without cropping. |
| Drime editing | Render the simulated cloud image, apply Auto and return to the viewer after saving. | 14–14a. Check orientation and the save-as-copy notice. |
| File sharing | Cancel a slow simulated transfer, then reopen Share and compare the staged PNG with the original byte for byte. No recipient is selected. Unit checks cover concurrent transfer fractions, duplicate completions, cancellation and late updates. | 14b–15. Check the centered glass dialog, partial circular fill, Cancel button and the subsequent system activity sheet. |
| Hidden state | Hide the simulated Drime photo, relaunch and open Hidden. Confirm the photo stays concealed until simulated authentication. Open the photo and unhide it. | 16–16a. Check the photo survives relaunch inside Hidden and disappears from that album after unhiding. |
| Leaving Hidden | Open the hidden photo, then its slideshow, and swipe up to the app switcher each time. | 18 series. The app switcher and the first screen after returning show nothing of the photo, and Hidden is locked again. |
| Hiding with Drime | The app hides, unhides, frees, deletes and recovers photos of its own against a Drime inside the test (`App/Testing`): files missing or trashed in Drime, no connection, iOS' question declined, ended in between, edits, two iPhones, reinstall, the list of version 2.0.11. Photos, videos, Live Photos, edited ones, a burst and RAW + JPEG are hidden and shown again three times and compared with what they were: files, dates, place, albums, favorite, caption, edit, burst, categories, People, search, the hidden list and what Drime holds. | hidden.txt lists every check. |

The [live Drime check](../.github/workflows/drime-live.yml) separately verifies transfer progress and a round trip through Trash. Only the synthetic upload made by that run may be restored. Confirm the uploaded JPEG is readable while trashed and that the same ID returns to the temporary folder, the bytes match, the active video was excluded from Trash and the test folder was moved to Trash. This check never permanently deletes anything.

The geometry, scrolling and progress tests also run on Linux or macOS with Swift installed. On Swift 6.1 Linux use `-use-ld=lld` if the default linker cannot resolve the Observation runtime.

```sh
swiftc App/Viewer/ViewerFit.swift App/Library/LibraryScrollState.swift App/Core/ShareProgress.swift scripts/check-viewer.swift -o /tmp/check-viewer
/tmp/check-viewer
```

## Device and network checks

Use disposable test media. Record device, iOS version, commit and result. Mark untested cases explicitly.

- Test a local photo, an iCloud-optimized photo, a Drime-only photo and a backed-up edited photo after Free Up Space. Compare **Save to Files** exports against the corresponding current and unedited versions. For a byte comparison keep the current format and include captions and location. Check location and caption removal separately.
- Try large videos, mixed selections, two items with the same name and a cancelled share. Confirm that cancelling leaves Recently Shared unchanged. Verify an offline video proxy is never exported in place of the full file.
- Open Edit from a saved preview while offline. Verify an unavailable original leaves adjustments on screen when saving fails. Reconnect, save and check full resolution. Verify in-place local edits can revert and cloud edits create a separate photo.
- Check zoom, swiping between media of different shapes, rotation, short libraries, VoiceOver and Reduce Motion. Check Search, selection and Collections reordering hide the library controls when appropriate.
- Check long captions and selection counts on the smallest supported iPhone, at larger text sizes. Check selection and cancellation while scrolled, and tap Search from the compact controls. The field should accept typing immediately.
- Hide and unhide a burst and a RAW + JPEG taken with the camera (test shots), twice each. Check that they are gone from Apple Photos while hidden, and that afterwards the burst has all its frames, the RAW is still there and an edit can be reverted. The simulator's burst and RAW are made by the test, not by a camera.
- Hide and unhide a disposable local photo, a freed photo and a Drime-only photo. Relaunch, verify Library, album covers, Search, Memories and People exclude hidden items, then cancel authentication and background the viewer. Check Apple Photos when iOS withholds its Hidden album. With a second iPhone on the same account, check that hiding and unhiding on one reaches the other after it was opened.
- Decline an iPhone deletion, disconnect Drime and simulate an interrupted deletion. Check that the app keeps unconfirmed records, never claims a failed operation succeeded and never trashes a file after a declined prompt. Use only test media. Check recovery separately on each service.
- Check People corrections after a second analysis and after sync. Follow the [People quality study](people-quality.md) for cases that need a consented, labelled library.

- Record a slow pull away from the newest row, a quick flick, a small reversal and the final bounce at the bottom. Review in slow motion for one continuous bar with no blank frames, color flash or jumping Search button. Drag across the time scales and reselect Library. Repeat at three and five columns, in light and dark appearances, and with Reduce Motion.
- Drag and hold the video progress bar. The other controls fade, the bar thickens and elapsed and remaining time appear. Release while paused, then while playing. Check exact position, resumed playback, looping, a clip with no audio track, the mute preference across clips, headphone routing and a streamed video on a slow connection.
- Open Recently Deleted with a test account. Check Photos and Videos filters, a video preview, a large image with no server thumbnail, selection of multiple images, offline retry and background relocking. Verify an account change cannot act on stale selections. Exercise permanent deletion only with mocked responses.

## Growing the suite

For each new bug, add its starting state, gesture, expected result and evidence to the table or device list. Add a deterministic assertion in `UITests/SmokeTests.swift` when fixtures can reproduce it. Keep the failing input and the fixed behavior in later runs. Compare screenshots with the last passing commit and link the run in the change summary.
