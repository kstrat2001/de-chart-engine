import Foundation
import Metal
import simd

// Must match the structs of the same name in Shaders/Chart.metal.

struct HeatmapUniforms {
    var bidColor: SIMD4<Float>
    var askColor: SIMD4<Float>
    var wallColor: SIMD4<Float>
    var opacity: Float
    var gain: Float
    var contrast: Float
    /// Size codes at the bottom of the intensity range, and one over its length.
    var codeLow: Float
    var codeScale: Float
    /// Usual candle spacing, for candles followed by a gap and for the newest one.
    var slotMs: Float
    var candleCount: UInt32
    var pad: UInt32 = 0
}

struct HeatmapDrawUniforms {
    /// Start of the segment, in the same milliseconds as the candle times.
    var startMs: Int64
    /// Instance ids start here (the headers of one time level).
    var firstHeader: UInt32
    var count: UInt32
    /// Where the last column of this draw ends, relative to the segment.
    var endMs: UInt32
    /// Candles to search for the columns' times.
    var candleLow: UInt32
    var candleHigh: UInt32
    var referenceBucket: Int32
    /// Price of the reference bucket's center relative to the chart's base price.
    var referencePrice: Float
    var bucketSize: Float
    var bucketsPerPixel: Float
    /// Time level of the columns: how many powers of two of snapshots each one covers.
    var level: UInt32 = 0
}

/// Draws an OrderBookHistory behind the chart. Owned by ChartRenderCore and only used with its render lock held.
///
/// The cells already live in GPU memory and never change, so a frame only writes the uniforms and picks, per
/// segment, the time level whose columns are about a pixel wide. The vertex shader looks up each column's place on
/// the candle axis from the candle times and applies the camera.
final class HeatmapLayer {
    struct Draw {
        var pipeline: any MTLRenderPipelineState
        var headers: any MTLBuffer
        var cellsOffset: Int
        var uniforms: any MTLBuffer
        var uniformsOffset: Int
        var times: any MTLBuffer
        var instanceCount: Int
        var baseInstance: Int
    }

    struct Camera {
        var lo: Double
        var hi: Double
        /// Visible candles.
        var candles: Range<Int>
        var minPrice: Double
        var maxPrice: Double
        /// What the chart's GPU prices are relative to.
        var base: Double
        var size: SIMD2<Float>
    }

    /// Merged columns are picked to be at least this wide on average, so uneven snapshot spacing doesn't leave
    /// columns that fall between two pixel centers.
    static let minimumColumnWidth = 1.25

    private struct Slot {
        var uniforms: (any MTLBuffer)?
        var times: (any MTLBuffer)?
        var timesDirty = 0
        /// One column with its header in front.
        var tail: (any MTLBuffer)?
    }

    private let device: any MTLDevice
    private let swapResidency: ((any MTLBuffer)?, (any MTLBuffer)?) -> Void
    private var slots = Array(repeating: Slot(), count: ChartRenderCore.framesInFlight)
    /// Open time of each candle in milliseconds, never decreasing so it can be searched.
    private(set) var times: [Int64] = []
    private(set) var slotMs: Int64 = 60_000
    /// Segments the GPU may still read, and the frame that last drew each.
    private var resident: [ObjectIdentifier: (storage: OrderBookStorage, frame: UInt64)] = [:]
    private(set) var draws: [Draw] = []
    private var playedScale = OrderBookScaleCursor()

    #if targetEnvironment(simulator)
    /// Offsets of constant buffers must be multiples of this there.
    private static let uniformAlignment = 256
    #else
    private static let uniformAlignment = 16
    #endif
    static func aligned(_ size: Int, to alignment: Int = uniformAlignment) -> Int { (size + alignment - 1) / alignment * alignment }

    init(device: any MTLDevice, swapResidency: @escaping ((any MTLBuffer)?, (any MTLBuffer)?) -> Void) {
        self.device = device
        self.swapResidency = swapResidency
    }

