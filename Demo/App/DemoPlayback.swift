import DEChartEngine
import DEMarketData
import SwiftUI

/// Playback mode: a copy of the loaded history in a ChartPlayback. Live data keeps coming in underneath.
@Observable
@MainActor
final class DemoPlayback {
    let playback = ChartPlayback()
    private(set) var isActive = false
    /// From --playback-speed; used once.
    @ObservationIgnored private var launchSpeed: Double?
    @ObservationIgnored private var loading: Task<Void, Never>?

    /// - Parameter speed: starts at this speed instead of the default pace.
    func setActive(_ active: Bool, model: ChartModel, look: LookModel, speed: Double? = nil) {
        guard active != isActive else { return }
        isActive = active
        loading?.cancel()
        if active {
            launchSpeed = speed
            look.viewport.rightEdge = nil
            load(from: model, plays: true)
        } else {
            playback.load([])
        }
    }

    /// Loads the model's history again after its market or interval changed.
    func reload(from model: ChartModel) {
        guard isActive else { return }
        load(from: model, plays: playback.isPlaying || playback.history.isEmpty)
    }

    private func load(from model: ChartModel, plays: Bool) {
        loading?.cancel()
        if let replay = model.source as? ReplaySource {
            // The whole recording is there already, and its own candles show how the longer ones formed.
            let recorded = replay.recordings[model.symbol]?.candles ?? []
            let candles = replay.recordedCandles(model.symbol, interval: model.interval)
            show(candles.map(\.chartCandle), detail: candles.count < recorded.count ? recorded.map(\.chartCandle) : nil, model: model, plays: plays)
            return
        }
        playback.load([])
        loading = Task { [weak self] in
            // History arrives in pieces: wait until it has stopped growing by more than a live candle.
            var count = -1
            while model.candleCount < 2 || model.candleCount > count + 1 {
                count = model.candleCount
                try? await Task.sleep(for: .milliseconds(300))
                if Task.isCancelled { return }
            }
            self?.show(model.chartCandles, detail: nil, model: model, plays: plays)
        }
    }

    private func show(_ candles: [ChartCandle], detail: [ChartCandle]?, model: ChartModel, plays: Bool) {
        // The same number of candles per second at every interval.
        let pace = playback.candlesPerSecond
        playback.leadIn = min(140, candles.count / 3)
        playback.load(candles, interval: model.interval.seconds, detail: detail.map { .candles($0) })
        if let launchSpeed { playback.speed = launchSpeed } else { playback.candlesPerSecond = pace }
        launchSpeed = nil
        if plays { playback.play() }
    }
}

extension Candle {
    var chartCandle: ChartCandle {
        ChartCandle(time: openTime, open: open, high: high, low: low, close: close, volume: volume)
    }
}

/// The played chart with its controls. Its own view, because it changes on every frame.
struct PlaybackPane: View {
    let playback: ChartPlayback
    let model: ChartModel
    @Bindable var look: LookModel
    @FocusState private var controlsFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            PlayedChart(playback: playback, model: model, look: look)
            if !look.cleanCapture {
                ChartPlaybackControls(playback: playback, style: look.style)
                    .focused($controlsFocused)
            }
        }
        .onAppear { controlsFocused = true }
    }
}

private struct PlayedChart: View {
    let playback: ChartPlayback
    let model: ChartModel
    @Bindable var look: LookModel
    @State private var book = PlaybackBook()

    var body: some View {
        ChartView(playback: playback, viewport: $look.viewport, series: look.series, effects: look.effects, style: look.style,
                  title: "\(model.symbol.displayName) · \(model.interval.rawValue)")
            .demoShaders(look)
            .playedBook(book, model: model, look: look)
    }
}

extension View {
    /// Keeps playback in step with the market data, and starts it for --playback-speed.
    func demoPlayback(_ playback: DemoPlayback, model: ChartModel, look: LookModel, showcase: Showcase) -> some View {
        onChange(of: [model.sourceKind.rawValue, model.symbol.id, model.interval.rawValue]) { playback.reload(from: model) }
            .onChange(of: showcase.isRunning) { _, running in
                if running { playback.setActive(false, model: model, look: look) } // the tour shows live data
            }
            .onAppear {
                if let speed = AppEnvironment.launch.playbackSpeed { playback.setActive(true, model: model, look: look, speed: speed) }
            }
    }
}
