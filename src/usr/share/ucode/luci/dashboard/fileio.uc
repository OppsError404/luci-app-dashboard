// Bounded opaque-file preparation. The transaction caller owns quiescence,
// authorization and recovery; matching mtime alone never establishes a snapshot.
'use strict';

import * as fs from 'fs';
import * as util from 'luci.dashboard.util';

const MAX_BYTES = 67108864;

function valid_path(path) {
	return type(path) == 'string' && length(path) > 1 && substr(path, 0, 1) == '/' &&
		index(path, '\x00') < 0 && !match(path, /[[:cntrl:]]/) &&
		!match(path, /\/\/|(^|\/)\.\.?($|\/)/) && substr(path, -1) != '/';
}

function same_file(a, b) {
	return !!(a && b && a.inode == b.inode && a.dev.major == b.dev.major && a.dev.minor == b.dev.minor);
}

function safe_directory(path) {
	if (path != '/' && !valid_path(path)) return false;
	let item = fs.lstat(path), self = fs.stat('/proc/self');
	if (!item || !self || item.type != 'directory' || (item.uid != 0 && item.uid != self.uid)) return false;
	// The sticky temporary root is the sole intentionally writable ancestor.
	if ((item.mode & 0022) && !(path == '/tmp' && (item.mode & 01000))) return false;
	return path == '/' || safe_directory(fs.dirname(path));
}

function safe_file(path) {
	return valid_path(path) && safe_directory(fs.dirname(path)) && util.owned_file(path);
}

function settings(input) {
	let opts = type(input) == 'object' ? { ...input } : {};
	opts.limit ??= MAX_BYTES;
	opts.timeout_ms ??= 15000;
	if (type(opts.limit) != 'int' || opts.limit < 1 || opts.limit > MAX_BYTES ||
		type(opts.timeout_ms) != 'int' || opts.timeout_ms < 1 || opts.timeout_ms > 120000)
		die('Invalid file preparation bounds');
	opts.dd ??= [ '/bin/dd' ];
	opts.sha256sum ??= [ '/usr/bin/sha256sum' ];
	opts.gzip ??= [ '/bin/gzip' ];
	opts.gunzip ??= [ '/bin/gunzip' ];
	opts.shell ??= '/bin/sh';
	for (let key in [ 'dd', 'sha256sum', 'gzip', 'gunzip' ]) {
		if (type(opts[key]) != 'array' || !length(opts[key]) || !valid_path(opts[key][0]))
			die('Invalid file preparation tool');
		for (let value in opts[key])
			if (type(value) != 'string' || index(value, '\x00') >= 0) die('Invalid tool argument');
	}
	if (!valid_path(opts.shell)) die('Invalid preparation shell');
	if (opts.deadline == null) opts.deadline = util.mono() + opts.timeout_ms / 1000.0;
	if ((type(opts.deadline) != 'int' && type(opts.deadline) != 'double') ||
		opts.deadline != opts.deadline || opts.deadline < 0 || opts.deadline > 1000000000000.0)
		die('Invalid file preparation deadline');
	return opts;
}

function run(opts, argv, limit) {
	let budget = opts.timeout_ms;
	if (opts.deadline != null) {
		let remaining = int((opts.deadline - util.mono()) * 1000.0);
		if (remaining <= 0) return { code: 124, stdout: '' };
		budget = min(budget, remaining);
	}
	return util.exec(argv, budget, limit || 4096);
}

function token() {
	let file = fs.open('/dev/urandom', 're');
	if (!file) return null;
	let bytes = file.read(32);
	file.close();
	if (type(bytes) != 'string' || length(bytes) != 32) return null;
	let value = '';
	for (let i = 0; i < 32; i++) value += sprintf('%02x', ord(bytes, i));
	return value;
}

function temporary(destination) {
	if (!valid_path(destination) || !safe_directory(fs.dirname(destination))) return null;
	let nonce = token();
	if (!nonce) return null;
	let path = destination + '.tmp.' + nonce, file = fs.open(path, 'wxe', 0600);
	if (!file) return null;
	let good = same_file(fs.stat('/proc/self/fd/' + file.fileno()), fs.lstat(path));
	file.close();
	return good && safe_file(path) ? path : null;
}

