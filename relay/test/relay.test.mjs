// Runs the relay in Cloudflare's own runtime on this computer, and talks to it as a Mac, a viewer and an operator.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import { after, test } from "node:test";
import { default as runtime } from "workerd";
import { GB } from "../src/credit.js";
import { nameOf, nameOfToken, tokenOf } from "../src/names.js";
import { fakeApple } from "./apple.mjs";
import { call, mac, read } from "./mac.mjs";
import { fakeStripe } from "./stripe.mjs";

const here = join(import.meta.dirname, ".."), player = readFileSync(join(here, "src/player.html"), "utf8"), apple = fakeApple(), ends = [];
after(() => ends.forEach((end) => end()));

const freePort = () => new Promise((done) => { const server = createServer().listen(0, "127.0.0.1", () => { const { port } = server.address(); server.close(() => done(port)); }); });

/** A relay of its own. Without settings of a test it is open to anyone and gives everybody 5 GB. */
async function start(settings = {}) {
  const folder = mkdtempSync(join(tmpdir(), "relay-")), port = await freePort(), base = "http://127.0.0.1:" + port;
  const env = { OPEN_TO: "anyone", FREE_GB: "5", FREE_GB_A_DAY: "1000", ADMIN_KEY: "boss", APPLE_PRODUCTS: '{"ten":10}', APPLE_BUNDLE: "app", APPLE_ROOT: apple.root.toString(), ...settings };
  const child = spawn(runtime.default, ["serve", "--experimental", "test/relay.capnp", `--socket-addr=http=127.0.0.1:${port}`, `--directory-path=data=${folder}`], { cwd: here, env, stdio: ["ignore", "inherit", "inherit"] });
  ends.push(() => { child.kill("SIGKILL"); rmSync(folder, { recursive: true }); });
  for (let i = 0; i < 400; i++) if (await call(base, "GET", "/").catch(() => new Promise((r) => setTimeout(r, 25)))) break;
  const json = async (method, path, headers, body) => { const res = await call(base, method, path, { headers, body: body && JSON.stringify(body) }); return { status: res.statusCode, ...JSON.parse(await read(res)) }; };
  const person = async (headers = {}) => {
    const secret = randomBytes(32).toString("base64url"), signed = { authorization: "Bearer " + secret, ...headers }, account = () => json("GET", "/v1/account", signed);
    return { secret, account, ...(await account()), mac: (files, options) => mac(base, signed, files, options), signed };
  };
  return { base, folder, json, person, get: (path, headers) => call(base, "GET", path, { headers }), manage: (method, path, body) => json(method, "/v1/accounts/" + path, { authorization: "Bearer boss" }, body) };
}

const page = Buffer.from(JSON.stringify({ v: 1, files: "evil", details: "TE9DS0VE</script><script>alert(1)</script>", extra: "x" }));
const video = randomBytes(300_000), library = (film, file) => ({ "film.json": page, "1080.bin": video })[file], FILM = "abcdefgh1234";
const until = async (is) => { for (let i = 0; i < 1000 && !(await is()); i++) await new Promise((r) => setTimeout(r, 10)); assert.ok(await is()); };
const shared = await start();

test("shows our own page, filled in with locked data only", async () => {
  const p = await shared.person();
  await p.mac(library);
  const res = await shared.get(`/${p.name}/${FILM}`), html = (await read(res)).toString();
  assert.equal(res.statusCode, 200);
  assert.match(res.headers["content-type"], /text\/html/);
  assert.ok(html.includes(`"files":"${FILM}.files"`) && html.includes("TE9DS0VE\\u003c/script>") && html.includes("<title>Private screening</title>"));
  assert.ok(!html.includes("evil") && !html.includes('"extra"') && !html.includes('"key":'));
  assert.equal(res.headers["x-robots-tag"], "noindex");
  assert.equal(html.split("</script>").length, player.split("</script>").length);
});

