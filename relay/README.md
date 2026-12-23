# The relay

Passes films from a Mac to the people who watch them. The Mac makes one outgoing connection to the relay and keeps it
open. When a browser opens a link, the relay asks the Mac over that connection, and sends the answer on.

```
Mac  ── locked film ──▶  relay  ── locked film ──▶  browser
```

- **It keeps nothing.** No film, no film's name, no viewer's address. Only how much credit each Mac has left.
- **It can't watch a private film.** The key is in the part of the link that browsers don't send, or locked with a password.
  A film for anyone has its key on the page, for the relay as for everybody else.
- **It shows only our page.** A Mac only fills in data, so nobody can use the relay to host a page of their own.

It is Node 24 without any package: `relay.mjs` passes films on, `ledger.mjs` counts credit, `apple.mjs` checks purchases.

## Run your own

You need a small server with Docker, and a domain that points to it.

```sh
git clone https://github.com/leogaudin/openscreening.git && cd openscreening/relay
DOMAIN=relay.example.com docker compose up -d --build
```

Then tell the app: `defaults write org.leogaudin.openscreening relay https://relay.example.com`

| Setting | Meaning | Default |
|---|---|---|
| `DOMAIN` | The address of the relay. Its certificate comes by itself | |
| `FREE_GB` | Credit for every new Mac | 5 |
| `FREE_GB_A_DAY` | The most that is given away in a day, to all new Macs together | 200 |
| `PRODUCTS` | Credit that can be bought, by App Store product: `{"org.example.credit.100": 100}` | none |
| `TAKES_SANDBOX` | `1` accepts Apple's test purchases | off |

Traffic is all that costs: 1 GB for a viewer is 1 GB in and 1 GB out. Many hosts only charge what goes out.

## Look after it

```sh
docker compose exec relay node main.mjs status                 # credit given, bought and used
docker compose exec relay node main.mjs credit <name> 100      # give a Mac 100 GB
docker compose exec relay node main.mjs block <name> <why>     # stop a Mac; its owner sees why
```

A Mac's name is the first part of its links. The balances are in the volume `credit`: back it up.

For refunds, enter `https://<DOMAIN>/v1/apple` as the server for App Store notifications (version 2).
