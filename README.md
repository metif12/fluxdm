# fluxdm

A terminal download manager built on [fluxdl](https://github.com/mahdirir/fluxdl)
and [termkit](https://github.com/mahdirir/termkit).

```
 fluxdm 0.1.0   active 1 · waiting 2 · paused 0   ↓ 4.2 MiB/s
 > active  ubuntu.iso              [██████░░] 68%   684 MiB/1000 MiB   4.2 MiB/s
   waiting debian.iso              [░░░░░░░░]  0%
   paused  archive.zip             [████░░░░] 42%
 Details
   https://example.com/ubuntu.iso
   C:\Users\MR\Downloads\ubuntu.iso
   active · 684.0 MiB of 1000.0 MiB
 j/k move · a add · p pause · x remove · ? help · q quit
```

## Build

```powershell
v build .
```

The project depends on `mahdirir.fluxdl` and `mahdirir.termkit`. During
development both are linked to their checkouts in `C:\Users\MR\Projects`
(`v link` / a junction in `~/.vmodules/mahdirir`).

fluxdm needs the fluxdl checkout that carries `transfer.LiveProgress` and
`transfer.SegmentLog`; an older vpm install of fluxdl will not compile it.
The findings that drove those changes are in [`docs/FINDINGS.md`](docs/FINDINGS.md).

## Run

```powershell
.\fluxdm.exe
```

Non-interactive checks used by CI and during development:

```powershell
.\fluxdm.exe --check                    # imports resolve, no TUI
.\fluxdm.exe --smoke http://host/file   # one real download, then exit
```

`--smoke` downloads into `%TEMP%\fluxdm-smoke` and exits non-zero unless the
row reaches `complete`.

## Keys

| Key | Action |
|---|---|
| `j` / `k`, arrows | move the selection |
| `a` | add a URL, magnet, `.torrent` or Metalink path |
| `/` | filter the queue (`esc` clears while editing) |
| `enter` | queue what was typed (`esc` cancels) |
| `p` | pause / resume the selected row |
| `x` / `X` | remove the row / remove and delete its file |
| `r` | retry a failed row |
| `?` | toggle the full key help |
| `q` | save the queue and quit |

## What it downloads

- HTTP(S) URLs, multi-connection with resume from the contiguous byte prefix
- FTP and SFTP URLs
- HLS (`.m3u8`) and DASH (`.mpd`) manifests
- `.torrent` files and magnet links
- Metalink 3/4 documents (local path or URL), with mirror URLs, SHA-256
  verification and chunk hashes

## Layout

```
main.v        MVU wiring, add/keys/session, CLI entry points
view.v        rendering: queue rows, details, help
model_test.v  headless MVU tests
engine/       the download queue: slots, workers, session, Metalink
  engine.v    queue, worker slots, transport selection
  item.v      Item / Status / Snapshot
  store.v     fluxdl.session <-> queue
  metalink_add.v  Metalink expansion
```

The engine owns one mutex around queue state; worker threads only touch
atomic byte sinks and the queue under that lock. The UI thread polls a
snapshot every 200 ms, so the model is never shared with a worker.

## Configuration

`~/.fluxdm/config.conf`, in the same key=value format fluxdl reads:

```
dir=D:/Downloads
max-concurrent=3
max-connection-per-server=4
min-split-size=1048576
max-download-limit=0
```

`FLUXDM_DIR` overrides `dir`. The queue is saved on a clean quit or Ctrl-C to
`~/.fluxdm/session.txt` in aria2's session format.

## Limits

- Pause takes effect between segments (between pieces for torrents, between
  segments for media). FTP/SFTP are whole-file fetches, so they stop at the
  file boundary.
- Torrent resume re-hashes pieces already on disk, which costs one read pass
  over the existing data at startup.
- The window is keyboard-only; mouse support is not wired.
- The queue is saved on a clean quit or Ctrl-C to `~/.fluxdm/session.txt`.

## Findings

Library bugs found while building this are logged in
[`docs/FINDINGS.md`](docs/FINDINGS.md), with their fixes and test evidence.
