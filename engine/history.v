module engine

import mahdirir.fluxdl.util
import os

// max_history caps the history file at the newest rows. A history entry is
// small but the file outlives the process, so it is bounded on read and on
// write: an install that ran for months must not pay for every row it ever saw.
const max_history = 500

// HistoryRow is one decoded line of the history file: a terminal queue row
// that is restored for display, retry and removal only.
struct HistoryRow {
mut:
	status Status
	dir    string
	out    string
	uri    string
	total  i64
	done   i64
	error  string
}

// kind_for_uri guesses the transport a restored row needs. The history file
// stores no kind; the address is enough to pick it again, with the same rules
// add() uses.
fn kind_for_uri(uri string) Kind {
	lower := uri.to_lower()
	if lower.starts_with('magnet:') {
		return .magnet
	}
	if lower.ends_with('.m3u8') || lower.ends_with('.mpd') {
		return .media
	}
	if lower.ends_with('.torrent') && !lower.starts_with('http://') && !lower.starts_with('https://') {
		return .torrent
	}
	return .url
}

// history_field makes one value safe for a tab-separated, line-based file.
fn history_field(value string) string {
	return value.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ')
}

// encode_history_row renders one terminal row:
// status, dir, out, uri, total, done, error.
fn encode_history_row(it &Item) string {
	uri := if it.uris.len > 0 { it.uris[0] } else { '' }
	fields := [
		it.status.str(),
		history_field(it.dir),
		history_field(it.out),
		history_field(uri),
		it.total.str(),
		it.done.str(),
		history_field(it.error),
	]
	return fields.join('\t')
}

// decode_history_row parses one line, returning none for anything malformed.
// String.i64 stops at the first non-digit, so a numeric field is only trusted
// after util.all_digits, the same rule the session loader follows.
fn decode_history_row(line string) ?HistoryRow {
	fields := line.split('\t')
	if fields.len != 7 {
		return none
	}
	mut status := Status.complete
	match fields[0] {
		'complete' { status = .complete }
		'failed' { status = .failed }
		else { return none }
	}
	uri := fields[3].trim_space()
	if uri == '' {
		return none
	}
	if !util.all_digits(fields[4]) || !util.all_digits(fields[5]) {
		return none
	}
	return HistoryRow{
		status: status
		dir:    fields[1]
		out:    fields[2]
		uri:    uri
		total:  fields[4].i64()
		done:   fields[5].i64()
		error:  fields[6]
	}
}

// history_lines renders the terminal rows in queue order (oldest first) and
// keeps the newest max_history of them. The caller holds e.mu.
fn (e &Engine) history_lines() []string {
	mut lines := []string{}
	for gid in e.order {
		it := e.items[gid] or { continue }
		if it.status != .complete && it.status != .failed {
			continue
		}
		if it.uris.len == 0 {
			continue
		}
		lines << encode_history_row(it)
	}
	if lines.len > max_history {
		return lines[lines.len - max_history..]
	}
	return lines
}

// write_history_file writes the rows atomically: a sibling temporary file is
// renamed over the target, so the file is either the old one or the new one,
// never half of each. No lock is held here.
fn write_history_file(path string, lines []string) ! {
	os.mkdir_all(os.dir(path))!
	content := if lines.len > 0 { lines.join('\n') + '\n' } else { '' }
	tmp := path + '.tmp'
	os.write_file(tmp, content) or {
		return error('engine: cannot write history ${tmp}: ${err.msg()}')
	}
	os.mv(tmp, path) or {
		return error('engine: cannot replace history ${path}: ${err.msg()}')
	}
}

// load_history restores terminal rows from the history file and returns how
// many came back. Restored rows are not queued or started: they exist for
// display, retry and removal. An entry whose uri, dir and out already exist in
// the queue is skipped, so a row restored from the session file is not
// duplicated. Malformed lines are skipped, never fatal.
pub fn (mut e Engine) load_history(path string) int {
	raw := os.read_file(path) or { return 0 }
	// config is written once at construction, before any worker exists.
	default_dir := e.config.dir
	mut rows := []HistoryRow{}
	for line in raw.split_into_lines() {
		if line.trim_space() == '' {
			continue
		}
		mut row := decode_history_row(line) or { continue }
		if row.dir == '' {
			row.dir = default_dir
		}
		if row.out == '' {
			row.out = name_for(row.uri)
		}
		kind := kind_for_uri(row.uri)
		if row.status == .failed && kind in [.url, .media] {
			file := os.join_path(row.dir, row.out)
			if !os.exists(file) || os.file_size(file) < row.done {
				// The partial file is gone or shorter than recorded; resuming
				// from done would skip bytes that are not on disk.
				row.done = 0
			}
		}
		rows << row
	}
	if rows.len > max_history {
		rows = rows[rows.len - max_history..]
	}
	e.mu.lock()
	mut restored := 0
	for row in rows {
		if e.order.len >= max_items {
			break
		}
		mut duplicate := false
		for _, it in e.items {
			if it.uris.len > 0 && it.uris[0] == row.uri && it.dir == row.dir && it.out == row.out {
				duplicate = true
				break
			}
		}
		if duplicate {
			continue
		}
		gid := e.next_gid()
		e.items[gid] = &Item{
			id:         gid
			kind:       kind_for_uri(row.uri)
			uris:       [row.uri]
			name:       row.out
			dir:        row.dir
			out:        row.out
			status:     row.status
			total:      row.total
			done:       row.done
			base_done:  row.done
			resume_at:  row.done
			error:      row.error
			created_at: now_unix()
		}
		e.order << gid
		restored++
	}
	e.mu.unlock()
	return restored
}

// flush_history writes the history file when a terminal row changed since the
// last write and a path is configured. It returns whether it wrote. The dirty
// flag is cleared before the write and restored on failure, so a row that
// finishes during the write is kept for the next flush instead of being lost.
pub fn (mut e Engine) flush_history() !bool {
	e.mu.lock()
	if !e.history_dirty || e.config.history_path == '' {
		e.mu.unlock()
		return false
	}
	path := e.config.history_path
	lines := e.history_lines()
	e.history_dirty = false
	e.mu.unlock()
	write_history_file(path, lines) or {
		e.mu.lock()
		e.history_dirty = true
		e.mu.unlock()
		return error(err.msg())
	}
	return true
}

// save_history writes the history to path now, whether or not it is dirty.
// The UI calls it on quit; flush_history covers the periodic case.
pub fn (mut e Engine) save_history(path string) ! {
	if path == '' {
		return
	}
	e.mu.lock()
	lines := e.history_lines()
	if path == e.config.history_path {
		e.history_dirty = false
	}
	e.mu.unlock()
	write_history_file(path, lines) or {
		e.mu.lock()
		e.history_dirty = true
		e.mu.unlock()
		return error(err.msg())
	}
}
