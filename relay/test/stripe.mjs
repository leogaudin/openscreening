// A made-up Stripe: a page to pay on, payments to look up, and signed notices.
import { createHmac } from "node:crypto";
import { createServer } from "node:http";
import { read } from "./mac.mjs";

export async function fakeStripe() {
  const stripe = {
    seen: [], payments: {}, isDown: false, stop: () => server.close(),
    sign(body, { secret = "whsec", age = 0 } = {}) {
      const at = Math.floor(Date.now() / 1000) - age;
      return `t=${at},v1=${createHmac("sha256", secret).update(`${at}.${JSON.stringify(body)}`).digest("hex")},v0=test`;
    },
  };
  const server = createServer(async (req, res) => {
    const { pathname: path, searchParams } = new URL(req.url, "http://stripe"), answer = (status, body) => res.writeHead(status, { "content-type": "application/json" }).end(JSON.stringify(body));
    const fields = req.method === "POST" ? new URLSearchParams((await read(req)).toString()) : searchParams;
    if (stripe.isDown) return answer(500, { error: { type: "api_error" } });
    if (path === "/v1/invoice_payments") {
      const invoice = stripe.payments[fields.get("payment[payment_intent]")];
      return answer(200, { data: invoice && fields.get("expand[]") === "data.invoice" && fields.get("payment[type]") === "payment_intent" ? [{ invoice }] : [] });
    }
    stripe.seen.push({ path, key: req.headers.authorization, ...Object.fromEntries(fields) });
    answer(200, { url: "https://checkout.test/" + stripe.seen.length });
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  return Object.assign(stripe, { address: "http://127.0.0.1:" + server.address().port });
}
