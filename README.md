<p align="center">
  <a href="https://fotos.saurabhbansal.dev/"><img src="docs/images/hero.webp" width="100%" alt="Fotos. Keep every photo. Free your iPhone. Three iPhones with the months, the library and the collections."></a>
</p>

<h1 align="center">Fotos</h1>

<p align="center">
  The photo library you know from your iPhone and iPad, with <a href="https://drime.cloud">Drime</a> as its cloud.<br>
  Free and open source.
</p>

<p align="center">
  <a href="https://github.com/saurabhhbansal/fotos/releases/latest"><img src="https://img.shields.io/github/v/release/saurabhhbansal/fotos?label=version&color=147a30" alt="Newest version"></a>
  <img src="https://img.shields.io/badge/iOS%20%C2%B7%20iPadOS-26%20and%20above-147a30" alt="iOS and iPadOS 26 and above">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-147a30" alt="License: GPL-3.0"></a>
</p>

<p align="center">
  <b><a href="https://fotos.saurabhbansal.dev/setup/">Get Fotos</a></b> &nbsp;·&nbsp;
  <a href="https://fotos.saurabhbansal.dev/">Website</a> &nbsp;·&nbsp;
  <a href="https://fotos.saurabhbansal.dev/privacy/">Privacy</a> &nbsp;·&nbsp;
  <a href="docs/how-it-works.md">How it works</a> &nbsp;·&nbsp;
  <a href="https://fotos.saurabhbansal.dev/donate/">Donate</a>
</p>

## Features

| | | | |
| :---: | :---: | :---: | :---: |
| <img src="docs/images/backup.webp" width="190" alt="The library while photos are backed up"> | <img src="docs/images/storage.webp" width="190" alt="iPhone Storage with free space (a replica with example numbers)"> | <img src="docs/images/hidden.webp" width="190" alt="The Hidden album"> | <img src="docs/images/shared.webp" width="190" alt="A shared album"> |
| **Backups** | **Optimize Storage** | **Hidden Photos** | **Shared Albums** |
| <img src="docs/images/search.webp" width="190" alt="Search with results for dog"> | <img src="docs/images/editor.webp" width="190" alt="The editor with the crop tool"> | <img src="docs/images/viewer.webp" width="190" alt="A photo, full screen"> | <img src="docs/images/info.webp" width="190" alt="Details of a photo"> |
| **Search** | **Editor** | **Viewer** | **Info** |

- **One library.** Photos on your device and photos that are only in Drime appear together, each shown once. With Years, Months and All, collections, memories and albums.
- **Backups.** Photos and videos go to your own Drime in full quality, also in the background. Live Photos and edits stay complete, and nothing is uploaded twice.
- **Optimize Storage.** Fotos first makes sure that Drime holds exactly the same file. Then it asks you, removes the original and keeps a small copy, so the photo still shows up in Apple Photos and in other apps.
- **Hidden Photos.** They leave Apple Photos and open only with Face ID.
- **Shared Albums.** Share an album with people who use Drime, or send a link.
- **Search and People.** Things, scenes, text and faces are recognized on your device.
- **Editing.** Adjust, filters, styles, crop, markup and video tools. *Clean Up* removes what’s in the way, right on your device. You can always go back to the original.
- **Fotos MCP.** Connect your AI assistant and let it find, sort and use your photos. [More below](#connect-your-ai-assistant).

<p align="center"><img src="docs/images/devices.webp" width="760" alt="Fotos on an iPad, an unfolded iPhone Duo and an iPhone"></p>

## Install

Fotos isn’t in the App Store. A signer app installs it on your iPhone or iPad.

- **New to this?** The [guide](https://fotos.saurabhbansal.dev/setup/) takes you through it, one step at a time.
- **Have a signer app?** Add this source, or download `Fotos.ipa` from the [newest release](https://github.com/saurabhhbansal/fotos/releases/latest):

  ```
  https://fotos.saurabhbansal.dev/source.json
  ```

On your Home Screen the app is called **Photos**. Open it, allow access to your photos and sign in with your Drime account.

> [!IMPORTANT]
> Do you use iCloud Photos with *Optimize iPhone Storage*? Choose *Download and Keep Originals* in Settings → Photos before you free up space with Fotos.

## Connect your AI assistant

Fotos has its own [MCP](https://modelcontextprotocol.io) server. ChatGPT, Claude, Gemini and other assistants that support MCP can work with your library: *“Find my pictures from 14 August and use the best three on this website.”*

| | On your iPhone or iPad | Your own Cloudflare |
| --- | --- | --- |
| **Works** | in the same Wi-Fi, while the app is open | anywhere, also while your iPhone is off |
| **You need** | an assistant on your computer | a free Cloudflare account |

- It’s off until you turn it on. Changes, people, locations and originals each have their own switch.
- It can’t delete anything. It suggests, and you decide in the app.
- It never sees hidden, recently deleted or shared photos.

Everything about it: [AI assistants](docs/mcp.md) · [Format for developers](docs/mcp-format.md)

## Privacy

Fotos collects nothing, and there is no server of the developer in between. Your photos go straight from your device to your own Drime account. [Privacy Policy](https://fotos.saurabhbansal.dev/privacy/)

## Build it yourself

You need a Mac with Xcode 26 or later.

```sh
brew install xcodegen
git clone https://github.com/saurabhhbansal/fotos && cd fotos
./build-ipa.sh            # the unsigned app is then in build-ipa/
```

To work on it, run `xcodegen generate` and open the project with the scheme `Fotos`. The recognition models are not in the repository. `scripts/*-model.sh` fetch and convert them; without them the app builds, but People and searching with whole sentences stay off.

| Folder | |
| --- | --- |
| `App/` | The app. `Drime/` holds backup, catalog and the Drime API, `Intelligence/` the recognition, `MCP/` the server for assistants |
| `Share/`, `Widget/` | *Save to Drime* in the share sheet, widgets and Live Activity |
| `worker/` | The MCP server for your own Cloudflare account |
| `UITests/`, `scripts/` | Tests and checks that run on every push |
| `docs/` | [How it works](docs/how-it-works.md), [testing](docs/simulator-checks.md) and studies |

Found a problem? In the app, open **About Fotos** and share the log, then [open an issue](https://github.com/saurabhhbansal/fotos/issues) or write to [hello@saurabhbansal.dev](mailto:hello@saurabhbansal.dev). The log holds no photos, names or keys.

## Credits and license

Made by [Saurabh Bansal](https://github.com/saurabhhbansal).

Fotos was inspired by [HomeRoll](https://github.com/silentprovider423/HomeRoll) by silentprovider423 and uses parts of its code. Both are free software under the [GPL-3.0](LICENSE).

Models: [GhostFaceNetV1](https://github.com/HamadYA/GhostFaceNets) (© 2022 HamadYA, MIT), SFace (OpenCV Zoo, Apache-2.0), MobileCLIP (Apple, Apple Sample Code License), Depth Anything V2 Small (Apache-2.0, Core ML version by Apple), [LaMa](https://github.com/advimman/lama) (Samsung, Apache-2.0), CLIP tokenizer merges (OpenAI, MIT). Names of towns: [GeoNames](https://www.geonames.org) ([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), shortened to names, positions and sizes). The photos in the pictures come from [Unsplash](https://unsplash.com); the photographers are named [here](https://fotos.saurabhbansal.dev/terms/#credits).

Fotos is independent and not affiliated with Apple, Drime, Immich or any of the assistants named here. iPhone and iPad are trademarks of Apple Inc.
