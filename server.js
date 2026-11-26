const express = require('express');
const { Pool } = require('pg');
const cors = require('cors');
const path = require('path');

const app = express();
app.use(cors());
app.use(express.json());
app.use(express.static(path.join(__dirname, 'public')));

// Koneksi ke PostgreSQL lokal Anda
const pool = new Pool({
    user: 'postgres',
    host: 'localhost',
    database: 'omnidistro_trial',
    password: 'admin123',
    port: 5432,
});

// API 1: Ambil Master Data (Toko, Produk Multi-UOM, Manifest Truk)
app.get('/api/bootstrap', async (req, res) => {
    try {
        const companyRes = await pool.query("SELECT id, name FROM companies LIMIT 1");
        const company = companyRes.rows[0];

        const customers = await pool.query(
            "SELECT id, code, name, outlet_type, credit_limit, current_ar_balance FROM customers ORDER BY code"
        );

        const items = await pool.query(`
            SELECT i.id, i.sku, i.name, u.id AS ctn_uom_id, u.code AS uom_code, 
                   c.conversion_factor, c.selling_price
            FROM items i
            JOIN item_uom_conversions c ON c.item_id = i.id
            JOIN uoms u ON u.id = c.uom_id
            ORDER BY i.sku
        `);

        const loadingSheets = await pool.query(`
            SELECT ls.id, ls.loading_no, ls.vehicle_plate, ls.driver_name, ls.status, 
                   ls.gate_out_at, ls.gate_in_at, COUNT(lsd.id)::int AS total_do
            FROM loading_sheets ls
            LEFT JOIN loading_sheet_dos lsd ON lsd.loading_sheet_id = ls.id
            GROUP BY ls.id
            ORDER BY ls.loading_no DESC
        `);

        res.json({
            company,
            customers: customers.rows,
            items: items.rows,
            loadingSheets: loadingSheets.rows
        });
    } catch (err) {
        res.status(500).json({ error: err.message });
    }
});

// API 2: Buat Sales Order + Jalankan Promo Engine & Credit-Hold Guard + Masukkan ke Loading Sheet
app.post('/api/orders', async (req, res) => {
    const client = await pool.connect();
    try {
        const { customer_id, lines, bypass_credit_hold } = req.body;
        await client.query('BEGIN');

        const comp = await client.query("SELECT id FROM companies LIMIT 1");
        const branch = await client.query("SELECT id FROM branches LIMIT 1");
        const wh = await client.query("SELECT id FROM warehouses WHERE warehouse_type = 'MAIN' LIMIT 1");

        const soNumber = 'SO-' + Date.now().toString().slice(-6);
        const soInsert = await client.query(`
            INSERT INTO sales_orders (company_id, branch_id, warehouse_id, customer_id, so_number)
            VALUES ($1, $2, $3, $4, $5) RETURNING id
        `, [comp.rows[0].id, branch.rows[0].id, wh.rows[0].id, customer_id, soNumber]);
        const soId = soInsert.rows[0].id;

        for (const line of lines) {
            await client.query(`
                INSERT INTO sales_order_lines (sales_order_id, item_id, uom_id, qty, unit_price)
                VALUES ($1, $2, $3, $4, $5)
            `, [soId, line.item_id, line.uom_id, line.qty, line.unit_price]);
        }

        // Jalankan Promo Engine & Credit-Hold
        const procRes = await client.query(
            "SELECT process_sales_order($1, $2) AS result",
            [soId, Boolean(bypass_credit_hold)]
        );
        const result = procRes.rows[0].result;

        // Jika CONFIRMED, otomatis masukkan ke Manifest Muat Truk aktif (LOADING)
        if (result.status === 'CONFIRMED') {
            let lsRes = await client.query("SELECT id FROM loading_sheets WHERE status = 'LOADING' LIMIT 1");
            let lsId;
            if (lsRes.rows.length === 0) {
                const newLs = await client.query(`
                    INSERT INTO loading_sheets (company_id, branch_id, warehouse_id, loading_no, vehicle_plate, driver_name, route_area)
                    VALUES ($1, $2, $3, $4, 'BK 9921 AB', 'Andi Saputra', 'Rute Harian') RETURNING id
                `, [comp.rows[0].id, branch.rows[0].id, wh.rows[0].id, 'LS-' + Date.now().toString().slice(-5)]);
                lsId = newLs.rows[0].id;
            } else {
                lsId = lsRes.rows[0].id;
            }
            await client.query("SELECT stage_so_to_loading_sheet($1, $2, 1)", [soId, lsId]);
        }

        await client.query('COMMIT');
        res.json({ so_id: soId, ...result });
    } catch (err) {
        await client.query('ROLLBACK');
        res.status(400).json({ error: err.message });
    } finally {
        client.release();
    }
});

