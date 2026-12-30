BEGIN;

CREATE INDEX IF NOT EXISTS idx_integration_outbox_destination_status_available
ON supply_chain.integration_outbox (destination, status, available_at, created_at);

CREATE OR REPLACE FUNCTION supply_chain.claim_integration_outbox_by_destination(
    p_worker_id text,
    p_destination text,
    p_limit integer DEFAULT 10
)
RETURNS TABLE (
    outbox_id uuid,
    domain_event_id uuid,
    event_type text,
    aggregate_type text,
    aggregate_key text,
    destination text,
    request_payload jsonb
)
LANGUAGE plpgsql
AS
$$
BEGIN
    IF p_destination IS NULL OR length(trim(p_destination)) = 0 THEN
        RAISE EXCEPTION 'p_destination is required';
    END IF;

    RETURN QUERY
    WITH claimed AS (
        SELECT o.id
        FROM supply_chain.integration_outbox o
        WHERE o.destination = p_destination
          AND (
              o.status IN ('PENDING', 'FAILED')
              OR (o.status = 'PROCESSING' AND o.locked_at < now() - interval '15 minutes')
          )
          AND o.available_at <= now()
          AND o.attempt_count < o.max_attempts
        ORDER BY o.created_at
        LIMIT GREATEST(COALESCE(p_limit, 10), 1)
        FOR UPDATE SKIP LOCKED
    ),
    updated AS (
        UPDATE supply_chain.integration_outbox o
        SET status = 'PROCESSING',
            attempt_count = attempt_count + 1,
            locked_at = now(),
            locked_by = COALESCE(NULLIF(p_worker_id, ''), 'unknown-worker'),
            last_error = NULL
        FROM claimed
        WHERE o.id = claimed.id
        RETURNING o.*
    )
    SELECT
        updated.id,
        updated.domain_event_id,
        e.event_type,
        e.aggregate_type,
        e.aggregate_key,
        updated.destination,
        updated.request_payload
    FROM updated
    JOIN supply_chain.domain_events e ON e.id = updated.domain_event_id
    ORDER BY updated.created_at;
END;
$$;

CREATE OR REPLACE FUNCTION supply_chain.enqueue_purchase_order_dispatch(
    p_purchase_order_id uuid,
    p_correlation_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_po record;
    v_body jsonb;
    v_http_request jsonb;
    v_event_id uuid;
    v_existing_event_id uuid;
    v_outbox supply_chain.integration_outbox%ROWTYPE;
    v_dedupe_key text;
BEGIN
    IF p_purchase_order_id IS NULL THEN
        RAISE EXCEPTION 'p_purchase_order_id is required';
    END IF;

    SELECT po.id,
           po.po_number,
           po.vendor_id,
           po.status,
           po.currency,
           po.expected_delivery_date,
           v.vendor_code,
           v.name AS vendor_name,
           v.webhook_url
    INTO v_po
    FROM supply_chain.purchase_orders po
    JOIN supply_chain.vendors v ON v.id = po.vendor_id
    WHERE po.id = p_purchase_order_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Purchase order % not found', p_purchase_order_id;
    END IF;

    IF v_po.webhook_url IS NULL OR length(trim(v_po.webhook_url)) = 0 THEN
        RAISE EXCEPTION 'Vendor % does not have a webhook_url', v_po.vendor_code;
    END IF;

    SELECT jsonb_build_object(
        'purchase_order_id', v_po.id,
        'po_number', v_po.po_number,
        'vendor_id', v_po.vendor_id,
        'vendor_code', v_po.vendor_code,
        'vendor_name', v_po.vendor_name,
        'currency', v_po.currency,
        'expected_delivery_date', v_po.expected_delivery_date,
        'line_items', COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'line_number', pli.line_number,
                    'sku', pli.sku_snapshot,
                    'item_name', pli.item_name_snapshot,
                    'quantity_ordered', pli.quantity_ordered,
                    'unit_price', pli.unit_price,
                    'line_total', pli.line_total
                )
                ORDER BY pli.line_number
            ),
            '[]'::jsonb
        )
    )
    INTO v_body
    FROM supply_chain.po_line_items pli
    WHERE pli.purchase_order_id = v_po.id;

    IF jsonb_array_length(v_body -> 'line_items') = 0 THEN
        RAISE EXCEPTION 'Purchase order % has no line items to dispatch', v_po.po_number;
    END IF;

    v_dedupe_key := 'http:purchase_order.dispatch:' || v_po.id::text;
    v_http_request := jsonb_build_object(
        'method', 'POST',
        'url', v_po.webhook_url,
        'headers', jsonb_build_object(
            'Content-Type', 'application/json',
            'X-Project', 'three-way-match',
            'X-Idempotency-Key', v_dedupe_key
        ),
        'body', v_body || jsonb_build_object('_outbox_dedupe_key', v_dedupe_key)
    );

    SELECT supply_chain.record_domain_event(
        v_dedupe_key,
        'vendor.purchase_order.dispatch_requested',
        'purchase_order',
        v_po.id,
        v_po.po_number,
        v_http_request,
        jsonb_build_object('source', 'phase6-http-outbox'),
        p_correlation_id,
        'http.vendor.purchase_order'
    )
    INTO v_event_id;

    IF v_event_id IS NULL THEN
        SELECT id
        INTO v_existing_event_id
        FROM supply_chain.domain_events
        WHERE event_deduplication_key = v_dedupe_key;

        SELECT *
        INTO v_outbox
        FROM supply_chain.integration_outbox
        WHERE domain_event_id = v_existing_event_id;

        RETURN jsonb_build_object(
            'status', 'ALREADY_ENQUEUED',
            'purchase_order_id', v_po.id,
            'po_number', v_po.po_number,
            'outbox_id', v_outbox.id,
            'outbox_status', v_outbox.status,
            'domain_event_id', v_existing_event_id,
            'destination', v_outbox.destination
        );
    END IF;

    UPDATE supply_chain.integration_outbox
    SET request_payload = v_http_request
    WHERE domain_event_id = v_event_id
    RETURNING * INTO v_outbox;

    RETURN jsonb_build_object(
        'status', 'ENQUEUED',
        'purchase_order_id', v_po.id,
        'po_number', v_po.po_number,
        'outbox_id', v_outbox.id,
        'domain_event_id', v_event_id,
        'destination', v_outbox.destination
    );
