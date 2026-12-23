module main

import mahdirir.termkit
import mahdirir.termkit.widgets
import mahdirir.fluxdl.link
import engine
import os
import time

// Focus is the pane that owns ordinary keys.
enum Focus {
	queue
	input
}

// Model is the MVU state. It owns the engine handle and the last snapshot;
// worker threads never touch it, they only update the engine.
struct Model {
mut:
	engine       &engine.Engine = unsafe { nil }
	snap         engine.Snapshot
	input        widgets.TextInput
	filter_input widgets.TextInput
	help         widgets.Help
	selected     int
	focus        Focus
	adding       bool
	filter       string
	filtering    bool
	show_help    bool
	status       string
	width        int = 80
	height       int = 24
	prev_done    map[string]i64
	speeds       map[string]f64
	last_tick    i64
	session      string
}

// tick_msg is the polling tick: the UI reads one engine snapshot per tick.
fn tick_msg(_at i64) termkit.Msg {
	return termkit.TickMsg{ id: 1, at: 0 }
}

fn (mut m Model) init() termkit.Cmd {
	m.input = widgets.TextInput{ prompt: 'URL: ' }
	m.input.blur()
	m.filter_input = widgets.TextInput{ prompt: 'filter: ' }
	m.filter_input.blur()
	m.help.bindings = [
		widgets.Binding{ key: 'a', description: 'add URL, torrent or magnet' },
		widgets.Binding{ key: '/', description: 'filter the queue' },
		widgets.Binding{ key: 'p', description: 'pause / resume' },
		widgets.Binding{ key: 'x', description: 'remove row' },
		widgets.Binding{ key: 'X', description: 'remove row and file' },
		widgets.Binding{ key: 'r', description: 'retry' },
		widgets.Binding{ key: 'j/k', description: 'move selection' },
		widgets.Binding{ key: '?', description: 'toggle help' },
		widgets.Binding{ key: 'q', description: 'quit' },
	]
	m.prev_done = map[string]i64{}
	m.speeds = map[string]f64{}
	m.last_tick = time.now().unix_milli()
	if m.engine != unsafe { nil } && m.session != '' {
		mut eng := m.engine
		restored := eng.load_session(m.session)
		if restored > 0 {
			m.status = 'restored ${restored} download(s)'
		}
	}
	m.refresh()
	return termkit.every(1, 200 * time.millisecond, tick_msg)
}

// refresh copies one engine snapshot and derives per-row speed from the
// difference to the previous tick. Only the UI thread runs this.
fn (mut m Model) refresh() {
	if m.engine == unsafe { nil } {
		return
	}
	mut eng := m.engine
	m.snap = eng.snapshot()
	m.clamp_selection()
	now := time.now().unix_milli()
	elapsed := f64(now - m.last_tick) / 1000.0
	if elapsed > 0 {
		for item in m.snap.items {
			previous := m.prev_done[item.id] or { item.done }
			mut speed := m.speeds[item.id] or { f64(0) }
			delta := item.done - previous
			if item.status == .active && delta >= 0 {
				instant := f64(delta) / elapsed
				speed = if speed == 0 { instant } else { speed * 0.7 + instant * 0.3 }
			} else {
				speed = 0
			}
			m.speeds[item.id] = speed
			m.prev_done[item.id] = item.done
		}
	}
	m.last_tick = now
}

// visible_items applies the current filter to the queue snapshot.
fn (m &Model) visible_items() []engine.ItemSnapshot {
	needle := m.filter.to_lower()
	if needle == '' {
		return m.snap.items
	}
	mut out := []engine.ItemSnapshot{}
	for item in m.snap.items {
		if item.name.to_lower().contains(needle) || item.uri.to_lower().contains(needle)
			|| item.status.label().contains(needle) {
			out << item
		}
	}
	return out
}

// clamp_selection keeps the cursor inside the filtered list.
fn (mut m Model) clamp_selection() {
	n := m.visible_items().len
	if n == 0 {
		m.selected = 0
	} else if m.selected >= n {
		m.selected = n - 1
	}
}

// selected_item returns the row under the cursor.
fn (m &Model) selected_item() ?engine.ItemSnapshot {
	items := m.visible_items()
	if m.selected < 0 || m.selected >= items.len {
		return none
	}
	return items[m.selected]
}

