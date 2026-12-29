import Foundation

/// A named look that can be saved as JSON and loaded in any app that uses the engine.
///
/// ```json
/// {
///   "format" : "dechart.preset",
///   "version" : 1,
///   "name" : "Neon",
///   "series" : ["line"],
///   "effects" : [
///     { "id" : "line", "enabled" : true, "values" : { "width" : 2.5, "color" : [0.2, 1, 0.9, 1], ... } },
///     { "id" : "glow", "enabled" : true, "values" : { "intensity" : 1.6, "radius" : 18, ... } }
///   ]
/// }
/// ```
public struct ChartPreset: Sendable, Equatable, Codable, Identifiable {
    public static let formatName = "dechart.preset"
    public static let currentVersion = 1

    public var format: String
    public var version: Int
    public var name: String
    /// Optional: which series the preset was designed for.
    public var series: ChartSeries?
    public var effects: ChartEffects

    public var id: String { name }

    public init(name: String, series: ChartSeries? = nil, effects: ChartEffects) {
        self.format = Self.formatName
        self.version = Self.currentVersion
        self.name = name
        self.series = series
        self.effects = effects
    }

    public enum PresetError: Error, Equatable {
        case wrongFormat(String)
        case unsupportedVersion(Int)
    }

    public init(jsonData: Data) throws {
        let preset = try JSONDecoder().decode(ChartPreset.self, from: jsonData)
        guard preset.format == Self.formatName else { throw PresetError.wrongFormat(preset.format) }
        guard (1...Self.currentVersion).contains(preset.version) else { throw PresetError.unsupportedVersion(preset.version) }
        self = preset
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

extension ChartPreset {
    private static func make(_ name: String, series: ChartSeries?, glowOn: Bool = true, gridOn: Bool = true, _ values: [String: [String: EffectValue]]) -> ChartPreset {
        let states = EffectLibrary.builtIn.map { manifest in
            EffectState(id: manifest.id, enabled: manifest.id == "glow" ? glowOn : manifest.id == "grid" ? gridOn : manifest.enabledByDefault, values: values[manifest.id] ?? [:])
        }
        return ChartPreset(name: name, series: series, effects: ChartEffects(states: states))
    }

    public static let classic = make("Classic", series: .candles, glowOn: false, [:])

    public static let neon = make("Neon", series: .line, [
        "line": ["width": .float(2.2), "color": .color([0.55, 1.0, 0.95, 1]), "fillOpacity": .float(0.22)],
        "glow": ["intensity": .float(1.5), "radius": .float(16), "falloff": .float(1.2),
                 "color": .color([0.0, 0.9, 1.0, 1]), "coreHeat": .float(0.6)],
        "grid": ["color": .color([0.30, 0.80, 0.90, 1]), "opacity": .float(0.07), "majorBoost": .float(0.6)],
    ])

    public static let ember = make("Ember", series: .line, [
        "line": ["width": .float(3), "color": .color([1.0, 0.62, 0.25, 1]), "fillOpacity": .float(0.35), "fillFade": .float(0.9)],
        "glow": ["intensity": .float(1.2), "radius": .float(22), "falloff": .float(1.0),
                 "color": .color([1.0, 0.35, 0.1, 1]), "coreHeat": .float(0.5), "pulseSpeed": .float(0.6), "pulseAmount": .float(0.35)],
        "grid": ["color": .color([1.0, 0.70, 0.45, 1]), "opacity": .float(0.06), "majorBoost": .float(0.6)],
    ])

    public static let synthwave = make("Synthwave", series: .candlesAndLine, [
        "line": ["width": .float(2.5), "color": .color([1.0, 0.35, 0.85, 1]), "fill": .toggle(false)],
        "glow": ["intensity": .float(0.8), "radius": .float(16), "falloff": .float(1.8),
                 "color": .color([0.75, 0.2, 1.0, 1]), "coreHeat": .float(0.4), "pulseSpeed": .float(1.0), "pulseAmount": .float(0.4)],
        "grid": ["color": .color([0.75, 0.30, 1.0, 1]), "opacity": .float(0.14), "width": .float(0.5), "dashed": .toggle(true),
                 "dashLength": .float(3), "majorBoost": .float(0.5)],
    ])

    public static let minimal = make("Minimal", series: .line, glowOn: false, [
        "line": ["width": .float(1.5), "color": .color([0.85, 0.88, 0.92, 1]), "fillOpacity": .float(0.12)],
        "grid": ["opacity": .float(0.05), "majorBoost": .float(0.3), "vertical": .toggle(false)],
    ])

    public static let builtIn: [ChartPreset] = [classic, neon, ember, synthwave, minimal]
}
