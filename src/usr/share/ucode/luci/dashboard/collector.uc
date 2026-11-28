// Native dashboard collector. Only this process owns the master warm cache.
// Slow commands and radio RPCs are perform_job() handlers, never collect() fallbacks.
import * as fs from 'fs';
import * as ubus from 'ubus';
import * as uci from 'uci';
import * as math from 'math';
import * as util from 'luci.dashboard.util';
import * as workers from 'luci.dashboard.workers';
import * as reachability from 'luci.dashboard.ping';

const REFRESH = { ping: 2, temps: 5, clients: 20, vnstat_all: 300,
	vnstat_bin: 3600, client_monitor: 300, network: 43200, os: 3600,
	vendors: 86400, memory_extra: 300 };
// null is deliberately unbounded; never serialize Infinity as a timestamp.
const PERSIST_TTL = { network: 43200, vnstat_all: 300, device: null,
	vnstat_bin: 3600, client_monitor: 300, vendors: 86400, os: 3600 };
const DEADLINE = { ping: 3500, network: 35000, clients: 12000,
	vnstat_all: 12000, memory_extra: 5000 };
const WAN_PROTOS = { pppoe: true, dhcp: true, static: true, pppoa: true,
	pptp: true, l2tp: true, wwan: true, qmi: true, mbim: true, dhcpv6: true };
const CM_FILES = [ '/etc/init.d/client_monitor',
	'/usr/lib/lua/luci/client_monitor_pkg/controller/client_monitor.lua',
	'/usr/lib/lua/luci/client_monitor_pkg/view/client_monitor.htm',
	'/usr/lib/lua/luci/client_monitor_pkg/collector.lua',
	'/usr/lib/lua/luci/client_monitor_pkg/util.lua',
	'/usr/share/ucode/luci/template/client_monitor/client_monitor.ut',
	'/www/luci-static/resources/view/client_monitor/client_monitor.js',
	'/www/luci-static/resources/view/client_monitor/client_monitor.js.gz',
	'/usr/share/luci/menu.d/luci-app-client-monitor.json',
	'/usr/libexec/rpcd/client_monitor' ];
const CM_PAGE_FILES = [ '/usr/share/ucode/luci/template/client_monitor/client_monitor.ut',
	'/usr/lib/lua/luci/view/client_monitor/client_monitor.htm',
	'/usr/share/luci/menu.d/luci-app-client-monitor.json' ];


function number(value, fallback) {
	let kind = type(value);
	if (kind == 'int') return value;
	if (kind != 'double' && kind != 'string') return fallback;
	if (kind == 'string') {
		if (trim(value) == '') return fallback;
		value = +value;
		if (type(value) == 'int') return value;
	}
	return math.isnan(value) || value == Infinity || value == -Infinity ? fallback : value;
}

function wall_time() {
	let t = clock();
	return t ? t[0] + t[1] / 1000000000.0 : time();
}

function clean_text(value) {
	if (type(value) != 'string') return null;
	// Ordinary model/vendor text needs no byte-by-byte rebuilding. Keep the
	// NUL-safe path below for device-tree properties and control characters.
	if (index(value, '\x00') < 0 && !match(value, /[[:cntrl:]]/))
		return trim(replace(value, /[[:space:]]+/g, ' '));
	// Native POSIX regexes and string replacement are NUL-sensitive. Walk bytes
	// first, preserving UTF-8, then normalize whitespace on the NUL-free string.
	let out = '';
	for (let i = 0; i < length(value); i++) {
		let byte = ord(value, i);
		out += byte < 32 || byte == 127 ? ' ' : substr(value, i, 1);
	}
	return trim(replace(out, /[[:space:]]+/g, ' '));
}

function model_name(value) {
	let text = clean_text(value);
	if (!text) return null;
	let lower = lc(text);
	return index([ '-', '--', 'unknown', 'n/a', 'not specified', 'default string',
		'system product name', 'to be filled by o.e.m.' ], lower) >= 0 ? null : text;
}

function safe_iface(value) {
	return type(value) == 'string' && length(value) > 0 && length(value) <= 64
		&& match(value, /^[A-Za-z0-9_][A-Za-z0-9_.:@-]*$/) != null;
}

function absolute_path(value) {
	return type(value) == 'string' && substr(value, 0, 1) == '/'
		&& index(value, '\x00') < 0 && match(value, /[[:cntrl:]]/) == null
		&& !match(value, /(^|\/)\.\.(\/|$)/);
}

function options(input) {
	let opts = type(input) == 'object' ? { ...input } : {};
	opts.runtime_dir ??= '/tmp/dashboard';
	if (!absolute_path(opts.runtime_dir)) die('Invalid collector runtime_dir');
	opts.runtime_dir = replace(opts.runtime_dir, /\/+$/, '') || '/';
	opts.cache_file ??= opts.runtime_dir + '/cache.json';
	if (!absolute_path(opts.cache_file)) die('Invalid collector cache_file');
	opts.worker_path ??= '/usr/libexec/dashboard-worker.uc';
	opts.module_path ??= '/usr/share/ucode';
	opts.root_dir ??= '';
	if (opts.root_dir != '' && !absolute_path(opts.root_dir)) die('Invalid collector root_dir');
	opts.root_dir = replace(opts.root_dir, /\/+$/, '');
	return opts;
}

function path(st, name) { return st.options.root_dir + name; }
function read(st, name, limit) { return util.read(path(st, name), limit ?? 2097152); }
function exists(st, name) { return fs.stat(path(st, name)) != null; }
function list(st, name) { return fs.lsdir(path(st, name)) || []; }
function text(st, name) { let s = read(st, name); return s == null ? null : trim(s); }
function numeric(st, name) { return number(text(st, name), null); }
function parse_json(raw) {
	if (type(raw) != 'string' || raw == '') return null;
	try { return json(raw); } catch (e) { return null; }
}

function persist_obj(st) {
	let obj = util.read_json(st.options.cache_file, 4194304);
	return type(obj) == 'object' ? obj : {};
}

function persist_entry(st, key, entry) {
	if (!(key in PERSIST_TTL)) return true;
	let obj = persist_obj(st);
	if (entry == null) delete obj[key]; else obj[key] = entry;
	let ok = util.ensure_dir(fs.dirname(st.options.cache_file)) && util.write_json(st.options.cache_file, obj);
	if (!ok) st.errors.cache = 'warm-cache publication failed';
	else delete st.errors.cache;
	return ok;
}

function put_cache(st, key, value, stamp, context_key) {
	let entry = { ts: stamp ?? wall_time(), data: value };
	if (context_key != null) entry.wan_key = context_key;
	st.cache[key] = entry;
	persist_entry(st, key, entry);
	return value;
}

function clear_key(st, key) {
	delete st.cache[key];
	return persist_entry(st, key, null);
}

function fresh(st, key, ttl, now) {
	let entry = st.cache[key], stamp = number(entry?.ts, null);
	return entry != null && stamp != null && (ttl == null || (now - stamp >= 0 && now - stamp <= ttl));
}

function local_cached(st, key, ttl, fn) {
	if (fresh(st, key, ttl, wall_time())) return st.cache[key].data;
	return put_cache(st, key, fn());
}

function connect(st) {
	if (st.conn) return st.conn;
	try { st.conn = ubus.connect(st.options.ubus_socket, 1); }
	catch (e) { st.conn = null; }
	return st.conn;
}

