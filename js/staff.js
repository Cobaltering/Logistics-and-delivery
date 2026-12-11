/* =====================================================================
   staff.js
   Gamit ng: warehouse, dispatcher, manager, finance, administrator.
   Ang Supabase (RLS) ang may huling desisyon kung sino ang puwedeng gumawa ng ano.

   MGA BAHAGI NG FILE:
   1. SETTINGS         5. STATS            9. CASES
   2. SIMULA           6. SHIPMENTS        10. ADMIN (users, create staff, audit)
   3. MGA TAB          7. ASSIGN RIDER     11. WAREHOUSE
   4. LOAD NG DATA     8. PAYMENTS         12. TRACKING DIALOG
                                           13. KEYBOARD SA TABS
                                           14. OVERVIEW (dagdag bawat role)
   ===================================================================== */


/* =====================================================================
   1. SETTINGS
   ===================================================================== */

// Role ng nakalogin (galing sa <body data-role="...">)
const STAFF_ROLE = document.body.dataset.role;

// Anong mga tab ang puwede sa bawat role (ayon sa requirements)
const STAFF_CAPABILITIES = {
  'Administrator':      ['overview', 'shipments', 'admin'],               // accounts, warehouses, audit log; shipments = tingin lang
  'Operations Manager': ['overview', 'shipments', 'payments', 'cases'],   // reports at complaints/incidents
  'Dispatcher':         ['overview', 'shipments', 'assignments'],         // rider assignment lang
  'Warehouse Staff':    ['overview', 'shipments'],                        // warehouse lang
  'Finance Officer':    ['overview', 'shipments', 'payments']             // bayad lang
};

// Mga status na hindi na "active"
const CLOSED_STATUSES = ['Delivered', 'Lost', 'Suspicious', 'Cancelled'];

// Mga variable na paulit-ulit gamitin
let staffProfile = null;      // impormasyon ng nakalogin
let staffShipments = [];      // lahat ng shipments
let staffPayments = [];       // lahat ng bayad (finance at manager)
let staffRoles = [];          // listahan ng roles
let staffWarehouses = [];     // listahan ng warehouses
let staffAdminUsers = [];     // staff accounts shown in the administrator list
let openCaseCount = 0;        // bilang ng bukas na complaints/incidents
let staffUserCount = 0;       // bilang ng staff accounts
let staffAssignments = {};    // shipment_id -> pangalan ng rider
let staffRiders = [];         // mga rider (dispatcher, manager, admin)
let staffActive = [];         // mga assignment na hawak pa ng rider
let riderLoadError = '';      // mensahe kung hindi mabasa ang riders
let staffCases = {};          // "table:id" -> incident o complaint

// Mga role na puwedeng makakita kung sinong rider ang naka-assign (hindi ang finance at warehouse)
const RIDER_VISIBLE_ROLES = ['Administrator', 'Operations Manager', 'Dispatcher'];

// Maikling pangalan para sa getElementById
const $ = id => document.getElementById(id);

// Puwede ba ng role na ito ang tab?
function canUse(tabName) {
  return (STAFF_CAPABILITIES[STAFF_ROLE] || []).includes(tabName);
}

// Format ng pera. Halimbawa: ₱1,500.00
function peso(value) {
  return '₱' + Number(value).toLocaleString('en-PH', { minimumFractionDigits: 2 });
}


/* =====================================================================
   2. SIMULA (tumatakbo pagbukas ng page)
   ===================================================================== */

(async function startStaffDashboard() {
  // I-check kung tama ang role. Kung hindi, titigil dito.
  staffProfile = await requireRole([STAFF_ROLE]);
  if (!staffProfile) return;

  $('staffRoleLabel').textContent = STAFF_ROLE;

  // Mga button na nasa lahat ng dashboard
  $('logoutBtn').addEventListener('click', logoutUser);
  $('refreshBtn').addEventListener('click', loadStaffData);
  $('staffTabs').addEventListener('click', event => {
    const button = event.target.closest('button[data-tab]');
    if (button) selectStaffTab(button.dataset.tab);
  });

  // Ang mga ito ay wala sa ibang dashboard, kaya may "?"
  $('shipmentSearch')?.addEventListener('input', renderShipments);
  $('shipmentRows')?.addEventListener('click', handleShipmentAction);
  $('caseRows')?.addEventListener('click', handleCaseUpdate);
  $('assignForm')?.addEventListener('submit', assignRider);
  $('paymentForm')?.addEventListener('submit', recordPayment);
  $('paymentShipment')?.addEventListener('change', fillPaymentAmount);
  $('adminUsers')?.addEventListener('click', handleUserUpdate);
  $('adminUserSearch')?.addEventListener('input', filterAdminUsers);
  $('adminRoleFilter')?.addEventListener('change', filterAdminUsers);
  $('adminStatusFilter')?.addEventListener('change', filterAdminUsers);
  $('newStaffRole')?.addEventListener('change', updateStaffWarehouseField);
  $('resetRequests')?.addEventListener('click', handlePasswordResetRequest);
  $('refreshRequestsBtn')?.addEventListener('click', loadAdminData);
  $('createStaffForm')?.addEventListener('submit', createStaff);
  $('paymentRows')?.addEventListener('click', handlePaymentAction);
  document.querySelector('[data-staff-panel="overview"]')?.addEventListener('click', handleOverviewClick);
  $('warehouseCreateForm')?.addEventListener('submit', createWarehouse);

  configureStaffTabs();
  await loadStaffData();
})();


/* =====================================================================
   3. MGA TAB
   ===================================================================== */

// Itago ang mga tab na hindi para sa role na ito
function configureStaffTabs() {
  document.querySelectorAll('#staffTabs [data-tab]').forEach(button => {
    button.hidden = !canUse(button.dataset.tab);
  });
}

// Lumipat sa tab na pinindot
function selectStaffTab(tabName) {
  if (!canUse(tabName)) return;   // bawal ang tab na hindi sa role

  document.querySelectorAll('#staffTabs [data-tab]').forEach(button => {
    button.setAttribute('aria-selected', String(button.dataset.tab === tabName));
  });
  document.querySelectorAll('[data-staff-panel]').forEach(panel => {
    panel.hidden = panel.dataset.staffPanel !== tabName;
  });
}


/* =====================================================================
   4. LOAD NG DATA
   ===================================================================== */

async function loadStaffData() {
  const notice = $('staffNotice');
  showMsg(notice, '', '');

  // Kunin ang shipments
  const { data, error } = await sb
    .from('shipments')
    .select('shipment_id, tracking_no, recipient_name, status, created_at, warehouse_id')
    .order('created_at', { ascending: false });

  if (error) {
    showMsg(notice, 'Could not load shipments. Check your Supabase schema and access policies.', 'error');
    return;
  }

  staffShipments = data || [];

  if (RIDER_VISIBLE_ROLES.includes(STAFF_ROLE)) await loadAssignments();
  renderShipments();
  populateAssignmentOptions();
  populatePaymentOptions();

  // Kunin ang iba pang data ayon sa role
  if (canUse('payments')) await loadPayments();
  if (canUse('cases')) await loadCases();
  if (STAFF_ROLE === 'Administrator') await loadAdminData();

  // Pagkatapos makuha lahat, saka ipakita ang mga bilang
  renderStats();
  await renderRoleExtras();
}


/* =====================================================================
   5. STATS (iba-iba ang bilang sa bawat role)
   ===================================================================== */

