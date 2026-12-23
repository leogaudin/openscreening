import { createHash, timingSafeEqual } from "node:crypto";

const alphabet = "abcdefghijklmnopqrstuvwxyz234567";
const sha = (text) => createHash("sha256").update(text).digest();

/** The public name of an account, made from its secret. It is part of every link, so nobody can take the address of somebody else's film. */
export const nameOf = (secret) => Array.from(sha("openscreening relay v1 " + secret).subarray(0, 20), (byte) => alphabet[byte & 31]).join("");

/** The same name as a UUID, which is what Apple ties a purchase to. */
export function tokenOf(name) {
  const number = [...name].reduce((sum, letter) => (sum << 5n) | BigInt(alphabet.indexOf(letter)), 0n), hex = number.toString(16).padStart(30, "0");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-4${hex.slice(12, 15)}-8${hex.slice(15, 18)}-${hex.slice(18)}`;
}

export function nameOfToken(token) {
  const hex = String(token).toLowerCase().replaceAll("-", "");
  if (!/^0{5}[0-9a-f]{7}4[0-9a-f]{3}8[0-9a-f]{15}$/.test(hex)) return null;
  const number = BigInt("0x" + hex.slice(0, 12) + hex.slice(13, 16) + hex.slice(17));
  return Array.from({ length: 20 }, (_, i) => alphabet[Number((number >> BigInt(5 * (19 - i))) & 31n)]).join("");
}

/** Compares two keys without telling by the time it takes how much of them is right. */
export const isSame = (a, b) => timingSafeEqual(sha(a ?? ""), sha(b));