function call(st, obj, method, args) {
	let conn = connect(st);
	if (!conn) return null;
	try {
		let result = conn.call(obj, method, args || {});
		let err = ubus.error(true);
		if (err == ubus.STATUS_CONNECTION_FAILED) {
			conn.disconnect(); st.conn = null;
		}
		return type(result) == 'object' || type(result) == 'array' ? result : null;
	} catch (e) { return null; }
}

function objects(st) {
	let conn = connect(st);
	if (!conn) return [];
	try { return conn.list() || []; } catch (e) { return []; }
}

function cursor(st) {
	try {
		// A fresh read-only cursor observes settings changed by rpcd. Fixtures
		// never consult the router's live override or CLI-delta directories.
		return st.options.root_dir != ''
			? uci.cursor(path(st, '/etc/config'), path(st, '/tmp/.uci'), '')
			: uci.cursor();
	} catch (e) { return null; }
}

function settings(st) {
	return local_cached(st, 'settings', 5, function() {
		let c = cursor(st);
		return { multi_core: c?.get('dashboard', 'settings', 'multi_core') != '0',
			vnstat: c?.get('dashboard', 'settings', 'vnstat') != '0' };
	});
}

function cpu(st, enabled, now) {
	let agg = {}, cores = [];
	for (let line in split(read(st, '/proc/stat') || '', '\n')) {
		let row = trim(line);
		// IRQ/softirq lines can contain thousands of counters we never use.
		if (substr(row, 0, 3) != 'cpu') continue;
		let fields = split(row, /[[:space:]]+/), label = fields[0];
		if (label != 'cpu' && (!enabled || !match(label || '', /^cpu[0-9]+$/))) continue;
		let sample = { usr: number(fields[1], 0), nice: number(fields[2], 0),
			sys: number(fields[3], 0), idle: number(fields[4], 0),
			iowait: number(fields[5], 0), irq: number(fields[6], 0),
			softirq: number(fields[7], 0), steal: number(fields[8], 0), ts: now };
		if (label == 'cpu') agg = sample;
		else { sample.id = int(substr(label, 3)); push(cores, sample); }
	}
	return { agg, cores: enabled && length(cores) ? cores : null, multi_core: enabled };
}

function load_average(st) {
	let fields = split(trim(read(st, '/proc/loadavg') || ''), /[[:space:]]+/);
	return [ number(fields[0], 0), number(fields[1], 0), number(fields[2], 0) ];
}

function be_number(raw, offset, cells) {
	if (type(raw) != 'string' || offset < 0 || length(raw) < offset + cells * 4) return null;
	let value = 0;
	for (let i = 0; i < cells * 4; i++) value = value * 256 + ord(raw, offset + i);
	return value;
}

function dt_reg(st, name, address_cells, size_cells) {
	let raw = read(st, name), sizes = [], stride = (address_cells + size_cells) * 4;
	if (!raw || stride <= 0 || address_cells > 4 || size_cells > 4) return sizes;
	for (let offset = 0; offset + stride <= length(raw); offset += stride) {
		let size = be_number(raw, offset + address_cells * 4, size_cells);
		if (size > 0) push(sizes, size);
	}
	return sizes;
}

function memory_hardware(st) {
	return local_cached(st, 'memory_hardware', 300, function() {
		let root = exists(st, '/sys/firmware/devicetree/base/#address-cells')
			? '/sys/firmware/devicetree/base'
			: exists(st, '/proc/device-tree/#address-cells') ? '/proc/device-tree' : null;
		let total = 0, reserved = 0;
		if (root) {
			let ac = be_number(read(st, root + '/#address-cells'), 0, 1) ?? 1;
			let sc = be_number(read(st, root + '/#size-cells'), 0, 1) ?? 1;
			for (let node in list(st, root)) if (match(node, /^memory/))
				for (let size in dt_reg(st, root + '/' + node + '/reg', ac, sc)) total += size;
			if (total == 0) for (let node in [ 'memory', 'memory@0' ])
				for (let size in dt_reg(st, root + '/' + node + '/reg', ac, sc)) total += size;
			let rr = root + '/reserved-memory';
			let ra = be_number(read(st, rr + '/#address-cells'), 0, 1) ?? ac;
			let rs = be_number(read(st, rr + '/#size-cells'), 0, 1) ?? sc;
			for (let node in list(st, rr)) for (let size in dt_reg(st, rr + '/' + node + '/reg', ra, rs)) reserved += size;
		}
		let map_total = 0;
		for (let node in list(st, '/sys/firmware/memmap')) {
			let base = '/sys/firmware/memmap/' + node, typ = lc(text(st, base + '/type') || '');
			if (index([ 'usable', 'conventional memory', 'conventional', 'system ram' ], typ) < 0) continue;
			let start = number(text(st, base + '/start'), null), end = number(text(st, base + '/end'), null);
			if (start != null && end != null && end >= start) map_total += end - start + 1;
		}
		return { physical_total: int(max(total, map_total) / 1024), reserved_total: int(reserved / 1024) };
	});
}

const MEMORY_FIELDS = { MemTotal: true, MemAvailable: true, MemFree: true,
	Buffers: true, Cached: true, SReclaimable: true, Shmem: true,
	CmaTotal: true, CmaFree: true };

function memory(st) {
	let values = {};
	for (let line in split(read(st, '/proc/meminfo') || '', '\n')) {
		let colon = index(line, ':');
		if (colon < 0 || !MEMORY_FIELDS[substr(line, 0, colon)]) continue;
		let m = match(line, /^([^:]+):[[:space:]]*([0-9]+)/);
		if (m) values[m[1]] = number(m[2], 0);
	}
	let total = values.MemTotal || 0, avail = values.MemAvailable;
	// Zero is an authoritative kernel result, not a missing field.
	if (avail == null) avail = max(0, (values.MemFree || 0) + (values.Buffers || 0)
		+ (values.Cached || 0) + (values.SReclaimable || 0) - (values.Shmem || 0));
	let hw = memory_hardware(st), vc = st.cache.memory_extra?.data || {};
	return { total, avail, cma_total: values.CmaTotal || 0, cma_free: values.CmaFree || 0,
		reserved_gpu: number(vc.reserved_gpu, 0), reserved_total: hw.reserved_total,
		physical_total: max(total, hw.physical_total, number(vc.physical_total, 0)) };
}

function temperature_text(st, name) {
	let raw = read(st, name, 129);
	if (raw == null || length(raw) > 128 || index(raw, '\x00') >= 0) return '';
	return lc(trim(replace(raw, /[[:space:]_-]+/g, ' ')));
}

function temperature_input(st, sensor) {
	for (let flag, expected in { fault: 0, enable: 1 }) {
		if (!sensor[flag]) continue;
		let raw = read(st, sensor[flag], 65);
		if (raw == null || length(raw) > 64 || index(raw, '\x00') >= 0 || trim(raw) != '' + expected)
			return null;
	}
	let raw = read(st, sensor.input, 65);
	if (raw == null || length(raw) > 64 || index(raw, '\x00') >= 0) return null;
	raw = trim(raw);
	if (!match(raw, /^[+-]?[0-9]+$/)) return null;
	let value = number(raw, null);
	// A generous plausibility bound rejects uninitialized/overflow sentinels,
	// not merely warm/critical readings. Identified sensors may genuinely be 0.
	return value != null && value >= (sensor.minimum ?? -40000) && value <= 250000 ? value : null;
}

function temperature_wifi_driver(name) {
	return match(name, /^(wifi|wireless|wlan|radio|mt76|mt7915|mt7916|mt7921|mt7922|mt7925|mt7992|mt7996|ath9k|ath10k|ath11k|ath12k|iwlwifi)([[:space:]]|$)/) != null;
}

