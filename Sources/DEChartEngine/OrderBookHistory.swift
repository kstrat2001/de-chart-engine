import Foundation
import Metal
import os

/// Order book snapshots over time, stored as compact price-by-time cells the GPU reads directly.
/// Drives the "heatmap" effect of `ChartView` and `ChartRenderer`.
///
/// Append snapshots from any thread; charts showing the history pick them up on their next frame.
///
/// ```swift
/// let history = OrderBookHistory(bucketSize: 10)
/// history.append(OrderBookSnapshot(time: .now, bids: bids, asks: asks))
/// ```
///
/// Each snapshot becomes one column that covers only the prices its book spans, so there is no fixed price
/// window to move or rebase when the market trends. Columns live in segments of up to 1,024, together
/// with coarser copies in time and price that hold the largest size they cover, for zoomed-out charts.
/// Written cells never change: an append writes new memory only, which is why the GPU needs no copies of it.
/// When the history outgrows `memoryBudget`, its oldest segments are dropped.
public final class OrderBookHistory: @unchecked Sendable {
    public enum Side: Sendable, Equatable {
        case bid, ask
    }

    /// The size that rested in one price bucket at one moment.
    public struct RestingSize: Sendable, Equatable {
        /// The center of the price bucket.
        public var price: Double
        public var size: Double
        public var side: Side

        public init(price: Double, size: Double, side: Side) {
            self.price = price
            self.size = size
            self.side = side
        }
    }

    /// 64 MiB.
    public static let defaultMemoryBudget = 64 << 20
    /// Prices kept per snapshot, in buckets, centered on the middle of the book. Levels further out are ignored.
    public static let maximumBuckets = 2_048

    /// Upper bound for `byteCount`, in bytes (at least 256 KiB). A chart needs a small working area besides, and may hold on
    /// to a dropped part for a moment, until the GPU is done with it.
    public let memoryBudget: Int
    /// A snapshot is shown until the next one, unless that comes later than this many seconds: the pause then stays empty.
    /// `nil` allows ten times the usual spacing, once eight spacings are known.
    public let maximumGap: TimeInterval?

    private struct Published {
        var segments: [OrderBookSegment] = []
        var count = 0
        var byteCount = 0
        var peakByteCount = 0
        var bucketSize: Double?
        var scale = OrderBookScale()
    }

    private let published: OSAllocatedUnfairLock<Published>

    // Everything below belongs to the writer; `published` is only locked to swap in the result.
    private let writeLock = NSLock()
    private var requestedBucket: Double?
    private var writer: OrderBookSegmentWriter?
    private var lastMs: Int64?
    private var spacings: [Int64] = []
    private var spacingIndex = 0
    /// The newest snapshot is shown until here while nothing newer has come.
    private var heldUntil: Int64 = 0
    /// Snapshots since the last pause, and the power of two that books after a pause are aligned to in their segment.
    private var runLength = 0
    private var alignment = 1
    private var histogram = SizeHistogram()
    private var cellsPerColumn: Double?
    private var scratch = ColumnScratch()

    /// - Parameters:
    ///   - bucketSize: height of one price bucket. Levels in the same bucket add up. `nil` takes the first snapshot's own price step.
    ///   - maximumGap: longest pause in seconds that the snapshot before it fills; longer ones stay empty.
    ///     `nil` allows ten times the usual spacing of the snapshots, once eight spacings are known.
    ///   - memoryBudget: upper bound for the memory in bytes; the oldest snapshots are dropped beyond it.
    public init(bucketSize: Double? = nil, maximumGap: TimeInterval? = nil, memoryBudget: Int = OrderBookHistory.defaultMemoryBudget) {
        let bucket = bucketSize.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        requestedBucket = bucket
        self.maximumGap = maximumGap.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.memoryBudget = max(memoryBudget, 256 << 10)
        published = OSAllocatedUnfairLock(uncheckedState: Published(bucketSize: bucket))
    }

