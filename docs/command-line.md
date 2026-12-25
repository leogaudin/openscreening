# The command line, on Linux and on a Mac

`screening` does what the app does, without a screen: it converts a film, locks it, and gives you a link. On a server or a
Raspberry Pi it can show your films all day.

## Get it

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

## Keep films online

```sh
screening add film.mov      # converts it and prints the link
screening serve             # shows all films you added, for as long as it runs
screening list              # your films and their links
screening allow "film" --open
screening remove "film"
```

`serve` notices new films by itself. Every language, caption track and chapter in the file comes along, also from MKV files.
Captions that are pictures, as on discs, stay out. `screening --help` shows the rest: captions from other files, files to
download, notes from viewers.

With `--storage`, the film goes to [your own storage](storage.md) instead, and `serve` isn't needed. Set `S3_ENDPOINT`,
`S3_BUCKET`, `S3_ACCESS_KEY`, `S3_SECRET_KEY` and `PUBLIC_URL` first, then try them with `screening check`.

## On a server

Save this as `compose.yml`, with the folder of your films in place of `/srv/films`, and start it with `docker compose up -d`:

```yaml
services:
  screening:
    build: https://github.com/leogaudin/openscreening.git#main:engine
    restart: unless-stopped
    init: true
    volumes: ["library:/films", "/srv/films:/in:ro"]
volumes: { library: {} }
```

Then add films to it:

```sh
docker compose exec screening screening add "/in/Final cut.mov"
```

The server only makes outgoing connections. It needs no open port, no domain and no certificate.

## Relay

Films go through the relay at `watch.openscreening.app`. For [your own](../relay/README.md), set `RELAY_URL`, and `RELAY_KEY` if
it has a key. Your account there is made the first time. To use one account on several computers, set `RELAY_SECRET` to the same
43 characters on each.

## Where things are

Kept films and their keys are in `~/.local/share/openscreening`, in the image in `/films`. Set `SCREENING_HOME` for another
place. Whoever can read `keys` can watch the films: only your user can, so leave it that way in your backups.
