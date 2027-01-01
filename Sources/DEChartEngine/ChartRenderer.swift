import CoreGraphics
import Metal
import MetalKit
import QuartzCore
import os
import simd

/// Draws a grid, candles, a line series with area fill, and line effects using the Metal 4 command model
/// (MTL4CommandQueue, command allocators, argument tables, residency sets).
///
/// Data lives on the GPU in data space: each candle is (open, high, low, close) and each line point a value,
/// stored relative to a base price for float precision and indexed by sample. Buffers are updated only from
/// the first sample that changed (appends and the live candle), never rebuilt per frame. Pan, zoom and the
/// price auto-fit are a camera uniform the vertex shaders apply; line capsules and glow are expanded in screen
/// space after that transform. The visible min/max comes from a segment tree, and grid lines are rebuilt only
/// when the camera, size, data or grid settings change.
///
/// One render pass per frame: grid, area fill and candles go to the drawable; the line and its glow go to
/// a memoryless layer attachment with max blending, which a final full-screen draw composites over
/// the frame by reading it from tile memory.
///
/// startDisplayLink(layer:scale:) renders on a dedicated thread driven by CAMetalDisplayLink, so frames never
/// wait on (or block) the main thread. It also works as an MTKViewDelegate, and renders offscreen with
/// snapshot(width:height:).
@MainActor
public final class ChartRenderer: NSObject, MTKViewDelegate {
    public var candles: [ChartCandle] = [] { didSet { core.update { $0.candles = candles; $0.candleBuffer = nil; $0.dataVersion &+= 1 } } }
    /// Optional reference-backed candle buffer for zero-copy incremental live updates.
    /// When set, the renderer reads changed tails directly from the buffer instead of copying `candles`.
    public var candleBuffer: ChartCandleBuffer? {
        didSet {
            let buffer = candleBuffer
            let version = buffer?.version ?? 0
            core.update { $0.candleBuffer = buffer; $0.candleBufferVersion = version; $0.dataVersion &+= 1 }
        }
    }
    /// Notifies the renderer that `candleBuffer` has a new version without replacing the buffer reference.
    public func notifyCandleBufferChanged() {
        guard let buffer = candleBuffer else { return }
        let version = buffer.version
        core.update {
            if $0.candleBufferVersion != version {
                $0.candleBufferVersion = version
                $0.dataVersion &+= 1
            }
        }
    }
    /// Values for the line series, aligned with candle indices. nil uses the candle closes.
    public var lineValues: [Double]? { didSet { core.update { $0.lineValues = lineValues; $0.dataVersion &+= 1 } } }
    public var series: ChartSeries = .candles { didSet { core.update { $0.series = series } } }
    public var effects: ChartEffects = .standard { didSet { core.update { $0.effects = effects } } }
    public var viewport = ChartViewport() { didSet { core.update { $0.viewport = viewport } } }
    public var style = ChartStyle() { didSet { core.update { $0.style = style } } }
    /// Order book history for the "heatmap" effect. Shared by reference: snapshots appended to it show up on the next frame.
    public var orderBook: OrderBookHistory? {
        didSet {
            core.update { $0.orderBook = orderBook }
            if orderBook != nil { _ = core.heatmapPipeline?.get(wait: false) } // so it is ready when the effect is
        }
    }
    /// Receives the last price's position for a SwiftUI label (see ChartLiveState).
    public var liveState: ChartLiveState? { didSet { core.update { $0.liveState = liveState } } }
    /// Called once on the main actor immediately after the first real chart frame commits/presents on the GPU.
    /// Useful for deferring secondary UI chrome and non-critical network work until frame 1 hits the glass.
    public var onFirstFramePresented: (@MainActor @Sendable () -> Void)? {
        didSet {
            let callback = onFirstFramePresented
            core.update { state in
                if !state.didReportFirstFrame {
                    state.onFirstFramePresented = callback
                } else {
                    state.onFirstFramePresented = nil
                }
            }
        }
    }
    /// Set when setup failed (for example on a GPU without Metal 4).
    public var setupError: String? { core.setupError }
    /// Startup timing and source diagnostics for shader library and pipeline compilation.
    public var shaderDiagnostics: ChartShaderDiagnostics? { core.shaderDiagnostics }

    public static let pixelFormat = ChartRenderCore.pixelFormat

    let core: ChartRenderCore
    lazy var shaderRegistry = ChartShaderRegistry(core: core)
    private var displayLink: ChartDisplayLinkDriver?

    public override init() {
        self.core = ChartRenderCore()
        super.init()
    }

    init(useInMemoryShaderCache: Bool, pipelineCacheDirectory: URL?, metallibURL: URL? = nil) {
        self.core = ChartRenderCore(
            useInMemoryShaderCache: useInMemoryShaderCache,
            pipelineCacheDirectory: pipelineCacheDirectory,
            metallibURL: metallibURL
        )
        super.init()
    }

    deinit {
        displayLink?.stop()
    }

    public var isReady: Bool { core.isReady }

    // MARK: Display link (render thread)

    /// Renders into the layer on a dedicated thread, paced by CAMetalDisplayLink at up to the display's refresh rate.
    /// scale converts points to pixels (the layer's contentsScale).
    public func startDisplayLink(layer: CAMetalLayer, scale: CGFloat, maximumFPS: Int = 120) {
        core.update { $0.scale = Float(scale); $0.targetFPS = maximumFPS }
        if let displayLink, displayLink.layer === layer {
            displayLink.setMaximumFPS(maximumFPS)
            return
        }
        stopDisplayLink()
        core.configure(layer: layer)
        displayLink = ChartDisplayLinkDriver(core: core, layer: layer, maximumFPS: maximumFPS)
    }

    public func stopDisplayLink() {
        displayLink?.stop()
        displayLink = nil
    }

    /// Points-to-pixels scale for display-link rendering.
    public func setScale(_ scale: CGFloat) { core.update { $0.scale = Float(scale) } }

    // MARK: MTKView

    /// Makes this renderer the view's delegate and configures the view to match. Frames render on the main thread.
    public func attach(to view: MTKView) {
        view.device = core.device
        view.colorPixelFormat = Self.pixelFormat
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 120
        view.delegate = self
        if let layer = view.layer as? CAMetalLayer { core.configure(layer: layer, setDevice: false) }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard isReady else { return }
        let size = view.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        if let layer = view.layer as? CAMetalLayer { core.configure(layer: layer, setDevice: false) }
        let scale = Float(size.width / max(view.bounds.width, 1))
        let fps = view.preferredFramesPerSecond
        core.update { $0.scale = scale; $0.targetFPS = fps }
        let t0 = CACurrentMediaTime()
        let interval = ChartPerfMonitor.signposter.beginInterval("DrawableWait")
        let drawable = view.currentDrawable
        ChartPerfMonitor.signposter.endInterval("DrawableWait", interval)
        guard let drawable else { return }
        core.renderToDrawable(drawable, startedAt: t0, waitEnded: CACurrentMediaTime())
    }

    // MARK: Offscreen

    /// Renders the current state offscreen and returns the image. Blocks until the GPU finishes.
    /// time drives animated effects such as the glow pulse.
    public func snapshot(width: Int, height: Int, scale: Float = 2, time: Float = 0) -> CGImage? {
        core.snapshot(width: width, height: height, scale: scale, time: time, animated: false)
    }

    /// Like snapshot, but runs the live-candle animation clock as an on-screen frame would. For tests.
    func animatedSnapshot(width: Int, height: Int, scale: Float = 2, time: Float = 0) -> CGImage? {
        core.snapshot(width: width, height: height, scale: scale, time: time, animated: true)
    }
}

/// The renderer's 0.1 name.
@available(*, deprecated, renamed: "ChartRenderer")
public typealias CandleRenderer = ChartRenderer

enum RendererError: Error {
    case setup(String)
}

/// What the main thread hands the render thread. Arrays are copy-on-write, so a copy is cheap.
struct RenderInputs: Sendable {
    var candles: [ChartCandle] = []
    var candleBuffer: ChartCandleBuffer?
    var candleBufferVersion: UInt64 = 0
    var lineValues: [Double]?
    var series: ChartSeries = .candles
    var effects: ChartEffects = .standard
    /// Custom effects that are ready to draw; the version changes with the list.
    var shaders: [CompiledChartShader] = []
    var shaderVersion = 0
    var viewport = ChartViewport()
    var style = ChartStyle()
    var dataVersion = 0
    var liveState: ChartLiveState?
    var orderBook: OrderBookHistory?
    var onFirstFramePresented: (@MainActor @Sendable () -> Void)?
    var didReportFirstFrame = false
    var scale: Float = 2
    var targetFPS = 120
}

