// login.js - ang mga nangyayari sa login page

// ===== MGA BAGAY SA PAGE =====
const form = document.getElementById('loginForm');
const msg = document.getElementById('msg');
const loginBtn = document.getElementById('loginBtn');
const revealBox = document.getElementById('revealBox');
const revealPassword = document.getElementById('revealPassword');
const revealCountdown = document.getElementById('revealCountdown');

// ===== MGA SETTING =====
const MAX_FAILED_ATTEMPTS = 5;      // ilang beses pwedeng magkamali
const LOCKOUT_SECONDS = 30;         // gaano katagal maghihintay pagkatapos
const REVEAL_SECONDS = 10;          // gaano katagal makikita ang temporary password

let failedAttempts = 0;
let lockedUntil = 0;
let revealTimer = null;


// ===== KUNG NAKA-LOGIN NA, SKIP ANG FORM =====
async function skipLoginIfLoggedIn() {
    const me = await getProfile();
    if (me) {
        location.replace(ROLE_HOME[me.role_name]);
    }
}


// ===== NAKA-LOCK BA ANG USER? =====
// Ibabalik ang natitirang segundo, o 0 kung hindi naka-lock
function secondsLeftInLockout() {
    if (Date.now() >= lockedUntil) return 0;
    return Math.ceil((lockedUntil - Date.now()) / 1000);
}


// ===== BILANGIN ANG MALING TRY =====
function countFailedAttempt() {
    failedAttempts++;
    if (failedAttempts >= MAX_FAILED_ATTEMPTS) {
        lockedUntil = Date.now() + LOCKOUT_SECONDS * 1000;
        failedAttempts = 0;
    }
}


// ===== TEMPORARY PASSWORD NG BAGONG EMPLEYADO =====
// Itago ang kahon at burahin ang password sa screen
function hideReveal() {
    clearInterval(revealTimer);
    revealTimer = null;
    revealBox.hidden = true;
    revealPassword.textContent = '';
    revealCountdown.textContent = '';
}

// Ipakita ang password ng 10 segundo, tapos itago
function showReveal(password) {
    hideReveal();

    let left = REVEAL_SECONDS;
    revealPassword.textContent = password;
    revealCountdown.textContent = `Hides in ${left} seconds`;
    revealBox.hidden = false;

    revealTimer = setInterval(() => {
        left--;

        if (left <= 0) {
            hideReveal();
            showMsg(msg, 'The temporary password is now hidden. Type it in the password field and sign in. To see it again, leave the password empty and press Sign in.', 'ok');
            return;
        }

        revealCountdown.textContent = `Hides in ${left} second${left === 1 ? '' : 's'}`;
    }, 1000);
}

// Employee ID lang ang tinype at walang password: hingin sa database ang temporary password
async function revealTemporaryPassword(employeeId) {
    loginBtn.disabled = true;
    const { data, error } = await sb.rpc('reveal_temp_password', { p_employee_no: employeeId });
    loginBtn.disabled = false;

    if (error || !data) {
        showMsg(msg, 'Could not check this ID right now. Please try again.', 'error');
        return;
    }

    if (data.status === 'ok') {
        showMsg(msg, '', '');
        showReveal(data.password);
        return;
    }

    if (data.status === 'wait') {
        showMsg(msg, `Please wait ${data.seconds} seconds before viewing it again.`, 'error');
        return;
    }

    showMsg(msg, 'No temporary password is waiting for this ID. Enter your password, or ask your manager or an administrator if it has expired.', 'error');
}


// ===== KAPAG PININDOT ANG SIGN IN =====
async function handleLogin(event) {
    event.preventDefault();
    hideReveal();

    // 1. Naka-lock ba?
    const secs = secondsLeftInLockout();
    if (secs > 0) {
        showMsg(msg, `Too many attempts. Try again in ${secs} seconds.`, 'error');
        return;
    }

    // 2. Basahin ang form
    const email = document.getElementById('email').value.trim();
    const password = document.getElementById('password').value;

    // Bagong empleyado: Employee ID lang (walang @) at walang password -> ipakita ang temporary password
    if (email && !password && !email.includes('@')) {
        await revealTemporaryPassword(email);
        return;
    }

    if (!email || !password) {
        showMsg(msg, 'Enter your email and password.', 'error');
        return;
    }

    // 3. Subukang mag-login
    loginBtn.disabled = true;
    const result = await loginUser(email, password);
    loginBtn.disabled = false;

    // 4. Mali ang login
    if (!result.ok) {
        countFailedAttempt();
        showMsg(msg, result.message, 'error');
        return;
    }

    // 5. Tama: pumunta sa dashboard ng user
    // (kung bagong account pa, ililipat siya ng page guard sa change-password)
    location.replace(ROLE_HOME[result.role]);
}


// ===== SIMULA =====
skipLoginIfLoggedIn();
form.addEventListener('submit', handleLogin);