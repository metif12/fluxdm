module engine

import mahdirir.fluxdl.plan
import mahdirir.fluxdl.transfer
import os
import time

// HistoryFetcher writes deterministic bytes at each segment's offset. Every
// _test.v file is its own binary, so this file carries its own fake instead of
// borrowing engine_test.v's.
struct HistoryFetcher {
	length i64 = 4096
	fail   bool
	cancel &transfer.Cancel = unsafe { nil }
}

fn (f HistoryFetcher) head(_url string) !transfer.Meta {
	return transfer.Meta{
		length: f.length
		ranges: true
	}
}

fn (f HistoryFetcher) fetch(_url string, seg plan.Segment, path string) !i64 {
	if f.cancel != unsafe { nil } {
		mut c := f.cancel
		if c.is_stopped() {
			return error('history fake: cancelled')
		}
	}
	if f.fail {
		return error('history fake: segment failed')
	}
	mut file := if os.exists(path) { os.open_file(path, 'r+b')! } else { os.create(path)! }
	file.seek(seg.first, .start)!
	file.write([]u8{len: int(seg.len())})!
	file.close()
	return seg.len()
}

fn history_ok_factory(_url string, _live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher {
	return &HistoryFetcher{ cancel: cancel }
}

fn history_bad_factory(_url string, _live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher {
	return &HistoryFetcher{
		fail:   true
		cancel: cancel
	}
}

// history_mixed_factory fails only the addresses that name a bad file, so one
// engine run can produce a complete row and a failed row.
fn history_mixed_factory(url string, _live &transfer.LiveProgress, cancel &transfer.Cancel) &transfer.Fetcher {
	if url.contains('bad') {
		return &HistoryFetcher{
			fail:   true
			cancel: cancel
		}
	}
	return &HistoryFetcher{ cancel: cancel }
}

fn history_scratch_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'fluxdm-engine-test', name)
	os.mkdir_all(dir) or {}
	return dir
}

// history_line builds one history file line with the seven fields in order.
fn history_line(status string, dir string, out string, uri string, total string, done string, err string) string {
	return [status, dir, out, uri, total, done, err].join('\t')
}

