// Credit bought in the App Store. Apple signs every purchase, and says which account it is for.
// https://developer.apple.com/documentation/appstoreserverapi/jwstransaction
import { X509Certificate, verify } from "node:crypto";
import { GB, GRACE } from "../credit.js";
import { nameOfToken, tokenOf } from "../names.js";
import { Trouble } from "../trouble.js";
import root from "./apple-root-g3.pem";

// The marks Apple puts in the certificates that sign receipts, as bytes: 1.2.840.113635.100.6.11.1 and 1.2.840.113635.100.6.2.1.
const LEAF = Buffer.from("060a2a864886f76364060b01", "hex"), MIDDLE = Buffer.from("060a2a864886f76364060201", "hex");
const json = (part) => JSON.parse(Buffer.from(part, "base64url"));

/** What the app needs to offer credit: GB by product, and the token that ties a purchase to this account. */
export const offer = (name, env) => (env.APPLE_PRODUCTS ? { token: tokenOf(name), products: JSON.parse(env.APPLE_PRODUCTS) } : undefined);

/** The content of a signed message. We trust one root certificate, whatever the message says. */
function open(message, env, now = Date.now()) {
  try {
    const [head, body, signature] = message.split("."), { alg, x5c } = json(head), top = new X509Certificate(env.APPLE_ROOT || root);
    const [leaf, middle] = x5c.map((text) => new X509Certificate(Buffer.from(text, "base64")));
    const valid = (cert) => Date.parse(cert.validFrom) <= now && now <= Date.parse(cert.validTo);
    const isApple = alg === "ES256" && middle.ca && !leaf.ca
      && middle.checkIssued(top) && middle.verify(top.publicKey) && leaf.checkIssued(middle) && leaf.verify(middle.publicKey)
      && Buffer.from(leaf.raw).includes(LEAF) && Buffer.from(middle.raw).includes(MIDDLE) && valid(leaf) && valid(middle)
      && verify("sha256", Buffer.from(`${head}.${body}`), { key: leaf.publicKey.export({ type: "spki", format: "pem" }), dsaEncoding: "ieee-p1363" }, Buffer.from(signature, "base64url"));
    if (isApple) return json(body);
  } catch {}
  throw new Trouble(403, "signature");
}

/** What a notice from Apple means here: a new purchase or a new month (undefined), or money that went back and returned. */
const MEANS = { SUBSCRIBED: undefined, DID_RENEW: undefined, ONE_TIME_CHARGE: undefined, REFUND: true, REFUND_REVERSED: false };

/** Reads a purchase from the app (`transaction`), or a notice from Apple (`signedPayload`). A month of a plan ends, other credit stays. */
export function read({ transaction, signedPayload }, env) {
  const products = JSON.parse(env.APPLE_PRODUCTS || "{}"), notice = signedPayload && open(signedPayload, env), isVoid = MEANS[notice?.notificationType];
  if (notice && !(notice.notificationType in MEANS)) throw new Trouble(202, "ignored");
  const it = open(notice ? notice.data.signedTransactionInfo : transaction, env), name = nameOfToken(it.appAccountToken), credit = products[it.productId];
  if (it.bundleId !== env.APPLE_BUNDLE || !(it.environment === "Production" || (env.APPLE_SANDBOX && ["Sandbox", "Xcode"].includes(it.environment)))) throw new Trouble(403, "app");
  if (!name) throw new Trouble(403, "account");
  if (!credit) throw new Trouble(400, "product");
  if (isVoid === undefined && it.revocationDate) throw new Trouble(409, "refunded");
  return { name, ref: `apple ${it.originalTransactionId ?? it.transactionId} ${it.transactionId}`, bytes: credit * GB * (it.quantity ?? 1), until: it.expiresDate && it.expiresDate + GRACE, isVoid };
}
