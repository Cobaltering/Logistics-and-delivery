-- DeLogistics backup-only RPC.
-- Apply only after reviewing the target project. This file creates/replaces one
-- function and changes only its EXECUTE privileges; it does not alter tables,
-- triggers, policies, or existing rows beyond writing one audit_logs row per call.
--
-- The export includes all rows from the requested operational tables plus the
-- agreed routes, vehicles, and employee-number state tables. Password-reset
-- tables are intentionally excluded.

CREATE OR REPLACE FUNCTION public.export_backup()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_admin_id uuid := auth.uid();
  v_admin_name text;
  v_backup_id uuid := pg_catalog.gen_random_uuid();
  v_created_at timestamptz := pg_catalog.clock_timestamp();
  v_tables jsonb;
  v_counts jsonb := '{}'::jsonb;
  v_checksum text;
  v_table text;
  v_result jsonb;
  v_table_names text[] := ARRAY[
    'roles', 'warehouses', 'delivery_zones', 'routes', 'vehicles',
    'employee_counters', 'employee_id_sequences', 'users', 'customers',
    'riders', 'shipments', 'packages', 'delivery_assignments',
    'tracking_events', 'delivery_proof', 'payments', 'complaints',
    'incidents', 'notifications', 'audit_logs'
  ];
BEGIN
  IF v_admin_id IS NULL
     OR public.current_role_name() IS DISTINCT FROM 'Administrator' THEN
    RAISE EXCEPTION 'An active Administrator account is required'
      USING ERRCODE = '42501';
  END IF;

  SELECT u.full_name
  INTO v_admin_name
  FROM public.users AS u
  WHERE u.user_id = v_admin_id;

  -- One SQL statement gives every table aggregate the same MVCC snapshot.
  SELECT pg_catalog.jsonb_build_object(
    'roles', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.role_id) FROM public.roles AS t), '[]'::jsonb),
    'warehouses', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.warehouse_id) FROM public.warehouses AS t), '[]'::jsonb),
    'delivery_zones', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.zone_id) FROM public.delivery_zones AS t), '[]'::jsonb),
    'routes', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.route_id) FROM public.routes AS t), '[]'::jsonb),
    'vehicles', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.vehicle_id) FROM public.vehicles AS t), '[]'::jsonb),
    'employee_counters', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.dept_code, t.year) FROM public.employee_counters AS t), '[]'::jsonb),
    'employee_id_sequences', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.role_id) FROM public.employee_id_sequences AS t), '[]'::jsonb),
    'users', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.user_id) FROM public.users AS t), '[]'::jsonb),
    'customers', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.customer_id) FROM public.customers AS t), '[]'::jsonb),
    'riders', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.rider_id) FROM public.riders AS t), '[]'::jsonb),
    'shipments', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.shipment_id) FROM public.shipments AS t), '[]'::jsonb),
    'packages', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.package_id) FROM public.packages AS t), '[]'::jsonb),
    'delivery_assignments', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.assignment_id) FROM public.delivery_assignments AS t), '[]'::jsonb),
    'tracking_events', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.event_id) FROM public.tracking_events AS t), '[]'::jsonb),
    'delivery_proof', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.proof_id) FROM public.delivery_proof AS t), '[]'::jsonb),
    'payments', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.payment_id) FROM public.payments AS t), '[]'::jsonb),
    'complaints', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.complaint_id) FROM public.complaints AS t), '[]'::jsonb),
    'incidents', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.incident_id) FROM public.incidents AS t), '[]'::jsonb),
    'notifications', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.notification_id) FROM public.notifications AS t), '[]'::jsonb),
    'audit_logs', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) ORDER BY t.log_id) FROM public.audit_logs AS t), '[]'::jsonb)
  )
  INTO v_tables;

  FOREACH v_table IN ARRAY v_table_names LOOP
    v_counts := v_counts || pg_catalog.jsonb_build_object(
      v_table,
      pg_catalog.jsonb_array_length(v_tables -> v_table)
    );
  END LOOP;

  v_result := pg_catalog.jsonb_build_object(
    'format_version', 1,
    'backup_id', v_backup_id,
    'created_at', v_created_at,
    'created_by', v_admin_id,
    'created_by_name', COALESCE(v_admin_name, 'Administrator'),
    'row_counts', v_counts,
    'tables', v_tables
  );
  v_checksum := pg_catalog.md5(v_result::text);
  v_result := v_result || pg_catalog.jsonb_build_object('checksum', v_checksum);

  INSERT INTO public.audit_logs (user_id, action, table_name, record_id, details)
  VALUES (
    v_admin_id,
    'BACKUP',
    'backup_recovery',
    v_backup_id::text,
    pg_catalog.jsonb_build_object(
      'operation', 'backup',
      'backup_id', v_backup_id,
      'admin_name', COALESCE(v_admin_name, 'Administrator'),
      'row_counts', v_counts,
      'checksum', v_checksum
    )
  );

  RETURN v_result::text;
END;
$function$;

REVOKE ALL ON FUNCTION public.export_backup() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.export_backup() TO authenticated;
