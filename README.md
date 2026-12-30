# three-way-match

Checks a supplier's invoice against what was ordered and what actually arrived. If all three agree, the payment is queued. If anything differs, the invoice is held for a person, with the reason written down.

```mermaid
flowchart LR
    A[Stock is low] --> B[Purchase order]
    B --> C[Goods received]
    C --> D{Order = delivery = invoice?}
    I[Invoice] --> D
    D -->|yes| E[Payment queued once]
    D -->|no| F[Held for a person]
```

## What holds an invoice

- A price that differs from the order
- A quantity that differs from the delivery
- An item that was never ordered, is missing, or is billed twice
- A total that does not add up, or another currency
- An invoice that comes before the goods, or a second invoice for the same order

## Try it

The rules are plain PostgreSQL. The tests run the real SQL files inside Node, so you need no database:

```bash
npm install
npm test
```

To run the whole process with PostgreSQL, n8n and a mock supplier, you need Docker:

```bash
bash scripts/demo.sh
```

It ends with one order, one payment and nothing held. n8n then runs at <http://localhost:5679>. The demo runs six of the seven workflows. The dashboard answers a web request, so you activate it in n8n first; the automated run does not cover it.

## How it is built

| Part | Job |
|---|---|
| [db/](db) | Tables and rules. PostgreSQL decides what may be paid. |
| [n8n/workflows/](n8n/workflows) | Seven workflows that call those rules in order |
| [mock-vendor/](mock-vendor) | A small stand-in for the supplier and the payment service |
| [tests/](tests) | 21 tests of the rules |

There is no AI model in this process. Whether an invoice matches has one right answer, so a fixed rule decides. A model could read a PDF invoice and fill in the fields, and the same rules would still check it.

Orders and payments go through an outbox: the database saves the request in the same step as the decision, then a separate worker sends it. A crash in between does not lose the payment. Every request carries a fixed reference, so the receiver can spot a repeat.

## What testing found

I built this in June 2026 as a private project. Before publishing it I wrote the tests, and they showed faults that the normal run had hidden:

| Fault | Effect |
|---|---|
| One item billed twice in place of another | The invoice was approved for payment |
| Invoice before the goods, or a second invoice | The check crashed, so nobody was told |
| Two suppliers using the same invoice number | The second one could not be processed |
| The audit worker also picked up payment requests | They could be marked as sent without being sent |
| Several requests sent in one run | Only the first was marked as sent |
| A fresh start installed the rules in the wrong database | The process could not run on a new machine |

All are fixed here. The first four have their own tests, and the last is covered by a full run on every change.

## Limits

- Tax and shipping are added to the total but not checked, because the order does not store them.
- Quantities and prices must be equal. There is no tolerance for small differences.
- An invoice can only match an order that has fully arrived.
- Deliveries, invoices and payments are sample data. No real money or supplier is connected.
- The passwords in this repo are placeholders for local use. Change them before running it anywhere else.

## Licence

[MIT](LICENSE)
