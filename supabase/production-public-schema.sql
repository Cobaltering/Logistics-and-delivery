--
-- PostgreSQL database dump
--

\restrict cU5LQxztCk8IshIuyBOmlTM38bhwsKuKbxZRtpkVyEz0Ig0PB0seJOMCaRKiY5W

-- Dumped from database version 17.11
-- Dumped by pg_dump version 19.0

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: pg_database_owner
--

CREATE SCHEMA public;


ALTER SCHEMA public OWNER TO pg_database_owner;

--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: pg_database_owner
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: apply_tracking_event(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.apply_tracking_event() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  current_status text;
begin
  select s.status into current_status
  from public.shipments s
  where s.shipment_id = new.shipment_id
  for update;

  if current_status is null then
    raise exception 'Shipment does not exist';
  end if;

  if not (
    (current_status = 'Created' and new.status in ('Created', 'Picked Up', 'Cancelled', 'Lost', 'Suspicious'))
    or (current_status = 'Picked Up' and new.status in ('In Transit', 'At Warehouse', 'Lost', 'Suspicious'))
    or (current_status = 'In Transit' and new.status in ('At Warehouse', 'Out for Delivery', 'Lost', 'Suspicious'))
    or (current_status = 'At Warehouse' and new.status in ('In Transit', 'Out for Delivery', 'Lost', 'Suspicious'))
    or (current_status = 'Out for Delivery' and new.status in ('Delivered', 'Failed Delivery', 'Lost', 'Suspicious'))
    or (current_status = 'Failed Delivery' and new.status in ('Out for Delivery', 'Lost', 'Suspicious'))
  ) then
    raise exception 'Invalid shipment status transition from % to %', current_status, new.status;
  end if;

  if new.status = 'Cancelled'
     and coalesce(public.current_role_name(), '') not in ('Customer', 'Dispatcher', 'Administrator') then
    raise exception 'You are not allowed to cancel shipments';
  end if;

  -- Customer: sarili lang niyang shipment ang puwedeng i-cancel
  if new.status = 'Cancelled'
     and public.current_role_name() = 'Customer'
     and not exists (
       select 1 from public.shipments s
       where s.shipment_id = new.shipment_id
         and s.customer_id = public.current_customer_id()
     ) then
    raise exception 'You can only cancel your own shipments';
  end if;

  if new.status = 'Delivered' and not exists (
    select 1
    from public.delivery_proof p
    where p.shipment_id = new.shipment_id
      and nullif(trim(p.recipient_name), '') is not null
      and nullif(trim(p.proof_url), '') is not null
      and p.delivered_at is not null
  ) then
    raise exception 'Cannot mark as Delivered without delivery time, recipient information, and proof';
  end if;

  perform set_config('app.tracking_event_update', 'true', true);
  update public.shipments s
  set status = new.status,
      delivered_at = case when new.status = 'Delivered' then now() else s.delivered_at end
  where s.shipment_id = new.shipment_id;
  perform set_config('app.tracking_event_update', 'false', true);

  if new.status in ('Lost', 'Suspicious') then
    insert into public.incidents (shipment_id, type, description, reported_by, status)
    values (new.shipment_id, new.status, new.notes, new.created_by, 'Open');
  end if;

  if new.status = 'Delivered' then
    update public.delivery_assignments da
    set completed_at = now()
    where da.shipment_id = new.shipment_id
      and da.rider_id = public.current_rider_id()
      and da.completed_at is null;
  end if;

  -- Kapag na-cancel: isara ang assignment ng rider at ang COD payment
  if new.status = 'Cancelled' then
    update public.delivery_assignments da
    set completed_at = now()
    where da.shipment_id = new.shipment_id
      and da.completed_at is null;

    update public.payments p
    set status = 'Cancelled'
    where p.shipment_id = new.shipment_id
      and p.status = 'Pending';
  end if;

  return new;
end;
$$;


ALTER FUNCTION public.apply_tracking_event() OWNER TO postgres;

--
-- Name: assign_shipment_rider_integrated(uuid, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.assign_shipment_rider_integrated(p_shipment_id uuid, p_rider_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if coalesce(public.current_role_name(), '') <> 'Dispatcher' then
    raise exception 'Only dispatchers can assign riders';
  end if;
  if not exists (select 1 from public.shipments s where s.shipment_id = p_shipment_id) then
    raise exception 'Shipment does not exist';
  end if;
  if not exists (select 1 from public.riders r where r.rider_id = p_rider_id) then
    raise exception 'Rider does not exist';
  end if;

  -- Isara ang dating active na assignment
  update public.delivery_assignments da
  set completed_at = now()
  where da.shipment_id = p_shipment_id
    and da.completed_at is null;

  insert into public.delivery_assignments (shipment_id, rider_id, assigned_by, assigned_at, completed_at)
  values (p_shipment_id, p_rider_id, auth.uid(), now(), null)
  on conflict (shipment_id, rider_id) do update
  set assigned_by = excluded.assigned_by,
      assigned_at = excluded.assigned_at,
      completed_at = null;
end;
$$;


ALTER FUNCTION public.assign_shipment_rider_integrated(p_shipment_id uuid, p_rider_id uuid) OWNER TO postgres;

--
-- Name: block_customer_role_change(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.block_customer_role_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_customer_role integer := (select role_id from public.roles where role_name = 'Customer');
begin
  if new.role_id is distinct from old.role_id
     and auth.uid() is not null
     and (old.role_id = v_customer_role or new.role_id = v_customer_role) then
    raise exception 'Customer roles cannot be changed. Create a staff account instead.';
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.block_customer_role_change() OWNER TO postgres;

--
-- Name: block_tracking_changes(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.block_tracking_changes() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
  raise exception 'Tracking events are append-only. Create a new event instead.';
end $$;


ALTER FUNCTION public.block_tracking_changes() OWNER TO postgres;

--
-- Name: can_access_shipment(uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.can_access_shipment(target_shipment_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1
    from public.shipments s
    where s.shipment_id = target_shipment_id
      and (
        s.customer_id = public.current_customer_id()
        or public.current_role_name() in (
          'Administrator', 'Operations Manager', 'Dispatcher', 'Finance Officer'
        )
        or (
          public.current_role_name() = 'Warehouse Staff'
          and s.warehouse_id = public.current_warehouse_id()
        )
        or (
          public.current_role_name() = 'Delivery Rider'
          and exists (
            select 1
            from public.delivery_assignments da
            where da.shipment_id = s.shipment_id
              and da.rider_id = public.current_rider_id()
          )
        )
      )
  )
$$;


ALTER FUNCTION public.can_access_shipment(target_shipment_id uuid) OWNER TO postgres;

--
-- Name: cancel_shipment(uuid, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.cancel_shipment(p_shipment_id uuid, p_reason text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_status text;
begin
  if coalesce(public.current_role_name(), '') <> 'Customer' then
    raise exception 'Only customers can cancel their own shipments';
  end if;

  select s.status into v_status
  from public.shipments s
  where s.shipment_id = p_shipment_id
    and s.customer_id = public.current_customer_id()
  for update;

  if v_status is null then
    raise exception 'Shipment not found';
  end if;
  if v_status = 'Cancelled' then
    raise exception 'This shipment is already cancelled';
  end if;
  if v_status <> 'Created' then
    raise exception 'This shipment can no longer be cancelled because it has already been picked up';
  end if;

  -- Ang tracking event ang magpapalit ng status (at magsasara ng rider assignment at COD payment)
  insert into public.tracking_events (shipment_id, status, location, notes, created_by)
  values (
    p_shipment_id, 'Cancelled', 'Customer request',
    coalesce(nullif(trim(p_reason), ''), 'Cancelled by customer'), auth.uid()
  );
end;
$$;


ALTER FUNCTION public.cancel_shipment(p_shipment_id uuid, p_reason text) OWNER TO postgres;

--
-- Name: close_assignment_at_warehouse(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.close_assignment_at_warehouse() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  update public.delivery_assignments
  set completed_at = now()
  where shipment_id = new.shipment_id
    and completed_at is null;
  return new;
end;
$$;


ALTER FUNCTION public.close_assignment_at_warehouse() OWNER TO postgres;

--
-- Name: close_reset_request(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.close_reset_request() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  update password_reset_requests
     set status = 'completed'
   where user_id = new.user_id and status = 'pending' and link_expires_at is not null;
  return new;
end $$;


ALTER FUNCTION public.close_reset_request() OWNER TO postgres;

--
-- Name: complete_delivery_with_proof_integrated(uuid, text, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.complete_delivery_with_proof_integrated(p_shipment_id uuid, p_recipient_name text, p_proof_url text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if coalesce(public.current_role_name(), '') <> 'Delivery Rider'
     or not exists (
       select 1 from public.delivery_assignments da
       where da.shipment_id = p_shipment_id
         and da.rider_id = public.current_rider_id()
         and da.completed_at is null
     ) then
    raise exception 'Only the assigned rider may confirm this delivery';
  end if;
  if nullif(trim(p_recipient_name), '') is null
     or nullif(trim(p_proof_url), '') is null then
    raise exception 'Recipient name and proof are required';
  end if;

  insert into public.delivery_proof (
    shipment_id, rider_id, recipient_name, proof_url, delivered_at
  ) values (
    p_shipment_id, public.current_rider_id(), trim(p_recipient_name),
    trim(p_proof_url), now()
  );

  insert into public.tracking_events (
    shipment_id, status, notes, created_by
  ) values (
    p_shipment_id, 'Delivered',
    'Received by ' || trim(p_recipient_name), auth.uid()
  );
end;
$$;


ALTER FUNCTION public.complete_delivery_with_proof_integrated(p_shipment_id uuid, p_recipient_name text, p_proof_url text) OWNER TO postgres;

--
-- Name: complete_password_reset_requests(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.complete_password_reset_requests() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then
    raise exception 'Authentication is required';
  end if;

  update public.password_reset_requests
  set status = 'completed',
      reviewed_at = now()
  where user_id = v_user_id
    and status = 'pending';
end;
$$;


ALTER FUNCTION public.complete_password_reset_requests() OWNER TO postgres;

--
-- Name: create_initial_event(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_initial_event() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  insert into public.tracking_events (shipment_id, status, location, notes, created_by)
  values (new.shipment_id, 'Created', 'Online booking', 'Shipment booked by customer', auth.uid());
  return new;
end $$;


ALTER FUNCTION public.create_initial_event() OWNER TO postgres;

--
-- Name: create_shipment_with_package(text, text, text, text, text, numeric, integer, uuid); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_shipment_with_package(p_recipient_name text, p_recipient_contact text, p_pickup_address text, p_delivery_address text, p_package_description text, p_package_weight_kg numeric, p_package_quantity integer, p_delivery_zone_id uuid) RETURNS TABLE(shipment_id uuid, tracking_no text, shipping_fee numeric, delivery_fee numeric, total_fee numeric)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  owner_customer_id uuid;
  created_shipment_id uuid;
  created_tracking_no text;
  v_shipping numeric;
  v_delivery numeric;
  v_zone_name text;
begin
  if coalesce(public.current_role_name(), '') <> 'Customer' then
    raise exception 'Only customer accounts may book shipments';
  end if;

  owner_customer_id := public.current_customer_id();
  if owner_customer_id is null then
    raise exception 'A customer profile is required to book a shipment';
  end if;

  if nullif(trim(p_recipient_name), '') is null
     or nullif(trim(p_recipient_contact), '') is null
     or nullif(trim(p_pickup_address), '') is null
     or nullif(trim(p_delivery_address), '') is null
     or nullif(trim(p_package_description), '') is null then
    raise exception 'Shipment and package fields are invalid';
  end if;
  if p_package_weight_kg is null or p_package_weight_kg <= 0 or p_package_weight_kg > 100 then
    raise exception 'Weight must be between 0.1 and 100 kg';
  end if;
  if p_package_quantity is null or p_package_quantity < 1 or p_package_quantity > 50 then
    raise exception 'Quantity must be between 1 and 50';
  end if;

  select z.name, z.fee into v_zone_name, v_delivery
  from public.delivery_zones z
  where z.zone_id = p_delivery_zone_id and z.is_active;

  if v_zone_name is null then
    raise exception 'Please choose a valid delivery area';
  end if;

  v_shipping := public.quote_shipping_fee(p_package_weight_kg, p_package_quantity);

  insert into public.shipments as created (
    customer_id, recipient_name, recipient_contact,
    pickup_address, delivery_address, delivery_zone, status
  ) values (
    owner_customer_id, trim(p_recipient_name), trim(p_recipient_contact),
    trim(p_pickup_address), trim(p_delivery_address), v_zone_name, 'Created'
  )
  returning created.shipment_id, created.tracking_no
  into created_shipment_id, created_tracking_no;

  insert into public.packages (shipment_id, description, weight_kg, declared_value, quantity)
  values (created_shipment_id, trim(p_package_description), p_package_weight_kg, 0, p_package_quantity);

  -- COD lang: babayaran ng customer sa rider pagdating. Finance ang magmamarka na "Paid".
  -- amount = shipping fee + delivery fee
  insert into public.payments (shipment_id, amount, delivery_fee, method, status)
  values (created_shipment_id, v_shipping + v_delivery, v_delivery, 'COD', 'Pending');

  return query select created_shipment_id, created_tracking_no, v_shipping, v_delivery, v_shipping + v_delivery;
end;
$$;


ALTER FUNCTION public.create_shipment_with_package(p_recipient_name text, p_recipient_contact text, p_pickup_address text, p_delivery_address text, p_package_description text, p_package_weight_kg numeric, p_package_quantity integer, p_delivery_zone_id uuid) OWNER TO postgres;

--
-- Name: current_customer_id(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.current_customer_id() RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select customer_id from public.customers where user_id = auth.uid();
$$;


ALTER FUNCTION public.current_customer_id() OWNER TO postgres;

--
-- Name: current_rider_id(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.current_rider_id() RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select rider_id from public.riders where user_id = auth.uid();
$$;


ALTER FUNCTION public.current_rider_id() OWNER TO postgres;

--
-- Name: current_role_name(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.current_role_name() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select r.role_name
  from public.users u join public.roles r on r.role_id = u.role_id
  where u.user_id = auth.uid() and u.status = 'active';
$$;


ALTER FUNCTION public.current_role_name() OWNER TO postgres;

--
-- Name: current_warehouse_id(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.current_warehouse_id() RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select u.warehouse_id
  from public.users u
  where u.user_id = auth.uid()
    and u.status = 'active'
$$;


ALTER FUNCTION public.current_warehouse_id() OWNER TO postgres;

--
-- Name: expire_pending_accounts(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.expire_pending_accounts() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_count integer;
begin
  -- Pending staff accounts remain until the employee completes setup or an admin cancels them.
  -- Only stale reset credentials are cleaned up here.
  with stale as (
    delete from public.pending_credentials c
    where c.kind = 'reset'
      and c.expires_at < now()
    returning c.user_id
  )
  update auth.users a
  set encrypted_password = extensions.crypt(gen_random_uuid()::text, extensions.gen_salt('bf'))
  from stale s
  where a.id = s.user_id;

  v_count := 0;
  return v_count;
end;
$$;


ALTER FUNCTION public.expire_pending_accounts() OWNER TO postgres;

--
-- Name: gen_tracking_no(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.gen_tracking_no() RETURNS text
    LANGUAGE sql
    AS $$
  select 'LDS-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 10));
$$;


ALTER FUNCTION public.gen_tracking_no() OWNER TO postgres;

--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_role_name text;
  v_role_id int;
begin
  if new.invited_at is not null then
    v_role_name := coalesce(new.raw_user_meta_data->>'invite_role_name', '');
  else
    v_role_name := coalesce(new.raw_app_meta_data->>'role', 'Customer');
  end if;

  select role_id into v_role_id
  from public.roles
  where role_name = v_role_name;

  if v_role_id is null then
    if new.invited_at is not null then
      raise exception 'The invited staff role is invalid';
    end if;
    v_role_name := 'Customer';
    select role_id into v_role_id
    from public.roles
    where role_name = 'Customer';
  end if;

  insert into public.users (user_id, full_name, email, role_id)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'full_name', new.email),
    new.email,
    v_role_id
  );

  if v_role_name = 'Customer' then
    insert into public.customers (user_id, contact_no, address)
    values (
      new.id,
      new.raw_user_meta_data->>'contact_no',
      new.raw_user_meta_data->>'address'
    );
  elsif v_role_name = 'Delivery Rider' then
    insert into public.riders (user_id) values (new.id);
  end if;

  return new;
end;
$$;


ALTER FUNCTION public.handle_new_user() OWNER TO postgres;

--
-- Name: log_audit(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.log_audit() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare rec jsonb;
begin
  if tg_op = 'DELETE' then rec := to_jsonb(old); else rec := to_jsonb(new); end if;
  insert into public.audit_logs (user_id, action, table_name, record_id, details)
  values (auth.uid(), tg_op, tg_table_name, rec->>tg_argv[0], rec);
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;


ALTER FUNCTION public.log_audit() OWNER TO postgres;

--
-- Name: next_employee_no(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.next_employee_no(p_role_name text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_year integer := extract(year from now())::integer;
  v_dept text;
  v_no   integer;
begin
  -- Code ng bawat department. Dito rin magdagdag kung may bagong role.
  v_dept := case p_role_name
    when 'Administrator'      then 'ADM'
    when 'Operations Manager' then 'OPS'
    when 'Dispatcher'         then 'DSP'
    when 'Warehouse Staff'    then 'WHS'
    when 'Delivery Rider'     then 'RDR'
    when 'Finance Officer'    then 'FIN'
    else 'EMP'
  end;

  insert into public.employee_counters (dept_code, year, last_no)
  values (v_dept, v_year, 1)
  on conflict (dept_code, year)
  do update set last_no = public.employee_counters.last_no + 1
  returning last_no into v_no;

  return v_dept || '-' || v_year || '-' || lpad(v_no::text, greatest(3, length(v_no::text)), '0');
end;
$$;


ALTER FUNCTION public.next_employee_no(p_role_name text) OWNER TO postgres;

--
-- Name: next_staff_employee_no(bigint, text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.next_staff_employee_no(p_role_id bigint, p_prefix text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  n integer := 1;
  candidate text;
begin
  if p_prefix is null or p_prefix !~ '^[A-Z]{2,6}$' then
    raise exception 'Employee ID prefix is invalid';
  end if;
  if not exists (select 1 from public.roles where role_id = p_role_id) then
    raise exception 'Role does not exist';
  end if;

  perform pg_advisory_xact_lock(p_role_id);
  perform public.expire_pending_accounts();

  loop
    candidate := p_prefix || '-' || lpad(n::text, 3, '0');
    exit when not exists (
      select 1 from public.users where employee_no = candidate
    );
    n := n + 1;
  end loop;

  return candidate;
end;
$_$;


ALTER FUNCTION public.next_staff_employee_no(p_role_id bigint, p_prefix text) OWNER TO postgres;

--
-- Name: notify_rider_assignment(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.notify_rider_assignment() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_tracking_no text;
  v_user_id uuid;
begin
  select s.tracking_no into v_tracking_no
  from public.shipments s
  where s.shipment_id = new.shipment_id;

  select r.user_id into v_user_id
  from public.riders r
  where r.rider_id = new.rider_id;

  if v_user_id is not null then
    insert into public.notifications (user_id, message)
    values (
      v_user_id,
      'New delivery assigned: ' || coalesce(v_tracking_no, 'Shipment')
    );
  end if;

  return new;
end;
$$;


ALTER FUNCTION public.notify_rider_assignment() OWNER TO postgres;

--
-- Name: notify_tracking_event_integrated(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.notify_tracking_event_integrated() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into public.notifications (user_id, message, is_read)
  select c.user_id,
         'Shipment ' || s.tracking_no || ' status updated to ' || new.status || '.',
         false
  from public.shipments s
  join public.customers c on c.customer_id = s.customer_id
  where s.shipment_id = new.shipment_id;
  return new;
end;
$$;


ALTER FUNCTION public.notify_tracking_event_integrated() OWNER TO postgres;

--
-- Name: password_changed(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.password_changed() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_temp text;
  v_hash text;
begin
  select c.temp_password into v_temp
  from public.pending_credentials c
  where c.user_id = auth.uid();

  if v_temp is not null then
    select a.encrypted_password into v_hash
    from auth.users a
    where a.id = auth.uid();

    if v_hash is not null and v_hash = extensions.crypt(v_temp, v_hash) then
      raise exception 'Choose a new password before continuing';
    end if;
  end if;

  update public.users
  set must_change_password = false,
      status = case when status = 'pending' then 'active' else status end
  where user_id = auth.uid();

  delete from public.pending_credentials where user_id = auth.uid();
end;
$$;


ALTER FUNCTION public.password_changed() OWNER TO postgres;

--
-- Name: prevent_direct_shipment_status_change_integrated(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.prevent_direct_shipment_status_change_integrated() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if new.status is distinct from old.status
     and current_setting('app.tracking_event_update', true) is distinct from 'true' then
    raise exception 'Shipment status changes must be recorded as tracking events';
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.prevent_direct_shipment_status_change_integrated() OWNER TO postgres;

--
-- Name: quote_shipping_breakdown(numeric, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.quote_shipping_breakdown(p_weight_kg numeric, p_quantity integer DEFAULT 1) RETURNS TABLE(base_fee numeric, billed_kg integer, extra_kg integer, extra_kg_fee numeric, extra_boxes integer, extra_box_fee numeric, total numeric)
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select b.base_fee,
         b.billed_kg,
         b.billed_kg - 1,
         (25 * (b.billed_kg - 1))::numeric,
         b.boxes - 1,
         (20 * (b.boxes - 1))::numeric,
         b.base_fee + 25 * (b.billed_kg - 1) + 20 * (b.boxes - 1)
  from (
    select 80::numeric as base_fee,
           greatest(ceil(p_weight_kg), 1)::integer as billed_kg,
           greatest(p_quantity, 1) as boxes
  ) b;
$$;


ALTER FUNCTION public.quote_shipping_breakdown(p_weight_kg numeric, p_quantity integer) OWNER TO postgres;

--
-- Name: quote_shipping_fee(numeric, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.quote_shipping_fee(p_weight_kg numeric, p_quantity integer DEFAULT 1) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select total from public.quote_shipping_breakdown(p_weight_kg, p_quantity);
$$;


ALTER FUNCTION public.quote_shipping_fee(p_weight_kg numeric, p_quantity integer) OWNER TO postgres;

--
-- Name: reveal_temp_password(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.reveal_temp_password(p_employee_no text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_row record;
  v_wait integer;
begin
  select c.user_id, c.temp_password, c.last_revealed_at
    into v_row
  from public.pending_credentials c
  join public.users u on u.user_id = c.user_id
  where c.employee_no = upper(trim(coalesce(p_employee_no, '')))
    and c.expires_at > now()
    and u.must_change_password
    and (
      (c.kind = 'new'   and u.status = 'pending')
      or
      (c.kind = 'reset' and u.status = 'active')
    )
  for update of c;

  if not found then
    return jsonb_build_object('status', 'none');
  end if;

  if v_row.last_revealed_at is not null
     and v_row.last_revealed_at > now() - interval '15 seconds' then
    v_wait := ceil(extract(epoch from (v_row.last_revealed_at + interval '15 seconds' - now())))::integer;
    return jsonb_build_object('status', 'wait', 'seconds', v_wait);
  end if;

  update public.pending_credentials
  set last_revealed_at = now()
  where user_id = v_row.user_id;

  return jsonb_build_object('status', 'ok', 'password', v_row.temp_password);
end;
$$;


ALTER FUNCTION public.reveal_temp_password(p_employee_no text) OWNER TO postgres;

--
-- Name: sync_rider_profile(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_rider_profile() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if new.role_id = (select role_id from public.roles where role_name = 'Delivery Rider') then
    insert into public.riders (user_id, status)
    values (new.user_id, 'available')
    on conflict (user_id) do nothing;
  end if;
  return new;
end;
$$;


ALTER FUNCTION public.sync_rider_profile() OWNER TO postgres;

--
-- Name: sync_shipment_status_from_tracking(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.sync_shipment_status_from_tracking() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  update public.shipments
  set status = new.status,
      delivered_at = case
        when new.status = 'Delivered' then coalesce(delivered_at, now())
        else delivered_at
      end
  where shipment_id = new.shipment_id;

  return new;
end;
$$;


ALTER FUNCTION public.sync_shipment_status_from_tracking() OWNER TO postgres;

--
-- Name: update_own_full_name(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_own_full_name(p_full_name text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  caller_id uuid := auth.uid();
  clean_name text := nullif(btrim(p_full_name), '');
begin
  if caller_id is null then
    raise exception 'Sign in before changing your name';
  end if;
  if clean_name is null or char_length(clean_name) > 100 then
    raise exception 'Name must be between 1 and 100 characters';
  end if;

  update public.users
  set full_name = clean_name
  where user_id = caller_id
    and status = 'active';

  if not found then
    raise exception 'Active profile not found';
  end if;

  return clean_name;
end;
$$;


ALTER FUNCTION public.update_own_full_name(p_full_name text) OWNER TO postgres;

--
-- Name: validate_cod_payment_delivery(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.validate_cod_payment_delivery() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_status text;
begin
  if new.status = 'Paid' then
    select s.status
    into v_status
    from public.shipments s
    where s.shipment_id = new.shipment_id;

    if v_status is distinct from 'Delivered' then
      raise exception 'COD payment can only be marked Paid after delivery. Shipment status: %', coalesce(v_status, 'missing');
    end if;
  end if;

  return new;
end;
$$;


ALTER FUNCTION public.validate_cod_payment_delivery() OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: audit_logs; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.audit_logs (
    log_id bigint NOT NULL,
    user_id uuid,
    action text NOT NULL,
    table_name text NOT NULL,
    record_id text,
    details jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.audit_logs OWNER TO postgres;

--
-- Name: audit_logs_log_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.audit_logs_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.audit_logs_log_id_seq OWNER TO postgres;

--
-- Name: audit_logs_log_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.audit_logs_log_id_seq OWNED BY public.audit_logs.log_id;


--
-- Name: complaints; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.complaints (
    complaint_id uuid DEFAULT gen_random_uuid() NOT NULL,
    shipment_id uuid,
    customer_id uuid NOT NULL,
    subject text NOT NULL,
    message text NOT NULL,
    status text DEFAULT 'Open'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    resolution_note text,
    CONSTRAINT complaints_status_check CHECK ((status = ANY (ARRAY['Open'::text, 'In Review'::text, 'Resolved'::text])))
);


ALTER TABLE public.complaints OWNER TO postgres;

--
-- Name: customers; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.customers (
    customer_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    contact_no text,
    address text
);


ALTER TABLE public.customers OWNER TO postgres;

--
-- Name: delivery_assignments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.delivery_assignments (
    assignment_id uuid DEFAULT gen_random_uuid() NOT NULL,
    shipment_id uuid NOT NULL,
    rider_id uuid NOT NULL,
    route_id integer,
    assigned_by uuid,
    assigned_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone
);


ALTER TABLE public.delivery_assignments OWNER TO postgres;

--
-- Name: delivery_proof; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.delivery_proof (
    proof_id uuid DEFAULT gen_random_uuid() NOT NULL,
    shipment_id uuid NOT NULL,
    rider_id uuid NOT NULL,
    recipient_name text NOT NULL,
    proof_url text NOT NULL,
    delivered_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.delivery_proof OWNER TO postgres;

--
-- Name: delivery_zones; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.delivery_zones (
    zone_id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    fee numeric NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    CONSTRAINT delivery_zones_fee_check CHECK ((fee >= (0)::numeric))
);


ALTER TABLE public.delivery_zones OWNER TO postgres;

--
-- Name: employee_counters; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.employee_counters (
    dept_code text NOT NULL,
    year integer NOT NULL,
    last_no integer DEFAULT 0 NOT NULL
);


ALTER TABLE public.employee_counters OWNER TO postgres;

--
-- Name: employee_id_sequences; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.employee_id_sequences (
    role_id bigint NOT NULL,
    prefix text NOT NULL,
    last_issued bigint DEFAULT 0 NOT NULL,
    CONSTRAINT employee_id_sequences_last_issued_check CHECK ((last_issued >= 0)),
    CONSTRAINT employee_id_sequences_prefix_check CHECK ((prefix ~ '^[A-Z]{2,6}$'::text))
);


ALTER TABLE public.employee_id_sequences OWNER TO postgres;

--
-- Name: incidents; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.incidents (
    incident_id uuid DEFAULT gen_random_uuid() NOT NULL,
    shipment_id uuid NOT NULL,
    type text NOT NULL,
    description text,
    reported_by uuid,
    status text DEFAULT 'Open'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    resolution_note text,
    CONSTRAINT incidents_status_check CHECK ((status = ANY (ARRAY['Open'::text, 'Investigating'::text, 'Closed'::text])))
);


ALTER TABLE public.incidents OWNER TO postgres;

--
-- Name: notifications; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.notifications (
    notification_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    message text NOT NULL,
    is_read boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE public.notifications OWNER TO postgres;

--
-- Name: packages; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.packages (
    package_id uuid DEFAULT gen_random_uuid() NOT NULL,
    shipment_id uuid NOT NULL,
    description text NOT NULL,
    weight_kg numeric(8,2) NOT NULL,
    declared_value numeric(12,2) DEFAULT 0 NOT NULL,
    quantity integer DEFAULT 1 NOT NULL,
    CONSTRAINT packages_declared_value_check CHECK ((declared_value >= (0)::numeric)),
    CONSTRAINT packages_quantity_check CHECK (((quantity >= 1) AND (quantity <= 50))),
    CONSTRAINT packages_weight_kg_check CHECK ((weight_kg > (0)::numeric))
);


ALTER TABLE public.packages OWNER TO postgres;

--
-- Name: password_reset_requests; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.password_reset_requests (
    request_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    employee_no text NOT NULL,
    message text DEFAULT ''::text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    reviewed_by uuid,
    reviewed_at timestamp with time zone,
    link_expires_at timestamp with time zone,
    CONSTRAINT password_reset_requests_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'completed'::text, 'rejected'::text])))
);


ALTER TABLE public.password_reset_requests OWNER TO postgres;

--
-- Name: payments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.payments (
    payment_id uuid DEFAULT gen_random_uuid() NOT NULL,
    shipment_id uuid NOT NULL,
    amount numeric(12,2) NOT NULL,
    method text DEFAULT 'COD'::text NOT NULL,
    status text DEFAULT 'Pending'::text NOT NULL,
    paid_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    delivery_fee numeric DEFAULT 0 NOT NULL,
    CONSTRAINT payments_amount_check CHECK ((amount >= (0)::numeric)),
    CONSTRAINT payments_delivery_fee_check CHECK ((delivery_fee >= (0)::numeric)),
    CONSTRAINT payments_method_check CHECK ((method = 'COD'::text)),
    CONSTRAINT payments_status_check CHECK ((status = ANY (ARRAY['Pending'::text, 'Paid'::text, 'Refunded'::text, 'Cancelled'::text])))
);


ALTER TABLE public.payments OWNER TO postgres;

--
-- Name: pending_credentials; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.pending_credentials (
    user_id uuid NOT NULL,
    employee_no text NOT NULL,
    temp_password text NOT NULL,
    last_revealed_at timestamp with time zone,
    kind text DEFAULT 'new'::text NOT NULL,
    expires_at timestamp with time zone DEFAULT (now() + '00:20:00'::interval) NOT NULL,
    CONSTRAINT pending_credentials_kind_check CHECK ((kind = ANY (ARRAY['new'::text, 'reset'::text])))
);


ALTER TABLE public.pending_credentials OWNER TO postgres;

--
-- Name: riders; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.riders (
    rider_id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    vehicle_id integer,
    license_no text,
    status text DEFAULT 'available'::text NOT NULL,
    CONSTRAINT riders_status_check CHECK ((status = ANY (ARRAY['available'::text, 'on_delivery'::text, 'off_duty'::text])))
);


ALTER TABLE public.riders OWNER TO postgres;

--
-- Name: roles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.roles (
    role_id integer NOT NULL,
    role_name text NOT NULL
);


ALTER TABLE public.roles OWNER TO postgres;

--
-- Name: roles_role_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.roles_role_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.roles_role_id_seq OWNER TO postgres;

--
-- Name: roles_role_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.roles_role_id_seq OWNED BY public.roles.role_id;


--
-- Name: routes; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.routes (
    route_id integer NOT NULL,
    name text NOT NULL,
    origin text,
    destination text
);


ALTER TABLE public.routes OWNER TO postgres;

--
-- Name: routes_route_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.routes_route_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.routes_route_id_seq OWNER TO postgres;

--
-- Name: routes_route_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.routes_route_id_seq OWNED BY public.routes.route_id;


--
-- Name: shipments; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.shipments (
    shipment_id uuid DEFAULT gen_random_uuid() NOT NULL,
    tracking_no text DEFAULT public.gen_tracking_no() NOT NULL,
    customer_id uuid NOT NULL,
    recipient_name text NOT NULL,
    recipient_contact text NOT NULL,
    pickup_address text NOT NULL,
    delivery_address text NOT NULL,
    status text DEFAULT 'Created'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    delivered_at timestamp with time zone,
    warehouse_id integer DEFAULT 1,
    delivery_zone text,
    CONSTRAINT shipments_status_check CHECK ((status = ANY (ARRAY['Created'::text, 'Picked Up'::text, 'In Transit'::text, 'At Warehouse'::text, 'Out for Delivery'::text, 'Delivered'::text, 'Failed Delivery'::text, 'Lost'::text, 'Suspicious'::text, 'Cancelled'::text])))
);


ALTER TABLE public.shipments OWNER TO postgres;

--
-- Name: tracking_events; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.tracking_events (
    event_id uuid DEFAULT gen_random_uuid() NOT NULL,
    shipment_id uuid NOT NULL,
    status text NOT NULL,
    location text,
    notes text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT tracking_events_status_check CHECK ((status = ANY (ARRAY['Created'::text, 'Picked Up'::text, 'In Transit'::text, 'At Warehouse'::text, 'Out for Delivery'::text, 'Delivered'::text, 'Failed Delivery'::text, 'Lost'::text, 'Suspicious'::text, 'Cancelled'::text])))
);


ALTER TABLE public.tracking_events OWNER TO postgres;

--
-- Name: users; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.users (
    user_id uuid NOT NULL,
    full_name text NOT NULL,
    email text NOT NULL,
    role_id integer NOT NULL,
    warehouse_id integer,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    employee_no text,
    must_change_password boolean DEFAULT false NOT NULL,
    invite_expires_at timestamp with time zone,
    CONSTRAINT users_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'locked'::text, 'pending'::text])))
);


ALTER TABLE public.users OWNER TO postgres;

--
-- Name: vehicles; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.vehicles (
    vehicle_id integer NOT NULL,
    plate_no text NOT NULL,
    type text NOT NULL,
    status text DEFAULT 'available'::text NOT NULL,
    CONSTRAINT vehicles_status_check CHECK ((status = ANY (ARRAY['available'::text, 'in_use'::text, 'maintenance'::text]))),
    CONSTRAINT vehicles_type_check CHECK ((type = ANY (ARRAY['Motorcycle'::text, 'Van'::text, 'Truck'::text])))
);


ALTER TABLE public.vehicles OWNER TO postgres;

--
-- Name: vehicles_vehicle_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.vehicles_vehicle_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.vehicles_vehicle_id_seq OWNER TO postgres;

--
-- Name: vehicles_vehicle_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.vehicles_vehicle_id_seq OWNED BY public.vehicles.vehicle_id;


--
-- Name: warehouses; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.warehouses (
    warehouse_id integer NOT NULL,
    name text NOT NULL,
    address text,
    city text
);


ALTER TABLE public.warehouses OWNER TO postgres;

--
-- Name: warehouses_warehouse_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.warehouses_warehouse_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE public.warehouses_warehouse_id_seq OWNER TO postgres;

--
-- Name: warehouses_warehouse_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.warehouses_warehouse_id_seq OWNED BY public.warehouses.warehouse_id;


--
-- Name: audit_logs log_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.audit_logs ALTER COLUMN log_id SET DEFAULT nextval('public.audit_logs_log_id_seq'::regclass);


--
-- Name: roles role_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.roles ALTER COLUMN role_id SET DEFAULT nextval('public.roles_role_id_seq'::regclass);


--
-- Name: routes route_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.routes ALTER COLUMN route_id SET DEFAULT nextval('public.routes_route_id_seq'::regclass);


--
-- Name: vehicles vehicle_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.vehicles ALTER COLUMN vehicle_id SET DEFAULT nextval('public.vehicles_vehicle_id_seq'::regclass);


--
-- Name: warehouses warehouse_id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.warehouses ALTER COLUMN warehouse_id SET DEFAULT nextval('public.warehouses_warehouse_id_seq'::regclass);


--
-- Name: audit_logs audit_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_pkey PRIMARY KEY (log_id);


--
-- Name: complaints complaints_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.complaints
    ADD CONSTRAINT complaints_pkey PRIMARY KEY (complaint_id);


--
-- Name: customers customers_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.customers
    ADD CONSTRAINT customers_pkey PRIMARY KEY (customer_id);


--
-- Name: customers customers_user_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.customers
    ADD CONSTRAINT customers_user_id_key UNIQUE (user_id);


--
-- Name: delivery_assignments delivery_assignments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_assignments
    ADD CONSTRAINT delivery_assignments_pkey PRIMARY KEY (assignment_id);


--
-- Name: delivery_assignments delivery_assignments_shipment_id_rider_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_assignments
    ADD CONSTRAINT delivery_assignments_shipment_id_rider_id_key UNIQUE (shipment_id, rider_id);


--
-- Name: delivery_proof delivery_proof_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_proof
    ADD CONSTRAINT delivery_proof_pkey PRIMARY KEY (proof_id);


--
-- Name: delivery_proof delivery_proof_shipment_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_proof
    ADD CONSTRAINT delivery_proof_shipment_id_key UNIQUE (shipment_id);


--
-- Name: delivery_zones delivery_zones_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_zones
    ADD CONSTRAINT delivery_zones_name_key UNIQUE (name);


--
-- Name: delivery_zones delivery_zones_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_zones
    ADD CONSTRAINT delivery_zones_pkey PRIMARY KEY (zone_id);


--
-- Name: employee_counters employee_counters_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.employee_counters
    ADD CONSTRAINT employee_counters_pkey PRIMARY KEY (dept_code, year);


--
-- Name: employee_id_sequences employee_id_sequences_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.employee_id_sequences
    ADD CONSTRAINT employee_id_sequences_pkey PRIMARY KEY (role_id);


--
-- Name: incidents incidents_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.incidents
    ADD CONSTRAINT incidents_pkey PRIMARY KEY (incident_id);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (notification_id);


--
-- Name: packages packages_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.packages
    ADD CONSTRAINT packages_pkey PRIMARY KEY (package_id);


--
-- Name: password_reset_requests password_reset_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.password_reset_requests
    ADD CONSTRAINT password_reset_requests_pkey PRIMARY KEY (request_id);


--
-- Name: payments payments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_pkey PRIMARY KEY (payment_id);


--
-- Name: pending_credentials pending_credentials_employee_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_credentials
    ADD CONSTRAINT pending_credentials_employee_no_key UNIQUE (employee_no);


--
-- Name: pending_credentials pending_credentials_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_credentials
    ADD CONSTRAINT pending_credentials_pkey PRIMARY KEY (user_id);


--
-- Name: riders riders_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.riders
    ADD CONSTRAINT riders_pkey PRIMARY KEY (rider_id);


--
-- Name: riders riders_user_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.riders
    ADD CONSTRAINT riders_user_id_key UNIQUE (user_id);


--
-- Name: roles roles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.roles
    ADD CONSTRAINT roles_pkey PRIMARY KEY (role_id);


--
-- Name: roles roles_role_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.roles
    ADD CONSTRAINT roles_role_name_key UNIQUE (role_name);


--
-- Name: routes routes_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.routes
    ADD CONSTRAINT routes_pkey PRIMARY KEY (route_id);


--
-- Name: shipments shipments_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.shipments
    ADD CONSTRAINT shipments_pkey PRIMARY KEY (shipment_id);


--
-- Name: shipments shipments_tracking_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.shipments
    ADD CONSTRAINT shipments_tracking_no_key UNIQUE (tracking_no);


--
-- Name: tracking_events tracking_events_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.tracking_events
    ADD CONSTRAINT tracking_events_pkey PRIMARY KEY (event_id);


--
-- Name: users users_employee_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_employee_no_key UNIQUE (employee_no);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (user_id);


--
-- Name: vehicles vehicles_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.vehicles
    ADD CONSTRAINT vehicles_pkey PRIMARY KEY (vehicle_id);


--
-- Name: vehicles vehicles_plate_no_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.vehicles
    ADD CONSTRAINT vehicles_plate_no_key UNIQUE (plate_no);


--
-- Name: warehouses warehouses_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.warehouses
    ADD CONSTRAINT warehouses_pkey PRIMARY KEY (warehouse_id);


--
-- Name: delivery_assignments_active_shipment_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX delivery_assignments_active_shipment_idx ON public.delivery_assignments USING btree (shipment_id) WHERE (completed_at IS NULL);


--
-- Name: one_pending_reset_request_per_user; Type: INDEX; Schema: public; Owner: postgres
--

CREATE UNIQUE INDEX one_pending_reset_request_per_user ON public.password_reset_requests USING btree (user_id) WHERE (status = 'pending'::text);


--
-- Name: password_reset_requests_pending_created_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX password_reset_requests_pending_created_idx ON public.password_reset_requests USING btree (created_at) WHERE (status = 'pending'::text);


--
-- Name: complaints audit_complaints; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_complaints AFTER INSERT OR DELETE OR UPDATE ON public.complaints FOR EACH ROW EXECUTE FUNCTION public.log_audit('complaint_id');


--
-- Name: delivery_proof audit_delivery_proof; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_delivery_proof AFTER INSERT OR DELETE OR UPDATE ON public.delivery_proof FOR EACH ROW EXECUTE FUNCTION public.log_audit('proof_id');


--
-- Name: payments audit_payments; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_payments AFTER INSERT OR DELETE OR UPDATE ON public.payments FOR EACH ROW EXECUTE FUNCTION public.log_audit('payment_id');


--
-- Name: shipments audit_shipments; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_shipments AFTER INSERT OR DELETE OR UPDATE ON public.shipments FOR EACH ROW EXECUTE FUNCTION public.log_audit('shipment_id');


--
-- Name: users audit_users; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_users AFTER INSERT OR DELETE OR UPDATE ON public.users FOR EACH ROW EXECUTE FUNCTION public.log_audit('user_id');


--
-- Name: users close_reset_request; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER close_reset_request AFTER UPDATE OF must_change_password ON public.users FOR EACH ROW WHEN ((old.must_change_password AND (NOT new.must_change_password))) EXECUTE FUNCTION public.close_reset_request();


--
-- Name: customers integrated_audit_customers; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER integrated_audit_customers AFTER INSERT OR DELETE OR UPDATE ON public.customers FOR EACH ROW EXECUTE FUNCTION public.log_audit('customer_id');


--
-- Name: delivery_assignments integrated_audit_delivery_assignments; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER integrated_audit_delivery_assignments AFTER INSERT OR DELETE OR UPDATE ON public.delivery_assignments FOR EACH ROW EXECUTE FUNCTION public.log_audit('assignment_id');


--
-- Name: incidents integrated_audit_incidents; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER integrated_audit_incidents AFTER INSERT OR DELETE OR UPDATE ON public.incidents FOR EACH ROW EXECUTE FUNCTION public.log_audit('incident_id');


--
-- Name: packages integrated_audit_packages; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER integrated_audit_packages AFTER INSERT OR DELETE OR UPDATE ON public.packages FOR EACH ROW EXECUTE FUNCTION public.log_audit('package_id');


--
-- Name: riders integrated_audit_riders; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER integrated_audit_riders AFTER INSERT OR DELETE OR UPDATE ON public.riders FOR EACH ROW EXECUTE FUNCTION public.log_audit('rider_id');


--
-- Name: tracking_events integrated_audit_tracking_events; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER integrated_audit_tracking_events AFTER INSERT OR DELETE OR UPDATE ON public.tracking_events FOR EACH ROW EXECUTE FUNCTION public.log_audit('event_id');


--
-- Name: shipments integrated_shipment_status_requires_event; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER integrated_shipment_status_requires_event BEFORE UPDATE OF status ON public.shipments FOR EACH ROW EXECUTE FUNCTION public.prevent_direct_shipment_status_change_integrated();


--
-- Name: tracking_events integrated_tracking_notification; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER integrated_tracking_notification AFTER INSERT ON public.tracking_events FOR EACH ROW EXECUTE FUNCTION public.notify_tracking_event_integrated();


--
-- Name: delivery_assignments notify_rider_assignment_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER notify_rider_assignment_trigger AFTER INSERT ON public.delivery_assignments FOR EACH ROW EXECUTE FUNCTION public.notify_rider_assignment();


--
-- Name: payments payments_require_delivery_before_paid; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER payments_require_delivery_before_paid BEFORE INSERT OR UPDATE OF status, shipment_id ON public.payments FOR EACH ROW EXECUTE FUNCTION public.validate_cod_payment_delivery();


--
-- Name: tracking_events sync_shipment_status_on_tracking; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER sync_shipment_status_on_tracking AFTER INSERT ON public.tracking_events FOR EACH ROW EXECUTE FUNCTION public.sync_shipment_status_from_tracking();


--
-- Name: tracking_events trg_apply_tracking_event; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_apply_tracking_event BEFORE INSERT ON public.tracking_events FOR EACH ROW EXECUTE FUNCTION public.apply_tracking_event();


--
-- Name: users trg_block_customer_role_change; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_block_customer_role_change BEFORE UPDATE OF role_id ON public.users FOR EACH ROW EXECUTE FUNCTION public.block_customer_role_change();


--
-- Name: tracking_events trg_block_tracking_changes; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_block_tracking_changes BEFORE DELETE OR UPDATE ON public.tracking_events FOR EACH ROW EXECUTE FUNCTION public.block_tracking_changes();


--
-- Name: tracking_events trg_close_assignment_at_warehouse; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_close_assignment_at_warehouse AFTER INSERT ON public.tracking_events FOR EACH ROW WHEN ((new.status = 'At Warehouse'::text)) EXECUTE FUNCTION public.close_assignment_at_warehouse();


--
-- Name: shipments trg_shipment_created; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_shipment_created AFTER INSERT ON public.shipments FOR EACH ROW EXECUTE FUNCTION public.create_initial_event();


--
-- Name: users trg_sync_rider_profile; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER trg_sync_rider_profile AFTER UPDATE OF role_id ON public.users FOR EACH ROW WHEN ((old.role_id IS DISTINCT FROM new.role_id)) EXECUTE FUNCTION public.sync_rider_profile();


--
-- Name: complaints complaints_customer_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.complaints
    ADD CONSTRAINT complaints_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(customer_id);


--
-- Name: complaints complaints_shipment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.complaints
    ADD CONSTRAINT complaints_shipment_id_fkey FOREIGN KEY (shipment_id) REFERENCES public.shipments(shipment_id);


--
-- Name: customers customers_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.customers
    ADD CONSTRAINT customers_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: delivery_assignments delivery_assignments_assigned_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_assignments
    ADD CONSTRAINT delivery_assignments_assigned_by_fkey FOREIGN KEY (assigned_by) REFERENCES public.users(user_id) ON DELETE SET NULL;


--
-- Name: delivery_assignments delivery_assignments_rider_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_assignments
    ADD CONSTRAINT delivery_assignments_rider_id_fkey FOREIGN KEY (rider_id) REFERENCES public.riders(rider_id);


--
-- Name: delivery_assignments delivery_assignments_route_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_assignments
    ADD CONSTRAINT delivery_assignments_route_id_fkey FOREIGN KEY (route_id) REFERENCES public.routes(route_id);


--
-- Name: delivery_assignments delivery_assignments_shipment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_assignments
    ADD CONSTRAINT delivery_assignments_shipment_id_fkey FOREIGN KEY (shipment_id) REFERENCES public.shipments(shipment_id);


--
-- Name: delivery_proof delivery_proof_rider_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_proof
    ADD CONSTRAINT delivery_proof_rider_id_fkey FOREIGN KEY (rider_id) REFERENCES public.riders(rider_id);


--
-- Name: delivery_proof delivery_proof_shipment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.delivery_proof
    ADD CONSTRAINT delivery_proof_shipment_id_fkey FOREIGN KEY (shipment_id) REFERENCES public.shipments(shipment_id);


--
-- Name: employee_id_sequences employee_id_sequences_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.employee_id_sequences
    ADD CONSTRAINT employee_id_sequences_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.roles(role_id);


--
-- Name: incidents incidents_shipment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.incidents
    ADD CONSTRAINT incidents_shipment_id_fkey FOREIGN KEY (shipment_id) REFERENCES public.shipments(shipment_id);


--
-- Name: notifications notifications_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: packages packages_shipment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.packages
    ADD CONSTRAINT packages_shipment_id_fkey FOREIGN KEY (shipment_id) REFERENCES public.shipments(shipment_id);


--
-- Name: password_reset_requests password_reset_requests_reviewed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.password_reset_requests
    ADD CONSTRAINT password_reset_requests_reviewed_by_fkey FOREIGN KEY (reviewed_by) REFERENCES public.users(user_id) ON DELETE SET NULL;


--
-- Name: password_reset_requests password_reset_requests_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.password_reset_requests
    ADD CONSTRAINT password_reset_requests_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: payments payments_shipment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_shipment_id_fkey FOREIGN KEY (shipment_id) REFERENCES public.shipments(shipment_id);


--
-- Name: pending_credentials pending_credentials_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.pending_credentials
    ADD CONSTRAINT pending_credentials_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: riders riders_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.riders
    ADD CONSTRAINT riders_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(user_id) ON DELETE CASCADE;


--
-- Name: riders riders_vehicle_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.riders
    ADD CONSTRAINT riders_vehicle_id_fkey FOREIGN KEY (vehicle_id) REFERENCES public.vehicles(vehicle_id);


--
-- Name: shipments shipments_customer_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.shipments
    ADD CONSTRAINT shipments_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(customer_id);


--
-- Name: shipments shipments_warehouse_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.shipments
    ADD CONSTRAINT shipments_warehouse_id_fkey FOREIGN KEY (warehouse_id) REFERENCES public.warehouses(warehouse_id);


--
-- Name: tracking_events tracking_events_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.tracking_events
    ADD CONSTRAINT tracking_events_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(user_id) ON DELETE SET NULL;


--
-- Name: tracking_events tracking_events_shipment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.tracking_events
    ADD CONSTRAINT tracking_events_shipment_id_fkey FOREIGN KEY (shipment_id) REFERENCES public.shipments(shipment_id);


--
-- Name: users users_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.roles(role_id);


--
-- Name: users users_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: users users_warehouse_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_warehouse_id_fkey FOREIGN KEY (warehouse_id) REFERENCES public.warehouses(warehouse_id);


--
-- Name: password_reset_requests Administrators read password reset requests; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Administrators read password reset requests" ON public.password_reset_requests FOR SELECT TO authenticated USING ((public.current_role_name() = 'Administrator'::text));


--
-- Name: delivery_zones Authenticated can read active delivery zones; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY "Authenticated can read active delivery zones" ON public.delivery_zones FOR SELECT TO authenticated USING (is_active);


--
-- Name: delivery_assignments assignments_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY assignments_insert ON public.delivery_assignments FOR INSERT TO authenticated WITH CHECK (((public.current_role_name() = 'Dispatcher'::text) AND (assigned_by = auth.uid())));


--
-- Name: delivery_assignments assignments_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY assignments_read ON public.delivery_assignments FOR SELECT TO authenticated USING (((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Dispatcher'::text])) OR (rider_id = public.current_rider_id())));


--
-- Name: audit_logs; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs audit_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY audit_read ON public.audit_logs FOR SELECT TO authenticated USING ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text])));


--
-- Name: complaints; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.complaints ENABLE ROW LEVEL SECURITY;

--
-- Name: complaints complaints_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY complaints_insert ON public.complaints FOR INSERT TO authenticated WITH CHECK (((customer_id = public.current_customer_id()) AND (public.current_role_name() = 'Customer'::text) AND ((shipment_id IS NULL) OR public.can_access_shipment(shipment_id))));


--
-- Name: complaints complaints_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY complaints_read ON public.complaints FOR SELECT TO authenticated USING (((customer_id = public.current_customer_id()) OR (public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Dispatcher'::text]))));


--
-- Name: complaints complaints_staff_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY complaints_staff_update ON public.complaints FOR UPDATE TO authenticated USING ((public.current_role_name() = 'Operations Manager'::text)) WITH CHECK ((public.current_role_name() = 'Operations Manager'::text));


--
-- Name: customers; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.customers ENABLE ROW LEVEL SECURITY;

--
-- Name: customers customers_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY customers_read ON public.customers FOR SELECT TO authenticated USING (((user_id = auth.uid()) OR (public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Dispatcher'::text, 'Finance Officer'::text]))));


--
-- Name: customers customers_update_own; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY customers_update_own ON public.customers FOR UPDATE TO authenticated USING ((user_id = auth.uid())) WITH CHECK ((user_id = auth.uid()));


--
-- Name: delivery_assignments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.delivery_assignments ENABLE ROW LEVEL SECURITY;

--
-- Name: delivery_proof; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.delivery_proof ENABLE ROW LEVEL SECURITY;

--
-- Name: delivery_zones; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.delivery_zones ENABLE ROW LEVEL SECURITY;

--
-- Name: employee_counters; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.employee_counters ENABLE ROW LEVEL SECURITY;

--
-- Name: employee_id_sequences; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.employee_id_sequences ENABLE ROW LEVEL SECURITY;

--
-- Name: incidents; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.incidents ENABLE ROW LEVEL SECURITY;

--
-- Name: incidents incidents_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY incidents_read ON public.incidents FOR SELECT TO authenticated USING ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text])));


--
-- Name: incidents incidents_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY incidents_update ON public.incidents FOR UPDATE TO authenticated USING ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text]))) WITH CHECK ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text])));


--
-- Name: notifications; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: notifications notifications_mark_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notifications_mark_read ON public.notifications FOR UPDATE TO authenticated USING ((user_id = auth.uid())) WITH CHECK ((user_id = auth.uid()));


--
-- Name: notifications notifications_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY notifications_read ON public.notifications FOR SELECT TO authenticated USING ((user_id = auth.uid()));


--
-- Name: packages; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.packages ENABLE ROW LEVEL SECURITY;

--
-- Name: packages packages_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY packages_insert ON public.packages FOR INSERT TO authenticated WITH CHECK (((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Dispatcher'::text])) OR ((public.current_role_name() = 'Customer'::text) AND (EXISTS ( SELECT 1
   FROM public.shipments s
  WHERE ((s.shipment_id = packages.shipment_id) AND (s.customer_id = public.current_customer_id())))))));


--
-- Name: packages packages_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY packages_read ON public.packages FOR SELECT TO authenticated USING (public.can_access_shipment(shipment_id));


--
-- Name: password_reset_requests; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.password_reset_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: payments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;

--
-- Name: payments payments_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY payments_insert ON public.payments FOR INSERT TO authenticated WITH CHECK ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Finance Officer'::text])));


--
-- Name: payments payments_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY payments_read ON public.payments FOR SELECT TO authenticated USING (((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Finance Officer'::text])) OR (EXISTS ( SELECT 1
   FROM public.shipments s
  WHERE ((s.shipment_id = payments.shipment_id) AND (s.customer_id = public.current_customer_id()))))));


--
-- Name: payments payments_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY payments_update ON public.payments FOR UPDATE TO authenticated USING ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Finance Officer'::text]))) WITH CHECK ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Finance Officer'::text])));


--
-- Name: pending_credentials; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.pending_credentials ENABLE ROW LEVEL SECURITY;

--
-- Name: delivery_proof proof_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY proof_insert ON public.delivery_proof FOR INSERT TO authenticated WITH CHECK (((rider_id = public.current_rider_id()) AND (EXISTS ( SELECT 1
   FROM public.delivery_assignments da
  WHERE ((da.shipment_id = delivery_proof.shipment_id) AND (da.rider_id = public.current_rider_id()) AND (da.completed_at IS NULL)))) AND (delivered_at IS NOT NULL) AND (NULLIF(TRIM(BOTH FROM recipient_name), ''::text) IS NOT NULL) AND (NULLIF(TRIM(BOTH FROM proof_url), ''::text) IS NOT NULL)));


--
-- Name: delivery_proof proof_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY proof_read ON public.delivery_proof FOR SELECT TO authenticated USING (public.can_access_shipment(shipment_id));


--
-- Name: riders; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.riders ENABLE ROW LEVEL SECURITY;

--
-- Name: riders riders_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY riders_read ON public.riders FOR SELECT TO authenticated USING (((user_id = auth.uid()) OR (public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Dispatcher'::text]))));


--
-- Name: riders riders_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY riders_write ON public.riders TO authenticated USING ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Dispatcher'::text]))) WITH CHECK ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Dispatcher'::text])));


--
-- Name: roles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.roles ENABLE ROW LEVEL SECURITY;

--
-- Name: roles roles_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY roles_read ON public.roles FOR SELECT TO authenticated USING (true);


--
-- Name: routes; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.routes ENABLE ROW LEVEL SECURITY;

--
-- Name: routes routes_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY routes_read ON public.routes FOR SELECT TO authenticated USING (true);


--
-- Name: routes routes_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY routes_write ON public.routes TO authenticated USING ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Dispatcher'::text]))) WITH CHECK ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Dispatcher'::text])));


--
-- Name: shipments; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.shipments ENABLE ROW LEVEL SECURITY;

--
-- Name: shipments shipments_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY shipments_insert ON public.shipments FOR INSERT TO authenticated WITH CHECK (((customer_id = public.current_customer_id()) AND (status = 'Created'::text) AND (delivered_at IS NULL)));


--
-- Name: shipments shipments_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY shipments_read ON public.shipments FOR SELECT TO authenticated USING (public.can_access_shipment(shipment_id));


--
-- Name: shipments shipments_staff_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY shipments_staff_update ON public.shipments FOR UPDATE TO authenticated USING ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Dispatcher'::text]))) WITH CHECK ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Dispatcher'::text])));


--
-- Name: tracking_events; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.tracking_events ENABLE ROW LEVEL SECURITY;

--
-- Name: tracking_events tracking_insert; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY tracking_insert ON public.tracking_events FOR INSERT TO authenticated WITH CHECK (((created_by = auth.uid()) AND ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Dispatcher'::text])) OR ((public.current_role_name() = 'Warehouse Staff'::text) AND (EXISTS ( SELECT 1
   FROM public.shipments s
  WHERE ((s.shipment_id = tracking_events.shipment_id) AND (s.warehouse_id = public.current_warehouse_id()))))) OR ((public.current_role_name() = 'Delivery Rider'::text) AND (EXISTS ( SELECT 1
   FROM public.delivery_assignments da
  WHERE ((da.shipment_id = tracking_events.shipment_id) AND (da.rider_id = public.current_rider_id()) AND (da.completed_at IS NULL))))))));


--
-- Name: tracking_events tracking_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY tracking_read ON public.tracking_events FOR SELECT TO authenticated USING (public.can_access_shipment(shipment_id));


--
-- Name: users; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;

--
-- Name: users users_admin_update; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY users_admin_update ON public.users FOR UPDATE TO authenticated USING ((public.current_role_name() = 'Administrator'::text)) WITH CHECK ((public.current_role_name() = 'Administrator'::text));


--
-- Name: users users_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY users_read ON public.users FOR SELECT TO authenticated USING (((user_id = auth.uid()) OR (public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Dispatcher'::text]))));


--
-- Name: vehicles; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.vehicles ENABLE ROW LEVEL SECURITY;

--
-- Name: vehicles vehicles_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY vehicles_read ON public.vehicles FOR SELECT TO authenticated USING (true);


--
-- Name: vehicles vehicles_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY vehicles_write ON public.vehicles TO authenticated USING ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Dispatcher'::text]))) WITH CHECK ((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Dispatcher'::text])));


--
-- Name: warehouses; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.warehouses ENABLE ROW LEVEL SECURITY;

--
-- Name: warehouses warehouses_read; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY warehouses_read ON public.warehouses FOR SELECT TO authenticated USING (((public.current_role_name() = ANY (ARRAY['Administrator'::text, 'Operations Manager'::text, 'Dispatcher'::text, 'Finance Officer'::text])) OR ((public.current_role_name() = 'Warehouse Staff'::text) AND (warehouse_id = public.current_warehouse_id()))));


--
-- Name: warehouses warehouses_read_riders; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY warehouses_read_riders ON public.warehouses FOR SELECT USING ((public.current_role_name() = 'Delivery Rider'::text));


--
-- Name: warehouses warehouses_write; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY warehouses_write ON public.warehouses TO authenticated USING ((public.current_role_name() = 'Administrator'::text)) WITH CHECK ((public.current_role_name() = 'Administrator'::text));


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: pg_database_owner
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION apply_tracking_event(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.apply_tracking_event() TO authenticated;
GRANT ALL ON FUNCTION public.apply_tracking_event() TO service_role;


--
-- Name: FUNCTION assign_shipment_rider_integrated(p_shipment_id uuid, p_rider_id uuid); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.assign_shipment_rider_integrated(p_shipment_id uuid, p_rider_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.assign_shipment_rider_integrated(p_shipment_id uuid, p_rider_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.assign_shipment_rider_integrated(p_shipment_id uuid, p_rider_id uuid) TO service_role;


--
-- Name: FUNCTION block_customer_role_change(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.block_customer_role_change() TO service_role;


--
-- Name: FUNCTION block_tracking_changes(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.block_tracking_changes() TO authenticated;
GRANT ALL ON FUNCTION public.block_tracking_changes() TO service_role;


--
-- Name: FUNCTION can_access_shipment(target_shipment_id uuid); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.can_access_shipment(target_shipment_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_access_shipment(target_shipment_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_access_shipment(target_shipment_id uuid) TO service_role;


--
-- Name: FUNCTION cancel_shipment(p_shipment_id uuid, p_reason text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.cancel_shipment(p_shipment_id uuid, p_reason text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.cancel_shipment(p_shipment_id uuid, p_reason text) TO service_role;
GRANT ALL ON FUNCTION public.cancel_shipment(p_shipment_id uuid, p_reason text) TO authenticated;


--
-- Name: FUNCTION close_assignment_at_warehouse(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.close_assignment_at_warehouse() TO service_role;


--
-- Name: FUNCTION close_reset_request(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.close_reset_request() TO service_role;


--
-- Name: FUNCTION complete_delivery_with_proof_integrated(p_shipment_id uuid, p_recipient_name text, p_proof_url text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.complete_delivery_with_proof_integrated(p_shipment_id uuid, p_recipient_name text, p_proof_url text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.complete_delivery_with_proof_integrated(p_shipment_id uuid, p_recipient_name text, p_proof_url text) TO authenticated;
GRANT ALL ON FUNCTION public.complete_delivery_with_proof_integrated(p_shipment_id uuid, p_recipient_name text, p_proof_url text) TO service_role;


--
-- Name: FUNCTION complete_password_reset_requests(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.complete_password_reset_requests() FROM PUBLIC;
GRANT ALL ON FUNCTION public.complete_password_reset_requests() TO service_role;
GRANT ALL ON FUNCTION public.complete_password_reset_requests() TO authenticated;


--
-- Name: FUNCTION create_initial_event(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.create_initial_event() TO authenticated;
GRANT ALL ON FUNCTION public.create_initial_event() TO service_role;


--
-- Name: FUNCTION create_shipment_with_package(p_recipient_name text, p_recipient_contact text, p_pickup_address text, p_delivery_address text, p_package_description text, p_package_weight_kg numeric, p_package_quantity integer, p_delivery_zone_id uuid); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.create_shipment_with_package(p_recipient_name text, p_recipient_contact text, p_pickup_address text, p_delivery_address text, p_package_description text, p_package_weight_kg numeric, p_package_quantity integer, p_delivery_zone_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_shipment_with_package(p_recipient_name text, p_recipient_contact text, p_pickup_address text, p_delivery_address text, p_package_description text, p_package_weight_kg numeric, p_package_quantity integer, p_delivery_zone_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.create_shipment_with_package(p_recipient_name text, p_recipient_contact text, p_pickup_address text, p_delivery_address text, p_package_description text, p_package_weight_kg numeric, p_package_quantity integer, p_delivery_zone_id uuid) TO authenticated;


--
-- Name: FUNCTION current_customer_id(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.current_customer_id() TO authenticated;
GRANT ALL ON FUNCTION public.current_customer_id() TO service_role;


--
-- Name: FUNCTION current_rider_id(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.current_rider_id() TO authenticated;
GRANT ALL ON FUNCTION public.current_rider_id() TO service_role;


--
-- Name: FUNCTION current_role_name(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.current_role_name() TO authenticated;
GRANT ALL ON FUNCTION public.current_role_name() TO service_role;


--
-- Name: FUNCTION current_warehouse_id(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.current_warehouse_id() FROM PUBLIC;
GRANT ALL ON FUNCTION public.current_warehouse_id() TO authenticated;
GRANT ALL ON FUNCTION public.current_warehouse_id() TO service_role;


--
-- Name: FUNCTION expire_pending_accounts(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.expire_pending_accounts() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expire_pending_accounts() TO service_role;


--
-- Name: FUNCTION gen_tracking_no(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.gen_tracking_no() TO authenticated;
GRANT ALL ON FUNCTION public.gen_tracking_no() TO service_role;


--
-- Name: FUNCTION handle_new_user(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.handle_new_user() TO authenticated;
GRANT ALL ON FUNCTION public.handle_new_user() TO service_role;


--
-- Name: FUNCTION log_audit(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.log_audit() TO authenticated;
GRANT ALL ON FUNCTION public.log_audit() TO service_role;


--
-- Name: FUNCTION next_employee_no(p_role_name text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.next_employee_no(p_role_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.next_employee_no(p_role_name text) TO service_role;


--
-- Name: FUNCTION next_staff_employee_no(p_role_id bigint, p_prefix text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.next_staff_employee_no(p_role_id bigint, p_prefix text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.next_staff_employee_no(p_role_id bigint, p_prefix text) TO service_role;


--
-- Name: FUNCTION notify_rider_assignment(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.notify_rider_assignment() TO service_role;


--
-- Name: FUNCTION notify_tracking_event_integrated(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.notify_tracking_event_integrated() TO service_role;


--
-- Name: FUNCTION password_changed(); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.password_changed() FROM PUBLIC;
GRANT ALL ON FUNCTION public.password_changed() TO service_role;
GRANT ALL ON FUNCTION public.password_changed() TO authenticated;


--
-- Name: FUNCTION prevent_direct_shipment_status_change_integrated(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.prevent_direct_shipment_status_change_integrated() TO service_role;


--
-- Name: FUNCTION quote_shipping_breakdown(p_weight_kg numeric, p_quantity integer); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.quote_shipping_breakdown(p_weight_kg numeric, p_quantity integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quote_shipping_breakdown(p_weight_kg numeric, p_quantity integer) TO service_role;
GRANT ALL ON FUNCTION public.quote_shipping_breakdown(p_weight_kg numeric, p_quantity integer) TO authenticated;


--
-- Name: FUNCTION quote_shipping_fee(p_weight_kg numeric, p_quantity integer); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.quote_shipping_fee(p_weight_kg numeric, p_quantity integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.quote_shipping_fee(p_weight_kg numeric, p_quantity integer) TO service_role;
GRANT ALL ON FUNCTION public.quote_shipping_fee(p_weight_kg numeric, p_quantity integer) TO authenticated;


--
-- Name: FUNCTION reveal_temp_password(p_employee_no text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.reveal_temp_password(p_employee_no text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reveal_temp_password(p_employee_no text) TO service_role;
GRANT ALL ON FUNCTION public.reveal_temp_password(p_employee_no text) TO anon;
GRANT ALL ON FUNCTION public.reveal_temp_password(p_employee_no text) TO authenticated;


--
-- Name: FUNCTION sync_rider_profile(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.sync_rider_profile() TO service_role;


--
-- Name: FUNCTION sync_shipment_status_from_tracking(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.sync_shipment_status_from_tracking() TO service_role;


--
-- Name: FUNCTION update_own_full_name(p_full_name text); Type: ACL; Schema: public; Owner: postgres
--

REVOKE ALL ON FUNCTION public.update_own_full_name(p_full_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.update_own_full_name(p_full_name text) TO service_role;
GRANT ALL ON FUNCTION public.update_own_full_name(p_full_name text) TO authenticated;


--
-- Name: FUNCTION validate_cod_payment_delivery(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.validate_cod_payment_delivery() TO service_role;


--
-- Name: TABLE audit_logs; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.audit_logs TO anon;
GRANT ALL ON TABLE public.audit_logs TO authenticated;
GRANT ALL ON TABLE public.audit_logs TO service_role;


--
-- Name: SEQUENCE audit_logs_log_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE public.audit_logs_log_id_seq TO authenticated;
GRANT SELECT,USAGE ON SEQUENCE public.audit_logs_log_id_seq TO service_role;


--
-- Name: TABLE complaints; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.complaints TO anon;
GRANT ALL ON TABLE public.complaints TO authenticated;
GRANT ALL ON TABLE public.complaints TO service_role;


--
-- Name: TABLE customers; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.customers TO anon;
GRANT ALL ON TABLE public.customers TO authenticated;
GRANT ALL ON TABLE public.customers TO service_role;


--
-- Name: TABLE delivery_assignments; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.delivery_assignments TO anon;
GRANT ALL ON TABLE public.delivery_assignments TO authenticated;
GRANT ALL ON TABLE public.delivery_assignments TO service_role;


--
-- Name: TABLE delivery_proof; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.delivery_proof TO anon;
GRANT ALL ON TABLE public.delivery_proof TO authenticated;
GRANT ALL ON TABLE public.delivery_proof TO service_role;


--
-- Name: TABLE delivery_zones; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.delivery_zones TO anon;
GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.delivery_zones TO authenticated;
GRANT ALL ON TABLE public.delivery_zones TO service_role;


--
-- Name: TABLE employee_counters; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.employee_counters TO service_role;


--
-- Name: TABLE employee_id_sequences; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.employee_id_sequences TO service_role;


--
-- Name: TABLE incidents; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.incidents TO anon;
GRANT ALL ON TABLE public.incidents TO authenticated;
GRANT ALL ON TABLE public.incidents TO service_role;


--
-- Name: TABLE notifications; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.notifications TO anon;
GRANT ALL ON TABLE public.notifications TO authenticated;
GRANT ALL ON TABLE public.notifications TO service_role;


--
-- Name: TABLE packages; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.packages TO anon;
GRANT ALL ON TABLE public.packages TO authenticated;
GRANT ALL ON TABLE public.packages TO service_role;


--
-- Name: TABLE password_reset_requests; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.password_reset_requests TO authenticated;
GRANT ALL ON TABLE public.password_reset_requests TO service_role;


--
-- Name: TABLE payments; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.payments TO anon;
GRANT ALL ON TABLE public.payments TO authenticated;
GRANT ALL ON TABLE public.payments TO service_role;


--
-- Name: TABLE pending_credentials; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.pending_credentials TO service_role;


--
-- Name: TABLE riders; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.riders TO anon;
GRANT ALL ON TABLE public.riders TO authenticated;
GRANT ALL ON TABLE public.riders TO service_role;


--
-- Name: TABLE roles; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.roles TO anon;
GRANT ALL ON TABLE public.roles TO authenticated;
GRANT ALL ON TABLE public.roles TO service_role;


--
-- Name: SEQUENCE roles_role_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE public.roles_role_id_seq TO authenticated;
GRANT SELECT,USAGE ON SEQUENCE public.roles_role_id_seq TO service_role;


--
-- Name: TABLE routes; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.routes TO anon;
GRANT ALL ON TABLE public.routes TO authenticated;
GRANT ALL ON TABLE public.routes TO service_role;


--
-- Name: SEQUENCE routes_route_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE public.routes_route_id_seq TO authenticated;
GRANT SELECT,USAGE ON SEQUENCE public.routes_route_id_seq TO service_role;


--
-- Name: TABLE shipments; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.shipments TO anon;
GRANT ALL ON TABLE public.shipments TO authenticated;
GRANT ALL ON TABLE public.shipments TO service_role;


--
-- Name: TABLE tracking_events; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.tracking_events TO anon;
GRANT ALL ON TABLE public.tracking_events TO authenticated;
GRANT ALL ON TABLE public.tracking_events TO service_role;


--
-- Name: TABLE users; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.users TO anon;
GRANT ALL ON TABLE public.users TO authenticated;
GRANT ALL ON TABLE public.users TO service_role;


--
-- Name: TABLE vehicles; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.vehicles TO anon;
GRANT ALL ON TABLE public.vehicles TO authenticated;
GRANT ALL ON TABLE public.vehicles TO service_role;


--
-- Name: SEQUENCE vehicles_vehicle_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE public.vehicles_vehicle_id_seq TO authenticated;
GRANT SELECT,USAGE ON SEQUENCE public.vehicles_vehicle_id_seq TO service_role;


--
-- Name: TABLE warehouses; Type: ACL; Schema: public; Owner: postgres
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.warehouses TO anon;
GRANT ALL ON TABLE public.warehouses TO authenticated;
GRANT ALL ON TABLE public.warehouses TO service_role;


--
-- Name: SEQUENCE warehouses_warehouse_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE public.warehouses_warehouse_id_seq TO authenticated;
GRANT SELECT,USAGE ON SEQUENCE public.warehouses_warehouse_id_seq TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: postgres
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: supabase_admin
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--

\unrestrict cU5LQxztCk8IshIuyBOmlTM38bhwsKuKbxZRtpkVyEz0Ig0PB0seJOMCaRKiY5W

