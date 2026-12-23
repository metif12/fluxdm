module main

import mahdirir.termkit.style
import mahdirir.termkit.widgets
import engine
import term

const title = 'fluxdm 0.1.0'

// status_style colors the one-word status column.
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
		return '${n} B'
	}
	units := ['KiB', 'MiB', 'GiB', 'TiB']
	mut v := f64(n) / 1024.0
	mut i := 0
	for v >= 1024.0 && i < units.len - 1 {
		v /= 1024.0
		i++
	}
	scaled := i64(v * 10)
	return '${scaled / 10}.${scaled % 10} ${units[i]}'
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

// row_line renders one queue row. Fields drop out as the terminal narrows so
// the name always keeps a usable minimum.
fn (m &Model) row_line(item engine.ItemSnapshot, selected bool) string {
	marker := if selected { '> ' } else { '  ' }
	status := status_style(item.status).apply(pad(item.status.label(), 7))
	pct := if item.total > 0 { int(item.done * 100 / item.total) } else { 0 }
	mut bar := widgets.Progress{ width: 16, percent: pct }
	mut tail := ''
	if m.width >= 80 {
		size := if item.total > 0 {
			'${human(item.done)}/${human(item.total)}'
		} else {
			human(item.done)
		}
		tail += ' ' + pad(size, 18)
	}
	if m.width >= 100 {
		speed := m.speeds[item.id] or { f64(0) }
		tail += ' ' + pad(if speed > 0 { '${human(i64(speed))}/s' } else { '' }, 10)
	}
	fixed := 2 + 8 + 1 + 22 + tail.len
	name_width := if m.width - fixed > 10 { m.width - fixed } else { 10 }
	return marker + status + ' ' + pad(fit(item.name, name_width), name_width) + ' ' +
		bar.view() + tail
}

fn pad(s string, width int) string {
	w := term.printable_len(s)
	if w >= width {
		return s
	}
	return s + ' '.repeat(width - w)
}

// queue_lines renders the scroll window around the selection.
fn (m &Model) queue_lines(height int) []string {
	mut out := []string{}
	items := m.visible_items()
	if items.len == 0 {
		if m.snap.items.len == 0 {
			out << '  no downloads yet - press a to add one'
		} else {
			out << '  no downloads match the filter'
		}
		return out
	}
	start := m.queue_start_index(height)
	mut end := start + height
	if end > items.len {
		end = items.len
	}
	for i in start .. end {
		out << m.row_line(items[i], i == m.selected)
	}
	return out
}

fn two(n i64) string {
	return if n < 10 { '0' + n.str() } else { n.str() }
}

// format_eta turns seconds into a short human estimate.
fn format_eta(seconds i64) string {
	if seconds < 0 {
		return ''
	}
	if seconds < 60 {
		return '${seconds}s'
	}
	if seconds < 3600 {
		return '${seconds / 60}m${two(seconds % 60)}s'
	}
	return '${seconds / 3600}h${two((seconds % 3600) / 60)}m'
}

fn (m &Model) detail_lines() []string {
	item := m.selected_item() or { return ['  select a download to see its details'] }
	mut out := ['  ' + item.uri, '  ' + item.path]
	if item.error != '' {
		out << '  ' + style.Style{ fg: '31' }.apply(item.error)
	} else {
		mut line := '  ${item.status.label()} · ${human(item.done)} of ${if item.total > 0 {
			human(item.total)
		} else {
			'?'
		}}'
		speed := m.speeds[item.id] or { f64(0) }
		if speed > 0 {
			line += ' · ${human(i64(speed))}/s'
			if item.total > item.done {
				line += ' · eta ${format_eta((item.total - item.done) / i64(speed))}'
			}
		}
		out << line
	}
	return out
}

fn (m &Model) help_lines(max int) []string {
	mut help := m.help
	help.full = true
	help.width = m.width
	mut out := []string{}
	for line in help.view().split_into_lines() {
		if out.len >= max {
			break
		}
		out << line
	}
	return out
}

fn (mut m Model) view() string {
	mut total_speed := f64(0)
	for _, v in m.speeds {
		total_speed += v
	}
	mut header := style.Style{ attrs: style.attr_bold }.apply(title) +
		'   active ${m.snap.active} · waiting ${m.snap.queued} · paused ${m.snap.paused}   ↓ ${human(i64(total_speed))}/s'
	if m.filter != '' {
		header += '   filter: ${m.filter}'
	}
	mut lines := [fit(header, m.width), '']
	if m.show_help {
		lines << m.help_lines(m.height - 3)
		lines << ''
		lines << '? close help · q quit'
		return lines.join('\n')
	}
	queue_height := m.queue_height()
	lines << m.queue_lines(queue_height)
	lines << ''
	lines << m.detail_lines()
	input_line := if m.adding {
		m.input.view()
	} else if m.filtering {
		m.filter_input.view()
	} else if m.status != '' {
		m.status
	} else if m.filter != '' {
		'filter: ${m.filter}  (/ edit)'
	} else {
		'j/k move · a add · / filter · p pause · x remove · ? help · q quit'
	}
	lines << fit(input_line, m.width)
	return lines.join('\n')
}
