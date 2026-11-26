-- ============================================================================
-- OMNIDISTRO ERP - CORE DATABASE SCHEMA (POSTGRESQL 15+)
-- Fitur: Multi-Tenant/Branch, Multi-UOM, Strict FEFO Ledger, Auto-Journaling,
--        Dynamic Custom Fields (JSONB), & Offline-First UUIDv7 Ready
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- Fungsi helper untuk generate UUID (gunakan UUIDv7 dari layer aplikasi saat offline sync)
CREATE OR REPLACE FUNCTION generate_uuid() RETURNS UUID AS $$
BEGIN
    RETURN gen_random_uuid();
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- 1. CORE TENANT, CABANG & GUDANG (MULTI-COMPANY & MULTI-WAREHOUSE)
-- ============================================================================

CREATE TABLE companies (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    code VARCHAR(20) UNIQUE NOT NULL,
    name VARCHAR(150) NOT NULL,
    tax_id VARCHAR(30), -- NPWP
    base_currency VARCHAR(3) DEFAULT 'IDR',
    custom_fields JSONB DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE TABLE branches (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
    code VARCHAR(20) NOT NULL,
    name VARCHAR(150) NOT NULL,
    address TEXT,
    custom_fields JSONB DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (company_id, code)
);

CREATE TABLE warehouses (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    branch_id UUID NOT NULL REFERENCES branches(id) ON DELETE CASCADE,
    code VARCHAR(20) NOT NULL,
    name VARCHAR(150) NOT NULL,
    -- Tipe: MAIN (Gudang Utama), BAD_STOCK (Barang Rusak/Expired), VAN (Stok Mobil Canvasser)
    warehouse_type VARCHAR(20) NOT NULL CHECK (warehouse_type IN ('MAIN', 'BAD_STOCK', 'VAN')),
    is_active BOOLEAN DEFAULT TRUE,
    custom_fields JSONB DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (branch_id, code)
);

-- ============================================================================
-- 2. MASTER DATA PRODUK & MULTI-UOM (SATUAN BERTINGKAT FMCG)
-- ============================================================================

CREATE TABLE uoms (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
    code VARCHAR(20) NOT NULL, -- Contoh: PCS, BOX, CTN, PLT
    name VARCHAR(50) NOT NULL,
    UNIQUE (company_id, code)
);

CREATE TABLE items (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
    sku VARCHAR(50) NOT NULL,
    barcode VARCHAR(100),
    name VARCHAR(200) NOT NULL,
    base_uom_id UUID NOT NULL REFERENCES uoms(id), -- Satuan terkecil (misal: PCS)
    is_perishable BOOLEAN DEFAULT TRUE, -- Wajib mencatat batch & expiry date
    min_stock_base_qty NUMERIC(18, 4) DEFAULT 0,
    standard_cost NUMERIC(18, 4) DEFAULT 0,
    is_active BOOLEAN DEFAULT TRUE,
    custom_fields JSONB DEFAULT '{}'::jsonb, -- Kolom dinamis ala Xerpium
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (company_id, sku)
);

-- Konversi Multi-UOM (Misal: 1 CTN = 24 PCS, 1 BOX = 6 PCS)
CREATE TABLE item_uom_conversions (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    item_id UUID NOT NULL REFERENCES items(id) ON DELETE CASCADE,
    uom_id UUID NOT NULL REFERENCES uoms(id),
    conversion_factor NUMERIC(18, 4) NOT NULL CHECK (conversion_factor > 0),
    barcode VARCHAR(100), -- Barcode khusus per karton/box
    selling_price NUMERIC(18, 4) DEFAULT 0,
    UNIQUE (item_id, uom_id)
);

-- ============================================================================
-- 3. MASTER PELANGGAN / OUTLET & CREDIT LIMIT CONTROL
-- ============================================================================

CREATE TABLE customers (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
    branch_id UUID NOT NULL REFERENCES branches(id),
    code VARCHAR(30) NOT NULL,
    name VARCHAR(150) NOT NULL,
    outlet_type VARCHAR(30) DEFAULT 'RETAIL', -- GROSIR, SEMI_GROSIR, RETAIL, MODERN_TRADE
    credit_limit NUMERIC(18, 2) DEFAULT 0,
    current_ar_balance NUMERIC(18, 2) DEFAULT 0, -- Saldo piutang berjalan
    term_of_payment_days INT DEFAULT 0, -- 0 = Tunai/COD
    is_credit_hold BOOLEAN DEFAULT FALSE,
    custom_fields JSONB DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (company_id, code)
);

-- ============================================================================
-- 4. INVENTORY & STRICT FEFO LEDGER (SINGLE SOURCE OF TRUTH)
-- ============================================================================

-- Tabel Saldo Stok per Batch & Expiry (Untuk alokasi FEFO cepat & row-level locking)
CREATE TABLE stock_batches (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    warehouse_id UUID NOT NULL REFERENCES warehouses(id),
    item_id UUID NOT NULL REFERENCES items(id),
    batch_no VARCHAR(50) NOT NULL,
    expiry_date DATE NOT NULL,
    qty_on_hand_base NUMERIC(18, 4) NOT NULL DEFAULT 0 CHECK (qty_on_hand_base >= 0),
    unit_cost_base NUMERIC(18, 4) NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (warehouse_id, item_id, batch_no, expiry_date)
);

-- Indeks krusial untuk performa Strict FEFO (Expiry terdekat keluar duluan)
CREATE INDEX idx_stock_batches_fefo 
ON stock_batches (warehouse_id, item_id, expiry_date ASC, created_at ASC) 
WHERE qty_on_hand_base > 0;

-- Buku Besar Mutasi Stok (Immutable / Append-Only)
CREATE TABLE stock_ledger (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id),
    warehouse_id UUID NOT NULL REFERENCES warehouses(id),
    item_id UUID NOT NULL REFERENCES items(id),
    batch_id UUID NOT NULL REFERENCES stock_batches(id),
    reference_type VARCHAR(30) NOT NULL, -- GRN, DELIVERY_ORDER, SALES_RETURN, TRANSFER, ADJUSTMENT
    reference_id UUID NOT NULL,
    reference_no VARCHAR(50) NOT NULL,
    qty_in_base NUMERIC(18, 4) DEFAULT 0,
    qty_out_base NUMERIC(18, 4) DEFAULT 0,
    unit_cost_base NUMERIC(18, 4) NOT NULL,
    total_cost NUMERIC(18, 2) NOT NULL,
    transaction_date TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    created_by UUID
);

