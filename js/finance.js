/* =====================================================================
   finance.js
   Itsura at logic ng Finance dashboard lang.
   I-load BAGO ang staff.js:
     <script src="../js/finance.js"></script>
     <script src="../js/staff.js"></script>
   Tinatawag ito ng staff.js (may "hook" doon). Gumagamit ito ng mga variable
   ng staff.js (staffPayments, staffShipments) kapag tumatakbo na ang page.
   ===================================================================== */

const byId = id => document.getElementById(id);

// Format ng pera. Halimbawa: ₱1,500.00
const finPeso = value => '₱' + Number(value || 0).toLocaleString('en-PH', { minimumFractionDigits: 2 });

const finCompactDate = iso => {
  if (!iso) return '—';
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return '—';

  const dateText = date.toLocaleDateString('en-PH', {
    month: 'short', day: 'numeric', year: 'numeric'
  });
  const timeText = date.toLocaleTimeString('en-PH', {
    hour: 'numeric', minute: '2-digit'
  });

  return `<span class="booked-date">${esc(dateText)}<small>${esc(timeText)}</small></span>`;
};

// Mga icon (path lang; binabalot ng finIcon)
const FIN_ICONS = {
  check: '<circle cx="12" cy="12" r="9"/><path d="M8 12.5l2.7 2.7L16 9.5"/>',
  card:  '<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M3 10h18"/>',
  truck: '<path d="M3 6h11v10H3z"/><path d="M14 10h4l3 3v3h-7"/><circle cx="7.5" cy="17.5" r="1.8"/><circle cx="17" cy="17.5" r="1.8"/>',
  alert: '<path d="M12 3l10 18H2L12 3z"/><path d="M12 10v5"/><path d="M12 18h.01"/>'
};

const finIcon = name => `<svg viewBox="0 0 24 24" aria-hidden="true">${FIN_ICONS[name] || ''}</svg>`;

// Kulay ng badge bawat status (shipment at payment)
const FIN_TONES = {
  'Created': 'muted', 'Picked Up': 'warn', 'In Transit': 'info', 'At Warehouse': 'info',
  'Out for Delivery': 'warn', 'Delivered': 'ok', 'Failed Delivery': 'bad', 'Lost': 'bad',
  'Suspicious': 'bad', 'Cancelled': 'muted',
  'Pending': 'warn', 'Paid': 'ok', 'Refunded': 'bad'
};

const finPill = label => `<span class="fin-pill tone-${FIN_TONES[label] || 'muted'}">${esc(label)}</span>`;

// Napiling chip at pagkakasunod-sunod (sort) ng bawat table
const finState = {
  ship: { filter: 'all', sort: { key: null, dir: 1 } },
  pay:  { filter: 'all', sort: { key: null, dir: 1 } }
};

let finWarehouses = {};     // Warehouse ID pataas sa pangalan
let finLastPaymentRows = []; // ang kasalukuyang nakikitang bayad (para sa Export CSV)


/* ===== Dagdag na data: pangalan ng warehouse (kung mababasa ng finance) ===== */
async function financeLoadExtras() {
  const { data, error } = await sb.from('warehouses').select('warehouse_id, name');
  finWarehouses = error ? {} : Object.fromEntries((data || []).map(w => [w.warehouse_id, w.name]));
}


/* ===== Mga tulong sa sort ===== */
function finSortRows(rows, sort, getters) {
  if (!sort.key || !getters[sort.key]) return rows;
  const get = getters[sort.key];

  return [...rows].sort((a, b) => {
    const x = get(a);
    const y = get(b);
    if (x === y) return 0;
    if (x === null || x === undefined) return 1;    // walang laman ay nasa dulo
    if (y === null || y === undefined) return -1;
    const result = typeof x === 'number' && typeof y === 'number'
      ? x - y
      : String(x).localeCompare(String(y), undefined, { numeric: true, sensitivity: 'base' });
    return result * sort.dir;
  });
}

function finMarkSort(bodyId, sort) {
  const table = byId(bodyId)?.closest('table');
  if (!table) return;
  table.querySelectorAll('th[data-sort]').forEach(th => {
    th.setAttribute('aria-sort', th.dataset.sort === sort.key ? (sort.dir === 1 ? 'ascending' : 'descending') : 'none');
  });
}

function finBindSort(bodyId, sort, rerender) {
  const head = byId(bodyId)?.closest('table')?.querySelector('thead');
  if (!head) return;
  head.addEventListener('click', event => {
    const th = event.target.closest('th[data-sort]');
    if (!th) return;
    if (sort.key === th.dataset.sort) sort.dir = -sort.dir;
    else { sort.key = th.dataset.sort; sort.dir = 1; }
    rerender();
  });
}

