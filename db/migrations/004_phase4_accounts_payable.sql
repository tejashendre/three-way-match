BEGIN;

CREATE TABLE IF NOT EXISTS supply_chain.accounts_payable_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_number text NOT NULL,
    invoice_id uuid REFERENCES supply_chain.invoices(id),
    purchase_order_id uuid REFERENCES supply_chain.purchase_orders(id),
    status text NOT NULL DEFAULT 'STARTED',
    input_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    result_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    error_message text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    -- Two suppliers can use the same invoice number, so it is only unique within a purchase order.
    CONSTRAINT accounts_payable_runs_unique_invoice_per_po UNIQUE (purchase_order_id, invoice_number),
    CONSTRAINT accounts_payable_runs_status_chk CHECK (status IN ('STARTED', 'MATCHED', 'EXCEPTION', 'PAID'))
);

DROP TRIGGER IF EXISTS accounts_payable_runs_set_updated_at ON supply_chain.accounts_payable_runs;
CREATE TRIGGER accounts_payable_runs_set_updated_at
BEFORE UPDATE ON supply_chain.accounts_payable_runs
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TABLE IF NOT EXISTS supply_chain.ap_exception_queue (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id uuid REFERENCES supply_chain.invoices(id),
    purchase_order_id uuid REFERENCES supply_chain.purchase_orders(id),
    severity text NOT NULL DEFAULT 'MEDIUM',
    reason_code text NOT NULL,
    reason_detail text NOT NULL,
    status text NOT NULL DEFAULT 'OPEN',
    raw_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT ap_exception_queue_severity_chk CHECK (severity IN ('LOW', 'MEDIUM', 'HIGH', 'CRITICAL')),
    CONSTRAINT ap_exception_queue_status_chk CHECK (status IN ('OPEN', 'IN_REVIEW', 'RESOLVED', 'CANCELLED'))
);

DROP TRIGGER IF EXISTS ap_exception_queue_set_updated_at ON supply_chain.ap_exception_queue;
CREATE TRIGGER ap_exception_queue_set_updated_at
BEFORE UPDATE ON supply_chain.ap_exception_queue
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TABLE IF NOT EXISTS supply_chain.payment_attempts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id uuid NOT NULL REFERENCES supply_chain.invoices(id),
    payment_reference text NOT NULL UNIQUE,
    status text NOT NULL DEFAULT 'REQUESTED',
    amount numeric(14, 4) NOT NULL,
    currency text NOT NULL,
    gateway_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT payment_attempts_status_chk CHECK (status IN ('REQUESTED', 'ACCEPTED', 'FAILED')),
    CONSTRAINT payment_attempts_amount_nonnegative_chk CHECK (amount >= 0),
    CONSTRAINT payment_attempts_currency_format_chk CHECK (currency ~ '^[A-Z]{3}$')
);

DROP TRIGGER IF EXISTS payment_attempts_set_updated_at ON supply_chain.payment_attempts;
CREATE TRIGGER payment_attempts_set_updated_at
BEFORE UPDATE ON supply_chain.payment_attempts
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE OR REPLACE FUNCTION supply_chain.process_invoice_payload(p_invoice jsonb)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_po record;
    v_vendor_id uuid;
    v_invoice_id uuid;
    v_invoice_number text;
    v_invoice_date date;
    v_due_date date;
    v_currency text;
    v_subtotal numeric(14, 4);
    v_tax numeric(14, 4);
    v_shipping numeric(14, 4);
    v_total numeric(14, 4);
    v_line jsonb;
    v_line_number integer;
    v_sku text;
    v_quantity numeric(14, 4);
    v_unit_price numeric(14, 4);
    v_po_line record;
    v_line_count integer := 0;
    v_calculated_subtotal numeric(14, 4) := 0;
    v_error text;
    v_result jsonb;
