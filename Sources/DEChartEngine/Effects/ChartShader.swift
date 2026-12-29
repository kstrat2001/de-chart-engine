import Foundation

/// A full-chart effect written by the app: a manifest that describes its parameters, and one Metal function.
///
/// The manifest works like a built-in one: values live in `ChartEffects`, are stored in presets, blend with
/// `ChartEffects.interpolate`, and editors can build controls from it. The function returns the new color of a pixel:
///
/// ```metal
/// float4 effect(float4 color, ChartInput in, Params p) {
///     float edge = smoothstep(p.size, 1.0, length(in.uv - 0.5) * 1.414);
///     color.rgb *= 1.0 - edge * p.amount;
///     return color;
/// }
/// ```
///
/// `color` is the chart drawn so far, premultiplied and in the drawable's sRGB values. `Params` is generated from
/// the manifest, one member per parameter key: a `float`, a `bool` for a toggle, or a `float4` for a color (straight
/// alpha). `ChartInput` holds:
///
/// | Member | Meaning |
/// |---|---|
/// | `float2 uv` | position from 0 to 1, from the top left |
/// | `float2 position` | position in pixels, from the top left |
/// | `float2 size` | chart size in pixels |
/// | `float scale` | pixels per point |
/// | `float time` | seconds, for animation |
/// | `float2 lastPrice` | pixel position of the newest price; may lie outside the chart |
/// | `float direction` | 1 when the newest candle is up, -1 when it is down, 0 without data |
/// | `float change` | the newest candle's close minus its open, as a signed fraction of the chart's height |
/// | `float4 background` | the chart's background color |
///
/// An effect that needs neighboring pixels is created with `reads: .frame` and takes a fourth argument:
///
/// ```metal
/// float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame)
/// ```
///
/// - `frame.sample(uv)` returns the chart at any position, filtered and clamped to the edges.
/// - `frame.blurred(uv, radius)` returns it blurred by about `radius` pixels, at the same cost for any radius.
///   Define `float4 prefilter(float4 color, ChartInput in, Params p)` to choose what gets blurred, for example
///   only the bright parts for a bloom. Without it the whole chart is blurred.
///
/// `discard_fragment()` leaves the pixel as it was. In `prefilter` it means no light.
///
/// Macros, constants and helper functions are fine in the source; function constants aren't, use a parameter instead.
///
/// The source is compiled and run on the GPU, so only register shaders you trust. A shader that loops for too long
/// can stall the display.
public struct ChartShader: Sendable, Equatable, Identifiable {
    /// What the function can read of the chart.
    public enum Input: String, Sendable {
        /// Only the color at its own pixel. Runs inside the chart's render pass, in tile memory.
        case pixel
        /// Any pixel of the finished chart. Adds a render pass, only while the effect is on.
        case frame
    }

    public var manifest: EffectManifest
    /// Metal Shading Language source that defines `effect`.
    public var source: String
    public var input: Input

    public var id: String { manifest.id }

    public init(manifest: EffectManifest, source: String, reads input: Input = .pixel) {
        self.manifest = manifest
        self.source = source
        self.input = input
    }

    /// Reads the source from a `.metal` file. Add the file as a resource that is copied, not compiled.
    public init(manifest: EffectManifest, contentsOf url: URL, reads input: Input = .pixel) throws {
        self.init(manifest: manifest, source: try String(contentsOf: url, encoding: .utf8), reads: input)
    }
}

/// Where a registered `ChartShader` stands. The chart draws without an effect until it is ready.
public struct ChartShaderStatus: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        case compiling
        case ready
        case failed(ChartShaderError)
    }

    /// The shader's position in the registered list. (Effect ids can repeat there by mistake.)
    public var id: Int
    public var effectID: String
    public var state: State

    public var error: ChartShaderError? { if case .failed(let error) = state { error } else { nil } }
}

/// Why a `ChartShader` can't be used. `description` is readable as is and lists lines of the shader's own source.
public struct ChartShaderError: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    public enum Reason: Sendable, Equatable {
        /// An earlier shader in the list has the same id. The earlier one is used.
        case duplicateID
        /// The id belongs to a built-in effect.
        case reservedID
        case invalidManifest
        case compileFailed
        /// The renderer has no usable GPU.
        case unavailable
    }

    public struct Diagnostic: Sendable, Equatable {
        /// Line in the shader's source, from 1. `nil` when the problem isn't in one place.
        public var line: Int?
        public var column: Int?
        public var message: String
    }

    public var effectID: String
    public var effectName: String
    public var reason: Reason
    public var diagnostics: [Diagnostic]

    public var description: String {
        let lines = diagnostics.map { d in d.line.map { "line \($0): \(d.message)" } ?? d.message }
        return "Effect \"\(effectName)\" (\(effectID)): " + (lines.count == 1 ? lines[0] : lines.map { "\n  " + $0 }.joined())
    }

    public var errorDescription: String? { description }
}
