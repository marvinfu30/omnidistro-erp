-- ============================================================================
-- OMNIDISTRO ERP - STRICT FEFO ALLOCATION & AUTO-JOURNALING ENGINE
-- Menangani: Konversi Multi-UOM, Pemecahan Batch FEFO Otomatis, Row-Level Lock,
--            Pencatatan Stock Ledger, dan Jurnal HPP vs Persediaan (Double-Entry)
-- ============================================================================

-- 1. TABEL PENDUKUNG SURAT JALAN (DELIVERY ORDERS) & AKUN DEFAULT
CREATE TABLE IF NOT EXISTS company_default_accounts (
    company_id UUID PRIMARY KEY REFERENCES companies(id) ON DELETE CASCADE,
    inventory_account_id UUID NOT NULL REFERENCES chart_of_accounts(id), -- Akun Persediaan (Asset)
    cogs_account_id UUID NOT NULL REFERENCES chart_of_accounts(id)       -- Akun HPP / COGS (Expense)
);

CREATE TABLE IF NOT EXISTS delivery_orders (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id),
    branch_id UUID NOT NULL REFERENCES branches(id),
    warehouse_id UUID NOT NULL REFERENCES warehouses(id),
    customer_id UUID NOT NULL REFERENCES customers(id),
    do_number VARCHAR(50) NOT NULL,
    do_date DATE NOT NULL DEFAULT CURRENT_DATE,
    status VARCHAR(20) NOT NULL DEFAULT 'DRAFT' CHECK (status IN ('DRAFT', 'CONFIRMED', 'CANCELLED')),
    confirmed_at TIMESTAMPTZ,
    confirmed_by UUID,
    UNIQUE (company_id, do_number)
);

CREATE TABLE IF NOT EXISTS delivery_order_lines (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    delivery_order_id UUID NOT NULL REFERENCES delivery_orders(id) ON DELETE CASCADE,
    item_id UUID NOT NULL REFERENCES items(id),
    uom_id UUID NOT NULL REFERENCES uoms(id), -- Satuan transaksi (misal: CTN, BOX, atau PCS)
    qty_ordered NUMERIC(18, 4) NOT NULL CHECK (qty_ordered > 0)
);

-- ============================================================================
-- 2. STORED PROCEDURE UTAMA: CONFIRM DELIVERY ORDER (FEFO + AUTO-JOURNALING)
-- ============================================================================

CREATE OR REPLACE FUNCTION confirm_delivery_order_fefo(
    p_do_id UUID,
    p_user_id UUID DEFAULT NULL
) RETURNS JSONB AS $$
DECLARE
    v_do RECORD;
    v_line RECORD;
    v_batch RECORD;
    v_accounts RECORD;
    v_conv_factor NUMERIC(18, 4);
    v_needed_base_qty NUMERIC(18, 4);
    v_deduct_qty NUMERIC(18, 4);
    v_line_cost NUMERIC(18, 2);
    v_total_cogs NUMERIC(18, 2) := 0;
    v_journal_id UUID;
    v_journal_no VARCHAR(50);
    v_sku_code VARCHAR(50);
