ALTER TABLE delivery_orders
ADD COLUMN IF NOT EXISTS sales_order_id UUID REFERENCES sales_orders(id),
ADD COLUMN IF NOT EXISTS sla_deadline TIMESTAMPTZ,
ADD COLUMN IF NOT EXISTS dispatched_at TIMESTAMPTZ,
ADD COLUMN IF NOT EXISTS delivered_at TIMESTAMPTZ,
ADD COLUMN IF NOT EXISTS sla_status VARCHAR(20) DEFAULT 'ON_TRACK';

ALTER TABLE delivery_order_lines
ADD COLUMN IF NOT EXISTS is_promo_bonus BOOLEAN DEFAULT FALSE,
ADD COLUMN IF NOT EXISTS qty_delivered NUMERIC(18, 4) DEFAULT 0,
ADD COLUMN IF NOT EXISTS qty_rejected NUMERIC(18, 4) DEFAULT 0;

ALTER TABLE delivery_orders DROP CONSTRAINT IF EXISTS delivery_orders_status_check;
ALTER TABLE delivery_orders ADD CONSTRAINT delivery_orders_status_check 
    CHECK (status IN ('DRAFT', 'STAGED_LOADING', 'IN_TRANSIT', 'DELIVERED', 'PARTIAL_RETURN', 'CANCELLED'));

CREATE TABLE IF NOT EXISTS loading_sheets (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id),
    branch_id UUID NOT NULL REFERENCES branches(id),
    warehouse_id UUID NOT NULL REFERENCES warehouses(id),
    loading_no VARCHAR(50) NOT NULL,
    loading_date DATE NOT NULL DEFAULT CURRENT_DATE,
    cutoff_time TIME NOT NULL DEFAULT '10:00:00',
    vehicle_plate VARCHAR(20) NOT NULL,
    driver_name VARCHAR(100) NOT NULL,
    helper_name VARCHAR(100),
    route_area VARCHAR(100),
    status VARCHAR(20) NOT NULL DEFAULT 'LOADING' 
        CHECK (status IN ('LOADING', 'IN_TRANSIT', 'CLOSED_EOD')),
    gate_out_at TIMESTAMPTZ,
    gate_in_at TIMESTAMPTZ,
    UNIQUE (company_id, loading_no)
);

CREATE TABLE IF NOT EXISTS loading_sheet_dos (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    loading_sheet_id UUID NOT NULL REFERENCES loading_sheets(id) ON DELETE CASCADE,
    delivery_order_id UUID NOT NULL REFERENCES delivery_orders(id),
    drop_sequence INT DEFAULT 1,
    UNIQUE (delivery_order_id)
);

CREATE OR REPLACE FUNCTION stage_so_to_loading_sheet(
    p_so_id UUID,
    p_loading_sheet_id UUID,
    p_drop_sequence INT DEFAULT 1
) RETURNS JSONB AS $$
DECLARE
    v_so RECORD;
    v_ls RECORD;
    v_do_id UUID := generate_uuid();
    v_do_no VARCHAR(50);
    v_sla_limit TIMESTAMPTZ;
BEGIN
    SELECT * INTO v_so FROM sales_orders WHERE id = p_so_id FOR UPDATE;
    IF NOT FOUND OR v_so.status <> 'CONFIRMED' THEN
        RAISE EXCEPTION 'SO tidak ditemukan atau belum berstatus CONFIRMED.';
    END IF;

    SELECT * INTO v_ls FROM loading_sheets WHERE id = p_loading_sheet_id FOR UPDATE;
    IF NOT FOUND OR v_ls.status <> 'LOADING' THEN
        RAISE EXCEPTION 'Loading Sheet sudah berangkat (IN_TRANSIT) atau ditutup. Buat manifest baru.';
    END IF;

    v_sla_limit := (v_so.so_date + INTERVAL '2 days') + TIME '23:59:59';
    v_do_no := 'DO-' || v_so.so_number;

    INSERT INTO delivery_orders (
        id, company_id, branch_id, warehouse_id, customer_id,
        sales_order_id, do_number, do_date, status, sla_deadline
    ) VALUES (
        v_do_id, v_so.company_id, v_so.branch_id, v_so.warehouse_id, v_so.customer_id,
        v_so.id, v_do_no, CURRENT_DATE, 'STAGED_LOADING', v_sla_limit
    );

    INSERT INTO delivery_order_lines (
        delivery_order_id, item_id, uom_id, qty_ordered, qty_delivered, is_promo_bonus
    )
    SELECT v_do_id, item_id, uom_id, qty, qty, is_promo_bonus
    FROM sales_order_lines
    WHERE sales_order_id = p_so_id;

    INSERT INTO loading_sheet_dos (loading_sheet_id, delivery_order_id, drop_sequence)
    VALUES (p_loading_sheet_id, v_do_id, p_drop_sequence);

    RETURN jsonb_build_object(
        'status', 'STAGED_FOR_LOADING',
        'do_number', v_do_no,
        'loading_no', v_ls.loading_no,
        'sla_deadline', v_sla_limit
    );
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION gate_out_loading_sheet(
    p_loading_sheet_id UUID,
    p_user_id UUID DEFAULT NULL
) RETURNS JSONB AS $$
DECLARE
    v_ls RECORD;
    v_do_rec RECORD;
    v_now TIMESTAMPTZ := NOW();
    v_total_do INT := 0;
    v_total_cogs NUMERIC(18, 2) := 0;
    v_do_res JSONB;