-- ============================================================================
-- 5. ACCOUNTING & REAL-TIME AUTO-JOURNALING ENGINE
-- ============================================================================

CREATE TABLE chart_of_accounts (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
    account_code VARCHAR(20) NOT NULL,
    account_name VARCHAR(150) NOT NULL,
    -- ASSET, LIABILITY, EQUITY, REVENUE, COGS, EXPENSE
    account_type VARCHAR(20) NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    UNIQUE (company_id, account_code)
);

CREATE TABLE journal_entries (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    company_id UUID NOT NULL REFERENCES companies(id),
    branch_id UUID NOT NULL REFERENCES branches(id),
    journal_no VARCHAR(50) NOT NULL,
    entry_date DATE NOT NULL,
    source_module VARCHAR(30) NOT NULL, -- SALES, PURCHASING, INVENTORY, CASH_BANK
    source_document_id UUID NOT NULL,
    source_document_no VARCHAR(50) NOT NULL,
    description TEXT,
    status VARCHAR(20) DEFAULT 'POSTED' CHECK (status IN ('DRAFT', 'POSTED', 'VOID')),
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (company_id, journal_no)
);

CREATE TABLE journal_lines (
    id UUID PRIMARY KEY DEFAULT generate_uuid(),
    journal_entry_id UUID NOT NULL REFERENCES journal_entries(id) ON DELETE CASCADE,
    account_id UUID NOT NULL REFERENCES chart_of_accounts(id),
    debit NUMERIC(18, 2) NOT NULL DEFAULT 0 CHECK (debit >= 0),
    credit NUMERIC(18, 2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
    memo VARCHAR(255),
    CHECK (debit > 0 OR credit > 0)
);

-- Trigger Validasi Otomatis: Memastikan Debit == Credit sebelum jurnal disimpan
CREATE OR REPLACE FUNCTION validate_journal_balance() RETURNS TRIGGER AS $$
DECLARE
    total_debit NUMERIC(18, 2);
    total_credit NUMERIC(18, 2);
BEGIN
    SELECT COALESCE(SUM(debit), 0), COALESCE(SUM(credit), 0)
    INTO total_debit, total_credit
    FROM journal_lines
    WHERE journal_entry_id = NEW.id;

    IF total_debit <> total_credit THEN
        RAISE EXCEPTION 'Journal Entry % tidak seimbang! Total Debit: %, Total Credit: %', 
            NEW.journal_no, total_debit, total_credit;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE CONSTRAINT TRIGGER trg_check_journal_balance
AFTER INSERT OR UPDATE ON journal_entries
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION validate_journal_balance();