    /// Height of one price bucket, or `nil` until the first snapshot has set it.
    public var bucketSize: Double? { published.withLockUnchecked { $0.bucketSize } }
    /// Number of snapshots held.
    public var count: Int { published.withLockUnchecked { $0.count } }
    /// `true` when no snapshots are held.
    public var isEmpty: Bool { count == 0 }
    /// Memory held for the snapshots, in bytes.
    public var byteCount: Int { published.withLockUnchecked { $0.byteCount } }
    /// For tests: the most it held at once, including segments that were being copied.
    var peakByteCount: Int { published.withLockUnchecked { $0.peakByteCount } }
    /// Times of the oldest and newest snapshot held.
    public var timeRange: ClosedRange<Date>? {
        published.withLockUnchecked { p in
            guard let first = p.segments.first, let last = p.segments.last else { return nil }
            return Self.date(first.storage.startMs)...Self.date(last.storage.startMs + Int64(last.startMs(last.count - 1)))
        }
    }

    // MARK: Writing

    /// Adds the newest snapshot. Snapshots that are not newer than the last one, or have no usable time, are ignored.
    /// - Returns: `false` if the snapshot was ignored.
    @discardableResult
    public func append(_ snapshot: OrderBookSnapshot) -> Bool {
        // Metal hands out autoreleased references: in a long loop, dropped buffers would live until its caller returns.
        autoreleasepool {
            writeLock.lock()
            defer { writeLock.unlock() }
            return write(snapshot)
        }
    }

    private func write(_ snapshot: OrderBookSnapshot) -> Bool {
        let seconds = snapshot.time.timeIntervalSince1970
        guard seconds.isFinite, abs(seconds) < 1e14 else { return false }
        let ms = Int64((seconds * 1000).rounded())
        if let lastMs, ms <= lastMs { return false }
        guard let device = Self.device else { return false }

        if requestedBucket == nil, let step = Self.suggestedBucketSize(for: snapshot) {
            requestedBucket = step
        }
        let bucket = requestedBucket ?? 1
        scratch.load(snapshot, bucket: bucket)

        var contiguous = false
        if let lastMs {
            let spacing = ms - lastMs
            // Judged against the usual spacing before this one, so a pause can't raise its own limit.
            let limit = maximumGap.map { $0 * 1000 } ?? (knowsSpacing ? Double(typicalSpacing) * 10 : .infinity)
            contiguous = Double(spacing) <= limit
            if spacings.count < 16 { spacings.append(spacing) } else { spacings[spacingIndex % 16] = spacing }
            spacingIndex += 1
        }

        // Books on both sides of a pause share a segment.
        var pads = 0, fits = writer != nil
        if let writer {
            if !contiguous {
                alignment = max(Self.powerOfTwo(from: min(runLength, Self.largestAlignment)), alignment / 2)
                pads = writer.pads(alignment: alignment)
            }
            fits = fits && writer.fits(scratch, pads: pads, ms: ms, bucket: bucket)
        }
        if let writer, !fits {
            close(writer, nextMs: contiguous ? ms : nil)
            self.writer = nil
        }
        var opened: OrderBookSegment?
        if writer == nil {
            let capacity = OrderBookSegmentWriter.capacity(first: scratch, cellsPerColumn: cellsPerColumn, byteLimit: min(8 << 20, memoryBudget / 4))
            makeRoom(for: OrderBookStorage.byteCount(columns: capacity.columns, cells: capacity.cells), keeping: 0)
            guard let new = OrderBookSegmentWriter(device: device, ms: ms, bucket: bucket, first: scratch, capacity: capacity) else { return false }
            writer = new
            opened = OrderBookSegment(storage: new.storage, count: 0, endMs: 0, isClosed: false)
        }
        guard let writer else { return false }
        if opened == nil, pads > 0 { writer.appendPads(pads, from: min(heldUntil, ms), until: ms) }
        writer.append(scratch, ms: ms, histogram: &histogram)
        lastMs = ms
        runLength = contiguous ? runLength + 1 : 1
        let hold = knowsSpacing ? typicalSpacing : max(spacings.max() ?? 0, Self.firstHoldMs)
        heldUntil = ms + max(1, min(hold, Int64(min((maximumGap ?? .infinity) * 1000, 1e15))))

        let endMs = writer.relative(heldUntil)
        let scale = histogram.scale()
        published.withLockUnchecked { p in
            if let opened {
                p.segments.append(opened)
                p.byteCount += opened.storage.byteCount
                p.peakByteCount = max(p.peakByteCount, p.byteCount)
            }
            let last = p.segments.count - 1
            p.segments[last].count = writer.count
            p.segments[last].books = writer.books
            p.segments[last].averageHoldMs = writer.averageHoldMs
            p.segments[last].holes = writer.holes
            p.segments[last].endMs = endMs
            p.count += 1
            p.bucketSize = requestedBucket
            p.scale = scale
        }
        return true
    }

