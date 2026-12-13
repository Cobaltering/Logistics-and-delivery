// auth.js - login, logout, proteksyon ng page, at maliliit na tulong na gamit ng lahat ng page
// Pagkakasunod ng script sa bawat page: Supabase CDN -> supabaseClient.js -> auth.js
//
// PAALALA: Taga-redirect lang ang page guard (para sa ginhawa).
// Ang TOTOONG seguridad ay ang RLS policies sa database.


// =====================================================
// 1. HOME PAGE NG BAWAT ROLE
// Dito pupunta ang bawat role pagkatapos mag-login. Dito magdagdag o magpalit ng role.
// =====================================================
const ROLE_HOME = {
  'Customer':           'customer/dashboard.html',
  'Delivery Rider':     'rider/dashboard.html',
  'Warehouse Staff':    'warehouse/dashboard.html',
  'Dispatcher':         'dispatcher/dashboard.html',
  'Operations Manager': 'manager/dashboard.html',
  'Finance Officer':    'finance/dashboard.html',
  'Administrator':      'administrator/dashboard.html'
};


// =====================================================
// 2. TULONG SA PATH
// Ang mga page na nasa loob ng folder ay kailangan ng "../" para makabalik sa main folder.
// Nilalagay ito sa body tag ng page: <body data-root="../">
// =====================================================
function root() {
  return document.body.dataset.root || './';
}


// =====================================================
// 3. KUNIN ANG USER NA NAKA-LOGIN
// Ibabalik ang profile ng user: ID, pangalan, email, employee number, role, at must change password flag
// o null kung hindi naka-login / hindi active ang account.
// =====================================================
async function getProfile() {

  // May naka-login ba?
  const { data: sessionData } = await sb.auth.getSession();
  const session = sessionData.session;
  if (!session) return null;

  // Kunin ang row ng user sa users table (kasama ang must change password flag)
  let { data, error } = await sb
    .from('users')
    .select('user_id, full_name, email, employee_no, status, must_change_password, roles(role_name)')
    .eq('user_id', session.user.id)
    .single();

  // Kung wala pa ang column (hindi pa napatakbo ang SQL 07), gamitin ang luma para hindi ma-lock out ang lahat
  if (error) {
    ({ data, error } = await sb
      .from('users')
      .select('user_id, full_name, email, employee_no, status, roles(role_name)')
      .eq('user_id', session.user.id)
      .single());
  }
  if (error || !data) return null;

  // Bawal pumasok ang inactive o locked na account.
  // Ang "pending" (bagong account) ay pinapapasok LANG para magpalit ng password.
  const isNewAccount = data.status === 'pending' && data.must_change_password === true;
  if (data.status !== 'active' && !isNewAccount) {
    await sb.auth.signOut();
    return null;
  }

  return {
    user_id:     data.user_id,
    full_name:   data.full_name,
    email:       data.email,
    employee_no: data.employee_no,
    role_name:   data.roles.role_name,
    must_change: data.must_change_password === true
  };
}


// =====================================================
// 4. PAGE GUARD (BANTAY NG PAGE)
// Ilagay sa taas ng bawat protektadong page:
//    const me = await requireRole(['Customer']);
// Hindi naka-login        -> login page
// Kailangang magpalit ng password -> change-password page
// Maling role             -> sarili nilang dashboard
// Tama                    -> ipapakita ang page at ibabalik ang user
// =====================================================
async function requireRole(allowedRoles) {
  const me = await getProfile();

  if (!me) {
    location.replace(root() + 'login.html');
    return null;
  }

  // Bagong account o na-reset ang password: pumili muna ng sariling password
  if (me.must_change) {
    location.replace(root() + 'change-password.html');
    return null;
  }

  if (!allowedRoles.includes(me.role_name)) {
    location.replace(root() + ROLE_HOME[me.role_name]);
    return null;
  }

  document.body.classList.remove('guarded');   // ipakita ang page
  return me;
}


// =====================================================
// 5. LOGIN
// Dito hinahati ang customer at staff. Customer normal email/password,
// staff naman Employee ID muna, tapos OTP verification bago mag-session.
// Customer: email ang tina-type.
// Staff: Employee ID (hal. DSP-001) ang tina-type.
// Ibabalik ang { ok: true, role } o { ok: false, message }
// =====================================================

// Domain ng panloob na "email" ng staff. DAPAT kapareho ng nasa create-staff function.
const STAFF_EMAIL_DOMAIN = 'staff.example.com';

// Kapag may "@" = email ng customer. Kung wala = Employee ID ng staff.
function loginEmailFor(identifier) {
  const value = identifier.trim();
  return value.includes('@') ? value : value.toLowerCase() + '@' + STAFF_EMAIL_DOMAIN;
}

