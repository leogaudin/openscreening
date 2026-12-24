# Contributing to OpenScreening

For the app you need an Apple silicon Mac, Xcode, [Rust](https://rustup.rs) and [XcodeGen](https://github.com/yonaskolb/XcodeGen). For
the engine and the command line, Rust is enough, on any system.

```bash
git clone https://github.com/leogaudin/openscreening.git
cd openscreening
make project   # then open App/OpenScreening.xcodeproj
```

## A change is done when `make ci` passes

It checks that the player page is up to date, runs the tests and builds the app. On Linux, run `make test-engine`. After a
change in `web`, run `make page`.

Logic belongs in `engine`, with tests, so that every system gets it. `Sources` and `engine/src/screening` only hold what one
system does its own way. The app in `App` is views and wiring.

Some tests need a server, and are skipped without one. Say so in the pull request if you could not run them:

- `LiveTests.swift` needs a storage: set the `S3_` variables.
- `RelayTests.swift` needs a relay and Node 24: run `make relay` in another window, and set `RELAY_URL=http://localhost:8080`.

## Before you open a pull request

Use [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `refactor:`, `chore:`,
`ci:`, `test:`), scoped where it helps. Only add films and pictures that you may license, with their source.

Be decent to other people in issues and pull requests.

## Contributor License Agreement

Contributions are published under [AGPL-3.0-only](LICENSE), and also need the [CLA](CLA.md): you keep your copyright,
and the maintainer may additionally distribute your code under other terms. That is what lets the app ship on the App
Store, whose terms the AGPL does not allow.
