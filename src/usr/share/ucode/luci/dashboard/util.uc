'use strict';

import * as fs from 'fs';

let sequence = 0;

function shellquote(value) {
	return "'" + replace('' + value, "'", "'\\''") + "'";
}

function mono() {
	let t = clock(true);
	return t[0] + t[1] / 1000000000.0;
}

function read(path, limit) {
	let file = fs.open(path, 're');
	if (!file)
		return null;
	let text = file.read(limit || 1048576);
	file.close();
	return text;
}

function read_json(path, limit) {
	// A valid prefix is not a valid bounded JSON document. Read one extra byte
	// so truncated cache/worker/journal files cannot be accepted as complete.
	let maximum = limit || 1048576;
	let text = read(path, maximum + 1);
	if (!text || length(text) > maximum)
		return null;
	try {
		return json(text);
	}
	catch (e) {
		return null;
	}
}

function pid_info(pid) {
	if (!match('' + pid, /^[0-9]+$/) || int(pid) < 2)
		return null;
	let raw = read('/proc/' + pid + '/stat', 8192);
	let fields = raw && match(raw, /^([0-9]+) \((.*)\) (.*)$/);
	if (!fields)
		return null;
	let parts = split(trim(fields[3]), / +/);
	if (length(parts) < 20 || parts[0] == 'Z')
		return null;
	return {
		pid: int(fields[1]),
		state: parts[0],
		ppid: int(parts[1]),
		pgrp: int(parts[2]),
		session: int(parts[3]),
		start: parts[19]
	};
}

function self_info() {
	return pid_info(fs.readlink('/proc/self'));
}

function ensure_dir(path) {
	let info = fs.lstat(path);
	if (!info && !fs.mkdir(path, 0700))
		return false;
	info = fs.lstat(path);
	let self = fs.stat('/proc/self');
	return info && self && info.type == 'directory' && info.uid == self.uid &&
		!(info.mode & 0022);
}

function owned_file(path) {
	let info = fs.lstat(path);
	let self = fs.stat('/proc/self');
	return info && self && info.type == 'file' && info.uid == self.uid &&
		info.nlink == 1 && !(info.mode & 0022);
}

function atomic_write(path, content) {
	if (type(content) != 'string')
		return false;
	if (fs.lstat(path) && !owned_file(path))
		return false;
	let me = self_info();
	let t = clock(true);
	let temporary = path + '.tmp.' + (me ? me.pid : 0) + '.' + t[0] + '.' + t[1] + '.' + (++sequence);
	let file = fs.open(temporary, 'wxe', 0600);
	if (!file)
		return false;
	let good = file.write(content) == length(content);
	if (!file.flush())
		good = false;
	file.close();
	if (good && fs.rename(temporary, path))
		return true;
	fs.unlink(temporary);
	return false;
}

function write_json(path, value) {
	return atomic_write(path, sprintf('%J', value));
}

/* The temporary file is anonymous on the stock fs binding. Capture on its
 * inherited descriptor rather than pretending mkstemp returns a named file.
 * The shell performs only argv-preserving descriptor redirection, then execs
 * the selected command, so the core timeout controls that direct process. */
function exec(argv, timeout_ms, limit) {
	if (type(argv) != 'array' || !length(argv))
		return { code: -1, stdout: '' };
	for (let argument in argv)
		if (type(argument) != 'string')
			return { code: -1, stdout: '' };
	let scratch = getenv('TMPDIR') || '/tmp';
	let file = fs.mkstemp(scratch + '/dashboard-command-XXXXXX');
	if (!file)
		return { code: -1, stdout: '' };
	let fd = file.fileno();
	let command = [ '/bin/sh', '-c', 'exec "$@" 1>' + shellquote('/proc/self/fd/' + fd) + ' 2>/dev/null', 'dashboard-command' ];
	for (let argument in argv)
		push(command, argument);
	let code = -1;
	try {
		code = system(command, timeout_ms || 5000);
	}
	catch (e) {
		code = -1;
	}
	file.seek(0);
	let output = file.read(limit || 1048576) || '';
	file.close();
	return { code, stdout: output };
}

export {
	shellquote, mono, read, read_json, pid_info, self_info, ensure_dir,
	owned_file, atomic_write, write_json, exec
};
