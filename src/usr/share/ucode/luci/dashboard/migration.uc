'use strict';
import * as fs from 'fs';

// Evaluated only at CLI/collector startup or rpcd plugin load, never per poll.
// APK keeps the old installed DB until scripts finish, and does not abort file
// replacement on a failing pre-upgrade hook. Only a verified handoff may bypass
// an r7 metadata record; missing/failed preparation must stay fail-closed.
function blocked() {
	if (fs.lstat('/etc/dashboard-migration-r7/pending')) return true;
	let path = '/etc/dashboard-migration-r7/state.json', item = fs.lstat(path);
	if (item?.type == 'file' && item.uid == 0 && item.nlink == 1 && !(item.mode & 0022)) {
		let state;
		try { state = json(fs.readfile(path, 65536)); } catch (e) { state = null; }
		if (state?.from == '2.0.0-r7' && state.to == '2.0.0-r8' &&
			index([ 'activating', 'completed' ], state.phase) >= 0) return false;
	}
	let installed = fs.readfile('/lib/apk/db/installed', 4194305);
	if (installed != null) {
		for (let block in split(installed, '\n\n')) {
			let lines = split(block, '\n');
			if (index(lines, 'P:luci-app-dashboard') >= 0)
				return index(lines, 'V:2.0.0-r7') >= 0;
		}
		return false;
	}
	let control = fs.readfile('/usr/lib/opkg/info/luci-app-dashboard.control', 16384) || '';
	return !!match(control, /(^|\n)Version: 2\.0\.0-r7(\n|$)/);
}

export { blocked };
