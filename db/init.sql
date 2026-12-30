-- Tables, rules and triggers for the invoice matching process.
-- This script is intended for the official postgres Docker image:
-- it creates separate databases for n8n metadata and the application state.

DO
$$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'n8n_app') THEN
        CREATE ROLE n8n_app WITH LOGIN PASSWORD 'n8n_password_change_me';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supply_chain_app') THEN
        CREATE ROLE supply_chain_app WITH LOGIN PASSWORD 'supply_chain_password_change_me';
    END IF;
END
$$;

CREATE DATABASE n8n OWNER n8n_app;
CREATE DATABASE supply_chain OWNER supply_chain_app;

\connect supply_chain

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA IF NOT EXISTS supply_chain AUTHORIZATION supply_chain_app;
ALTER DATABASE supply_chain SET search_path TO supply_chain, public;

CREATE TYPE supply_chain.po_status AS ENUM (
    'PENDING_DELIVERY',
    'PARTIALLY_RECEIVED',
    'GOODS_RECEIVED',
    'MATCHED',
    'PAID',
    'CANCELLED',
    'EXCEPTION'
);

CREATE TYPE supply_chain.receipt_status AS ENUM (
    'RECEIVED',
    'APPLIED',
    'REJECTED'
);

CREATE TYPE supply_chain.invoice_status AS ENUM (
    'RECEIVED',
    'PENDING_MATCH',
    'MATCHED',
    'PAID',
    'EXCEPTION',
    'VOID'
);

CREATE TABLE supply_chain.vendors (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    vendor_code text NOT NULL UNIQUE,
    name text NOT NULL,
    webhook_url text,
    payment_terms text NOT NULL DEFAULT 'NET_30',
    active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT vendors_code_format_chk CHECK (vendor_code ~ '^[A-Z0-9][A-Z0-9_-]{1,31}$'),
    CONSTRAINT vendors_webhook_url_chk CHECK (webhook_url IS NULL OR webhook_url ~ '^https?://')
);

CREATE TABLE supply_chain.inventory_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    sku text NOT NULL UNIQUE,
    name text NOT NULL,
    description text,
    unit_of_measure text NOT NULL DEFAULT 'EA',
    current_stock numeric(14, 4) NOT NULL DEFAULT 0,
    reorder_threshold numeric(14, 4) NOT NULL DEFAULT 0,
    target_stock numeric(14, 4) NOT NULL DEFAULT 0,
    standard_unit_cost numeric(14, 4) NOT NULL DEFAULT 0,
    active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT inventory_sku_format_chk CHECK (sku ~ '^[A-Z0-9][A-Z0-9_-]{1,63}$'),
    CONSTRAINT inventory_current_stock_nonnegative_chk CHECK (current_stock >= 0),
    CONSTRAINT inventory_reorder_threshold_nonnegative_chk CHECK (reorder_threshold >= 0),
    CONSTRAINT inventory_target_stock_nonnegative_chk CHECK (target_stock >= 0),
    CONSTRAINT inventory_standard_unit_cost_nonnegative_chk CHECK (standard_unit_cost >= 0)
);

CREATE TABLE supply_chain.purchase_orders (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    po_number text NOT NULL UNIQUE,
    vendor_id uuid NOT NULL REFERENCES supply_chain.vendors(id),
    status supply_chain.po_status NOT NULL DEFAULT 'PENDING_DELIVERY',
    currency text NOT NULL DEFAULT 'USD',
    expected_delivery_date date,
    created_by_agent text NOT NULL DEFAULT 'procurement-agent',
    idempotency_key text NOT NULL UNIQUE,
    notes text,
    raw_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT purchase_orders_po_number_format_chk CHECK (po_number ~ '^PO-[0-9]{8,}$'),
    CONSTRAINT purchase_orders_currency_format_chk CHECK (currency ~ '^[A-Z]{3}$')
);

