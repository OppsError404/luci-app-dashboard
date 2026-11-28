// Native outage monitor; only the collector owns persistent_cache.json.
'use strict';
import * as fs from 'fs';
import * as util from 'luci.dashboard.util';
import * as workers from 'luci.dashboard.workers';
import * as collector from 'luci.dashboard.collector';
import * as service from 'luci.dashboard.service';

const STATE_FILES = [ 'wan_last_state', 'inet_last_state', 'wan_iface', 'native-state.json' ];

function monitor_options(input) {
	let opts = service.options(input);
	opts.check_interval ??= 10;
	if ((type(opts.check_interval) != 'int' && type(opts.check_interval) != 'double') ||
		opts.check_interval < 0.1 || opts.check_interval > 3600) die('Invalid monitor interval');
	return opts;
}

function new_state(input) {
	let opts = monitor_options(input), dir = opts.runtime_dir + '/downtime', work = opts.runtime_dir + '/.native-monitor-work';
	if (!service.safe_directory(dir, true) || !service.safe_directory(work, true)) die('Unsafe monitor directories');
	let st = { options: { ...opts, runtime_dir: work }, shared_options: opts, directory: dir,
		lock: null, owner: util.self_info(), wan: null, wan_key: null, confirmed: null,
		next_probe: 0, closed: false, last: null, error: null };
	// workers get an entirely separate runtime/key namespace, not collector ping.
	st.state_runtime = opts.runtime_dir;
	st.lock = service.guard(opts.runtime_dir + '/.native-monitor.lock');
	if (!st.lock) die('Monitor busy or unsafe');
	let safe = true;
	for (let file in STATE_FILES) if (!service.safe_file(dir + '/' + file)) safe = false;
	for (let file in [ 'wan_down_time', 'internet_down_time', '.native-monitor.json' ])
		if (!service.safe_file(opts.runtime_dir + '/' + file)) safe = false;
	if (!safe || !st.owner || !util.write_json(opts.runtime_dir + '/.native-monitor.json',
		{ pid: st.owner.pid, start: st.owner.start, command: opts.monitor_command || '/usr/libexec/dashboard-service.uc',
			action: '_run_monitor', directory: opts.runtime_dir })) {
		st.lock.close(); die('Unsafe monitor state or ownership publication failed');
	}
	return st;
}

function timestamp(st, name, down) {
	let path = st.state_runtime + '/' + name;
	if (!service.safe_file(path)) return false;
	if (!down) return service.remove_owned(path);
	let existing = trim(util.read(path, 128) || '');
	if (match(existing, /^[0-9]+$/) && int(existing) > 0) return true;
	return util.atomic_write(path, '' + time());
}

function publish(st, wan_state, inet_state, pending) {
	let opts = st.shared_options;
	let value = { wan: wan_state, internet: inet_state, pending, probe_pending: workers.pending(st, 'ping'),
		wan_iface: st.wan?.l3_device || '', wan_logical: st.wan?.logical || '', wan_key: st.wan_key,
		error: st.error, ts: time() };
	let previous = st.last;
	if (previous && previous.wan == value.wan && previous.internet == value.internet &&
		previous.pending == value.pending && previous.probe_pending == value.probe_pending &&
		previous.wan_key == value.wan_key && previous.error == value.error)
		return value;
	// An unchanged state opens/writes nothing. Validate the complete batch only
	// when publishing, still before its first timestamp or state-file mutation.
	for (let name in STATE_FILES) if (!service.safe_file(st.directory + '/' + name)) return false;
	for (let name in [ 'wan_down_time', 'internet_down_time' ]) if (!service.safe_file(st.state_runtime + '/' + name)) return false;
	if (!timestamp(st, 'wan_down_time', wan_state == 'down')) return false;
	// Pending work neither starts a fictional outage nor clears a known one.
	if (inet_state == 'up') { if (!timestamp(st, 'internet_down_time', false)) return false; }
	else if (inet_state == 'down' || inet_state == 'wan_down') { if (!timestamp(st, 'internet_down_time', true)) return false; }
	if (!util.atomic_write(st.directory + '/wan_last_state', wan_state + '\n') ||
		!util.atomic_write(st.directory + '/inet_last_state', inet_state + '\n') ||
		!util.atomic_write(st.directory + '/wan_iface', value.wan_iface + '\n') ||
		!util.write_json(st.directory + '/native-state.json', value)) return false;
	if (!previous || previous.wan != wan_state || previous.wan_iface != value.wan_iface)
		service.log(opts, 'WAN ' + wan_state + ' (IF=' + value.wan_iface + ')', 'dashboard_monitor');
	if (!previous || previous.internet != inet_state)
		service.log(opts, 'Internet ' + inet_state + ' (WAN=' + value.wan_iface + ')', 'dashboard_monitor');
	st.last = value;
	return value;
}

