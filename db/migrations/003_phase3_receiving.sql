BEGIN;

CREATE TABLE IF NOT EXISTS supply_chain.receiving_agent_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    delivery_reference text NOT NULL,
    purchase_order_id uuid REFERENCES supply_chain.purchase_orders(id),
    status text NOT NULL DEFAULT 'STARTED',
    input_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    result_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    error_message text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    -- Two suppliers can use the same delivery reference, so it is only unique within a purchase order.
    CONSTRAINT receiving_agent_runs_unique_reference_per_po UNIQUE (purchase_order_id, delivery_reference),
    CONSTRAINT receiving_agent_runs_status_chk CHECK (status IN ('STARTED', 'APPLIED', 'ALREADY_APPLIED'))
);

CREATE TRIGGER receiving_agent_runs_set_updated_at
BEFORE UPDATE ON supply_chain.receiving_agent_runs
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE OR REPLACE FUNCTION supply_chain.process_delivery_payload(p_delivery jsonb)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_po record;
    v_existing_log record;
    v_log_id uuid;
    v_delivery_reference text;
    v_received_at timestamptz;
    v_item jsonb;
    v_line record;
    v_line_number integer;
    v_sku text;
    v_quantity_delivered numeric(14, 4);
    v_quantity_accepted numeric(14, 4);
    v_quantity_rejected numeric(14, 4);
    v_condition_code text;
    v_items_result jsonb := '[]'::jsonb;
    v_result jsonb;
