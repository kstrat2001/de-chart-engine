import SwiftUI

extension ChartStyle {
    var backgroundColor: Color { Color(.sRGB, red: background.x, green: background.y, blue: background.z, opacity: background.w) }
}

/// Splits the view between the chart and the labels beside it.
struct ChartLayout: Equatable {
    /// The chart itself. Everything drawn at a price or a time is placed in it.
    var plot: CGSize
    /// Space for price labels on the right, and for time labels below. Zero while labels lie over the chart.
    var gutter: CGSize

    /// - Parameter priceTexts: prices as the labels write them. The longest decides the width.
    init(size: CGSize, style: ChartStyle, showsTime: Bool, priceTexts: @autoclosure () -> [String], typeSize: DynamicTypeSize) {
        gutter = .zero
        if style.axisPlacement == .outside {
            if style.showsPriceLabels {
                let widest = priceTexts().map { Self.width(of: $0, typeSize: typeSize) }.max() ?? 0
                // The live price's padding of 5 on both sides, 6 to the edge and 4 to the chart.
                gutter.width = min(max(widest.rounded(.up), 24) + 20, size.width / 2)
            }
            if showsTime { gutter.height = min((Self.lineHeight(typeSize: typeSize) + 8).rounded(.up), size.height / 2) }
        }
        plot = CGSize(width: size.width - gutter.width, height: size.height - gutter.height)
    }

    /// Every digit counts as a zero, so the chart doesn't change its width with every price.
    private static func width(of text: String, typeSize: DynamicTypeSize) -> CGFloat {
        let digits = String(text.map { $0.isNumber ? "0" : $0 })
        return (digits as NSString).size(withAttributes: [.font: captionFont(typeSize)]).width
    }

    #if os(macOS)
    private static func captionFont(_ typeSize: DynamicTypeSize) -> NSFont {
        .monospacedDigitSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .semibold)
    }
    private static func lineHeight(typeSize: DynamicTypeSize) -> CGFloat {
        let font = captionFont(typeSize)
        return font.ascender - font.descender + font.leading
    }
    #else
    private static func captionFont(_ typeSize: DynamicTypeSize) -> UIFont {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        return .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).pointSize, weight: .semibold)
    }
    private static func lineHeight(typeSize: DynamicTypeSize) -> CGFloat { captionFont(typeSize).lineHeight }
    #endif
}

/// Counts up whenever the renderer has drawn something the labels show. It sits behind them as a view of its own:
/// modifiers on the labels would never run while there is nothing to label yet.
struct LiveStateObserver: View {
    let state: ChartLiveState
    @Binding var revision: Int
    @State private var observer: UUID?

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onAppear {
                guard observer == nil else { return }
                let revision = $revision
                observer = state.addObserver { revision.wrappedValue &+= 1 }
                revision.wrappedValue &+= 1 // pick up changes made before this view started observing
            }
            .onDisappear {
                if let observer { state.removeObserver(observer) }
                observer = nil
            }
    }
}

/// A drag on the prices, from where it began: farther apart down, closer together up.
struct PriceStretch {
    let range: (min: Double, max: Double)
    /// How far the finger had moved by then. Not 0 when the drag goes on after a pinch.
    let from: CGFloat

    func factor(at height: CGFloat) -> Double { exp(Double(height - from) * 0.006) }
}

#if os(iOS)
/// A drag with one finger. A drag gesture would also follow the two fingers of a pinch, and undo its zoom.
struct OneFingerPan: UIGestureRecognizerRepresentable {
    /// Where the finger went down, and how far it moved since.
    let onChanged: (CGPoint, CGSize) -> Void
    let onEnded: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> SimultaneousGestures { SimultaneousGestures() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed:
            let moved = recognizer.translation(in: recognizer.view), now = context.converter.localLocation
            onChanged(CGPoint(x: now.x - moved.x, y: now.y - moved.y), CGSize(width: moved.x, height: moved.y))
        default: onEnded()
        }
    }
}

final class SimultaneousGestures: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        !(recognizer is UIPanGestureRecognizer && other is UIPanGestureRecognizer) // the chart or the scroll view around it
    }
}

/// Holding a finger on the chart shows the crosshair there at once, also before the finger moves.
struct CrosshairHold: UIGestureRecognizerRepresentable {
    let state: CrosshairState
    let isEnabled: Bool

    func makeCoordinator(converter: CoordinateSpaceConverter) -> SimultaneousGestures { SimultaneousGestures() }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0.25
        recognizer.allowableMovement = 8 // further scrolls the chart instead
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed:
            state.isHeld = true
            state.location = context.converter.localLocation
        default:
            state.isHeld = false
            state.location = nil
        }
    }
}
#endif
