#!/usr/bin/ucode -S
'use strict';
import * as migration from 'luci.dashboard.migration';
import * as service from 'luci.dashboard.service';
import * as monitor from 'luci.dashboard.monitor';
import * as collector from 'luci.dashboard.collector';
import * as util from 'luci.dashboard.util';

let stopping = false;
function request_stop() { stopping = true; }
// Native ubus temporary loops cannot be allowed to swallow standalone TERM.
if (signal('TERM', request_stop) != request_stop || signal('INT', request_stop) != request_stop) exit(125);
let argv = ARGV, as_json = false;
if (argv[0] == '--json') { as_json = true; argv = slice(argv, 1); }
let action = argv[0] || 'status', extra = slice(argv, 1), result;

if (migration.blocked()) {
	print(sprintf('%J\n', { ok: false, busy: true, error: 'Dashboard package migration is in progress' }));
	exit(75);
}

if (action == '_run_monitor') {
	if (length(extra)) { print(sprintf('%J\n', { ok: false, error: 'invalid params' })); exit(64); }
	let state = null, good = true;
	try {
		state = monitor.new_state();
		let next = 0;
		while (!stopping) {
			let now = util.mono(), discover = now >= next;
			let sample = monitor.step(state, discover);
			if (!sample.ok) { good = false; break; }
			if (discover) next = util.mono() + 10.0;
			if (!stopping) sleep(250);
		}
	} catch (e) { warn('dashboard_monitor: ' + e + '\n'); good = false; }
	if (state && !monitor.close(state).ok) good = false;
	exit(good ? 0 : 1);
}

if (action == 'set_settings') {
	result = length(extra) == 2 ? service.set_preference(null, { key: extra[0], val: extra[1] }) : { ok: false, error: 'invalid params' };
} else if (index([ 'vnstat_backup', 'vnstat_restore', '_cron_run', '_restore' ], action) >= 0) {
	result = length(extra) > 1 ? { ok: false, error: 'invalid params' } :
		service.vnstat_operation(null, action == 'vnstat_restore' || action == '_restore' ? 'restore' : 'backup', { trigger: extra[0] || 'manual' });
} else if (index([ 'vnstat_backup_enable', 'vnstat_backup_disable', 'vnstat_backup_fix' ], action) >= 0) {
	result = length(extra) ? { ok: false, error: 'invalid params' } : action == 'vnstat_backup_fix' ?
		service.reconcile_cron() : service.set_preference(null, { key: 'vnstat_db', val: action == 'vnstat_backup_enable' ? '1' : '0' });
} else if (action == 'vnstat_backup_cleanup') {
	result = !length(extra) ? service.cron_cleanup() : length(extra) == 1 && extra[0] == 'prerm' ?
		service.removal_cleanup() : { ok: false, error: 'invalid params' };
} else if (length(extra)) {
	result = { ok: false, error: 'invalid params' };
} else if (action == 'vnstat_enable' || action == 'vnstat_disable') {
	result = service.set_preference(null, { key: 'vnstat', val: action == 'vnstat_enable' ? '1' : '0' });
} else if (action == 'get_settings') {
	result = service.get_settings();
} else if (action == 'vnstat_info') {
	result = service.vnstat_info();
} else if (action == 'start') {
	result = service.start();
} else if (action == 'stop') {
	result = service.stop();
} else if (action == '_init') {
	result = service.initialize();
} else if (action == 'auto_detect_multi_core') {
	result = service.auto_core();
} else if (action == 'asset_prepare' || action == 'asset_stop') {
	result = service.assets(null, action == 'asset_prepare');
} else if (action == 'reload') {
	result = { ok: service.clear_luci_cache(), action };
} else if (action == '_detect_wan' || action == '_check_wan_link') {
	let wan = collector.read_wan_status();
	result = { ok: action == '_detect_wan' ? wan.l3_device != '' : wan.wan_status == 'up' && wan.l3_device != '', ...wan };
} else if (action == '_check_internet') {
	result = monitor.probe_once();
	if (result.ok && result.status != 'online') result.ok = false;
} else if (action == 'status') {
	result = service.status();
	if (!as_json) {
		print('=== dashboard status ===\n');
		print('  Boot:             ' + result.boot + '\n');
		print('  Monitor:          ' + result.monitor + '\n');
		print('  Collector:        ' + result.collector + '\n\n');
		print('  vnStat card:      ' + result.vnstat_card + '\n\n');
		print('  vnstat installed: ' + (result.vnstat_installed ? 'yes' : 'no') + '\n');
		print('  vnstat DB backup: ' + (result.vnstat_db_supported ? 'available' : 'vnStat not installed') + '\n');
		print('  Backup preference:' + (result.vnstat_db_requested ? ' enabled' : ' disabled') + '\n');
		print('  Last backup:      ' + (result.metadata.last_backup_ts || 'never') + '\n');
		print('  Backup file:      ' + (result.metadata.backup_exists ? '/etc/vnstat/backup/vnstat.db.gz (' + result.metadata.backup_size_kb + 'KB)' : 'not found') + '\n');
		print('  Scheduler:        ' + result.scheduler + '\n');
		exit(0);
	}
} else {
	result = { ok: false, error: 'Unknown dashboard command' };
}
print(sprintf('%J\n', result));
exit(result.ok == false ? (result.busy ? 75 : 1) : 0);
