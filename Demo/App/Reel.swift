#if os(macOS)
import AppKit
import DEChartEngine
import DEMarketData
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// `--render-reel <dir>`: renders the README's video offscreen as numbered PNG frames, then quits. It opens no window.
/// Everything moves with the frame number, so every run gives the same frames. Scripts/make-reel.sh encodes them.
@MainActor
final class Reel {
    static let fps = 60.0
    /// Points; the frames have twice as many pixels.
    static let size = CGSize(width: 960, height: 540)
    /// Seconds two scenes overlap. The script blends the end into the start over the same time, so the video loops.
    static let fade = 0.6

    struct Scene {
        var caption: String
        /// A smaller second line.
        var detail: String?
        var duration: Double
        var series: ChartSeries = .candles
        var effects: ChartEffects
        /// Candles in view at the end of the scene.
        var visible: Double
        /// Candles per second in the middle of the scene.
        var pace = 4.0
        var showsDepth = false
    }

    static let scenes: [Scene] = {
        func look(_ name: String, _ edits: (inout ChartEffects) -> Void = { _ in }) -> ChartEffects {
            var effects = DemoShaders.allPresets.first { $0.name == name }!.effects.adding(DemoShaders.manifests)
            edits(&effects)
            return effects
        }
        return [
            Scene(caption: "Native Metal 4 charts for SwiftUI", duration: 4.6, effects: look("Aurora") {
                $0.set(.float(1.7), "aurora", "intensity")
                $0.set(.color([0.10, 0.85, 0.55, 1]), "aurora", "down") // the same lights whichever way a candle goes
            }, visible: 84),
            Scene(caption: "Order book heatmap", duration: 4.4, effects: look("Classic") { $0.setEnabled(true, "heatmap") }, visible: 104),
            Scene(caption: "Lines that glow", duration: 3.6, series: .candlesAndLine, effects: look("Synthwave"), visible: 96),
            Scene(caption: "Your own effects, written in Metal", duration: 3.6, effects: look("CRT"), visible: 90),
            Scene(caption: "3,000 candles on screen", detail: "0.1 ms of CPU time per frame on an M5 Max", duration: 5.4, series: .line, effects: look("Neon") {
                $0.set(.float(9), "glow", "radius")
                $0.set(.float(0.55), "glow", "intensity")
            }, visible: 3_000, pace: 260),
            Scene(caption: "Depth chart", duration: 4.4, effects: look("Classic"), visible: 90, pace: 1.5, showsDepth: true),
        ]
    }()

    static var duration: Double { scenes.reduce(0) { $0 + $1.duration } }

    /// The scene at `time`, the one before it while they overlap, and how far the change is.
    static func moment(at time: Double) -> (scene: Int, previous: Int?, blend: Double, progress: Double) {
        var start = 0.0, index = 0
        while index < scenes.count - 1, time >= start + scenes[index].duration {
            start += scenes[index].duration
            index += 1
        }
        let into = time - start
        let blend = index > 0 ? smooth(min(into / fade, 1)) : 1
        return (index, blend < 1 ? index - 1 : nil, blend, min(into / scenes[index].duration, 1))
    }

    /// Candles in view: one continuous zoom through all scenes, so blended scenes always line up.
    static func visibleCount(at time: Double) -> Double {
        let (scene, _, _, progress) = moment(at: time)
        let from = scenes[max(scene - 1, 0)].visible, to = scenes[scene].visible
        // Zooming feels even when every step is the same factor.
        return from * pow(to / from, smooth(min(progress * (to < from ? 3 : 1.25), 1)))
    }

    static func candlesPerSecond(at time: Double) -> Double {
        let (scene, _, _, progress) = moment(at: time)
        let pace = scenes[scene].pace
        // Speeds up and slows down again, instead of jumping to a fast pace.
        return pace <= 10 ? pace : 4 * pow(pace / 4, sin(progress * .pi))
    }

