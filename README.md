<div align="center">

<img src="App/OpenScreening/Assets.xcassets/AppIcon.appiconset/icon-256.png" alt="" width="128" height="128">

# OpenScreening

### Send a film with a link. It plays straight from your Mac.

[![License: AGPL v3](https://img.shields.io/badge/license-AGPL_v3-blue.svg)](LICENSE)

[openscreening.app](https://openscreening.app)

<img src="docs/films.png" alt="The app, with five films online" width="820">

</div>

Drop a film on the app and get a link to share. Your Mac encrypts the film, and converts it only if browsers can't play it as it is. The link opens a page that
plays it in any current browser.

- **Nothing to set up.** The film stays on your Mac and goes from there to your viewers, as long as the Mac is awake.
- **Or always online.** Connect your own storage bucket, and the page and the video are plain files in your account.
- **Private, or public.** Only people with the link can watch, only people with a password, or anyone. The film is
  encrypted before it leaves the Mac.
- **Sharp.** Up to 4K, with the quality following the viewer's connection. Wide screen, vertical and HDR films work.
- **Every language.** Sound, captions and chapters inside the film come along, and viewers choose. Add captions from SRT or
  VTT files.
- **Clean.** Your film, your title, and nothing else. No logo, no suggestions, no tracking.
- **Files to download.** Offer the film in full quality, or any other file, on the same page.
- **Notes from viewers.** Send a cut and ask for notes. Viewers write about any moment and send you the text; paste it in
  the app to get markers for DaVinci Resolve or a spreadsheet.
- **Anywhere.** Works as a page, or embedded in your own site.
- **On a server too.** A Linux server or a Raspberry Pi shows your films all day, and you manage them in a browser.
  [How to start one](docs/server.md).

<img src="docs/page.jpg" alt="A film's page" width="820">

## What you need

- An Apple silicon Mac with macOS 15 or later. The app is coming to the App Store; until then, [build it](#build-it). Or
  any computer with Linux, [as a server](docs/server.md) or for the [command line](docs/command-line.md).
- One way to reach your viewers:
  - **From your Mac**, through a [relay](relay/README.md): a small server that passes the locked film on and keeps nothing.
    You can run your own for free.
  - **From your own server**, at an address of yours. [How to start one](docs/server.md).
  - **From your own storage**: Cloudflare R2, Amazon S3, Backblaze B2, or anything else that speaks the S3 protocol, such
    as Garage on your own server. [How to set one up](docs/storage.md).

The app opens MP4, MOV, MKV and WebM. Some sound in MKV files stays out because macOS can't read it: DTS, Dolby TrueHD,
Vorbis and PCM. AV1 films need an M3 or newer. The command line has no such limits, because it uses ffmpeg.

H.264 and HEVC films keep their own picture, and are ready to watch within minutes. Smaller versions for slow connections follow in
the background. Everything else is converted first: a minute of 1080p film then takes about 90 MB, all qualities included.

## Build it

For the Mac app you need Xcode, [Rust](https://rustup.rs) and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
make project   # then open App/OpenScreening.xcodeproj
```

For the command line you need Rust: `make cli`. `make` alone shows the other commands.

| Folder | What it is |
|---|---|
| `engine` | What every system shares, in Rust: locking, pages, the library, storage. The command line is in `engine/src/screening` |
| `Sources` | The Mac around it: Apple's video converter, encryption, keychain and network |
| `App` | The Mac app |
| `web` | The page that viewers see |
| `relay` | The server between you and your viewers |
| `site` | The website |

## How private is it?

The key is made on your Mac. It travels in the part of the link after `#`, which browsers don't send to any server,
or is locked with the password. [What that protects, and what it doesn't](docs/privacy-of-films.md).

## Licence

[AGPL-3.0-only](LICENSE), the player inside each page included. Your films, texts and pictures stay yours. Other people's
work is listed in [NOTICE](NOTICE). The name and icon are not part of the licence: see [TRADEMARK.md](TRADEMARK.md).

The pictures show *Tears of Steel* and *Sintel*, © Blender Foundation, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Privacy policy](PRIVACY.md)
