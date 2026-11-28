#!/usr/bin/ucode -S
// One-time r7 upgrade owner. Also embedded in preinst: r8 is not installed yet.
'use strict';
import * as fs from 'fs';
import * as ubus from 'ubus';

const WORK = '/etc/dashboard-migration-r7';
const STATE = WORK + '/state.json';
const PENDING = WORK + '/pending';
const OWNER = 'luci-app-dashboard:2.0.0-r7->2.0.0-r8\n';
const PAUSED = '#!/bin/sh\n# Dashboard r7 upgrade: package replacement is in progress.\ncase "${1:-}" in start|stop|restart|enable|disable|stopdaemon|vnstat_backup_cleanup) exit 0 ;; esac\nexit 75\n';
const PROGRAMS = [ '/etc/init.d/dashboard', '/usr/sbin/dashboard_collect',
	'/usr/sbin/dashboard_monitor', '/usr/sbin/vnstat_backup', '/usr/sbin/vnstat_restore',
	'/usr/libexec/rpcd/dashboard' ];
const RETIRED = [ '/usr/lib/lua/luci/dashboard_pkg/collector.lua',
	'/usr/lib/lua/luci/dashboard_pkg/util.lua', '/usr/libexec/rpcd/dashboard' ];
let sequence = 0, interrupted = false;
function interrupt() { interrupted = true; }
if (signal('TERM', interrupt) != interrupt || signal('INT', interrupt) != interrupt) exit(125);

