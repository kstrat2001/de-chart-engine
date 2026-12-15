import Foundation
import simd

/// A parameter value. JSON form: a number, a boolean, or `[r, g, b, a]` for a color.
public enum EffectValue: Sendable, Equatable, Codable {
    case float(Float)
    case toggle(Bool)
    case color(SIMD4<Float>)

    public var floatValue: Float? { if case .float(let v) = self { v } else { nil } }
    public var boolValue: Bool? { if case .toggle(let v) = self { v } else { nil } }
    public var colorValue: SIMD4<Float>? { if case .color(let v) = self { v } else { nil } }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let b = try? container.decode(Bool.self) {
            self = .toggle(b)
        } else if let f = try? container.decode(Float.self) {
            self = .float(f)
        } else {
            let c = try container.decode([Float].self)
            guard c.count == 3 || c.count == 4 else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "color needs 3 or 4 components")
            }
            self = .color(SIMD4(c[0], c[1], c[2], c.count == 4 ? c[3] : 1))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .float(let v): try container.encode(v)
        case .toggle(let v): try container.encode(v)
        case .color(let c): try container.encode([c.x, c.y, c.z, c.w])
        }
    }
}

/// One named, typed parameter an editor can show and a preset can store.
public struct EffectParameter: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        case float, toggle, color
    }

    /// Stable key used in presets.
    public var key: String
    public var name: String
    public var kind: Kind
    public var defaultValue: EffectValue
    /// Range for `.float` parameters.
    public var min: Float?
    public var max: Float?
    /// One-line description, suitable for a tooltip.
    public var help: String

    public var id: String { key }

    public init(key: String, name: String, kind: Kind, defaultValue: EffectValue, min: Float? = nil, max: Float? = nil, help: String) {
        self.key = key
        self.name = name
        self.kind = kind
        self.defaultValue = defaultValue
        self.min = min
        self.max = max
        self.help = help
    }

    public static func float(_ key: String, _ name: String, default value: Float, range: ClosedRange<Float>, help: String) -> EffectParameter {
        EffectParameter(key: key, name: name, kind: .float, defaultValue: .float(value), min: range.lowerBound, max: range.upperBound, help: help)
    }

    public static func toggle(_ key: String, _ name: String, default value: Bool, help: String) -> EffectParameter {
        EffectParameter(key: key, name: name, kind: .toggle, defaultValue: .toggle(value), help: help)
    }

    public static func color(_ key: String, _ name: String, default value: SIMD4<Float>, help: String) -> EffectParameter {
        EffectParameter(key: key, name: name, kind: .color, defaultValue: .color(value), help: help)
    }

    /// Returns `value` coerced to this parameter: the right kind, clamped to the range. Mismatches fall back to the default.
    public func sanitized(_ value: EffectValue?) -> EffectValue {
        switch (kind, value) {
        case (.float, .float(let v)?):
            guard v.isFinite else { return defaultValue }
            return .float(Swift.min(Swift.max(v, min ?? -.greatestFiniteMagnitude), max ?? .greatestFiniteMagnitude))
        case (.toggle, .toggle?):
            return value!
        case (.color, .color(let c)?):
            guard c.x.isFinite, c.y.isFinite, c.z.isFinite, c.w.isFinite else { return defaultValue }
            return .color(simd_clamp(c, SIMD4(repeating: 0), SIMD4(repeating: 1)))
        default:
            return defaultValue
        }
    }
}

/// Describes an effect (or a parameterized part of the chart) and its parameters.
/// Editors build their controls from this; presets store values by `id` and parameter `key`.
public struct EffectManifest: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String
    /// Whether the effect can be switched off. Base layers such as the line itself can't.
    public var toggleable: Bool
    public var enabledByDefault: Bool
    /// The parameter that sets how strongly the effect shows (for example a glow's intensity).
    /// Blending between presets fades it through zero when the effect is switched on or off.
    public var strengthKey: String?
    public var parameters: [EffectParameter]

    public init(id: String, name: String, summary: String, toggleable: Bool = true, enabledByDefault: Bool = true,
                strengthKey: String? = nil, parameters: [EffectParameter]) {
        self.id = id
        self.name = name
        self.summary = summary
        self.toggleable = toggleable
        self.enabledByDefault = enabledByDefault
        self.strengthKey = strengthKey
        self.parameters = parameters
    }

    public func parameter(_ key: String) -> EffectParameter? {
        parameters.first { $0.key == key }
    }
}

/// The current settings of one effect.
public struct EffectState: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var enabled: Bool
    public var values: [String: EffectValue]

    public init(id: String, enabled: Bool = true, values: [String: EffectValue] = [:]) {
        self.id = id
        self.enabled = enabled
        self.values = values
    }

    /// All parameters at their defaults.
    public init(manifest: EffectManifest) {
        self.init(id: manifest.id, enabled: manifest.enabledByDefault,
                  values: Dictionary(uniqueKeysWithValues: manifest.parameters.map { ($0.key, $0.defaultValue) }))
    }
}