    /// Writes the frame's uniforms and collects its draws. `candlesDirtyFrom` is the first candle that changed since the last call.
    /// Nothing recorded after the playhead of `motion` is drawn, or shows in the colors.
    func prepare(history: OrderBookHistory, candles: [ChartCandle], candlesDirtyFrom: Int, camera: Camera,
                 motion: ChartBufferMotion, pipeline: any MTLRenderPipelineState, effects: ChartEffects, slot: Int, frame: UInt64) {
        draws.removeAll(keepingCapacity: true)
        defer { releaseUnused(frame: frame) }
        syncTimes(candles, from: candlesDirtyFrom, interval: motion.interval)
        let opacity = effects.float("heatmap", "opacity")
        let visible = camera.candles.clamped(to: 0..<times.count)
        guard opacity > 0.001, !visible.isEmpty, camera.maxPrice > camera.minPrice, camera.hi > camera.lo else { return }

        let until = motion.limitMs
        var (segments, scale) = history.view(from: times[visible.lowerBound], to: times[visible.upperBound - 1] + slotMs, until: until)
        guard !segments.isEmpty, let timesBuffer = uploadTimes(slot: slot) else { return }
        if let until { scale = playedScale.scale(of: history, until: until) }
        let stride = Self.aligned(MemoryLayout<HeatmapDrawUniforms>.stride), header = Self.aligned(MemoryLayout<HeatmapUniforms>.stride)
        // Each segment needs one draw, and the open one another for its newest snapshots.
        guard let uniforms = uniformsBuffer(slot: slot, length: header + (segments.count + 1) * stride) else { return }
        var globals = HeatmapUniforms(
            bidColor: effects.color("heatmap", "bidColor"), askColor: effects.color("heatmap", "askColor"),
            wallColor: effects.color("heatmap", "wallColor"),
            opacity: opacity, gain: effects.float("heatmap", "intensity"), contrast: effects.float("heatmap", "contrast"),
            codeLow: scale.low, codeScale: 1 / max(scale.high - scale.low, 1),
            slotMs: Float(slotMs), candleCount: UInt32(times.count))
        uniforms.contents().copyMemory(from: &globals, byteCount: MemoryLayout<HeatmapUniforms>.stride)

        let pixelsPerSlot = Double(camera.size.x) / (camera.hi - camera.lo)
        let pricePerPixel = (camera.maxPrice - camera.minPrice) / Double(max(camera.size.y, 1))
        let msPerPixel = Double(slotMs) / pixelsPerSlot
        for (i, var segment) in segments.enumerated() where segment.count > 0 {
            // A pause shorter than a pixel isn't shown, here as in the shader.
            func reaches(_ end: UInt32, _ next: Int64) -> Bool { next > Int64(end) && Double(next - Int64(end)) < msPerPixel }
            if i + 1 < segments.count {
                let next = segments[i + 1].storage.startMs - segment.storage.startMs
                if reaches(segment.endMs, next) { segment.endMs = UInt32(clamping: next) }
            }
            let storage = segment.storage
            let start = storage.startMs, end = start + Int64(segment.endMs)
            let candleLow = max(lastCandle(at: start), 0), candleHigh = max(lastCandle(at: end), 0) + 1
            let width = (position(end, candle: candleHigh - 1) - position(start, candle: candleLow)) * pixelsPerSlot
            guard width > 0 else { continue } // the whole segment falls outside the candles or into a gap between them

            let level = Self.level(of: segment, width: width, msPerPixel: msPerPixel)
            var draw = HeatmapDrawUniforms(
                startMs: start, firstHeader: 0, count: 0, endMs: segment.endMs,
                candleLow: UInt32(candleLow), candleHigh: UInt32(candleHigh), referenceBucket: Int32(storage.referenceBucket),
                referencePrice: Float(Double(storage.referenceBucket) * storage.bucketSize - camera.base),
                bucketSize: Float(storage.bucketSize), bucketsPerPixel: Float(min(pricePerPixel / storage.bucketSize, 1e9)))
            func add(_ headers: any MTLBuffer, cellsOffset: Int, first: Int, count: Int, endMs: UInt32) {
                guard count > 0 else { return }
                draw.firstHeader = UInt32(first)
                draw.count = UInt32(count)
                draw.endMs = endMs
                draw.level = UInt32(level)
                let offset = header + draws.count * stride
                (uniforms.contents() + offset).copyMemory(from: &draw, byteCount: MemoryLayout<HeatmapDrawUniforms>.stride)
                draws.append(Draw(pipeline: pipeline, headers: headers, cellsOffset: cellsOffset, uniforms: uniforms, uniformsOffset: offset,
                                  times: timesBuffer, instanceCount: count, baseInstance: first))
            }
            let columns = segment.columnCount(level: level)
            let covered = min(columns << level, segment.count)
            // The newest snapshots of the open segment aren't merged at this level yet. Drawn from the finer levels they
            // would be narrower than a pixel and could vanish between two pixel centers.
            let tail = covered < segment.count ? mergeTail(of: segment, from: covered, level: level, slot: slot) : nil
            var mergedEnd = covered < segment.count ? segment.startMs(covered) : segment.endMs
            if let tail, reaches(mergedEnd, Int64(tail.startMs)) { mergedEnd = tail.startMs }
            add(storage.buffer, cellsOffset: storage.cellsOffset, first: storage.headerBase(level: level), count: columns, endMs: mergedEnd)
            if let tail { add(tail.buffer, cellsOffset: MemoryLayout<OrderBookColumn>.stride, first: 0, count: 1, endMs: segment.endMs) }
            keep(storage, frame: frame)
        }
    }

