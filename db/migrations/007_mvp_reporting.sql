BEGIN;

CREATE OR REPLACE VIEW supply_chain.mvp_po_lifecycle_report AS
WITH po_totals AS (
    SELECT
        pli.purchase_order_id,
        count(*)::integer AS line_count,
        sum(pli.quantity_ordered)::numeric(14, 4) AS quantity_ordered,
        sum(pli.quantity_received)::numeric(14, 4) AS quantity_received,
        sum(pli.line_total)::numeric(14, 4) AS po_amount
    FROM supply_chain.po_line_items pli
    GROUP BY pli.purchase_order_id
),
receipt_totals AS (
    SELECT
        rl.purchase_order_id,
        count(DISTINCT rl.id)::integer AS receipt_count,
        max(rl.received_at) AS last_received_at,
        sum(rli.quantity_accepted)::numeric(14, 4) AS quantity_accepted
    FROM supply_chain.receiving_logs rl
    JOIN supply_chain.receiving_log_items rli ON rli.receiving_log_id = rl.id
    GROUP BY rl.purchase_order_id
),
latest_invoice AS (
    SELECT DISTINCT ON (i.purchase_order_id)
        i.purchase_order_id,
        i.id AS invoice_id,
        i.invoice_number,
        i.status::text AS invoice_status,
        i.total_amount,
        i.match_error,
        i.created_at AS invoice_created_at
    FROM supply_chain.invoices i
    ORDER BY i.purchase_order_id, i.created_at DESC
),
payment_totals AS (
    SELECT
        i.purchase_order_id,
        count(pa.id)::integer AS payment_attempt_count,
        max(pa.created_at) AS last_payment_at,
        max(pa.payment_reference) AS last_payment_reference
    FROM supply_chain.invoices i
    JOIN supply_chain.payment_attempts pa ON pa.invoice_id = i.id
    GROUP BY i.purchase_order_id
),
exception_totals AS (
    SELECT
        aq.purchase_order_id,
        count(*) FILTER (WHERE aq.status = 'OPEN')::integer AS open_exception_count,
        max(aq.created_at) FILTER (WHERE aq.status = 'OPEN') AS last_open_exception_at,
        string_agg(aq.reason_code, ', ' ORDER BY aq.created_at DESC) FILTER (WHERE aq.status = 'OPEN') AS open_reason_codes
    FROM supply_chain.ap_exception_queue aq
    GROUP BY aq.purchase_order_id
)
SELECT
    po.id AS purchase_order_id,
    po.po_number,
    po.status::text AS po_status,
    v.vendor_code,
    v.name AS vendor_name,
    po.currency,
    po.expected_delivery_date,
    po.created_at AS po_created_at,
    COALESCE(pt.line_count, 0) AS line_count,
    COALESCE(pt.quantity_ordered, 0)::numeric(14, 4) AS quantity_ordered,
    COALESCE(pt.quantity_received, 0)::numeric(14, 4) AS quantity_received,
    COALESCE(pt.po_amount, 0)::numeric(14, 4) AS po_amount,
    COALESCE(rt.receipt_count, 0) AS receipt_count,
    rt.last_received_at,
    li.invoice_id,
    li.invoice_number,
    li.invoice_status,
    li.total_amount AS invoice_total_amount,
    li.match_error,
    COALESCE(pay.payment_attempt_count, 0) AS payment_attempt_count,
    pay.last_payment_at,
    pay.last_payment_reference,
    COALESCE(ex.open_exception_count, 0) AS open_exception_count,
    ex.last_open_exception_at,
    ex.open_reason_codes,
    CASE
        WHEN COALESCE(ex.open_exception_count, 0) > 0 OR po.status = 'EXCEPTION' THEN 'EXCEPTION'
        WHEN po.status = 'PAID' OR li.invoice_status = 'PAID' THEN 'PAID'
        WHEN po.status = 'MATCHED' OR li.invoice_status = 'MATCHED' THEN 'INVOICE_MATCHED'
        WHEN po.status = 'GOODS_RECEIVED' THEN 'GOODS_RECEIVED'
        WHEN po.status = 'PARTIALLY_RECEIVED' THEN 'PARTIALLY_RECEIVED'
        WHEN po.status = 'PENDING_DELIVERY' THEN 'PO_CREATED'
        ELSE po.status::text
    END AS mvp_stage,
    CASE
        WHEN COALESCE(ex.open_exception_count, 0) > 0 OR po.status = 'EXCEPTION' THEN 'Needs human review'
        WHEN po.status = 'PAID' OR li.invoice_status = 'PAID' THEN 'Complete'
        WHEN po.status = 'MATCHED' OR li.invoice_status = 'MATCHED' THEN 'Ready to pay'
        WHEN po.status = 'GOODS_RECEIVED' THEN 'Ready for invoice match'
        WHEN po.status = 'PARTIALLY_RECEIVED' THEN 'Waiting for remaining goods'
        WHEN po.status = 'PENDING_DELIVERY' THEN 'Waiting for delivery'
        ELSE 'Check status'
    END AS business_status
