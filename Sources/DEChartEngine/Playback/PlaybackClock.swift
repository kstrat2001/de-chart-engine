import Foundation
import QuartzCore
#if os(macOS)
import AppKit
#endif

/// Calls back once per display frame with that frame's time in seconds.
@MainActor
protocol PlaybackClock: AnyObject {
    /// Returns false once nobody listens anymore, which stops the clock.
    var onFrame: ((TimeInterval) -> Bool)? { get set }
    func start()
    func stop()
}

/// The display's own clock. It sleeps with the display and with an app in the background.
@MainActor
final class DisplayPlaybackClock: NSObject, PlaybackClock {
    var onFrame: ((TimeInterval) -> Bool)?
    private var link: CADisplayLink?
    /// Only where there is no display to ask.
    private var timer: Timer?

    func start() {
        guard link == nil, timer == nil else { return }
        #if os(macOS)
        // A link dies with its display, for example when a laptop is undocked.
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        link = NSScreen.main?.displayLink(target: self, selector: #selector(linkFired))
        #else
        link = CADisplayLink(target: self, selector: #selector(linkFired))
        #endif
        if let link {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
        } else {
            let timer = Timer(timeInterval: 1 / 60, target: self, selector: #selector(timerFired), userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
        #if os(macOS)
        NotificationCenter.default.removeObserver(self)
        #endif
    }

    @objc private func linkFired(_ link: CADisplayLink) { frame(at: link.targetTimestamp) }
    @objc private func timerFired() { frame(at: CACurrentMediaTime()) }

    private func frame(at time: TimeInterval) {
        if onFrame?(time) != true { stop() }
    }

    #if os(macOS)
    @objc private func displaysChanged() {
        stop()
        start()
    }
    #endif
}
