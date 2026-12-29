import CoreGraphics
import Foundation
import Metal
import QuartzCore
import os
import simd

/// What the main thread hands the render thread.
struct DepthInputs: Sendable {
    var book: OrderBookSnapshot?
    var bookID = 0
    var visibleRange: Double?
    var style = DepthChartStyle()
    var effects: ChartEffects = .depth
    var scale: Float = 2
    var frameState: DepthFrameState?
}

/// Must match DepthUniforms in Shaders/Chart.metal.
struct DepthUniforms {
    var blend: Float
    var edge: Float
    var snap: Float
    var pad0: Float = 0
    var count: UInt32
    var side: UInt32
    var pad2: UInt32 = 0
    var pad3: UInt32 = 0
    var kernels = SIMD4<Float>(repeating: 0)
}

/// How the glow's falloff is made of blurs (see Chart.metal).
enum DepthGlow {
    /// Kernel radii as parts of the glow's extent. Must match depthGlowRadii in Shaders/Chart.metal.
    static let radii = SIMD4<Float>(1, 0.6, 0.3, 0.1)

    /// Brightness beside a long straight line, `distance` as a part of the extent.
    static func light(_ kernels: SIMD4<Float>, at distance: Float) -> Float {
        let r = distance / radii
        let s = simd_max(1 - r * r, .zero)
        return (kernels * s * s * s.squareRoot()).sum()
    }

    /// The shares that come closest to line_fragment's falloff beside a straight line. None is negative, so the light only
    /// falls with distance.
    static func kernels(_ line: LineUniforms) -> SIMD4<Float> {
        guard line.glowIntensity > 0, line.extent > line.halfWidth, line.glowRadius > 0 else { return .zero }
        var products = [SIMD4<Float>](repeating: .zero, count: 4), goals = SIMD4<Float>.zero
        for i in 0..<48 {
            let distance = line.halfWidth + (line.extent - line.halfWidth) * Float(i) / 48
            let goal = exp(-pow((distance - line.halfWidth) / line.glowRadius, line.glowFalloff))
            let r = distance / line.extent / radii
            let s = simd_max(1 - r * r, .zero)
            let row = s * s * s.squareRoot()
            for k in 0..<4 { products[k] += row[k] * row }
            goals += goal * row
        }
        // Least squares, one share at a time; settles long before 60 rounds.
        var shares = SIMD4<Float>.zero
        for _ in 0..<60 {
            for k in 0..<4 where products[k][k] > 0 {
                shares[k] = max(0, shares[k] + (goals[k] - (products[k] * shares).sum()) / products[k][k])
            }
        }
        return shares
    }
}

/// The state behind a depth chart, and the numbers of one frame. No Metal, so tests can drive its clock.
struct DepthScene {
    struct Side {
        var levels: [SIMD4<Float>] = []
        /// Leading levels inside the view.
        var visible = 0
        /// The curve the glow follows, and how many points are inside the view; empty without a glow.
        var glow: [SIMD4<Float>] = []
        var glowVisible = 0
        /// Where the last tread ends, relative to the base price.
        var edge: Float = 0
    }

    /// Up to this many levels a side is drawn exactly. Above it, levels closer than two pixels share a step.
    var exactLevels = 128
    static let bottomInset: Float = 22
    static let topInset: Float = 58

    private var bookID: Int?
    private(set) var book: DepthBook?
    private var fitted = 1.0
    private var visibleRange: Double?
    private var arrival = -Double.infinity
    private var lastTime: Double?
    private var blends = (bid: DepthBlend(isBid: true), ask: DepthBlend(isBid: false))
    private(set) var camera: DepthCamera?
    private(set) var bids = Side()
    private(set) var asks = Side()
    /// GPU prices are relative to this, so they stay exact in float.
    private(set) var base = 0.0
    private var bucket = 0.0
    /// Widest and highest steps that the glow joins.
    private var glowStep = SIMD2<Double>.zero
    /// Changes when the GPU levels do.
    private(set) var levelsID = 0
    private(set) var progress = 1.0
    /// 1 while nothing moves: the line sits on whole pixels.
    private(set) var snap = 1.0
    /// Nothing will change until the inputs do.
    private(set) var isAtRest = false
    /// Cumulative size at the bottom and top edges of the drawable.
    private(set) var sizeRange = (min: 0.0, max: 1.0)
    private var plotTop = 1.0

