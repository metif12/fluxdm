module main

import mahdirir.fluxdl.plan
import mahdirir.fluxdl.transfer
import mahdirir.termkit
import engine
import os
import time

// ModelFetcher is a deterministic transport for driving the MVU loop without
// a network. The delay keeps a row active long enough to pause it.
struct ModelFetcher {
	length   i64 = 4096
	delay_ms int
}

fn (f ModelFetcher) head(_url string) !transfer.Meta {
	return transfer.Meta{
		length: f.length
		ranges: true
	}
}

fn (f ModelFetcher) fetch(_url string, seg plan.Segment, path string) !i64 {
	if f.delay_ms > 0 {
		time.sleep(f.delay_ms * time.millisecond)
	}
	mut file := if os.exists(path) { os.open_file(path, 'r+b')! } else { os.create(path)! }
	file.seek(seg.first, .start)!
	file.write([]u8{len: int(seg.len())})!
	file.close()
	return seg.len()
}

fn model_factory(_url string, _live &transfer.LiveProgress, _cancel &transfer.Cancel) &transfer.Fetcher {
	return &ModelFetcher{ delay_ms: 100 }
}

fn model_test_dir() string {
	dir := os.join_path(os.temp_dir(), 'fluxdm-model-test')
	os.mkdir_all(dir) or {}
	return dir
}

fn test_add_mode_queues_and_pauses() {
	mut eng := engine.new_engine(engine.Config{
		dir:             model_test_dir()
		max_concurrent:  1
		fetcher_factory: model_factory
	})
	mut m := &Model{ engine: eng }
	mut p := termkit.new_program(m, termkit.ProgramOpts{ without_renderer: true })
	p.dispatch(m.init())
	p.process_queue()
	p.send(termkit.KeyMsg{ key: 'a' })
	p.process_queue()
	assert m.adding, 'a enters add mode'
	for ch in 'fake://one.bin'.runes() {
		p.send(termkit.KeyMsg{ key: ch.str(), utf8: ch.str() })
	}
	p.process_queue()
	p.send(termkit.KeyMsg{ key: termkit.key_enter })
	p.process_queue()
	assert !m.adding, 'enter leaves add mode'
	assert m.snap.items.len == 1, '${m.snap.items.len}'
	assert m.snap.items[0].name == 'one.bin', m.snap.items[0].name
	p.send(termkit.KeyMsg{ key: 'p' })
	p.process_queue()
	assert m.snap.items[0].status == .paused, '${m.snap.items[0].status}'
	p.send(termkit.KeyMsg{ key: 'p' })
	p.process_queue()
	assert m.snap.items[0].status in [.queued, .active], '${m.snap.items[0].status}'
	for i in 0 .. 500 {
		p.send(termkit.TickMsg{ id: 1 })
		p.process_queue()
		if m.snap.items[0].status == .complete {
			break
		}
		if i % 50 == 0 {
			println('debug tick ${i}: status=${m.snap.items[0].status} done=${m.snap.items[0].done} active=${m.snap.active} queued=${m.snap.queued}')
		}
		time.sleep(10 * time.millisecond)
	}
	assert m.snap.items[0].status == .complete, '${m.snap.items[0].status}'
}

fn test_view_renders_header_and_empty_state() {
	mut eng := engine.new_engine(engine.Config{ dir: model_test_dir() })
	mut m := &Model{ engine: eng }
	_ := m.init()
	view := m.view()
	assert view.contains('fluxdm 0.1.0'), view
	assert view.contains('no downloads yet'), view
}

fn test_mouse_selects_a_row_and_scrolls() {
	mut eng := engine.new_engine(engine.Config{
		dir:             model_test_dir()
		max_concurrent:  1
		fetcher_factory: model_factory
	})
	eng.add_url('fake://m0.bin')!
	eng.add_url('fake://m1.bin')!
	eng.add_url('fake://m2.bin')!
	mut m := &Model{ engine: eng }
	mut p := termkit.new_program(m, termkit.ProgramOpts{ without_renderer: true })
	p.dispatch(m.init())
	p.process_queue()
	p.send(termkit.TickMsg{ id: 1 })
	p.process_queue()
	assert m.snap.items.len == 3, '${m.snap.items.len}'
	p.send(termkit.MouseMsg{ y: 3, button: .left, action: .down })
	p.process_queue()
	assert m.selected == 1, '${m.selected}'
	p.send(termkit.MouseMsg{ action: .scroll, scroll: .down })
	p.process_queue()
	assert m.selected == 2, '${m.selected}'
}

fn test_filter_narrows_the_queue_and_actions_target_it() {
	mut eng := engine.new_engine(engine.Config{
		dir:             model_test_dir()
		max_concurrent:  1
		fetcher_factory: model_factory
	})
	eng.add_url('fake://m0.bin')!
	eng.add_url('fake://m1.bin')!
	eng.add_url('fake://m2.bin')!
	mut m := &Model{ engine: eng }
	mut p := termkit.new_program(m, termkit.ProgramOpts{ without_renderer: true })
	p.dispatch(m.init())
	p.process_queue()
	p.send(termkit.TickMsg{ id: 1 })
	p.process_queue()
	assert m.visible_items().len == 3, '${m.visible_items().len}'
	p.send(termkit.KeyMsg{ key: '/' })
	p.process_queue()
	assert m.filtering, 'slash starts filtering'
	for ch in 'm1'.runes() {
		p.send(termkit.KeyMsg{ key: ch.str(), utf8: ch.str() })
	}
	p.process_queue()
	assert m.visible_items().len == 1, '${m.visible_items().len}'
	assert m.visible_items()[0].name == 'm1.bin', m.visible_items()[0].name
	p.send(termkit.KeyMsg{ key: termkit.key_enter })
	p.process_queue()
	assert !m.filtering
	p.send(termkit.KeyMsg{ key: 'p' })
	p.process_queue()
	item := m.selected_item() or { panic('no selection') }
	assert item.status == .paused, '${item.status}'
	p.send(termkit.KeyMsg{ key: '/' })
	p.send(termkit.KeyMsg{ key: termkit.key_esc })
	p.process_queue()
	assert m.visible_items().len == 3, '${m.visible_items().len}'
}
