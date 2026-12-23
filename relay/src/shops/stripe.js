// A monthly plan, sold on a page of Stripe. Stripe is the seller: it takes care of taxes, receipts and cancelling.
// Every paid month arrives here as a signed notice, and becomes credit that ends with the month. Who paid is in those notices
// too. We don't keep it.
import { createHmac } from "node:crypto";
import { GB } from "../credit.js";
import { isSame } from "../names.js";
import { Trouble } from "../trouble.js";

const VERSION = "2026-09-30.endive", MANAGE = "https://app.link.com", DAY = 864e5;
/** Stripe charges for a new month an hour or more after it began, and tries again if a card fails. Films go on meanwhile. */
const GRACE = 3 * DAY;
/** Older notices could be copies that somebody sends again. Seconds. */
const FRESH = 300;

const plansOf = (env) => JSON.parse(env.STRIPE_PLANS || "{}");
/** Without `FREE_GB` nothing is counted, so there is nothing to sell. */
const isOpen = (env) => Boolean(env.FREE_GB && env.STRIPE_KEY && env.STRIPE_PLANS);

/** What the app shows: the first plan is for sale. The others are for people who already have them. */
export const offer = (env) => (isOpen(env) ? { ...Object.values(plansOf(env))[0], manage: MANAGE } : undefined);

async function ask(env, path, fields, method = "GET") {
  const text = new URLSearchParams(fields).toString(), isPost = method === "POST";
  const headers = { authorization: "Bearer " + env.STRIPE_KEY, "stripe-version": VERSION, ...(isPost && { "content-type": "application/x-www-form-urlencoded" }) };
  try {
    const answer = await fetch(`${env.STRIPE_ADDRESS || "https://api.stripe.com"}/v1/${path}${isPost ? "" : "?" + text}`, { method, headers, body: isPost ? text : undefined });
    if (answer.ok) return await answer.json();
    const { error } = await answer.json();
    console.error("Stripe:", answer.status, error?.type, error?.code, error?.param);
  } catch (error) { console.error("Stripe:", error.message); }
  throw new Trouble(502, "shop");
}

/** The address of the page where this account can pay. */
export async function checkout(name, env, thanks) {
  if (!isOpen(env)) throw new Trouble(404, "missing");
  const { url } = await ask(env, "checkout/sessions", {
    "mode": "subscription", "line_items[0][price]": Object.keys(plansOf(env))[0], "line_items[0][quantity]": 1,
    "managed_payments[enabled]": true, "subscription_data[metadata][openscreening]": name, "success_url": thanks,
  }, "POST");
  return url;
}

/** https://docs.stripe.com/webhooks#verify-manually */
function open(text, signature, env, now = Date.now()) {
  const parts = (signature ?? "").split(",").map((part) => part.split("=")), at = parts.find(([key]) => key === "t")?.[1];
  const right = env.STRIPE_SECRET && createHmac("sha256", env.STRIPE_SECRET).update(`${at}.${text}`).digest("hex");
  if (!right || !(Math.abs(now / 1000 - at) <= FRESH) || !parts.some(([key, value]) => key === "v1" && isSame(value, right))) throw new Trouble(403, "signature");
  return JSON.parse(text);
}

const accountOf = (invoice) => invoice?.parent?.subscription_details?.metadata?.openscreening;
const refOf = (invoice) => "stripe " + invoice.id;
/** Whether a notice takes credit back (true) or returns it (false). Other notices don't matter here. */
const takesBack = ({ type, data: { object: it } }) => ({ "charge.refunded": it.refunded || undefined, "charge.dispute.created": true, "charge.dispute.closed": it.status === "won" ? false : undefined })[type];

/** Reads a notice from Stripe. */
export async function read(text, signature, env) {
  const notice = open(text, signature, env), it = notice.data.object, ignored = new Trouble(202, "ignored");
  if (notice.type === "invoice.paid") {
    const name = accountOf(it), plans = plansOf(env), lines = it.lines.data.filter((line) => line.amount > 0 && plans[line.pricing?.price_details?.price]);
    // The same Stripe account may sell other things.
    if (!name) throw ignored;
    if (!lines.length) throw new Trouble(400, "product");
    const gb = lines.reduce((sum, line) => sum + plans[line.pricing.price_details.price].gb * line.quantity, 0);
    return { name, ref: refOf(it), bytes: gb * GB, until: Math.max(...lines.map((line) => line.period.end)) * 1000 + GRACE };
  }
  const isVoid = takesBack(notice);
  if (isVoid === undefined || !it.payment_intent) throw ignored;
  // A refund only names the payment. Stripe knows which month it was for.
  const { data: [payment] } = await ask(env, "invoice_payments", { "payment[type]": "payment_intent", "payment[payment_intent]": it.payment_intent, "expand[]": "data.invoice" });
  const name = accountOf(payment?.invoice);
  if (!name) throw ignored;
  return { name, ref: refOf(payment.invoice), isVoid };
}
