import Foundation
import Testing
@testable import DEChartEngine

@Suite struct EffectsTests {
    @Test func standardEffectsUseManifestDefaults() {
        let effects = ChartEffects.standard
        #expect(effects.states.map(\.id) == EffectLibrary.builtIn.map(\.id))
        for manifest in EffectLibrary.builtIn {
            #expect(effects.isEnabled(manifest.id) == manifest.enabledByDefault)
            for parameter in manifest.parameters {
                #expect(effects.value(manifest.id, parameter.key) == parameter.defaultValue)
            }
        }
    }

    @Test func manifestsAreWellFormed() {
        for manifest in EffectLibrary.builtIn {
            #expect(Set(manifest.parameters.map(\.key)).count == manifest.parameters.count)
            for p in manifest.parameters where p.kind == .float {
                let lo = try! #require(p.min), hi = try! #require(p.max), v = try! #require(p.defaultValue.floatValue)
                #expect(lo < hi && (lo...hi).contains(v))
            }
        }
    }

    @Test func setClampsAndIgnoresUnknown() {
        var effects = ChartEffects.standard
        effects.set(.float(99), "glow", "intensity")
        #expect(effects.float("glow", "intensity") == 3)
        effects.set(.float(-5), "line", "width")
        #expect(effects.float("line", "width") == 0.5)
        effects.set(.toggle(true), "glow", "radius") // wrong kind: falls back to default
        #expect(effects.float("glow", "radius") == EffectLibrary.glow.parameter("radius")!.defaultValue.floatValue)
        effects.set(.float(1), "nope", "x")
        #expect(effects["nope"] == nil)
        effects.setEnabled(false, "line") // the line can't be switched off
        #expect(effects.isEnabled("line"))
    }

