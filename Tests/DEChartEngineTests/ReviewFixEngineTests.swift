import CoreGraphics
import Foundation
import Metal
import QuartzCore
import Testing
@testable import DEChartEngine

@Suite struct ReviewFixEngineTests {
    @Test func uniformLayoutFitsTheHeader() {
        #expect(MemoryLayout<ChartUniforms>.size <= ChartRenderCore.lineUniformsOffset)
        #expect(ChartRenderCore.lineUniformsOffset + MemoryLayout<LineUniforms>.size <= ChartRenderCore.headerSize)
    }

    @Test func fpsIsZeroWhenIntervalsSumToZero() {
        #expect(PerfRecorder.fps(intervals: []) == 0)
        #expect(PerfRecorder.fps(intervals: [0, 0, 0]) == 0)
        #expect(abs(PerfRecorder.fps(intervals: [0.01, 0.01]) - 100) < 1e-9)
    }

    @Test func presetVersionMustBeAtLeastOne() throws {
        let json = String(decoding: try ChartPreset.classic.jsonData(), as: UTF8.self)
        for bad in [0, -1] {
            let changed = json.replacingOccurrences(of: #""version" : \#(ChartPreset.currentVersion)"#, with: #""version" : \#(bad)"#)
            #expect(changed != json)
            #expect(throws: ChartPreset.PresetError.unsupportedVersion(bad)) { try ChartPreset(jsonData: Data(changed.utf8)) }
        }
        _ = try ChartPreset(jsonData: ChartPreset.classic.jsonData())
    }

    @Test func customManifestsAreHonored() {
        let custom = EffectManifest(id: "sparkle", name: "Sparkle", summary: "Custom",
                                    parameters: [.float("amount", "Amount", default: 0.5, range: 0...1, help: "")])
        var effects = ChartEffects(states: [], manifests: EffectLibrary.builtIn + [custom])
        effects.set(.float(0.8), "sparkle", "amount")
        #expect(effects.float("sparkle", "amount") == 0.8)
        effects.setEnabled(false, "sparkle")
        #expect(!effects.isEnabled("sparkle"))
        let blended = ChartEffects.interpolate(effects, {
            var e = effects; e.set(.float(0.2), "sparkle", "amount"); return e
        }(), 0.5)
        #expect(abs(blended.float("sparkle", "amount") - 0.5) < 1e-5)
    }

    @Test func colorNaNFallsBackToDefault() {
        let p = EffectParameter.color("c", "C", default: [0.1, 0.2, 0.3, 1], help: "")
        #expect(p.sanitized(.color([Float.nan, 0, 0, 1])) == .color([0.1, 0.2, 0.3, 1]))
    }

    @Test func hugePricesWithTinyStepsDoNotTrap() {
        let axis = GridTicks.priceAxis(min: 1e30, max: 1e30 + 1e12, targetCount: 5)
        #expect(axis.ticks.count < 400)
    }

    @Test func timeTicksStayOnLocalBoundariesAcrossDST() throws {
        // US DST starts 2026-03-08 02:00 local. Span several days across it, hourly candles.
        let ny = TimeZone(identifier: "America/New_York")!
        let start = 1_772_000_000.0 + 6 * 86400 // before the change
        let data = (0..<(24 * 6)).map { i -> ChartCandle in
            ChartCandle(time: Date(timeIntervalSince1970: start + Double(i) * 3600), open: 1, high: 2, low: 0.5, close: 1.5)
        }
        let axis = try #require(GridTicks.timeAxis(candles: data, lo: 0, hi: Double(data.count), widthPoints: 1200, timeZone: ny))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = ny
        #expect(!axis.ticks.isEmpty)
        for tick in axis.ticks where axis.step >= 3600 && axis.step < 86400 {
            #expect(calendar.component(.minute, from: tick.date) == 0, "\(tick.date)")
        }
        let offsets = Set(axis.ticks.map { ny.secondsFromGMT(for: $0.date) })
        #expect(offsets.count == 2, "the span should cross the DST change")
    }

    @Test @MainActor func liveStateNotifiesOnlyOnChange() async throws {
        let state = ChartLiveState()
        let counter = Counter()
        let id = state.addObserver { counter.n += 1 }
        var s = ChartLiveState.Snapshot()
        s.price = 1
        state.set(s)
        state.set(s)
        try await Task.sleep(for: .milliseconds(50))
        #expect(counter.n == 1)
        s.price = 2
        state.set(s)
        try await Task.sleep(for: .milliseconds(50))
        #expect(counter.n == 2)
        state.removeObserver(id)
        #expect(state.observerCount == 0)
    }

    @Test @MainActor func displayLinkDriverStopsPromptlyAndReleases() async throws {
        let core = ChartRenderCore()
        let layer = CAMetalLayer()
        var driver: ChartDisplayLinkDriver? = ChartDisplayLinkDriver(core: core, layer: layer, maximumFPS: 60)
        weak var weakDriver = driver
        try await Task.sleep(for: .milliseconds(100))
        driver?.setMaximumFPS(30)
        let start = Date()
        driver?.stop()
        #expect(driver?.waitUntilFinished(timeout: 2) == true)
        #expect(Date().timeIntervalSince(start) < 1.5)
        driver = nil
        try await Task.sleep(for: .milliseconds(100))
        #expect(weakDriver == nil)
    }

    @Test @MainActor func replacingADriverOnTheSameLayerHandsOff() async throws {
        let core = ChartRenderCore()
        let layer = CAMetalLayer()
        let first = ChartDisplayLinkDriver(core: core, layer: layer, maximumFPS: 60)
        try await Task.sleep(for: .milliseconds(50))
        first.stop()
        let second = ChartDisplayLinkDriver(core: core, layer: layer, maximumFPS: 60)
        #expect(first.waitUntilFinished(timeout: 2) == true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!second.isFinished)
        second.stop()
        #expect(second.waitUntilFinished(timeout: 2) == true)
    }
}

@MainActor final class Counter { var n = 0 }