// Master login: customer vs staff ang pinipili base sa may @ o Employee ID.
async function loginUser(identifier, password) {
  if (identifier.trim().includes('@')) {
    const { error } = await sb.auth.signInWithPassword({ email: identifier.trim(), password });
    if (error) return { ok: false, message: 'Incorrect email or password.' };
  } else {
    const { data, error } = await sb.functions.invoke('staff-login', {
      body: { employee_no: identifier.trim(), password }
    });

    if (error) {
      return { ok: false, message: 'Could not sign in. Check your ID or password.' };
    }
    if (data?.mfa_required) {
      return { ok: false, needsOtp: true, email: data.email, expiresIn: data.expires_in || 600 };
    }
    if (data?.error) {
      return { ok: false, message: 'Could not sign in. Check your ID or password.' };
    }
  }

  const me = await getProfile();
  if (!me) {
    return { ok: false, message: 'This account is inactive or locked. Contact an administrator.' };
  }

  return { ok: true, role: me.role_name };
}


// =====================================================
// 6. LOGOUT
// =====================================================
function confirmAction({ title, description, confirmLabel, cancelLabel = 'Cancel', tone = 'primary' }) {
  if (typeof HTMLDialogElement === 'undefined' || !HTMLDialogElement.prototype.showModal) {
    return Promise.resolve(window.confirm(`${title}\n\n${description}`));
  }

  const dialog = document.createElement('dialog');
  dialog.className = `confirm-dialog${tone === 'danger' ? ' is-danger' : ''}`;
  dialog.setAttribute('aria-labelledby', 'confirmDialogTitle');
  dialog.setAttribute('aria-describedby', 'confirmDialogDescription');
  dialog.innerHTML = `
    <div class="confirm-dialog-content">
      <h2 id="confirmDialogTitle"></h2>
      <p id="confirmDialogDescription"></p>
      <div class="confirm-dialog-actions">
        <button type="button" class="btn secondary" data-dialog-action="cancel" autofocus></button>
        <button type="button" class="btn" data-dialog-action="confirm"></button>
      </div>
    </div>
  `;
  dialog.querySelector('#confirmDialogTitle').textContent = title;
  dialog.querySelector('#confirmDialogDescription').textContent = description;
  dialog.querySelector('[data-dialog-action="cancel"]').textContent = cancelLabel;
  dialog.querySelector('[data-dialog-action="confirm"]').textContent = confirmLabel;
  document.body.appendChild(dialog);

  return new Promise(resolve => {
    dialog.addEventListener('close', () => {
      const confirmed = dialog.returnValue === 'confirm';
      dialog.remove();
      resolve(confirmed);
    }, { once: true });

    dialog.querySelector('[data-dialog-action="cancel"]').addEventListener('click', () => dialog.close());
    dialog.querySelector('[data-dialog-action="confirm"]').addEventListener('click', () => dialog.close('confirm'));
    dialog.addEventListener('click', event => {
      if (event.target === dialog) dialog.close();
    });
    dialog.showModal();
  });
}

// Verifies staff OTP; walang dashboard session hangga't hindi valid ang 6-digit code.
async function verifyStaffOtp(email, token) {
  if (!/^[0-9]{6}$/.test(token)) {
    return { ok: false, message: 'Enter the 6-digit verification code.' };
  }

  const { data, error } = await sb.auth.verifyOtp({ email, token, type: 'email' });
  if (error) {
    return { ok: false, message: 'The code is invalid or expired.' };
  }

  const me = await getProfile();
  if (!me) {
    await sb.auth.signOut();
    return { ok: false, message: 'This account is inactive or locked.' };
  }

  return { ok: true, role: me.role_name };
}

// Request ulit ng OTP para sa staff email. Pinapanatili ang 10-minuten expiry sa Supabase.
async function resendStaffOtp(email) {
  const { error } = await sb.auth.signInWithOtp({
    email,
    options: { shouldCreateUser: false }
  });
  if (error) return { ok: false, message: 'Could not resend the verification code. Try again later.' };
  return { ok: true };
}

async function logoutUser() {
  const confirmed = await confirmAction({
    title: 'Sign out?',
    description: 'You will be signed out of your account on this device.',
    confirmLabel: 'Sign out',
    tone: 'danger'
  });
  if (!confirmed) return;

  await sb.auth.signOut();
  location.replace(root() + 'login.html');
}


// =====================================================
// 7. REGISTER NG CUSTOMER
// Lahat ng nag-sign up ay "Customer". Ang database na ang kokopya
// ng dagdag na info sa users at customers table.
// =====================================================
async function registerCustomer({ full_name, contact_no, address, email, password }) {
  const { data, error } = await sb.auth.signUp({
    email,
    password,
    options: { data: { full_name, contact_no, address } }
  });

  if (error) {
    return { ok: false, message: error.message };
  }

  // Kapag walang session, kailangan munang i-confirm ng user ang email
  return { ok: true, needsConfirmation: !data.session };
}


