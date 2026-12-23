// Passes films from Macs to browsers. It keeps no film, no film's name and no viewer's address.
//
// A Mac opens one request that never ends (`GET /v1/line`). When a browser wants something, the relay writes a question on that
// line, the Mac sends the answer with a second request (`PUT /v1/answer/<id>`), and its body goes straight to the browser.
import { createHash, randomBytes } from "node:crypto";
import http from "node:http";
import { isIPv6 } from "node:net";
import { pipeline } from "node:stream/promises";
import { promisify } from "node:util";
import { gzip } from "node:zlib";
import { open } from "./apple.mjs";
import { DAY, GB, Trouble } from "./ledger.mjs";
import { message } from "./pages.mjs";

const PAGE_LIMIT = 16e6, BOOK_EVERY = 16e6, QUESTIONS_AT_ONCE = 48, COVER = "cover.jpg";
const alphabet = "abcdefghijklmnopqrstuvwxyz234567";

/** The public name of a Mac, made from its secret. It is part of every link, so nobody can take the address of somebody else's film. */
export function nameOf(secret) {
  const hash = createHash("sha256").update("openscreening relay v1 " + secret).digest();
  return Array.from({ length: 20 }, (_, i) => alphabet[hash[i] & 31]).join("");
}

/** Apple wants a UUID to tie a purchase to an account. */
export function tokenOf(name) {
  const hex = createHash("sha256").update(name).digest("hex");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-4${hex.slice(13, 16)}-8${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

/** `products`: credits by Apple product id. `perAddress`: the most one viewer's address can use up of a Mac's credit in a day. */
export function createRelay({ ledger, player, products = {}, bundle, root, takesSandbox = false, isBehindProxy = false, patience = 20_000, beat = 15_000, perAddress = 50 * GB, newPerAddress = 5 }) {
  const lines = new Map(), today = { until: 0, counts: new Map() };

  /** Counts per address, in memory only, and forgotten every day. */
  function count(what, address, amount) {
    if (Date.now() > today.until) { today.counts.clear(); today.until = Date.now() + DAY; }
    const key = `${what} ${address}`, sum = (today.counts.get(key) ?? 0) + amount;
    today.counts.set(key, sum);
    return sum;
  }

  function addressOf(req) {
    const address = (isBehindProxy && req.headers["x-forwarded-for"]?.split(",").at(-1).trim()) || req.socket.remoteAddress || "";
    // A home gets a whole block of IPv6 addresses.
    return isIPv6(address) && !address.startsWith("::ffff:") ? address.split(":").slice(0, 4).join(":") : address;
  }

  // ---- The Mac's side

  function signIn(req) {
    const secret = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(req.headers.authorization ?? "")?.[1];
    if (!secret) throw new Trouble(401, "secret");
    const name = nameOf(secret);
    if (!ledger.account(name)) {
      if (count("new", addressOf(req), 1) > newPerAddress) throw new Trouble(429, "accounts");
      ledger.open(name);
    }
    return name;
  }

  function openLine(name, res) {
    const line = { res, heard: Date.now(), open: new Map() };
    lines.get(name)?.res.end();
    lines.set(name, line);
    res.writeHead(200, { "content-type": "application/x-ndjson", "cache-control": "no-store", "x-accel-buffering": "no" });
    res.write("\n");
    const pulse = setInterval(() => res.write("\n"), beat);
    res.on("close", () => {
      clearInterval(pulse);
      if (lines.get(name) === line) lines.delete(name);
      for (const question of line.open.values()) question.fail(new Trouble(503, "asleep"));
    });
  }

  /** Asks a Mac for a file or a part of one, and gives the answer to `take`. */
  function ask(name, { film, file, range }, res, take) {
    const line = lines.get(name);
    if (!line) throw new Trouble(503, "asleep");
    if (line.open.size >= QUESTIONS_AT_ONCE) throw new Trouble(503, "busy");
    return new Promise((resolve, reject) => {
      const id = randomBytes(12).toString("base64url"), asked = Date.now();
      let timer;
      const settle = (end) => (value) => { clearTimeout(timer); res.off("close", left); line.open.delete(id); end(value); };
      const question = { take, done: settle(resolve), fail: settle(reject) };
      const left = () => question.fail(new Trouble(499, "left"));
      const wait = () => { timer = setTimeout(() => {
        // A slow Mac is still busy with other answers: this one will come.
        if (line.heard > Math.max(asked, Date.now() - patience)) return wait();
        // Not a word since the question: the Mac went to sleep without closing the line.
        question.fail(new Trouble(504, "asleep"));
        line.res.destroy();
      }, patience); };
      wait();
      question.taken = () => clearTimeout(timer);
      res.on("close", left);
      line.open.set(id, question);
      line.res.write(JSON.stringify({ id, film, file, ...(range && { range }) }) + "\n");
    });
  }

  async function answer(name, id, req, res) {
    const line = lines.get(name), question = line?.open.get(id);
    // The viewer has left. Closing the connection stops the upload.
    if (!question || question.isTaken) return res.writeHead(410, { connection: "close" }).end(() => req.destroy());
    question.isTaken = true;
    question.taken();
    line.heard = Date.now();
    if (req.method === "DELETE") { question.fail(new Trouble(404, "missing")); return res.writeHead(204).end(); }
    const length = Number(req.headers["content-length"] ?? NaN), part = /^bytes (\d+)-(\d+)\/\d+$/.exec(req.headers["content-range"] ?? "");
    try {
      if (!Number.isInteger(length) || (part && part[2] - part[1] + 1 !== length)) throw new Trouble(502, "length");
      req.setTimeout(60_000, () => req.destroy());
      await question.take(req, { length, range: part?.[0] });
      question.done();
      res.writeHead(204).end();
    } catch (error) {
      question.fail(error);
      res.headersSent || res.writeHead(410, { connection: "close" }).end(() => req.destroy());
    }
  }

  // ---- The viewer's side

  /** Counts what passes, and stops when the credit is used up. */
  function meter(name, address) {
    let open = 0;
    const line = lines.get(name);
    const book = () => { if (open) ledger.sent(name, open); open = 0; };
    return async function* (body) {
      try {
        for await (const piece of body) {
          open += piece.length;
          line.heard = Date.now();
          if (count(name, address, piece.length) > perAddress) throw new Trouble(429, "address");
          if (open >= BOOK_EVERY) { book(); if (ledger.account(name).balance <= 0) throw new Trouble(503, "credit"); }
          yield piece;
        }
      } finally { book(); }
    };
  }

  function check(name) {
    const account = ledger.account(name);
    if (!account || account.blocked) throw new Trouble(404, "missing");
    if (account.balance <= 0) throw new Trouble(503, "credit");
  }

  async function showPage(name, film, req, res) {
    check(name);
    const text = await ask(name, { film, file: "film.json" }, res, async (body, { length }) => {
      if (length > PAGE_LIMIT) throw new Trouble(502, "length");
      const pieces = [];
      for await (const piece of meter(name, addressOf(req))(body)) pieces.push(piece);
      res.film = Buffer.concat(pieces).toString();
    }).then(() => res.film);
    let sealed;
    try { sealed = JSON.parse(text); } catch { throw new Trouble(502, "film"); }
    // The page is always our own: a Mac can only fill in data. The key is there only if anyone may watch.
    const { v, details, lock, key } = sealed;
    if (typeof details !== "string" || (key !== undefined && !/^[A-Za-z0-9+/]{43}=$/.test(key))) throw new Trouble(502, "film");
    const data = JSON.stringify({ v, files: film + ".files", details, lock, key }).replaceAll("<", "\\u003c");
    const head = headOf(sealed, `${isBehindProxy ? "https" : "http"}://${req.headers.host}/${name}/${film}.files/${COVER}`);
    await send(req, res, 200, player.replace(/%(HEAD|FILM)%/g, (_, mark) => (mark === "HEAD" ? head : data)), key && { "x-robots-tag": "all" });
  }

  /** Only a film that anyone can watch shows its title and cover to search engines and chat apps. */
  function headOf({ key, title, note }, cover) {
    if (!key) return `<title>Private screening</title>\n<meta name="robots" content="noindex">`;
    const text = (value) => String(value ?? "").slice(0, 300).replace(/[&<>"]/g, (c) => `&#${c.charCodeAt(0)};`);
    const about = { "og:title": text(title), "og:type": "video.other", "og:description": text(note), "og:image": text(cover) };
    return [`<title>${text(title)}</title>`, ...Object.entries(about).filter(([, value]) => value).map(([what, value]) => `<meta property="${what}" content="${value}">`),
      `<meta name="twitter:card" content="summary_large_image">`].join("\n");
  }

  function sendFile(name, film, file, req, res) {
    check(name);
    const range = /^bytes=\d+-\d*$/.exec(req.headers.range ?? "")?.[0];
    return ask(name, { film, file, range }, res, (body, { length, range }) => {
      res.writeHead(range ? 206 : 200, { ...safe, "content-type": file === COVER ? "image/jpeg" : "application/octet-stream", "content-length": length, "accept-ranges": "bytes", "cache-control": "private, max-age=3600", ...(range && { "content-range": range }) });
      return pipeline(body, meter(name, addressOf(req)), res);
    });
  }

  const safe = { "x-content-type-options": "nosniff", "referrer-policy": "no-referrer", "x-robots-tag": "noindex" };

  async function send(req, res, status, html, headers = {}) {
    const zips = /\bgzip\b/.test(req.headers["accept-encoding"] ?? ""), body = zips ? await promisify(gzip)(html) : Buffer.from(html);
    res.writeHead(status, { ...safe, "content-type": "text/html; charset=utf-8", "cache-control": "no-store", vary: "accept-encoding", "content-length": body.length, ...(zips && { "content-encoding": "gzip" }), ...headers });
    res.end(req.method === "HEAD" ? undefined : body);
  }

  // ---- Purchases

  const read = async (req) => {
    let text = "";
    for await (const piece of req) if ((text += piece).length > 1e5) throw new Trouble(413, "length");
    try { return JSON.parse(text); } catch { throw new Trouble(400, "json"); }
  };

  function sale(message) {
    const it = open(message, root);
    if (it.bundleId !== bundle || !(it.environment === "Production" || (takesSandbox && ["Sandbox", "Xcode"].includes(it.environment)))) throw new Trouble(403, "app");
    return it;
  }

  function buy(name, message) {
    const it = sale(message), credits = products[it.productId];
    if (!credits) throw new Trouble(400, "product");
    if (it.appAccountToken?.toLowerCase() !== tokenOf(name)) throw new Trouble(403, "account");
    if (it.revocationDate) throw new Trouble(409, "refunded");
    // Sent twice, it still counts once.
    ledger.buy(name, it.transactionId, credits * GB * (it.quantity ?? 1));
  }

  /** App Store Server Notifications: only refunds matter here. */
  function hear(message) {
    const { notificationType: type, data } = open(message, root);
    if (type === "REFUND" || type === "REFUND_REVERSED") ledger.refund(sale(data.signedTransactionInfo).transactionId, type === "REFUND_REVERSED");
  }

  // ---- Requests

  async function route(req, res) {
    const path = new URL(req.url, "http://relay").pathname, is = (method, pattern) => req.method === method && pattern.exec(path);
    const json = (body) => res.writeHead(200, { "content-type": "application/json", "cache-control": "no-store" }).end(JSON.stringify(body));
    let found;
    if (is("GET", /^\/health$/)) return json({ macs: lines.size });
    if (path.startsWith("/v1/")) {
      if (is("POST", /^\/v1\/apple$/)) { hear((await read(req)).signedPayload); return json({}); }
      const name = signIn(req);
      if (is("GET", /^\/v1\/line$/)) return openLine(name, res);
      if ((found = /^\/v1\/answer\/([\w-]{16})$/.exec(path)) && ["PUT", "DELETE"].includes(req.method)) return answer(name, found[1], req, res);
      if (is("POST", /^\/v1\/credit$/)) buy(name, (await read(req)).transaction);
      else if (!is("GET", /^\/v1\/account$/)) throw new Trouble(404, "path");
      ledger.welcome(name);
      const { balance, blocked } = ledger.account(name);
      return json({ name, token: tokenOf(name), balance, blocked, products });
    }
    if (!["GET", "HEAD"].includes(req.method)) throw new Trouble(405, "method");
    if ((found = /^\/([a-z2-7]{20})\/([a-z0-9-]{8,100})$/.exec(path))) return showPage(found[1], found[2], req, res);
    if ((found = /^\/([a-z2-7]{20})\/([a-z0-9-]{8,100})\.files\/([a-z0-9][a-z0-9.-]{0,60})$/.exec(path)) && found[3] !== "film.json") return sendFile(found[1], found[2], found[3], req, res);
    throw new Trouble(404, "missing");
  }

  const server = http.createServer((req, res) => {
    route(req, res).catch(async (error) => {
      if (!(error instanceof Trouble) && !["ERR_STREAM_PREMATURE_CLOSE", "ECONNRESET", "ABORT_ERR"].includes(error.code)) console.error(error);
      if (res.headersSent || res.destroyed) return res.destroy();
      const { status = 500, code = "relay" } = error instanceof Trouble ? error : {};
      const wantsPage = !req.url.startsWith("/v1/") && !req.url.includes(".files/");
      if (wantsPage) return send(req, res, status, message(code), status === 503 || status === 504 ? { "retry-after": "15" } : {});
      res.writeHead(status, { "content-type": "application/json", ...safe }).end(JSON.stringify({ error: code }));
    });
  });
  // Lines stay open for days, and a slow Mac may need long for an answer.
  Object.assign(server, { requestTimeout: 0, keepAliveTimeout: 75_000 });
  return server;
}