function renderStats() {
  const box = $('stats');
  if (!box) return;

  // Bilang ng shipments na may status sa listahan
  const count = list => staffShipments.filter(s => list.includes(s.status)).length;
  let cards = [];

  if (STAFF_ROLE === 'Finance Officer') {
    // Pera ang mahalaga sa finance
    const paidTotal = staffPayments.filter(p => p.status === 'Paid').reduce((sum, p) => sum + Number(p.amount), 0);
    const pendingTotal = staffPayments.filter(p => p.status === 'Pending').reduce((sum, p) => sum + Number(p.amount), 0);
    cards = [
      ['Collected (Paid)', peso(paidTotal)],
      ['Pending amount', peso(pendingTotal)],
      ['Pending payments', staffPayments.filter(p => p.status === 'Pending').length],
      ['Refunded', staffPayments.filter(p => p.status === 'Refunded').length]
    ];

  } else if (STAFF_ROLE === 'Operations Manager') {
    // Ulat ng operasyon
    const delivered = count(['Delivered']);
    const rate = staffShipments.length ? Math.round((delivered / staffShipments.length) * 100) : 0;
    cards = [
      ['Total shipments', staffShipments.length],
      ['Delivered', `${delivered} (${rate}%)`],
      ['Failed / lost / suspicious', count(['Failed Delivery', 'Lost', 'Suspicious'])],
      ['Open complaints & incidents', openCaseCount]
    ];

  } else if (STAFF_ROLE === 'Dispatcher') {
    // Ano ang kailangang i-assign
    cards = [
      ['Awaiting pickup', count(['Created'])],
      ['At warehouse', count(['At Warehouse'])],
      ['Out for delivery', count(['Out for Delivery'])],
      ['Failed delivery', count(['Failed Delivery'])]
    ];

  } else if (STAFF_ROLE === 'Warehouse Staff') {
    // Ano ang dapat tanggapin
    cards = [
      ['Incoming', count(['Picked Up', 'In Transit'])],
      ['Stored in warehouse', count(['At Warehouse'])]
    ];

  } else {
    // Administrator
    cards = [
      ['Staff accounts', staffUserCount],
      ['Warehouses', staffWarehouses.length],
      ['Total shipments', staffShipments.length]
    ];
  }

  box.innerHTML = cards
    .map(([label, value]) => `<article class="stat-card"><span>${esc(label)}</span><strong>${esc(value)}</strong></article>`)
    .join('');
}


/* =====================================================================
   6. SHIPMENTS (table, filter chips, mga button)
   ===================================================================== */

// Mga status na hindi pa tapos
const ACTIVE_STATUSES = ['Created', 'Picked Up', 'In Transit', 'At Warehouse', 'Out for Delivery', 'Failed Delivery'];

// Mga filter chip bawat role: [susi, pangalan, mga status (null = lahat)]
const SHIPMENT_FILTERS = {
  'Dispatcher': [
    ['all', 'All', null],
    ['pickup', 'Awaiting pickup', ['Created']],
    ['warehouse', 'At warehouse', ['At Warehouse']],
    ['out', 'Out for delivery', ['Out for Delivery']],
    ['failed', 'Failed delivery', ['Failed Delivery']]
  ],
  'Warehouse Staff': [
    ['all', 'All', null],
    ['incoming', 'Incoming', ['Picked Up', 'In Transit']],
    ['stored', 'At warehouse', ['At Warehouse']]
  ],
  'Operations Manager': [
    ['all', 'All', null],
    ['active', 'Active', ACTIVE_STATUSES],
    ['delivered', 'Delivered', ['Delivered']],
    ['problem', 'Problems', ['Failed Delivery', 'Lost', 'Suspicious']]
  ],
  'Finance Officer': [
    ['all', 'All', null],
    ['delivered', 'Delivered', ['Delivered']],
    ['active', 'In progress', ACTIVE_STATUSES]
  ]
};

let shipmentFilter = 'all';   // napiling chip sa shipments

function renderShipments() {
  const tbody = $('shipmentRows');
  if (!tbody) return;   // walang shipments tab ang page na ito

  // Dagdag na column na "Rider" sa header (admin, manager, dispatcher lang)
  if (RIDER_VISIBLE_ROLES.includes(STAFF_ROLE)) {
    const headRow = tbody.closest('table').querySelector('thead tr');
    if (headRow && !headRow.querySelector('[data-col="rider"]')) {
      const th = document.createElement('th');
      th.textContent = 'Rider';
      th.dataset.col = 'rider';
      headRow.insertBefore(th, headRow.lastElementChild);   // bago ang "Actions"
    }
  }

  // Mga filter chip (hal. "Awaiting pickup")
  const filters = SHIPMENT_FILTERS[STAFF_ROLE] || [];
  if (filters.length) {
    let chips = $('shipmentChips');
    if (!chips) {
      chips = document.createElement('div');
      chips.id = 'shipmentChips';
      chips.className = 'chips';
      tbody.closest('.table-wrap').before(chips);
      chips.addEventListener('click', event => {
        const chip = event.target.closest('button[data-filter]');
        if (!chip) return;
        shipmentFilter = chip.dataset.filter;
        renderShipments();
      });
    }
    chips.innerHTML = filters.map(([key, label, statuses]) => {
      const n = statuses ? staffShipments.filter(s => statuses.includes(s.status)).length : staffShipments.length;
      return `<button type="button" class="chip" data-filter="${key}" aria-pressed="${key === shipmentFilter}">${esc(label)} <span>${n}</span></button>`;
    }).join('');
  }

  const picked = filters.find(f => f[0] === shipmentFilter);
  const allowed = picked ? picked[2] : null;
  const search = $('shipmentSearch').value.trim().toLowerCase();

  // Chip at search
  const filtered = staffShipments.filter(shipment => {
    if (allowed && !allowed.includes(shipment.status)) return false;
    const text = `${shipment.tracking_no} ${shipment.recipient_name} ${shipment.status}`.toLowerCase();
    return text.includes(search);
  });

  $('emptyShipments').hidden = filtered.length !== 0;

  tbody.innerHTML = filtered.map(shipment => {
    const id = esc(shipment.shipment_id);
    const open = !CLOSED_STATUSES.includes(shipment.status);

    let buttons = `<button class="btn small secondary" data-action="history" data-id="${id}" data-track="${esc(shipment.tracking_no)}">Tracking</button>`;

    // Warehouse: tanggapin ang dumating, o i-report ang problema
    if (STAFF_ROLE === 'Warehouse Staff') {
      if (['Picked Up', 'In Transit'].includes(shipment.status)) {
        buttons += `<button class="btn small" data-action="receive" data-id="${id}">Receive</button>`;
      }
      if (open) {
        buttons += `<button class="btn small danger" data-action="report" data-id="${id}" data-track="${esc(shipment.tracking_no)}">Report issue</button>`;
      }
    }

    // Dispatcher: mag-assign ng rider
    if (canUse('assignments') && open) {
      buttons += `<button class="btn small" data-action="assign" data-id="${id}">Assign rider</button>`;
    }

    return `<tr>
      <td><strong>${esc(shipment.tracking_no)}</strong></td>
      <td>${esc(shipment.recipient_name)}</td>
      <td>${statusPill(shipment.status)}</td>
      <td>${formatDate(shipment.created_at)}</td>
      ${riderCell(shipment)}
      <td><div class="row">${buttons}</div></td>
    </tr>`;
  }).join('');
}

// Kapag may pinindot na button sa table ng shipments
async function handleShipmentAction(event) {
  const button = event.target.closest('button[data-action]');
  if (!button) return;

  const action = button.dataset.action;

  if (action === 'assign') return goToAssign(button.dataset.id);
  if (action === 'receive') return receiveShipment(button.dataset.id, button);
  if (action === 'report') return openReportDialog(button.dataset.id, button.dataset.track);

  // ----- "Tracking": ipakita ang history -----
  if (action === 'history') {
    const { data, error } = await sb.from('tracking_events')
      .select('status, location, notes, created_at')
      .eq('shipment_id', button.dataset.id)
      .order('created_at', { ascending: true });

    $('trackingTitle').textContent = `Tracking ${button.dataset.track}`;
    $('trackingDetails').innerHTML = error
      ? '<p class="msg error">Could not load tracking history.</p>'
      : renderTimeline(data || []);
    $('trackingDialog').showModal();
  }
}

// Pumunta sa Assignments tab at piliin ang shipment
function goToAssign(shipmentId) {
  selectStaffTab('assignments');
  const select = $('assignmentShipment');
  if (select) select.value = shipmentId;
}

// ----- WAREHOUSE: tanggapin ang dumating na padala (bagong tracking event lang, bawal i-edit ang luma) -----
async function receiveShipment(shipmentId, button) {
  const notice = $('staffNotice');

  if (button) button.disabled = true;
  const { error } = await sb.from('tracking_events').insert({
    shipment_id: shipmentId,
    status: 'At Warehouse',
    location: 'Warehouse',
    notes: 'Shipment received at warehouse',
    created_by: staffProfile.user_id
  });
  if (button) button.disabled = false;

  if (error) return showMsg(notice, error.message, 'error');
  showMsg(notice, 'Shipment received. Tracking history updated.', 'ok');
  await loadStaffData();
}

