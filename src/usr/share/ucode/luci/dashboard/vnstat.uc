// Read-only vnStat owner discovery. An exited PID or closed descriptor is not
// evidence that the daemon's last SQLite/cache transaction was committed.
'use strict';

import * as fs from 'fs';
import * as util from 'luci.dashboard.util';
import * as io from 'luci.dashboard.fileio';

function fail(message, detail) {
	return { ok: false, error: message, ...(detail || {}), flush_verified: false, replacement_authorized: false };
}

function path_value(value) {
	return type(value) == 'string' && length(value) <= 1024 &&
		index(value, '\x00') < 0 && !match(value, /[[:cntrl:]]/);
}

function canonical(value, cwd) {
	if (!path_value(value) || !length(value)) return null;
	let named = substr(value, 0, 1) == '/' ? value : (cwd == '/' ? '' : cwd) + '/' + value;
	let path = fs.realpath(named);
	return path == '/' || io.valid_path(path) ? path : null;
}

function identity(pid) {
	if (type(pid) != 'int' || pid < 1) return null;
	let raw = util.read('/proc/' + pid + '/stat', 8192);
	let fields = raw && match(raw, /^([0-9]+) \((.*)\) (.*)$/);
	let parts = fields && split(trim(fields[3]), / +/);
	return parts && length(parts) >= 20 && parts[0] != 'Z' ?
		{ pid: int(fields[1]), start: parts[19], state: parts[0], ppid: int(parts[1]) } : null;
}

function root_relative(path, root) {
	if (!path_value(path) || !path_value(root)) return null;
	if (root == '/') return path;
	return path == root ? '/' : substr(path, 0, length(root) + 1) == root + '/' ? substr(path, length(root)) : null;
}

function process(pid, executable) {
	let before = identity(pid);
	if (!before) return null;
	let prefix = '/proc/' + pid;
	let root = fs.readlink(prefix + '/root'), self_root = fs.readlink('/proc/self/root');
	let namespace = fs.readlink(prefix + '/ns/mnt'), self_namespace = fs.readlink('/proc/self/ns/mnt');
	// Compare against this caller's real root, not the literal readlink text:
	// /proc exposes an outer path for both processes in the same private chroot.
	if (root != self_root || namespace != self_namespace || !namespace ||
		!io.same_file(fs.stat(prefix + '/root'), fs.stat('/'))) return null;
	let expected = canonical(executable, '/'), actual = root_relative(fs.readlink(prefix + '/exe'), root);
	if (!before || !expected || !io.safe_file(expected) || actual != expected ||
		!io.same_file(fs.stat(prefix + '/exe'), fs.lstat(expected))) return null;
	let raw = util.read(prefix + '/cmdline', 16385), environment = util.read(prefix + '/environ', 16385);
	if (!raw || length(raw) > 16384 || substr(raw, -1) != '\x00' || environment == null || length(environment) > 16384) return null;
	let argv = split(substr(raw, 0, -1), '\x00'), home = null;
	if (!length(argv) || length(argv) > 128) return null;
	for (let argument in argv) if (!path_value(argument)) return null;
	// C getenv() chooses the first HOME entry. Never publish any other environment.
	for (let field in split(environment, '\x00'))
		if (home == null && substr(field, 0, 5) == 'HOME=') home = substr(field, 5);
	if (home != null && !path_value(home)) return null;
	let cwd = root_relative(fs.readlink(prefix + '/cwd'), root);
	// A different mount/root context needs its own explicit path translation.
	if (cwd != '/' && !io.safe_directory(cwd)) return null;
	let after = identity(pid);
	if (!after || after.start != before.start) return null;
	return { ...before, executable: expected, executable_identity: fs.lstat(expected),
		uid: fs.stat(prefix)?.uid, argv, home, cwd, root: '/', mount_namespace: namespace };
}

function selected_config(owner) {
	if (type(owner) != 'object' || type(owner.argv) != 'array' || !path_value(owner.cwd)) return null;
	let selected = null;
	for (let i = 1; i < length(owner.argv); i++) {
		if (owner.argv[i] != '--config') continue;
		if (++i >= length(owner.argv) || !path_value(owner.argv[i]) || !length(owner.argv[i])) return null;
		selected = owner.argv[i];
	}
	if (selected != null) {
		let path = canonical(selected, owner.cwd);
		return path && io.safe_file(path) ? { path, explicit: true, argument: selected } : null;
	}
	let candidates = [];
	if (owner.home != null && length(owner.home))
		push(candidates, (owner.home == '/' ? '' : owner.home) + '/.vnstatrc');
	push(candidates, '/etc/vnstat.conf', '/usr/local/etc/vnstat.conf');
	for (let candidate in candidates) {
		let path = canonical(candidate, owner.cwd);
		if (path && fs.lstat(path)) return io.safe_file(path) ? { path, explicit: false } : null;
	}
	return { path: null, explicit: false };
}

