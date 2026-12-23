module main

import engine
import mahdirir.fluxdl.transfer
import mahdirir.termkit.style
import mahdirir.termkit.widgets
import term

const spark_chars = '▁▂▃▄▅▆▇█'

fn status_style(s engine.Status) style.Style {
	return match s {
		.active { style.Style{ fg: '32' } }
		.queued { style.Style{ fg: '36' } }
		.paused { style.Style{ fg: '33' } }
		.complete { style.Style{ fg: '34' } }
		.failed { style.Style{ fg: '31' } }
		.removed { style.Style{} }
	}
}

// human renders a byte count with one decimal in the unit that fits.
fn human(n i64) string {
	if n < 1024 {
		return '${n}B'
	}
	units := ['KiB', 'MiB', 'GiB', 'TiB']
	mut v := f64(n) / 1024.0
	mut i := 0
	for v >= 1024.0 && i < units.len - 1 {
		v /= 1024.0
		i++
	}
	scaled := i64(v * 10)
	return '${scaled / 10}.${scaled % 10}${units[i]}'
}

// fit truncates to a terminal width on rune boundaries, adding an ellipsis.
fn fit(s string, width int) string {
	if width <= 0 {
		return ''
	}
	if term.printable_len(s) <= width {
		return s
	}
	mut out := ''
	mut used := 0
	for r in s.runes() {
		w := term.printable_len(r.str())
		if used + w > width - 1 {
			break
		}
		out += r.str()
		used += w
	}
	return out + '…'
}

fn pad(s string, width int) string {
	w := term.printable_len(s)
	if w >= width {
		return s
	}
	return s + ' '.repeat(width - w)
}

fn rule(width int) string {
	if width <= 0 {
		return ''
	}
	return '─'.repeat(width)
}

// sparkline draws the last `width` speed samples scaled to their own maximum.
fn sparkline(values []f64, width int) string {
	if values.len == 0 || width <= 0 {
		return ''
	}
	mut max := f64(0)
	for v in values {
		if v > max {
			max = v
		}
	}
	from := if values.len > width { values.len - width } else { 0 }
	spark := spark_chars.runes()
	mut out := ''
	for v in values[from..] {
		idx := if max <= 0 { 0 } else { int(v / max * 7) }
		out += spark[idx].str()
	}
	return out
}

fn two(n i64) string {
	return if n < 10 { '0' + n.str() } else { n.str() }
}

fn format_eta(seconds i64) string {
	if seconds < 0 {
		return '?'
	}
	if seconds < 60 {
		return '${seconds}s'
	}
	if seconds < 3600 {
		return '${seconds / 60}m${two(seconds % 60)}s'
	}
	return '${seconds / 3600}h${two((seconds % 3600) / 60)}m'
}

fn (m &Model) header_line() string {
	raw_left := '${app_name} v${app_version}'
	spark := sparkline(m.speed_history, 16)
	mut raw_right := '↓ ${human(i64(m.total_speed()))}/s'
	if spark != '' {
		raw_right = spark + '  ' + raw_right
	}
	raw_right += '   ${m.section_count(.waiting)} waiting'
	mut gap := m.width - term.printable_len(raw_left) - term.printable_len(raw_right)
	if gap < 1 {
		gap = 1
	}
	return style.Style{ attrs: style.attr_bold }.apply(raw_left) + ' '.repeat(gap) + raw_right
}

fn (m &Model) tabs_line() string {
	mut parts := []string{}
	for s in all_sections() {
		label := '${s.title()} ${m.section_count(s)}'
		parts << if s == m.section { '[' + label + ']' } else { ' ' + label + ' ' }
	}
	return fit(parts.join(' '), m.width)
}

// rail_lines renders the section sidebar, one section per row.
fn (m &Model) rail_lines(height int) []string {
	mut out := []string{}
	for i, s in all_sections() {
		if i >= height {
			break
		}
		marker := if s == m.section { '▸ ' } else { '  ' }
		plain := marker + pad(s.title(), 14) + ' ${m.section_count(s)}'
		line := fit(plain, rail_width)
		if s == m.section {
			out << style.Style{ fg: '36', attrs: style.attr_bold }.apply(line)
		} else {
			out << line
		}
	}
	for out.len < height {
		out << ''
	}
	return out
}

fn (m &Model) list_width() int {
	if m.width < 80 {
		return m.width
	}
	return m.width - rail_width - 1
}

