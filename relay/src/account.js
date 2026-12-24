// One account: the lines of its Macs, the questions that wait for an answer, and its credit. There is one of these objects per
// account in the whole world. It starts close to the Mac, and sleeps while nobody watches.
import { DurableObject } from "cloudflare:workers";
import { Credit, GB, Pot, planOf } from "./credit.js";
import { Trouble } from "./trouble.js";

/** The most one viewer's address can use up of an account's credit in a day. Counted in memory, never written down. */
const PER_ADDRESS = 50 * GB, DAY = 864e5, AT_ONCE = 48;

export class Account extends DurableObject {
  questions = new Map();
  viewers = { until: 0, bytes: new Map() };
  heard = 0;
  moving = Promise.resolve();

  constructor(ctx, env) {
    super(ctx, env);
    this.kept = ctx.storage.kv;
    this.patience = Number(env.PATIENCE || 20) * 1000;
    /** GB that everybody gets for free every 30 days. Without this setting the relay doesn't count at all. */
    this.free = env.FREE_GB ? Number(env.FREE_GB) : null;
    this.credit = new Credit(ctx.storage.sql);
  }

  get isCounted() { return this.free !== null; }

  // ---- For the relay

  /** Nothing is written for a name that nobody has signed in with. */
  get isKnown() { return this.kept.get("known") === true; }

  async signIn(address) {
    if (!this.isKnown) { this.credit.open(); this.kept.put("known", true); }
    await this.#renew(address);
    return this.state();
  }

