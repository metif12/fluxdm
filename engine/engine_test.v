module engine

import mahdirir.fluxdl.checksum
import mahdirir.fluxdl.plan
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

fn test_contiguous_prefix() {
	assert contiguous_prefix([]) == 0
	assert contiguous_prefix([ByteRange{ first: 0, last: 9 }]) == 10
	assert contiguous_prefix([ByteRange{ first: 20, last: 29 }, ByteRange{ first: 0, last: 9 }]) == 10
	assert contiguous_prefix([ByteRange{ first: 0, last: 9 }, ByteRange{ first: 10, last: 19 }]) == 20
	assert contiguous_prefix([ByteRange{ first: 5, last: 9 }]) == 0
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
	e.remove(gid, true)
	assert e.snapshot().items.len == 0, 'the row is gone'
	assert !os.exists(os.join_path(dir, 'remove.bin')), 'the file is gone'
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
	assert !os.exists(path), 'the file is gone'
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
