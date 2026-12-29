import Foundation
import Metal

/// One column of cells: a snapshot, or the maximum over a power of two of them. Must match HeatmapColumn in Chart.metal.
///
/// A pause between snapshots is one or more columns without rows ("pads"), so books on both sides can share a segment.
struct OrderBookColumn {
    /// First cell, relative to the segment's cells.
    var offset: UInt32
    /// Lowest price bucket.
    var low: Int32
    var rows: UInt32
    /// Start of the first book in it, relative to the segment's start.
    var startMs: UInt32
    /// Where its last book ends. 0 is where the snapshot after it begins. For a pad, the start of the book after the pause.
    var endMs: UInt32 = 0

    var isPad: Bool { rows == 0 && endMs != 0 }
}

/// The longest stretch without a book that merged columns paint over, for each time level.
struct OrderBookHoles: Equatable {
    private var longest = SIMD16<UInt32>()

    /// Snapshots `i` and `j` follow each other with nothing between them for `ms`.
    mutating func add(between i: Int, and j: Int, ms: UInt32) {
        for level in min(Int.bitWidth - (i ^ j).leadingZeroBitCount, 16)..<16 { longest[level] = max(longest[level], ms) }
    }

    /// The coarsest level that hides no stretch longer than `ms`.
    func level(hiding ms: Double) -> Int {
        var level = 0
        while level < 15, Double(longest[level + 1]) <= ms { level += 1 }
        return level
    }
}

/// Price pyramid of one column: level p holds one cell per 4^p buckets, aligned to multiples of 4^p in absolute
/// price, so neighboring columns with different ranges merge the same buckets.
enum OrderBookPyramid {
    static let levels = 6 // must match HEATMAP_PRICE_LEVELS in Chart.metal

    static func cellCount(low: Int, rows: Int) -> Int {
        guard rows > 0 else { return 0 }
        var n = 0
        for p in 0..<levels { n += ((low + rows - 1) >> (2 * p)) - (low >> (2 * p)) + 1 }
        return n
    }

    /// Upper bound of cellCount for any alignment.
    static func cellBound(rows: Int) -> Int { rows + rows / 3 + 2 * levels }

    /// Raises each cell of `to` to the larger size of the two.
    static func merge(_ from: UnsafeMutablePointer<UInt16>, into to: UnsafeMutablePointer<UInt16>, rows: Int) {
        var i = 0
        while i < rows {
            if from[i] & 0x7FFF > to[i] & 0x7FFF { to[i] = from[i] }
            i += 1
        }
    }

    /// Fills levels 1... from level 0, which starts at `cells`.
    /// Plain while loops here and in the merge: they run per cell, and range iteration is many times slower in debug builds.
    static func build(_ cells: UnsafeMutablePointer<UInt16>, low: Int, rows: Int) {
        guard rows > 0 else { return }
        var source = cells, lo = low, hi = low + rows - 1
        for _ in 1..<levels {
            let target = source + (hi - lo + 1)
            let coarseLow = lo >> 2, coarseHigh = hi >> 2
            target.update(repeating: 0, count: coarseHigh - coarseLow + 1)
            var i = lo
            while i <= hi {
                let code = source[i - lo], j = (i >> 2) - coarseLow
                if code & 0x7FFF > target[j] & 0x7FFF { target[j] = code }
                i += 1
            }
            source = target
            lo = coarseLow
            hi = coarseHigh
        }
    }
}

/// The memory of one segment: column headers for every time level, then the cells. Written once, front to back.
final class OrderBookStorage: @unchecked Sendable {
    let buffer: any MTLBuffer
    let startMs: Int64
    let bucketSize: Double
    /// Prices are measured from here on the GPU, so they stay exact in float.
    let referenceBucket: Int
    let columnCapacity: Int
    let cellCapacity: Int
    let cellsOffset: Int
    var histogram = SizeHistogram()

    init?(device: any MTLDevice, startMs: Int64, bucketSize: Double, referenceBucket: Int, columnCapacity: Int, cellCapacity: Int) {
        self.startMs = startMs
        self.bucketSize = bucketSize
        self.referenceBucket = referenceBucket
        self.columnCapacity = columnCapacity
        self.cellCapacity = cellCapacity
        cellsOffset = Self.headerCount(columnCapacity) * MemoryLayout<OrderBookColumn>.stride
        guard let buffer = device.makeBuffer(length: cellsOffset + cellCapacity * 2, options: .storageModeShared) else { return nil }
        buffer.label = "order book cells"
        self.buffer = buffer
    }