    /// Adds many snapshots, oldest first whatever their order in `snapshots`.
    public func append(contentsOf snapshots: [OrderBookSnapshot]) {
        let finite = snapshots.filter { $0.time.timeIntervalSince1970.isFinite }
        for snapshot in finite.sorted(by: { $0.time < $1.time }) { append(snapshot) }
    }

    /// Drops every snapshot, for example when the chart switches markets. An automatic bucket size is chosen again.
    public func removeAll(bucketSize: Double? = nil) {
        writeLock.lock()
        defer { writeLock.unlock() }
        requestedBucket = bucketSize.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        writer = nil
        lastMs = nil
        spacings = []
        spacingIndex = 0
        runLength = 0
        alignment = 1
        histogram = SizeHistogram()
        cellsPerColumn = nil
        published.withLockUnchecked { $0 = Published(bucketSize: requestedBucket) }
    }

    /// How long the newest book stays while the usual spacing isn't known: longer than slow feeds take between two books.
    private static let firstHoldMs: Int64 = 20_000
    /// Aligning runs to more columns than this would waste too many of them.
    private static let largestAlignment = 64

    /// Feeds often send a few books at once after connecting, so the first spacings say little.
    private var knowsSpacing: Bool { spacings.count >= 8 }
    /// Median of the recent spacings, so one pause or burst doesn't move it.
    private var typicalSpacing: Int64 { spacings.sorted()[spacings.count / 2] }

    private static func powerOfTwo(from n: Int) -> Int { n < 2 ? 1 : 1 << (Int.bitWidth - (n - 1).leadingZeroBitCount) }

    private func close(_ writer: OrderBookSegmentWriter, nextMs: Int64?) {
        writer.finish()
        cellsPerColumn = Double(writer.cellsUsed) / Double(max(writer.count, 1))
        // A segment cut short gives back the memory it reserved. Frames in flight keep the original alive.
        var storage = writer.storage
        if let bytes = writer.compactedByteCount {
            makeRoom(for: bytes, keeping: 1)
            storage = writer.compacted() ?? storage
        }
        published.withLockUnchecked { p in
            guard let last = p.segments.indices.last else { return }
            if storage !== p.segments[last].storage { p.peakByteCount = max(p.peakByteCount, p.byteCount + storage.byteCount) }
            p.byteCount += storage.byteCount - p.segments[last].storage.byteCount
            p.segments[last].storage = storage
            p.segments[last].isClosed = true
            if let nextMs { p.segments[last].endMs = writer.relative(nextMs) }
        }
    }

    /// Drops the oldest segments, all but `keeping`, until `bytes` more fit into the budget.
    private func makeRoom(for bytes: Int, keeping: Int) {
        let dropped = published.withLockUnchecked { p -> [OrderBookSegment] in
            var n = 0
            while p.byteCount + bytes > memoryBudget, n < p.segments.count - keeping {
                p.byteCount -= p.segments[n].storage.byteCount
                p.count -= p.segments[n].books
                n += 1
            }
            guard n > 0 else { return [] }
            defer { p.segments.removeFirst(n) }
            return Array(p.segments.prefix(n))
        }
        for segment in dropped { histogram.subtract(segment.storage.histogram) }
    }

    // MARK: Reading

    /// What rested at `price` when `time` was the latest moment: the size summed over the price bucket, as the heatmap
    /// shows it zoomed in. `nil` where nothing was recorded or nothing rested. Sizes are exact to about 0.1%.
    public func restingSize(at time: Date, price: Double) -> RestingSize? {
        price.isFinite ? largestSize(from: time, to: time, prices: price...price) : nil
    }

