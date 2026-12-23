module engine

import mahdirir.fluxdl.session
import mahdirir.fluxdl.transfer
import mahdirir.fluxdl.util
import os

// next_gid mints the zero-padded row id. The caller holds e.mu.
fn (mut e Engine) next_gid() string {
	e.next_id++
	mut gid := e.next_id.str()
	for gid.len < 16 {
		gid = '0' + gid
	}
	return gid
}

// kind_from_label reads the kind we wrote into a session entry.
fn kind_from_label(label string) Kind {
	return match label {
		'media' { .media }
		'torrent' { .torrent }
		'magnet' { .magnet }
		else { .url }
	}
}

// save_session writes unfinished rows in fluxdl's compatible aria2 format.
// Unknown option keys (fluxdm-*) are preserved by the reader, and a foreign
// client ignores them, so the file stays interoperable.
pub fn (mut e Engine) save_session(path string) ! {
	mut entries := []session.Entry{}
	e.mu.lock()
	for gid in e.order {
		it := e.items[gid] or { continue }
		if it.status == .complete || it.status == .removed {
			continue
		}
		// A failed row is restored from the history file when history is on.
		// Writing it here as well would queue it a second time on the next start.
		if it.status == .failed && e.config.history_path != '' {
			continue
		}
		mut opts := map[string]string{}
		opts['dir'] = it.dir
		opts['out'] = it.out
		opts['fluxdm-kind'] = it.kind.str()
		opts['fluxdm-done'] = it.resume_at.str()
		entries << session.Entry{
			uri:     it.uris[0]
			options: opts
		}
	}
	e.mu.unlock()
	session.save(path, entries)!
}

// load_session restores rows and starts them. It returns how many came back.
// The url line is the only required field; a missing option falls back to the
// engine defaults, so a file written by aria2 still loads.
pub fn (mut e Engine) load_session(path string) int {
	entries, _skipped := session.load(path)
	e.mu.lock()
	mut restored := 0
	for entry in entries {
		kind := kind_from_label(entry.options['fluxdm-kind'] or { '' })
		gid := e.next_gid()
		mut dir := entry.options['dir'] or { '' }
		if dir == '' {
			dir = e.config.dir
		}
		mut out := entry.options['out'] or { '' }
		if out == '' {
			out = name_for(entry.uri)
		}
		// A session file is untrusted input: String.i64 stops at the first
		// non-digit, so '12x' would silently become 12.
		raw_done := entry.options['fluxdm-done'] or { '' }
		mut done := if util.all_digits(raw_done) { raw_done.i64() } else { i64(0) }
		if kind in [.url, .media] {
			file := os.join_path(dir, out)
			if !os.exists(file) || os.file_size(file) < done {
				// The partial file is gone or shorter than the recorded prefix;
				// resuming there would skip bytes that are not on disk.
				done = 0
			}
		}
		e.items[gid] = &Item{
			id:         gid
			kind:       kind
			uris:       [entry.uri]
			name:       out
			dir:        dir
			out:        out
			done:       done
			base_done:  done
			resume_at:  done
			created_at: now_unix()
		}
		e.order << gid
		e.queued << gid
		e.cancels[gid] = transfer.new_cancel()
		e.progress[gid] = transfer.new_live_progress()
		restored++
	}
	e.mu.unlock()
	if restored > 0 {
		e.pump()
	}
	return restored
}

// session_path is where a clean quit writes the queue.
pub fn default_session_path() string {
	return os.join_path(os.home_dir(), '.fluxdm', 'session.txt')
}