    /// What the system really set aside, which is more than the length asked for.
    var byteCount: Int { buffer.allocatedSize + histogram.byteCount }

    /// `byteCount` before allocating. Metal rounds up to whole pages above one page.
    static func byteCount(columns: Int, cells: Int) -> Int {
        let length = headerCount(columns) * MemoryLayout<OrderBookColumn>.stride + cells * 2
        return (length > pageSize ? (length + pageSize - 1) / pageSize * pageSize : length) + SizeHistogram().byteCount
    }
    static let pageSize = 16 << 10
    var columns: UnsafeMutablePointer<OrderBookColumn> { buffer.contents().assumingMemoryBound(to: OrderBookColumn.self) }
    var cells: UnsafeMutablePointer<UInt16> { (buffer.contents() + cellsOffset).assumingMemoryBound(to: UInt16.self) }

    /// Columns of all time levels: n, n/2, n/4, ..., 1, each rounded up.
    static func headerCount(_ columns: Int) -> Int {
        var n = max(columns, 1), total = n
        while n > 1 { n = (n + 1) / 2; total += n }
        return total
    }

    /// Where a time level's headers start.
    func headerBase(level: Int) -> Int {
        var n = columnCapacity, base = 0
        for _ in 0..<level { base += n; n = (n + 1) / 2 }
        return base
    }
}

/// A run of snapshots, as published to readers.
struct OrderBookSegment: @unchecked Sendable {
    var storage: OrderBookStorage
    /// Snapshots readers may look at, with the pads between them.
    var count: Int
    /// Snapshots without the pads.
    var books = 0
    /// Average time a book is shown, up to the newest one. 0 without pads.
    var averageHoldMs = 0.0
    var holes = OrderBookHoles()
    /// Where the newest snapshot ends, relative to the segment's start.
    var endMs: UInt32
    /// Closed segments have every time level complete; an open one only the columns whose snapshots have all arrived.
    var isClosed: Bool

    var levelCount: Int {
        guard count > 0 else { return 0 }
        let floorLevel = Int.bitWidth - 1 - count.leadingZeroBitCount
        return isClosed && count > 1 << floorLevel ? floorLevel + 2 : floorLevel + 1
    }

    func columnCount(level: Int) -> Int {
        isClosed ? (count + (1 << level) - 1) >> level : count >> level
    }

    func column(level: Int, _ index: Int) -> OrderBookColumn { storage.columns[storage.headerBase(level: level) + index] }
    func startMs(_ index: Int) -> UInt32 { storage.columns[index].startMs }

