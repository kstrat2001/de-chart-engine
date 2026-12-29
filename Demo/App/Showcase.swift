import DEChartEngine
import Foundation
import Observation

/// A scripted, timed tour of every engine feature, for demo videos.
/// Runs on replay data, so every take is identical. Effect parameters animate smoothly between steps.
@Observable
@MainActor
final class Showcase {
    private(set) var isRunning = false
    @ObservationIgnored private var task: Task<Void, Never>?

    struct Step {
        var caption: String
        var duration: Double
        var series: ChartSeries
        var look: ChartEffects
        var visibleCount: Double
        /// Panel section to scroll to while this step plays.
        var section: String?
        /// Built-in preset the step shows, for the panel's preset menu.
        var preset: String?
        /// Extra animation on top of the step's look; `p` runs 0...1 over the step.
        var animate: ((inout ChartEffects, Double) -> Void)?
    }

    /// Seconds spent blending into each step's look and zoom.
    static let transition = 1.6
    /// Seconds into the tour before the effects panel slides open.
    static let panelDelay = 3.5

    /// The tour opens the panel unless it's already open, controls are hidden, or --no-panel was given.
    static func shouldOpenPanel(look: LookModel) -> Bool {
        !look.showsEffectsPanel && !look.cleanCapture && !AppEnvironment.launch.noPanel
    }

    static let steps: [Step] = {
        func with(_ preset: ChartPreset, _ edits: (inout ChartEffects) -> Void = { _ in }) -> ChartEffects {
            var effects = preset.effects
            edits(&effects)
            return effects
        }
        func custom(_ name: String) -> ChartEffects { DemoShaders.presets.first { $0.name == name }?.effects ?? .standard }
        let bare = with(.classic) { $0.setEnabled(false, "grid") }
        func wave(_ p: Double, cycles: Double = 1) -> Float { Float(0.5 - 0.5 * cos(p * cycles * 2 * .pi)) }

        return [
            Step(caption: "Metal 4 candlesticks", duration: 6, series: .candles, look: bare, visibleCount: 140, section: "top"),
            Step(caption: "Zoom", duration: 5, series: .candles, look: bare, visibleCount: 60),
            Step(caption: "Price and time grid", duration: 6, series: .candles, look: ChartPreset.classic.effects, visibleCount: 100, section: "grid"),
            Step(caption: "Grid style", duration: 7, series: .candles, look: ChartPreset.classic.effects, visibleCount: 90, section: "grid") { e, p in
                e.set(.float(0.08 + 0.22 * wave(p)), "grid", "opacity")
                e.set(.float(0.5 + 0.5 * wave(p)), "grid", "majorBoost")
                e.set(.color([0.62 - 0.3 * wave(p), 0.70 + 0.1 * wave(p), 0.82, 1]), "grid", "color")
                e.set(.toggle(p > 0.55), "grid", "dashed")
            },
            Step(caption: "Live candle", duration: 8, series: .candles, look: with(.classic) { $0.set(.float(0.25), "live", "smoothing") },
                 visibleCount: 48, section: "live") { e, p in
                // Slow easing at first, so the candle visibly grows and shrinks with each tick, then a fast, pulsing one.
                e.set(.float(0.45 - 0.37 * wave(p)), "live", "smoothing")
                e.set(.float(p > 0.5 ? 0.6 : 0), "live", "pulse")
            },
            Step(caption: "Order book heatmap", duration: 9, series: .candles, look: with(.classic) { $0.setEnabled(true, "heatmap") },
                 visibleCount: 110, section: "heatmap") { e, p in
                e.set(.float(2.3 + 1.5 * wave(p)), "heatmap", "contrast")
            },
            Step(caption: "Line over candles", duration: 5, series: .candlesAndLine,
                 look: with(.classic) { $0.setEnabled(false, "glow"); $0.set(.toggle(false), "line", "fill") }, visibleCount: 100, section: "line"),
            Step(caption: "Antialiased line", duration: 4, series: .line, look: ChartPreset.minimal.effects, visibleCount: 160, section: "line"),
            Step(caption: "Area fill", duration: 5, series: .line,
                 look: with(.minimal) { $0.set(.float(0.45), "line", "fillOpacity") }, visibleCount: 160, section: "line") { e, p in
                e.set(.float(0.2 + 0.8 * wave(p)), "line", "fillFade")
            },
            Step(caption: "Glow", duration: 5, series: .line, look: ChartPreset.neon.effects, visibleCount: 160, section: "glow"),
            Step(caption: "Glow radius", duration: 6, series: .line, look: ChartPreset.neon.effects, visibleCount: 150, section: "glow") { e, p in
                e.set(.float(8 + 40 * wave(p)), "glow", "radius")
            },
            Step(caption: "Falloff", duration: 5, series: .line, look: ChartPreset.neon.effects, visibleCount: 150, section: "glow") { e, p in
                e.set(.float(3.5 - 2.9 * wave(p)), "glow", "falloff")
            },
            Step(caption: "Line width", duration: 5, series: .line, look: ChartPreset.neon.effects, visibleCount: 140, section: "line") { e, p in
                e.set(.float(1 + 7 * wave(p)), "line", "width")
            },
            Step(caption: "Pulse", duration: 6, series: .line, look: ChartPreset.ember.effects, visibleCount: 140, section: "glow") { e, p in
                e.set(.float(0.3 + 1.5 * Float(p)), "glow", "pulseSpeed")
            },
            Step(caption: "Color", duration: 6, series: .line, look: ChartPreset.ember.effects, visibleCount: 140, section: "glow") { e, p in
                let t = wave(p)
                e.set(.color([1 - 0.8 * t, 0.4 + 0.5 * t, 0.2 + 0.8 * t, 1]), "glow", "color")
                e.set(.color([1, 0.7 + 0.3 * t, 0.3 + 0.7 * t, 1]), "line", "color")
            },
            Step(caption: "Glow over candles", duration: 7, series: .candlesAndLine, look: ChartPreset.synthwave.effects, visibleCount: 120, section: "glow"),
            Step(caption: "Presets: Neon", duration: 4, series: .line, look: ChartPreset.neon.effects, visibleCount: 200, section: "top", preset: "Neon"),
            Step(caption: "Presets: Ember", duration: 4, series: .line, look: ChartPreset.ember.effects, visibleCount: 200, section: "top", preset: "Ember"),
            Step(caption: "Presets: Synthwave", duration: 4, series: .candlesAndLine, look: ChartPreset.synthwave.effects, visibleCount: 200, section: "top", preset: "Synthwave"),
            Step(caption: "Custom shaders: bloom", duration: 6, series: .candles, look: custom("Bloom"), visibleCount: 110, section: "bloom", preset: "Bloom") { e, p in
                e.set(.float(1.1 + 1.1 * wave(p)), "bloom", "intensity")
            },
            Step(caption: "Custom shaders: aurora", duration: 9, series: .candles, look: custom("Aurora"), visibleCount: 120, section: "aurora", preset: "Aurora"),
            Step(caption: "Custom shaders: CRT", duration: 7, series: .candles, look: custom("CRT"), visibleCount: 100, section: "crt", preset: "CRT"),
            Step(caption: "Zoom out", duration: 6, series: .line, look: ChartPreset.neon.effects, visibleCount: 420),
            Step(caption: "DEChartEngine", duration: 5, series: .candlesAndLine, look: ChartPreset.neon.effects, visibleCount: 140, section: "top"),
        ]
    }()