// ----- WAREHOUSE: mag-report ng nawala o kahina-hinalang padala -----
// Ang dialog ay ginagawa ng JS (hindi na kailangan ng HTML). Awtomatikong nagbubukas ng incident ang database.
function openReportDialog(shipmentId, trackingNo) {
  let dialog = $('reportDialog');

  if (!dialog) {
    dialog = document.createElement('dialog');
    dialog.id = 'reportDialog';
    dialog.innerHTML = `
      <form id="reportForm" method="dialog" novalidate>
        <h3>Report a problem</h3>
        <p class="muted" id="reportFor"></p>
        <label for="reportType">What happened?</label>
        <select id="reportType"><option>Lost</option><option>Suspicious</option></select>
        <label for="reportNote">Details</label>
        <textarea id="reportNote" maxlength="300" required></textarea>
        <p class="muted">This opens an incident for the Operations Manager.</p>
        <div class="row" style="margin-top:1rem">
          <button class="btn danger" type="submit">Submit report</button>
          <button class="btn secondary" type="button" id="reportCancel">Cancel</button>
        </div>
        <p id="reportMsg" class="msg" hidden></p>
      </form>`;
    document.body.appendChild(dialog);
    $('reportCancel').addEventListener('click', () => dialog.close());
    $('reportForm').addEventListener('submit', submitReport);
  }

  dialog.dataset.id = shipmentId;
  $('reportFor').textContent = 'Shipment ' + trackingNo;
  $('reportForm').reset();
  showMsg($('reportMsg'), '', '');
  dialog.showModal();
}

async function submitReport(event) {
  event.preventDefault();

  const dialog = $('reportDialog');
  const message = $('reportMsg');
  const note = $('reportNote').value.trim();
  const button = event.target.querySelector('button[type="submit"]');

  if (!note) return showMsg(message, 'Please describe what happened.', 'error');

  button.disabled = true;
  const { error } = await sb.from('tracking_events').insert({
    shipment_id: dialog.dataset.id,
    status: $('reportType').value,
    location: 'Warehouse',
    notes: note,
    created_by: staffProfile.user_id
  });
  button.disabled = false;

  if (error) return showMsg(message, 'Could not submit report: ' + error.message, 'error');

  dialog.close();
  showMsg($('staffNotice'), 'Report sent. An incident was opened for the Operations Manager.', 'ok');
  await loadStaffData();
}


/* =====================================================================
   7. ASSIGN RIDER
   ===================================================================== */

// Kunin ang mga rider at kung sino ang may dala ng alin (admin, manager, dispatcher lang)
async function loadAssignments() {
  staffAssignments = {};
  staffActive = [];

  const [assignResult, riderResult] = await Promise.all([
    sb.from('delivery_assignments')
      .select('assignment_id, shipment_id, rider_id, assigned_at, completed_at, riders(users(full_name))')
      .order('assigned_at', { ascending: false }),
    sb.from('riders').select('rider_id, status, users(full_name)')
  ]);

  riderLoadError = riderResult.error ? riderResult.error.message : '';
  staffRiders = riderResult.error ? [] : (riderResult.data || []);

  (assignResult.data || []).forEach(a => {
    // Ang pinakabagong assignment ang ipapakita sa "Rider" column
    if (!staffAssignments[a.shipment_id]) {
      staffAssignments[a.shipment_id] = a.riders?.users?.full_name || 'Rider';
    }
    // Mga kasalukuyang hawak pa ng rider
    if (!a.completed_at) staffActive.push(a);
  });
}

// Cell ng "Rider" sa table ng shipments
function riderCell(shipment) {
  if (!RIDER_VISIBLE_ROLES.includes(STAFF_ROLE)) return '';
  const name = staffAssignments[shipment.shipment_id];
  return name ? `<td>${esc(name)}</td>` : '<td class="muted">Not assigned</td>';
}

// Ilagay ang mga shipment at rider sa dropdown ng assignment form
function populateAssignmentOptions() {
  if (!canUse('assignments')) return;

  const shipmentSelect = $('assignmentShipment');
  if (!shipmentSelect) return;

  const keep = shipmentSelect.value;   // panatilihin ang napili

  // Mga shipment na hindi pa tapos
  shipmentSelect.innerHTML = staffShipments
    .filter(s => !CLOSED_STATUSES.includes(s.status))
    .map(s => `<option value="${esc(s.shipment_id)}">${esc(s.tracking_no)} — ${esc(s.recipient_name)} (${esc(s.status)})</option>`)
    .join('');
  if (keep) shipmentSelect.value = keep;

  fillRiderOptions();
  renderActiveAssignments();
}

// Dropdown ng rider: kasama ang availability at ilang delivery ang hawak (mauuna ang pinakawalang ginagawa)
function fillRiderOptions() {
  const select = $('assignmentRider');
  const notice = $('staffNotice');
  if (!select) return;

  if (riderLoadError) {
    select.innerHTML = '<option value="">Could not load riders</option>';
    return showMsg(notice, 'Could not load riders: ' + riderLoadError, 'error');
  }

  if (staffRiders.length === 0) {
    select.innerHTML = '<option value="">No riders available</option>';
    return showMsg(notice, 'No riders found. An administrator must create an account with the Delivery Rider role first.', 'error');
  }

  const load = id => staffActive.filter(a => a.rider_id === id).length;

  select.innerHTML = [...staffRiders]
    .sort((a, b) => load(a.rider_id) - load(b.rider_id))
    .map(r => `<option value="${esc(r.rider_id)}">${esc(r.users?.full_name || 'Rider')} — ${esc(String(r.status).replace('_', ' '))} · ${load(r.rider_id)} active</option>`)
    .join('');
}

// Table ng "Active assignments" sa ilalim ng form (sino ang may dala ng alin)
function renderActiveAssignments() {
  const formPanel = $('assignForm')?.closest('.panel');
  if (!formPanel) return;

  let box = $('activeAssignments');
  if (!box) {
    box = document.createElement('div');
    box.id = 'activeAssignments';
    box.className = 'panel';
    formPanel.after(box);
  }

  const byId = Object.fromEntries(staffShipments.map(s => [s.shipment_id, s]));

  const rows = staffActive.map(a => {
    const s = byId[a.shipment_id];
    if (!s) return '';
    return `<tr>
      <td><strong>${esc(s.tracking_no)}</strong></td>
      <td>${esc(s.recipient_name)}</td>
      <td>${statusPill(s.status)}</td>
      <td>${esc(a.riders?.users?.full_name || 'Rider')}</td>
      <td>${formatDate(a.assigned_at)}</td>
    </tr>`;
  }).join('');

  box.innerHTML = '<h2>Active assignments</h2><p class="muted">Who is carrying what right now.</p>' + (rows
    ? `<div class="table-wrap"><table>
        <thead><tr><th>Tracking</th><th>Recipient</th><th>Status</th><th>Rider</th><th>Assigned</th></tr></thead>
        <tbody>${rows}</tbody></table></div>`
    : '<p class="muted">No active assignments.</p>');
}

// Pag-submit ng assign form
async function assignRider(event) {
  event.preventDefault();

  const shipmentId = $('assignmentShipment').value;
  const riderId = $('assignmentRider').value;
  const message = $('assignmentMsg');
  const button = $('assignBtn');

  if (!shipmentId || !riderId) return showMsg(message, 'Choose a shipment and rider.', 'error');

  button.disabled = true;
  const { error } = await sb.rpc('assign_shipment_rider_integrated', {
    p_shipment_id: shipmentId,
    p_rider_id: riderId
  });
  button.disabled = false;

  if (error) return showMsg(message, 'Could not assign rider: ' + error.message, 'error');
  showMsg(message, 'Rider assigned successfully.', 'ok');
  await loadStaffData();
}


/* =====================================================================
   8. PAYMENTS
   ===================================================================== */

// Dropdown ng payment form (finance lang ang puwedeng mag-record)
function populatePaymentOptions() {
  if (STAFF_ROLE !== 'Finance Officer') return;
  const select = $('paymentShipment');
  if (!select) return;

  const keep = select.value;
  select.innerHTML = staffShipments.map(s => {
    const p = staffPayments.find(x => x.shipment_id === s.shipment_id);
    const tag = p ? ` (${p.status})` : ' (no payment yet)';
    return `<option value="${esc(s.shipment_id)}">${esc(s.tracking_no)} — ${esc(s.recipient_name)}${tag}</option>`;
  }).join('');
  if (keep) select.value = keep;
  fillPaymentAmount();
}

