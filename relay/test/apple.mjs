// A made-up Apple: a root, a middle and a leaf certificate, and purchases signed with them.
import { execFileSync } from "node:child_process";
import { X509Certificate, createPrivateKey, sign } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

export function fakeApple({ marks = true } = {}) {
  const folder = mkdtempSync(join(tmpdir(), "apple-")), at = (name) => join(folder, name);
  const run = (...args) => execFileSync("openssl", args, { cwd: folder, stdio: "pipe" });
  const mark = (oid) => (marks ? `\n${oid}=DER:0500` : "");
  writeFileSync(at("root.ext"), "basicConstraints=critical,CA:TRUE");
  writeFileSync(at("middle.ext"), "basicConstraints=critical,CA:TRUE" + mark("1.2.840.113635.100.6.2.1"));
  writeFileSync(at("leaf.ext"), "basicConstraints=critical,CA:FALSE" + mark("1.2.840.113635.100.6.11.1"));
  for (const [name, by] of [["root", "root"], ["middle", "root"], ["leaf", "middle"]]) {
    run("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", name + ".key");
    run("req", "-new", "-key", name + ".key", "-subj", "/CN=Test " + name, "-out", name + ".csr");
    const signer = name === by ? ["-signkey", "root.key"] : ["-CA", by + ".pem", "-CAkey", by + ".key", "-CAcreateserial"];
    run("x509", "-req", "-in", name + ".csr", ...signer, "-days", "30", "-extfile", name + ".ext", "-out", name + ".pem");
  }
  const certs = ["leaf", "middle", "root"].map((name) => new X509Certificate(readFileSync(at(name + ".pem")))), key = createPrivateKey(readFileSync(at("leaf.key")));
  rmSync(folder, { recursive: true });
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  return {
    root: certs[2],
    sign(body, chain = certs) {
      const text = part({ alg: "ES256", x5c: chain.map((cert) => cert.raw.toString("base64")) }) + "." + part(body);
      return text + "." + sign("sha256", Buffer.from(text), { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
    },
  };
}
