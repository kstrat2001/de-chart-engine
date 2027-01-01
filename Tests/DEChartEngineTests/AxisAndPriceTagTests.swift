#if os(macOS)
import AppKit
import CryptoKit
import SwiftUI
import Testing
@testable import DEChartEngine

/// The labels around the chart, drawn off screen.
@MainActor
@Suite(.serialized) final class AxisAndPriceTagTests {
    /// A view whose window is gone counts as not shown.
    private var windows: [NSWindow] = []

    private let size = CGSize(width: 400, height: 400)

    private func candles(_ count: Int = 60, close: Double = 100, seconds: Double = 60) -> [ChartCandle] {
        (0..<count).map {
            ChartCandle(time: Date(timeIntervalSince1970: 1_700_006_400 + Double($0) * seconds),
                        open: close, high: close * 1.01, low: close * 0.99, close: close, volume: 1)
        }
    }

    private func host(_ view: some View) -> NSHostingView<AnyView> {
        let root = view.frame(width: size.width, height: size.height).background(Color.black).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: AnyView(root))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        windows.append(window)
        return host
    }

    private func picture(_ host: NSView) async throws -> String {
        // Views appear after a first layout, and live-state changes arrive through the main queue.
        for _ in 0..<2 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .seconds(0.15))
        }
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        return SHA256.hash(data: rep.tiffRepresentation!).description
    }

    private func snapshot(_ min: Double, _ max: Double, tag: Double? = nil) -> ChartLiveState.Snapshot {
        var s = ChartLiveState.Snapshot()
        s.axisMin = min; s.axisMax = max
        if let tag { s.isVisible = true; s.price = tag; s.yFraction = 0.5 }
        return s
    }

    private func axis(_ buffer: ChartCandleBuffer, _ live: ChartLiveState) -> some View {
        LiveAxisLabels(candles: [], candleBuffer: buffer, candleVersion: buffer.version, lineValues: nil, series: .candles,
                       viewport: ChartViewport(), size: size, showsPrice: true, showsTime: false, liveState: live)
    }

    @Test func priceAxisFollowsTheDrawnRange() async throws {
        let buffer = ChartCandleBuffer(maxCandles: 100), live = ChartLiveState()
        _ = buffer.replaceAll(candles())
        live.set(snapshot(99, 101))
        let view = host(axis(buffer, live))
        let first = try await picture(view)
        // Another market: the renderer draws its range after SwiftUI has already taken the new candles.
        live.set(snapshot(5000, 6000))
        let second = try await picture(view)
        #expect(second != first)
        let fresh = try await picture(host(axis(buffer, live)))
        #expect(second == fresh, "what a new view would show")
    }

    @Test func noPriceAxisWithoutCandles() async throws {
        let buffer = ChartCandleBuffer(maxCandles: 100), live = ChartLiveState()
        live.set(snapshot(99, 101)) // the market before
        let shown = try await picture(host(axis(buffer, live))), empty = try await picture(host(Color.clear))
        #expect(shown == empty)
    }

    @Test func priceTagAppearsAfterTheView() async throws {
        let live = ChartLiveState()
        func tag() -> some View { LastPriceLabel(state: live, size: size, up: [0, 1, 0, 1], down: [1, 0, 0, 1]) }
        let view = host(tag())
        let before = try await picture(view)
        live.set(snapshot(99, 101, tag: 100))
        let shown = try await picture(view), fresh = try await picture(host(tag()))
        #expect(shown != before)
        #expect(shown == fresh)
    }

    /// The app may show a readout at the top left. A tag behind it can't be read.
    @Test func tagsKeepClearOfTheTop() async throws {
        let buffer = ChartCandleBuffer(maxCandles: 100), live = ChartLiveState()
        _ = buffer.replaceAll(candles())
        live.set(snapshot(99, 101))
        // White text, from the top down. Lines and outlines have a color.
        func textRows(inset: CGFloat, prices: [Double]) async throws -> [Int] {
            var style = ChartStyle()
            style.tagTopInset = inset
            let lines = prices.map { ChartPriceLine(id: "\($0)", price: $0, color: [0.6, 0.4, 1, 1], tag: "ALERT") }
            let view = host(PriceLinesOverlay(
                lines: lines, candles: [], candleBuffer: buffer, lineValues: nil, series: .candles, viewport: ChartViewport(),
                size: size, style: style, showsPriceLabels: false, liveState: live, background: style.background, showsLivePriceLabel: false
            ))
            _ = try await picture(view)
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            let scale = rep.pixelsHigh / Int(size.height)
            return (0..<Int(size.height)).filter { y in
                (8..<80).contains { x in
                    guard let c = rep.colorAt(x: x * scale, y: y * scale)?.usingColorSpace(.sRGB) else { return false }
                    return min(c.redComponent, c.greenComponent, c.blueComponent) > 0.7
                }
            }
        }
        let top = try #require(try await textRows(inset: 0, prices: [100.95]).first)
        #expect(top < 20)
        let moved = try await textRows(inset: 44, prices: [100.95, 100.9])
        #expect(try #require(moved.first) >= 44)
        #expect(moved.count > 12, "both tags are there")
        // One that is already below stays at its price.
        #expect(try await textRows(inset: 44, prices: [100]) == textRows(inset: 0, prices: [100]))
        // An inset larger than the chart doesn't push the tags out of it.
        #expect(try #require(try await textRows(inset: 900, prices: [100.95]).last) < 400)
    }

    // MARK: Decimals

    @Test func decimalsOfAPrice() async throws {
        for (price, digits) in [(49187, 0), (1589.3, 1), (59.514, 3), (0.046008, 6), (0.00001234, 8), (69.7, 1)] {
            #expect(GridTicks.decimals(of: price) == digits, "\(price)")
        }
        for price in [1.0 / 3, .nan, .infinity] { #expect(GridTicks.decimals(of: price) == nil) }
    }

    @Test func priceTagKeepsTheMarketsDecimals() async throws {
        func text(close: Double, digits: Int? = nil) throws -> String {
            let renderer = ChartRenderer()
            try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
            let live = ChartLiveState()
            var all = candles(close: 59)
            all[59].close = close; all[59].high = 64; all[59].low = 55
            renderer.candles = all
            renderer.liveState = live
            renderer.style.priceFractionDigits = digits
            _ = try #require(renderer.snapshot(width: 400, height: 400))
            #expect(live.snapshot.isVisible)
            return live.text
        }
        #expect(try text(close: 59.514) == (59.514).formatted(.number.precision(.fractionLength(3))))
        // Set by the app, so a round price keeps its width.
        #expect(try text(close: 59.5, digits: 3) == (59.5).formatted(.number.precision(.fractionLength(3))))
    }

    /// The axis writes as many decimals as its steps need, and the live price never has fewer.
    @Test func tinyPricesKeepTheirDecimals() throws {
        let renderer = ChartRenderer(), live = ChartLiveState()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candles = candles(close: 1.2345e-9)
        renderer.liveState = live
        _ = try #require(renderer.snapshot(width: 400, height: 400))
        let state = live.snapshot, min = try #require(state.axisMin), max = try #require(state.axisMax)
        #expect(state.fractionDigits >= GridTicks.priceAxis(min: min, max: max, targetCount: 3).fractionDigits)
        #expect(live.text.contains(where: { "123456789".contains($0) }), "\(live.text) is not zero")
        #expect(ChartCrosshair.axisDigits(span: max - min) >= 10)
    }

    /// The price of the market before must not stay on an empty chart.
    @Test func emptyChartHasNoPriceTag() throws {
        let renderer = ChartRenderer(), live = ChartLiveState()
        try #require(renderer.isReady, "renderer setup failed: \(renderer.setupError ?? "?")")
        renderer.candles = candles()
        renderer.liveState = live
        _ = try #require(renderer.snapshot(width: 400, height: 400))
        #expect(live.snapshot.isVisible)
        renderer.candles = []
        _ = renderer.snapshot(width: 400, height: 400)
        #expect(!live.snapshot.isVisible)
    }

    /// A stretch that goes on after a pinch starts from there. The finger's way before that is done.
    @Test func stretchingPricesResumesWhereItIs() {
        var stretch = PriceStretch(range: (90, 110), from: 0)
        #expect(stretch.factor(at: 0) == 1 && stretch.factor(at: 100) > 1 && stretch.factor(at: -100) < 1)
        stretch = PriceStretch(range: (80, 120), from: 200)
        #expect(stretch.factor(at: 200) == 1)
    }

    // MARK: Dates

    @Test func labelsOfALongDailyChartDoNotTouch() async throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let days = candles(1500, seconds: 86400)
        for visible in [45.0, 120, 365, 1000, 1500] {
            for width in [320.0, 393, 1400] {
                let axis = try #require(GridTicks.timeAxis(candles: days, lo: 1500 - visible, hi: 1500, widthPoints: width, timeZone: utc))
                let x = axis.ticks.map { ($0.index - (1500 - visible)) / visible * width }
                let closest = zip(x.dropFirst(), x).map { $0 - $1 }.min() ?? .infinity
                #expect(closest >= 88, "\(visible) days on \(width) points")
                #expect(!x.isEmpty, "\(visible) days on \(width) points")
            }
        }
    }

    @Test func monthsAndYears() async throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let days = candles(1500, seconds: 86400) // from 2023-11-15
        let months = try #require(GridTicks.timeAxis(candles: days, lo: 0, hi: 120, widthPoints: 400, timeZone: utc))
        #expect(months.ticks.map(\.label) == ["Dec", "2024", "Feb", "Mar"])
        #expect(months.ticks.map(\.isMajor) == [false, true, false, false])
        let years = try #require(GridTicks.timeAxis(candles: days, lo: 0, hi: 1500, widthPoints: 400, timeZone: utc))
        #expect(years.ticks.map(\.label) == ["2024", "2025", "2026", "2027"])
    }

    /// One label says too little: a phone shows a few.
    @Test func aPhoneShowsSeveralTimes() throws {
        for (seconds, visible) in [(60.0, 110.0), (300, 110), (900, 110), (3600, 110), (14400, 110), (86400, 110)] {
            let all = candles(1000, seconds: seconds)
            for end in stride(from: 800.0, through: 1000, by: 7) {
                let axes = try #require(GridAxes.make(range: (1, 2), candles: all, lo: end - visible, hi: end, size: CGSize(width: 335, height: 400)))
                let x = try #require(axes.time).ticks.map { axes.xFraction($0.index) * 335 }
                #expect(x.count >= 2, "\(seconds) s, end \(end)")
                #expect((zip(x.dropFirst(), x).map { $0 - $1 }.min() ?? 64) >= 62, "\(seconds) s, end \(end)")
            }
        }
    }

    /// The price under the live price would stick out behind it.
    @Test func noAxisPriceBehindTheLivePrice() {
        let buffer = ChartCandleBuffer(maxCandles: 100)
        _ = buffer.replaceAll(candles())
        func labels(tag: Double?) -> [Double] {
            let axis = AxisLabels(candles: [], candleBuffer: buffer, lineValues: nil, series: .candles, viewport: ChartViewport(), size: size,
                                  showsPrice: true, showsTime: false, axisMin: 99, axisMax: 101, tagFraction: tag)
            return axis.shownPrices.map(\.value)
        }
        let all = labels(tag: nil)
        #expect(all.contains(100))
        #expect(labels(tag: 0.52) == all.filter { $0 != 100 })
        #expect(labels(tag: 0.58) == all)
    }

    /// Daily candles start at 00:00 UTC, which is the evening before in New York.
    @Test func dailyCandlesKeepTheirDate() async throws {
        let day = Date(timeIntervalSince1970: 1_734_220_800) // 2024-12-15 00:00 UTC
        let days = (0..<20).map { ChartCandle(time: day.addingTimeInterval(Double($0) * 86400), open: 1, high: 2, low: 1, close: 1, volume: 1) }
        for zone in ["America/New_York", "Asia/Kuala_Lumpur"] {
            let local = try #require(TimeZone(identifier: zone))
            #expect(ChartCrosshair.formatTime(day, candles: days, near: 0, timeZone: local, locale: Locale(identifier: "en_US")) == "Dec 15, 2024", "\(zone)")
            let axis = try #require(GridTicks.timeAxis(candles: days, lo: 0, hi: 20, widthPoints: 2000, timeZone: local))
            let tick = try #require(axis.ticks.first { $0.label == "Dec 16" })
            #expect(abs(tick.index - 1.5) < 1e-6, "\(zone)")
        }
    }

    /// The axis writes 24 hours. "07:38" for the evening would name another candle.
    @Test func crosshairTimeMatchesTheAxis() throws {
        let evening = try #require(Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 15, hour: 19, minute: 38)))
        for span in [3600.0, 864_000.0] {
            let text = ChartCrosshair.formatTime(evening, visibleSpan: span)
            #expect(text.hasSuffix("19:38"), "\(text)")
            #expect(text.contains("2025") == (span > 86_400), "\(text)")
        }
    }

    // MARK: Space for the labels

    @Test func labelsOutsideThePlot() async throws {
        var style = ChartStyle()
        func layout(_ price: Double = 59.514) -> ChartLayout {
            ChartLayout(size: size, style: style, showsTime: true, priceTexts: [price.formatted(.number.precision(.fractionLength(3)))], typeSize: .large)
        }
        #expect(layout().plot == size, "over the chart by default")
        style.axisPlacement = .outside
        #expect((40...75).contains(size.width - layout().plot.width))
        #expect((16...28).contains(size.height - layout().plot.height))
        #expect(layout(11.111).plot == layout(98.765).plot, "does not move while the price changes")
        #expect(layout(12345.678).plot.width < layout().plot.width)
        style.showsPriceLabels = false
        #expect(layout().plot.width == size.width)
    }
}
#endif