function remove(path) {
	return safe_file(path) && fs.unlink(path) == true;
}

function digest(input, path) {
	let opts = settings(input), before = fs.lstat(path);
	if (!safe_file(path) || before.size > opts.limit) return null;
	let args = [ ...opts.sha256sum, path ], value = run(opts, args, 4096);
	let matched = value.code == 0 && match(value.stdout, /^([a-f0-9]{64})[[:space:]]/);
	let after = fs.lstat(path);
	return matched && same_file(before, after) && before.size == after.size &&
		before.mtime == after.mtime && before.ctime == after.ctime ? matched[1] : null;
}

function sync_path(opts, path, before) {
	// The directory is a read-only stdout FD: count=0 writes nothing. BusyBox
	// dd's conv=fsync checks fsync(ofd), then both close results. This does not
	// assume an unavailable ucode fsync method or BusyBox fsync's unchecked close.
	let args = [ opts.shell, '-c', 'directory=$1; shift; exec "$@" 1<"$directory"',
		'dashboard-directory-sync', path, ...opts.dd, 'if=/dev/null', 'count=0', 'conv=fsync' ];
	return run(opts, args).code == 0 && same_file(before, fs.lstat(path));
}

function sync_file(input, path) {
	let opts = settings(input);
	return safe_file(path) && sync_path(opts, path, fs.lstat(path));
}

function sync_directory(input, path) {
	let opts = settings(input);
	return safe_directory(path) && sync_path(opts, path, fs.lstat(path));
}

function copy(input, source, destination) {
	let opts = settings(input), before = fs.lstat(source);
	if (!safe_file(source) || !safe_file(destination) || fs.lstat(destination).size != 0 || !before || before.size > opts.limit ||
		same_file(before, fs.lstat(destination))) return { ok: false, error: 'Unsafe copy paths or size' };
	let original = digest(opts, source);
	if (!original) return { ok: false, error: 'Source checksum unavailable' };
	// Keep ibs == obs: the upstream unequal-buffer path flushes its last output
	// after fsync. bs=8192 avoids that unsynced-tail path; no noerror conversion.
	let result = run(opts, [ ...opts.dd, 'if=' + source, 'of=' + destination, 'bs=8192', 'conv=fsync' ]);
	let after = fs.lstat(source), output = fs.lstat(destination);
	let good = result.code == 0 && same_file(before, after) && before.size == after.size &&
		before.mtime == after.mtime && before.ctime == after.ctime && output?.size == before.size &&
		safe_file(destination) && digest(opts, destination) == original;
	return good ? { ok: true, bytes: before.size, sha256: original } :
		{ ok: false, error: 'Copy, sync, close or checksum failed' };
}

function write(input, destination, content) {
	let opts = settings(input);
	if (type(content) != 'string' || length(content) > opts.limit || !safe_file(destination) || fs.lstat(destination).size != 0)
		return { ok: false, error: 'Unsafe write path or size' };
	let staging = temporary(destination);
	if (!staging) return { ok: false, error: 'Write staging unavailable' };
	let file = fs.open(staging, 'we'), good = !!file;
	if (file) {
		good = file.write(content) == length(content) && file.flush() == true;
		file.close();
	}
	// The initial ucode staging close is not advertised as checked. Read back
	// its complete bytes, then let dd own the critical output write/sync/close.
	if (!good || util.read(staging, length(content) + 1) != content) {
		remove(staging);
		return { ok: false, error: 'Write staging or readback failed' };
	}
	let result = copy(opts, staging, destination);
	let cleaned = remove(staging);
	return result.ok && cleaned ? result : { ok: false, error: 'Write or owned staging cleanup failed' };
}

function gzip_test(input, source) {
	let opts = settings(input), stat = fs.lstat(source);
	return !!(safe_file(source) && stat.size <= opts.limit &&
		run(opts, [ ...opts.gzip, '-t', source ]).code == 0);
}

