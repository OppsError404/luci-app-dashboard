// Native service policy. Shell init remains only procd/asset/lifecycle glue.
'use strict';

import * as fs from 'fs';
import * as uci from 'uci';
import * as ubus from 'ubus';
import * as api from 'luci.dashboard.api';
import * as util from 'luci.dashboard.util';
import * as backup from 'luci.dashboard.backup';

function valid_path(value) {
	return type(value) == 'string' && substr(value, 0, 1) == '/' &&
		index(value, '\x00') < 0 && !match(value, /[[:cntrl:]]/) &&
		!match(value, /\/\/|(^|\/)\.\.?($|\/)/) && (value == '/' || substr(value, -1) != '/');
}

function options(input) {
	let opts = type(input) == 'object' ? { ...input } : {};
	opts.runtime_dir ??= '/tmp/dashboard';
	opts.collector_path ??= '/usr/libexec/dashboard-collect.uc';
	opts.worker_path ??= '/usr/libexec/dashboard-worker.uc';
	opts.module_path ??= '/usr/share/ucode';
	opts.ucode ??= '/usr/bin/ucode';
	opts.crontab ??= '/etc/crontabs/root';
	opts.monitor_path ??= '/usr/sbin/dashboard_monitor';
	opts.cron_path ??= '/etc/init.d/cron';
	opts.logger_path ??= '/usr/bin/logger';
	opts.boot_flag ??= '/tmp/vnstat_db_boot_done';
	opts.cron_service ??= opts.cron_path;
	for (let key in [ 'runtime_dir', 'collector_path', 'worker_path', 'module_path', 'ucode',
		'crontab', 'monitor_path', 'cron_path', 'logger_path', 'config_dir', 'delta_dir', 'root_dir', 'boot_flag' ])
		if (opts[key] != null && opts[key] != '' && !valid_path(opts[key])) die('Invalid service path: ' + key);
	if (opts.runtime_dir == '/') die('Invalid service runtime directory');
	return opts;
}

function same_file(a, b) {
	return a && b && a.inode == b.inode && a.dev.major == b.dev.major && a.dev.minor == b.dev.minor;
}

function safe_directory(path, create) {
	if (!valid_path(path)) return false;
	let self = fs.stat('/proc/self'), item = fs.lstat(path);
	if (!self) return false;
	if (path != '/' && !safe_directory(fs.dirname(path), create)) return false;
	if (!item && create) {
		if (!fs.mkdir(path, 0700)) return false;
		item = fs.lstat(path);
	}
	// /tmp is the sole intentionally writable ancestor; require its sticky bit.
	return !!(item && item.type == 'directory' && item.uid == self.uid &&
		(!(item.mode & 0022) || (path == '/tmp' && (item.mode & 01000))));
}

function safe_file(path) {
	return valid_path(path) && safe_directory(fs.dirname(path), false) &&
		(!fs.lstat(path) || util.owned_file(path));
}

function guard(path) {
	if (!safe_file(path)) return null;
	let file = fs.open(path, 'ae', 0600);
	if (!file) return null;
	let descriptor = fs.stat('/proc/self/fd/' + file.fileno());
	if (!util.owned_file(path) || !same_file(descriptor, fs.lstat(path)) ||
		!file.lock('xn') || !same_file(descriptor, fs.lstat(path))) {
		file.close(); return null;
	}
	// Never unlink a guard, including when it is busy or survives a restart.
	return file;
}

function remove_owned(path) {
	if (!safe_file(path)) return false;
	return !fs.lstat(path) || fs.unlink(path) == true;
}

function invalid() { return { ok: false, error: 'invalid params' }; }
function unavailable(operation) {
	return { ok: false, supported: false, gate: 'stock-vnstat-transaction',
		error: operation + ' is unavailable until the stock-runtime validation, snapshot and durability gates pass.' };
}

function log(opts, message, tag) {
	if (fs.access(opts.logger_path, 'x'))
		util.exec([ opts.logger_path, '-t', tag || 'dashboard', message ], 1000, 4096);
}

