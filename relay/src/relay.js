// Passes films from Macs to browsers. It keeps no film, no film's name and no viewer's address.
//
// A Mac keeps a WebSocket open (`/v1/line`). When a browser wants something, the relay sends a question there, the Mac answers
// with a request of its own (`PUT /v1/answer/<id>`), and its body goes straight to the browser.
import { waitUntil } from "cloudflare:workers";
import { GB, planOf } from "./credit.js";
import { message } from "./messages.js";
import { isSame, nameOf } from "./names.js";
import player from "./player.html";
import * as apple from "./shops/apple.js";
import * as stripe from "./shops/stripe.js";
import { Trouble } from "./trouble.js";

export { Account, Till } from "./account.js";

const PAGE_LIMIT = 16e6, COVER = "cover.jpg", SAFE = { "x-content-type-options": "nosniff", "referrer-policy": "no-referrer", "x-robots-tag": "noindex" };

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    try { return await (pathname.startsWith("/v1/") ? serveMac : pathname.startsWith("/shop/") ? serveBuyer : serveViewer)(request, env, pathname); }
    catch (error) {
      const answer = Trouble.answer(error);
      if (pathname.startsWith("/v1/") || pathname.includes(".files/")) return answer;
      return html(message((await answer.json()).error), { status: answer.status, headers: [503, 504].includes(answer.status) ? { "retry-after": "15" } : {} });
    }
  },
};

const accountOf = (env, name) => env.ACCOUNTS.get(env.ACCOUNTS.idFromName(name));
const html = (text, { status = 200, headers } = {}) => new Response(text, { status, headers: { ...SAFE, "content-type": "text/html; charset=utf-8", "cache-control": "no-store", ...headers } });

// ---- The Mac's side

async function serveMac(request, env, path) {
  let found;
  if ((found = /^\/v1\/accounts\/([a-z2-7]{20})(\/credit|\/blocked)?$/.exec(path))) return manage(request, env, found[1], found[2]);
  if (path === "/v1/shops/apple" && request.method === "POST") return Response.json(await sell(await apple.read(await json(request), env), env, request.url));
  if (path === "/v1/shops/stripe" && request.method === "POST") return Response.json(await sell(await stripe.read(await text(request), request.headers.get("stripe-signature"), env), env, request.url));

  if (env.OPEN_TO !== "anyone") {
    if (!env.ACCESS_KEY) throw new Trouble(503, "setup");
    if (!isSame(request.headers.get("x-access-key"), env.ACCESS_KEY)) throw new Trouble(401, "key");
  }
  const secret = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(request.headers.get("authorization") ?? "")?.[1];
  if (!secret) throw new Trouble(401, "secret");
  const name = nameOf(secret), account = accountOf(env, name), pass = (to) => account.fetch(new Request("https://account" + to, request));
  if ((found = /^\/v1\/answer\/([\w-]{36})$/.exec(path)) && ["PUT", "DELETE"].includes(request.method)) return pass("/answer/" + found[1]);
  const address = request.headers.get("cf-connecting-ip");
  if (path === "/v1/account/purchase" && request.method === "POST") {
    // Apple's signature shows who bought it. This is how a plan comes back after its Mac is lost.
    const bought = apple.read({ transaction: (await json(request)).transaction }, env), mine = await account.signIn(address), sold = await sell(bought, env, request.url);
    if (mine.blocked || sold.blocked) throw new Trouble(403, "blocked");
    await move(bought, name, env);
    return Response.json(describe(name, await account.state(), env, request.url));
  }
  if (path === "/v1/account" && request.method === "DELETE") {
    await account.delete();
    return new Response(null, { status: 204 });
  }
  if (request.method !== "GET") throw new Trouble(404, "path");
  if (path === "/v1/account") return Response.json(describe(name, await account.signIn(address), env, request.url));
  if (path === "/v1/line" && request.headers.get("upgrade") === "websocket") {
    await account.signIn(address);
    return pass("/line" + new URL(request.url).search);
  }
  throw new Trouble(404, "path");
}

/** What the app hears about its account, and where it can get more credit. */
function describe(name, state, env, here) {
  const plan = stripe.offer(env), shop = plan ? new URL("/shop/" + name, here).href : env.SHOP?.replace("{account}", name);
  return { name, ...state, shop, plan, apple: apple.offer(name, env), terms: env.TERMS, privacy: env.PRIVACY };
}

async function text(request) {
  if (!(Number(request.headers.get("content-length")) <= 1e6)) throw new Trouble(413, "length");
  return request.text();
}

async function json(request) {
  try { return JSON.parse(await text(request)); } catch (error) { throw error instanceof Trouble ? error : new Trouble(400, "json"); }
}

