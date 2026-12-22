import Foundation
import Metal
import Observation
import QuartzCore
import Synchronization
import os

/// Average, 99th percentile and worst of a timing, in milliseconds.
public struct PerfSummary: Sendable, Equatable {
    public var avg: Double = 0
    public var p99: Double = 0
    public var worst: Double = 0
    public var count = 0

    init(seconds: [Double]) {
        guard !seconds.isEmpty else { return }
        let ms = seconds.map { $0 * 1000 }.sorted()
        count = ms.count
        avg = ms.reduce(0, +) / Double(ms.count)
        p99 = ms[min(ms.count - 1, Int((Double(ms.count) * 0.99).rounded(.down)))]
        worst = ms[ms.count - 1]
    }

    public init() {}

    var text: String { count == 0 ? "-" : String(format: "%.2f/%.2f/%.2f", avg, p99, worst) }
}

/// One window of frame timing (about half a second).
public struct ChartPerfStats: Sendable, Equatable {
    /// Frames presented per second (from drawable presentation times, else from draw calls).
    public var fps: Double = 0
    /// Interval between presented frames.
    public var frame = PerfSummary()
    /// CPU time to render a frame once the drawable is in hand (prepare + encode + commit).
    public var cpu = PerfSummary()
    /// Data prep: syncing data buffers, uniforms and (when changed) the grid.
    public var prepare = PerfSummary()
    /// Encoding and committing the command buffer.
    public var encode = PerfSummary()
    /// Time blocked waiting for a drawable (MTKView path; zero with the display link).
    public var drawableWait = PerfSummary()
    /// From the start of the frame to the frame appearing on screen.
    public var toPresent = PerfSummary()
    /// GPU execution time per command buffer.
    public var gpu = PerfSummary()
    /// SwiftUI updateNSView/updateUIView time pushing content into the renderer (main thread).
    public var update = PerfSummary()
    /// Frames skipped because the GPU was more than framesInFlight behind.
    public var dropped = 0
    /// Display refresh rate the view targets.
    public var targetFPS = 0
    public var drawsPerSecond: Double = 0
    public var updatesPerSecond: Double = 0
    public var candles = 0
    public var visibleCandles = 0
    public var pixelSize = CGSize.zero

    public init() {}

    public var logLine: String {
        String(format: "perf fps=%.1f/%d draws/s=%.1f updates/s=%.1f dropped=%d", fps, targetFPS, drawsPerSecond, updatesPerSecond, dropped)
            + " | avg/p99/worst ms: frame=\(frame.text) cpu=\(cpu.text) prepare=\(prepare.text) encode=\(encode.text)"
            + " update=\(update.text) drawableWait=\(drawableWait.text) toPresent=\(toPresent.text) gpu=\(gpu.text)"
            + " | candles=\(visibleCandles)/\(candles) px=\(Int(pixelSize.width))x\(Int(pixelSize.height))"
    }
}

/// Built-in frame instrumentation. Off by default; turn on with ChartPerfMonitor.shared.isEnabled
/// (the demo's --perf flag or Cmd-Shift-P) and show ChartPerfHUD, or set logsToConsole.
/// Signpost intervals (Frame, Prepare, Encode, DrawableWait, Update) are always emitted under
/// the Points of Interest category, so Instruments' Metal System Trace lines up with these phases.
@MainActor @Observable
public final class ChartPerfMonitor {
    public static let shared = ChartPerfMonitor()

    public var isEnabled = false { didSet { Self.recorder.enabled.store(isEnabled, ordering: .relaxed) } }
    public var logsToConsole = false
    public private(set) var stats = ChartPerfStats()

    nonisolated static let signposter = OSSignposter(subsystem: "com.darklyenergized.dechart", category: .pointsOfInterest)
    nonisolated static let recorder = PerfRecorder()
    @ObservationIgnored private var lastLog = 0.0

    public init() {}

    func receive(_ s: ChartPerfStats) {
        guard isEnabled else { return }
        stats = s
        let now = CACurrentMediaTime()
        if logsToConsole, now - lastLog >= 2 {
            lastLog = now
            print(s.logLine)
            fflush(stdout)
        }
    }
}

/// Thread-safe sample store; render, GPU and presentation callbacks arrive off the main thread.
final class PerfRecorder: Sendable {
    struct Samples {
        var draws = 0, updates = 0, dropped = 0
        var cpu: [Double] = [], prepare: [Double] = [], encode: [Double] = [], wait: [Double] = []
        var toPresent: [Double] = [], gpu: [Double] = [], update: [Double] = []
        var presented: [Double] = [], drawTimes: [Double] = []
    }
    let enabled = Atomic<Bool>(false)
    private let lock = OSAllocatedUnfairLock(initialState: Samples())
    private let lastDrain = OSAllocatedUnfairLock(initialState: 0.0)

    var isEnabled: Bool { enabled.load(ordering: .relaxed) }

    func draw(at t: Double) { lock.withLock { $0.draws += 1; $0.drawTimes.append(t) } }
    func dropped() { lock.withLock { $0.dropped += 1 } }
    func update(_ seconds: Double) { lock.withLock { $0.updates += 1; $0.update.append(seconds) } }
    func frame(cpu: Double, prepare: Double, encode: Double, wait: Double) {
        lock.withLock { $0.cpu.append(cpu); $0.prepare.append(prepare); $0.encode.append(encode); $0.wait.append(wait) }
    }
    func gpu(_ seconds: Double) { if seconds > 0 { lock.withLock { $0.gpu.append(seconds) } } }

    /// Must be called before the drawable is presented.
    func trackPresent(_ drawable: any MTLDrawable, acquiredAt: Double) {
        // The iOS Simulator's MTLDrawable has no presented handler; presentation timing is skipped there.
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { [weak self] d in
            let t = d.presentedTime
            guard t > 0 else { return }
            self?.lock.withLock { $0.presented.append(t); $0.toPresent.append(t - acquiredAt) }
        }
        #endif
    }

    /// Frames per second from frame intervals; 0 when there are none or they sum to zero (identical timestamps).
    static func fps(intervals: [Double]) -> Double {
        let total = intervals.reduce(0, +)
        guard total > 0, total.isFinite else { return 0 }
        return Double(intervals.count) / total
    }

    /// Summarizes and resets the samples about every half second.
    func drainIfDue(now: Double) -> ChartPerfStats? {
        let span: Double? = lastDrain.withLock { last in
            if last == 0 { last = now; return nil }
            guard now - last >= 0.5 else { return nil }
            defer { last = now }
            return now - last
        }
        guard let span else { return nil }
        let s = lock.withLock { s -> Samples in let copy = s; s = Samples(); return copy }
        var out = ChartPerfStats()
        // Frame intervals from presentation when the window is on screen, else from draw cadence.
        let times = s.presented.count >= 2 ? s.presented.sorted() : s.drawTimes
        let intervals = zip(times.dropFirst(), times).map { $0 - $1 }
        out.frame = PerfSummary(seconds: intervals)
        out.fps = Self.fps(intervals: intervals)
        out.cpu = PerfSummary(seconds: s.cpu)
        out.prepare = PerfSummary(seconds: s.prepare)
        out.encode = PerfSummary(seconds: s.encode)
        out.drawableWait = PerfSummary(seconds: s.wait)
        out.toPresent = PerfSummary(seconds: s.toPresent)
        out.gpu = PerfSummary(seconds: s.gpu)
        out.update = PerfSummary(seconds: s.update)
        out.dropped = s.dropped
        out.drawsPerSecond = Double(s.draws) / span
        out.updatesPerSecond = Double(s.updates) / span
        return out
    }
}
