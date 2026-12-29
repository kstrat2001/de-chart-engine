import CoreGraphics
import Foundation
import Testing
@testable import DEChartEngine

/// Writes pictures to look at when DECHART_DEPTH_PICTURES names a folder; otherwise only checks that they render.
@MainActor @Suite struct DepthPictureTests {
    @Test func pictures() throws {
        let wide = CGSize(width: 900, height: 420)
        func save(_ name: String, _ book: OrderBookSnapshot, _ effects: ChartEffects = .depth, size: CGSize? = nil, pointer: CGPoint? = nil,
                  range: Double? = nil, labels: Bool = true) throws {
            let renderer = DepthChartRenderer()
            try #require(renderer.isReady, "\(renderer.setupError ?? "?")")
            renderer.book = book
            renderer.effects = effects
            renderer.visibleRange = range
            renderer.style.showsLabels = labels
            let image = try #require(DepthPicture.image(renderer, points: size ?? wide, pointer: pointer))
            if let directory = DepthPicture.directory { DepthPicture.write(image, to: directory.appendingPathComponent("\(name).png")) }
        }
        if let directory = DepthPicture.directory {
            for (name, effects) in [("depth", ChartEffects.depth), ("neon", ChartPreset.neon.effects)] {
                for exact in [false, true] {
                    let renderer = DepthChartRenderer()
                    renderer.effects = effects
                    renderer.book = DepthSample.realistic(tick: 0.1, levels: 5_000)
                    if exact { renderer.core.drawEveryLevel() }
                    DepthPicture.write(try #require(renderer.snapshot(width: 1_200, height: 600)), to: directory.appendingPathComponent("grouped-\(name)-\(exact).png"))
                }
            }
        }
        let twenty = DepthSample.realistic()
        try save("20-standard", twenty)
        try save("20-neon-hover", twenty, ChartPreset.neon.effects, pointer: CGPoint(x: 250, y: 200))
        try save("150-neon", DepthSample.realistic(levels: 150), ChartPreset.neon.effects)
        try save("5000-standard-hover", DepthSample.realistic(tick: 0.1, levels: 5_000), pointer: CGPoint(x: 700, y: 200))
        try save("phone", twenty, size: CGSize(width: 360, height: 240), pointer: CGPoint(x: 100, y: 100))
        try save("phone-idle", DepthSample.realistic(mid: 0.123455, tick: 0.00001), size: CGSize(width: 360, height: 240))
    }
}
