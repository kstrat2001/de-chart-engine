import Foundation
import simd

/// The engine's built-in effect manifests.
public enum EffectLibrary {
    /// The line series itself: width, color and area fill.
    public static let line = EffectManifest(
        id: "line",
        name: "Line",
        summary: "Line series appearance and area fill.",
        toggleable: false,
        parameters: [
            .float("width", "Width", default: 2, range: 0.5...12, help: "Line thickness in points."),
            .color("color", "Color", default: [0.35, 0.85, 1.0, 1.0], help: "Line color."),
            .toggle("fill", "Area fill", default: true, help: "Gradient fill under the line."),
            .float("fillOpacity", "Fill opacity", default: 0.3, range: 0...1, help: "Fill opacity right under the line."),
            .float("fillFade", "Fill fade", default: 1, range: 0...1, help: "How much the fill fades toward the bottom."),
        ])

    /// A soft glow around the line, evaluated from the line's distance field in the same pass.
    public static let glow = EffectManifest(
        id: "glow",
        name: "Glow",
        summary: "Soft light around the line.",
        strengthKey: "intensity",
        parameters: [
            .float("intensity", "Intensity", default: 0.9, range: 0...3, help: "Brightness of the glow."),
            .float("radius", "Radius", default: 10, range: 1...60, help: "Glow size in points."),
            .float("falloff", "Falloff", default: 1.4, range: 0.5...4, help: "Higher values give a tighter edge; lower values a wide haze."),
            .color("color", "Color", default: [0.30, 0.75, 1.0, 1.0], help: "Glow color."),
            .float("coreHeat", "Core heat", default: 0.35, range: 0...1, help: "Pushes the line's core toward white."),
            .float("pulseSpeed", "Pulse speed", default: 0, range: 0...3, help: "Waves per second traveling along the line."),
            .float("pulseAmount", "Pulse amount", default: 0, range: 0...1, help: "Strength of the traveling pulse."),
        ])

    /// Price and time gridlines drawn under the series.
    public static let grid = EffectManifest(
        id: "grid",
        name: "Grid",
        summary: "Price and time gridlines under the series.",
        strengthKey: "opacity",
        parameters: [
            .color("color", "Color", default: [0.62, 0.70, 0.82, 1.0], help: "Grid line color."),
            .float("opacity", "Opacity", default: 0.1, range: 0...1, help: "Brightness of regular lines."),
            .float("width", "Width", default: 0.5, range: 0.5...4, help: "Line thickness in points, rounded to whole pixels. 0.5 is one pixel on Retina displays."),
            .float("majorBoost", "Major emphasis", default: 0.5, range: 0...1, help: "Extra brightness for round prices and hour, day or month boundaries."),
            .toggle("dashed", "Dashed", default: false, help: "Draw dashed lines."),
            .float("dashLength", "Dash length", default: 4, range: 1...16, help: "Length of each dash and gap in points."),
            .toggle("horizontal", "Price lines", default: true, help: "Horizontal lines at round prices."),
            .toggle("vertical", "Time lines", default: true, help: "Vertical lines at hour, day or month boundaries."),
        ])

    /// The forming candle: eased toward each new price, a live-price line and its label.
    public static let live = EffectManifest(
        id: "live",
        name: "Live candle",
        summary: "The forming candle eases to each new price instead of jumping, with a last-price line and label.",
        parameters: [
            .float("smoothing", "Smoothing", default: 0.12, range: 0...0.6, help: "Seconds the forming candle takes to catch up with a new price. 0 jumps straight to it."),
            .float("pulse", "Pulse", default: 0.25, range: 0...1, help: "Brightens the forming candle in a slow pulse."),
            .float("pulseSpeed", "Pulse speed", default: 1.2, range: 0.2...4, help: "Pulses per second."),
            .toggle("priceLine", "Price line", default: true, help: "Dashed line across the chart at the last price, green or red by direction."),
            .float("lineOpacity", "Line opacity", default: 0.6, range: 0...1, help: "Brightness of the last-price line."),
            .toggle("label", "Price label", default: true, help: "Last price on the right edge."),
            .float("axisSmoothing", "Axis smoothing", default: 0.35, range: 0...1.5, help: "Seconds the price axis takes to settle when a new high or low appears. 0 jumps straight to it."),
        ])

    /// TradingView-style bottom volume histogram auto-scaled to the visible range.
    public static let volume = EffectManifest(
        id: "volume",
        name: "Volume",
        summary: "Bottom volume bars scaled to the visible range.",
        strengthKey: "opacity",
        parameters: [
            .float("height", "Height", default: VolumeStyle.defaultHeightFraction, range: 0.05...0.45,
                   help: "Fraction of the chart height used by the tallest visible volume bar."),
            .float("opacity", "Opacity", default: VolumeStyle.defaultOpacity, range: 0...1,
                   help: "Transparency of the volume bars."),
        ])

    /// Interactive pointer crosshair with price/time axis pills and top-left OHLCV readout.
    public static let crosshair = EffectManifest(
        id: "crosshair",
        name: "Crosshair",
        summary: "Interactive crosshair lines and OHLCV readout.",
        parameters: [
            .toggle("readout", "OHLCV bar", default: true,
                    help: "Show the top-left OHLCV and volume readout."),
            .float("opacity", "Line opacity", default: 0.45, range: 0.1...1,
                   help: "Opacity of the dashed crosshair lines."),
        ])

    public static let builtIn: [EffectManifest] = [line, glow, grid, live, volume, crosshair, heatmap]

    public static func manifest(_ id: String) -> EffectManifest? {
        builtIn.first { $0.id == id }
    }
}