test("a film for anyone shows its title and cover to chat apps, and nothing else from the Mac", async () => {
  const p = await shared.person(), key = randomBytes(32).toString("base64"), cover = randomBytes(5000);
  const film = { v: 1, details: "TE9DS0VE", key, title: 'Me & "you"</title><script>alert(1)</script>', note: "x".repeat(5000) };
  await p.mac((slug, file) => ({ "film.json": Buffer.from(JSON.stringify(slug === "bad-key-1234" ? { ...film, key: "<script>" } : film)), "cover.jpg": cover })[file]);
  const res = await shared.get(`/${p.name}/${FILM}`), html = (await read(res)).toString();
  assert.ok(html.includes(`"key":"${key}"`) && html.includes("<title>Me &#38; &#34;you&#34;&#60;/title&#62;"));
  assert.ok(html.includes(`og:image" content="${shared.base}/${p.name}/${FILM}.files/cover.jpg"`));
  assert.ok((await read(await shared.get(`/${p.name}/${FILM}`, { "x-forwarded-proto": "https" }))).toString().includes(`og:image" content="${shared.base.replace("http", "https")}/`));
  assert.equal(html.match(/og:description" content="(x+)"/)[1].length, 300);
  assert.equal(html.split("</script>").length, player.split("</script>").length);
  assert.equal(res.headers["x-robots-tag"], "all");
  const image = await shared.get(`/${p.name}/${FILM}.files/cover.jpg`);
  assert.equal(image.headers["content-type"], "image/jpeg");
  assert.ok((await read(image)).equals(cover));
  assert.equal((await shared.get(`/${p.name}/bad-key-1234`)).statusCode, 502);
});

test("passes files and parts of files on unchanged, and counts them", async () => {
  const p = await shared.person(), { seen } = await p.mac(library);
  const part = await shared.get(`/${p.name}/${FILM}.files/1080.bin`, { range: "bytes=1000-200999" });
  assert.equal(part.statusCode, 206);
  assert.equal(part.headers["content-range"], "bytes 1000-200999/300000");
  assert.equal(part.headers["content-length"], "200000");
  assert.ok((await read(part)).equals(video.subarray(1000, 201_000)));
  const whole = await shared.get(`/${p.name}/${FILM}.files/1080.bin`);
  assert.equal(whole.statusCode, 200);
  assert.ok((await read(whole)).equals(video));
  assert.deepEqual(seen.map((q) => q.range), ["bytes=1000-200999", undefined]);
  await until(async () => (await p.account()).left === 5 * GB - 500_000);
});

test("says so when there is nothing to show", async () => {
  const p = await shared.person(), asleep = await shared.get(`/${p.name}/${FILM}`);
  assert.equal(asleep.statusCode, 503);
  assert.match((await read(asleep)).toString(), /computer is offline/);
  const m = await p.mac(() => undefined);
  assert.equal((await shared.get(`/${p.name}/${FILM}`)).statusCode, 404);
  assert.equal((await shared.get(`/${p.name}/${FILM}.files/film.json`)).statusCode, 404);
  assert.equal((await shared.get(`/${"a".repeat(20)}/${FILM}`)).statusCode, 404);
  for (const path of ["/", "/v1/line", "/v1/x", "/x/../../etc/passwd", `/${p.name}/${FILM}.files/..%2fdata`]) assert.ok([401, 404].includes((await shared.get(path)).statusCode), path);
  assert.equal(m.seen.length, 1);
});

test("a big film passes at full speed", async () => {
  const p = await shared.person(), size = 400_000_000, block = randomBytes(1_000_000), hash = createHash("sha256"), wanted = createHash("sha256");
  await p.mac(() => Object.assign(() => Readable.from((function* () { for (let i = 0; i < size / block.length; i++) yield block; })()), { size }));
  for (let i = 0; i < size / block.length; i++) wanted.update(block);
  const began = Date.now();
  for await (const piece of await shared.get(`/${p.name}/${FILM}.files/big.bin`)) hash.update(piece);
  console.log(`# ${Math.round((size * 8) / 1000 / (Date.now() - began))} Mbit/s`);
  assert.equal(hash.digest("hex"), wanted.digest("hex"));
});

test("a viewer who leaves stops the upload and costs only what was sent", async () => {
  const p = await shared.person();
  let sent = 0;
  const m = await p.mac(() => Object.assign(() => Readable.from((async function* () { for (;;) { sent += 100_000; yield Buffer.alloc(100_000); await new Promise((r) => setTimeout(r, 1)); } })()), { size: 4e9 }));
  const res = await shared.get(`/${p.name}/${FILM}.files/big.bin`);
  await new Promise((done) => { let got = 0; res.on("data", (piece) => { if ((got += piece.length) > 3e6) { res.destroy(); done(); } }); res.on("error", () => {}); });
  await until(() => m.results.length === 1);
  assert.ok(sent < 50e6, `${sent}`);
  const cost = 5 * GB - (await p.account()).left;
  assert.ok(cost >= 3e6 && cost < 50e6, `${cost}`);
});

test("a viewer who leaves before the answer doesn't block the Mac", async () => {
  const p = await shared.person(), m = await p.mac(library, { silent: true }), left = shared.get(`/${p.name}/${FILM}.files/1080.bin`).catch(() => {});
  await until(() => m.seen.length === 1);
  const { default: http } = await import("node:http"), gone = http.get(`${shared.base}/${p.name}/${FILM}.files/1080.bin`).on("error", () => {});
  await until(() => m.seen.length === 2);
  gone.destroy();
  await new Promise((r) => setTimeout(r, 300));
  assert.equal((await m.reply(m.seen[1])).statusCode, 410);
  await m.reply(m.seen[0]);
  assert.ok((await read(await left)).equals(video));
});

test("a Mac that goes away, or says nothing", async () => {
  const r = await start({ PATIENCE: "1" }), p = await r.person();
  const gone = await p.mac(library, { silent: true }), first = r.get(`/${p.name}/${FILM}`);
  await until(() => gone.seen.length === 1);
  gone.stop();
  assert.equal((await first).statusCode, 503);
  const silent = await p.mac(library, { silent: true });
  assert.equal((await r.get(`/${p.name}/${FILM}`)).statusCode, 504);
  await until(() => silent.line.readyState >= WebSocket.CLOSING);
  assert.equal((await r.get(`/${p.name}/${FILM}`)).statusCode, 503);
  await p.mac(library);
  assert.equal((await r.get(`/${p.name}/${FILM}`)).statusCode, 200);
});

test("a slow Mac is not taken for a silent one", async () => {
  const r = await start({ PATIENCE: "1" }), p = await r.person(), slow = randomBytes(800_000);
  const film = Object.assign(() => Readable.from((async function* () { for (let i = 0; i < 8; i++) { yield slow.subarray(i * 100_000, (i + 1) * 100_000); await new Promise((r) => setTimeout(r, 400)); } })()), { size: slow.length });
  const m = await p.mac((_, file) => (file === "slow.bin" ? film : video), { silent: true });
  const first = r.get(`/${p.name}/${FILM}.files/slow.bin`).then(read), second = r.get(`/${p.name}/${FILM}.files/1080.bin`).then(read);
  await until(() => m.seen.length === 2);
  // One upload at a time: the second viewer waits three times as long as the relay's patience.
  await m.reply(m.seen.find((q) => q.file === "slow.bin"));
  await m.reply(m.seen.find((q) => q.file === "1080.bin"));
  assert.ok((await first).equals(slow));
  assert.ok((await second).equals(video));
});

test("several Macs share an account, and the one that has the film answers", async () => {
  const p = await shared.person(), studio = await p.mac(library, { id: "studio" }), laptop = await p.mac((film) => (film === "on-the-laptop" ? video : undefined), { id: "laptop" });
  assert.equal((await shared.get(`/${p.name}/${FILM}`)).statusCode, 200);
  assert.ok((await read(await shared.get(`/${p.name}/on-the-laptop.files/film.bin`))).equals(video));
  assert.equal((await shared.get(`/${p.name}/nobody-has-it.files/x.bin`)).statusCode, 404);
  // The same Mac again, for example after it slept: its old line is closed.
  await p.mac(library, { id: "studio" });
  await until(() => studio.line.readyState >= WebSocket.CLOSING);
  assert.equal(laptop.line.readyState, WebSocket.OPEN);
});

test("nobody can answer for somebody else's Mac", async () => {
  const p = await shared.person(), thief = await shared.person(), owner = await p.mac(library, { silent: true });
  const viewer = shared.get(`/${p.name}/${FILM}.files/1080.bin`);
  await until(() => owner.seen.length === 1);
  const fake = await call(shared.base, "PUT", "/v1/answer/" + owner.seen[0].id, { headers: { ...thief.signed, "content-length": 4 }, body: "fake" });
  assert.equal(fake.statusCode, 410);
  await owner.reply(owner.seen[0]);
  assert.ok((await read(await viewer)).equals(video));
  assert.equal((await owner.reply(owner.seen[0])).statusCode, 410);
  assert.equal((await shared.json("GET", "/v1/account", { authorization: "Bearer short" })).status, 401);
});

test("an answer that lies about its length does not pass", async () => {
  const p = await shared.person(), owner = await p.mac(library, { silent: true }), viewer = shared.get(`/${p.name}/${FILM}.files/1080.bin`, { range: "bytes=0-99" });
  await until(() => owner.seen.length === 1);
  await call(shared.base, "PUT", "/v1/answer/" + owner.seen[0].id, { headers: { ...p.signed, "content-length": 4, "content-range": "bytes 0-99/300000" }, body: "four" });
  assert.equal((await viewer).statusCode, 502);
});

test("a relay of your own: only Macs with the key, and nothing is counted", async () => {
  const closed = await start({ OPEN_TO: "", FREE_GB: "", ADMIN_KEY: "" }), own = await start({ OPEN_TO: "", FREE_GB: "", ACCESS_KEY: "my key", ADMIN_KEY: "" });
  assert.deepEqual(await closed.json("GET", "/v1/account", {}), { status: 503, error: "setup" });
  for (const wrong of [{}, { "x-access-key": "my kez" }]) assert.deepEqual(await own.json("GET", "/v1/account", wrong), { status: 401, error: "key" });
  const p = await own.person({ "x-access-key": "my key" });
  assert.ok(!("left" in p));
  await p.mac(library);
  assert.ok((await read(await own.get(`/${p.name}/${FILM}.files/1080.bin`))).equals(video));
  assert.ok(!("left" in (await p.account())));
  assert.equal((await own.manage("GET", p.name)).status, 401);
});

test("the operator adds credit, takes it back and blocks", async () => {
  const p = await shared.person(), shop = await start({ SHOP: "https://shop.test/?who={account}" }), buyer = await shop.person(), tomorrow = new Date(Date.now() + 864e5).toISOString();
  assert.equal(buyer.shop, "https://shop.test/?who=" + buyer.name);
  assert.equal((await shared.manage("PUT", p.name + "/credit", { ref: "receipt 1", gb: 500 })).left, 505 * GB);
  assert.equal((await shared.manage("PUT", p.name + "/credit", { ref: "receipt 1", gb: 500 })).left, 505 * GB);
  assert.equal((await shared.manage("PUT", p.name + "/credit", { ref: "subscription", gb: 100, until: tomorrow })).left, 605 * GB);
  assert.equal((await shared.manage("DELETE", p.name + "/credit?ref=receipt%201")).left, 105 * GB);
  assert.equal((await shared.manage("DELETE", p.name + "/credit")).status, 400);
  for (const wrong of [{ gb: 1 }, { ref: "x", gb: -1 }, { ref: "x", gb: 1, until: "soon" }]) assert.equal((await shared.manage("PUT", p.name + "/credit", wrong)).status, 400);
  assert.equal((await shared.manage("GET", "a".repeat(20))).status, 404);
  assert.equal((await shared.json("GET", "/v1/accounts/" + p.name, { authorization: "Bearer wrong" })).status, 401);
  await p.mac(library);
  assert.equal((await shared.manage("PUT", p.name + "/blocked", { why: "court order" })).blocked, "court order");
  assert.equal((await shared.get(`/${p.name}/${FILM}`)).statusCode, 404);
  assert.equal((await p.account()).blocked, "court order");
  await shared.manage("PUT", p.name + "/blocked", {});
  assert.equal((await shared.get(`/${p.name}/${FILM}`)).statusCode, 200);
});

test("without credit the film stops, and the viewer isn't told why", async () => {
  const r = await start({ FREE_GB: "0.0001" }), p = await r.person();
  await p.mac(library);
  await read(await r.get(`/${p.name}/${FILM}.files/1080.bin`));
  await until(async () => (await p.account()).left === 0);
  assert.equal((await r.get(`/${p.name}/${FILM}.files/1080.bin`)).statusCode, 503);
  assert.match((await read(await r.get(`/${p.name}/${FILM}`))).toString(), /can't be reached/);
});

test("free credit has a limit for the whole relay", async () => {
  const r = await start({ FREE_GB_A_DAY: "10" }), lefts = [];
  for (let i = 0; i < 3; i++) lefts.push((await r.person()).left / GB);
  assert.deepEqual(lefts, [5, 5, 0]);
  const r2 = await start({ FREE_GB_A_DAY: "1000" }), from = { "cf-connecting-ip": "203.0.113.7" }, same = [];
  for (let i = 0; i < 6; i++) same.push((await r2.person(from)).left / GB);
  assert.deepEqual(same, [5, 5, 5, 5, 5, 0]);
  const both = await r2.person(), again = await Promise.all([both.account(), both.account()]);
  assert.deepEqual(again.map(({ left }) => left), [5 * GB, 5 * GB]);
});

test("purchases from Apple add credit once, and refunds take it back", async () => {
  const p = await shared.person(), sale = { bundleId: "app", productId: "ten", transactionId: "1", environment: "Production", appAccountToken: p.apple.token.toUpperCase(), quantity: 1 };
  const buy = (body, by = apple) => shared.json("POST", "/v1/shops/apple", {}, { transaction: typeof body === "string" ? body : by.sign(body) });
  assert.deepEqual(p.apple.products, { ten: 10 });
  assert.equal(nameOfToken(tokenOf(p.name)), p.name);
  assert.equal((await buy(sale)).left, 15 * GB);
  assert.equal((await buy(sale)).left, 15 * GB);
  for (const [why, attempt] of Object.entries({
    "an account that doesn't exist": () => buy({ ...sale, transactionId: "2", appAccountToken: tokenOf("a".repeat(20)) }),
    "no account": () => buy({ ...sale, transactionId: "2", appAccountToken: undefined }),
    "another app": () => buy({ ...sale, transactionId: "3", bundleId: "other" }),
    "a test purchase": () => buy({ ...sale, transactionId: "4", environment: "Sandbox" }),
    "an unknown product": () => buy({ ...sale, transactionId: "5", productId: "million" }),
    "a refunded purchase": () => buy({ ...sale, transactionId: "6", revocationDate: 1 }),
    "another signer": () => buy({ ...sale, transactionId: "7" }, fakeApple()),
    "a changed purchase": () => { const [head, , end] = apple.sign(sale).split("."); return buy([head, Buffer.from(JSON.stringify({ ...sale, transactionId: "9" })).toString("base64url"), end].join(".")); },
    "no signature": () => buy("a.b.c"),
  })) assert.ok((await attempt()).status >= 400, why);
  assert.equal((await p.account()).left, 15 * GB);
  const notice = (type, transactionId = "1") => shared.json("POST", "/v1/shops/apple", {}, { signedPayload: apple.sign({ notificationType: type, data: { signedTransactionInfo: apple.sign({ ...sale, transactionId, revocationDate: 1 }) } }) });
  await notice("REFUND"); await notice("REFUND"); await notice("REFUND", "unknown"); await notice("TEST");
  assert.equal((await p.account()).left, 5 * GB);
  await notice("REFUND_REVERSED");
  assert.equal((await p.account()).left, 15 * GB);
});

test("a monthly plan from Apple", async () => {
  const p = await shared.person(), day = 864e5, left = async () => (await p.account()).left / GB;
  const month = (transactionId, end, more) => ({ bundleId: "app", productId: "ten", transactionId, originalTransactionId: "100", environment: "Production", appAccountToken: p.apple.token, quantity: 1, type: "Auto-Renewable Subscription", expiresDate: Date.now() + end * day, ...more });
  const notice = (notificationType, body) => shared.json("POST", "/v1/shops/apple", {}, { signedPayload: apple.sign({ notificationType, data: { signedTransactionInfo: apple.sign(body) } }) });
  // The app and Apple both report the first month. It counts once.
  assert.equal((await shared.json("POST", "/v1/shops/apple", {}, { transaction: apple.sign(month("100", 30)) })).seller, "apple");
  await notice("SUBSCRIBED", month("100", 30));
  assert.equal(await left(), 15);
  // Renewals come from Apple alone, while the app is closed.
  await notice("DID_RENEW", month("101", 60)); await notice("DID_RENEW", month("101", 60));
  assert.equal(await left(), 25);
  await notice("DID_CHANGE_RENEWAL_STATUS", month("102", 90)); await notice("EXPIRED", month("99", -1));
  assert.equal(await left(), 25);
  await notice("REFUND", month("101", 60, { revocationDate: 1 }));
  assert.equal(await left(), 15);
  await notice("REFUND_REVERSED", month("101", 60));
  assert.equal(await left(), 25);
  // A month that is over: three days later its credit ends.
  await notice("DID_RENEW", month("97", -2)); await notice("DID_RENEW", month("98", -4));
  assert.equal(await left(), 35);
});

test("a plan from Apple moves to another account, once", async () => {
  const [old, next, third] = await Promise.all([shared.person(), shared.person(), shared.person()]), day = 864e5, left = async (p) => (await p.account()).left / GB;
  const month = (transactionId, end, more) => apple.sign({ bundleId: "app", productId: "ten", transactionId, originalTransactionId: "200", environment: "Production", appAccountToken: old.apple.token, expiresDate: Date.now() + end * day, ...more });
  const notice = (notificationType, transaction) => shared.json("POST", "/v1/shops/apple", {}, { signedPayload: apple.sign({ notificationType, data: { signedTransactionInfo: transaction } }) });
  const buy = (transaction) => shared.json("POST", "/v1/shops/apple", {}, { transaction }), restore = (p, transaction) => shared.json("POST", "/v1/account/purchase", p.signed, { transaction });
  const first = month("200", 30);
  await buy(first);
  // Without its free credit, the old Mac shows a film on the plan. Only the rest of the plan moves.
  await shared.manage("DELETE", old.name + "/credit?ref=free");
  const body = randomBytes(3_000_000);
  await old.mac((film, file) => (file === "1080.bin" ? body : undefined));
  await read(await shared.get(`/${old.name}/${FILM}.files/1080.bin`));
  const moved = await restore(next, first);
  assert.deepEqual([moved.name, moved.seller], [next.name, "apple"]);
  assert.deepEqual([moved.left / GB, await left(old), (await old.account()).seller], [14.997, 0, null]);
  // The same receipt again, from anywhere: nothing new, and the app hears whose it is.
  assert.equal((await buy(first)).name, next.name);
  await notice("SUBSCRIBED", first); await restore(next, first);
  const all = async () => Math.round(((await left(old)) + (await left(next)) + (await left(third))) * 1e3) / 1e3;
  assert.equal(await all(), 19.997);
  // Renewals follow, although Apple still names the first account.
  await notice("DID_RENEW", month("201", 60)); await notice("DID_RENEW", month("201", 60));
  assert.deepEqual([await left(next), await all()], [24.997, 29.997]);
  // Many moves at the same time make no credit.
  for (let round = 0; round < 8; round++) {
    await Promise.all(Array.from({ length: 30 }, (_, i) => restore([old, next, third][(i + round) % 3], first)));
    assert.equal(await all(), 29.997);
    // One of them has the plan, and all of its credit. The others have their free 5 GB, or nothing.
    const credit = await Promise.all([old, next, third].map(async (p) => { const { seller, left } = await p.account(); return seller ? left / GB : 0; }));
    assert.equal(credit.filter(Boolean).length, 1);
    assert.ok(Math.max(...credit) > 19.99);
  }
  await restore(third, first);
  assert.equal((await third.account()).seller, "apple");
  assert.equal((await old.account()).seller ?? (await next.account()).seller, null);
  // A refund finds the plan where it is now.
  await restore(next, first);
  await notice("REFUND", month("201", 60, { revocationDate: 1 }));
  assert.equal(await all(), 19.997);
  await notice("REFUND_REVERSED", month("201", 60));
  assert.equal(await all(), 29.997);
  // And back home.
  assert.equal((await restore(old, first)).seller, "apple");
  assert.equal((await next.account()).seller, null);
  // Not with somebody else's word for it, not for a blocked account, and not away from one.
  assert.equal((await restore(next, fakeApple().sign({}))).status, 403);
  assert.equal((await shared.json("POST", "/v1/account/purchase", {}, { transaction: first })).status, 401);
  await shared.manage("PUT", old.name + "/blocked", { why: "test" });
  assert.equal((await restore(next, first)).status, 403);
  assert.equal((await next.account()).seller, null);
});

test("a deleted account leaves nothing to use, and no way to count a receipt again", async () => {
  const p = await shared.person(), day = 864e5, sale = (transactionId) => apple.sign({ bundleId: "app", productId: "ten", transactionId, originalTransactionId: "300", environment: "Production", appAccountToken: p.apple.token, expiresDate: Date.now() + 30 * day });
  const buy = (transaction) => shared.json("POST", "/v1/shops/apple", {}, { transaction }), remove = async (who) => (await call(shared.base, "DELETE", "/v1/account", { headers: who.signed })).statusCode;
  assert.equal((await buy(sale("300"))).left, 15 * GB);
  const { line } = await p.mac(library);
  assert.equal((await shared.get(`/${p.name}/${FILM}`)).statusCode, 200);
  assert.equal(await remove(p), 204);
  await until(() => line.readyState !== WebSocket.OPEN);
  assert.equal((await shared.get(`/${p.name}/${FILM}`)).statusCode, 404);
  assert.equal((await shared.manage("GET", p.name)).status, 404);
  assert.equal((await buy(sale("300"))).status, 404);
  // Signing in with the same key again: no new gift, and the old receipt is still used up.
  assert.equal((await p.account()).left, 0);
  assert.equal((await buy(sale("300"))).left, 0);
  assert.equal((await buy(sale("301"))).left, 10 * GB);
  // A plan that has moved goes on when the account that bought it is deleted.
  const next = await shared.person();
  await shared.json("POST", "/v1/account/purchase", next.signed, { transaction: sale("301") });
  assert.equal(await remove(p), 204);
  assert.equal((await buy(sale("302"))).name, next.name);
  assert.equal((await next.account()).left, 25 * GB);
  // Deleting what isn't there, and without a key.
  assert.equal(await remove({ signed: { authorization: "Bearer " + randomBytes(32).toString("base64url") } }), 204);
  assert.equal(await remove({ signed: {} }), 401);
});

test("a certificate without Apple's marks is refused even under the right root", async () => {
  const plain = fakeApple({ marks: false }), r = await start({ APPLE_ROOT: plain.root.toString() }), p = await r.person();
  const transaction = plain.sign({ bundleId: "app", productId: "ten", transactionId: "1", environment: "Production", appAccountToken: p.apple.token });
  assert.equal((await r.json("POST", "/v1/shops/apple", {}, { transaction })).status, 403);
});

test("a monthly plan from Stripe", async () => {
  const stripe = await fakeStripe(), plans = { price_now: { gb: 500, costs: "€4.99" }, price_old: { gb: 100, costs: "€2.99" } };
  ends.push(stripe.stop);
  const r = await start({ STRIPE_KEY: "rk_test", STRIPE_SECRET: "whsec", STRIPE_PLANS: JSON.stringify(plans), STRIPE_ADDRESS: stripe.address }), p = await r.person();
  assert.deepEqual(p.plan, { gb: 500, costs: "€4.99", manage: "https://app.link.com" });
  assert.deepEqual([p.shop, p.seller], [`${r.base}/shop/${p.name}`, null]);

  // The page where people pay.
  const door = await r.get("/shop/" + p.name);
  assert.deepEqual([door.statusCode, door.headers.location], [303, "https://checkout.test/1"]);
  assert.deepEqual(stripe.seen, [{ path: "/v1/checkout/sessions", key: "Bearer rk_test", mode: "subscription", "line_items[0][price]": "price_now", "line_items[0][quantity]": "1",
    "managed_payments[enabled]": "true", "subscription_data[metadata][openscreening]": p.name, success_url: r.base + "/shop/thanks" }]);
  assert.match((await read(await r.get("/shop/thanks"))).toString(), /Thank you/);
  for (const nobody of ["a".repeat(20), "x"]) assert.equal((await r.get("/shop/" + nobody)).statusCode, 404);
  assert.equal(stripe.seen.length, 1);
  stripe.isDown = true;
  const closed = await r.get("/shop/" + p.name);
  assert.equal(closed.statusCode, 502);
  assert.match((await read(closed)).toString(), /You were not charged/);
  stripe.isDown = false;

  // Every paid month.
  const post = (body, signature = stripe.sign(body)) => r.json("POST", "/v1/shops/stripe", { "stripe-signature": signature }, body), left = async () => (await p.account()).left / GB;
  const invoice = (id, end, { price = "price_now", account = p.name, amount = 499 } = {}) => ({
    id, customer_email: "buyer@example.test", parent: { subscription_details: { subscription: "sub_1", metadata: account ? { openscreening: account } : {} } },
    lines: { data: [{ amount, quantity: 1, period: { end: Date.now() / 1000 + end * 86400 }, pricing: { price_details: { price } } }] },
  });
  const paid = (...args) => ({ type: "invoice.paid", data: { object: invoice(...args) } });
  for (let i = 0; i < 2; i++) assert.equal((await post(paid("in_1", 30))).left, 505 * GB);
  assert.equal((await p.account()).seller, "stripe");
  await post(paid("in_2", 60)); await post(paid("in_3", 60, { price: "price_old" }));
  assert.equal(await left(), 1105);
  // A month that ended yesterday still counts: Stripe needs some time to charge for the next one. Four days ago is over.
  await post(paid("in_4", -1)); await post(paid("in_5", -4));
  assert.equal(await left(), 1605);

  const good = paid("in_6", 30), bad = "t=1,v1=00";
  for (const [why, attempt, status] of [
    ["no signature", () => post(good, ""), 403], ["a wrong one", () => post(good, bad), 403], ["a changed notice", () => post(good, stripe.sign(paid("in_7", 30))), 403],
    ["another secret", () => post(good, stripe.sign(good, { secret: "other" })), 403], ["an old notice", () => post(good, stripe.sign(good, { age: 600 })), 403],
    ["another product of the same seller", () => post(paid("in_8", 30, { account: null })), 202], ["an unknown price", () => post(paid("in_9", 30, { price: "price_x" })), 400],
    ["a free trial", () => post(paid("in_10", 30, { amount: 0 })), 400], ["an unknown account", () => post(paid("in_11", 30, { account: "a".repeat(20) })), 404],
    ["something else", () => post({ type: "customer.created", data: { object: { id: "cus_1" } } }), 202],
  ]) assert.equal((await attempt()).status, status, why);
  assert.equal(await left(), 1605);
  // While a secret is replaced, Stripe signs with both.
  assert.equal((await post(good, stripe.sign(good, { secret: "other" }) + "," + stripe.sign(good).split(",")[1])).status, 200);
  assert.equal(await left(), 2105);

  // Money that goes back.
  stripe.payments = { pi_6: invoice("in_6", 30), pi_other: invoice("in_77", 30, { account: null }) };
  const about = (type, object) => post({ type, data: { object } });
  await about("charge.refunded", { payment_intent: "pi_6", refunded: false });
  for (const pi of ["pi_other", "pi_unknown", null]) assert.equal((await about("charge.refunded", { payment_intent: pi, refunded: true })).status, 202);
  assert.equal(await left(), 2105);
  await about("charge.refunded", { payment_intent: "pi_6", refunded: true });
  assert.equal(await left(), 1605);
  await about("charge.dispute.closed", { payment_intent: "pi_6", status: "lost" });
  assert.equal(await left(), 1605);
  await about("charge.dispute.closed", { payment_intent: "pi_6", status: "won" });
  assert.equal(await left(), 2105);
  stripe.isDown = true;
  assert.equal((await about("charge.dispute.created", { payment_intent: "pi_6" })).status, 502);

  const kept = readdirSync(r.folder, { recursive: true, withFileTypes: true }).filter((file) => file.isFile()).map((file) => readFileSync(join(file.parentPath, file.name), "latin1")).join("");
  assert.ok(kept.includes("stripe in_1") && !kept.includes("buyer@example.test"));
});

test("without counting there is nothing to sell", async () => {
  const r = await start({ FREE_GB: "", STRIPE_KEY: "rk_test", STRIPE_SECRET: "whsec", STRIPE_PLANS: '{"p":{"gb":1}}' }), p = await r.person();
  assert.ok(!("plan" in p) && !("shop" in p));
  assert.equal((await r.get("/shop/" + p.name)).statusCode, 404);
  const none = await start(), q = await none.person();
  assert.equal((await none.json("POST", "/v1/shops/stripe", { "stripe-signature": "t=1,v1=00" }, {})).status, 403);
  assert.ok(!("plan" in q));
});

test("keeps no trace of films or viewers, and nothing about names nobody uses", async () => {
  const r = await start(), p = await r.person();
  assert.equal(p.name, nameOf(p.secret));
  await p.mac(library);
  await read(await r.get(`/${p.name}/very-secret-film`));
  await read(await r.get(`/${p.name}/very-secret-film.files/1080.bin`, { "cf-connecting-ip": "203.0.113.7" }));
  await until(async () => (await p.account()).left < 5 * GB - 300_000);
  const before = readdirSync(r.folder, { recursive: true }).length;
  await r.get(`/${"b".repeat(20)}/${FILM}`);
  const files = readdirSync(r.folder, { recursive: true, withFileTypes: true }).filter((file) => file.isFile()), kept = Buffer.concat(files.map((file) => readFileSync(join(file.parentPath, file.name)))).toString("latin1");
  assert.ok(kept.includes("free"));
  for (const trace of ["very-secret-film", "1080", "203.0.113.7", "127.0.0.1", p.secret, "TE9DS0VE"]) assert.ok(!kept.includes(trace), trace);
  console.log(`# ${before} files before a visit to an unknown name, ${readdirSync(r.folder, { recursive: true }).length} after`);
});
