import Foundation
import Metal
import Testing
@testable import DEChartEngine

/// Charts without an order book must not pay for the heatmap's shaders, and charts with one must not miss it.
@MainActor @Suite struct HeatmapPipelineTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dechart-heatmap-\(UUID().uuidString)", isDirectory: true)
    }
    private func archives(_ directory: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".mtl4archive") }.count
    }
    private func set(_ r: ChartRenderer) {
        r.candles = HeatmapRenderTests.candles(20)
        r.effects = HeatmapRenderTests.effects()
        r.viewport = ChartViewport(visibleCount: 20, rightEdge: 20, manualPriceRange: 80...120)
    }
    private func history() -> OrderBookHistory {
        let h = OrderBookHistory(bucketSize: 1)
        for i in 0..<200 { h.append(makeBook(at: Double(i) * 6, levels: 15)) }
        return h
    }

    @Test func theFirstImageHasTheHeatmapAndOtherChartsNeverBuildIt() throws {
        let cache = directory()
        defer { try? FileManager.default.removeItem(at: cache) }
        let r = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: cache)
        set(r)
        #expect(try HeatmapRenderTests.draw(r).litColumns(row: 320).isEmpty)
        #expect(r.core.heatmapPipeline?.isIdle == true && archives(cache) == 1)
        r.orderBook = history()
        #expect(try HeatmapRenderTests.draw(r).litColumns(row: 320).count == 800)
        // Its archive is its own, so the chart's archive is the same with and without it.
        #expect(archives(cache) == 2)
        let again = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: cache)
        set(again)
        again.orderBook = history()
        #expect(try HeatmapRenderTests.draw(again).litColumns(row: 320).count == 800 && archives(cache) == 2)
    }

    /// On screen, frames go on without the heatmap until it is ready.
    @Test func framesDoNotWaitForIt() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let r = ChartRenderer()
        set(r)
        let gate = DispatchSemaphore(value: 0)
        r.core.heatmapPipeline = HeatmapPipeline {
            _ = gate.wait(timeout: .now() + 5)
            return HeatmapPipeline(device: device, cacheDirectory: nil, metallibURL: nil, useInMemoryCache: true).get(wait: true)
        }
        r.orderBook = history()
        let image = try PixelGrid(try #require(r.animatedSnapshot(width: 800, height: 400)))
        #expect(image.light(300, 200) > 0 && r.core.heatmapDrawCount == 0) // the candles are there
        gate.signal()
        #expect(try HeatmapRenderTests.draw(r).litColumns(row: 320).count == 800)
        _ = r.animatedSnapshot(width: 800, height: 400)
        #expect(r.core.heatmapDrawCount > 0)
    }

    /// The chart's library leaves the heatmap out, and the other way around. A precompiled library is one with everything.
    @Test func theShaderPartsAreCompiledApart() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let chart = Set(try ShaderLibrary.make(device: device, useInMemoryCache: false).library.functionNames)
        let heatmap = Set(try ShaderLibrary.make(device: device, part: .heatmap, useInMemoryCache: false).library.functionNames)
        #expect(heatmap == ["heatmap_vertex", "heatmap_fragment"])
        #expect(chart.isDisjoint(with: heatmap) && chart.union(heatmap) == ShaderLibrary.requiredFunctions)
        let url = try #require(Bundle.module.url(forResource: "Chart", withExtension: "metal", subdirectory: "Shaders"))
        let options = MTLCompileOptions()
        options.languageVersion = .version4_0 // as Scripts/compile-metallib.sh does, without the macros
        let whole = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: options)
        #expect(Set(whole.functionNames) == ShaderLibrary.requiredFunctions)
    }

    /// The Simulator takes constant buffers only at multiples of 256.
    @Test func uniformsAlignToTheirPlatform() {
        #expect(HeatmapLayer.aligned(80, to: 256) == 256 && HeatmapLayer.aligned(256, to: 256) == 256 && HeatmapLayer.aligned(48, to: 256) == 256)
        #expect(HeatmapLayer.aligned(80) == 80 && HeatmapLayer.aligned(48) == 48)
    }
}