// queue_start is the screen line of the first queue row: one header line and
// one blank line above it. Mouse hit-testing and rendering share it.
const queue_start = 2

// queue_height is how many rows fit between the header and the details.
fn (m &Model) queue_height() int {
	h := m.height - 7
	return if h > 3 { h } else { 3 }
}

// queue_start_index is the first item drawn when the selection is scrolled.
fn (m &Model) queue_start_index(height int) int {
	return if m.selected >= height { m.selected - height + 1 } else { 0 }
}

fn (mut m Model) move(delta int) {
	n := m.visible_items().len
	if n == 0 {
		m.selected = 0
		return
	}
	m.selected += delta
	if m.selected < 0 {
		m.selected = 0
	}
	if m.selected >= n {
		m.selected = n - 1
	}
}

fn (mut m Model) submit_input() {
	raw := m.input.value.trim_space()
	if raw == '' {
		return
	}
	mut eng := m.engine
	eng.add(raw) or {
		m.status = err.msg()
		return
	}
	m.status = 'added ${raw}'
	m.input.value = ''
	m.input.position = 0
	m.adding = false
	m.input.blur()
	m.focus = .queue
	m.refresh()
}

fn (mut m Model) toggle_selected() {
	item := m.selected_item() or { return }
	mut eng := m.engine
	match item.status {
		.active, .queued {
			eng.pause(item.id)
		}
		.paused, .failed {
			eng.resume(item.id)
		}
		.complete {
			m.status = '${item.name} is already complete'
		}
		else {}
	}
	m.refresh()
}

fn (mut m Model) remove_selected(delete_file bool) {
	item := m.selected_item() or { return }
	mut eng := m.engine
	eng.remove(item.id, delete_file)
	m.status = if delete_file { 'removed and deleted ${item.name}' } else { 'removed ${item.name}' }
	m.refresh()
}

fn (mut m Model) retry_selected() {
	item := m.selected_item() or { return }
	mut eng := m.engine
	eng.retry(item.id)
	m.refresh()
}

// save_and_stop stops the workers first, then persists the queue: an active
// row's resume offset is only final after its worker has recorded it.
fn (mut m Model) save_and_stop() {
	if m.engine == unsafe { nil } {
		return
	}
	mut eng := m.engine
	eng.shutdown(2000)
	if m.session != '' {
		eng.save_session(m.session) or { m.status = 'session: ${err.msg()}' }
	}
}

fn (mut m Model) handle_input_key(msg termkit.KeyMsg) (termkit.Model, termkit.Cmd) {
	match msg.key {
		termkit.key_enter {
			m.submit_input()
			return m, termkit.no_cmd
		}
		termkit.key_esc {
			m.adding = false
			m.input.blur()
			m.focus = .queue
			return m, termkit.no_cmd
		}
		else {}
	}
	m.input.update(msg)
	return m, termkit.no_cmd
}

fn (mut m Model) handle_filter_key(msg termkit.KeyMsg) (termkit.Model, termkit.Cmd) {
	match msg.key {
		termkit.key_enter {
			m.filtering = false
			m.filter_input.blur()
			m.focus = .queue
			return m, termkit.no_cmd
		}
		termkit.key_esc {
			m.filtering = false
			m.filter = ''
			m.filter_input.value = ''
			m.filter_input.position = 0
			m.filter_input.blur()
			m.focus = .queue
			m.clamp_selection()
			return m, termkit.no_cmd
		}
		else {}
	}
	m.filter_input.update(msg)
	m.filter = m.filter_input.value
	m.clamp_selection()
	return m, termkit.no_cmd
}

fn (mut m Model) handle_queue_key(msg termkit.KeyMsg) (termkit.Model, termkit.Cmd) {
	match msg.key {
		'q' {
			m.save_and_stop()
			return m, termkit.quit()
		}
		'a' {
			m.adding = true
			m.focus = .input
			m.input.focus()
		}
		'/' {
			m.filtering = true
			m.focus = .input
			m.filter_input.focus()
		}
		'j', termkit.key_down {
			m.move(1)
		}
		'k', termkit.key_up {
			m.move(-1)
		}
		termkit.key_home {
			m.selected = 0
		}
		termkit.key_end {
			n := m.visible_items().len
			if n > 0 {
				m.selected = n - 1
			}
		}
		'p' {
			m.toggle_selected()
		}
		'x' {
			m.remove_selected(false)
		}
		'X' {
			m.remove_selected(true)
		}
		'r' {
			m.retry_selected()
		}
		'?' {
			m.show_help = !m.show_help
		}
		else {}
	}
	return m, termkit.no_cmd
}