    /// The segment as it was at `ms`, or nil before its first snapshot. No size or price in the result comes
    /// from later; only the choice of a zoomed-out detail level still looks at the whole segment.
    func cut(at ms: Int64) -> OrderBookSegment? {
        guard count > 0, ms >= storage.startMs else { return nil }
        let t = min(ms, storage.startMs + 1 << 32) - storage.startMs
        var lo = 0, hi = count
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if Int64(startMs(mid)) <= t { lo = mid } else { hi = mid }
        }
        // Pads know when the next book comes.
        while hi > 1, storage.columns[hi - 1].isPad { hi -= 1 }
        var result = self
        if hi < count {
            result.count = hi
            result.isClosed = false
            result.endMs = startMs(hi)
        }
        result.endMs = UInt32(min(Int64(result.endMs), t))
        return result
    }

    /// The snapshot shown at a time relative to the segment's start.
    private func snapshot(at ms: Double) -> Int? {
        guard count > 0, ms >= 0, ms < Double(endMs) else { return nil }
        var lo = 0, hi = count
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if Double(startMs(mid)) <= ms { lo = mid } else { hi = mid }
        }
        return lo
    }

    func largest(from: Double, to: Double, buckets: ClosedRange<Int>) -> (code: UInt16, bucket: Int)? {
        guard count > 0, from < Double(endMs), to >= 0,
              let first = snapshot(at: max(from, 0)), let last = snapshot(at: min(to, Double(endMs) - 1)), first <= last else { return nil }
        var best: (code: UInt16, bucket: Int) = (0, 0)
        for i in first...last {
            let c = storage.columns[i]
            let lo = max(buckets.lowerBound, Int(c.low)), hi = min(buckets.upperBound, Int(c.low) + Int(c.rows) - 1)
            guard lo <= hi else { continue }
            for bucket in lo...hi {
                let code = storage.cells[Int(c.offset) + bucket - Int(c.low)]
                if code & 0x7FFF > best.code & 0x7FFF { best = (code, bucket) }
            }
        }
        return best.code == 0 ? nil : best
    }

    /// The snapshots from `first` on that an open segment hasn't merged at `level` yet, as the fewest finer columns.
    func tail(from first: Int, below level: Int) -> [OrderBookColumn] {
        var columns: [OrderBookColumn] = []
        var next = first
        for finer in stride(from: level - 1, through: 0, by: -1) where count - next >= 1 << finer {
            columns.append(column(level: finer, next >> finer))
            next += 1 << finer
        }
        return columns
    }

    /// The cells of a column by price index at a pyramid level (tests).
    func cells(level: Int, column index: Int, priceLevel: Int) -> [Int: UInt16] {
        let c = column(level: level, index)
        guard c.rows > 0 else { return [:] }
        var p = storage.cells + Int(c.offset), lo = Int(c.low), hi = lo + Int(c.rows) - 1
        for _ in 0..<priceLevel { p += hi - lo + 1; lo >>= 2; hi >>= 2 }
        return Dictionary(uniqueKeysWithValues: (lo...hi).map { ($0, p[$0 - lo]) })
    }
}

/// A snapshot sorted into price buckets, reused between appends.
struct ColumnScratch {
    private(set) var low = 0
    private(set) var rows = 0
    private(set) var center = 0
    private var bids: [Double] = []
    private var asks: [Double] = []
    private var indexes: [(bucket: Int, size: Double, isAsk: Bool)] = []

    mutating func load(_ snapshot: OrderBookSnapshot, bucket: Double) {
        indexes.removeAll(keepingCapacity: true)
        var bestBid = Int.min, bestAsk = Int.max
        for level in snapshot.bids where level.size > 0 && level.size.isFinite {
            guard let i = OrderBookHistory.bucketIndex(level.price, bucket) else { continue }
            bestBid = max(bestBid, i)
            indexes.append((i, level.size, false))
        }
        for level in snapshot.asks where level.size > 0 && level.size.isFinite {
            guard let i = OrderBookHistory.bucketIndex(level.price, bucket) else { continue }
            bestAsk = min(bestAsk, i)
            indexes.append((i, level.size, true))
        }
        low = 0
        rows = 0
        guard !indexes.isEmpty else { return }
        center = bestBid == .min ? bestAsk : bestAsk == .max ? bestBid : (bestBid + bestAsk) >> 1
        let window = (center - OrderBookHistory.maximumBuckets / 2)...(center + OrderBookHistory.maximumBuckets / 2 - 1)
        var lo = Int.max, hi = Int.min
        for entry in indexes where window.contains(entry.bucket) {
            lo = min(lo, entry.bucket)
            hi = max(hi, entry.bucket)
        }
        guard lo <= hi else { return } // a crossed book whose two sides are both far from the middle
        low = lo
        rows = hi - lo + 1
        if bids.count < rows {
            bids = Array(repeating: 0, count: rows)
            asks = bids
        }
        for i in 0..<rows { bids[i] = 0; asks[i] = 0 }
        for entry in indexes where window.contains(entry.bucket) {
            if entry.isAsk { asks[entry.bucket - lo] += entry.size } else { bids[entry.bucket - lo] += entry.size }
        }
    }

    /// The larger side wins a bucket both sides touch.
    func code(_ row: Int) -> UInt16 {
        asks[row] > bids[row] ? OrderBookHistory.encode(asks[row], side: .ask) : OrderBookHistory.encode(bids[row], side: .bid)
    }
}

/// Fills one segment. Only the history's writer uses it.
final class OrderBookSegmentWriter {
    let storage: OrderBookStorage
    private let device: any MTLDevice
    private(set) var count = 0
    private(set) var cellsUsed = 0
    private(set) var books = 0
    private(set) var holes = OrderBookHoles()
    private var litMs = 0.0
    private var lastBook = 0
    private var lastLit = -1
    private var runStart = 0
    private var mergedColumns = 0
    private var low = Int.max
    private var high = Int.min
    private let headerBases: [Int]