BEGIN
    IF p_invoice IS NULL OR jsonb_typeof(p_invoice) <> 'object' THEN
        RAISE EXCEPTION 'Invoice payload must be a JSON object';
    END IF;

    v_invoice_number := NULLIF(trim(p_invoice ->> 'invoice_number'), '');
    IF v_invoice_number IS NULL THEN
        RAISE EXCEPTION 'Invoice payload requires invoice_number';
    END IF;

    IF NOT (p_invoice ? 'po_number') OR length(trim(p_invoice ->> 'po_number')) = 0 THEN
        RAISE EXCEPTION 'Invoice payload requires po_number';
    END IF;

    IF NOT (p_invoice ? 'line_items') OR jsonb_typeof(p_invoice -> 'line_items') <> 'array' OR jsonb_array_length(p_invoice -> 'line_items') = 0 THEN
        RAISE EXCEPTION 'Invoice payload requires non-empty line_items array';
    END IF;

    SELECT po.id, po.po_number, po.vendor_id, po.status, po.currency, v.vendor_code
    INTO v_po
    FROM supply_chain.purchase_orders po
    JOIN supply_chain.vendors v ON v.id = po.vendor_id
    WHERE po.po_number = trim(p_invoice ->> 'po_number')
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Purchase order % not found', p_invoice ->> 'po_number';
    END IF;

    v_vendor_id := v_po.vendor_id;
    v_invoice_date := COALESCE(NULLIF(p_invoice ->> 'invoice_date', '')::date, current_date);
    v_due_date := NULLIF(p_invoice ->> 'due_date', '')::date;
    v_currency := COALESCE(NULLIF(upper(trim(p_invoice ->> 'currency')), ''), v_po.currency);
    v_tax := COALESCE(NULLIF(p_invoice ->> 'tax_amount', '')::numeric, 0);
    v_shipping := COALESCE(NULLIF(p_invoice ->> 'shipping_amount', '')::numeric, 0);

    SELECT id
    INTO v_invoice_id
    FROM supply_chain.invoices
    WHERE vendor_id = v_vendor_id
      AND invoice_number = v_invoice_number
    FOR UPDATE;

    IF FOUND THEN
        SELECT jsonb_build_object(
            'status', i.status,
            'invoice_id', i.id,
            'invoice_number', i.invoice_number,
            'po_number', po.po_number,
            'message', 'Invoice was already processed'
        )
        INTO v_result
        FROM supply_chain.invoices i
        JOIN supply_chain.purchase_orders po ON po.id = i.purchase_order_id
        WHERE i.id = v_invoice_id;
        RETURN v_result;
    END IF;

    INSERT INTO supply_chain.accounts_payable_runs (
        invoice_number,
        purchase_order_id,
        status,
        input_payload
    )
    VALUES (
        v_invoice_number,
        v_po.id,
        'STARTED',
        p_invoice
    );

    IF v_po.status <> 'GOODS_RECEIVED' THEN
        v_error := format('PO %s must be GOODS_RECEIVED before invoice match; current status is %s', v_po.po_number, v_po.status);
    END IF;

    IF v_currency <> v_po.currency THEN
        v_error := concat_ws('; ', v_error, format('Invoice currency %s does not match PO currency %s', v_currency, v_po.currency));
    END IF;

    INSERT INTO supply_chain.invoices (
        invoice_number,
        vendor_id,
        purchase_order_id,
        status,
        invoice_date,
        due_date,
        currency,
        subtotal_amount,
        tax_amount,
        shipping_amount,
        total_amount,
        idempotency_key,
        raw_payload
    )
    VALUES (
        v_invoice_number,
        v_vendor_id,
        v_po.id,
        'PENDING_MATCH',
        v_invoice_date,
        v_due_date,
        v_currency,
        0,
        v_tax,
        v_shipping,
        0,
        'invoice:' || v_vendor_id::text || ':' || v_invoice_number,
        p_invoice
    )
    RETURNING id INTO v_invoice_id;

    FOR v_line IN
        SELECT value
        FROM jsonb_array_elements(p_invoice -> 'line_items') AS item(value)
    LOOP
        v_line_count := v_line_count + 1;
        v_line_number := COALESCE(NULLIF(v_line ->> 'line_number', '')::integer, v_line_count);
        v_sku := NULLIF(trim(v_line ->> 'sku'), '');
        v_quantity := NULLIF(v_line ->> 'quantity_invoiced', '')::numeric;
        v_unit_price := NULLIF(v_line ->> 'unit_price', '')::numeric;

        IF v_sku IS NULL THEN
            RAISE EXCEPTION 'Invoice line % requires sku', v_line;
        END IF;
        IF v_quantity IS NULL OR v_quantity <= 0 THEN
            RAISE EXCEPTION 'Invoice line % requires positive quantity_invoiced', v_line;
        END IF;
        IF v_unit_price IS NULL OR v_unit_price < 0 THEN
            RAISE EXCEPTION 'Invoice line % requires nonnegative unit_price', v_line;
        END IF;

        SELECT *
        INTO v_po_line
        FROM supply_chain.po_line_items pli
        WHERE pli.purchase_order_id = v_po.id
          AND pli.sku_snapshot = v_sku
        FOR UPDATE;

        IF NOT FOUND THEN
            v_error := concat_ws('; ', v_error, format('SKU %s is not on PO %s', v_sku, v_po.po_number));
        ELSE
            IF EXISTS (
                SELECT 1
                FROM supply_chain.invoice_line_items ili
                WHERE ili.invoice_id = v_invoice_id
                  AND ili.po_line_item_id = v_po_line.id
            ) THEN
                v_error := concat_ws('; ', v_error, format('SKU %s is billed more than once', v_sku));
            END IF;
            IF v_quantity <> v_po_line.quantity_received THEN
                v_error := concat_ws('; ', v_error, format('SKU %s invoice quantity %s does not equal received quantity %s', v_sku, v_quantity, v_po_line.quantity_received));
            END IF;
            IF v_unit_price <> v_po_line.unit_price THEN
                v_error := concat_ws('; ', v_error, format('SKU %s invoice unit price %s does not equal PO unit price %s', v_sku, v_unit_price, v_po_line.unit_price));
            END IF;
        END IF;

        INSERT INTO supply_chain.invoice_line_items (
            invoice_id,
            po_line_item_id,
            line_number,
            sku_snapshot,
            item_name_snapshot,
            quantity_invoiced,
            unit_price
        )
        VALUES (
            v_invoice_id,
            v_po_line.id,
            v_line_number,
            v_sku,
            COALESCE(v_po_line.item_name_snapshot, v_line ->> 'item_name', v_sku),
            v_quantity,
            v_unit_price
        );

        v_calculated_subtotal := v_calculated_subtotal + (v_quantity * v_unit_price);
    END LOOP;

    SELECT count(*)
    INTO v_line_count
    FROM supply_chain.po_line_items
    WHERE purchase_order_id = v_po.id;

    IF v_line_count <> jsonb_array_length(p_invoice -> 'line_items') THEN
        v_error := concat_ws('; ', v_error, format('Invoice has %s lines but PO has %s lines', jsonb_array_length(p_invoice -> 'line_items'), v_line_count));
    END IF;

    v_subtotal := COALESCE(NULLIF(p_invoice ->> 'subtotal_amount', '')::numeric, v_calculated_subtotal);
    v_total := COALESCE(NULLIF(p_invoice ->> 'total_amount', '')::numeric, v_subtotal + v_tax + v_shipping);

    IF v_subtotal <> v_calculated_subtotal THEN
        v_error := concat_ws('; ', v_error, format('Invoice subtotal %s does not equal calculated subtotal %s', v_subtotal, v_calculated_subtotal));
    END IF;

    IF v_total <> v_subtotal + v_tax + v_shipping THEN
        v_error := concat_ws('; ', v_error, format('Invoice total %s does not equal subtotal + tax + shipping %s', v_total, v_subtotal + v_tax + v_shipping));
    END IF;

    UPDATE supply_chain.invoices
    SET subtotal_amount = v_subtotal,
        tax_amount = v_tax,
        shipping_amount = v_shipping,
        total_amount = v_total,
        status = CASE
            WHEN v_error IS NULL THEN 'MATCHED'::supply_chain.invoice_status
            ELSE 'EXCEPTION'::supply_chain.invoice_status
        END,
        match_error = v_error
    WHERE id = v_invoice_id;

    IF v_error IS NULL THEN
        UPDATE supply_chain.purchase_orders
        SET status = 'MATCHED'
        WHERE id = v_po.id;

        v_result := jsonb_build_object(
            'status', 'MATCHED',
            'invoice_id', v_invoice_id,
            'invoice_number', v_invoice_number,
            'po_number', v_po.po_number,
            'purchase_order_id', v_po.id,
            'vendor_code', v_po.vendor_code,
            'currency', v_currency,
            'total_amount', v_total
        );

        UPDATE supply_chain.accounts_payable_runs
        SET invoice_id = v_invoice_id,
            status = 'MATCHED',
            result_payload = v_result
        WHERE purchase_order_id = v_po.id
          AND invoice_number = v_invoice_number;
    ELSE
        INSERT INTO supply_chain.ap_exception_queue (
            invoice_id,
            purchase_order_id,
            severity,
            reason_code,
            reason_detail,
            raw_payload
        )
        VALUES (
            v_invoice_id,
            v_po.id,
            'HIGH',
            'THREE_WAY_MATCH_FAILED',
            v_error,
            p_invoice
        );

        v_result := jsonb_build_object(
            'status', 'EXCEPTION',
            'invoice_id', v_invoice_id,
            'invoice_number', v_invoice_number,
            'po_number', v_po.po_number,
            'purchase_order_id', v_po.id,
            'vendor_code', v_po.vendor_code,
            'match_error', v_error
        );

        UPDATE supply_chain.accounts_payable_runs
        SET invoice_id = v_invoice_id,
            status = 'EXCEPTION',
            error_message = v_error,
            result_payload = v_result
        WHERE purchase_order_id = v_po.id
          AND invoice_number = v_invoice_number;
    END IF;

    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION supply_chain.mark_invoice_paid(
    p_invoice_id uuid,
    p_payment_reference text,
    p_gateway_payload jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
AS
$$
DECLARE
    v_invoice record;
    v_result jsonb;
BEGIN
    IF p_payment_reference IS NULL OR length(trim(p_payment_reference)) = 0 THEN
        RAISE EXCEPTION 'payment_reference is required';
    END IF;

    SELECT i.*, po.id AS po_id
    INTO v_invoice
    FROM supply_chain.invoices i
    JOIN supply_chain.purchase_orders po ON po.id = i.purchase_order_id
    WHERE i.id = p_invoice_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invoice % not found', p_invoice_id;
    END IF;

    IF v_invoice.status = 'PAID' THEN
        RETURN jsonb_build_object(
            'status', 'PAID',
            'invoice_id', v_invoice.id,
            'invoice_number', v_invoice.invoice_number,
            'message', 'Invoice was already paid'
        );
    END IF;

    IF v_invoice.status <> 'MATCHED' THEN
        RAISE EXCEPTION 'Invoice % must be MATCHED before payment; current status is %',
            v_invoice.invoice_number, v_invoice.status;
    END IF;

    INSERT INTO supply_chain.payment_attempts (
        invoice_id,
        payment_reference,
        status,
        amount,
        currency,
        gateway_payload
    )
    VALUES (
        v_invoice.id,
        p_payment_reference,
        'ACCEPTED',
        v_invoice.total_amount,
        v_invoice.currency,
        p_gateway_payload
    );

    UPDATE supply_chain.invoices
    SET status = 'PAID'
    WHERE id = v_invoice.id;

    UPDATE supply_chain.purchase_orders
    SET status = 'PAID'
    WHERE id = v_invoice.purchase_order_id;

    UPDATE supply_chain.accounts_payable_runs
    SET status = 'PAID'
    WHERE invoice_id = v_invoice.id;

    v_result := jsonb_build_object(
        'status', 'PAID',
        'invoice_id', v_invoice.id,
        'invoice_number', v_invoice.invoice_number,
        'payment_reference', p_payment_reference,
        'amount', v_invoice.total_amount,
        'currency', v_invoice.currency
    );

    RETURN v_result;
END;
$$;

CREATE INDEX IF NOT EXISTS idx_accounts_payable_runs_status ON supply_chain.accounts_payable_runs (status, created_at);
CREATE INDEX IF NOT EXISTS idx_ap_exception_queue_status ON supply_chain.ap_exception_queue (status, created_at);
CREATE INDEX IF NOT EXISTS idx_payment_attempts_invoice ON supply_chain.payment_attempts (invoice_id, created_at);

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA supply_chain TO supply_chain_app;

COMMIT;