FROM supply_chain.purchase_orders po
JOIN supply_chain.vendors v ON v.id = po.vendor_id
LEFT JOIN po_totals pt ON pt.purchase_order_id = po.id
LEFT JOIN receipt_totals rt ON rt.purchase_order_id = po.id
LEFT JOIN latest_invoice li ON li.purchase_order_id = po.id
LEFT JOIN payment_totals pay ON pay.purchase_order_id = po.id
LEFT JOIN exception_totals ex ON ex.purchase_order_id = po.id;

CREATE OR REPLACE VIEW supply_chain.mvp_exception_report AS
SELECT
    aq.id AS exception_id,
    aq.status,
    aq.severity,
    aq.reason_code,
    aq.reason_detail,
    po.po_number,
    i.invoice_number,
    v.vendor_code,
    aq.created_at,
    aq.updated_at
FROM supply_chain.ap_exception_queue aq
LEFT JOIN supply_chain.purchase_orders po ON po.id = aq.purchase_order_id
LEFT JOIN supply_chain.invoices i ON i.id = aq.invoice_id
LEFT JOIN supply_chain.vendors v ON v.id = po.vendor_id;

CREATE OR REPLACE VIEW supply_chain.mvp_inventory_report AS
SELECT
    i.sku,
    i.name,
    i.current_stock,
    i.reorder_threshold,
    i.target_stock,
    COALESCE(open_po.open_quantity, 0)::numeric(14, 4) AS open_purchase_quantity,
    CASE
        WHEN i.current_stock <= i.reorder_threshold THEN 'REORDER_NEEDED'
        WHEN i.current_stock + COALESCE(open_po.open_quantity, 0) <= i.reorder_threshold THEN 'OPEN_PO_COVERS_REORDER'
        ELSE 'OK'
    END AS inventory_status
FROM supply_chain.inventory_items i
LEFT JOIN (
    SELECT
        pli.inventory_item_id,
        sum(pli.quantity_ordered - pli.quantity_received) AS open_quantity
    FROM supply_chain.po_line_items pli
    JOIN supply_chain.purchase_orders po ON po.id = pli.purchase_order_id
    WHERE po.status IN ('PENDING_DELIVERY', 'PARTIALLY_RECEIVED')
    GROUP BY pli.inventory_item_id
) open_po ON open_po.inventory_item_id = i.id
WHERE i.active = true;

CREATE OR REPLACE VIEW supply_chain.mvp_dashboard_summary AS
SELECT
    count(*)::integer AS purchase_order_count,
    count(*) FILTER (WHERE mvp_stage = 'PO_CREATED')::integer AS po_created_count,
    count(*) FILTER (WHERE mvp_stage IN ('PARTIALLY_RECEIVED', 'GOODS_RECEIVED'))::integer AS receiving_count,
    count(*) FILTER (WHERE mvp_stage = 'INVOICE_MATCHED')::integer AS matched_count,
    count(*) FILTER (WHERE mvp_stage = 'PAID')::integer AS paid_count,
    count(*) FILTER (WHERE mvp_stage = 'EXCEPTION')::integer AS exception_count,
    COALESCE(sum(po_amount), 0)::numeric(14, 4) AS total_po_amount,
    COALESCE(sum(invoice_total_amount) FILTER (WHERE invoice_status IN ('MATCHED', 'PAID')), 0)::numeric(14, 4) AS matched_invoice_amount,
    COALESCE(sum(invoice_total_amount) FILTER (WHERE invoice_status = 'PAID'), 0)::numeric(14, 4) AS paid_invoice_amount
FROM supply_chain.mvp_po_lifecycle_report;

CREATE OR REPLACE FUNCTION supply_chain.get_mvp_dashboard_report()
RETURNS jsonb
LANGUAGE sql
STABLE
AS
$$
    SELECT jsonb_build_object(
        'generated_at', now(),
        'summary', (
            SELECT to_jsonb(s)
            FROM supply_chain.mvp_dashboard_summary s
        ),
        'purchase_orders', COALESCE((
            SELECT jsonb_agg(to_jsonb(r) ORDER BY r.po_created_at DESC)
            FROM supply_chain.mvp_po_lifecycle_report r
        ), '[]'::jsonb),
        'open_exceptions', COALESCE((
            SELECT jsonb_agg(to_jsonb(e) ORDER BY e.created_at DESC)
            FROM supply_chain.mvp_exception_report e
            WHERE e.status = 'OPEN'
        ), '[]'::jsonb),
        'inventory', COALESCE((
            SELECT jsonb_agg(to_jsonb(i) ORDER BY i.inventory_status DESC, i.sku)
            FROM supply_chain.mvp_inventory_report i
        ), '[]'::jsonb)
    );
$$;

GRANT SELECT ON supply_chain.mvp_po_lifecycle_report TO supply_chain_app;
GRANT SELECT ON supply_chain.mvp_exception_report TO supply_chain_app;
GRANT SELECT ON supply_chain.mvp_inventory_report TO supply_chain_app;
GRANT SELECT ON supply_chain.mvp_dashboard_summary TO supply_chain_app;
GRANT EXECUTE ON FUNCTION supply_chain.get_mvp_dashboard_report() TO supply_chain_app;

COMMIT;