function step(st, discover) {
	if (st.closed) return { ok: false, error: 'monitor closed' };
	if (discover != false || !st.wan) {
		let wan = collector.read_wan_status(st.shared_options);
		let key = sprintf('%J', [ wan.logical, wan.l3_device, wan.device ]);
		if (st.wan_key != key) {
			workers.cancel_all(st);
			st.confirmed = null; st.next_probe = 0; st.error = null;
		}
		st.wan = wan; st.wan_key = key;
	}
	let wan_up = st.wan.wan_status == 'up' && st.wan.l3_device != '';
	if (!wan_up) {
		workers.cancel_all(st); st.confirmed = null; st.next_probe = 0; st.error = null;
		let value = publish(st, 'down', 'wan_down', false);
		return value ? { ok: true, ...value } : { ok: false, denied: true, error: 'Monitor state publication failed' };
	}
	let result = workers.poll(st, 'ping');
	if (result) {
		if (result.ok && (result.value?.status == 'online' || result.value?.status == 'offline')) {
			st.confirmed = result.value.status == 'online' ? 'up' : 'down'; st.error = null;
		} else {
			st.error = result.error || 'Reachability worker unavailable';
			st.next_probe = util.mono() + 1.0;
		}
	}
	if (!workers.pending(st, 'ping') && util.mono() >= st.next_probe) {
		let args = { wan_iface: st.wan.l3_device, root_dir: st.shared_options.root_dir || '',
			command_paths: st.shared_options.command_paths, ubus_socket: st.shared_options.ubus_socket };
		if (workers.request(st, 'ping', args, 3500)) st.next_probe = util.mono() + st.shared_options.check_interval;
		else { st.error = 'Reachability worker busy or unsafe'; st.next_probe = util.mono() + 1.0; }
	}
	let value = publish(st, 'up', st.confirmed || 'pending', st.confirmed == null);
	return value ? { ok: true, ...value } : { ok: false, denied: true, error: 'Monitor state publication failed' };
}

function close(st) {
	if (st.closed) return { ok: true, already_closed: true };
	let good = true;
	try { workers.cancel_all(st); } catch (e) { good = false; }
	let path = st.state_runtime + '/.native-monitor.json', record = util.read_json(path, 8192);
	// Do not erase a replacement/foreign monitor's state during delayed cleanup.
	if (!service.safe_file(path) || record?.pid != st.owner.pid || record.start != st.owner.start ||
		record.directory != st.state_runtime) good = false;
	else {
		for (let name in STATE_FILES) if (!service.remove_owned(st.directory + '/' + name)) good = false;
		for (let name in [ 'wan_down_time', 'internet_down_time', '.native-monitor.json' ])
			if (!service.remove_owned(st.state_runtime + '/' + name)) good = false;
	}
	st.closed = true; st.lock.close();
	// Permanent monitor/worker lock inodes intentionally survive TERM cleanup.
	return good ? { ok: true } : { ok: false, uncertain: true, error: 'Monitor cleanup incomplete' };
}

function probe_once(input) {
	let opts = monitor_options(input), wan = collector.read_wan_status(opts);
	if (wan.wan_status != 'up' || wan.l3_device == '') return { ok: true, status: 'wan_down', pending: false };
	let dir = opts.runtime_dir + '/.native-monitor-check';
	if (!service.safe_directory(dir, true)) return { ok: false, denied: true, error: 'Unsafe reachability runtime' };
	let st = { options: { ...opts, runtime_dir: dir } };
	if (!workers.request(st, 'ping', { wan_iface: wan.l3_device, command_paths: opts.command_paths,
		root_dir: opts.root_dir || '', ubus_socket: opts.ubus_socket }, 3500))
		return { ok: false, pending: true, busy: true, error: 'Reachability worker busy or unsafe' };
	let until = util.mono() + 5.5, done = null;
	while (util.mono() < until && done == null) { done = workers.poll(st, 'ping'); if (!done) sleep(20); }
	workers.cancel_all(st);
	if (!done?.ok || index([ 'online', 'offline' ], done.value?.status) < 0)
		return { ok: false, pending: true, error: 'Reachability result unavailable' };
	return { ok: true, pending: false, ...done.value, wan_iface: wan.l3_device };
}

export { new_state, step, close, probe_once };
