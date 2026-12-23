// seed.v - seeding a completed torrent from the TUI: start, stop and the
// live counters the details pane shows.
module engine

import mahdirir.fluxdl.torrent
import mahdirir.fluxdl.transfer
import os
import time

// SeedJob is one running seed loop. The counters live in atomics inside
// `live`, so a snapshot reads them without holding the engine lock.
@[heap]
struct SeedJob {
mut:
	cancel &transfer.Cancel
	live   &transfer.LiveProgress
	port   int
}

// seedable is the pure admission rule for a seed request.
fn seedable(it &Item) ! {
	if it.kind != .torrent {
		return error('engine: only .torrent rows can seed')
	}
	if it.status != .complete {
		return error('engine: ${it.name} is not finished yet')
	}
}

// seed starts serving a completed torrent to inbound peers. Starting twice is
// a no-op. The torrent file is parsed before the worker starts so a missing or
// corrupt file is an immediate error, not a silent background failure.
pub fn (mut e Engine) seed(gid string) ! {
	e.mu.lock()
	if gid in e.seeds {
		e.mu.unlock()
		return
	}
	it := e.items[gid] or {
		e.mu.unlock()
		return error('engine: unknown row')
	}
	seedable(it) or {
		e.mu.unlock()
		return err
	}
	uri := it.uris[0]
	dir := it.dir
	e.seed_errors.delete(gid)
	e.mu.unlock()

	raw := os.read_bytes(uri) or { return error('engine: cannot read ${uri}: ${err.msg()}') }
	meta := torrent.parse(raw) or { return error('engine: ${err.msg()}') }

	cancel := transfer.new_cancel()
	live := transfer.new_live_progress()
	e.mu.lock()
	if gid in e.seeds {
		e.mu.unlock()
		return
	}
	e.seeds[gid] = &SeedJob{
		cancel: cancel
		live:   live
	}
	e.mu.unlock()
	go e.run_seed(gid, meta, dir, cancel, live)
}

// stop_seed asks a running seed loop to end. The loop notices within one
// accept timeout and removes itself.
pub fn (mut e Engine) stop_seed(gid string) {
	e.mu.lock()
	if job := e.seeds[gid] {
		mut c := job.cancel
		c.stop()
	}
	e.mu.unlock()
}

// run_seed owns one seed loop. Ports after seed_port are tried in order so a
// second seeding row does not fail because the first holds 6881.
fn (mut e Engine) run_seed(gid string, meta &torrent.Torrent, dir string, cancel &transfer.Cancel, live &transfer.LiveProgress) {
	mut last_error := ''
	mut port := e.config.seed_port
	for attempt in 0 .. 10 {
		torrent.seed_with_options(meta, dir, torrent.SeedOptions{
			port:          port + attempt
			cancel:        cancel
			live_progress: live
		}) or {
			last_error = err.msg()
			if last_error.contains('cannot listen') {
				continue
			}
			break
		}
		last_error = ''
		break
	}
	e.mu.lock()
	e.seeds.delete(gid)
	if last_error != '' && gid in e.items {
		e.seed_errors[gid] = last_error
	}
	e.mu.unlock()
}

// stop_seeds cancels every seed loop and waits up to timeout_ms for the
// workers to leave, so the process does not exit under a live listener.
fn (mut e Engine) stop_seeds(timeout_ms int) {
	e.mu.lock()
	for _, job in e.seeds {
		mut c := job.cancel
		c.stop()
	}
	e.mu.unlock()
	deadline := time.now().unix_milli() + timeout_ms
	for time.now().unix_milli() < deadline {
		e.mu.lock()
		n := e.seeds.len
		e.mu.unlock()
		if n == 0 {
			return
		}
		time.sleep(5 * time.millisecond)
	}
}
