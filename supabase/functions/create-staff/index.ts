import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

// Prefix ng Employee ID bawat role. Dito magdagdag kung may bagong role.
const ROLE_PREFIXES: Record<string, string> = {
  'Administrator': 'ADM',
  'Operations Manager': 'OPS',
  'Dispatcher': 'DSP',
  'Warehouse Staff': 'WHS',
  'Delivery Rider': 'RDR',
  'Finance Officer': 'FIN'
}

const PENDING_MINUTES = 10

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
}

const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, 'Content-Type': 'application/json' }
  })

Deno.serve(async req => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors })
  if (req.method !== 'POST') return reply({ error: 'Method not allowed.' }, 405)

  const url = Deno.env.get('SUPABASE_URL')
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY')
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')
  if (!url || !anonKey || !serviceKey) return reply({ error: 'Staff service is not configured.' }, 500)

  const caller = createClient(url, anonKey, {
    global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
    auth: { autoRefreshToken: false, persistSession: false }
  })
  const { data: { user } } = await caller.auth.getUser()
  if (!user) return reply({ error: 'Not signed in.' }, 401)

  const admin = createClient(url, serviceKey, {
    auth: { autoRefreshToken: false, persistSession: false }
  })

  const { data: me, error: meError } = await caller
    .from('users').select('status, roles(role_name)').eq('user_id', user.id).single()
  if (meError || !me) {
    return reply({ error: 'Could not read your profile: ' + (meError?.message ?? 'no row found') }, 403)
  }
  if (me.status !== 'active' || me.roles?.role_name !== 'Administrator') {
    return reply({ error: 'Only active administrators can manage staff accounts.' }, 403)
  }

  let body: {
    action?: string
    full_name?: string
    email?: string
    role_id?: number
    warehouse_id?: string | null
    user_id?: string
    request_id?: string
  }
  try {
    body = await req.json()
  } catch {
    return reply({ error: 'Invalid request.' }, 400)
  }

  // =====================================================
  // RESET NG PASSWORD (pati Resend)
  // Mananatiling "pending" ang request hanggang mapalitan ang password.
  // =====================================================
  if (body.action === 'reset') {
    if (!body.user_id || !body.request_id) return reply({ error: 'Missing reset request.' }, 400)

    const { data: resetRequest, error: requestError } = await admin
      .from('password_reset_requests')
      .select('request_id, user_id, employee_no, status, link_expires_at')
      .eq('request_id', body.request_id)
      .eq('status', 'pending')
      .single()
    if (requestError || !resetRequest || resetRequest.user_id !== body.user_id) {
      return reply({ error: 'That request is no longer pending.' }, 409)
    }

    // Bawal magpadala ulit habang buhay pa ang naunang link
    const msLeft = resetRequest.link_expires_at
      ? new Date(resetRequest.link_expires_at).getTime() - Date.now()
      : 0
    if (msLeft > 0) {
      return reply({ error: `Already sent an email. You can resend it in ${Math.ceil(msLeft / 60000)} min.` }, 409)
    }

    const { data: target, error: targetError } = await admin
      .from('users').select('user_id, full_name, email, employee_no, status, roles(role_name)')
      .eq('user_id', body.user_id).single()
    if (targetError || !target) {
      return reply({ error: 'Could not find that account: ' + (targetError?.message ?? 'not found') }, 404)
    }
    if (target.roles?.role_name === 'Customer') return reply({ error: 'Customer accounts cannot be reset here.' }, 400)
    if (target.status !== 'active') return reply({ error: 'Inactive accounts cannot be reset.' }, 400)

    if (!target.employee_no) return reply({ error: 'This account has no employee ID.' }, 400)

    const redirectTo = Deno.env.get('STAFF_PASSWORD_REDIRECT_URL')
    if (!redirectTo) return reply({ error: 'Staff password redirect is not configured.' }, 500)

    const { error: flagError } = await admin.from('users')
      .update({ must_change_password: true }).eq('user_id', target.user_id)
    if (flagError) return reply({ error: 'The password change requirement could not be set: ' + flagError.message }, 500)

    // Kailangan ng email template ang employee_no para button (hindi code) ang ipadala sa staff
    const { error: metaError } = await admin.auth.admin.updateUserById(target.user_id, {
      user_metadata: { employee_no: target.employee_no }
    })
    if (metaError) return reply({ error: 'Could not prepare the reset email: ' + metaError.message }, 500)

    const { error: emailError } = await admin.auth.resetPasswordForEmail(target.email, { redirectTo })
    if (emailError) {
      // Kapag unang padala lang ang pumalya, ibalik ang dati
      if (!resetRequest.link_expires_at) {
        await admin.from('users').update({ must_change_password: false }).eq('user_id', target.user_id)
      }
      // Limit ng Supabase: isang email lang bawat ilang segundo
      if (/security purposes/i.test(emailError.message)) {
        return reply({ error: 'Already sent an email. Please wait a minute before trying again.' }, 429)
      }
      return reply({ error: 'Could not send the password setup email: ' + emailError.message }, 500)
    }

    // Itala kung kailan mag-e-expire ang link (pending pa rin ang request)
    const { error: reviewError } = await admin.from('password_reset_requests')
      .update({ link_expires_at: new Date(Date.now() + PENDING_MINUTES * 60000).toISOString() })
      .eq('request_id', resetRequest.request_id)
    if (reviewError) return reply({ error: 'Email sent, but the link time was not saved: ' + reviewError.message }, 500)

    await admin.from('audit_logs').insert({
      user_id: user.id,
      action: 'RESET_PASSWORD',
      table_name: 'users',
      record_id: target.user_id,
      details: { employee_no: target.employee_no, full_name: target.full_name }
    })

    return reply({
      ok: true,
      full_name: target.full_name,
      employee_no: target.employee_no,
      email_sent: true
    })
  }

  if (body.action === 'complete') {
    if (!body.request_id) return reply({ error: 'Missing reset request.' }, 400)

    const { data: resetRequest, error: requestError } = await admin
      .from('password_reset_requests')
      .select('request_id, employee_no, status')
      .eq('request_id', body.request_id)
      .eq('status', 'pending')
      .single()
    if (requestError || !resetRequest) return reply({ error: 'That request is no longer pending.' }, 409)

    const { error: completeError } = await admin.from('password_reset_requests').update({
      status: 'completed',
      reviewed_by: user.id,
      reviewed_at: new Date().toISOString()
    }).eq('request_id', resetRequest.request_id).eq('status', 'pending')
    if (completeError) return reply({ error: 'Could not close the request: ' + completeError.message }, 500)

    await admin.from('audit_logs').insert({
      user_id: user.id,
      action: 'COMPLETE_RESET_REQUEST',
      table_name: 'password_reset_requests',
      record_id: resetRequest.request_id,
      details: { employee_no: resetRequest.employee_no, password_reset_previously: true }
    })

    return reply({ ok: true, already_reset: true })
  }

  if (body.action === 'reject') {
    if (!body.request_id) return reply({ error: 'Missing reset request.' }, 400)

    const { data: resetRequest, error: requestError } = await admin
      .from('password_reset_requests')
      .select('request_id, user_id, employee_no, status, link_expires_at')
      .eq('request_id', body.request_id)
      .eq('status', 'pending')
      .single()
    if (requestError || !resetRequest) return reply({ error: 'That request is no longer pending.' }, 409)

    const { error: rejectError } = await admin.from('password_reset_requests').update({
      status: 'rejected',
      reviewed_by: user.id,
      reviewed_at: new Date().toISOString()
    }).eq('request_id', resetRequest.request_id).eq('status', 'pending')
    if (rejectError) return reply({ error: rejectError.message }, 400)

    // Kung nakapagpadala na ng link, tanggalin ang sapilitang pagpapalit
    if (resetRequest.link_expires_at) {
      await admin.from('users').update({ must_change_password: false }).eq('user_id', resetRequest.user_id)
    }

    await admin.from('audit_logs').insert({
      user_id: user.id,
      action: 'REJECT_PASSWORD_RESET',
      table_name: 'password_reset_requests',
      record_id: resetRequest.request_id,
      details: { employee_no: resetRequest.employee_no }
    })

    return reply({ ok: true })
  }

  if (body.action === 'cancel') {
    if (!body.user_id) return reply({ error: 'Missing employee account.' }, 400)

    const { data: target, error: targetError } = await admin
      .from('users')
      .select('user_id, full_name, email, employee_no, status, roles(role_name)')
      .eq('user_id', body.user_id)
      .single()
    if (targetError || !target) return reply({ error: 'Could not find that employee account.' }, 404)
    if (target.status !== 'pending') return reply({ error: 'Only pending accounts can be cancelled.' }, 409)
    if (target.roles?.role_name === 'Customer') return reply({ error: 'Customer accounts cannot be cancelled here.' }, 400)

    await admin.from('audit_logs').insert({
      user_id: user.id,
      action: 'CANCEL_PENDING_ACCOUNT',
      table_name: 'users',
      record_id: target.user_id,
      details: { employee_no: target.employee_no, full_name: target.full_name, email: target.email }
    })

    const { error: deleteError } = await admin.auth.admin.deleteUser(target.user_id)
    if (deleteError) return reply({ error: 'Could not cancel account: ' + deleteError.message }, 400)

    return reply({ ok: true, employee_no: target.employee_no, email: target.email })
  }

  if (body.action === 'resend') {
    if (!body.user_id) return reply({ error: 'Missing employee account.' }, 400)

    const { data: target, error: targetError } = await admin
      .from('users')
      .select('user_id, full_name, email, employee_no, status, roles(role_name)')
      .eq('user_id', body.user_id)
      .single()
    if (targetError || !target) return reply({ error: 'Could not find that employee account.' }, 404)
    if (target.status !== 'pending') return reply({ error: 'This account is not pending invitation.' }, 409)
    if (target.roles?.role_name === 'Customer') return reply({ error: 'Customer invitations cannot be resent here.' }, 400)

    const redirectTo = Deno.env.get('STAFF_PASSWORD_REDIRECT_URL')
    if (!redirectTo) return reply({ error: 'Staff invite redirect is not configured.' }, 500)

    const { data: inviteData, error: inviteError } = await admin.auth.admin.inviteUserByEmail(target.email, {
      data: {
        full_name: target.full_name,
        employee_no: target.employee_no,
        invite_role_name: target.roles.role_name
      },
      redirectTo
    })
    if (inviteError || !inviteData?.user) {
      return reply({ error: 'Could not resend the staff invitation: ' + (inviteError?.message ?? 'no invited user returned') }, 400)
    }

    const inviteExpiresAt = new Date(Date.now() + PENDING_MINUTES * 60000).toISOString()
    await admin.from('users').update({ invite_expires_at: inviteExpiresAt }).eq('user_id', target.user_id)

    await admin.from('audit_logs').insert({
      user_id: user.id,
      action: 'RESEND_INVITATION',
      table_name: 'users',
      record_id: target.user_id,
      details: { employee_no: target.employee_no, email: target.email, role: target.roles.role_name }
    })

    return reply({ ok: true, employee_no: target.employee_no, email: target.email, expires_in_minutes: PENDING_MINUTES })
  }

  if (body.action && body.action !== 'create') return reply({ error: 'Invalid action.' }, 400)

  // =====================================================
  // GUMAWA NG BAGONG EMPLOYEE ACCOUNT (email invitation)
  // =====================================================
  const fullName = String(body.full_name ?? '').trim()
  const staffEmail = String(body.email ?? '').trim().toLowerCase()
  const roleId = Number(body.role_id)
  const warehouseId = body.warehouse_id || null
  if (!fullName || fullName.length > 100 || !Number.isInteger(roleId) || roleId <= 0) {
    return reply({ error: 'Missing or invalid required fields.' }, 400)
  }
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(staffEmail)) {
    return reply({ error: 'Enter a valid staff email address.' }, 400)
  }
  const redirectTo = Deno.env.get('STAFF_PASSWORD_REDIRECT_URL')
  if (!redirectTo) return reply({ error: 'Staff invite redirect is not configured.' }, 500)

  const { data: role, error: roleError } = await caller
    .from('roles').select('role_name').eq('role_id', roleId).single()
  if (roleError || !role) return reply({ error: 'Could not read the role: ' + (roleError?.message ?? 'not found') }, 400)
  if (role.role_name === 'Customer') return reply({ error: 'Customers cannot be created here.' }, 400)
  if (role.role_name === 'Warehouse Staff' && !warehouseId) {
    return reply({ error: 'Warehouse Staff needs a warehouse.' }, 400)
  }

  const { data: existingProfile, error: existingProfileError } = await admin
    .from('users')
    .select('user_id, employee_no, status, roles(role_name)')
    .eq('email', staffEmail)
    .maybeSingle()
  if (existingProfileError) {
    return reply({ error: 'Could not check whether this staff email already has an account.' }, 500)
  }
  if (existingProfile && existingProfile.roles?.role_name !== 'Customer') {
    return reply({
      ok: false,
      already_exists: true,
      employee_no: existingProfile.employee_no,
      error: 'This staff account has already been created.'
    }, 409)
  }

  const prefix = ROLE_PREFIXES[role.role_name]
  if (!prefix) return reply({ error: 'No employee ID prefix is set for the role ' + role.role_name + '.' }, 500)

  // Pinakamababang libreng numero (nagbubura muna ng expired na pending)
  const { data: employeeNo, error: numberError } = await admin.rpc('next_staff_employee_no', {
    p_role_id: roleId,
    p_prefix: prefix
  })
  if (numberError || !employeeNo) {
    return reply({ error: 'Could not generate an employee ID: ' + (numberError?.message ?? 'empty result') }, 500)
  }

  const { data: inviteData, error: inviteError } = await admin.auth.admin.inviteUserByEmail(staffEmail, {
    data: {
      full_name: fullName,
      employee_no: employeeNo,
      invite_role_name: role.role_name
    },
    redirectTo
  })
  const invitedUser = inviteData?.user
  if (inviteError || !invitedUser) {
    return reply({ error: 'Could not send the staff invitation: ' + (inviteError?.message ?? 'no invited user returned') }, 400)
  }

  // If profile setup fails, remove the invited Auth user to avoid a partial account.
  const rollback = () => admin.auth.admin.deleteUser(invitedUser.id)

  const { data: savedProfile, error: updateError } = await admin.from('users').update({
    email: staffEmail,
    role_id: roleId,
    employee_no: employeeNo,
    warehouse_id: role.role_name === 'Warehouse Staff' ? warehouseId : null,
    must_change_password: true,
    status: 'pending',
    invite_expires_at: new Date(Date.now() + PENDING_MINUTES * 60000).toISOString()
  }).eq('user_id', invitedUser.id)
    .select('user_id, role_id, employee_no, email, status')
    .maybeSingle()

  if (updateError || !savedProfile || Number(savedProfile.role_id) !== roleId
      || savedProfile.employee_no !== employeeNo || savedProfile.email !== staffEmail
      || savedProfile.status !== 'pending') {
    await rollback()
    const reason = updateError?.message ?? 'The saved profile did not match the requested role, employee ID, email, and pending status.'
    return reply({ error: 'Could not save the employee profile: ' + reason }, 400)
  }

  await admin.from('audit_logs').insert({
    user_id: user.id,
    action: 'CREATE_ACCOUNT',
    table_name: 'users',
    record_id: invitedUser.id,
    details: { employee_no: employeeNo, email: staffEmail, role: role.role_name, status: 'pending' }
  })

  return reply({ ok: true, employee_no: employeeNo, email: staffEmail, expires_in_minutes: PENDING_MINUTES })
})