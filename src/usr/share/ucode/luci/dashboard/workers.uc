'use strict';

import * as fs from 'fs';
import * as util from 'luci.dashboard.util';

let sequence = 0;

function same_file(a, b) {
	return a && b && a.inode == b.inode && a.dev.major == b.dev.major && a.dev.minor == b.dev.minor;
}

function guard(path) {
	if (fs.lstat(path) && !util.owned_file(path))
		return null;
	let file = fs.open(path, 'ae', 0600);
	if (!file)
		return null;
	let descriptor = fs.stat('/proc/self/fd/' + file.fileno());
	if (!util.owned_file(path) || !same_file(descriptor, fs.lstat(path)) || !file.lock('xn') ||
		!same_file(descriptor, fs.lstat(path))) {
		file.close();
		return null;
	}
	return file;
}

function options(st) {
	return st.options || {};
}

function cleanup(config) {
	/* Lock inodes are deliberately permanent; only this attempt's files go. */
	for (let path in [ config.input, config.record, config.result, config.log,
		config.record + '.eof', config.record + '.deadline' ])
		if (util.owned_file(path))
			fs.unlink(path);
	let prefix = fs.basename(config.input) + '.tmp.';
	for (let name in fs.lsdir(fs.dirname(config.input)) || [])
		if (substr(name, 0, length(prefix)) == prefix) {
			let path = fs.dirname(config.input) + '/' + name;
			if (util.owned_file(path))
				fs.unlink(path);
		}
}

function group_running(group) {
	group = int(group);
	if (group < 2) return false;
	// Signal 0 only checks existence. The usual completed-group case does not
	// need to open every unrelated process's stat file. A positive check still
	// falls back to /proc so zombies do not delay release of the owned key.
	// Fork/exec failures and timeouts are not evidence that the group exited.
	if (util.exec([ '/bin/kill', '-0', '--', '-' + group ], 1000, 128).code == 1)
		return false;
	for (let name in fs.lsdir('/proc') || []) {
		if (!match(name, /^[0-9]+$/))
			continue;
		let raw = util.read('/proc/' + name + '/stat', 512);
		let boundary = raw ? rindex(raw, ') ') : -1;
		if (boundary < 0) continue;
		let fields = split(substr(raw, boundary + 2), ' ');
		if (fields[0] != 'Z' && int(fields[2]) == group && int(fields[3]) == group)
			return true;
	}
	return false;
}

function drop(st, key) {
	let slot = st._workers && st._workers[key];
	if (!slot)
		return;
	let record = util.read_json(slot.config.record, 8192) || slot.record;
	/* pclose closes the parent-only writer first. EOF terminates the worker's
	 * owned session, including command children and both small guardians. */
	slot.pipe.close();
	/* Waiting for the direct child alone races delivery to command children.
	 * Observe this attempt's known session settling before releasing its key. */
	if (record && record.id == slot.config.id && int(record.pid) > 1) {
		let until = util.mono() + 1.0;
		while (group_running(record.pid) && util.mono() < until)
			sleep(10);
	}
	slot.lock.close();
	cleanup(slot.config);
	delete st._workers[key];
}

function request(st, key, args, deadline_ms) {
	if (type(key) != 'string' || !match(key, /^[a-z][a-z0-9_-]{0,39}$/))
		return false;
	st._workers ??= {};
	if (st._workers[key])
		return false;
	let opts = options(st);
	let runtime = opts.runtime_dir || '/tmp/dashboard';
	if (!util.ensure_dir(runtime))
		return false;
	let directory = runtime + '/.ucode-workers';
	if (!util.ensure_dir(directory))
		return false;
	let lock = guard(directory + '/key-' + key + '.lock');
	if (!lock)
		return false;
	/* A surviving old worker retains its own close-on-exec run lock until
	 * EOF/deadline cleanup; a new parent cannot overlap that work. */
	let run_lock_path = directory + '/key-' + key + '.run.lock';
	let run_lock = guard(run_lock_path);
	if (!run_lock) {
		lock.close();
		return false;
	}
	run_lock.close();
	let me = util.self_info();
	let t = clock(true);
	let id = key + '.' + me.pid + '.' + t[0] + '.' + t[1] + '.' + (++sequence);
	let input = directory + '/job.' + id + '.json';
	let config = {
		id, kind: key, args: args || {}, owner: me,
		input, record: input + '.record', result: input + '.result', log: input + '.log',
		run_lock: run_lock_path, deadline_ms: min(max(int(deadline_ms || 20000), 100), 120000),
		ucode: opts.ucode || getenv('DASHBOARD_UCODE') || '/usr/bin/ucode',
		worker_path: opts.worker_path || '/usr/libexec/dashboard-worker.uc',
		guardian_path: opts.guardian_path || opts.worker_path || '/usr/libexec/dashboard-worker.uc',
		module_path: opts.module_path || '/usr/share/ucode', runtime_dir: runtime
	};
	if (!util.write_json(input, config)) {
		lock.close();
		return false;
	}
	let command = 'umask 077; exec setsid ' + util.shellquote(config.ucode) + ' -S -L ' + util.shellquote(config.module_path) +
		' ' + util.shellquote(config.worker_path) + ' job ' + util.shellquote(input) +
		' >/dev/null 2>' + util.shellquote(config.log);
	let pipe = fs.popen(command, 'we');
	if (!pipe) {
		lock.close();
		cleanup(config);
		return false;
	}
	st._workers[key] = { pipe, lock, config, started: util.mono() };
	return true;
}