/** For whoever runs this relay, and for shops outside of it: look at an account, add credit, take it back, block. */
async function manage(request, env, name, what) {
  if (!env.ADMIN_KEY || !isSame(request.headers.get("authorization"), "Bearer " + env.ADMIN_KEY)) throw new Trouble(401, "key");
  const account = accountOf(env, name), orders = {
    "GET": () => account.state(),
    "PUT/credit": async () => {
      const { ref, gb, until = null } = await json(request), end = until && Date.parse(until);
      if (typeof ref !== "string" || !(gb >= 0) || Number.isNaN(end)) throw new Trouble(400, "credit");
      return account.add(ref, Math.round(gb * GB), end);
    },
    "DELETE/credit": () => {
      const ref = new URL(request.url).searchParams.get("ref");
      if (!ref) throw new Trouble(400, "credit");
      return account.void(ref, true);
    },
    "PUT/blocked": async () => account.block((await json(request)).why || null),
  };
  const order = orders[request.method + (what ?? "")], state = await order?.();
  if (!state) throw new Trouble(404, order ? "account" : "path");
  return Response.json({ name, ...state });
}

async function sell({ name, ref, bytes, until = null, isVoid }, env, here) {
  const account = accountOf(env, name), state = isVoid === undefined ? await account.add(ref, bytes, until) : await account.void(ref, isVoid);
  if (!state) throw new Trouble(404, "account");
  const owner = await move({ name, ref }, undefined, env);
  return describe(owner, owner === name ? state : await accountOf(env, owner).state(), env, here);
}

/** Brings a plan, and what is left of it, to the account `to`, or to where it has moved before. Returns the name of its owner. */
function move({ name, ref }, to, env) {
  const plan = planOf(ref), work = (async () => {
    const taken = await accountOf(env, name).take(plan, to), { from, entries } = taken;
    if (!(to = taken.to)) return name;
    if (from && from !== to) entries.push(...(await accountOf(env, from).take(plan, to)).entries);
    await accountOf(env, to).receive(plan, entries);
    return to;
  })();
  // Whoever asked may hang up halfway: the credit still has to arrive.
  waitUntil(work);
  return work;
}

/** Sends the owner of an account to the page where they can pay. The app opens this address. */
async function serveBuyer(request, env, path) {
  if (path === "/shop/thanks") return html(message("paid"));
  const name = /^\/shop\/([a-z2-7]{20})$/.exec(path)?.[1], state = name && (await accountOf(env, name).state());
  if (!state || state.blocked) throw new Trouble(404, "account");
  return new Response(null, { status: 303, headers: { ...SAFE, "cache-control": "no-store", location: await stripe.checkout(name, env, new URL("/shop/thanks", request.url).href) } });
}

// ---- The viewer's side

async function serveViewer(request, env, path) {
  if (!["GET", "HEAD"].includes(request.method)) throw new Trouble(405, "method");
  const [, name, film, file = "film.json"] = /^\/([a-z2-7]{20})\/([a-z0-9-]{8,100})(?:\.files\/([a-z0-9][a-z0-9.-]{0,60}))?$/.exec(path) ?? [];
  if (!name || path.endsWith("/film.json")) throw new Trouble(404, "missing");
  const answer = await accountOf(env, name).fetch(new Request(`https://account/film/${film}/${file}`, { headers: request.headers, signal: request.signal }));
  if (!answer.ok) throw new Trouble(answer.status, (await answer.json()).error);
  if (file === "film.json") return showPage(await sealed(answer), new URL(`${path}.files/${COVER}`, request.url).href, film);
  const headers = { ...Object.fromEntries(answer.headers), ...SAFE, "content-type": file === COVER ? "image/jpeg" : "application/octet-stream", "cache-control": "private, max-age=3600" };
  return new Response(answer.body, { status: answer.status, headers });
}

async function sealed(answer) {
  if (Number(answer.headers.get("content-length")) > PAGE_LIMIT) throw new Trouble(502, "length");
  try { return await answer.json(); } catch { throw new Trouble(502, "film"); }
}

/** The page is always our own: a Mac can only fill in data. The key is there only if anyone may watch. */
function showPage({ v, details, lock, key, title, note }, cover, film) {
  if (typeof details !== "string" || (key !== undefined && !/^[A-Za-z0-9+/]{43}=$/.test(key))) throw new Trouble(502, "film");
  const data = JSON.stringify({ v, files: film + ".files", details, lock, key }).replaceAll("<", "\\u003c"), head = key ? card(title, note, cover) : HIDDEN;
  return html(player.replace(/%(HEAD|FILM)%/g, (_, mark) => (mark === "HEAD" ? head : data)), { headers: key && { "x-robots-tag": "all" } });
}

const HIDDEN = `<title>Private screening</title>\n<meta name="robots" content="noindex">`;

/** Only a film that anyone can watch shows its title and cover to search engines and chat apps. */
function card(...texts) {
  const [title, note, cover] = texts.map((text) => String(text ?? "").slice(0, 300).replace(/[&<>"]/g, (c) => `&#${c.charCodeAt(0)};`));
  const about = Object.entries({ "og:title": title, "og:type": "video.other", "og:description": note, "og:image": cover }).filter(([, value]) => value);
  return [`<title>${title}</title>`, ...about.map(([what, value]) => `<meta property="${what}" content="${value}">`), `<meta name="twitter:card" content="summary_large_image">`].join("\n");
}
