import CoreGraphics
import Foundation
import Metal
import QuartzCore

/// Draws frames for ChartDisplayLinkDriver, on its render thread.
protocol DisplayLinkFrameSource: AnyObject, Sendable {
    /// startedAt is when the frame began, waitEnded when the drawable was in hand.
    func renderToDrawable(_ drawable: any CAMetalDrawable, startedAt t0: Double, waitEnded t1: Double)
}

/// A renderer that ChartLayerView can host.
@MainActor
protocol ChartLayerRenderer: AnyObject {
    func startDisplayLink(layer: CAMetalLayer, scale: CGFloat, maximumFPS: Int)
    func stopDisplayLink()
    func setScale(_ scale: CGFloat)
}

extension ChartRenderCore: DisplayLinkFrameSource {
    /// Copies a finished .bgra8Unorm frame out of a shared texture.
    static func image(from texture: any MTLTexture) -> CGImage? {
        let width = texture.width, height = texture.height
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        texture.getBytes(&bytes, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
extension ChartRenderer: ChartLayerRenderer {}

/// Never touched, only released.
private struct HeldResources: @unchecked Sendable { var resources: [Any?] }

extension MTLSharedEvent {
    /// Keeps `resources` alive until the GPU has signaled `value`, without waiting for it. For a renderer that goes away
    /// while its last frames still run: Metal 4 command buffers don't retain what they use, and a freed pipeline's memory
    /// can hold another shader by the time the GPU gets to it.
    func keepAlive(_ resources: [Any?], until value: UInt64) {
        guard signaledValue < value else { return }
        let held = HeldResources(resources: resources + [self])
        notify(.shared(), atValue: value) { _, _ in withExtendedLifetime(held) {} }
    }
}

/// One render pipeline: its shader functions and how it blends into the drawable (0) and the line layer (1).
struct PipelineSpec: Sendable {
    var name: String
    var vertex: String
    var fragment: String
    var blend0: ChartRenderCore.Blend
    var blend1: ChartRenderCore.Blend

    init(_ name: String, _ vertex: String, _ fragment: String, _ blend0: ChartRenderCore.Blend, _ blend1: ChartRenderCore.Blend) {
        self.name = name
        self.vertex = vertex
        self.fragment = fragment
        self.blend0 = blend0
        self.blend1 = blend1
    }
}
