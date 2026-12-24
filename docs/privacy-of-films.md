# How private is a film?

## What happens

1. The Mac makes a random 256-bit key for each film.
2. Every few seconds of video are encrypted with AES-128, and the title, cover and captions with AES-256.
3. Only then does anything leave the Mac.

| Who can watch | Where the key is |
|---|---|
| Only with the link | In the link, after the `#`. Browsers never send that part to the server. |
| With a password | On the page, locked with the password (PBKDF2, 600,000 rounds). |
| Anyone | On the page, with the title and cover. |

A film goes one of two ways. **From your Mac**, it passes a relay that sends it on and keeps nothing. **From your own
storage**, it is uploaded once and stays there. Files to download are locked with a key of the same film.

## What it protects

This is about films for people with the link or a password. A film for anyone is public, also for the storage and the
relay.

- Someone who gets into the bucket, or finds a file's address, sees encrypted data without a title.
- The storage company can't watch the film from the files it stores.
- The relay can't watch it from what passes.

## What it doesn't

- **A viewer can keep the film.** Whoever can watch can also record the screen or save the data. This is not DRM.
- **A link can be passed on.** So can a password.
- **A short password can be guessed.** Anyone can download the page and try passwords on their own computer. Use the
  suggested one, or a long one.
- **Changing who can watch keeps the key.** Someone who had the old link could still open the film with some skill. To
  lock everyone out, take the film offline and add it again.
- **The storage or the relay delivers the page.** A dishonest one could change the page to catch the key, as any web host
  could.
- **They see visits.** They handle the internet address of viewers, when they watched and how much. The relay doesn't
  write that down. The company whose computers it runs on may, and so may your storage company.
- **Whoever takes your payment knows your account.** A shop learns your name and the first part of your links. It doesn't
  learn which films you show, or to whom.
- **Links from the same Mac look related.** The first part of the address is the same for every film on that Mac, as long as it uses the same relay.

The key also stays in the Mac's keychain, so that the app can show the link again. On Linux it is in a file that only your user
can read. A password is not kept anywhere.
