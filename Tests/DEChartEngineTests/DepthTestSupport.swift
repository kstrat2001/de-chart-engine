import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
@testable import DEChartEngine

/// Books and offscreen pictures for the depth chart's tests.
enum DepthSample {
    static func level(_ price: Double, _ size: Double) -> OrderBookLevel { OrderBookLevel(price: price, size: size) }

    static func book(bids: [(Double, Double)], asks: [(Double, Double)]) -> OrderBookSnapshot {
        OrderBookSnapshot(time: Date(timeIntervalSince1970: 0), bids: bids.map { level($0.0, $0.1) }, asks: asks.map { level($0.0, $0.1) })
    }

    /// Repeatable noise in 0..<1.
    static func noise(_ i: Int, _ salt: Int = 0) -> Double {
        var z = UInt64(bitPattern: Int64(i &* 7_919 &+ salt &* 104_729)) &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }

    /// A plausible book: thin at the touch, thicker further out, walls at round prices, some prices empty.
    static func realistic(mid: Double = 47_012.5, tick: Double = 1, levels: Int = 20, salt: Int = 0) -> OrderBookSnapshot {
        func side(_ sign: Double) -> [OrderBookLevel] {
            var result: [OrderBookLevel] = []
            var i = 0
            while result.count < levels {
                let price = (mid / tick + sign * (Double(i) + 0.5)).rounded() * tick
                let key = Int((price / tick).rounded())
                i += 1
                if noise(key, 1) < 0.18, i > 1 { continue }
                let growth = 0.35 + 1.4 * min(Double(i) / Double(max(levels, 1)), 1)
                let wall = key % 10 == 0 ? 4.0 : noise(key, 2) > 0.93 ? 6 : 1
                result.append(level(price, (pow(noise(key, 3), 2.2) * 3.2 + 0.05 + 0.2 * noise(key, 10 + salt)) * growth * wall))
            }
            return result
        }
        return OrderBookSnapshot(time: Date(timeIntervalSince1970: Double(salt)), bids: side(-1), asks: side(1))
    }
}

@MainActor
enum DepthPicture {
    /// The chart with its labels, as the view shows it.
    static func image(_ renderer: DepthChartRenderer, points: CGSize, scale: CGFloat = 2, pointer: CGPoint? = nil,
                      time: Double = 0, animated: Bool = false) -> CGImage? {
        let state = renderer.frameState ?? DepthFrameState()
        renderer.frameState = state
        guard let chart = renderer.snapshot(width: Int(points.width * scale), height: Int(points.height * scale), scale: Float(scale),
                                            time: time, animated: animated) else { return nil }
        guard let frame = state.frame else { return chart }
        let labels = ImageRenderer(content: DepthOverlay(frame: frame, style: renderer.style, size: points, pointer: pointer)
            .frame(width: points.width, height: points.height).environment(\.colorScheme, .dark))
        labels.scale = scale
        guard let overlay = labels.cgImage,
              let context = CGContext(data: nil, width: chart.width, height: chart.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: chart.width, height: chart.height)
        context.draw(chart, in: bounds)
        context.draw(overlay, in: bounds)
        return context.makeImage()
    }

    static func write(_ image: CGImage, to url: URL) {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }

    /// Where to write pictures for a person to look at; nil (the default) writes none.
    static let directory = ProcessInfo.processInfo.environment["DECHART_DEPTH_PICTURES"].map { URL(fileURLWithPath: $0, isDirectory: true) }
}
