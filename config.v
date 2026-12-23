module main

import mahdirir.fluxdl.config
import mahdirir.fluxdl.util
import os

// Settings are the user-tunable defaults, read from ~/.fluxdm/config.conf in
// fluxdl's own aria2-style key=value format:
//
//     dir=D:/Downloads
//     max-concurrent=3
//     max-connection-per-server=4
//     min-split-size=1048576
struct Settings {
mut:
	dir            string
	max_concurrent int = 3
	connections    int = 4
	min_split      i64 = 1048576
	speed_limit    i64
}

fn settings_path() string {
	return os.join_path(os.home_dir(), '.fluxdm', 'config.conf')
}

// load_settings reads the config file; a missing file is the defaults.
fn load_settings() Settings {
	mut s := Settings{}
	raw := os.read_file(settings_path()) or { return s }
	opts := config.parse_conf(raw)
	s.dir = opts['dir'] or { '' }
	s.max_concurrent = util.int_or(opts['max-concurrent'] or { '' }, s.max_concurrent)
	s.connections = util.int_or(opts['max-connection-per-server'] or { '' }, s.connections)
	s.min_split = util.i64_or(opts['min-split-size'] or { '' }, s.min_split)
	s.speed_limit = util.i64_or(opts['max-download-limit'] or { '' }, s.speed_limit)
	return s
}

// save_settings writes the same key=value file the loader reads.
fn save_settings(s Settings) ! {
	path := settings_path()
	os.mkdir_all(os.dir(path))!
	mut out := ''
	if s.dir != '' {
		out += 'dir=${s.dir}\n'
	}
	out += 'max-concurrent=${s.max_concurrent}\n'
	out += 'max-connection-per-server=${s.connections}\n'
	out += 'min-split-size=${s.min_split}\n'
	out += 'max-download-limit=${s.speed_limit}\n'
	os.write_file(path, out)!
}
