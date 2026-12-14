import CoreGraphics
import Metal
import MetalKit
import QuartzCore
import simd

struct ChartUniforms {
    var viewportSize: SIMD2<Float>
    var xLo: Float
    var xHi: Float
    var yLo: Float
    var yHi: Float
    var bodyFraction: Float
    var wickWidthPx: Float
    var upColor: SIMD4<Float>
    var downColor: SIMD4<Float>
}

struct CandleInstance {
    var index: Float
    var open: Float
    var high: Float
    var low: Float
    var close: Float
}

/// Draws candlesticks with the Metal 4 command model
/// (MTL4CommandQueue, command allocators, argument tables, residency sets).
/// Drives an MTKView, or renders offscreen with `snapshot(width:height:)`.
@MainActor
public final class CandleRenderer: NSObject, MTKViewDelegate {
    public var candles: [ChartCandle] = []
    public var viewport = ChartViewport()
    public var style = ChartStyle()
    /// Set when setup failed (for example on a GPU without Metal 4).
    public private(set) var setupError: String?

    public static let pixelFormat = MTLPixelFormat.bgra8Unorm
    private static let framesInFlight = 3
    private static let uniformsStride = 256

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
    private var pipeline: (any MTLRenderPipelineState)?
    private var frameEvent: (any MTLSharedEvent)?
    private var frameBuffers: [(any MTLBuffer)?] = Array(repeating: nil, count: 3)
    private var frameNumber: UInt64 = 0

    public override init() {
        super.init()
        setUp()
    }

    public var isReady: Bool { pipeline != nil }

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
            let pipelineDescriptor = MTLRenderPipelineDescriptor()
            pipelineDescriptor.label = "candles"
            pipelineDescriptor.vertexFunction = library.makeFunction(name: "candle_vertex")
            pipelineDescriptor.fragmentFunction = library.makeFunction(name: "candle_fragment")
            pipelineDescriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
            self.queue = queue
            #else
            guard let queue = device.makeMTL4CommandQueue(),
                  let commandBuffer = device.makeCommandBuffer() else {
                throw RendererError.setup("Metal 4 command queue unavailable")
            }
            allocators = (0..<Self.framesInFlight).compactMap { _ in device.makeCommandAllocator() }
            guard allocators.count == Self.framesInFlight else { throw RendererError.setup("command allocators") }

            let tableDescriptor = MTL4ArgumentTableDescriptor()
            tableDescriptor.maxBufferBindCount = 2
            argumentTable = try device.makeArgumentTable(descriptor: tableDescriptor)

            let residencySet = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
            queue.addResidencySet(residencySet)
            self.residencySet = residencySet

            let compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
            let vertexFunction = MTL4LibraryFunctionDescriptor()
            vertexFunction.library = library
            vertexFunction.name = "candle_vertex"
            let fragmentFunction = MTL4LibraryFunctionDescriptor()
            fragmentFunction.library = library
            fragmentFunction.name = "candle_fragment"
            let pipelineDescriptor = MTL4RenderPipelineDescriptor()
            pipelineDescriptor.label = "candles"
            pipelineDescriptor.vertexFunctionDescriptor = vertexFunction
            pipelineDescriptor.fragmentFunctionDescriptor = fragmentFunction
            pipelineDescriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
            pipeline = try compiler.makeRenderPipelineState(descriptor: pipelineDescriptor)

