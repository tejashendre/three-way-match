import { test, before, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { openDatabase, order, receive, invoiceFor, match, one } from "./db.mjs";

let db;
before(async () => { db = await openDatabase(); });
beforeEach(() => db.exec("BEGIN"));
afterEach(() => db.exec("ROLLBACK"));

const stock = () => one(db, "SELECT current_stock::int FROM supply_chain.inventory_items WHERE sku = 'BEARING-608ZZ'");
const claim = async (destination) =>
  (await db.query("SELECT * FROM supply_chain.claim_integration_outbox_by_destination('test', $1, 50)", [destination])).rows;

test("only items at or below the reorder level are ordered", async () => {
  const po = await order(db);
  assert.deepEqual(po.line_items.map((l) => [l.sku, l.quantity_ordered]), [["BEARING-608ZZ", 125], ["BELT-HTD-5M-300", 60]]);
});

test("running procurement twice with one key makes one order", async () => {
  const first = await order(db);
  assert.equal((await order(db)).po_number, first.po_number);
  assert.equal(await one(db, "SELECT count(*)::int FROM supply_chain.purchase_orders"), 1);
});

test("a delivery adds stock once, even when it is reported twice", async () => {
  const po = await order(db);
  const start = await stock();
  await receive(db, po);
  assert.equal((await receive(db, po)).status, "ALREADY_APPLIED");
  assert.equal(await stock(), start + 125);
});

test("a part delivery leaves the order open", async () => {
  const po = await order(db);
  const result = await receive(db, po, "DEL-1", [{ line_number: 1, quantity_delivered: 5 }]);
  assert.equal(result.po_status, "PARTIALLY_RECEIVED");
});

test("more goods than ordered are refused", async () => {
  const po = await order(db);
  await assert.rejects(receive(db, po, "DEL-1", [{ line_number: 1, quantity_delivered: 126 }]), /over-receive/);
});

test("a payment is queued once and closes the invoice and the order", async () => {
  const po = await order(db);
  await receive(db, po);
  const { invoice_id } = await match(db, invoiceFor(po));
  const enqueue = () => one(db, "SELECT supply_chain.enqueue_payment_dispatch($1)", [invoice_id]);
  assert.equal((await enqueue()).status, "ENQUEUED");
  assert.equal((await enqueue()).status, "ALREADY_ENQUEUED");

  const [job, ...rest] = await claim("http.payment.gateway");
  assert.equal(rest.length, 0);
  assert.equal((await claim("http.payment.gateway")).length, 0, "a claimed payment is not handed out again");
  const pay = () => one(db, "SELECT supply_chain.complete_payment_outbox_dispatch($1, $2, $3)",
    [job.outbox_id, invoice_id, job.request_payload.body.payment_reference]);
  await pay();
  await pay();
  assert.equal(await one(db, "SELECT count(*)::int FROM supply_chain.payment_attempts"), 1);
  const report = await one(db, "SELECT supply_chain.get_mvp_dashboard_report()");
  assert.equal(report.summary.paid_count, 1);
});

test("the audit worker never takes a payment", async () => {
  const po = await order(db);
  await receive(db, po);
  const { invoice_id } = await match(db, invoiceFor(po));
  await one(db, "SELECT supply_chain.enqueue_payment_dispatch($1)", [invoice_id]);
  const { rows } = await db.query("SELECT DISTINCT destination FROM supply_chain.claim_integration_outbox('test', 50)");
  assert.deepEqual(rows, [{ destination: "local-audit-sink" }]);
  assert.equal((await claim("http.payment.gateway")).length, 1);
});

test("two suppliers can use the same delivery and invoice numbers", async () => {
  const first = await order(db);
  await receive(db, first);
  const a = await match(db, invoiceFor(first));
  await db.exec(`UPDATE supply_chain.vendor_item_catalog
                 SET vendor_id = (SELECT id FROM supply_chain.vendors WHERE vendor_code = 'GLOBAL_PARTS');
                 UPDATE supply_chain.inventory_items SET current_stock = 1;`);
  const second = await order(db, "run-2");
  assert.equal((await receive(db, second)).status, "APPLIED");
  const b = await match(db, invoiceFor(second));
  assert.equal(b.status, "MATCHED");
  const references = [];
  for (const { invoice_id } of [a, b]) {
    references.push((await one(db, "SELECT supply_chain.enqueue_payment_dispatch($1)", [invoice_id])).payment_reference);
  }
  assert.deepEqual(references, ["PAY-ACME_SUPPLY-INV-1", "PAY-GLOBAL_PARTS-INV-1"]);
});

test("the event history cannot be edited", async () => {
  await order(db);
  await assert.rejects(db.query("UPDATE supply_chain.domain_events SET event_type = 'x.y'"), /append-only/);
});
