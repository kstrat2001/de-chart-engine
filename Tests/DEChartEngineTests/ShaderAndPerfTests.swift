import CoreGraphics
import Foundation
import Metal
import Testing
@testable import DEChartEngine

@MainActor
@Suite(.serialized)
struct ShaderAndPerfTests {
    private static func makeCandles(count: Int, startPrice: Double = 100.0) -> [ChartCandle] {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        return (0..<count).map { i in
            let o = startPrice + sin(Double(i) * 0.1) * 5.0
            let c = o + (i.isMultiple(of: 2) ? 1.2 : -0.9)
            return ChartCandle(
                time: base.addingTimeInterval(Double(i) * 60),
                open: o,
                high: max(o, c) + 0.8,
                low: min(o, c) - 0.8,
                close: c,
                volume: 100.0 + Double(i % 25) * 10.0
            )
        }
    }

    // MARK: - #12 Precompiled Shaders & Binary Pipeline Archive

    @Test func coldThenWarmBinaryArchiveAndInMemoryCache() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dechart-archive-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        ShaderLibrary.clearInMemoryCache()

        // 1. Cold start: no in-memory cache, empty archive directory.
        let cold = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: tempDir)
        #expect(cold.isReady)
        let coldDiag = try #require(cold.shaderDiagnostics)
        #expect(!coldDiag.binaryArchiveHit)
        #expect(!coldDiag.inMemoryCacheHit)
        let archivePath = try #require(coldDiag.binaryArchivePath)
        #expect(FileManager.default.fileExists(atPath: archivePath))
        let attrs = try FileManager.default.attributesOfItem(atPath: archivePath)
        #expect((attrs[.size] as? NSNumber)?.intValue ?? 0 > 0)

        // 2. Warm disk archive (still cold in-memory shader library).
        let warmDisk = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: tempDir)
        #expect(warmDisk.isReady)
        let warmDiskDiag = try #require(warmDisk.shaderDiagnostics)
        #expect(warmDiskDiag.binaryArchiveHit || metalToolsSkipArchiveLookup)
        #expect(!warmDiskDiag.inMemoryCacheHit)

        // 3. Populate in-memory cache, then measure warm in-memory + warm disk archive.
        _ = ChartRenderer(useInMemoryShaderCache: true, pipelineCacheDirectory: tempDir)
        let warmMem = ChartRenderer(useInMemoryShaderCache: true, pipelineCacheDirectory: tempDir)
        #expect(warmMem.isReady)
        let warmMemDiag = try #require(warmMem.shaderDiagnostics)
        #expect(warmMemDiag.binaryArchiveHit || metalToolsSkipArchiveLookup)
        #expect(warmMemDiag.inMemoryCacheHit)

        // Verify pipelines from the binary archive render cleanly off-screen.
        warmDisk.candles = Self.makeCandles(count: 60)
        warmDisk.series = .candlesAndLine
        let image = warmDisk.snapshot(width: 320, height: 180)
        #expect(image != nil)

        print(String(
            format: "BENCHMARK_SHADER_INIT source=%@ cold(lib=%.2fms pipe=%.2fms total=%.2fms) warmDisk(lib=%.2fms pipe=%.2fms total=%.2fms) warmMem(lib=%.2fms pipe=%.2fms total=%.2fms)",
            coldDiag.source.rawValue,
            coldDiag.libraryLoadMs, coldDiag.pipelineLoadMs, coldDiag.totalInitMs,
            warmDiskDiag.libraryLoadMs, warmDiskDiag.pipelineLoadMs, warmDiskDiag.totalInitMs,
            warmMemDiag.libraryLoadMs, warmMemDiag.pipelineLoadMs, warmMemDiag.totalInitMs
        ))
    }

    @Test func corruptBinaryArchiveRecoversGracefully() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dechart-corrupt-archive-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // First run to learn the exact archive path, then overwrite it with garbage.
        let first = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: tempDir)
        let archivePath = try #require(first.shaderDiagnostics?.binaryArchivePath)
        try Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01]).write(to: URL(fileURLWithPath: archivePath))

        let recovered = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: tempDir)
        #expect(recovered.isReady)
        let diag = try #require(recovered.shaderDiagnostics)
        #expect(!diag.binaryArchiveHit)
        recovered.candles = Self.makeCandles(count: 30)
        #expect(recovered.snapshot(width: 200, height: 120) != nil)

        // Subsequent init should now hit the repaired archive.
        let repaired = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: tempDir)
        #expect(repaired.shaderDiagnostics?.binaryArchiveHit == true || metalToolsSkipArchiveLookup)
    }

    @Test func invalidExplicitMetallibFallsBackToRuntimeSource() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dechart-bad-metallib-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bogusMetallib = tempDir.appendingPathComponent("bogus.metallib")
        try Data("not a valid metallib".utf8).write(to: bogusMetallib)

        let renderer = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: nil, metallibURL: bogusMetallib)
        #expect(renderer.isReady)
        #expect(renderer.shaderDiagnostics?.source == .runtimeSource)
        renderer.candles = Self.makeCandles(count: 20)
        #expect(renderer.snapshot(width: 160, height: 100) != nil)
    }

    @Test func pipelineArchiveKeyVariesByFingerprintAndPixelFormat() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let dir = URL(fileURLWithPath: "/tmp/dechart-key-test")
        let a = ShaderLibrary.pipelineArchiveURL(directory: dir, fingerprint: "aaa", device: device, pixelFormat: .bgra8Unorm, layerFormat: .rgba16Float)
        let b = ShaderLibrary.pipelineArchiveURL(directory: dir, fingerprint: "bbb", device: device, pixelFormat: .bgra8Unorm, layerFormat: .rgba16Float)
        let c = ShaderLibrary.pipelineArchiveURL(directory: dir, fingerprint: "aaa", device: device, pixelFormat: .rgba16Float, layerFormat: .rgba16Float)
        #expect(a != b)
        #expect(a != c)
    }

    // MARK: - #5 Zero-Copy ChartCandleBuffer & Incremental Sync

    @Test func candleBufferIncrementalSyncCopiesOnlyChangedTail() throws {
        let initial = Self.makeCandles(count: 5_000)
        let buffer = ChartCandleBuffer(candles: initial, maxCandles: 5_000)
        var consumer: [ChartCandle] = []

        // Initial full sync.
        let firstSync = try #require(buffer.sync(since: nil, into: &consumer))
        #expect(firstSync.dirtyFrom == 0)
        #expect(consumer.count == 5_000)

        // No-op when already at current version.
        #expect(buffer.sync(since: firstSync.version, into: &consumer) == nil)

        // Update only the last candle (live trade tick).
        var updatedLast = initial[4_999]
        updatedLast.close += 3.5
        updatedLast.high = max(updatedLast.high, updatedLast.close)
        buffer.merge(updatedLast)

        let tickSync = try #require(buffer.sync(since: firstSync.version, into: &consumer))
        #expect(tickSync.dirtyFrom == 4_999)
        #expect(consumer.count == 5_000)
        #expect(consumer[4_999] == updatedLast)

        // Append a 5,001st candle: cap keeps 5,000 and marks dirtyFrom == 0.
        let nextCandle = ChartCandle(
            time: updatedLast.time.addingTimeInterval(60),
            open: updatedLast.close, high: updatedLast.close + 1, low: updatedLast.close - 1, close: updatedLast.close + 0.5, volume: 50
        )
        buffer.merge(nextCandle)
        let capSync = try #require(buffer.sync(since: tickSync.version, into: &consumer))
        #expect(capSync.dirtyFrom == 0)
        #expect(consumer.count == 5_000)
        #expect(consumer.last == nextCandle)
        #expect(consumer.first == initial[1])

        // Lagging reader (>64 edits behind) falls back cleanly to full sync.
        var laggingVersion = capSync.version
        for step in 1...80 {
            var c = nextCandle
            c.close += Double(step) * 0.01
            buffer.merge(c)
        }
        var laggingConsumer = consumer
        let fallback = try #require(buffer.sync(since: laggingVersion, into: &laggingConsumer))
        #expect(fallback.dirtyFrom == 0)
        #expect(laggingConsumer.count == 5_000)
        #expect(laggingConsumer.last == buffer.last)
        laggingVersion = fallback.version
        #expect(buffer.sync(since: laggingVersion, into: &laggingConsumer) == nil)
    }

    @Test func rendererWithCandleBufferMatchesValueArrayRender() throws {
        var candles = Self.makeCandles(count: 120)
        let buffer = ChartCandleBuffer(candles: candles)

        let arrayRenderer = ChartRenderer()
        arrayRenderer.series = .candlesAndLine
        arrayRenderer.candles = candles
        _ = arrayRenderer.snapshot(width: 320, height: 180)

        let bufferRenderer = ChartRenderer()
        bufferRenderer.series = .candlesAndLine
        bufferRenderer.candleBuffer = buffer
        _ = bufferRenderer.snapshot(width: 320, height: 180)

        // Mutate only the last candle in both.
        candles[candles.count - 1].close += 4.25
        candles[candles.count - 1].high = max(candles[candles.count - 1].high, candles[candles.count - 1].close)
        candles[candles.count - 1].volume *= 2.0
        arrayRenderer.candles = candles
        buffer.merge(candles[candles.count - 1])
        bufferRenderer.notifyCandleBufferChanged()

        let imgA = try #require(arrayRenderer.snapshot(width: 320, height: 180))
        let imgB = try #require(bufferRenderer.snapshot(width: 320, height: 180))
        let dataA = try #require(imgA.dataProvider?.data) as Data
        let dataB = try #require(imgB.dataProvider?.data) as Data
        #expect(dataA == dataB)
    }

    // MARK: - #4 Idle Overlay Main-Thread Cost & Suppression

    @Test func liveStateSuppressesIdenticalAndSubPixelJitter() async {
        let state = ChartLiveState()
        var callbackCount = 0
        let token = state.addObserver { callbackCount += 1 }
        defer { state.removeObserver(token) }

        let base = ChartLiveState.Snapshot(
            isVisible: true, yFraction: 0.5, price: 100.25, isUp: true,
            fractionDigits: 2, axisMin: 95.0, axisMax: 105.0
        )
        state.set(base)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(callbackCount == 1)
        state.resetMetrics()

        // 100 identical + 100 sub-pixel jitter calls should produce ZERO main-thread wakeups.
        for i in 0..<100 {
            state.set(base)
            var jitter = base
            jitter.yFraction += Double(i % 2 == 0 ? 1 : -1) * 1e-7
            jitter.axisMin = 95.0 + 1e-11
            jitter.axisMax = 105.0 - 1e-11
            state.set(jitter)
        }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(state.metrics.setCalls == 200)
        #expect(state.metrics.notificationsSent == 0)
        #expect(state.metrics.suppressedCalls == 200)
        #expect(callbackCount == 1)

        // A visible change must notify.
        var moved = base
        moved.yFraction = 0.55
        moved.price = 100.75
        state.set(moved)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(state.metrics.notificationsSent == 1)
        #expect(callbackCount == 2)
    }

    @Test func idleFramesProduceZeroMainThreadOverlayWakeups() async throws {
        let renderer = ChartRenderer()
        let liveState = ChartLiveState()
        var axisCallbacks = 0
        var priceCallbacks = 0
        let t1 = liveState.addObserver { axisCallbacks += 1 }
        let t2 = liveState.addObserver { priceCallbacks += 1 }
        defer {
            liveState.removeObserver(t1)
            liveState.removeObserver(t2)
        }

        var candles = Self.makeCandles(count: 150)
        let buffer = ChartCandleBuffer(candles: candles)
        renderer.candleBuffer = buffer
        renderer.liveState = liveState
        renderer.effects = ChartPreset.classic.effects

        // Initial frame settles the snapshot.
        _ = try #require(renderer.snapshot(width: 400, height: 240))
        try? await Task.sleep(for: .milliseconds(20))
        axisCallbacks = 0
        priceCallbacks = 0
        liveState.resetMetrics()

        // Render 120 idle frames off-screen: expect ZERO main-thread overlay wakeups.
        let idleFrames = 120
        for f in 0..<idleFrames {
            _ = try #require(renderer.snapshot(width: 400, height: 240, time: Float(f) / 120.0))
        }
        try? await Task.sleep(for: .milliseconds(30))
        let idleMetrics = liveState.metrics
        #expect(idleMetrics.setCalls == idleFrames)
        #expect(idleMetrics.notificationsSent == 0)
        #expect(idleMetrics.suppressedCalls == idleFrames)
        #expect(axisCallbacks == 0)
        #expect(priceCallbacks == 0)

        // Now drive 20 live price updates and verify overlays wake up.
        liveState.resetMetrics()
        for step in 1...20 {
            var last = candles[candles.count - 1]
            last.close += Double(step) * 0.25
            last.high = max(last.high, last.close)
            candles[candles.count - 1] = last
            buffer.merge(last)
            renderer.notifyCandleBufferChanged()
            _ = try #require(renderer.snapshot(width: 400, height: 240, time: Float(step) / 60.0))
            try? await Task.sleep(for: .milliseconds(2))
        }
        try? await Task.sleep(for: .milliseconds(30))
        let liveMetrics = liveState.metrics
        #expect(liveMetrics.setCalls == 20)
        #expect(liveMetrics.notificationsSent > 0)
        #expect(axisCallbacks > 0)
        #expect(priceCallbacks > 0)

        print("BENCHMARK_IDLE_OVERLAYS idleFrames=\(idleFrames) idleWakeups=\(idleMetrics.notificationsSent) idleSuppressed=\(idleMetrics.suppressedCalls) liveFrames=20 liveWakeups=\(liveMetrics.notificationsSent) axisCallbacks=\(axisCallbacks) priceCallbacks=\(priceCallbacks)")
    }

    @Test func switchingToEmptyCandleBufferClearsRenderedState() throws {
        let renderer = ChartRenderer()
        let populated = ChartCandleBuffer(candles: Self.makeCandles(count: 60))
        let empty = ChartCandleBuffer()

        renderer.candleBuffer = populated
        let filledImg = try #require(renderer.snapshot(width: 200, height: 120))
        let filledData = try #require(filledImg.dataProvider?.data) as Data

        renderer.candleBuffer = empty
        let clearedImg = try #require(renderer.snapshot(width: 200, height: 120))
        let clearedData = try #require(clearedImg.dataProvider?.data) as Data

        let baselineEmpty = ChartRenderer()
        let baselineImg = try #require(baselineEmpty.snapshot(width: 200, height: 120))
        let baselineData = try #require(baselineImg.dataProvider?.data) as Data

        #expect(filledData != clearedData)
        #expect(clearedData == baselineData)
    }

    @Test func clearingCustomLineValuesRebuildsLineFromCandleCloses() throws {
        let candles = Self.makeCandles(count: 60, startPrice: 100.0)
        let flatCustomLine = Array(repeating: 100.0, count: 60)

        let renderer = ChartRenderer()
        renderer.series = .line
        renderer.candles = candles
        renderer.lineValues = flatCustomLine
        let customImg = try #require(renderer.snapshot(width: 240, height: 140))
        let customData = try #require(customImg.dataProvider?.data) as Data

        // Clearing lineValues without changing candles must restore candle closes.
        renderer.lineValues = nil
        let restoredImg = try #require(renderer.snapshot(width: 240, height: 140))
        let restoredData = try #require(restoredImg.dataProvider?.data) as Data

        let reference = ChartRenderer()
        reference.series = .line
        reference.candles = candles
        let refImg = try #require(reference.snapshot(width: 240, height: 140))
        let refData = try #require(refImg.dataProvider?.data) as Data

        #expect(customData != restoredData)
        #expect(restoredData == refData)
    }

    @Test func liveStateNonFiniteAxisValuesDoNotSpamObservers() {
        var a = ChartLiveState.Snapshot(isVisible: true, yFraction: 0.5, price: 100, isUp: true, fractionDigits: 2, axisMin: .nan, axisMax: .nan)
        let b = ChartLiveState.Snapshot(isVisible: true, yFraction: 0.5, price: 100, isUp: true, fractionDigits: 2, axisMin: .nan, axisMax: .nan)
        #expect(a.isEffectivelyEqual(to: b))
        a.axisMin = 90
        a.axisMax = 110
        #expect(!a.isEffectivelyEqual(to: b))
    }
}