    /// Moves everything to `time`, or straight to its final state when `time` is nil.
    mutating func advance(to time: Double?, inputs: DepthInputs, size: SIMD2<Float>, scale: Float, margin: Float, glowRadius: Float = 0) {
        let live = inputs.effects.isEnabled("live") && time != nil
        let smoothing = live ? Double(inputs.effects.float("live", "smoothing")) : 0
        let now = time ?? 0
        let dt = time == nil ? 0 : min(max(now - (lastTime ?? now), 0), 0.1)
        lastTime = time

        var levelsChanged = false
        if bookID != inputs.bookID {
            bookID = inputs.bookID
            let drawn = DepthEasing.progress(elapsed: now - arrival, duration: smoothing)
            let next = inputs.book.map(DepthBook.init)
            // Another market: the mid left the view, so there is nothing to ease from. Its curve rises from zero.
            if let camera, let mid = next?.mid, abs(mid - camera.center) > camera.distance {
                self.camera = nil
                blends = (DepthBlend(isBid: true), DepthBlend(isBid: false))
            }
            blends.bid.retarget(to: next?.bids ?? DepthSide(isBid: true), progress: drawn)
            blends.ask.retarget(to: next?.asks ?? DepthSide(isBid: false), progress: drawn)
            book = next
            if let next, let mid = next.mid {
                fitted = next.fittedDistance
                base = mid
            }
            arrival = now
            levelsChanged = true
        }
        progress = DepthEasing.progress(elapsed: now - arrival, duration: smoothing)

        moveCamera(inputs, dt: dt, animate: live)
        guard let camera else {
            bids = Side(); asks = Side()
            isAtRest = true
            return
        }

        // The curve never leaves the plot while the axis catches up with a growing book.
        let drawnTop = max(camera.top, blends.bid.drawnCumulative(at: camera.center - camera.distance, progress: progress),
                           blends.ask.drawnCumulative(at: camera.center + camera.distance, progress: progress))
        let labels = inputs.style.showsLabels
        let bottom = labels ? min(Self.bottomInset * scale, size.y * 0.2) : 0
        let top = labels ? min(Self.topInset * scale, size.y * 0.3) : size.y * 0.08
        let sizePerPixel = drawnTop / Double(max(size.y - bottom - top, 1))
        plotTop = drawnTop
        sizeRange = (-sizePerPixel * Double(bottom), sizePerPixel * Double(size.y - bottom))

        let pricePerPixel = camera.distance * 2 / Double(max(size.x, 1))
        let dense = max(blends.bid.prices.count, blends.ask.prices.count) > exactLevels
        let newBucket = dense ? DepthBlend.bucket(pricePerPixel: pricePerPixel, pixels: 2) : 0
        // Every segment of the glow paints a quad as large as the glow, so it joins small steps, whatever their number.
        let newGlowStep = glowRadius > 0 ? SIMD2(DepthBlend.bucket(pricePerPixel: pricePerPixel, pixels: max(Double(glowRadius) / 2, 2)),
                                                 DepthBlend.bucket(pricePerPixel: sizePerPixel, pixels: max(Double(glowRadius) / 4, 1))) : .zero
        if levelsChanged || newBucket != bucket || newGlowStep != glowStep {
            bucket = newBucket
            glowStep = newGlowStep
            blends.bid.gpuLevels(base: base, bucket: bucket, into: &bids.levels)
            blends.ask.gpuLevels(base: base, bucket: bucket, into: &asks.levels)
            if glowRadius > 0 {
                blends.bid.glowPoints(base: base, bucket: glowStep.x, step: glowStep.y, into: &bids.glow)
                blends.ask.glowPoints(base: base, bucket: glowStep.x, step: glowStep.y, into: &asks.glow)
            } else {
                bids.glow = []; asks.glow = []
            }
            levelsID += 1
        }
        let reach = camera.distance + Double(margin) * pricePerPixel
        bids.edge = Float(camera.center - reach - base)
        asks.edge = Float(camera.center + reach - base)
        bids.visible = Self.partition(bids.levels) { $0.x >= bids.edge }
        asks.visible = Self.partition(asks.levels) { $0.x <= asks.edge }
        bids.glowVisible = Self.partition(bids.glow) { $0.x >= bids.edge }
        asks.glowVisible = Self.partition(asks.glow) { $0.x <= asks.edge }
    }

