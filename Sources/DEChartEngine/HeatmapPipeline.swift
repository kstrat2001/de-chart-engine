import Foundation
import Metal

/// The heatmap's render pipeline, built when a chart first draws one: charts without an order book start without it.
final class HeatmapPipeline: @unchecked Sendable {
    private enum State {
        case idle
        case building
        case done((any MTLRenderPipelineState)?)
    }

    private let device: any MTLDevice
    private let cacheDirectory: URL?
    private let metallibURL: URL?
    private let useInMemoryCache: Bool
    private let condition = NSCondition()
    private var state = State.idle

    init(device: any MTLDevice, cacheDirectory: URL?, metallibURL: URL?, useInMemoryCache: Bool) {
        self.device = device
        self.cacheDirectory = cacheDirectory
        self.metallibURL = metallibURL
        self.useInMemoryCache = useInMemoryCache
    }

    /// The pipeline, or nil while it is built in the background. `wait` returns it as soon as it is ready:
    /// for images, which get no second frame.
    func get(wait: Bool) -> (any MTLRenderPipelineState)? {
        condition.lock()
        defer { condition.unlock() }
        if case .idle = state {
            state = .building
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let pipeline = build()
                condition.lock()
                state = .done(pipeline)
                condition.broadcast()
                condition.unlock()
            }
        }
        while true {
            if case .done(let pipeline) = state { return pipeline }
            guard wait else { return nil }
            condition.wait()
        }
    }

    /// For tests: whether anything has asked for it.
    var isIdle: Bool { condition.withLock { if case .idle = state { true } else { false } } }

    private func build() -> (any MTLRenderPipelineState)? {
        do {
            let loaded = try ShaderLibrary.make(device: device, part: .heatmap, metallibURL: metallibURL, useInMemoryCache: useInMemoryCache)
            return try ChartRenderCore.makePipelines(
                [PipelineSpec("heatmap", "heatmap_vertex", "heatmap_fragment", .over, .off)],
                device: device, library: loaded.library, fingerprint: loaded.fingerprint + "|heatmap", cacheDirectory: cacheDirectory
            ).0.first
        } catch {
            print("DEChartEngine: heatmap setup failed: \(error)")
            return nil
        }
    }
}
