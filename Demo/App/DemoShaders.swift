import DEChartEngine
import Foundation
import simd

/// The demo's custom effects. Each is a manifest and one Metal function in Shaders/, all off until switched on in the
/// effects panel or by one of the looks below. They draw in this order.
enum DemoShaders {
    static let all: [ChartShader] = [
        make("aurora", "Aurora", "Northern lights behind the chart, colored by the live candle.", strength: "intensity", [
            .float("intensity", "Intensity", default: 1, range: 0...2, help: "Brightness of the lights."),
            .float("speed", "Speed", default: 1, range: 0...4, help: "How fast the curtains drift."),
            .float("follow", "Follow price", default: 0.7, range: 0...1, help: "How much the lights rise and fall with the last price."),
            .color("up", "Up", default: [0.10, 0.85, 0.55, 1], help: "Color while the newest candle is up."),
            .color("down", "Down", default: [0.95, 0.25, 0.35, 1], help: "Color while the newest candle is down."),
            .color("crown", "Crown", default: [0.36, 0.22, 0.98, 1], help: "Color of the upper ends."),
        ]),
        make("bloom", "Bloom", "Light spilling from the bright parts of the chart.", strength: "intensity", reads: .frame, [
            .float("intensity", "Intensity", default: 1.1, range: 0...3, help: "Strength of the spilled light."),
            .float("threshold", "Threshold", default: 0.45, range: 0...1, help: "How bright a part must be to shine."),
            .float("radius", "Radius", default: 36, range: 4...120, help: "How far the light reaches, in points."),
        ]),
        make("aberration", "Price lens", "Splits colors around the last price.", strength: "amount", reads: .frame, [
            .float("amount", "Amount", default: 4, range: 0...20, help: "Width of the color split in points."),
            .float("radius", "Radius", default: 150, range: 20...500, help: "Size of the affected area in points."),
            .float("reactive", "Reactive", default: 0.5, range: 0...1, help: "How much the split depends on the size of the live candle."),
        ]),
        make("crt", "CRT", "A slightly curved tube with scanlines.", reads: .frame, [
            .float("curvature", "Curvature", default: 0.25, range: 0...1, help: "Bend of the tube. Axis labels stay straight, so keep it low."),
            .float("scanlines", "Scanlines", default: 0.45, range: 0...1, help: "Depth of the dark lines."),
            .float("mask", "Mask", default: 0.3, range: 0...1, help: "Red, green and blue stripes."),
            .float("bleed", "Bleed", default: 0.8, range: 0...4, help: "Color fringes toward the sides, in points."),
            .float("glow", "Glow", default: 0.25, range: 0...1, help: "Haze of the phosphor."),
            .float("vignette", "Vignette", default: 0.6, range: 0...1, help: "Darker corners."),
        ]),
    ]

    static let manifests = all.map(\.manifest)

    /// Every preset the demo offers.
    static let allPresets = ChartPreset.builtIn + presets

    /// Looks that show the effects, listed after the engine's own presets.
    static let presets: [ChartPreset] = [
        look("Aurora", .candles, on: ["aurora", "bloom"], [
            "bloom": ["intensity": .float(0.45), "radius": .float(28)],
            "grid": ["opacity": .float(0.05)],
        ]),
        look("Bloom", .candles, on: ["bloom"], ["grid": ["opacity": .float(0.07)]]),
        look("Price Lens", .candles, on: ["aberration", "bloom"], ["bloom": ["intensity": .float(0.6)]]),
        look("CRT", .candles, on: ["crt"], ["grid": ["opacity": .float(0.14), "color": .color([0.45, 0.95, 0.75, 1])]]),
    ]

    private static func look(_ name: String, _ series: ChartSeries, on: [String], _ values: [String: [String: EffectValue]]) -> ChartPreset {
        var effects = ChartEffects.standard.adding(manifests)
        for id in on { effects.setEnabled(true, id) }
        for (id, values) in values { for (key, value) in values { effects.set(value, id, key) } }
        return ChartPreset(name: name, series: series, effects: effects)
    }

    private static func make(_ id: String, _ name: String, _ summary: String, strength: String? = nil, reads: ChartShader.Input = .pixel,
                             _ parameters: [EffectParameter]) -> ChartShader {
        let manifest = EffectManifest(id: id, name: name, summary: summary, enabledByDefault: false, strengthKey: strength, parameters: parameters)
        guard let url = Bundle.main.url(forResource: id, withExtension: "metal", subdirectory: "Shaders"),
              let shader = try? ChartShader(manifest: manifest, contentsOf: url, reads: reads) else {
            assertionFailure("Shaders/\(id).metal is missing from the app")
            return ChartShader(manifest: manifest, source: "", reads: reads)
        }
        return shader
    }
}

extension ChartView {
    /// The demo's effects, with their errors shown in the panel.
    func demoShaders(_ look: LookModel) -> ChartView {
        chartShaders(DemoShaders.all) { status in
            look.shaderErrors = Dictionary(status.compactMap { s in s.error.map { (s.effectID, $0.description) } }, uniquingKeysWith: { a, _ in a })
        }
    }
}