function api_options(opts) {
	let result = { runtime_dir: opts.runtime_dir };
	for (let key in [ 'config_dir', 'delta_dir', 'backup_dir', 'database_path', 'tmp_dir',
		'crontab', 'monitor_path', 'cron_service', 'vnstat_client', 'vnstat_daemon',
		'vnstat_service', 'vnstat_config', 'vnstat_pid_file', 'fileio', 'ubus_socket' ])
		if (opts[key] != null) result[key] = opts[key];
	return result;
}

function preference_cursor(opts) {
	let c = uci.cursor(opts.config_dir || null, opts.delta_dir || null);
	if (opts.config_dir && !c.load(opts.config_dir + '/dashboard')) die('Dashboard configuration unavailable');
	return c;
}

function preference_paths_safe(opts) {
	let config = opts.config_dir || '/etc/config', delta = opts.delta_dir || '/tmp/.uci';
	return safe_directory(config, false) && fs.lstat(config + '/dashboard') &&
		safe_file(config + '/dashboard') && safe_directory(delta, true) &&
		safe_file(opts.runtime_dir + '/.native-settings.lock');
}

function clear_luci_cache() {
	let good = true;
	for (let path in fs.glob('/tmp/luci-*cache*') || []) {
		// Shared caches can contain unrelated links/directories; never follow them.
		if (util.owned_file(path) && !remove_owned(path)) good = false;
	}
	return good;
}

function set_preference(input, args) {
	if (type(args) != 'object' || length(keys(args)) != 2 || type(args.key) != 'string' ||
		type(args.val) != 'string' || index([ 'vnstat', 'vnstat_db' ], args.key) < 0 ||
		index([ '0', '1' ], args.val) < 0) return invalid();

	let opts = options(input);
	if (!safe_directory(opts.runtime_dir, true) || !safe_file(opts.runtime_dir + '/data.json') ||
		!safe_file(opts.runtime_dir + '/.force_refresh') ||
		!preference_paths_safe(opts))
		return { ok: false, denied: true, error: 'Unsafe settings paths' };
	// Reuse the verified native API commit, permanent guard and readback contract.
	let result = api.make_methods(api_options(opts)).set_settings.call({ args });
	if (result.ok && (!remove_owned(opts.runtime_dir + '/data.json') || !clear_luci_cache()))
		return { ok: false, uncertain: true, error: 'Preference committed; cache cleanup failed', key: args.key, val: args.val };
	if (result.ok) log(opts, (args.key == 'vnstat_db' ? 'vnStat automatic backup ' : 'vnStat card ') + (args.val == '1' ? 'enabled' : 'disabled'));
	return result;
}

function get_settings(input) {
	let opts = options(input);
	return api.make_methods(api_options(opts)).get_settings.call();
}

function vnstat_info(input) {
	let opts = options(input);
	return api.make_methods(api_options(opts)).vnstat_info.call();
}

function auto_core(input) {
	let opts = options(input);
	if (!safe_directory(opts.runtime_dir, true) ||
		!preference_paths_safe(opts))
		return { ok: false, denied: true, error: 'Unsafe auto-core paths' };
	let lock = guard(opts.runtime_dir + '/.native-settings.lock');
	if (!lock) return { ok: false, busy: true, error: 'Settings busy or unsafe' };
	let result;
	try {
		let c = preference_cursor(opts);
		if (c.get('dashboard', 'settings') != 'dashboard') result = invalid();
		else {
			let current = c.get('dashboard', 'settings', 'multi_core');
			if (current == '0' || current == '1') result = { ok: true, changed: false, val: current };
			else {
				let cores = 0;
				for (let line in split(util.read('/proc/stat', 1048576) || '', '\n'))
					if (match(line, /^cpu[0-9]+[[:space:]]/)) cores++;
				let val = cores > 1 ? '1' : '0';
				if (!c.set('dashboard', 'settings', 'multi_core', val) || !c.commit('dashboard'))
					result = { ok: false, uncertain: true, error: 'Auto-core commit failed' };
				else {
					c.unload('dashboard');
					let fresh = preference_cursor(opts), readback = fresh.get('dashboard', 'settings', 'multi_core');
					fresh.unload('dashboard');
					result = readback == val ? { ok: true, changed: true, val, cores } :
						{ ok: false, uncertain: true, error: 'Auto-core readback failed' };
				}
			}
		}
		c.unload('dashboard');
	} catch (e) { result = { ok: false, uncertain: true, error: 'Auto-core operation failed' }; }
	lock.close();
	if (result.ok && result.changed) log(opts, 'multi_core auto-detected: ' + result.val + ' (found ' + result.cores + ' cores)');
	return result;
}

