BEGIN;

INSERT INTO supply_chain.vendors (vendor_code, name, webhook_url, payment_terms)
VALUES
    ('ACME_SUPPLY', 'ACME Industrial Supply', 'http://mock-vendor:8080/purchase-orders', 'NET_30'),
    ('GLOBAL_PARTS', 'Global Parts Cooperative', 'http://mock-vendor:8080/purchase-orders', 'NET_45')
ON CONFLICT (vendor_code) DO UPDATE
SET name = EXCLUDED.name,
    webhook_url = EXCLUDED.webhook_url,
    payment_terms = EXCLUDED.payment_terms,
    active = true;

INSERT INTO supply_chain.inventory_items (
    sku,
    name,
    description,
    unit_of_measure,
    current_stock,
    reorder_threshold,
    target_stock,
    standard_unit_cost
)
VALUES
    ('BEARING-608ZZ', '608ZZ Shielded Bearing', 'Standard skate/roller bearing for repair kits', 'EA', 18, 25, 120, 1.4500),
    ('BELT-HTD-5M-300', 'HTD 5M Timing Belt 300mm', 'Timing belt for conveyor drive assembly', 'EA', 6, 12, 60, 4.7500),
    ('SENSOR-NPN-M8', 'NPN Proximity Sensor M8', 'M8 inductive sensor used on packaging line', 'EA', 42, 20, 80, 8.2000)
ON CONFLICT (sku) DO UPDATE
SET name = EXCLUDED.name,
    description = EXCLUDED.description,
    unit_of_measure = EXCLUDED.unit_of_measure,
    current_stock = EXCLUDED.current_stock,
    reorder_threshold = EXCLUDED.reorder_threshold,
    target_stock = EXCLUDED.target_stock,
    standard_unit_cost = EXCLUDED.standard_unit_cost,
    active = true;

INSERT INTO supply_chain.vendor_item_catalog (
    vendor_id,
    inventory_item_id,
    vendor_sku,
    unit_price,
    currency,
    min_order_quantity,
    order_multiple,
    lead_time_days,
    preference_rank
)
SELECT
    v.id,
    i.id,
    CASE i.sku
        WHEN 'BEARING-608ZZ' THEN 'ACME-BRG-608ZZ'
        WHEN 'BELT-HTD-5M-300' THEN 'ACME-BLT-5M300'
        ELSE 'ACME-' || i.sku
    END,
    CASE i.sku
        WHEN 'BEARING-608ZZ' THEN 1.3200
        WHEN 'BELT-HTD-5M-300' THEN 4.5000
        ELSE i.standard_unit_cost
    END,
    'USD',
    CASE i.sku
        WHEN 'BEARING-608ZZ' THEN 25
        WHEN 'BELT-HTD-5M-300' THEN 10
        ELSE 5
    END,
    CASE i.sku
        WHEN 'BEARING-608ZZ' THEN 25
        WHEN 'BELT-HTD-5M-300' THEN 10
        ELSE 5
    END,
    CASE i.sku
        WHEN 'BEARING-608ZZ' THEN 5
        WHEN 'BELT-HTD-5M-300' THEN 8
        ELSE 6
    END,
    10
FROM supply_chain.vendors v
JOIN supply_chain.inventory_items i ON i.sku IN ('BEARING-608ZZ', 'BELT-HTD-5M-300')
WHERE v.vendor_code = 'ACME_SUPPLY'
ON CONFLICT (vendor_id, inventory_item_id) DO UPDATE
SET vendor_sku = EXCLUDED.vendor_sku,
    unit_price = EXCLUDED.unit_price,
    currency = EXCLUDED.currency,
    min_order_quantity = EXCLUDED.min_order_quantity,
    order_multiple = EXCLUDED.order_multiple,
    lead_time_days = EXCLUDED.lead_time_days,
    preference_rank = EXCLUDED.preference_rank,
    active = true;

COMMIT;
