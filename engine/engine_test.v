module engine

import mahdirir.fluxdl.checksum
import mahdirir.fluxdl.media
import mahdirir.fluxdl.plan
import mahdirir.fluxdl.session
import mahdirir.fluxdl.transfer
import os
import time

// FakeFetcher writes deterministic bytes at each segment's offset. It is the
// reason every queue rule below is proven without a socket.
struct FakeFetcher {
	length   i64 = 4096
	delay_ms int
	fail     bool
	cancel   &transfer.Cancel = unsafe { nil }
}

fn (f FakeFetcher) head(_url string) !transfer.Meta {
	return transfer.Meta{
		length: f.length
		ranges: true
	}
}

fn (f FakeFetcher) fetch(_url string, seg plan.Segment, path string) !i64 {
	if f.cancel != unsafe { nil } {
		mut c := f.cancel
		if c.is_stopped() {
			return error('fake: cancelled')
		}
	}
	if f.delay_ms > 0 {
		time.sleep(f.delay_ms * time.millisecond)
	}
	if f.cancel != unsafe { nil } {
		mut c := f.cancel
		if c.is_stopped() {
			return error('fake: cancelled')
		}
	}
	if f.fail {
		return error('fake: segment failed')
	}
	mut file := if os.exists(path) { os.open_file(path, 'r+b')! } else { os.create(path)! }
	file.seek(seg.first, .start)!
	file.write([]u8{len: int(seg.len())})!
	file.close()
	return seg.len()
}