    /// The time level whose columns are about a pixel wide.
    static func level(of segment: OrderBookSegment, width: Double, msPerPixel: Double) -> Int {
        func level(_ snapshots: Double) -> Int { snapshots > 1 ? Int(log2(min(snapshots, 1e9)).rounded(.up)) : 0 }
        var wanted = level(minimumColumnWidth * Double(segment.count) / width)
        if segment.averageHoldMs > 0 {
            // Pauses stretch the average. Go by the books themselves as long as no column reaches over a pause.
            let byBooks = level(minimumColumnWidth * msPerPixel / segment.averageHoldMs)
            wanted = max(wanted, min(byBooks, segment.holes.level(hiding: 0)))
        }
        // Merged columns fill what lies between their books, so a pause that can be seen needs finer ones.
        return min(wanted, segment.holes.level(hiding: msPerPixel), segment.levelCount - 1)
    }

    /// Lets go of everything the GPU has finished with. True once nothing is held, so the layer can be dropped.
    func retire(frame: UInt64) -> Bool {
        draws.removeAll()
        releaseUnused(frame: frame, after: 0)
        guard resident.isEmpty else { return false }
        for i in slots.indices {
            if let b = slots[i].uniforms { swapResidency(b, nil) }
            if let b = slots[i].times { swapResidency(b, nil) }
            if let b = slots[i].tail { swapResidency(b, nil) }
            slots[i] = Slot()
        }
        return true
    }

    // MARK: Candle axis

    private func syncTimes(_ candles: [ChartCandle], from dirty: Int, interval: TimeInterval?) {
        let start = min(dirty, times.count, candles.count)
        guard start < candles.count || times.count != candles.count else { return }
        times.removeSubrange(start...)
        var previous = times.last ?? .min
        for candle in candles[start...] {
            let ms = candle.time.timeIntervalSince1970 * 1000
            if ms.isFinite, abs(ms) < 1e17 { previous = max(previous, Int64(ms.rounded())) } else if previous == .min { previous = 0 }
            times.append(previous)
        }
        slotMs = OrderBookProbe.usualSpacing(candles, interval: interval)
        for i in slots.indices { slots[i].timesDirty = min(slots[i].timesDirty, start) }
    }

