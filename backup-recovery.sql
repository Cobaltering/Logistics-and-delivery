-- DeLogistics backup and recovery RPCs.
-- Apply only to a separate Supabase test project first. This file has not been
-- executed against production. The creating role must own the public tables
-- because restore_backup temporarily disables and restores user triggers.
--
-- The export aggregates every row in one SELECT snapshot; it does not fetch
-- table rows through the PostgREST 1,000-row API limit.
-- Included tables: the 16 requested tables, their routes/vehicles FK targets,
-- and the two employee-number state tables. Password-reset tables are omitted.
--
-- Existing limitation intentionally left unchanged: next_staff_employee_no()
-- chooses the first employee_no absent from users and does not consult
-- employee_id_sequences. A user number can therefore be reused after its user
-- row is removed. This backup/restore does not change that allocator.

CREATE SCHEMA IF NOT EXISTS delogistics_backup_private;
REVOKE ALL ON SCHEMA delogistics_backup_private FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION delogistics_backup_private.assert_active_admin()
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
BEGIN
  IF v_user_id IS NULL
     OR public.current_role_name() IS DISTINCT FROM 'Administrator' THEN
    RAISE EXCEPTION 'An active Administrator account is required'
      USING ERRCODE = '42501';
  END IF;

  RETURN v_user_id;
END;
$function$;