function temperature_cpu_group(name, label, channel) {
	if (temperature_wifi_driver(name) || match(name, /^(acpitz|nvme|amdgpu|radeon|nouveau|nvidia|pch)([[:space:]]|$)/)) return -1;
	let cpu = index([ 'coretemp', 'k10temp', 'k8temp', 'zenpower' ], name) >= 0 ||
		match(name, /^cpu[0-9]*([[:space:]]thermal)?$/) != null;
	if (cpu) {
		// AMD Tctl may contain a fan-control offset; use real Tdie/CCD/core
		// readings first. k10temp documents temp1=Tctl and temp2=Tdie.
		if (label == 'tctl' || (label == '' && (name == 'zenpower' || (channel == 'temp1' && name == 'k10temp')))) return 2;
		return 0;
	}
	// Board-monitor socket channels are a last resort, not arbitrary system,
	// GPU, drive or ACPI temperatures. Plain "Core"/"Package" needs a CPU driver.
	return label == 'cputin' || match(label, /^cpu([[:space:]]*[0-9]+)?([[:space:]](temp|temperature|socket|package|die))?$/) != null ? 1 : -1;
}

function temperatures(st) {
	return local_cached(st, 'temps', REFRESH.temps, function() {
		let peaks = [ null, null, null ], sum = 0, count = 0;
		function offer(group, sensor) {
			let value = temperature_input(st, sensor);
			if (value != null && (peaks[group] == null || value > peaks[group])) peaks[group] = value;
		}
		for (let node in list(st, '/sys/class/thermal')) {
			if (!match(node, /^thermal_zone[0-9]+$/)) continue;
			let base = '/sys/class/thermal/' + node, kind = temperature_text(st, base + '/type');
			let group = match(kind, /^(cpu[0-9]*([[:space:]]thermal)?|x86[[:space:]]pkg[[:space:]]temp|coretemp|k10temp)$/) ? 0 :
				match(kind, /^soc([[:space:]]thermal)?$/) ? 1 : -1;
			if (group < 0) continue;
			// Zone mode controls thermal management, not validity of a readable
			// temperature. Userspace cooling can leave the kernel policy disabled.
			offer(group, { input: base + '/temp',
				minimum: kind == 'coretemp' || kind == 'x86 pkg temp' ? 0 : null });
		}
		for (let node in list(st, '/sys/class/hwmon')) {
			let base = '/sys/class/hwmon/' + node, name = temperature_text(st, base + '/name'), files = list(st, base);
			if (name == '') continue;
			let wifi = temperature_wifi_driver(name);
			for (let fn in files) {
				if (!match(fn, /^temp[0-9]+_input$/)) continue;
				let channel = substr(fn, 0, length(fn) - 6), prefix = base + '/' + channel;
				// Intel DTS documents a 0..TjMax range; a negative coretemp is not
				// a valid cold reading. Other CPU providers can measure below zero.
				let sensor = { input: base + '/' + fn, minimum: name == 'coretemp' ? 0 : null,
					fault: index(files, channel + '_fault') >= 0 ? prefix + '_fault' : null,
					enable: index(files, channel + '_enable') >= 0 ? prefix + '_enable' : null };
				if (wifi) {
					let value = temperature_input(st, sensor);
					if (value > 0) { sum += value; count++; }
					continue;
				}
				let group = temperature_cpu_group(name, temperature_text(st, prefix + '_label'), channel);
				if (group >= 0) offer(group, sensor);
			}
		}
		let cpu_temp = null;
		for (let peak in peaks) {
			// Unrelated/invalid readings never enter these groups. MAX prevents a
			// low first channel hiding a hotter peer; a qualified zero is valid.
			if (peak != null) { cpu_temp = peak; break; }
		}
		return { cpu: cpu_temp == null ? null : cpu_temp / 1000.0,
			wifi: count > 0 ? sum / (count * 1000.0) : null };
	});
}

function has_wireless(st) {
	if (st.has_wifi != null) return st.has_wifi;
	for (let iface in list(st, '/sys/class/net')) if (exists(st, '/sys/class/net/' + iface + '/phy80211'))
		return st.has_wifi = true;
	return st.has_wifi = exists(st, '/sys/class/ieee80211');
}

function routes(st) {
	let gateways = {}, default_dev = null;
	for (let line in split(read(st, '/proc/net/route') || '', '\n')) {
		let f = split(trim(line), /[[:space:]]+/);
		if (f[1] != '00000000' || !match(f[2] || '', /^[0-9a-fA-F]{8}$/)) continue;
		if (f[2] != '00000000') {
			let hex = f[2], parts = [];
			for (let i = 6; i >= 0; i -= 2) push(parts, int(substr(hex, i, 2), 16));
			gateways[join('.', parts)] = true;
		}
		default_dev ??= safe_iface(f[0]) ? f[0] : null;
	}
	return { gateways, default_dev };
}

function arp(st) {
	let by_mac = {}, by_ip = {};
	for (let line in split(read(st, '/proc/net/arp') || '', '\n')) {
		let f = split(trim(line), /[[:space:]]+/), mac = lc(f[3] || '');
		if (!match(mac, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/) || number(f[2], 0) == 0) continue;
		if (mac == '00:00:00:00:00:00' || match(lc(f[0] || ''), /^fe[89ab]/)) continue;
		by_mac[mac] = f[0]; by_ip[f[0]] = mac;
	}
	return { by_mac, by_ip };
}

function leases(st) {
	let result = {}, now = time();
	for (let line in split(read(st, '/tmp/dhcp.leases') || '', '\n')) {
		let f = split(trim(line), /[[:space:]]+/), mac = lc(f[1] || '');
		if (length(f) < 3 || !match(mac, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/)) continue;
		result[mac] = { mac, ip: f[2], hostname: f[3] && f[3] != '*' ? clean_text(f[3]) : null,
			expires: number(f[0], 0), active: number(f[0], 0) == 0 || number(f[0], 0) > now };
	}
	return result;
}

function native_fdb(st, bridge) {
	let result = {}, ports = {};
	if (!safe_iface(bridge)) return result;
	for (let iface in list(st, '/sys/class/net/' + bridge + '/brif')) {
		let n = numeric(st, '/sys/class/net/' + iface + '/brport/port_no');
		if (n != null) ports[n] = iface;
	}
	// Linux UAPI struct __fdb_entry (if_bridge.h): mac[6], port_no,
	// is_local, ageing_timer_value[4], port_hi, pad, unused[2].
	let raw = read(st, '/sys/class/net/' + bridge + '/brforward', 1048576) || '';
	for (let offset = 0; offset + 16 <= length(raw); offset += 16) {
		if (ord(raw, offset + 7) || (ord(raw, offset) & 1)) continue;
		let iface = ports[ord(raw, offset + 6) + ord(raw, offset + 12) * 256];
		if (!iface) continue;
		let bytes = [];
		for (let i = 0; i < 6; i++) push(bytes, sprintf('%02x', ord(raw, offset + i)));
		let mac = join(':', bytes);
		if (mac == '00:00:00:00:00:00') continue;
		result[iface] ??= {}; result[iface][mac] = true;
	}
	return result;
}

function uplink(st, bridge, fdb) {
	let rt = routes(st), neighbors = arp(st);
	for (let ip, _ in rt.gateways) {
		let mac = neighbors.by_ip[ip];
		if (!mac) continue;
		for (let iface, macs in fdb) if (macs[mac] && exists(st, '/sys/class/net/' + bridge + '/brif/' + iface)) return iface;
	}
	return null;
}

