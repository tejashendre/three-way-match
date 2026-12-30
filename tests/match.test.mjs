import { test, before, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { openDatabase, order, receive, invoiceFor, match, one } from "./db.mjs";

let db;
before(async () => { db = await openDatabase(); });
beforeEach(() => db.exec("BEGIN"));
afterEach(() => db.exec("ROLLBACK"));

async function received() {
  const po = await order(db);
  await receive(db, po);
  return po;
}
async function flagged(invoice, reason) {
  const result = await match(db, invoice);
  assert.equal(result.status, "EXCEPTION");
  assert.match(result.match_error, reason);
  assert.equal(await one(db, "SELECT count(*)::int FROM supply_chain.ap_exception_queue WHERE status = 'OPEN'"), 1);
  await assert.rejects(one(db, "SELECT supply_chain.enqueue_payment_dispatch($1)", [result.invoice_id]), /must be MATCHED/);
}

test("an invoice that agrees with the order and the delivery is matched", async () => {
  const result = await match(db, invoiceFor(await received()));
  assert.equal(result.status, "MATCHED");
  assert.equal(result.total_amount, 435);
});

test("a wrong price is held", async () => {
  const invoice = invoiceFor(await received());
  invoice.line_items[0].unit_price = 9;
  await flagged(invoice, /unit price 9\.0000 does not equal PO unit price 1\.3200/);
});

test("a wrong quantity is held", async () => {
  const invoice = invoiceFor(await received());
  invoice.line_items[0].quantity_invoiced += 1;
  await flagged(invoice, /does not equal received quantity/);
});

test("an item that was never ordered is held", async () => {
  const invoice = invoiceFor(await received());
  invoice.line_items[0].sku = "NOT-ORDERED";
  await flagged(invoice, /is not on PO/);
});

test("one item billed twice in place of another is held", async () => {
  const invoice = invoiceFor(await received());
  invoice.line_items[0] = { ...invoice.line_items[1] };
  await flagged(invoice, /billed more than once/);
});

test("a missing line is held", async () => {
  const invoice = invoiceFor(await received());
  invoice.line_items.pop();
  await flagged(invoice, /Invoice has 1 lines but PO has 2 lines/);
});

test("a total that does not add up is held", async () => {
  await flagged(invoiceFor(await received(), { total_amount: 436 }), /Invoice total/);
});

test("another currency is held", async () => {
  await flagged(invoiceFor(await received(), { currency: "EUR" }), /does not match PO currency/);
});

test("an invoice that arrives before the goods is held", async () => {
  await flagged(invoiceFor(await order(db)), /must be GOODS_RECEIVED.*PENDING_DELIVERY/);
});

test("a second invoice for a matched order is held", async () => {
  const po = await received();
  await match(db, invoiceFor(po));
  await flagged(invoiceFor(po, { invoice_number: "INV-2" }), /current status is MATCHED/);
});

test("the same invoice sent twice is recorded once", async () => {
  const po = await received();
  await match(db, invoiceFor(po));
  const again = await match(db, invoiceFor(po));
  assert.equal(again.message, "Invoice was already processed");
  assert.equal(await one(db, "SELECT count(*)::int FROM supply_chain.invoices"), 1);
});

test("a corrected invoice can be matched after a held one", async () => {
  const po = await received();
  await flagged(invoiceFor(po, { total_amount: 1 }), /Invoice total/);
  await db.exec("ROLLBACK; BEGIN");
  const po2 = await received();
  await match(db, invoiceFor(po2, { total_amount: 1 }));
  assert.equal((await match(db, invoiceFor(po2, { invoice_number: "INV-1-CORRECTED" }))).status, "MATCHED");
});