/// Drives a ChartRenderCore from CAMetalDisplayLink on its own thread.
///
/// The link is only touched on the render thread: stop() and setMaximumFPS(_:) record a request and wake the
/// thread's run loop, and the thread applies it (invalidating the link when stopping). A new driver for a layer
/// waits until the previous driver of that layer has invalidated its link, so two links never drive one layer.
final class ChartDisplayLinkDriver: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    let layer: CAMetalLayer
    private let core: any DisplayLinkFrameSource
    private let link: CAMetalDisplayLink
    private let thread: Thread

    /// Lets the thread closure reference its driver without the driver retaining the thread's closure.
    private final class WeakDriver: @unchecked Sendable { weak var value: ChartDisplayLinkDriver? }
    /// CFRunLoop is thread-safe but not marked Sendable.
    private struct RunLoopRef: @unchecked Sendable { let value: CFRunLoop }
    private struct Requests: @unchecked Sendable {
        var stop = false
        var maximumFPS: Int?
        var runLoop: RunLoopRef?
        var finished = false
    }
    private let requests = OSAllocatedUnfairLock(initialState: Requests())
    /// Signalled once the render thread has invalidated the link.
    private let exited = DispatchSemaphore(value: 0)
    private var finishedHandlers: [@Sendable () -> Void] = []

    /// The driver currently owning each layer. The layer is weak (it may be deallocated and its address reused);
    /// the driver is held until it finishes, so a released renderer still hands off cleanly to the next driver.
    private struct LayerRef: @unchecked Sendable { weak var layer: CAMetalLayer?; var driver: ChartDisplayLinkDriver? }
    private static let owners = OSAllocatedUnfairLock(initialState: [LayerRef]())

    init(core: any DisplayLinkFrameSource, layer: CAMetalLayer, maximumFPS: Int) {
        self.core = core
        self.layer = layer
        link = CAMetalDisplayLink(metalLayer: layer)
        nonisolated(unsafe) let link = self.link
        let owner = WeakDriver()
        nonisolated(unsafe) let layer = layer
        let requests = self.requests
        let exited = self.exited
        thread = Thread {
            nonisolated(unsafe) let runLoop: CFRunLoop = CFRunLoopGetCurrent()
            let previous = Self.takeOwnership(of: layer, by: owner.value)
            // Wake this loop when the previous owner finishes, so the link is attached right after it.
            previous?.whenFinished { CFRunLoopWakeUp(runLoop) }
            requests.withLock { $0.runLoop = RunLoopRef(value: runLoop) }
            var attached = false
            var appliedFPS = maximumFPS
            loop: while true {
                let (stop, fps) = requests.withLock { r -> (Bool, Int?) in
                    defer { r.maximumFPS = nil }
                    return (r.stop, r.maximumFPS)
                }
                if stop { break loop }
                if let fps { appliedFPS = fps }
                if let fps, attached { Self.applyFrameRate(fps, to: link) }
                if !attached, previous?.isFinished ?? true {
                    Self.applyFrameRate(appliedFPS, to: link)
                    link.add(to: .current, forMode: .default)
                    attached = true
                }
                // Runs until a display-link callback or a wake-up from stop()/setMaximumFPS/the previous owner.
                // The timeout is only a fallback in case a wake-up lands before the loop starts running.
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 1))
            }
            if attached { link.invalidate() }
            requests.withLock { $0.finished = true; $0.runLoop = nil }
            exited.signal()
            owner.value?.didFinish()
        }
        super.init()
        owner.value = self
        link.preferredFrameLatency = 1
        link.delegate = self
        thread.name = "DEChart render"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    deinit {
        stop()
    }

    /// True once the render thread has exited and invalidated its link.
    var isFinished: Bool { requests.withLock { $0.finished } }

    func setMaximumFPS(_ fps: Int) {
        let runLoop = requests.withLock { r -> RunLoopRef? in r.maximumFPS = fps; return r.runLoop }
        if let runLoop { CFRunLoopWakeUp(runLoop.value) }
    }

    /// Stops rendering and invalidates the link on the render thread. Returns without waiting.
    func stop() {
        let runLoop = requests.withLock { r -> RunLoopRef? in r.stop = true; return r.runLoop }
        if let runLoop { CFRunLoopWakeUp(runLoop.value) }
    }

    /// Waits until the render thread has exited (tests).
    func waitUntilFinished(timeout: TimeInterval) -> Bool {
        guard exited.wait(timeout: .now() + timeout) == .success else { return false }
        exited.signal()
        return true
    }

    private func whenFinished(_ handler: @escaping @Sendable () -> Void) {
        let done = requests.withLock { r -> Bool in
            if !r.finished { finishedHandlers.append(handler) }
            return r.finished
        }
        if done { handler() }
    }

    private func didFinish() {
        let handlers = requests.withLock { r -> [@Sendable () -> Void] in defer { finishedHandlers = [] }; return finishedHandlers }
        for h in handlers { h() }
        Self.owners.withLock { list in
            list.removeAll { $0.layer == nil || $0.driver == nil }
            // Release the strong hold that kept this driver (and its thread) alive until the link was invalidated.
            for i in list.indices where list[i].driver === self { list[i].driver = nil }
        }
    }

    /// Registers driver as the owner of layer; returns the previous owner if it hasn't finished.
    private static func takeOwnership(of layer: CAMetalLayer, by driver: ChartDisplayLinkDriver?) -> ChartDisplayLinkDriver? {
        nonisolated(unsafe) let layer = layer
        return owners.withLock { list in
            list.removeAll { $0.layer == nil || $0.driver == nil }
            let previous = list.first { $0.layer === layer }?.driver
            list.removeAll { $0.layer === layer }
            list.append(LayerRef(layer: layer, driver: driver))
            return previous === driver ? nil : previous
        }
    }

    private static func applyFrameRate(_ fps: Int, to link: CAMetalDisplayLink) {
        let maxFPS = Float(max(fps, 30))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maxFPS), maximum: maxFPS, preferred: maxFPS)
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let now = CACurrentMediaTime()
        core.renderToDrawable(update.drawable, startedAt: now, waitEnded: now)
    }
}

/// The Metal side of ChartRenderer. Thread-safe: inputs arrive through update(_:), and rendering is serialized.
final class ChartRenderCore: @unchecked Sendable {
    static let pixelFormat = MTLPixelFormat.bgra8Unorm
    static let layerFormat = MTLPixelFormat.rgba16Float
    static let framesInFlight = 3
    static let headerSize = 512
    static let lineUniformsOffset = 256

    private struct Pipelines {
        var candle: any MTLRenderPipelineState
        var volume: any MTLRenderPipelineState
        var fill: any MTLRenderPipelineState
        var line: any MTLRenderPipelineState
        var composite: any MTLRenderPipelineState
        var grid: any MTLRenderPipelineState
    }

    enum Blend { case off, over, max, add, replace }

    private let inputs = OSAllocatedUnfairLock(initialState: RenderInputs())
    private let renderLock = NSLock()

    private(set) var device: (any MTLDevice)?
    private(set) var setupError: String?
    private(set) var shaderDiagnostics: ChartShaderDiagnostics?
    #if targetEnvironment(simulator)
    // The iOS Simulator has no Metal 4 command model; it uses the classic queue so the app still runs there.
    private var queue: (any MTLCommandQueue)?
    #else
    private var queue: (any MTL4CommandQueue)?
    private var commandBuffer: (any MTL4CommandBuffer)?
    private var allocators: [any MTL4CommandAllocator] = []
    private var argumentTable: (any MTL4ArgumentTable)?
    private var residencySet: (any MTLResidencySet)?
    private struct WeakLayer { weak var layer: CAMetalLayer? }
    private var layersWithResidency: [WeakLayer] = []
    #endif
    private var pipelines: Pipelines?
    private var frameEvent: (any MTLSharedEvent)?
    private var layerTexture: (any MTLTexture)?
    private var frameNumber: UInt64 = 0
    private let startTime = CACurrentMediaTime()

    // Per frame slot: uniforms + grid, and the slot's copy of the data. Each slot is written only
    // after the GPU finished its previous frame, so updates never race the GPU.
    private var frameBuffers: [(any MTLBuffer)?] = Array(repeating: nil, count: framesInFlight)
    private var candleBuffers: [(any MTLBuffer)?] = Array(repeating: nil, count: framesInFlight)
    private var lineBuffers: [(any MTLBuffer)?] = Array(repeating: nil, count: framesInFlight)
    private var volumeBuffers: [(any MTLBuffer)?] = Array(repeating: nil, count: framesInFlight)
    // The forming candle's drawn values; written over the uploaded targets every frame.
    private var animator = LiveCandleAnimator()
    private var lastAnimationTime: Double?
    private var priceCamera = PriceCamera()
    private var lastCameraTime: Double?
    /// First sample each slot still needs to copy (Int.max = up to date).
    private var candleDirty = Array(repeating: 0, count: framesInFlight)
    private var lineDirty = Array(repeating: 0, count: framesInFlight)
    private var volumeDirty = Array(repeating: 0, count: framesInFlight)
    private var slotGridKey: [GridKey?] = Array(repeating: nil, count: framesInFlight)
    private var slotGridCount = Array(repeating: 0, count: framesInFlight)