    var averageHoldMs: Double { count > books && books > 1 ? litMs / Double(books - 1) : 0 }

    /// Merged columns cover the whole price range seen so far, so a range beyond this starts a new segment.
    private static let maximumRows = 4 * OrderBookHistory.maximumBuckets

    /// Columns and cells to allocate for a segment that starts with `first`.
    static func capacity(first: ColumnScratch, cellsPerColumn: Double?, byteLimit: Int) -> (columns: Int, cells: Int) {
        let own = OrderBookPyramid.cellBound(rows: first.rows)
        // The time levels double the cells, and a little more because merged columns span the price's movement.
        let perColumn = Int((cellsPerColumn.map { max($0 * 1.15, Double(own)) } ?? Double(own) * 2.6).rounded(.up))
        func headers(_ columns: Int) -> Int { OrderBookStorage.headerCount(columns) * MemoryLayout<OrderBookColumn>.stride }
        // Room to finish the time levels after a few steps of price movement, whatever the estimate says.
        func cells(_ columns: Int) -> Int {
            columns * perColumn + (Int.bitWidth - columns.leadingZeroBitCount + 1) * OrderBookPyramid.cellBound(rows: 2 * first.rows + 64)
        }
        // Whole pages, so rounding up can't exceed the limit.
        let available = (byteLimit - SizeHistogram().byteCount) / OrderBookStorage.pageSize * OrderBookStorage.pageSize
        var columns = 1_024
        while columns > 64, headers(columns) + 2 * cells(columns) > available { columns /= 2 }
        return (columns, min(cells(columns), (available - headers(columns)) / 2))
    }

    init?(device: any MTLDevice, ms: Int64, bucket: Double, first: ColumnScratch, capacity: (columns: Int, cells: Int)) {
        guard let storage = OrderBookStorage(device: device, startMs: ms, bucketSize: bucket, referenceBucket: first.center,
                                             columnCapacity: capacity.columns, cellCapacity: capacity.cells) else { return nil }
        self.storage = storage
        self.device = device
        var bases = [0], n = capacity.columns
        while n > 1 { bases.append(bases.last! + n); n = (n + 1) / 2 }
        headerBases = bases
    }

    func relative(_ ms: Int64) -> UInt32 { UInt32(clamping: ms - storage.startMs) }

    /// Whether the segment takes `pads` and then the snapshot, and can still complete its time levels.
    func fits(_ column: ColumnScratch, pads: Int, ms: Int64, bucket: Double) -> Bool {
        let n = count + pads + 1
        guard n <= storage.columnCapacity, bucket == storage.bucketSize, ms - storage.startMs < 1 << 31 else { return false }
        // The run has outgrown the place it began at: its merged columns would reach over the pause before it.
        if pads == 0, runStart > 0, n - runStart > 1 << runStart.trailingZeroBitCount { return false }
        // A segment that began with empty books has its price reference still to prove useful.
        if low > high, column.rows > 0, abs(column.low - storage.referenceBucket) > Self.maximumRows { return false }
        let lo = column.rows > 0 ? min(low, column.low) : low
        let hi = column.rows > 0 ? max(high, column.low + column.rows - 1) : high
        guard lo <= hi else { return true }
        let rows = hi - lo + 1
        let missing = 1 + OrderBookStorage.headerCount(n) - n - mergedColumns
        return rows <= Self.maximumRows && cellsUsed + missing * OrderBookPyramid.cellBound(rows: rows) <= storage.cellCapacity
    }

    /// Pads that bring the next book to a multiple of `alignment`, a power of two. At least one: it marks the pause.
    func pads(alignment: Int) -> Int { (count / alignment + 1) * alignment - count }

    /// Marks a pause from `start` until the book at `ms`, which follows.
    func appendPads(_ n: Int, from start: Int64, until ms: Int64) {
        litMs += Double(start - storage.startMs) - Double(storage.columns[lastBook].startMs)
        lastBook = -1
        for _ in 0..<n {
            storage.columns[count] = OrderBookColumn(offset: 0, low: 0, rows: 0, startMs: relative(start), endMs: relative(ms))
            count += 1
            mergeCompletedColumns()
        }
        runStart = count
    }

