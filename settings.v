module main

import mahdirir.fluxdl.util
import mahdirir.termkit

// SettingField is one editable row of the settings panel.
struct SettingField {
	label string
	key   string
mut:
	value string
}

// SettingsPanel is a modal editor over the settings file. It owns no engine
// state: it hands back a Settings value when the user saves, and main.v
// applies and persists it.
struct SettingsPanel {
mut:
	open    bool
	fields  []SettingField
	cursor  int
	editing bool
	buffer  string
	saved   ?Settings
}

fn new_settings_panel(s Settings) SettingsPanel {
	return SettingsPanel{
		fields: [
			SettingField{
				label: 'download dir'
				key:   'dir'
				value: s.dir
			},
			SettingField{
				label: 'max concurrent'
				key:   'max-concurrent'
				value: s.max_concurrent.str()
			},
			SettingField{
				label: 'connections'
				key:   'max-connection-per-server'
				value: s.connections.str()
			},
			SettingField{
				label: 'min split size'
				key:   'min-split-size'
				value: s.min_split.str()
			},
			SettingField{
				label: 'speed limit'
				key:   'max-download-limit'
				value: s.speed_limit.str()
			},
		]
	}
}

// update handles one key. Saving stores the result in `saved`, which the
// caller picks up with take_saved.
fn (mut p SettingsPanel) update(msg termkit.KeyMsg) {
	if p.editing {
		match msg.key {
			termkit.key_enter {
				mut field := p.fields[p.cursor]
				field.value = p.buffer.trim_space()
				p.fields[p.cursor] = field
				p.editing = false
				p.buffer = ''
			}
			termkit.key_esc {
				p.editing = false
				p.buffer = ''
			}
			termkit.key_backspace {
				if p.buffer.len > 0 {
					p.buffer = p.buffer[..p.buffer.len - 1]
				}
			}
			else {
				text := msg.text()
				if text != '' {
					p.buffer += text
				}
			}
		}
		return
	}
	match msg.key {
		'j', termkit.key_down {
			if p.cursor < p.fields.len - 1 {
				p.cursor++
			}
		}
		'k', termkit.key_up {
			if p.cursor > 0 {
				p.cursor--
			}
		}
		termkit.key_enter, 'e' {
			p.editing = true
			p.buffer = p.fields[p.cursor].value
		}
		's' {
			p.open = false
			p.saved = p.to_settings()
		}
		'q', termkit.key_esc {
			p.open = false
		}
		else {}
	}
}

// take_saved returns a just-saved Settings once, then clears it.
fn (mut p SettingsPanel) take_saved() ?Settings {
	saved := p.saved
	p.saved = none
	return saved
}

// to_settings converts the fields back, keeping defaults for invalid numbers.
fn (p &SettingsPanel) to_settings() Settings {
	mut s := Settings{}
	for f in p.fields {
		match f.key {
			'dir' {
				s.dir = f.value
			}
			'max-concurrent' {
				s.max_concurrent = util.int_or(f.value, s.max_concurrent)
			}
			'max-connection-per-server' {
				s.connections = util.int_or(f.value, s.connections)
			}
			'min-split-size' {
				s.min_split = util.i64_or(f.value, s.min_split)
			}
			'max-download-limit' {
				s.speed_limit = util.i64_or(f.value, s.speed_limit)
			}
			else {}
		}
	}
	return s
}

// lines renders the panel body for box().
fn (p &SettingsPanel) lines() []string {
	mut out := []string{}
	for i, f in p.fields {
		marker := if i == p.cursor { '>' } else { ' ' }
		value := if p.editing && i == p.cursor { p.buffer + '█' } else { f.value }
		out << '${marker} ${pad(f.label, 20)} ${value}'
	}
	out << ''
	out << if p.editing {
		'enter accept · esc cancel'
	} else {
		'j/k move · enter edit · s save · q close'
	}
	return out
}
