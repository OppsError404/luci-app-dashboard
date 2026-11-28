#!/usr/bin/ucode -S

'use strict';

import * as workers from 'luci.dashboard.workers';

let mode = ARGV[0];
let path = ARGV[1];
if (mode == 'eof' || mode == 'deadline')
	exit(workers.guardian(path, mode));
if (mode == 'prepare-upload') {
	let input = length(path || '') <= 8192 && json(path);
	let result = type(input) == 'object' ?
		loadstring("import * as backup from 'luci.dashboard.backup'; return backup.prepare_upload;", { raw_mode: true })()(input.options, input.sid) :
		{ ok: false, error: 'Invalid upload preparation' };
	print(sprintf('%J\n', result));
	exit(0);
}
if (mode != 'job')
	exit(64);

/* Keep both lifetime guardians on the small workers/util import graph. Compile
 * the selected handler's static import only inside the guarded job callback;
 * require() cannot load exported .uc modules. These source strings are fixed,
 * never constructed from job parameters. */
exit(workers.run_child(path, function(kind, args) {
	if (kind == 'ping')
		return loadstring("import * as ping from 'luci.dashboard.ping'; return ping.perform;", { raw_mode: true })()(args);
	if (kind == 'update_check')
		return loadstring("import * as api from 'luci.dashboard.api'; return api.perform_update;", { raw_mode: true })()(args);
	if (kind == 'vnstat_transaction')
		return loadstring("import * as backup from 'luci.dashboard.backup'; return backup.perform;", { raw_mode: true })()(args.options, args.action, args.params);
	return loadstring("import * as collector from 'luci.dashboard.collector'; return collector.perform_job;", { raw_mode: true })()(kind, args);
}));
