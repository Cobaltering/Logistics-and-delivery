(() => {
  if (document.body.dataset.role !== 'Administrator') return;

  const $ = id => document.getElementById(id);
  const downloadButton = $('downloadBackupBtn');
  const status = $('backupStatus');
  const lastBackup = $('backupLastMade');
  const tableNames = [
    'roles', 'warehouses', 'delivery_zones', 'routes', 'vehicles',
    'employee_counters', 'employee_id_sequences', 'users', 'customers',
    'riders', 'shipments', 'packages', 'delivery_assignments',
    'tracking_events', 'delivery_proof', 'payments', 'complaints',
    'incidents', 'notifications', 'audit_logs'
  ];
  let busy = false;

  if (!downloadButton || !status || !lastBackup) {
    throw new Error('Backup UI is incomplete; the backup module could not initialize.');
  }

  function showStatus(message, kind = '') {
    status.textContent = message;
    status.className = `msg${kind ? ` ${kind}` : ''}`;
    status.hidden = !message;
  }

  function formatDate(value) {
    const date = new Date(value);
    return Number.isNaN(date.getTime()) ? 'Unknown date' : date.toLocaleString();
  }

  function backupFilenameDate(value) {
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) {
      throw new Error('The server returned an invalid backup date.');
    }
    const pad = number => String(number).padStart(2, '0');
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}-${pad(date.getHours())}${pad(date.getMinutes())}`;
  }

  async function loadLastBackup() {
    const { data, error } = await sb
      .from('audit_logs')
      .select('created_at, user_id, details')
      .eq('table_name', 'backup_recovery')
      .eq('action', 'BACKUP')
      .order('created_at', { ascending: false })
      .limit(1)
      .maybeSingle();

    if (error) {
      lastBackup.textContent = `Could not load the last backup record: ${error.message}`;
      return;
    }

    if (!data) {
      lastBackup.textContent = 'No backup has been recorded yet.';
      return;
    }

    const actor = data.details?.admin_name || data.user_id || 'Unknown administrator';
    lastBackup.textContent = `Last backup: ${formatDate(data.created_at)} by ${actor}.`;
  }

  function validateBackupText(text) {
    let backup;
    try {
      backup = JSON.parse(text);
    } catch {
      throw new Error('The backup function returned invalid JSON.');
    }

    if (!backup || typeof backup !== 'object' || Array.isArray(backup)
      || backup.format_version !== 1
      || typeof backup.backup_id !== 'string'
      || typeof backup.created_at !== 'string'
      || typeof backup.created_by_name !== 'string'
      || typeof backup.checksum !== 'string'
      || !backup.tables || typeof backup.tables !== 'object' || Array.isArray(backup.tables)
      || !backup.row_counts || typeof backup.row_counts !== 'object' || Array.isArray(backup.row_counts)) {
      throw new Error('The backup function returned an invalid backup document.');
    }

    for (const table of tableNames) {
      const rows = backup.tables[table];
      const count = backup.row_counts[table];
      if (!Array.isArray(rows) || !Number.isInteger(count) || count !== rows.length) {
        throw new Error(`The backup document has an invalid row list or count for ${table}.`);
      }
    }

    if (Object.keys(backup.tables).length !== tableNames.length
      || Object.keys(backup.row_counts).length !== tableNames.length) {
      throw new Error('The backup document contains an unexpected table set.');
    }

    return backup;
  }

  function saveJsonFile(text, filename) {
    const blob = new Blob([text], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const anchor = document.createElement('a');
    anchor.href = url;
    anchor.download = filename;
    document.body.append(anchor);
    anchor.click();
    anchor.remove();
    window.setTimeout(() => URL.revokeObjectURL(url), 1000);
  }

  async function downloadBackup() {
    if (busy) return;
    busy = true;
    downloadButton.disabled = true;
    showStatus('Creating a consistent backup…');

    try {
      const { data, error } = await sb.rpc('export_backup');
      if (error) throw error;
      if (typeof data !== 'string') {
        throw new Error('The backup function did not return JSON text.');
      }

      const backup = validateBackupText(data);
      saveJsonFile(
        data,
        `delogistics-backup-${backupFilenameDate(backup.created_at)}.json`
      );
      showStatus('Backup downloaded successfully.', 'ok');
      await loadLastBackup();
    } catch (error) {
      showStatus(`Backup failed: ${error.message || error}`, 'error');
    } finally {
      busy = false;
      downloadButton.disabled = false;
    }
  }

  downloadButton.disabled = true;
  downloadButton.addEventListener('click', downloadBackup);

  getProfile().then(async profile => {
    if (!profile || profile.role_name !== 'Administrator' || profile.must_change) {
      lastBackup.textContent = 'An active Administrator session is required to use backups.';
      return;
    }
    downloadButton.disabled = false;
    await loadLastBackup();
  }).catch(error => {
    lastBackup.textContent = `Could not verify the administrator session: ${error.message || error}`;
  });
})();
