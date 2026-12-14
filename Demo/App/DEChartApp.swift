import DEChartEngine
import DEMarketData
import SwiftUI

@main
struct DEChartApp: App {
    @State private var model = ChartModel(sourceKind: AppEnvironment.launch.source, makeSource: AppEnvironment.makeSource)
    @State private var look = LookModel(launch: AppEnvironment.launch)
    @State private var showcase = Showcase()

    var body: some Scene {
        WindowGroup("DE Chart") {
            ContentView(model: model, look: look, showcase: showcase)
                .frame(minWidth: 640, minHeight: 360)
        }
        .defaultSize(width: 1280, height: 720)
        .commands {
            CommandMenu("Demo") {
                Button(showcase.isRunning ? "Stop Showcase" : "Run Showcase") {
                    showcase.toggle(model: model, look: look)
                }
                .keyboardShortcut("r")
                Toggle("Hide Controls", isOn: $look.cleanCapture)
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Toggle("Captions", isOn: $look.showsCaptions)
            }
        }
    }
}

/// Launch options, mainly for scripted screenshots and showcase recordings.
///
///     --replay                 synthetic replay data instead of Hyperliquid
///     --series candles|line|both
///     --preset <name>          one of the built-in presets
///     --effects                open the effects panel
///     --showcase               run the scripted tour (uses replay data)
///     --clean                  hide controls for clean capture
///     --captions               show step captions during the showcase
///     --snapshot <file.png>    render offscreen once data loads, write a PNG, quit
struct LaunchOptions {
    var source: DataSourceKind = .live
    var series: ChartSeries?
    var preset: ChartPreset?
    var showsEffects = false
    var showcase = false
    var clean = false
    var captions = false
    var snapshotPath: String?

    init(arguments: [String]) {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        if arguments.contains("--replay") || arguments.contains("--showcase") { source = .replay }
        switch value("--series") {
        case "candles": series = .candles
        case "line": series = .line
        case "both": series = .candlesAndLine
        default: break
        }
        if let name = value("--preset") {
            preset = ChartPreset.builtIn.first { $0.name.lowercased() == name.lowercased() }
        }
        showsEffects = arguments.contains("--effects")
        showcase = arguments.contains("--showcase")
        clean = arguments.contains("--clean")
        captions = arguments.contains("--captions")
        snapshotPath = value("--snapshot")
    }
}

enum DataSourceKind: String, CaseIterable, Identifiable {
    case live = "Hyperliquid"
    case replay = "Replay"
    var id: String { rawValue }
    var help: String {
        switch self {
        case .live: "Live Hyperliquid market data (read-only, no keys)"
        case .replay: "Deterministic synthetic market, replayed at 60x"
        }
    }
}

/// Composition root: the only place that knows the concrete data sources.
@MainActor
enum AppEnvironment {
    nonisolated static let launch = LaunchOptions(arguments: ProcessInfo.processInfo.arguments)

    nonisolated static func makeSource(_ kind: DataSourceKind) -> any MarketDataSource {
        switch kind {
        case .live: HyperliquidSource()
        case .replay: ReplaySource.synthetic(count: 1_200, seed: 7, speed: 60, historyCount: 500)
        }
    }
}
