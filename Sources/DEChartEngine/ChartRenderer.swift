import CoreGraphics
import Metal
import MetalKit
import QuartzCore
import simd

/// Draws a grid, candles, a line series with area fill, and line effects using the Metal 4 command model
/// (MTL4CommandQueue, command allocators, argument tables, residency sets).
/// Drives an MTKView, or renders offscreen with `snapshot(width:height:)`.
///
/// One render pass per frame: area fill and candles go to the drawable; the line and its glow go to
/// a memoryless layer attachment with max blending, which a final full-screen draw composites over
/// the frame by reading it from tile memory.
@MainActor
public final class ChartRenderer: NSObject, MTKViewDelegate {
    public var candles: [ChartCandle] = [] { didSet { resolveLine() } }
    /// Values for the line series, aligned with candle indices. `nil` uses the candle closes.
    public var lineValues: [Double]? { didSet { resolveLine() } }
    public var series: ChartSeries = .candles
    public var effects: ChartEffects = .standard
    public var viewport = ChartViewport()
    public var style = ChartStyle()
    /// Set when setup failed (for example on a GPU without Metal 4).
    public private(set) var setupError: String?

    public static let pixelFormat = MTLPixelFormat.bgra8Unorm
    static let layerFormat = MTLPixelFormat.rgba16Float
    private static let framesInFlight = 3
    private static let headerSize = 256
    private static let lineUniformsOffset = 128

    private struct Pipelines {
        var candle: any MTLRenderPipelineState
        var fill: any MTLRenderPipelineState
        var line: any MTLRenderPipelineState
        var composite: any MTLRenderPipelineState
        var grid: any MTLRenderPipelineState
    }

    private enum Blend { case off, over, max }

    private var device: (any MTLDevice)?
    #if targetEnvironment(simulator)
    // The iOS Simulator has no Metal 4 command model; it uses the classic queue so the app still runs there.
    private var queue: (any MTLCommandQueue)?
    #else
    private var queue: (any MTL4CommandQueue)?
    private var commandBuffer: (any MTL4CommandBuffer)?
    private var allocators: [any MTL4CommandAllocator] = []
    private var argumentTable: (any MTL4ArgumentTable)?
    private var residencySet: (any MTLResidencySet)?
    private var layerResidencyAdded = false
    #endif
    private var pipelines: Pipelines?
    private var frameEvent: (any MTLSharedEvent)?
    private var frameBuffers: [(any MTLBuffer)?] = Array(repeating: nil, count: 3)
    private var layerTexture: (any MTLTexture)?
    private var frameNumber: UInt64 = 0
    private var resolvedLine: [Double] = []
    private let startTime = CACurrentMediaTime()

    public override init() {
        super.init()
        setUp()
    }

    public var isReady: Bool { pipelines != nil }

    private func resolveLine() {
        resolvedLine = lineValues ?? candles.map(\.close)
    }

    // MARK: Setup

