import DEChartEngine
import DEMarketData
import SwiftUI

struct ContentView: View {
    @Bindable var model: ChartModel
    @Bindable var look: LookModel
    let showcase: Showcase

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if !look.cleanCapture {
                    toolbar
                    Divider()
                }
                ChartView(candles: model.chartCandles, viewport: $look.viewport,
                          series: look.series, effects: look.effects, style: look.style)
                    .overlay(alignment: .bottomLeading) { caption }
            }
            if look.showsEffectsPanel && !look.cleanCapture {
                Divider()
                EffectsPanel(look: look)
                    .frame(width: 270)
            }
        }
        .background(Color(red: 0.05, green: 0.06, blue: 0.08))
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

    private var toolbar: some View {
        HStack(spacing: 8) {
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

            Button {
                look.showsEffectsPanel.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.borderless)
            .help("Effects and presets")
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
