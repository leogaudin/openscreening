<div align="center">

<img src="App/OpenScreening/Assets.xcassets/AppIcon.appiconset/icon-256.png" alt="" width="128" height="128">

# OpenScreening

### Show your films on storage you own. No video host in between.

[![License: AGPL v3](https://img.shields.io/badge/license-AGPL_v3-blue.svg)](LICENSE)

<img src="docs/films.png" alt="The app, with five films online" width="820">

</div>

Drop a film on the app and get a page to share. Your Mac converts the film, encrypts it and uploads it to a storage
bucket in your own account. The page plays it in any current browser.

- **Yours.** The page and the video are plain files in your bucket. There is no server to run and no monthly plan.
- **Private.** Choose who can watch: only people with the link, only people with a password, or anyone. The film is
  encrypted before it leaves the Mac, so your storage holds nothing it can play.
- **Sharp.** Up to 4K, with the quality following the viewer's connection. Wide screen, vertical and HDR films work.
- **Clean.** Your film, your title, captions, and nothing else. No logo, no suggestions, no tracking.
- **Notes from viewers.** Send a cut and ask for notes. Viewers write about any moment and send you the text; paste it in
  the app to get markers for DaVinci Resolve or a spreadsheet.
- **Anywhere.** Works as a page, or embedded in your own site.

<img src="docs/page.jpg" alt="A film's page" width="820">

## What you need

- An Apple silicon Mac with macOS 15 or later.
- A bucket on Cloudflare R2, Amazon S3, Backblaze B2, or anything else that speaks the S3 protocol, such as Garage on
  your own server. [How to set one up](docs/storage.md).

A minute of 1080p film takes about 90 MB, all qualities included.

## Build it

You need Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
make project   # then open App/OpenScreening.xcodeproj
make test
```

There is also a command-line tool:

```sh
swift build -c release --product screening
.build/release/screening film.mov --title "The Long Way Home" --password "four short words"
```

`ScreeningKit`, in `Sources`, is the logic. `App` is the Mac app. `web` is the page that viewers see.

## How private is it?

The key is made on your Mac. It travels in the part of the link after `#`, which browsers don't send to the storage,
or is locked with the password. [What that protects, and what it doesn't](docs/privacy-of-films.md).

## Licence

[AGPL-3.0-only](LICENSE), except `web`, which is [MIT](web/LICENSE) so that the pages you make are yours without
conditions. Other people's work is listed in [NOTICE](NOTICE). The name and icon are not part of the licence: see
[TRADEMARK.md](TRADEMARK.md).

The pictures show *Tears of Steel* and *Sintel*, © Blender Foundation, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Privacy policy](PRIVACY.md)