    /// The largest size that rested in `prices` between two times: what one pixel of a zoomed-out heatmap shows.
    /// Nothing after `until` counts.
    func largestSize(from: Date, to: Date, prices: ClosedRange<Double>, until: Int64? = nil) -> RestingSize? {
        // To the millisecond, like the snapshots, so a snapshot's own time finds it.
        let a = (from.timeIntervalSince1970 * 1000).rounded(), b = (to.timeIntervalSince1970 * 1000).rounded()
        guard a.isFinite, b.isFinite, abs(a) < 1e17, abs(b) < 1e17, a <= b, prices.lowerBound.isFinite, prices.upperBound.isFinite else { return nil }
        var best: (code: UInt16, bucket: Int, size: Double) = (0, 0, 1)
        for segment in view(from: Int64(a), to: Int64(b), until: until).segments {
            let bucketSize = segment.storage.bucketSize
            guard let lo = Self.bucketIndex(prices.lowerBound, bucketSize), let hi = Self.bucketIndex(prices.upperBound, bucketSize) else { continue }
            if let found = segment.largest(from: a - Double(segment.storage.startMs), to: b - Double(segment.storage.startMs), buckets: lo...hi),
               found.code & 0x7FFF > best.code & 0x7FFF {
                best = (found.code, found.bucket, bucketSize)
            }
        }
        guard let (size, side) = Self.decode(best.code) else { return nil }
        return RestingSize(price: Double(best.bucket) * best.size, size: size, side: side)
    }

    /// The largest order on each side of the newest snapshot, or of the newest one at `until`.
    func newestWalls(until: Int64? = nil) -> (bid: RestingSize?, ask: RestingSize?) {
        guard let segment = view(from: .min, to: .max, until: until).segments.last, segment.count > 0 else { return (nil, nil) }
        var best: [Side: RestingSize] = [:]
        for (bucket, code) in segment.cells(level: 0, column: segment.count - 1, priceLevel: 0) {
            guard let (size, side) = Self.decode(code), size > best[side]?.size ?? 0 else { continue }
            best[side] = RestingSize(price: Double(bucket) * segment.storage.bucketSize, size: size, side: side)
        }
        return (best[.bid], best[.ask])
    }

    /// The segments that overlap a time range, and how sizes map to intensity. With `until`, the segments are as they
    /// were at that time; the scale isn't (see OrderBookScaleCursor).
    func view(from: Int64, to: Int64, until: Int64? = nil) -> (segments: [OrderBookSegment], scale: OrderBookScale) {
        let to = min(to, until ?? to)
        var (segments, scale) = overlapping(from: from, to: to)
        // Only the last one can reach past `until`.
        if let until, let last = segments.popLast(), let cut = last.cut(at: until) { segments.append(cut) }
        return (segments, scale)
    }