BEGIN
    IF p_delivery IS NULL OR jsonb_typeof(p_delivery) <> 'object' THEN
        RAISE EXCEPTION 'Delivery payload must be a JSON object';
    END IF;

    IF NOT (p_delivery ? 'po_number') OR length(trim(p_delivery ->> 'po_number')) = 0 THEN
        RAISE EXCEPTION 'Delivery payload requires po_number';
    END IF;

    IF NOT (p_delivery ? 'delivery_reference') OR length(trim(p_delivery ->> 'delivery_reference')) = 0 THEN
        RAISE EXCEPTION 'Delivery payload requires delivery_reference';
    END IF;

    IF NOT (p_delivery ? 'items') OR jsonb_typeof(p_delivery -> 'items') <> 'array' OR jsonb_array_length(p_delivery -> 'items') = 0 THEN
        RAISE EXCEPTION 'Delivery payload requires a non-empty items array';
    END IF;

    v_delivery_reference := trim(p_delivery ->> 'delivery_reference');
    v_received_at := COALESCE(NULLIF(p_delivery ->> 'received_at', '')::timestamptz, now());

    SELECT
        po.id,
        po.po_number,
        po.status,
        po.vendor_id,
        v.vendor_code
    INTO v_po
    FROM supply_chain.purchase_orders po
    JOIN supply_chain.vendors v ON v.id = po.vendor_id
    WHERE po.po_number = trim(p_delivery ->> 'po_number')
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Purchase order % not found', p_delivery ->> 'po_number';
    END IF;

    SELECT *
    INTO v_existing_log
    FROM supply_chain.receiving_logs
    WHERE purchase_order_id = v_po.id
      AND delivery_reference = v_delivery_reference
    FOR UPDATE;

    IF FOUND THEN
        v_result := jsonb_build_object(
            'status', 'ALREADY_APPLIED',
            'po_number', v_po.po_number,
            'purchase_order_id', v_po.id,
            'delivery_reference', v_delivery_reference,
            'receiving_log_id', v_existing_log.id,
            'message', 'Delivery reference was already processed'
        );

        INSERT INTO supply_chain.receiving_agent_runs (
            delivery_reference,
            purchase_order_id,
            status,
            input_payload,
            result_payload
        )
        VALUES (
            v_delivery_reference || ':replay:' || gen_random_uuid()::text,
            v_po.id,
            'ALREADY_APPLIED',
            p_delivery,
            v_result
        );

        RETURN v_result;
    END IF;

    IF v_po.status NOT IN ('PENDING_DELIVERY', 'PARTIALLY_RECEIVED') THEN
        RAISE EXCEPTION 'Purchase order % is in status %, so new receiving is not allowed',
            v_po.po_number, v_po.status;
    END IF;

    INSERT INTO supply_chain.receiving_agent_runs (
        delivery_reference,
        purchase_order_id,
        status,
        input_payload
    )
    VALUES (
        v_delivery_reference,
        v_po.id,
        'STARTED',
        p_delivery
    );

    INSERT INTO supply_chain.receiving_logs (
        purchase_order_id,
        delivery_reference,
        status,
        received_at,
        received_by_agent,
        raw_payload
    )
    VALUES (
        v_po.id,
        v_delivery_reference,
        'RECEIVED',
        v_received_at,
        COALESCE(NULLIF(p_delivery ->> 'received_by', ''), 'receiving-agent'),
        p_delivery
    )
    RETURNING id INTO v_log_id;

    FOR v_item IN
        SELECT value
        FROM jsonb_array_elements(p_delivery -> 'items') AS item(value)
    LOOP
        v_line_number := NULLIF(v_item ->> 'line_number', '')::integer;
        v_sku := NULLIF(trim(v_item ->> 'sku'), '');
        v_quantity_delivered := COALESCE(NULLIF(v_item ->> 'quantity_delivered', '')::numeric, NULLIF(v_item ->> 'quantity_received', '')::numeric);
        v_quantity_accepted := COALESCE(NULLIF(v_item ->> 'quantity_accepted', '')::numeric, v_quantity_delivered);
        v_quantity_rejected := COALESCE(NULLIF(v_item ->> 'quantity_rejected', '')::numeric, v_quantity_delivered - v_quantity_accepted);
        v_condition_code := COALESCE(NULLIF(upper(trim(v_item ->> 'condition_code')), ''), 'OK');

        IF v_line_number IS NULL AND v_sku IS NULL THEN
            RAISE EXCEPTION 'Each delivery item requires line_number or sku: %', v_item;
        END IF;

        IF v_quantity_delivered IS NULL THEN
            RAISE EXCEPTION 'Delivery item requires quantity_delivered or quantity_received: %', v_item;
        END IF;

        SELECT
            pli.id,
            pli.line_number,
            pli.sku_snapshot,
            pli.item_name_snapshot,
            pli.quantity_ordered,
            pli.quantity_received
        INTO v_line
        FROM supply_chain.po_line_items pli
        WHERE pli.purchase_order_id = v_po.id
          AND (v_line_number IS NULL OR pli.line_number = v_line_number)
          AND (v_sku IS NULL OR pli.sku_snapshot = v_sku)
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'No PO line found for delivery item %', v_item;
        END IF;

        INSERT INTO supply_chain.receiving_log_items (
            receiving_log_id,
            po_line_item_id,
            quantity_delivered,
            quantity_accepted,
            quantity_rejected,
            condition_code
        )
        VALUES (
            v_log_id,
            v_line.id,
            v_quantity_delivered,
            v_quantity_accepted,
            v_quantity_rejected,
            v_condition_code
        );

        v_items_result := v_items_result || jsonb_build_array(
            jsonb_build_object(
                'line_number', v_line.line_number,
                'sku', v_line.sku_snapshot,
                'item_name', v_line.item_name_snapshot,
                'quantity_ordered', v_line.quantity_ordered,
                'quantity_previously_received', v_line.quantity_received,
                'quantity_delivered', v_quantity_delivered,
                'quantity_accepted', v_quantity_accepted,
                'quantity_rejected', v_quantity_rejected,
                'condition_code', v_condition_code
            )
        );
    END LOOP;

    SELECT po.status
    INTO v_po.status
    FROM supply_chain.purchase_orders po
    WHERE po.id = v_po.id;

    v_result := jsonb_build_object(
        'status', 'APPLIED',
        'po_number', v_po.po_number,
        'purchase_order_id', v_po.id,
        'po_status', v_po.status,
        'vendor_code', v_po.vendor_code,
        'delivery_reference', v_delivery_reference,
        'receiving_log_id', v_log_id,
        'items', v_items_result
    );

    UPDATE supply_chain.receiving_agent_runs
    SET status = 'APPLIED',
        result_payload = v_result
    WHERE purchase_order_id = v_po.id
      AND delivery_reference = v_delivery_reference;

    RETURN v_result;
END;
$$;

CREATE INDEX IF NOT EXISTS idx_receiving_agent_runs_status ON supply_chain.receiving_agent_runs (status, created_at);
CREATE INDEX IF NOT EXISTS idx_receiving_agent_runs_po ON supply_chain.receiving_agent_runs (purchase_order_id, created_at);

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA supply_chain TO supply_chain_app;

COMMIT;