fn (mut m Model) handle_mouse(msg termkit.MouseMsg) {
	match msg.action {
		.scroll {
			if msg.scroll == .up {
				m.move(-3)
			} else if msg.scroll == .down {
				m.move(3)
			}
		}
		.down {
			if msg.button != .left {
				return
			}
			row := msg.y - queue_start
			if row < 0 || row >= m.queue_height() {
				return
			}
			index := m.queue_start_index(m.queue_height()) + row
			if index >= 0 && index < m.visible_items().len {
				m.selected = index
			}
		}
		else {}
	}
}

fn (mut m Model) update(msg termkit.Msg) (termkit.Model, termkit.Cmd) {
	match msg {
		termkit.KeyMsg {
			if msg.kind != .press {
				return m, termkit.no_cmd
			}
			if m.adding {
				return m.handle_input_key(msg)
			}
			if m.filtering {
				return m.handle_filter_key(msg)
			}
			return m.handle_queue_key(msg)
		}
		termkit.TickMsg {
			m.refresh()
		}
		termkit.WindowSizeMsg {
			m.width = msg.width
			m.height = msg.height
		}
		termkit.MouseMsg {
			m.handle_mouse(msg)
		}
		termkit.InterruptMsg {
			m.save_and_stop()
		}
		else {}
	}
	return m, termkit.no_cmd
}

// check proves the fluxdl and termkit imports resolve without starting a TUI.
fn check() ! {
	url := 'https://example.com/archive.bin?token=abc'
	l := link.parse(url)!
	println('fluxdm check: ${link.safe_name(l.name)}')
}

// smoke downloads one URL with the real engine and reports the row. It exists
// so the HTTP path can be exercised without a terminal (CI, a local fixture).
fn smoke(url string) ! {
	dir := os.join_path(os.temp_dir(), 'fluxdm-smoke')
	os.mkdir_all(dir)!
	mut eng := engine.new_engine(engine.Config{
		dir:            dir
		max_concurrent: 1
	})
	gid := eng.add(url)!
	if !eng.wait_idle(120000) {
		return error('smoke: timed out')
	}
	snap := eng.snapshot()
	for item in snap.items {
		if item.id != gid {
			continue
		}
		println('${item.status} ${item.done}/${item.total} ${item.error}')
		println('file: ${item.path} (${os.file_size(item.path)} bytes)')
		if item.status != .complete {
			return error('smoke: ${item.status}')
		}
		return
	}
	return error('smoke: row disappeared')
}

fn main() {
	if os.args.contains('--version') {
		println('fluxdm 0.1.0')
		return
	}
	if os.args.contains('--check') {
		check() or {
			eprintln(err.msg())
			exit(1)
		}
		return
	}
	mut at := -1
	for i, arg in os.args {
		if arg == '--smoke' {
			at = i
			break
		}
	}
	if at >= 0 {
		if at + 1 >= os.args.len {
			eprintln('--smoke needs a URL')
			exit(2)
		}
		smoke(os.args[at + 1]) or {
			eprintln(err.msg())
			exit(1)
		}
		return
	}
	settings := load_settings()
	env_dir := os.getenv('FLUXDM_DIR')
	mut eng := engine.new_engine(engine.Config{
		dir:            if env_dir != '' { env_dir } else { settings.dir }
		max_concurrent: settings.max_concurrent
		connections:    settings.connections
		min_split:      settings.min_split
		speed_limit:    settings.speed_limit
	})
	session_path := engine.default_session_path()
	mut model := &Model{
		engine:  eng
		session: session_path
	}
	mut program := termkit.new_program(model, termkit.ProgramOpts{
		window_title: 'fluxdm'
	})
	program.run() or { eprintln(err.msg()) }
}
