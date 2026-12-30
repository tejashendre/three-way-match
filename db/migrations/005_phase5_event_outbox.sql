BEGIN;

CREATE TABLE IF NOT EXISTS supply_chain.domain_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    event_deduplication_key text NOT NULL UNIQUE,
    event_type text NOT NULL,
    aggregate_type text NOT NULL,
    aggregate_id uuid NOT NULL,
    aggregate_key text NOT NULL,
    event_version integer NOT NULL DEFAULT 1,
    occurred_at timestamptz NOT NULL DEFAULT now(),
    correlation_id text,
    causation_event_id uuid REFERENCES supply_chain.domain_events(id),
    payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT domain_events_event_version_positive_chk CHECK (event_version > 0),
    CONSTRAINT domain_events_event_type_format_chk CHECK (event_type ~ '^[a-z][a-z0-9_.-]+$'),
    CONSTRAINT domain_events_aggregate_type_format_chk CHECK (aggregate_type ~ '^[a-z][a-z0-9_.-]+$')
);

CREATE TABLE IF NOT EXISTS supply_chain.integration_outbox (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    domain_event_id uuid NOT NULL UNIQUE REFERENCES supply_chain.domain_events(id),
    destination text NOT NULL,
    status text NOT NULL DEFAULT 'PENDING',
    attempt_count integer NOT NULL DEFAULT 0,
    max_attempts integer NOT NULL DEFAULT 5,
    available_at timestamptz NOT NULL DEFAULT now(),
    locked_at timestamptz,
    locked_by text,
    dispatched_at timestamptz,
    last_error text,
    request_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    response_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT integration_outbox_status_chk CHECK (status IN ('PENDING', 'PROCESSING', 'DISPATCHED', 'FAILED', 'DEAD')),
    CONSTRAINT integration_outbox_attempt_count_nonnegative_chk CHECK (attempt_count >= 0),
    CONSTRAINT integration_outbox_max_attempts_positive_chk CHECK (max_attempts > 0)
);

DROP TRIGGER IF EXISTS integration_outbox_set_updated_at ON supply_chain.integration_outbox;
CREATE TRIGGER integration_outbox_set_updated_at
BEFORE UPDATE ON supply_chain.integration_outbox
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE OR REPLACE FUNCTION supply_chain.prevent_domain_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS
$$
BEGIN
    RAISE EXCEPTION 'domain_events is append-only';
END;
$$;

DROP TRIGGER IF EXISTS domain_events_prevent_update ON supply_chain.domain_events;
CREATE TRIGGER domain_events_prevent_update
BEFORE UPDATE ON supply_chain.domain_events
FOR EACH ROW EXECUTE FUNCTION supply_chain.prevent_domain_event_mutation();

DROP TRIGGER IF EXISTS domain_events_prevent_delete ON supply_chain.domain_events;
CREATE TRIGGER domain_events_prevent_delete
BEFORE DELETE ON supply_chain.domain_events
FOR EACH ROW EXECUTE FUNCTION supply_chain.prevent_domain_event_mutation();

CREATE OR REPLACE FUNCTION supply_chain.record_domain_event(
    p_event_deduplication_key text,
    p_event_type text,
    p_aggregate_type text,
    p_aggregate_id uuid,
    p_aggregate_key text,
    p_payload jsonb DEFAULT '{}'::jsonb,
    p_metadata jsonb DEFAULT '{}'::jsonb,
    p_correlation_id text DEFAULT NULL,
    p_destination text DEFAULT 'local-audit-sink'
)
RETURNS uuid
LANGUAGE plpgsql
AS
$$
DECLARE
    v_event_id uuid;
BEGIN
    INSERT INTO supply_chain.domain_events (
        event_deduplication_key,
        event_type,
        aggregate_type,
        aggregate_id,
        aggregate_key,
        payload,
        metadata,
        correlation_id
    )
    VALUES (
        p_event_deduplication_key,
        p_event_type,
        p_aggregate_type,
        p_aggregate_id,
        p_aggregate_key,
        COALESCE(p_payload, '{}'::jsonb),
        COALESCE(p_metadata, '{}'::jsonb),
        p_correlation_id
    )
    ON CONFLICT (event_deduplication_key) DO NOTHING
    RETURNING id INTO v_event_id;

    IF v_event_id IS NOT NULL AND p_destination IS NOT NULL THEN
        INSERT INTO supply_chain.integration_outbox (
            domain_event_id,
            destination,
            request_payload
        )
        VALUES (
            v_event_id,
            p_destination,
            jsonb_build_object(
                'event_id', v_event_id,
                'event_type', p_event_type,
                'aggregate_type', p_aggregate_type,
                'aggregate_id', p_aggregate_id,
                'aggregate_key', p_aggregate_key,
                'payload', COALESCE(p_payload, '{}'::jsonb),
                'metadata', COALESCE(p_metadata, '{}'::jsonb)
            )
        );
    END IF;

    RETURN v_event_id;
END;
$$;

