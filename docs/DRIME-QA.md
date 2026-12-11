# Verification and outstanding iPhone QA

## Local verification

- Linux Swift 6.2.4 ran 10 portable tests with 9 passed, 1 skipped and 0 failures. The suite covers byte-for-byte archive restoration, repeated commit reconciliation, resource identity with duplicate basenames, corrupt-original failure, v1 encryption tamper/reorder/truncation and recovery rejection, and documented Drime HTTP request/response shapes. The live contract test is skipped without the disposable token.
- Both workflows passed actionlint 1.7.12. The packaging scripts passed Bash syntax checks. The pinned XcodeGen archive matched its published SHA-256.
- Swift frontend parses the platform source files, but Linux has no Apple SDK. It cannot compile or link the iOS application, run XCTest UI tests, or build the device IPA.
- Hosted simulator and device build results are tracked in the repository’s Actions tab. The checks above only cover the portable core and workflow definitions.

## HomeRoll UI beta

Start with the upstream login form, allow Photos access after enabling backup, verify the library after relaunch, and exercise Free Up Space with synthetic photos. Confirm that a missing, corrupt, or edited backup leaves the corresponding iPhone original in place. Test a signed share extension and widget against the same group entitlement. Test Hidden with an existing vault key in the iOS Keychain.

## Additional engine checks on a development build

- Allow full, limited and no Photos access. Import JPEG, HEIC, RAW+JPEG, HDR, ProRAW, Live Photo, edited image, video and iCloud-only examples. Confirm resource sets, original data, time/GPS, orientation, animation/audio and albums after restoration. Inject failure in a transfer and a new edit between verification and approval. Verify the original remains after cancellation, checksum failure, revoked token, low disk space, and refusing Apple's prompt.
- Create an optimized photo. Verify third-party picker access, true storage savings after Recently Deleted is cleared, compatible metadata and album membership, and one CloudRoll row before and after relaunch. Kill the app during creation and reconcile the found copy. Restore and share original files and compare hashes off-device.
- Set up Face ID and save the recovery key, then recover on a fresh device. Re-enroll biometrics, deny a prompt, leave the app during decryption, and confirm locked views, late callback handling and app switcher appearance. Examine sandbox staging before and after a crash.
- Import with the authenticated system picker. Compare supported current/original representations and record missing resources. Keep the Photos originals where fidelity is uncertain. Archive a newly captured source, a backed-up normal item and an optimized item. Confirm quarantine, encrypted remote objects, prior-copy warnings and separately approved local cleanup. Check iCloud and Recently Deleted behavior.
- Exercise Drime multipart and expiry on Wi-Fi and cellular, large media, interruptions, and varying library sizes. Validate staged disk use and resource pressure. Verify simulator and generic device archive, contents, checksum and Apple signing. Run on-device QA with the exact signed configuration used for installation.

## Remaining implementation scope

- Apple background upload extension and opportunistic OS-scheduled transfer, persisted S3 upload-part resumption, OAuth/PKCE, signed CI export, and independent security review.
- Private video range playback, a paged private gallery with visible-item prefetch, cloud cleanup across versions and devices, final retirement of a private entry after creating a verified normal copy, and durable restart recovery for cloud-only migration.
- Broader library parity, including thumbnails for cloud-only records, Live Photo playback, in-app editing, album editing, location search, background PhotoKit change history, richer optimization policy and cross-device proxy matching. Special formats are held out of destructive optimization.