fn (m &Model) row_line(item engine.ItemSnapshot, selected bool) string {
	marker := if selected {
		'> '
	} else if m.marked[item.id] or { false } {
		'* '
	} else {
		'  '
	}
	status := status_style(item.status).apply(pad(item.status.label(), 7))
	pct := if item.total > 0 { int(item.done * 100 / item.total) } else { 0 }
	lw := m.list_width()
	bar_width := if lw >= 60 {
		14
	} else if lw >= 45 {
		10
	} else {
		6
	}
	bar := widgets.Progress{ width: bar_width, percent: pct }
	mut tail := ''
	if lw >= 45 {
		size := if item.total > 0 {
			'${human(item.done)}/${human(item.total)}'
		} else {
			human(item.done)
		}
		tail += ' ' + pad(size, 18)
	}
	if lw >= 60 {
		speed := m.speeds[item.id] or { f64(0) }
		tail += ' ' + pad(if speed > 0 { '${human(i64(speed))}/s' } else { '' }, 10)
	}
	fixed := 2 + 8 + 1 + bar_width + 4 + tail.len
	name_width := if lw - fixed > 8 { lw - fixed } else { 8 }
	return marker + status + ' ' + pad(fit(item.name, name_width), name_width) + ' ' +
		bar.view() + tail
}

fn (m &Model) list_lines(height int) []string {
	mut out := []string{}
	items := m.visible_items()
	if items.len == 0 {
		out << style.Style{ attrs: style.attr_faint }.apply('  nothing here')
		return out
	}
	first := m.list_start()
	mut end := first + height
	if end > items.len {
		end = items.len
	}
	for i in first .. end {
		out << m.row_line(items[i], i == m.selected)
	}
	return out
}

fn (m &Model) detail_lines() []string {
	if m.show_log {
		mut out := [' log (L to close)']
		n := if m.events.len > 3 { 3 } else { m.events.len }
		for i in 0 .. n {
			out << ' ' + m.events[m.events.len - n + i]
		}
		return out
	}
	item := m.selected_item() or { return [' select a download to see its details'] }
	mut out := []string{}
	out << ' ' + style.Style{ attrs: style.attr_bold }.apply(item.name)
	out << ' ' + fit(item.uri, m.width - 1)
	out << ' ' + fit(item.path, m.width - 1)
	if item.error != '' {
		out << ' ' + style.Style{ fg: '31' }.apply(fit(item.error, m.width - 1))
	} else {
		speed := m.speeds[item.id] or { f64(0) }
		mut line := ' ${item.status.label()} · ${human(item.done)} of ${if item.total > 0 {
			human(item.total)
		} else {
			'?'
		}}'
		if speed > 0 {
			line += ' · ${human(i64(speed))}/s'
			if item.total > item.done {
				line += ' · ETA ${format_eta((item.total - item.done) / i64(speed))}'
			}
		}
		out << fit(line, m.width)
	}
	if item.segments_total > 0 {
		open := item.segments.filter(it.active).len
		out << fit(' segments ${item.segments_done}/${item.segments_total} done · ${open} open', m.width)
		out << m.segment_bar(item.segments)
	}
	if item.seeding {
		mut line := ' seeding · up ${human(item.uploaded)}'
		if item.peers > 0 {
			line += ' · peers ${item.peers}'
		}
		out << fit(line, m.width)
	} else if item.peers > 0 || item.uploaded > 0 {
		mut peer_line := ' peers ${item.peers}'
		if item.seeds > 0 {
			peer_line += ' · seeds ${item.seeds}'
		}
		if item.uploaded > 0 {
			peer_line += ' · up ${human(item.uploaded)}'
		}
		out << fit(peer_line, m.width)
	}
	if item.seed_error != '' {
		out << ' ' + style.Style{ fg: '31' }.apply(fit('seed: ${item.seed_error}', m.width - 1))
	}
	return out
}

// segment_cell renders one segment as four cells: full when it closed, a fill
// while it runs, empty when its worker stopped without finishing.
fn segment_cell(seg transfer.SegmentSnapshot) string {
	if seg.closed {
		return style.Style{ fg: '32' }.apply('████')
	}
	if seg.active {
		span := seg.last - seg.first + 1
		mut fill := 2
		if span > 0 {
			fill = int(f64(seg.done) / f64(span) * 4.0)
			if fill < 1 {
				fill = 1
			}
			if fill > 3 {
				fill = 3
			}
		}
		return style.Style{ fg: '33' }.apply('▓'.repeat(fill) + '░'.repeat(4 - fill))
	}
	if seg.done > 0 {
		return style.Style{ fg: '31' }.apply('▒▒▒▒')
	}
	return style.Style{ fg: '90' }.apply('░░░░')
}

