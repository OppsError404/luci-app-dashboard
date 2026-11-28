'use strict';
'require baseclass';
'require rpc';
'require poll';
'require request';

/* Upload transfers only to a server-owned stage. Import publishes the flash
 * backup; replacing the live database is a separate, confirmed Load action. */
function errorMessage(error) {
  if (typeof error === 'string') return error;
  if (error && typeof error.message === 'string') return error.message;
  if (error && error.error) return errorMessage(error.error);
  return error && error.code ? String(error.code) : 'Unknown error';
}

function checkedReply(reply) {
  if (!reply || typeof reply !== 'object' || Array.isArray(reply)) {
    throw new Error('dashboard returned an invalid RPC response');
  }
  return reply;
}

function declareCall(method, params) {
  return rpc.declare({ object: 'dashboard', method: method, params: params,
    reject: true, nobatch: true, filter: checkedReply });
}

const api = {
  info: declareCall('vnstat_info', []),
  backup: declareCall('vnstat_backup', []),
  restore: declareCall('vnstat_restore', ['source', 'token']),
  setSettings: declareCall('set_settings', ['key', 'val']),
};

function knownFailure(message) {
  const error = new Error(errorMessage(message));
  error.definite = !(message && message.uncertain === true);
  error.supported = message && message.supported;
  return error;
}

function checkedOutcome(reply) {
  checkedReply(reply);
  if (typeof reply.ok !== 'boolean' || (reply.ok && (reply.error || reply.uncertain === true)) ||
      (reply.uncertain != null && typeof reply.uncertain !== 'boolean') ||
      (reply.pending != null && typeof reply.pending !== 'boolean')) {
    throw new Error('dashboard returned an invalid operation response');
  }
  if (!reply.ok) throw knownFailure(reply);
  return reply;
}

