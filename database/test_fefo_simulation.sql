-- ============================================================================
-- OMNIDISTRO ERP - SKRIP DATA DUMMY & SIMULASI UJI COBA FEFO + AUTO-JOURNALING
-- Skenario:
-- 1. Gudang memiliki 2 Batch Mie Instan (1 Karton = 24 Pcs):
--    - BATCH-A (Exp: 2026-12-10) : 100 Pcs @ Rp 2.000
--    - BATCH-B (Exp: 2027-02-15) : 500 Pcs @ Rp 2.100
-- 2. Toko memesan 10 Karton (240 Pcs) via Surat Jalan DO-2026-001.
-- 3. Ekspektasi Hasil:
--    - BATCH-A habis (sisa 0 Pcs).
--    - BATCH-B terpotong 140 Pcs (sisa 360 Pcs).
--    - Jurnal HPP otomatis terbentuk senilai (100*2000) + (140*2100) = Rp 494.000.
-- ============================================================================

DO $$
DECLARE
    v_company_id UUID := generate_uuid();
    v_branch_id UUID := generate_uuid();
    v_warehouse_id UUID := generate_uuid();
    v_uom_pcs_id UUID := generate_uuid();
    v_uom_ctn_id UUID := generate_uuid();
    v_item_id UUID := generate_uuid();
    v_customer_id UUID := generate_uuid();
    v_acc_inv_id UUID := generate_uuid();
    v_acc_cogs_id UUID := generate_uuid();
    v_do_id UUID := generate_uuid();
    v_result JSONB;
BEGIN
    -- 1. Buat Company, Cabang, & Gudang Utama
    INSERT INTO companies (id, code, name, tax_id)
    VALUES (v_company_id, 'DIST-SUMUT', 'PT Distribusi Makmur Sumatera', '01.234.567.8-123.000');

    INSERT INTO branches (id, company_id, code, name, address)
    VALUES (v_branch_id, v_company_id, 'CAB-TBT', 'Cabang Tebing Tinggi', 'Jl. Sudirman No. 88, Tebing Tinggi');

    INSERT INTO warehouses (id, branch_id, code, name, warehouse_type)
    VALUES (v_warehouse_id, v_branch_id, 'GDG-UTAMA', 'Gudang Utama Tebing Tinggi', 'MAIN');

    -- 2. Buat Chart of Accounts (Akun Persediaan & HPP) + Mapping Default
    INSERT INTO chart_of_accounts (id, company_id, account_code, account_name, account_type)
    VALUES 
        (v_acc_inv_id, v_company_id, '1140', 'Persediaan Barang Dagang', 'ASSET'),
        (v_acc_cogs_id, v_company_id, '5110', 'Harga Pokok Penjualan (HPP)', 'COGS');

    INSERT INTO company_default_accounts (company_id, inventory_account_id, cogs_account_id)
    VALUES (v_company_id, v_acc_inv_id, v_acc_cogs_id);

    -- 3. Buat Satuan Multi-UOM (PCS & KARTON)
    INSERT INTO uoms (id, company_id, code, name)
    VALUES 
        (v_uom_pcs_id, v_company_id, 'PCS', 'Pieces / Bungkus'),
        (v_uom_ctn_id, v_company_id, 'CTN', 'Karton (Isi 24)');

    -- 4. Buat Master Produk FMCG & Konversi (1 CTN = 24 PCS)
    INSERT INTO items (id, company_id, sku, barcode, name, base_uom_id, is_perishable, custom_fields)
    VALUES (
        v_item_id, v_company_id, 'MIE-GRG-85', '8998866200012', 
        'Mie Instan Goreng Spesial 85gr', v_uom_pcs_id, TRUE,
        '{"principal": "PT Indofood", "kategori_pajak": "PPN_11"}'::jsonb
    );

    INSERT INTO item_uom_conversions (item_id, uom_id, conversion_factor, barcode, selling_price)
    VALUES (v_item_id, v_uom_ctn_id, 24, '8998866200099', 62000);

    -- 5. Isi Saldo Awal Stok (2 Batch berbeda Expiry & Modal)
    INSERT INTO stock_batches (warehouse_id, item_id, batch_no, expiry_date, qty_on_hand_base, unit_cost_base, created_at)
    VALUES 
        (v_warehouse_id, v_item_id, 'BATCH-A-DEC26', '2026-12-10', 100, 2000, NOW() - INTERVAL '10 days'),
        (v_warehouse_id, v_item_id, 'BATCH-B-FEB27', '2027-02-15', 500, 2100, NOW() - INTERVAL '2 days');

    -- 6. Buat Pelanggan / Outlet Grosir
    INSERT INTO customers (id, company_id, branch_id, code, name, outlet_type, credit_limit, term_of_payment_days)
    VALUES (v_customer_id, v_company_id, v_branch_id, 'OUT-001', 'Toko Grosir Berkah Jaya', 'GROSIR', 50000000, 14);

    -- 7. Buat Dokumen Surat Jalan (DO) Pesanan 10 Karton (240 Pcs)
    INSERT INTO delivery_orders (id, company_id, branch_id, warehouse_id, customer_id, do_number, status)
    VALUES (v_do_id, v_company_id, v_branch_id, v_warehouse_id, v_customer_id, 'DO-2026-001', 'DRAFT');

    INSERT INTO delivery_order_lines (delivery_order_id, item_id, uom_id, qty_ordered)
    VALUES (v_do_id, v_item_id, v_uom_ctn_id, 10); -- Pesan 10 Karton = 240 Pcs

    -- 8. EKSEKUSI STORED PROCEDURE CONFIRM DO (FEFO + AUTO-JOURNALING)
    v_result := confirm_delivery_order_fefo(v_do_id, NULL);
    
    RAISE NOTICE 'HASIL EKSEKUSI: %', v_result;
END $$;

-- ============================================================================
-- VERIFIKASI HASIL DI TABEL (JALANKAN QUERY DI BAWAH UNTUK MELIHAT BUKTINYA)
-- ============================================================================

-- Cek 1: Sisa Stok per Batch (BATCH-A harus 0, BATCH-B harus 360)
SELECT batch_no, expiry_date, qty_on_hand_base AS sisa_pcs, unit_cost_base AS modal_per_pcs
FROM stock_batches
ORDER BY expiry_date ASC;

-- Cek 2: Riwayat Mutasi di Buku Besar Stok (Stock Ledger)
SELECT sl.reference_no, sb.batch_no, sb.expiry_date, sl.qty_out_base, sl.unit_cost_base, sl.total_cost
FROM stock_ledger sl
JOIN stock_batches sb ON sb.id = sl.batch_id
ORDER BY sb.expiry_date ASC;

-- Cek 3: Jurnal Akuntansi Otomatis (Total Debit & Credit harus 494.000)
SELECT je.journal_no, je.entry_date, coa.account_code, coa.account_name, jl.debit, jl.credit, jl.memo
FROM journal_entries je
JOIN journal_lines jl ON jl.journal_entry_id = je.id
JOIN chart_of_accounts coa ON coa.id = jl.account_id;