/// True when this process runs under Metal developer tools that cannot use the MTL4 pipeline
/// archive lookup (Xcode GPU frame capture, or shader validation without API validation).
private var metalToolsSkipArchiveLookup: Bool {
    let env = ProcessInfo.processInfo.environment
    if env["METAL_CAPTURE_ENABLED"] == "1" { return true }
    return env["MTL_SHADER_VALIDATION"] == "1" && env["METAL_DEVICE_WRAPPER_TYPE"] != "1"
}

extension ShaderAndPerfTests {
    /// Regression for macOS launch crashes under Xcode's Metal developer tools: loading a cached
    /// pipeline archive and passing it as lookupArchives raised NSInvalidArgumentException inside
    /// the capture-wrapped or shader-validation-wrapped MTL4 compiler. A child process runs the
    /// warm-archive path under each tool combination.
    @Test(arguments: [
        ["METAL_CAPTURE_ENABLED": "1"],
        ["METAL_CAPTURE_ENABLED": "1", "METAL_DEVICE_WRAPPER_TYPE": "1"],
        ["METAL_CAPTURE_ENABLED": "1", "METAL_DEVICE_WRAPPER_TYPE": "1", "MTL_DEBUG_LAYER": "1"],
        ["MTL_SHADER_VALIDATION": "1"],
        ["METAL_CAPTURE_ENABLED": "1", "MTL_SHADER_VALIDATION": "1"],
    ])
    func warmPipelineArchiveDoesNotCrashUnderMetalDeveloperTools(tools: [String: String]) throws {
        let env = ProcessInfo.processInfo.environment
        let childFlag = "DECHART_METAL_TOOLS_CHILD"
        if env[childFlag] == "1" {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("dechart-tools-child-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let cold = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: tempDir)
            #expect(cold.isReady)
            let warm = ChartRenderer(useInMemoryShaderCache: false, pipelineCacheDirectory: tempDir)
            #expect(warm.isReady)
            warm.candles = Self.makeCandles(count: 30)
            #expect(warm.snapshot(width: 200, height: 120) != nil)
            // Also exercise the default on-disk cache directory path used by apps.
            #expect(ChartRenderer().isReady)
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        var args = Array(CommandLine.arguments.dropFirst())
        if let i = args.firstIndex(of: "--filter"), i + 1 < args.count {
            args[i + 1] = "warmPipelineArchiveDoesNotCrashUnderMetalDeveloperTools"
        } else {
            args += ["--filter", "warmPipelineArchiveDoesNotCrashUnderMetalDeveloperTools"]
        }
        process.arguments = args
        var childEnv = env
        childEnv[childFlag] = "1"
        for key in ["METAL_CAPTURE_ENABLED", "METAL_DEVICE_WRAPPER_TYPE", "MTL_DEBUG_LAYER", "MTL_SHADER_VALIDATION"] {
            childEnv.removeValue(forKey: key)
        }
        for (key, value) in tools { childEnv[key] = value }
        process.environment = childEnv
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
    }
}
