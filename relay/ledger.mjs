// Credit, and nothing else: the relay does not know which films there are. One credit is 1 GB sent to viewers.
import { DatabaseSync } from "node:sqlite";

export const GB = 1e9, DAY = 864e5;

export class Trouble extends Error {
  constructor(status, code) { super(code); Object.assign(this, { status, code }); }
}

export class Ledger {
  /** `free`: credit for a new Mac. `freeADay`: the most that is given away in a day. */
  constructor(file, { free = 5 * GB, freeADay = 200 * GB, now = Date.now } = {}) {
    Object.assign(this, { free, freeADay, now, prepared: new Map(), db: new DatabaseSync(file) });
    this.db.exec(`
      PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;
      CREATE TABLE IF NOT EXISTS accounts (name TEXT PRIMARY KEY, balance INTEGER NOT NULL DEFAULT 0, blocked TEXT) STRICT;
      CREATE TABLE IF NOT EXISTS entries (kind TEXT NOT NULL, ref TEXT NOT NULL, account TEXT NOT NULL REFERENCES accounts, bytes INTEGER NOT NULL,
        time INTEGER NOT NULL, PRIMARY KEY (kind, ref)) STRICT, WITHOUT ROWID;`);
  }

  sql(text) {
    if (!this.prepared.has(text)) this.prepared.set(text, this.db.prepare(text));
    return this.prepared.get(text);
  }

  account(name) { return this.sql("SELECT * FROM accounts WHERE name = ?").get(name); }
  open(name) { this.sql("INSERT OR IGNORE INTO accounts (name) VALUES (?)").run(name); }
  block(name, why) { return this.sql("UPDATE accounts SET blocked = ? WHERE name = ?").run(why, name).changes > 0; }

  /** Every change of a balance has an entry that says why. The same `ref` counts once, or is added up when it `grows`. */
  book(kind, ref, account, bytes, grows = false) {
    this.db.exec("BEGIN IMMEDIATE");
    try {
      const again = grows ? "UPDATE SET bytes = bytes + excluded.bytes" : "NOTHING";
      const { changes } = this.sql(`INSERT INTO entries VALUES (?, ?, ?, ?, ?) ON CONFLICT DO ${again}`).run(kind, ref, account, bytes, this.now());
      if (changes) this.sql("UPDATE accounts SET balance = balance + ? WHERE name = ?").run(bytes, account);
      this.db.exec("COMMIT");
      return changes > 0;
    } catch (error) {
      this.db.exec("ROLLBACK");
      throw error;
    }
  }

  entry(kind, ref) { return this.sql("SELECT * FROM entries WHERE kind = ? AND ref = ?").get(kind, ref); }

  /** The free credit, once per account, as long as today's budget lasts. */
  welcome(name) {
    if (this.entry("free", name)) return;
    const { given } = this.sql("SELECT coalesce(sum(bytes), 0) AS given FROM entries WHERE kind = 'free' AND time > ?").get(this.now() - DAY);
    if (given + this.free <= this.freeADay) this.book("free", name, name, this.free);
  }

  /** One entry per account and day. */
  sent(name, bytes) { this.book("traffic", `${name} ${new Date(this.now()).toISOString().slice(0, 10)}`, name, -bytes, true); }

  buy(name, transaction, bytes) { return this.book("bought", transaction, name, bytes); }

  /** Apple paid the customer back, or took that decision back. */
  refund(transaction, isUndone = false) {
    const sale = this.entry("bought", transaction), wanted = sale && !isUndone ? -sale.bytes : 0;
    const change = wanted - (this.entry("refund", transaction)?.bytes ?? 0);
    return !!sale && change !== 0 && this.book("refund", transaction, sale.account, change, true);
  }

  close() { this.db.close(); }
}
