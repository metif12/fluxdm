module engine

import sync

// ByteRange is one fully written segment, inclusive at both ends.
pub struct ByteRange {
pub:
	first i64
	last  i64
}

// contiguous_prefix returns how many bytes from zero are covered by ranges.
// A multi-connection download writes ranges out of order, so the file size is
// not a safe resume offset; the covered prefix is.
pub fn contiguous_prefix(ranges []ByteRange) i64 {
	mut sorted := ranges.clone()
	sorted.sort(a.first < b.first)
	mut cur := i64(0)
	for r in sorted {
		if r.last < cur {
			continue
		}
		if r.first > cur {
			break
		}
		cur = r.last + 1
	}
	return cur
}

// RangeLog collects finished segments from the transfer's worker threads.
// The fetcher is called from several goroutines, so the log is locked and
// heap-allocated rather than owned by one stack.
@[heap]
struct RangeLog {
mut:
	mu     sync.Mutex
	ranges []ByteRange
}

fn (mut r RangeLog) record(first i64, last i64) {
	r.mu.lock()
	r.ranges << ByteRange{
		first: first
		last:  last
	}
	r.mu.unlock()
}

fn (mut r RangeLog) prefix() i64 {
	r.mu.lock()
	defer {
		r.mu.unlock()
	}
	return contiguous_prefix(r.ranges)
}