function initializeBackup(view) {
  let backupExists = false;
  let tmpFreeKb = 0;
  let flashFreeKb = 0;
  let dbPath = '/tmp/lib/vnstat/vnstat.db';
  let infoReady = false;
  let infoPromise = null;
  let actionPromise = null;
  let operationWaiter = null;
  let serverBusy = false;
  let mutationsUnsupported = false;
  let uploadSupported = false;
  let mutationUncertain = false;
  let disposed = false;
  let fileGeneration = 0;
  let fileReady = false;
  let imported = false;
  let activeReader = null;
  let uploadXHR = null;
  let modalAction = null;
  const cleanup = [];
  const byId = (id) => document.getElementById(id);
  const listen = (target, type, callback) => {
    target.addEventListener(type, callback);
    cleanup.push(() => target.removeEventListener(type, callback));
  };

  function fmtSize(kb) {
    if (kb >= 1073741824) return (kb / 1073741824).toFixed(2) + ' TB';
    if (kb >= 1048576) return (kb / 1048576).toFixed(2) + ' GB';
    if (kb >= 1024) return (kb / 1024).toFixed(2) + ' MB';
    return kb + ' KB';
  }

  function showResult(el, ok, message) {
    if (!el) return;
    el.className = 'result-banner ' + (ok ? 'ok' : 'err');
    el.textContent = (ok ? '\u2713 ' : '\u2717 ') + errorMessage(message);
    el.style.display = 'block';
  }

  function showPending(el, message) {
    if (!el) return;
    el.className = 'result-banner';
    el.textContent = message;
    el.style.display = 'block';
  }

  function setStat(el, cls, text) {
    if (!el) return;
    el.className = 'sp-val' + (cls ? ' ' + cls : '');
    el.textContent = text;
  }

  function blocked() {
    return disposed || !infoReady || mutationsUnsupported || mutationUncertain || !!actionPromise || serverBusy;
  }

  function updateButtons() {
    const busy = !!actionPromise || serverBusy;
    const disabled = blocked();
    [['ibk_btn', disabled], ['irs_btn', !backupExists || disabled],
      ['upload_btn', !fileReady || !uploadSupported || disabled],
      ['irs_btn_2', !imported || !backupExists || disabled],
      ['upload_file', disabled || !uploadSupported], ['upload_clear', disabled || !uploadSupported]].forEach(([id, off]) => {
      const button = byId(id);
      if (!button) return;
      button.disabled = off;
      button.classList.toggle('disabled', off);
      button.title = mutationUncertain ? 'Completion is not confirmed. Do not repeat the operation.'
        : mutationsUnsupported ? 'Native database backup and restore are unavailable on this backend.'
        : (id === 'upload_btn' || id === 'upload_file') && !uploadSupported ? 'Upload is unavailable on this backend.' : '';
    });
    const toggle = byId('ab_toggle');
    if (toggle) {
      toggle.classList.toggle('busy', busy);
      toggle.classList.toggle('loading', busy);
      toggle.setAttribute('aria-disabled', String(disabled));
      toggle.title = mutationUncertain ? 'Completion is not confirmed. Do not repeat the operation.'
        : mutationsUnsupported ? 'Scheduled backups are unavailable on this backend.' : '';
    }
  }

  function setBtnLoading(btn, loading) {
    if (!btn) return;
    if (loading) {
      btn._orig = btn.innerHTML;
      btn.innerHTML = '<span class="spin"></span>&nbsp;Working&hellip;';
    } else {
      btn.innerHTML = btn._orig || btn.innerHTML;
    }
    btn.disabled = loading;
    btn.classList.toggle('disabled', loading);
  }

  function applyTheme() {
    let stored;
    try { stored = localStorage.getItem('__custom_theme'); } catch (_) {}
    const mode = stored === 'light' || stored === 'dark' ? stored
      : window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
    const container = byId('vnbk');
    container.classList.remove('theme-light', 'theme-dark');
    container.classList.add('theme-' + mode);
  }

  function applyAutoBackupState(on, interval) {
    const toggle = byId('ab_toggle');
    if (!toggle) return;
    toggle.classList.toggle('on', !!on);
    toggle.setAttribute('aria-checked', String(!!on));
    byId('ab_toggle_wrap').classList.toggle('on', !!on);
    byId('ab_toggle_label').textContent = on ? 'Auto backup on' : 'Auto backup off';
    byId('ab_toggle_interval').textContent = on ? (interval || 'every 12h') : 'Off';
    byId('ab_toggle_sub').style.display = on ? '' : 'none';
  }

  function refreshDownloadLink() {
    const actions = byId('download_actions');
    const meta = byId('download_meta');
    meta.style.display = backupExists ? '' : 'none';
    if (!backupExists) {
      actions.innerHTML = '<a class="btn blue disabled">No backup available</a>';
      return;
    }
    if (actions.querySelector('form')) return;
    // Native streaming form POST: never put a SID in the URL or buffer a
    // database download in JavaScript.
    const form = document.createElement('form');
    form.method = 'POST';
    form.action = (L.env.cgi_base || '/cgi-bin') + '/cgi-download';
    const fields = { sessionid: rpc.getSessionID(), path: '/etc/vnstat/backup/vnstat.db.gz',
      filename: 'vnstat.db.gz', mimetype: 'application/gzip' };
    Object.keys(fields).forEach((name) => {
      const input = document.createElement('input');
      input.type = 'hidden';
      input.name = name;
      input.value = fields[name];
      form.appendChild(input);
    });
    listen(form, 'submit', () => { form.elements.sessionid.value = rpc.getSessionID(); });
    const button = document.createElement('button');
    button.type = 'submit';
    button.className = 'btn blue';
    button.textContent = 'Download';
    form.appendChild(button);
    actions.replaceChildren(form);
  }

  function onFileSelect() {
    const generation = ++fileGeneration;
    if (activeReader) activeReader.abort();
    activeReader = null;
    fileReady = false;
    imported = false;
    const input = byId('upload_file');
    const file = input.files && input.files[0];
    byId('upload_clear').style.display = file ? 'block' : 'none';
    byId('upload_result').style.display = 'none';
    updateButtons();
    if (!file) return;
    if (!/\.gz$/i.test(file.name)) {
      showResult(byId('upload_result'), false, 'File must have .gz extension.');
      return;
    }
    const fileKb = Math.ceil(file.size / 1024);
    if (fileKb > tmpFreeKb || fileKb > flashFreeKb) {
      showResult(byId('upload_result'), false, 'Storage Warning: Not enough space to process this file.');
      return;
    }
    const reader = activeReader = new FileReader();
    reader.onload = (event) => {
      if (disposed || generation !== fileGeneration || input.files[0] !== file) return;
      activeReader = null;
      const bytes = new Uint8Array(event.target.result);
      fileReady = bytes.length >= 2 && bytes[0] === 0x1f && bytes[1] === 0x8b;
      if (!fileReady) showResult(byId('upload_result'), false, 'Invalid file: Not a valid GZIP archive.');
      // Two magic bytes are advisory, never server database validation.
      updateButtons();
    };
    reader.onerror = () => {
      if (!disposed && generation === fileGeneration) {
        activeReader = null;
        showResult(byId('upload_result'), false, 'Error reading file header.');
        updateButtons();
      }
    };
    reader.readAsArrayBuffer(file.slice(0, 2));
  }

  function hideModal() {
    byId('vnbk_modal_ovl').classList.remove('show');
    modalAction = null;
  }

  function completeOperation(reply, result) {
    if (disposed) throw knownFailure('Backup page stopped.');
    checkedOutcome(reply);
    if (reply.pending !== true) return Promise.resolve(reply);
    if (typeof reply.operation_id !== 'string' || !reply.operation_id) {
      throw new Error('Pending operation has no valid operation ID');
    }
    showPending(result, 'Working… Waiting for confirmed server completion.');
    const completion = new Promise((resolve, reject) => {
      operationWaiter = { id: reply.operation_id, result, resolve, reject };
    });
    // The regular LuCI poll callback must continue reading info while this
    // action waits. It returns only its actual info RPC, not this waiter.
    updatePage();
    return completion.then(checkedOutcome);
  }

  function runMutation(buttonId, resultId, task, onSuccess) {
    if (blocked()) return Promise.resolve();
    const button = byId(buttonId);
    const result = byId(resultId);
    result.style.display = 'none';
    setBtnLoading(button, true);
    actionPromise = Promise.resolve().then(() => {
      if (disposed) throw knownFailure('Backup page stopped.');
      return task();
    }).then((reply) => {
      if (disposed) return;
      checkedOutcome(reply);
      if (onSuccess && onSuccess(reply) === false) return;
      const metadata = [reply.message, reply.size_kb != null ? reply.size_kb + ' KB' : '', reply.mtime, reply.ts].filter(Boolean);
      showResult(result, true, metadata.join(' · ') || 'Completed');
    }).catch((error) => {
      if (disposed) return;
      if (error.supported === false) {
        if (buttonId === 'upload_btn') uploadSupported = false;
        else mutationsUnsupported = true;
      }
      if (!error.definite) mutationUncertain = true;
      showResult(result, false, error.definite ? error
        : 'Completion not confirmed. Do not repeat the operation. ' + errorMessage(error));
    }).finally(() => {
      actionPromise = null;
      if (!disposed) {
        setBtnLoading(button, false);
        updateButtons();
      }
    });
    updateButtons();
    return actionPromise.then(() => updatePage());
  }

  function doAction(type, buttonId, resultId) {
    if (blocked()) return;
    if (type === 'restore') {
      if (!backupExists || (buttonId === 'irs_btn_2' && !imported)) return;
      byId('vnbk_modal_title').textContent = 'Load Database Backup';
      byId('vnbk_modal_msg').textContent = 'This operation will stop the vnStat service and replace the current live traffic database at ' + dbPath + ' with the backup from flash. Any unsaved traffic data will be lost.';
      modalAction = () => executeAction(type, buttonId, resultId);
      byId('vnbk_modal_ovl').classList.add('show');
      return;
    }
    return executeAction(type, buttonId, resultId);
  }

  function executeAction(type, buttonId, resultId) {
    if (type === 'restore' && (!backupExists || (buttonId === 'irs_btn_2' && !imported))) return Promise.resolve();
    return runMutation(buttonId, resultId, () =>
      (type === 'backup' ? api.backup() : api.restore('backup', ''))
        .then((reply) => completeOperation(reply, byId(resultId))));
  }

  function uploadFile() {
    if (blocked() || !uploadSupported || !fileReady) return;
    const input = byId('upload_file');
    const file = input.files && input.files[0];
    if (!file) return;
    const generation = fileGeneration;
    const selected = () => !disposed && generation === fileGeneration && input.files[0] === file;
    const requireSelected = () => { if (!selected()) throw knownFailure('File selection changed; import was not continued.'); };
    imported = false;
    return runMutation('upload_btn', 'upload_result', async () => {
      requireSelected();
      const stage = checkedOutcome(await api.restore('prepare_upload', ''));
      requireSelected();
      if (stage.pending === true || typeof stage.upload_path !== 'string' || !stage.upload_path.startsWith('/') ||
          /[\x00-\x1f\x7f]/.test(stage.upload_path) || typeof stage.token !== 'string' || !stage.token ||
          !Number.isSafeInteger(stage.limit_bytes) || stage.limit_bytes <= 0) {
        throw new Error('Invalid server-owned upload staging response');
      }
      if (file.size > stage.limit_bytes) throw knownFailure('File exceeds the server upload size limit.');
      const data = new FormData();
      data.append('sessionid', rpc.getSessionID());
      data.append('filename', stage.upload_path);
      data.append('filedata', file);
      showPending(byId('upload_result'), 'Transferring file… The live database is unchanged.');
      const response = await request.post((L.env.cgi_base || '/cgi-bin') + '/cgi-upload', (xhr) => {
        requireSelected();
        uploadXHR = xhr;
        return data;
      }, { credentials: true, nobatch: true, cache: true, timeout: 0 }).finally(() => { uploadXHR = null; });
      requireSelected();
      let transfer;
      try { transfer = response.json(); } catch (_) {
        throw new Error('Invalid upload transfer acknowledgement; import was not requested.');
      }
      if (!response.ok || response.status !== 200) {
        throw knownFailure(transfer && transfer.message || 'Upload failed with HTTP status ' + response.status);
      }
      if (transfer && transfer.failure) throw knownFailure(transfer.message || 'Upload transfer failed.');
      if (!transfer || !Number.isSafeInteger(transfer.size) || transfer.size !== file.size ||
          typeof transfer.checksum !== 'string' || !/^[a-f0-9]{32}$/i.test(transfer.checksum) ||
          typeof transfer.sha256sum !== 'string' || !/^[a-f0-9]{64}$/i.test(transfer.sha256sum)) {
        throw new Error('Invalid upload transfer acknowledgement; import was not requested.');
      }
      // CGI metadata acknowledges transfer only. Backend import performs gzip
      // and vnStat compatibility checks, then publishes the persistent backup.
      showPending(byId('upload_result'), 'Transfer complete. Importing backup… The live database is unchanged.');
      const reply = await completeOperation(await api.restore('import', stage.token), byId('upload_result'));
      requireSelected();
      return reply;
    }, () => {
      if (!selected()) return false;
      imported = true;
      return true;
    });
  }

  function toggleAutoBackup() {
    if (blocked()) return;
    const on = byId('ab_toggle').classList.contains('on');
    const interval = byId('ab_toggle_interval').textContent;
    applyAutoBackupState(!on, interval);
    actionPromise = api.setSettings('vnstat_db', on ? '0' : '1').then(checkedOutcome).catch((error) => {
      if (disposed) return;
      applyAutoBackupState(on, interval);
      if (!error.definite) mutationUncertain = true;
      showResult(byId('vnbk_status'), false, error.definite ? error
        : 'Completion not confirmed. Do not repeat the operation. ' + errorMessage(error));
    }).finally(() => {
      actionPromise = null;
      if (!disposed) updateButtons();
    });
    updateButtons();
    return actionPromise.then(() => updatePage());
  }

  function updatePage() {
    if (disposed || (actionPromise && !operationWaiter)) return Promise.resolve();
    if (infoPromise) return infoPromise;
    infoPromise = api.info().then((info) => {
      if (disposed) return;
      if (info.ok === false || info.error) throw new Error(errorMessage(info));
      tmpFreeKb = parseInt(info.tmp_free_kb) || 0;
      flashFreeKb = parseInt(info.flash_free_kb) || 0;
      if (typeof info.db_path === 'string' && info.db_path.startsWith('/')) dbPath = info.db_path;
      infoReady = true;
      byId('tmp_free_kb').textContent = fmtSize(tmpFreeKb);
      byId('flash_free_kb').textContent = fmtSize(flashFreeKb);
      applyAutoBackupState(info.auto_enabled, info.auto_interval);
      backupExists = info.backup_exists === true;
      mutationsUnsupported = info.operations_supported === false || info.supported === false;
      uploadSupported = info.upload_supported === true;
      serverBusy = !!info.operation && info.operation.state === 'running';
      const backupState = byId('ss_backup_state');
      const backupSize = byId('ss_backup_size');
      if (backupExists) {
        setStat(backupState, 'ok', '\u2713 Found');
        backupSize.textContent = info.backup_size_kb + ' KB';
        byId('cm_mtime').textContent = info.backup_mtime || '—';
        byId('cm_size').textContent = info.backup_size_kb + ' KB';
      } else {
        setStat(backupState, 'miss', '\u2717 Missing');
        backupSize.textContent = '—';
      }
      setStat(byId('ss_db_state'), info.db_exists ? 'ok' : 'miss', info.db_exists ? '\u2713 Present' : '\u2717 Absent');
      byId('ss_db_size').textContent = info.db_exists ? info.db_size_kb + ' KB' : '—';
      byId('ss_db_state').title = dbPath;
      setStat(byId('ss_last_bk'), info.last_backup_ts || info.backup_mtime ? '' : 'dim', info.last_backup_ts || info.backup_mtime || 'never');
      byId('ss_last_bk_trig').textContent = info.last_backup_ts ? 'via ' + (info.last_backup_trigger || '—') : '—';
      setStat(byId('ss_last_rs'), info.last_restore_ts ? '' : 'dim', info.last_restore_ts || 'never');
      byId('ss_last_rs_trig').textContent = info.last_restore_ts ? 'via ' + (info.last_restore_trigger || '—') : '—';
      if (!actionPromise) byId('irs_btn').textContent = backupExists ? 'Load' : 'No backup found';
      refreshDownloadLink();
      updateButtons();
      const status = byId('vnbk_status');
      if (status.dataset.transportError === '1') {
        status.style.display = 'none';
        delete status.dataset.transportError;
      }
      if (mutationsUnsupported && status.style.display !== 'block') {
        showResult(status, false, 'Native database backup and restore are unavailable on this backend.');
      }
      if (operationWaiter) {
        const waiter = operationWaiter;
        const operation = info.operation;
        if (operation && operation.id === waiter.id && operation.state === 'done') {
          checkedReply(operation.result);
          if (typeof operation.result.ok !== 'boolean' || operation.result.pending === true ||
              (operation.result.pending != null && typeof operation.result.pending !== 'boolean') ||
              (operation.result.uncertain != null && typeof operation.result.uncertain !== 'boolean') ||
              (operation.result.ok && (operation.result.error || operation.result.uncertain === true))) {
            throw new Error('Invalid terminal operation result; completion is not confirmed.');
          }
          operationWaiter = null;
          waiter.resolve(operation.result);
        } else {
          showPending(waiter.result, 'Working… Waiting for confirmed server completion.');
        }
      }
    }).catch((error) => {
      if (disposed) return;
      const status = byId('vnbk_status');
      showResult(status, false, error);
      status.dataset.transportError = '1';
      if (operationWaiter) showResult(operationWaiter.result, false, 'Completion not confirmed; retrying status only. ' + errorMessage(error));
    }).finally(() => { infoPromise = null; });
    return infoPromise;
  }

  applyTheme();
  byId('irs_btn_2').textContent = 'Load';
  if (window.matchMedia) listen(window.matchMedia('(prefers-color-scheme: dark)'), 'change', applyTheme);
  listen(byId('vnbk_modal_cancel'), 'click', hideModal);
  listen(byId('vnbk_modal_confirm'), 'click', () => {
    const action = modalAction;
    hideModal();
    if (action) action();
  });
  listen(byId('ibk_btn'), 'click', () => doAction('backup', 'ibk_btn', 'ibk_result'));
  listen(byId('irs_btn'), 'click', () => doAction('restore', 'irs_btn', 'irs_result'));
  listen(byId('irs_btn_2'), 'click', () => doAction('restore', 'irs_btn_2', 'upload_result'));
  listen(byId('upload_file'), 'change', onFileSelect);
  listen(byId('upload_clear'), 'click', () => { byId('upload_file').value = ''; onFileSelect(); });
  listen(byId('upload_btn'), 'click', uploadFile);
  listen(byId('ab_toggle'), 'click', toggleAutoBackup);
  listen(byId('ab_toggle'), 'keydown', (event) => {
    if (event.key === ' ' || event.key === 'Enter') { event.preventDefault(); toggleAutoBackup(); }
  });
  listen(window, 'pagehide', (event) => { if (!event.persisted) view.stop(); });
  view.refresh = updatePage;
  view._dispose = () => {
    disposed = true;
    fileGeneration++;
    if (activeReader) activeReader.abort();
    activeReader = null;
    if (uploadXHR) uploadXHR.abort();
    uploadXHR = null;
    if (operationWaiter) {
      const waiter = operationWaiter;
      operationWaiter = null;
      waiter.reject(knownFailure('Backup page stopped.'));
    }
    poll.remove(updatePage);
    cleanup.forEach((callback) => callback());
    hideModal();
  };
  updateButtons();
  poll.add(updatePage, 2);
  return updatePage();
}

return baseclass.extend({
  api: api,
  start() {
    if (this._ready) return this._ready;
    const generation = this._generation = (this._generation || 0) + 1;
    const waiters = [];
    const wait = (event, ready) => ready ? Promise.resolve() : new Promise((resolve) => {
      const done = () => { document.removeEventListener(event, done); resolve(); };
      waiters.push(done);
      document.addEventListener(event, done, { once: true });
    });
    this._cancelStart = () => { waiters.splice(0).forEach((done) => done()); };
    this._ready = Promise.all([
      wait('DOMContentLoaded', document.readyState !== 'loading'), wait('luci-loaded', L.loaded),
    ]).then(() => {
      if (this._generation !== generation) return;
      this._cancelStart();
      this._cancelStart = null;
      return initializeBackup(this);
    });
    return this._ready;
  },
  stop() {
    this._generation = (this._generation || 0) + 1;
    if (this._cancelStart) this._cancelStart();
    this._cancelStart = null;
    if (this._dispose) this._dispose();
    this._dispose = null;
    this._ready = null;
  },
});
