import DEChartEngine
import DEMarketData
import SwiftUI

struct ContentView: View {
    @Bindable var model: ChartModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Symbol", selection: $model.symbol) {
                    ForEach(model.symbols) { symbol in
                        Text(symbol.displayName).tag(symbol)
                    }
                }
                .frame(maxWidth: 160)
                Picker("Interval", selection: $model.interval) {
                    ForEach(Interval.allCases) { interval in
                        Text(interval.rawValue).tag(interval)
                    }
                }
                .frame(maxWidth: 130)
                Spacer()
                if let price = model.lastPrice {
                    Text(price, format: .number.precision(.significantDigits(6)))
                        .font(.title3.monospacedDigit().bold())
                }
                Text(model.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            ChartView(candles: model.chartCandles)
        }
        .task {
            model.start()
            if let path = SnapshotMode.outputPath { await SnapshotMode.run(model: model, path: path) }
        }
    }
}