REVOKE ALL ON FUNCTION delogistics_backup_private.assert_active_admin() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.export_backup()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_admin_id uuid := delogistics_backup_private.assert_active_admin();
  v_admin_name text;
  v_backup_id uuid := gen_random_uuid();
  v_created_at timestamptz := clock_timestamp();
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
  SELECT u.full_name INTO v_admin_name
  FROM public.users AS u
  WHERE u.user_id = v_admin_id;

  -- All table subqueries intentionally live in this single statement so that
  -- PostgreSQL evaluates them against one MVCC snapshot.
  SELECT jsonb_build_object(
    'roles', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.role_id) FROM public.roles AS t), '[]'::jsonb),
    'warehouses', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.warehouse_id) FROM public.warehouses AS t), '[]'::jsonb),
    'delivery_zones', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.zone_id) FROM public.delivery_zones AS t), '[]'::jsonb),
    'routes', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.route_id) FROM public.routes AS t), '[]'::jsonb),
    'vehicles', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.vehicle_id) FROM public.vehicles AS t), '[]'::jsonb),
    'employee_counters', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.dept_code, t.year) FROM public.employee_counters AS t), '[]'::jsonb),
    'employee_id_sequences', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.role_id) FROM public.employee_id_sequences AS t), '[]'::jsonb),
    'users', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.user_id) FROM public.users AS t), '[]'::jsonb),
    'customers', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.customer_id) FROM public.customers AS t), '[]'::jsonb),
    'riders', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.rider_id) FROM public.riders AS t), '[]'::jsonb),
    'shipments', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.shipment_id) FROM public.shipments AS t), '[]'::jsonb),
    'packages', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.package_id) FROM public.packages AS t), '[]'::jsonb),
    'delivery_assignments', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.assignment_id) FROM public.delivery_assignments AS t), '[]'::jsonb),
    'tracking_events', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.event_id) FROM public.tracking_events AS t), '[]'::jsonb),
    'delivery_proof', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.proof_id) FROM public.delivery_proof AS t), '[]'::jsonb),
    'payments', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.payment_id) FROM public.payments AS t), '[]'::jsonb),
    'complaints', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.complaint_id) FROM public.complaints AS t), '[]'::jsonb),
    'incidents', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.incident_id) FROM public.incidents AS t), '[]'::jsonb),
    'notifications', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.notification_id) FROM public.notifications AS t), '[]'::jsonb),
    'audit_logs', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.log_id) FROM public.audit_logs AS t), '[]'::jsonb)
  ) INTO v_tables;

  FOREACH v_table IN ARRAY v_table_names LOOP
    v_counts := v_counts || jsonb_build_object(
      v_table,
      jsonb_array_length(v_tables -> v_table)
    );
  END LOOP;

  v_result := jsonb_build_object(
    'format_version', 1,
    'backup_id', v_backup_id,
    'created_at', v_created_at,
    'created_by', v_admin_id,
    'created_by_name', COALESCE(v_admin_name, 'Administrator'),
    'row_counts', v_counts,
    'tables', v_tables
  );
  v_checksum := md5(v_result::text);
  v_result := v_result || jsonb_build_object('checksum', v_checksum);

  INSERT INTO public.audit_logs (user_id, action, table_name, record_id, details)
  VALUES (
    v_admin_id,
    'BACKUP',
    'backup_recovery',
    v_backup_id::text,
    jsonb_build_object(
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

CREATE OR REPLACE FUNCTION delogistics_backup_private.preview_backup(p_backup jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_table_names text[] := ARRAY[
    'roles', 'warehouses', 'delivery_zones', 'routes', 'vehicles',
    'employee_counters', 'employee_id_sequences', 'users', 'customers',
    'riders', 'shipments', 'packages', 'delivery_assignments',
    'tracking_events', 'delivery_proof', 'payments', 'complaints',
    'incidents', 'notifications', 'audit_logs'
  ];
  v_table text;
  v_rows jsonb;
  v_row jsonb;
  v_normalized jsonb;
  v_existing jsonb;
  v_key jsonb;
  v_key_name text;
  v_seen jsonb;
  v_employee_owners jsonb := '{}'::jsonb;
  v_employee_no text;
  v_user_id uuid;
  v_other_user_id uuid;
  v_pk text;
  v_added integer;
  v_changed integer;
  v_left_alone integer;
  v_counts jsonb := '{}'::jsonb;
  v_issues jsonb := '[]'::jsonb;
  v_protected jsonb := '[]'::jsonb;
  v_protected_fields text[];
  v_admin_id uuid := auth.uid();
  v_admin_role_id integer;
  v_blocking_count integer := 0;
  v_total_rows bigint := 0;
  v_checksum text;
BEGIN
  SELECT u.role_id INTO v_admin_role_id
  FROM public.users AS u
  WHERE u.user_id = v_admin_id;

  IF p_backup IS NULL OR jsonb_typeof(p_backup) <> 'object' THEN
    RAISE EXCEPTION 'Backup must be a JSON object';
  END IF;
  IF p_backup ->> 'format_version' IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'Unsupported backup format version';
  END IF;
  IF jsonb_typeof(p_backup -> 'tables') IS DISTINCT FROM 'object'
     OR jsonb_typeof(p_backup -> 'row_counts') IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Backup is missing its tables or row_counts object';
  END IF;
  IF (
    SELECT count(*)
    FROM jsonb_object_keys(p_backup -> 'tables')
  ) <> cardinality(v_table_names) THEN
    RAISE EXCEPTION 'Backup table set does not match this restore format';
  END IF;
  IF p_backup ->> 'backup_id' IS NULL
     OR p_backup ->> 'created_at' IS NULL
     OR p_backup ->> 'created_by_name' IS NULL
     OR p_backup ->> 'created_by' IS NULL
     OR p_backup ->> 'checksum' IS NULL THEN
    RAISE EXCEPTION 'Backup metadata is incomplete';
  END IF;
  PERFORM (p_backup ->> 'backup_id')::uuid;
  PERFORM (p_backup ->> 'created_at')::timestamptz;
  PERFORM (p_backup ->> 'created_by')::uuid;
  v_checksum := md5((p_backup - 'checksum')::text);
  IF p_backup ->> 'checksum' IS DISTINCT FROM v_checksum THEN
    RAISE EXCEPTION 'Backup checksum mismatch; the file is corrupted or modified';
  END IF;
  IF NOT EXISTS (
    SELECT 1
    FROM public.audit_logs AS al
    WHERE al.table_name = 'backup_recovery'
      AND al.action = 'BACKUP'
      AND al.record_id = p_backup ->> 'backup_id'
      AND al.user_id = (p_backup ->> 'created_by')::uuid
      AND al.details ->> 'checksum' = v_checksum
  ) THEN
    RAISE EXCEPTION 'Backup does not match a recorded export; the file is corrupted or not from this project';
  END IF;

  FOREACH v_table IN ARRAY v_table_names LOOP
    IF NOT (p_backup -> 'tables' ? v_table) THEN
      RAISE EXCEPTION 'Backup is missing the % table array', v_table;
    END IF;

    v_rows := p_backup -> 'tables' -> v_table;
    IF jsonb_typeof(v_rows) IS DISTINCT FROM 'array' THEN
      RAISE EXCEPTION 'Backup table % must be a JSON array', v_table;
    END IF;
    IF (p_backup -> 'row_counts' ->> v_table)::integer
       IS DISTINCT FROM jsonb_array_length(v_rows) THEN
      RAISE EXCEPTION 'Backup row count does not match the % table array', v_table;
    END IF;

    v_added := 0;
    v_changed := 0;
    v_left_alone := 0;
    v_seen := '{}'::jsonb;

    FOR v_row IN SELECT item.value FROM jsonb_array_elements(v_rows) AS item(value) LOOP
      IF jsonb_typeof(v_row) <> 'object' THEN
        RAISE EXCEPTION 'Every row in % must be a JSON object', v_table;
      END IF;
      IF EXISTS (
        SELECT 1
        FROM information_schema.columns AS c
        WHERE c.table_schema = 'public'
          AND c.table_name = v_table
          AND NOT (v_row ? c.column_name)
      ) OR EXISTS (
        SELECT 1
        FROM jsonb_object_keys(v_row) AS supplied(key)
        WHERE NOT EXISTS (
          SELECT 1
          FROM information_schema.columns AS c
          WHERE c.table_schema = 'public'
            AND c.table_name = v_table
            AND c.column_name = supplied.key
        )
      ) THEN
        RAISE EXCEPTION 'Row shape does not match the current % schema', v_table;
      END IF;

      CASE v_table
        WHEN 'roles' THEN v_pk := 'role_id';
        WHEN 'warehouses' THEN v_pk := 'warehouse_id';
        WHEN 'delivery_zones' THEN v_pk := 'zone_id';
        WHEN 'routes' THEN v_pk := 'route_id';
        WHEN 'vehicles' THEN v_pk := 'vehicle_id';
        WHEN 'employee_id_sequences' THEN v_pk := 'role_id';
        WHEN 'users' THEN v_pk := 'user_id';
        WHEN 'customers' THEN v_pk := 'customer_id';
        WHEN 'riders' THEN v_pk := 'rider_id';
        WHEN 'shipments' THEN v_pk := 'shipment_id';
        WHEN 'packages' THEN v_pk := 'package_id';
        WHEN 'delivery_assignments' THEN v_pk := 'assignment_id';
        WHEN 'tracking_events' THEN v_pk := 'event_id';
        WHEN 'delivery_proof' THEN v_pk := 'proof_id';
        WHEN 'payments' THEN v_pk := 'payment_id';
        WHEN 'complaints' THEN v_pk := 'complaint_id';
        WHEN 'incidents' THEN v_pk := 'incident_id';
        WHEN 'notifications' THEN v_pk := 'notification_id';
        WHEN 'audit_logs' THEN v_pk := 'log_id';
        ELSE v_pk := NULL;
      END CASE;

      IF v_table = 'employee_counters' THEN
        v_key := jsonb_build_object('dept_code', v_row -> 'dept_code', 'year', v_row -> 'year');
      ELSE
        v_key := jsonb_build_object(v_pk, v_row -> v_pk);
      END IF;
      IF v_key IS NULL OR v_key = '{}'::jsonb OR v_key::text LIKE '%: null%' THEN
        RAISE EXCEPTION 'Backup row in % has a missing primary key', v_table;
      END IF;
      v_key_name := v_key::text;
      IF v_seen ? v_key_name THEN
        RAISE EXCEPTION 'Backup contains a duplicate primary key in %', v_table;
      END IF;
      v_seen := v_seen || jsonb_build_object(v_key_name, true);
      v_total_rows := v_total_rows + 1;

      BEGIN
        EXECUTE format(
          'SELECT to_jsonb(r) FROM jsonb_populate_record(NULL::public.%I, $1) AS r',
          v_table
        ) INTO v_normalized USING v_row;
      EXCEPTION WHEN data_exception THEN
        RAISE EXCEPTION 'A row in % contains a value incompatible with the database schema', v_table;
      END;

      IF v_table = 'employee_counters'
         AND (v_normalized ->> 'last_no')::bigint < 0 THEN
        RAISE EXCEPTION 'Employee counter last_no cannot be negative';
      END IF;
      IF v_table = 'employee_id_sequences'
         AND (v_normalized ->> 'last_issued')::bigint < 0 THEN
        RAISE EXCEPTION 'Employee sequence last_issued cannot be negative';
      END IF;

      EXECUTE format(
        'SELECT to_jsonb(t) FROM public.%I AS t WHERE to_jsonb(t) @> $1 LIMIT 1',
        v_table
      ) INTO v_existing USING v_key;

      IF v_table = 'users' THEN
        v_user_id := (v_normalized ->> 'user_id')::uuid;
        v_employee_no := v_normalized ->> 'employee_no';

        IF NOT EXISTS (SELECT 1 FROM auth.users AS au WHERE au.id = v_user_id) THEN
          v_issues := v_issues || jsonb_build_array(jsonb_build_object(
            'table', 'users',
            'record_id', v_user_id,
            'message', 'The referenced auth.users account is missing; this backup cannot restore that profile.',
            'blocking', true
          ));
          v_blocking_count := v_blocking_count + 1;
        END IF;

        IF v_employee_no IS NOT NULL THEN
          IF v_employee_owners ? v_employee_no
             AND v_employee_owners ->> v_employee_no IS DISTINCT FROM v_user_id::text THEN
            v_issues := v_issues || jsonb_build_array(jsonb_build_object(
              'table', 'users',
              'record_id', v_user_id,
              'message', format('Employee number %s is assigned to more than one user in this backup.', v_employee_no),
              'blocking', true
            ));
            v_blocking_count := v_blocking_count + 1;
          ELSE
            v_employee_owners := v_employee_owners || jsonb_build_object(v_employee_no, v_user_id::text);
          END IF;

          IF v_existing IS NULL THEN
            SELECT u.user_id INTO v_other_user_id
            FROM public.users AS u
            WHERE u.employee_no = v_employee_no
              AND u.user_id <> v_user_id
            LIMIT 1;
            IF v_other_user_id IS NOT NULL THEN
              v_issues := v_issues || jsonb_build_array(jsonb_build_object(
                'table', 'users',
                'record_id', v_user_id,
                'message', format('Employee number %s is already assigned to another user.', v_employee_no),
                'blocking', true
              ));
              v_blocking_count := v_blocking_count + 1;
            END IF;
          END IF;
        END IF;
      END IF;

      IF v_existing IS NULL THEN
        v_added := v_added + 1;
      ELSIF v_table IN ('audit_logs', 'tracking_events') THEN
        v_left_alone := v_left_alone + 1;
        IF v_existing IS DISTINCT FROM v_normalized THEN
          v_issues := v_issues || jsonb_build_array(jsonb_build_object(
            'table', v_table,
            'record_id', v_key,
            'message', 'Existing history differs from the backup and will be left unchanged.',
            'blocking', false
          ));
        END IF;
      ELSIF v_table = 'roles'
            AND (v_key ->> 'role_id')::integer = v_admin_role_id THEN
        v_left_alone := v_left_alone + 1;
        IF v_existing IS DISTINCT FROM v_normalized THEN
          v_issues := v_issues || jsonb_build_array(jsonb_build_object(
            'table', 'roles',
            'record_id', v_admin_role_id,
            'message', 'The current Administrator role row will be left unchanged to preserve access.',
            'blocking', false
          ));
        END IF;
      ELSIF v_table = 'users' THEN
        SELECT array_agg(field_name ORDER BY field_name)
        INTO v_protected_fields
        FROM unnest(ARRAY['role_id', 'status', 'must_change_password', 'employee_no']) AS protected(field_name)
        WHERE v_existing -> field_name IS DISTINCT FROM v_normalized -> field_name;

        IF COALESCE(cardinality(v_protected_fields), 0) > 0 THEN
          v_protected := v_protected || jsonb_build_array(jsonb_build_object(
            'user_id', v_user_id,
            'fields', to_jsonb(v_protected_fields)
          ));
        END IF;

        IF (v_existing - ARRAY['role_id', 'status', 'must_change_password', 'employee_no'])
           IS DISTINCT FROM
           (v_normalized - ARRAY['role_id', 'status', 'must_change_password', 'employee_no']) THEN
          v_changed := v_changed + 1;
        ELSE
          v_left_alone := v_left_alone + 1;
        END IF;
      ELSIF v_table = 'employee_counters' THEN
        IF (v_normalized ->> 'last_no')::bigint > (v_existing ->> 'last_no')::bigint THEN
          v_changed := v_changed + 1;
        ELSE
          v_left_alone := v_left_alone + 1;
        END IF;
      ELSIF v_table = 'employee_id_sequences' THEN
        IF (v_normalized ->> 'last_issued')::bigint > (v_existing ->> 'last_issued')::bigint THEN
          v_changed := v_changed + 1;
        ELSE
          v_left_alone := v_left_alone + 1;
        END IF;
      ELSIF v_existing IS DISTINCT FROM v_normalized THEN
        v_changed := v_changed + 1;
      ELSE
        v_left_alone := v_left_alone + 1;
      END IF;
    END LOOP;

    v_counts := v_counts || jsonb_build_object(
      v_table,
      jsonb_build_object(
        'added', v_added,
        'changed', v_changed,
        'left_alone', v_left_alone
      )
    );
  END LOOP;

  RETURN jsonb_build_object(
    'can_restore', v_blocking_count = 0,
    'total_rows', v_total_rows,
    'tables', v_counts,
    'issues', v_issues,
    'protected_user_fields', v_protected
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.preview_backup(p_backup text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  PERFORM delogistics_backup_private.assert_active_admin();
  RETURN delogistics_backup_private.preview_backup(p_backup::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.restore_backup(
  p_backup text,
  p_fresh_backup_id uuid,
  p_confirmation text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_admin_id uuid := delogistics_backup_private.assert_active_admin();
  v_admin_name text;
  v_admin_role_id integer;
  v_preview jsonb;
  v_backup jsonb;
  v_table_names text[] := ARRAY[
    'roles', 'warehouses', 'delivery_zones', 'routes', 'vehicles',
    'employee_counters', 'employee_id_sequences', 'users', 'customers',
    'riders', 'shipments', 'packages', 'delivery_assignments',
    'tracking_events', 'delivery_proof', 'payments', 'complaints',
    'incidents', 'notifications', 'audit_logs'
  ];
  v_table text;
  v_rows jsonb;
  v_row jsonb;
  v_trigger_states jsonb;
  v_trigger jsonb;
  v_key_columns text[];
  v_conflict_columns text;
  v_update_set text;
  v_current_tuple text;
  v_excluded_tuple text;
  v_pk text;
  v_sequence record;
  v_sequence_value bigint;
  v_max_value bigint;
  v_counter_value bigint;
  v_counter record;
  v_new_log_id bigint;
  v_restore_at timestamptz := clock_timestamp();
BEGIN
  IF p_confirmation IS DISTINCT FROM 'RESTORE' THEN
    RAISE EXCEPTION 'Type RESTORE exactly to confirm';
  END IF;
  BEGIN
    v_backup := p_backup::jsonb;
  EXCEPTION WHEN data_exception THEN
    RAISE EXCEPTION 'Backup file is not valid JSON';
  END;

  -- Keep the live rows and sequence maxima stable while the server revalidates,
  -- restores, audits, and advances sequences.
  LOCK TABLE
    public.roles,
    public.warehouses,
    public.delivery_zones,
    public.routes,
    public.vehicles,
    public.employee_counters,
    public.employee_id_sequences,
    public.users,
    public.customers,
    public.riders,
    public.shipments,
    public.packages,
    public.delivery_assignments,
    public.tracking_events,
    public.delivery_proof,
    public.payments,
    public.complaints,
    public.incidents,
    public.notifications,
    public.audit_logs
  IN ACCESS EXCLUSIVE MODE;

  IF p_fresh_backup_id IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.audit_logs AS al
    WHERE al.table_name = 'backup_recovery'
      AND al.action = 'BACKUP'
      AND al.user_id = v_admin_id
      AND al.details ->> 'backup_id' = p_fresh_backup_id::text
      AND al.created_at >= now() - interval '30 minutes'
  ) THEN
    RAISE EXCEPTION 'Download a fresh backup as this Administrator before restoring';
  END IF;

  v_preview := delogistics_backup_private.preview_backup(v_backup);
  IF COALESCE((v_preview ->> 'can_restore')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Restore rejected: resolve missing Auth accounts or employee-number conflicts shown by preview';
  END IF;

  SELECT u.full_name INTO v_admin_name
  FROM public.users AS u
  WHERE u.user_id = v_admin_id;
  SELECT u.role_id INTO v_admin_role_id
  FROM public.users AS u
  WHERE u.user_id = v_admin_id;

  -- Preserve each trigger's original mode. FK triggers are internal and are
  -- deliberately not disabled. Only this definer function changes user triggers.
  SELECT COALESCE(
    jsonb_agg(jsonb_build_object(
      'table_name', c.relname,
      'trigger_name', tr.tgname,
      'enabled', tr.tgenabled
    ) ORDER BY c.relname, tr.tgname),
    '[]'::jsonb
  )
  INTO v_trigger_states
  FROM pg_trigger AS tr
  JOIN pg_class AS c ON c.oid = tr.tgrelid
  JOIN pg_namespace AS n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = ANY(v_table_names)
    AND NOT tr.tgisinternal;

  FOR v_trigger IN
    SELECT state.value
    FROM jsonb_array_elements(v_trigger_states) AS state(value)
    WHERE state.value ->> 'enabled' <> 'D'
  LOOP
    EXECUTE format(
      'ALTER TABLE public.%I DISABLE TRIGGER %I',
      v_trigger ->> 'table_name',
      v_trigger ->> 'trigger_name'
    );
  END LOOP;

  -- Foreign-key order. Upserts retain database constraints and never delete.
  FOREACH v_table IN ARRAY v_table_names LOOP
    v_rows := v_backup -> 'tables' -> v_table;
    FOR v_row IN SELECT item.value FROM jsonb_array_elements(v_rows) AS item(value) LOOP
      IF v_table = 'employee_counters' THEN
        IF (v_row ->> 'last_no')::bigint < 0 THEN
          RAISE EXCEPTION 'Employee counter last_no cannot be negative';
        END IF;

        SELECT COALESCE(max(split_part(u.employee_no, '-', 3)::bigint), 0)
        INTO v_counter_value
        FROM public.users AS u
        WHERE split_part(u.employee_no, '-', 1) = v_row ->> 'dept_code'
          AND split_part(u.employee_no, '-', 2) = v_row ->> 'year'
          AND split_part(u.employee_no, '-', 3) ~ '^[0-9]+$'
          AND split_part(u.employee_no, '-', 4) = '';

        SELECT GREATEST(
          v_counter_value,
          COALESCE(max(split_part(user_row.value ->> 'employee_no', '-', 3)::bigint), 0)
        )
        INTO v_counter_value
        FROM jsonb_array_elements(v_backup -> 'tables' -> 'users') AS user_row(value)
        WHERE split_part(user_row.value ->> 'employee_no', '-', 1) = v_row ->> 'dept_code'
          AND split_part(user_row.value ->> 'employee_no', '-', 2) = v_row ->> 'year'
          AND split_part(user_row.value ->> 'employee_no', '-', 3) ~ '^[0-9]+$'
          AND split_part(user_row.value ->> 'employee_no', '-', 4) = '';

        v_counter_value := GREATEST(v_counter_value, (v_row ->> 'last_no')::bigint);
        INSERT INTO public.employee_counters AS current_row
        SELECT (jsonb_populate_record(
          NULL::public.employee_counters,
          jsonb_set(v_row, '{last_no}', to_jsonb(v_counter_value), true)
        )).*
        ON CONFLICT (dept_code, year) DO UPDATE
          SET last_no = GREATEST(current_row.last_no, EXCLUDED.last_no)
          WHERE current_row.last_no < EXCLUDED.last_no;
      ELSIF v_table = 'employee_id_sequences' THEN
        IF (v_row ->> 'last_issued')::bigint < 0 THEN
          RAISE EXCEPTION 'Employee sequence last_issued cannot be negative';
        END IF;
        INSERT INTO public.employee_id_sequences AS current_row
        SELECT (jsonb_populate_record(NULL::public.employee_id_sequences, v_row)).*
        ON CONFLICT (role_id) DO UPDATE
          SET last_issued = GREATEST(current_row.last_issued, EXCLUDED.last_issued)
          WHERE current_row.last_issued < EXCLUDED.last_issued;
      ELSE
        IF v_table = 'roles'
           AND (v_row ->> 'role_id')::integer = v_admin_role_id THEN
          INSERT INTO public.roles
          SELECT (jsonb_populate_record(NULL::public.roles, v_row)).*
          ON CONFLICT (role_id) DO NOTHING;
          CONTINUE;
        END IF;

        CASE v_table
          WHEN 'roles' THEN v_key_columns := ARRAY['role_id'];
          WHEN 'warehouses' THEN v_key_columns := ARRAY['warehouse_id'];
          WHEN 'delivery_zones' THEN v_key_columns := ARRAY['zone_id'];
          WHEN 'routes' THEN v_key_columns := ARRAY['route_id'];
          WHEN 'vehicles' THEN v_key_columns := ARRAY['vehicle_id'];
          WHEN 'users' THEN v_key_columns := ARRAY['user_id'];
          WHEN 'customers' THEN v_key_columns := ARRAY['customer_id'];
          WHEN 'riders' THEN v_key_columns := ARRAY['rider_id'];
          WHEN 'shipments' THEN v_key_columns := ARRAY['shipment_id'];
          WHEN 'packages' THEN v_key_columns := ARRAY['package_id'];
          WHEN 'delivery_assignments' THEN v_key_columns := ARRAY['assignment_id'];
          WHEN 'tracking_events' THEN v_key_columns := ARRAY['event_id'];
          WHEN 'delivery_proof' THEN v_key_columns := ARRAY['proof_id'];
          WHEN 'payments' THEN v_key_columns := ARRAY['payment_id'];
          WHEN 'complaints' THEN v_key_columns := ARRAY['complaint_id'];
          WHEN 'incidents' THEN v_key_columns := ARRAY['incident_id'];
          WHEN 'notifications' THEN v_key_columns := ARRAY['notification_id'];
          WHEN 'audit_logs' THEN v_key_columns := ARRAY['log_id'];
          ELSE RAISE EXCEPTION 'Unsupported backup table %', v_table;
        END CASE;

        SELECT string_agg(format('%I', key_column), ', ' ORDER BY key_order)
        INTO v_conflict_columns
        FROM unnest(v_key_columns) WITH ORDINALITY AS key_part(key_column, key_order);

        IF v_table IN ('audit_logs', 'tracking_events') THEN
          EXECUTE format(
            'INSERT INTO public.%I SELECT (jsonb_populate_record(NULL::public.%I, $1)).* ON CONFLICT (%s) DO NOTHING',
            v_table, v_table, v_conflict_columns
          ) USING v_row;
        ELSE
          SELECT
            string_agg(format('%I = EXCLUDED.%I', c.column_name, c.column_name), ', ' ORDER BY c.ordinal_position),
            string_agg(format('current_row.%I', c.column_name), ', ' ORDER BY c.ordinal_position),
            string_agg(format('EXCLUDED.%I', c.column_name), ', ' ORDER BY c.ordinal_position)
          INTO v_update_set, v_current_tuple, v_excluded_tuple
          FROM information_schema.columns AS c
          WHERE c.table_schema = 'public'
            AND c.table_name = v_table
            AND NOT (c.column_name = ANY(v_key_columns))
            AND NOT (
              v_table = 'users'
              AND c.column_name = ANY(ARRAY[
                'role_id', 'status', 'must_change_password', 'employee_no'
              ])
            );

          IF v_update_set IS NULL THEN
            EXECUTE format(
              'INSERT INTO public.%I SELECT (jsonb_populate_record(NULL::public.%I, $1)).* ON CONFLICT (%s) DO NOTHING',
              v_table, v_table, v_conflict_columns
            ) USING v_row;
          ELSE
            EXECUTE format(
              'INSERT INTO public.%I AS current_row SELECT (jsonb_populate_record(NULL::public.%I, $1)).* ON CONFLICT (%s) DO UPDATE SET %s WHERE ROW(%s) IS DISTINCT FROM ROW(%s)',
              v_table, v_table, v_conflict_columns, v_update_set,
              v_current_tuple, v_excluded_tuple
            ) USING v_row;
          END IF;
        END IF;
      END IF;
    END LOOP;
  END LOOP;

  -- Keep stored high-water values at least as high as employee numbers still
  -- present in restored/live user profiles. The existing generator is not
  -- changed and does not currently consult employee_id_sequences.
  FOR v_counter IN
    SELECT s.role_id, s.prefix
    FROM public.employee_id_sequences AS s
  LOOP
    SELECT COALESCE(max(split_part(u.employee_no, '-', 2)::bigint), 0)
    INTO v_counter_value
    FROM public.users AS u
    WHERE u.role_id = v_counter.role_id
      AND split_part(u.employee_no, '-', 1) = v_counter.prefix
      AND split_part(u.employee_no, '-', 2) ~ '^[0-9]+$'
      AND split_part(u.employee_no, '-', 3) = '';

    UPDATE public.employee_id_sequences AS s
    SET last_issued = GREATEST(s.last_issued, v_counter_value)
    WHERE s.role_id = v_counter.role_id
      AND s.last_issued < v_counter_value;
  END LOOP;

  FOR v_counter IN
    SELECT
      split_part(u.employee_no, '-', 1) AS dept_code,
      split_part(u.employee_no, '-', 2)::integer AS year,
      max(split_part(u.employee_no, '-', 3)::integer) AS last_no
    FROM public.users AS u
    WHERE u.employee_no ~ '^[A-Z]{2,6}-[0-9]{4}-[0-9]+$'
    GROUP BY 1, 2
  LOOP
    INSERT INTO public.employee_counters AS current_row (dept_code, year, last_no)
    VALUES (v_counter.dept_code, v_counter.year, v_counter.last_no)
    ON CONFLICT (dept_code, year) DO UPDATE
      SET last_no = GREATEST(current_row.last_no, EXCLUDED.last_no)
      WHERE current_row.last_no < EXCLUDED.last_no;
  END LOOP;

  -- Restore the exact prior enabled/disabled mode before writing the explicit
  -- audit entry. If anything raises earlier, PostgreSQL rolls back this DDL
  -- together with all row writes.
  FOR v_trigger IN
    SELECT state.value
    FROM jsonb_array_elements(v_trigger_states) AS state(value)
  LOOP
    CASE v_trigger ->> 'enabled'
      WHEN 'O' THEN
        EXECUTE format(
          'ALTER TABLE public.%I ENABLE TRIGGER %I',
          v_trigger ->> 'table_name', v_trigger ->> 'trigger_name'
        );
      WHEN 'R' THEN
        EXECUTE format(
          'ALTER TABLE public.%I ENABLE REPLICA TRIGGER %I',
          v_trigger ->> 'table_name', v_trigger ->> 'trigger_name'
        );
      WHEN 'A' THEN
        EXECUTE format(
          'ALTER TABLE public.%I ENABLE ALWAYS TRIGGER %I',
          v_trigger ->> 'table_name', v_trigger ->> 'trigger_name'
        );
      WHEN 'D' THEN
        NULL;
      ELSE
        RAISE EXCEPTION 'Unknown trigger mode encountered during restore';
    END CASE;
  END LOOP;

  -- Explicit restore audit record. Pick a fresh key above both the table max
  -- and current sequence position; the final sequence repair follows below.
  EXECUTE 'SELECT last_value FROM public.audit_logs_log_id_seq' INTO v_sequence_value;
  SELECT COALESCE(max(log_id), 0) INTO v_max_value FROM public.audit_logs;
  v_new_log_id := GREATEST(v_sequence_value, v_max_value) + 1;

  INSERT INTO public.audit_logs (log_id, user_id, action, table_name, record_id, details)
  VALUES (
    v_new_log_id,
    v_admin_id,
    'RESTORE',
    'backup_recovery',
    v_backup ->> 'backup_id',
    jsonb_build_object(
      'operation', 'restore',
      'backup_id', v_backup ->> 'backup_id',
      'fresh_backup_id', p_fresh_backup_id,
      'admin_name', COALESCE(v_admin_name, 'Administrator'),
      'restored_at', v_restore_at,
      'row_counts', v_preview -> 'tables'
    )
  );

  FOR v_sequence IN
    SELECT *
    FROM (VALUES
      ('roles', 'role_id', 'roles_role_id_seq'),
      ('warehouses', 'warehouse_id', 'warehouses_warehouse_id_seq'),
      ('routes', 'route_id', 'routes_route_id_seq'),
      ('vehicles', 'vehicle_id', 'vehicles_vehicle_id_seq'),
      ('audit_logs', 'log_id', 'audit_logs_log_id_seq')
    ) AS sequences(table_name, column_name, sequence_name)
  LOOP
    EXECUTE format('SELECT last_value FROM public.%I', v_sequence.sequence_name)
      INTO v_sequence_value;
    EXECUTE format(
      'SELECT COALESCE(max(%I), 0) FROM public.%I',
      v_sequence.column_name,
      v_sequence.table_name
    ) INTO v_max_value;

    PERFORM setval(
      format('public.%I', v_sequence.sequence_name)::regclass,
      GREATEST(v_sequence_value, v_max_value, 1),
      true
    );
  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Restore completed. Existing audit and tracking history was not overwritten.',
    'restored_at', v_restore_at,
    'tables', v_preview -> 'tables'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.export_backup() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.preview_backup(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.restore_backup(text, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.export_backup() TO authenticated;
GRANT EXECUTE ON FUNCTION public.preview_backup(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.restore_backup(text, uuid, text) TO authenticated;

-- Review this file and apply it only to a dedicated test project first.
-- Never run these DDL statements against production without separate approval.