fn fast_factory(_url string, _live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher {
	return &FakeFetcher{ cancel: cancel }
}

fn slow_factory(_url string, _live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher {
	return &FakeFetcher{
		delay_ms: 40
		cancel:   cancel
	}
}

fn failing_factory(_url string, _live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher {
	return &FakeFetcher{
		fail:   true
		cancel: cancel
	}
}

fn small_factory(_url string, _live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher {
	return &FakeFetcher{
		length: 1024
		cancel: cancel
	}
}

fn veryslow_factory(_url string, _live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher {
	return &FakeFetcher{
		delay_ms: 500
		cancel:   cancel
	}
}

fn scratch_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'fluxdm-engine-test', name)
	os.mkdir_all(dir) or {}
	return dir
}

fn test_queue_respects_slot_cap_and_completes() {
	mut e := new_engine(Config{
		dir:             scratch_dir('queue')
		max_concurrent:  2
		fetcher_factory: slow_factory
	})
	e.add_url('fake://a.bin')!
	e.add_url('fake://b.bin')!
	e.add_url('fake://c.bin')!
	snap := e.snapshot()
	assert snap.active == 2, 'active ${snap.active}'
	assert snap.queued == 1, 'queued ${snap.queued}'
	mut finished := 0
	for _ in 0 .. 500 {
		s := e.snapshot()
		finished = s.items.filter(it.status == .complete || it.status == .failed).len
		if finished == 3 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert finished == 3, 'only ${finished} finished'
	final := e.snapshot()
	for it in final.items {
		assert it.status == .complete, '${it.name}: ${it.status}'
	}
}

fn test_pause_stops_and_resume_finishes() {
	mut e := new_engine(Config{
		dir:             scratch_dir('pause')
		max_concurrent:  1
		fetcher_factory: slow_factory
	})
	gid := e.add_url('fake://pause.bin')!
	time.sleep(20 * time.millisecond)
	e.pause(gid)
	snap := e.snapshot()
	assert snap.items[0].status == .paused, '${snap.items[0].status}'
	assert e.wait_idle(3000), 'the cancelled worker did not exit'
	e.resume(gid)
	mut status := Status.queued
	for _ in 0 .. 500 {
		s := e.snapshot()
		status = s.items[0].status
		if status == .complete || status == .failed {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert status == .complete, '${status}'
}

fn test_remove_drops_the_row_and_the_file() {
	dir := scratch_dir('remove')
	mut e := new_engine(Config{
		dir:             dir
		max_concurrent:  1
		fetcher_factory: fast_factory
	})
	gid := e.add_url('fake://remove.bin')!
	assert e.wait_idle(3000), 'the download did not finish'
	assert os.exists(os.join_path(dir, 'remove.bin')), 'the download wrote its file'
	sidecar := media.segment_log_path(os.join_path(dir, 'remove.bin'))
	os.write_file(sidecar, '0\t4\tfake://remove.bin\n') or { panic(err.msg()) }
	e.remove(gid, true)
	assert e.snapshot().items.len == 0, 'the row is gone'
	assert !os.exists(os.join_path(dir, 'remove.bin')), 'the file is gone'
	assert !os.exists(sidecar), 'the segment log is gone with the file'
}

fn test_failure_is_reported_with_its_error() {
	mut e := new_engine(Config{
		dir:             scratch_dir('failure')
		max_concurrent:  1
		fetcher_factory: failing_factory
	})
	e.add_url('fake://fail.bin')!
	assert e.wait_idle(3000), 'the worker did not exit'
	snap := e.snapshot()
	assert snap.items[0].status == .failed, '${snap.items[0].status}'
	assert snap.items[0].error.contains('fake: segment failed'), snap.items[0].error
}

fn test_session_round_trip_restores_and_completes() {
	dir := scratch_dir('session')
	path := os.join_path(dir, 'session.txt')
	mut e := new_engine(Config{
		dir:             dir
		max_concurrent:  1
		fetcher_factory: slow_factory
	})
	gid := e.add_url('fake://kept.bin')!
	time.sleep(10 * time.millisecond)
	e.pause(gid)
	assert e.wait_idle(3000), 'the paused worker did not exit'
	e.save_session(path)!
	mut restored := new_engine(Config{
		dir:             dir
		max_concurrent:  1
		fetcher_factory: fast_factory
	})
	n := restored.load_session(path)
	assert n == 1, 'restored ${n}'
	snap := restored.snapshot()
	assert snap.items[0].name == 'kept.bin', snap.items[0].name
	assert restored.wait_idle(3000), 'the restored download did not finish'
	final := restored.snapshot()
	assert final.items[0].status == .complete, '${final.items[0].status}'
}

fn test_metalink_expands_and_verifies_sha256() {
	dir := scratch_dir('metalink')
	digest := checksum.hash_bytes([]u8{len: 1024}, 'sha256') or { panic(err.msg()) }
	doc := '<?xml version="1.0"?><metalink version="4.0"><files>' +
		'<file name="one.bin"><url>fake://one.bin</url>' +
		'<hash type="sha1">ignored</hash><hash type="sha256">${digest}</hash></file>' +
		'</files></metalink>'
	path := os.join_path(dir, 'files.metalink')
	os.write_file(path, doc)!
	mut e := new_engine(Config{
		dir:             dir
		max_concurrent:  1
		fetcher_factory: small_factory
	})
	n := e.add_metalink(path)!
	assert n == 1, '${n}'
	assert e.wait_idle(5000), 'the metalink download did not finish'
	snap := e.snapshot()
	assert snap.items[0].name == 'one.bin', snap.items[0].name
	assert snap.items[0].status == .complete, '${snap.items[0].status}'
	assert snap.items[0].total == 1024, '${snap.items[0].total}'
}

fn test_remove_while_active_drops_the_row_and_file() {
	dir := scratch_dir('remove-active')
	mut e := new_engine(Config{
		dir:             dir
		max_concurrent:  1
		fetcher_factory: veryslow_factory
	})
	gid := e.add_url('fake://active.bin')!
	time.sleep(60 * time.millisecond)
	path := os.join_path(dir, 'active.bin')
	assert os.exists(path), 'the worker created its file'
	e.remove(gid, true)
	assert e.wait_idle(5000), 'the cancelled worker did not exit'
	assert e.snapshot().items.len == 0, 'the row is gone'
	mut gone := false
	for _ in 0 .. 200 {
		if !os.exists(path) {
			gone = true
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert gone, 'the file is gone'
}

fn test_pause_a_waiting_row_keeps_it_from_starting() {
	mut e := new_engine(Config{
		dir:             scratch_dir('pause-waiting')
		max_concurrent:  1
		fetcher_factory: slow_factory
	})
	_ := e.add_url('fake://first.bin')!
	second := e.add_url('fake://second.bin')!
	e.pause(second)
	assert e.wait_idle(5000), 'the first download did not finish'
	mut status := Status.queued
	for it in e.snapshot().items {
		if it.id == second {
			status = it.status
		}
	}
	assert status == .paused, 'a paused waiting row must not start: ${status}'
	e.resume(second)
	assert e.wait_idle(5000), 'the resumed row did not finish'
	for it in e.snapshot().items {
		if it.id == second {
			status = it.status
		}
	}
	assert status == .complete, '${status}'
}

fn test_the_queue_refuses_to_grow_past_its_cap() {
	mut e := new_engine(Config{
		dir:             scratch_dir('cap')
		fetcher_factory: fast_factory
	})
	e.order = []string{len: max_items}
	e.add_url('fake://over.bin') or {
		assert err.msg().contains('queue full'), err.msg()
		return
	}
	assert false, 'the queue cap must reject a new row'
}

fn test_session_ignores_a_garbage_resume_offset() {
	dir := scratch_dir('session-garbage')
	path := os.join_path(dir, 'session.txt')
	os.write_file(os.join_path(dir, 'kept.bin'), '0123456789012345678901234567890') or {
		panic(err.msg())
	}
	entries := [session.Entry{
		uri:     'fake://kept.bin'
		options: {
			'dir':         dir
			'out':         'kept.bin'
			'fluxdm-done': '12x'
		}
	}]
	session.save(path, entries) or { panic(err.msg()) }
	mut e := new_engine(Config{
		dir:             dir
		max_concurrent:  1
		fetcher_factory: veryslow_factory
	})
	assert e.load_session(path) == 1
	snap := e.snapshot()
	mut offset := i64(-1)
	if snap.items.len > 0 {
		e.mu.lock()
		if snap.items[0].id in e.items {
			it := e.items[snap.items[0].id] or { panic('row vanished') }
			offset = it.resume_at
		}
		e.mu.unlock()
	}
	assert offset == 0, 'a garbage offset must not be trusted: ${offset}'
	e.shutdown(2000)
}

fn test_snapshot_carries_the_live_segment_view() {
	mut e := new_engine(Config{
		dir:             scratch_dir('live-segment-view')
		max_concurrent:  1
		fetcher_factory: veryslow_factory
	})
	gid := e.add_url('fake://view.bin')!
	mut seen := false
	for _ in 0 .. 200 {
		snap := e.snapshot()
		if snap.items.len > 0 && snap.items[0].segments_total > 0 {
			seen = true
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert seen, 'the active row never reported segments'
	item := e.snapshot().items[0]
	assert item.segments_total >= 1, '${item.segments_total}'
	mut open := 0
	for seg in item.segments {
		if seg.active {
			open++
		}
	}
	assert open >= 1, 'a running transfer has an open segment'
	e.mu.lock()
	mut lp := e.progress[gid] or { transfer.new_live_progress() }
	lp.set_peers(3)
	e.mu.unlock()
	next := e.snapshot()
	assert next.items[0].peers == 3, '${next.items[0].peers}'
	e.shutdown(2000)
}

fn test_seed_admission_rule() {
	seedable(&Item{
		kind:   .torrent
		status: .complete
		name:   'ready'
	}) or { assert false, err.msg() }
	mut msg := ''
	seedable(&Item{
		kind:   .url
		status: .complete
		name:   'web'
	}) or { msg = err.msg() }
	assert msg.contains('torrent'), msg
	msg = ''
	seedable(&Item{
		kind:   .torrent
		status: .active
		name:   'busy'
	}) or { msg = err.msg() }
	assert msg.contains('not finished'), msg
}

fn test_reorder_moves_a_waiting_row() {
	mut e := new_engine(Config{
		dir:             scratch_dir('reorder')
		max_concurrent:  1
		fetcher_factory: veryslow_factory
	})
	_ := e.add_url('fake://first.bin')!
	b := e.add_url('fake://second.bin')!
	c := e.add_url('fake://third.bin')!
	e.mu.lock()
	before := e.queued.clone()
	e.mu.unlock()
	assert before == [b, c], '${before}'
	assert e.reorder(c, -1), 'move up'
	e.mu.lock()
	after := e.queued.clone()
	e.mu.unlock()
	assert after == [c, b], '${after}'
	assert !e.reorder(c, -1), 'the first waiting row cannot move up'
	e.shutdown(2000)
}

fn test_pause_and_immediate_resume_does_not_race_the_old_worker() {
	mut e := new_engine(Config{
		dir:             scratch_dir('pause-resume-race')
		max_concurrent:  3
		fetcher_factory: veryslow_factory
	})
	gid := e.add_url('fake://race.bin')!
	time.sleep(20 * time.millisecond)
	e.pause(gid)
	// The old worker is still sleeping in its fetches: starting a second one
	// now lets the old failure clobber the new run.
	e.resume(gid)
	mut status := Status.queued
	for _ in 0 .. 1000 {
		for it in e.snapshot().items {
			if it.id == gid {
				status = it.status
			}
		}
		if status == .complete || status == .failed {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert status == .complete, '${status}'
}