/// Effect settings for a chart: one `EffectState` per manifest, in manifest order.
/// Values are always sanitized against the manifests, so out-of-range or unknown input is safe.
public struct ChartEffects: Sendable, Equatable, Codable {
    public private(set) var states: [EffectState]
    /// Manifests these settings were built from (built-in by default, or custom ones passed to the initializer).
    /// Not encoded: decoded settings use the built-in manifests.
    public private(set) var manifests: [EffectManifest] = EffectLibrary.builtIn

    private func manifest(_ id: String) -> EffectManifest? {
        manifests.first { $0.id == id }
    }

    public static let standard = ChartEffects(states: [])

    /// Builds settings from `states`, filling missing effects and values with defaults and clamping the rest.
    /// If two manifests share an id, the first is used.
    public init(states: [EffectState], manifests: [EffectManifest] = EffectLibrary.builtIn) {
        var ids: Set<String> = []
        let manifests = manifests.filter { ids.insert($0.id).inserted }
        self.manifests = manifests
        self.states = manifests.map { manifest in
            let given = states.first { $0.id == manifest.id }
            var state = EffectState(manifest: manifest)
            if let given {
                state.enabled = manifest.toggleable ? given.enabled : true
                for parameter in manifest.parameters {
                    state.values[parameter.key] = parameter.sanitized(given.values[parameter.key])
                }
            }
            return state
        }
    }

    /// The same settings with room for `custom` effects, such as a chart shader's. Effects that weren't there start at
    /// their defaults. An effect that was there keeps its values, clamped to the new manifest; built-in ones don't change.
    ///
    /// ```swift
    /// var effects = ChartPreset.neon.effects.adding(shaders.map(\.manifest))
    /// effects.set(.float(0.6), "bloom", "intensity")
    /// ```
    public func adding(_ custom: [EffectManifest]) -> ChartEffects {
        let custom = custom.filter { EffectLibrary.manifest($0.id) == nil }
        guard !custom.isEmpty else { return self }
        var merged = manifests.map { old in custom.first { $0.id == old.id } ?? old }
        merged += custom.filter { new in !manifests.contains { $0.id == new.id } }
        return ChartEffects(states: states, manifests: merged)
    }

    /// `adding`, for blending: effects of `other` that these settings don't know are switched off.
    private func matching(_ other: ChartEffects) -> ChartEffects {
        let missing = other.manifests.filter { m in !manifests.contains { $0.id == m.id } }
        guard !missing.isEmpty else { return self }
        let off = missing.map { EffectState(id: $0.id, enabled: false) }
        return ChartEffects(states: states + off, manifests: manifests + missing)
    }

    public init(from decoder: any Decoder) throws {
        self.init(states: try [EffectState](from: decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        try states.encode(to: encoder)
    }

    public subscript(id: String) -> EffectState? {
        states.first { $0.id == id }
    }

    public func isEnabled(_ id: String) -> Bool {
        self[id]?.enabled ?? false
    }

    public mutating func setEnabled(_ enabled: Bool, _ id: String) {
        guard let i = states.firstIndex(where: { $0.id == id }),
              manifest(id)?.toggleable ?? true else { return }
        states[i].enabled = enabled
    }

    public func value(_ id: String, _ key: String) -> EffectValue? {
        guard let parameter = manifest(id)?.parameter(key) else { return self[id]?.values[key] }
        return parameter.sanitized(self[id]?.values[key])
    }

    public func float(_ id: String, _ key: String) -> Float { value(id, key)?.floatValue ?? 0 }
    public func bool(_ id: String, _ key: String) -> Bool { value(id, key)?.boolValue ?? false }
    public func color(_ id: String, _ key: String) -> SIMD4<Float> { value(id, key)?.colorValue ?? SIMD4(1, 1, 1, 1) }

    /// Sets a value, clamped to the manifest. Unknown effects or keys are ignored.
    public mutating func set(_ value: EffectValue, _ id: String, _ key: String) {
        guard let i = states.firstIndex(where: { $0.id == id }),
              let parameter = manifest(id)?.parameter(key) else { return }
        states[i].values[key] = parameter.sanitized(value)
    }

    /// Linear blend between two settings, for animating presets. Toggles and enabled flags switch at the midpoint;
    /// an effect fading in or out that has a `strengthKey` (glow, grid) is blended through zero strength so it doesn't pop.
    /// An effect only one side knows counts as switched off on the other.
    public static func interpolate(_ a: ChartEffects, _ b: ChartEffects, _ t: Float) -> ChartEffects {
        let t = min(max(t, 0), 1)
        let a = a.matching(b), b = b.matching(a)
        var result = t < 0.5 ? a : b
        for manifest in a.manifests {
            let aOn = a.isEnabled(manifest.id), bOn = b.isEnabled(manifest.id)
            for parameter in manifest.parameters {
                guard let va = a.value(manifest.id, parameter.key), let vb = b.value(manifest.id, parameter.key) else { continue }
                var blended: EffectValue = t < 0.5 ? va : vb
                switch (va, vb) {
                case (.float(var x), .float(var y)):
                    // Off on both sides stays as it is, or a blend would leave the strength at zero for good.
                    if manifest.toggleable && parameter.key == manifest.strengthKey && (aOn || bOn) {
                        if !aOn { x = 0 }
                        if !bOn { y = 0 }
                    }
                    blended = .float(x + (y - x) * t)
                case (.color(let x), .color(let y)):
                    blended = .color(simd_mix(x, y, SIMD4(repeating: t)))
                default:
                    break
                }
                result.set(blended, manifest.id, parameter.key)
            }
            if manifest.toggleable, manifest.strengthKey != nil { result.setEnabled(aOn || bOn, manifest.id) }
        }
        return result
    }
}