CREATE TABLE supply_chain.po_line_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    purchase_order_id uuid NOT NULL REFERENCES supply_chain.purchase_orders(id) ON DELETE CASCADE,
    inventory_item_id uuid NOT NULL REFERENCES supply_chain.inventory_items(id),
    line_number integer NOT NULL,
    sku_snapshot text NOT NULL,
    item_name_snapshot text NOT NULL,
    quantity_ordered numeric(14, 4) NOT NULL,
    quantity_received numeric(14, 4) NOT NULL DEFAULT 0,
    unit_price numeric(14, 4) NOT NULL,
    line_total numeric(14, 4) GENERATED ALWAYS AS (quantity_ordered * unit_price) STORED,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT po_line_items_line_number_positive_chk CHECK (line_number > 0),
    CONSTRAINT po_line_items_quantity_ordered_positive_chk CHECK (quantity_ordered > 0),
    CONSTRAINT po_line_items_quantity_received_bounds_chk CHECK (
        quantity_received >= 0 AND quantity_received <= quantity_ordered
    ),
    CONSTRAINT po_line_items_unit_price_nonnegative_chk CHECK (unit_price >= 0),
    CONSTRAINT po_line_items_unique_line_number UNIQUE (purchase_order_id, line_number),
    CONSTRAINT po_line_items_unique_item_per_po UNIQUE (purchase_order_id, inventory_item_id)
);

CREATE TABLE supply_chain.receiving_logs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    purchase_order_id uuid NOT NULL REFERENCES supply_chain.purchase_orders(id),
    delivery_reference text NOT NULL,
    status supply_chain.receipt_status NOT NULL DEFAULT 'RECEIVED',
    received_at timestamptz NOT NULL DEFAULT now(),
    received_by_agent text NOT NULL DEFAULT 'receiving-agent',
    raw_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT receiving_logs_unique_delivery UNIQUE (purchase_order_id, delivery_reference)
);

CREATE TABLE supply_chain.receiving_log_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    receiving_log_id uuid NOT NULL REFERENCES supply_chain.receiving_logs(id) ON DELETE CASCADE,
    po_line_item_id uuid NOT NULL REFERENCES supply_chain.po_line_items(id),
    quantity_delivered numeric(14, 4) NOT NULL,
    quantity_accepted numeric(14, 4) NOT NULL,
    quantity_rejected numeric(14, 4) NOT NULL DEFAULT 0,
    condition_code text NOT NULL DEFAULT 'OK',
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT receiving_log_items_quantity_delivered_positive_chk CHECK (quantity_delivered > 0),
    CONSTRAINT receiving_log_items_quantity_accepted_nonnegative_chk CHECK (quantity_accepted >= 0),
    CONSTRAINT receiving_log_items_quantity_rejected_nonnegative_chk CHECK (quantity_rejected >= 0),
    CONSTRAINT receiving_log_items_quantity_balances_chk CHECK (quantity_accepted + quantity_rejected = quantity_delivered),
    CONSTRAINT receiving_log_items_condition_code_chk CHECK (condition_code IN ('OK', 'DAMAGED', 'SHORT', 'REJECTED')),
    CONSTRAINT receiving_log_items_unique_po_line_per_receipt UNIQUE (receiving_log_id, po_line_item_id)
);

CREATE TABLE supply_chain.invoices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_number text NOT NULL,
    vendor_id uuid NOT NULL REFERENCES supply_chain.vendors(id),
    purchase_order_id uuid NOT NULL REFERENCES supply_chain.purchase_orders(id),
    status supply_chain.invoice_status NOT NULL DEFAULT 'RECEIVED',
    invoice_date date NOT NULL DEFAULT current_date,
    due_date date,
    currency text NOT NULL DEFAULT 'USD',
    subtotal_amount numeric(14, 4) NOT NULL DEFAULT 0,
    tax_amount numeric(14, 4) NOT NULL DEFAULT 0,
    shipping_amount numeric(14, 4) NOT NULL DEFAULT 0,
    total_amount numeric(14, 4) NOT NULL DEFAULT 0,
    idempotency_key text NOT NULL UNIQUE,
    match_error text,
    raw_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT invoices_unique_vendor_invoice UNIQUE (vendor_id, invoice_number),
    CONSTRAINT invoices_currency_format_chk CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT invoices_amounts_nonnegative_chk CHECK (
        subtotal_amount >= 0 AND tax_amount >= 0 AND shipping_amount >= 0 AND total_amount >= 0
    )
);

