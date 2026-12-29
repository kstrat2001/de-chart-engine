import DEChartEngine
import DEMarketData
import SwiftUI
#if os(macOS)
import AppKit
#endif

@main
struct DEChartApp: App {
    @State private var model = ChartModel(sourceKind: AppEnvironment.launch.source, makeSource: AppEnvironment.makeSource)
    @State private var look = LookModel(launch: AppEnvironment.launch)
    @State private var showcase = Showcase()

    /// Unit tests run inside this app as their host. They must not open or activate a window.
    nonisolated static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
        || ProcessInfo.processInfo.environment["XCTestSessionIdentifier"] != nil

    /// Runs without a window: unit tests, and rendering the README's video.
    static let isHeadless = isTesting || AppEnvironment.launch.reelDirectory != nil

    init() {
        #if os(macOS)
        if Self.isHeadless { NSApplication.shared.setActivationPolicy(.prohibited) }
        if let directory = AppEnvironment.launch.reelDirectory, !Self.isTesting {
            Task { await Reel.render(to: directory, only: AppEnvironment.launch.reelFrames) }
        }
        #endif
        if AppEnvironment.launch.perf {
            ChartPerfMonitor.shared.isEnabled = true
            ChartPerfMonitor.shared.logsToConsole = true
        }
    }

    var body: some Scene {
        WindowGroup("DE Chart") {
            ContentView(model: model, look: look, showcase: showcase)
                .frame(minWidth: 640, minHeight: 360)
        }
        #if os(macOS)
        .defaultLaunchBehavior(Self.isHeadless ? .suppressed : .automatic)
        #endif
        .defaultSize(width: 1280, height: 720)
        .commands {
            CommandMenu("Demo") {
                Button(showcase.isRunning ? "Stop Showcase" : "Run Showcase") {
                    showcase.toggle(model: model, look: look)
                }
                .keyboardShortcut("r")
                Button(look.showsEffectsPanel ? "Hide Effects Panel" : "Show Effects Panel") {
                    look.showsEffectsPanel.toggle()
                }
                .keyboardShortcut("e")
                Toggle("Depth Chart", isOn: $look.showsDepth)
                    .keyboardShortcut("d")
                Toggle("Hide Controls", isOn: $look.cleanCapture)
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Toggle("Captions", isOn: $look.showsCaptions)
                Toggle("Performance HUD", isOn: $look.showsPerfHUD)
                    .keyboardShortcut("p", modifiers: [.command, .shift])
            }
        }
    }
}

/// Launch options, mainly for scripted screenshots and showcase recordings.
///
///     --replay                 synthetic replay data instead of Hyperliquid
///     --series candles|line|both
///     --preset <name>          one of the presets in the panel's menu
///     --heatmap                start with the order book heatmap on
///     --effects                open the effects panel (the showcase slides it open by itself)
///     --no-panel               keep the panel closed during the showcase
///     --panel-section <id>     scroll the panel to a section: top or an effect id such as glow or aurora
///     --window <W>x<H>         set the window content size (macOS)
///     --showcase               run the scripted tour (uses replay data)
///     --clean                  hide controls for clean capture
///     --captions               show step captions during the showcase
///     --snapshot <file.png>    render offscreen once data loads, write a PNG, quit
///     --playback-speed <x>     play the loaded history back at x times market speed
///     --depth                  show the order book's depth chart under the candles
///     --render-reel <dir>      render the README's video offscreen as PNG frames, quit (macOS, see Scripts/make-reel.sh)
///     --reel-frames <n,n,...>  with --render-reel: write only these frames
///     --perf                   show the performance HUD and log frame timing every two seconds
///     --front                  float the window above others without taking focus (macOS)
struct LaunchOptions {
    var source: DataSourceKind = .live
    var series: ChartSeries?
    var preset: ChartPreset?
    var showsEffects = false
    var heatmap = false
    var showcase = false
    var clean = false
    var captions = false
    var snapshotPath: String?
    var panelSection: String?
    var noPanel = false
    var windowSize: CGSize?
    var perf = false
    var front = false
    var playbackSpeed: Double?
    var depth = false
    var reelDirectory: String?
    var reelFrames: Set<Int>?

    init(arguments: [String]) {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        // Unit tests run inside the app; never touch the network from there.
        let testing = DEChartApp.isTesting
        if arguments.contains("--replay") || arguments.contains("--showcase") || arguments.contains("--render-showcase") || testing {
            source = .replay
        }
        switch value("--series") {
        case "candles": series = .candles
        case "line": series = .line
        case "both": series = .candlesAndLine
        default: break
        }
        if let name = value("--preset") {
            preset = DemoShaders.allPresets.first { $0.name.lowercased() == name.lowercased() }
        }
        panelSection = value("--panel-section")
        showcase = arguments.contains("--showcase")
        heatmap = arguments.contains("--heatmap")
        clean = arguments.contains("--clean")
        noPanel = arguments.contains("--no-panel")
        showsEffects = !noPanel && (arguments.contains("--effects") || panelSection != nil)
        if let size = value("--window")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2,
           size.allSatisfy({ $0.isFinite && $0 > 0 }) {
            windowSize = CGSize(width: size[0], height: size[1])
        }
        captions = arguments.contains("--captions")
        snapshotPath = value("--snapshot")
        perf = arguments.contains("--perf")
        front = arguments.contains("--front")
        playbackSpeed = value("--playback-speed").flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        depth = arguments.contains("--depth")
        reelDirectory = value("--render-reel")
        reelFrames = value("--reel-frames").map { Set($0.split(separator: ",").compactMap { Int($0) }) }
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
        // Four significant figures: 20 levels then span about 0.8% of the price instead of a few ticks.
        case .live: HyperliquidSource(bookSignificantFigures: 4)
        case .replay: ReplaySource.synthetic(count: 20_000, seed: 7, speed: 60, historyCount: 500, ticksPerCandle: 40, booksPerCandle: 10)
        }
    }
}
