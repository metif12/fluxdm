module main

import engine
import mahdirir.fluxdl.link
import mahdirir.termkit
import mahdirir.termkit.widgets
import os
import time

const app_name = 'fluxdm'
const app_version = '0.2.0'
// rail_width is the section sidebar's column count on wide terminals.
const rail_width = 22

// Focus is the pane that owns navigation keys.
enum Focus {
	rail
	list
}

// Section is the rail category a row belongs to.
enum Section {
	active
	waiting
	paused
	done
	error
}

// SortMode is cycled with `s`.
enum SortMode {
	added
	name
	size
	speed
}

// PendingRemove is a destructive action waiting for y/d/n.
struct PendingRemove {
	ids   []string
	label string
}

// Model is the MVU state. The engine is shared with workers; everything else
// is owned by the UI thread.
struct Model {
mut:
	engine         &engine.Engine = unsafe { nil }
	snap           engine.Snapshot
	section        Section = .active
	focus          Focus   = .rail
	selected       int
	sort           SortMode = .added
	input          widgets.TextInput
	filter_input   widgets.TextInput
	adding         bool
	filtering      bool
	filter         string
	show_help      bool
	status         string
	width          int = 80
	height         int = 24
	prev_done      map[string]i64
	speeds         map[string]f64
	speed_history  []f64
	last_tick      i64
	session        string
	history        string
	settings       Settings
	settings_panel SettingsPanel
	pending        ?PendingRemove
	marked         map[string]bool
	events         []string
	show_log       bool
	last_status    map[string]engine.Status
}

// tick_msg is the polling tick: one engine snapshot per tick.
fn tick_msg(_at i64) termkit.Msg {
	return termkit.TickMsg{ id: 1, at: 0 }
}

fn all_sections() []Section {
	return [.active, .waiting, .paused, .done, .error]
}

fn section_of(status engine.Status) Section {
	return match status {
		.active { .active }
		.queued { .waiting }
		.paused { .paused }
		.complete { .done }
		.failed { .error }
		.removed { .done }
	}
}

fn (s Section) title() string {
	return match s {
		.active { 'Active' }
		.waiting { 'Waiting' }
		.paused { 'Paused' }
		.done { 'Done' }
		.error { 'Error' }
	}
}

fn (mut m Model) init() termkit.Cmd {
	m.input = widgets.TextInput{ prompt: 'URL: ' }
	m.input.blur()
	m.filter_input = widgets.TextInput{ prompt: 'filter: ' }
	m.filter_input.blur()
	m.prev_done = map[string]i64{}
	m.speeds = map[string]f64{}
	m.marked = map[string]bool{}
	m.last_status = map[string]engine.Status{}
	m.last_tick = time.now().unix_milli()
	if m.engine != unsafe { nil } {
		mut eng := m.engine
		if m.session != '' {
			restored := eng.load_session(m.session)
			if restored > 0 {
				m.status = 'restored ${restored} download(s)'
			}
		}
		if m.history != '' {
			historical := eng.load_history(m.history)
			if historical > 0 {
				m.status = 'restored ${historical} history row(s)'
			}
		}
	}
	m.refresh()
	return termkit.every(1, 200 * time.millisecond, tick_msg)
}

// log_event appends to the bounded event log shown by `L`.
fn (mut m Model) log_event(text string) {
	m.events << text
	if m.events.len > 200 {
		m.events.delete(0)
	}
}

// refresh copies one engine snapshot, derives speed per row and keeps a short
// global speed history for the sparkline.
fn (mut m Model) refresh() {
	if m.engine == unsafe { nil } {
		return
	}
	mut eng := m.engine
	m.snap = eng.snapshot()
	m.clamp_selection()
	now := time.now().unix_milli()
	elapsed := f64(now - m.last_tick) / 1000.0
	mut total := f64(0)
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
			total += speed
			previous_status := m.last_status[item.id] or { item.status }
			if item.status != previous_status
				&& (item.status == .complete || item.status == .failed) {
				m.log_event('${item.name}: ${item.status.label()}')
			}
			m.last_status[item.id] = item.status
		}
	}
	m.speed_history << total
	if m.speed_history.len > 30 {
		m.speed_history.delete(0)
	}
	m.last_tick = now
	eng.flush_history() or { m.status = 'history: ${err.msg()}' }
}

