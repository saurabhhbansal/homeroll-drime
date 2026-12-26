# Fotos for Android

Your photos, backed up to your own [Drime](https://drime.cloud). The Android sister of [Fotos for iPhone and iPad](https://github.com/saurabhhbansal/fotos).

**In the making.** There is no release yet.

## How it is made

The app is [Immich's](https://github.com/immich-app/immich) mobile app (at `18a49e6`), with Drime in place of an Immich server: a small server inside the app (`mobile/lib/drime/`) answers the calls of Immich's app from Drime. It listens on 127.0.0.1 only and asks for a secret that only the app knows.

| Folder | |
| --- | --- |
| `mobile/lib/drime/` | Sign-in, Drime's API, library, backup and the server inside the app |
| `mobile/` | Immich's app in Flutter, changed where Drime needs it |
| `native/`, `open-api/`, `i18n/` | Immich's native code, API description and texts |

## Build it

Flutter 3.47.9, Java 21, Android SDK 36 with NDK 28.2.13676358, Rust, NASM and Node (see `mise.toml`).

```sh
scripts/codegen.sh
cd mobile
flutter test test/drime
flutter build apk --release
```

## Licence

Free software under the [GNU Affero General Public License 3.0](LICENSE). Made from Immich, © the Immich contributors. Fotos is not connected with Immich or Drime, and Immich's name and logo belong to its makers.