// Ilagay ang amount galing sa COD payment ng booking; puwede lang i-edit kung wala pang payment
function fillPaymentAmount() {
  const select = $('paymentShipment');
  const amount = $('paymentAmount');
  if (!select || !amount) return;

  const payment = staffPayments.find(p => p.shipment_id === select.value);
  if (payment) {
    amount.value = Number(payment.amount).toFixed(2);
    amount.readOnly = true;
    if (payment.status === 'Pending' && $('paymentStatus')) $('paymentStatus').value = 'Paid';
  } else {
    amount.value = '';
    amount.readOnly = false;
  }
}

// Pag-submit ng payment form (COD lang; ina-update ang payment ng booking kung meron na)
async function recordPayment(event) {
  event.preventDefault();

  const shipmentId = $('paymentShipment').value;
  const amountText = $('paymentAmount').value;
  const amount = Number(amountText);
  const status = $('paymentStatus').value;
  const message = $('paymentMsg');
  const button = $('paymentBtn');

  if (!shipmentId || amountText === '' || !(amount >= 0)) {
    return showMsg(message, 'Select a shipment and enter a valid amount.', 'error');
  }

  const existing = staffPayments.find(p => p.shipment_id === shipmentId);
  const paidAt = status === 'Paid' ? (existing?.paid_at || new Date().toISOString()) : null;

  button.disabled = true;
  const { error } = existing
    ? await sb.from('payments').update({ status, paid_at: paidAt }).eq('payment_id', existing.payment_id)
    : await sb.from('payments').insert({ shipment_id: shipmentId, amount, method: 'COD', status, paid_at: paidAt });
  button.disabled = false;

  if (error) return showMsg(message, 'Could not save payment: ' + error.message, 'error');

  showMsg(message, 'Payment record saved.', 'ok');
  event.target.reset();
  await loadPayments();
}

// Mga filter chip ng payments
const PAYMENT_FILTERS = [['all', 'All'], ['Pending', 'Pending'], ['Paid', 'Paid'], ['Refunded', 'Refunded'], ['Cancelled', 'Cancelled']];
let paymentFilter = 'all';

// Kunin ang listahan ng mga bayad
async function loadPayments() {
  const { data, error } = await sb.from('payments')
    .select('payment_id, shipment_id, amount, method, status, paid_at, shipments(tracking_no, recipient_name)')
    .order('created_at', { ascending: false });

  if (error) {
    $('paymentRows').innerHTML = '<tr><td colspan="6">Unable to load payment records.</td></tr>';
    return;
  }

  staffPayments = data || [];
  populatePaymentOptions();
  renderPayments();
  renderStats();
  if (STAFF_ROLE === 'Finance Officer') renderRoleExtras();   // i-update ang "pending" at "walang bayad" na listahan
}

// Ipakita ang table ng bayad (may chips; ang finance lang ang may action button)
function renderPayments() {
  const tbody = $('paymentRows');
  if (!tbody) return;

  const canEdit = STAFF_ROLE === 'Finance Officer';

  // Dagdag na "Actions" column sa header (finance lang)
  if (canEdit) {
    const headRow = tbody.closest('table').querySelector('thead tr');
    if (headRow && !headRow.querySelector('[data-col="actions"]')) {
      const th = document.createElement('th');
      th.textContent = 'Actions';
      th.dataset.col = 'actions';
      headRow.appendChild(th);
    }
  }

  // Mga chip
  let chips = $('paymentChips');
  if (!chips) {
    chips = document.createElement('div');
    chips.id = 'paymentChips';
    chips.className = 'chips';
    tbody.closest('.table-wrap').before(chips);
    chips.addEventListener('click', event => {
      const chip = event.target.closest('button[data-filter]');
      if (!chip) return;
      paymentFilter = chip.dataset.filter;
      renderPayments();
    });
  }
  chips.innerHTML = PAYMENT_FILTERS.map(([key, label]) => {
    const n = key === 'all' ? staffPayments.length : staffPayments.filter(p => p.status === key).length;
    return `<button type="button" class="chip" data-filter="${key}" aria-pressed="${key === paymentFilter}">${esc(label)} <span>${n}</span></button>`;
  }).join('');

  const rows = staffPayments.filter(p => paymentFilter === 'all' || p.status === paymentFilter);

  tbody.innerHTML = rows.map(payment => {
    let actions = '';
    if (payment.status === 'Pending') {
      actions = `<button class="btn small" data-pay="paid" data-id="${esc(payment.payment_id)}">Mark paid</button>`;
    } else if (payment.status === 'Paid') {
      actions = `<button class="btn small secondary" data-pay="refund" data-id="${esc(payment.payment_id)}">Refund</button>`;
    }

    return `<tr>
      <td>${esc(payment.shipments?.tracking_no || '—')}</td>
      <td>${esc(payment.shipments?.recipient_name || '—')}</td>
      <td>${peso(payment.amount)}</td>
      <td>${esc(payment.method)}</td>
      <td>${esc(payment.status)}</td>
      ${canEdit ? `<td><div class="row">${actions}</div></td>` : ''}
    </tr>`;
  }).join('');

  $('emptyPayments').hidden = rows.length !== 0;
}

// "Mark paid" o "Refund" (finance lang; hinaharang din ng database)
async function handlePaymentAction(event) {
  const button = event.target.closest('button[data-pay]');
  if (!button) return;

  const refund = button.dataset.pay === 'refund';
  if (refund && !confirm('Mark this payment as refunded?')) return;

  const notice = $('staffNotice');
  const changes = refund ? { status: 'Refunded' } : { status: 'Paid', paid_at: new Date().toISOString() };

  button.disabled = true;
  const { error } = await sb.from('payments').update(changes).eq('payment_id', button.dataset.id);
  button.disabled = false;

  if (error) return showMsg(notice, 'Could not update payment: ' + error.message, 'error');
  showMsg(notice, refund ? 'Payment marked as refunded.' : 'Payment marked as paid.', 'ok');
  await loadPayments();
}


/* =====================================================================
   9. CASES (complaints at incidents) - Operations Manager lang
   ===================================================================== */

async function loadCases() {
  const shipmentCols = 'shipments(tracking_no, recipient_name, status)';
  const [complaintResult, incidentResult] = await Promise.all([
    sb.from('complaints')
      .select(`complaint_id, shipment_id, subject, message, status, resolution_note, created_at, ${shipmentCols}`)
      .order('created_at', { ascending: false }),
    sb.from('incidents')
      .select(`incident_id, shipment_id, type, description, status, resolution_note, created_at, ${shipmentCols}`)
      .order('created_at', { ascending: false })
  ]);

  const complaints = complaintResult.error ? [] : complaintResult.data || [];
  const incidents = incidentResult.error ? [] : incidentResult.data || [];

  // Bilangin ang mga hindi pa sarado (para sa stats)
  openCaseCount = complaints.filter(c => c.status !== 'Resolved').length
                + incidents.filter(i => i.status !== 'Closed').length;

  staffCases = {};
  incidents.forEach(i => { staffCases['incidents:' + i.incident_id] = { ...i, table: 'incidents' }; });
  complaints.forEach(c => { staffCases['complaints:' + c.complaint_id] = { ...c, table: 'complaints' }; });

  const preview = text => {
    const t = (text || '').trim();
    if (!t) return 'No details provided';
    return t.length > 90 ? t.slice(0, 90) + '…' : t;
  };

  const caseRow = (kind, table, id, item, title, text, choices) => `<tr>
    <td>${kind}</td>
    <td>${esc(item.shipments?.tracking_no || '—')}</td>
    <td><strong>${esc(title)}</strong><br><span class="muted">${esc(preview(text))}</span><br>
      <button class="btn small secondary" data-action="view-case" data-table="${table}" data-id="${esc(id)}">View details</button></td>
    <td>${renderCaseStatus(table, id, item.status, choices)}</td>
    <td>${formatDate(item.created_at)}</td>
  </tr>`;

  const rows = [
    ...incidents.map(i => caseRow('Incident', 'incidents', i.incident_id, i, i.type, i.description, ['Open', 'Investigating', 'Closed'])),
    ...complaints.map(c => caseRow('Complaint', 'complaints', c.complaint_id, c, c.subject, c.message, ['Open', 'In Review', 'Resolved']))
  ];

  $('caseRows').innerHTML = rows.join('');
  $('emptyCases').hidden = rows.length !== 0;

  if (complaintResult.error || incidentResult.error) {
    showMsg($('staffNotice'), 'Some incident or complaint records could not be loaded.', 'error');
  }
}