    /// The last candle opening at or before `ms`, or -1.
    private func lastCandle(at ms: Int64) -> Int {
        var lo = 0, hi = times.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] <= ms { lo = mid + 1 } else { hi = mid }
        }
        return lo - 1
    }

    /// Where a time falls on the candle axis: candle index plus the fraction of its slot. Must match heatmapPosition in Chart.metal.
    func position(_ ms: Int64, candle i: Int) -> Double {
        guard times.indices.contains(i), ms > times[i] else { return Double(max(i, 0)) }
        var length = i + 1 < times.count ? times[i + 1] - times[i] : slotMs
        // A longer distance means missing candles: the slot covers one interval and the rest has no place on the axis.
        if Double(length) > Double(slotMs) * 1.5 { length = slotMs }
        return Double(i) + min(Double(ms - times[i]) / Double(max(length, 1)), 1)
    }

    // MARK: Buffers

    private func uploadTimes(slot: Int) -> (any MTLBuffer)? {
        let length = times.count * 8
        if (slots[slot].times?.length ?? 0) < length {
            guard let new = device.makeBuffer(length: max(length * 3 / 2, 8 << 10), options: .storageModeShared) else { return nil }
            new.label = "candle times \(slot)"
            swapResidency(slots[slot].times, new)
            slots[slot].times = new
            slots[slot].timesDirty = 0
        }
        guard let buffer = slots[slot].times else { return nil }
        let from = slots[slot].timesDirty
        if from < times.count {
            times.withUnsafeBytes { raw in
                (buffer.contents() + from * 8).copyMemory(from: raw.baseAddress! + from * 8, byteCount: (times.count - from) * 8)
            }
        }
        slots[slot].timesDirty = .max
        return buffer
    }

    /// Merges the snapshots from `first` on into one column. Nil when their books were all empty.
    private func mergeTail(of segment: OrderBookSegment, from first: Int, level: Int, slot: Int) -> (buffer: any MTLBuffer, startMs: UInt32)? {
        let all = segment.tail(from: first, below: level), columns = all.filter { $0.rows > 0 }
        guard let start = columns.first?.startMs, let last = all.lastIndex(where: { $0.rows > 0 }), let low = columns.map(\.low).min(), let end = columns.map({ $0.low + Int32($0.rows) }).max() else { return nil }
        let rows = Int(end - low), header = MemoryLayout<OrderBookColumn>.stride
        let length = header + OrderBookPyramid.cellBound(rows: rows) * 2
        if (slots[slot].tail?.length ?? 0) < length {
            guard let new = device.makeBuffer(length: length * 3 / 2, options: .storageModeShared) else { return nil }
            new.label = "heatmap tail \(slot)"
            swapResidency(slots[slot].tail, new)
            slots[slot].tail = new
        }
        guard let buffer = slots[slot].tail else { return nil }
        let cells = (buffer.contents() + header).assumingMemoryBound(to: UInt16.self)
        cells.update(repeating: 0, count: rows)
        for column in columns {
            OrderBookPyramid.merge(segment.storage.cells + Int(column.offset), into: cells + Int(column.low - low), rows: Int(column.rows))
        }
        OrderBookPyramid.build(cells, low: Int(low), rows: rows)
        buffer.contents().assumingMemoryBound(to: OrderBookColumn.self).pointee =
            OrderBookColumn(offset: 0, low: low, rows: UInt32(rows), startMs: start,
                            endMs: all[last].endMs == 0 && last + 1 < all.count ? all[last + 1].startMs : all[last].endMs)
        return (buffer, start)
    }

    private func uniformsBuffer(slot: Int, length: Int) -> (any MTLBuffer)? {
        if let buffer = slots[slot].uniforms, buffer.length >= length { return buffer }
        guard let new = device.makeBuffer(length: max(length * 2, 4 << 10), options: .storageModeShared) else { return nil }
        new.label = "heatmap uniforms \(slot)"
        swapResidency(slots[slot].uniforms, new)
        slots[slot].uniforms = new
        return new
    }

    private func keep(_ storage: OrderBookStorage, frame: UInt64) {
        if resident.updateValue((storage, frame), forKey: ObjectIdentifier(storage)) == nil { swapResidency(nil, storage.buffer) }
    }

    /// Segments panned out of view stay resident for a moment, so panning back and forth costs nothing.
    private func releaseUnused(frame: UInt64, after idleFrames: UInt64 = 120) {
        for (key, entry) in resident where entry.frame + UInt64(ChartRenderCore.framesInFlight) + idleFrames <= frame {
            swapResidency(entry.storage.buffer, nil)
            resident[key] = nil
        }
    }
}
