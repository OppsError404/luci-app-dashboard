'use strict';

import * as fs from 'fs';
import * as util from 'luci.dashboard.util';
import * as workers from 'luci.dashboard.workers';
import * as backup from 'luci.dashboard.backup';
import * as io from 'luci.dashboard.fileio';

const GITHUB_API = 'https://api.github.com/repos/OppsError404/luci-app-dashboard/releases/latest';

function runtime(options) {
	return options.runtime_dir || '/tmp/dashboard';
}

function invalid() {
	return { ok: false, error: 'invalid params' };
}

function unavailable(operation) {
	return {
		ok: false, supported: false, gate: 'stock-vnstat-transaction',
		error: operation + ' is unavailable until the stock-runtime validation, snapshot and durability gates pass.'
	};
}

function valid_args(args, allowed) {
	if (type(args) != 'object')
		return false;
	for (let key in keys(args))
		if (key != 'ubus_rpc_session' && index(allowed, key) < 0)
			return false;
	return true;
}

function cursor(options) {
	let uci = require('uci').cursor(options.config_dir || null, options.delta_dir || null);
	/* Absolute private loads disable libuci's global delta search paths too. */
	if (options.config_dir)
		uci.load(options.config_dir + '/dashboard');
	return uci;
}

function ensure_daemon(options) {
	let directory = runtime(options);
	if (!util.ensure_dir(directory) || !util.atomic_write(directory + '/heartbeat', '' + time()))
		return false;
	if (options.launch_daemon === false)
		return true;
	let record = util.owned_file(directory + '/.native-daemon.json') &&
		util.read_json(directory + '/.native-daemon.json', 8192);
	let process = record && util.pid_info(record.pid);
	let command = options.daemon_path || '/usr/libexec/dashboard-collect.uc';
	let argv = process && split(util.read('/proc/' + process.pid + '/cmdline', 8192) || '', '\x00');
	let executable = process && fs.readlink('/proc/' + process.pid + '/exe');
	if (process && process.start == record.start && record.command == fs.realpath(command) &&
		executable && match(fs.basename(executable), /^ucode( \(deleted\))?$/) &&
		index(argv, command) >= 0 && index(argv, directory) >= 0)
		return true;
	let ucode = options.ucode || getenv('DASHBOARD_UCODE') || '/usr/bin/ucode';
	let module_path = options.module_path || '/usr/share/ucode';
	let worker_path = options.worker_path || '/usr/libexec/dashboard-worker.uc';
	let launch = util.shellquote(ucode) + ' -S -L ' + util.shellquote(module_path) + ' ' +
		util.shellquote(command) + ' run ' + util.shellquote(directory) + ' ' +
		util.shellquote(worker_path) + ' ' + util.shellquote(module_path) +
		' </dev/null >/dev/null 2>' + util.shellquote(directory + '/native-collector.log') + ' &';
	return system([ '/bin/sh', '-c', launch ], 1000) == 0;
}

function get_data(options) {
	if (!ensure_daemon(options))
		return { error: 'collector unavailable', retry_ms: 500 };
	let path = runtime(options) + '/data.json';
	let stat = fs.lstat(path);
	if (stat && util.owned_file(path) && time() - stat.mtime <= 5) {
		let value = util.read_json(path, 4194304);
		if (type(value) == 'object')
			return value;
	}
	return { error: 'collecting', retry_ms: 500 };
}

function force_refresh(options) {
	let directory = runtime(options);
	if (!util.ensure_dir(directory) || !util.atomic_write(directory + '/.force_refresh', '1') ||
		!util.atomic_write(directory + '/heartbeat', '' + time()))
		return { ok: false, error: 'Cache invalidation failed' };
	return { ok: true, message: 'cache cleared' };
}

function get_settings(options) {
	let uci = cursor(options);
	let result = {
		vnstat: uci.get('dashboard', 'settings', 'vnstat') || '1',
		vnstat_db: uci.get('dashboard', 'settings', 'vnstat_db') || '0',
		multi_core: uci.get('dashboard', 'settings', 'multi_core') || '1',
		vnstat_db_active: false, vnstat_db_interval: 'every 12h',
		vnstat_db_supported: backup.supported(options)
	};
	result.vnstat_db_active = result.vnstat_db == '1' && backup.schedule_active(options);
	uci.unload('dashboard');
	return result;
}

