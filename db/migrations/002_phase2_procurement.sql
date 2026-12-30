BEGIN;

CREATE SEQUENCE IF NOT EXISTS supply_chain.po_number_seq START WITH 1;

CREATE TABLE IF NOT EXISTS supply_chain.vendor_item_catalog (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    vendor_id uuid NOT NULL REFERENCES supply_chain.vendors(id),
    inventory_item_id uuid NOT NULL REFERENCES supply_chain.inventory_items(id),
    vendor_sku text NOT NULL,
    unit_price numeric(14, 4) NOT NULL,
    currency text NOT NULL DEFAULT 'USD',
    min_order_quantity numeric(14, 4) NOT NULL DEFAULT 1,
    order_multiple numeric(14, 4) NOT NULL DEFAULT 1,
    lead_time_days integer NOT NULL DEFAULT 7,
    preference_rank integer NOT NULL DEFAULT 100,
    active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT vendor_item_catalog_unit_price_nonnegative_chk CHECK (unit_price >= 0),
    CONSTRAINT vendor_item_catalog_min_order_positive_chk CHECK (min_order_quantity > 0),
    CONSTRAINT vendor_item_catalog_order_multiple_positive_chk CHECK (order_multiple > 0),
    CONSTRAINT vendor_item_catalog_lead_time_nonnegative_chk CHECK (lead_time_days >= 0),
    CONSTRAINT vendor_item_catalog_currency_format_chk CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT vendor_item_catalog_unique_item_vendor UNIQUE (vendor_id, inventory_item_id),
    CONSTRAINT vendor_item_catalog_unique_vendor_sku UNIQUE (vendor_id, vendor_sku)
);

CREATE TRIGGER vendor_item_catalog_set_updated_at
BEFORE UPDATE ON supply_chain.vendor_item_catalog
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TABLE IF NOT EXISTS supply_chain.procurement_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    run_key text NOT NULL UNIQUE,
    status text NOT NULL DEFAULT 'STARTED',
    low_stock_snapshot jsonb NOT NULL DEFAULT '[]'::jsonb,
    result_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    error_message text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT procurement_runs_status_chk CHECK (status IN ('STARTED', 'NO_ACTION', 'COMPLETED', 'FAILED'))
);

CREATE TRIGGER procurement_runs_set_updated_at
BEFORE UPDATE ON supply_chain.procurement_runs
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE OR REPLACE VIEW supply_chain.procurement_reorder_candidates AS
WITH open_po_quantities AS (
    SELECT
        pli.inventory_item_id,
        COALESCE(sum(pli.quantity_ordered - pli.quantity_received), 0) AS open_quantity
    FROM supply_chain.po_line_items pli
    JOIN supply_chain.purchase_orders po ON po.id = pli.purchase_order_id
    WHERE po.status IN ('PENDING_DELIVERY', 'PARTIALLY_RECEIVED')
    GROUP BY pli.inventory_item_id
),
ranked_catalog AS (
    SELECT DISTINCT ON (vic.inventory_item_id)
        vic.inventory_item_id,
        vic.vendor_id,
        vic.vendor_sku,
        vic.unit_price,
        vic.currency,
        vic.min_order_quantity,
        vic.order_multiple,
        vic.lead_time_days
    FROM supply_chain.vendor_item_catalog vic
    JOIN supply_chain.vendors v ON v.id = vic.vendor_id
    WHERE vic.active = true
      AND v.active = true
    ORDER BY vic.inventory_item_id, vic.preference_rank, vic.unit_price, vic.created_at
),
base AS (
    SELECT
        i.id AS inventory_item_id,
        i.sku,
        i.name,
        i.unit_of_measure,
        i.current_stock,
        i.reorder_threshold,
        i.target_stock,
        COALESCE(opq.open_quantity, 0) AS open_purchase_quantity,
        rc.vendor_id,
        rc.vendor_sku,
        rc.unit_price,
        rc.currency,
        rc.min_order_quantity,
        rc.order_multiple,
        rc.lead_time_days,
        GREATEST(i.target_stock - (i.current_stock + COALESCE(opq.open_quantity, 0)), rc.min_order_quantity) AS raw_order_quantity
    FROM supply_chain.inventory_items i
    JOIN ranked_catalog rc ON rc.inventory_item_id = i.id
    LEFT JOIN open_po_quantities opq ON opq.inventory_item_id = i.id
    WHERE i.active = true
      AND i.current_stock + COALESCE(opq.open_quantity, 0) <= i.reorder_threshold
      AND i.target_stock > i.current_stock + COALESCE(opq.open_quantity, 0)
)
SELECT
    b.inventory_item_id,
    b.sku,
    b.name,
    b.unit_of_measure,
    b.current_stock,
    b.reorder_threshold,
    b.target_stock,
    b.open_purchase_quantity,
    b.vendor_id,
    v.vendor_code,
    v.name AS vendor_name,
    v.webhook_url,
    b.vendor_sku,
    b.unit_price,
    b.currency,
    b.min_order_quantity,
    b.order_multiple,
    b.lead_time_days,
    (ceil(b.raw_order_quantity / b.order_multiple) * b.order_multiple)::numeric(14, 4) AS suggested_order_quantity
