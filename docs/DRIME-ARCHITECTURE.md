# HomeRoll Drime architecture

Upstream baseline is HomeRoll `bea9453af89c01a849a4cf6ad73f8918362daf35` (tag `homeroll-audited`), GPL-3.0. The fork keeps upstream history, copyright and license. Publish corresponding source, including packaging scripts, alongside any distributed binaries. App Store terms and installation restrictions require a separate GPL and Apple review before distribution.

The retained native components are the UIKit grid layout and zoom viewer, under `DrimeApp/HomeRoll`. PhotoGrid proper is coupled to Immich models, remote image loading, timeline and selection. The original HTTP client supports LAN HTTP and custom trust, and the widget, Spotlight, share and offline stores carry assumptions incompatible with a private archive. No upstream server, old entitlements or Immich-based target is included in the Drime build. The current upstream tree is available by checkout of the baseline tag.

To integrate an upstream release, fetch `upstream`, review the range from the last audited SHA, and port independently useful native changes into `DrimeApp/HomeRoll`. Resolve model and privacy differences at the boundary with the new provider. Keep the baseline used for each import in this document. The Drime core does not import upstream types.

## Drime contracts

Audited the official OpenAPI and endpoint pages on 2026-12-10. Personal workspace 0, fixed HTTPS API origin. The app uses `users/me`, `drive/file-entries`, `folders`, `user/space-usage`, direct multipart-form upload below 5 MiB, S3 multipart at/above 5 MiB, `s3/entries` registration, `file-entries/{id}/verify-integrity`, and download by entry hash. The provider returns storage URLs for multipart PUTs. PUTs carry no bearer token. Read redirects may cross HTTPS origins only after stripping authorization. All other redirects are rejected. The integrity API computes storage-side SHA-256. The app also authenticates vault data after downloading it.

[Drime API](https://docs.drime.cloud/) · [OpenAPI](https://docs.drime.cloud/openapi.yaml) · [Personal tokens](https://drime.cloud/support/integrations-and-api/api-tokens)

Drime multipart upload requires per-part signing, PUTs, completion and registration. Compatibility with the operating system's PhotoKit background transfer extension is unverified. The app uses foreground transfer and resume-by-reconciliation.