function finChipsHtml(filters, active, countOf) {
  return filters.map(([key, label]) =>
    `<button type="button" class="fin-chip" data-filter="${esc(key)}" aria-pressed="${key === active}">${esc(label)} <span>${countOf(key)}</span></button>`
  ).join('');
}


/* ===== STAT CARDS (Overview) ===== */
function financeRenderStats(box) {
  const by = status => staffPayments.filter(p => p.status === status);
  const sum = list => list.reduce((total, p) => total + Number(p.amount || 0), 0);
  const paid = by('Paid');
  const pending = by('Pending');
  const refunded = by('Refunded');

  const cards = [
    ['Collected (Paid)', finPeso(sum(paid)), `${paid.length} settled payment${paid.length === 1 ? '' : 's'}`, 'green', 'check'],
    ['Pending amount', finPeso(sum(pending)), `${pending.length} awaiting settlement`, 'amber', 'card'],
    ['Pending count', String(pending.length), 'Requires COD confirmation', 'blue', 'truck'],
    ['Refunded', String(refunded.length), `${finPeso(sum(refunded))} refunded`, 'red', 'alert']
  ];

  box.innerHTML = cards.map(([label, value, note, tone, icon]) => `
    <article class="fin-stat accent-${tone}">
      <div class="fin-stat-head"><span>${esc(label)}</span><i class="fin-stat-icon fin-ico">${finIcon(icon)}</i></div>
      <strong>${esc(value)}</strong>
      <small>${esc(note)}</small>
    </article>`).join('');
}


/* ===== OVERVIEW ===== */
function financeOverviewHtml() {
  const by = status => staffPayments.filter(p => p.status === status);
  const sum = list => list.reduce((total, p) => total + Number(p.amount || 0), 0);

  const paid = by('Paid');
  const pending = by('Pending');
  const refunded = by('Refunded');
  const paidTotal = sum(paid);
  const pendingTotal = sum(pending);
  const refundedTotal = sum(refunded);
  const volume = paidTotal + pendingTotal + refundedTotal;
  const width = value => (volume ? (value / volume) * 100 : 0).toFixed(2);

  // Ilan sa nakolekta ang delivery fee, at ilan ang shipping fee
  const deliveryCollected = paid.reduce((total, p) => total + Number(p.delivery_fee || 0), 0);
  const shippingCollected = paidTotal - deliveryCollected;

  // Nakolektang kita bawat delivery area (bayad na lang)
  const areas = new Map();
  paid.forEach(p => {
    const name = p.shipments?.delivery_zone || 'No area recorded';
    areas.set(name, (areas.get(name) || 0) + Number(p.amount || 0));
  });
  const topAreas = [...areas.entries()].sort((a, b) => b[1] - a[1]).slice(0, 5);
  const topValue = topAreas.length ? topAreas[0][1] : 0;

  const areaList = topAreas.length
    ? `<ul class="fin-area">${topAreas.map(([name, value]) => `
        <li>
          <div class="line"><span>${esc(name)}</span><strong>${finPeso(value)}</strong></div>
          <div class="meter"><i style="width:${topValue ? ((value / topValue) * 100).toFixed(1) : 0}%"></i></div>
        </li>`).join('')}</ul>`
    : '<p class="muted">No paid transactions recorded yet.</p>';

  // Mga hinihintay na bayad
  const pendingRows = pending.slice(0, 8).map(p => `<tr>
    <td><strong>${esc(p.shipments?.tracking_no || '—')}</strong></td>
    <td>${finPeso(p.amount)}</td>
    <td>${esc(p.method)}</td>
    <td><button class="btn small" data-pay="paid" data-id="${esc(p.payment_id)}">Paid</button></td>
  </tr>`);

  // Delivered na pero walang naitalang bayad
  const billed = new Set(staffPayments.map(p => p.shipment_id));
  const unbilledRows = staffShipments
    .filter(s => s.status === 'Delivered' && !billed.has(s.shipment_id)).slice(0, 8)
    .map(s => `<tr>
      <td><strong>${esc(s.tracking_no)}</strong></td>
      <td>${esc(s.recipient_name)}</td>
      <td><button class="btn small secondary" data-action="bill" data-id="${esc(s.shipment_id)}">Record payment</button></td>
    </tr>`);

  return `
    <div class="fin-row fin-row-main">
      <section class="panel fin-accent">
        <h2>Collection performance</h2>
        <div class="fin-bar" role="img" aria-label="Paid, pending and refunded share of COD volume">
          <i style="width:${width(paidTotal)}%;background:#1f9d6b"></i>
          <i style="width:${width(pendingTotal)}%;background:#f59e0b"></i>
          <i style="width:${width(refundedTotal)}%;background:#dc3545"></i>
        </div>
        <div class="fin-legend">
          <span class="paid"><b>Paid:</b> <em>${finPeso(paidTotal)}</em></span>
          <span class="pending"><b>Pending:</b> <em>${finPeso(pendingTotal)}</em></span>
          <span class="refunded"><b>Refunded:</b> <em>${finPeso(refundedTotal)}</em></span>
        </div>
        <div class="fin-mini">
          <div><span>Shipping fees collected</span><strong>${finPeso(shippingCollected)}</strong></div>
          <div><span>Delivery zone fees collected</span><strong>${finPeso(deliveryCollected)}</strong></div>
        </div>
      </section>

      <section class="panel">
        <h2>Collected revenue by delivery area</h2>
        ${areaList}
      </section>
    </div>

    <div class="split">
      <section class="panel">
        <h2>Waiting for payment</h2>
        ${simpleTable(['Tracking', 'Amount', 'Method', ''], pendingRows, 'No pending payments.')}
        <p id="waitingPaymentNotice" class="msg" role="status" aria-live="polite" hidden></p>
      </section>
      <section class="panel">
        <h2>Delivered, no payment recorded</h2>
        ${simpleTable(['Tracking', 'Recipient', ''], unbilledRows, 'Every delivered shipment has a payment record.')}
      </section>
    </div>`;
}


