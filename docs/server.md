# OpenScreening on a server

A server or a Raspberry Pi shows your films all day, so your Mac can sleep. You add films and copy their links in a browser.

<img src="server.png" alt="The page of a server with its films, and one more being converted" width="820">

## Start it

This works on every Linux with systemd, on Intel, AMD and ARM, also on a Raspberry Pi with a 64-bit system:

```sh
curl -fsSL https://openscreening.app/install.sh | sh
screening install
```

The first line gets the program, and ffmpeg where it can. The second one asks for the folder with your films and for a password. Then it
prints the address of your page, like `http://192.168.1.20:8000`. Open it in a browser and add a film.

It starts again with the server, and goes on with the film it was converting. `screening status` shows how it is doing.
The [command line](command-line.md) works at the same time: `screening add`, `list`, `allow` and `remove` need no restart.

Your settings are in `~/.local/share/openscreening/settings`. After a change: `sudo systemctl restart openscreening`.

It makes a locked copy of each film you add, about 90 MB for a minute of 1080p, and that copy is what viewers get.
Your films stay as they are.

## Or with Docker

You need [Docker](https://docs.docker.com/engine/install/). Save this as `compose.yml`. Put a password of your own in
place of `change`, and the folder with your films in place of `/srv/films`:

```yaml
services:
  screening:
    build: https://github.com/leogaudin/openscreening.git#main:engine
    restart: unless-stopped
    init: true
    ports: ["8000:8000"]
    environment:
      PASSWORD: change   # to 8 characters or more, it doesn't start before
    volumes:
      - library:/films
      - /srv/films:/in:ro
volumes: { library: {} }
```

Start it with `docker compose up -d`. The first time takes a few minutes. Then open port 8000 of your server in a browser, like
`http://192.168.1.20:8000`, and add a film.

The server only reads your folder. The files need to be readable for every user of the server.

## How viewers reach it

| | Through a relay | At your own address |
|---|---|---|
| You need | nothing | a domain, and a web server with https |
| Open ports | none for viewers | 443 |
| Costs | [credit](https://openscreening.app/#price), or [your own relay](../relay/README.md) | nothing |

**Through a relay** is how it starts: the server only makes outgoing connections, so it also works behind a home router.

**At your own address**, films go straight from your server to the viewers. Add the address to the settings, with Docker to `environment`:

```sh
ADDRESS=https://films.example.com      # settings
ADDRESS: https://films.example.com     # compose.yml
```

Then let your web server pass that address on to port 8000. In [Caddy](https://caddyserver.com), which also gets the certificate,
this is all:

```
films.example.com {
	reverse_proxy localhost:8000
}
```

nginx, Traefik and the others work too. There is nothing to set for them, and no path to leave out. Without https, browsers can't
open the films.

You can change your mind later. The films stay, and get new links.

## Who can open your page

Whoever knows `PASSWORD`. Your page is at the start of the address, and films are below it: `https://films.example.com` is yours,
`https://films.example.com/x7kq…` is a film. Guessing is slowed down, but take a long password.

If the server isn't behind https, use your page only at home or over a VPN. To have no page at all, leave out `PASSWORD` (and `ports`), and
use the [command line](command-line.md). With Docker:

```sh
docker compose exec screening screening add "/in/Final cut.mov"
```

## How long films take

H.264 and HEVC films are ready after a few minutes. Smaller versions, and one for browsers without HEVC, are made while people can
watch already. Other films are [converted](command-line.md#what-is-converted) first, one after the other. A Raspberry Pi 5 needs one and a half to two hours for an hour of 1080p film, and about five hours for 4K in HDR. A current
desktop processor needs a fraction of that. Your page shows how much time is left. The queue goes on after a restart.

## Keep it up to date

```sh
curl -fsSL https://openscreening.app/install.sh | sh                 # it restarts the server too
docker compose build --pull --no-cache && docker compose up -d       # with Docker
```

## Back it up

Everything is in `~/.local/share/openscreening`, with Docker in the volume `library`: the locked films, and in `keys` what opens them.
Whoever can read `keys` can watch the films.

## Take it away

`screening uninstall` stops it, and keeps your films. To delete everything, also remove `/usr/local/bin/screening` and
`~/.local/share/openscreening`.
