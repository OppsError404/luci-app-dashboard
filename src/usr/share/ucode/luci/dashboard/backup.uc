// vnStat owns SQLite. The dashboard stops its normal service, copies files,
// validates private candidates with vnStat itself, and resumes the same policy.
'use strict';

import * as fs from 'fs';
import * as util from 'luci.dashboard.util';
import * as io from 'luci.dashboard.fileio';
import * as vn from 'luci.dashboard.vnstat';

const TAG = 'dashboard_vnstat_db_backup';
const SUFFIXES = [ '', '-wal', '-journal', '-shm' ];

function options(input) {
	let opts = { ...(input || {}) };
	opts.runtime_dir ??= '/tmp/dashboard';
	opts.backup_dir ??= '/etc/vnstat/backup';
	opts.vnstat_client ??= '/usr/bin/vnstat';
	opts.vnstat_daemon ??= '/usr/sbin/vnstatd';
	opts.vnstat_service ??= '/etc/init.d/vnstat';
	opts.crontab ??= '/etc/crontabs/root';
	opts.cron_service ??= '/etc/init.d/cron';
	opts.monitor_path ??= '/usr/sbin/dashboard_monitor';
	for (let key in [ 'runtime_dir', 'backup_dir', 'vnstat_client', 'vnstat_daemon',
		'vnstat_service', 'crontab', 'cron_service', 'monitor_path' ])
		if (!io.valid_path(opts[key])) die('Invalid vnStat file-management path');
	return opts;
}

function file_options(opts) {
	return { ...(opts.fileio || {}), timeout_ms: 15000, deadline: util.mono() + 110.0 };
}

function directory(path) {
	if (fs.lstat(path)) return io.safe_directory(path);
	return (fs.dirname(path) == '/' || directory(fs.dirname(path))) && fs.mkdir(path, 0700) && io.safe_directory(path);
}

function supported(input) {
	let opts = options(input);
	return !!(io.safe_file(opts.vnstat_client) && fs.access(opts.vnstat_client, 'x') &&
		io.safe_file(opts.vnstat_daemon) && fs.access(opts.vnstat_daemon, 'x') &&
		io.safe_file(opts.vnstat_service) && fs.access(opts.vnstat_service, 'x'));
}

function guard(opts, name) {
	if (!directory(opts.runtime_dir)) return null;
	let path = opts.runtime_dir + '/' + (name || '.native-vnstat.lock');
	if (fs.lstat(path) && !io.safe_file(path)) return null;
	let file = fs.open(path, 'ae', 0600);
	if (!file) return null;
	if (!io.safe_file(path) || !io.same_file(fs.stat('/proc/self/fd/' + file.fileno()), fs.lstat(path)) || !file.lock('xn')) {
		file.close(); return null;
	}
	// Never unlink this inode. All CLI, API, boot and recovery callers share it.
	return file;
}

function save_json(opts, path, value) {
	let stage = io.temporary(path);
	if (!stage) return false;
	let wrote = io.write(file_options(opts), stage, sprintf('%J', value));
	let result = wrote.ok && io.publish(file_options(opts), stage, path).ok;
	if (fs.lstat(stage)) io.remove(stage);
	return !!result;
}

function save_text(opts, path, value) {
	let stage = io.temporary(path);
	if (!stage) return false;
	let wrote = io.write(file_options(opts), stage, value);
	let result = wrote.ok && io.publish(file_options(opts), stage, path).ok;
	if (fs.lstat(stage)) io.remove(stage);
	return !!result;
}

function read_status(input) {
	let opts = options(input), path = opts.runtime_dir + '/.native-vnstat-operation.json';
	return io.safe_file(path) ? util.read_json(path, 65536) : null;
}

function public_status(input) {
	let value = read_status(input);
	return value ? { id: value.id, state: value.state, action: value.action, result: value.result } : null;
}

function save_status(input, id, action, state, result) {
	let opts = options(input);
	return save_json(opts, opts.runtime_dir + '/.native-vnstat-operation.json', { id, action, state, result });
}

function bus(opts) {
	return require('ubus').connect(opts.ubus_socket || null);
}