BEGIN
    -- A. Kunci Dokumen Surat Jalan (Row-Level Lock) untuk mencegah double-confirm
    SELECT * INTO v_do
    FROM delivery_orders
    WHERE id = p_do_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Delivery Order dengan ID % tidak ditemukan.', p_do_id;
    END IF;

    IF v_do.status <> 'DRAFT' THEN
        RAISE EXCEPTION 'Delivery Order % tidak dapat dikonfirmasi karena berstatus %.', v_do.do_number, v_do.status;
    END IF;

    -- B. Ambil Mapping Akun Akuntansi Default (Persediaan & HPP)
    SELECT * INTO v_accounts
    FROM company_default_accounts
    WHERE company_id = v_do.company_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Konfigurasi akun default (Persediaan & HPP) untuk company % belum diatur.', v_do.company_id;
    END IF;

    -- C. Loop Setiap Baris Barang di Surat Jalan
    FOR v_line IN
        SELECT dol.*, i.sku, i.base_uom_id
        FROM delivery_order_lines dol
        JOIN items i ON i.id = dol.item_id
        WHERE dol.delivery_order_id = p_do_id
    LOOP
        v_sku_code := v_line.sku;

        -- C.1 Konversi Satuan Transaksi ke Satuan Terkecil (Base UOM)
        IF v_line.uom_id = v_line.base_uom_id THEN
            v_conv_factor := 1;
        ELSE
            SELECT conversion_factor INTO v_conv_factor
            FROM item_uom_conversions
            WHERE item_id = v_line.item_id AND uom_id = v_line.uom_id;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Konversi UOM tidak ditemukan untuk SKU %.', v_sku_code;
            END IF;
        END IF;

        v_needed_base_qty := v_line.qty_ordered * v_conv_factor;

        -- C.2 Alokasi Strict FEFO (Urutkan berdasarkan Expiry Date terdekat, lalu waktu masuk)
        -- Gunakan FOR UPDATE SKIP LOCKED atau FOR UPDATE untuk mencegah race condition stok
        FOR v_batch IN
            SELECT id, batch_no, expiry_date, qty_on_hand_base, unit_cost_base
            FROM stock_batches
            WHERE warehouse_id = v_do.warehouse_id
              AND item_id = v_line.item_id
              AND qty_on_hand_base > 0
            ORDER BY expiry_date ASC, created_at ASC
            FOR UPDATE
        LOOP
            EXIT WHEN v_needed_base_qty <= 0;

            -- Tentukan jumlah yang diambil dari batch ini (pecah batch otomatis jika perlu)
            IF v_batch.qty_on_hand_base >= v_needed_base_qty THEN
                v_deduct_qty := v_needed_base_qty;
            ELSE
                v_deduct_qty := v_batch.qty_on_hand_base;
            END IF;

            -- Hitung nilai HPP dari batch spesifik ini
            v_line_cost := ROUND(v_deduct_qty * v_batch.unit_cost_base, 2);
            v_total_cogs := v_total_cogs + v_line_cost;

            -- Kurangi saldo di tabel stock_batches
            UPDATE stock_batches
            SET qty_on_hand_base = qty_on_hand_base - v_deduct_qty
            WHERE id = v_batch.id;

            -- Catat mutasi ke Buku Besar Stok (Immutable Stock Ledger)
            INSERT INTO stock_ledger (
                company_id, warehouse_id, item_id, batch_id,
                reference_type, reference_id, reference_no,
                qty_in_base, qty_out_base, unit_cost_base, total_cost,
                transaction_date, created_by
            ) VALUES (
                v_do.company_id, v_do.warehouse_id, v_line.item_id, v_batch.id,
                'DELIVERY_ORDER', v_do.id, v_do.do_number,
                0, v_deduct_qty, v_batch.unit_cost_base, v_line_cost,
                NOW(), p_user_id
            );

            v_needed_base_qty := v_needed_base_qty - v_deduct_qty;
        END LOOP;

        -- C.3 Validasi Jika Total Stok di Semua Batch Tidak Mencukupi
        IF v_needed_base_qty > 0 THEN
            RAISE EXCEPTION 'Stok tidak mencukupi untuk SKU %! Kekurangan: % base unit.', 
                v_sku_code, v_needed_base_qty;
        END IF;
    END LOOP;

    -- D. AUTO-JOURNALING: Buat Jurnal HPP (Debit) vs Persediaan (Credit)
    IF v_total_cogs > 0 THEN
        v_journal_id := generate_uuid();
        v_journal_no := 'JRN-DO-' || v_do.do_number;

        INSERT INTO journal_entries (
            id, company_id, branch_id, journal_no, entry_date,
            source_module, source_document_id, source_document_no,
            description, status
        ) VALUES (
            v_journal_id, v_do.company_id, v_do.branch_id, v_journal_no, v_do.do_date,
            'INVENTORY', v_do.id, v_do.do_number,
            'Auto-Journal Pengeluaran Barang Surat Jalan ' || v_do.do_number, 'POSTED'
        );

        -- Baris 1: Debit Harga Pokok Penjualan (COGS / HPP)
        INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit, memo)
        VALUES (
            v_journal_id, v_accounts.cogs_account_id, v_total_cogs, 0,
            'HPP Pengiriman ' || v_do.do_number
        );

        -- Baris 2: Credit Persediaan Barang Dagang (Inventory Asset)
        INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit, memo)
        VALUES (
            v_journal_id, v_accounts.inventory_account_id, 0, v_total_cogs,
            'Pengurangan Persediaan ' || v_do.do_number
        );
    END IF;

    -- E. Update Status Surat Jalan menjadi CONFIRMED
    UPDATE delivery_orders
    SET status = 'CONFIRMED',
        confirmed_at = NOW(),
        confirmed_by = p_user_id
    WHERE id = p_do_id;

    -- Kembalikan ringkasan hasil eksekusi ke aplikasi
    RETURN jsonb_build_object(
        'status', 'SUCCESS',
        'do_number', v_do.do_number,
        'journal_no', v_journal_no,
        'total_cogs_posted', v_total_cogs
    );
END;
$$ LANGUAGE plpgsql;
