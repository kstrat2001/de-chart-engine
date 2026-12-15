import SwiftUI

/// Small overlay with ChartPerfMonitor's numbers: fps, frame time and the CPU/GPU phases.
/// Enables the monitor while shown.
public struct ChartPerfHUD: View {
    @State private var monitor = ChartPerfMonitor.shared
    @State private var wasEnabledBefore = false

    public init() {}

    public var body: some View {
        let s = monitor.stats
        VStack(alignment: .leading, spacing: 2) {
            Text(String(format: "%.0f fps", s.fps) + (s.targetFPS > 0 ? " / \(s.targetFPS)" : "") + (s.dropped > 0 ? "  dropped \(s.dropped)" : ""))
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(color(s))
            Text("ms        avg    p99  worst").foregroundStyle(.secondary)
            row("frame", s.frame)
            row("cpu", s.cpu)
            row(" prep", s.prepare)
            row(" encode", s.encode)
            row("update", s.update)
            row("gpu", s.gpu)
            row("wait", s.drawableWait)
            row("present", s.toPresent)
            Text("\(s.visibleCandles)/\(s.candles) candles  \(Int(s.pixelSize.width))x\(Int(s.pixelSize.height))")
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 10, design: .monospaced))
        .padding(8)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        .foregroundStyle(.white)
        .allowsHitTesting(false)
        .onAppear {
            // Remember whether someone else (for example --perf logging) already had the monitor on.
            wasEnabledBefore = monitor.isEnabled
            monitor.isEnabled = true
        }
        .onDisappear {
            if !wasEnabledBefore && !monitor.logsToConsole { monitor.isEnabled = false }
        }
    }

    private func row(_ name: String, _ v: PerfSummary) -> some View {
        Text(name.padding(toLength: 8, withPad: " ", startingAt: 0)
             + (v.count == 0 ? "     -" : String(format: "%6.2f %6.2f %6.2f", v.avg, v.p99, v.worst)))
    }

    private func color(_ s: ChartPerfStats) -> Color {
        guard s.targetFPS > 0, s.fps > 0 else { return .white }
        return s.fps >= Double(s.targetFPS) * 0.95 ? .green : s.fps >= Double(s.targetFPS) * 0.75 ? .yellow : .red
    }
}