function service_pid(opts) {
	// Private tests supply a PID file and real daemon/service commands. This
	// seam changes only service management, never file/owner/rollback logic.
	if (opts.vnstat_pid_file) {
		if (!io.valid_path(opts.vnstat_pid_file)) die('Invalid service PID path');
		let raw = io.safe_file(opts.vnstat_pid_file) && trim(util.read(opts.vnstat_pid_file, 128) || '');
		if (!raw) return null;
		if (!match(raw, /^[0-9]+$/)) die('Invalid service PID record');
		return vn.identity(int(raw)) ? int(raw) : null;
	}
	let connection = bus(opts);
	if (!connection) die('vnStat service bus unavailable');
	let list = connection.call('service', 'list', { name: 'vnstat', verbose: true });
	if (connection.error(true) || type(list) != 'object') die('vnStat service state unavailable');
	let active = [];
	for (let name, instance in list.vnstat?.instances || {}) {
		if (!instance.running) continue;
		if (type(instance.pid) != 'int' || instance.pid < 2) die('vnStat service PID unavailable');
		push(active, instance.pid);
	}
	if (length(active) > 1) die('Multiple vnStat service instances are running');
	return active[0] || null;
}

function database_path(input) {
	let opts = options(input);
	if (opts.database_path) {
		if (!io.valid_path(opts.database_path)) die('Invalid database path');
		let parent = fs.realpath(fs.dirname(opts.database_path));
		return (parent || fs.dirname(opts.database_path)) + '/' + fs.basename(opts.database_path);
	}
	let args = [ opts.vnstat_client, '--showconfig' ];
	if (opts.vnstat_config) push(args, '--config', opts.vnstat_config);
	let result = util.exec(args, 2000, 65536);
	let matchdir = result.code == 0 && match(result.stdout, /(^|\n)[[:space:]]*;?[[:space:]]*DatabaseDir[[:space:]]+"([^"\n]+)"/);
	let path = matchdir && vn.canonical(matchdir[2], '/');
	return path ? path + '/vnstat.db' : '/tmp/lib/vnstat/vnstat.db';
}

function owner(opts) {
	let pid = service_pid(opts);
	if (!pid) return { was_running: false, path: database_path(opts), proof: null };
	let proof = vn.discover({ pid, client: opts.vnstat_client, daemon: opts.vnstat_daemon });
	if (!proof.ok) die(proof.error);
	if (opts.database_path && database_path(opts) != proof.database.path) die('Service owns a different database');
	return { was_running: true, path: proof.database.path, proof };
}

function change_service(opts, action, original, path) {
	if (!io.safe_file(opts.vnstat_service) || util.exec([ opts.vnstat_service, action ], 6000, 4096).code != 0)
		die('vnStat service ' + action + ' failed');
	let until = util.mono() + 6.0;
	while (util.mono() < until) {
		let pid = service_pid(opts);
		if (action == 'stop') {
			let old = original && vn.identity(original.pid);
			if (!pid && (!old || old.start != original.start)) return true;
		} else if (pid) {
			let proof = vn.discover({ pid, client: opts.vnstat_client, daemon: opts.vnstat_daemon });
			if (proof.ok && proof.database.path == path) return true;
		}
		sleep(50);
	}
	die('vnStat service ' + action + ' did not settle');
}

function ensure_closed(path) {
	if (!fs.lstat(path)) return;
	let seen = vn.scan_owners(path);
	if (!seen.ok || length(seen.owners)) die(seen.error || 'vnStat database is still open');
}

function empty_file(path) {
	if (!io.valid_path(path) || fs.lstat(path) || !directory(fs.dirname(path))) die('Private file path unavailable');
	let file = fs.open(path, 'wxe', 0600);
	if (!file) die('Private file creation failed');
	file.close();
	if (!io.safe_file(path)) die('Private file ownership is unsafe');
	return path;
}

function copy_file(opts, source, destination) {
	empty_file(destination);
	let result = io.copy(file_options(opts), source, destination);
	if (!result.ok) die(result.error);
	return result;
}

