import DEChartEngine
import DEMarketData
import SwiftUI

struct ContentView: View {
    @Bindable var model: ChartModel
    @Bindable var look: LookModel
    let showcase: Showcase
    @State private var playback = DemoPlayback()

    private var panelVisible: Bool { look.showsEffectsPanel && !look.cleanCapture }

    var body: some View {
        VStack(spacing: 0) {
            if !look.cleanCapture {
                Toolbar(model: model, look: look, showcase: showcase, playback: playback)
                Divider()
            }
            HStack(spacing: 0) {
                // The panel keeps its full width and is revealed by a growing, clipped container,
                // so it slides in from the left edge and the chart resizes smoothly beside it.
                // Only mounted while visible, so a hidden panel doesn't observe effect changes.
                ZStack(alignment: .trailing) {
                    if panelVisible {
                        EffectsPanel(look: look)
                            .frame(width: Self.panelWidth)
                            .transition(.move(edge: .leading))
                    }
                }
                    .frame(width: panelVisible ? Self.panelWidth : 0, alignment: .trailing)
                    .clipped()
                    .opacity(panelVisible ? 1 : 0)
                    .allowsHitTesting(panelVisible)
                    .overlay(alignment: .trailing) { if panelVisible { Rectangle().fill(.white.opacity(0.1)).frame(width: 1) } }
                // Its own view, so chart data, effects and viewport changes don't re-evaluate this body.
                VStack(spacing: 0) {
                    ChartPane(model: model, look: look, playback: playback)
                    // The depth chart shows the source's newest book, not the one at the playhead.
                    if look.showsDepth, !playback.isActive {
                        Divider()
                        DepthPane(model: model, look: look)
                    }
                }
            }
            .animation(.smooth(duration: 0.35), value: panelVisible)
        }
        .background(Color(red: 0.05, green: 0.06, blue: 0.08))
        #if os(macOS)
        .background(WindowSizer(size: AppEnvironment.launch.windowSize))
        #endif
        .demoPlayback(playback, model: model, look: look, showcase: showcase)
        .task {
            model.start()
            if AppEnvironment.launch.showcase { showcase.start(model: model, look: look) }
            if let path = AppEnvironment.launch.snapshotPath { await SnapshotMode.run(model: model, look: look, path: path) }
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "--render-showcase"), i + 1 < args.count {
                await SnapshotMode.renderShowcase(model: model, look: look, directory: args[i + 1])
            }
        }
    }

    static let panelWidth: CGFloat = 300
}

/// The chart with its overlays. Reads the fast-changing state (candles, effects, viewport).
private struct ChartPane: View {
    @Bindable var model: ChartModel
    @Bindable var look: LookModel
    let playback: DemoPlayback

    var body: some View {
        if playback.isActive {
            PlaybackPane(playback: playback.playback, model: model, look: look)
                .overlay(alignment: .topTrailing) { hud }
        } else {
            live
        }
    }

    private var live: some View {
        ChartView(candleBuffer: model.candleBuffer, version: model.candleVersion, viewport: $look.viewport,
                  series: look.series, effects: look.effects, style: look.style,
                  title: "\(model.symbol.displayName) · \(model.interval.rawValue)")
            .demoShaders(look)
            .orderBook(model.orderBook.history)
            .overlay(alignment: .bottomLeading) { if look.effects.isEnabled("heatmap") && !look.cleanCapture { orderBookNote } }
            .overlay(alignment: .bottomLeading) { caption }
            .overlay(alignment: .topTrailing) { hud }
    }

    @ViewBuilder
    private var hud: some View {
        if look.showsPerfHUD { ChartPerfHUD().padding(.top, 8).padding(.trailing, 64) }
    }

    private var orderBookNote: some View {
        Text(model.orderBook.note(isLive: model.sourceKind == .live))
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.leading, 12)
            .padding(.bottom, 26) // above the time labels
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private var caption: some View {
        if look.showsCaptions, let caption = look.caption {
            Text(caption)
                .font(.system(size: 22, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                .padding(24)
                .transition(.opacity)
                .id(caption)
                .allowsHitTesting(false)
        }
    }
}

/// Source, symbol, interval and series pickers, last price and showcase button. Its own view so
/// price ticks re-evaluate only the toolbar.
private struct Toolbar: View {
    @Bindable var model: ChartModel
    @Bindable var look: LookModel
    let showcase: Showcase
    let playback: DemoPlayback

    var body: some View {
        HStack(spacing: 8) {
            Button {
                look.showsEffectsPanel.toggle()
            } label: {
                Image(systemName: "sidebar.left")
                    .symbolVariant(look.showsEffectsPanel ? .fill : .none)
            }
            .buttonStyle(.borderless)
            .help("Effects panel (⌘E)")

            Picker("Source", selection: $model.sourceKind) {
                ForEach(DataSourceKind.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .frame(width: 104)
            .help(model.sourceKind.help)

            Picker("Symbol", selection: $model.symbol) {
                ForEach(model.symbols) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .frame(width: 84)
            .help("Market")

            Picker("Interval", selection: $model.interval) {
                ForEach(Interval.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .frame(width: 64)
            .help("Candle interval")

            Picker("Series", selection: Binding(get: { look.series }, set: { look.series = $0; look.edited() })) {
                Image(systemName: "chart.bar.xaxis").tag(ChartSeries.candles).help("Candles")
                Image(systemName: "chart.xyaxis.line").tag(ChartSeries.line).help("Line")
                Image(systemName: "square.stack.3d.up").tag(ChartSeries.candlesAndLine).help("Line over candles")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 112)
            .help("Series")

            Toggle(isOn: Binding { playback.isActive } set: { playback.setActive($0, model: model, look: look) }) {
                Label("Playback", systemImage: "clock.arrow.circlepath")
            }
            .toggleStyle(.button)
            .help("Play the loaded history back")

            Toggle(isOn: $look.showsDepth) { Image(systemName: "chart.line.downtrend.xyaxis") }
                .toggleStyle(.button)
                .help("Depth chart (⌘D)")
                .accessibilityLabel("Depth chart")

            Spacer()

            if !playback.isActive, let price = model.lastPrice {
                Text(price, format: .number.precision(.significantDigits(6)))
                    .font(.title3.monospacedDigit().bold())
                    .lineLimit(1)
                    .fixedSize()
                    .help("Last price")
            }
            Circle()
                .fill(model.status == "Live" ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
                .help(model.status)

            Button {
                showcase.toggle(model: model, look: look)
            } label: {
                Image(systemName: showcase.isRunning ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            .help(showcase.isRunning ? "Stop the showcase (⌘R)" : "Run the scripted showcase on replay data (⌘R). ⌘⇧H hides controls.")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

#if os(macOS)
import AppKit

/// Sets the window's content size once, for reproducible screenshots and recordings (--window 1280x720).
struct WindowSizer: NSViewRepresentable {
    let size: CGSize?

    final class SizingView: NSView {
        var size: CGSize?
        private var done = false
        override func viewDidMoveToWindow() {
            guard !done, let window else { return }
            done = true
            if AppEnvironment.launch.front {
                // Keep the window visible (not occluded) without taking focus, for on-screen frame timing.
                window.level = .floating
                window.orderFrontRegardless()
            }
            guard let size else { return }
            // After SwiftUI has applied any remembered frame.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                window.setContentSize(size)
                window.center()
            }
        }
    }

    func makeNSView(context: Context) -> SizingView {
        let view = SizingView()
        view.size = size
        return view
    }

    func updateNSView(_ view: SizingView, context: Context) {}
}
#endif
