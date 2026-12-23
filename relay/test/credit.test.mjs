import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import { Credit, GB, Pot } from "../src/credit.js";

function book(date = "2026-12-23") {
  const db = new DatabaseSync(":memory:"), credit = new Credit({ exec: (text, ...values) => db.prepare(text).all(...values) }, () => Date.parse(date));
  credit.open();
  return { credit, on: (day) => (date = day) };
}

test("the free allowance lasts 30 days and doesn't add up", () => {
  const { credit, on } = book();
  assert.ok(credit.isFreeDue);
  for (let i = 0; i < 2; i++) credit.addFree(5 * GB);
  credit.spend(2 * GB);
  assert.equal(credit.left, 3 * GB);
  on("2027-01-21T23:59:59Z");
  assert.ok(!credit.isFreeDue);
  assert.equal(credit.left, 3 * GB);
  on("2027-01-22");
  assert.ok(credit.isFreeDue);
  assert.equal(credit.left, 0);
  credit.addFree(5 * GB);
  assert.equal(credit.left, 5 * GB);
});

test("what ends first is used first, and bought credit stays", () => {
  const { credit, on } = book();
  credit.addFree(5 * GB);
  credit.add("pack 1", 500 * GB);
  credit.add("subscription January", 100 * GB, Date.parse("2027-01-20"));
  credit.spend(4 * GB);
  assert.equal(credit.left, 601 * GB);
  credit.spend(97 * GB);
  assert.equal(credit.left, 504 * GB);
  on("2027-01-20");
  assert.equal(credit.left, 504 * GB);
  on("2027-01-22");
  assert.equal(credit.left, 500 * GB);
  credit.spend(1000 * GB);
  assert.equal(credit.left, 0);
});

test("the same receipt counts once, also when it is used up, and a refund takes back what is left", () => {
  const { credit } = book();
  assert.equal(credit.left, 0);
  for (let i = 0; i < 2; i++) credit.add("receipt", 10 * GB);
  credit.spend(4 * GB);
  credit.void("receipt"); credit.void("receipt"); credit.void("unknown");
  credit.add("receipt", 10 * GB);
  assert.equal(credit.left, 0);
  credit.void("receipt", false);
  assert.equal(credit.left, 6 * GB);
  credit.spend(6 * GB);
  credit.add("receipt", 10 * GB);
  assert.equal(credit.left, 0);
});

test("all accounts together get only so much for free in a day, and one address only a part of it", () => {
  const kept = new Map(), day = 864e5;
  let now = 100 * day;
  const pot = () => new Pot({ get: (key) => kept.get(key), put: (key, value) => kept.set(key, value) }, 40 * GB, () => now), first = pot();
  assert.deepEqual(Array.from({ length: 6 }, () => first.take(5 * GB, "a") / GB), [5, 5, 5, 5, 5, 0]);
  // It remembers what it gave after a restart, but no address.
  const second = pot();
  assert.deepEqual([second.take(5 * GB, "b"), second.take(5 * GB, "a"), second.take(5 * GB), second.take(5 * GB, "c")].map((n) => n / GB), [5, 5, 5, 0]);
  assert.ok(!JSON.stringify([...kept]).includes('"a"'));
  now += day;
  assert.equal(second.take(5 * GB, "a"), 5 * GB);
});
