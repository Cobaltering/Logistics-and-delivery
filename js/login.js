// login.js - boi, dito nagaganap ang sign-in flow ng login page.
// Una password/Employee ID/Email; pag staff, susunod na lalabas ang OTP step.

// ===== MGA BAGAY SA PAGE =====
const form = document.getElementById('loginForm');
const msg = document.getElementById('msg');
const loginBtn = document.getElementById('loginBtn');
const otpForm = document.getElementById('staffOtpForm');
const otpInput = document.getElementById('staffOtp');
const otpMsg = document.getElementById('otpMsg');
const verifyOtpBtn = document.getElementById('verifyOtpBtn');
const resendOtpBtn = document.getElementById('resendOtpBtn');

let pendingStaffEmail = '';
let resendOtpCooldownTimer = null;

// ===== MGA SETTING =====
const MAX_FAILED_ATTEMPTS = 5;      // ilang beses pwedeng magkamali
const LOCKOUT_SECONDS = 30;         // gaano katagal maghihintay pagkatapos

let failedAttempts = 0;
let lockedUntil = 0;
let lockoutTimer = null;


// ===== KUNG NAKA-LOGIN NA, SKIP ANG FORM =====
async function skipLoginIfLoggedIn() {
    const me = await getProfile();
    if (me) {
        location.replace(me.must_change ? 'change-password.html' : ROLE_HOME[me.role_name]);
    }
}


// ===== NAKA-LOCK BA ANG USER? =====
// Anti-spam konti: pag madaming maling attempt, pipigil muna sandali.
// Ibabalik ang natitirang segundo, o 0 kung hindi naka-lock
function secondsLeftInLockout() {
    if (Date.now() >= lockedUntil) return 0;
    return Math.ceil((lockedUntil - Date.now()) / 1000);
}


// ===== BILANGIN ANG MALING TRY =====
function updateLockoutCountdown() {
    const secs = secondsLeftInLockout();
    if (secs <= 0) {
        clearInterval(lockoutTimer);
        lockoutTimer = null;
        loginBtn.disabled = false;
        showMsg(msg, '', '');
        return;
    }

    loginBtn.disabled = true;
    showMsg(msg, `Too many attempts. Try again in ${secs} seconds.`, 'error');
}

function startLockoutCountdown() {
    clearInterval(lockoutTimer);
    updateLockoutCountdown();
    lockoutTimer = setInterval(updateLockoutCountdown, 1000);
}

function countFailedAttempt() {
    failedAttempts++;
    if (failedAttempts >= MAX_FAILED_ATTEMPTS) {
        lockedUntil = Date.now() + LOCKOUT_SECONDS * 1000;
        failedAttempts = 0;
        startLockoutCountdown();
    }
}


// ===== KAPAG PININDOT ANG SIGN IN =====
// Ito ang puhunan ng login form. Dito kinukuha ang details at tawag sa auth logic.
async function handleLogin(event) {
    event.preventDefault();

    // 1. Naka-lock ba?
    const secs = secondsLeftInLockout();
    if (secs > 0) {
        showMsg(msg, `Too many attempts. Try again in ${secs} seconds.`, 'error');
        return;
    }

    // 2. Basahin ang form
    const email = document.getElementById('email').value.trim();
    const password = document.getElementById('password').value;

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
        if (result.needsOtp) {
            pendingStaffEmail = result.email;
            form.hidden = true;
            otpForm.hidden = false;
            otpInput.value = '';
            otpInput.focus();
            showMsg(msg, '', '');
            showMsg(otpMsg, 'A 6-digit verification code was sent to your staff email.', 'ok');
            startOtpResendCooldown();
            return;
        }

        countFailedAttempt();
        showMsg(msg, result.message, 'error');
        return;
    }

    // 5. Tama: pumunta sa dashboard ng user
    // (kung bagong account pa, ililipat siya ng page guard sa change-password)
    location.replace(ROLE_HOME[result.role]);
}

// OTP countdown: bawal mag-resend agad-agad, kaya hinihintay muna ang 60 seconds.
function startOtpResendCooldown(seconds = 60) {
    if (resendOtpCooldownTimer) clearInterval(resendOtpCooldownTimer);

    let remaining = seconds;
    resendOtpBtn.disabled = true;
    resendOtpBtn.textContent = `Resend code (${remaining}s)`;

    resendOtpCooldownTimer = setInterval(() => {
        remaining--;
        if (remaining <= 0) {
            clearInterval(resendOtpCooldownTimer);
            resendOtpCooldownTimer = null;
            resendOtpBtn.disabled = false;
            resendOtpBtn.textContent = 'Resend code';
            return;
        }
        resendOtpBtn.textContent = `Resend code (${remaining}s)`;
    }, 1000);
}

// Kapag sinubmit ang 6-digit code, verify na tapos redirect sa role dashboard.
otpForm.addEventListener('submit', async event => {
    event.preventDefault();
    if (!pendingStaffEmail) return;

    verifyOtpBtn.disabled = true;
    const result = await verifyStaffOtp(pendingStaffEmail, otpInput.value.trim());
    verifyOtpBtn.disabled = false;

    if (!result.ok) {
        showMsg(otpMsg, result.message, 'error');
        return;
    }

    location.replace(ROLE_HOME[result.role]);
});

// Pindutan ng resend: padalan ulit ng bagong OTP at i-reset ang cooldown.
resendOtpBtn.addEventListener('click', async () => {
    if (!pendingStaffEmail) return;

    resendOtpBtn.disabled = true;
    const result = await resendStaffOtp(pendingStaffEmail);
    if (!result.ok) {
        resendOtpBtn.disabled = false;
        showMsg(otpMsg, result.message, 'error');
        return;
    }

    otpInput.value = '';
    showMsg(otpMsg, 'A new 6-digit verification code was sent. It expires in 10 minutes.', 'ok');
    startOtpResendCooldown();
});

// ===== SIMULA =====
skipLoginIfLoggedIn();
form.addEventListener('submit', handleLogin);