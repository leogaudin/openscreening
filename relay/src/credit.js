// What an account may still send. Every piece of credit is one entry: so many bytes, until a date or for good.
// The free allowance, a subscription, a pack and a gift only differ in who adds the entry, and for how long it lasts.
export const GB = 1e9, FREE = "free";
const DAYS = 30, DAY = 864e5;

export class Credit {
  constructor(sql, now = Date.now) { Object.assign(this, { sql, now }); }

  open() {
    this.sql.exec(`CREATE TABLE IF NOT EXISTS credit (ref TEXT PRIMARY KEY, bytes INTEGER NOT NULL, left INTEGER NOT NULL,
      until INTEGER, void INTEGER NOT NULL DEFAULT 0) STRICT, WITHOUT ROWID`);
  }

  /** `ref` names the reason, for example a receipt. The same one counts once. */
  add(ref, bytes, until = null) {
    this.sql.exec("INSERT INTO credit (ref, bytes, left, until) VALUES (?, ?, ?, ?) ON CONFLICT DO NOTHING", ref, bytes, bytes, until);
  }

  /** Takes back what is left of an entry, for example after a refund, or gives it back. */
  void(ref, isVoid = true) { this.sql.exec("UPDATE credit SET void = ? WHERE ref = ?", Number(isVoid), ref); }

  /** The free allowance lasts 30 days. Then it is time for the next one. */
  get isFreeDue() { this.#forget(); return [...this.sql.exec("SELECT 1 FROM credit WHERE ref = ?", FREE)].length === 0; }
  addFree(bytes) { this.add(FREE, bytes, this.now() + DAYS * DAY); }

  #forget() { this.sql.exec("DELETE FROM credit WHERE until <= ?", this.now()); }

  /** What can be used now. What ends first is used first. */
  #entries() {
    this.#forget();
    return [...this.sql.exec("SELECT ref, left FROM credit WHERE left > 0 AND NOT void ORDER BY until IS NULL, until")];
  }

  /** Credit that ends on a date and was not a gift to everybody: a plan. */
  get hasPlan() { this.#forget(); return [...this.sql.exec("SELECT 1 FROM credit WHERE until IS NOT NULL AND ref <> ? AND NOT void", FREE)].length > 0; }

  get left() { return this.#entries().reduce((sum, { left }) => sum + left, 0); }

  spend(bytes) {
    for (const { ref, left } of this.#entries()) {
      const part = Math.min(left, bytes);
      this.sql.exec("UPDATE credit SET left = left - ? WHERE ref = ?", part, ref);
      if (!(bytes -= part)) return;
    }
  }
}

/** The free credit of the whole relay: so much a day, for all accounts together. This is the most that strangers can cost. */
export class Pot {
  addresses = new Map();

  constructor(kept, aDay, now = Date.now) { Object.assign(this, { kept, aDay, now }); }

  /** Gives `bytes`, or nothing. One address gets five a day at most: these are counted in memory, and never written down. */
  take(bytes, address) {
    const today = Math.floor(this.now() / DAY), last = this.kept.get("given"), given = last?.day === today ? last.bytes : 0;
    if (last?.day !== today) this.addresses.clear();
    const times = this.addresses.get(address) ?? 0;
    if (given + bytes > this.aDay || (address && times >= 5)) return 0;
    this.addresses.set(address, times + 1);
    this.kept.put("given", { day: today, bytes: given + bytes });
    return bytes;
  }
}
