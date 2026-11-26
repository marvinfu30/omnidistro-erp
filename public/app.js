var LAPTOP_IP = "192.168.2.102";
var isNative = (typeof window.Capacitor !== "undefined") || (window.location.port === "" && window.location.hostname === "localhost");
var API_BASE = isNative ? ("http://" + LAPTOP_IP + ":3000") : "";
var isOnline = false;
var masterData = { customers: [], items: [], loadingSheets: [] };
var lastHoldSoId = null;

function setBadge(ok) {
    isOnline = ok;
    var el = document.getElementById("netStatus");
    el.textContent = ok ? "ONLINE" : "OFFLINE MODE";
    el.className = ok ? "badge online" : "badge offline";
}

function switchTab(name, el) {
    document.querySelectorAll(".tab-pane").forEach(function(p) { p.classList.remove("active"); });
    document.querySelectorAll(".nav-item").forEach(function(n) { n.classList.remove("active"); });
    document.getElementById("tab-" + name).classList.add("active");
    el.classList.add("active");
    if (name === "audit" || name === "journal") loadAuditReports();
    if (name === "warehouse") loadBootstrap();
}

async function loadBootstrap() {
    try {
        var res = await fetch(API_BASE + "/api/bootstrap");
        if (!res.ok) throw new Error("Err");
        masterData = await res.json();
        localStorage.setItem("omnidistro_master", JSON.stringify(masterData));
        setBadge(true);
    } catch (e) {
        setBadge(false);
        var c = localStorage.getItem("omnidistro_master");
        if (c) masterData = JSON.parse(c);
        document.getElementById("compName").textContent = "Offline (" + (API_BASE || "localhost:3000") + ")";
    }
    renderMaster();
}

function renderMaster() {
    if (masterData.company && masterData.company[0] && isOnline) {
        document.getElementById("compName").textContent = masterData.company[0].name;
    }
    document.getElementById("selCustomer").innerHTML = masterData.customers.map(function(c) {
        return '<option value="' + c.id + '">' + c.code + ' - ' + c.name + ' (Limit: Rp ' + Number(c.credit_limit).toLocaleString("id-ID") + ')</option>';
    }).join("");

    var selItem = document.getElementById("selItem");
    selItem.innerHTML = masterData.items.map(function(it) {
        return '<option value="' + it.id + '" data-uom="' + it.ctn_uom_id + '" data-price="' + it.selling_price + '">' + it.sku + ' - ' + it.name + '</option>';
    }).join("");

    selItem.onchange = function() {
        var o = selItem.options[selItem.selectedIndex];
        if (o) document.getElementById("inpPrice").value = o.getAttribute("data-price");
    };
    if (selItem.options.length > 0) selItem.onchange();

    document.getElementById("loadingSheetList").innerHTML = masterData.loadingSheets.map(function(ls) {
        var b = "";
        if (ls.status === "LOADING") {
            b = '<button type="button" class="btn-warning" onclick="gateOut(\'' + ls.id + '\')">1. Gate-Out 10:00 (Potong FEFO)</button>';
        } else if (ls.status === "IN_TRANSIT") {
            b = '<button type="button" class="btn-success" onclick="closeEod(\'' + ls.id + '\')">2. Truk Pulang (Close EOD)</button>';
        }
        return '<div style="border:1px solid #e2e8f0;border-radius:8px;padding:10px;margin-bottom:10px;"><strong>' +
               ls.loading_no + ' (' + ls.vehicle_plate + ')</strong> - ' + ls.status +
               '<div style="font-size:12px;margin:4px 0;">Sopir: ' + ls.driver_name + ' | DO: ' + ls.total_do + '</div>' + b + '</div>';
    }).join("") || "Belum ada manifest truk.";
    renderOfflineQueue();
}