function poll(st, key) {
	let slot = st._workers && st._workers[key];
	if (!slot)
		return null;
	let config = slot.config;
	let result = util.owned_file(config.result) && util.read_json(config.result, 4194304);
	if (type(result) == 'object' && result.id == config.id && type(result.ok) == 'bool' &&
		(!result.ok || exists(result, 'value'))) {
		drop(st, key);
		return result;
	}
	let record = util.owned_file(config.record) && util.read_json(config.record, 8192);
	let process = record && util.pid_info(record.pid);
	if (record && record.id == config.id && process && process.start == record.start)
		slot.record = record;
	let age = (util.mono() - slot.started) * 1000.0;
	if ((record && (!process || process.start != record.start)) || age > config.deadline_ms + 2000) {
		drop(st, key);
		return { ok: false, value: null, error: 'worker did not publish a complete result' };
	}
	return null;
}

function pending(st, key) {
	return !!(st._workers && st._workers[key]);
}

function cancel_all(st) {
	for (let key in keys(st._workers || {}))
		drop(st, key);
}

function load_config(path) {
	if (!util.owned_file(path) || !util.ensure_dir(fs.dirname(path)))
		return null;
	let config = util.read_json(path, 1048576);
	if (type(config) != 'object' || config.input != path || type(config.id) != 'string')
		return null;
	for (let name in [ 'record', 'result', 'log', 'run_lock' ])
		if (type(config[name]) != 'string' || fs.dirname(config[name]) != fs.dirname(path))
			return null;
	return config;
}

function stop_own_group(config) {
	let me = util.self_info();
	let record = util.read_json(config.record, 8192);
	if (!me || !record || record.id != config.id || me.pgrp != record.pid || me.session != record.pid)
		return false;
	cleanup(config);
	/* The guardian is itself a member of exactly this worker-created session;
	 * this remains verifiable after the session leader has exited. */
	system([ '/bin/kill', '-KILL', '--', '-' + me.pgrp ]);
	return true;
}

function guardian(path, mode) {
	let config = load_config(path);
	let me = util.self_info();
	let record = config && util.read_json(config.record, 8192);
	if (!config || !me || !record || record.id != config.id || me.pgrp != record.pid || me.session != record.pid)
		return 125;
	if (!util.write_json(config.record + '.' + mode, { id: config.id, pid: me.pid, start: me.start }))
		return 125;
	if (mode == 'eof')
		fs.stdin.read(1);
	else if (mode == 'deadline')
		sleep(config.deadline_ms);
	else
		return 64;
	stop_own_group(config);
	return 0;
}

function run_child(path, handler) {
	let config = load_config(path);
	let me = util.self_info();
	if (!config || !me || me.pid != me.pgrp || me.pid != me.session)
		return 125;
	let running = guard(config.run_lock);
	if (!running) {
		util.write_json(config.result, { id: config.id, ok: false, error: 'worker busy', value: null });
		return 75;
	}
	if (!util.write_json(config.record, { id: config.id, pid: me.pid, start: me.start })) {
		running.close();
		return 125;
	}
	let base = util.shellquote(config.ucode) + ' -S -L ' + util.shellquote(config.module_path) +
		' ' + util.shellquote(config.guardian_path);
	/* Async-list stdin defaults to /dev/null before command redirections.
	 * Preserve the real control reader in the foreground shell first. */
	let eof = 'exec 3<&0; ' + base + ' eof ' + util.shellquote(path) + ' <&3 3<&- >/dev/null 2>&1 &';
	let deadline = base + ' deadline ' + util.shellquote(path) + ' </dev/null >/dev/null 2>&1 &';
	if (system([ '/bin/sh', '-c', eof ], 1000) != 0 || system([ '/bin/sh', '-c', deadline ], 1000) != 0) {
		stop_own_group(config);
		return 125;
	}
	let until = util.mono() + 1.0;
	while (util.mono() < until && (!util.owned_file(config.record + '.eof') ||
		!util.owned_file(config.record + '.deadline')))
		sleep(10);
	let owner = util.pid_info(config.owner.pid);
	if (!util.owned_file(config.record + '.eof') || !util.owned_file(config.record + '.deadline') ||
		!owner || owner.start != config.owner.start) {
		stop_own_group(config);
		return 125;
	}
	let result;
	try {
		result = { id: config.id, ok: true, value: handler(config.kind, config.args) };
	}
	catch (e) {
		result = { id: config.id, ok: false, value: null, error: '' + e };
	}
	let good = util.write_json(config.result, result);
	running.close();
	return good ? 0 : 1;
}

export { request, poll, pending, cancel_all, run_child, guardian };