function owned_cron_line(line, monitor) {
	if (match(line, /^[[:space:]]*#/)) return false;
	let fields = split(trim(line), /[[:space:]]+/);
	return length(fields) == 10 && fields[5] == monitor && fields[6] == '_cron_run' &&
		fields[7] == 'scheduled' && fields[8] == '#' && fields[9] == 'dashboard_vnstat_db_backup';
}

function cron_cleanup(input) {
	let opts = options(input);
	if (!safe_directory(opts.runtime_dir, true)) return { ok: false, denied: true, error: 'Unsafe cron runtime' };
	let lock = guard(opts.runtime_dir + '/.cron.lock');
	if (!lock) return { ok: false, busy: true, error: 'Cron guard busy or unsafe' };
	let result, changed = false, removed = 0, dirty = opts.runtime_dir + '/.cron-dirty';
	try {
		if (!safe_file(dirty) || (fs.lstat(opts.crontab) && !safe_file(opts.crontab)))
			result = { ok: false, denied: true, error: 'Unsafe crontab or dirty marker' };
		else {
			let original = fs.lstat(opts.crontab) ? util.read(opts.crontab, 1048577) : null;
			if (original != null && length(original) > 1048576) result = { ok: false, error: 'Crontab exceeds limit' };
			else {
				let kept = [];
				for (let line in split(original || '', '\n')) {
					if (owned_cron_line(line, opts.monitor_path)) removed++; else push(kept, line);
				}
				let replacement = join('\n', kept);
				changed = original != null && replacement != original;
				if (changed && (!util.atomic_write(dirty, '1') || !util.atomic_write(opts.crontab, replacement)))
					result = { ok: false, uncertain: true, error: 'Cron cleanup publication failed', changed, removed };
				else if (!changed && !fs.lstat(dirty)) result = { ok: true, changed: false, removed: 0, scheduler_active: false };
				else {
					let running = fs.access(opts.cron_path, 'x') ? util.exec([ opts.cron_path, 'running' ], 2000, 4096).code : 1;
					let settled = running == 1;
					if (running == 0) settled = util.exec([ opts.cron_path, 'reload' ], 2000, 4096).code == 0 &&
						util.exec([ opts.cron_path, 'running' ], 2000, 4096).code == 0;
					if (!settled || !remove_owned(dirty)) result = { ok: false, uncertain: true,
						error: 'Cron cleanup not settled', changed, removed };
					else result = { ok: true, changed, removed, scheduler_active: false };
				}
			}
		}
	} catch (e) { result = { ok: false, uncertain: true, error: 'Cron cleanup failed', changed, removed }; }
	lock.close();
	return result;
}

function initialize(input) {
	let opts = options(input), recovered = backup.recover(opts), enabled = backup.preference(opts);
	let available = backup.supported(opts);
	let cron = backup.schedule(opts, enabled && available);
	if (!cron.ok) log(opts, 'WARN: backup cron reconciliation failed');
	let restored = { ok: true, skipped: true, message: 'Boot restore not needed' };
	if (!fs.lstat(opts.boot_flag)) {
		if (enabled && available && fs.lstat((opts.backup_dir || '/etc/vnstat/backup') + '/vnstat.db.gz'))
			restored = backup.perform(opts, 'restore', { trigger: 'boot-auto' });
		if (restored.ok && !util.atomic_write(opts.boot_flag, '1')) restored = { ok: false, error: 'Boot restore marker failed' };
	} else if (!safe_file(opts.boot_flag)) restored = { ok: false, denied: true, error: 'Unsafe boot restore marker' };
	return { ok: true, action: '_init', recovery: recovered, cron_cleanup: cron,
		boot_restore: restored, scheduler: cron };
}

function vnstat_operation(input, action, args) {
	return backup.perform(options(input), action, args || {});
}

function reconcile_cron(input) {
	let opts = options(input);
	return backup.schedule(opts, backup.preference(opts));
}

function removal_cleanup(input) {
	let opts = options(input);
	let saved = { ok: true, skipped: true, message: 'Final backup is disabled or vnStat is absent' };
	if (backup.preference(opts) && backup.supported(opts))
		saved = backup.perform(opts, 'backup', { trigger: 'prerm' });
	let cleaned = cron_cleanup(opts);
	return { ok: saved.ok && cleaned.ok, final_backup: saved, cron_cleanup: cleaned,
		error: !saved.ok ? saved.error : !cleaned.ok ? cleaned.error : null };
}

function start(input) {
	let opts = options(input);
	if (!safe_directory(opts.runtime_dir, true) || !safe_file(opts.runtime_dir + '/.device_refresh'))
		return { ok: false, denied: true, error: 'Unsafe service runtime or model marker' };
	let lock = guard(opts.runtime_dir + '/.native-service.lock');
	if (!lock) return { ok: false, busy: true, error: 'Service busy or unsafe' };
	let core = auto_core(opts), result;
	if (!core.ok) result = core;
	else if (!util.atomic_write(opts.runtime_dir + '/.device_refresh', '1'))
		result = { ok: false, error: 'Device model invalidation failed' };
	else {
		// Only the collector consumes this model-only marker and edits its cache.
		let init = initialize(opts);
		result = { ok: true, action: 'start', device_refresh: true, multi_core: core,
			cron_cleanup: init.cron_cleanup, boot_restore: init.boot_restore, scheduler: init.scheduler };
	}
	lock.close();
	return result;
}

function process_argv(pid) {
	let value = util.read('/proc/' + pid + '/cmdline', 16384);
	if (value == null) return null;
	let argv = split(value, '\x00');
	if (argv[-1] == '') pop(argv);
	return argv;
}

function collector_identity(input) {
	let opts = options(input), directory = opts.runtime_dir;
	if (!safe_directory(directory, false)) return { state: 'idle', owned: false, reason: 'unsafe or absent runtime' };
	let metadata = directory + '/.native-daemon.json', pidfile = directory + '/daemon.pid';
	if (!fs.lstat(metadata) && !fs.lstat(pidfile)) return { state: 'idle', owned: false, reason: 'absent' };
	if (!safe_file(metadata) || !safe_file(pidfile)) return { state: 'idle', owned: false, reason: 'unsafe ownership files' };
	let record = util.read_json(metadata, 8192), pid = trim(util.read(pidfile, 128) || '');
	if (type(record) != 'object' || type(record.pid) != 'int' || record.pid < 2 ||
		type(record.start) != 'string' || !match(record.start, /^[0-9]+$/) ||
		record.command != fs.realpath(opts.collector_path) || pid != '' + record.pid)
		return { state: 'idle', owned: false, reason: 'invalid ownership record' };
	let process = util.pid_info(record.pid), argv = process && process_argv(process.pid);
	let expected = [ opts.ucode, '-S', '-L', opts.module_path, opts.collector_path, 'run',
		directory, opts.worker_path, opts.module_path ];
	if (!process || process.start != record.start) return { state: 'idle', owned: false, reason: 'stale PID/starttime', record };
	let exact = sprintf('%J', argv) == sprintf('%J', expected);
	if (!exact || !same_file(fs.stat('/proc/' + process.pid + '/exe'), fs.stat(opts.ucode)) ||
		!same_file(fs.stat('/proc/' + process.pid + '/root'), fs.stat('/')))
		return { state: 'idle', owned: false, reason: 'foreign executable, argv, root or runtime', record };
	return { state: 'running', owned: true, process, record, argv };
}

function worker_groups(opts, owner) {
	let groups = [], dir = opts.runtime_dir + '/.ucode-workers';
	if (!safe_directory(dir, false)) return groups;
	for (let name in fs.lsdir(dir) || []) {
		if (!match(name, /^job\.[a-z0-9_.-]+\.json$/)) continue;
		let path = dir + '/' + name;
		if (!safe_file(path) || !safe_file(path + '.record')) continue;
		let job = util.read_json(path, 1048576), record = util.read_json(path + '.record', 8192);
		let process = record && util.pid_info(record.pid);
		if (job?.owner?.pid == owner.pid && job.owner.start == owner.start && record?.id == job.id &&
			process && process.start == record.start && process.pid == process.pgrp && process.pid == process.session &&
			same_file(fs.stat('/proc/' + process.pid + '/root'), fs.stat('/'))) push(groups, process.pid);
	}
	return groups;
}

function groups_alive(groups) {
	for (let name in fs.lsdir('/proc') || []) {
		let p = match(name, /^[0-9]+$/) && util.pid_info(name);
		if (p && index(groups, p.pgrp) >= 0 && p.session == p.pgrp &&
			same_file(fs.stat('/proc/' + name + '/root'), fs.stat('/'))) return true;
	}
	return false;
}

function stop(input) {
	let opts = options(input);
	if (!safe_directory(opts.runtime_dir, false)) return { ok: false, denied: true, error: 'Unsafe or absent service runtime' };
	let lock = guard(opts.runtime_dir + '/.native-service.lock');
	if (!lock) return { ok: false, busy: true, error: 'Service busy or unsafe' };
	let identity = collector_identity(opts), result, daemon_lock = null;
	if (!identity.owned && identity.reason != 'absent')
		result = { ok: false, denied: true, error: 'Collector stop rejected: ' + identity.reason, collector: 'idle' };
	else {
		let groups = identity.owned ? worker_groups(opts, identity.process) : [];
		let sent = !identity.owned;
		if (identity.owned) {
			// Resolve identity again immediately before signalling this exact PID.
			let fresh = collector_identity(opts);
			if (fresh.owned && fresh.process.pid == identity.process.pid && fresh.process.start == identity.process.start)
				sent = util.exec([ '/bin/kill', '-TERM', '' + identity.process.pid ], 1000, 4096).code == 0;
		}
		let until = util.mono() + 5.0;
		while (sent && util.mono() < until) {
			let current = identity.owned && util.pid_info(identity.process.pid);
			if ((!current || current.start != identity.process.start) && !groups_alive(groups)) {
				daemon_lock = guard(opts.runtime_dir + '/.daemon.lock');
				if (daemon_lock) break;
			}
			sleep(20);
		}
		if (!sent || !daemon_lock) result = { ok: false, uncertain: true, error: 'Collector stop not settled' };
		else {
			let record = util.read_json(opts.runtime_dir + '/.native-daemon.json', 8192);
			let valid = !fs.lstat(opts.runtime_dir + '/.native-daemon.json') ||
				(identity.owned && record?.pid == identity.process.pid && record.start == identity.process.start);
			let good = valid;
			if (good) for (let name in [ '.native-daemon.json', 'daemon.pid', 'data.json', 'heartbeat' ])
				if (!remove_owned(opts.runtime_dir + '/' + name)) good = false;
			result = good ? { ok: true, action: 'stop', collector: 'idle', signalled: identity.owned,
				monitor: 'procd-owned; TERM cleanup follows stop_service' } :
				{ ok: false, uncertain: true, error: 'Collector exited; owned cleanup failed' };
		}
	}
	if (daemon_lock) daemon_lock.close();
	lock.close();
	// rc.common invokes stop_service BEFORE procd_kill: do not signal the
	// monitor here, or delete its state while procd can still respawn it.
	return result;
}

function status(input) {
	let opts = options(input), settings = get_settings(opts), info = vnstat_info(opts);
	let link = fs.lstat('/etc/rc.d/S65dashboard'), target = link?.type == 'link' ? fs.readlink('/etc/rc.d/S65dashboard') : null;
	let boot = !!(link && (target == '../init.d/dashboard' || target == '/etc/init.d/dashboard') && fs.stat('/etc/rc.d/S65dashboard'));
	let monitor = 'unknown', conn = null;
	try {
		conn = ubus.connect(opts.ubus_socket, 1);
		if (conn) {
			let reply = conn.call('service', 'list', { name: 'dashboard' }), error = ubus.error(true);
			if (!error && type(reply) == 'object') monitor = reply.dashboard?.instances?.monitor?.running == true ? 'running' : 'stopped';
		}
	} catch (e) {}
	if (conn) conn.disconnect();
	let collector = collector_identity(opts);
	return { ok: true, boot: boot ? 'enabled' : 'disabled', monitor, collector: collector.state,
		collector_owned: collector.owned, collector_ownership: collector.reason || 'verified',
		vnstat_card: settings.vnstat == '0' ? 'disabled' : 'enabled',
		vnstat_installed: !!(fs.stat('/etc/init.d/vnstat') && (fs.access('/usr/bin/vnstatd', 'x') || fs.access('/usr/sbin/vnstatd', 'x'))),
		vnstat_db_requested: settings.vnstat_db == '1', vnstat_db_supported: settings.vnstat_db_supported,
		scheduler: info.auto_enabled ? 'every 12h' : 'disabled', metadata: info };
}

function asset_specs() {
	let specs = [], view = '/www/luci-static/resources/view/dashboard', ram = '/tmp/luci-static/resources/view/dashboard';
	if (!safe_directory(view, false) || !safe_directory('/www/luci-static/resources/icons', false)) return null;
	let names = {};
	for (let name in fs.lsdir(view) || []) {
		if (match(name, /^[A-Za-z0-9_-][A-Za-z0-9_.-]*\.gz$/) && !match(name, /\.gz\.gz$/) && util.owned_file(view + '/' + name))
			names[substr(name, 0, length(name) - 3)] = true;
		let item = view + '/' + name;
		if (fs.lstat(item)?.type == 'link' && fs.readlink(item) == ram + '/' + name) names[name] = true;
	}
	for (let name in keys(names)) push(specs, { source: view + '/' + name, ram: ram + '/' + name, gzip: view + '/' + name + '.gz' });
	push(specs, { source: '/www/luci-static/resources/icons/dashboard_icons.svg',
		ram: '/tmp/luci-static/resources/icons/dashboard_icons.svg', gzip: '/www/luci-static/resources/icons/dashboard_icons.svg.gz' });
	return specs;
}

function assets(input, prepare) {
	let opts = options(input), specs = asset_specs();
	if (specs == null) return { ok: false, denied: true, error: 'Unsafe asset source directories' };
	for (let dir in [ '/tmp/luci-static/resources/view/dashboard', '/tmp/luci-static/resources/icons' ])
		if ((prepare || fs.lstat(dir)) && !safe_directory(dir, prepare))
			return { ok: false, denied: true, error: 'Unsafe RAM asset directory' };
	let removed = 0;
	for (let spec in specs) {
		let item = fs.lstat(spec.source);
		if (item && (item.type != 'link' || fs.readlink(spec.source) != spec.ram)) continue;
		if (item && item.uid != fs.stat('/proc/self').uid) continue;
		if (fs.lstat(spec.ram) && !safe_file(spec.ram)) return { ok: false, denied: true, error: 'Unsafe RAM asset file' };
		if (item && !fs.unlink(spec.source)) return { ok: false, uncertain: true, error: 'Owned asset unlink failed' };
		if (fs.lstat(spec.ram) && !remove_owned(spec.ram)) return { ok: false, uncertain: true, error: 'Owned RAM asset cleanup failed' };
		if (item) removed++;
	}
	return { ok: true, action: prepare ? 'asset_prepare' : 'asset_stop', removed };
}

export { options, valid_path, same_file, safe_directory, safe_file, guard, remove_owned, log,
	unavailable, set_preference, get_settings, vnstat_info, auto_core, cron_cleanup,
	initialize, start, stop, status, collector_identity, assets, clear_luci_cache, vnstat_operation, reconcile_cron, removal_cleanup };