    private mutating func moveCamera(_ inputs: DepthInputs, dt: Double, animate: Bool) {
        let zoomed = inputs.visibleRange != visibleRange && inputs.visibleRange != nil
        visibleRange = inputs.visibleRange
        var target = camera
        if let book, let mid = book.mid {
            var distance = fitted
            if let range = inputs.visibleRange, range.isFinite, range > 0, mid != 0 {
                distance = min(max(range, 1e-7) * abs(mid), max(abs(mid), fitted))
            }
            let reach = max(book.bids.cumulative(at: mid - distance), book.asks.cumulative(at: mid + distance))
            target = DepthCamera(center: mid, distance: distance,
                                 top: reach > 0 ? reach : camera?.top ?? max(book.bids.total, book.asks.total))
        }
        guard let target else { return }
        let alpha = animate ? LiveCandleEasing.alpha(dt: dt, smoothing: Double(inputs.effects.float("live", "axisSmoothing"))) : 1
        if camera == nil || alpha >= 1 {
            camera = target
        } else {
            camera!.step(toward: target, alpha: alpha)
            // Zooming by hand follows the fingers; only the size axis eases.
            if zoomed { camera!.center = target.center; camera!.distance = target.distance }
        }
        let still = camera == target && progress >= 1
        let goal = still ? 1.0 : 0
        snap += (goal - snap) * (animate ? LiveCandleEasing.alpha(dt: dt, smoothing: 0.1) : 1)
        if abs(goal - snap) < 0.02 { snap = goal }
        isAtRest = still && snap == 1
    }

