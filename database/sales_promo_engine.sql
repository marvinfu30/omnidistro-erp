ALTER TABLE company_default_accounts
ADD COLUMN IF NOT EXISTS ar_account_id UUID REFERENCES chart_of_accounts(id),
ADD COLUMN IF NOT EXISTS sales_account_id UUID REFERENCES chart_of_accounts(id),
ADD COLUMN IF NOT EXISTS vat_out_account_id UUID REFERENCES chart_of_accounts(id);

CREATE TABLE IF NOT EXISTS promotion_rules (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
    promo_code VARCHAR(30) NOT NULL,
    promo_name VARCHAR(150) NOT NULL,
    promo_type VARCHAR(20) NOT NULL CHECK (promo_type IN ('TIERED_DISCOUNT', 'BUY_X_GET_Y')),
    target_outlet_type VARCHAR(30),
    trigger_item_id UUID NOT NULL REFERENCES items(id),
    trigger_uom_id UUID NOT NULL REFERENCES uoms(id),
    min_qty NUMERIC(18, 4) NOT NULL CHECK (min_qty > 0),
    disc_pct_1 NUMERIC(5, 2) DEFAULT 0,
    disc_pct_2 NUMERIC(5, 2) DEFAULT 0,
    bonus_item_id UUID REFERENCES items(id),
    bonus_uom_id UUID REFERENCES uoms(id),
    bonus_qty NUMERIC(18, 4) DEFAULT 0,
    is_active BOOLEAN DEFAULT TRUE,
    valid_from DATE NOT NULL DEFAULT CURRENT_DATE,
    valid_to DATE NOT NULL DEFAULT (CURRENT_DATE + INTERVAL '1 year'),
    UNIQUE (company_id, promo_code)
);

CREATE TABLE IF NOT EXISTS sales_orders (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id),
    branch_id UUID NOT NULL REFERENCES branches(id),
    warehouse_id UUID NOT NULL REFERENCES warehouses(id),
    customer_id UUID NOT NULL REFERENCES customers(id),
    so_number VARCHAR(50) NOT NULL,
    so_date DATE NOT NULL DEFAULT CURRENT_DATE,
    status VARCHAR(20) NOT NULL DEFAULT 'DRAFT' 
        CHECK (status IN ('DRAFT', 'CREDIT_HOLD', 'CONFIRMED', 'DELIVERED', 'CANCELLED')),
    hold_reason TEXT,
    subtotal_gross NUMERIC(18, 2) DEFAULT 0,
    total_discount NUMERIC(18, 2) DEFAULT 0,
    tax_rate_pct NUMERIC(5, 2) DEFAULT 11.00,
    tax_amount NUMERIC(18, 2) DEFAULT 0,
    grand_total NUMERIC(18, 2) DEFAULT 0,
    confirmed_at TIMESTAMPTZ,
    UNIQUE (company_id, so_number)
);

CREATE TABLE IF NOT EXISTS sales_order_lines (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    sales_order_id UUID NOT NULL REFERENCES sales_orders(id) ON DELETE CASCADE,
    item_id UUID NOT NULL REFERENCES items(id),
    uom_id UUID NOT NULL REFERENCES uoms(id),
    qty NUMERIC(18, 4) NOT NULL CHECK (qty > 0),
    unit_price NUMERIC(18, 2) NOT NULL DEFAULT 0,
    disc_pct_1 NUMERIC(5, 2) DEFAULT 0,
    disc_pct_2 NUMERIC(5, 2) DEFAULT 0,
    discount_amount NUMERIC(18, 2) DEFAULT 0,
    line_total NUMERIC(18, 2) DEFAULT 0,
    is_promo_bonus BOOLEAN DEFAULT FALSE,
    applied_promo_code VARCHAR(30)
);