    // CPU copy of what's uploaded, the base the GPU values are relative to, and min/max indexes.
    private var dataVersion = -1
    private var syncedBufferID: ObjectIdentifier?
    private var syncedBufferVersion: UInt64?
    private var usingCustomLine = false
    private var motion = ChartBufferMotion()
    /// The synced data must be shown as it is, without easing from the frame before.
    private var jumps = false
    private var candles: [ChartCandle] = []
    private var line: [Double] = []
    private var base: Double = 0
    private var candleRanges = RangeIndex()
    private var lineRanges = RangeIndex()
    private var volumeRanges = RangeIndex()
    private var grid: (key: GridKey, lines: [GridLineInstance])?
    /// Created with the first custom effect.
    private(set) var shaderPasses: ChartShaderPasses?
    /// Exists only while the heatmap effect is on and has a history.
    private var heatmap: HeatmapLayer?
    var heatmapPipeline: HeatmapPipeline?
    /// First candle whose time the heatmap layer hasn't seen.
    private var heatmapDirty = 0

    // Benchmarks: CPU timing of the last snapshot, and the GPU time of each command buffer.
    private(set) var offscreenTiming = Timing()
    var offscreenGPUTime: (@Sendable (Double) -> Void)?

    init(
        useInMemoryShaderCache: Bool = true,
        pipelineCacheDirectory: URL? = ShaderLibrary.defaultPipelineCacheDirectory,
        metallibURL: URL? = nil
    ) {
        setUp(
            useInMemoryShaderCache: useInMemoryShaderCache,
            pipelineCacheDirectory: pipelineCacheDirectory,
            metallibURL: metallibURL
        )
    }

    deinit {
        #if !targetEnvironment(simulator)
        // The residency set holds the buffers and textures.
        frameEvent?.keepAlive([queue, residencySet, pipelines, heatmapPipeline, shaderPasses, layerTexture, commandBuffer, allocators], until: frameNumber)
        #endif
    }

    var isReady: Bool { pipelines != nil }

    func update(_ body: (inout RenderInputs) -> Void) {
        inputs.withLockUnchecked { body(&$0) }
    }

    func configure(layer: CAMetalLayer, setDevice: Bool = true) {
        renderLock.lock()
        defer { renderLock.unlock() }
        if setDevice {
            layer.device = device
            layer.pixelFormat = Self.pixelFormat
            layer.framebufferOnly = true
            layer.maximumDrawableCount = 3
        }
        #if !targetEnvironment(simulator)
        layersWithResidency.removeAll { $0.layer == nil }
        if let queue, !layersWithResidency.contains(where: { $0.layer === layer }) {
            queue.addResidencySet(layer.residencySet)
            layersWithResidency.append(WeakLayer(layer: layer))
        }
        #endif
    }

    // MARK: Setup

    private func setUp(
        useInMemoryShaderCache: Bool,
        pipelineCacheDirectory: URL?,
        metallibURL: URL?
    ) {
        guard let device = MTLCreateSystemDefaultDevice() else {
            setupError = "No Metal device"
            return
        }
        self.device = device
        do {
            frameEvent = device.makeSharedEvent()
            let tLib0 = CACurrentMediaTime()
            let loaded = try ShaderLibrary.make(
                device: device,
                metallibURL: metallibURL,
                useInMemoryCache: useInMemoryShaderCache
            )
            let libMs = (CACurrentMediaTime() - tLib0) * 1000.0
            #if targetEnvironment(simulator)
            guard let queue = device.makeCommandQueue() else { throw RendererError.setup("command queue") }
            self.queue = queue
            #else
            guard let queue = device.makeMTL4CommandQueue(),
                  let commandBuffer = device.makeCommandBuffer() else {
                throw RendererError.setup("Metal 4 command queue unavailable")
            }
            allocators = (0..<Self.framesInFlight).compactMap { _ in device.makeCommandAllocator() }
            guard allocators.count == Self.framesInFlight else { throw RendererError.setup("command allocators") }

            let tableDescriptor = MTL4ArgumentTableDescriptor()
            tableDescriptor.maxBufferBindCount = 13 // 0...5 chart, 8...12 heatmap
            argumentTable = try device.makeArgumentTable(descriptor: tableDescriptor)

            let residencySet = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
            queue.addResidencySet(residencySet)
            self.residencySet = residencySet
            self.queue = queue
            self.commandBuffer = commandBuffer
            #endif
            let tPipe0 = CACurrentMediaTime()
            let (states, archiveHit, archivePath) = try Self.makePipelines(
                Self.pipelineSpecs,
                device: device,
                library: loaded.library,
                fingerprint: loaded.fingerprint,
                cacheDirectory: pipelineCacheDirectory
            )
            let pipeMs = (CACurrentMediaTime() - tPipe0) * 1000.0
            pipelines = Pipelines(candle: states[0], volume: states[1], fill: states[2], line: states[3],
                                  composite: states[4], grid: states[5])
            heatmapPipeline = HeatmapPipeline(device: device, cacheDirectory: pipelineCacheDirectory, metallibURL: metallibURL,
                                              useInMemoryCache: useInMemoryShaderCache)
            shaderDiagnostics = ChartShaderDiagnostics(
                source: loaded.source,
                libraryLoadMs: libMs,
                pipelineLoadMs: pipeMs,
                binaryArchiveHit: archiveHit,
                binaryArchivePath: archivePath,
                inMemoryCacheHit: loaded.inMemoryCacheHit
            )
        } catch {
            setupError = String(describing: error)
            print("DEChartEngine: renderer setup failed: \(error)")
        }
    }

    /// In the order of the fields of Pipelines.
    private static let pipelineSpecs = [
        PipelineSpec("candles", "candle_vertex", "candle_fragment", .over, .off),
        PipelineSpec("volume", "volume_vertex", "candle_fragment", .over, .off),
        PipelineSpec("fill", "fill_vertex", "fill_fragment", .over, .off),
        PipelineSpec("line", "line_vertex", "line_fragment", .off, .max),
        PipelineSpec("composite", "composite_vertex", "composite_fragment", .over, .off),
        PipelineSpec("grid", "grid_vertex", "grid_fragment", .over, .off),
    ]

