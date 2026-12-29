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
        renderer.style = look.style
        renderer.orderBook = model.orderBook.history
        renderer.viewport = look.viewport
        renderer.shaders = DemoShaders.all
        await renderer.prepareShaders()
        guard let image = renderer.snapshot(width: 1600, height: 800) else {
            print("snapshot failed: \(renderer.setupError ?? "no image")")
            exit(1)
        }
        guard write(image, to: URL(fileURLWithPath: path)) else {
            print("snapshot failed: couldn't write \(path)")
            exit(1)
        }
        print("snapshot written: \(path) candles=\(model.candles.count) status=\(model.status)")
        exit(0)
    }

    private static func write(_ image: CGImage, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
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
        renderer.shaders = DemoShaders.all
        await renderer.prepareShaders()
        renderer.orderBook = model.orderBook.history
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            print("render failed: couldn't create \(directory): \(error.localizedDescription)")
            exit(1)
        }
        let frames = Int(Showcase.totalDuration * fps)
        for frame in 0..<frames {
          autoreleasepool {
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
            guard write(image, to: url) else {
                print("render failed: couldn't write \(url.path)")
                exit(1)
            }
          }
        }
        print("rendered \(frames) frames to \(directory)")
        exit(0)
    }
}