  state() {
    if (!this.isKnown) return null;
    return { blocked: this.kept.get("blocked") ?? null, ...(this.isCounted && { left: this.credit.left, free: this.free, seller: this.#seller }) };
  }

  /** The first word of a plan says who sold it. */
  get #seller() { return this.credit.plans.find((plan) => !this.#newOwner(plan))?.split(" ")[0] ?? null; }

  /** The next free allowance, if it is time and the relay still has some today. */
  #renew(address) {
    if (!this.free || !this.credit.isFreeDue) return;
    return (this.renewing ??= (async () => {
      const bytes = await this.env.TILL.get(this.env.TILL.idFromName("free")).take(this.free * GB, address);
      if (bytes) this.credit.addFree(bytes);
    })().finally(() => (this.renewing = null)));
  }

  add(ref, bytes, until) { return this.#change(ref, () => this.credit.add(ref, bytes, until)); }
  void(ref, isVoid) { return this.#change(ref, () => this.credit.void(ref, isVoid)); }

  /** A plan that has moved away goes on, even if this account was deleted since. */
  #change(ref, work) {
    if (!this.isKnown && !this.#newOwner(planOf(ref))) return null;
    work();
    return this.state() ?? {};
  }

  /** A plan can move to another account. The one that bought it always knows where it is, because shops only know that one. */
  #newOwner(plan) { return this.kept.get("moved " + plan) ?? null; }

  /**
   * Brings a plan that `home`, this account, has bought to the account `to`, or to where it has moved before. Returns the name of its owner.
   * One move waits for the other: two that cross would leave credit behind on the way.
   */
  move(plan, home, to) {
    const work = this.moving.then(async () => {
      const from = this.#newOwner(plan), at = (name) => (name === home ? this : this.env.ACCOUNTS.get(this.env.ACCOUNTS.idFromName(name)));
      if (!(to ??= from)) return home;
      const entries = this.give(plan, to);
      if (from && from !== to) entries.push(...(await at(from).give(plan, to)));
      await at(to).receive(plan, entries);
      return to;
    });
    this.moving = work.catch(() => {});
    return work;
  }

  give(plan, to) {
    this.kept.put("moved " + plan, to);
    return this.credit.take(plan);
  }

  receive(plan, entries) {
    this.kept.delete("moved " + plan);
    this.credit.receive(entries);
  }

  block(why) { if (this.isKnown) this.kept.put("blocked", why); return this.state(); }

  /** Forgets the account. Its receipts stay, without credit, until their month is over: the same one must never count again. */
  delete() {
    if (!this.isKnown) return;
    for (const line of this.ctx.getWebSockets()) line.close(1000, "deleted");
    this.credit.empty();
    this.kept.delete("known");
    return this.alarm();
  }

  /** Once nothing has to be remembered any more, nothing is left of a deleted account. */
  async alarm() {
    if (this.isKnown || this.kept.get("blocked") || [...this.kept.list({ prefix: "moved " })].length) return;
    const { end } = this.credit;
    if (end === undefined) await this.ctx.storage.deleteAll();
    else if (end) await this.ctx.storage.setAlarm(end);
  }

  async fetch(request) {
    const { pathname, searchParams } = new URL(request.url), [, what, ...rest] = pathname.split("/");
    try {
      if (what === "line") return this.#openLine(searchParams.get("mac") ?? "");
      if (what === "answer") return await this.#answer(rest[0], request);
      return await this.#show(...rest, request);
    } catch (error) { return Trouble.answer(error); }
  }

  // ---- The Mac's side

  /** Questions go out on a WebSocket. While it is quiet this object can sleep, and the line stays open. */
  #openLine(mac) {
    for (const old of this.ctx.getWebSockets(mac)) old.close(1000, "replaced");
    const [theirs, ours] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(ours, [mac]);
    return new Response(null, { status: 101, webSocket: theirs });
  }

  webSocketClose(line, code) {
    line.close(code === 1005 || code === 1006 ? 1000 : code);
    if (this.ctx.getWebSockets().every((other) => other === line)) this.#giveUp(new Trouble(503, "asleep"));
  }

  webSocketError(line) { this.webSocketClose(line, 1011); }

  #giveUp(trouble) { for (const { reject } of this.questions.values()) reject(trouble); }

  /** Asks the Macs of this account for a file or a part of one. The first that has it answers. */
  async #ask(question, viewer) {
    const lines = this.ctx.getWebSockets();
    if (!lines.length) throw new Trouble(503, "asleep");
    if (this.questions.size >= AT_ONCE) throw new Trouble(503, "busy");
    const id = crypto.randomUUID(), asked = Date.now(), { promise, resolve, reject } = Promise.withResolvers();
    this.questions.set(id, { waitsFor: lines.length, resolve, reject });
    const watch = setInterval(() => {
      // A slow Mac is still busy with other answers: this one will come.
      if (Math.max(asked, this.heard) > Date.now() - this.patience) return;
      // Not a word since the question: the Mac went to sleep without closing the line.
      this.#giveUp(new Trouble(504, "asleep"));
      for (const line of this.ctx.getWebSockets()) line.close(1001, "silent");
    }, this.patience / 10);
    viewer.addEventListener("abort", () => reject(new Trouble(499, "left")));
    try {
      for (const line of lines) line.send(JSON.stringify({ id, ...question }));
      return await promise;
    } finally {
      clearInterval(watch);
      this.questions.delete(id);
    }
  }

  async #answer(id, request) {
    const question = this.questions.get(id), gone = () => new Response(null, { status: 410 });
    this.heard = Date.now();
    if (!question) return gone();
    if (request.method === "DELETE") {
      if (!--question.waitsFor) question.reject(new Trouble(404, "missing"));
      return new Response(null, { status: 204 });
    }
    this.questions.delete(id);
    const length = Number(request.headers.get("content-length") ?? NaN), part = /^bytes (\d+)-(\d+)\/\d+$/.exec(request.headers.get("content-range") ?? "");
    if (!Number.isInteger(length) || (part && part[2] - part[1] + 1 !== length)) {
      question.reject(new Trouble(502, "length"));
      return gone();
    }
    const { readable, writable } = new FixedLengthStream(length), from = request.body.getReader({ mode: "byob" }), to = writable.getWriter();
    question.resolve({ body: readable, length, range: part?.[0] });
    // Counting each small piece as it comes takes twenty times the processor time that passing it on does. So we take bigger ones.
    let sent = 0, buffer = new ArrayBuffer(1 << 20);
    try {
      for (let isDone = false; !isDone; ) {
        const { value, done } = await from.readAtLeast(1 << 16, new Uint8Array(buffer));
        this.heard = Date.now();
        isDone = done;
        if (!value?.byteLength) continue;
        await to.write(value);
        sent += value.byteLength;
        buffer = value.buffer;
      }
      await to.close();
      return new Response(null, { status: 204 });
    } catch {
      // The viewer has left. This answer stops the upload.
      return gone();
    } finally { if (this.isCounted) this.credit.spend(sent); }
  }

  // ---- The viewer's side

  async #show(film, file, request) {
    if (!this.isKnown || this.kept.get("blocked")) throw new Trouble(404, "missing");
    await this.#renew();
    if (this.isCounted && !this.credit.left) throw new Trouble(503, "credit");
    const { body, length, range } = await this.#ask({ film, file, range: /^bytes=\d+-\d*$/.exec(request.headers.get("range") ?? "")?.[0] }, request.signal);
    this.#countViewer(request.headers.get("cf-connecting-ip"), length);
    return new Response(body, { status: range ? 206 : 200, headers: { "accept-ranges": "bytes", ...(range && { "content-range": range }) } });
  }

  #countViewer(address, bytes) {
    if (!address || !this.isCounted) return;
    if (Date.now() > this.viewers.until) this.viewers = { until: Date.now() + DAY, bytes: new Map() };
    const sum = (this.viewers.bytes.get(address) ?? 0) + bytes;
    if (sum > PER_ADDRESS) throw new Trouble(429, "address");
    this.viewers.bytes.set(address, sum);
  }
}

/** Hands out the free credit. There is one of these for the whole relay. */
export class Till extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.pot = new Pot(ctx.storage.kv, (env.FREE_GB_A_DAY || 200) * GB);
  }

  take(bytes, address) { return this.pot.take(bytes, address); }
}