FROM base b
JOIN supply_chain.vendors v ON v.id = b.vendor_id;

CREATE OR REPLACE FUNCTION supply_chain.next_po_number()
RETURNS text
LANGUAGE sql
AS
$$
    SELECT 'PO-' || to_char(current_date, 'YYYYMMDD') || lpad(nextval('supply_chain.po_number_seq')::text, 6, '0');
$$;

CREATE OR REPLACE FUNCTION supply_chain.create_procurement_purchase_orders(
    p_run_key text DEFAULT gen_random_uuid()::text,
    p_agent_payload jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_existing supply_chain.procurement_runs%ROWTYPE;
    v_snapshot jsonb;
    v_result jsonb := jsonb_build_object('run_key', p_run_key, 'purchase_orders', '[]'::jsonb);
    v_vendor record;
    v_po_id uuid;
    v_po_number text;
BEGIN
    IF p_run_key IS NULL OR length(trim(p_run_key)) = 0 THEN
        RAISE EXCEPTION 'p_run_key is required';
    END IF;

    IF NOT pg_try_advisory_xact_lock(hashtext('supply_chain.procurement.create_purchase_orders')) THEN
        RAISE EXCEPTION 'A procurement run is already creating purchase orders';
    END IF;

    SELECT *
    INTO v_existing
    FROM supply_chain.procurement_runs
    WHERE run_key = p_run_key
    FOR UPDATE;

    IF FOUND AND v_existing.status IN ('COMPLETED', 'NO_ACTION') THEN
        RETURN v_existing.result_payload;
    ELSIF FOUND THEN
        RAISE EXCEPTION 'Procurement run % is in status %', p_run_key, v_existing.status;
    END IF;

    SELECT COALESCE(jsonb_agg(to_jsonb(c) ORDER BY c.vendor_code, c.sku), '[]'::jsonb)
    INTO v_snapshot
    FROM supply_chain.procurement_reorder_candidates c;

    INSERT INTO supply_chain.procurement_runs (run_key, status, low_stock_snapshot, result_payload)
    VALUES (p_run_key, 'STARTED', v_snapshot, v_result);

    IF jsonb_array_length(v_snapshot) = 0 THEN
        v_result := jsonb_build_object(
            'run_key', p_run_key,
            'status', 'NO_ACTION',
            'message', 'No reorder candidates found',
            'purchase_orders', '[]'::jsonb
        );

        UPDATE supply_chain.procurement_runs
        SET status = 'NO_ACTION',
            result_payload = v_result
        WHERE run_key = p_run_key;

        RETURN v_result;
    END IF;

    FOR v_vendor IN
        SELECT DISTINCT vendor_id, vendor_code, vendor_name, webhook_url, currency
        FROM supply_chain.procurement_reorder_candidates
        ORDER BY vendor_code
    LOOP
        v_po_number := supply_chain.next_po_number();

        INSERT INTO supply_chain.purchase_orders (
            po_number,
            vendor_id,
            status,
            currency,
            expected_delivery_date,
            created_by_agent,
            idempotency_key,
            raw_payload
        )
        SELECT
            v_po_number,
            v_vendor.vendor_id,
            'PENDING_DELIVERY',
            v_vendor.currency,
            current_date + max(c.lead_time_days)::integer,
            'procurement-agent',
            p_run_key || ':' || v_vendor.vendor_id::text,
            jsonb_build_object(
                'run_key', p_run_key,
                'agent_payload', p_agent_payload,
                'vendor_code', v_vendor.vendor_code,
                'candidate_count', count(*)
            )
        FROM supply_chain.procurement_reorder_candidates c
        WHERE c.vendor_id = v_vendor.vendor_id
        GROUP BY c.vendor_id
        RETURNING id INTO v_po_id;

        INSERT INTO supply_chain.po_line_items (
            purchase_order_id,
            inventory_item_id,
            line_number,
            sku_snapshot,
            item_name_snapshot,
            quantity_ordered,
            unit_price
        )
        SELECT
            v_po_id,
            c.inventory_item_id,
            row_number() OVER (ORDER BY c.sku)::integer,
            c.sku,
            c.name,
            c.suggested_order_quantity,
            c.unit_price
        FROM supply_chain.procurement_reorder_candidates c
        WHERE c.vendor_id = v_vendor.vendor_id
        ORDER BY c.sku;

        v_result := jsonb_set(
            v_result,
            '{purchase_orders}',
            (v_result -> 'purchase_orders') || jsonb_build_array(
                jsonb_build_object(
                    'purchase_order_id', v_po_id,
                    'po_number', v_po_number,
                    'vendor_id', v_vendor.vendor_id,
                    'vendor_code', v_vendor.vendor_code,
                    'vendor_name', v_vendor.vendor_name,
                    'webhook_url', v_vendor.webhook_url,
                    'line_items', (
                        SELECT jsonb_agg(
                            jsonb_build_object(
                                'line_number', pli.line_number,
                                'sku', pli.sku_snapshot,
                                'item_name', pli.item_name_snapshot,
                                'quantity_ordered', pli.quantity_ordered,
                                'unit_price', pli.unit_price,
                                'line_total', pli.line_total
                            )
                            ORDER BY pli.line_number
                        )
                        FROM supply_chain.po_line_items pli
                        WHERE pli.purchase_order_id = v_po_id
                    )
                )
            )
        );
    END LOOP;

    v_result := v_result || jsonb_build_object('status', 'COMPLETED');

    UPDATE supply_chain.procurement_runs
    SET status = 'COMPLETED',
        result_payload = v_result
    WHERE run_key = p_run_key;

    RETURN v_result;
EXCEPTION
    WHEN OTHERS THEN
        UPDATE supply_chain.procurement_runs
        SET status = 'FAILED',
            error_message = SQLERRM
        WHERE run_key = p_run_key;
        RAISE;
END;
$$;

CREATE INDEX IF NOT EXISTS idx_vendor_item_catalog_item ON supply_chain.vendor_item_catalog (inventory_item_id, active);
CREATE INDEX IF NOT EXISTS idx_vendor_item_catalog_vendor ON supply_chain.vendor_item_catalog (vendor_id, active);
CREATE INDEX IF NOT EXISTS idx_procurement_runs_status ON supply_chain.procurement_runs (status, created_at);

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA supply_chain TO supply_chain_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA supply_chain TO supply_chain_app;

COMMIT;