    private func setUp() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            setupError = "No Metal device"
            return
        }
        self.device = device
        do {
            frameEvent = device.makeSharedEvent()
            let library = try ShaderLibrary.make(device: device)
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
            tableDescriptor.maxBufferBindCount = 5
            argumentTable = try device.makeArgumentTable(descriptor: tableDescriptor)

            let residencySet = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
            queue.addResidencySet(residencySet)
            self.residencySet = residencySet
            self.queue = queue
            self.commandBuffer = commandBuffer
            #endif
            pipelines = try makePipelines(device: device, library: library)
        } catch {
            setupError = String(describing: error)
            print("DEChartEngine: renderer setup failed: \(error)")
        }
    }

    private func makePipelines(device: any MTLDevice, library: any MTLLibrary) throws -> Pipelines {
        #if targetEnvironment(simulator)
        func make(_ name: String, _ vertex: String, _ fragment: String, _ blend0: Blend, _ blend1: Blend) throws -> any MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.label = name
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            for (i, (format, blend)) in [(Self.pixelFormat, blend0), (Self.layerFormat, blend1)].enumerated() {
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
                }
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        #else
        let compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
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
                }
            }
            return try compiler.makeRenderPipelineState(descriptor: d)
        }
        #endif
        return Pipelines(
            candle: try make("candles", "candle_vertex", "candle_fragment", .over, .off),
            fill: try make("fill", "fill_vertex", "fill_fragment", .over, .off),
            line: try make("line", "line_vertex", "line_fragment", .off, .max),
            composite: try make("composite", "composite_vertex", "composite_fragment", .over, .off),
            grid: try make("grid", "grid_vertex", "grid_fragment", .over, .off))
    }

    /// Makes this renderer the view's delegate and configures the view to match.
    public func attach(to view: MTKView) {
        view.device = device
        view.colorPixelFormat = Self.pixelFormat
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 120
        view.delegate = self
    }

    // MARK: MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard isReady else { return }
        #if !targetEnvironment(simulator)
        if !layerResidencyAdded, let queue, let layer = view.layer as? CAMetalLayer {
            queue.addResidencySet(layer.residencySet)
            layerResidencyAdded = true
        }
        #endif
        let size = view.drawableSize
        guard size.width > 0, size.height > 0, let drawable = view.currentDrawable else { return }
        let scale = Float(size.width / max(view.bounds.width, 1))
        render(to: drawable.texture, scale: scale, time: Float(CACurrentMediaTime() - startTime), drawable: drawable)
    }

    // MARK: Offscreen

    /// Renders the current state offscreen and returns the image. Blocks until the GPU finishes.
    /// `time` drives animated effects such as the glow pulse.
    public func snapshot(width: Int, height: Int, scale: Float = 2, time: Float = 0) -> CGImage? {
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
        // Wait for any in-flight frames so the snapshot frame isn't dropped.
        _ = frameEvent.wait(untilSignaledValue: frameNumber, timeoutMS: 5_000)
        let target = frameNumber + 1
        render(to: texture, scale: scale, time: time, drawable: nil)
        guard frameNumber == target, frameEvent.wait(untilSignaledValue: target, timeoutMS: 10_000) else { return nil }

        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        texture.getBytes(&bytes, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: Frame

    private struct Frame {
        var buffer: any MTLBuffer
        var candleCount: Int
        var pointCount: Int
        var pointsOffset: Int
        var gridCount: Int
        var gridOffset: Int
        var drawFill: Bool
    }

    private func layer(width: Int, height: Int) -> (any MTLTexture)? {
        if let layerTexture, layerTexture.width == width, layerTexture.height == height { return layerTexture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.layerFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        #if targetEnvironment(simulator)
        descriptor.storageMode = .private
        #else
        descriptor.storageMode = .memoryless
        #endif
        layerTexture = device?.makeTexture(descriptor: descriptor)
        return layerTexture
    }

    /// Fills this frame's buffer with uniforms, visible candles and line points.
    private func prepareFrame(slot: Int, size: CGSize, scale: Float, time: Float) -> Frame? {
        guard let device else { return nil }
        let showCandles = series.contains(.candles) && !candles.isEmpty
        let showLine = series.contains(.line) && resolvedLine.count >= 2
        let count = max(candles.count, resolvedLine.count)
        let (lo, hi) = viewport.visibleRange(candleCount: count)
        let first = max(0, Int(lo.rounded(.down)))
        guard let range = ChartViewport.valueRange(candles: showCandles ? candles : [], line: showLine ? resolvedLine : nil, lo: lo, hi: hi) else { return nil }

        let candleRange = showCandles ? first..<max(first, min(candles.count, Int(hi.rounded(.up)))) : 0..<0
        // One extra point on each side so the line runs off the edges.
        let lineRange = showLine ? max(0, first - 1)..<max(max(0, first - 1), min(resolvedLine.count, Int(hi.rounded(.up)) + 1)) : 0..<0
        let pointsOffset = (Self.headerSize + candleRange.count * MemoryLayout<CandleInstance>.stride + 15) & ~15
        let gridOffset = (pointsOffset + lineRange.count * MemoryLayout<SIMD2<Float>>.stride + 15) & ~15
        let needed = gridOffset + GridGeometry.maxLines * MemoryLayout<GridLineInstance>.stride

        var buffer = frameBuffers[slot]
        if buffer == nil || buffer!.length < needed {
            buffer = device.makeBuffer(length: max(needed * 2, 16_384), options: .storageModeShared)
            buffer?.label = "chart frame \(slot)"
            #if !targetEnvironment(simulator)
            if let old = frameBuffers[slot] { residencySet?.removeAllocation(old) }
            if let buffer {
                residencySet?.addAllocation(buffer)
                residencySet?.commit()
            }
            #endif
            frameBuffers[slot] = buffer
        }
        guard let buffer else { return nil }

        // Values are uploaded relative to the bottom of the range to keep float32 precision.
        let base = range.min
        let viewportSize = SIMD2(Float(size.width), Float(size.height))
        var uniforms = ChartUniforms(
            viewportSize: viewportSize,
            xLo: Float(lo - Double(first)),
            xHi: Float(hi - Double(first)),
            yLo: 0,
            yHi: Float(range.max - base),
            bodyFraction: style.bodyFraction,
            wickWidthPx: max(1, style.wickWidth * scale),
            upColor: style.up,
            downColor: style.down)
        buffer.contents().copyMemory(from: &uniforms, byteCount: MemoryLayout<ChartUniforms>.size)
        var lineUniforms = LineUniforms(effects: effects, viewportSize: viewportSize, scale: scale, time: time)
        (buffer.contents() + Self.lineUniformsOffset).copyMemory(from: &lineUniforms, byteCount: MemoryLayout<LineUniforms>.size)

        let instances = (buffer.contents() + Self.headerSize).bindMemory(to: CandleInstance.self, capacity: max(candleRange.count, 1))
        for (n, i) in candleRange.enumerated() {
            let c = candles[i]
            instances[n] = CandleInstance(index: Float(i - first),
                                          open: Float(c.open - base), high: Float(c.high - base),
                                          low: Float(c.low - base), close: Float(c.close - base))
        }

        if !lineRange.isEmpty {
            let line = resolvedLine
            let points = LineGeometry.screenPoints(values: { line[$0] }, range: lineRange, baseIndex: first,
                                                   xLo: lo - Double(first), xHi: hi - Double(first),
                                                   yLo: range.min, yHi: range.max, size: viewportSize)
            points.withUnsafeBytes { (buffer.contents() + pointsOffset).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        }

        // Gridlines come from the same tick computation as ChartView's axis labels.
        var gridCount = 0
        if effects.isEnabled("grid"),
           let axes = GridAxes.make(range: range, candles: candles, lo: lo, hi: hi,
                                    size: CGSize(width: Double(size.width) / Double(scale), height: Double(size.height) / Double(scale))) {
            let lines = GridGeometry.lines(axes: axes, effects: effects, sizePx: viewportSize, scale: scale)
            gridCount = lines.count
            lines.withUnsafeBytes { raw in
                if let base = raw.baseAddress { (buffer.contents() + gridOffset).copyMemory(from: base, byteCount: raw.count) }
            }
        }

        return Frame(buffer: buffer, candleCount: candleRange.count, pointCount: lineRange.count, pointsOffset: pointsOffset,
                     gridCount: gridCount, gridOffset: gridOffset,
                     drawFill: lineUniforms.fillTopAlpha > 0.001)
    }

    /// Records the frame's draws through API-neutral closures, shared by the Metal 4 and simulator paths.
    private func encodeDraws(_ frame: Frame?, pipelines: Pipelines,
                             setPipeline: (any MTLRenderPipelineState) -> Void,
                             draw: (MTLPrimitiveType, Int, Int) -> Void) {
        guard let frame else { return }
        let hasLine = frame.pointCount >= 2
        if frame.gridCount > 0 {
            setPipeline(pipelines.grid)
            draw(.triangle, 6, frame.gridCount)
        }
        if hasLine && frame.drawFill {
            setPipeline(pipelines.fill)
            draw(.triangleStrip, frame.pointCount * 2, 1)
        }
        if frame.candleCount > 0 {
            setPipeline(pipelines.candle)
            draw(.triangle, 12, frame.candleCount)
        }
        if hasLine {
            setPipeline(pipelines.line)
            draw(.triangle, 6, frame.pointCount - 1)
            setPipeline(pipelines.composite)
            draw(.triangle, 3, 1)
        }
    }

    private func render(to texture: any MTLTexture, scale: Float, time: Float, drawable: (any CAMetalDrawable)?) {
        guard let queue, let pipelines, let frameEvent,
              let layer = layer(width: texture.width, height: texture.height) else { return }

        // Don't overwrite a frame's buffer or allocator while the GPU may still use it.
        // Drop the frame rather than block the main thread when the GPU is behind.
        if frameNumber >= UInt64(Self.framesInFlight),
           frameEvent.signaledValue < frameNumber - UInt64(Self.framesInFlight) + 1 {
            return
        }
        let slot = Int(frameNumber % UInt64(Self.framesInFlight))
        let size = CGSize(width: texture.width, height: texture.height)
        let frame = prepareFrame(slot: slot, size: size, scale: scale, time: time)
        let bg = style.background
        let clear = MTLClearColor(red: bg.x, green: bg.y, blue: bg.z, alpha: bg.w)
        let viewport = MTLViewport(originX: 0, originY: 0, width: size.width, height: size.height, znear: 0, zfar: 1)

        #if targetEnvironment(simulator)
        guard let commandBuffer = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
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
                encoder.setVertexBuffer(frame.buffer, offset: 0, index: 0)
                encoder.setVertexBuffer(frame.buffer, offset: Self.headerSize, index: 1)
                encoder.setVertexBuffer(frame.buffer, offset: frame.pointsOffset, index: 2)
                encoder.setVertexBuffer(frame.buffer, offset: Self.lineUniformsOffset, index: 3)
                encoder.setVertexBuffer(frame.buffer, offset: frame.gridOffset, index: 4)
                encoder.setFragmentBuffer(frame.buffer, offset: Self.lineUniformsOffset, index: 3)
            }
            encodeDraws(frame, pipelines: pipelines,
                        setPipeline: { encoder.setRenderPipelineState($0) },
                        draw: { encoder.drawPrimitives(type: $0, vertexStart: 0, vertexCount: $1, instanceCount: $2) })
            encoder.endEncoding()
        }
        if let drawable { commandBuffer.present(drawable) }
        frameNumber += 1
        commandBuffer.encodeSignalEvent(frameEvent, value: frameNumber)
        commandBuffer.commit()
        #else
        guard let commandBuffer, let argumentTable else { return }
        let allocator = allocators[slot]
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)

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
            // Metal 4 encoders need an explicit viewport; the default didn't match the drawable.
            encoder.setViewport(viewport)
            if let frame {
                let address = frame.buffer.gpuAddress
                argumentTable.setAddress(address, index: 0)
                argumentTable.setAddress(address + UInt64(Self.headerSize), index: 1)
                argumentTable.setAddress(address + UInt64(frame.pointsOffset), index: 2)
                argumentTable.setAddress(address + UInt64(Self.lineUniformsOffset), index: 3)
                argumentTable.setAddress(address + UInt64(frame.gridOffset), index: 4)
                encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
            }
            encodeDraws(frame, pipelines: pipelines,
                        setPipeline: { encoder.setRenderPipelineState($0) },
                        draw: { encoder.drawPrimitives(primitiveType: $0, vertexStart: 0, vertexCount: $1, instanceCount: $2) })
            encoder.endEncoding()
        }
        commandBuffer.endCommandBuffer()

        if let drawable { queue.waitForDrawable(drawable) }
        queue.commit([commandBuffer])
        if let drawable {
            queue.signalDrawable(drawable)
            drawable.present()
        }
        frameNumber += 1
        queue.signalEvent(frameEvent, value: frameNumber)
        #endif
    }
}

/// The renderer's 0.1 name.
@available(*, deprecated, renamed: "ChartRenderer")
public typealias CandleRenderer = ChartRenderer

enum RendererError: Error {
    case setup(String)
}