CREATE OR REPLACE FUNCTION process_sales_order(
    p_so_id UUID,
    p_bypass_credit_hold BOOLEAN DEFAULT FALSE
) RETURNS JSONB AS $$
DECLARE
    v_so RECORD;
    v_cust RECORD;
    v_line RECORD;
    v_promo RECORD;
    v_accounts RECORD;
    v_gross NUMERIC(18, 2);
    v_disc_1_amt NUMERIC(18, 2);
    v_disc_2_amt NUMERIC(18, 2);
    v_total_line_disc NUMERIC(18, 2);
    v_sum_gross NUMERIC(18, 2) := 0;
    v_sum_disc NUMERIC(18, 2) := 0;
    v_dpp NUMERIC(18, 2) := 0;
    v_tax NUMERIC(18, 2) := 0;
    v_grand_total NUMERIC(18, 2) := 0;
    v_bonus_multiplier INT;
    v_journal_id UUID;
    v_journal_no VARCHAR(50);
BEGIN
    SELECT * INTO v_so FROM sales_orders WHERE id = p_so_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Sales Order ID % tidak ditemukan.', p_so_id;
    END IF;

    IF v_so.status NOT IN ('DRAFT', 'CREDIT_HOLD') THEN
        RAISE EXCEPTION 'Sales Order % sudah berstatus %.', v_so.so_number, v_so.status;
    END IF;

    SELECT * INTO v_cust FROM customers WHERE id = v_so.customer_id FOR UPDATE;
    DELETE FROM sales_order_lines WHERE sales_order_id = p_so_id AND is_promo_bonus = TRUE;

    FOR v_line IN
        SELECT * FROM sales_order_lines
        WHERE sales_order_id = p_so_id AND is_promo_bonus = FALSE
    LOOP
        v_gross := ROUND(v_line.qty * v_line.unit_price, 2);
        v_disc_1_amt := 0;
        v_disc_2_amt := 0;

        SELECT * INTO v_promo
        FROM promotion_rules
        WHERE company_id = v_so.company_id
          AND trigger_item_id = v_line.item_id
          AND trigger_uom_id = v_line.uom_id
          AND min_qty <= v_line.qty
          AND is_active = TRUE
          AND v_so.so_date BETWEEN valid_from AND valid_to
          AND (target_outlet_type IS NULL OR target_outlet_type = v_cust.outlet_type)
        ORDER BY min_qty DESC
        LIMIT 1;

        IF FOUND THEN
            IF v_promo.promo_type = 'TIERED_DISCOUNT' THEN
                v_disc_1_amt := ROUND(v_gross * (v_promo.disc_pct_1 / 100.0), 2);
                v_disc_2_amt := ROUND((v_gross - v_disc_1_amt) * (v_promo.disc_pct_2 / 100.0), 2);
                v_total_line_disc := v_disc_1_amt + v_disc_2_amt;

                UPDATE sales_order_lines
                SET disc_pct_1 = v_promo.disc_pct_1,
                    disc_pct_2 = v_promo.disc_pct_2,
                    discount_amount = v_total_line_disc,
                    line_total = v_gross - v_total_line_disc,
                    applied_promo_code = v_promo.promo_code
                WHERE id = v_line.id;

            ELSIF v_promo.promo_type = 'BUY_X_GET_Y' THEN
                v_bonus_multiplier := FLOOR(v_line.qty / v_promo.min_qty)::INT;
                v_total_line_disc := 0;

                UPDATE sales_order_lines
                SET discount_amount = 0,
                    line_total = v_gross,
                    applied_promo_code = v_promo.promo_code
                WHERE id = v_line.id;

                INSERT INTO sales_order_lines (
                    sales_order_id, item_id, uom_id, qty, unit_price,
                    discount_amount, line_total, is_promo_bonus, applied_promo_code
                ) VALUES (
                    p_so_id, v_promo.bonus_item_id, v_promo.bonus_uom_id,
                    (v_bonus_multiplier * v_promo.bonus_qty), 0,
                    0, 0, TRUE, v_promo.promo_code
                );
            END IF;
        ELSE
            v_total_line_disc := 0;
            UPDATE sales_order_lines
            SET discount_amount = 0, line_total = v_gross
            WHERE id = v_line.id;
        END IF;

        v_sum_gross := v_sum_gross + v_gross;
        v_sum_disc := v_sum_disc + v_total_line_disc;
    END LOOP;

    v_dpp := v_sum_gross - v_sum_disc;
    v_tax := ROUND(v_dpp * (v_so.tax_rate_pct / 100.0), 2);
    v_grand_total := v_dpp + v_tax;

    IF NOT p_bypass_credit_hold THEN
        IF v_cust.is_credit_hold OR (v_cust.current_ar_balance + v_grand_total > v_cust.credit_limit) THEN
            UPDATE sales_orders
            SET status = 'CREDIT_HOLD',
                hold_reason = FORMAT('Melewati Credit Limit! Saldo Piutang: %s + Order: %s > Limit: %s', 
                                     v_cust.current_ar_balance, v_grand_total, v_cust.credit_limit),
                subtotal_gross = v_sum_gross,
                total_discount = v_sum_disc,
                tax_amount = v_tax,
                grand_total = v_grand_total
            WHERE id = p_so_id;

            RETURN jsonb_build_object(
                'status', 'CREDIT_HOLD',
                'so_number', v_so.so_number,
                'grand_total', v_grand_total,
                'credit_limit', v_cust.credit_limit,
                'message', 'Pesanan ditahan otomatis (Credit Hold). Butuh approval Manajer.'
            );
        END IF;
    END IF;

    SELECT * INTO v_accounts FROM company_default_accounts WHERE company_id = v_so.company_id;
    IF v_accounts.ar_account_id IS NULL OR v_accounts.sales_account_id IS NULL THEN
        RAISE EXCEPTION 'Akun default Piutang/Penjualan/PPN belum diatur untuk company %.', v_so.company_id;
    END IF;

    UPDATE customers
    SET current_ar_balance = current_ar_balance + v_grand_total
    WHERE id = v_cust.id;

    UPDATE sales_orders
    SET status = 'CONFIRMED',
        hold_reason = NULL,
        subtotal_gross = v_sum_gross,
        total_discount = v_sum_disc,
        tax_amount = v_tax,
        grand_total = v_grand_total,
        confirmed_at = NOW()
    WHERE id = p_so_id;

    v_journal_id := generate_uuid();
    v_journal_no := 'JRN-SO-' || v_so.so_number;

    INSERT INTO journal_entries (
        id, company_id, branch_id, journal_no, entry_date,
        source_module, source_document_id, source_document_no, description, status
    ) VALUES (
        v_journal_id, v_so.company_id, v_so.branch_id, v_journal_no, v_so.so_date,
        'SALES', v_so.id, v_so.so_number,
        'Auto-Journal Faktur Penjualan ' || v_so.so_number || ' - ' || v_cust.name, 'POSTED'
    );

    INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit, memo)
    VALUES (v_journal_id, v_accounts.ar_account_id, v_grand_total, 0, 'Piutang ' || v_cust.name);

    INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit, memo)
    VALUES (v_journal_id, v_accounts.sales_account_id, 0, v_dpp, 'Penjualan Bersih ' || v_so.so_number);

    IF v_tax > 0 AND v_accounts.vat_out_account_id IS NOT NULL THEN
        INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit, memo)
        VALUES (v_journal_id, v_accounts.vat_out_account_id, 0, v_tax, 'PPN Keluaran 11% ' || v_so.so_number);
    END IF;

    RETURN jsonb_build_object(
        'status', 'CONFIRMED',
        'so_number', v_so.so_number,
        'journal_no', v_journal_no,
        'gross_amount', v_sum_gross,
        'discount_amount', v_sum_disc,
        'tax_amount', v_tax,
        'grand_total', v_grand_total
    );
END;
$$ LANGUAGE plpgsql;
