import Foundation
import Testing
@testable import DEChartEngine

@Suite struct LineGeometryTests {
    @Test func distanceToSegment() {
        let a = SIMD2<Float>(0, 0), b = SIMD2<Float>(10, 0)
        #expect(LineGeometry.distanceToSegment([5, 3], a, b) == 3)       // beside the middle
        #expect(LineGeometry.distanceToSegment([-3, 4], a, b) == 5)      // past the start: round cap
        #expect(LineGeometry.distanceToSegment([13, -4], a, b) == 5)     // past the end
        #expect(LineGeometry.distanceToSegment([4, 0], a, a) == 4)       // degenerate segment
    }

    @Test func segmentQuadCoversCapsule() {
        let a = SIMD2<Float>(10, 20), b = SIMD2<Float>(60, -5)
        let extent: Float = 7
        let quad = LineGeometry.segmentQuad(a, b, extent: extent)
        #expect(quad.count == 4)
        // Every point within `extent` of the segment must be inside the quad.
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<2_000 {
            let p = SIMD2<Float>(Float.random(in: -20...90, using: &rng), Float.random(in: -40...60, using: &rng))
            guard LineGeometry.distanceToSegment(p, a, b) <= extent else { continue }
            #expect(Self.inside(p, quad))
        }
    }

    @Test func screenPointsMapRangeToPixels() {
        let values: [Double] = [100, 110, 120, 130]
        let points = LineGeometry.screenPoints(values: { values[$0] }, range: 0..<4, baseIndex: 0,
                                               xLo: 0, xHi: 4, yLo: 100, yHi: 130, size: [400, 300])
        #expect(points.map(\.x) == [50, 150, 250, 350])  // sample centers
        #expect(points.map(\.y) == [0, 100, 200, 300])
    }

    @Test func screenPointsRespectBaseIndex() {
        let values = (0..<100).map(Double.init)
        let points = LineGeometry.screenPoints(values: { values[$0] }, range: 49..<52, baseIndex: 50,
                                               xLo: 0, xHi: 10, yLo: 0, yHi: 100, size: [100, 100])
        #expect(points.map(\.x) == [-5, 5, 15])
        #expect(points[1].y == 50)
    }

    @Test func quadExtentGrowsWithGlow() {
        let plain = LineGeometry.quadExtent(halfWidth: 2, antialias: 1, glowRadius: 10, glowIntensity: 0, glowFalloff: 2)
        let glow = LineGeometry.quadExtent(halfWidth: 2, antialias: 1, glowRadius: 10, glowIntensity: 1, glowFalloff: 2)
        let wide = LineGeometry.quadExtent(halfWidth: 2, antialias: 1, glowRadius: 10, glowIntensity: 1, glowFalloff: 0.8)
        #expect(plain == 3)
        #expect(glow > 20)    // reaches the 1/255 cutoff at about 2.35 radii
        #expect(wide > glow)  // a softer falloff reaches further
        // At the extent the glow is below 1/255.
        let x = (glow - 2) / 10
        #expect(exp(-pow(x, 2)) <= 1.0 / 255 + 1e-4)
    }

    private static func inside(_ p: SIMD2<Float>, _ quad: [SIMD2<Float>]) -> Bool {
        var sign: Float = 0
        for i in 0..<4 {
            let e = quad[(i + 1) % 4] - quad[i], v = p - quad[i]
            let cross = e.x * v.y - e.y * v.x
            if abs(cross) < 1e-3 { continue }
            if sign == 0 { sign = cross } else if (cross > 0) != (sign > 0) { return false }
        }
        return true
    }
}