function interface_dump(st) {
	let dump = call(st, 'network.interface', 'dump', {});
	if (type(dump?.interface) != 'array') dump = call(st, 'network', 'interface_dump', {});
	return type(dump?.interface) == 'array' ? dump.interface : [];
}

function wan_status(st) {
	// Read status on every sample: addresses, carrier and uptime must progress
	// while HTTP, ping, iwinfo or vnStat workers are still running.
	let status = call(st, 'network.interface.wan', 'status', {}), logical = 'wan';
	let ifaces = null;
	if (!status) {
		ifaces = interface_dump(st);
		for (let entry in ifaces) {
			let name = entry.interface, proto = lc(entry.proto || '');
			if (type(name) != 'string' || match(lc(name), /^(loopback$|lan|br|wg)/)) continue;
			if (WAN_PROTOS[proto] && (entry.l3_device || entry.device)) { status = entry; logical = name; break; }
		}
		if (!status) {
			let objs = objects(st), candidates = [];
			for (let obj in objs) {
				let m = match(obj, /^network\.interface\.(.+)$/);
				if (!m) continue;
				let entry = call(st, obj, 'status', {});
				if (!entry) continue;
				entry.interface = m[1]; push(candidates, entry);
				if (!match(lc(m[1]), /^(loopback$|lan|br|wg)/) && WAN_PROTOS[lc(entry.proto || '')]
					&& (entry.l3_device || entry.device)) { status = entry; logical = m[1]; break; }
			}
			ifaces = length(ifaces) ? ifaces : candidates;
		}
		if (!status) {
			let route_dev = routes(st).default_dev;
			for (let entry in ifaces || []) if (route_dev && (entry.device == route_dev || entry.l3_device == route_dev)) {
				status = entry; logical = entry.interface; break;
			}
		}
	}
	status ||= {};
	let l3 = safe_iface(status.l3_device) ? status.l3_device : safe_iface(status.device) ? status.device : '';
	let physical = safe_iface(status.device) ? status.device : l3, bridge = null;
	if (physical && exists(st, '/sys/class/net/' + physical + '/brport')) {
		let link = fs.readlink(path(st, '/sys/class/net/' + physical + '/brport/bridge'));
		bridge = link ? fs.basename(link) : null;
	} else if (physical && exists(st, '/sys/class/net/' + physical + '/bridge')) bridge = physical;
	if (bridge && safe_iface(bridge)) physical = uplink(st, bridge, native_fdb(st, bridge))
		|| st.cache.clients?.data?.uplinks?.[bridge] || bridge;
	let proto = lc(status.proto || ''), v4 = [], v6 = [];
	if (status.up == true) {
		for (let item in status['ipv4-address'] || []) if (type(item.address) == 'string' && item.address != '') push(v4, item.address);
		for (let item in status['ipv6-address'] || []) if (type(item.address) == 'string' && item.address != '') push(v6, item.address);
	}
	return { logical: status.interface || logical, l3_device: l3, device: safe_iface(status.device) ? status.device : l3,
		physical, wan_status: status.up == true ? 'up' : 'down', wan_uptime: status.up == true ? number(status.uptime, 0) : 0,
		wan_type: proto == 'dhcpv6' ? 'dhcp' : proto || 'unknown', ipv4: v4, ipv6: v6 };
}

function network_counters(st, iface) {
	if (!safe_iface(iface)) return { rx: 'N/A', tx: 'N/A' };
	let dev = call(st, 'network.device', 'status', { name: iface }), rx, tx;
	let bridge = dev?.type == 'bridge' || exists(st, '/sys/class/net/' + iface + '/bridge');
	if (type(dev?.statistics) == 'object') {
		rx = dev.statistics.rx_bytes ?? 'N/A'; tx = dev.statistics.tx_bytes ?? 'N/A';
	} else {
		rx = numeric(st, '/sys/class/net/' + iface + '/statistics/rx_bytes') ?? 'N/A';
		tx = numeric(st, '/sys/class/net/' + iface + '/statistics/tx_bytes') ?? 'N/A';
	}
	return bridge ? { rx: tx, tx: rx } : { rx, tx };
}

function package_info(st) {
	let packages = {};
	for (let spec in [ { file: '/lib/apk/db/installed', name: 'P:', version: 'V:' },
		{ file: '/usr/lib/opkg/status', name: 'Package: ', version: 'Version: ' } ]) {
		let name = null;
		for (let line in split(read(st, spec.file, 4194304) || '', '\n')) {
			if (line == '') { name = null; continue; }
			if (substr(line, 0, length(spec.name)) == spec.name) {
				name = substr(line, length(spec.name)); packages[name] ??= {};
			} else if (name && substr(line, 0, length(spec.version)) == spec.version)
				packages[name].version = clean_text(substr(line, length(spec.version)));
		}
	}
	return packages;
}

function os_info(st) {
	return local_cached(st, 'os', REFRESH.os, function() {
		let release = {}, packages = package_info(st), board = st.board || {};
		for (let line in split(read(st, '/etc/openwrt_release') || '', '\n')) {
			let m = match(line, /^([A-Z_]+)=(.*)$/);
			if (!m) continue;
			let value = trim(m[2]), quote = substr(value, 0, 1);
			if ((quote == "'" || quote == '"') && length(value) >= 2 && substr(value, -1) == quote)
				value = substr(value, 1, length(value) - 2);
			release[m[1]] = clean_text(value);
		}
		let r = type(board.release) == 'object' ? board.release : {};
		return { distribution: r.distribution || release.DISTRIB_ID || null,
			version: r.version || release.DISTRIB_RELEASE || null,
			revision: r.revision || release.DISTRIB_REVISION || null,
			target: r.target || release.DISTRIB_TARGET || null,
			description: r.description || release.DISTRIB_DESCRIPTION || null,
			kernel: board.kernel || text(st, '/proc/sys/kernel/osrelease'),
			hostname: board.hostname || text(st, '/proc/sys/kernel/hostname'),
			system: board.system || null, rootfs_type: board.rootfs_type || null,
			package_version: packages['luci-app-dashboard']?.version || null };
	});
}

function device_info(st) {
	let saved = model_name(st.cache.device?.data?.model);
	if (saved) return { model: saved };
	let board = call(st, 'system', 'board', {}), bm = null, model = model_name(board?.model);
	if (board) st.board = board;
	model ||= model_name(read(st, '/tmp/sysinfo/model'));
	if (!model) {
		let obj = parse_json(read(st, '/etc/board.json'));
		bm = type(obj?.model) == 'object' ? obj.model : null;
		model = model_name(bm?.name);
	}
	model ||= model_name(read(st, '/proc/device-tree/model'));
	model ||= model_name(read(st, '/sys/firmware/devicetree/base/model'));
	if (!model) {
		let product = model_name(read(st, '/sys/devices/virtual/dmi/id/product_name'));
		if (product) {
			let vendor = model_name(read(st, '/sys/devices/virtual/dmi/id/sys_vendor'));
			model = vendor && index(lc(product), lc(vendor)) < 0 ? vendor + ' ' + product : product;
		}
	}
	if (!model) model = model_name(call(st, 'system', 'info', {})?.model);
	model ||= model_name(board?.board_name) || model_name(bm?.id) || model_name(read(st, '/tmp/sysinfo/board_name'));
	if (model) put_cache(st, 'device', { model });
	else if (st.cache.device || persist_obj(st).device != null) clear_key(st, 'device');
	return { model: model || 'Unknown' };
}

