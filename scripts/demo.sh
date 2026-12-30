#!/usr/bin/env bash
# Runs the whole process once on a fresh stack: order, delivery, invoice, payment, report.
set -euo pipefail
cd "$(dirname "$0")/.."

n8n() { timeout 90 docker compose exec -T -e N8N_RUNNERS_MODE=internal -e N8N_RUNNERS_BROKER_PORT=5690 n8n n8n "$@"; }
id() { sed -n 's/^  "id": "\(.*\)",$/\1/p' "n8n/workflows/$1.json" | head -1; }

docker compose up -d
echo "Waiting for n8n"
for _ in $(seq 60); do curl -fs http://localhost:5679/healthz/readiness >/dev/null && break; sleep 2; done

n8n import:credentials --input=/import/credentials/local-postgres.json
n8n import:workflow --separate --input=/import/workflows

for name in 1-procurement 2-send-purchase-orders 3-receiving 4-invoice-match 5-send-payments 6-audit-events; do
  echo "== $name"
  n8n execute --id="$(id "$name")" >/tmp/"$name".log 2>&1 || { tail -60 /tmp/"$name".log; exit 1; }
done

echo "== result"
docker compose exec -T postgres psql -U postgres -d supply_chain -At \
  -c "SELECT jsonb_pretty(supply_chain.get_mvp_dashboard_report() -> 'summary')" | tee /tmp/summary.json