// segment_bar draws one cell per segment until the width runs out, then a +N
// tail. Offset order is kept, so a stalled early range is visible as a gap.
fn (m &Model) segment_bar(segments []transfer.SegmentSnapshot) string {
	avail := if m.width > 2 { m.width - 2 } else { 1 }
	mut room := avail / 5
	if room < 1 {
		room = 1
	}
	mut cells := []string{}
	shown := if segments.len > room { room - 1 } else { segments.len }
	for i in 0 .. shown {
		cells << segment_cell(segments[i])
	}
	if segments.len > room {
		cells << '+${segments.len - shown}'
	}
	return ' ' + cells.join(' ')
}

fn (m &Model) footer_line() string {
	if m.settings_panel.open {
		return 'j/k move · enter edit · s save · q close'
	}
	if m.pending != none {
		return 'y remove · d remove + delete file · n cancel'
	}
	if m.adding {
		return 'enter queue · esc cancel'
	}
	if m.filtering {
		return 'enter keep filter · esc clear'
	}
	if m.status != '' {
		return m.status
	}
	return 'a add · p pause/resume · x remove · S seed · v mark · L log · s sort · / filter · ? help · q quit'
}

// box draws a bordered panel of the given width.
fn box(title string, body []string, width int) []string {
	w := if width < 30 { 30 } else { width }
	head := '┌ ' + title + ' '
	fill := w - term.printable_len(head) - 1
	mut out := [head + '─'.repeat(if fill > 0 { fill } else { 0 }) + '┐']
	for line in body {
		out << '│ ' + pad(fit(line, w - 4), w - 4) + ' │'
	}
	out << '└' + '─'.repeat(w - 2) + '┘'
	return out
}

// modal_lines returns the panel that replaces the body, if any.
fn (m &Model) modal_lines() ?[]string {
	if m.settings_panel.open {
		return box('Settings', m.settings_panel.lines(), m.width - 4)
	}
	if m.adding {
		body := [
			'URL, magnet, or a .torrent / .metalink path',
			'',
			'${m.input.prompt}${m.input.value}█',
			'',
			'dir: ${m.engine.config.dir}',
			'',
			'enter queue · esc cancel',
		]
		return box('Add download', body, m.width - 4)
	}
	if pending := m.pending {
		body := [
			'It is still downloading.',
			'',
			'y  remove (keep the partial file)',
			'd  remove and delete the file',
			'n  cancel',
		]
		return box('Remove ${pending.label}?', body, m.width - 4)
	}
	if m.show_help {
		body := [
			'1-5        jump to a section',
			'tab / h / l  switch between the rail and the list',
			'j / k      move',
			'a          add a download',
			'p          pause or resume',
			'S          seed / stop seeding a finished torrent',
			'v / V      mark a row / clear marks',
			'L          toggle the event log',
			'x / X      remove / remove and delete',
			'r          retry',
			'J / K      move a waiting row',
			'o / O      open the file / its folder',
			'c          clear finished rows',
			's          cycle sort order',
			'/          filter',
			',          settings',
			'?          close this help',
			'q          save and quit',
		]
		return box('Keys', body, m.width - 4)
	}
	return none
}

fn (mut m Model) view() string {
	mut lines := []string{}
	lines << m.header_line()
	if m.width < 80 {
		lines << m.tabs_line()
	}
	lines << rule(m.width)
	body := m.body_height()
	if modal := m.modal_lines() {
		mut shown := modal.clone()
		for shown.len < body {
			shown << ''
		}
		if shown.len > body {
			shown = shown[..body].clone()
		}
		lines << shown
	} else if m.width < 80 {
		lines << m.list_lines(body)
	} else {
		rail := m.rail_lines(body)
		list := m.list_lines(body)
		for i in 0 .. body {
			r := if i < rail.len { rail[i] } else { '' }
			l := if i < list.len { list[i] } else { '' }
			lines << pad(r, rail_width) + ' ' + l
		}
	}
	lines << rule(m.width)
	details := m.detail_lines()
	keep := if m.width < 80 { 3 } else { 7 }
	for i in 0 .. keep {
		lines << if i < details.len { fit(details[i], m.width) } else { '' }
	}
	lines << rule(m.width)
	lines << fit(m.footer_line(), m.width)
	return lines.join('\n')
}