/* ===== SHIPMENTS TAB ===== */
function financeRenderShipments() {
  const tbody = byId('shipmentRows');
  if (!tbody) return;

  const state = finState.ship;
  const filters = [
    ['all', 'All', null],
    ['delivered', 'Delivered', ['Delivered']],
    ['active', 'In progress', ACTIVE_STATUSES]
  ];

  const countOf = key => {
    const found = filters.find(f => f[0] === key);
    return found[2] ? staffShipments.filter(s => found[2].includes(s.status)).length : staffShipments.length;
  };
  byId('shipmentChips').innerHTML = finChipsHtml(filters, state.filter, countOf);

  const allowed = filters.find(f => f[0] === state.filter)?.[2] || null;
  const search = (byId('shipmentSearch')?.value || '').trim().toLowerCase();
  const placeOf = s => [s.delivery_zone, finWarehouses[s.warehouse_id]].filter(Boolean).join(' · ');

  let rows = staffShipments.filter(s => {
    if (allowed && !allowed.includes(s.status)) return false;
    const text = `${s.tracking_no} ${s.recipient_name} ${s.status} ${placeOf(s)}`.toLowerCase();
    return text.includes(search);
  });

  rows = finSortRows(rows, state.sort, {
    tracking:  s => s.tracking_no,
    recipient: s => s.recipient_name,
    status:    s => s.status,
    created:   s => Date.parse(s.created_at)
  });
  finMarkSort('shipmentRows', state.sort);

  byId('emptyShipments').hidden = rows.length !== 0;

  tbody.innerHTML = rows.map(s => {
    const place = placeOf(s);
    return `<tr>
      <td><strong>${esc(s.tracking_no)}</strong>${place ? `<span class="fin-sub">${esc(place)}</span>` : ''}</td>
      <td>${esc(s.recipient_name)}</td>
      <td>${finPill(s.status)}</td>
      <td>${finCompactDate(s.created_at)}</td>
      <td><div class="row"><button class="btn small secondary" data-action="history" data-id="${esc(s.shipment_id)}" data-track="${esc(s.tracking_no)}">Tracking</button></div></td>
    </tr>`;
  }).join('');
}