// Buong report + sino ang humawak ng padala, hakbang por hakbang
async function openCaseDialog(table, id) {
  const item = staffCases[table + ':' + id];
  if (!item) return;

  let dialog = $('caseDialog');
  if (!dialog) {
    dialog = document.createElement('dialog');
    dialog.id = 'caseDialog';
    dialog.style.maxWidth = '680px';
    document.body.appendChild(dialog);
    dialog.addEventListener('click', event => {
      if (event.target.id === 'caseClose') dialog.close();
      if (event.target.id === 'caseSave') saveCaseOutcome();
    });
  }

  const isIncident = table === 'incidents';
  const report = isIncident ? item.description : item.message;
  const choices = isIncident ? ['Open', 'Investigating', 'Closed'] : ['Open', 'In Review', 'Resolved'];

  dialog.dataset.table = table;
  dialog.dataset.id = id;
  dialog.innerHTML = '<p class="muted">Loading case details...</p>';
  dialog.showModal();

  const { data: events, error } = await sb.from('tracking_events')
    .select('status, location, notes, created_at, users(full_name)')
    .eq('shipment_id', item.shipment_id)
    .order('created_at', { ascending: true });

  const list = events || [];
  const before = list.filter(e => !(isIncident && e.status === item.type));
  const last = before[before.length - 1];

  const trace = last
    ? `<div class="notice-box warn-box">Last recorded step before this report: <strong>${esc(last.status)}</strong>
       by <strong>${esc(last.users?.full_name || 'System')}</strong> on ${formatDate(last.created_at)}.</div>`
    : '';

  const history = error
    ? '<p class="msg error">Could not load the tracking history.</p>'
    : '<ol class="timeline">' + list.map(e => `<li>
        <div class="tl-head"><strong>${esc(e.status)}</strong><span class="muted">${formatDate(e.created_at)}</span></div>
        <p class="muted">By ${esc(e.users?.full_name || 'System')}</p>
        ${e.location ? `<p>📍 ${esc(e.location)}</p>` : ''}
        ${e.notes && e.notes !== e.location ? `<p>${esc(e.notes)}</p>` : ''}
      </li>`).join('') + '</ol>';

  dialog.innerHTML = `
    <h2>${isIncident ? 'Incident' : 'Complaint'}: ${esc(item.shipments?.tracking_no || '—')}</h2>
    <p class="muted">Reported ${formatDate(item.created_at)} · Shipment status: ${esc(item.shipments?.status || '—')}</p>

    <h3>${esc(isIncident ? item.type + ' report' : item.subject)}</h3>
    <p>${esc(report && report.trim() ? report : 'The reporter did not write any details.')}</p>
    ${trace}

    <h3 style="margin-top:1.25rem">Shipment history</h3>
    ${history}

    <h3 style="margin-top:1.25rem">Outcome</h3>
    <label for="caseStatus">Status</label>
    <select id="caseStatus">${choices.map(c => `<option ${c === item.status ? 'selected' : ''}>${esc(c)}</option>`).join('')}</select>
    <label for="caseNote">What happened (required to close the case)</label>
    <textarea id="caseNote" maxlength="500">${esc(item.resolution_note || '')}</textarea>

    <div class="row" style="margin-top:1rem">
      <button class="btn" id="caseSave" type="button">Save outcome</button>
      <button class="btn secondary" id="caseClose" type="button">Close</button>
    </div>
    <p id="caseMsg" class="msg" hidden></p>`;
}

async function saveCaseOutcome() {
  const dialog = $('caseDialog');
  const table = dialog.dataset.table;
  const idColumn = table === 'incidents' ? 'incident_id' : 'complaint_id';
  const status = $('caseStatus').value;
  const note = $('caseNote').value.trim();

  if (['Closed', 'Resolved'].includes(status) && !note) {
    return showMsg($('caseMsg'), 'Write what happened before closing this case.', 'error');
  }

  const { error } = await sb.from(table)
    .update({ status, resolution_note: note || null })
    .eq(idColumn, dialog.dataset.id);

  if (error) return showMsg($('caseMsg'), 'Could not save: ' + error.message, 'error');

  dialog.close();
  showMsg($('staffNotice'), 'Case updated.', 'ok');
  await loadCases();
  renderStats();
}

// Dropdown ng status + Save button (Operations Manager lang)
function renderCaseStatus(table, recordId, status, choices) {
  if (STAFF_ROLE !== 'Operations Manager') return esc(status);

  const options = choices
    .map(choice => `<option ${choice === status ? 'selected' : ''}>${esc(choice)}</option>`)
    .join('');

  return `<div class="row">
    <select data-case-status="${esc(table)}" data-id="${esc(recordId)}" aria-label="Case status">${options}</select>
    <button class="btn small secondary" data-action="save-case" data-table="${esc(table)}" data-id="${esc(recordId)}">Save</button>
  </div>`;
}

// Pag-click ng "View details" o "Save" sa case
async function handleCaseUpdate(event) {
  const view = event.target.closest('button[data-action="view-case"]');
  if (view) return openCaseDialog(view.dataset.table, view.dataset.id);

  const button = event.target.closest('button[data-action="save-case"]');
  if (!button) return;

  const notice = $('staffNotice');
  const select = button.parentElement.querySelector('[data-case-status]');
  const table = button.dataset.table;
  const idColumn = table === 'incidents' ? 'incident_id' : 'complaint_id';

  const { error } = await sb.from(table).update({ status: select.value }).eq(idColumn, button.dataset.id);

  if (error) return showMsg(notice, 'Could not update case: ' + error.message, 'error');
  showMsg(notice, 'Case status updated.', 'ok');
  await loadCases();
}


/* =====================================================================
   10. ADMIN (staff accounts, warehouses, audit log)
   ===================================================================== */

async function loadAdminData() {
  const notice = $('staffNotice');

  const [userResult, roleResult, warehouseResult, auditResult, requestResult] = await Promise.all([
    sb.from('users').select('user_id, full_name, email, employee_no, status, role_id, warehouse_id, created_at').order('full_name'),
    sb.from('roles').select('role_id, role_name').order('role_name'),
    sb.from('warehouses').select('warehouse_id, name').order('name'),
    sb.from('audit_logs')
      .select('log_id, user_id, action, table_name, record_id, created_at')
      .order('created_at', { ascending: false })
      .limit(50),
    sb.from('password_reset_requests')
      .select('request_id, user_id, employee_no, message, created_at')
      .eq('status', 'pending')
      .order('created_at', { ascending: true })
  ]);

  if (userResult.error || roleResult.error || warehouseResult.error) {
    showMsg(notice, 'Could not load administrator data.', 'error');
    return;
  }

  staffRoles = roleResult.data || [];
  staffWarehouses = warehouseResult.data || [];

  // Staff lang ang ipapakita. Hindi kasama ang mga Customer.
  const staffUsers = (userResult.data || []).filter(user => roleNameOf(user.role_id) !== 'Customer');
  staffAdminUsers = staffUsers;
  staffUserCount = staffUsers.filter(user => user.status !== 'pending').length;   // hindi kasama ang pending
  $('adminRoleFilter').innerHTML = '<option value="">All departments</option>' + staffRoles
    .filter(role => role.role_name !== 'Customer')
    .map(role => `<option value="${esc(role.role_id)}">${esc(role.role_name)}</option>`)
    .join('');
  filterAdminUsers();
  renderPasswordResetRequests(requestResult.data || [], staffUsers);

  // Dropdown ng "Create staff account" form (walang Customer)
  $('newStaffRole').innerHTML = staffRoles
    .filter(role => role.role_name !== 'Customer')
    .map(role => `<option value="${role.role_id}">${esc(role.role_name)}</option>`)
    .join('');
  $('newStaffWarehouse').innerHTML = '<option value="">Not assigned</option>' + staffWarehouses
    .map(w => `<option value="${esc(w.warehouse_id)}">${esc(w.name)}</option>`)
    .join('');
  updateStaffWarehouseField();

  // Audit log
  const auditRows = auditResult.data || [];

  // Pangalan ng gumawa ng pagbabago (galing sa listahan ng users)
  const people = new Map((userResult.data || []).map(u =>
    [u.user_id, u.employee_no ? `${u.full_name} (${u.employee_no})` : u.full_name]));
  const whoIs = id => id ? (people.get(id) || 'Unknown user') : 'System';
  $('auditRows').innerHTML = auditRows.map(log => `<tr>
    <td>${formatDate(log.created_at)}</td>
    <td>${esc(whoIs(log.user_id))}</td>
    <td>${esc(log.action)}</td>
    <td>${esc(log.table_name)}</td>
    <td>${esc(log.record_id || '—')}</td>
  </tr>`).join('');
  $('emptyAudit').hidden = auditRows.length > 0;

  if (auditResult.error) {
    showMsg(notice, 'Could not load audit log: ' + auditResult.error.message, 'error');
  }
  if (requestResult.error) {
    showMsg(notice, 'Could not load password reset requests: ' + requestResult.error.message, 'error');
  }
}

