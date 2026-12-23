import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import { after, test } from "node:test";
import { DAY, GB, Ledger } from "../ledger.mjs";
import { createRelay, nameOf, tokenOf } from "../relay.mjs";
import { fakeApple } from "./apple.mjs";
import { call, mac, read } from "./mac.mjs";

const player = readFileSync(new URL("../../Sources/ScreeningKit/Resources/player.html", import.meta.url), "utf8");
const apple = fakeApple(), ends = [];
after(() => ends.forEach((end) => end()));

async function start({ ledger: rules, ...options } = {}) {
  const folder = mkdtempSync(join(tmpdir(), "relay-")), ledger = new Ledger(join(folder, "credit.db"), rules);
  const server = createRelay({ ledger, player, bundle: "app", root: apple.root, products: { ten: 10 }, ...options });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  ends.push(() => { server.closeAllConnections(); server.close(); ledger.close(); rmSync(folder, { recursive: true }); });
  const base = "http://127.0.0.1:" + server.address().port;
  const secret = () => randomBytes(32).toString("base64url");
  const account = async (secret, method = "GET", path = "/v1/account", body) => { const res = await call(base, method, path, { headers: { authorization: "Bearer " + secret }, body: body && JSON.stringify(body) }); return { status: res.statusCode, ...JSON.parse(await read(res)) }; };
  return { base, ledger, folder, secret, account, get: (path, headers) => call(base, "GET", path, { headers }) };
}

const page = Buffer.from(JSON.stringify({ v: 1, files: "evil", details: "TE9DS0VE</script><script>alert(1)</script>", extra: "x" }));
const video = randomBytes(300_000), library = (film, file) => ({ "film.json": page, "1080.bin": video })[file];
const until = async (is) => { for (let i = 0; i < 1000 && !is(); i++) await new Promise((r) => setTimeout(r, 10)); assert.ok(is()); };

test("shows our own page, filled in with locked data only", async () => {
  const r = await start(), secret = r.secret(), { name } = await r.account(secret);
  await mac(r.base, secret, library);
  const res = await r.get(`/${name}/abcdefgh1234`), html = (await read(res)).toString();
  assert.equal(res.statusCode, 200);
  assert.match(res.headers["content-type"], /text\/html/);
  assert.ok(html.includes('"files":"abcdefgh1234.files"') && html.includes("TE9DS0VE\\u003c/script>") && !html.includes("alert(1)</script>\""));
  assert.ok(!html.includes("evil") && !html.includes('"extra"') && !html.includes('"key":'));
  assert.equal(res.headers["x-robots-tag"], "noindex");
  assert.equal(html.split("</script>").length, player.split("</script>").length);
});

