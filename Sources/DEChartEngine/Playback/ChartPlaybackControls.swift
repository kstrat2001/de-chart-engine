import SwiftUI

/// Transport controls for a `ChartPlayback`: step, play and pause, a scrubber with the date, and a speed menu.
///
/// Place it below the chart. The keyboard works while the controls have focus: space plays and pauses, the arrow keys
/// step by a candle, and shift with an arrow key changes the speed. Use `chartPlaybackKeys(_:)` to get the same keys
/// on a view of your own. Everything here goes through ChartPlayback's public methods, so you can also build other controls.
public struct ChartPlaybackControls: View {
    private let playback: ChartPlayback
    private let style: ChartStyle
    @FocusState private var isFocused: Bool

    /// - Parameter style: the chart's style. The controls take its background, and light or dark text to match.
    public init(playback: ChartPlayback, style: ChartStyle = ChartStyle()) {
        self.playback = playback
        self.style = style
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                TransportButtons(playback: playback)
                Playhead(playback: playback)
                Scrubber(playback: playback).frame(minWidth: 200)
                SpeedMenu(playback: playback)
            }
            VStack(spacing: 2) {
                Scrubber(playback: playback)
                HStack(spacing: 8) {
                    TransportButtons(playback: playback)
                    Spacer(minLength: 0)
                    Playhead(playback: playback)
                    Spacer(minLength: 0)
                    SpeedMenu(playback: playback, showsPace: false)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(.sRGB, red: style.background.x, green: style.background.y, blue: style.background.z, opacity: style.background.w))
        .overlay(alignment: .top) { Rectangle().fill(.primary.opacity(isFocused ? 0.28 : 0.1)).frame(height: 1) }
        .environment(\.colorScheme, isDark ? .dark : .light)
        .disabled(playback.history.isEmpty)
        .focusable(interactions: .edit)
        .focused($isFocused)
        .focusEffectDisabled()
        .chartPlaybackKeys(playback)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback")
    }

    private var isDark: Bool {
        style.background.x * 0.299 + style.background.y * 0.587 + style.background.z * 0.114 < 0.5
    }
}

extension View {
    /// Playback keys for a focusable view: space plays and pauses, left and right step by a candle, and with shift
    /// they slow down and speed up.
    public func chartPlaybackKeys(_ playback: ChartPlayback) -> some View {
        onKeyPress(keys: [.space, .leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            playback.handleKey(press.key, shift: press.modifiers.contains(.shift), isRepeat: press.phase == .repeat) ? .handled : .ignored
        }
    }
}

extension ChartPlayback {
    /// Returns whether the key means something to playback.
    func handleKey(_ key: KeyEquivalent, shift: Bool, isRepeat: Bool = false) -> Bool {
        switch key {
        case .space:
            if !isRepeat { togglePlaying() }
        case .leftArrow, .rightArrow:
            let direction = key == .rightArrow ? 1 : -1
            if shift { changeSpeed(by: direction) } else { step(by: direction) }
        default:
            return false
        }
        return true
    }
}

/// Texts for speeds and times, shared by labels and VoiceOver.
enum PlaybackText {
    /// "60×"
    static func multiple(_ speed: Double) -> String {
        speed.formatted(.number.precision(speed < 10 ? .fractionLength(0...2) : .fractionLength(0))) + "×"
    }

    /// "4 candles/s", or "1 min per candle" when a candle takes longer than a second.
    static func pace(candlesPerSecond: Double) -> String {
        guard candlesPerSecond < 1 else {
            let count = candlesPerSecond.formatted(.number.precision(candlesPerSecond < 10 ? .fractionLength(0...1) : .fractionLength(0)))
            return count == "1" ? "1 candle/s" : "\(count) candles/s"
        }
        let seconds = min(1 / candlesPerSecond, 1e9)
        let units: Set<Duration.UnitsFormatStyle.Unit> = [.days, .hours, .minutes, .seconds]
        return Duration.seconds(seconds.rounded()).formatted(.units(allowed: units, width: .abbreviated, maximumUnitCount: 2)) + " per candle"
    }

    /// The date, with as much of the time as the candle interval makes useful.
    static func time(_ date: Date, interval: TimeInterval) -> String {
        let day = Date.FormatStyle.dateTime.year().month(.abbreviated).day()
        if interval >= 86_400 { return date.formatted(day) }
        let time = day.hour(.twoDigits(amPM: .abbreviated)).minute(.twoDigits)
        return date.formatted(interval >= 60 ? time : time.second(.twoDigits))
    }
}

private struct TransportButtons: View {
    let playback: ChartPlayback

