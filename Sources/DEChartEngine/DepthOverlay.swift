import SwiftUI
import simd

/// What the crosshair reads: the price under the pointer, and the one as far from the mid price on the other side of the book.
struct DepthReading: Equatable {
    struct Side: Equatable {
        var price: Double
        /// Size resting between the best price and `price`, from the newest book.
        var size: Double
        /// Distance from the mid price; negative below it. Nil when the mid is zero.
        var fraction: Double?
        /// Where to mark the drawn curve, 0...1 from the left and from the bottom. While the view follows a moved mid price,
        /// the mirrored side can lie outside.
        var x: Double
        var y: Double
    }
    var bid: Side
    var ask: Side
    /// The side under the pointer; the other one mirrors it.
    var isOnBid: Bool

    init?(x: Double, frame: DepthFrame) {
        guard x.isFinite, (0...1).contains(x), let book = frame.book, let mid = book.mid else { return nil }
        // The mid of the newest book, which the center of the view may still be on its way to.
        let pointed = frame.price(atX: x), distance = abs(pointed - mid)
        isOnBid = pointed < mid
        func side(_ levels: DepthSide, _ blend: DepthBlend, sign: Double) -> Side {
            let price = mid + sign * distance
            return Side(price: price, size: levels.cumulative(at: price), fraction: mid == 0 ? nil : sign * distance / abs(mid),
                        x: frame.xFraction(price), y: frame.yFraction(blend.drawnCumulative(at: price, progress: frame.progress)))
        }
        bid = side(book.bids, frame.bids, sign: -1)
        ask = side(book.asks, frame.asks, sign: 1)
    }
}

/// Labels and crosshair over a drawn frame. One Canvas, so following a moving book costs one redraw, not a view per label.
struct DepthOverlay: View {
    let frame: DepthFrame
    let style: DepthChartStyle
    let size: CGSize
    var pointer: CGPoint? = nil

    private static let axisColor = Color.white.opacity(0.52)
    private static let small = Font.system(size: 11).monospacedDigit()
    private static let smallBold = Font.system(size: 11, weight: .semibold).monospacedDigit()

    var body: some View {
        let reading = pointer.flatMap { size.width > 0 && $0.y >= 0 && $0.y <= size.height ? DepthReading(x: $0.x / size.width, frame: frame) : nil }
        Canvas { context, size in
            let baseline = size.height * (1 - frame.yFraction(0))
            if style.showsLabels { drawAxes(&context, size, baseline, reading) }
            if let reading { drawCrosshair(&context, size, baseline, reading) }
            if style.showsLabels || reading != nil { drawReadouts(&context, size, reading) }
        }
        .allowsHitTesting(false)
    }

