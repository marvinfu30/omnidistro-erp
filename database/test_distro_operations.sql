DO $$
DECLARE
    v_company_id UUID;
    v_branch_id UUID;
    v_warehouse_id UUID;
    v_item_kecap_id UUID;
    v_so_id UUID;
    v_ls_id UUID := generate_uuid();
    v_res_stage JSONB;
    v_res_gateout JSONB;
    v_res_eod JSONB;
BEGIN
    SELECT id INTO v_company_id FROM companies WHERE code = 'DIST-SUMUT' LIMIT 1;
    SELECT id INTO v_branch_id FROM branches WHERE company_id = v_company_id LIMIT 1;
    SELECT id INTO v_warehouse_id FROM warehouses WHERE branch_id = v_branch_id LIMIT 1;
    SELECT id INTO v_item_kecap_id FROM items WHERE sku = 'KCP-MNS-500' LIMIT 1;
    SELECT id INTO v_so_id FROM sales_orders WHERE so_number = 'SO-2026-001' LIMIT 1;

    INSERT INTO stock_batches (warehouse_id, item_id, batch_no, expiry_date, qty_on_hand_base, unit_cost_base)
    VALUES (v_warehouse_id, v_item_kecap_id, 'BATCH-KCP-01', '2027-06-30', 240, 12000)
    ON CONFLICT DO NOTHING;

    INSERT INTO loading_sheets (id, company_id, branch_id, warehouse_id, loading_no, cutoff_time, vehicle_plate, driver_name, route_area)
    VALUES (v_ls_id, v_company_id, v_branch_id, v_warehouse_id, 'LS-HARI-INI-01', '10:00:00', 'BK 8899 XY', 'Budi Santoso', 'Rute Dalam Kota');

    v_res_stage := stage_so_to_loading_sheet(v_so_id, v_ls_id, 1);
    RAISE NOTICE '1. STAGING MUAT TRUK: %', v_res_stage;

    v_res_gateout := gate_out_loading_sheet(v_ls_id, NULL);
    RAISE NOTICE '2. GATE-OUT JAM 10:00: %', v_res_gateout;

    v_res_eod := close_eod_loading_sheet(v_ls_id);
    RAISE NOTICE '3. TRUK PULANG & AUDIT H+2: %', v_res_eod;
END $$;

SELECT 
    d.do_number,
    so.so_number,
    so.so_date AS tgl_order,
    d.sla_deadline AS batas_maksimal_h2,
    d.dispatched_at AS jam_truk_berangkat,
    d.delivered_at AS jam_terkirim,
    d.sla_status AS status_audit_h2
FROM delivery_orders d
LEFT JOIN sales_orders so ON so.id = d.sales_order_id
WHERE d.do_number = 'DO-SO-2026-001';