// Hanapin ang pangalan ng role gamit ang role_id
function roleNameOf(roleId) {
  const role = staffRoles.find(r => Number(r.role_id) === Number(roleId));
  return role ? role.role_name : '';
}

function updateStaffWarehouseField() {
  const required = roleNameOf(Number($('newStaffRole').value)) === 'Warehouse Staff';
  $('newStaffWarehouseField').hidden = !required;
  $('newStaffWarehouse').required = required;
  if (!required) $('newStaffWarehouse').value = '';
}

function filterAdminUsers() {
  const query = $('adminUserSearch').value.trim().toLowerCase();
  const roleId = $('adminRoleFilter').value;
  const status = $('adminStatusFilter').value;
  const filteredUsers = staffAdminUsers.filter(user => {
    const roleName = roleNameOf(user.role_id);
    const warehouseName = staffWarehouses.find(warehouse => warehouse.warehouse_id === user.warehouse_id)?.name || '';
    const searchable = [user.full_name, user.employee_no, user.email, roleName, warehouseName]
      .join(' ').toLowerCase();
    return (!query || searchable.includes(query))
      && (!roleId || Number(user.role_id) === Number(roleId))
      && (!status || user.status === status);
  });

  renderAdminUsers(filteredUsers);
  $('adminUserCount').textContent = `${filteredUsers.length} of ${staffAdminUsers.length} employees`;
  $('emptyAdminUsers').hidden = filteredUsers.length > 0;
}

// ----- GUMAWA NG STAFF ACCOUNT -----
// Dumadaan sa Edge Function na "create-staff" dahil ang service_role key
// ay HINDI puwedeng ilagay sa browser code.
// Ang SERVER ang gumagawa ng Employee ID (hal. DSP-001) at random na temporary password.
// Ang password ay HINDI ibinabalik sa admin. Makikita ito ng empleyado sa sign-in page.
async function createStaff(event) {
  event.preventDefault();

  const message = $('createStaffMsg');
  const button = event.target.querySelector('button[type="submit"]');

  const full_name = $('newStaffName').value.trim();
  const role_id = Number($('newStaffRole').value);
  const warehouse_id = roleNameOf(role_id) === 'Warehouse Staff'
    ? ($('newStaffWarehouse').value || null)
    : null;   // warehouse ay para sa Warehouse Staff lang

  // Pag-check bago ipadala
  if (!full_name) return showMsg(message, "Enter the employee's full name.", 'error');

  if (roleNameOf(role_id) === 'Warehouse Staff' && !warehouse_id) {
    return showMsg(message, 'Warehouse Staff must be assigned to a warehouse.', 'error');
  }

  button.disabled = true;
  const { data, error } = await sb.functions.invoke('create-staff', {
    body: { full_name, role_id, warehouse_id }
  });
  button.disabled = false;

  // Kunin ang totoong mensahe ng error mula sa function
  if (error || data?.error) {
    let text = data?.error || error.message;
    try { text = (await error.context.json()).error || text; } catch (e) { /* walang detalye */ }
    return showMsg(message, 'Could not create account: ' + text, 'error');
  }

  // Employee ID lang ang ipinapakita. Ang temporary password ay lalabas sa sign-in page ng empleyado.
  event.target.reset();
  showMsg(message,
    `Account created for ${full_name}. Employee ID: ${data.employee_no}. ` +
    `Give this ID to the manager. The account stays pending and is deleted if the password is not changed within ${data.expires_in_minutes} minutes.`,
    'ok');
  await loadAdminData();
}

// Gaano katagal bago ma-delete ang pending account na hindi nagpalit ng password
const PENDING_MINUTES = 20;

function pendingMinutesLeft(createdAt) {
  const left = PENDING_MINUTES * 60000 - (Date.now() - new Date(createdAt).getTime());
  return Math.max(0, Math.ceil(left / 60000));
}

function pendingLabel(createdAt) {
  const minutes = pendingMinutesLeft(createdAt);
  return minutes > 0 ? `Pending · expires in ${minutes} min` : 'Pending · expiring...';
}

// Table ng staff. Ang department (role) at warehouse ay nakapirmi (text lang). Status lang ang puwedeng baguhin.
function renderAdminUsers(users) {
  $('adminUsers').innerHTML = users.map(user => {

    const roleName = roleNameOf(user.role_id);

    // Warehouse ay para sa Warehouse Staff lang. Ang iba ay "—".
    const warehouseName = roleName === 'Warehouse Staff'
      ? (staffWarehouses.find(w => w.warehouse_id === user.warehouse_id)?.name || 'Not assigned')
      : '—';

    const nameCell = `<td><span class="admin-user-name">${esc(user.full_name)}</span><small class="admin-user-email">${esc(user.email)}</small></td>`;

    // Pending: tingin lang. Hindi puwedeng galawin hangga't hindi pa napapalitan ang password.
    if (user.status === 'pending') {
      return `<tr data-user-id="${esc(user.user_id)}">
        ${nameCell}
        <td>${esc(user.employee_no || 'Not assigned')}</td>
        <td>${esc(roleName)}</td>
        <td>${esc(warehouseName)}</td>
        <td><span class="pill st-created pending-timer" data-created="${esc(user.created_at)}">${esc(pendingLabel(user.created_at))}</span></td>
        <td></td>
      </tr>`;
    }

    const statusOptions = ['active', 'inactive', 'locked'].map(status => {
      const selected = user.status === status ? 'selected' : '';
      return `<option ${selected}>${status}</option>`;
    }).join('');

    return `<tr data-user-id="${esc(user.user_id)}">
      ${nameCell}
      <td>${esc(user.employee_no || 'Not assigned')}</td>
      <td>${esc(roleName)}</td>
      <td>${esc(warehouseName)}</td>
      <td><select class="user-status" aria-label="Status for ${esc(user.full_name)}">${statusOptions}</select></td>
      <td><button class="btn small secondary" data-action="save-user">Save</button></td>
    </tr>`;
  }).join('');
}

// Ina-update ang "expires in N min" at nire-reload ang listahan kapag expired na
setInterval(() => {
  const timers = document.querySelectorAll('.pending-timer');
  if (!timers.length) return;

  let expired = false;
  timers.forEach(el => {
    el.textContent = pendingLabel(el.dataset.created);
    if (pendingMinutesLeft(el.dataset.created) === 0) expired = true;
  });
  if (expired) loadAdminData();
}, 15000);

function renderPasswordResetRequests(requests, users) {
  const people = new Map(users.map(user => [user.user_id, user]));
  $('resetRequests').innerHTML = requests.map(request => {
    const employee = people.get(request.user_id);
    return `<tr data-request-id="${esc(request.request_id)}" data-user-id="${esc(request.user_id)}">
      <td>${esc(employee?.full_name || 'Employee')}</td>
      <td>${esc(request.employee_no)}</td>
      <td>${esc(request.message || 'No message provided')}</td>
      <td>${formatDate(request.created_at)}</td>
      <td><div class="staff-reset-actions">
        <button class="btn small" data-action="reset-request" type="button">Reset</button>
        <button class="btn small secondary" data-action="reject-reset" type="button">Dismiss</button>
      </div></td>
    </tr>`;
  }).join('');
  $('emptyResetRequests').hidden = requests.length > 0;
}

