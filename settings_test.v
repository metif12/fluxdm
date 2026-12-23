module main

import mahdirir.termkit

fn test_settings_panel_edits_and_saves() {
	mut p := new_settings_panel(Settings{
		dir:            'D:/x'
		max_concurrent: 3
		connections:    4
		min_split:      1048576
	})
	p.update(termkit.KeyMsg{ key: termkit.key_enter })
	assert p.editing, 'enter edits the first field'
	n := p.buffer.len
	for _ in 0 .. n {
		p.update(termkit.KeyMsg{ key: termkit.key_backspace })
	}
	assert p.buffer == '', p.buffer
	for ch in 'E:/new'.runes() {
		p.update(termkit.KeyMsg{ key: ch.str(), utf8: ch.str() })
	}
	p.update(termkit.KeyMsg{ key: termkit.key_enter })
	assert p.fields[0].value == 'E:/new', p.fields[0].value
	p.update(termkit.KeyMsg{ key: 's' })
	saved := p.take_saved() or { panic('not saved') }
	assert saved.dir == 'E:/new', saved.dir
}

fn test_settings_panel_rejects_non_numeric_limits() {
	mut p := new_settings_panel(Settings{})
	p.update(termkit.KeyMsg{ key: 'j' })
	p.update(termkit.KeyMsg{ key: termkit.key_enter })
	n := p.buffer.len
	for _ in 0 .. n {
		p.update(termkit.KeyMsg{ key: termkit.key_backspace })
	}
	for ch in 'abc'.runes() {
		p.update(termkit.KeyMsg{ key: ch.str(), utf8: ch.str() })
	}
	p.update(termkit.KeyMsg{ key: termkit.key_enter })
	p.update(termkit.KeyMsg{ key: 's' })
	saved := p.take_saved() or { panic('not saved') }
	assert saved.max_concurrent == 3, '${saved.max_concurrent}'
}