    private static func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }

    // MARK: Rendering

    private let playback: ChartPlayback
    private let books: OrderBookHistory
    private var pendingBooks: SyntheticBooks.Iterator
    private var nextBook: BookUpdate?
    private var book: OrderBookSnapshot?
    private let depth = DepthChartRenderer()
    /// One per scene, because two are drawn while they overlap.
    private let charts: [ChartRenderer]
    private var range: (min: Double, max: Double)?
    private static let leadIn = 3_000

    init() async {
        let candles = ReplaySource.synthetic(count: 6_000, seed: 11).recordings[MarketSymbol("BTC")]?.candles ?? []
        playback = ChartPlayback(candles: candles.map(\.chartCandle), leadIn: Self.leadIn, seed: 3)
        books = OrderBookHistory()
        pendingBooks = SyntheticBooks(candles: candles).makeIterator()
        nextBook = pendingBooks.next()
        charts = Self.scenes.map { scene in
            let chart = ChartRenderer()
            chart.series = scene.series
            chart.effects = scene.effects
            chart.shaders = DemoShaders.all
            return chart
        }
        for chart in charts {
            chart.candleBuffer = playback.candleBuffer
            chart.orderBook = books
            await chart.prepareShaders()
        }
    }

    func frame(at time: Double) -> CGImage? {
        playback.candlesPerSecond = Self.candlesPerSecond(at: time)
        playback.advance(by: 1 / Self.fps)
        while let next = nextBook, let now = playback.currentTime, next.time <= now {
            let snapshot = OrderBookSnapshot(next)
            book = snapshot
            // Only the newest part is ever in view with the heatmap.
            if now.timeIntervalSince(next.time) < 300 * 60 { books.append(snapshot) }
            nextBook = pendingBooks.next()
        }

        let count = Self.visibleCount(at: time)
        var viewport = ChartViewport(visibleCount: count, rightEdge: playback.position + count * 0.09)
        let candles = playback.candleBuffer.snapshot()
        let (lo, hi) = viewport.visibleRange(candleCount: candles.count)
        if let target = ChartViewport.displayRange(candles: candles, lineValues: nil, series: .candles, lo: lo, hi: hi) {
            // Ease the price axis; offscreen frames don't.
            let step = 1 - exp(-1 / Self.fps / 0.12)
            range = range.map { ($0.min + (target.min - $0.min) * step, $0.max + (target.max - $0.max) * step) } ?? target
        }
        if let range { viewport.manualPriceRange = range.min...range.max }

        let moment = Self.moment(at: time)
        guard let current = image(of: moment.scene, viewport: viewport, candles: candles, time: time) else { return nil }
        let previous = moment.previous.flatMap { image(of: $0, viewport: viewport, candles: candles, time: time) }
        let view = ZStack {
            if let previous { previous }
            current.opacity(moment.blend)
            // One caption leaves before the next one comes, so they never overlap.
            if let previous = moment.previous { ReelCaption(scene: Self.scenes[previous]).opacity(max(1 - 2 * moment.blend, 0)) }
            ReelCaption(scene: Self.scenes[moment.scene]).opacity(max(2 * moment.blend - 1, 0))
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        renderer.isOpaque = true
        return renderer.cgImage
    }

    private func image(of index: Int, viewport: ChartViewport, candles: [ChartCandle], time: Double) -> ReelFrame? {
        let scene = Self.scenes[index]
        let height = scene.showsDepth ? Self.size.height * 0.56 : Self.size.height
        let size = CGSize(width: Self.size.width, height: height)
        let chart = charts[index]
        chart.viewport = viewport
        chart.notifyCandleBufferChanged()
        guard let image = chart.snapshot(width: Int(size.width * 2), height: Int(height * 2), time: Float(time)),
              let axes = GridAxes.make(candles: candles, lineValues: nil, series: scene.series, viewport: viewport, size: size,
                                       timeZone: TimeZone(identifier: "UTC")!) else {
            print("reel: scene \(index) failed: \(chart.setupError ?? "no image") \(chart.shaderStatus)")
            return nil
        }
        var depthImage: CGImage?
        if scene.showsDepth {
            depth.book = book
            depthImage = depth.snapshot(width: Int(size.width * 2), height: Int((Self.size.height - height) * 2), time: time, animated: true)
        }
        let last = candles.last
        return ReelFrame(chart: image, chartSize: size, axes: axes, price: last?.close, isUp: (last?.close ?? 0) >= (last?.open ?? 0),
                         depth: depthImage, mid: book.flatMap { book in book.bids.first.flatMap { bid in book.asks.first.map { (bid.price + $0.price) / 2 } } })
    }

    /// - Parameter only: writes just these frames, for a quick look.
    static func render(to directory: String, only: Set<Int>?) async {
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            print("reel: couldn't create \(directory): \(error.localizedDescription)")
            exit(1)
        }
        let reel = await Reel()
        let frames = Int(duration * fps)
        await withTaskGroup(of: Bool.self) { group in
            var writing = 0
            for frame in 0..<frames {
                let image = autoreleasepool { reel.frame(at: Double(frame) / fps) }
                guard let image else { print("reel: frame \(frame) failed"); exit(1) }
                if let only, !only.contains(frame) { continue }
                let url = URL(fileURLWithPath: directory).appendingPathComponent(String(format: "frame_%05d.png", frame))
                group.addTask { write(image, to: url) }
                writing += 1
                if writing >= 8 {
                    if await group.next() == false { print("reel: couldn't write to \(directory)"); exit(1) }
                    writing -= 1
                }
            }
            for await done in group where !done { print("reel: couldn't write to \(directory)"); exit(1) }
        }
        print("reel: \(frames) frames in \(directory)")
        exit(0)
    }

    nonisolated private static func write(_ image: CGImage, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
}