function normalize(opts, path, work) {
	if (!io.header(file_options(opts), path)) die('Not a supported SQLite database file');
	let config = work + '/vnstat.conf';
	if (!save_text(opts, config, 'DatabaseDir "' + work + '"\nDatabaseWriteAheadLogging 0\nUseLogging 0\nCreateDirs 0\nVacuumOnStartup 0\nVacuumOnHUPSignal 0\n'))
		die('Private vnStat configuration failed');
	// Reopen ONLY the private copy. vnStat performs its own database-version
	// check and SQLite journal recovery/checkpoint; no dashboard SQL provider.
	let result = util.exec([ opts.vnstat_daemon, '--config', config, '--initdb', '--noadd', '--noremove' ], 6000, 4096);
	if (result.code != 0 || !io.header(file_options(opts), path)) die('vnStat rejected the database file');
	for (let suffix in [ '-wal', '-journal' ])
		if (fs.lstat(path + suffix)?.size > 0) die('Private database journal did not settle');
	result = util.exec([ opts.vnstat_client, '--config', config, '--dbiflist' ], 6000, 4096);
	if (result.code != 0) die('vnStat cannot read the database file');
	if (!io.sync_file(file_options(opts), path)) die('Database file sync failed');
}

function snapshot(opts, source, work) {
	if (!directory(work)) die('Snapshot directory unavailable');
	let destination = work + '/vnstat.db';
	copy_file(opts, source, destination);
	// SHM is an ephemeral WAL index, rebuilt by SQLite. Preserve committed WAL
	// and rollback-journal bytes with the main copy, never discard them live.
	for (let suffix in [ '-wal', '-journal' ])
		if (fs.lstat(source + suffix)) copy_file(opts, source + suffix, destination + suffix);
	normalize(opts, destination, work);
	return destination;
}

function unpack(opts, source, work) {
	if (!directory(work)) die('Restore directory unavailable');
	let destination = empty_file(work + '/vnstat.db');
	let result = io.transform(file_options(opts), source, destination, true);
	if (!result.ok) die(result.error);
	normalize(opts, destination, work);
	return destination;
}

function cleanup_tree(path) {
	if (!io.safe_directory(path)) return false;
	for (let name in fs.lsdir(path) || []) {
		let child = path + '/' + name, stat = fs.lstat(child);
		if (stat?.type == 'directory') { if (!cleanup_tree(child)) return false; }
		else if (!io.remove(child)) return false;
	}
	return fs.rmdir(path) == true;
}

function journal(opts, ctx) {
	if (!save_json(opts, opts.runtime_dir + '/.native-vnstat-transaction.json', ctx)) die('vnStat recovery journal failed');
}

function publish_copy(opts, source, destination) {
	let stage = io.temporary(destination);
	if (!stage) die('Publication staging unavailable');
	let copied = io.copy(file_options(opts), source, stage);
	let result = copied.ok ? io.publish(file_options(opts), stage, destination) : copied;
	if (fs.lstat(stage)) io.remove(stage);
	if (!result.ok) die(result.error);
	return result;
}

function restore_old(opts, ctx) {
	if (ctx.database_changed) {
		let pid = service_pid(opts);
		if (pid) change_service(opts, 'stop', vn.identity(pid), ctx.path);
		ensure_closed(ctx.path);
		for (let suffix in SUFFIXES) {
			let live = ctx.path + suffix, old = ctx.rollback + '/vnstat.db' + suffix;
			if (fs.lstat(live) && !io.remove(live)) die('Rollback cannot remove replacement file');
			if (fs.lstat(old)) publish_copy(opts, old, live);
		}
		if (!io.sync_directory(file_options(opts), fs.dirname(ctx.path))) die('Rollback directory sync failed');
	}
	if (ctx.backup_changed) {
		let path = opts.backup_dir + '/vnstat.db.gz';
		if (fs.lstat(ctx.work + '/previous.gz')) publish_copy(opts, ctx.work + '/previous.gz', path);
		else if (fs.lstat(path) && !io.remove(path)) die('Backup rollback failed');
	}
	if (ctx.was_running && ctx.stop_requested) {
		let pid = service_pid(opts);
		if (!pid) change_service(opts, 'start', null, ctx.path);
	}
}

function finish_cleanup(opts, ctx) {
	let good = true;
	if (ctx.rollback && fs.lstat(ctx.rollback)) good = cleanup_tree(ctx.rollback) && good;
	if (ctx.work && fs.lstat(ctx.work)) good = cleanup_tree(ctx.work) && good;
	let path = opts.runtime_dir + '/.native-vnstat-transaction.json';
	if (fs.lstat(path)) good = io.remove(path) && good;
	return good;
}

