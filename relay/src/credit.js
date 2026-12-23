// What an account may still send. Every piece of credit is one entry: so many bytes, until a date or for good.
// The free allowance, a subscription, a pack and a gift only differ in who adds the entry, and for how long it lasts.
export const GB = 1e9, FREE = "free";
const DAYS = 30, DAY = 864e5;
/** A shop may charge for the next month a little late, or try again when a card fails. Films go on meanwhile. */
export const GRACE = 3 * DAY;
/** The months of one subscription share the first two words of their `ref`. */
export const planOf = (ref) => ref.split(" ", 2).join(" ");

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

  /** Hands over what is left of a plan. Its entries stay here, empty, so that the same receipt never counts again. */
  take(plan) {
    this.#forget();
    const mine = [...this.sql.exec("SELECT * FROM credit WHERE ref = ?1 OR substr(ref, 1, length(?1) + 1) = ?1 || ' '", plan)];
    for (const { ref } of mine) this.sql.exec("UPDATE credit SET left = 0 WHERE ref = ?", ref);
    return mine;
  }

  /** Takes over the entries of another account. */
  receive(entries) {
    for (const { ref, bytes, left, until, void: isVoid } of entries) {
      this.sql.exec("INSERT INTO credit VALUES (?, ?, ?, ?, ?) ON CONFLICT DO UPDATE SET left = left + excluded.left, void = excluded.void", ref, bytes, left, until, isVoid);
    }
  }

  /** The free allowance lasts 30 days. Then it is time for the next one. */
  get isFreeDue() { this.#forget(); return [...this.sql.exec("SELECT 1 FROM credit WHERE ref = ?", FREE)].length === 0; }
  addFree(bytes) { this.add(FREE, bytes, this.now() + DAYS * DAY); }

  #forget() { this.sql.exec("DELETE FROM credit WHERE until <= ?", this.now()); }

  empty() { this.sql.exec("UPDATE credit SET left = 0"); }

  /** When the last entry ends. Null if one stays for good, undefined if there is none. */
  get end() { this.#forget(); return [...this.sql.exec("SELECT until FROM credit ORDER BY until IS NOT NULL, until DESC LIMIT 1")][0]?.until; }

  /** What can be used now. What ends first is used first. */
  #entries() {
    this.#forget();
    return [...this.sql.exec("SELECT ref, left FROM credit WHERE left > 0 AND NOT void ORDER BY until IS NULL, until")];
  }

  /** Credit that ends on a date and was not a gift to everybody is a plan. The latest comes first. */
  get plans() {
    this.#forget();
    return [...this.sql.exec("SELECT ref FROM credit WHERE until IS NOT NULL AND ref <> ? AND NOT void ORDER BY until DESC", FREE)].map(({ ref }) => planOf(ref));
  }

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