private struct ReelCaption: View {
    var scene: Reel.Scene

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(scene.caption)
                .font(.system(size: 21, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
            if let detail = scene.detail {
                Text(detail)
                    .font(.system(size: 14, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .shadow(color: .black.opacity(0.7), radius: 6)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // Keeps the text readable where the chart runs behind it.
        .background(Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
        .padding(.leading, 12)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// One scene as it looks in the app: the chart with its labels, and the depth chart below it.
private struct ReelFrame: View {
    var chart: CGImage
    var chartSize: CGSize
    var axes: GridAxes
    var price: Double?
    var isUp: Bool
    var depth: CGImage?
    var mid: Double?

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                Image(decorative: chart, scale: 2)
                Canvas { context, size in drawLabels(&context, size) }
            }
            .frame(width: chartSize.width, height: chartSize.height)
            if let depth {
                Image(decorative: depth, scale: 2)
                    .overlay(alignment: .top) {
                        if let mid {
                            Text(mid.formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "en_US"))))
                                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.top, 12)
                        }
                    }
                    .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.14)).frame(height: 1) }
            }
        }
    }

    private func drawLabels(_ context: inout GraphicsContext, _ size: CGSize) {
        func y(_ value: Double) -> CGFloat { size.height * (1 - axes.yFraction(value)) }
        let font = Font.system(size: 11).monospacedDigit()
        let priceY = price.map(y)
        for tick in axes.price.ticks {
            let at = y(tick.value)
            guard at > 14, at < size.height - 30, priceY.map({ abs($0 - at) > 17 }) ?? true else { continue }
            context.draw(Text(axes.price.label(tick.value)).font(font).foregroundStyle(.white.opacity(0.5)), at: CGPoint(x: size.width - 10, y: at), anchor: .trailing)
        }
        for tick in axes.time?.ticks ?? [] {
            let at = size.width * axes.xFraction(tick.index)
            guard at > 30, at < size.width - 80 else { continue }
            context.draw(Text(tick.label).font(font).foregroundStyle(.white.opacity(0.5)), at: CGPoint(x: at, y: size.height - 11))
        }
        if let price, let priceY {
            let text = context.resolve(Text(price.formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "en_US"))))
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit()).foregroundStyle(.black))
            let box = text.measure(in: size)
            let rect = CGRect(x: size.width - box.width - 18, y: priceY - 9.5, width: box.width + 12, height: 19)
            context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(isUp ? Color(red: 0.16, green: 0.82, blue: 0.56) : Color(red: 0.95, green: 0.33, blue: 0.38)))
            context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY))
        }
    }
}
#endif