END;
$$;

CREATE OR REPLACE FUNCTION supply_chain.enqueue_payment_dispatch(
    p_invoice_id uuid,
    p_correlation_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_invoice record;
    v_body jsonb;
    v_http_request jsonb;
    v_event_id uuid;
    v_existing_event_id uuid;
    v_outbox supply_chain.integration_outbox%ROWTYPE;
    v_payment_reference text;
    v_dedupe_key text;
BEGIN
    IF p_invoice_id IS NULL THEN
        RAISE EXCEPTION 'p_invoice_id is required';
    END IF;

    SELECT i.id,
           i.invoice_number,
           i.purchase_order_id,
           i.status,
           i.total_amount,
           i.currency,
           po.po_number,
           v.vendor_code
    INTO v_invoice
    FROM supply_chain.invoices i
    JOIN supply_chain.purchase_orders po ON po.id = i.purchase_order_id
    JOIN supply_chain.vendors v ON v.id = i.vendor_id
    WHERE i.id = p_invoice_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invoice % not found', p_invoice_id;
    END IF;

    IF v_invoice.status = 'PAID' THEN
        RETURN jsonb_build_object(
            'status', 'ALREADY_PAID',
            'invoice_id', v_invoice.id,
            'invoice_number', v_invoice.invoice_number
        );
    END IF;

    IF v_invoice.status <> 'MATCHED' THEN
        RAISE EXCEPTION 'Invoice % must be MATCHED before payment dispatch; current status is %',
            v_invoice.invoice_number,
            v_invoice.status;
    END IF;

    v_payment_reference := 'PAY-' || v_invoice.vendor_code || '-' || v_invoice.invoice_number;
    v_dedupe_key := 'http:payment.dispatch:' || v_invoice.id::text;
    v_body := jsonb_build_object(
        'invoice_id', v_invoice.id,
        'invoice_number', v_invoice.invoice_number,
        'po_number', v_invoice.po_number,
        'vendor_code', v_invoice.vendor_code,
        'payment_reference', v_payment_reference,
        'amount', v_invoice.total_amount,
        'currency', v_invoice.currency,
        '_outbox_dedupe_key', v_dedupe_key
    );

    v_http_request := jsonb_build_object(
        'method', 'POST',
        'url', 'http://mock-vendor:8080/payments',
        'headers', jsonb_build_object(
            'Content-Type', 'application/json',
            'X-Project', 'three-way-match',
            'X-Idempotency-Key', v_payment_reference
        ),
        'body', v_body
    );

    SELECT supply_chain.record_domain_event(
        v_dedupe_key,
        'payment.dispatch_requested',
        'invoice',
        v_invoice.id,
        v_invoice.invoice_number,
        v_http_request,
        jsonb_build_object('source', 'phase6-http-outbox'),
        p_correlation_id,
        'http.payment.gateway'
    )
    INTO v_event_id;

    IF v_event_id IS NULL THEN
        SELECT id
        INTO v_existing_event_id
        FROM supply_chain.domain_events
        WHERE event_deduplication_key = v_dedupe_key;

        SELECT *
        INTO v_outbox
        FROM supply_chain.integration_outbox
        WHERE domain_event_id = v_existing_event_id;

        RETURN jsonb_build_object(
            'status', 'ALREADY_ENQUEUED',
            'invoice_id', v_invoice.id,
            'invoice_number', v_invoice.invoice_number,
            'payment_reference', v_payment_reference,
            'outbox_id', v_outbox.id,
            'outbox_status', v_outbox.status,
            'domain_event_id', v_existing_event_id,
            'destination', v_outbox.destination
        );
    END IF;

    UPDATE supply_chain.integration_outbox
    SET request_payload = v_http_request
    WHERE domain_event_id = v_event_id
    RETURNING * INTO v_outbox;

    RETURN jsonb_build_object(
        'status', 'ENQUEUED',
        'invoice_id', v_invoice.id,
        'invoice_number', v_invoice.invoice_number,
        'payment_reference', v_payment_reference,
        'outbox_id', v_outbox.id,
        'domain_event_id', v_event_id,
        'destination', v_outbox.destination
    );
END;
$$;

CREATE OR REPLACE FUNCTION supply_chain.complete_payment_outbox_dispatch(
    p_outbox_id uuid,
    p_invoice_id uuid,
    p_payment_reference text,
    p_gateway_payload jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_payment_result jsonb;
    v_outbox_result jsonb;
BEGIN
    SELECT supply_chain.mark_invoice_paid(
        p_invoice_id,
        p_payment_reference,
        COALESCE(p_gateway_payload, '{}'::jsonb)
    )
    INTO v_payment_result;

    SELECT supply_chain.mark_integration_outbox_dispatched(
        p_outbox_id,
        COALESCE(p_gateway_payload, '{}'::jsonb)
    )
    INTO v_outbox_result;

    RETURN jsonb_build_object(
        'status', 'COMPLETED',
        'payment_result', v_payment_result,
        'outbox_result', v_outbox_result
    );
END;
$$;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA supply_chain TO supply_chain_app;

COMMIT;
