# How private is a film?

## What happens

1. The Mac makes a random 256-bit key for each film.
2. Every few seconds of video are encrypted with AES-128, and the title, cover and captions with AES-256.
3. Only then is anything uploaded.

| Who can watch | Where the key is |
|---|---|
| Only with the link | In the link, after the `#`. Browsers never send that part to the server. |
| With a password | On the page, locked with the password (PBKDF2, 600,000 rounds). |
| Anyone | On the page. |

## What it protects

- Someone who gets into the bucket, or finds a file's address, sees encrypted data without a title.
- The storage company can't watch the film from the files it stores.

## What it doesn't

- **A viewer can keep the film.** Whoever can watch can also record the screen or save the data. This is not DRM.
- **A link can be passed on.** So can a password.
- **A short password can be guessed.** Anyone can download the page and try passwords on their own computer. Use the
  suggested one, or a long one.
- **Changing who can watch keeps the key.** Someone who had the old link could still open the film with some skill. To
  lock everyone out, take the film offline and add it again.
- **The storage delivers the page.** A dishonest storage company could change the page to catch the key, as any web host
  could.
- **The bucket sees visits.** It can log the internet address of viewers and when they watched.

The key also stays in the Mac's keychain, so that the app can show the link again. A password is not kept anywhere.