    var body: some View {
        HStack(spacing: 2) {
            button("Step back one candle", "backward.frame.fill", size: 12) { playback.step(by: -1) }
                .disabled(playback.displayedPosition <= 0)
            button(playback.isPlaying ? "Pause" : playback.isAtEnd ? "Play from the start" : "Play",
                   playback.isPlaying ? "pause.fill" : playback.isAtEnd ? "arrow.counterclockwise" : "play.fill", size: 17) {
                playback.togglePlaying()
            }
            button("Step forward one candle", "forward.frame.fill", size: 12) { playback.step(by: 1) }
                .disabled(playback.isAtEnd)
        }
    }

    private func button(_ title: LocalizedStringKey, _ symbol: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .frame(width: PlaybackMetrics.target, height: PlaybackMetrics.target)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        #if os(macOS)
        .help(title)
        #endif
    }
}

private struct Playhead: View {
    let playback: ChartPlayback
    /// The widest text so far, so the scrubber beside it doesn't jitter as the date changes.
    @State private var width: CGFloat = 0

    var body: some View {
        let text = playback.time(at: playback.displayedPosition).map { PlaybackText.time($0, interval: playback.interval) } ?? "No data"
        Text(text)
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(width, $0) }
            .frame(minWidth: width, alignment: .leading)
            .accessibilityHidden(true) // the scrubber says it
    }
}

private struct Scrubber: View {
    let playback: ChartPlayback
    @GestureState private var isDragging = false

    private static let knob: CGFloat = 12

    var body: some View {
        let progress = playback.history.isEmpty ? 0 : playback.displayedPosition / Double(playback.history.count)
        GeometryReader { geo in
            let width = max(geo.size.width - Self.knob, 1)
            let x = Self.knob / 2 + width * progress
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.18)).frame(height: 3)
                Capsule().fill(.primary.opacity(0.7)).frame(width: x, height: 3)
                Circle().fill(.primary)
                    .frame(width: Self.knob, height: Self.knob)
                    .scaleEffect(isDragging ? 1.25 : 1)
                    .offset(x: x - Self.knob / 2)
                    .animation(.easeOut(duration: 0.12), value: isDragging)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, state, _ in state = true }
                    .onChanged { value in
                        playback.beginScrubbing()
                        playback.seek(toProgress: (value.location.x - Self.knob / 2) / width)
                    }
            )
        }
        .frame(height: PlaybackMetrics.target)
        // Also covers a gesture the system cancels, which never reports its end.
        .onChange(of: isDragging) { _, dragging in if !dragging { playback.endScrubbing() } }
        .accessibilityElement()
        .accessibilityLabel("Playhead")
        .accessibilityValue(Self.value(playback))
        .accessibilityAdjustableAction { direction in
            let step = max(1, playback.history.count / 50)
            switch direction {
            case .increment: playback.step(by: step)
            case .decrement: playback.step(by: -step)
            @unknown default: break
            }
        }
    }

    private static func value(_ playback: ChartPlayback) -> String {
        guard let time = playback.time(at: playback.displayedPosition) else { return "No data" }
        let percent = (playback.displayedPosition / Double(playback.history.count)).formatted(.percent.precision(.fractionLength(0)))
        return "\(PlaybackText.time(time, interval: playback.interval)), \(percent)"
    }
}

private struct SpeedMenu: View {
    let playback: ChartPlayback
    var showsPace = true

    var body: some View {
        Menu {
            ForEach(playback.speedPresets, id: \.self) { speed in
                Toggle(isOn: Binding { abs(playback.speed / speed - 1) < 1e-6 } set: { _ in playback.speed = speed }) {
                    Text(PlaybackText.multiple(speed))
                    Text(PlaybackText.pace(candlesPerSecond: speed / playback.interval))
                }
            }
            Divider()
            Toggle("Loop", isOn: Binding { playback.loops } set: { playback.loops = $0 })
        } label: {
            HStack(spacing: 6) {
                Text(PlaybackText.multiple(playback.speed)).fontWeight(.semibold)
                if showsPace { Text(PlaybackText.pace(candlesPerSecond: playback.candlesPerSecond)).foregroundStyle(.secondary) }
                if playback.loops { Image(systemName: "repeat").imageScale(.small).foregroundStyle(.secondary) }
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .fixedSize()
            .frame(height: PlaybackMetrics.target)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Speed")
        .accessibilityValue("\(PlaybackText.multiple(playback.speed)), \(PlaybackText.pace(candlesPerSecond: playback.candlesPerSecond))")
        #if os(macOS)
        .help("Playback speed in market time (⇧← and ⇧→)")
        #endif
    }
}

private enum PlaybackMetrics {
    #if os(macOS)
    static let target: CGFloat = 28
    #else
    static let target: CGFloat = 44
    #endif
}
