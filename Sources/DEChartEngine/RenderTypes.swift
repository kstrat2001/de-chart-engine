import simd

// Must match the structs in Shaders/Chart.metal.

struct ChartUniforms {
    var viewportSize: SIMD2<Float>
    var xLo: Float
    var xHi: Float
    var yLo: Float
    var yHi: Float
    var bodyFraction: Float
    var wickWidthPx: Float
    /// First visible sample; x values are relative to it so they stay exact in float.
    var xOrigin: Int32
    /// Index of the forming candle, or -1.
    var liveIndex: Int32
    /// How strongly the forming candle brightens, and the pulse phase in radians.
    var livePulse: Float
    var livePhase: Float
    var upColor: SIMD4<Float>
    var downColor: SIMD4<Float>
    var volumeUpColor: SIMD4<Float>
    var volumeDownColor: SIMD4<Float>
    var volumeMax: Float
    var volumeHeightFraction: Float
    var volumeOpacity: Float
    var _pad0: Float = 0
}

struct LineUniforms {
    var lineColor: SIMD4<Float>
    var glowColor: SIMD4<Float>
    var fillColor: SIMD4<Float>
    var viewportSize: SIMD2<Float>
    var halfWidth: Float
    var aa: Float
    var glowRadius: Float
    var glowIntensity: Float
    var glowFalloff: Float
    var coreHeat: Float
    var fillTopAlpha: Float
    var fillBottomAlpha: Float
    var time: Float
    var pulseSpeed: Float
    var pulseAmount: Float
    var extent: Float

    /// Builds line uniforms from effect settings. `scale` converts points to pixels.
    init(effects: ChartEffects, viewportSize: SIMD2<Float>, scale: Float, time: Float) {
        let width = effects.float("line", "width") * scale
        let glowOn = effects.isEnabled("glow")
        lineColor = effects.color("line", "color")
        glowColor = effects.color("glow", "color")
        fillColor = lineColor
        self.viewportSize = viewportSize
        halfWidth = width * 0.5
        aa = max(1, scale)
        glowRadius = effects.float("glow", "radius") * scale
        glowIntensity = glowOn ? effects.float("glow", "intensity") : 0
        glowFalloff = effects.float("glow", "falloff")
        coreHeat = effects.float("glow", "coreHeat")
        let fillOn = effects.bool("line", "fill")
        fillTopAlpha = fillOn ? effects.float("line", "fillOpacity") : 0
        fillBottomAlpha = fillTopAlpha * (1 - effects.float("line", "fillFade"))
        self.time = time
        pulseSpeed = effects.float("glow", "pulseSpeed")
        pulseAmount = effects.float("glow", "pulseAmount")
        extent = LineGeometry.quadExtent(halfWidth: halfWidth, antialias: aa, glowRadius: glowRadius,
                                         glowIntensity: glowIntensity * (1 + pulseAmount), glowFalloff: glowFalloff)
    }
}
