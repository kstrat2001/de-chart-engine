import DEChartEngine
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Debug helper: `--snapshot <path.png>` renders the chart offscreen with the engine once candles
/// have loaded, writes a PNG, and quits. Handy where screen capture isn't permitted.
@MainActor
enum SnapshotMode {
    static func run(model: ChartModel, look: LookModel, path: String) async {
        for _ in 0..<60 where model.candles.count < 50 {
            try? await Task.sleep(for: .milliseconds(500))
        }
        try? await Task.sleep(for: .seconds(2))
        let renderer = ChartRenderer()
        renderer.candles = model.chartCandles
        renderer.series = look.series
        renderer.effects = look.effects
        renderer.viewport = look.viewport
        if let image = renderer.snapshot(width: 1600, height: 800),
           let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            let ok = CGImageDestinationFinalize(destination)
            print("snapshot \(ok ? "written" : "failed"): \(path) candles=\(model.candles.count) status=\(model.status)")
        } else {
            print("snapshot failed: \(renderer.setupError ?? "no image")")
        }
        exit(0)
    }

    /// `--render-showcase <dir>`: renders the scripted tour offscreen as numbered PNG frames
    /// (1920x1080, 30 fps) for encoding with ffmpeg, then quits. No window or screen capture needed.
    static func renderShowcase(model: ChartModel, look: LookModel, directory: String, fps: Double = 30) async {
        for _ in 0..<60 where model.candles.count < 400 {
            try? await Task.sleep(for: .milliseconds(500))
        }
        let renderer = ChartRenderer()
        renderer.candles = model.chartCandles
        renderer.style = look.style
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let frames = Int(Showcase.totalDuration * fps)
        for frame in 0..<frames {
            let t = Double(frame) / fps
            Showcase.apply(at: t, to: look)
            renderer.series = look.series
            renderer.effects = look.effects
            renderer.viewport = look.viewport
            guard let image = renderer.snapshot(width: 1920, height: 1080, scale: 2, time: Float(t)) else {
                print("render failed at frame \(frame): \(renderer.setupError ?? "no image")")
                exit(1)
            }
            let url = URL(fileURLWithPath: directory).appendingPathComponent(String(format: "frame_%05d.png", frame))
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                CGImageDestinationFinalize(destination)
            }
        }
        print("rendered \(frames) frames to \(directory)")
        exit(0)
    }
}