function parse_showconfig(output) {
	if (type(output) != 'string' || length(output) > 65536) return null;
	let version = match(output, /^# vnStat ([0-9]+\.[0-9]+) configuration file/);
	if (!version || version[1] != '2.13') return null;
	let result = { version: version[1] };
	let fields = [ 'DatabaseDir', 'DatabaseWriteAheadLogging', 'DaemonUser', 'DaemonGroup',
		'UpdateInterval', 'PollInterval', 'SaveInterval', 'OfflineSaveInterval', 'UseLogging',
		'LogFile', 'CreateDirs', 'VacuumOnStartup', 'VacuumOnHUPSignal' ];
	for (let line in split(output, '\n')) {
		let item = match(line, /^[[:space:]]*;?[[:space:]]*([A-Za-z]+)[[:space:]]+(.*)$/);
		if (!item || index(fields, item[1]) < 0) continue;
		if (exists(result, item[1])) return null;
		let text = trim(item[2]), quoted = match(text, /^"([^"]*)"$/);
		if (quoted) result[item[1]] = quoted[1];
		else if (match(text, /^-?[0-9]+$/)) result[item[1]] = int(text);
		else return null;
	}
	return path_value(result.DatabaseDir) && substr(result.DatabaseDir, 0, 1) == '/' ? result : null;
}

function read_configuration(owner, options) {
	let selected = selected_config(owner), client = canonical(options.client || '/usr/bin/vnstat', '/');
	if (!selected || !client || !io.safe_file(client)) return null;
	let arguments = [ client, '--showconfig' ];
	if (selected.path) push(arguments, '--config', selected.path);
	// Preserve daemon cwd/HOME without changing rpcd's process-global environment.
	let script = 'directory=$1; present=$2; value=$3; shift 3; cd "$directory" || exit 125; '
		+ 'if [ "$present" = 1 ]; then HOME=$value; export HOME; else unset HOME; fi; exec "$@"';
	let command = [ '/bin/sh', '-c', script, 'dashboard-vnstat-config', owner.cwd,
		owner.home == null ? '0' : '1', owner.home || '', ...arguments ];
	let output = util.exec(command, 5000, 65537), settings = output.code == 0 && parse_showconfig(output.stdout);
	return settings ? { selected, settings } : null;
}

function descriptor_flags(path) {
	let raw = util.read(path, 8192), item = raw && match(raw, /(^|\n)flags:[[:space:]]*([0-7]+)/);
	if (!item) return null;
	let value = 0;
	for (let i = 0; i < length(item[2]); i++) value = value * 8 + ord(item[2], i) - 48;
	return value;
}

function descriptors(pid, files, deadline) {
	let before = identity(pid);
	if (!before) return { ok: true, vanished: true, matches: [] };
	let names = fs.lsdir('/proc/' + pid + '/fd');
	if (type(names) != 'array') return identity(pid) ? fail('Process descriptors unreadable') : { ok: true, vanished: true, matches: [] };
	if (length(names) > 1024) return fail('Descriptor scan exceeds bounds');
	let matches = [];
	for (let name in names) {
		if (util.mono() > deadline) return fail('Descriptor scan deadline exceeded');
		if (!match(name, /^[0-9]+$/)) continue;
		let path = '/proc/' + pid + '/fd/' + name, stat = fs.stat(path);
		if (!stat || stat.type != 'file') continue;
		for (let file in files) {
			if (!io.same_file(stat, file.stat)) continue;
			let flags = descriptor_flags('/proc/' + pid + '/fdinfo/' + name);
			if (flags == null) return fail('Matching descriptor access mode unreadable');
			push(matches, { fd: int(name), path: file.path, flags, writable: (flags & 3) != 0,
				stat: { inode: stat.inode, dev: stat.dev, uid: stat.uid, nlink: stat.nlink } });
		}
	}
	let after = identity(pid);
	if (!after) return { ok: true, vanished: true, matches: [] };
	if (before.start != after.start) return fail('Process identity changed during descriptor scan');
	return { ok: true, process: after, matches };
}

function database_files(path) {
	if (!io.safe_file(path)) return null;
	let files = [];
	for (let suffix in [ '', '-journal', '-wal', '-shm' ]) {
		let name = path + suffix, stat = fs.lstat(name);
		if (!stat) continue;
		if (!io.safe_file(name)) return null;
		push(files, { path: name, stat });
	}
	return files;
}

