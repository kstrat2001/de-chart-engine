import DEChartEngine
import DEMarketData
import SwiftUI

struct ContentView: View {
    @Bindable var model: ChartModel
    @Bindable var look: LookModel
    let showcase: Showcase

    private var panelVisible: Bool { look.showsEffectsPanel && !look.cleanCapture }

    var body: some View {
        VStack(spacing: 0) {
            if !look.cleanCapture {
                toolbar
                Divider()
            }
            HStack(spacing: 0) {
                // The panel keeps its full width and is revealed by a growing, clipped container,
                // so it slides in from the left edge and the chart resizes smoothly beside it.
                EffectsPanel(look: look)
                    .frame(width: Self.panelWidth)
                    .frame(width: panelVisible ? Self.panelWidth : 0, alignment: .trailing)
                    .clipped()
                    .opacity(panelVisible ? 1 : 0)
                    .allowsHitTesting(panelVisible)
                    .overlay(alignment: .trailing) { if panelVisible { Rectangle().fill(.white.opacity(0.1)).frame(width: 1) } }
                ChartView(candles: model.chartCandles, viewport: $look.viewport,
                          series: look.series, effects: look.effects, style: look.style)
                    .overlay(alignment: .bottomLeading) { caption }
            }
            .animation(.smooth(duration: 0.35), value: panelVisible)
        }
        .background(Color(red: 0.05, green: 0.06, blue: 0.08))
        #if os(macOS)
        .background(WindowSizer(size: AppEnvironment.launch.windowSize))
        #endif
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

    private var toolbar: some View {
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

            Picker("Series", selection: $look.series) {
                Image(systemName: "chart.bar.xaxis").tag(ChartSeries.candles).help("Candles")
                Image(systemName: "chart.xyaxis.line").tag(ChartSeries.line).help("Line")
                Image(systemName: "square.stack.3d.up").tag(ChartSeries.candlesAndLine).help("Line over candles")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 112)
            .help("Series")

            Spacer()

            if let price = model.lastPrice {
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

#if os(macOS)
import AppKit

/// Sets the window's content size once, for reproducible screenshots and recordings (--window 1280x720).
struct WindowSizer: NSViewRepresentable {
    let size: CGSize?

    final class SizingView: NSView {
        var size: CGSize?
        private var done = false
        override func viewDidMoveToWindow() {
            guard !done, let size, let window else { return }
            done = true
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