CREATE TABLE supply_chain.invoice_line_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id uuid NOT NULL REFERENCES supply_chain.invoices(id) ON DELETE CASCADE,
    po_line_item_id uuid REFERENCES supply_chain.po_line_items(id),
    line_number integer NOT NULL,
    sku_snapshot text NOT NULL,
    item_name_snapshot text NOT NULL,
    quantity_invoiced numeric(14, 4) NOT NULL,
    unit_price numeric(14, 4) NOT NULL,
    line_total numeric(14, 4) GENERATED ALWAYS AS (quantity_invoiced * unit_price) STORED,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT invoice_line_items_line_number_positive_chk CHECK (line_number > 0),
    CONSTRAINT invoice_line_items_quantity_positive_chk CHECK (quantity_invoiced > 0),
    CONSTRAINT invoice_line_items_unit_price_nonnegative_chk CHECK (unit_price >= 0),
    CONSTRAINT invoice_line_items_unique_line_number UNIQUE (invoice_id, line_number)
);

CREATE INDEX idx_inventory_items_reorder ON supply_chain.inventory_items (active, current_stock, reorder_threshold);
CREATE INDEX idx_purchase_orders_status ON supply_chain.purchase_orders (status, created_at);
CREATE INDEX idx_po_line_items_purchase_order ON supply_chain.po_line_items (purchase_order_id);
CREATE INDEX idx_receiving_logs_purchase_order ON supply_chain.receiving_logs (purchase_order_id, received_at);
CREATE INDEX idx_receiving_log_items_po_line ON supply_chain.receiving_log_items (po_line_item_id);
CREATE INDEX idx_invoices_status ON supply_chain.invoices (status, created_at);
CREATE INDEX idx_invoices_purchase_order ON supply_chain.invoices (purchase_order_id);
CREATE INDEX idx_invoice_line_items_invoice ON supply_chain.invoice_line_items (invoice_id);
CREATE INDEX idx_invoice_line_items_po_line ON supply_chain.invoice_line_items (po_line_item_id);

CREATE OR REPLACE FUNCTION supply_chain.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS
$$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$;

CREATE TRIGGER vendors_set_updated_at
BEFORE UPDATE ON supply_chain.vendors
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TRIGGER inventory_items_set_updated_at
BEFORE UPDATE ON supply_chain.inventory_items
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TRIGGER purchase_orders_set_updated_at
BEFORE UPDATE ON supply_chain.purchase_orders
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TRIGGER po_line_items_set_updated_at
BEFORE UPDATE ON supply_chain.po_line_items
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TRIGGER receiving_logs_set_updated_at
BEFORE UPDATE ON supply_chain.receiving_logs
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TRIGGER invoices_set_updated_at
BEFORE UPDATE ON supply_chain.invoices
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE TRIGGER invoice_line_items_set_updated_at
BEFORE UPDATE ON supply_chain.invoice_line_items
FOR EACH ROW EXECUTE FUNCTION supply_chain.set_updated_at();

CREATE OR REPLACE FUNCTION supply_chain.refresh_purchase_order_status(p_purchase_order_id uuid)
RETURNS void
LANGUAGE plpgsql
AS
$$
DECLARE
    v_current_status supply_chain.po_status;
    v_line_count integer;
    v_any_received boolean;
    v_all_received boolean;
