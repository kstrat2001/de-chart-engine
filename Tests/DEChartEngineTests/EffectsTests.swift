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
