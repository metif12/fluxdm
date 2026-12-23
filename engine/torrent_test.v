module engine

import crypto.sha1
import mahdirir.fluxdl.torrent
import net.http
import os
import time

// LocalTracker answers every announce with the loopback seeder's peer.
struct LocalTracker {
	peer_port int
}

pub fn (mut t LocalTracker) handle(_req http.Request) http.Response {
	mut body := 'd8:intervali1e5:peers6:'.bytes()
	body << [u8(127), 0, 0, 1, u8(t.peer_port >> 8), u8(t.peer_port & 0xff)]
	body << `e`
	return http.Response{
		body:        body.bytestr()
		status_code: 200
	}
}

fn serve_local_tracker(port int, peer_port int) {
	mut server := http.Server{
		addr:                 '127.0.0.1:${port}'
		handler:              LocalTracker{ peer_port: peer_port }
		show_startup_message: false
	}
	server.listen_and_serve()
}

fn seed_local(meta &torrent.Torrent, dir string, port int) {
	torrent.seed(meta, dir, port) or {}
}

// bencode_torrent builds a single-file metainfo with a real piece list.
fn bencode_torrent(name string, data []u8, piece_length int, announce_url string) []u8 {
	mut pieces := ''
	for i := 0; i < data.len; i += piece_length {
		end := if i + piece_length > data.len { data.len } else { i + piece_length }
		pieces += sha1.sum(data[i..end]).bytestr()
	}
	mut out := 'd8:announce${announce_url.len}:${announce_url}4:info'.bytes()
	out << 'd6:lengthi${data.len}e'.bytes()
	out << '4:name${name.len}:${name}'.bytes()
	out << '12:piece lengthi${piece_length}e'.bytes()
	out << '6:pieces${pieces.len}:'.bytes()
	out << pieces.bytes()
	out << 'ee'.bytes()
	return out
}

// This test starts a download, so it runs only with FLUXDM_LOCAL_SWARM set.
// It proves the engine's torrent job: classify the file, run the swarm worker,
// report progress, and mark the row complete.
fn test_engine_downloads_a_torrent_from_a_local_swarm() {
	if os.getenv('FLUXDM_LOCAL_SWARM') == '' {
		return
	}
	base := os.join_path(os.temp_dir(), 'fluxdm-engine-swarm')
	os.rmdir_all(base) or {}
	seed_dir := os.join_path(base, 'seed')
	out_dir := os.join_path(base, 'out')
	os.mkdir_all(seed_dir) or { panic(err.msg()) }
	os.mkdir_all(out_dir) or { panic(err.msg()) }
	mut data := []u8{len: 64 * 1024}
	for i in 0 .. data.len {
		data[i] = u8(i % 251)
	}
	name := 'payload.bin'
	os.write_file_array(os.join_path(seed_dir, name), data) or { panic(err.msg()) }

	base_port := 30000 + os.getpid() % 10000
	tracker_port := base_port
	peer_port := base_port + 1
	raw := bencode_torrent(name, data, 16 * 1024, 'http://127.0.0.1:${tracker_port}/announce')
	meta := torrent.parse(raw) or { panic(err.msg()) }
	torrent_path := os.join_path(base, 'payload.torrent')
	os.write_file_array(torrent_path, raw) or { panic(err.msg()) }

	go serve_local_tracker(tracker_port, peer_port)
	go seed_local(meta, seed_dir, peer_port)
	time.sleep(1000 * time.millisecond)

	mut e := new_engine(Config{
		dir:            out_dir
		max_concurrent: 1
	})
	gid := e.add_torrent_file(torrent_path)!
	mut status := Status.queued
	mut done := i64(0)
	for _ in 0 .. 1000 {
		snap := e.snapshot()
		for item in snap.items {
			if item.id == gid {
				status = item.status
				done = item.done
			}
		}
		if status == .complete || status == .failed {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert status == .complete, '${status} after ${done} bytes'
	got := os.read_bytes(os.join_path(out_dir, name)) or { panic(err.msg()) }
	assert got == data, 'downloaded bytes differ from the seeded payload'

	// The finished row can be served and stopped again.
	e.seed(gid)!
	mut seeding := false
	for _ in 0 .. 200 {
		snap := e.snapshot()
		for item in snap.items {
			if item.id == gid && item.seeding {
				seeding = true
			}
		}
		if seeding {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert seeding, 'the completed torrent should be seeding'
	e.stop_seed(gid)
	mut stopped := false
	for _ in 0 .. 300 {
		snap := e.snapshot()
		mut any_seeding := false
		for item in snap.items {
			if item.id == gid && item.seeding {
				any_seeding = true
			}
		}
		if !any_seeding {
			stopped = true
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert stopped, 'stop_seed ends the loop within the accept timeout'
	e.shutdown(2000)
}
