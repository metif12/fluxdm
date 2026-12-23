module engine

import mahdirir.fluxdl.transfer
import time

// Kind is what an address means for the engine's job runner.
pub enum Kind {
	url
	media
	torrent
	magnet
}

// Status is the lifecycle of one queue row.
pub enum Status {
	queued
	active
	paused
	complete
	failed
	removed
}

// label is the short word the UI shows.
pub fn (s Status) label() string {
	return match s {
		.queued { 'waiting' }
		.active { 'active' }
		.paused { 'paused' }
		.complete { 'done' }
		.failed { 'error' }
		.removed { 'removed' }
	}
}

// Item is one download owned by the engine. Its fields are read and written
// under Engine.mu; progress bytes are the exception and live in an atomic sink.
pub struct Item {
pub mut:
	id          string
	kind        Kind
	uris        []string
	name        string
	dir         string
	out         string
	status      Status = .queued
	total       i64
	done        i64
	base_done   i64
	resume_at   i64
	error       string
	created_at  i64
	delete_file bool
	// checksum is a Metalink digest to verify once the file is complete.
	checksum string
	// chunks are Metalink chunk hashes, verified by the transfer manager.
	chunks []transfer.ChunkCheck
}

// ItemSnapshot is a copy of one row taken under the engine lock.
pub struct ItemSnapshot {
pub:
	id     string
	kind   Kind
	uri    string
	name   string
	status Status
	total  i64
	done   i64
	error  string
	path   string
	// The live view below is filled for rows with a running transfer.
	segments_total int
	segments_done  int
	peers          int
	seeds          int
	uploaded       i64
	segments       []transfer.SegmentSnapshot
	// seeding is set while a completed torrent is being served.
	seeding    bool
	seed_error string
}

// Snapshot is one consistent view of the queue for the UI tick.
pub struct Snapshot {
pub:
	items  []ItemSnapshot
	active int
	queued int
	paused int
}

fn now_unix() i64 {
	return time.now().unix()
}