function client_monitor(st) {
	return local_cached(st, 'client_monitor', REFRESH.client_monitor, function() {
		let installed = 'luci-app-client-monitor' in package_info(st), available = false, enabled = false;
		if (!installed) for (let name in CM_FILES) if (exists(st, name)) { installed = true; break; }
		if (installed) {
			for (let name in CM_PAGE_FILES) if (exists(st, name)) { available = true; break; }
			for (let name in list(st, '/etc/rc.d')) if (match(name, /^S[0-9]+client_monitor$/)) { enabled = true; break; }
		}
		return { installed, available, enabled };
	});
}

function command(st, name, candidates) {
	let override = st.options.command_paths?.[name];
	if (override != null) {
		if (!absolute_path(override)) die('Invalid command override');
		return fs.access(override, 'x') ? override : null;
	}
	for (let name in candidates) if (fs.access(name, 'x')) return name;
	return null;
}

function capture(st, argv, timeout_ms, limit) {
	// Only perform_job() calls this; spawning failures never redirect work into
	// collect(). The shared utility captures an anonymous native descriptor.
	if (type(argv) != 'array' || !length(argv) || !absolute_path(argv[0])) die('Invalid command');
	for (let arg in argv) if (type(arg) != 'string' || index(arg, '\x00') >= 0) die('Invalid command argument');
	let result = util.exec(argv, timeout_ms, limit);
	return { code: result.code, output: result.stdout || '' };
}

function network_job(st) {
	let fetch = command(st, 'fetch', [ '/bin/uclient-fetch', '/usr/bin/uclient-fetch' ]);
	if (!fetch) die('uclient-fetch unavailable');
	let result = { public_ipv4: '-', public_ipv6: '-', isp_name: '-', isp_asn: '' };
	let argv = [ fetch, '-4', '-q', '-T', '8', '-O', '-', '--no-check-certificate' ];
	let res = capture(st, [ ...argv, 'https://ifconfig.co/json' ], 8500, 65536);
	let obj = res.code == 0 ? parse_json(res.output) : null;
	if (type(obj) == 'object') {
		result.public_ipv4 = clean_text(obj.ip) || '-';
		// ifconfig.co has returned both numeric and AS-prefixed string ASNs.
		// Keep that serialized ABI instead of coercing real numeric values.
		result.isp_asn = type(obj.asn) == 'int' || type(obj.asn) == 'double' ? obj.asn : clean_text(obj.asn) || '';
		result.isp_name = clean_text(obj.asn_org) || '-';
	}
	if (result.public_ipv4 == '-') {
		res = capture(st, [ ...argv, 'https://api.ipify.org?format=json' ], 8500, 65536);
		obj = res.code == 0 ? parse_json(res.output) : null;
		if (type(obj) == 'object') result.public_ipv4 = clean_text(obj.ip) || '-';
	}
	if (result.isp_name == '-' || result.isp_asn == '') {
		res = capture(st, [ ...argv, 'https://ipinfo.io/json' ], 8500, 65536);
		obj = res.code == 0 ? parse_json(res.output) : null;
		let org = clean_text(obj?.org), m = org ? match(org, /^([^[:space:]]+)[[:space:]]+(.+)$/) : null;
		if (m) { result.isp_asn = m[1]; result.isp_name = m[2]; }
	}
	res = capture(st, [ fetch, '-6', '-q', '-T', '8', '-O', '-', '--no-check-certificate', 'https://api64.ipify.org' ], 8500, 65536);
	let ip6 = res.code == 0 ? clean_text(res.output) : null;
	if (ip6 && match(ip6, /^[0-9a-fA-F:]+$/) && index(ip6, ':') >= 0) result.public_ipv6 = ip6;
	return result;
}

function bridge_fdb(st, bridge) {
	let result = native_fdb(st, bridge);
	let bridgecmd = command(st, 'bridge', [ '/usr/sbin/bridge', '/sbin/bridge' ]);
	if (!bridgecmd || !safe_iface(bridge)) return result;
	let res = capture(st, [ bridgecmd, 'fdb', 'show', 'br', bridge ], 1500, 1048576);
	if (res.code != 0) return result;
	for (let line in split(res.output, '\n')) {
		if (match(line, /(^|[[:space:]])(permanent|self)([[:space:]]|$)/)) continue;
		let m = match(line, /^([0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5})[[:space:]]+dev[[:space:]]+([^[:space:]]+)/);
		if (!m || !safe_iface(m[3]) || (int(substr(m[1], 0, 2), 16) & 1)) continue;
		result[m[3]] ??= {}; result[m[3]][lc(m[1])] = true;
	}
	return result;
}

function oui_database(st) {
	let map = {};
	for (let name in [ '/usr/share/hwdata/oui.txt', '/usr/share/ieee-data/oui.txt',
		'/usr/share/misc/oui.txt', '/usr/share/arp-scan/ieee-oui.txt' ]) {
		let raw = read(st, name, 8388608);
		if (!raw) continue;
		for (let line in split(raw, '\n')) {
			let m = match(line, /^[[:space:]]*([0-9A-Fa-f]{2})[-:]?([0-9A-Fa-f]{2})[-:]?([0-9A-Fa-f]{2})[[:space:]]+(\(hex\)|\(base 16\))?[[:space:]]*(.+)$/);
			if (m) map[uc(m[1] + m[2] + m[3])] = clean_text(m[5]);
		}
		break;
	}
	return map;
}