function transform(input, source, destination, decompress) {
	let opts = settings(input), before = fs.lstat(source);
	if (!safe_file(source) || !safe_file(destination) || fs.lstat(destination).size != 0 || before.size > opts.limit ||
		same_file(before, fs.lstat(destination))) return { ok: false, error: 'Unsafe compression paths or size' };
	let staging = temporary(destination), original = digest(opts, source);
	if (!staging || !original) {
		if (staging) remove(staging);
		return { ok: false, error: 'Compression staging unavailable' };
	}
	// A fresh regular output plus a process-scoped file-size limit bounds the
	// inflation itself, not just the amount subsequently read into ucode memory.
	let blocks = int(opts.limit / 512);
	let script = 'ulimit -c 0; ulimit -f "$1" || exit 125; output=$2; shift 2; exec "$@" >"$output"';
	let args = [ opts.shell, '-c', script, 'dashboard-compression', '' + blocks, staging,
		...(decompress ? opts.gunzip : opts.gzip), '-c' ];
	if (!decompress) push(args, '-n');
	push(args, source);
	let result = run(opts, args), compressed = fs.lstat(staging), after = fs.lstat(source);
	let good = result.code == 0 && compressed && compressed.size <= opts.limit && safe_file(staging) &&
		same_file(before, after) && before.size == after.size && before.mtime == after.mtime &&
		before.ctime == after.ctime && digest(opts, source) == original &&
		(decompress ? gzip_test(opts, source) : gzip_test(opts, staging));
	let copied = good ? copy(opts, staging, destination) : { ok: false, error: 'Compression, CRC or bound failed' };
	let cleaned = remove(staging);
	return copied.ok && cleaned ? copied : { ok: false, error: copied.error || 'Compression staging cleanup failed' };
}

function header(input, source) {
	let opts = settings(input), stat = fs.lstat(source);
	if (!safe_file(source) || stat.size < 100 || stat.size > opts.limit) return false;
	let bytes = util.read(source, 100);
	if (type(bytes) != 'string' || length(bytes) != 100 || substr(bytes, 0, 16) != 'SQLite format 3\x00') return false;
	let page = ord(bytes, 16) * 256 + ord(bytes, 17);
	if (page == 1) page = 65536;
	return page >= 512 && page <= 65536 && (page & (page - 1)) == 0 && stat.size % page == 0 &&
		index([ 1, 2 ], ord(bytes, 18)) >= 0 && index([ 1, 2 ], ord(bytes, 19)) >= 0;
}

function publish(input, source, destination) {
	let opts = settings(input);
	if (source == destination || !safe_file(source) || !valid_path(destination) || !safe_directory(fs.dirname(destination)) ||
		(fs.lstat(destination) && !safe_file(destination))) return { ok: false, error: 'Unsafe publication paths' };
	let before = fs.lstat(source), source_parent = fs.lstat(fs.dirname(source)),
		parent = fs.lstat(fs.dirname(destination));
	// OverlayFS may expose a backing-layer device for files but the overlay
	// device for directories. Compare parents; rename still rejects EXDEV.
	if (!source_parent || source_parent.dev.major != parent.dev.major || source_parent.dev.minor != parent.dev.minor)
		return { ok: false, error: 'Cross-filesystem publication denied' };
	let checksum = digest(opts, source);
	if (!checksum || !sync_file(opts, source)) return { ok: false, error: 'Publication checksum or file sync unavailable' };
	if (!fs.rename(source, destination)) return { ok: false, error: 'Publication rename failed' };
	let settled = sync_directory(opts, fs.dirname(destination)) &&
		same_file(before, fs.lstat(destination)) && digest(opts, destination) == checksum;
	return settled ? { ok: true, bytes: before.size, sha256: checksum } :
		{ ok: false, uncertain: true, error: 'Publication sync or readback failed' };
}

export { MAX_BYTES, valid_path, same_file, safe_directory, safe_file, settings,
	token, temporary, remove, digest, sync_file, sync_directory, copy, write, gzip_test,
	transform, header, publish };
