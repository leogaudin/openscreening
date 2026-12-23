// A Mac as the relay sees it, for tests: answers questions from an object with files.
import { createInterface } from "node:readline";
import http from "node:http";

const agent = new http.Agent({ keepAlive: true });
export const call = (base, method, path, { headers = {}, body } = {}) => new Promise((resolve, reject) => {
  const req = http.request(base + path, { method, headers, agent }, resolve);
  req.on("error", reject);
  body?.pipe ? body.on("error", () => req.destroy()).pipe(req) : req.end(body);
});

export async function read(res) {
  const pieces = [];
  for await (const piece of res) pieces.push(piece);
  return Buffer.concat(pieces);
}

/** `files(film, file)` gives a Buffer, a function (start, end) => stream with a `size`, or nothing. */
export async function mac(base, secret, files, { silent = false } = {}) {
  const headers = { authorization: "Bearer " + secret }, seen = [], results = [];
  const line = await call(base, "GET", "/v1/line", { headers });
  const reply = async (question) => {
    const { id, film, file, range } = question, found = files(film, file), path = "/v1/answer/" + id;
    if (!found) return call(base, "DELETE", path, { headers });
    const size = found.size ?? found.length, [, from, to] = /^bytes=(\d+)-(\d*)$/.exec(range ?? "") ?? [], start = +(from ?? 0), end = to ? Math.min(+to, size - 1) : size - 1;
    const body = typeof found === "function" ? found(start, end) : found.subarray(start, end + 1);
    return call(base, "PUT", path, { headers: { ...headers, "content-length": end - start + 1, ...(range && { "content-range": `bytes ${start}-${end}/${size}` }) }, body });
  };
  createInterface({ input: line }).on("line", (text) => {
    if (!text) return;
    seen.push(JSON.parse(text));
    if (!silent) reply(seen.at(-1)).then((res) => { res.resume(); results.push(res.statusCode); }, (error) => results.push(error.code));
  }).on("error", () => {});
  line.on("error", () => {});
  return { seen, results, line, stop: () => line.destroy(), reply };
}