BEGIN
    SELECT po.status
    INTO v_current_status
    FROM supply_chain.purchase_orders po
    WHERE po.id = p_purchase_order_id
    FOR UPDATE;

    IF v_current_status IS NULL OR v_current_status IN ('MATCHED', 'PAID', 'CANCELLED', 'EXCEPTION') THEN
        RETURN;
    END IF;

    SELECT
        count(*)::integer,
        COALESCE(bool_or(pli.quantity_received > 0), false),
        COALESCE(bool_and(pli.quantity_received = pli.quantity_ordered), false)
    INTO v_line_count, v_any_received, v_all_received
    FROM supply_chain.po_line_items pli
    WHERE pli.purchase_order_id = p_purchase_order_id;

    IF v_line_count = 0 THEN
        UPDATE supply_chain.purchase_orders
        SET status = 'PENDING_DELIVERY'
        WHERE id = p_purchase_order_id;
    ELSIF v_all_received THEN
        UPDATE supply_chain.purchase_orders
        SET status = 'GOODS_RECEIVED'
        WHERE id = p_purchase_order_id;
    ELSIF v_any_received THEN
        UPDATE supply_chain.purchase_orders
        SET status = 'PARTIALLY_RECEIVED'
        WHERE id = p_purchase_order_id;
    ELSE
        UPDATE supply_chain.purchase_orders
        SET status = 'PENDING_DELIVERY'
        WHERE id = p_purchase_order_id;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION supply_chain.apply_receiving_log_item()
RETURNS trigger
LANGUAGE plpgsql
AS
$$
DECLARE
    v_line record;
    v_receipt_po_id uuid;
BEGIN
    SELECT
        pli.id,
        pli.purchase_order_id,
        pli.inventory_item_id,
        pli.quantity_ordered,
        pli.quantity_received
    INTO v_line
    FROM supply_chain.po_line_items pli
    WHERE pli.id = NEW.po_line_item_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'PO line item % does not exist', NEW.po_line_item_id;
    END IF;

    SELECT rl.purchase_order_id
    INTO v_receipt_po_id
    FROM supply_chain.receiving_logs rl
    WHERE rl.id = NEW.receiving_log_id
    FOR UPDATE;

    IF v_receipt_po_id IS NULL THEN
        RAISE EXCEPTION 'Receiving log % does not exist', NEW.receiving_log_id;
    END IF;

    IF v_receipt_po_id <> v_line.purchase_order_id THEN
        RAISE EXCEPTION 'Receiving log % belongs to PO %, but line item % belongs to PO %',
            NEW.receiving_log_id, v_receipt_po_id, NEW.po_line_item_id, v_line.purchase_order_id;
    END IF;

    IF v_line.quantity_received + NEW.quantity_accepted > v_line.quantity_ordered THEN
        RAISE EXCEPTION 'Receipt would over-receive PO line %. Ordered %, already received %, incoming %',
            NEW.po_line_item_id, v_line.quantity_ordered, v_line.quantity_received, NEW.quantity_accepted;
    END IF;

    UPDATE supply_chain.po_line_items
    SET quantity_received = quantity_received + NEW.quantity_accepted
    WHERE id = NEW.po_line_item_id;

    UPDATE supply_chain.inventory_items
    SET current_stock = current_stock + NEW.quantity_accepted
    WHERE id = v_line.inventory_item_id;

    UPDATE supply_chain.receiving_logs
    SET status = 'APPLIED'
    WHERE id = NEW.receiving_log_id;

    PERFORM supply_chain.refresh_purchase_order_status(v_line.purchase_order_id);

    RETURN NEW;
END;
$$;

CREATE TRIGGER receiving_log_items_apply_after_insert
AFTER INSERT ON supply_chain.receiving_log_items
FOR EACH ROW EXECUTE FUNCTION supply_chain.apply_receiving_log_item();

CREATE VIEW supply_chain.po_receipt_summary AS
SELECT
    po.id AS purchase_order_id,
    po.po_number,
    po.status,
    po.vendor_id,
    count(pli.id) AS line_count,
    COALESCE(sum(pli.quantity_ordered), 0) AS total_quantity_ordered,
    COALESCE(sum(pli.quantity_received), 0) AS total_quantity_received,
    COALESCE(bool_and(pli.quantity_received = pli.quantity_ordered), false) AS fully_received
FROM supply_chain.purchase_orders po
LEFT JOIN supply_chain.po_line_items pli ON pli.purchase_order_id = po.id
GROUP BY po.id, po.po_number, po.status, po.vendor_id;

GRANT USAGE ON SCHEMA supply_chain TO supply_chain_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA supply_chain TO supply_chain_app;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA supply_chain TO supply_chain_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA supply_chain
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO supply_chain_app;
