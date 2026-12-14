import DEMarketData
import SwiftUI

@main
struct DEChartApp: App {
    @State private var model = ChartModel(source: AppEnvironment.makeSource())

    var body: some Scene {
        WindowGroup("DE Chart") {
            ContentView(model: model)
                .frame(minWidth: 480, minHeight: 320)
        }
    }
}

/// Composition root: the only place that picks a concrete data source.
enum AppEnvironment {
    static func makeSource() -> any MarketDataSource {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--replay") || ProcessInfo.processInfo.environment["DECHART_SOURCE"] == "replay" {
            return ReplaySource.synthetic(count: 900, speed: 60, historyCount: 400)
        }
        return HyperliquidSource()
    }
}