async function handlePasswordResetRequest(event) {
  const button = event.target.closest('button[data-action]');
  if (!button) return;

  const row = button.closest('tr');
  const requestId = row.dataset.requestId;
  const userId = row.dataset.userId;
  const isReset = button.dataset.action === 'reset-request';
  const isComplete = button.dataset.action === 'complete-reset';
  const prompt = isReset
    ? 'Reset this employee’s password now? Proceed only after verifying their identity.'
    : isComplete
      ? 'Confirm the password was already reset and handed to the employee. This only closes the request; it will not change the password.'
      : 'Dismiss this password reset request?';
  if (!isReset && !window.confirm(prompt)) return;

  button.disabled = true;
  const { data, error } = await sb.functions.invoke('create-staff', {
    body: isReset
      ? { action: 'reset', user_id: userId, request_id: requestId }
      : isComplete
        ? { action: 'complete', request_id: requestId }
        : { action: 'reject', request_id: requestId }
  });

  if (error || data?.error) {
    button.disabled = false;
    let detail = data?.error || error?.message || 'Unknown error.';
    try {
      const responseBody = await error?.context?.json();
      detail = responseBody?.error || responseBody?.message || detail;
    } catch {}
    return showMsg($('staffNotice'), 'Could not process reset request: ' + detail, 'error');
  }

  if (isReset) {
    showMsg($('staffNotice'), `Password reset started for ${data.full_name} (${data.employee_no}). The employee types their Employee ID on the sign-in page with the password empty to see a temporary password for 10 seconds, then must choose a new password. It expires in ${data.expires_in_minutes} minutes.`, 'ok');
  } else if (isComplete) {
    showMsg($('staffNotice'), 'Reset request marked complete. The password was not changed again.', 'ok');
  } else {
    showMsg($('staffNotice'), 'Password reset request dismissed.', 'ok');
  }
  await loadAdminData();
}

// Pag-click ng "Save" sa user
async function handleUserUpdate(event) {
  const button = event.target.closest('button[data-action="save-user"]');
  if (!button) return;

  const notice = $('staffNotice');
  const row = button.closest('tr');
  const status = row.querySelector('.user-status').value;

  // Bawal i-deactivate ang sariling account (para hindi ma-lock out ang admin)
  if (row.dataset.userId === staffProfile.user_id && status !== 'active') {
    return showMsg(notice, 'You cannot deactivate your own account.', 'error');
  }

  const { error } = await sb.from('users').update({ status }).eq('user_id', row.dataset.userId);

  if (error) return showMsg(notice, 'Could not update user: ' + error.message, 'error');
  const user = staffAdminUsers.find(item => item.user_id === row.dataset.userId);
  if (user) user.status = status;
  filterAdminUsers();
  showMsg(notice, 'User account updated.', 'ok');
}


/* =====================================================================
   11. WAREHOUSE (administrator)
   ===================================================================== */

// Gumawa ng bagong warehouse
async function createWarehouse(event) {
  event.preventDefault();

  const message = $('warehouseCreateMsg');
  const name = $('warehouseName').value.trim();
  const address = $('warehouseAddress').value.trim();
  const button = event.target.querySelector('button[type="submit"]');

  if (!name || !address) return showMsg(message, 'Enter both the warehouse name and address.', 'error');

  button.disabled = true;
  const { error } = await sb.from('warehouses').insert({ name, address });
  button.disabled = false;

  if (error) return showMsg(message, 'Could not add warehouse: ' + error.message, 'error');

  event.target.reset();
  showMsg(message, 'Warehouse added.', 'ok');
  await loadAdminData();
}


/* =====================================================================
   14. OVERVIEW (dagdag na laman bawat role)
   Dispatcher: shipments na kailangan ng rider
   Warehouse:  paparating at nakaimbak
   Finance:    mga bayad na hinihintay at delivered na walang bayad
   Manager:    shipments ayon sa status at performance ng rider
   ===================================================================== */

// Gumagawa ng table. columns = mga pamagat, rows = HTML ng mga <tr>
function simpleTable(columns, rows, emptyText) {
  if (!rows.length) return `<p class="muted">${esc(emptyText)}</p>`;
  return `<div class="table-wrap"><table>
    <thead><tr>${columns.map(c => `<th>${esc(c)}</th>`).join('')}</tr></thead>
    <tbody>${rows.join('')}</tbody></table></div>`;
}

async function renderRoleExtras() {
  if (STAFF_ROLE === 'Administrator') return;

  const overview = document.querySelector('[data-staff-panel="overview"]');
  if (!overview || !$('stats')) return;

  // Alisin ang lumang pangkalahatang listahan ng paalala
  overview.querySelector('.check-list')?.closest('.panel')?.remove();

  let host = $('overviewExtra');
  if (!host) {
    host = document.createElement('div');
    host.id = 'overviewExtra';
    $('stats').after(host);
  }

  if (STAFF_ROLE === 'Dispatcher') host.innerHTML = dispatcherOverview();
  else if (STAFF_ROLE === 'Warehouse Staff') host.innerHTML = warehouseOverview();
  else if (STAFF_ROLE === 'Finance Officer') host.innerHTML = financeOverview();
  else if (STAFF_ROLE === 'Operations Manager') {
    host.innerHTML = managerOverview();
    await loadPerformance();
  }
}

// ----- DISPATCHER: ano ang kailangan ng rider -----
function dispatcherOverview() {
  const hasActive = id => staffActive.some(a => a.shipment_id === id);

  // Bagong booking o nasa warehouse na walang rider, o bigo ang delivery
  const queue = staffShipments.filter(s =>
    (['Created', 'At Warehouse'].includes(s.status) && !hasActive(s.shipment_id)) ||
    s.status === 'Failed Delivery');

  const rows = queue.slice(0, 8).map(s => `<tr>
    <td><strong>${esc(s.tracking_no)}</strong></td>
    <td>${esc(s.recipient_name)}</td>
    <td>${statusPill(s.status)}</td>
    <td>${esc((hasActive(s.shipment_id) && staffAssignments[s.shipment_id]) || 'Not assigned')}</td>
    <td><button class="btn small" data-action="assign" data-id="${esc(s.shipment_id)}">Assign rider</button></td>
  </tr>`);

  return `<div class="panel">
    <h2>Needs a rider</h2>
    <p class="muted">New bookings for pickup, packages waiting at the warehouse, and failed deliveries to retry.</p>
    ${simpleTable(['Tracking', 'Recipient', 'Status', 'Current rider', ''], rows, 'All caught up. Nothing is waiting for a rider.')}
  </div>`;
}

// ----- WAREHOUSE: paparating at nakaimbak -----
function warehouseOverview() {
  // Incoming = kinuha na ng rider (Picked Up) o papunta na sa warehouse (In Transit)
  const rowsFor = (statuses, makeButton) => staffShipments
    .filter(s => statuses.includes(s.status)).slice(0, 8)
    .map(s => `<tr>
      <td><strong>${esc(s.tracking_no)}</strong></td>
      <td>${esc(s.recipient_name)}</td>
      <td>${statusPill(s.status)}</td>
      <td>${makeButton(s)}</td>
    </tr>`);

  const receive = s => `<button class="btn small" data-action="receive" data-id="${esc(s.shipment_id)}">Receive</button>`;
  const report = s => `<button class="btn small danger" data-action="report" data-id="${esc(s.shipment_id)}" data-track="${esc(s.tracking_no)}">Report issue</button>`;

  return `<div class="split">
    <div class="panel">
      <h2>Arriving soon</h2>
      <p class="muted">Picked up by a rider or on the way to warehouse. Receive each one when it arrives.</p>
      ${simpleTable(['Tracking', 'Recipient', 'Status', ''], rowsFor(['Picked Up', 'In Transit'], receive), 'Nothing is on its way right now.')}
    </div>
    <div class="panel">
      <h2>Stored in warehouse</h2>
      <p class="muted">Waiting for the dispatcher to assign a rider.</p>
      ${simpleTable(['Tracking', 'Recipient', 'Status', ''], rowsFor(['At Warehouse'], report), 'The warehouse is empty.')}
    </div>
  </div>`;
}

// ----- FINANCE: mga dapat habulin -----
function financeOverview() {
  const pending = staffPayments.filter(p => p.status === 'Pending').slice(0, 8).map(p => `<tr>
    <td><strong>${esc(p.shipments?.tracking_no || '—')}</strong></td>
    <td>${peso(p.amount)}</td>
    <td>${esc(p.method)}</td>
    <td><button class="btn small" data-pay="paid" data-id="${esc(p.payment_id)}">Mark paid</button></td>
  </tr>`);

  // Delivered na pero walang naitalang bayad
  const billed = new Set(staffPayments.map(p => p.shipment_id));
  const unbilled = staffShipments
    .filter(s => s.status === 'Delivered' && !billed.has(s.shipment_id)).slice(0, 8)
    .map(s => `<tr>
      <td><strong>${esc(s.tracking_no)}</strong></td>
      <td>${esc(s.recipient_name)}</td>
      <td><button class="btn small secondary" data-action="bill" data-id="${esc(s.shipment_id)}">Record payment</button></td>
    </tr>`);

  return `<div class="split">
    <div class="panel">
      <h2>Waiting for payment</h2>
      <p class="muted">Confirm the money was received, then mark it as paid.</p>
      ${simpleTable(['Tracking', 'Amount', 'Method', ''], pending, 'No pending payments.')}
    </div>
    <div class="panel">
      <h2>Delivered, no payment recorded</h2>
      <p class="muted">These shipments are done but have no payment yet.</p>
      ${simpleTable(['Tracking', 'Recipient', ''], unbilled, 'Every delivered shipment has a payment record.')}
    </div>
  </div>`;
}