    @Test func presetRoundTripsThroughJSON() throws {
        var effects = ChartEffects.standard
        effects.set(.float(1.7), "glow", "intensity")
        effects.set(.color([0.1, 0.2, 0.3, 1]), "line", "color")
        effects.set(.toggle(false), "line", "fill")
        effects.setEnabled(false, "glow")
        let preset = ChartPreset(name: "Test", series: .candlesAndLine, effects: effects)
        let data = try preset.jsonData()
        let decoded = try ChartPreset(jsonData: data)
        #expect(decoded == preset)
        #expect(decoded.effects.float("glow", "intensity") == 1.7)
        #expect(decoded.effects.isEnabled("glow") == false)
        #expect(decoded.series == .candlesAndLine)

        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"format\" : \"dechart.preset\""))
        #expect(json.contains("\"series\" : ["))
    }

    @Test func handWrittenPresetIsSanitized() throws {
        let json = """
        {
          "format": "dechart.preset", "version": 1, "name": "Hand",
          "effects": [
            { "id": "glow", "enabled": true, "values": { "intensity": 50, "color": [1, 0, 0], "unknown": 3 } },
            { "id": "mystery", "enabled": true, "values": {} }
          ]
        }
        """
        let preset = try ChartPreset(jsonData: Data(json.utf8))
        #expect(preset.series == nil)
        #expect(preset.effects.float("glow", "intensity") == 3)
        #expect(preset.effects.color("glow", "color") == SIMD4(1, 0, 0, 1))
        #expect(preset.effects["line"] != nil) // missing effects get defaults
        #expect(preset.effects["mystery"] == nil)
        #expect(preset.effects["glow"]?.values["unknown"] == nil)
    }

    @Test func rejectsForeignOrNewerPresets() {
        #expect(throws: ChartPreset.PresetError.wrongFormat("other")) {
            try ChartPreset(jsonData: Data(#"{"format":"other","version":1,"name":"x","effects":[]}"#.utf8))
        }
        #expect(throws: ChartPreset.PresetError.unsupportedVersion(99)) {
            try ChartPreset(jsonData: Data(#"{"format":"dechart.preset","version":99,"name":"x","effects":[]}"#.utf8))
        }
    }

    @Test func builtInPresetsRoundTrip() throws {
        for preset in ChartPreset.builtIn {
            #expect(try ChartPreset(jsonData: preset.jsonData()) == preset)
        }
    }

    /// Apps pass the initializer as a function, which a defaulted extra parameter would break.
    @Test func presetsLoadThroughAFunctionReference() throws {
        let files = try ChartPreset.builtIn.map { try $0.jsonData() }
        #expect(try files.map(ChartPreset.init(jsonData:)) == ChartPreset.builtIn)
    }

    @Test func interpolationBlendsAndFadesGlow() {
        let a = ChartPreset.minimal.effects   // glow off
        let b = ChartPreset.neon.effects
        let mid = ChartEffects.interpolate(a, b, 0.5)
        let wa = a.float("line", "width"), wb = b.float("line", "width")
        #expect(abs(mid.float("line", "width") - (wa + wb) / 2) < 1e-5)
        #expect(mid.isEnabled("glow"))
        #expect(abs(mid.float("glow", "intensity") - b.float("glow", "intensity") / 2) < 1e-5)
        #expect(ChartEffects.interpolate(a, b, 0) == a.withGlowEnabledFor(b))
        #expect(ChartEffects.interpolate(a, b, 1).float("glow", "intensity") == b.float("glow", "intensity"))
    }

    @Test func gridSettingsRoundTripInPresets() throws {
        var effects = ChartEffects.standard
        effects.set(.color([0.2, 0.4, 0.6, 1]), "grid", "color")
        effects.set(.float(0.33), "grid", "opacity")
        effects.set(.toggle(true), "grid", "dashed")
        effects.set(.toggle(false), "grid", "vertical")
        let preset = ChartPreset(name: "Grid", series: .line, effects: effects)
        let data = try preset.jsonData()
        let decoded = try ChartPreset(jsonData: data)
        #expect(decoded == preset)
        #expect(decoded.effects.float("grid", "opacity") == 0.33)
        #expect(decoded.effects.bool("grid", "dashed") && !decoded.effects.bool("grid", "vertical"))
        #expect(String(decoding: data, as: UTF8.self).contains("\"id\" : \"grid\""))
    }

    @Test func presetsWithoutAGridGetDefaults() throws {
        let json = #"{"format":"dechart.preset","version":1,"name":"Old","effects":[{"id":"glow","enabled":false,"values":{}}]}"#
        let preset = try ChartPreset(jsonData: Data(json.utf8))
        #expect(preset.effects.isEnabled("grid"))
        #expect(preset.effects.float("grid", "opacity") == EffectLibrary.grid.parameter("opacity")!.defaultValue.floatValue)
        // Out-of-range values are clamped.
        let wild = #"{"format":"dechart.preset","version":1,"name":"W","effects":[{"id":"grid","enabled":true,"values":{"opacity":9,"width":0}}]}"#
        let clamped = try ChartPreset(jsonData: Data(wild.utf8))
        #expect(clamped.effects.float("grid", "opacity") == 1 && clamped.effects.float("grid", "width") == 0.5)
    }

    @Test func builtInPresetsStyleTheGrid() {
        for preset in ChartPreset.builtIn { #expect(preset.effects["grid"] != nil) }
        #expect(ChartPreset.synthwave.effects.bool("grid", "dashed"))
        #expect(!ChartPreset.minimal.effects.bool("grid", "vertical"))
        #expect(ChartPreset.neon.effects.float("grid", "opacity") < ChartPreset.synthwave.effects.float("grid", "opacity"))
    }

    @Test func gridFadesThroughZeroWhenSwitchedOn() {
        var off = ChartPreset.neon.effects
        off.setEnabled(false, "grid")
        let on = ChartPreset.neon.effects
        let mid = ChartEffects.interpolate(off, on, 0.5)
        #expect(mid.isEnabled("grid"))
        #expect(abs(mid.float("grid", "opacity") - on.float("grid", "opacity") / 2) < 1e-6)
    }

    /// Blending two looks that both have an effect off must not leave its strength at zero: switching it on would show nothing.
    @Test func interpolationKeepsTheStrengthOfAnEffectThatIsOffOnBothSides() {
        let a = ChartPreset.classic.effects, b = ChartPreset.minimal.effects // glow and heatmap off in both
        for t: Float in [0, 0.5, 1] {
            let blended = ChartEffects.interpolate(a, b, t)
            #expect(!blended.isEnabled("glow") && blended.float("glow", "intensity") > 0)
            #expect(!blended.isEnabled("heatmap") && blended.float("heatmap", "opacity") > 0)
        }
    }

    @Test func seriesEncodesAsNames() throws {
        let data = try JSONEncoder().encode(ChartSeries.candlesAndLine)
        #expect(String(decoding: data, as: UTF8.self) == #"["candles","line"]"#)
        #expect(try JSONDecoder().decode(ChartSeries.self, from: Data(#"["line"]"#.utf8)) == .line)
    }
}

private extension ChartEffects {
    /// `interpolate` keeps glow enabled (at zero intensity) while fading between on and off.
    func withGlowEnabledFor(_ other: ChartEffects) -> ChartEffects {
        var copy = self
        if other.isEnabled("glow") {
            copy.setEnabled(true, "glow")
            copy.set(.float(0), "glow", "intensity")
        }
        return copy
    }
}