// API 3: Approve Credit Hold oleh Manajer
app.post('/api/orders/:id/approve-hold', async (req, res) => {
    const client = await pool.connect();
    try {
        await client.query('BEGIN');
        const soId = req.params.id;
        const procRes = await client.query("SELECT process_sales_order($1, TRUE) AS result", [soId]);
        const result = procRes.rows[0].result;

        if (result.status === 'CONFIRMED') {
            let lsRes = await client.query("SELECT id FROM loading_sheets WHERE status = 'LOADING' LIMIT 1");
            let lsId;
            if (lsRes.rows.length === 0) {
                const comp = await client.query("SELECT id FROM companies LIMIT 1");
                const branch = await client.query("SELECT id FROM branches LIMIT 1");
                const wh = await client.query("SELECT id FROM warehouses WHERE warehouse_type = 'MAIN' LIMIT 1");
                const newLs = await client.query(`
                    INSERT INTO loading_sheets (company_id, branch_id, warehouse_id, loading_no, vehicle_plate, driver_name, route_area)
                    VALUES ($1, $2, $3, $4, 'BK 9921 AB', 'Andi Saputra', 'Rute Harian') RETURNING id
                `, [comp.rows[0].id, branch.rows[0].id, wh.rows[0].id, 'LS-' + Date.now().toString().slice(-5)]);
                lsId = newLs.rows[0].id;
            } else {
                lsId = lsRes.rows[0].id;
            }
            await client.query("SELECT stage_so_to_loading_sheet($1, $2, 1)", [soId, lsId]);
        }

        await client.query('COMMIT');
        res.json(result);
    } catch (err) {
        await client.query('ROLLBACK');
        res.status(400).json({ error: err.message });
    } finally {
        client.release();
    }
});

// API 4: Gate-Out Truk Jam 10.00 Pagi (Potong Stok FEFO + Jurnal HPP)
app.post('/api/loading-sheets/:id/gate-out', async (req, res) => {
    try {
        const result = await pool.query("SELECT gate_out_loading_sheet($1, NULL) AS data", [req.params.id]);
        res.json(result.rows[0].data);
    } catch (err) {
        res.status(400).json({ error: err.message });
    }
});

// API 5: Truk Pulang Sore / Malam (Close EOD & Audit SLA H+2)
app.post('/api/loading-sheets/:id/close-eod', async (req, res) => {
    try {
        const result = await pool.query("SELECT close_eod_loading_sheet($1) AS data", [req.params.id]);
        res.json(result.rows[0].data);
    } catch (err) {
        res.status(400).json({ error: err.message });
    }
});

// API 6: Laporan Audit SLA H+2, Stok FEFO, & Jurnal Akuntansi
app.get('/api/audit-reports', async (req, res) => {
    try {
        const sla = await pool.query(`
            SELECT d.do_number, c.name AS customer_name, so.so_date, d.sla_deadline, 
                   d.dispatched_at, d.delivered_at, d.status, d.sla_status
            FROM delivery_orders d
            LEFT JOIN sales_orders so ON so.id = d.sales_order_id
            LEFT JOIN customers c ON c.id = d.customer_id
            ORDER BY d.do_date DESC, d.do_number DESC LIMIT 20
        `);

        const stocks = await pool.query(`
            SELECT i.sku, i.name, sb.batch_no, sb.expiry_date, sb.qty_on_hand_base, sb.unit_cost_base
            FROM stock_batches sb
            JOIN items i ON i.id = sb.item_id
            ORDER BY i.sku, sb.expiry_date ASC
        `);

        const journals = await pool.query(`
            SELECT je.journal_no, je.source_module, coa.account_code, coa.account_name, jl.debit, jl.credit
            FROM journal_entries je
            JOIN journal_lines jl ON jl.journal_entry_id = je.id
            JOIN chart_of_accounts coa ON coa.id = jl.account_id
            ORDER BY je.created_at DESC, je.journal_no, jl.debit DESC LIMIT 30
        `);

        res.json({ sla: sla.rows, stocks: stocks.rows, journals: journals.rows });
    } catch (err) {
        res.status(500).json({ error: err.message });
    }
});

const PORT = 3000;
app.listen(PORT, '0.0.0.0', () => {
    console.log(`====================================================`);
    console.log(`OMNIDISTRO ERP SERVER AKTIF DI: http://localhost:${PORT}`);
    console.log(`====================================================`);
});