from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import time
from pathlib import Path

DATA_DIR = Path("/data")
DATA_DIR.mkdir(parents=True, exist_ok=True)
PO_EVENT_LOG = DATA_DIR / "purchase_orders.jsonl"
PAYMENT_EVENT_LOG = DATA_DIR / "payments.jsonl"


class MockVendorHandler(BaseHTTPRequestHandler):
    server_version = "MockVendor/0.1"

    def _send_json(self, status_code, payload):
        body = json.dumps(payload, indent=2).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._send_json(200, {"status": "ok", "service": "mock-vendor"})
            return
        self._send_json(404, {"error": "not_found", "path": self.path})

    def do_POST(self):
        if self.path == "/purchase-orders":
            self._handle_purchase_order()
            return

        if self.path == "/payments":
            self._handle_payment()
            return

        self._send_json(404, {"error": "not_found", "path": self.path})

    def _read_json_body(self):
        content_length = int(self.headers.get("Content-Length", "0"))
        raw_body = self.rfile.read(content_length)
        return json.loads(raw_body.decode("utf-8"))

    def _write_event(self, path, payload):
        record = {
            "received_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "headers": {key: value for key, value in self.headers.items()},
            "payload": payload,
        }
        with path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(record) + "\n")

    def _handle_purchase_order(self):
        try:
            payload = self._read_json_body()
            self._write_event(PO_EVENT_LOG, payload)
            self._send_json(
                202,
                {
                    "status": "accepted",
                    "po_number": payload.get("po_number"),
                    "outbox_id": payload.get("_outbox_id"),
                    "outbox_dedupe_key": payload.get("_outbox_dedupe_key"),
                },
            )
        except json.JSONDecodeError as exc:
            self._send_json(400, {"error": "invalid_json", "message": str(exc)})
        except Exception as exc:
            self._send_json(500, {"error": "server_error", "message": str(exc)})

    def _handle_payment(self):
        try:
            payload = self._read_json_body()
            self._write_event(PAYMENT_EVENT_LOG, payload)
            self._send_json(
                202,
                {
                    "status": "accepted",
                    "payment_reference": payload.get("payment_reference"),
                    "invoice_id": payload.get("invoice_id"),
                    "invoice_number": payload.get("invoice_number"),
                    "outbox_id": payload.get("_outbox_id"),
                    "outbox_dedupe_key": payload.get("_outbox_dedupe_key"),
                },
            )
        except json.JSONDecodeError as exc:
            self._send_json(400, {"error": "invalid_json", "message": str(exc)})
        except Exception as exc:
            self._send_json(500, {"error": "server_error", "message": str(exc)})

    def log_message(self, format, *args):
        print("%s - %s" % (self.address_string(), format % args), flush=True)


if __name__ == "__main__":
    server = HTTPServer(("0.0.0.0", 8080), MockVendorHandler)
    print("Mock vendor listening on 0.0.0.0:8080", flush=True)
    server.serve_forever()