            self.queue = queue
            self.commandBuffer = commandBuffer
            #endif
        } catch {
            setupError = String(describing: error)
            print("DEChartEngine: renderer setup failed: \(error)")
        }
    }

    /// Makes this renderer the view's delegate and configures the view to match.
    public func attach(to view: MTKView) {
        view.device = device
        view.colorPixelFormat = Self.pixelFormat
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 60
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
        render(to: drawable.texture, size: size, scale: scale, drawable: drawable)
    }

    // MARK: Offscreen

    /// Renders the current candles and viewport offscreen and returns the image. Blocks until the GPU finishes.
    public func snapshot(width: Int, height: Int, scale: Float = 2) -> CGImage? {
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
        render(to: texture, size: CGSize(width: width, height: height), scale: scale, drawable: nil)
        guard frameEvent.wait(untilSignaledValue: frameNumber, timeoutMS: 5_000) else { return nil }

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

    /// Fills this frame's buffer with uniforms and the visible candles. Returns the buffer and instance count.
    private func prepareFrame(slot: Int, size: CGSize, scale: Float) -> ((any MTLBuffer)?, Int) {
        guard let device else { return (nil, 0) }
        let (lo, hi) = viewport.visibleRange(candleCount: candles.count)
        let first = max(0, Int(lo.rounded(.down)))
        let last = min(candles.count, Int(hi.rounded(.up)))
        let count = max(0, last - first)
        guard count > 0, let range = ChartViewport.priceRange(of: candles, lo: lo, hi: hi) else { return (nil, 0) }

        let needed = Self.uniformsStride + count * MemoryLayout<CandleInstance>.stride
        var buffer = frameBuffers[slot]
        if buffer == nil || buffer!.length < needed {
            buffer = device.makeBuffer(length: max(needed * 2, 4096), options: .storageModeShared)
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
        guard let buffer else { return (nil, 0) }

        // Prices are uploaded relative to the bottom of the range to keep float32 precision.
        let base = range.min
        var uniforms = ChartUniforms(
            viewportSize: SIMD2(Float(size.width), Float(size.height)),
            xLo: Float(lo - Double(first)),
            xHi: Float(hi - Double(first)),
            yLo: 0,
            yHi: Float(range.max - base),
            bodyFraction: style.bodyFraction,
            wickWidthPx: max(1, style.wickWidth * scale),
            upColor: style.up,
            downColor: style.down)
        buffer.contents().copyMemory(from: &uniforms, byteCount: MemoryLayout<ChartUniforms>.size)
        let instances = (buffer.contents() + Self.uniformsStride).bindMemory(to: CandleInstance.self, capacity: count)
        for i in 0..<count {
            let c = candles[first + i]
            instances[i] = CandleInstance(index: Float(i),
                                          open: Float(c.open - base), high: Float(c.high - base),
                                          low: Float(c.low - base), close: Float(c.close - base))
        }
        return (buffer, count)
    }

    private func render(to texture: any MTLTexture, size: CGSize, scale: Float, drawable: (any CAMetalDrawable)?) {
        guard let queue, let pipeline, let frameEvent else { return }

        // Don't overwrite a frame's buffer or allocator while the GPU may still use it.
        // Drop the frame rather than block the main thread when the GPU is behind.
        if frameNumber >= UInt64(Self.framesInFlight),
           frameEvent.signaledValue < frameNumber - UInt64(Self.framesInFlight) + 1 {
            return
        }
        let slot = Int(frameNumber % UInt64(Self.framesInFlight))
        let (buffer, instanceCount) = prepareFrame(slot: slot, size: size, scale: scale)
        let bg = style.background
        let clear = MTLClearColor(red: bg.x, green: bg.y, blue: bg.z, alpha: bg.w)

        #if targetEnvironment(simulator)
        guard let commandBuffer = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clear
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            if instanceCount > 0, let buffer {
                encoder.setRenderPipelineState(pipeline)
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.setVertexBuffer(buffer, offset: Self.uniformsStride, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 12, instanceCount: instanceCount)
            }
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

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            if instanceCount > 0, let buffer {
                encoder.setRenderPipelineState(pipeline)
                // Metal 4 encoders need an explicit viewport; the default didn't match the drawable.
                encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(texture.width), height: Double(texture.height), znear: 0, zfar: 1))
                argumentTable.setAddress(buffer.gpuAddress, index: 0)
                argumentTable.setAddress(buffer.gpuAddress + UInt64(Self.uniformsStride), index: 1)
                encoder.setArgumentTable(argumentTable, stages: .vertex)
                encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 12, instanceCount: instanceCount)
            }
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

enum RendererError: Error {
    case setup(String)
}
