module main

import engine
import mahdirir.fluxdl.plan
import mahdirir.fluxdl.transfer
import mahdirir.termkit
import os
import term
import time

// ModelFetcher is a deterministic transport for driving the MVU loop without
// a network. The delay keeps rows active long enough to act on them.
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
	return &ModelFetcher{ delay_ms: 300 }
}

fn model_test_dir() string {
	dir := os.join_path(os.temp_dir(), 'fluxdm-model-test')
	os.mkdir_all(dir) or {}
	return dir
}

fn new_test_model() &Model {
	mut eng := engine.new_engine(engine.Config{
		dir:             model_test_dir()
		max_concurrent:  3
		fetcher_factory: model_factory
	})
	return &Model{
		engine: eng
	}
}

fn start(m &Model) &termkit.Program {
	mut p := termkit.new_program(m, termkit.ProgramOpts{ without_renderer: true })
	p.dispatch(m.init())
	p.process_queue()
	return &p
}

fn press(mut p termkit.Program, key string) {
	p.send(termkit.KeyMsg{ key: key })
	p.process_queue()
}

fn type_text(mut p termkit.Program, text string) {
	for ch in text.runes() {
		p.send(termkit.KeyMsg{ key: ch.str(), utf8: ch.str() })
	}
	p.process_queue()
}

fn test_add_queues_and_selects_the_new_row() {
	mut m := new_test_model()
	mut p := start(m)
	press(mut p, 'a')
	assert m.adding, 'a opens the add panel'
	type_text(mut p, 'fake://one.bin')
	press(mut p, termkit.key_enter)
	assert !m.adding, 'enter closes the add panel'
	assert m.snap.items.len == 1, '${m.snap.items.len}'
	item := m.selected_item() or { panic('no selection') }
	assert item.name == 'one.bin', item.name
	assert m.section == .active, '${m.section}'
}

fn test_filter_narrows_and_esc_clears() {
	mut m := new_test_model()
	mut eng := m.engine
	eng.add_url('fake://alpha.bin')!
	eng.add_url('fake://beta.bin')!
	eng.add_url('fake://gamma.bin')!
	mut p := start(m)
	press(mut p, '/')
	type_text(mut p, 'beta')
	assert m.visible_items().len == 1, '${m.visible_items().len}'
	press(mut p, termkit.key_esc)
	assert m.visible_items().len == 3, '${m.visible_items().len}'
}

fn test_section_keys_and_rail_navigation() {
	mut m := new_test_model()
	mut p := start(m)
	press(mut p, '4')
	assert m.section == .done, '${m.section}'
	assert m.visible_items().len == 0
	press(mut p, '1')
	assert m.section == .active, '${m.section}'
	// Rail focus is the default, so j moves to the next section.
	press(mut p, 'j')
	assert m.section == .waiting, '${m.section}'
}

fn test_pause_and_resume_selected() {
	mut m := new_test_model()
	mut eng := m.engine
	eng.add_url('fake://slow.bin')!
	mut p := start(m)
	press(mut p, termkit.key_tab)
	item := m.selected_item() or { panic('no selection') }
	id := item.id
	press(mut p, 'p')
	mut status := engine.Status.queued
	for it in m.snap.items {
		if it.id == id {
			status = it.status
		}
	}
	assert status == .paused, '${status}'
	// Paused lives in its own section now.
	press(mut p, '3')
	press(mut p, 'p')
	for it in m.snap.items {
		if it.id == id {
			status = it.status
		}
	}
	assert status in [.queued, .active], '${status}'
}

fn test_remove_active_needs_confirmation() {
	mut m := new_test_model()
	mut eng := m.engine
	eng.add_url('fake://victim.bin')!
	mut p := start(m)
	press(mut p, termkit.key_tab)
	press(mut p, 'x')
	assert m.pending != none, 'an active row asks first'
	press(mut p, 'n')
	assert m.pending == none
	assert m.snap.items.len == 1, '${m.snap.items.len}'
	press(mut p, 'x')
	press(mut p, 'y')
	assert m.snap.items.len == 0, '${m.snap.items.len}'
}

fn test_sort_cycles_through_every_mode() {
	mut m := new_test_model()
	mut p := start(m)
	assert m.sort == .added
	press(mut p, 's')
	assert m.sort == .name
	press(mut p, 's')
	assert m.sort == .size
	press(mut p, 's')
	assert m.sort == .speed
	press(mut p, 's')
	assert m.sort == .added
}

fn test_view_wide_and_narrow() {
	mut m := new_test_model()
	_ := m.init()
	m.width = 100
	m.height = 30
	wide := m.view()
	assert wide.contains('fluxdm v0.2.0'), wide
	assert wide.contains('Active'), wide
	assert wide.contains('a add'), wide
	m.width = 60
	narrow := m.view()
	assert narrow.contains('[Active'), narrow
}

fn test_mouse_selects_a_list_row_and_a_rail_section() {
	mut m := new_test_model()
	mut eng := m.engine
	eng.add_url('fake://m0.bin')!
	eng.add_url('fake://m1.bin')!
	mut p := start(m)
	// Wide layout: body starts at line 2, the list starts at column 23.
	p.send(termkit.MouseMsg{ x: 30, y: 3, button: .left, action: .down })
	p.process_queue()
	assert m.selected == 1, '${m.selected}'
	// Rail row 1 is Waiting.
	p.send(termkit.MouseMsg{ x: 5, y: 3, button: .left, action: .down })
	p.process_queue()
	assert m.section == .waiting, '${m.section}'
}

