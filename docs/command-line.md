# The command line, on Linux and on a Mac

`screening` does what the app does, without a screen: it locks a film and gives you a link. On a server or a
Raspberry Pi it can show your films all day.

## Get it

On Linux:

```sh
curl -fsSL https://openscreening.app/install.sh | sh
```

With Docker, ffmpeg is included:

```sh
docker build -t screening https://github.com/leogaudin/openscreening.git#main:engine
```

Or build it with [Rust](https://rustup.rs) and a C compiler. It then needs `ffmpeg` with x264, as every Linux distribution has it:

```sh
git clone https://github.com/leogaudin/openscreening.git && cd openscreening
make cli   # engine/target/release/screening
```

## Send a film

```sh
screening film.mov --title "The Long Way Home" --password "four short words"
```

This prints the link. Viewers can watch until you press Ctrl-C, and nothing is left behind.

## What is converted

Most films stay as they are. H.264 and HEVC (x264, x265) are only cut and locked, which takes seconds to minutes. Smaller versions
for slow connections are made afterwards, while people can watch already. For HEVC one in H.264 is made too, because some computers
can't play HEVC. Sound is always converted, which is quick.

| The film | |
|---|---|
| H.264 or HEVC, up to 20 Mbit/s | Stays as it is |
| H.264 or HEVC with more, from a camera or a disc | Converted, so that it plays smoothly for everyone. `--original` keeps it, for viewers with a fast connection |
| Everything else, like ProRes, MPEG-2, VC-1, AV1, or interlaced | Converted |

`--convert` converts every film. HDR is shown on HDR screens, and everybody else gets a version with ordinary colours.

## Keep films online

```sh
screening add film.mov      # prepares it and prints the link
screening serve             # shows all films you added, for as long as it runs
screening list              # your films and their links
screening allow "film" --open
screening remove "film"
```

`serve` notices new films by itself. Every language, caption track and chapter in the file comes along, also from MKV files. So do
captions next to it with the same name, like `film.en.srt`. Captions that are pictures, as on discs, stay out.
`screening --help` shows the rest: captions from other files, files to download, notes from viewers.

With `--storage`, the film goes to [your own storage](storage.md) instead, and `serve` isn't needed. Set `S3_ENDPOINT`,
`S3_BUCKET`, `S3_ACCESS_KEY`, `S3_SECRET_KEY` and `PUBLIC_URL` first, then try them with `screening check`.

## On a server

[OpenScreening on a server](server.md) shows how to keep films online all day, with a page in the browser to manage them.
`screening install` keeps `serve` running there, `screening status` shows how it is doing, and `screening uninstall` ends it.
These settings change it. They come from the environment, or from the file `settings` where kept films are:

| Setting | |
|---|---|
| `PASSWORD` | Opens your page, where you add and manage films. Without it there is no page |
| `FILMS` | The folder your page takes films from. In the image: `/in` |
| `PORT` | Where your page is. Default: `8000` |
| `ADDRESS` | Shows films at your own address, like `https://films.example.com`, and not through a relay |

## Relay

Films go through the relay at `watch.openscreening.app`. For [your own](../relay/README.md), set `RELAY_URL`, and `RELAY_KEY` if
it has a key. Your account there is made the first time. To use one account on several computers, set `RELAY_SECRET` to the same
43 characters on each.

## Where things are

Kept films and their keys are in `~/.local/share/openscreening`, in the image in `/films`. Set `SCREENING_HOME` for another
place. Whoever can read `keys` can watch the films: only your user can, so leave it that way in your backups.
