import DEChartEngine
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Debug helper: `--snapshot <path.png>` renders the live chart offscreen with the engine once candles
/// have loaded, writes a PNG, and quits. Handy where screen capture isn't permitted.
@MainActor
enum SnapshotMode {
    static var outputPath: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func run(model: ChartModel, path: String) async {
        for _ in 0..<60 where model.candles.count < 50 {
            try? await Task.sleep(for: .milliseconds(500))
        }
        try? await Task.sleep(for: .seconds(2))
        let renderer = CandleRenderer()
        renderer.candles = model.chartCandles
        renderer.viewport = ChartViewport(visibleCount: 150)
        if let image = renderer.snapshot(width: 1600, height: 800),
           let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            let ok = CGImageDestinationFinalize(destination)
            print("snapshot \(ok ? "written" : "failed"): \(path) candles=\(model.candles.count) last=\(model.lastPrice ?? 0) status=\(model.status)")
        } else {
            print("snapshot failed: \(renderer.setupError ?? "no image")")
        }
        exit(0)
    }
}