function recover_locked(opts) {
	let path = opts.runtime_dir + '/.native-vnstat-transaction.json';
	if (!fs.lstat(path)) return null;
	if (!io.safe_file(path)) die('Unsafe recovery journal');
	let ctx = util.read_json(path, 65536);
	if (!ctx || !match(ctx.id || '', /^[a-f0-9]{64}$/) ||
		ctx.work != opts.runtime_dir + '/vnstat-' + ctx.id || !io.valid_path(ctx.path) ||
		(ctx.rollback && ctx.rollback != fs.dirname(ctx.path) + '/.dashboard-restore-' + ctx.id))
		die('Invalid recovery journal');
	let active = ctx.owner && util.pid_info(ctx.owner.pid);
	if (active && active.start == ctx.owner.start) return { ok: false, busy: true, error: 'vnStat transaction is running' };
	let result = { ok: false, error: 'Interrupted vnStat operation recovered', recovered: true };
	if (!ctx.committed) restore_old(opts, ctx);
	if (!save_status(opts, ctx.id, ctx.action, 'done', ctx.committed ? ctx.result : result)) die('Recovery status failed');
	if (!finish_cleanup(opts, ctx)) die('Recovery cleanup failed');
	return result;
}

function recover(input) {
	let opts = options(input), lock = guard(opts);
	if (!lock) return { ok: false, busy: true, error: 'vnStat operation busy' };
	let result;
	try { result = recover_locked(opts) || { ok: true }; }
	catch (e) { result = { ok: false, uncertain: true, error: '' + e }; }
	lock.close();
	return result;
}

function write_history(opts, action, trigger) {
	let path = opts.backup_dir + '/history.json';
	let history = io.safe_file(path) && util.read_json(path, 4096) || {};
	history['last_' + action + '_ts'] = time();
	history['last_' + action + '_trigger'] = trigger;
	if (!save_json(opts, path, history)) die('vnStat history publication failed');
}

function session_allowed(opts, sid) {
	if (type(sid) != 'string' || !match(sid, /^[a-f0-9]{32}$/)) return false;
	let connection = bus(opts);
	if (!connection) return false;
	let access = connection.call('session', 'access', { ubus_rpc_session: sid, scope: 'ubus', object: 'dashboard', function: 'vnstat_restore' });
	return !connection.error(true) && access?.access == true;
}

function prepare_upload(input, sid) {
	let opts = options(input);
	if (!session_allowed(opts, sid)) return { ok: false, error: 'Upload requires an authorized dashboard session' };
	let token = io.token(), root = opts.runtime_dir + '/uploads';
	if (!token || !directory(root) || !directory(root + '/' + token)) return { ok: false, error: 'Upload staging unavailable' };
	let path = root + '/' + token + '/upload.db.gz';
	let metadata = { token, sid, path, expires: time() + 900 };
	if (!save_json(opts, root + '/' + token + '/owner.json', metadata)) return { ok: false, error: 'Upload ownership failed' };
	let connection = bus(opts);
	connection.call('session', 'grant', { ubus_rpc_session: sid, scope: 'file', objects: [ [ path, 'write' ] ] });
	let failed = connection.error(true);
	let access = !failed && connection.call('session', 'access', { ubus_rpc_session: sid, scope: 'file', object: path, function: 'write' });
	if (failed || connection.error(true) || access?.access != true) return { ok: false, error: 'Upload authorization failed' };
	return { ok: true, token, upload_path: path, limit_bytes: io.MAX_BYTES };
}

function uploaded_file(opts, token, sid) {
	if (!match(token || '', /^[a-f0-9]{64}$/) || !session_allowed(opts, sid)) die('Upload token or session is invalid');
	let root = opts.runtime_dir + '/uploads/' + token, metadata = root + '/owner.json';
	let value = io.safe_file(metadata) && util.read_json(metadata, 4096);
	if (!value || value.sid != sid || value.token != token || value.path != root + '/upload.db.gz' || value.expires < time())
		die('Upload is expired or belongs to another session');
	let connection = bus(opts);
	connection.call('session', 'revoke', { ubus_rpc_session: sid, scope: 'file', objects: [ [ value.path, 'write' ] ] });
	if (connection.error(true)) die('Upload permission revocation failed');
	let access = connection.call('session', 'access', { ubus_rpc_session: sid, scope: 'file', object: value.path, function: 'write' });
	if (connection.error(true) || access?.access == true || !io.safe_file(value.path)) die('Upload staging is not settled');
	return value.path;
}