// total_speed is the sum of the smoothed per-row speeds.
fn (m &Model) total_speed() f64 {
	mut total := f64(0)
	for _, speed in m.speeds {
		total += speed
	}
	return total
}

fn (m &Model) section_count(s Section) int {
	mut n := 0
	for item in m.snap.items {
		if section_of(item.status) == s {
			n++
		}
	}
	return n
}

// visible_items applies the section, the filter and the sort.
fn (m &Model) visible_items() []engine.ItemSnapshot {
	needle := m.filter.to_lower()
	mut out := []engine.ItemSnapshot{}
	for item in m.snap.items {
		if section_of(item.status) != m.section {
			continue
		}
		if needle != '' && !item.name.to_lower().contains(needle)
			&& !item.uri.to_lower().contains(needle) && !item.status.label().contains(needle) {
			continue
		}
		out << item
	}
	match m.sort {
		.added {}
		.name {
			out.sort(a.name.to_lower() < b.name.to_lower())
		}
		.size {
			out.sort(a.total > b.total)
		}
		.speed {
			mut sorted := []engine.ItemSnapshot{}
			for item in out {
				s := m.speeds[item.id] or { f64(0) }
				mut at := sorted.len
				for i, cur in sorted {
					if s > (m.speeds[cur.id] or { f64(0) }) {
						at = i
						break
					}
				}
				sorted.insert(at, item)
			}
			out = sorted.clone()
		}
	}
	if m.sort == .added && (m.section == .done || m.section == .error) {
		out.reverse()
	}
	return out
}

fn (mut m Model) clamp_selection() {
	n := m.visible_items().len
	if n == 0 {
		m.selected = 0
		return
	}
	if m.selected >= n {
		m.selected = n - 1
	}
	if m.selected < 0 {
		m.selected = 0
	}
}

fn (m &Model) selected_item() ?engine.ItemSnapshot {
	items := m.visible_items()
	if m.selected < 0 || m.selected >= items.len {
		return none
	}
	return items[m.selected]
}

fn (m &Model) item_by_id(id string) ?engine.ItemSnapshot {
	for item in m.snap.items {
		if item.id == id {
			return item
		}
	}
	return none
}

