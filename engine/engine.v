// engine - the download queue behind the TUI.
//
// One mutex guards the queue and item fields. Byte counters are atomic sinks
// (transfer.LiveProgress) because worker threads write them while the UI
// reads. The UI never shares its model with a worker: it polls snapshots.
module engine

import mahdirir.fluxdl.checksum
import mahdirir.fluxdl.ftp
import mahdirir.fluxdl.link
import mahdirir.fluxdl.media
import mahdirir.fluxdl.sftp
import mahdirir.fluxdl.torrent
import mahdirir.fluxdl.transfer
import os
import sync
import time

// max_items bounds the queue like fluxdl's RPC cap: a session file or a paste
// loop must not grow memory without limit.
const max_items = 10000

// FetcherFactory replaces the real transports in tests. It receives the live
// sink and cancel token so a fake can behave like a real fetcher.
pub type FetcherFactory = fn (url string, live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher

// Config holds the engine's limits and defaults.
pub struct Config {
pub mut:
	dir            string
	max_concurrent int = 3
	connections    int = 4
	min_split      i64 = 1048576
	// speed_limit caps bytes/sec across each download; 0 is unlimited.
	speed_limit i64
	// history_path is where terminal rows are persisted. Empty disables history.
	history_path string
	// seed_port is the first inbound port a seed loop tries; a busy port
	// moves to the next one.
	seed_port       int = 6881
	fetcher_factory ?FetcherFactory
}

// Engine owns the queue. It is heap-declared because worker threads share it.
@[heap]
pub struct Engine {
pub mut:
	mu     sync.Mutex
	items  map[string]&Item
	order  []string
	queued []string
	active []string
	config Config
mut:
	cancels  map[string]&transfer.Cancel
	progress map[string]&transfer.LiveProgress
	// seeds are the completed torrents currently being served; seed_errors
	// keeps a failed start visible until the next attempt.
	seeds       map[string]&SeedJob
	seed_errors map[string]string
	next_id     int
	// history_dirty says a terminal row changed since the last flush. It is
	// guarded by mu; the file itself is only written with the lock released.
	history_dirty bool
}

// new_engine creates an empty queue. A missing dir falls back to FLUXDL_DIR,
// then the user's Downloads folder, the same defaults fluxdl uses.
pub fn new_engine(config Config) &Engine {
	mut cfg := config
	if cfg.dir == '' {
		cfg.dir = os.getenv('FLUXDL_DIR')
		if cfg.dir == '' {
			cfg.dir = os.join_path(os.home_dir(), 'Downloads')
		}
	}
	if cfg.max_concurrent <= 0 {
		cfg.max_concurrent = 3
	}
	if cfg.connections <= 0 {
		cfg.connections = 4
	}
	return &Engine{
		items:       map[string]&Item{}
		cancels:     map[string]&transfer.Cancel{}
		progress:    map[string]&transfer.LiveProgress{}
		seeds:       map[string]&SeedJob{}
		seed_errors: map[string]string{}
		config:      cfg
	}
}

// name_for derives the output name from the address. Addresses fluxdl cannot
// classify (a local path, a test scheme) fall back to their last path segment.
fn name_for(uri string) string {
	parsed := link.parse(uri) or {
		mut base := uri
		if q := base.index('?') {
			base = base[..q]
		}
		last := base.split('/').last()
		return if last == '' { 'download' } else { link.safe_name(last) }
	}
	return link.safe_name(parsed.name)
}

// add classifies one pasted address and queues it.
pub fn (mut e Engine) add(raw string) !string {
	text := raw.trim_space()
	if text == '' {
		return error('engine: empty address')
	}
	lower := text.to_lower()
	if lower.starts_with('magnet:') {
		return e.add_item(.magnet, [text])
	}
	if lower.ends_with('.metalink') || lower.ends_with('.meta4') {
		n := e.add_metalink(text)!
		return '${n} metalink file(s)'
	}
	if lower.ends_with('.torrent') && !lower.starts_with('http') {
		return e.add_torrent_file(text)
	}
	return e.add_url(text)
}

// add_url queues one HTTP, FTP, SFTP or media address.
pub fn (mut e Engine) add_url(uri string) !string {
	raw := uri.trim_space()
	if raw == '' {
		return error('engine: empty URL')
	}
	lower := raw.to_lower()
	mut kind := Kind.url
	if lower.ends_with('.m3u8') || lower.ends_with('.mpd') {
		kind = .media
	}
	return e.add_item(kind, [raw])
}

// add_torrent_file queues a .torrent path.
pub fn (mut e Engine) add_torrent_file(path string) !string {
	if !os.exists(path) {
		return error('engine: no such file ${path}')
	}
	return e.add_item(.torrent, [path])
}

// add_magnet queues a magnet URI.
pub fn (mut e Engine) add_magnet(uri string) !string {
	return e.add_item(.magnet, [uri])
}

fn (mut e Engine) add_item(kind Kind, uris []string) !string {
	e.mu.lock()
	if e.order.len >= max_items {
		e.mu.unlock()
		return error('engine: queue full')
	}
	gid := e.next_gid()
	name := name_for(uris[0])
	item := &Item{
		id:         gid
		kind:       kind
		uris:       uris
		name:       name
		dir:        e.config.dir
		out:        name
		created_at: now_unix()
	}
	e.items[gid] = item
	e.order << gid
	e.queued << gid
	e.cancels[gid] = transfer.new_cancel()
	e.progress[gid] = transfer.new_live_progress()
	e.mu.unlock()
	e.pump()
	return gid
}

// pump starts queued rows until every slot is busy. Threads are spawned after
// the lock is released so a worker never waits on its own starter.
fn (mut e Engine) pump() {
	mut starts := []string{}
	e.mu.lock()
	for e.active.len < e.config.max_concurrent && e.queued.len > 0 {
		gid := e.queued[0]
		e.queued = e.queued[1..]
		if gid !in e.items {
			continue
		}
		if gid in e.active {
			// The previous worker for this row is still winding down after a
			// pause. Starting another one would let the old worker's failure
			// mark the new run failed. Wait for its finish to pump again.
			e.queued.insert(0, gid)
			break
		}
		mut it := e.items[gid] or { continue }
		if it.status != .queued {
			continue
		}
		it.status = .active
		e.active << gid
		starts << gid
	}
	e.mu.unlock()
	for gid in starts {
		go e.run(gid)
	}
}

// run executes one active row on its worker thread.
fn (mut e Engine) run(gid string) {
	e.mu.lock()
	if gid !in e.items {
		// Removed before the worker got the lock: its slot is still ours.
		e.active = e.active.filter(|x| x != gid)
		e.mu.unlock()
		e.pump()
		return
	}
	mut it := e.items[gid] or {
		e.active = e.active.filter(|x| x != gid)
		e.mu.unlock()
		e.pump()
		return
	}
	if it.status != .active {
		// A pause or pause+resume can land before the worker starts. The slot
		// must still be released or the queue wedges; pump restarts the row
		// when it is queued again.
		e.active = e.active.filter(|x| x != gid)
		e.mu.unlock()
		e.pump()
		return
	}
	it.base_done = it.resume_at
	live := transfer.new_live_progress()
	e.progress[gid] = live
	cancel := e.cancels[gid] or { transfer.new_cancel() }
	kind := it.kind
	e.mu.unlock()

	log := transfer.new_segment_log()
	mut value := i64(0)
	mut failure := ''
	if kind == .torrent || kind == .magnet {
		value = e.run_torrent(gid, live, cancel) or {
			failure = err.msg()
			0
		}
	} else {
		value = e.run_fetch(gid, live, cancel, log) or {
			failure = err.msg()
			0
		}
	}
	e.finish(gid, value, failure, log.prefix())
}

// run_fetch drives one address through fluxdl's transfer manager. Mirror URLs
// are tried in order until one answers the probe.
fn (mut e Engine) run_fetch(gid string, live &transfer.LiveProgress, cancel &transfer.Cancel, log &transfer.SegmentLog) !i64 {
	e.mu.lock()
	if gid !in e.items {
		e.mu.unlock()
		return error('engine: row disappeared')
	}
	it := unsafe { e.items[gid] }
	uris := it.uris.clone()
	dir := it.dir
	out := it.out
	done := it.base_done
	kind := it.kind
	expected_hash := it.checksum
	chunks := it.chunks.clone()
	e.mu.unlock()
	os.mkdir_all(dir)!
	path := os.join_path(dir, out)

	mut fetcher := &transfer.Fetcher(unsafe { nil })
	mut chunk_sink := false
	mut chosen := ''
	mut meta := transfer.Meta{}
	mut last_error := ''
	for uri in uris {
		mut candidate := &transfer.Fetcher(unsafe { nil })
		chunk_sink = false
		if kind == .media {
			mut mf := media.new_media_fetcher()
			mf.live_progress = live
			mf.cancel = cancel
			candidate = mf
		} else if uri.starts_with('http://') || uri.starts_with('https://') {
			mut hf := transfer.new_http_fetcher()
			hf.set_conf(transfer.FetcherConf{ live_progress: live })
			candidate = hf
			chunk_sink = true
		} else if uri.starts_with('ftp://') {
			candidate = ftp.new_fetcher()
		} else if uri.starts_with('sftp://') {
			candidate = sftp.new_fetcher()
		} else if factory := e.config.fetcher_factory {
			candidate = factory(uri, live, cancel)
		} else {
			last_error = 'engine: no transport for ${uri}'
			continue
		}
		meta = candidate.head(uri) or {
			last_error = err.msg()
			continue
		}
		fetcher = candidate
		chosen = uri
		break
	}
	if chosen == '' {
		return error(if last_error != '' { last_error } else { 'engine: no usable mirror' })
	}
	e.mu.lock()
	if gid in e.items {
		mut row := unsafe { e.items[gid] }
		// A playlist's length is only known after every segment is fetched.
		row.total = if kind == .media { 0 } else { meta.length }
	}
	e.mu.unlock()
	mut progress := &transfer.Progress{}
	mut start := done
	if kind == .media {
		// A media file is assembled from zero; ranged resume does not apply.
		start = 0
	}
	n := transfer.download_with_meta(chosen, meta, meta.length, start, path, transfer.Options{
		connections:   e.config.connections
		min_segment:   e.config.min_split
		cancel:        cancel
		chunk_checks:  chunks
		speed_limit:   e.config.speed_limit
		// MediaFetcher reports each appended segment itself, and HTTP reports
		// chunks through the fetcher conf; the segment fallback would count
		// those bytes a second time.
		live_progress: if chunk_sink || kind == .media { unsafe { nil } } else { live }
		segment_log:   log
	}, fetcher, mut progress)!
	if expected_hash != '' {
		valid := checksum.verify_file(path, expected_hash)!
		if !valid {
			return error('engine: checksum mismatch for ${path}')
		}
	}
	return start + n
}

// run_torrent drives a .torrent or magnet through the swarm client.
fn (mut e Engine) run_torrent(gid string, live &transfer.LiveProgress, cancel &transfer.Cancel) !i64 {
	e.mu.lock()
	if gid !in e.items {
		e.mu.unlock()
		return error('engine: row disappeared')
	}
	it := unsafe { e.items[gid] }
	uri := it.uris[0]
	dir := it.dir
	kind := it.kind
	e.mu.unlock()
	os.mkdir_all(dir)!
	meta := if kind == .magnet {
		torrent.parse_magnet(uri)!
	} else {
		torrent.parse(os.read_bytes(uri)!)!
	}
	if meta.length > 0 {
		e.mu.lock()
		if gid in e.items {
			mut row := unsafe { e.items[gid] }
			row.total = meta.length
		}
		e.mu.unlock()
	}
	torrent.download_with_config(meta, dir, torrent.ClientConfig{
		live_progress:  live
		cancel:         cancel
		// A partial torrent on disk is verified piece by piece, so a
		// resume fetches only what is missing.
		check_existing: os.exists(os.join_path(dir, link.safe_name(meta.name)))
	})!
	return 0
}

// finish records a worker's outcome, frees its slot and starts the next row.
fn (mut e Engine) finish(gid string, value i64, failure string, prefix i64) {
	mut drop := false
	mut delete_path := ''
	e.mu.lock()
	if gid !in e.items {
		e.active = e.active.filter(|x| x != gid)
		e.mu.unlock()
		e.pump()
		return
	}
	mut it := e.items[gid] or {
		e.mu.unlock()
		e.pump()
		return
	}
	mut lp := e.progress[gid] or { transfer.new_live_progress() }
	done_now := it.base_done + lp.get()
	e.active = e.active.filter(|x| x != gid)
	if failure != '' {
		it.error = failure
		it.done = done_now
		it.resume_at = prefix
		if it.status == .active {
			it.status = .failed
			e.history_dirty = true
		}
	} else {
		_ = value
		it.done = if it.total > 0 { it.total } else { done_now }
		it.resume_at = prefix
		it.error = ''
		if it.status == .active {
			it.status = .complete
			it.resume_at = it.total
			e.history_dirty = true
			// A media transfer learns its length only by fetching it.
			if it.total == 0 {
				it.total = done_now
			}
		}
	}
	// A removed row is dropped on either outcome: a failed worker must not
	// leave the row or its file behind.
	if it.status == .removed {
		drop = true
		if it.delete_file {
			delete_path = os.join_path(it.dir, it.out)
		}
	}
	e.mu.unlock()
	if drop {
		if delete_path != '' {
			os.rm(delete_path) or {}
		}
		e.mu.lock()
		e.items.delete(gid)
		e.order = e.order.filter(|x| x != gid)
		e.cancels.delete(gid)
		e.progress.delete(gid)
		e.mu.unlock()
	}
	e.pump()
}

// pause stops an active transfer between segments, or de-queues a waiting one.
pub fn (mut e Engine) pause(gid string) {
	e.mu.lock()
	defer {
		e.mu.unlock()
	}
	if gid !in e.items {
		return
	}
	mut it := e.items[gid] or { return }
	match it.status {
		.active {
			it.status = .paused
			if gid in e.cancels {
				mut cancel := e.cancels[gid] or { transfer.new_cancel() }
				cancel.stop()
			}
		}
		.queued {
			it.status = .paused
			e.queued = e.queued.filter(|x| x != gid)
		}
		else {}
	}
}

// resume re-queues a paused or failed row, from the contiguous prefix on disk.
pub fn (mut e Engine) resume(gid string) {
	e.mu.lock()
	mut start := false
	if gid in e.items {
		mut it := e.items[gid] or {
			e.mu.unlock()
			return
		}
		if it.status == .paused || it.status == .failed {
			if it.status == .failed {
				// A retried row leaves the history until it is terminal again.
				e.history_dirty = true
			}
			it.status = .queued
			it.error = ''
			it.base_done = it.resume_at
			e.queued << gid
			e.cancels[gid] = transfer.new_cancel()
			start = true
		}
	}
	e.mu.unlock()
	if start {
		e.pump()
	}
}

// retry is resume for a failed row.
pub fn (mut e Engine) retry(gid string) {
	e.resume(gid)
}

// order_index finds value in a string list, or -1.
fn order_index(list []string, value string) int {
	for i, v in list {
		if v == value {
			return i
		}
	}
	return -1
}

// reorder moves a waiting row by delta positions. Active rows cannot move:
// their slot is already running. Returns whether the order changed.
pub fn (mut e Engine) reorder(gid string, delta int) bool {
	e.mu.lock()
	defer {
		e.mu.unlock()
	}
	at := order_index(e.queued, gid)
	if at < 0 {
		return false
	}
	to := at + delta
	if to < 0 || to >= e.queued.len {
		return false
	}
	other := e.queued[to]
	e.queued[at] = other
	e.queued[to] = gid
	// Keep the display order in step with the start order.
	a := order_index(e.order, gid)
	b := order_index(e.order, other)
	if a >= 0 && b >= 0 {
		e.order[a] = other
		e.order[b] = gid
	}
	return true
}

// remove cancels a row and drops it from the queue. An active transfer's file
// is removed when its worker exits, so a write can never race the delete.
pub fn (mut e Engine) remove(gid string, delete_file bool) {
	mut remove_now := false
	mut path := ''
	e.mu.lock()
	if gid in e.items {
		mut it := e.items[gid] or {
			e.mu.unlock()
			return
		}
		was_terminal := it.status == .complete || it.status == .failed
		it.status = .removed
		it.delete_file = delete_file
		path = os.join_path(it.dir, it.out)
		e.queued = e.queued.filter(|x| x != gid)
		if gid in e.cancels {
			mut cancel := e.cancels[gid] or { transfer.new_cancel() }
			cancel.stop()
		}
		if gid !in e.active {
			if was_terminal {
				// A removed history row must leave the file on the next flush.
				e.history_dirty = true
			}
			e.items.delete(gid)
			e.order = e.order.filter(|x| x != gid)
			e.cancels.delete(gid)
			e.progress.delete(gid)
			remove_now = true
		}
		if job := e.seeds[gid] {
			mut c := job.cancel
			c.stop()
			e.seeds.delete(gid)
		}
		e.seed_errors.delete(gid)
	}
	e.mu.unlock()
	if remove_now && delete_file {
		os.rm(path) or {}
		// An interrupted media assembly keeps its segment log beside the
		// output; deleting the download must delete the log too.
		os.rm(media.segment_log_path(path)) or {}
	}
}

// snapshot copies the queue for one UI frame.
pub fn (mut e Engine) snapshot() Snapshot {
	e.mu.lock()
	defer {
		e.mu.unlock()
	}
	mut items := []ItemSnapshot{}
	mut active := 0
	mut queued := 0
	mut paused := 0
	for gid in e.order {
		if gid !in e.items {
			continue
		}
		it := e.items[gid] or { continue }
		if it.status == .removed {
			continue
		}
		mut done := it.done
		mut segments_total := 0
		mut segments_done := 0
		mut peers := 0
		mut seeds := 0
		mut uploaded := i64(0)
		mut segments := []transfer.SegmentSnapshot{}
		if it.status == .active {
			mut lp := e.progress[gid] or { transfer.new_live_progress() }
			done = it.base_done + lp.get()
			live := lp.snapshot()
			segments_total = live.segments_total
			segments_done = live.segments_done
			peers = live.peers
			seeds = live.seeds
			uploaded = live.uploaded
			segments = live.segments
		}
		mut seeding := false
		if job := e.seeds[gid] {
			seeding = true
			mut lp := job.live
			live := lp.snapshot()
			peers += live.peers
			uploaded += live.uploaded
		}
		seed_error := e.seed_errors[gid] or { '' }
		match it.status {
			.active { active++ }
			.queued { queued++ }
			.paused { paused++ }
			else {}
		}
		items << ItemSnapshot{
			id:             it.id
			kind:           it.kind
			uri:            it.uris[0]
			name:           it.name
			status:         it.status
			total:          it.total
			done:           done
			error:          it.error
			path:           os.join_path(it.dir, it.out)
			segments_total: segments_total
			segments_done:  segments_done
			peers:          peers
			seeds:          seeds
			uploaded:       uploaded
			segments:       segments
			seeding:        seeding
			seed_error:     seed_error
		}
	}
	return Snapshot{
		items:  items
		active: active
		queued: queued
		paused: paused
	}
}

// wait_idle blocks until no worker is active or the timeout passes.
pub fn (mut e Engine) wait_idle(timeout_ms int) bool {
	deadline := time.now().unix_milli() + timeout_ms
	for time.now().unix_milli() < deadline {
		e.mu.lock()
		n := e.active.len
		e.mu.unlock()
		if n == 0 {
			return true
		}
		time.sleep(5 * time.millisecond)
	}
	return false
}

// shutdown cancels every transfer and waits briefly for the workers to leave
// their write loops, so files are flushed before the process exits.
pub fn (mut e Engine) shutdown(timeout_ms int) {
	e.mu.lock()
	for gid, _ in e.cancels {
		mut c := e.cancels[gid] or { continue }
		c.stop()
	}
	e.mu.unlock()
	e.wait_idle(timeout_ms)
	e.stop_seeds(timeout_ms)
}

// TrackingFetcher is gone: transfer.SegmentLog records completed ranges inside
// the manager, so fluxdm shares one implementation with the daemon.
