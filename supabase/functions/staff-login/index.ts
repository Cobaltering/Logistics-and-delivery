import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
}

const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status,
  headers: { ...cors, 'Content-Type': 'application/json' }
})

Deno.serve(async req => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors })
  if (req.method !== 'POST') return reply({ error: 'Method not allowed.' }, 405)

  const url = Deno.env.get('SUPABASE_URL')
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY')
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')
  if (!url || !anonKey || !serviceKey) return reply({ error: 'Login service is not configured.' }, 500)

  let body: { employee_no?: string; password?: string }
  try {
    body = await req.json()
  } catch {
    return reply({ error: 'Invalid request.' }, 400)
  }

  const employeeNo = String(body.employee_no ?? '').trim().toUpperCase()
  const password = String(body.password ?? '')
  if (!/^[A-Z]{2,6}-\d{3,}$/.test(employeeNo) || !password || password.length > 128) {
    return reply({ error: 'Incorrect Staff ID or password.' }, 401)
  }

  const admin = createClient(url, serviceKey, {
    auth: { autoRefreshToken: false, persistSession: false }
  })
  const auth = createClient(url, anonKey, {
    auth: { autoRefreshToken: false, persistSession: false }
  })

  const { data: staff, error: lookupError } = await admin.from('users')
    .select('email, status, must_change_password, roles(role_name)')
    .eq('employee_no', employeeNo)
    .maybeSingle()

  if (lookupError || !staff || !staff.email || staff.roles?.role_name === 'Customer') {
    return reply({ error: 'Incorrect Staff ID or password.' }, 401)
  }

  const canSignIn = staff.status === 'active' ||
    (staff.status === 'pending' && staff.must_change_password === true)
  if (!canSignIn) return reply({ error: 'Incorrect Staff ID or password.' }, 401)

  const { data, error } = await auth.auth.signInWithPassword({ email: staff.email, password })
  if (error || !data.session) return reply({ error: 'Incorrect Staff ID or password.' }, 401)

  const { error: otpError } = await auth.auth.signInWithOtp({
    email: staff.email,
    options: { shouldCreateUser: false }
  })
  if (otpError) return reply({ error: 'Could not send the verification code.' }, 500)

  return reply({
    mfa_required: true,
    email: staff.email,
    expires_in: 600
  })
})