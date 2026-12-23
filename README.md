# fluxdm

A terminal download manager for [V](https://vlang.io), built on
[fluxdl](https://github.com/mahdirir/fluxdl) and
[termkit](https://github.com/mahdirir/termkit).

fluxdm puts a lazygit-style interface on the fluxdl engine: a section rail, a
live queue with per-row progress, and details underneath. HTTP(S), FTP, SFTP,
HLS/DASH, BitTorrent and Metalink all land in the same window, with
pause/resume, mirror failover, safe resume and a queue that survives restarts.

```
 fluxdm v0.3.0                                        ↓ 8.4 MiB/s  ▁▂▄▆█   3 waiting
──────────────────────────────────────────────────────────────────────────────────────────
 ▸ Active       2     > ubuntu-24.04.iso    ███████████░░░  68%   684MiB/1.0GiB  4.2MiB/s
   Waiting      3       debian-12.iso       ████░░░░░░░░░░  23%   120MiB/520MiB  2.1MiB/s
   Paused       1
   Done         4
   Error        0
──────────────────────────────────────────────────────────────────────────────────────────
 ubuntu-24.04.iso
 https://releases.ubuntu.com/24.04/ubuntu-24.04-desktop-amd64.iso
 C:\Users\MR\Downloads\ubuntu-24.04.iso
 active · 684MiB of 1.0GiB · 4.2MiB/s · ETA 01:14
──────────────────────────────────────────────────────────────────────────────────────────
 a add · p pause/resume · x remove · X delete · r retry · s sort · / filter · ? help · q quit
```

Below 80 columns the section rail becomes a tab strip and the details pane
shrinks to two lines. Mouse clicks and scrolling work in both modes.

## Features

- **One queue for every transport**: HTTP(S), FTP, SFTP, HLS, DASH, torrents,
  magnets and Metalink documents.
- **Multi-connection HTTP(S)** with mirror failover and resume from the
  contiguous verified prefix, never from a guessed file size.
- **Live progress** per chunk, segment, media segment or torrent piece, with
  speed, ETA and a header sparkline, plus a per-item segment strip and
  peer/seed/upload counters in the details pane.
- **Pause, resume, retry, remove** - with or without the partial file - and
  reordering of waiting rows.
- **Persistent state**: the unfinished queue and the Done/Error history come
  back after a restart.
- **Seeding controls**: a finished torrent can be served to inbound peers with
  `S`, showing uploaded bytes and connected peers; `S` again stops it, and
  quitting stops every seed loop.
- **Keyboard-first, mouse-aware**: sections, filtering, sorting and a help
  overlay.
- **Testable without a terminal**: the engine is driven by fake transports, and
  the MVU loop is tested headlessly.

## Requirements

- V 0.5.3 or newer (the installed compiler on the development machine).
- `mahdirir.fluxdl` and `mahdirir.termkit`, installed from vpm:

  ```powershell
  v install mahdirir.fluxdl
  v install mahdirir.termkit
  ```

  fluxdm uses fluxdl's live progress and segment log (`transfer.LiveProgress`,
  `transfer.SegmentLog`). Until the next fluxdl release carries them, install
  fluxdl from its git branch instead of vpm.

## Build

```powershell
v build .
```

## Run

```powershell
.\fluxdm.exe
```

Non-interactive checks used during development:

```powershell
.\fluxdm.exe --check                    # imports resolve, no TUI
.\fluxdm.exe --smoke http://host/file   # one real download, then exit
```

`--smoke` downloads into `%TEMP%\fluxdm-smoke` and exits non-zero unless the
row reaches `complete`.

## Keys

| Key | Action |
|---|---|
| `1`-`5` | jump to a section (Active, Waiting, Paused, Done, Error) |
| `tab`, `h` / `l` | switch between the section rail and the list |
| `j` / `k`, arrows | move in the focused pane |
| `a` | add a URL, magnet, `.torrent` or Metalink path |
| `/` | filter the current section (`esc` clears while editing) |
| `enter` | queue what was typed (`esc` cancels) |
| `p` | pause / resume the selected row (or all marked rows) |
| `S` | start / stop seeding a finished torrent |
| `v` / `V` | mark a row / clear all marks |
| `L` | toggle the event log pane |
| `x` / `X` | remove the row / remove and delete its file |
| `y` / `d` / `n` | in the remove prompt: keep file / delete file / cancel |
| `r` | retry a failed row |
| `J` / `K` | move a waiting row down / up |
| `o` / `O` | open the finished file / its folder |
| `c` | clear Done and Error rows |
| `s` | cycle sort: added / name / size / speed |
| `,` | settings (dir, concurrency, connections, split size, speed limit) |
| `?` | toggle the full key help |
| `q` | save the queue and quit |

Done and Error rows persist across restarts (`~/.fluxdm/history.txt`); the
unfinished queue is saved to `~/.fluxdm/session.txt`.

## Configuration

`~/.fluxdm/config.conf`, in the same key=value format fluxdl reads:

```
dir=D:/Downloads
max-concurrent=3
max-connection-per-server=4
min-split-size=1048576
max-download-limit=0
```

`FLUXDM_DIR` overrides `dir`.

## What it downloads

- HTTP(S) URLs, multi-connection with resume from the contiguous byte prefix
- FTP and SFTP URLs
- HLS (`.m3u8`) and DASH (`.mpd`) manifests
- `.torrent` files and magnet links
- Metalink 3/4 documents (local path or URL), with mirror URLs, SHA-256
  verification and chunk hashes

## How it is put together

```
main.v        MVU wiring: model, keys, sections, filter, confirmation
view.v        rendering: rail, rows, details, footer, modal panels
model_test.v  headless MVU tests
engine/       the download queue
  engine.v      slots, workers, reorder, transport selection
  item.v        Item / Status / Snapshot
  store.v       fluxdl.session <-> queue
  history.v     persisted Done/Error rows
  metalink_add.v  Metalink expansion
```

The engine owns one mutex around queue state; worker threads only touch atomic
byte sinks and the queue under that lock. The UI thread polls a snapshot every
200 ms, so the model is never shared with a worker.

## Tests

```powershell
v test . engine/     # model, engine, history and the gated swarm test
```

The loopback swarm test runs only when asked:

```powershell
$env:FLUXDM_LOCAL_SWARM='1'; v test engine/
```

## Limits

- Pause takes effect between segments (between pieces for torrents, between
  segments for media). FTP/SFTP are whole-file fetches, so they stop at the
  file boundary.
- Torrent resume re-hashes pieces already on disk, which costs one read pass
  over the existing data at startup.
- HLS/DASH assembly resumes from a segment log beside the output: an
  interrupted download continues at the first missing segment instead of
  appending the playlist again. A playlist that changed mid-download keeps
  only the unchanged prefix.

## Findings

Library bugs found while building this are logged in
[`docs/FINDINGS.md`](docs/FINDINGS.md), with their fixes and test evidence.

## License

MIT - see [LICENSE](LICENSE).