// =====================================================
// 8. HINTAY BAGO MAKAPAG-RESEND
// Dini-disable ang button at nagbibilang pababa (60 segundo kung walang ibang bigay).
// =====================================================
function startResendCooldown(button, label, seconds = 60) {

  // Itigil muna ang bilang na tumatakbo pa sa button na ito
  if (button._resendCooldownTimer) {
    clearInterval(button._resendCooldownTimer);
  }

  let remaining = seconds;
  button.disabled = true;
  button.textContent = `${label} (${remaining}s)`;

  button._resendCooldownTimer = setInterval(() => {
    remaining--;

    // Tapos na ang oras: buksan ulit ang button
    if (remaining <= 0) {
      clearInterval(button._resendCooldownTimer);
      button._resendCooldownTimer = null;
      button.disabled = false;
      button.textContent = label;
      return;
    }

    button.textContent = `${label} (${remaining}s)`;
  }, 1000);
}


// =====================================================
// 9. MGA RULE NG PASSWORD (8 hanggang 20 characters)
// =====================================================

// Sinusuri ang bawat rule. Ibabalik ang true/false sa bawat isa.
function passwordRequirementStatus(pw) {
  return {
    length:    pw.length >= 8 && pw.length <= 20,
    uppercase: /[A-Z]/.test(pw),
    lowercase: /[a-z]/.test(pw),
    number:    /[0-9]/.test(pw),
    symbol:    /[^A-Za-z0-9]/.test(pw)
  };
}

// Nilalagyan ng tsek ang mga rule sa listahan sa page
function updatePasswordRequirements(pw, container) {
  const status = passwordRequirementStatus(pw);

  container.querySelectorAll('[data-password-rule]').forEach(item => {
    const met = status[item.dataset.passwordRule];
    const label = item.textContent.replace('✓', '').trim();

    item.classList.toggle('met', met);
    item.setAttribute('aria-label', `${label}: ${met ? 'met' : 'not met'}`);
    item.querySelector('span').textContent = met ? '✓' : '';
  });
}

// Ibabalik ang unang problema bilang text, o null kung ayos ang password
function passwordProblem(pw) {
  const status = passwordRequirementStatus(pw);

  if (!status.length)    return 'Password must be 8 to 20 characters.';
  if (!status.uppercase) return 'Add a capital letter (A to Z).';
  if (!status.lowercase) return 'Add a lowercase letter (a to z).';
  if (!status.number)    return 'Add a number (0 to 9).';
  if (!status.symbol)    return 'Add a symbol (for example ! or #).';
  return null;
}


// =====================================================
// 10. LIGTAS NA TEXT (proteksyon laban sa XSS)
// LAGING gamitin ang esc() sa text ng user bago ilagay sa innerHTML.
// =====================================================
function esc(value) {
  return String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}


// =====================================================
// 11. MALILIIT NA TULONG SA DISPLAY
// Mga helpers para sa status badge, petsa, at tracking timeline; reusable sa dashboards.
// =====================================================

// Badge ng status. "Out for Delivery" -> <span class="pill st-out-for-delivery">
function statusPill(status) {
  const cls = 'st-' + String(status).toLowerCase().replace(/\s+/g, '-');
  return `<span class="pill ${cls}">${esc(status)}</span>`;
}

// Petsa bilang text. Halimbawa: "Nov 2, 2026, 3:30 PM"
function formatDate(iso) {
  if (!iso) return '-';
  return new Date(iso).toLocaleString('en-PH', { dateStyle: 'medium', timeStyle: 'short' });
}

// Nagpapakita ng mensahe sa isang element. type = 'ok' o 'error'
function showMsg(el, text, type) {
  el.textContent = text;
  el.className = 'msg ' + (type || '');
  el.hidden = !text;
}

// Timeline ng tracking (pinakaluma ang una)
function renderTimeline(events, assignedRiderName = '') {
  if (!events.length) {
    return '<p class="muted">No tracking events yet.</p>';
  }

  const items = events
    .filter(event => event.status !== 'Picked Up')
    .map(event => `
    <li>
      <div class="tl-head${event.status === 'In Transit' ? ' tl-in-transit' : ''}">
        ${event.status === 'In Transit'
          ? '<strong>In Transit to<br>Warehouse</strong>'
          : `<strong>${esc(event.status)}</strong>`}
        <span class="muted">${formatDate(event.created_at)}</span>
      </div>
      ${['In Transit', 'Out for Delivery', 'Delivered'].includes(event.status)
        ? `<p class="muted">By ${esc(event.users?.full_name || 'Staff')}</p>`
        : ''}
      ${event.status === 'At Warehouse'
        ? '<p>Shipment arrived at warehouse</p>'
        : (event.status !== 'In Transit' && event.location ? `<p>${esc(event.location)}</p>` : '')}
      ${event.status !== 'In Transit' && event.status !== 'At Warehouse' && event.notes ? `<p>${event.status === 'Cancelled' ? '<strong>Customer cancellation reason:</strong> ' : ''}${esc(event.notes)}</p>` : ''}
    </li>
  `).join('');

  if (!items) {
    return '<p class="muted">No tracking events yet.</p>';
  }

  return '<ol class="timeline">' + items + '</ol>';
}