function mono() { let t = clock(true); return t[0] + t[1] / 1000000000.0; }
function same_file(a, b) {
	return !!(a && b && a.inode == b.inode && a.dev.major == b.dev.major && a.dev.minor == b.dev.minor);
}
function safe_dir(path) {
	let item = fs.lstat(path), self = fs.stat('/proc/self');
	return !!(item && self && item.type == 'directory' && item.uid == self.uid &&
		(!(item.mode & 0022) || (path == '/tmp' && (item.mode & 01000))) &&
		(path == '/' || safe_dir(fs.dirname(path))));
}
function safe_file(path) {
	let item = fs.lstat(path);
	return safe_dir(fs.dirname(path)) && (!item ||
		(item.type == 'file' && item.uid == fs.stat('/proc/self').uid && item.nlink == 1 && !(item.mode & 0022)));
}
function read(path, limit) {
	let file = fs.open(path, 're');
	if (!file) return null;
	let text = file.read((limit || 1048576) + 1); file.close();
	if (text != null && length(text) > (limit || 1048576)) die('Oversized migration file: ' + path);
	return text;
}
function read_json(path) {
	let text = read(path);
	return text == null ? null : json(text);
}
function quote(text) { return "'" + replace(text, "'", "'\\''") + "'"; }
function sync_path(path) {
	// Stock BusyBox dd checks fsync and close. count=0 never changes file bytes.
	let file = fs.open(path, 'r');
	if (!file) return false;
	let good = same_file(fs.stat('/proc/self/fd/' + file.fileno()), fs.lstat(path)) &&
		system([ '/bin/sh', '-c', 'exec /bin/busybox dd bs=8192 if=/dev/null count=0 conv=fsync 1<' +
			quote('/proc/self/fd/' + file.fileno()) + ' 2>/dev/null' ], 5000) == 0;
	file.close(); return good;
}
function write(path, content, mode) {
	if (!safe_file(path)) die('Unsafe migration file: ' + path);
	let temporary = path + '.tmp.' + fs.readlink('/proc/self') + '.' + (++sequence);
	let file = fs.open(temporary, 'wxe', 0600);
	if (!file) die('Migration staging failed: ' + path);
	let good = file.write(content) == length(content) && file.flush(); file.close();
	if (!good || !fs.chmod(temporary, mode || 0600) || !sync_path(temporary) ||
		!fs.rename(temporary, path) || !sync_path(fs.dirname(path))) {
		if (safe_file(temporary) && fs.lstat(temporary)) fs.unlink(temporary);
		die('Migration publication failed: ' + path);
	}
	if (read(path) != content) die('Migration publication readback failed: ' + path);
}
function remove(path) {
	if (!safe_file(path)) die('Unsafe migration cleanup: ' + path);
	if (fs.lstat(path) && (!fs.unlink(path) || !sync_path(fs.dirname(path))))
		die('Migration cleanup failed: ' + path);
}
function version() {
	let installed = read('/lib/apk/db/installed', 4194304);
	if (installed != null) {
		for (let block in split(installed, '\n\n')) {
			let lines = split(block, '\n');
			if (index(lines, 'P:luci-app-dashboard') < 0) continue;
			let versions = filter(lines, line => substr(line, 0, 2) == 'V:');
			if (length(versions) != 1) die('Ambiguous installed dashboard version');
			return substr(versions[0], 2);
		}
		return null;
	}
	let control = read('/usr/lib/opkg/info/luci-app-dashboard.control', 16384);
	let found = control && match(control, /(^|\n)Version: ([^\n]+)(\n|$)/);
	return found ? found[2] : null;
}
function process_stat(pid) {
	if (!match('' + pid, /^[1-9][0-9]*$/) || int(pid) < 2) return null;
	let raw = read('/proc/' + pid + '/stat', 8192), fields = raw && match(raw, /^([0-9]+) \((.*)\) (.*)$/);
	let parts = fields && split(trim(fields[3]), / +/);
	if (!parts || length(parts) < 20 || index([ 'Z', 'X', 'x' ], parts[0]) >= 0) return null;
	return { pid: int(fields[1]), start: parts[19], ppid: int(parts[1]) };
}
function process(pid) {
	let first = process_stat(pid);
	if (!first) return null;
	let path = '/proc/' + pid, root = fs.stat(path + '/root'), owner = fs.stat(path);
	if (!same_file(root, fs.stat('/')) || owner?.uid != fs.stat('/proc/self').uid) return null;
	let argv = split(read(path + '/cmdline', 16384) || '', '\x00'), exe = fs.readlink(path + '/exe');
	if (argv[-1] == '') pop(argv);
	let last = process_stat(pid);
	if (last?.start != first.start || !same_file(owner, fs.stat(path))) return null;
	return { ...last, argv, exe, owner };
}
function legacy_kind(p) {
	let argv = p.argv, exe = p.exe || '';
	// /proc exposes the host pathname for a copied-runtime private root. Keep
	// comparisons in our already-verified common root, including deleted owners.
	let root = fs.readlink('/proc/self/root');
	if (root != '/' && substr(exe, 0, length(root) + 1) == root + '/') exe = substr(exe, length(root));
	let lua = index([ '/usr/bin/lua', '/usr/bin/lua5.1', '/usr/bin/lua (deleted)', '/usr/bin/lua5.1 (deleted)' ], exe) >= 0;
	if (lua && length(argv) == 2 && argv[1] == '/usr/sbin/dashboard_collect') return 'collector';
	if (length(argv) == 5 && argv[1] == '-n' && argv[2] == '/tmp/dashboard/.daemon.lock' &&
		index([ 'lua', '/usr/bin/lua', '/usr/bin/lua5.1' ], argv[3]) >= 0 && argv[4] == '/usr/sbin/dashboard_collect' &&
		(same_file(fs.stat('/proc/' + p.pid + '/exe'), fs.stat('/usr/bin/flock')) ||
		 index([ '/usr/bin/flock (deleted)', '/bin/flock (deleted)' ], exe) >= 0)) return 'launcher';
	if (!same_file(fs.stat('/proc/' + p.pid + '/exe'), fs.stat('/bin/sh'))) return null;
	if (length(argv) == 3 && argv[1] == '/usr/sbin/dashboard_monitor' && argv[2] == '_run_monitor') return 'monitor';
	if (length(argv) >= 2 && index([ '/usr/sbin/vnstat_backup', '/usr/sbin/vnstat_restore' ], argv[1]) >= 0) return 'mutation';
	if (length(argv) >= 2 && argv[1] == '/usr/sbin/dashboard_monitor') return 'mutation';
	if (length(argv) >= 2 && argv[1] == '/usr/libexec/rpcd/dashboard') {
		if (argv[2] == 'list' || (argv[2] == 'call' &&
			index([ 'get_data', 'force_refresh', 'get_settings', 'update_check', 'vnstat_info' ], argv[3]) >= 0)) return 'reader';
		return 'mutation';
	}
	return null;
}
function inventory() {
	let all = [], roots = [];
	for (let name in fs.lsdir('/proc') || []) {
		if (!match(name, /^[0-9]+$/)) continue;
		let p = process(name);
		if (p) { p.kind = legacy_kind(p); push(all, p); if (p.kind) push(roots, p); }
	}
	let owned = { };
	for (let p in roots) if (p.kind != 'mutation') owned['' + p.pid] = p;
	// Capture actual descendants BEFORE their parents exit/reparent them.
	let changed = true;
	while (changed) {
		changed = false;
		for (let p in all) {
			if (p.kind == 'mutation' || p.descendant) continue;
			let parent = owned['' + p.ppid], child = parent && process_stat(p.pid);
			if (!child || child.start != p.start || child.ppid != parent.pid ||
				process_stat(parent.pid)?.start != parent.start || !same_file(parent.owner, fs.stat('/proc/' + parent.pid))) continue;
			// A fork can still look exactly like its legacy parent until exec.
			p.descendant = true; owned['' + p.pid] = p; changed = true;
		}
	}
	return { roots, owned: values(owned), mutations: filter(roots, p => p.kind == 'mutation') };
}
function still_running(p) { return process_stat(p.pid)?.start == p.start; }
function signal_owned(p, name) {
	let fresh = process(p.pid);
	if (!fresh || fresh.start != p.start || !same_file(fresh.owner, p.owner) || !fresh.exe || !length(fresh.argv)) return false;
	let kind = legacy_kind(fresh);
	// Roots must still be the verified legacy command. Captured descendants
	// may exec a helper without changing their kernel process identity.
	if (kind == 'mutation' || (!p.descendant && (kind != p.kind || fresh.exe != p.exe ||
		sprintf('%J', fresh.argv) != sprintf('%J', p.argv)))) return false;
	if (!still_running(p) || !same_file(fresh.owner, fs.stat('/proc/' + p.pid))) return false;
	if (system([ '/bin/kill', '-' + name, '' + p.pid ], 1000) != 0 && still_running(p))
		die('Legacy process signal failed');
	return true;
}
function call(bus, method, payload) {
	let reply = bus.call('service', method, payload), error = ubus.error(true);
	if (error || (method == 'list' && type(reply) != 'object')) die('procd migration ' + method + ' failed');
	return reply;
}
function service_state(bus) {
	let svc = call(bus, 'list', { name: 'dashboard' }).dashboard, instances = svc?.instances || {};
	for (let name in keys(instances)) {
		let instance = instances[name];
		if (sprintf('%J', instance.command) != sprintf('%J', [ '/usr/sbin/dashboard_monitor', '_run_monitor' ]))
			die('Foreign dashboard procd instance');
		if (instance.running == true && legacy_kind(process(instance.pid) || { argv: [] }) != 'monitor')
			die('Unverified legacy dashboard monitor');
	}
	return { present: svc != null, running: length(filter(values(instances), i => i.running == true)) > 0,
		instances };
}
function load_state() {
	if (!fs.lstat(STATE)) return null;
	if (!safe_dir(WORK) || !safe_file(STATE) || !safe_file(WORK + '/owner') || read(WORK + '/owner', 256) != OWNER) die('Unsafe migration recovery state');
	let state = read_json(STATE);
	if (state?.from != '2.0.0-r7' || state.to != '2.0.0-r8' || type(state.programs) != 'array' ||
		length(state.programs) != length(PROGRAMS) || type(state.retired) != 'array' || length(state.retired) != length(RETIRED) ||
		index([ 'preparing', 'prepared', 'activating', 'completed' ], state.phase) < 0 || type(state.config_present) != 'bool') die('Invalid migration recovery state');
	for (let i = 0; i < length(PROGRAMS); i++)
		if (state.programs[i].path != PROGRAMS[i] || state.programs[i].saved != WORK + '/original-' + i ||
			type(state.programs[i].present) != 'bool' || type(state.programs[i].mode) != 'int' ||
			state.programs[i].mode < 0 || state.programs[i].mode > 0777 || !safe_file(state.programs[i].saved) ||
			(state.phase != 'completed' && state.programs[i].present && !fs.lstat(state.programs[i].saved))) die('Invalid migration program snapshot');
	for (let i = 0; i < length(RETIRED); i++)
		if (state.retired[i].path != RETIRED[i] || (state.retired[i].identity != null &&
			(state.retired[i].identity.type != 'file' || state.retired[i].identity.nlink != 1 ||
			 state.retired[i].identity.uid != fs.stat('/proc/self').uid || (state.retired[i].identity.mode & 0022))))
			die('Invalid retired migration path');
	return state;
}
function save(state) { write(STATE, sprintf('%J', state)); }
function daemon_guard() {
	if (!safe_dir('/tmp/dashboard') || !safe_file('/tmp/dashboard/.daemon.lock')) die('Unsafe legacy collector lock');
	let file = fs.open('/tmp/dashboard/.daemon.lock', 'ae', 0600);
	if (!file) die('Legacy collector lock unavailable');
	if (!same_file(fs.stat('/proc/self/fd/' + file.fileno()), fs.lstat('/tmp/dashboard/.daemon.lock')) || !file.lock('xn')) {
		file.close(); return null;
	}
	return file;
}
function prepare(bus) {
	let state = load_state();
	let installed = version();
	if (state && installed != state.from && installed != state.to) die('Unsupported migration recovery version');
	if (state && installed == state.to && index([ 'activating', 'completed' ], state.phase) >= 0) return state;
	if (!state && version() != '2.0.0-r7') {
		let source = read('/usr/sbin/dashboard_collect', 65536) || '';
		if (match(source, /^#!\/usr\/bin\/lua/)) die('Unsupported legacy dashboard version; upgrade requires verified r7 ownership');
		return null;
	}
	if (!state) {
		if (!safe_dir('/etc') || (fs.lstat(WORK) && !safe_dir(WORK))) die('Unsafe migration directory');
		if (!fs.lstat(WORK) && !fs.mkdir(WORK, 0700)) die('Migration recovery directory unavailable');
		if (fs.lstat(WORK + '/owner') && read(WORK + '/owner', 256) != OWNER) die('Foreign migration directory');
		write(WORK + '/owner', OWNER);
		write(PENDING, OWNER);
		let previous = service_state(bus);
		state = { from: '2.0.0-r7', to: '2.0.0-r8', phase: 'preparing', programs: [], retired: [],
			monitor_running: previous.running, instances: previous.instances,
			config_present: fs.lstat('/etc/config/dashboard') != null, boot_flag_created: false };
		if (state.config_present) {
			if (!safe_file('/etc/config/dashboard')) die('Unsafe dashboard configuration');
			write(WORK + '/configuration', read('/etc/config/dashboard'));
		}
		for (let i = 0; i < length(PROGRAMS); i++) {
			let path = PROGRAMS[i], item = fs.lstat(path), saved = WORK + '/original-' + i;
			if (item && !safe_file(path)) die('Unsafe legacy entrypoint: ' + path);
			if (item) write(saved, read(path));
			push(state.programs, { path, saved, present: item != null, mode: item ? item.mode & 0777 : 0755 });
		}
		for (let path in RETIRED) {
			if (fs.lstat(path) && !safe_file(path)) die('Unsafe retired dashboard file: ' + path);
			push(state.retired, { path, identity: fs.lstat(path) });
		}
		save(state);
	}
	if (!safe_dir('/tmp/dashboard')) {
		if (fs.lstat('/tmp/dashboard') || !safe_dir('/tmp') || !fs.mkdir('/tmp/dashboard', 0700)) die('Unsafe dashboard runtime');
	}
	write(PENDING, OWNER);
	// No old init stop: it trusts an unverified PID and deletes shared links.
	// Paused entrypoints also prevent old cron/RPC calls and SDK default starts.
	for (let entry in state.programs) if (installed == state.from && entry.present) {
		let current = read(entry.path);
		if (!safe_file(entry.path) || (current != PAUSED && current != read(entry.saved))) die('Legacy entrypoint changed during upgrade');
		write(entry.path, PAUSED, 0755);
	}
	let until = mono() + 30.0, sample;
	while (true) {
		sample = inventory();
		if (!length(sample.mutations)) break;
		if (interrupted || mono() >= until) die('Active legacy backup/settings operation did not settle; nothing was force-killed');
		sleep(100);
	}
	// A settings job already in flight may commit while we wait. Preserve its
	// settled configuration, not the older bytes observed before quiescence.
	if (state.config_present) {
		if (!fs.lstat('/etc/config/dashboard') || !safe_file('/etc/config/dashboard')) die('Unsafe settled dashboard configuration');
		write(WORK + '/configuration', read('/etc/config/dashboard'));
	}
	let tracked = sample.owned;
	let current = service_state(bus);
	if (current.present) call(bus, 'delete', { name: 'dashboard' });
	until = mono() + 5.0;
	let lock = null;
	while (true) {
		let fresh = inventory();
		for (let p in fresh.owned)
			if (!length(filter(tracked, old => old.pid == p.pid && old.start == p.start))) push(tracked, p);
		for (let p in tracked) if (!p.term_sent) p.term_sent = signal_owned(p, 'TERM');
		let remaining = filter(tracked, still_running);
		let reply = call(bus, 'list', { name: 'dashboard' });
		if (!length(remaining) && !length(fresh.roots) &&
			!length(filter(values(reply.dashboard?.instances || {}), i => i.running == true))) lock = daemon_guard();
		if (lock) break;
		if (interrupted || mono() >= until) {
			for (let p in remaining) signal_owned(p, 'KILL');
			break;
		}
		sleep(100);
	}
	if (!lock) {
		until = mono() + 2.0;
		while (!interrupted && mono() < until) {
			if (!length(inventory().roots) && !length(filter(tracked, still_running))) lock = daemon_guard();
			if (lock) break;
			sleep(100);
		}
	}
	if (!lock) die('Legacy runtime/descendants/lock did not settle; upgrade blocked');
	try {
		for (let name in [ 'daemon.pid', 'data.json', 'heartbeat', '.force_refresh', '.device_refresh',
			'update_check.lock', 'update_check.json', 'update_check_ts', 'vnstat_upload.gz' ])
			remove('/tmp/dashboard/' + name);
		// An upgrade is NOT a fresh boot. Never restore a stale backup over live counters.
		if (!safe_file('/tmp/vnstat_db_boot_done')) die('Unsafe vnStat boot marker');
		if (!fs.lstat('/tmp/vnstat_db_boot_done')) {
			state.boot_flag_created = true; save(state); write('/tmp/vnstat_db_boot_done', OWNER);
		}
		state.phase = 'prepared'; save(state);
	} catch (e) { lock.close(); die(e); }
	lock.close(); return state;
}
function capture(argv) {
	let file = fs.mkstemp('/tmp/dashboard-migration-command-XXXXXX');
	if (!file) die('Native handoff capture unavailable');
	let code = system([ '/bin/sh', '-c', 'exec "$@" 1>' + quote('/proc/self/fd/' + file.fileno()), 'dashboard-migration', ...argv ], 15000);
	file.seek(0); let output = file.read(16385); file.close();
	if (code != 0 || length(output || '') > 16384) die('Native migration initialization failed');
	let reply = json(output);
	if (reply?.ok != true || reply.recovery?.ok == false || reply.cron_cleanup?.ok == false || reply.boot_restore?.ok == false)
		die('Native migration initialization did not settle: ' + sprintf('%J', reply));
	return reply;
}
function activate(state) {
	if (!state) return;
	if ((ARGV[1] || version()) != state.to || index([ 'prepared', 'activating', 'completed' ], state.phase) < 0) die('Incomplete r8 package replacement');
	if (state.phase != 'completed' && state.config_present && read('/etc/config/dashboard') != read(WORK + '/configuration')) die('Dashboard configuration changed during replacement');
	if (length(inventory().roots)) die('Legacy runtime survived package replacement');
	for (let path in [ '/usr/libexec/dashboard-service.uc', '/usr/libexec/dashboard-collect.uc',
		'/usr/share/rpcd/ucode/dashboard.uc', '/etc/init.d/dashboard' ])
		if (!fs.lstat(path) || !safe_file(path) || read(path) == PAUSED) die('Missing or unsafe native payload: ' + path);
	// A previous handoff can already have a healthy native collector holding the
	// same permanent lock. Do not tear it down merely to retry final readback.
	if (state.phase != 'prepared') {
		if (!safe_file('/tmp/vnstat_db_boot_done')) die('Unsafe vnStat boot marker');
		if (!fs.lstat('/tmp/vnstat_db_boot_done')) write('/tmp/vnstat_db_boot_done', OWNER);
		capture([ '/usr/libexec/dashboard-service.uc', '_init' ]);
		return;
	}
	let lock = daemon_guard();
	if (!lock) die('Collector lock still busy at native handoff');
	try {
		for (let entry in state.retired) {
			if (!fs.lstat(entry.path)) continue;
			let own = entry.path == '/usr/libexec/rpcd/dashboard' ? read(entry.path) == PAUSED : same_file(fs.lstat(entry.path), entry.identity);
			if (!own) die('Foreign replacement at retired dashboard path: ' + entry.path);
			remove(entry.path);
		}
		// A resumed installation after reboot still must not run upgrade-time restore.
		if (!safe_file('/tmp/vnstat_db_boot_done')) die('Unsafe vnStat boot marker');
		if (!fs.lstat('/tmp/vnstat_db_boot_done')) write('/tmp/vnstat_db_boot_done', OWNER);
		state.phase = 'activating'; save(state); remove(PENDING);
		capture([ '/usr/libexec/dashboard-service.uc', '_init' ]);
	} catch (e) {
		state.phase = 'prepared';
		save(state); write(PENDING, OWNER);
		lock.close(); die(e);
	}
	lock.close();
}
function finish(bus, state) {
	if (!state) return;
	if ((ARGV[1] || version()) != state.to || index([ 'activating', 'completed' ], state.phase) < 0 || fs.lstat(PENDING)) die('Native handoff is not active');
	let until = mono() + 8.0, ready = false;
	while (mono() < until) {
		let status = call(bus, 'list', { name: 'dashboard' });
		let link = fs.readlink('/etc/rc.d/S65dashboard');
		let enabled = index([ '../init.d/dashboard', '/etc/init.d/dashboard' ], link) >= 0;
		let monitor = status.dashboard?.instances?.monitor, p = monitor?.running == true && process(monitor.pid);
		let record = safe_file('/tmp/dashboard/.native-monitor.json') && read_json('/tmp/dashboard/.native-monitor.json');
		let monitor_ok = !enabled ? !p : !!(p && record?.pid == p.pid && record.start == p.start &&
			same_file(fs.stat('/proc/' + p.pid + '/exe'), fs.stat('/usr/bin/ucode')) &&
			sprintf('%J', p.argv) == sprintf('%J', [ '/usr/bin/ucode', '-S', '/usr/libexec/dashboard-service.uc', '_run_monitor' ]));
		let data = bus.call('dashboard', 'get_data', {}), error = ubus.error(true);
		let collector = safe_file('/tmp/dashboard/.native-daemon.json') && read_json('/tmp/dashboard/.native-daemon.json');
		let daemon = collector && process(collector.pid);
		ready = !!(!error && type(data?.cpu) == 'object' && type(data.mem) == 'object' && daemon &&
			collector.start == daemon.start && collector.command == '/usr/libexec/dashboard-collect.uc' &&
			index(daemon.argv, '/usr/libexec/dashboard-collect.uc') >= 0 && data.cpu.ts > 0 && data.mem.total > 0 &&
			same_file(fs.stat('/proc/' + daemon.pid + '/exe'), fs.stat('/usr/bin/ucode')) &&
			monitor_ok && !length(inventory().roots));
		if (ready) break;
		if (interrupted) break;
		sleep(100);
	}
	if (!ready) die('r8 monitor/RPC/collector readiness not verified; recovery snapshot retained');
	let expected = [ 'state.json', 'owner', 'configuration' ];
	for (let i = 0; i < length(PROGRAMS); i++) push(expected, 'original-' + i);
	for (let name in fs.lsdir(WORK) || [])
		if (index(expected, name) < 0) die('Migration recovery directory has unexpected leftovers');
	// Persist terminal proof before removing snapshots: cleanup is retryable even
	// while APK still publishes r7 in its on-disk installed DB.
	state.phase = 'completed'; save(state);
	// Remove only our enumerated recovery files; foreign files are never swept.
	for (let entry in state.programs) remove(entry.saved);
	remove(WORK + '/configuration'); remove(STATE); remove(WORK + '/owner');
	if (!fs.rmdir(WORK)) die('Migration recovery directory has unexpected leftovers');
	if (!sync_path('/etc')) die('Migration completion directory sync failed');
}

let mode = ARGV[0], bus = null, lock = null;
try {
	if (index([ 'pre', 'activate', 'finish' ], mode) < 0) die('Invalid migration action');
	let state = load_state();
	if (!state && mode != 'pre') {
		if (fs.lstat(PENDING) || version() == '2.0.0-r7') die('r7 migration preparation was not verified; recovery files retained');
		exit(0);
	}
	if (!state && fs.lstat(PENDING) && version() != '2.0.0-r7') die('Incomplete initial migration snapshot; recovery files retained for inspection');
	if (!state && version() != '2.0.0-r7' && !match(read('/usr/sbin/dashboard_collect', 65536) || '', /^#!\/usr\/bin\/lua/)) exit(0);
	if (!safe_dir('/etc') || !safe_file('/etc/.dashboard-migration-r7.lock')) die('Unsafe migration coordinator');
	lock = fs.open('/etc/.dashboard-migration-r7.lock', 'ae', 0600);
	if (!lock || !same_file(fs.stat('/proc/self/fd/' + lock.fileno()), fs.lstat('/etc/.dashboard-migration-r7.lock')) || !lock.lock('xn'))
		die('Another dashboard migration is busy');
	bus = ubus.connect(null, 2);
	if (!bus) die('Migration ubus connection unavailable');
	if (mode == 'pre') {
		// APK extracts despite a failing pre-hook and keeps the installed DB stale
		// until commit. Never restore/unblock r7 automatically based on that DB.
		prepare(bus);
	} else if (mode == 'activate') activate(state);
	else finish(bus, state);
	bus.disconnect(); lock.close();
} catch (e) {
	if (bus) bus.disconnect();
	if (lock) lock.close();
	warn('dashboard migration: ' + e + '\n');
	exit(1);
}
