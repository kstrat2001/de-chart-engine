import DEChartEngine
import Foundation
import Observation

/// Everything about how the chart looks: series, effect settings, viewport and capture options.
@Observable
@MainActor
final class LookModel {
    var series: ChartSeries
    var effects: ChartEffects
    var presetName: String?
    var viewport = ChartViewport(visibleCount: 140)
    var showsEffectsPanel: Bool
    /// Hides the toolbar, panel and price labels for clean screen capture.
    var cleanCapture: Bool
    var showsCaptions: Bool
    /// Frame timing HUD (--perf or Cmd-Shift-P).
    var showsPerfHUD: Bool
    /// The order book's depth chart under the candles (--depth or Cmd-D).
    var showsDepth: Bool
    /// The panel section to scroll to ("top" or an effect id). The showcase sets it as the tour moves between effects.
    var focusSection: String?
    var caption: String?
    /// Presets loaded from files during this session.
    var customPresets: [ChartPreset] = []

    init(launch: LaunchOptions) {
        let preset = launch.preset ?? .classic
        series = launch.series ?? preset.series ?? .candles
        effects = preset.effects
        presetName = preset.name
        showsEffectsPanel = launch.showsEffects
        focusSection = launch.panelSection
        cleanCapture = launch.clean
        showsPerfHUD = launch.perf
        showsDepth = launch.depth
        showsCaptions = launch.captions
    }

    /// Built-in presets followed by loaded ones. A loaded preset with a built-in name replaces it in the list,
    /// so every entry's id (its name) stays unique.
    var allPresets: [ChartPreset] {
        ChartPreset.builtIn.map { builtIn in customPresets.first { $0.name == builtIn.name } ?? builtIn }
            + customPresets.filter { custom in !ChartPreset.builtIn.contains { $0.name == custom.name } }
    }

    var style: ChartStyle {
        var style = ChartStyle()
        style.showsPriceLabels = !cleanCapture
        style.showsTimeLabels = !cleanCapture
        return style
    }

    func apply(_ preset: ChartPreset) {
        effects = preset.effects
        if let series = preset.series { self.series = series }
        presetName = preset.name
    }

    func currentPreset(named name: String) -> ChartPreset {
        ChartPreset(name: name, series: series, effects: effects)
    }

    func load(_ preset: ChartPreset) {
        customPresets.removeAll { $0.name == preset.name }
        customPresets.append(preset)
        apply(preset)
    }

    /// Marks the look as edited (no longer exactly a named preset).
    func edited() {
        presetName = nil
    }
}