// ----- MANAGER: ulat -----
const STATUS_ORDER = ['Created', 'Picked Up', 'In Transit', 'At Warehouse', 'Out for Delivery', 'Delivered', 'Failed Delivery', 'Lost', 'Suspicious', 'Cancelled'];
const STATUS_COLORS = {
  'Created': '#8ea4b8', 'Picked Up': '#12a3b5', 'In Transit': '#2563eb', 'At Warehouse': '#7c5ce0',
  'Out for Delivery': '#f5b83d', 'Delivered': '#1f8a4c', 'Failed Delivery': '#c0392b', 'Lost': '#8f1d17',
  'Suspicious': '#e0701b', 'Cancelled': '#9aa7b4'
};

function managerOverview() {
  const total = staffShipments.length;
  const countOf = status => staffShipments.filter(s => s.status === status).length;
  const colorOf = status => STATUS_COLORS[status] || '#8ea4b8';

  // Pipeline: mula booking hanggang doorstep
  const pipeline = ['Created', 'Picked Up', 'In Transit', 'At Warehouse', 'Out for Delivery', 'Delivered'];
  const steps = pipeline.map(status => `<div class="pipe-step" style="--c:${colorOf(status)}">
      <strong>${countOf(status)}</strong><span>${esc(status)}</span></div>`).join('');

  // Donut chart
  let from = 0;
  const slices = STATUS_ORDER.filter(s => countOf(s) > 0).map(s => {
    const to = from + (countOf(s) / total) * 100;
    const part = `${colorOf(s)} ${from}% ${to}%`;
    from = to;
    return part;
  });
  const legend = STATUS_ORDER.map(s => {
    const n = countOf(s);
    const percent = total ? Math.round((n / total) * 100) : 0;
    return `<li style="--c:${colorOf(s)}"><i></i>${esc(s)}<span><strong>${n}</strong> · ${percent}%</span></li>`;
  }).join('');

  const problems = countOf('Failed Delivery') + countOf('Lost') + countOf('Suspicious');

  return `
    <div class="panel">
      <h2>Delivery pipeline</h2>
      <p class="muted">Where shipments are right now, from booking to doorstep.</p>
      <div class="pipeline">${steps}</div>
    </div>

    <div class="split">
      <div class="panel">
        <h2>Shipments by status</h2>
        <p class="muted">All shipments across the operation.</p>
        <div class="status-chart">
          <div class="donut" style="background:conic-gradient(${slices.join(',') || '#e1e8ee 0 100%'})">
            <div class="donut-center"><strong>${total}</strong><span>shipments</span></div>
          </div>
          <ul class="legend">${legend}</ul>
        </div>
      </div>

      <div class="panel">
        <h2>Needs attention</h2>
        <p class="muted">Items that need a manager's review.</p>
        <ul class="attention">
          <li style="--c:var(--danger)"><div>Open complaints &amp; incidents</div>
            <div class="row"><strong>${openCaseCount}</strong>
            <button class="btn small" data-action="goto" data-tab="cases">Review</button></div></li>
          <li style="--c:var(--signal)"><div>Failed, lost or suspicious shipments</div>
            <div class="row"><strong>${problems}</strong>
            <button class="btn small secondary" data-action="goto" data-tab="shipments">View</button></div></li>
          <li style="--c:var(--route)"><div>Waiting for pickup</div>
            <div class="row"><strong>${countOf('Created')}</strong>
            <button class="btn small secondary" data-action="goto" data-tab="shipments">View</button></div></li>
        </ul>
      </div>
    </div>

    <div class="panel">
      <h2>Rider performance</h2>
      <p class="muted">Completed deliveries and failed attempts per rider.</p>
      <div id="performanceBox"><p class="muted">Loading...</p></div>
    </div>`;
}

// Bilang ng delivered (galing sa proof) at failed (galing sa tracking events) bawat rider
async function loadPerformance() {
  const box = $('performanceBox');
  if (!box) return;

  const [proofResult, failResult] = await Promise.all([
    sb.from('delivery_proof').select('rider_id, riders(user_id, users(full_name))'),
    sb.from('tracking_events').select('created_by, users(full_name)').eq('status', 'Failed Delivery')
  ]);

  if (proofResult.error || failResult.error) {
    box.innerHTML = '<p class="msg error">Could not load rider performance.</p>';
    return;
  }

  const stats = new Map();
  const entry = (id, name) => {
    if (!stats.has(id)) stats.set(id, { name, delivered: 0, failed: 0 });
    return stats.get(id);
  };

  (proofResult.data || []).forEach(p => {
    if (p.riders) entry(p.riders.user_id, p.riders.users?.full_name || 'Rider').delivered++;
  });
  (failResult.data || []).forEach(e => {
    entry(e.created_by, e.users?.full_name || 'Rider').failed++;
  });

  const rows = [...stats.values()]
    .sort((a, b) => b.delivered - a.delivered)
    .map(r => {
      const attempts = r.delivered + r.failed;
      const rate = attempts ? Math.round((r.delivered / attempts) * 100) + '%' : '—';
      return `<tr><td>${esc(r.name)}</td><td>${r.delivered}</td><td>${r.failed}</td><td>${rate}</td></tr>`;
    });

  box.innerHTML = simpleTable(['Rider', 'Delivered', 'Failed', 'Success rate'], rows, 'No completed deliveries yet.');
}

// ----- Mga button sa Overview (isang listener para sa lahat) -----
function handleOverviewClick(event) {
  if (event.target.closest('button[data-pay]')) return handlePaymentAction(event);

  const button = event.target.closest('button[data-action]');
  if (!button) return;

  const id = button.dataset.id;
  const action = button.dataset.action;

  if (action === 'assign') goToAssign(id);
  else if (action === 'receive') receiveShipment(id, button);
  else if (action === 'report') openReportDialog(id, button.dataset.track);
  else if (action === 'goto') selectStaffTab(button.dataset.tab);
  else if (action === 'bill') {
    selectStaffTab('payments');
    const select = $('paymentShipment');
    if (select) select.value = id;
    fillPaymentAmount();
  }
}


/* =====================================================================
   12. TRACKING DIALOG
   ===================================================================== */

// Isara ang tracking window (may "?" dahil wala ito sa administrator page)
$('closeTracking')?.addEventListener('click', () => {
  $('trackingDialog').close();
});


/* =====================================================================
   13. KEYBOARD SA MGA TAB (arrow keys, Home, End)
   ===================================================================== */
(function () {
  const tablist = document.querySelector('#staffTabs');
  if (!tablist) return;

  const visibleTabs = () =>
    [...tablist.querySelectorAll('[role="tab"]')].filter(t => !t.hidden);

  function syncTabindex() {
    visibleTabs().forEach(t =>
      t.tabIndex = t.getAttribute('aria-selected') === 'true' ? 0 : -1
    );
  }

  function revealSelected() {
    const sel = tablist.querySelector('[aria-selected="true"]');
    if (sel) sel.scrollIntoView({ inline: 'center', block: 'nearest', behavior: 'smooth' });
  }

  tablist.addEventListener('keydown', (e) => {
    const tabs = visibleTabs();
    const i = tabs.indexOf(document.activeElement);
    if (i === -1) return;

    let next;
    if (e.key === 'ArrowRight') next = tabs[(i + 1) % tabs.length];
    else if (e.key === 'ArrowLeft') next = tabs[(i - 1 + tabs.length) % tabs.length];
    else if (e.key === 'Home') next = tabs[0];
    else if (e.key === 'End') next = tabs[tabs.length - 1];
    else return;

    e.preventDefault();
    next.focus();
    next.click();
  });

  // Walang sariling click listener dito; nakikinig lang sa pagbabago ng aria-selected
  new MutationObserver(() => { syncTabindex(); revealSelected(); }).observe(tablist, {
    subtree: true, attributes: true, attributeFilter: ['aria-selected', 'hidden']
  });

  syncTabindex();
})();