fn test_history_round_trip_restores_terminal_rows() {
	dir := history_scratch_dir('history-round-trip')
	path := os.join_path(dir, 'history.txt')
	mut e := new_engine(Config{
		dir:             dir
		history_path:    path
		max_concurrent:  1
		fetcher_factory: history_mixed_factory
	})
	e.add_url('fake://ok.bin')!
	e.add_url('fake://bad.bin')!
	mut finished := 0
	for _ in 0 .. 500 {
		s := e.snapshot()
		finished = s.items.filter(it.status == .complete || it.status == .failed).len
		if finished == 2 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert finished == 2, 'only ${finished} finished'
	before := e.snapshot()
	assert e.flush_history()!, 'the terminal rows must be written'
	assert !e.flush_history()!, 'a clean history must not be rewritten'
	assert os.exists(path)

	mut restored := new_engine(Config{
		dir:             dir
		history_path:    path
		max_concurrent:  1
		fetcher_factory: history_ok_factory
	})
	n := restored.load_history(path)
	assert n == 2, 'restored ${n}'
	after := restored.snapshot()
	assert after.active == 0, 'history rows must not start'
	assert after.queued == 0, 'history rows must not queue'
	assert after.items.len == 2
	for b in before.items {
		mut found := false
		for a in after.items {
			if a.uri != b.uri {
				continue
			}
			found = true
			assert a.status == b.status, '${a.uri}: ${a.status} != ${b.status}'
			assert a.total == b.total, '${a.uri}: ${a.total} != ${b.total}'
			assert a.done == b.done, '${a.uri}: ${a.done} != ${b.done}'
			assert a.error == b.error, '${a.uri}: ${a.error} != ${b.error}'
		}
		assert found, 'missing ${b.uri}'
	}
}

fn test_history_skips_malformed_lines() {
	dir := history_scratch_dir('history-malformed')
	path := os.join_path(dir, 'history.txt')
	lines := [
		history_line('complete', dir, 'a.bin', 'fake://a.bin', '4096', '4096', ''),
		'this is not a history row',
		history_line('failed', dir, 'b.bin', 'fake://b.bin', 'nope', '10', 'boom'),
		history_line('failed', dir, 'c.bin', 'fake://c.bin', '100', '20', 'boom'),
		history_line('complete', dir, 'd.bin', '', '5', '5', ''),
		history_line('complete', dir, 'e.bin', 'fake://e.bin', '-5', '5', ''),
		['complete', dir, 'f.bin', 'fake://f.bin', '5', '5'].join('\t'),
	]
	os.write_file(path, lines.join('\n') + '\n')!
	mut e := new_engine(Config{ dir: dir })
	n := e.load_history(path)
	assert n == 2, 'restored ${n}'
	snap := e.snapshot()
	assert snap.items.map(it.name) == ['a.bin', 'c.bin'], '${snap.items.map(it.name)}'
	assert snap.active == 0 && snap.queued == 0
}

fn test_history_keeps_the_newest_500_rows() {
	dir := history_scratch_dir('history-cap')
	path := os.join_path(dir, 'history.txt')
	mut lines := []string{}
	for i in 0 .. 520 {
		lines << history_line('complete', dir, 'row${i}.bin', 'fake://row${i}.bin', '100', '100', '')
	}
	os.write_file(path, lines.join('\n') + '\n')!
	mut e := new_engine(Config{ dir: dir })
	n := e.load_history(path)
	assert n == 500, 'restored ${n}'
	snap := e.snapshot()
	assert snap.items.len == 500
	assert snap.items[0].name == 'row20.bin', snap.items[0].name
	assert snap.items[499].name == 'row519.bin', snap.items[499].name
}

fn test_history_fields_are_sanitized() {
	line := encode_history_row(&Item{
		status: .failed
		dir:    'C:\\a\tb'
		out:    'x\ny'
		uris:   ['fake://e.bin']
		total:  10
		done:   5
		error:  'line one\nline two\tend'
	})
	assert line.split('\t').len == 7, 'a field must not add separators: ${line}'
	row := decode_history_row(line) or { panic('the sanitized line must decode') }
	assert row.error == 'line one line two end', row.error
	assert row.dir == 'C:\\a b', row.dir
}

fn test_history_load_twice_does_not_duplicate_rows() {
	dir := history_scratch_dir('history-dedupe-load')
	path := os.join_path(dir, 'history.txt')
	os.write_file(path, history_line('complete', dir, 'a.bin', 'fake://a.bin', '10', '10', '') + '\n')!
	mut e := new_engine(Config{
		dir:          dir
		history_path: path
	})
	assert e.load_history(path) == 1
	assert e.load_history(path) == 0, 'a restored row must not be duplicated'
	assert e.snapshot().items.len == 1
}

fn test_a_failed_row_is_not_duplicated_by_session_and_history() {
	dir := history_scratch_dir('history-dedupe')
	hist := os.join_path(dir, 'history.txt')
	sess := os.join_path(dir, 'session.txt')
	mut e := new_engine(Config{
		dir:             dir
		history_path:    hist
		max_concurrent:  1
		fetcher_factory: history_bad_factory
	})
	e.add_url('fake://fail.bin')!
	assert e.wait_idle(3000), 'the worker did not exit'
	assert e.flush_history()!
	e.save_session(sess)!

	mut restored := new_engine(Config{
		dir:             dir
		history_path:    hist
		max_concurrent:  1
		fetcher_factory: history_ok_factory
	})
	from_history := restored.load_history(hist)
	from_session := restored.load_session(sess)
	assert from_history == 1, 'history ${from_history}'
	assert from_session == 0, 'a failed row must not be queued from the session: ${from_session}'
	snap := restored.snapshot()
	assert snap.items.len == 1, 'the failed row is shown once: ${snap.items.len}'
	assert snap.items[0].status == .failed, '${snap.items[0].status}'
	assert snap.queued == 0
}

fn test_a_failed_history_row_can_be_retried() {
	dir := history_scratch_dir('history-retry')
	path := os.join_path(dir, 'history.txt')
	os.write_file(path, history_line('failed', dir, 'retry.bin', 'fake://retry.bin', '4096', '0',
		'fake: segment failed') + '\n')!
	mut e := new_engine(Config{
		dir:             dir
		history_path:    path
		max_concurrent:  1
		fetcher_factory: history_ok_factory
	})
	assert e.load_history(path) == 1
	snap := e.snapshot()
	assert snap.items[0].status == .failed, '${snap.items[0].status}'
	gid := snap.items[0].id
	e.resume(gid)
	assert e.wait_idle(3000), 'the retried worker did not exit'
	final := e.snapshot()
	assert final.items[0].status == .complete, '${final.items[0].status}'
	assert final.items[0].done == 4096, '${final.items[0].done}'
	assert e.flush_history()!
	written := os.read_file(path)!
	assert written.starts_with('complete\t'), written
}
