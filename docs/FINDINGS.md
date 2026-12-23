# Findings log

Library issues found while building fluxdm. Each entry names the class, the
evidence, and what happened to it.

| # | Repo | Class | Finding | Status |
|---|------|-------|---------|--------|
| 1 | termkit | bug (P0) | `program.v` `context_cancelled` used `c.err() != none`; V 0.5.3's `context.Context.err()` returns `IError`, so every test importing termkit failed to compile. vlib itself checks `err() is none`. | fixed: `err() is none` |
| 2 | fluxdl | bug (P0) | `transports/registry.v` indexed a function-valued map without `or {}`; V 0.5.3 rejects that outside `unsafe`, breaking registry, rpc, handoff and contract tests. | fixed: bind with `or { return none }` |
| 3 | fluxdl | bug (P1) | `transfer.v` and `torrent/client.v` discarded the `os.File` returned by `os.create`, leaking a handle; on Windows the just-written file then refused deletion (`remove` flaked). | fixed: close every created handle |
| 4 | fluxdl | gap (P0) | No live progress anywhere: `Progress` only updated when a transfer ended, torrent had no progress or cancel hook, media assembly ignored cancel. | fixed: `transfer.LiveProgress` (atomic, `@[heap]`), HTTP per-chunk hook via `FetcherConf.live_progress`, `Options.live_progress` segment fallback, `MediaFetcher.live_progress`/`cancel`, `torrent.ClientConfig.live_progress`/`cancel` |

| 5 | fluxdl | bug (P1) | `aria2.unpause` / `unpauseAll` only flipped the status string: the worker had already been stopped by pause and no new token or worker was created, so a paused download could never continue. | fixed: fresh cancel token, slot-checked restart, `to_start` list for unpauseAll; covered by `test_unpause_restarts_the_worker` |
| 6 | fluxdl | bug (P1) | FTP and SFTP cached whole file bodies in memory (`map[string][]u8`) for the life of the process; a multi-GB download stayed resident. | fixed: `transfer.BodyCache` on disk plus `transfer.copy_segment` streaming; the cache file is deleted once the whole body is copied |
| 7 | termkit | gap (P2) | `CmdFn` runs synchronously inside the frame loop, so a blocking command freezes rendering; there was no background-message command. | fixed: `termkit.async_cmd(fn () Msg)` runs on a thread and delivers through a drained channel; `async_cmd_test.v` |
| 8 | fluxdl | gap (P1) | Torrent downloads always restarted from zero: nothing checked pieces already on disk and the client had no resume path. | fixed: `ClientConfig.check_existing` hashes existing pieces, skips valid ones, reports verified bytes to `live_progress`, and returns early when complete; `torrent/check_test.v` covers single- and multi-file layouts |
| 9 | fluxdl | bug (P1) | The CLI resumed from `os.file_size(path)`, which is not a contiguous prefix for a multi-connection partial file with holes; it could report success on a corrupt file. | fixed: `SegmentLog` is persisted beside the output and resumed from its contiguous prefix; deleted when the file completes |
| 10 | fluxdl | gap (P2) | The RPC daemon never reported live `completedLength`: the worker kept its progress local, so a client's bar sat at zero until a transfer ended. | fixed: per-gid live sinks, the per-row status cache bypassed only for live rows, `getFiles` uses the same value; `test_live_progress_is_visible_and_bypasses_the_cache` |
| 11 | fluxdl | hygiene (P3) | Five untouched files failed `v fmt -l` under V 0.5.3. | fixed: `v fmt -w` on all five; the 12-line diff is whitespace/wrapping only and their suites (guard, handoff, plan, scheduler) pass |
| 12 | fluxdl | gap (P1) | A restarted RPC worker (unpause, supervisor) began at byte zero; the range information fluxdm kept was not available to the daemon. | fixed: `transfer.SegmentLog` is public and shared by fluxdl, rpc and fluxdm; rpc resumes from its prefix and seeds the live sink; `test_a_restarted_worker_resumes_from_the_segment_log` |

Baseline after fixes: formatting clean - termkit `v test .` 23/23 green; fluxdl `v test .` 41/41 green; fluxdm `v test . engine/` green. HTTP and HLS were also run end-to-end against local loopback servers (`--smoke`), including a media double-count fix in fluxdm's sink wiring.