test("a film for anyone shows its title and cover to chat apps, and nothing else from the Mac", async () => {
  const r = await start(), secret = r.secret(), { name } = await r.account(secret), key = randomBytes(32).toString("base64"), cover = randomBytes(5000);
  const film = { v: 1, details: "TE9DS0VE", key, title: 'Me & "you"</title><script>alert(1)</script>', note: "x".repeat(5000) };
  await mac(r.base, secret, (slug, file) => ({ "film.json": Buffer.from(JSON.stringify(slug === "bad-key-1234" ? { ...film, key: "<script>" } : film)), "cover.jpg": cover })[file]);
  const res = await r.get(`/${name}/abcdefgh1234`), html = (await read(res)).toString();
  assert.ok(html.includes(`"key":"${key}"`));
  assert.ok(html.includes("<title>Me &#38; &#34;you&#34;&#60;/title&#62;"));
  assert.match(html, new RegExp(`og:image" content="http://127.0.0.1:\\d+/${name}/abcdefgh1234.files/cover.jpg"`));
  assert.equal(html.match(/og:description" content="(x+)"/)[1].length, 300);
  assert.equal(html.split("</script>").length, player.split("</script>").length);
  assert.equal(res.headers["x-robots-tag"], "all");
  const image = await r.get(`/${name}/abcdefgh1234.files/cover.jpg`);
  assert.equal(image.headers["content-type"], "image/jpeg");
  assert.ok((await read(image)).equals(cover));
  assert.equal((await r.get(`/${name}/bad-key-1234`)).statusCode, 502);
});

test("passes files and parts of files on unchanged", async () => {
  const r = await start(), secret = r.secret(), { name } = await r.account(secret), { seen } = await mac(r.base, secret, library);
  const part = await r.get(`/${name}/abcdefgh1234.files/1080.bin`, { range: "bytes=1000-200999" });
  assert.equal(part.statusCode, 206);
  assert.equal(part.headers["content-range"], "bytes 1000-200999/300000");
  assert.ok((await read(part)).equals(video.subarray(1000, 201_000)));
  const whole = await r.get(`/${name}/abcdefgh1234.files/1080.bin`);
  assert.equal(whole.statusCode, 200);
  assert.ok((await read(whole)).equals(video));
  assert.deepEqual(seen.map((q) => q.range), ["bytes=1000-200999", undefined]);
  assert.equal((await r.account(secret)).balance, 5 * GB - 500_000);
});

test("says so when there is nothing to show", async () => {
  const r = await start(), secret = r.secret(), { name } = await r.account(secret);
  const asleep = await r.get(`/${name}/abcdefgh1234`);
  assert.equal(asleep.statusCode, 503);
  assert.match((await read(asleep)).toString(), /Mac is offline/);
  const m = await mac(r.base, secret, () => undefined);
  assert.equal((await r.get(`/${name}/abcdefgh1234`)).statusCode, 404);
  assert.equal((await r.get(`/${name}/abcdefgh1234.files/film.json`)).statusCode, 404);
  assert.equal((await r.get(`/${"a".repeat(20)}/abcdefgh1234`)).statusCode, 404);
  for (const path of ["/", "/v1/line", "/x/../../etc/passwd", `/${name}/abcdefgh1234.files/..%2fcredit.db`]) assert.ok([401, 404].includes((await r.get(path)).statusCode), path);
  assert.equal(m.seen.length, 1);
});

test("a big film passes at full speed without filling the memory", async () => {
  const r = await start({ ledger: { free: 5 * GB } }), secret = r.secret(), { name } = await r.account(secret), size = 400_000_000, block = randomBytes(1_000_000);
  const film = Object.assign(() => Readable.from((function* () { for (let i = 0; i < size / block.length; i++) yield block; })()), { size });
  await mac(r.base, secret, () => film);
  const hash = createHash("sha256"), wanted = createHash("sha256");
  for (let i = 0; i < size / block.length; i++) wanted.update(block);
  const before = process.memoryUsage().rss, began = Date.now();
  let most = 0;
  for await (const piece of await r.get(`/${name}/abcdefgh1234.files/big.bin`)) { hash.update(piece); most = Math.max(most, process.memoryUsage().rss - before); }
  assert.equal(hash.digest("hex"), wanted.digest("hex"));
  console.log(`# ${Math.round((size * 8) / 1000 / (Date.now() - began))} Mbit/s, ${Math.round(most / 1e6)} MB more memory`);
  assert.ok(most < 200e6);
});

test("a viewer who leaves stops the upload and costs only what was sent", async () => {
  const r = await start(), secret = r.secret(), { name } = await r.account(secret);
  let sent = 0;
  const film = Object.assign(() => Readable.from((async function* () { for (;;) { sent += 100_000; yield Buffer.alloc(100_000); await new Promise((r) => setTimeout(r, 1)); } })()), { size: 4e9 });
  const m = await mac(r.base, secret, () => film);
  const res = await r.get(`/${name}/abcdefgh1234.files/big.bin`);
  await new Promise((done) => { let got = 0; res.on("data", (piece) => { if ((got += piece.length) > 3e6) { res.destroy(); done(); } }); res.on("error", () => {}); });
  await until(() => m.results.length === 1);
  const stopped = sent;
  await new Promise((r) => setTimeout(r, 100));
  assert.ok(sent - stopped <= 200_000 && sent < 50e6, `${sent}`);
  const cost = 5 * GB - (await r.account(secret)).balance;
  assert.ok(cost >= 3e6 && cost < 50e6, `${cost}`);
});

test("a Mac that goes away, or says nothing", async () => {
  const r = await start({ patience: 1000 }), secret = r.secret(), { name } = await r.account(secret);
  const gone = await mac(r.base, secret, library, { silent: true }), first = r.get(`/${name}/abcdefgh1234`);
  await until(() => gone.seen.length === 1);
  gone.stop();
  assert.equal((await first).statusCode, 503);
  const silent = await mac(r.base, secret, library, { silent: true });
  assert.equal((await r.get(`/${name}/abcdefgh1234`)).statusCode, 504);
  await until(() => silent.line.destroyed);
  assert.equal((await r.get(`/${name}/abcdefgh1234`)).statusCode, 503);
  await mac(r.base, secret, library);
  assert.equal((await r.get(`/${name}/abcdefgh1234`)).statusCode, 200);
});

test("a slow Mac is not taken for a silent one", async () => {
  const r = await start({ patience: 1000 }), secret = r.secret(), { name } = await r.account(secret), slow = randomBytes(80_000);
  const film = Object.assign(() => Readable.from((async function* () { for (let i = 0; i < 8; i++) { yield slow.subarray(i * 10_000, (i + 1) * 10_000); await new Promise((r) => setTimeout(r, 400)); } })()), { size: slow.length });
  const m = await mac(r.base, secret, (_, file) => (file === "slow.bin" ? film : video), { silent: true });
  const first = r.get(`/${name}/abcdefgh1234.files/slow.bin`).then(read), second = r.get(`/${name}/abcdefgh1234.files/1080.bin`).then(read);
  await until(() => m.seen.length === 2);
  // One upload at a time: the second viewer waits three times as long as the relay's patience.
  await m.reply(m.seen.find((q) => q.file === "slow.bin"));
  await m.reply(m.seen.find((q) => q.file === "1080.bin"));
  assert.ok((await first).equals(slow));
  assert.ok((await second).equals(video));
});

test("nobody can answer for somebody else's Mac", async () => {
  const r = await start(), secret = r.secret(), thief = r.secret(), { name } = await r.account(secret);
  await r.account(thief);
  const owner = await mac(r.base, secret, library, { silent: true });
  await mac(r.base, thief, library);
  const viewer = r.get(`/${name}/abcdefgh1234.files/1080.bin`);
  await until(() => owner.seen.length === 1);
  const { id } = owner.seen[0], fake = await call(r.base, "PUT", "/v1/answer/" + id, { headers: { authorization: "Bearer " + thief, "content-length": 4 }, body: "fake" });
  assert.equal(fake.statusCode, 410);
  await owner.reply(owner.seen[0]);
  assert.ok((await read(await viewer)).equals(video));
  assert.equal((await owner.reply(owner.seen[0])).statusCode, 410);
  assert.equal((await call(r.base, "GET", "/v1/line", { headers: { authorization: "Bearer short" } })).statusCode, 401);
});

test("an answer that lies about its length does not pass", async () => {
  const r = await start(), secret = r.secret(), { name } = await r.account(secret), owner = await mac(r.base, secret, library, { silent: true });
  const viewer = r.get(`/${name}/abcdefgh1234.files/1080.bin`, { range: "bytes=0-99" });
  await until(() => owner.seen.length === 1);
  await call(r.base, "PUT", "/v1/answer/" + owner.seen[0].id, { headers: { authorization: "Bearer " + secret, "content-length": 4, "content-range": "bytes 0-99/300000" }, body: "four" });
  assert.equal((await viewer).statusCode, 502);
});

test("free credit is given once, and only so much a day", async () => {
  let now = Date.now();
  const r = await start({ ledger: { free: 5 * GB, freeADay: 10 * GB, now: () => now }, newPerAddress: 4 }), [a, b, c, d, e] = Array.from({ length: 5 }, r.secret);
  assert.deepEqual([(await r.account(a)).balance, (await r.account(a)).balance, (await r.account(b)).balance, (await r.account(c)).balance], [5 * GB, 5 * GB, 5 * GB, 0]);
  now += DAY + 1;
  assert.equal((await r.account(c)).balance, 5 * GB);
  await r.account(d);
  assert.equal((await r.account(e)).status, 429);
});

test("stops when the credit is used up", async () => {
  const r = await start({ ledger: { free: 20e6 } }), secret = r.secret(), { name } = await r.account(secret);
  await mac(r.base, secret, () => Buffer.alloc(100e6));
  const res = await r.get(`/${name}/abcdefgh1234.files/big.bin`);
  await assert.rejects(read(res));
  assert.ok((await r.account(secret)).balance > -20e6);
  assert.equal((await r.get(`/${name}/abcdefgh1234.files/big.bin`)).statusCode, 503);
  assert.match((await read(await r.get(`/${name}/abcdefgh1234`))).toString(), /can't be reached/);
});

test("one address can't use up all the credit of a Mac", async () => {
  const r = await start({ perAddress: 1e6 }), secret = r.secret(), { name } = await r.account(secret);
  await mac(r.base, secret, library);
  for (let i = 0; i < 3; i++) await read(await r.get(`/${name}/abcdefgh1234.files/1080.bin`));
  await assert.rejects(read(await r.get(`/${name}/abcdefgh1234.files/1080.bin`)));
});

test("purchases add credit once, and refunds take it back", async () => {
  const r = await start(), secret = r.secret(), other = r.secret(), { name, token } = await r.account(secret);
  const sale = { bundleId: "app", productId: "ten", transactionId: "1", environment: "Production", appAccountToken: token, quantity: 1 };
  const buy = (body, who = secret, by = apple) => r.account(who, "POST", "/v1/credit", { transaction: typeof body === "string" ? body : by.sign(body) });
  assert.equal(token, tokenOf(name));
  assert.equal((await buy(sale)).balance, 15 * GB);
  assert.equal((await buy(sale)).balance, 15 * GB);
  for (const [why, attempt] of Object.entries({
    "somebody else's purchase": () => buy({ ...sale, transactionId: "2" }, other),
    "another app": () => buy({ ...sale, transactionId: "3", bundleId: "other" }),
    "a test purchase": () => buy({ ...sale, transactionId: "4", environment: "Sandbox" }),
    "an unknown product": () => buy({ ...sale, transactionId: "5", productId: "million" }),
    "a refunded purchase": () => buy({ ...sale, transactionId: "6", revocationDate: 1 }),
    "another signer": () => buy({ ...sale, transactionId: "7" }, secret, fakeApple()),
    "a certificate without Apple's marks": () => buy({ ...sale, transactionId: "8" }, secret, fakeApple({ marks: false })),
    "a changed purchase": () => { const [head, , end] = apple.sign(sale).split("."); return buy([head, Buffer.from(JSON.stringify({ ...sale, transactionId: "9" })).toString("base64url"), end].join(".")); },
    "no signature": () => buy("a.b.c"),
  })) assert.ok((await attempt()).status >= 400, why);
  const notice = (type, transactionId = "1") => r.account(secret, "POST", "/v1/apple", { signedPayload: apple.sign({ notificationType: type, data: { signedTransactionInfo: apple.sign({ ...sale, transactionId }) } }) });
  await notice("REFUND"); await notice("REFUND"); await notice("REFUND", "unknown");
  assert.equal((await r.account(secret)).balance, 5 * GB);
  await notice("REFUND_REVERSED"); await notice("REFUND_REVERSED");
  assert.equal((await r.account(secret)).balance, 15 * GB);
});

test("a certificate without Apple's marks is refused even under the right root", async () => {
  const plain = fakeApple({ marks: false }), r = await start({ root: plain.root }), secret = r.secret(), { token } = await r.account(secret);
  assert.equal((await r.account(secret, "POST", "/v1/credit", { transaction: plain.sign({ bundleId: "app", productId: "ten", transactionId: "1", environment: "Production", appAccountToken: token }) })).status, 403);
});

test("a blocked Mac shows nothing", async () => {
  const r = await start(), secret = r.secret(), { name } = await r.account(secret);
  await mac(r.base, secret, library);
  r.ledger.block(name, "court order");
  assert.equal((await r.get(`/${name}/abcdefgh1234`)).statusCode, 404);
  assert.equal((await r.account(secret)).blocked, "court order");
});

test("keeps no trace of films or viewers", async () => {
  const r = await start(), secret = r.secret(), { name } = await r.account(secret);
  assert.equal(name, nameOf(secret));
  await mac(r.base, secret, library);
  await read(await r.get(`/${name}/very-secret-film`));
  await read(await r.get(`/${name}/very-secret-film.files/1080.bin`));
  const files = readdirSync(r.folder), kept = Buffer.concat(files.map((file) => readFileSync(join(r.folder, file)))).toString("latin1");
  assert.ok(files.every((file) => file.startsWith("credit.db")) && kept.includes(name));
  for (const trace of ["very-secret-film", "1080", "127.0.0.1", secret, "TE9DS0VE"]) assert.ok(!kept.includes(trace), trace);
});