CREATE OR REPLACE FUNCTION supply_chain.emit_purchase_order_event()
RETURNS trigger
LANGUAGE plpgsql
AS
$$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM supply_chain.record_domain_event(
            'purchase_orders:' || NEW.id::text || ':created',
            'purchase_order.created',
            'purchase_order',
            NEW.id,
            NEW.po_number,
            to_jsonb(NEW),
            jsonb_build_object('source', 'postgres-trigger')
        );
    ELSIF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status THEN
        PERFORM supply_chain.record_domain_event(
            'purchase_orders:' || NEW.id::text || ':status:' || OLD.status::text || '->' || NEW.status::text,
            'purchase_order.status_changed',
            'purchase_order',
            NEW.id,
            NEW.po_number,
            jsonb_build_object(
                'po_number', NEW.po_number,
                'old_status', OLD.status,
                'new_status', NEW.status
            ),
            jsonb_build_object('source', 'postgres-trigger')
        );
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS purchase_orders_emit_domain_event ON supply_chain.purchase_orders;
CREATE TRIGGER purchase_orders_emit_domain_event
AFTER INSERT OR UPDATE ON supply_chain.purchase_orders
FOR EACH ROW EXECUTE FUNCTION supply_chain.emit_purchase_order_event();

CREATE OR REPLACE FUNCTION supply_chain.emit_receiving_log_event()
RETURNS trigger
LANGUAGE plpgsql
AS
$$
DECLARE
    v_po_number text;
BEGIN
    SELECT po.po_number
    INTO v_po_number
    FROM supply_chain.purchase_orders po
    WHERE po.id = NEW.purchase_order_id;

    PERFORM supply_chain.record_domain_event(
        'receiving_logs:' || NEW.id::text || ':created',
        'goods.received',
        'receiving_log',
        NEW.id,
        NEW.delivery_reference,
        jsonb_build_object(
            'receiving_log_id', NEW.id,
            'purchase_order_id', NEW.purchase_order_id,
            'po_number', v_po_number,
            'delivery_reference', NEW.delivery_reference,
            'status', NEW.status
        ),
        jsonb_build_object('source', 'postgres-trigger')
    );

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS receiving_logs_emit_domain_event ON supply_chain.receiving_logs;
CREATE TRIGGER receiving_logs_emit_domain_event
AFTER INSERT ON supply_chain.receiving_logs
FOR EACH ROW EXECUTE FUNCTION supply_chain.emit_receiving_log_event();

CREATE OR REPLACE FUNCTION supply_chain.emit_invoice_event()
RETURNS trigger
LANGUAGE plpgsql
AS
$$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM supply_chain.record_domain_event(
            'invoices:' || NEW.id::text || ':received',
            'invoice.received',
            'invoice',
            NEW.id,
            NEW.invoice_number,
            to_jsonb(NEW),
            jsonb_build_object('source', 'postgres-trigger')
        );
    ELSIF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status THEN
        PERFORM supply_chain.record_domain_event(
            'invoices:' || NEW.id::text || ':status:' || OLD.status::text || '->' || NEW.status::text,
            'invoice.status_changed',
            'invoice',
            NEW.id,
            NEW.invoice_number,
            jsonb_build_object(
                'invoice_number', NEW.invoice_number,
                'old_status', OLD.status,
                'new_status', NEW.status,
                'total_amount', NEW.total_amount,
                'currency', NEW.currency
            ),
            jsonb_build_object('source', 'postgres-trigger')
        );
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS invoices_emit_domain_event ON supply_chain.invoices;
CREATE TRIGGER invoices_emit_domain_event
AFTER INSERT OR UPDATE ON supply_chain.invoices
FOR EACH ROW EXECUTE FUNCTION supply_chain.emit_invoice_event();

CREATE OR REPLACE FUNCTION supply_chain.emit_payment_attempt_event()
RETURNS trigger
LANGUAGE plpgsql
AS
$$
DECLARE
    v_invoice_number text;
BEGIN
    SELECT i.invoice_number
    INTO v_invoice_number
    FROM supply_chain.invoices i
    WHERE i.id = NEW.invoice_id;

    PERFORM supply_chain.record_domain_event(
        'payment_attempts:' || NEW.id::text || ':created',
        'payment.accepted',
        'payment_attempt',
        NEW.id,
        NEW.payment_reference,
        jsonb_build_object(
            'payment_attempt_id', NEW.id,
            'payment_reference', NEW.payment_reference,
            'invoice_id', NEW.invoice_id,
            'invoice_number', v_invoice_number,
            'status', NEW.status,
            'amount', NEW.amount,
            'currency', NEW.currency
        ),
        jsonb_build_object('source', 'postgres-trigger')
    );

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS payment_attempts_emit_domain_event ON supply_chain.payment_attempts;
CREATE TRIGGER payment_attempts_emit_domain_event
AFTER INSERT ON supply_chain.payment_attempts
FOR EACH ROW EXECUTE FUNCTION supply_chain.emit_payment_attempt_event();