fn (mut m Model) select_id(id string) {
	for i, item in m.visible_items() {
		if item.id == id {
			m.selected = i
			return
		}
	}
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

fn (mut m Model) switch_section(s Section) {
	if m.section == s {
		return
	}
	m.section = s
	m.selected = 0
}

fn (mut m Model) cycle_section(delta int) {
	sections := all_sections()
	mut at := 0
	for i, s in sections {
		if s == m.section {
			at = i
		}
	}
	at = (at + delta + sections.len) % sections.len
	m.switch_section(sections[at])
}

fn (mut m Model) submit_input() {
	raw := m.input.value.trim_space()
	if raw == '' {
		return
	}
	mut eng := m.engine
	gid := eng.add(raw) or {
		m.status = err.msg()
		return
	}
	m.status = 'added ${raw}'
	m.log_event('added ${raw}')
	m.input.value = ''
	m.input.position = 0
	m.adding = false
	m.input.blur()
	m.focus = .list
	m.refresh()
	if item := m.item_by_id(gid) {
		m.section = section_of(item.status)
	}
	m.select_id(gid)
}

// targets returns the marked rows, or the row under the cursor when none is
// marked, so every action works the same in single and bulk mode.
fn (m &Model) targets() []engine.ItemSnapshot {
	mut out := []engine.ItemSnapshot{}
	for item in m.snap.items {
		if m.marked[item.id] or { false } {
			out << item
		}
	}
	if out.len == 0 {
		if item := m.selected_item() {
			out << item
		}
	}
	return out
}

// mark_selected toggles a mark and steps down, so marking a run is v v v.
fn (mut m Model) mark_selected() {
	item := m.selected_item() or { return }
	if m.marked[item.id] or { false } {
		m.marked.delete(item.id)
	} else {
		m.marked[item.id] = true
	}
	m.move(1)
}

fn (mut m Model) toggle_targets() {
	targets := m.targets()
	mut eng := m.engine
	mut paused := 0
	mut resumed := 0
	for item in targets {
		match item.status {
			.active, .queued {
				eng.pause(item.id)
				paused++
			}
			.paused, .failed {
				eng.resume(item.id)
				resumed++
			}
			else {}
		}
	}
	if paused > 0 {
		m.log_event('paused ${paused} row(s)')
	}
	if resumed > 0 {
		m.log_event('resumed ${resumed} row(s)')
	}
	m.refresh()
}

fn (mut m Model) retry_targets() {
	targets := m.targets()
	mut eng := m.engine
	mut n := 0
	for item in targets {
		if item.status == .failed || item.status == .paused {
			eng.retry(item.id)
			n++
		}
	}
	m.status = if n > 0 { 'retrying ${n} row(s)' } else { 'nothing to retry' }
	if n > 0 {
		m.log_event(m.status)
	}
	m.refresh()
}

// reorder_selected moves a waiting row and keeps the cursor on it.
fn (mut m Model) reorder_selected(delta int) {
	item := m.selected_item() or { return }
	mut eng := m.engine
	if eng.reorder(item.id, delta) {
		m.log_event('moved ${item.name}')
		m.refresh()
		m.select_id(item.id)
	} else {
		m.status = 'cannot move ${item.name}'
	}
}

// toggle_seed starts or stops serving the selected completed torrents.
fn (mut m Model) toggle_seed() {
	targets := m.targets()
	mut eng := m.engine
	mut started := 0
	mut stopped := 0
	for item in targets {
		if item.seeding {
			eng.stop_seed(item.id)
			stopped++
			m.log_event('stopping seed: ${item.name}')
		} else {
			eng.seed(item.id) or {
				m.status = err.msg()
				continue
			}
			started++
			m.log_event('seeding: ${item.name}')
		}
	}
	if started > 0 {
		m.status = 'seeding ${started} torrent(s)'
	}
	if stopped > 0 {
		m.status = 'stopped seeding ${stopped} torrent(s)'
	}
	m.refresh()
}

// clear_finished drops Done and Error rows; files stay on disk.
fn (mut m Model) clear_finished() {
	mut eng := m.engine
	ids := m.snap.items.filter(it.status == .complete || it.status == .failed).map(it.id)
	for id in ids {
		eng.remove(id, false)
		m.marked.delete(id)
	}
	m.status = 'cleared ${ids.len} finished row(s)'
	m.log_event(m.status)
	m.refresh()
}

// open_target is the path an open action may use: the file itself, or its
// folder, and only when it exists.
fn open_target(path string, folder bool) ?string {
	target := if folder { os.dir(path) } else { path }
	if !os.exists(target) {
		return none
	}
	return target
}

// spawn_open hands a path to the platform's opener without suspending the TUI.
fn spawn_open(path string) {
	mut program := ''
	$if windows {
		program = 'explorer.exe'
	}
	$if macos {
		program = 'open'
	}
	$if linux {
		program = 'xdg-open'
	}
	if program == '' {
		return
	}
	mut process := os.new_process(program)
	process.set_args([path])
	process.run()
	process.wait()
	process.close()
}

fn (mut m Model) open_selected(folder bool) {
	item := m.selected_item() or { return }
	target := open_target(item.path, folder) or {
		m.status = 'nothing to open yet'
		return
	}
	spawn_open(target)
	m.status = 'opened ${target}'
}

// apply_settings persists the panel's result and updates the running engine's
// limits. The directory applies to downloads added from now on.
fn (mut m Model) apply_settings(s Settings) {
	m.settings = s
	save_settings(s) or {
		m.status = 'settings: ${err.msg()}'
		return
	}
	mut eng := m.engine
	eng.config.dir = s.dir
	eng.config.max_concurrent = s.max_concurrent
	eng.config.connections = s.connections
	eng.config.min_split = s.min_split
	eng.config.speed_limit = s.speed_limit
	m.status = 'settings saved'
	m.log_event(m.status)
}

fn (mut m Model) request_remove(delete_file bool) {
	targets := m.targets()
	if targets.len == 0 {
		return
	}
	mut busy := false
	for item in targets {
		if item.status == .active || item.status == .queued {
			busy = true
		}
	}
	if busy {
		m.pending = PendingRemove{
			ids:   targets.map(it.id)
			label: if targets.len == 1 { targets[0].name } else { '${targets.len} rows' }
		}
		return
	}
	m.do_remove(targets.map(it.id), delete_file)
}

fn (mut m Model) do_remove(ids []string, delete_file bool) {
	if ids.len == 0 {
		return
	}
	mut label := '${ids.len} row(s)'
	if ids.len == 1 {
		if item := m.item_by_id(ids[0]) {
			label = item.name
		}
	}
	mut eng := m.engine
	for id in ids {
		eng.remove(id, delete_file)
		m.marked.delete(id)
	}
	m.pending = none
	m.status = if delete_file { 'removed and deleted ${label}' } else { 'removed ${label}' }
	m.log_event(m.status)
	m.refresh()
}

// body_height is the number of list rows between the header and the details.
fn (m &Model) body_height() int {
	fixed := if m.width < 80 { 9 } else { 12 }
	h := m.height - fixed
	return if h > 3 { h } else { 3 }
}

// body_top is the screen line of the first body row.
fn (m &Model) body_top() int {
	return if m.width < 80 { 3 } else { 2 }
}

fn (m &Model) list_start() int {
	h := m.body_height()
	return if m.selected >= h { m.selected - h + 1 } else { 0 }
}

// save_and_stop stops the workers, then persists both the queue and history.
fn (mut m Model) save_and_stop() {
	if m.engine == unsafe { nil } {
		return
	}
	mut eng := m.engine
	eng.shutdown(2000)
	if m.session != '' {
		eng.save_session(m.session) or { m.status = 'session: ${err.msg()}' }
	}
	if m.history != '' {
		eng.save_history(m.history) or { m.status = 'history: ${err.msg()}' }
	}
}

fn (mut m Model) handle_confirm_key(msg termkit.KeyMsg) (termkit.Model, termkit.Cmd) {
	pending := m.pending or { return m, termkit.no_cmd }
	match msg.key {
		'y' { m.do_remove(pending.ids, false) }
		'd' { m.do_remove(pending.ids, true) }
		'n', termkit.key_esc { m.pending = none }
		else {}
	}
	return m, termkit.no_cmd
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
			return m, termkit.no_cmd
		}
		termkit.key_esc {
			m.filtering = false
			m.filter = ''
			m.filter_input.value = ''
			m.filter_input.position = 0
			m.filter_input.blur()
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

fn (mut m Model) handle_key(msg termkit.KeyMsg) (termkit.Model, termkit.Cmd) {
	match msg.key {
		'q' {
			m.save_and_stop()
			return m, termkit.quit()
		}
		'a' {
			m.adding = true
			m.input.focus()
			return m, termkit.no_cmd
		}
		'/' {
			m.filtering = true
			m.filter_input.focus()
			return m, termkit.no_cmd
		}
		',' {
			m.settings_panel = new_settings_panel(m.settings)
			m.settings_panel.open = true
			return m, termkit.no_cmd
		}
		'?' {
			m.show_help = true
			return m, termkit.no_cmd
		}
		's' {
			m.sort = match m.sort {
				.added { .name }
				.name { .size }
				.size { .speed }
				.speed { .added }
			}
			m.clamp_selection()
			return m, termkit.no_cmd
		}
		'p' { m.toggle_targets() }
		'x' { m.request_remove(false) }
		'X' { m.request_remove(true) }
		'r' { m.retry_targets() }
		'S' { m.toggle_seed() }
		'v' { m.mark_selected() }
		'V' { m.marked = map[string]bool{} }
		'L' { m.show_log = !m.show_log }
		'J' { m.reorder_selected(1) }
		'K' { m.reorder_selected(-1) }
		'o' { m.open_selected(false) }
		'O' { m.open_selected(true) }
		'c' { m.clear_finished() }
		'1', '2', '3', '4', '5' {
			sections := all_sections()
			idx := msg.key.int() - 1
			if idx >= 0 && idx < sections.len {
				m.switch_section(sections[idx])
			}
		}
		termkit.key_tab {
			m.focus = if m.focus == .rail { .list } else { .rail }
		}
		'h', termkit.key_left {
			m.focus = .rail
		}
		'l', termkit.key_right {
			m.focus = .list
		}
		'j', termkit.key_down {
			if m.focus == .rail {
				m.cycle_section(1)
			} else {
				m.move(1)
			}
		}
		'k', termkit.key_up {
			if m.focus == .rail {
				m.cycle_section(-1)
			} else {
				m.move(-1)
			}
		}
		termkit.key_home {
			if m.focus == .list {
				m.selected = 0
			}
		}
		termkit.key_end {
			n := m.visible_items().len
			if m.focus == .list && n > 0 {
				m.selected = n - 1
			}
		}
		termkit.key_page_up {
			if m.focus == .list {
				m.move(-10)
			}
		}
		termkit.key_page_down {
			if m.focus == .list {
				m.move(10)
			}
		}
		termkit.key_enter {
			if m.focus == .rail {
				m.focus = .list
			}
		}
		else {}
	}
	return m, termkit.no_cmd
}

fn (mut m Model) handle_mouse(msg termkit.MouseMsg) {
	top := m.body_top()
	body := m.body_height()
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
			row := msg.y - top
			if row < 0 || row >= body {
				return
			}
			if m.width >= 80 && msg.x < rail_width {
				sections := all_sections()
				if row < sections.len {
					m.switch_section(sections[row])
					m.focus = .rail
				}
				return
			}
			index := m.list_start() + row
			if index >= 0 && index < m.visible_items().len {
				m.selected = index
				m.focus = .list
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
			if m.settings_panel.open {
				m.settings_panel.update(msg)
				if saved := m.settings_panel.take_saved() {
					m.apply_settings(saved)
				}
				return m, termkit.no_cmd
			}
			if m.pending != none {
				return m.handle_confirm_key(msg)
			}
			if m.adding {
				return m.handle_input_key(msg)
			}
			if m.filtering {
				return m.handle_filter_key(msg)
			}
			if m.show_help {
				m.show_help = false
				return m, termkit.no_cmd
			}
			return m.handle_key(msg)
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

// smoke downloads one URL with the real engine and reports the row.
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
		println('${app_name} ${app_version}')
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
	history_path := os.join_path(os.home_dir(), '.fluxdm', 'history.txt')
	mut eng := engine.new_engine(engine.Config{
		dir:            if env_dir != '' { env_dir } else { settings.dir }
		max_concurrent: settings.max_concurrent
		connections:    settings.connections
		min_split:      settings.min_split
		speed_limit:    settings.speed_limit
		history_path:   history_path
	})
	mut model := &Model{
		engine:   eng
		session:  engine.default_session_path()
		history:  history_path
		settings: settings
	}
	mut program := termkit.new_program(model, termkit.ProgramOpts{
		window_title: 'fluxdm'
	})
	program.run() or { eprintln(err.msg()) }
}
