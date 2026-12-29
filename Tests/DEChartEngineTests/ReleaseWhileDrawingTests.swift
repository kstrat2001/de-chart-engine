import Foundation
import Metal
import QuartzCore
import Testing
@testable import DEChartEngine

#if !targetEnvironment(simulator) // no Metal 4 there; the classic path's command buffers retain what they use
/// Closing a chart releases its renderer while the last frames still run. Metal 4 command buffers retain nothing, so the
/// renderer hands what those frames use to their event. A gate holds the GPU back, so no test depends on how fast it is.
/// Part of the shader tests, which run one at a time, because both clear the cache of compiled shaders.
extension ChartShaderTests {
@MainActor @Suite(.serialized) struct ReleaseWhileDrawingTests {
    private final class Ref {
        let name: String
        weak var object: AnyObject?
        init(_ name: String, _ object: Any) { self.name = name; self.object = object as AnyObject }
    }

    private static func member(_ name: String, of object: Any) throws -> Any {
        let value = try #require(Mirror(reflecting: object).children.first { $0.label == name }?.value, "\(name)")
        return Mirror(reflecting: value).displayStyle == .optional ? try #require(Mirror(reflecting: value).children.first?.value) : value
    }

    /// Every pipeline and Metal 4 object of a core that a frame uses.
    private static func resources(of core: Any) throws -> [Ref] {
        var refs = try Mirror(reflecting: member("pipelines", of: core)).children.map { Ref($0.label ?? "", $0.value) }
        for name in ["queue", "commandBuffer", "residencySet", "layerTexture"] { refs.append(Ref(name, try member(name, of: core))) }
        refs += try Mirror(reflecting: member("allocators", of: core)).children.map { Ref("allocator", $0.value) }
        return refs
    }

    private typealias Made = (core: any DisplayLinkFrameSource, configure: (CAMetalLayer) -> Void, extra: [(String, Any)])

    /// Draws three frames, the first and the last behind closed gates, releases the renderer, and looks at what is left
    /// as the gates open. Holds nothing of the renderer itself, not even its event.
    private func check(_ make: () async throws -> Made) async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let gate = try #require(device.makeSharedEvent())
        defer { gate.signaledValue = 2 }
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 64, height: 32)
        var refs: [Ref] = []
        weak var released: AnyObject?
        weak var frames: (any MTLSharedEvent)?
        do {
            var made: Made? = try await make()
            try autoreleasepool {
                let core = made!.core
                made!.configure(layer)
                let queue = try #require(try Self.member("queue", of: core) as? any MTL4CommandQueue)
                for i in 0..<3 {
                    if i != 1 { queue.waitForEvent(gate, value: i == 0 ? 1 : 2) }
                    let drawable = try #require(layer.nextDrawable())
                    core.renderToDrawable(drawable, startedAt: Double(i) / 60, waitEnded: Double(i) / 60)
                }
                frames = try Self.member("frameEvent", of: core) as? any MTLSharedEvent
                refs = try Self.resources(of: core) + made!.extra.map(Ref.init)
                released = core
                ChartShaderCompiler.clearCache() // it would keep the custom effects alive by itself
                made = nil
            }
        }
        #expect(released == nil)
        #expect(frames?.signaledValue == 0) // releasing didn't wait for the GPU
        #expect(refs.filter { $0.object == nil }.map(\.name) == [])

        // Two frames done, the last still to come.
        gate.signaledValue = 1
        for _ in 0..<500 where frames?.signaledValue == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50)) // time for a handler that comes too early
        #expect(frames?.signaledValue == 2)
        #expect(refs.filter { $0.object == nil }.map(\.name) == [])

        // The event's handler and Metal's own cleanup run on their queues.
        gate.signaledValue = 2
        for _ in 0..<500 where refs.contains(where: { $0.object != nil }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(refs.filter { $0.object != nil }.map(\.name) == [])
        #expect(frames == nil)
    }

    @Test func aChartKeepsItsPipelinesAndEffects() async throws {
        try await check {
            let renderer = ChartRenderer(useInMemoryShaderCache: true, pipelineCacheDirectory: nil)
            renderer.candles = ChartRendererTests.candles
            renderer.series = .candlesAndLine
            renderer.shaders = [ChartShaderTests.invert, ChartShaderTests.shift]
            for status in await renderer.prepareShaders() { try #require(status.state == .ready) }
            let core = renderer.core
            let compiled = try #require(MTLCreateSystemDefaultDevice().flatMap { device in renderer.shaders.compactMap { ChartShaderCompiler.cached($0, device: device) } })
            try #require(compiled.count == 2)
            return (core, { core.configure(layer: $0) }, compiled.map { ($0.shader.id, $0.effect) })
        }
    }

    @Test func aChartKeepsItsHeatmap() async throws {
        try await check {
            let renderer = ChartRenderer(useInMemoryShaderCache: true, pipelineCacheDirectory: nil)
            renderer.candles = HeatmapRenderTests.candles(20)
            renderer.effects = HeatmapRenderTests.effects()
            let history = OrderBookHistory(bucketSize: 1)
            for i in 0..<200 { history.append(makeBook(at: Double(i) * 6)) }
            renderer.orderBook = history
            let core = renderer.core
            let pipeline = try #require(core.heatmapPipeline?.get(wait: true))
            // The cells outlive the history only if the frames drew them.
            return (core, { core.configure(layer: $0) }, [("heatmap", pipeline), ("cells", history.allSegments()[0].storage.buffer)])
        }
    }

    @Test func aDepthChartKeepsItsPipelines() async throws {
        try await check {
            let renderer = DepthChartRenderer(pipelineCacheDirectory: nil)
            renderer.book = DepthSample.book(bids: [(99, 12)], asks: [(101, 20)])
            let core = renderer.core
            return (core, { core.configure(layer: $0) }, [])
        }
    }
}
}
#endif