    func append(_ column: ColumnScratch, ms: Int64, histogram: inout SizeHistogram) {
        let start = relative(ms)
        let cells = storage.cells + cellsUsed
        for row in 0..<column.rows {
            let code = column.code(row)
            cells[row] = code
            if code != 0 { histogram.add(code); storage.histogram.add(code) }
        }
        OrderBookPyramid.build(cells, low: column.low, rows: column.rows)
        storage.columns[count] = OrderBookColumn(offset: UInt32(cellsUsed), low: Int32(column.low), rows: UInt32(column.rows), startMs: start)
        cellsUsed += OrderBookPyramid.cellCount(low: column.low, rows: column.rows)
        if column.rows > 0 {
            low = min(low, column.low)
            high = max(high, column.low + column.rows - 1)
            if lastLit >= 0, lastLit + 1 < count { holes.add(between: lastLit, and: count, ms: start - storage.columns[lastLit + 1].startMs) }
            lastLit = count
        }
        if books > 0, lastBook >= 0 { litMs += Double(start - storage.columns[lastBook].startMs) }
        lastBook = count
        books += 1
        count += 1
        mergeCompletedColumns()
    }

    /// Merges every pair completed by the newest column into the next level.
    private func mergeCompletedColumns() {
        var level = 0
        while level + 1 < headerBases.count, count & ((2 << level) - 1) == 0 {
            let index = (count >> (level + 1)) - 1
            merge(level: level, 2 * index, 2 * index + 1, into: index)
            level += 1
        }
    }

    /// Completes every time level with the leftover snapshots. Nothing is appended afterwards.
    func finish() {
        var n = count, level = 0
        while n > 1 {
            let next = (n + 1) / 2
            if next > count >> (level + 1) {
                merge(level: level, 2 * next - 2, 2 * next - 1 < n ? 2 * next - 1 : nil, into: next - 1)
            }
            n = next
            level += 1
        }
    }

    private func merge(level: Int, _ a: Int, _ b: Int?, into index: Int) {
        let source = storage.columns + headerBases[level]
        let target = storage.columns + headerBases[level + 1] + index
        mergedColumns += 1
        let first = source[a]
        // A lone or empty partner adds nothing: point at the same cells.
        guard let b else { target.pointee = first; return }
        let second = source[b]
        guard second.rows > 0 else {
            target.pointee = first
            if first.rows > 0, first.endMs == 0 { target.pointee.endMs = second.startMs }
            return
        }
        guard first.rows > 0 else { target.pointee = second; return }
        let lo = min(first.low, second.low)
        let hi = max(first.low + Int32(first.rows), second.low + Int32(second.rows))
        let rows = Int(hi - lo)
        let cells = storage.cells + cellsUsed
        cells.update(repeating: 0, count: rows)
        for column in [first, second] {
            OrderBookPyramid.merge(storage.cells + Int(column.offset), into: cells + Int(column.low - lo), rows: Int(column.rows))
        }
        OrderBookPyramid.build(cells, low: Int(lo), rows: rows)
        target.pointee = OrderBookColumn(offset: UInt32(cellsUsed), low: lo, rows: UInt32(rows),
                                         startMs: first.startMs, endMs: second.endMs)
        cellsUsed += OrderBookPyramid.cellCount(low: Int(lo), rows: rows)
    }

    /// Size of a copy without the unused reserve, or nil when that would save less than a quarter.
    var compactedByteCount: Int? {
        let bytes = OrderBookStorage.byteCount(columns: count, cells: max(cellsUsed, 1))
        return bytes < storage.byteCount * 3 / 4 ? bytes : nil
    }

    func compacted() -> OrderBookStorage? {
        guard let copy = OrderBookStorage(device: device, startMs: storage.startMs, bucketSize: storage.bucketSize,
                                          referenceBucket: storage.referenceBucket, columnCapacity: count, cellCapacity: max(cellsUsed, 1)) else { return nil }
        var n = count, level = 0
        while true {
            (copy.columns + copy.headerBase(level: level)).update(from: storage.columns + headerBases[level], count: n)
            if n == 1 { break }
            n = (n + 1) / 2
            level += 1
        }
        copy.cells.update(from: storage.cells, count: cellsUsed)
        copy.histogram = storage.histogram
        return copy
    }
}