function preference(opts) {
	let cursor = require('uci').cursor(opts.config_dir || null, opts.delta_dir || null);
	if (opts.config_dir) cursor.load(opts.config_dir + '/dashboard');
	let enabled = cursor.get('dashboard', 'settings', 'vnstat_db') == '1';
	cursor.unload('dashboard');
	return enabled;
}

function perform(input, action, args) {
	let opts = options(input), params = args || {};
	if (index([ 'backup', 'restore', 'import' ], action) < 0 ||
		(params.trigger != null && (type(params.trigger) != 'string' || !match(params.trigger, /^[a-z][a-z0-9_-]{0,31}$/))))
		return { ok: false, error: 'Invalid vnStat operation' };
	let trigger = params.trigger || 'manual';
	if (trigger == 'scheduled' && !preference(opts)) return { ok: true, skipped: true, message: 'Automatic backup is disabled' };
	if (!supported(opts)) return { ok: false, supported: false, error: 'vnStat is not installed' };
	let lock = guard(opts);
	if (!lock) return { ok: false, busy: true, error: 'vnStat operation busy' };
	let ctx = null, result;
	try {
		let recovered = recover_locked(opts);
		if (recovered?.uncertain || recovered?.busy) die(recovered.error);
		let id = params.id || io.token();
		if (!match(id || '', /^[a-f0-9]{64}$/) || !directory(opts.backup_dir)) die('Backup directory unavailable');
		let current = action == 'import' ? { was_running: false, path: database_path(opts), proof: null } : owner(opts);
		let work = opts.runtime_dir + '/vnstat-' + id;
		if (fs.lstat(work) || !directory(work)) die('Operation staging unavailable');
		let backup = opts.backup_dir + '/vnstat.db.gz';
		ctx = { id, action, owner: util.self_info(), work, path: current.path,
			was_running: current.was_running, stop_requested: false, database_changed: false,
			backup_changed: false, committed: false, rollback: null };
		journal(opts, ctx);
		if (!save_status(opts, id, action, 'running', null)) die('Operation status failed');
		let candidate;
		if (action == 'restore' || action == 'import') {
			let source = action == 'import' ? uploaded_file(opts, params.token, params.sid) : backup;
			candidate = unpack(opts, source, work + '/candidate');
		}
		if (action != 'import') {
			if (current.was_running) {
				if (!vn.recheck(current.proof).ok) die('vnStat owner changed');
				ctx.stop_requested = true; journal(opts, ctx);
				change_service(opts, 'stop', current.proof.owner, current.path);
			}
			ensure_closed(current.path);
			if (action == 'backup') candidate = snapshot(opts, current.path, work + '/candidate');
			else {
				if (!directory(fs.dirname(current.path))) die('Database directory unavailable');
				ctx.rollback = fs.dirname(current.path) + '/.dashboard-restore-' + id;
				if (!directory(ctx.rollback)) die('Restore rollback directory unavailable');
				journal(opts, ctx);
				for (let suffix in SUFFIXES)
					if (fs.lstat(current.path + suffix)) copy_file(opts, current.path + suffix, ctx.rollback + '/vnstat.db' + suffix);
				if (!io.sync_directory(file_options(opts), ctx.rollback)) die('Rollback snapshot sync failed');
				ctx.database_changed = true; journal(opts, ctx);
				for (let suffix in [ '-wal', '-journal', '-shm' ])
					if (fs.lstat(current.path + suffix) && !io.remove(current.path + suffix)) die('Live sidecar removal failed');
				publish_copy(opts, candidate, current.path);
			}
			if (current.was_running) change_service(opts, 'start', null, current.path);
		}
		if (action == 'backup' || action == 'import') {
			if (trigger == 'scheduled' && !preference(opts)) die('Automatic backup was disabled');
			if (fs.lstat(backup)) copy_file(opts, backup, work + '/previous.gz');
			let compressed = empty_file(work + '/candidate.gz');
			let prepared = io.transform(file_options(opts), candidate, compressed, false);
			if (!prepared.ok) die(prepared.error);
			if (action == 'import' && !session_allowed(opts, params.sid)) die('Upload session is no longer authorized');
			ctx.backup_changed = true; journal(opts, ctx);
			result = publish_copy(opts, compressed, backup);
		}
		write_history(opts, action == 'restore' ? 'restore' : 'backup', action == 'import' ? 'upload' : trigger);
		result = { ok: true, message: action == 'restore' ? 'Database restored' : action == 'import' ? 'Backup uploaded and validated' : 'Database backed up',
			size_kb: '' + int((fs.lstat(action == 'restore' ? ctx.path : backup).size + 1023) / 1024),
			id, trigger, db_path: ctx.path, snapshot: 'committed-file', cache_flush_verified: false };
		ctx.committed = true; ctx.result = result; journal(opts, ctx);
		if (!save_status(opts, id, action, 'done', result)) die('Completion status failed');
		if (!finish_cleanup(opts, ctx)) result.cleanup_pending = true;
		if (action == 'import') cleanup_tree(opts.runtime_dir + '/uploads/' + params.token);
	} catch (e) {
		result = { ok: false, error: '' + e };
		if (ctx && !ctx.committed) {
			try { restore_old(opts, ctx); result.rolled_back = !!(ctx.database_changed || ctx.backup_changed || ctx.stop_requested); }
			catch (failure) { result.uncertain = true; result.recovery_error = '' + failure; }
		}
		if (ctx) {
			if (!save_status(opts, ctx.id, action, 'done', result)) result.uncertain = true;
			if (!result.uncertain && !finish_cleanup(opts, ctx)) result.cleanup_pending = true;
		}
	}
	lock.close();
	return result;
}