    /// Number of leading levels that satisfy an ordered predicate.
    private static func partition(_ levels: [SIMD4<Float>], _ isInside: (SIMD4<Float>) -> Bool) -> Int {
        var lo = 0, hi = levels.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if isInside(levels[mid]) { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    var frame: DepthFrame? {
        guard let camera else { return nil }
        return DepthFrame(bookID: bookID ?? 0, book: book, priceMin: camera.center - camera.distance, priceMax: camera.center + camera.distance,
                          sizeMin: sizeRange.min, sizeMax: sizeRange.max, plotTop: plotTop, bids: blends.bid, asks: blends.ask, progress: progress)
    }
}

/// The Metal side of DepthChartRenderer. Same frame structure as ChartRenderCore: three frame slots, one render pass,
/// and the glowing line in a memoryless layer that a last draw composites.
final class DepthRenderCore: DisplayLinkFrameSource, @unchecked Sendable {
    private static let framesInFlight = ChartRenderCore.framesInFlight
    // Offsets into a slot's frame buffer. 256 apart, the strictest alignment for constant buffers.
    // One LineUniforms and one DepthUniforms per side and layer (line, glow), then the grid.
    private static let sideOffset = 256
    private static let gridOffset = sideOffset + 8 * 256

    private static let pipelineSpecs = [
        PipelineSpec("grid", "grid_vertex", "grid_fragment", .over, .off),
        PipelineSpec("depth fill", "depth_fill_vertex", "fill_fragment", .over, .off),
        PipelineSpec("depth line", "depth_line_vertex", "depth_line_fragment", .off, .max),
        PipelineSpec("composite", "composite_vertex", "composite_fragment", .over, .off),
        PipelineSpec("depth glow", "depth_glow_vertex", "depth_glow_fragment", .off, .add),
        PipelineSpec("depth light", "composite_vertex", "depth_light_fragment", .off, .replace),
    ]
    private struct Pipelines {
        var grid, fill, line, composite, glow, light: any MTLRenderPipelineState
    }

    private struct Slot {
        var frame: (any MTLBuffer)?
        var levels: (any MTLBuffer)?
        var levelsID = -1
        var gridKey: GridKey?
        var gridCount = 0
    }
    private struct GridKey: Equatable {
        var camera: DepthCamera
        var sizeMax: Double
        var size: SIMD2<Float>
        var scale: Float
        var effects: ChartEffects
        /// Decimals of the prices, which set how far apart the price lines are; nil without a mid price.
        var priceDigits: Int?
    }

    private let inputs = OSAllocatedUnfairLock(initialState: (value: DepthInputs(), revision: 0))
    private let renderLock = NSLock()
    private var scene = DepthScene()
    private var slots = Array(repeating: Slot(), count: framesInFlight)
    private var presented: (revision: Int, width: Int, height: Int)?
    private var frameNumber: UInt64 = 0

    private(set) var setupError: String?
    private var device: (any MTLDevice)?
    private var pipelines: Pipelines?
    private var frameEvent: (any MTLSharedEvent)?
    private var layerTexture: (any MTLTexture)?
    /// Receives each frame's CPU prepare, CPU encode and GPU seconds (measurements only). The GPU time comes on a Metal queue.
    var onTiming: (@Sendable (_ prepare: Double, _ encode: Double) -> Void)?
    var onGPUTime: (@Sendable (Double) -> Void)?

    #if targetEnvironment(simulator)
    private var queue: (any MTLCommandQueue)?
    private var fieldTexture: (any MTLTexture)?
    #else
    private var queue: (any MTL4CommandQueue)?
    private var commandBuffer: (any MTL4CommandBuffer)?
    private var allocators: [any MTL4CommandAllocator] = []
    private var argumentTable: (any MTL4ArgumentTable)?
    private var residencySet: (any MTLResidencySet)?
    private weak var residentLayer: CAMetalLayer?
    #endif

    init(pipelineCacheDirectory: URL? = ShaderLibrary.defaultPipelineCacheDirectory) {
        guard let device = MTLCreateSystemDefaultDevice() else { setupError = "No Metal device"; return }
        self.device = device
        do {
            let loaded = try ShaderLibrary.make(device: device)
            frameEvent = device.makeSharedEvent()
            #if targetEnvironment(simulator)
            guard let queue = device.makeCommandQueue() else { throw RendererError.setup("command queue") }
            self.queue = queue
            #else
            guard let queue = device.makeMTL4CommandQueue(), let commandBuffer = device.makeCommandBuffer() else {
                throw RendererError.setup("Metal 4 command queue unavailable")
            }
            allocators = (0..<Self.framesInFlight).compactMap { _ in device.makeCommandAllocator() }
            guard allocators.count == Self.framesInFlight else { throw RendererError.setup("command allocators") }
            let table = MTL4ArgumentTableDescriptor()
            table.maxBufferBindCount = 5
            argumentTable = try device.makeArgumentTable(descriptor: table)
            let residencySet = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
            queue.addResidencySet(residencySet)
            self.residencySet = residencySet
            self.queue = queue
            self.commandBuffer = commandBuffer
            #endif
            let (states, _, _) = try ChartRenderCore.makePipelines(Self.pipelineSpecs, device: device, library: loaded.library,
                                                                   fingerprint: loaded.fingerprint + "|depth",
                                                                   cacheDirectory: pipelineCacheDirectory)
            pipelines = Pipelines(grid: states[0], fill: states[1], line: states[2], composite: states[3], glow: states[4], light: states[5])
        } catch {
            setupError = String(describing: error)
            print("DEChartEngine: depth renderer setup failed: \(error)")
        }
    }

    deinit {
        #if !targetEnvironment(simulator)
        frameEvent?.keepAlive([queue, residencySet, pipelines, layerTexture, commandBuffer, allocators], until: frameNumber)
        #endif
    }

    var isReady: Bool { pipelines != nil }

    func update(_ body: (inout DepthInputs) -> Void) {
        inputs.withLockUnchecked { body(&$0.value); $0.revision += 1 }
    }

    func configure(layer: CAMetalLayer) {
        renderLock.lock()
        defer { renderLock.unlock() }
        layer.device = device
        layer.pixelFormat = ChartRenderCore.pixelFormat
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        presented = nil
        #if !targetEnvironment(simulator)
        if let queue, residentLayer !== layer {
            queue.addResidencySet(layer.residencySet)
            residentLayer = layer
        }
        #endif
    }

    // MARK: Entry points

    func renderToDrawable(_ drawable: any CAMetalDrawable, startedAt t0: Double, waitEnded t1: Double) {
        let signposter = ChartPerfMonitor.signposter
        renderLock.lock()
        defer { renderLock.unlock() }
        let (state, revision) = inputs.withLockUnchecked { $0 }
        let texture = drawable.texture
        // Nothing moved since the last frame: leave it on screen, and the GPU asleep.
        if let presented, presented == (revision, texture.width, texture.height), scene.isAtRest, !Self.pulses(state.effects) { return }
        let interval = signposter.beginInterval("Depth frame")
        defer { signposter.endInterval("Depth frame", interval) }
        if render(to: texture, state: state, scale: state.scale, time: t1, animated: true, drawable: drawable) {
            presented = (revision, texture.width, texture.height)
        }
    }

    func snapshot(width: Int, height: Int, scale: Float, time: Double, animated: Bool) -> CGImage? {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard isReady, let device, let frameEvent, (1...16_384).contains(width), (1...16_384).contains(height) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ChartRenderCore.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        #if !targetEnvironment(simulator)
        residencySet?.addAllocation(texture)
        residencySet?.commit()
        defer {
            residencySet?.removeAllocation(texture)
            residencySet?.commit()
        }
        #endif
        presented = nil
        let state = inputs.withLockUnchecked { $0.value }
        guard render(to: texture, state: state, scale: scale, time: time, animated: animated, drawable: nil),
              frameEvent.wait(untilSignaledValue: frameNumber, timeoutMS: 10_000) else { return nil }
        return ChartRenderCore.image(from: texture)
    }

    /// Draws every level of a book however many there are, as a reference for the grouped drawing (tests).
    func drawEveryLevel() {
        renderLock.lock(); defer { renderLock.unlock() }
        scene.exactLevels = .max
    }

    /// Whether the frame at rest would be skipped on screen (tests).
    var isIdle: Bool {
        renderLock.lock(); defer { renderLock.unlock() }
        return scene.isAtRest && !Self.pulses(inputs.withLockUnchecked { $0.value.effects })
    }

    private static func pulses(_ effects: ChartEffects) -> Bool {
        effects.isEnabled("glow") && effects.float("glow", "intensity") > 0
            && effects.float("glow", "pulseAmount") > 0 && effects.float("glow", "pulseSpeed") > 0
    }

    // MARK: Prepare

    /// One instanced draw of a side: where its levels and uniforms are, and how many levels to draw.
    private struct SideDraw {
        var levels: Int
        var depth: Int
        var line: Int
        var instances: Int
    }

    private struct Frame {
        var buffer: any MTLBuffer
        var levels: any MTLBuffer
        var fills: [SideDraw] = []
        var lines: [SideDraw] = []
        /// Bids, then asks; empty without a glow.
        var glows: [SideDraw] = []
        var gridCount = 0
    }

    private func lineUniforms(_ color: SIMD4<Float>, effects: ChartEffects, size: SIMD2<Float>, scale: Float, time: Float) -> LineUniforms {
        var uniforms = LineUniforms(effects: effects, viewportSize: size, scale: scale, time: time)
        uniforms.lineColor = color
        uniforms.fillColor = color
        uniforms.glowColor = color
        // Whole pixels and a one-pixel edge: every segment is horizontal or vertical, so this is as sharp as it gets.
        uniforms.halfWidth = max(1, (uniforms.halfWidth * 2).rounded()) / 2
        uniforms.aa = 1
        return uniforms
    }

    private func prepare(slot index: Int, state: DepthInputs, size: SIMD2<Float>, scale: Float, time: Double, animated: Bool) -> Frame? {
        let seconds = Float(time.truncatingRemainder(dividingBy: 3600))
        let bidLine = lineUniforms(state.style.bid, effects: state.effects, size: size, scale: scale, time: seconds)
        let askLine = lineUniforms(state.style.ask, effects: state.effects, size: size, scale: scale, time: seconds)
        scene.advance(to: animated ? time : nil, inputs: state, size: size, scale: scale, margin: bidLine.extent + 2,
                      glowRadius: bidLine.glowIntensity > 0 ? bidLine.glowRadius : 0)
        guard let camera = scene.camera, let picture = scene.frame else { return nil }
        state.frameState?.set(picture)

        let gridStride = MemoryLayout<GridLineInstance>.stride
        guard let buffer = buffer(&slots[index].frame, length: Self.gridOffset + (GridGeometry.maxLines + 1) * gridStride, label: "depth frame \(index)"),
              let levels = uploadLevels(slot: index) else { return nil }
        let base = scene.base
        var uniforms = ChartUniforms(
            viewportSize: size, xLo: Float(picture.priceMin - base), xHi: Float(picture.priceMax - base),
            yLo: Float(picture.sizeMin), yHi: Float(picture.sizeMax), bodyFraction: 0, wickWidthPx: 0, xOrigin: 0, liveIndex: -1,
            livePulse: 0, livePhase: 0, upColor: .zero, downColor: .zero, volumeUpColor: .zero, volumeDownColor: .zero,
            volumeMax: 0, volumeHeightFraction: 0, volumeOpacity: 0)
        let contents = buffer.contents()
        contents.copyMemory(from: &uniforms, byteCount: MemoryLayout<ChartUniforms>.size)

        var frame = Frame(buffer: buffer, levels: levels)
        let stride = MemoryLayout<SIMD4<Float>>.stride
        var offset = Self.sideOffset
        let kernels = DepthGlow.kernels(bidLine)
        func add(_ side: DepthScene.Side, _ index: UInt32, _ line: LineUniforms, glow: Bool) -> SideDraw {
            var line = line
            var depth = DepthUniforms(blend: Float(scene.progress), edge: side.edge, snap: Float(scene.snap),
                                      count: UInt32(glow ? side.glow.count : side.levels.count), side: index, kernels: glow ? kernels : .zero)
            (contents + offset).copyMemory(from: &line, byteCount: MemoryLayout<LineUniforms>.size)
            (contents + offset + 256).copyMemory(from: &depth, byteCount: MemoryLayout<DepthUniforms>.size)
            defer { offset += 512 }
            let first = [scene.bids.levels.count, scene.asks.levels.count, scene.bids.glow.count]
            let start = glow ? first[0] + first[1] + (index == 0 ? 0 : first[2]) : index == 0 ? 0 : first[0]
            return SideDraw(levels: start * stride, depth: offset + 256, line: offset, instances: glow ? side.glowVisible : side.visible)
        }
        // The line paints only the pixels it covers; with its own light, as the glow around it is drawn apart.
        func core(_ line: LineUniforms) -> LineUniforms {
            var line = line
            line.extent = line.halfWidth + line.aa * 0.5
            return line
        }
        frame.lines = [add(scene.bids, 0, core(bidLine), glow: false), add(scene.asks, 1, core(askLine), glow: false)]
        if bidLine.fillTopAlpha > 0.001 { frame.fills = frame.lines }
        if bidLine.glowIntensity > 0 {
            frame.glows = [add(scene.bids, 0, bidLine, glow: true), add(scene.asks, 1, askLine, glow: true)]
        }

        let key = GridKey(camera: camera, sizeMax: picture.sizeMax, size: size, scale: scale, effects: state.effects, priceDigits: scene.book?.mid == nil ? nil : scene.book?.priceDigits)
        if slots[index].gridKey != key {
            let lines = Self.gridLines(picture, effects: state.effects, size: size, scale: scale)
            lines.withUnsafeBytes { raw in
                if let source = raw.baseAddress { (contents + Self.gridOffset).copyMemory(from: source, byteCount: raw.count) }
            }
            slots[index].gridKey = key
            slots[index].gridCount = lines.count
        }
        frame.gridCount = slots[index].gridCount
        frame.fills.removeAll { $0.instances == 0 }
        frame.lines.removeAll { $0.instances == 0 }
        return frame
    }

    /// Bids, asks and their glow levels in one buffer; rewritten only when the slot holds an older set.
    private func uploadLevels(slot index: Int) -> (any MTLBuffer)? {
        let sets = [scene.bids.levels, scene.asks.levels, scene.bids.glow, scene.asks.glow]
        let bytes = sets.reduce(0) { $0 + $1.count } * MemoryLayout<SIMD4<Float>>.stride
        let old = slots[index].levels
        guard let buffer = buffer(&slots[index].levels, length: max(bytes, 1), label: "depth levels \(index)") else { return nil }
        if slots[index].levelsID != scene.levelsID || old !== buffer {
            var destination = buffer.contents()
            for levels in sets {
                levels.withUnsafeBytes { raw in
                    if let source = raw.baseAddress { destination.copyMemory(from: source, byteCount: raw.count) }
                    destination += raw.count
                }
            }
            slots[index].levelsID = scene.levelsID
        }
        return buffer
    }

    /// The slot's buffer, replaced by a larger one when needed. Only called once the GPU is done with the slot.
    private func buffer(_ buffer: inout (any MTLBuffer)?, length: Int, label: String) -> (any MTLBuffer)? {
        if let buffer, buffer.length >= length { return buffer }
        var capacity = 16_384
        while capacity < length { capacity *= 2 }
        let new = device?.makeBuffer(length: capacity, options: .storageModeShared)
        new?.label = label
        #if !targetEnvironment(simulator)
        if let buffer { residencySet?.removeAllocation(buffer) }
        if let new { residencySet?.addAllocation(new) }
        residencySet?.commit()
        #endif
        buffer = new
        return new
    }

    /// Lines at the same round prices and sizes as the labels, and one at the mid price.
    static func gridLines(_ frame: DepthFrame, effects: ChartEffects, size: SIMD2<Float>, scale: Float) -> [GridLineInstance] {
        let points = CGSize(width: Double(size.x) / Double(scale), height: Double(size.y) / Double(scale))
        let prices = frame.priceAxis(width: points.width, digits: frame.book?.priceDigits ?? 0)
        // GridGeometry's horizontal axis takes any position, here a price instead of a candle index.
        let axes = GridAxes(valueMin: frame.sizeMin, valueMax: frame.sizeMax, lo: frame.priceMin, hi: frame.priceMax,
                            price: frame.sizeAxis(height: points.height),
                            time: .init(step: prices.step, ticks: prices.ticks.map {
                                .init(index: $0.value, date: .distantPast, isMajor: $0.isMajor, label: "")
                            }))
        var lines = GridGeometry.lines(axes: axes, effects: effects, sizePx: size, scale: scale)
        if frame.book?.mid != nil, effects.isEnabled("grid") {
            let width = max(1, (scale / 2).rounded())
            let x = (size.x / 2 - width / 2).rounded()
            let bottom = (Float(frame.yFraction(0)) * size.y).rounded()
            lines.append(GridLineInstance(rect: SIMD4(x, bottom, x + width, size.y - DepthScene.topInset * scale), color: SIMD4(repeating: 0.28),
                                          dash: SIMD4(6 * scale, 3 * scale, 1, 0)))
        }
        return lines
    }

    // MARK: Encode

    /// A texture for the line layer, made anew when the size changes.
    private func texture(_ texture: inout (any MTLTexture)?, width: Int, height: Int) -> (any MTLTexture)? {
        if let texture, texture.width == width, texture.height == height { return texture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ChartRenderCore.layerFormat, width: width, height: height, mipmapped: false)
        #if targetEnvironment(simulator)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        #else
        descriptor.usage = .renderTarget
        descriptor.storageMode = .memoryless
        #endif
        texture = device?.makeTexture(descriptor: descriptor)
        return texture
    }

    /// Must be called with renderLock held.
    private func render(to texture: any MTLTexture, state: DepthInputs, scale: Float, time: Double, animated: Bool,
                        drawable: (any CAMetalDrawable)?) -> Bool {
        guard let queue, let pipelines, let frameEvent, let layer = self.texture(&layerTexture, width: texture.width, height: texture.height) else { return false }
        // A slot's buffers are free once the frame that last used them has finished.
        if frameNumber >= UInt64(Self.framesInFlight) {
            let needed = frameNumber - UInt64(Self.framesInFlight) + 1
            if frameEvent.signaledValue < needed, !frameEvent.wait(untilSignaledValue: needed, timeoutMS: 100) { return false }
        }
        let slot = Int(frameNumber % UInt64(Self.framesInFlight))
        let start = CACurrentMediaTime()
        let frame = prepare(slot: slot, state: state, size: SIMD2(Float(texture.width), Float(texture.height)), scale: scale, time: time, animated: animated)
        let prepared = CACurrentMediaTime()
        defer { onTiming?(prepared - start, CACurrentMediaTime() - prepared) }

        let background = state.style.background
        let clear = MTLClearColor(red: background.x, green: background.y, blue: background.z, alpha: background.w)
        let viewport = MTLViewport(originX: 0, originY: 0, width: Double(texture.width), height: Double(texture.height), znear: 0, zfar: 1)

        #if targetEnvironment(simulator)
        guard let commandBuffer = queue.makeCommandBuffer() else { return false }
        func draw(_ sides: [SideDraw], of frame: Frame, vertices: Int, with encoder: any MTLRenderCommandEncoder) {
            for side in sides {
                encoder.setVertexBuffer(frame.levels, offset: side.levels, index: 1)
                encoder.setVertexBuffer(frame.buffer, offset: side.depth, index: 2)
                encoder.setVertexBuffer(frame.buffer, offset: side.line, index: 3)
                encoder.setFragmentBuffer(frame.buffer, offset: side.depth, index: 2)
                encoder.setFragmentBuffer(frame.buffer, offset: side.line, index: 3)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices, instanceCount: side.instances)
            }
        }
        func pass(_ target: any MTLTexture, _ clear: MTLClearColor) -> (any MTLRenderCommandEncoder)? {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = clear
            let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass)
            encoder?.setViewport(viewport)
            if let frame { encoder?.setVertexBuffer(frame.buffer, offset: 0, index: 0) }
            return encoder
        }
        // Without programmable blending the fields need a texture of their own.
        var field: (any MTLTexture)?
        if let frame, !frame.glows.isEmpty, let target = self.texture(&fieldTexture, width: texture.width, height: texture.height),
           let encoder = pass(target, MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)) {
            encoder.setRenderPipelineState(pipelines.glow)
            draw(frame.glows, of: frame, vertices: 6, with: encoder)
            encoder.endEncoding()
            field = target
        }
        if let frame, !frame.lines.isEmpty, let encoder = pass(layer, MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)) {
            if let field {
                encoder.setRenderPipelineState(pipelines.light)
                encoder.setFragmentTexture(field, index: 0)
                encoder.setFragmentBuffer(frame.buffer, offset: frame.glows[0].line, index: 2)
                encoder.setFragmentBuffer(frame.buffer, offset: frame.glows[1].line, index: 3)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            encoder.setRenderPipelineState(pipelines.line)
            draw(frame.lines, of: frame, vertices: 12, with: encoder)
            encoder.endEncoding()
        }
        if let encoder = pass(texture, clear) {
            if let frame {
                if frame.gridCount > 0 {
                    encoder.setRenderPipelineState(pipelines.grid)
                    encoder.setVertexBuffer(frame.buffer, offset: Self.gridOffset, index: 4)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: frame.gridCount)
                }
                if !frame.fills.isEmpty {
                    encoder.setRenderPipelineState(pipelines.fill)
                    draw(frame.fills, of: frame, vertices: 6, with: encoder)
                }
                if !frame.lines.isEmpty {
                    encoder.setFragmentTexture(layer, index: 0)
                    encoder.setRenderPipelineState(pipelines.composite)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
            }
            encoder.endEncoding()
        }
        if let drawable { commandBuffer.present(drawable) }
        frameNumber += 1
        commandBuffer.encodeSignalEvent(frameEvent, value: frameNumber)
        if let onGPUTime { commandBuffer.addCompletedHandler { onGPUTime($0.gpuEndTime - $0.gpuStartTime) } }
        commandBuffer.commit()
        #else
        guard let commandBuffer, let argumentTable else { return false }
        allocators[slot].reset()
        commandBuffer.beginCommandBuffer(allocator: allocators[slot])
        let pass = MTL4RenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clear
        pass.colorAttachments[1].texture = layer
        pass.colorAttachments[1].loadAction = .clear
        pass.colorAttachments[1].storeAction = .dontCare
        pass.colorAttachments[1].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.setViewport(viewport)
            if let frame {
                let address = frame.buffer.gpuAddress
                argumentTable.setAddress(address, index: 0)
                argumentTable.setAddress(address + UInt64(Self.gridOffset), index: 4)
                encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
                func draw(_ sides: [SideDraw], vertices: Int) {
                    for side in sides {
                        // Each draw captures the table as it is, so all of them can share it.
                        argumentTable.setAddress(frame.levels.gpuAddress + UInt64(side.levels), index: 1)
                        argumentTable.setAddress(address + UInt64(side.depth), index: 2)
                        argumentTable.setAddress(address + UInt64(side.line), index: 3)
                        encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: vertices, instanceCount: side.instances)
                    }
                }
                if frame.gridCount > 0 {
                    encoder.setRenderPipelineState(pipelines.grid)
                    encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: frame.gridCount)
                }
                if !frame.fills.isEmpty {
                    encoder.setRenderPipelineState(pipelines.fill)
                    draw(frame.fills, vertices: 6)
                }
                if !frame.lines.isEmpty {
                    if !frame.glows.isEmpty {
                        encoder.setRenderPipelineState(pipelines.glow)
                        draw(frame.glows, vertices: 6)
                        argumentTable.setAddress(address + UInt64(frame.glows[0].line), index: 2)
                        argumentTable.setAddress(address + UInt64(frame.glows[1].line), index: 3)
                        encoder.setRenderPipelineState(pipelines.light)
                        encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
                    }
                    encoder.setRenderPipelineState(pipelines.line)
                    draw(frame.lines, vertices: 12)
                    encoder.setRenderPipelineState(pipelines.composite)
                    encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
                }
            }
            encoder.endEncoding()
        }
        commandBuffer.endCommandBuffer()
        if let drawable { queue.waitForDrawable(drawable) }
        if let onGPUTime {
            let options = MTL4CommitOptions()
            options.addFeedbackHandler { onGPUTime($0.gpuEndTime - $0.gpuStartTime) }
            queue.commit([commandBuffer], options: options)
        } else {
            queue.commit([commandBuffer])
        }
        if let drawable {
            queue.signalDrawable(drawable)
            drawable.present()
        }
        frameNumber += 1
        queue.signalEvent(frameEvent, value: frameNumber)
        #endif
        return true
    }
}
