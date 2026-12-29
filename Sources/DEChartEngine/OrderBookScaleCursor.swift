import Foundation

/// The intensity scale of a history as it was at a playhead: over every size recorded up to then, and none after.
///
/// It depends only on the playhead, so it is the same after a seek as after playing there, and it moves as calmly as
/// it does live. While playing, only the books the playhead passed since the last frame are counted.
struct OrderBookScaleCursor {
    /// The segment the playhead is in, how many of its columns are counted, and what that count builds on.
    private var storage: OrderBookStorage?
    private var firstMs: Int64 = 0
    private var counted = 0
    private var histogram = SizeHistogram()

    mutating func scale(of history: OrderBookHistory, until ms: Int64) -> OrderBookScale {
        let (segments, scale) = history.contents()
        guard let newest = segments.last, let oldest = segments.first else { return scale }
        if ms >= newest.storage.startMs + Int64(newest.startMs(newest.count - 1)) { return scale }
        var index = segments.count - 1
        while index >= 0, segments[index].storage.startMs > ms { index -= 1 }
        guard index >= 0, let current = segments[index].cut(at: ms) else { return OrderBookScale() }

        // The earlier segments are complete, so their own counts are final.
        if storage !== current.storage || firstMs != oldest.storage.startMs || abs(current.count - counted) > current.count {
            storage = current.storage
            firstMs = oldest.storage.startMs
            histogram = SizeHistogram()
            for segment in segments[..<index] { histogram.add(segment.storage.histogram) }
            counted = 0
        }
        while counted < current.count {
            forEachCell(counted) { histogram.add($0) }
            counted += 1
        }
        while counted > current.count {
            counted -= 1
            forEachCell(counted) { histogram.remove($0) }
        }
        return histogram.scale()
    }

    private func forEachCell(_ column: Int, _ body: (UInt16) -> Void) {
        guard let storage else { return }
        let c = storage.columns[column]
        let cells = storage.cells + Int(c.offset)
        var row = 0
        while row < Int(c.rows) {
            if cells[row] != 0 { body(cells[row]) }
            row += 1
        }
    }
}
