import Foundation
import simd

/// One grid line as the GPU sees it. Must match GridInstance in Shaders/Chart.metal.
struct GridLineInstance: Equatable {
    /// x0, y0, x1, y1 in drawable pixels, origin bottom left, aligned to whole pixels.
    var rect: SIMD4<Float>
    /// Premultiplied RGBA.
    var color: SIMD4<Float>
    /// x: dash period in pixels (0 = solid), y: dash length, z: 1 for a vertical line.
    var dash: SIMD4<Float>
}

/// Turns axis ticks and the "grid" effect settings into pixel-aligned line quads.
/// Lines are whole-pixel rectangles, so they stay crisp at any scale without antialiasing blur.
enum GridGeometry {
    static let maxLines = 160

    /// `sizePx` is the drawable size in pixels; `scale` converts points to pixels.
    static func lines(axes: GridAxes, effects: ChartEffects, sizePx: SIMD2<Float>, scale: Float) -> [GridLineInstance] {
        guard effects.isEnabled("grid") else { return [] }
        let opacity = effects.float("grid", "opacity")
        guard opacity > 0.001 else { return [] }

        let color = effects.color("grid", "color")
        let widthPx = max(1, Int((effects.float("grid", "width") * scale).rounded()))
        let boost = effects.float("grid", "majorBoost")
        let minorAlpha = min(1, opacity * color.w)
        let majorAlpha = min(1, minorAlpha * (1 + 3 * boost))
        let dashed = effects.bool("grid", "dashed")
        let dashPx = max(1, (effects.float("grid", "dashLength") * scale).rounded())
        func dash(vertical: Bool) -> SIMD4<Float> {
            SIMD4(dashed ? dashPx * 2 : 0, dashPx, vertical ? 1 : 0, 0)
        }
        func premultiplied(_ alpha: Float) -> SIMD4<Float> {
            SIMD4(color.x * alpha, color.y * alpha, color.z * alpha, alpha)
        }
        func start(_ center: Double) -> Float { Float((center - Double(widthPx) / 2).rounded()) }

        var result: [GridLineInstance] = []
        let w = Float(widthPx)
        if effects.bool("grid", "horizontal") {
            for tick in axes.price.ticks {
                let y = start(axes.yFraction(tick.value) * Double(sizePx.y))
                guard y + w > 0, y < sizePx.y else { continue }
                result.append(GridLineInstance(rect: SIMD4(0, y, sizePx.x, y + w),
                                               color: premultiplied(tick.isMajor ? majorAlpha : minorAlpha),
                                               dash: dash(vertical: false)))
            }
        }
        if effects.bool("grid", "vertical"), let time = axes.time {
            for tick in time.ticks {
                let x = start(axes.xFraction(tick.index) * Double(sizePx.x))
                guard x + w > 0, x < sizePx.x else { continue }
                result.append(GridLineInstance(rect: SIMD4(x, 0, x + w, sizePx.y),
                                               color: premultiplied(tick.isMajor ? majorAlpha : minorAlpha),
                                               dash: dash(vertical: true)))
            }
        }
        return Array(result.prefix(maxLines))
    }
}
