// Standalone reachability handler: no collector, UCI, ubus or backup imports.
'use strict';
import * as fs from 'fs';
import * as math from 'math';
import * as util from 'luci.dashboard.util';

function absolute_path(value) {
	return type(value) == 'string' && substr(value, 0, 1) == '/'
		&& index(value, '\x00') < 0 && match(value, /[[:cntrl:]]/) == null
		&& !match(value, /(^|\/)\.\.(\/|$)/);
}

function perform(input) {
	let args = type(input) == 'object' ? { ...input } : {};
	// Preserve the collector handler's option validation, including unused paths.
	args.runtime_dir ??= '/tmp/dashboard';
	if (!absolute_path(args.runtime_dir)) die('Invalid collector runtime_dir');
	args.runtime_dir = replace(args.runtime_dir, /\/+$/, '') || '/';
	args.cache_file ??= args.runtime_dir + '/cache.json';
	if (!absolute_path(args.cache_file)) die('Invalid collector cache_file');
	args.root_dir ??= '';
	if (args.root_dir != '' && !absolute_path(args.root_dir)) die('Invalid collector root_dir');
	let ping = args.command_paths?.ping;
	if (ping != null) {
		if (!absolute_path(ping)) die('Invalid command override');
		if (!fs.access(ping, 'x')) ping = null;
	} else {
		for (let path in [ '/bin/ping', '/usr/bin/ping' ])
			if (fs.access(path, 'x')) { ping = path; break; }
	}
	if (!ping) die('ping unavailable');
	let iface = args.wan_iface || '';
	if (iface != '' && !(type(iface) == 'string' && length(iface) <= 64 &&
		match(iface, /^[A-Za-z0-9_][A-Za-z0-9_.:@-]*$/))) die('Invalid ping interface');
	for (let host in [ '1.1.1.1', '9.9.9.9' ]) {
		let argv = [ ping, '-4', '-c', '1', '-W', '1', '-w', '1' ];
		if (iface != '') push(argv, '-I', iface);
		push(argv, host);
		let result = util.exec(argv, 1400, 65536);
		if (result.code == 0) {
			let m = match(result.stdout, /min\/avg\/max[^=]*=[[:space:]]*[0-9.]+\/([0-9.]+)\//)
				|| match(result.stdout, /time[=<][[:space:]]*([0-9.]+)/);
			let rtt = m ? +m[1] : null;
			if (rtt != null && (math.isnan(rtt) || rtt == Infinity || rtt == -Infinity)) rtt = null;
			return { status: 'online', rtt_ms: rtt };
		}
	}
	return { status: 'offline' };
}

export { perform };