function set_settings(options, args) {
	if (!valid_args(args, [ 'key', 'val' ]) || type(args.key) != 'string' || type(args.val) != 'string' ||
		index([ 'vnstat', 'vnstat_db' ], args.key) < 0 || index([ '0', '1' ], args.val) < 0)
		return invalid();
	if (args.key == 'vnstat_db' && args.val == '1' && !backup.supported(options))
		return { ok: false, supported: false, error: 'vnStat is not installed' };
	let directory = runtime(options);
	if (!util.ensure_dir(directory))
		return { ok: false, error: 'Settings runtime unavailable' };
	let lock_path = directory + '/.native-settings.lock';
	if (fs.lstat(lock_path) && !util.owned_file(lock_path))
		return { ok: false, error: 'Settings guard unavailable' };
	let lock = fs.open(lock_path, 'ae', 0600);
	if (!lock || !lock.lock('xn')) {
		if (lock) lock.close();
		return { ok: false, error: 'Settings busy' };
	}
	let result;
	try {
		let uci = cursor(options);
		if (uci.get('dashboard', 'settings') != 'dashboard')
			result = invalid();
		else {
			let before = uci.get('dashboard', 'settings', args.key);
			if (!uci.set('dashboard', 'settings', args.key, args.val) || !uci.commit('dashboard'))
				result = { ok: false, error: 'Setting commit failed' };
			else {
				uci.unload('dashboard');
				let after = uci.get('dashboard', 'settings', args.key);
				if (after != args.val)
					result = { ok: false, error: 'Setting readback failed', uncertain: true };
				else if (!util.atomic_write(directory + '/.force_refresh', '1')) {
					let reverted = before == null ? uci.delete('dashboard', 'settings', args.key) :
						uci.set('dashboard', 'settings', args.key, before);
					reverted = reverted && uci.commit('dashboard');
					uci.unload('dashboard');
					result = { ok: false, error: 'Cache invalidation failed',
						uncertain: !(reverted && uci.get('dashboard', 'settings', args.key) == before) };
				}
				else {
					result = args.key == 'vnstat_db' ? backup.schedule(options, after == '1') : { ok: true };
					if (!result.ok) {
						let reverted = before == null ? uci.delete('dashboard', 'settings', args.key) : uci.set('dashboard', 'settings', args.key, before);
						reverted = reverted && uci.commit('dashboard');
						uci.unload('dashboard');
						result.uncertain = result.uncertain || !(reverted && uci.get('dashboard', 'settings', args.key) == before);
					} else result = { ok: true, key: args.key, val: after };
				}
			}
		}
		uci.unload('dashboard');
	}
	catch (e) {
		result = { ok: false, error: 'Settings operation failed', uncertain: true };
	}
	lock.close();
	return result;
}

function format_time(timestamp) {
	if (!timestamp || int(timestamp) <= 0)
		return '';
	let t = localtime(int(timestamp));
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d %s', t.year, t.mon, t.mday,
		(t.hour + 11) % 12 + 1, t.min, t.sec, t.hour < 12 ? 'AM' : 'PM');
}

function free_kb(path) {
	try {
		let stat = require('luci.core').statvfs(path);
		if (stat)
			return '' + int(stat.bavail * (stat.frsize || stat.bsize) / 1024.0);
	}
	catch (e) {}
	let result = util.exec([ 'df', '-k', path ], 1000, 4096);
	let lines = split(trim(result.stdout), '\n');
	let fields = length(lines) > 1 ? split(trim(lines[-1]), / +/) : [];
	return result.code == 0 && length(fields) >= 4 ? fields[3] : '';
}

function vnstat_info(options) {
	let backup_dir = options.backup_dir || '/etc/vnstat/backup';
	let backup_stat = fs.lstat(backup_dir + '/vnstat.db.gz');
	let db_path = backup.database_path(options);
	let database = fs.lstat(db_path);
	let settings = get_settings(options);
	let history = io.safe_file(backup_dir + '/history.json') && util.read_json(backup_dir + '/history.json', 4096) || {};
	let backup_exists = !!(backup_stat && backup_stat.type == 'file' && io.safe_file(backup_dir + '/vnstat.db.gz'));
	let db_exists = !!(database && database.type == 'file');
	return {
		backup_exists, backup_size_kb: backup_exists ? '' + int((backup_stat.size + 1023) / 1024) : '',
		backup_mtime: backup_exists ? format_time(backup_stat.mtime) : '',
		db_exists, db_size_kb: db_exists ? '' + int((database.size + 1023) / 1024) : '',
		last_backup_ts: format_time(history.last_backup_ts || trim(util.read(backup_dir + '/last_backup_ts', 128) || '')),
		last_backup_trigger: history.last_backup_trigger || trim(util.read(backup_dir + '/last_backup_trigger', 128) || ''),
		last_restore_ts: format_time(history.last_restore_ts || trim(util.read(backup_dir + '/last_restore_ts', 128) || '')),
		last_restore_trigger: history.last_restore_trigger || trim(util.read(backup_dir + '/last_restore_trigger', 128) || ''),
		auto_enabled: settings.vnstat_db_active, auto_interval: 'every 12 h',
		tmp_free_kb: free_kb(options.tmp_dir || '/tmp'),
		flash_free_kb: free_kb(fs.lstat(backup_dir) ? backup_dir : '/etc'),
		operations_supported: settings.vnstat_db_supported, upload_supported: settings.vnstat_db_supported,
		db_path, operation: backup.public_status(options)
	};
}