async function submitOrder() {
    var s = document.getElementById("selItem");
    if (!s || s.options.length === 0) { alert("Data belum dimuat."); return; }
    var o = s.options[s.selectedIndex];
    var payload = {
        customer_id: document.getElementById("selCustomer").value,
        bypass_credit_hold: false,
        lines: [{ item_id: o.value, uom_id: o.getAttribute("data-uom"), qty: Number(document.getElementById("inpQty").value), unit_price: Number(document.getElementById("inpPrice").value) }]
    };
    var box = document.getElementById("orderAlert");
    document.getElementById("btnApproveHold").style.display = "none";
    try {
        var res = await fetch(API_BASE + "/api/orders", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(payload) });
        var data = await res.json();
        setBadge(true);
        if (!res.ok) throw new Error(data.error);
        if (data.status === "CREDIT_HOLD") {
            lastHoldSoId = data.so_id;
            box.className = "alert alert-err"; box.style.display = "block";
            box.innerHTML = "<strong>CREDIT HOLD!</strong> " + data.message;
            document.getElementById("btnApproveHold").style.display = "block";
        } else {
            box.className = "alert alert-info"; box.style.display = "block";
            box.innerHTML = "<strong>BERHASIL (" + data.so_number + ")!</strong> Total: Rp " + Number(data.grand_total).toLocaleString("id-ID");
        }
    } catch (err) {
        setBadge(false);
        var q = JSON.parse(localStorage.getItem("offline_orders") || "[]");
        q.push(payload);
        localStorage.setItem("offline_orders", JSON.stringify(q));
        box.className = "alert alert-warn"; box.style.display = "block";
        box.textContent = "Mode Offline! Tersimpan di HP.";
        renderOfflineQueue();
    }
}

async function approveCreditHold() {
    if (!lastHoldSoId) return;
    var r = await fetch(API_BASE + "/api/orders/" + lastHoldSoId + "/approve-hold", { method: "POST" });
    var d = await r.json();
    var b = document.getElementById("orderAlert");
    b.className = "alert alert-info";
    b.innerHTML = "<strong>APPROVED (" + d.so_number + ")!</strong>";
    document.getElementById("btnApproveHold").style.display = "none";
}

function renderOfflineQueue() {
    var q = JSON.parse(localStorage.getItem("offline_orders") || "[]");
    document.getElementById("offlineQueueCard").style.display = q.length > 0 ? "block" : "none";
    document.getElementById("offlineCount").textContent = q.length + " pesanan tersimpan offline";
}

async function syncOfflineOrders() {
    var q = JSON.parse(localStorage.getItem("offline_orders") || "[]");
    try {
        for (var i = 0; i < q.length; i++) {
            var r = await fetch(API_BASE + "/api/orders", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(q[i]) });
            if (!r.ok) throw new Error("Err");
        }
        localStorage.removeItem("offline_orders"); setBadge(true); renderOfflineQueue(); alert("Sinkron selesai!");
    } catch (e) { setBadge(false); alert("Server masih offline."); }
}

async function gateOut(id) {
    var r = await fetch(API_BASE + "/api/loading-sheets/" + id + "/gate-out", { method: "POST" });
    var d = await r.json();
    alert("Truk " + d.loading_no + " BERANGKAT! Stok FEFO terpotong.");
    loadBootstrap();
}

async function closeEod(id) {
    var r = await fetch(API_BASE + "/api/loading-sheets/" + id + "/close-eod", { method: "POST" });
    var d = await r.json();
    alert("Truk Pulang! Audit H+2 On-Time: " + d.audit_sla_h2_on_time);
    loadBootstrap();
}

async function loadAuditReports() {
    try {
        var r = await fetch(API_BASE + "/api/audit-reports");
        var d = await r.json();
        setBadge(true);
        document.getElementById("tblSla").innerHTML = d.sla.map(function(x) { return "<tr><td>" + x.do_number + "</td><td>" + (x.customer_name || "-") + "</td><td>" + x.status + "</td><td>" + x.sla_status + "</td></tr>"; }).join("");
        document.getElementById("tblStocks").innerHTML = d.stocks.map(function(s) { return "<tr><td>" + s.sku + "</td><td>" + s.batch_no + "</td><td>" + String(s.expiry_date).slice(0,10) + "</td><td>" + Number(s.qty_on_hand_base) + "</td></tr>"; }).join("");
        document.getElementById("tblJournals").innerHTML = d.journals.map(function(j) { return "<tr><td>" + j.journal_no + "</td><td>" + j.account_code + " - " + j.account_name + "</td><td>" + Number(j.debit).toLocaleString("id-ID") + "</td><td>" + Number(j.credit).toLocaleString("id-ID") + "</td></tr>"; }).join("");
    } catch (e) { setBadge(false); }
}

window.addEventListener("online", loadBootstrap);
window.addEventListener("offline", function() { setBadge(false); });
loadBootstrap();