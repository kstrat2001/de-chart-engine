import CoreGraphics
import DEChartEngine
import Foundation
import Testing
@testable import DEChart

@MainActor
@Suite struct DemoShaderTests {
    private func renderer() async throws -> ChartRenderer {
        let renderer = ChartRenderer()
        try #require(renderer.isReady)
        renderer.candles = (0..<200).map { i in
            let base = 100 + 8 * sin(Double(i) / 9)
            return ChartCandle(time: Date(timeIntervalSince1970: Double(i) * 60), open: base, high: base + 2, low: base - 2,
                               close: base + (i.isMultiple(of: 3) ? -1.2 : 1.2), volume: 10)
        }
        renderer.shaders = DemoShaders.all
        for status in await renderer.prepareShaders() { #expect(status.state == .ready, "\(status.error?.description ?? "")") }
        return renderer
    }

    private func bytes(_ image: CGImage?) throws -> Data { try #require(image?.dataProvider?.data as Data?) }

    @Test func shadersShipAndCompile() async throws {
        #expect(DemoShaders.all.map(\.id) == ["aurora", "bloom", "aberration", "crt"])
        #expect(DemoShaders.all.allSatisfy { !$0.source.isEmpty })
        _ = try await renderer()
    }

    @Test func everyEffectShowsAndIsOffByDefault() async throws {
        let renderer = try await renderer()
        let plain = try bytes(renderer.snapshot(width: 400, height: 240))
        renderer.shaders = []
        #expect(try bytes(renderer.snapshot(width: 400, height: 240)) == plain)
        renderer.shaders = DemoShaders.all
        await renderer.prepareShaders()
        for shader in DemoShaders.all {
            var effects = ChartEffects.standard.adding(DemoShaders.manifests)
            effects.setEnabled(true, shader.id)
            renderer.effects = effects
            #expect(try bytes(renderer.snapshot(width: 400, height: 240)) != plain, "\(shader.id)")
        }
    }

    @Test func panelListsTheCustomEffectsForEveryPreset() {
        let look = LookModel(launch: LaunchOptions(arguments: []))
        let all = (EffectLibrary.builtIn + DemoShaders.manifests).map(\.id)
        #expect(look.effects.manifests.map(\.id) == all)
        for preset in look.allPresets {
            look.apply(preset)
            #expect(look.effects.manifests.map(\.id) == all)
        }
        look.apply(DemoShaders.presets[0])
        #expect(look.effects.isEnabled("aurora"))
        look.apply(.neon)
        #expect(!look.effects.isEnabled("aurora"))
        Showcase.apply(at: 0, to: look)
        #expect(look.effects.manifests.map(\.id) == all)
    }

    @Test func presetNamesAreUniqueAndLaunchable() {
        #expect(Set(DemoShaders.allPresets.map(\.name)).count == DemoShaders.allPresets.count)
        #expect(LaunchOptions(arguments: ["--preset", "aurora"]).preset?.name == "Aurora")
    }

    @Test func customLooksSurviveASaveAndLoad() throws {
        for preset in DemoShaders.presets {
            let loaded = try ChartPreset(jsonData: preset.jsonData(), manifests: DemoShaders.manifests)
            #expect(loaded.effects == preset.effects)
        }
    }
}
