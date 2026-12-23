module engine

import mahdirir.fluxdl.link
import mahdirir.fluxdl.metalink
import mahdirir.fluxdl.transfer
import net.http
import os

// best_hash picks the strongest digest a Metalink file declares. The same
// preference order the fluxdl RPC uses.
fn best_hash(hashes map[string]string) string {
	for algo in ['sha256', 'sha1', 'md5'] {
		if algo in hashes && hashes[algo] != '' {
			return hashes[algo]
		}
	}
	return ''
}

// base_uri resolves relative URLs in a Metalink against the document's own
// location: a directory for a local path, the parent URL for a remote one.
fn base_uri(raw string) string {
	if raw.starts_with('http://') || raw.starts_with('https://') {
		slash := raw.last_index('/') or { -1 }
		if slash > 0 {
			return raw[..slash + 1]
		}
		return ''
	}
	return os.dir(raw)
}

// add_metalink queues every usable file in a Metalink 3/4 document. The
// address may be a local path or an http(s) URL. Returns how many were added.
pub fn (mut e Engine) add_metalink(raw string) !int {
	body := if raw.starts_with('http://') || raw.starts_with('https://') {
		res := http.get(raw)!
		if res.status_code != 200 {
			return error('engine: HTTP ${res.status_code} for ${raw}')
		}
		res.body
	} else {
		os.read_file(raw)!
	}
	files := metalink.with_base_uri(metalink.parse(body)!, base_uri(raw))
	mut added := 0
	for file in files {
		if file.urls.len == 0 {
			continue
		}
		mut chunks := []transfer.ChunkCheck{}
		for chunk in file.chunks {
			chunks << transfer.ChunkCheck{
				algo:   chunk.algo
				digest: chunk.digest
				length: chunk.length
			}
		}
		e.mu.lock()
		gid := e.next_gid()
		out := link.safe_name(file.name)
		e.items[gid] = &Item{
			id:         gid
			kind:       .url
			uris:       file.urls.clone()
			name:       out
			dir:        e.config.dir
			out:        out
			checksum:   best_hash(file.hashes)
			chunks:     chunks
			created_at: now_unix()
		}
		e.order << gid
		e.queued << gid
		e.cancels[gid] = transfer.new_cancel()
		e.progress[gid] = transfer.new_live_progress()
		e.mu.unlock()
		added++
	}
	if added > 0 {
		e.pump()
	}
	return added
}
