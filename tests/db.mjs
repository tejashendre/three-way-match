// Runs the real SQL files in PGlite (PostgreSQL compiled to WebAssembly), so the tests need no server.
import { readFileSync, readdirSync } from "node:fs";
import { PGlite } from "@electric-sql/pglite";
import { pgcrypto } from "@electric-sql/pglite/contrib/pgcrypto";

const root = new URL("../db/", import.meta.url);
const read = (name) => readFileSync(new URL(name, root), "utf8");

export async function openDatabase() {
  const db = await PGlite.create({ extensions: { pgcrypto } });
  const init = read("init.sql").replaceAll("\r\n", "\n");
  // init.sql first creates two databases and connects to one. PGlite has a single database, so start after that.
  const schema = init.slice(init.indexOf("\\connect supply_chain") + "\\connect supply_chain".length);
  await db.exec("CREATE ROLE supply_chain_app;");
  await db.exec(schema.replace(/^ALTER DATABASE .*$/m, ""));
  for (const file of readdirSync(new URL("migrations/", root)).sort()) await db.exec(read(`migrations/${file}`));
  await db.exec(read("seed_phase2.sql"));
  // The workflows log in as this role, so the tests use it too.
  await db.exec("SET ROLE supply_chain_app;");
  return db;
}

export const one = async (db, sql, params = []) => Object.values((await db.query(sql, params)).rows[0])[0];
const call = (db, fn, payload) => one(db, `SELECT supply_chain.${fn}($1::jsonb)`, [JSON.stringify(payload)]);

export async function order(db, key = "run-1") {
  const run = await one(db, "SELECT supply_chain.create_procurement_purchase_orders($1)", [key]);
  return run.purchase_orders[0];
}

export const receive = (db, po, reference = "DEL-1", items) =>
  call(db, "process_delivery_payload", {
    po_number: po.po_number,
    delivery_reference: reference,
    items: items ?? po.line_items.map((l) => ({ line_number: l.line_number, quantity_delivered: l.quantity_ordered })),
  });

export const invoiceFor = (po, changes = {}) => ({
  invoice_number: "INV-1",
  po_number: po.po_number,
  currency: "USD",
  line_items: po.line_items.map((l) => ({ sku: l.sku, quantity_invoiced: l.quantity_ordered, unit_price: l.unit_price })),
  ...changes,
});

export const match = (db, invoice) => call(db, "process_invoice_payload", invoice);
