import DEChartEngine
import DEMarketData
import Foundation
import Testing
@testable import DEChart

@MainActor
@Suite struct ShowcaseTests {
    private func look() -> LookModel { LookModel(launch: LaunchOptions(arguments: [])) }

    @Test func stepsPointAtRealPanelSections() {
        let valid = Set((EffectLibrary.builtIn + DemoShaders.manifests).map(\.id) + [EffectsPanel.topID])
        for step in Showcase.steps {
            if let section = step.section { #expect(valid.contains(section), "\(step.caption): \(section)") }
            if let preset = step.preset { #expect(DemoShaders.allPresets.contains { $0.name == preset }) }
        }
        #expect(Showcase.totalDuration > 60)
    }

    @Test func animatedStepsMoveTheirControls() {
        for step in Showcase.steps {
            guard let animate = step.animate else { continue }
            var start = step.look, middle = step.look
            animate(&start, 0)
            animate(&middle, 0.5)
            #expect(start != middle, "\(step.caption) changes nothing in the panel")
        }
    }

    @Test func panelFollowsTheTour() {
        let look = look()
        var seen: [String] = []
        var t = 0.0
        while t < Showcase.totalDuration {
            Showcase.apply(at: t, to: look)
            if let section = look.focusSection, seen.last != section { seen.append(section) }
            t += 0.5
        }
        #expect(Set(seen) == Set(["top", "grid", "live", "heatmap", "line", "glow", "bloom", "aurora", "crt"]))
        // Preset steps show the preset name in the panel; the rest read as custom.
        Showcase.apply(at: Showcase.steps.prefix { $0.caption != "Presets: Ember" }.reduce(0) { $0 + $1.duration } + 3, to: look)
        #expect(look.presetName == "Ember")
        #expect(look.series == .line)
    }

    @Test func tourSlidesThePanelOpenUnlessCleanOrAlreadyOpen() {
        #expect(Showcase.shouldOpenPanel(look: look()))
        #expect(!Showcase.shouldOpenPanel(look: LookModel(launch: LaunchOptions(arguments: ["--clean"]))))
        #expect(!Showcase.shouldOpenPanel(look: LookModel(launch: LaunchOptions(arguments: ["--effects"]))))
        #expect(Showcase.panelDelay < Showcase.steps[0].duration)
    }

    @Test func startAndStopToggleRunning() {
        let model = ChartModel(sourceKind: .replay, makeSource: AppEnvironment.makeSource)
        let showcase = Showcase()
        let look = look()
        showcase.start(model: model, look: look)
        #expect(showcase.isRunning)
        showcase.stop(look: look)
        #expect(!showcase.isRunning && look.caption == nil)
    }
}

@MainActor
@Suite struct LaunchOptionsTests {
    @Test func panelOpensForEffectsAndSections() {
        #expect(!LaunchOptions(arguments: []).showsEffects)
        #expect(LaunchOptions(arguments: ["--effects"]).showsEffects)
        #expect(!LaunchOptions(arguments: ["--showcase"]).showsEffects) // the tour opens it itself
        #expect(LaunchOptions(arguments: ["--showcase", "--no-panel"]).noPanel)
        #expect(!LaunchOptions(arguments: ["--effects", "--no-panel"]).showsEffects)
        let grid = LaunchOptions(arguments: ["--panel-section", "grid"])
        #expect(grid.showsEffects && grid.panelSection == "grid")
        #expect(LookModel(launch: grid).focusSection == "grid")
    }

    @Test func parsesWindowSizeAndSource() {
        #expect(LaunchOptions(arguments: ["--window", "1280x720"]).windowSize == CGSize(width: 1280, height: 720))
        #expect(LaunchOptions(arguments: ["--window", "wide"]).windowSize == nil)
        #expect(LaunchOptions(arguments: ["--showcase"]).source == .replay)
        #expect(LaunchOptions(arguments: ["--series", "both", "--preset", "neon"]).series == .candlesAndLine)
        #expect(LaunchOptions(arguments: ["--preset", "NEON"]).preset?.name == "Neon")
    }

    @Test func perfFlagsShowTheHUD() {
        let perf = LaunchOptions(arguments: ["--perf", "--front"])
        #expect(perf.perf && perf.front)
        #expect(LookModel(launch: perf).showsPerfHUD)
        let plain = LaunchOptions(arguments: [])
        #expect(!plain.perf && !plain.front && !LookModel(launch: plain).showsPerfHUD)
    }

    @Test func cleanCaptureHidesLabels() {
        let clean = LookModel(launch: LaunchOptions(arguments: ["--clean"]))
        #expect(!clean.style.showsPriceLabels && !clean.style.showsTimeLabels)
        #expect(LookModel(launch: LaunchOptions(arguments: [])).style.showsTimeLabels)
    }
}