fn test_reorder_follows_the_row() {
	mut eng := engine.new_engine(engine.Config{
		dir:             model_test_dir()
		max_concurrent:  1
		fetcher_factory: model_factory
	})
	_ := eng.add_url('fake://first.bin')!
	eng.add_url('fake://second.bin')!
	eng.add_url('fake://third.bin')!
	mut m := &Model{ engine: eng }
	mut p := start(m)
	press(mut p, '2')
	press(mut p, termkit.key_tab)
	assert m.visible_items().len == 2, '${m.visible_items().len}'
	press(mut p, 'j')
	selected := m.selected_item() or { panic('no selection') }
	press(mut p, 'K')
	names := m.visible_items().map(it.name)
	assert names[0] == selected.name, '${names}'
}

fn test_clear_finished_rows() {
	mut m := new_test_model()
	mut eng := m.engine
	eng.add_url('fake://done.bin')!
	mut p := start(m)
	mut complete := false
	for _ in 0 .. 500 {
		p.send(termkit.TickMsg{ id: 1 })
		p.process_queue()
		if m.snap.items.len > 0 && m.snap.items[0].status == .complete {
			complete = true
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert complete, 'the fake download did not finish'
	press(mut p, 'c')
	assert m.snap.items.len == 0, '${m.snap.items.len}'
}

fn test_open_target_only_returns_existing_paths() {
	dir := model_test_dir()
	file := os.join_path(dir, 'open-me.bin')
	os.write_file(file, 'x') or { panic(err.msg()) }
	assert open_target(file, false) or { '' } == file
	assert open_target(file, true) or { '' } == dir
	assert open_target(os.join_path(dir, 'missing.bin'), false) == none
}

fn test_details_show_the_segment_and_peer_view() {
	mut m := new_test_model()
	m.width = 100
	m.height = 30
	m.snap = engine.Snapshot{
		items: [
			engine.ItemSnapshot{
				id:             'g1'
				kind:           .url
				uri:            'fake://seg.bin'
				name:           'seg.bin'
				status:         .active
				total:          100
				done:           50
				error:          ''
				path:           'C:\\tmp\\seg.bin'
				segments_total: 3
				segments_done:  1
				peers:          4
				seeds:          2
				uploaded:       2048
				segments:       [
					transfer.SegmentSnapshot{
						first:  0
						last:   9
						done:   10
						closed: true
					},
					transfer.SegmentSnapshot{
						first:  10
						last:   19
						done:   5
						active: true
					},
					transfer.SegmentSnapshot{
						first: 20
						last:  29
					},
				]
			},
		]
	}
	m.selected = 0
	view := m.view()
	assert view.contains('segments 1/3 done · 1 open'), view
	assert view.contains('peers 4 · seeds 2 · up 2.0KiB'), view
	assert view.contains('████'), 'a closed segment is a full cell: ${view}'
	assert view.contains('▓'), 'an active segment has a fill: ${view}'
}

fn test_segment_bar_adds_a_tail_when_it_does_not_fit() {
	mut m := new_test_model()
	m.width = 34
	mut segs := []transfer.SegmentSnapshot{}
	for i in 0 .. 20 {
		segs << transfer.SegmentSnapshot{
			first:  i64(i) * 10
			last:   i64(i) * 10 + 9
			closed: true
		}
	}
	bar := m.segment_bar(segs)
	assert bar.contains('+'), 'a long segment list ends in a +N tail: ${bar}'
	assert term.printable_len(bar) <= m.width, 'the bar fits the width: ${term.printable_len(bar)}'
}

fn test_seed_key_rejects_a_non_torrent_row() {
	mut m := new_test_model()
	mut eng := m.engine
	eng.add_url('fake://seedme.bin')!
	mut p := start(m)
	press(mut p, 'S')
	assert m.status.contains('only .torrent'), m.status
}

fn test_marks_apply_actions_in_bulk() {
	mut m := new_test_model()
	mut eng := m.engine
	eng.add_url('fake://b0.bin')!
	eng.add_url('fake://b1.bin')!
	eng.add_url('fake://b2.bin')!
	mut p := start(m)
	press(mut p, termkit.key_tab)
	press(mut p, 'v')
	press(mut p, 'v')
	assert m.marked.len == 2, '${m.marked.len}'
	press(mut p, 'p')
	for item in m.snap.items {
		if item.name in ['b0.bin', 'b1.bin'] {
			assert item.status == .paused, '${item.name}: ${item.status}'
		}
	}
	press(mut p, 'V')
	assert m.marked.len == 0
}

fn test_log_pane_records_events() {
	mut m := new_test_model()
	mut eng := m.engine
	eng.add_url('fake://logged.bin')!
	mut p := start(m)
	press(mut p, termkit.key_tab)
	press(mut p, 'p')
	assert m.events.len > 0, '${m.events}'
	last := m.events[m.events.len - 1]
	press(mut p, 'L')
	view := m.view()
	assert view.contains('log (L to close)'), view
	assert view.contains(last), view
	press(mut p, 'L')
	assert !m.view().contains('log (L to close)')
}