    private func overlapping(from: Int64, to: Int64) -> (segments: [OrderBookSegment], scale: OrderBookScale) {
        published.withLockUnchecked { p in
            var lo = 0, hi = p.segments.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if p.segments[mid].storage.startMs + Int64(p.segments[mid].endMs) <= from { lo = mid + 1 } else { hi = mid }
            }
            var end = lo
            while end < p.segments.count, p.segments[end].storage.startMs <= to { end += 1 }
            return (Array(p.segments[lo..<end]), p.scale)
        }
    }

    func allSegments() -> [OrderBookSegment] { published.withLockUnchecked { $0.segments } }

    /// Every segment, and the scale over all of them.
    func contents() -> (segments: [OrderBookSegment], scale: OrderBookScale) { published.withLockUnchecked { ($0.segments, $0.scale) } }

    // MARK: Encoding

    private static let device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()

    /// Sizes are stored as 15 bits of log2 from 2^-24 to 2^40 (steps of 0.14%), with the top bit set for asks.
    /// 0 is empty. Comparing the low 15 bits compares sizes, and the shader needs the logarithm anyway.
    static func encode(_ size: Double, side: Side) -> UInt16 {
        guard size > 0, size.isFinite else { return 0 }
        let code = UInt16(min(max((log2(size) + 24) / 64 * 32_766, 0), 32_766).rounded()) + 1
        return side == .ask ? code | 0x8000 : code
    }

    static func decode(_ code: UInt16) -> (size: Double, side: Side)? {
        let magnitude = code & 0x7FFF
        guard magnitude > 0 else { return nil }
        return (exp2(Double(magnitude - 1) / 32_766 * 64 - 24), code & 0x8000 == 0 ? .bid : .ask)
    }

    /// The bucket whose center is nearest to `price`, or nil when it can't be addressed.
    static func bucketIndex(_ price: Double, _ bucketSize: Double) -> Int? {
        let index = (price / bucketSize).rounded()
        return index.isFinite && abs(index) < 1_073_741_824 ? Int(index) : nil
    }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    /// The price step of a book: the smallest distance between neighboring levels, or a coarser round step when
    /// the book is so sparse that its levels would not fit in `maximumBuckets`.
    static func suggestedBucketSize(for snapshot: OrderBookSnapshot) -> Double? {
        func valid(_ levels: [OrderBookLevel]) -> [Double] {
            levels.filter { $0.price.isFinite && abs($0.price) < 1e15 && $0.size.isFinite && $0.size > 0 }.map(\.price).sorted()
        }
        let bids = valid(snapshot.bids), asks = valid(snapshot.asks)
        guard let reference = bids.last ?? asks.first else { return nil }
        var gap = Double.infinity
        for prices in [bids, asks] {
            for (a, b) in zip(prices, prices.dropFirst()) where b - a > abs(b) * 1e-12 { gap = min(gap, b - a) }
        }
        guard gap.isFinite else {
            let guess = abs(reference) * 1e-4
            return guess > 0 ? GridTicks.niceStep(span: guess, targetCount: 1) : 1
        }
        // The nearest nine tenths of each side should fit; stray far levels don't count.
        let below: Double = bids.isEmpty ? 0 : bids[bids.count - 1] - bids[bids.count / 10]
        let above: Double = asks.isEmpty ? 0 : asks[asks.count - 1 - asks.count / 10] - asks[0]
        let reach = max(below, above)
        let needed = 2 * reach / Double(maximumBuckets)
        if needed > gap { return GridTicks.niceStep(span: needed * 1.5, targetCount: 1) }
        // Differences of decimal prices carry float noise; six digits are plenty for a step.
        let unit = pow(10, floor(log10(gap)) - 5)
        return (gap / unit).rounded() * unit
    }
}

/// Codes that map to the bottom and the top of the heatmap's regular intensity range.
struct OrderBookScale: Equatable, Sendable {
    var low: Float = 0
    var high: Float = 512
}

/// How often each size occurs, to scale intensity by percentile so one huge order doesn't dim the rest.
struct SizeHistogram {
    static let shift: UInt16 = 6
    private(set) var bins = [Int32](repeating: 0, count: 512)
    private(set) var total = 0
    var byteCount: Int { bins.count * 4 }

    mutating func add(_ code: UInt16) {
        bins[Int((code & 0x7FFF) >> Self.shift)] += 1
        total += 1
    }

    mutating func remove(_ code: UInt16) {
        bins[Int((code & 0x7FFF) >> Self.shift)] -= 1
        total -= 1
    }

    mutating func add(_ other: SizeHistogram) {
        for i in bins.indices { bins[i] += other.bins[i] }
        total += other.total
    }

    mutating func subtract(_ other: SizeHistogram) {
        for i in bins.indices { bins[i] -= other.bins[i] }
        total -= other.total
    }

    /// The code below which `fraction` of the sizes lie, interpolated inside a bin so it moves smoothly.
    func percentile(_ fraction: Double) -> Float {
        let target = fraction * Double(total)
        return bins.withUnsafeBufferPointer { bins in
            var seen = 0.0, i = 0
            while i < bins.count {
                let n = Double(bins[i])
                if n > 0, seen + n >= target { return Float((Double(i) + (target - seen) / n) * Double(1 << Self.shift)) }
                seen += n
                i += 1
            }
            return Float(bins.count << Int(Self.shift))
        }
    }

    func scale() -> OrderBookScale {
        guard total > 0 else { return OrderBookScale() }
        let high = percentile(0.98)
        // At least two octaves, so a book of equal sizes isn't stretched into noise.
        return OrderBookScale(low: min(percentile(0.1), high - 1024), high: high)
    }
}