    static var totalDuration: Double { steps.reduce(0) { $0 + $1.duration } }

    func toggle(model: ChartModel, look: LookModel) {
        if isRunning { stop(look: look) } else { start(model: model, look: look) }
    }

    func start(model: ChartModel, look: LookModel) {
        stop(look: look)
        isRunning = true
        if model.sourceKind != .replay { model.sourceKind = .replay } else { model.restart() }
        look.viewport = ChartViewport(visibleCount: Self.steps[0].visibleCount)
        look.series = Self.steps[0].series
        look.effects = Self.steps[0].look.adding(DemoShaders.manifests)
        task = Task { [weak self] in
            // Let replay history load before the first frame of the tour.
            try? await Task.sleep(for: .seconds(1))
            let clock = ContinuousClock()
            let start = clock.now
            var openedPanel = !Self.shouldOpenPanel(look: look)
            while !Task.isCancelled {
                let elapsed = (clock.now - start) / .seconds(1)
                // Let viewers see the chart alone first, then the panel sliding in.
                if !openedPanel && elapsed > Self.panelDelay {
                    look.showsEffectsPanel = true
                    openedPanel = true
                }
                Self.apply(at: elapsed, to: look)
                try? await Task.sleep(for: .milliseconds(16))
            }
            _ = self
        }
    }

    func stop(look: LookModel) {
        task?.cancel()
        task = nil
        isRunning = false
        look.caption = nil
    }

    /// Sets the look for time T seconds into the tour; times past the end wrap around to the start.
    /// On the first pass the first step starts from its own look, so the tour doesn't open by blending out of the last step.
    static func apply(at t: Double, to look: LookModel) {
        let firstPass = t < totalDuration
        var remaining = t.truncatingRemainder(dividingBy: totalDuration)
        var index = 0
        while index < steps.count - 1 && remaining >= steps[index].duration {
            remaining -= steps[index].duration
            index += 1
        }
        let step = steps[index]
        let previous = index == 0 && firstPass ? steps[0] : steps[(index + steps.count - 1) % steps.count]
        let blend = smoothstep(min(remaining / transition, 1))
        let p = min(remaining / step.duration, 1)

        var from = previous.look
        previous.animate?(&from, 1)
        var effects = ChartEffects.interpolate(from, step.look, Float(blend))
        step.animate?(&effects, p)

        look.effects = effects.adding(DemoShaders.manifests)
        if look.series != step.series { look.series = step.series }
        let count = previous.visibleCount + (step.visibleCount - previous.visibleCount) * blend
        look.viewport = ChartViewport(visibleCount: count)
        if look.caption != step.caption { look.caption = step.caption }
        let section = step.section ?? previous.section
        if look.focusSection != section { look.focusSection = section }
        let name = blend > 0.5 ? step.preset : previous.preset
        if look.presetName != name { look.presetName = name }
    }

    private static func smoothstep(_ x: Double) -> Double { x * x * (3 - 2 * x) }
}