    /// Builds one pipeline per spec, through the on-disk archive for this fingerprint. Shared with DepthRenderCore.
    static func makePipelines(
        _ specs: [PipelineSpec],
        device: any MTLDevice,
        library: any MTLLibrary,
        fingerprint: String,
        cacheDirectory: URL?
    ) throws -> ([any MTLRenderPipelineState], Bool, String?) {
        let archiveURL = cacheDirectory.map {
            ShaderLibrary.pipelineArchiveURL(
                directory: $0,
                fingerprint: fingerprint,
                device: device,
                pixelFormat: Self.pixelFormat,
                layerFormat: Self.layerFormat
            )
        }
        #if targetEnvironment(simulator)
        var binaryArchive: (any MTLBinaryArchive)?
        var archiveHit = false
        // Never serialize a new archive on the simulator: MTLBinaryArchive.serialize aborts the
        // process there (assertion "Target device architecture is nil").
        let shouldSerialize = false
        if let archiveURL {
            if FileManager.default.fileExists(atPath: archiveURL.path) {
                if ShaderLibrary.verifyArchiveIntegrity(at: archiveURL) {
                    let desc = MTLBinaryArchiveDescriptor()
                    desc.url = archiveURL
                    if let loaded = try? device.makeBinaryArchive(descriptor: desc) {
                        binaryArchive = loaded
                        archiveHit = true
                    } else {
                        ShaderLibrary.removeArchive(at: archiveURL)
                    }
                } else {
                    ShaderLibrary.removeArchive(at: archiveURL)
                }
            }
        }
        func make(_ name: String, _ vertex: String, _ fragment: String, _ blend0: Blend, _ blend1: Blend) throws -> any MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.label = name
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            if let binaryArchive {
                d.binaryArchives = [binaryArchive]
            }
            // Simulator: the line pass renders only into the layer texture (attachment 0), and every
            // other pipeline uses attachment 0 only. Device keeps attachment 1 as the tile-memory layer.
            let attachments: [(MTLPixelFormat, Blend)] = blend0 == .off
                ? [(Self.layerFormat, blend1)]
                : [(Self.pixelFormat, blend0)]
            for (i, (format, blend)) in attachments.enumerated() {
                let a = d.colorAttachments[i]!
                a.pixelFormat = format
                switch blend {
                case .off:
                    a.writeMask = []
                case .over:
                    a.isBlendingEnabled = true
                    a.sourceRGBBlendFactor = .one
                    a.sourceAlphaBlendFactor = .one
                    a.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                case .max:
                    a.isBlendingEnabled = true
                    a.rgbBlendOperation = .max
                    a.alphaBlendOperation = .max
                case .add:
                    a.isBlendingEnabled = true
                    a.sourceRGBBlendFactor = .one
                    a.sourceAlphaBlendFactor = .one
                    a.destinationRGBBlendFactor = .one
                    a.destinationAlphaBlendFactor = .one
                case .replace:
                    break
                }
            }
            if shouldSerialize, let binaryArchive {
                try? binaryArchive.addRenderPipelineFunctions(descriptor: d)
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        let result = try specs.map { try make($0.name, $0.vertex, $0.fragment, $0.blend0, $0.blend1) }
        if shouldSerialize, let binaryArchive, let archiveURL {
            let dir = archiveURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString).metallibarchive")
            if (try? binaryArchive.serialize(to: tmp)) != nil {
                ShaderLibrary.commitAtomicArchive(from: tmp, to: archiveURL)
            } else {
                try? FileManager.default.removeItem(at: tmp)
            }
        }
        return (result, archiveHit, archiveURL?.path)
        #else
        var lookupArchive: (any MTL4Archive)?
        var archiveHit = false
        if let archiveURL, FileManager.default.fileExists(atPath: archiveURL.path) {
            if ShaderLibrary.verifyArchiveIntegrity(at: archiveURL),
               let loaded = try? device.makeArchive(url: archiveURL) {
                lookupArchive = loaded
                archiveHit = true
            } else {
                ShaderLibrary.removeArchive(at: archiveURL)
            }
        }

        let compilerDescriptor = MTL4CompilerDescriptor()
        var serializer: (any MTL4PipelineDataSetSerializer)?
        if !archiveHit, archiveURL != nil {
            let serDesc = MTL4PipelineDataSetSerializerDescriptor()
            serDesc.configuration = .captureBinaries
            serializer = device.makePipelineDataSetSerializer(descriptor: serDesc)
            compilerDescriptor.pipelineDataSetSerializer = serializer
        }
        let compiler = try device.makeCompiler(descriptor: compilerDescriptor)
        let taskOptions: MTL4CompilerTaskOptions?
        // Xcode runs Debug builds with Metal developer tools injected: GPU frame capture
        // (GPUToolsCapture, compiler wrapped in CaptureMTL4Compiler) and, when enabled, Metal shader
        // validation (MetalTools, MTL4GPUDebugCompiler). Under those wrappers the driver converts
        // lookupArchives into an array containing nil and raises NSInvalidArgumentException
        // ("-[__NSArrayM insertObject:atIndex:]: object cannot be nil"), which crashes the app when
        // the chart view is created. Use the archive lookup only with the driver's own compiler;
        // otherwise compile the pipelines normally. Builds run outside Xcode keep the fast path.
        // Known wrappers that break the lookup: CaptureMTL4Compiler and MTL4GPUDebugCompiler.
        // MTL4DebugCompiler (API validation only) handles lookupArchives correctly.
        let compilerType = String(describing: type(of: compiler))
        let lookupArchiveSafe = !(compilerType.contains("Capture") || compilerType.contains("GPUDebug"))
        if let lookupArchive, lookupArchiveSafe {
            let opts = MTL4CompilerTaskOptions()
            opts.lookupArchives = [lookupArchive]
            taskOptions = opts
        } else {
            if lookupArchive != nil { archiveHit = false }
            taskOptions = nil
        }

        func function(_ name: String) -> MTL4LibraryFunctionDescriptor {
            let f = MTL4LibraryFunctionDescriptor()
            f.library = library
            f.name = name
            return f
        }
        func make(_ name: String, _ vertex: String, _ fragment: String, _ blend0: Blend, _ blend1: Blend) throws -> any MTLRenderPipelineState {
            let d = MTL4RenderPipelineDescriptor()
            d.label = name
            d.vertexFunctionDescriptor = function(vertex)
            d.fragmentFunctionDescriptor = function(fragment)
            for (i, (format, blend)) in [(Self.pixelFormat, blend0), (Self.layerFormat, blend1)].enumerated() {
                let a = d.colorAttachments[i]!
                a.pixelFormat = format
                switch blend {
                case .off:
                    a.writeMask = []
                case .over:
                    a.blendingState = .enabled
                    a.sourceRGBBlendFactor = .one
                    a.sourceAlphaBlendFactor = .one
                    a.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                case .max:
                    a.blendingState = .enabled
                    a.rgbBlendOperation = .max
                    a.alphaBlendOperation = .max
                case .add:
                    a.blendingState = .enabled
                    a.sourceRGBBlendFactor = .one
                    a.sourceAlphaBlendFactor = .one
                    a.destinationRGBBlendFactor = .one
                    a.destinationAlphaBlendFactor = .one
                case .replace:
                    break
                }
            }
            return try compiler.makeRenderPipelineState(descriptor: d, compilerTaskOptions: taskOptions)
        }
        let result = try specs.map { try make($0.name, $0.vertex, $0.fragment, $0.blend0, $0.blend1) }
        if let serializer, let archiveURL {
            let dir = archiveURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString).mtl4archive")
            if (try? serializer.serializeAsArchiveAndFlush(url: tmp)) != nil {
                ShaderLibrary.commitAtomicArchive(from: tmp, to: archiveURL)
            } else {
                try? FileManager.default.removeItem(at: tmp)
            }
        }
        return (result, archiveHit, archiveURL?.path)
        #endif
    }

    // MARK: Rendering entry points

    /// Renders one frame into a drawable and presents it. startedAt is when the frame began (before any
    /// drawable wait), waitEnded when the drawable was in hand.
    func renderToDrawable(_ drawable: any CAMetalDrawable, startedAt t0: Double, waitEnded t1: Double) {
        let recorder = ChartPerfMonitor.recorder
        let perfOn = recorder.isEnabled
        let signposter = ChartPerfMonitor.signposter
        let interval = signposter.beginInterval("Frame")
        defer { signposter.endInterval("Frame", interval) }
        if perfOn { recorder.draw(at: t0) }

        renderLock.lock()
        let state = inputs.withLock { $0 }
        var timing = Timing()
        let rendered = render(to: drawable.texture, state: state, scale: state.scale,
                              time: Float(t1 - startTime), drawable: drawable, animated: true, timing: &timing,
                              presentHook: perfOn ? { recorder.trackPresent(drawable, acquiredAt: t0) } : nil)
        renderLock.unlock()

        guard perfOn else { return }
        if rendered {
            recorder.frame(cpu: CACurrentMediaTime() - t1, prepare: timing.prepare, encode: timing.encode, wait: t1 - t0)
        } else {
            recorder.dropped()
        }
        if var stats = recorder.drainIfDue(now: CACurrentMediaTime()) {
            stats.targetFPS = state.targetFPS
            stats.candles = max(state.candles.count, state.lineValues?.count ?? 0)
            stats.visibleCandles = timing.visible
            stats.pixelSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            let published = stats
            Task { @MainActor in ChartPerfMonitor.shared.receive(published) }
        }
    }

    func snapshot(width: Int, height: Int, scale: Float, time: Float, animated: Bool) -> CGImage? {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard isReady, let device, let frameEvent, width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.pixelFormat, width: width, height: height, mipmapped: false)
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
        let target = frameNumber + 1
        var timing = Timing()
        let state = inputs.withLock { $0 }
        guard render(to: texture, state: state, scale: scale, time: time, drawable: nil, animated: animated, timing: &timing, presentHook: nil),
              frameNumber == target, frameEvent.wait(untilSignaledValue: target, timeoutMS: 10_000) else { return nil }
        offscreenTiming = timing
        return Self.image(from: texture)
    }

    // MARK: Data upload

    /// Syncs the CPU copy, min/max indexes and per-slot dirty ranges with new inputs.
    private func syncData(_ state: RenderInputs) {
        guard state.dataVersion != dataVersion else { return }
        dataVersion = state.dataVersion

        let candleStart: Int
        if let buffer = state.candleBuffer {
            let bufferID = ObjectIdentifier(buffer)
            let since: UInt64? = (syncedBufferID == bufferID) ? syncedBufferVersion : nil
            if let sync = buffer.sync(since: since, into: &candles) {
                syncedBufferID = bufferID
                syncedBufferVersion = sync.version
                candleStart = sync.dirtyFrom
            } else {
                syncedBufferID = bufferID
                candleStart = candles.count
            }
            if motion.adopt(buffer.motion, synced: syncedBufferVersion ?? 0) { jumps = true }
        } else {
            motion = ChartBufferMotion()
            syncedBufferID = nil
            syncedBufferVersion = nil
            candleStart = Self.firstDifference(candles, state.candles)
            candles = state.candles
        }

        heatmapDirty = min(heatmapDirty, candleStart)

        let lineStart: Int
        if let customLine = state.lineValues {
            usingCustomLine = true
            lineStart = Self.firstDifference(line, customLine)
            line = customLine
        } else {
            // Update only the changed tail of closes instead of allocating a fresh 5,000-Double array per tick.
            // If switching back from custom lineValues to candle closes, rebuild from index 0.
            let start = usingCustomLine ? 0 : min(candleStart, line.count, candles.count)
            usingCustomLine = false
            if start < line.count {
                line.removeSubrange(start...)
            }
            if start < candles.count {
                line.reserveCapacity(candles.count)
                for i in start..<candles.count {
                    line.append(candles[i].close)
                }
            }
            lineStart = start
        }

        // Rebase when the data is replaced from the start, or drifts far from the base.
        var rebase = candleStart == 0 && lineStart == 0
        if let first = candles.first?.close ?? line.first(where: { $0.isFinite }), abs(first - base) > max(abs(base) * 0.5, 1) {
            rebase = true
        }
        if rebase {
            base = candles.first?.close ?? line.first(where: { $0.isFinite }) ?? 0
            for s in 0..<Self.framesInFlight { candleDirty[s] = 0; lineDirty[s] = 0; volumeDirty[s] = 0 }
        } else {
            for s in 0..<Self.framesInFlight {
                candleDirty[s] = min(candleDirty[s], candleStart)
                lineDirty[s] = min(lineDirty[s], lineStart)
                volumeDirty[s] = min(volumeDirty[s], candleStart)
            }
        }
        let c = candles
        candleRanges.update(count: c.count, from: candleStart, low: { c[$0].low }, high: { c[$0].high })
        volumeRanges.update(count: c.count, from: candleStart, low: { _ in 0 }, high: {
            let v = c[$0].volume
            return v.isFinite ? min(max(0, v), Double(Float.greatestFiniteMagnitude)) : .nan
        })
        let l = line
        lineRanges.update(count: l.count, from: lineStart, low: { l[$0] }, high: { l[$0] })
    }

    /// First index where the arrays differ (the shorter count if one is a prefix of the other).
    static func firstDifference<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        let n = min(a.count, b.count)
        var i = 0
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                if pa.baseAddress == pb.baseAddress { i = n; return }
                while i < n && pa[i] == pb[i] { i += 1 }
            }
        }
        return i
    }

    /// Makes sure the slot's data buffers hold every sample, copying only what changed since the slot last ran.
    private func uploadData(slot: Int) -> (candles: (any MTLBuffer)?, line: (any MTLBuffer)?, volume: (any MTLBuffer)?) {
        let cb = ensureCapacity(&candleBuffers[slot], count: candles.count, stride: MemoryLayout<SIMD4<Float>>.stride,
                                label: "candles \(slot)", dirty: &candleDirty[slot])
        if let cb, candleDirty[slot] < candles.count {
            let p = cb.contents().bindMemory(to: SIMD4<Float>.self, capacity: candles.count)
            for i in candleDirty[slot]..<candles.count {
                let k = candles[i]
                p[i] = SIMD4(Float(k.open - base), Float(k.high - base), Float(k.low - base), Float(k.close - base))
            }
        }
        candleDirty[slot] = Int.max
        let lb = ensureCapacity(&lineBuffers[slot], count: line.count, stride: MemoryLayout<Float>.stride,
                                label: "line \(slot)", dirty: &lineDirty[slot])
        if let lb, lineDirty[slot] < line.count {
            let p = lb.contents().bindMemory(to: Float.self, capacity: line.count)
            for i in lineDirty[slot]..<line.count { p[i] = Float(line[i] - base) }
        }
        lineDirty[slot] = Int.max
        let vb = ensureCapacity(&volumeBuffers[slot], count: candles.count, stride: MemoryLayout<Float>.stride,
                                label: "volume \(slot)", dirty: &volumeDirty[slot])
        if let vb, volumeDirty[slot] < candles.count {
            let p = vb.contents().bindMemory(to: Float.self, capacity: candles.count)
            for i in volumeDirty[slot]..<candles.count {
                let v = candles[i].volume
                p[i] = v.isFinite ? Float(min(max(0, v), Double(Float.greatestFiniteMagnitude))) : 0
            }
        }
        volumeDirty[slot] = Int.max
        return (cb, lb, vb)
    }

    private func ensureCapacity(_ buffer: inout (any MTLBuffer)?, count: Int, stride: Int, label: String, dirty: inout Int) -> (any MTLBuffer)? {
        let needed = max(count, 1) * stride
        if let buffer, buffer.length >= needed { return buffer }
        var capacity = 1024
        while capacity < count + count / 2 { capacity *= 2 }
        let new = device?.makeBuffer(length: capacity * stride, options: .storageModeShared)
        new?.label = label
        swapResidency(old: buffer, new: new)
        buffer = new
        dirty = 0
        return new
    }

    private func swapResidency(old: (any MTLBuffer)?, new: (any MTLBuffer)?) {
        #if !targetEnvironment(simulator)
        if let old { residencySet?.removeAllocation(old) }
        if let new { residencySet?.addAllocation(new) }
        residencySet?.commit()
        #endif
    }

    // MARK: Frame

    private struct Frame {
        var buffer: any MTLBuffer
        var candleBuffer: (any MTLBuffer)?
        var lineBuffer: (any MTLBuffer)?
        var volumeBuffer: (any MTLBuffer)?
        var candleRange: Range<Int>
        var lineRange: Range<Int>
        var volumeRange: Range<Int>
        var gridCount: Int
        var gridOffset: Int
        var hasPriceLine: Bool
        var drawFill: Bool
        /// Set only when there are custom effects.
        var price: ChartShaderPrice?
    }

    struct Timing {
        var prepare: Double = 0
        var encode: Double = 0
        var visible = 0
    }

    /// Inputs that decide the grid lines; they're rebuilt only when this changes.
    struct GridKey: Equatable {
        var lo, hi, min, max: Double
        var size: SIMD2<Float>
        var scale: Float
        var effects: ChartEffects
        /// Candle count and first/last time: what the time axis depends on (values don't matter to the grid).
        var count: Int
        var firstTime: Date?
        var lastTime: Date?
    }

    private func layer(width: Int, height: Int) -> (any MTLTexture)? {
        if let layerTexture, layerTexture.width == width, layerTexture.height == height { return layerTexture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.layerFormat, width: width, height: height, mipmapped: false)
        #if targetEnvironment(simulator)
        // Stored so the composite pass can sample it as a texture.
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        #else
        descriptor.usage = .renderTarget
        descriptor.storageMode = .memoryless
        #endif
        layerTexture = device?.makeTexture(descriptor: descriptor)
        return layerTexture
    }

    /// Visible min/max of the shown series over first..<last, padded like ChartViewport.valueRange.
    private func visibleRange(first: Int, last: Int, showCandles: Bool, showLine: Bool) -> (min: Double, max: Double)? {
        var low = Double.infinity
        var high = -Double.infinity
        if showCandles, let r = candleRanges.query(first, min(last, candles.count)) { low = min(low, r.min); high = max(high, r.max) }
        if showLine, let r = lineRanges.query(first, min(last, line.count)) { low = min(low, r.min); high = max(high, r.max) }
        return ChartViewport.padded(low: low, high: high)
    }

    /// Writes this frame's uniforms (and the grid when it changed) and brings the slot's data up to date.
    private func prepareFrame(slot: Int, state: RenderInputs, size: CGSize, scale: Float, time: Float, animate: Bool) -> Frame? {
        guard let device else { return nil }
        syncData(state)
        let series = state.series, effects = state.effects, style = state.style
        let showCandles = series.contains(.candles) && !candles.isEmpty
        let showLine = series.contains(.line) && line.count >= 2
        let count = max(candles.count, line.count)
        // Nothing to draw, so the price of the data before must go too.
        if count == 0 { state.liveState?.set(ChartLiveState.Snapshot()) }
        let (lo, hi) = state.viewport.visibleRange(candleCount: count)
        let first = max(0, Int(lo.rounded(.down)))
        let last = Int(hi.rounded(.up))
        guard let range = visibleRange(first: first, last: last, showCandles: showCandles, showLine: showLine) else { return nil }


        // The price axis eases toward the auto-fit range; the camera, grid, price line and labels all use the eased range.
        var cameraDt = 0.0
        if animate {
            let now = CACurrentMediaTime()
            cameraDt = lastCameraTime.map { min(max(now - $0, 0), 0.1) } ?? 0
            lastCameraTime = now
        } else {
            lastCameraTime = nil
        }
        if jumps {
            jumps = false
            priceCamera.reset()
            for i in animator.reset() { for s in 0..<Self.framesInFlight { candleDirty[s] = min(candleDirty[s], i); lineDirty[s] = min(lineDirty[s], i) } }
        }
        let targetRange = range
        let manualRange = state.viewport.manualPriceRange.map { (min: $0.lowerBound, max: $0.upperBound) }
        let shownRange = priceCamera.update(
            target: targetRange,
            manualRange: manualRange,
            key: .init(visibleCount: state.viewport.visibleCount, rightEdge: state.viewport.rightEdge, series: series,
                       // Playback may pass many candles in a frame; that is no new data set.
                       candles: motion.isPlayback ? 0 : candles.count, line: motion.isPlayback ? 0 : line.count),
            dt: cameraDt,
            smoothing: effects.isEnabled("live")
                ? motion.axisSmoothing(Double(effects.float("live", "axisSmoothing")), visibleCount: state.viewport.visibleCount) : 0,
            animate: animate)
        let candleRange = showCandles ? first..<max(first, min(candles.count, last)) : 0..<0
        // One extra point on each side so the line runs off the edges.
        let lineFirst = max(0, first - 1)
        let lineRange = showLine ? lineFirst..<max(lineFirst, min(line.count, last + 1)) : 0..<0

        let gridOffset = Self.headerSize
        // One extra instance after the grid lines: the last-price line.
        let needed = gridOffset + (GridGeometry.maxLines + 1) * MemoryLayout<GridLineInstance>.stride
        var buffer = frameBuffers[slot]
        if buffer == nil || buffer!.length < needed {
            let new = device.makeBuffer(length: max(needed, 16_384), options: .storageModeShared)
            new?.label = "chart frame \(slot)"
            swapResidency(old: frameBuffers[slot], new: new)
            frameBuffers[slot] = new
            slotGridKey[slot] = nil
            buffer = new
        }
        guard let buffer else { return nil }

        // The forming candle eases toward its target; everything else is drawn as uploaded.
        let live = effects.isEnabled("live")
        let smoothing = motion.candleSmoothing(Double(effects.float("live", "smoothing")))
        if live && animate && !candles.isEmpty {
            let now = CACurrentMediaTime()
            let dt = lastAnimationTime.map { min(max(now - $0, 0), 0.1) } ?? 0
            lastAnimationTime = now
            let c = candles
            let retired = animator.advance(count: c.count, target: { SIMD4(c[$0].open, c[$0].high, c[$0].low, c[$0].close) },
                                           dt: dt, smoothing: smoothing, epsilon: (shownRange.max - shownRange.min) * 5e-5)
            for s in 0..<Self.framesInFlight { for i in retired { candleDirty[s] = min(candleDirty[s], i); lineDirty[s] = min(lineDirty[s], i) } }
        } else if animate || !live {
            lastAnimationTime = nil
            for i in animator.reset() { for s in 0..<Self.framesInFlight { candleDirty[s] = min(candleDirty[s], i); lineDirty[s] = min(lineDirty[s], i) } }
        } else if let first = animator.displayed.keys.min() {
            // Offscreen snapshot: draw the targets, and let the next on-screen frame rewrite the drawn values.
            candleDirty[slot] = min(candleDirty[slot], first)
            lineDirty[slot] = min(lineDirty[slot], first)
        }
        let data = uploadData(slot: slot)
        if live && animate {
            if let cb = data.candles {
                let p = cb.contents().bindMemory(to: SIMD4<Float>.self, capacity: candles.count)
                for (i, d) in animator.displayed where i < candles.count {
                    p[i] = SIMD4(Float(d.x - base), Float(d.y - base), Float(d.z - base), Float(d.w - base))
                }
            }
            if state.lineValues == nil, let lb = data.line {
                let p = lb.contents().bindMemory(to: Float.self, capacity: line.count)
                for (i, d) in animator.displayed where i < line.count { p[i] = Float(d.w - base) }
            }
        }
        // The last price: drawn value of the newest candle (or the line's last value), and its direction.
        var lastValue: Double?
        var lastIsUp = true
        if live {
            if state.lineValues == nil, let newest = candles.indices.last {
                let d = (animate ? animator.displayed[newest] : nil) ?? SIMD4(candles[newest].open, candles[newest].high, candles[newest].low, candles[newest].close)
                lastValue = d.w
                lastIsUp = d.w >= d.x
            } else if line.count >= 2 {
                lastValue = line[line.count - 1]
                lastIsUp = line[line.count - 1] >= line[line.count - 2]
            }
        }

        // What custom effects know about the newest price: the drawn values, so an effect moves with the easing candle.
        var price: ChartShaderPrice?
        if !state.shaders.isEmpty {
            if state.lineValues == nil, let i = candles.indices.last {
                let drawn = live && animate ? animator.displayed[i] : nil
                price = ChartShaderPrice(open: drawn?.x ?? candles[i].open, close: drawn?.w ?? candles[i].close,
                                         index: i, lo: lo, hi: hi, range: shownRange)
            } else if line.count >= 2 {
                price = ChartShaderPrice(open: line[line.count - 2], close: line[line.count - 1],
                                         index: line.count - 1, lo: lo, hi: hi, range: shownRange)
            }
        }

        // Volume histogram: enabled when both ChartStyle.volume and the "volume" effect allow it.
        let volumeEnabled = style.volume.enabled && effects.isEnabled("volume")
        let rawVolHeight = style.volume.heightFraction != VolumeStyle.defaultHeightFraction
            ? style.volume.heightFraction : effects.float("volume", "height")
        let volumeHeightFraction = min(max(rawVolHeight, 0.05), 0.5)
        let rawVolOpacity = style.volume.opacity != VolumeStyle.defaultOpacity
            ? style.volume.opacity : effects.float("volume", "opacity")
        let volumeOpacity = min(max(rawVolOpacity, 0), 1)
        let visibleCandleRange = first..<max(first, min(candles.count, last))
        let maxVolume = (volumeEnabled && volumeOpacity > 0.001 && !visibleCandleRange.isEmpty)
            ? (volumeRanges.query(visibleCandleRange.lowerBound, visibleCandleRange.upperBound)?.max ?? 0)
            : 0
        let volumeRange = (maxVolume > 0 && data.candles != nil && data.volume != nil) ? visibleCandleRange : 0..<0

        // The camera: x in samples relative to an integer origin (exact in float), y relative to the data base.
        let viewportSize = SIMD2(Float(size.width), Float(size.height))
        var uniforms = ChartUniforms(
            viewportSize: viewportSize,
            xLo: Float(lo - Double(first)),
            xHi: Float(hi - Double(first)),
            yLo: Float(shownRange.min - base),
            yHi: Float(shownRange.max - base),
            bodyFraction: style.bodyFraction,
            wickWidthPx: max(1, style.wickWidth * scale),
            xOrigin: Int32(first),
            liveIndex: live && showCandles ? Int32(candles.count - 1) : -1,
            livePulse: live ? effects.float("live", "pulse") : 0,
            livePhase: Float((Double(time) * Double(effects.float("live", "pulseSpeed"))).truncatingRemainder(dividingBy: 1) * 2 * .pi),
            upColor: style.up,
            downColor: style.down,
            volumeUpColor: style.volume.upColor ?? style.up,
            volumeDownColor: style.volume.downColor ?? style.down,
            volumeMax: Float(maxVolume),
            volumeHeightFraction: volumeHeightFraction,
            volumeOpacity: volumeOpacity)
        buffer.contents().copyMemory(from: &uniforms, byteCount: MemoryLayout<ChartUniforms>.size)
        var lineUniforms = LineUniforms(effects: effects, viewportSize: viewportSize, scale: scale, time: time)
        (buffer.contents() + Self.lineUniformsOffset).copyMemory(from: &lineUniforms, byteCount: MemoryLayout<LineUniforms>.size)

        // Gridlines come from the same tick computation as ChartView's axis labels; rebuilt only when their inputs change.
        let key = GridKey(lo: lo, hi: hi, min: shownRange.min, max: shownRange.max, size: viewportSize, scale: scale,
                          effects: effects, count: candles.count, firstTime: candles.first?.time, lastTime: candles.last?.time)
        if slotGridKey[slot] != key {
            if grid?.key != key {
                var lines: [GridLineInstance] = []
                if effects.isEnabled("grid"),
                   let axes = GridAxes.make(range: shownRange, candles: candles, lo: lo, hi: hi,
                                            size: CGSize(width: Double(size.width) / Double(scale), height: Double(size.height) / Double(scale))) {
                    lines = GridGeometry.lines(axes: axes, effects: effects, sizePx: viewportSize, scale: scale)
                }
                grid = (key, lines)
            }
            let lines = grid?.lines ?? []
            lines.withUnsafeBytes { raw in
                if let src = raw.baseAddress { (buffer.contents() + gridOffset).copyMemory(from: src, byteCount: raw.count) }
            }
            slotGridKey[slot] = key
            slotGridCount[slot] = lines.count
        }

        // Last-price line (one more instance after the grid lines) and the label's position.
        var hasPriceLine = false
        var labelState = ChartLiveState.Snapshot()
        if let value = lastValue, shownRange.max > shownRange.min, value >= shownRange.min, value <= shownRange.max {
            let fraction = (value - shownRange.min) / (shownRange.max - shownRange.min)
            let color = lastIsUp ? style.up : style.down
            if effects.bool("live", "priceLine") {
                let thickness = max(1, scale.rounded())
                let y = (Float(fraction) * viewportSize.y - thickness / 2).rounded()
                let a = color.w * effects.float("live", "lineOpacity")
                var instance = GridLineInstance(rect: SIMD4(0, y, viewportSize.x, y + thickness),
                                                color: SIMD4(color.x * a, color.y * a, color.z * a, a),
                                                dash: SIMD4(8 * scale, 5 * scale, 0, 0))
                (buffer.contents() + gridOffset + slotGridCount[slot] * MemoryLayout<GridLineInstance>.stride)
                    .copyMemory(from: &instance, byteCount: MemoryLayout<GridLineInstance>.stride)
                hasPriceLine = true
            }
            if effects.bool("live", "label") {
                let target = candles.last?.close ?? value
                let step = GridTicks.niceStep(span: shownRange.max - shownRange.min, targetCount: min(max(Int(Double(size.height) / Double(scale) / 64), 2), 14))
                labelState = .init(isVisible: true, yFraction: fraction, price: state.lineValues == nil ? target : value, isUp: lastIsUp,
                                   fractionDigits: GridTicks.priceDigits(style: style, candle: state.lineValues == nil ? candles.last : nil,
                                                                         axisDigits: Int(-floor(log10(step) + 1e-9))))
            }
        }
        labelState.axisMin = shownRange.min
        labelState.axisMax = shownRange.max
        state.liveState?.set(labelState)

        prepareHeatmap(state, slot: slot, animate: animate, camera: .init(lo: lo, hi: hi, candles: visibleCandleRange, minPrice: shownRange.min,
                                                        maxPrice: shownRange.max, base: base, size: viewportSize))

        return Frame(buffer: buffer, candleBuffer: data.candles, lineBuffer: data.line, volumeBuffer: data.volume,
                     candleRange: candleRange, lineRange: lineRange, volumeRange: volumeRange,
                     gridCount: slotGridCount[slot], gridOffset: gridOffset, hasPriceLine: hasPriceLine,
                     drawFill: lineUniforms.fillTopAlpha > 0.001, price: price)
    }

    /// Creates the heatmap layer when the effect is on, and drops it once the GPU is done after it was switched off.
    private func prepareHeatmap(_ state: RenderInputs, slot: Int, animate: Bool, camera: HeatmapLayer.Camera) {
        guard let history = state.orderBook, state.effects.isEnabled("heatmap"), let device else {
            if let layer = heatmap, layer.retire(frame: frameNumber) { heatmap = nil }
            return
        }
        // On screen the chart goes on without the heatmap for the few frames its first pipeline takes.
        guard let pipeline = heatmapPipeline?.get(wait: !animate) else { return }
        if heatmap == nil {
            heatmap = HeatmapLayer(device: device) { [unowned self] in swapResidency(old: $0, new: $1) }
            heatmapDirty = 0
        }
        heatmap?.prepare(history: history, candles: candles, candlesDirtyFrom: heatmapDirty, camera: camera,
                         motion: motion, pipeline: pipeline, effects: state.effects, slot: slot, frame: frameNumber)
        heatmapDirty = Int.max
    }

    // For tests: whether the renderer holds no heatmap memory, and how many draws the last frame used.
    var heatmapIsIdle: Bool { heatmap == nil }
    var heatmapDrawCount: Int { heatmap?.draws.count ?? 0 }

    /// Records the frame's draws through API-neutral closures, shared by the Metal 4 and simulator paths.
    /// draw takes (primitive, vertexStart, vertexCount, instanceCount, baseInstance).
    private func encodeDraws(_ frame: Frame?, pipelines: Pipelines,
                             drawsLineLayer: Bool = true,
                             setPipeline: (any MTLRenderPipelineState) -> Void,
                             draw: (MTLPrimitiveType, Int, Int, Int, Int) -> Void) {
        guard let frame else { return }
        if frame.gridCount > 0 {
            setPipeline(pipelines.grid)
            draw(.triangle, 0, 6, frame.gridCount, 0)
        }
        let points = frame.lineRange
        let hasLine = points.count >= 2
        if hasLine && frame.drawFill {
            setPipeline(pipelines.fill)
            draw(.triangleStrip, points.lowerBound * 2, points.count * 2, 1, 0)
        }
        if !frame.volumeRange.isEmpty {
            setPipeline(pipelines.volume)
            draw(.triangle, 0, 6, frame.volumeRange.count, frame.volumeRange.lowerBound)
        }
        if !frame.candleRange.isEmpty {
            setPipeline(pipelines.candle)
            draw(.triangle, 0, 12, frame.candleRange.count, frame.candleRange.lowerBound)
        }
        if frame.hasPriceLine {
            setPipeline(pipelines.grid)
            draw(.triangle, 0, 6, 1, frame.gridCount)
        }
        if hasLine {
            // On the simulator the line layer was already rendered in its own pass.
            if drawsLineLayer {
                setPipeline(pipelines.line)
                draw(.triangle, 0, 6, points.count - 1, points.lowerBound)
            }
            setPipeline(pipelines.composite)
            draw(.triangle, 0, 3, 1, 0)
        }
    }

    /// Must be called with renderLock held.
    private func render(to texture: any MTLTexture, state: RenderInputs, scale: Float, time: Float,
                        drawable: (any CAMetalDrawable)?, animated: Bool, timing: inout Timing, presentHook: (() -> Void)?) -> Bool {
        guard let queue, let pipelines, let frameEvent,
              let layer = layer(width: texture.width, height: texture.height) else { return false }
        let recorder = ChartPerfMonitor.recorder
        let perfOn = drawable != nil && recorder.isEnabled
        let signposter = ChartPerfMonitor.signposter

        // Don't overwrite a slot's buffers or allocator while the GPU may still use them. Off the main
        // thread this simply waits; the GPU is normally far ahead, so it rarely does.
        if frameNumber >= UInt64(Self.framesInFlight) {
            let needed = frameNumber - UInt64(Self.framesInFlight) + 1
            if frameEvent.signaledValue < needed, !frameEvent.wait(untilSignaledValue: needed, timeoutMS: 100) {
                return false
            }
        }
        let slot = Int(frameNumber % UInt64(Self.framesInFlight))
        let size = CGSize(width: texture.width, height: texture.height)
        let tPrepare = CACurrentMediaTime()
        let prepareInterval = signposter.beginInterval("Prepare")
        let frame = prepareFrame(slot: slot, state: state, size: size, scale: scale, time: time, animate: animated)
        signposter.endInterval("Prepare", prepareInterval)
        let tEncode = CACurrentMediaTime()
        timing.prepare = tEncode - tPrepare
        timing.visible = frame?.candleRange.count ?? 0
        let encodeInterval = signposter.beginInterval("Encode")
        defer {
            signposter.endInterval("Encode", encodeInterval)
            timing.encode = CACurrentMediaTime() - tEncode
        }

        let bg = state.style.background
        let clear = MTLClearColor(red: bg.x, green: bg.y, blue: bg.z, alpha: bg.w)
        let viewport = MTLViewport(originX: 0, originY: 0, width: size.width, height: size.height, znear: 0, zfar: 1)
        let effectsPlan = planShaders(state: state, frame: frame, output: texture, scale: scale, time: time, slot: slot)

        #if targetEnvironment(simulator)
        guard let commandBuffer = queue.makeCommandBuffer() else { return false }
        let hasLine = frame.map { $0.lineRange.count >= 2 } ?? false

        // Pass 1 (only when a line series is visible): line + glow into the stored layer texture.
        if hasLine, let frame {
            let layerPass = MTLRenderPassDescriptor()
            layerPass.colorAttachments[0].texture = layer
            layerPass.colorAttachments[0].loadAction = .clear
            layerPass.colorAttachments[0].storeAction = .store
            layerPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: layerPass) {
                encoder.setViewport(viewport)
                encoder.setVertexBuffer(frame.buffer, offset: 0, index: 0)
                encoder.setVertexBuffer(frame.lineBuffer, offset: 0, index: 2)
                encoder.setVertexBuffer(frame.buffer, offset: Self.lineUniformsOffset, index: 3)
                encoder.setFragmentBuffer(frame.buffer, offset: Self.lineUniformsOffset, index: 3)
                encoder.setRenderPipelineState(pipelines.line)
                let points = frame.lineRange
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: points.count - 1, baseInstance: points.lowerBound)
                encoder.endEncoding()
            }
        }

        // Pass 2: grid, fill, volume, candles, price line on the drawable, then composite the line layer.
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = effectsPlan?.chartTarget ?? texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clear
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            if hasLine {
                encoder.setFragmentTexture(layer, index: 0)
            }
            encoder.setViewport(viewport)
            if let frame {
                encoder.setVertexBuffer(frame.buffer, offset: 0, index: 0)
                encoder.setVertexBuffer(frame.candleBuffer, offset: 0, index: 1)
                encoder.setVertexBuffer(frame.lineBuffer, offset: 0, index: 2)
                encoder.setVertexBuffer(frame.buffer, offset: Self.lineUniformsOffset, index: 3)
                encoder.setVertexBuffer(frame.buffer, offset: frame.gridOffset, index: 4)
                encoder.setVertexBuffer(frame.volumeBuffer, offset: 0, index: 5)
                encoder.setFragmentBuffer(frame.buffer, offset: Self.lineUniformsOffset, index: 3)
            }
            for d in frame == nil ? [] : heatmap?.draws ?? [] {
                encoder.setRenderPipelineState(d.pipeline)
                encoder.setVertexBuffer(d.uniforms, offset: 0, index: 8)
                encoder.setVertexBuffer(d.uniforms, offset: d.uniformsOffset, index: 9)
                encoder.setVertexBuffer(d.headers, offset: 0, index: 11)
                encoder.setVertexBuffer(d.times, offset: 0, index: 12)
                encoder.setFragmentBuffer(d.uniforms, offset: 0, index: 8)
                encoder.setFragmentBuffer(d.uniforms, offset: d.uniformsOffset, index: 9)
                encoder.setFragmentBuffer(d.headers, offset: d.cellsOffset, index: 10)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: d.instanceCount, baseInstance: d.baseInstance)
            }
            encodeDraws(frame, pipelines: pipelines, drawsLineLayer: false,
                        setPipeline: { encoder.setRenderPipelineState($0) },
                        draw: { encoder.drawPrimitives(type: $0, vertexStart: $1, vertexCount: $2, instanceCount: $3, baseInstance: $4) })
            encoder.endEncoding()
        }
        if let effectsPlan { shaderPasses?.encodeRemainingPasses(effectsPlan, commandBuffer: commandBuffer) }
        if let drawable {
            presentHook?()
            commandBuffer.present(drawable)
        }
        frameNumber += 1
        commandBuffer.encodeSignalEvent(frameEvent, value: frameNumber)
        if perfOn {
            commandBuffer.addCompletedHandler { cb in recorder.gpu(cb.gpuEndTime - cb.gpuStartTime) }
        }
        commandBuffer.commit()
        #else
        guard let commandBuffer, let argumentTable else { return false }
        let allocator = allocators[slot]
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)

        let pass = MTL4RenderPassDescriptor()
        pass.colorAttachments[0].texture = effectsPlan?.chartTarget ?? texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clear
        pass.colorAttachments[1].texture = layer
        pass.colorAttachments[1].loadAction = .clear
        pass.colorAttachments[1].storeAction = .dontCare
        pass.colorAttachments[1].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            // Metal 4 encoders need an explicit viewport; the default didn't match the drawable.
            encoder.setViewport(viewport)
            if let frame {
                let address = frame.buffer.gpuAddress
                argumentTable.setAddress(address, index: 0)
                argumentTable.setAddress(frame.candleBuffer?.gpuAddress ?? address, index: 1)
                argumentTable.setAddress(frame.lineBuffer?.gpuAddress ?? address, index: 2)
                argumentTable.setAddress(address + UInt64(Self.lineUniformsOffset), index: 3)
                argumentTable.setAddress(address + UInt64(frame.gridOffset), index: 4)
                argumentTable.setAddress(frame.volumeBuffer?.gpuAddress ?? address, index: 5)
                encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
            }
            for d in frame == nil ? [] : heatmap?.draws ?? [] {
                encoder.setRenderPipelineState(d.pipeline)
                argumentTable.setAddress(d.uniforms.gpuAddress, index: 8)
                argumentTable.setAddress(d.uniforms.gpuAddress + UInt64(d.uniformsOffset), index: 9)
                argumentTable.setAddress(d.headers.gpuAddress + UInt64(d.cellsOffset), index: 10)
                argumentTable.setAddress(d.headers.gpuAddress, index: 11)
                argumentTable.setAddress(d.times.gpuAddress, index: 12)
                encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: d.instanceCount, baseInstance: d.baseInstance)
            }
            encodeDraws(frame, pipelines: pipelines,
                        setPipeline: { encoder.setRenderPipelineState($0) },
                        draw: { encoder.drawPrimitives(primitiveType: $0, vertexStart: $1, vertexCount: $2, instanceCount: $3, baseInstance: $4) })
            if let effectsPlan { shaderPasses?.finishChartPass(effectsPlan, encoder: encoder) }
            encoder.endEncoding()
        }
        if let effectsPlan { shaderPasses?.encodeRemainingPasses(effectsPlan, commandBuffer: commandBuffer, lineLayer: layer) }
        commandBuffer.endCommandBuffer()

        if let drawable { queue.waitForDrawable(drawable) }
        if perfOn || offscreenGPUTime != nil {
            let options = MTL4CommitOptions()
            let probe = offscreenGPUTime
            options.addFeedbackHandler { feedback in
                if perfOn { recorder.gpu(feedback.gpuEndTime - feedback.gpuStartTime) }
                probe?(feedback.gpuEndTime - feedback.gpuStartTime)
            }
            queue.commit([commandBuffer], options: options)
        } else {
            queue.commit([commandBuffer])
        }
        if let drawable {
            queue.signalDrawable(drawable)
            presentHook?()
            drawable.present()
        }
        frameNumber += 1
        queue.signalEvent(frameEvent, value: frameNumber)
        #endif
        if frame != nil {
            notifyFirstFrameIfNeeded()
        }
        return true
    }

    /// The custom effects to draw in this frame, or nil. Charts without any skip all of it.
    private func planShaders(state: RenderInputs, frame: Frame?, output: any MTLTexture, scale: Float, time: Float, slot: Int) -> ChartShaderPasses.Plan? {
        guard !state.shaders.isEmpty || shaderPasses != nil, let device, let queue, let frameEvent else { return nil }
        if shaderPasses == nil {
            #if targetEnvironment(simulator)
            _ = queue
            shaderPasses = ChartShaderPasses(device: device, slots: Self.framesInFlight)
            #else
            shaderPasses = ChartShaderPasses(device: device, slots: Self.framesInFlight, addResidencySet: { queue.addResidencySet($0) })
            #endif
        }
        let input = ChartShaderInput(size: SIMD2(Float(output.width), Float(output.height)), scale: scale, time: time,
                                     background: SIMD4<Float>(state.style.background), price: frame?.price)
        return shaderPasses?.plan(shaders: state.shaders, version: state.shaderVersion, effects: state.effects, input: input,
                                  output: output, slot: slot, frame: frameNumber + 1, completed: frameEvent.signaledValue)
    }

    private func notifyFirstFrameIfNeeded() {
        let callback: (@MainActor @Sendable () -> Void)? = inputs.withLock { state in
            guard !state.didReportFirstFrame else { return nil }
            state.didReportFirstFrame = true
            let cb = state.onFirstFramePresented
            state.onFirstFramePresented = nil
            return cb
        }
        guard let callback else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                callback()
            }
        }
    }
}