/* ===== PAYMENTS TAB ===== */
function financeRenderPayments() {
  const tbody = byId('paymentRows');
  if (!tbody) return;

  const state = finState.pay;
  const filters = [['all', 'All'], ['Pending', 'Pending'], ['Paid', 'Paid'], ['Refunded', 'Refunded'], ['Cancelled', 'Cancelled']];
  const countOf = key => key === 'all' ? staffPayments.length : staffPayments.filter(p => p.status === key).length;
  byId('paymentChips').innerHTML = finChipsHtml(filters, state.filter, countOf);

  const search = (byId('paymentSearch')?.value || '').trim().toLowerCase();

  let rows = staffPayments.filter(p => {
    if (state.filter !== 'all' && p.status !== state.filter) return false;
    const text = `${p.shipments?.tracking_no || ''} ${p.shipments?.recipient_name || ''} ${p.shipments?.delivery_zone || ''} ${p.method} ${p.status}`.toLowerCase();
    return text.includes(search);
  });

  rows = finSortRows(rows, state.sort, {
    tracking:  p => p.shipments?.tracking_no || '',
    recipient: p => p.shipments?.recipient_name || '',
    amount:    p => Number(p.amount || 0),
    method:    p => p.method,
    status:    p => p.status,
    paid_at:   p => (p.paid_at ? Date.parse(p.paid_at) : null)
  });
  finMarkSort('paymentRows', state.sort);

  finLastPaymentRows = rows;
  byId('emptyPayments').hidden = rows.length !== 0;

  tbody.innerHTML = rows.map(p => {
    const total = Number(p.amount || 0);
    const delivery = Number(p.delivery_fee || 0);

    let action = '';
    if (p.status === 'Pending') {
      const shipment = staffShipments.find(s => s.shipment_id === p.shipment_id);
      action = shipment?.status === 'Delivered'
        ? `<button class="btn small" data-pay="paid" data-id="${esc(p.payment_id)}">Paid</button>`
        : `<button class="btn small" type="button" disabled title="Shipment must be Delivered before COD is paid">Paid</button>`;
    } else if (p.status === 'Paid') {
      action = `<button class="btn small danger" data-pay="refund" data-id="${esc(p.payment_id)}">Refund</button>`;
    }

    return `<tr>
      <td><strong>${esc(p.shipments?.tracking_no || '—')}</strong></td>
      <td>${esc(p.shipments?.recipient_name || '—')}</td>
      <td><strong>${finPeso(total)}</strong>${delivery > 0 ? `<span class="fin-sub">Ship ${finPeso(total - delivery)} + Delivery ${finPeso(delivery)}</span>` : ''}</td>
      <td>${esc(p.method)}</td>
      <td>${finPill(p.status)}</td>
      <td>${finCompactDate(p.paid_at)}</td>
      <td><div class="row">${action}</div></td>
    </tr>`;
  }).join('');
}


/* ===== EXPORT CSV (kung ano ang nakikita sa table ngayon) ===== */
function finCsvCell(value) {
  let text = String(value ?? '');
  if (/^[=+\-@\t\r]/.test(text)) text = "'" + text;   // iwas formula sa Excel
  return '"' + text.replace(/"/g, '""') + '"';
}

function financeExportCsv() {
  const notice = byId('staffNotice');
  if (!finLastPaymentRows.length) {
    return showMsg(notice, 'No payment records to export.', 'error');
  }

  const header = ['Tracking', 'Recipient', 'Delivery area', 'Shipping fee', 'Delivery fee', 'Total', 'Method', 'Status', 'Paid at'];
  const lines = finLastPaymentRows.map(p => {
    const total = Number(p.amount || 0);
    const delivery = Number(p.delivery_fee || 0);
    return [
      p.shipments?.tracking_no || '',
      p.shipments?.recipient_name || '',
      p.shipments?.delivery_zone || '',
      (total - delivery).toFixed(2),
      delivery.toFixed(2),
      total.toFixed(2),
      p.method,
      p.status,
      p.paid_at ? new Date(p.paid_at).toISOString() : ''
    ];
  });

  const csv = '\ufeff' + [header, ...lines].map(row => row.map(finCsvCell).join(',')).join('\r\n');
  const link = document.createElement('a');
  link.href = URL.createObjectURL(new Blob([csv], { type: 'text/csv;charset=utf-8' }));
  link.download = `payments-${new Date().toISOString().slice(0, 10)}.csv`;
  document.body.appendChild(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(link.href), 1000);
  showMsg(notice, `Exported ${finLastPaymentRows.length} payment record${finLastPaymentRows.length === 1 ? '' : 's'}.`, 'ok');
}


/* ===== Pagkabit ng mga button (tumatakbo pagkabukas ng page) ===== */
(function bindFinanceControls() {
  const on = (id, eventName, handler) => byId(id)?.addEventListener(eventName, handler);

  on('paymentSearch', 'input', financeRenderPayments);
  on('paymentExport', 'click', financeExportCsv);

  on('paymentChips', 'click', event => {
    const chip = event.target.closest('button[data-filter]');
    if (!chip) return;
    finState.pay.filter = chip.dataset.filter;
    financeRenderPayments();
  });

  on('shipmentChips', 'click', event => {
    const chip = event.target.closest('button[data-filter]');
    if (!chip) return;
    finState.ship.filter = chip.dataset.filter;
    financeRenderShipments();
  });

  finBindSort('paymentRows', finState.pay.sort, financeRenderPayments);
  finBindSort('shipmentRows', finState.ship.sort, financeRenderShipments);
})();