BEGIN
    SELECT * INTO v_ls FROM loading_sheets WHERE id = p_loading_sheet_id FOR UPDATE;
    IF NOT FOUND OR v_ls.status <> 'LOADING' THEN
        RAISE EXCEPTION 'Manifest truk tidak valid atau sudah diberangkatkan.';
    END IF;

    FOR v_do_rec IN
        SELECT lsd.delivery_order_id, d.do_number, d.sla_deadline
        FROM loading_sheet_dos lsd
        JOIN delivery_orders d ON d.id = lsd.delivery_order_id
        WHERE lsd.loading_sheet_id = p_loading_sheet_id
        ORDER BY lsd.drop_sequence ASC
    LOOP
        UPDATE delivery_orders SET status = 'DRAFT' WHERE id = v_do_rec.delivery_order_id;
        
        v_do_res := confirm_delivery_order_fefo(v_do_rec.delivery_order_id, p_user_id);
        v_total_cogs := v_total_cogs + (v_do_res->>'total_cogs_posted')::NUMERIC;
        v_total_do := v_total_do + 1;

        UPDATE delivery_orders
        SET status = 'IN_TRANSIT',
            dispatched_at = v_now,
            sla_status = CASE WHEN v_now > sla_deadline THEN 'BREACHED_H2' ELSE 'ON_TRACK' END
        WHERE id = v_do_rec.delivery_order_id;
    END LOOP;

    UPDATE loading_sheets
    SET status = 'IN_TRANSIT',
        gate_out_at = v_now
    WHERE id = p_loading_sheet_id;

    RETURN jsonb_build_object(
        'status', 'TRUCK_DEPARTED',
        'loading_no', v_ls.loading_no,
        'gate_out_time', v_now,
        'total_dos_dispatched', v_total_do,
        'total_cogs_posted', v_total_cogs
    );
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION close_eod_loading_sheet(
    p_loading_sheet_id UUID
) RETURNS JSONB AS $$
DECLARE
    v_ls RECORD;
    v_now TIMESTAMPTZ := NOW();
    v_on_time_count INT;
    v_late_count INT;
BEGIN
    SELECT * INTO v_ls FROM loading_sheets WHERE id = p_loading_sheet_id FOR UPDATE;
    IF NOT FOUND OR v_ls.status <> 'IN_TRANSIT' THEN
        RAISE EXCEPTION 'Manifest truk belum berangkat (IN_TRANSIT) atau sudah ditutup.';
    END IF;

    UPDATE delivery_orders d
    SET status = 'DELIVERED',
        delivered_at = v_now,
        sla_status = CASE WHEN v_now <= d.sla_deadline THEN 'MET_SLA_H2' ELSE 'LATE_OVER_H2' END
    FROM loading_sheet_dos lsd
    WHERE lsd.delivery_order_id = d.id
      AND lsd.loading_sheet_id = p_loading_sheet_id
      AND d.status = 'IN_TRANSIT';

    UPDATE sales_orders so
    SET status = 'DELIVERED'
    FROM delivery_orders d
    JOIN loading_sheet_dos lsd ON lsd.delivery_order_id = d.id
    WHERE d.sales_order_id = so.id
      AND lsd.loading_sheet_id = p_loading_sheet_id;

    UPDATE loading_sheets
    SET status = 'CLOSED_EOD',
        gate_in_at = v_now
    WHERE id = p_loading_sheet_id;

    SELECT 
        COUNT(*) FILTER (WHERE d.sla_status = 'MET_SLA_H2'),
        COUNT(*) FILTER (WHERE d.sla_status = 'LATE_OVER_H2')
    INTO v_on_time_count, v_late_count
    FROM delivery_orders d
    JOIN loading_sheet_dos lsd ON lsd.delivery_order_id = d.id
    WHERE lsd.loading_sheet_id = p_loading_sheet_id;

    RETURN jsonb_build_object(
        'status', 'CLOSED_EOD',
        'loading_no', v_ls.loading_no,
        'truck_returned_at', v_now,
        'audit_sla_h2_on_time', v_on_time_count,
        'audit_sla_h2_late', v_late_count
    );
END;
$$ LANGUAGE plpgsql;