    private func color(_ c: SIMD4<Float>, _ opacity: Double = 1) -> Color {
        Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: opacity)
    }

    private var priceDigits: Int { frame.book?.priceDigits ?? 0 }

    // MARK: Axes

    private func drawAxes(_ context: inout GraphicsContext, _ size: CGSize, _ baseline: Double, _ reading: DepthReading?) {
        let prices = frame.priceAxis(width: size.width, digits: priceDigits)
        for tick in prices.ticks where !(tick.value < 0 && frame.center > 0) {
            let text = context.resolve(Text(DepthFormat.price(tick.value, digits: prices.fractionDigits)).font(Self.small).foregroundStyle(Self.axisColor))
            let width = text.measure(in: size).width
            let x = frame.xFraction(tick.value) * size.width
            guard x - width / 2 > 4, x + width / 2 < size.width - 4 else { continue }
            // The crosshair's price pills replace the labels they would cover.
            if let reading, [reading.bid.x, reading.ask.x].contains(where: { abs($0 * size.width - x) < width + 14 }) { continue }
            context.draw(text, at: CGPoint(x: x, y: size.height - 10.5))
        }
        let sizes = frame.sizeAxis(height: size.height)
        for tick in sizes.ticks where tick.value > 0 {
            let text = context.resolve(Text(DepthFormat.sizeTick(tick.value, step: sizes.step, largest: sizes.ticks.last?.value ?? 1))
                .font(Self.small).foregroundStyle(Self.axisColor))
            let measured = text.measure(in: size)
            let y = size.height * (1 - frame.yFraction(tick.value)) - 8
            let box = CGRect(x: size.width - 8 - measured.width, y: y - measured.height / 2, width: measured.width, height: measured.height)
                .insetBy(dx: -4, dy: -1)
            guard box.maxY < baseline else { continue }
            // Where the asks run through a label, a plate keeps it readable.
            let near = curveY(at: box.minX / size.width, size), far = curveY(at: box.maxX / size.width, size)
            if near > box.minY - 2, far < box.maxY + 2 {
                let c = style.background
                context.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(Color(.sRGB, red: c.x, green: c.y, blue: c.z, opacity: 0.75)))
            }
            context.draw(text, at: CGPoint(x: size.width - 8, y: y), anchor: .trailing)
        }
    }

    /// The drawn ask curve's height at a horizontal position, in view coordinates.
    private func curveY(at x: Double, _ size: CGSize) -> Double {
        size.height * (1 - frame.yFraction(frame.asks.drawnCumulative(at: frame.price(atX: x), progress: frame.progress)))
    }

    // MARK: Crosshair

    private func drawCrosshair(_ context: inout GraphicsContext, _ size: CGSize, _ baseline: Double, _ reading: DepthReading) {
        for (side, tint, isActive) in [(reading.bid, style.bid, reading.isOnBid), (reading.ask, style.ask, !reading.isOnBid)] where (0...1).contains(side.x) {
            let x = side.x * size.width, y = size.height * (1 - side.y)
            var line = Path()
            line.move(to: CGPoint(x: x, y: y))
            line.addLine(to: CGPoint(x: x, y: baseline))
            context.stroke(line, with: .color(.white.opacity(isActive ? 0.6 : 0.3)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            if side.size > 0 {
                let radius = isActive ? 4.0 : 3
                let dot = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: dot), with: .color(.white))
                context.stroke(Path(ellipseIn: dot.insetBy(dx: -1.5, dy: -1.5)), with: .color(color(tint)), lineWidth: 2)
            }
            guard style.showsLabels else { continue }
            let price = context.resolve(Text(DepthFormat.price(side.price, digits: priceDigits)).font(Self.smallBold).foregroundStyle(.white))
            let width = price.measure(in: size).width + 12
            let center = min(max(x, width / 2 + 2), max(size.width - width / 2 - 2, width / 2 + 2))
            let pill = CGRect(x: center - width / 2, y: size.height - 19, width: width, height: 17)
            context.fill(Path(roundedRect: pill, cornerRadius: 4), with: .color(Color(.sRGB, red: 0.20, green: 0.24, blue: 0.30, opacity: isActive ? 1 : 0.7)))
            context.draw(price, at: CGPoint(x: center, y: size.height - 10.5))
        }
    }

    // MARK: Totals, or what the crosshair reads, in the top corners, and the mid price between them

    private func drawReadouts(_ context: inout GraphicsContext, _ size: CGSize, _ reading: DepthReading?) {
        guard let book = frame.book, let mid = book.mid else { return }
        for (name, tint, side, read, x, anchor) in [("Bids", style.bid, book.bids, reading?.bid, 12.0, UnitPoint.topLeading),
                                                     ("Asks", style.ask, book.asks, reading?.ask, size.width - 12, .topTrailing)] {
            let title = Text(name).foregroundStyle(color(tint))
            let detail = read.flatMap(\.fraction).map { Text("  \(DepthFormat.percent($0))").foregroundStyle(Color.white.opacity(0.7)) } ?? Text("")
            context.draw(Text("\(title)\(detail)").font(Self.smallBold), at: CGPoint(x: x, y: 10), anchor: anchor)
            context.draw(Text(DepthFormat.size(read?.size ?? side.total)).font(.system(size: 17, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.95)), at: CGPoint(x: x, y: 25), anchor: anchor)
        }
        // A narrow chart keeps the corners and drops the middle.
        guard size.width >= 300 else { return }
        // The middle of two prices needs one more decimal than they do.
        let digits = book.spread == nil ? priceDigits : priceDigits + 1
        context.draw(Text(DepthFormat.price(mid, digits: digits)).font(.system(size: 17, weight: .semibold).monospacedDigit()).foregroundStyle(.white),
                     at: CGPoint(x: size.width / 2, y: 10), anchor: .top)
        if let spread = book.spread {
            let relative = mid == 0 ? "" : "  \(DepthFormat.percent(spread / abs(mid)).dropFirst(spread < 0 ? 0 : 1))"
            context.draw(Text("Spread \(DepthFormat.spread(spread, digits: priceDigits))\(relative)").font(Self.small).foregroundStyle(Self.axisColor),
                         at: CGPoint(x: size.width / 2, y: 34), anchor: .top)
        }
    }
}
