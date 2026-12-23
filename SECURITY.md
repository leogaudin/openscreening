# Security Policy

## Supported versions

Only the latest release receives security fixes. Until the first release, that means the `main` branch.

## Reporting a vulnerability

**Please do not open a public issue for security vulnerabilities.**

Report privately through GitHub's private vulnerability reporting:

1. Open the [Report a vulnerability](https://github.com/leogaudin/openscreening/security/advisories/new) form.
2. Include the affected version or commit, steps to reproduce, and impact.

This is a single-maintainer project, so triage is best-effort. You will get an acknowledgement when the report is
picked up and a follow-up when a fix ships. Please give a fix a chance to land before publishing details.

## Scope

The app is sandboxed. It talks only to the storage you connect and to the relay, and accepts no connections itself. The
relay in `relay` is part of the scope. How films are protected, and the
limits of that, are in [How private is a film?](docs/privacy-of-films.md)
