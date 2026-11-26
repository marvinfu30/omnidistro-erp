DO $$
DECLARE
    v_company_id UUID;
    v_branch_id UUID;
    v_warehouse_id UUID;
    v_uom_pcs_id UUID;
    v_uom_ctn_id UUID;
    v_item_mie_id UUID;
    v_item_kecap_id UUID := generate_uuid();
    v_cust_limit_kecil_id UUID := generate_uuid();
    v_acc_ar_id UUID := generate_uuid();
    v_acc_sales_id UUID := generate_uuid();
    v_acc_vat_id UUID := generate_uuid();
    v_so_id UUID := generate_uuid();
    v_res_1 JSONB;
    v_res_2 JSONB;
BEGIN
    SELECT id INTO v_company_id FROM companies WHERE code = 'DIST-SUMUT' LIMIT 1;
    SELECT id INTO v_branch_id FROM branches WHERE company_id = v_company_id LIMIT 1;
    SELECT id INTO v_warehouse_id FROM warehouses WHERE branch_id = v_branch_id LIMIT 1;
    SELECT id INTO v_uom_pcs_id FROM uoms WHERE company_id = v_company_id AND code = 'PCS' LIMIT 1;
    SELECT id INTO v_uom_ctn_id FROM uoms WHERE company_id = v_company_id AND code = 'CTN' LIMIT 1;
    SELECT id INTO v_item_mie_id FROM items WHERE company_id = v_company_id AND sku = 'MIE-GRG-85' LIMIT 1;

    INSERT INTO chart_of_accounts (id, company_id, account_code, account_name, account_type)
    VALUES 
        (v_acc_ar_id, v_company_id, '1120', 'Piutang Usaha', 'ASSET'),
        (v_acc_sales_id, v_company_id, '4110', 'Pendapatan Penjualan', 'REVENUE'),
        (v_acc_vat_id, v_company_id, '2130', 'PPN Keluaran', 'LIABILITY');

    UPDATE company_default_accounts
    SET ar_account_id = v_acc_ar_id,
        sales_account_id = v_acc_sales_id,
        vat_out_account_id = v_acc_vat_id
    WHERE company_id = v_company_id;

    INSERT INTO items (id, company_id, sku, name, base_uom_id)
    VALUES (v_item_kecap_id, v_company_id, 'KCP-MNS-500', 'Kecap Manis Refill 500ml', v_uom_pcs_id);

    INSERT INTO item_uom_conversions (item_id, uom_id, conversion_factor, selling_price)
    VALUES (v_item_kecap_id, v_uom_ctn_id, 12, 180000);

    INSERT INTO promotion_rules (
        company_id, promo_code, promo_name, promo_type, target_outlet_type,
        trigger_item_id, trigger_uom_id, min_qty, disc_pct_1, disc_pct_2
    ) VALUES (
        v_company_id, 'PRM-MIE-GROSIR', 'Diskon Bertingkat Grosir Mie 5%+2%', 'TIERED_DISCOUNT', 'GROSIR',
        v_item_mie_id, v_uom_ctn_id, 10, 5.00, 2.00
    );

    INSERT INTO promotion_rules (
        company_id, promo_code, promo_name, promo_type, target_outlet_type,
        trigger_item_id, trigger_uom_id, min_qty, bonus_item_id, bonus_uom_id, bonus_qty
    ) VALUES (
        v_company_id, 'PRM-KCP-B5G1', 'Beli 5 Karton Kecap Gratis 1 Karton', 'BUY_X_GET_Y', NULL,
        v_item_kecap_id, v_uom_ctn_id, 5, v_item_kecap_id, v_uom_ctn_id, 1
    );

    INSERT INTO customers (id, company_id, branch_id, code, name, outlet_type, credit_limit, term_of_payment_days)
    VALUES (v_cust_limit_kecil_id, v_company_id, v_branch_id, 'OUT-002', 'Toko Grosir Sumber Rezeki', 'GROSIR', 1500000, 7);

    INSERT INTO sales_orders (id, company_id, branch_id, warehouse_id, customer_id, so_number)
    VALUES (v_so_id, v_company_id, v_branch_id, v_warehouse_id, v_cust_limit_kecil_id, 'SO-2026-001');

    INSERT INTO sales_order_lines (sales_order_id, item_id, uom_id, qty, unit_price)
    VALUES 
        (v_so_id, v_item_mie_id, v_uom_ctn_id, 10, 62000),
        (v_so_id, v_item_kecap_id, v_uom_ctn_id, 10, 180000);

    v_res_1 := process_sales_order(v_so_id, FALSE);
    RAISE NOTICE 'PERCOBAAN 1 (TANPA BYPASS): %', v_res_1;

    v_res_2 := process_sales_order(v_so_id, TRUE);
    RAISE NOTICE 'PERCOBAAN 2 (APPROVED MANAJER): %', v_res_2;
END $$;

SELECT i.sku, i.name, sol.qty, u.code AS satuan, sol.unit_price, 
       sol.discount_amount AS diskon, sol.line_total AS subtotal, 
       sol.is_promo_bonus AS bonus_gratis, sol.applied_promo_code AS kode_promo
FROM sales_order_lines sol
JOIN items i ON i.id = sol.item_id
JOIN uoms u ON u.id = sol.uom_id
JOIN sales_orders so ON so.id = sol.sales_order_id
WHERE so.so_number = 'SO-2026-001';

SELECT je.journal_no, coa.account_code, coa.account_name, jl.debit, jl.credit, jl.memo
FROM journal_entries je
JOIN journal_lines jl ON jl.journal_entry_id = je.id
JOIN chart_of_accounts coa ON coa.id = jl.account_id
WHERE je.journal_no = 'JRN-SO-SO-2026-001';