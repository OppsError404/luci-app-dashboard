#!/usr/bin/ucode -S

'use strict';

import * as fs from 'fs';
import * as migration from 'luci.dashboard.migration';
import * as util from 'luci.dashboard.util';
import * as collector from 'luci.dashboard.collector';

let stopping = false;
function request_stop() {
	stopping = true;
}
function wait_until(deadline) {
	/* SIGCHLD can interrupt sleep(). Worker completion is not a request for an
	 * extra collection; resume the remaining wait instead of publishing early. */
	while (!stopping) {
		let wait = int(max(0.0, deadline - util.mono()) * 1000.0);
		if (!wait) break;
		sleep(wait);
	}
}
/* A native ubus call installs uloop signal hooks for its temporary loop.
 * Keep an explicit CLI handler so TERM cannot merely cancel that loop. */
if (signal('TERM', request_stop) != request_stop || signal('INT', request_stop) != request_stop)
	exit(125);

let mode = ARGV[0] || 'run';
if (mode != 'run' && mode != 'once')
	exit(64);
let directory = ARGV[1] || '/tmp/dashboard';
// One startup check, not polling work. An incomplete upgrade stays fail-closed.
if (migration.blocked()) exit(75);
if (!util.ensure_dir(directory)) {
	warn('dashboard_collect: unsafe or unavailable runtime directory\n');
	exit(125);
}
let lock_path = directory + '/.daemon.lock';
if (fs.lstat(lock_path) && !util.owned_file(lock_path))
	exit(125);
/* The daemon itself retains its native close-on-exec lock. Probe command
 * processes cannot accidentally keep a terminated collector alive. */
let lock = fs.open(lock_path, 'ae', 0600);
if (!lock || !lock.lock('xn'))
	exit(75);
let me = util.self_info();
let command = fs.realpath(sourcepath());
if (!me || !util.write_json(directory + '/.native-daemon.json', { pid: me.pid, start: me.start, command }) ||
	!util.atomic_write(directory + '/daemon.pid', '' + me.pid))
	exit(125);

let options = {
	runtime_dir: directory,
	worker_path: ARGV[2] || '/usr/libexec/dashboard-worker.uc',
	module_path: ARGV[3] || '/usr/share/ucode',
	ucode: getenv('DASHBOARD_UCODE') || '/usr/bin/ucode',
	root_dir: getenv('DASHBOARD_COLLECTOR_ROOT') || '',
	cache_file: directory + '/persistent_cache.json'
};
let state = collector.new_state(options);

function refresh_markers() {
	let device = directory + '/.device_refresh';
	if (util.owned_file(device)) {
		if (type(collector.clear_device_cache) == 'function') {
			collector.clear_device_cache(state);
			fs.unlink(device);
		}
	}
	let force = directory + '/.force_refresh';
	if (util.owned_file(force)) {
		collector.force_refresh(state);
		fs.unlink(force);
	}
}

function publish() {
	refresh_markers();
	try {
		let data = collector.collect(state);
		if (type(data) != 'object' || !util.write_json(directory + '/data.json', data)) {
			warn('dashboard_collect: snapshot publication failed\n');
			return false;
		}
		return true;
	}
	catch (e) {
		warn('dashboard_collect: collection failed: ' + e + '\n');
		return false;
	}
}

function close() {
	collector.close(state);
	let record = util.read_json(directory + '/.native-daemon.json', 8192);
	if (record && record.pid == me.pid && record.start == me.start) {
		fs.unlink(directory + '/.native-daemon.json');
		fs.unlink(directory + '/daemon.pid');
	}
	lock.close();
}

/* TERM/INT stop at the next VM opportunity, then close owned workers and
 * metadata without reentrant cleanup. KILL still closes writers and the lock
 * in the kernel; independent EOF guardians clean that abrupt exit's workers. */
let first = publish();
if (mode == 'once') {
	close();
	exit(first ? 0 : 1);
}
if (!util.owned_file(directory + '/heartbeat'))
	util.atomic_write(directory + '/heartbeat', '' + time());
/* Supply a real second CPU sample promptly; this is not a WAN-delta gate. */
wait_until(util.mono() + 1.0);
if (!stopping)
	publish();
let next = util.mono() + 2.0;
while (!stopping) {
	let heartbeat = int(util.read(directory + '/heartbeat', 128) || 0);
	if (time() - heartbeat > 60)
		break;
	wait_until(next);
	if (stopping)
		break;
	publish();
	next += 2.0;
	if (next < util.mono())
		next = util.mono() + 2.0;
}
close();
