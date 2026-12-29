import CoreGraphics
import Foundation

/// What the render thread drew last: the camera and the curves. The labels and the crosshair are placed from it,
/// so they always agree with the picture.
struct DepthFrame: Sendable {
    /// Changes with every book.
    var bookID = 0
    var book: DepthBook?
    /// Visible prices, and the cumulative sizes at the bottom and top edges.
    var priceMin = 0.0
    var priceMax = 1.0
    var sizeMin = 0.0
    var sizeMax = 1.0
    /// The size at the top of the plot; above it is room for the readouts.
    var plotTop = 1.0
    var bids = DepthBlend(isBid: true)
    var asks = DepthBlend(isBid: false)
    var progress = 1.0

    var center: Double { priceMin + (priceMax - priceMin) / 2 }

    /// 0 at the left edge, 1 at the right.
    func xFraction(_ price: Double) -> Double { (price - priceMin) / (priceMax - priceMin) }
    /// 0 at the bottom edge, 1 at the top.
    func yFraction(_ size: Double) -> Double { (size - sizeMin) / (sizeMax - sizeMin) }
    func price(atX fraction: Double) -> Double { priceMin + (priceMax - priceMin) * fraction }

    /// Aims for one price label per 120 points, spaced further apart when the labels are long.
    func priceAxis(width: Double, digits: Int) -> GridTicks.PriceAxis {
        let label = Double(DepthFormat.price(priceMax, digits: digits).count) * 7.5 + 40
        return GridTicks.priceAxis(min: priceMin, max: priceMax, targetCount: min(max(Int(width / max(label, 120)), 1), 14))
    }

    func sizeAxis(height: Double) -> GridTicks.PriceAxis {
        GridTicks.priceAxis(min: 0, max: plotTop, targetCount: min(max(Int(height / 64), 2), 14))
    }

    /// The same picture to within a fraction of a pixel.
    func looksLike(_ other: DepthFrame) -> Bool {
        let price = (priceMax - priceMin) * 2e-5, size = (sizeMax - sizeMin) * 2e-5
        return bookID == other.bookID && progress == other.progress
            && abs(priceMin - other.priceMin) <= price && abs(priceMax - other.priceMax) <= price
            && abs(sizeMin - other.sizeMin) <= size && abs(sizeMax - other.sizeMax) <= size
    }
}

/// Hands frames from the render thread to the SwiftUI labels, which redraw only when the picture changed.
final class DepthFrameState: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DepthFrame?
    private var observer: (@MainActor @Sendable () -> Void)?
    private var notificationPending = false
    private(set) var notificationsSent = 0

    var frame: DepthFrame? {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    /// Called on the main actor after a change; at most one call is queued at a time.
    func observe(_ handler: (@MainActor @Sendable () -> Void)?) {
        lock.lock(); observer = handler; lock.unlock()
    }

    func set(_ frame: DepthFrame) {
        lock.lock()
        if let value, value.looksLike(frame) { lock.unlock(); return }
        value = frame
        let notify = observer != nil && !notificationPending
        if notify { notificationPending = true; notificationsSent += 1 }
        lock.unlock()
        guard notify else { return }
        DispatchQueue.main.async { [self] in
            lock.lock()
            notificationPending = false
            let handler = observer
            lock.unlock()
            MainActor.assumeIsolated { handler?() }
        }
    }
}
