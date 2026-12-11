# HomeRoll Drime architecture

Upstream baseline is HomeRoll `bea9453af89c01a849a4cf6ad73f8918362daf35` (tag `homeroll-audited`), GPL-3.0. The fork keeps upstream history, copyright and license. Publish corresponding source, including packaging scripts, alongside any distributed binaries. App Store terms and installation restrictions require a separate GPL and Apple review before distribution.

The app builds the original HomeRoll UI sources under `App/` and its resources under `Resources/`. `App/API/HomeRollCatalog.swift` and `MediaClient.swift` adapt the original screen data contracts to the catalog. The original requests become local catalog operations. Only `DrimeProvider` sends service traffic. The share extension reuses the provider and archive implementation, reading its connection details from the app group’s device-only Keychain. Widgets receive normal media previews from the main app. `App/Backup/BackupEngine.swift` exposes the verified Drime backup queue to HomeRoll's original status panel. The earlier CloudRoll shell remains outside the iOS target, and existing records and Keychain items stay in the same app container.

To integrate a HomeRoll release, fetch `upstream`, inspect its changes relative to the audited tag, and merge UI and resource changes. Review adaptations in the root, timeline, media adapter, context actions and backup paths before building. The Drime API, verified archive, protected ledger and vault live under `DrimeApp/Core` and `DrimeApp/Platform`.

## Drime contracts

Audited the official OpenAPI and endpoint pages on 2026-12-10. Personal workspace 0, fixed HTTPS API origin. The app uses `users/me`, `drive/file-entries`, `folders`, `user/space-usage`, direct multipart-form upload below 5 MiB, S3 multipart at/above 5 MiB, `s3/entries` registration, `file-entries/{id}/verify-integrity`, and download by entry hash. The provider returns storage URLs for multipart PUTs. PUTs carry no bearer token. Read redirects may cross HTTPS origins only after stripping authorization. All other redirects are rejected. The integrity API computes storage-side SHA-256. The app also authenticates vault data after downloading it.

[Drime API](https://docs.drime.cloud/) · [OpenAPI](https://docs.drime.cloud/openapi.yaml) · [Personal tokens](https://drime.cloud/support/integrations-and-api/api-tokens)

Drime multipart upload requires per-part signing, PUTs, completion and registration. Compatibility with the operating system's PhotoKit background transfer extension is unverified. The app uses foreground transfer and resume-by-reconciliation.