function owned_cron(line, opts) {
	let item = match(trim(line), /^([^#]*)#[[:space:]]*dashboard_vnstat_db_backup[[:space:]]*$/);
	let words = item && split(trim(item[1]), /[[:space:]]+/);
	return words && ((length(words) == 8 && words[5] == opts.monitor_path && words[6] == '_cron_run' && words[7] == 'scheduled') ||
		(length(words) == 7 && words[5] == '/usr/sbin/vnstat_backup' && words[6] == 'scheduled'));
}

function schedule_active(input) {
	let opts = options(input);
	return io.safe_file(opts.crontab) && length(filter(split(util.read(opts.crontab, 1048576) || '', '\n'), line => owned_cron(line, opts))) > 0;
}

function schedule_locked(opts, enabled) {
	if (enabled && !supported(opts)) return { ok: false, supported: false, error: 'vnStat is not installed' };
	if (!directory(fs.dirname(opts.crontab)) || (fs.lstat(opts.crontab) && !io.safe_file(opts.crontab)))
		return { ok: false, error: 'Crontab ownership is unsafe' };
	let original = util.read(opts.crontab, 1048576) || '', kept = [];
	for (let line in split(original, '\n')) {
		// Preserve foreign commands, even if their comments contain our tag.
		if (!owned_cron(line, opts) && line != '') push(kept, line);
	}
	if (enabled) push(kept, '0 */12 * * * ' + opts.monitor_path + ' _cron_run scheduled  # ' + TAG);
	let updated = length(kept) ? join('\n', kept) + '\n' : '';
	if (updated == original) return { ok: true, active: enabled, changed: false };
	if (!save_text(opts, opts.crontab, updated)) return { ok: false, error: 'Crontab publication failed' };
	if (util.exec([ opts.cron_service, 'reload' ], 5000, 4096).code != 0) {
		let reverted = save_text(opts, opts.crontab, original);
		if (reverted) util.exec([ opts.cron_service, 'reload' ], 5000, 4096);
		return { ok: false, uncertain: !reverted, error: 'Cron reload failed' };
	}
	return { ok: true, active: enabled, changed: true };
}

function schedule(input, enabled) {
	let opts = options(input), lock = guard(opts, '.cron.lock');
	if (!lock) return { ok: false, busy: true, error: 'Cron reconciliation busy' };
	let result;
	try { result = schedule_locked(opts, enabled); }
	catch (e) { result = { ok: false, error: '' + e }; }
	lock.close();
	return result;
}

export { options, supported, database_path, public_status, save_status, read_status,
	prepare_upload, perform, recover, preference, schedule, schedule_active };
