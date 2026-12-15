import simd

/// CPU-side geometry for the line series. The renderer uploads points in data space and the vertex shader
/// transforms them to the screen; screenPoints is the equivalent CPU transform, and segmentQuad and
/// distanceToSegment mirror the vertex and fragment shaders.
public enum LineGeometry {
    /// Converts values to drawable pixels (origin bottom left).
    /// - Parameters:
    ///   - range: indices of `values` to convert.
    ///   - baseIndex: the index that `xLo` and `xHi` are measured from.
    ///   - xLo, xHi: visible index range relative to `baseIndex`.
    ///   - yLo, yHi: visible value range.
    public static func screenPoints(
        values: (Int) -> Double,
        range: Range<Int>,
        baseIndex: Int,
        xLo: Double, xHi: Double,
        yLo: Double, yHi: Double,
        size: SIMD2<Float>
    ) -> [SIMD2<Float>] {
        let pxPerIndex = Double(size.x) / max(xHi - xLo, 1e-9)
        let pxPerValue = Double(size.y) / max(yHi - yLo, 1e-12)
        return range.map { i in
            let x = (Double(i - baseIndex) + 0.5 - xLo) * pxPerIndex
            let y = (values(i) - yLo) * pxPerValue
            return SIMD2(Float(x), Float(y))
        }
    }

    /// The four corners of the quad that covers a capsule of radius `extent` around segment `a`–`b`.
    public static func segmentQuad(_ a: SIMD2<Float>, _ b: SIMD2<Float>, extent e: Float) -> [SIMD2<Float>] {
        let d = b - a
        let len = simd_length(d)
        let dir = len > 1e-4 ? d / len : SIMD2<Float>(1, 0)
        let nrm = SIMD2<Float>(-dir.y, dir.x)
        return [(-e, -e), (len + e, -e), (len + e, e), (-e, e)].map { along, across in
            a + dir * along + nrm * across
        }
    }

    /// Distance from `p` to the segment `a`–`b`.
    public static func distanceToSegment(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        let pa = p - a
        let ba = b - a
        let h = min(max(simd_dot(pa, ba) / max(simd_dot(ba, ba), 1e-6), 0), 1)
        return simd_length(pa - ba * h)
    }

    /// How far a segment quad must extend for a line of `halfWidth` with glow, in pixels.
    /// The glow is cut off where it falls below about 1/255.
    public static func quadExtent(halfWidth: Float, antialias: Float, glowRadius: Float, glowIntensity: Float, glowFalloff: Float) -> Float {
        var extent = halfWidth + antialias
        if glowIntensity > 0 {
            // Solve intensity * exp(-x^falloff) = 1/255 for x.
            let x = pow(max(log(glowIntensity * 255), 0), 1 / max(glowFalloff, 0.1))
            extent = max(extent, halfWidth + glowRadius * min(x, 8))
        }
        return extent
    }
}
