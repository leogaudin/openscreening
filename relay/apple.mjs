// Checks that Apple signed a purchase: https://developer.apple.com/documentation/appstoreserverapi/jwstransaction
import { X509Certificate, verify } from "node:crypto";
import { Trouble } from "./ledger.mjs";

// The marks Apple puts in the certificates that sign receipts, as bytes: 1.2.840.113635.100.6.11.1 and 1.2.840.113635.100.6.2.1.
const LEAF = Buffer.from("060a2a864886f76364060b01", "hex"), MIDDLE = Buffer.from("060a2a864886f76364060201", "hex");
const json = (part) => JSON.parse(Buffer.from(part, "base64url"));

/** The content of a signed message. `root` is the certificate we trust, whatever the message says. */
export function open(message, root, now = Date.now()) {
  try {
    const [head, body, signature] = message.split("."), { alg, x5c } = json(head);
    const [leaf, middle] = x5c.map((text) => new X509Certificate(Buffer.from(text, "base64")));
    const valid = (cert) => Date.parse(cert.validFrom) <= now && now <= Date.parse(cert.validTo);
    const isApple = alg === "ES256" && middle.ca && !leaf.ca
      && middle.checkIssued(root) && middle.verify(root.publicKey) && leaf.checkIssued(middle) && leaf.verify(middle.publicKey)
      && leaf.raw.includes(LEAF) && middle.raw.includes(MIDDLE) && valid(leaf) && valid(middle)
      && verify("sha256", Buffer.from(`${head}.${body}`), { key: leaf.publicKey, dsaEncoding: "ieee-p1363" }, Buffer.from(signature, "base64url"));
    if (isApple) return json(body);
  } catch {}
  throw new Trouble(403, "signature");
}
