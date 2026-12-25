# The relay

Passes films from a Mac to the people who watch them. The Mac makes one outgoing connection to the relay and keeps it
open. When a browser opens a link, the relay asks the Mac over that connection, and sends the answer on.

```
Mac  ── locked film ──▶  relay  ── locked film ──▶  browser
```

- **It keeps nothing.** No film, no film's name, no viewer's address. Only how much credit each account has left, if it counts.
- **It can't watch a private film.** The key is in the part of the link that browsers don't send, or locked with a password.
  A film for anyone has its key on the page, for the relay as for everybody else.
- **It shows only our page.** A Mac only fills in data, so nobody can use the relay to host a page of their own.

The relay that comes with the app is this program with other settings. There is no second version.

## Run your own on Cloudflare

You need a free Cloudflare account and [Node](https://nodejs.org). No server and no domain.

```sh
git clone https://github.com/leogaudin/openscreening.git && cd openscreening/relay
npx wrangler@4 deploy                   # signs you in, and prints the address of your relay
npx wrangler@4 secret put ACCESS_KEY    # a long password of your choice
```

Then open **Relay** in the app and enter the address and the key.

The free plan is enough for up to 300 viewings of a 10-minute film a day. After that films stop until the next day, and
nothing is charged. The paid plan starts at $5 a month. Traffic costs nothing on either.

**With a domain of your own**, films start sooner. Cloudflare normally waits for the whole answer of your Mac before the relay
gets it. A rule switches that off: under **Rules > Configuration Rules**, for your relay's host and paths that start with
`/v1/answer/`, set **Request Body Buffering** to **None**. The free plan has these rules. They don't work for `workers.dev`
addresses.

In Spain, some providers block Cloudflare addresses during football matches. Viewers there may not reach the relay then.

## Run your own on a server

The same program runs in Cloudflare's [open-source runtime](https://github.com/cloudflare/workerd). You need Docker, and a
domain that points to the server.

```sh
DOMAIN=relay.example.com ACCESS_KEY=a-long-password docker compose up -d --build
```

Without `compose.yml` it is a container that listens on port 8080 and keeps its data in `/relay/data`. Run only one of it.

## Settings

Set them with `npx wrangler@4 secret put <name>`, or in the environment of the container.

| Setting | Meaning | Without it |
|---|---|---|
| `ACCESS_KEY` | Only Macs with this key can use the relay | Nobody can, unless `OPEN_TO` is set |
| `OPEN_TO` | `anyone` lets every Mac use the relay | |
| `FREE_GB` | Counts what passes. Every account gets this much for free for 30 days, then again. `0` gives nothing away | Nothing is counted, and there is no limit |
| `FREE_GB_A_DAY` | The most that is given away in a day, to all accounts together | 200 |
| `ADMIN_KEY` | Opens the commands below | They are off |
| `SHOP` | A web page of your own where people get more credit. `{account}` becomes the name of their account | The app shows no shop, unless you sell with Stripe or in the App Store |
| `TERMS`, `PRIVACY` | Your pages with the terms of sale and what you do with data. The app links to them next to the plan. Apple requires both | No links |

## Credit

Credit is a list of entries for each account: so many GB, until a date or for good. What ends first is used first. A
subscription, a pack, a yearly plan or a gift are all the same to the relay. Only the entries differ, so any shop can sell it.

```sh
relay=https://relay.example.com/v1/accounts/<account>; key="authorization: Bearer <ADMIN_KEY>"

curl -H "$key" $relay                                                                            # what is left
curl -H "$key" -X PUT $relay/credit -d '{"ref": "order 1207", "gb": 500}'                        # 500 GB for good
curl -H "$key" -X PUT $relay/credit -d '{"ref": "plan 2027-01", "gb": 1000, "until": "2027-02-01"}'  # a month of a plan
curl -H "$key" -X DELETE "$relay/credit?ref=order%201207"                                        # takes back what is left of it
curl -H "$key" -X PUT $relay/blocked -d '{"why": "Court order 12/2027"}'                         # stops an account; its owner sees why
```

An account is the first part of its links. `ref` is the reason for the entry. The same one counts only once, so a shop can
send it again when it isn't sure. If the entry has a date, the app shows a plan, and the first word of `ref` as its seller.

**A monthly plan, with Stripe.** The app shows the plan and its price, and opens a payment page of
[Stripe](https://stripe.com). Stripe is the seller ([Managed Payments](https://docs.stripe.com/payments/managed-payments)):
it takes care of VAT, receipts and refunds, and customers cancel there. The relay adds a month of credit each time Stripe
says that one was paid, and takes it back after a full refund.

1. Activate [Managed Payments](https://dashboard.stripe.com/settings/managed-payments) in your Stripe account.
2. Make the plan and its price, and tell Stripe where your relay is. Try it with a test key first:

   ```sh
   key=sk_test_…; relay=https://relay.example.com; api=https://api.stripe.com/v1
   curl -u $key: $api/products -d name="500 GB every month" -d tax_code=txcd_10000000           # prints prod_…
   curl -u $key: $api/prices -d product=prod_… -d currency=eur -d unit_amount=499 \
     -d "recurring[interval]=month" -d tax_behavior=inclusive                                   # prints price_…
   curl -u $key: $api/webhook_endpoints -d url=$relay/v1/shops/stripe -d api_version=2026-09-30.endive \
     -d "enabled_events[]=invoice.paid" -d "enabled_events[]=charge.refunded" \
     -d "enabled_events[]=charge.dispute.created" -d "enabled_events[]=charge.dispute.closed"   # prints a secret, whsec_…
   ```

3. Set these, together with `FREE_GB`:

   | Setting | |
   |---|---|
   | `STRIPE_KEY` | A [restricted key](https://dashboard.stripe.com/apikeys) that may write Checkout Sessions and read Invoices |
   | `STRIPE_SECRET` | The secret from the last command |
   | `STRIPE_PLANS` | `{"price_…": {"gb": 500, "costs": "€4.99"}}`. The first plan is for sale. Keep old ones in the list for people who have them |

Stripe knows who paid, and for which account. Its messages to the relay hold the buyer's name and address too. The relay
doesn't keep them. When somebody has lost their Mac and their key, put the new account in the subscription's metadata
(`openscreening`): the next months go there.

**App Store.** `APPLE_PRODUCTS` is the credit in GB by product, for example `{"org.example.plan.500": 500}`, and
`APPLE_BUNDLE` is the identifier of the app. A subscription gives credit for each month, other purchases give it for good.
The relay checks Apple's signature itself. Enter `https://<relay>/v1/shops/apple` as the server for App Store
notifications (version 2): Apple reports renewals and refunds there. When somebody restores a purchase on a new Mac, what is
left of it moves to the account there, and renewals follow. `APPLE_SANDBOX=1` also takes test purchases.

Another shop is one more file in `src/shops`.

## How it works

| File | |
|---|---|
| `src/relay.js` | Reads the address, checks the keys and builds the page |
| `src/account.js` | One object for each account: the lines of its Macs, waiting viewers, credit. It sleeps while nobody watches |
| `src/credit.js` | The entries, and the limit on what is given away |
| `src/shops/` | Turns a payment into an entry |

`npm start` runs it on this computer, and `npm test` tests it. Both use Cloudflare's runtime and need no account.