function current_version(options) {
	let installed = util.read((options.package_root || '') + '/lib/apk/db/installed', 4194304);
	if (installed) {
		for (let section in split(installed, '\n\n'))
			if (index('\n' + section + '\n', '\nP:luci-app-dashboard\n') >= 0) {
				let version = match('\n' + section, /\nV:([^\n]+)/);
				return version ? trim(version[1]) : 'unknown';
			}
	}
	let control = util.read((options.package_root || '') + '/usr/lib/opkg/info/luci-app-dashboard.control', 8192);
	let version = control && match(control, /Version:\s*([^\n]+)/);
	return version ? trim(version[1]) : 'unknown';
}

function newer(latest, current) {
	let a = match(latest, /^v?([0-9]+)\.([0-9]+)\.([0-9]+)(-r([0-9]+))?/);
	let b = match(current, /^v?([0-9]+)\.([0-9]+)\.([0-9]+)(-r([0-9]+))?/);
	if (!a || !b)
		return false;
	for (let i in [ 1, 2, 3, 5 ]) {
		if (int(a[i] || 0) > int(b[i] || 0)) return true;
		if (int(a[i] || 0) < int(b[i] || 0)) return false;
	}
	return false;
}

function perform_update(args) {
	let fetched = util.exec([ 'uclient-fetch', '-q', '-T', '15', '-O-', GITHUB_API ], 18000, 1048576);
	let release;
	try { release = fetched.code == 0 && json(fetched.stdout); }
	catch (e) { release = null; }
	let latest = type(release) == 'object' && type(release.tag_name) == 'string' ?
		replace(release.tag_name, /^v/, '') : 'unknown';
	let result = {
		current_version: args.current_version || 'unknown', latest_version: latest,
		has_update: newer(latest, args.current_version || 'unknown'),
		release_url: type(release?.html_url) == 'string' && match(release.html_url, /^https:\/\/github\.com\//) ? release.html_url : '',
		release_body: type(release?.body) == 'string' ? release.body : ''
	};
	if (latest == 'unknown')
		result.error = 'Failed to fetch latest release';
	return result;
}

function update_check(st, args) {
	if (!valid_args(args, [ 'force' ]) || (exists(args, 'force') && type(args.force) != 'bool'))
		return invalid();
	let directory = runtime(st.options);
	if (!util.ensure_dir(directory))
		return { error: 'Update cache unavailable' };
	let done = workers.poll(st, 'update_check');
	if (done && done.ok && type(done.value) == 'object') {
		let checked = time();
		util.write_json(directory + '/update_check.json', done.value);
		util.atomic_write(directory + '/update_check_ts', '' + (done.value.error ? checked - 3300 : checked));
	}
	let version = current_version(st.options);
	let checking = { current_version: version, latest_version: 'unknown', has_update: false, error: 'checking' };
	if (workers.pending(st, 'update_check'))
		return checking;
	let cache = util.read_json(directory + '/update_check.json', 1048576);
	let checked = int(util.read(directory + '/update_check_ts', 128) || 0);
	if (!args.force && type(cache) == 'object' && time() - checked <= 3600)
		return cache;
	if (!workers.request(st, 'update_check', { current_version: version }, 20000))
		return type(cache) == 'object' ? cache : { current_version: version, latest_version: 'unknown', has_update: false, error: 'Update worker unavailable' };
	return args.force || !cache ? checking : cache;
}

function harvest_vnstat(st) {
	let done = workers.poll(st, 'vnstat_transaction');
	if (done && !done.ok) {
		let recovered = backup.recover(st.options);
		let status = backup.read_status(st.options);
		if (status?.state == 'running') backup.save_status(st.options, status.id, status.action, 'done',
			{ ok: false, error: done.error || 'vnStat worker interrupted', uncertain: recovered.uncertain || false,
				recovery_error: recovered.uncertain ? recovered.error : null });
	}
	if (!workers.pending(st, 'vnstat_transaction')) backup.recover(st.options);
}

function prepare_vnstat_upload(st, request) {
	let sid = request.args?.ubus_rpc_session;
	if (type(sid) != 'string' || !match(sid, /^[a-f0-9]{32}$/))
		return { ok: false, error: 'Upload requires an authorized dashboard session' };
	let selected = {};
	for (let key in [ 'runtime_dir', 'backup_dir', 'fileio', 'ubus_socket' ])
		if (exists(st.options, key)) selected[key] = st.options[key];
	st._upload_bus ??= require('ubus').connect(st.options.ubus_socket || null, 15);
	if (!st._upload_bus) return { ok: false, error: 'Upload authorization unavailable' };
	// Session access/grant must run outside rpcd's callback VM: synchronous
	// requests to its own session object otherwise deadlock the main loop.
	let deferred = st._upload_bus.defer('file', 'exec', {
		command: st.options.ucode || '/usr/bin/ucode',
		params: [ '-S', '-L', st.options.module_path || '/usr/share/ucode',
			st.options.worker_path || '/usr/libexec/dashboard-worker.uc', 'prepare-upload',
			sprintf('%J', { options: selected, sid }) ]
	}, function(status, response) {
		let result;
		if (!status && response?.code == 0 && length(response.stdout || '') <= 8192) {
			try { result = json(response.stdout); } catch (e) {}
		}
		request.reply(type(result) == 'object' && type(result.ok) == 'bool' ? result :
			{ ok: false, error: 'Upload preparation worker failed' });
	});
	return deferred || { ok: false, error: 'Upload preparation worker unavailable' };
}

function vnstat_action(st, request, restoring) {
	let args = request.args || {};
	if (!valid_args(args, restoring ? [ 'source', 'token' ] : [])) return invalid();
	let source = restoring ? (args.source || 'backup') : 'backup';
	if (restoring && ((exists(args, 'source') && type(args.source) != 'string') ||
		(exists(args, 'token') && type(args.token) != 'string') ||
		index([ 'backup', 'prepare_upload', 'import' ], source) < 0)) return invalid();
	if (source == 'import' && !match(args.token || '', /^[a-f0-9]{64}$/)) return invalid();
	if (source != 'import' && args.token) return invalid();
	if (!backup.supported(st.options)) return { ok: false, supported: false, error: 'vnStat is not installed' };
	if (source == 'prepare_upload') return prepare_vnstat_upload(st, request);
	harvest_vnstat(st);
	if (workers.pending(st, 'vnstat_transaction')) return { ok: false, busy: true, error: 'vnStat operation busy' };
	let recovered = backup.recover(st.options);
	if (!recovered.ok) return recovered;
	let id = io.token(), action = !restoring ? 'backup' : source == 'import' ? 'import' : 'restore';
	if (!id || !backup.save_status(st.options, id, action, 'running', null)) return { ok: false, error: 'Operation status unavailable' };
	let selected = {};
	for (let key in [ 'runtime_dir', 'backup_dir', 'database_path', 'vnstat_client', 'vnstat_daemon',
		'vnstat_service', 'vnstat_pid_file', 'vnstat_config', 'crontab', 'cron_service', 'monitor_path',
		'fileio', 'config_dir', 'delta_dir', 'ubus_socket' ])
		if (exists(st.options, key)) selected[key] = st.options[key];
	let payload = { options: selected, action, params: { id, token: args.token || '', sid: args.ubus_rpc_session, trigger: 'manual' } };
	if (!workers.request(st, 'vnstat_transaction', payload, 120000)) {
		let result = { ok: false, error: 'vnStat worker unavailable' };
		backup.save_status(st.options, id, action, 'done', result);
		return result;
	}
	return { ok: true, pending: true, operation_id: id };
}

function make_methods(options) {
	let st = { options: options || {} };
	return {
		get_data: { call: function() { return get_data(st.options); } },
		force_refresh: { call: function() { return force_refresh(st.options); } },
		get_settings: { call: function() { return get_settings(st.options); } },
		set_settings: { args: { key: '', val: '' }, call: function(request) { return set_settings(st.options, request.args || {}); } },
		fix_cron: { call: function() { return backup.schedule(st.options, backup.preference(st.options)); } },
		/* Native BOOL intentionally replaces the legacy misleading string example. */
		update_check: { args: { force: false }, call: function(request) { return update_check(st, request.args || {}); } },
		vnstat_info: { call: function() { harvest_vnstat(st); return vnstat_info(st.options); } },
		vnstat_backup: { call: function(request) { return vnstat_action(st, request, false); } },
		vnstat_restore: { args: { source: '', token: '' }, call: function(request) { return vnstat_action(st, request, true); } }
	};
}

export { make_methods, perform_update, current_version, newer };
