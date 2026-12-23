// Starts the relay, or manages it: node main.mjs [status | credit <name> <GB> | block <name> <why> | unblock <name>]
import { X509Certificate } from "node:crypto";
import { existsSync, mkdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { GB, Ledger } from "./ledger.mjs";
import { createRelay } from "./relay.mjs";

const { PORT = 8080, DATA = "data", PLAYER, PRODUCTS, BUNDLE = "org.leogaudin.openscreening", FREE_GB = 5, FREE_GB_A_DAY = 200, TAKES_SANDBOX, BEHIND_PROXY } = process.env;
const here = (path) => join(import.meta.dirname, path);
if (!existsSync(DATA)) mkdirSync(DATA, { recursive: true, mode: 0o700 });
const ledger = new Ledger(join(DATA, "credit.db"), { free: FREE_GB * GB, freeADay: FREE_GB_A_DAY * GB });
const [command, name, ...rest] = process.argv.slice(2);

const commands = {
  status: () => console.table(ledger.sql("SELECT kind, count(*) AS entries, round(sum(bytes) / 1e9, 2) AS GB FROM entries GROUP BY kind").all()),
  credit: () => { ledger.open(name); ledger.book("gift", `${name} ${Date.now()}`, name, rest[0] * GB); console.log(ledger.account(name)); },
  block: () => console.log(ledger.block(name, rest.join(" ") || "blocked") ? "blocked" : "no such account"),
  unblock: () => console.log(ledger.block(name, null) ? "unblocked" : "no such account"),
};

if (command) {
  if (!commands[command]) { console.error("Commands: " + Object.keys(commands).join(", ")); process.exit(1); }
  commands[command]();
  ledger.close();
} else {
  const server = createRelay({
    ledger, products: JSON.parse(PRODUCTS || "{}"), bundle: BUNDLE, takesSandbox: TAKES_SANDBOX === "1", isBehindProxy: BEHIND_PROXY === "1",
    player: readFileSync(PLAYER ?? here("../Sources/ScreeningKit/Resources/player.html"), "utf8"),
    root: new X509Certificate(readFileSync(here("apple-root-g3.pem"))),
  });
  server.listen(PORT, () => console.log(`Relay on port ${PORT}`));
  for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => { server.close(() => { ledger.close(); process.exit(0); }); server.closeAllConnections(); });
}