function clients_job(st, args) {
	let aps = [], stations = [], total_wifi = 0, wifi_seen = {}, iw_cache = {};
	let neighbors = arp(st), dhcp = leases(st), vendors = {}, saved = args.vendors || {}, oui = oui_database(st);
	function enrich(mac, item) {
		mac = lc(mac || '');
		if (!match(mac, /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/)) return null;
		let prefix = uc(replace(substr(mac, 0, 8), /:/g, ''));
		let vendor = clean_text(saved[mac]) || clean_text(saved[prefix]) || oui[prefix] || null;
		// Local/randomized MACs must not be assigned an unrelated global OUI.
		if ((int(substr(mac, 0, 2), 16) & 2) && !saved[mac]) vendor = null;
		if (vendor) vendors[prefix] = vendor;
		let row = { mac, ip: neighbors.by_mac[mac] || dhcp[mac]?.ip || null,
			hostname: dhcp[mac]?.hostname || null, vendor };
		for (let key in [ 'signal', 'noise', 'inactive', 'connected', 'authorized', 'assoc', 'auth', 'rx', 'tx' ])
			if (item?.[key] != null) row[key] = item[key];
		return row;
	}
	function iw_info(iface) {
		if (!(iface in iw_cache)) iw_cache[iface] = call(st, 'iwinfo', 'info', { device: iface }) || {};
		return iw_cache[iface];
	}
	function band(freq) {
		return freq >= 2400 && freq < 2500 ? '2.4_Ghz' : freq >= 5000 && freq < 6000 ? '5_Ghz' : freq >= 6000 ? '6_Ghz' : 'unknown';
	}
	for (let obj in objects(st)) {
		let m = match(obj, /^hostapd\.(.+)$/);
		if (!m || !safe_iface(m[1])) continue;
		let iface = m[1], status = call(st, obj, 'get_status', {});
		if (!status || type(status.ssid) != 'string' || status.freq == null) continue;
		let res = call(st, obj, 'get_clients', {}), clients = [], info = iw_info(iface), freq = number(status.freq, 0);
		if (type(res?.clients) == 'object') for (let mac, item in res.clients) {
			let row = enrich(mac, item);
			if (row) push(clients, row);
		}
		let count = type(res?.clients) == 'object' ? length(keys(res.clients)) : 0;
		let quality = number(info.quality_max, 0) > 0 ? int(number(info.quality, 0) / (info.quality_max * 1.0) * 100) : null;
		push(aps, { iface, essid: status.ssid, freq, band: band(freq), count, quality,
			channel: status.channel ?? info.channel ?? null, mode: 'Master',
			encryption: info.encryption ?? null, bssid: status.bssid || info.bssid || null, clients });
		total_wifi += count; wifi_seen[iface] = true;
	}
	let devices = call(st, 'iwinfo', 'devices', {})?.devices || [];
	for (let iface in devices) {
		if (!safe_iface(iface) || wifi_seen[iface]) continue;
		let info = iw_info(iface), mode = clean_text(info.mode);
		if (!mode) continue;
		let freq = number(info.frequency, 0), assoc = call(st, 'iwinfo', 'assoclist', { device: iface }), clients = [];
		for (let item in assoc?.results || []) { let row = enrich(item.mac, item); if (row) push(clients, row); }
		let row = { iface, essid: info.ssid || '', freq, band: band(freq), mode, count: length(clients),
			quality: number(info.quality_max, 0) > 0 ? int(number(info.quality, 0) / (info.quality_max * 1.0) * 100) : null,
			channel: info.channel ?? null, encryption: info.encryption ?? null, bssid: info.bssid || null, clients };
		if (lc(mode) == 'master' || lc(mode) == 'ap') { push(aps, row); total_wifi += row.count; }
		else push(stations, row);
	}
	let bridge = safe_iface(args.lan_bridge) ? args.lan_bridge : 'br-lan', fdb = bridge_fdb(st, bridge), rt = routes(st);
	let ports = [], total = 0, total_physical = 0;
	for (let iface in list(st, '/sys/class/net/' + bridge + '/brif')) {
		if (!safe_iface(iface) || exists(st, '/sys/class/net/' + iface + '/wireless')
			|| exists(st, '/sys/class/net/' + iface + '/phy80211') || match(iface, /^(wl|wlan)/)) continue;
		total_physical++;
		let carrier = text(st, '/sys/class/net/' + iface + '/carrier'), oper = text(st, '/sys/class/net/' + iface + '/operstate');
		let active = carrier == '1' || match(oper || '', /^up/) != null, speed = numeric(st, '/sys/class/net/' + iface + '/speed');
		if (active) total++;
		let macs = keys(fdb[iface] || {}), first_mac = macs[0], port_ip = neighbors.by_mac[first_mac] || dhcp[first_mac]?.ip || '';
		let is_bridge = length(macs) > 1 || (port_ip != '' && rt.gateways[port_ip] == true)
			|| (first_mac != null && port_ip == '' && length(macs) >= 1);
		let port_clients = [];
		for (let mac in macs) { let row = enrich(mac, {}); if (row) push(port_clients, row); }
		push(ports, { name: iface, active, speed: speed > 0 ? speed : null,
			mac_count: is_bridge && length(macs) > 1 ? length(macs) - 1 : 0,
			ap_label: is_bridge ? 'Bridge' : null, clients: port_clients });
	}
	sort(ports, (a, b) => a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
	let wired = [], all = {};
	for (let mac, lease in dhcp) all[mac] = enrich(mac, {});
	for (let mac, ip in neighbors.by_mac) all[mac] ??= enrich(mac, {});
	for (let mac, row in all) if (row) push(wired, row);
	let uplinks = {}, port = uplink(st, bridge, fdb);
	if (port) uplinks[bridge] = port;
	return { wifi: { total: total_wifi, aps, stations }, lan: { total, total_physical, ports },
		clients: { leases: values(dhcp), neighbors: wired }, vendors, uplinks };
}

function fmt_bytes(value) {
	let n = number(value, 0);
	for (let item in [ [ 1099511627776, 'TB' ], [ 1073741824, 'GB' ], [ 1048576, 'MB' ], [ 1024, 'KB' ] ])
		if (n >= item[0]) return sprintf('%.2f %s', n / (item[0] * 1.0), item[1]);
	return sprintf('%d B', int(n));
}

function normalize_units(value) {
	if (type(value) != 'string') return value;
	value = replace(value, /[kK]i[bB]/g, 'KB'); value = replace(value, /[mM]i[bB]/g, 'MB');
	value = replace(value, /[gG]i[bB]/g, 'GB'); value = replace(value, /[tT]i[bB]/g, 'TB');
	return replace(value, /([0-9][0-9.]*)[[:space:]]*([KMGT]?B)/g, '$1 $2');
}

function current_usage(entries, monthly, use_id, date) {
	if (type(entries) != 'array' || !length(entries)) return null;
	if (use_id) { for (let e in entries) if (e.id == 1) return e; return null; }
	for (let i = length(entries) - 1; i >= 0; i--) {
		let e = entries[i];
		if (e?.date?.year == date.year && e?.date?.month == date.mon && (monthly || e?.date?.day == date.mday)) return e;
	}
	return entries[length(entries) - 1];
}

function usage_bytes(value) { return number(type(value) == 'object' ? value.bytes : value, 0); }

function iface_labels(st) {
	let labels = {};
	for (let entry in interface_dump(st)) {
		let logical = entry.interface;
		if (type(logical) != 'string' || logical == '' || logical == 'loopback') continue;
		for (let dev in [ entry.device, entry.l3_device ]) if (safe_iface(dev) && !labels[dev]) labels[dev] = uc(logical) + ' · ' + dev;
	}
	return labels;
}

function vnstat_unlocked_job(st, args) {
	let binary = command(st, 'vnstat', [ '/usr/bin/vnstat', '/bin/vnstat' ]);
	if (!binary) die('vnstat unavailable');
	let result = { ifaces: [], data: {} }, preferred = args.preferred_iface || '', labels = iface_labels(st);
	if (preferred != '' && !safe_iface(preferred)) die('Invalid vnstat interface');
	// Only the latest daily/monthly records are consumed. Bound every period
	// in one query instead of exporting years of unused five-minute history.
	let res = capture(st, [ binary, '--json', 'a', '1' ], 4000, 2097152);
	// Older vnStat CLIs do not accept the optional mode/limit arguments.
	if (res.code != 0) res = capture(st, [ binary, '--json' ], 4000, 2097152);
	let parsed = res.code == 0 ? parse_json(res.output) : null;
	if (type(parsed?.interfaces) == 'array') {
		// A completed empty v2 database is ready, not a reason to call v1 flags.
		let ordered = [], seen = {}, date = localtime(), use_id = sprintf('%s', parsed.jsonversion ?? '2') == '1';
		for (let entry in parsed.interfaces) if (entry.name == preferred) { push(ordered, entry); seen[preferred] = true; break; }
		for (let entry in parsed.interfaces) if (safe_iface(entry.name) && !seen[entry.name]) { push(ordered, entry); seen[entry.name] = true; }
		for (let entry in ordered) {
			let name = entry.name;
			if (!safe_iface(name)) continue;
			let tr = entry.traffic || {}, day = current_usage(tr.day || tr.days, false, use_id, date),
				month = current_usage(tr.month || tr.months, true, use_id, date);
			let drx = usage_bytes(day?.rx), dtx = usage_bytes(day?.tx), mrx = usage_bytes(month?.rx), mtx = usage_bytes(month?.tx);
			push(result.ifaces, { name, label: labels[name] || name });
			result.data[name] = { daily: { rx: fmt_bytes(drx), tx: fmt_bytes(dtx), total: fmt_bytes(drx + dtx) },
				monthly: { rx: fmt_bytes(mrx), tx: fmt_bytes(mtx), total: fmt_bytes(mrx + mtx) } };
		}
		return result;
	}
	let candidates = [], seen = {};
	if (preferred != '') {
		res = capture(st, [ binary, '--oneline', '-i', preferred ], 2000, 65536);
		if (res.code == 0 && res.output != '' && !match(res.output, /^Error/)) { push(candidates, preferred); seen[preferred] = true; }
	}
	res = capture(st, [ binary, '--dbiflist' ], 2000, 65536);
	if (res.code == 0) for (let iface in split(trim(res.output), /[[:space:]]+/)) if (safe_iface(iface) && !seen[iface]) {
		push(candidates, iface); seen[iface] = true;
		if (length(candidates) >= 64) break;
	}
	if (!length(candidates) && res.code != 0) die('vnstat query failed');
	for (let iface in candidates) {
		res = capture(st, [ binary, '--oneline', '-i', iface ], 1000, 65536);
		let daily = { rx: 'N/A', tx: 'N/A', total: 'N/A' }, monthly = { rx: 'N/A', tx: 'N/A', total: 'N/A' };
		if (res.code == 0 && res.output != '' && !match(res.output, /^Error/)) {
			// Empty columns still occupy a position in this fixed-field format.
			let parts = split(trim(res.output), ';');
			if (length(parts) >= 6) daily = { rx: normalize_units(parts[3]), tx: normalize_units(parts[4]), total: normalize_units(parts[5]) };
			if (length(parts) >= 10) monthly = { rx: normalize_units(parts[7]), tx: normalize_units(parts[8]), total: normalize_units(parts[9]) };
		}
		push(result.ifaces, { name: iface, label: labels[iface] || iface }); result.data[iface] = { daily, monthly };
	}
	return result;
}

function vnstat_job(st, args) {
	let runtime = st.options.runtime_dir, path = runtime + '/.native-vnstat.lock';
	if (!util.ensure_dir(runtime) || (fs.lstat(path) && !util.owned_file(path))) die('vnStat guard unavailable');
	let lock = fs.open(path, 'ae', 0600);
	if (!lock || !lock.lock('sn')) { if (lock) lock.close(); die('vnStat file operation in progress'); }
	let result;
	try { result = vnstat_unlocked_job(st, args); }
	catch (e) { lock.close(); die(e); }
	lock.close();
	return result;
}

function memory_job(st) {
	let binary = command(st, 'vcgencmd', [ '/usr/bin/vcgencmd', '/bin/vcgencmd', '/opt/vc/bin/vcgencmd' ]);
	if (!binary) return { physical_total: 0, reserved_gpu: 0 };
	let total = capture(st, [ binary, 'get_config', 'total_mem' ], 2000, 65536);
	let gpu = capture(st, [ binary, 'get_mem', 'gpu' ], 2000, 65536);
	let t = match(total.output, /total_mem=([0-9]+)/) || match(trim(total.output), /^([0-9]+)$/);
	let g = match(gpu.output, /gpu=([0-9]+)[[:space:]]*([kKmMgGtT]?)/), factor = 1;
	if (g) factor = { t: 1073741824, g: 1048576, m: 1024, k: 1 }[lc(g[2])] || 1;
	return { physical_total: total.code == 0 && t ? number(t[1], 0) * 1024 : 0,
		reserved_gpu: gpu.code == 0 && g ? number(g[1], 0) * factor : 0 };
}

function valid_result(key, value) {
	if (type(value) != 'object') return false;
	if (key == 'ping') return value.status == 'online' || value.status == 'offline';
	if (key == 'network') return type(value.public_ipv4) == 'string' && type(value.public_ipv6) == 'string';
	if (key == 'clients') return type(value.wifi) == 'object' && type(value.lan) == 'object';
	if (key == 'vnstat_all') return type(value.ifaces) == 'array' && (type(value.data) == 'object' || type(value.data) == 'array');
	if (key == 'memory_extra') return number(value.physical_total, null) != null;
	return false;
}

function cancel_jobs(st) {
	let ok = true;
	try { workers.cancel_all(st); } catch (e) { st.errors.workers = sprintf('%s', e); ok = false; }
	st.jobs = {};
	return ok;
}

function harvest(st) {
	for (let key in keys(st.jobs)) {
		let job = st.jobs[key], result = null;
		try { result = workers.poll(st, key); } catch (e) { result = { ok: false, error: sprintf('%s', e) }; }
		if (result == null) continue;
		delete st.jobs[key];
		if (!result.ok || !valid_result(key, result.value)) {
			st.errors[key] = result.error || 'invalid worker result'; st.retry[key] = wall_time() + 2;
			continue;
		}
		delete st.errors[key]; delete st.retry[key];
		if ((key == 'ping' || key == 'network') && job.wan_key != st.wan_key) continue;
		if (key == 'network' && result.value.public_ipv4 == '-') {
			// Keep a last-good lookup on transient HTTP failure, but retry soon.
			st.retry[key] = wall_time() + 2; continue;
		}
		put_cache(st, key, result.value, job.started, job.wan_key);
		if (key == 'clients' && type(result.value.vendors) == 'object') {
			let merged = { ...(st.cache.vendors?.data || {}), ...result.value.vendors };
			if (length(keys(result.value.vendors))) put_cache(st, 'vendors', merged);
		}
	}
}

function start_job(st, key, args) {
	if (st.closed || st.jobs[key] || st.retry[key] > wall_time()) return false;
	let launched = false;
	let payload = { ...args, kind: key, root_dir: st.options.root_dir,
		runtime_dir: st.options.runtime_dir, ubus_socket: st.options.ubus_socket,
		command_paths: st.options.command_paths };
	try { launched = workers.request(st, key, payload, DEADLINE[key]) == true; }
	catch (e) { st.errors[key] = sprintf('%s', e); }
	if (launched) st.jobs[key] = { started: wall_time(), wan_key: key == 'ping' || key == 'network' ? st.wan_key : null };
	else { st.retry[key] = wall_time() + 2; st.errors[key] ||= 'worker launch failed'; }
	return launched;
}

function async_refresh(st, key, ttl, args) {
	if (!fresh(st, key, ttl, wall_time())) start_job(st, key, args || {});
	return st.cache[key]?.data;
}

function clear_device(st) {
	st.board = null;
	return clear_key(st, 'device');
}

function force(st) {
	let ok = cancel_jobs(st);
	st.cache = {}; st.retry = {}; st.has_wifi = null; st.board = null;
	st.wan_key = null; st.last_net_status = null;
	if (fs.lstat(st.options.cache_file) && fs.unlink(st.options.cache_file) != true) ok = false;
	return ok;
}

function signals(st) {
	let full = st.options.runtime_dir + '/.force_refresh', model = st.options.runtime_dir + '/.device_refresh';
	if (fs.stat(full)) { if (force(st)) fs.unlink(full); }
	if (fs.stat(model)) { if (clear_device(st)) fs.unlink(model); }
}

function new_state(input) {
	let st = { options: options(input), cache: {}, jobs: {}, retry: {}, errors: {},
		conn: null, closed: false, has_wifi: null, board: null, wan_key: null, last_net_status: null };
	let obj = persist_obj(st), now = wall_time();
	for (let key, entry in obj) {
		if (!(key in PERSIST_TTL) || type(entry) != 'object' || !('data' in entry) || number(entry.ts, null) == null) continue;
		if (key == 'device' && !model_name(entry.data?.model)) continue;
		let ttl = PERSIST_TTL[key];
		if (ttl == null || (now - entry.ts >= 0 && now - entry.ts <= ttl)) st.cache[key] = entry;
	}
	signals(st);
	return st;
}

function perform_job(kind, args) {
	if (type(args) != 'object') args = {};
	let st = { options: options(args), conn: null }, result;
	try {
		if (kind == 'ping') result = reachability.perform(st.options);
		else if (kind == 'network') result = network_job(st);
		else if (kind == 'clients') result = clients_job(st, args);
		else if (kind == 'vnstat_all' || kind == 'vnstat') result = vnstat_job(st, args);
		else if (kind == 'memory_extra') result = memory_job(st);
		else die('Unknown collector job: ' + kind);
	} catch (e) {
		if (st.conn) st.conn.disconnect();
		die(e);
	}
	if (st.conn) st.conn.disconnect();
	return result;
}

function collect(st) {
	if (st.closed) return { error: 'collector closed' };
	signals(st);
	let now = time(), wan = wan_status(st);
	let key = sprintf('%J', [ wan.logical, wan.l3_device, wan.device ]);
	if (st.wan_key == null && st.cache.network?.wan_key != null && st.cache.network.wan_key != key)
		clear_key(st, 'network');
	if (st.wan_key != null && st.wan_key != key) {
		cancel_jobs(st); delete st.cache.ping; clear_key(st, 'network'); st.last_net_status = null; st.retry = {};
	}
	st.wan_key = key;
	harvest(st);
	let ping = async_refresh(st, 'ping', REFRESH.ping, { wan_iface: wan.l3_device });
	let pending = !valid_result('ping', ping), status = pending ? 'offline' : ping.status;
	let ni = { public_ipv4: '-', public_ipv6: '-', isp_name: '-', isp_asn: '' };
	if (pending) ni = st.cache.network?.data || ni;
	else {
		if (st.last_net_status != null && st.last_net_status != status) {
			cancel_jobs(st); clear_key(st, 'network'); delete st.retry.network;
		}
		if (status == 'offline') {
			if (st.cache.network || persist_obj(st).network != null) clear_key(st, 'network');
			if (st.jobs.network) cancel_jobs(st);
		} else ni = async_refresh(st, 'network', REFRESH.network, {}) || ni;
		st.last_net_status = status;
	}
	let conf = settings(st), stats = cpu(st, conf.multi_core, now), mem = memory(st), temps = temperatures(st);
	let cm = async_refresh(st, 'clients', REFRESH.clients, { lan_bridge: st.options.lan_bridge || 'br-lan', vendors: st.cache.vendors?.data || {} });
	// Cold-start placeholders are not a completed, genuinely empty client scan.
	cm ||= { wifi: { pending: true, total: 0, aps: [], stations: [] }, lan: { pending: true, total: 0, total_physical: 0, ports: [] },
		clients: { leases: [], neighbors: [] } };
	let vc = command(st, 'vcgencmd', [ '/usr/bin/vcgencmd', '/bin/vcgencmd', '/opt/vc/bin/vcgencmd' ]);
	if (vc) async_refresh(st, 'memory_extra', REFRESH.memory_extra, {});
	let vnstat;
	if (!conf.vnstat) vnstat = { disabled: true, pending: false };
	else {
		let installed = local_cached(st, 'vnstat_bin', REFRESH.vnstat_bin, function() {
			return exists(st, '/usr/bin/vnstat') || exists(st, '/usr/bin/vnstatd');
		});
		let usage = installed ? async_refresh(st, 'vnstat_all', REFRESH.vnstat_all, { preferred_iface: wan.physical }) : null;
		vnstat = { installed, pending: installed && !valid_result('vnstat_all', usage),
			ifaces: usage?.ifaces || [],
			data: type(usage?.data) == 'object' && !length(keys(usage.data)) ? [] : usage?.data || [] };
	}
	let device = device_info(st), os = os_info(st), counters = network_counters(st, wan.physical);
	let sys_uptime = number(match(text(st, '/proc/uptime') || '', /^([0-9.]+)/)?.[1], null);
	if (sys_uptime == null) sys_uptime = number(call(st, 'system', 'info', {})?.uptime, 0);
	let network = { status, pending, public_ipv4: ni.public_ipv4, public_ipv6: ni.public_ipv6,
		isp_name: ni.isp_name, isp_asn: ni.isp_asn, wan_type: wan.wan_type, wan_status: wan.wan_status,
		wan_uptime_seconds: wan.wan_uptime, wan_iface: wan.logical, wan_l3_device: wan.l3_device,
		wan_device: wan.device, wan_ipv4: wan.ipv4, wan_ipv6: wan.ipv6 };
	if (!pending && ping.rtt_ms != null) network.ping_rtt_ms = ping.rtt_ms;
	// A public address directly assigned by netifd is useful immediately. Private
	// WAN addresses are exposed separately, never labelled a confirmed public IP.
	if ((pending || status == 'online') && network.public_ipv4 == '-') for (let addr in wan.ipv4) {
		let parts = split(addr, '.'), a = number(parts[0], 0), b = number(parts[1], 0);
		if (length(parts) == 4 && a > 0 && a < 224 && a != 10 && a != 127
			&& !(a == 172 && b >= 16 && b <= 31) && !(a == 192 && b == 168)
			&& !(a == 169 && b == 254) && !(a == 100 && b >= 64 && b <= 127)) { network.public_ipv4 = addr; break; }
	}
	if ((pending || status == 'online') && network.public_ipv6 == '-') for (let addr in wan.ipv6) if (!match(lc(addr), /^(fe[89ab]|f[cd]|::)/)) {
		network.public_ipv6 = addr; break;
	}
	for (let spec in [ { file: 'wan_down_time', key: 'wan_downtime_seconds' }, { file: 'internet_down_time', key: 'downtime_seconds' } ]) {
		let started = number(fs.readfile(st.options.runtime_dir + '/' + spec.file, 64), null);
		if (started > 0 && now > started) network[spec.key] = now - started;
	}
	let out = { ts: wall_time(), cpu: stats.agg, cpu_multi_core: stats.multi_core,
		cpu_temp: temps.cpu, cpu_temp_valid: temps.cpu != null,
		wifi_temp: temps.wifi, has_wifi: has_wireless(st), mem,
		wifi: cm.wifi, lan: cm.lan, clients: cm.clients, vnstat, device,
		client_monitor: client_monitor(st), network, system_uptime_seconds: int(sys_uptime),
		net: { iface: wan.l3_device, rx: counters.rx, tx: counters.tx }, tmpfs_ok: true,
		load: load_average(st), os, package_version: os.package_version };
	if (stats.cores) out.cpu_cores = stats.cores;
	return out;
}

function force_refresh(st) { return force(st); }
function clear_device_cache(st) { return clear_device(st); }
function close(st) {
	let ok = cancel_jobs(st);
	if (st.conn) { try { st.conn.disconnect(); } catch (e) { ok = false; } st.conn = null; }
	st.closed = true;
	return ok;
}

// Read-only WAN view shared with the outage monitor. It neither loads nor
// publishes the collector master cache and uses exactly wan_status discovery.
function read_wan_status(input) {
	let st = { options: options(input), cache: {}, conn: null }, result;
	try { result = wan_status(st); }
	catch (e) { if (st.conn) st.conn.disconnect(); die(e); }
	if (st.conn) st.conn.disconnect();
	return result;
}

export { new_state, collect, force_refresh, clear_device_cache, close, perform_job, read_wan_status };
