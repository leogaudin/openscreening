// A Mac as the relay sees it, for tests: answers questions from an object with files.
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
export async function mac(base, headers, files, { silent = false, id = "mac" } = {}) {
  const seen = [], results = [], line = new WebSocket(`${base.replace("http", "ws")}/v1/line?mac=${id}`, { headers });
  await new Promise((done, fail) => { line.onopen = done; line.onerror = () => fail(new Error("no line")); });
  const reply = async (question) => {
    const { id, film, file, range } = question, found = files(film, file), path = "/v1/answer/" + id;
    if (!found) return call(base, "DELETE", path, { headers });
    const size = found.size ?? found.length, [, from, to] = /^bytes=(\d+)-(\d*)$/.exec(range ?? "") ?? [], start = +(from ?? 0), end = to ? Math.min(+to, size - 1) : size - 1;
    const body = typeof found === "function" ? found(start, end) : found.subarray(start, end + 1);
    return call(base, "PUT", path, { headers: { ...headers, "content-length": end - start + 1, ...(range && { "content-range": `bytes ${start}-${end}/${size}` }) }, body });
  };
  line.onmessage = ({ data }) => {
    seen.push(JSON.parse(data));
    if (!silent) reply(seen.at(-1)).then((res) => { res.resume(); results.push(res.statusCode); }, (error) => results.push(error.code));
  };
  return { seen, results, line, stop: () => line.close(), reply };
}