function scan_owners(path) {
	let files = database_files(path), names = fs.lsdir('/proc');
	if (!files || type(names) != 'array') return fail('Database ownership scan unavailable');
	let pids = filter(names, name => !!match(name, /^[0-9]+$/));
	if (length(pids) > 4096) return fail('Process scan exceeds bounds');
	let deadline = util.mono() + 5.0, owners = [];
	for (let name in pids) {
		let found = descriptors(int(name), files, deadline);
		if (!found.ok) return found;
		if (length(found.matches)) push(owners, { ...found.process, descriptors: found.matches });
	}
	if (!io.same_file(files[0].stat, fs.lstat(path))) return fail('Database identity changed during owner scan');
	return { ok: true, complete: true, owners, files, flush_verified: false, replacement_authorized: false };
}

function discover(input) {
	let options = type(input) == 'object' ? input : {}, pid = options.pid, instance = null;
	if (pid == null) {
		let bus = options.bus || require('ubus').connect();
		if (!bus) return fail('Service bus unavailable');
		let list = bus.call('service', 'list', { name: 'vnstat', verbose: true }), error = bus.error(true);
		if (error || type(list) != 'object') return fail('Managed vnStat service list unavailable');
		let running = [];
		for (let name, value in list.vnstat?.instances || {})
			if (value.running && type(value.pid) == 'int') push(running, { name, ...value });
		if (length(running) != 1) return fail('A unique running vnStat owner is required');
		pid = running[0].pid; instance = running[0].name;
	}
	let owner = process(pid, options.daemon || '/usr/sbin/vnstatd');
	if (!owner || owner.uid != 0) return fail('vnStat process identity/context is unsupported');
	let configuration = read_configuration(owner, options);
	if (!configuration) return fail('Effective vnStat configuration is unavailable or unsupported');
	let directory = canonical(configuration.settings.DatabaseDir, owner.cwd);
	let path = directory && directory + '/vnstat.db', files = path && database_files(path);
	if (!files || files[0].stat.size > io.MAX_BYTES) return fail('Configured database path/ownership is unsafe');
	let found = descriptors(pid, files, util.mono() + 5.0);
	if (!found.ok || !length(filter(found.matches || [], fd => fd.path == path && fd.writable)))
		return fail('Configured database does not match the daemon open-file identity');
	let observed = scan_owners(path), after = process(pid, owner.executable);
	if (!observed.ok) return observed;
	if (!after || after.start != owner.start || sprintf('%J', after.argv) != sprintf('%J', owner.argv))
		return fail('vnStat owner changed during discovery');
	return { ok: true, owner, procd_instance: instance, configuration,
		database: { path, stat: files[0].stat }, observed_owners: observed.owners,
		configuration_policy_active: false, flush_verified: false, replacement_authorized: false };
}

function recheck(proof) {
	if (type(proof) != 'object' || !proof.ok || !proof.owner || !proof.database) return fail('Invalid owner proof');
	let current = process(proof.owner.pid, proof.owner.executable);
	if (!current || current.start != proof.owner.start || current.uid != proof.owner.uid ||
		current.cwd != proof.owner.cwd || current.home != proof.owner.home || current.root != proof.owner.root ||
		current.mount_namespace != proof.owner.mount_namespace || sprintf('%J', current.argv) != sprintf('%J', proof.owner.argv) ||
		!io.same_file(proof.owner.executable_identity, current.executable_identity) ||
		!io.same_file(proof.database.stat, fs.lstat(proof.database.path))) return fail('Owner/database generation changed');
	let files = database_files(proof.database.path), found = files && descriptors(current.pid, files, util.mono() + 5.0);
	return found?.ok && length(filter(found.matches, fd => fd.path == proof.database.path && fd.writable)) ?
		{ ok: true, owner: current, flush_verified: false, replacement_authorized: false } : fail('Owner database descriptor changed');
}

function observe_closed(proof) {
	if (type(proof) != 'object' || !proof.ok || !proof.owner || !proof.database ||
		!io.same_file(proof.database.stat, fs.lstat(proof.database.path))) return fail('Invalid or replaced database proof');
	let original = identity(proof.owner.pid), observed = scan_owners(proof.database.path);
	if (!observed.ok) return observed;
	let stopped = !original || original.start != proof.owner.start;
	return { ok: true, owner_exited: stopped, descriptors_closed: stopped && !length(observed.owners),
		observed_owners: observed.owners, flush_verified: false, replacement_authorized: false };
}

export { canonical, identity, process, selected_config, parse_showconfig, descriptors,
	database_files, scan_owners, discover, recheck, observe_closed };