CREATE OR REPLACE FUNCTION supply_chain.backfill_current_domain_events()
RETURNS integer
LANGUAGE plpgsql
AS
$$
DECLARE
    v_count integer := 0;
    v_event_id uuid;
    v_record record;
BEGIN
    FOR v_record IN SELECT * FROM supply_chain.purchase_orders LOOP
        SELECT supply_chain.record_domain_event(
            'backfill:purchase_orders:' || v_record.id::text || ':current',
            'purchase_order.current_state',
            'purchase_order',
            v_record.id,
            v_record.po_number,
            to_jsonb(v_record),
            jsonb_build_object('source', 'backfill')
        ) INTO v_event_id;
        IF v_event_id IS NOT NULL THEN v_count := v_count + 1; END IF;
    END LOOP;

    FOR v_record IN SELECT * FROM supply_chain.receiving_logs LOOP
        SELECT supply_chain.record_domain_event(
            'backfill:receiving_logs:' || v_record.id::text || ':current',
            'goods.current_state',
            'receiving_log',
            v_record.id,
            v_record.delivery_reference,
            to_jsonb(v_record),
            jsonb_build_object('source', 'backfill')
        ) INTO v_event_id;
        IF v_event_id IS NOT NULL THEN v_count := v_count + 1; END IF;
    END LOOP;

    FOR v_record IN SELECT * FROM supply_chain.invoices LOOP
        SELECT supply_chain.record_domain_event(
            'backfill:invoices:' || v_record.id::text || ':current',
            'invoice.current_state',
            'invoice',
            v_record.id,
            v_record.invoice_number,
            to_jsonb(v_record),
            jsonb_build_object('source', 'backfill')
        ) INTO v_event_id;
        IF v_event_id IS NOT NULL THEN v_count := v_count + 1; END IF;
    END LOOP;

    FOR v_record IN SELECT * FROM supply_chain.payment_attempts LOOP
        SELECT supply_chain.record_domain_event(
            'backfill:payment_attempts:' || v_record.id::text || ':current',
            'payment.current_state',
            'payment_attempt',
            v_record.id,
            v_record.payment_reference,
            to_jsonb(v_record),
            jsonb_build_object('source', 'backfill')
        ) INTO v_event_id;
        IF v_event_id IS NOT NULL THEN v_count := v_count + 1; END IF;
    END LOOP;

    RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION supply_chain.claim_integration_outbox(
    p_worker_id text,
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
    RETURN QUERY
    WITH claimed AS (
        SELECT o.id
        FROM supply_chain.integration_outbox o
        -- Only the audit copies. Orders and payments must be claimed by the worker that really sends them.
        WHERE o.destination = 'local-audit-sink'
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

CREATE OR REPLACE FUNCTION supply_chain.mark_integration_outbox_dispatched(
    p_outbox_id uuid,
    p_response_payload jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_outbox supply_chain.integration_outbox%ROWTYPE;
BEGIN
    UPDATE supply_chain.integration_outbox
    SET status = 'DISPATCHED',
        dispatched_at = now(),
        response_payload = COALESCE(p_response_payload, '{}'::jsonb),
        locked_at = NULL,
        locked_by = NULL
    WHERE id = p_outbox_id
    RETURNING * INTO v_outbox;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Outbox item % not found', p_outbox_id;
    END IF;

    RETURN jsonb_build_object(
        'status', v_outbox.status,
        'outbox_id', v_outbox.id,
        'domain_event_id', v_outbox.domain_event_id,
        'attempt_count', v_outbox.attempt_count
    );
END;
$$;

CREATE OR REPLACE FUNCTION supply_chain.mark_integration_outbox_failed(
    p_outbox_id uuid,
    p_error text
)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_outbox supply_chain.integration_outbox%ROWTYPE;
    v_next_status text;
BEGIN
    SELECT *
    INTO v_outbox
    FROM supply_chain.integration_outbox
    WHERE id = p_outbox_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Outbox item % not found', p_outbox_id;
    END IF;

    v_next_status := CASE
        WHEN v_outbox.attempt_count >= v_outbox.max_attempts THEN 'DEAD'
        ELSE 'FAILED'
    END;

    UPDATE supply_chain.integration_outbox
    SET status = v_next_status,
        available_at = now() + interval '5 minutes',
        locked_at = NULL,
        locked_by = NULL,
        last_error = p_error
    WHERE id = p_outbox_id
    RETURNING * INTO v_outbox;

    RETURN jsonb_build_object(
        'status', v_outbox.status,
        'outbox_id', v_outbox.id,
        'attempt_count', v_outbox.attempt_count,
        'last_error', v_outbox.last_error
    );
END;
$$;

CREATE INDEX IF NOT EXISTS idx_domain_events_type_time ON supply_chain.domain_events (event_type, occurred_at);
CREATE INDEX IF NOT EXISTS idx_domain_events_aggregate ON supply_chain.domain_events (aggregate_type, aggregate_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_integration_outbox_status_available ON supply_chain.integration_outbox (status, available_at, created_at);

SELECT supply_chain.backfill_current_domain_events();

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA supply_chain TO supply_chain_app;

COMMIT;
