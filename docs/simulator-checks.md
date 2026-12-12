# Photos regression walkthrough

Every branch push runs [Simulator smoke test](https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/smoke.yml) on a fresh iOS 26 iPhone simulator. To repeat a run, choose **Run workflow** on GitHub or run the following from a checkout with GitHub CLI.

```sh
gh workflow run smoke.yml --ref "$(git branch --show-current)"
gh run list --workflow smoke.yml --limit 3
gh run watch RUN_ID --exit-status
gh run download RUN_ID --dir /tmp/photostest-RUN_ID
```

Use seeded media only. The simulator generates a short portrait recording and a tall PNG. It places the PNG in the Drime originals cache without importing it into Photos. The simulated cloud item exists only in a debug simulator process launched for that test. No Drime account is used. CI keeps screenshots and the summary for 14 days. On failure, inspect the first failing assertion and the preceding screenshot before retrying.

## Checks for every iteration

| Area | Automated checks | Inspect in the screenshots |
| --- | --- | --- |
| Library and viewer | Open a grid cell and find Edit. | 2–4a. Check the newest row, the transition from its tile, the ordinary photo at normal width and inline info. |
| PhotoKit editing | Wait for a rendered image. Apply Auto and confirm the viewer returns. | 5–7. Check the edit, save prompt and return to the same library position. |
| Bottom controls | Check short drags and bottom bounce. Scroll away, reverse a little, visit Years and Months, return to All and reselect All. Check the collapsed and expanded states. | 7a–8b. Check one floating row with separate Search, no stacked controls and no overlap with the last row. |
| Search and People | Run analysis, search for text and a receipt, open Collections and record the person count. | 9–11. Confirm a receipt result and a person tile with the four matching portraits. Check the back path and keyboard. |
| Portrait video | Launch with a seeded local recording. | 12–12a. Check aspect ratio, unobstructed playback controls and the transition to playback without controls. |
| Tall Drime photo | Tap twice and check controls hide and return. Exercise 160 layout cases using the production geometry. | 13–13b. Both colored ends should be visible, fit should expand on tap and restore without cropping. |
| Drime editing | Render the simulated cloud image, apply Auto and return to the viewer after saving. | 14–14a. Check orientation and the save-as-copy notice. |
| File sharing | Open Share and compare the staged PNG with the original byte for byte. No recipient is selected. | 15. Check the system activity sheet shows a file. |

The geometry test also runs on Linux or macOS with Swift installed.

```sh
swiftc App/Viewer/ViewerFit.swift App/Library/LibraryScrollState.swift scripts/check-viewer.swift -o /tmp/check-viewer
/tmp/check-viewer
```

## Device and network checks

Use disposable test media. Record device, iOS version, commit and result. Mark untested cases explicitly.

- Test a local photo, an iCloud-optimized photo, a Drime-only photo and a backed-up edited photo after Free Up Space. Compare **Save to Files** exports against the corresponding current and unedited versions. For a byte comparison keep the current format and include captions and location. Check location and caption removal separately.
- Try large videos, mixed selections, two items with the same name and a cancelled share. Confirm that cancelling leaves Recently Shared unchanged. Verify an offline video proxy is never exported in place of the full file.
- Open Edit from a saved preview while offline. Verify an unavailable original leaves adjustments on screen when saving fails. Reconnect, save and check full resolution. Verify in-place local edits can revert and cloud edits create a separate photo.
- Check zoom, swiping between media of different shapes, rotation, short libraries, VoiceOver and Reduce Motion. Check Search, selection and Collections reordering hide the library controls when appropriate.

## Growing the suite

For each new bug, add its starting state, gesture, expected result and evidence to the table or device list. Add a deterministic assertion in `UITests/SmokeTests.swift` when fixtures can reproduce it. Keep the failing input and the fixed behavior in later runs. Compare screenshots with the last passing commit and link the run in the change summary.
