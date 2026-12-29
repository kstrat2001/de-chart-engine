#include <metal_stdlib>
using namespace metal;

#if __METAL_VERSION__ < 400 && !defined(DECHART_ALLOW_MSL3)
#error "DEChartEngine targets Metal Shading Language 4.0 or newer"
#endif

// Layouts must match ChartUniforms / LineUniforms in RenderTypes.swift.
// Data stays in GPU buffers in data space: candles as float4 (open, high, low, close) and line
// values as floats, relative to a base price and indexed by sample (instance or vertex id).
// ChartUniforms is the camera: the vertex shaders map (sample, value) to drawable pixels,
// origin bottom left.

struct ChartUniforms {
    float2 viewportSize;
    float xLo;
    float xHi;
    float yLo;
    float yHi;
    float bodyFraction;
    float wickWidthPx;
    int xOrigin;          // first visible sample; x values are relative to it
    int liveIndex;        // the forming candle, or -1
    float livePulse;      // brightening of the forming candle
    float livePhase;      // pulse phase, radians
    float4 upColor;
    float4 downColor;
    float4 volumeUpColor;
    float4 volumeDownColor;
    float volumeMax;
    float volumeHeightFraction;
    float volumeOpacity;
    float _pad0;
};


struct LineUniforms {
    float4 lineColor;     // straight alpha
    float4 glowColor;     // straight alpha
    float4 fillColor;     // straight alpha
    float2 viewportSize;
    float halfWidth;      // px
    float aa;             // antialiasing width, px
    float glowRadius;     // px
    float glowIntensity;  // 0 disables glow
    float glowFalloff;    // exponent of the falloff curve
    float coreHeat;       // pushes the line core toward white under glow
    float fillTopAlpha;
    float fillBottomAlpha;
    float time;           // seconds
    float pulseSpeed;     // waves per second
    float pulseAmount;
    float extent;         // half-size of each segment quad, px
};

static inline float4 toClip(float2 px, float2 size) {
    return float4(px / size * 2.0 - 1.0, 0.0, 1.0);
}

#if !defined(DECHART_ONLY_HEATMAP)
static inline float2 dataToPx(int index, float value, constant ChartUniforms &u) {
    float x = (float(index - u.xOrigin) + 0.5 - u.xLo) * u.viewportSize.x / max(u.xHi - u.xLo, 1e-3);
    float y = (value - u.yLo) * u.viewportSize.y / max(u.yHi - u.yLo, 1e-9);
    return float2(x, y);
}
#endif

static inline float2 quadCorner(uint vid) {
    uint c = vid % 6;
    return float2((c == 1 || c == 3 || c == 4) ? 1.0 : 0.0,
                  (c == 2 || c == 4 || c == 5) ? 1.0 : 0.0);
}

#if !defined(DECHART_ONLY_HEATMAP) // the chart and the heatmap are compiled apart, see ShaderLibrary.Part
// MARK: Candles (12 vertices per instance: wick quad then body quad)

struct CandleVertexOut {
    float4 position [[position]];
    float4 color;
};

vertex CandleVertexOut candle_vertex(uint vid [[vertex_id]],
                                     uint iid [[instance_id]],
                                     constant ChartUniforms &u [[buffer(0)]],
                                     const device float4 *candles [[buffer(1)]])
{
    float4 c = candles[iid]; // open, high, low, close; iid includes the base instance (first visible)
    uint part = vid / 6;
    float2 q = quadCorner(vid);

    float pxPerCandle = u.viewportSize.x / max(u.xHi - u.xLo, 1e-3);
    float pxPerPrice = u.viewportSize.y / max(u.yHi - u.yLo, 1e-9);
    float cx = (float(int(iid) - u.xOrigin) + 0.5 - u.xLo) * pxPerCandle;

    float halfW;
    float p0;
    float p1;
    if (part == 0) {
        halfW = u.wickWidthPx * 0.5;
        p0 = c.z;
        p1 = c.y;
    } else {
        halfW = max(0.5, pxPerCandle * u.bodyFraction * 0.5);
        p0 = min(c.x, c.w);
        p1 = max(c.x, c.w);
    }
    float y0 = (p0 - u.yLo) * pxPerPrice;
    float y1 = max((p1 - u.yLo) * pxPerPrice, y0 + 1.0); // doji stays visible

    CandleVertexOut out;
    out.position = toClip(float2(cx - halfW + q.x * 2.0 * halfW, mix(y0, y1, q.y)), u.viewportSize);
    float4 color = (c.w >= c.x) ? u.upColor : u.downColor;
    if (int(iid) == u.liveIndex) {
        float k = u.livePulse * (0.5 + 0.5 * sin(u.livePhase));
        color.rgb = mix(color.rgb, float3(1.0), k * 0.6);
    }
    out.color = float4(color.rgb * color.a, color.a);
    return out;
}

fragment float4 candle_fragment(CandleVertexOut in [[stage_in]])
{
    return in.color;
}

// MARK: Volume bars (6 vertices per instance: one quad from bottom edge up to scaled height)

vertex CandleVertexOut volume_vertex(uint vid [[vertex_id]],
                                     uint iid [[instance_id]],
                                     constant ChartUniforms &u [[buffer(0)]],
                                     const device float4 *candles [[buffer(1)]],
                                     const device float *volumes [[buffer(5)]])
{
    float vol = max(0.0, volumes[iid]);
    float4 c = candles[iid];
    float2 q = quadCorner(vid);

    float pxPerCandle = u.viewportSize.x / max(u.xHi - u.xLo, 1e-3);
    float cx = (float(int(iid) - u.xOrigin) + 0.5 - u.xLo) * pxPerCandle;
    float halfW = max(0.5, pxPerCandle * u.bodyFraction * 0.5);

    float maxPx = u.viewportSize.y * u.volumeHeightFraction;
    float y1 = (u.volumeMax > 0.0 && vol > 0.0) ? max(1.0, (vol / u.volumeMax) * maxPx) : 0.0;

    CandleVertexOut out;
    out.position = toClip(float2(cx - halfW + q.x * 2.0 * halfW, mix(0.0, y1, q.y)), u.viewportSize);
    float4 baseColor = (c.w >= c.x) ? u.volumeUpColor : u.volumeDownColor;
    float a = baseColor.a * u.volumeOpacity;
    out.color = float4(baseColor.rgb * a, a);
    return out;
}

// MARK: Grid (one quad per line, rectangles aligned to whole pixels)

struct GridInstance {
    float4 rect;   // x0, y0, x1, y1 in px
    float4 color;  // premultiplied
    float4 dash;   // x: period px (0 = solid), y: dash length px, z: 1 if vertical
};

struct GridOut {
    float4 position [[position]];
    float4 color;
    float2 dash;
    float along;
};

vertex GridOut grid_vertex(uint vid [[vertex_id]],
                           uint iid [[instance_id]],
                           constant ChartUniforms &u [[buffer(0)]],
                           const device GridInstance *lines [[buffer(4)]])
{
    GridInstance l = lines[iid];
    float2 p = mix(l.rect.xy, l.rect.zw, quadCorner(vid));
    GridOut out;
    out.position = toClip(p, u.viewportSize);
    out.color = l.color;
    out.dash = l.dash.xy;
    out.along = l.dash.z > 0.5 ? p.y - l.rect.y : p.x - l.rect.x;
    return out;
}

fragment float4 grid_fragment(GridOut in [[stage_in]])
{
    if (in.dash.x > 0.0 && fmod(in.along, in.dash.x) >= in.dash.y) discard_fragment();
    return in.color;
}

// MARK: Area fill under the line (triangle strip, two vertices per point)

struct FillOut {
    float4 position [[position]];
    float y; // px above the bottom edge
};

vertex FillOut fill_vertex(uint vid [[vertex_id]],
                           constant ChartUniforms &u [[buffer(0)]],
                           const device float *values [[buffer(2)]],
                           constant LineUniforms &lu [[buffer(3)]])
{
    uint i = vid / 2; // vid includes vertexStart (2 x first point)
    float2 p = dataToPx(int(i), values[i], u);
    bool top = (vid % 2) == 0;
    FillOut out;
    out.position = toClip(top ? p : float2(p.x, 0.0), lu.viewportSize);
    out.y = top ? p.y : 0.0;
    return out;
}

fragment float4 fill_fragment(FillOut in [[stage_in]], constant LineUniforms &lu [[buffer(3)]])
{
    // Gradient in screen space (not per column), so it stays smooth across segments.
    float t = saturate(in.y / max(lu.viewportSize.y * 0.9, 1.0));
    float a = mix(lu.fillBottomAlpha, lu.fillTopAlpha, t) * lu.fillColor.a;
    return float4(lu.fillColor.rgb * a, a);
}

// MARK: Line + glow
//
// Each segment is a quad around a capsule; the fragment shader evaluates the distance to the
// segment (an SDF), so joins and caps are round and edges are antialiased at any width.
// Output goes to a layer attachment with MAX blending. Because the color is a non-increasing
// function of distance, max over overlapping segments equals the color at the distance to the
// whole polyline: no seams or hot spots at joins.

struct LineOut {
    float4 position [[position]];
    float2 px;
    float2 a [[flat]];
    float2 b [[flat]];
};

vertex LineOut line_vertex(uint vid [[vertex_id]],
                           uint iid [[instance_id]],
                           constant ChartUniforms &u [[buffer(0)]],
                           const device float *values [[buffer(2)]],
                           constant LineUniforms &lu [[buffer(3)]])
{
    // Transform both ends with the camera, then expand the capsule in screen space so width and glow stay in pixels.
    float2 a = dataToPx(int(iid), values[iid], u);
    float2 b = dataToPx(int(iid) + 1, values[iid + 1], u);
    float2 d = b - a;
    float len = length(d);
    float2 dir = len > 1e-4 ? d / len : float2(1.0, 0.0);
    float2 nrm = float2(-dir.y, dir.x);
    float2 q = quadCorner(vid);
    float e = lu.extent;
    float2 p = a + dir * mix(-e, len + e, q.x) + nrm * mix(-e, e, q.y);

    LineOut out;
    out.position = toClip(p, lu.viewportSize);
    out.px = p;
    out.a = a;
    out.b = b;
    return out;
}

static inline float segmentDistance(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h);
}

struct LayerOut {
#if defined(DECHART_SIMULATOR)
    // iOS Simulator: the line layer is attachment 0 of its own pass (see composite below).
    float4 layer [[color(0)]];
#else
    float4 layer [[color(1)]];
#endif
};

fragment LayerOut line_fragment(LineOut in [[stage_in]], constant LineUniforms &lu [[buffer(3)]])
{
    float d = segmentDistance(in.px, in.a, in.b);
    float core = 1.0 - smoothstep(lu.halfWidth - lu.aa * 0.5, lu.halfWidth + lu.aa * 0.5, d);

    float glow = 0.0;
    if (lu.glowIntensity > 0.0) {
        float wave = sin(lu.time * lu.pulseSpeed * 6.2831853 - in.px.x * 0.006);
        float pulse = max(0.0, 1.0 + lu.pulseAmount * wave);
        float x = max(d - lu.halfWidth, 0.0) / max(lu.glowRadius, 1e-3);
        glow = lu.glowIntensity * pulse * exp(-pow(x, lu.glowFalloff));
    }

    float heat = saturate(lu.coreHeat * min(lu.glowIntensity, 1.0));
    float3 coreColor = mix(lu.lineColor.rgb, float3(1.0), heat);
    float coreA = core * lu.lineColor.a;

    LayerOut out;
    // Glow is additive light (rgb only); alpha carries core coverage. Both terms only fall with distance.
    out.layer = float4(coreColor * coreA + lu.glowColor.rgb * (lu.glowColor.a * glow), coreA);
    return out;
}

// MARK: Depth chart (one instance per price level, best price first; each side is a draw of its own)
//
// ChartUniforms is the camera here too: x is price, y is cumulative size. Each level draws the riser at its price
// and the tread to the next one. LineUniforms are per side.

struct DepthUniforms {
    float blend;    // 0: the curve that was on screen, 1: the newest book
    float edge;     // where the last tread ends, relative price past the edge of the view
    float snap;     // 1 aligns the line to whole pixels, for a chart at rest
    float _pad0;
    uint count;     // levels in the buffer
    uint side;      // 0 bids, 1 asks
    uint _pad2;
    uint _pad3;
    float4 kernels; // shares of the glow's four widths
};

// Radii of the glow's kernels as parts of its extent. Must match DepthGlow.radii.
constant float4 depthGlowRadii = float4(1.0, 0.6, 0.3, 0.1);

static inline float depthCumulative(float4 level, constant DepthUniforms &du) {
    return mix(level.y, level.z, du.blend); // price, cumulative size before, cumulative size after
}

static inline float2 depthToPx(float price, float cumulative, constant ChartUniforms &u) {
    float2 p = float2((price - u.xLo) / (u.xHi - u.xLo), (cumulative - u.yLo) / (u.yHi - u.yLo)) * u.viewportSize;
    // Far-off levels only need to land outside the view, at a distance the line's SDF stays exact for.
    return clamp(p, float2(-1000.0), u.viewportSize + 1000.0);
}

static inline float depthNextPrice(uint iid, const device float4 *levels, constant DepthUniforms &du) {
    return iid + 1 < du.count ? levels[iid + 1].x : du.edge;
}

vertex FillOut depth_fill_vertex(uint vid [[vertex_id]],
                                 uint iid [[instance_id]],
                                 constant ChartUniforms &u [[buffer(0)]],
                                 const device float4 *levels [[buffer(1)]],
                                 constant DepthUniforms &du [[buffer(2)]])
{
    float2 q = quadCorner(vid);
    float price = q.x > 0.5 ? depthNextPrice(iid, levels, du) : levels[iid].x;
    float2 p = depthToPx(price, q.y > 0.5 ? depthCumulative(levels[iid], du) : 0.0, u);
    FillOut out;
    out.position = toClip(p, u.viewportSize);
    out.y = p.y;
    return out;
}

vertex LineOut depth_line_vertex(uint vid [[vertex_id]],
                                 uint iid [[instance_id]],
                                 constant ChartUniforms &u [[buffer(0)]],
                                 const device float4 *levels [[buffer(1)]],
                                 constant DepthUniforms &du [[buffer(2)]],
                                 constant LineUniforms &lu [[buffer(3)]])
{
    float price = levels[iid].x;
    float after = depthCumulative(levels[iid], du);
    bool riser = vid < 6;
    float before = iid > 0 ? depthCumulative(levels[iid - 1], du) : 0.0;
    float next = depthNextPrice(iid, levels, du);
    float2 a = depthToPx(price, riser ? before : after, u);
    float2 b = depthToPx(riser ? price : next, after, u);

    // Between the best prices of two books, levels grow from nothing or shrink to it. They get a line only while they
    // stand clear of the bottom edge, or a flat one would flash up along it. Levels in both books always have theirs.
    float2 ends = levels[iid].yz * u.viewportSize.y / (u.yHi - u.yLo);
    bool stands = min(ends.x, ends.y) > 0.0 || mix(ends.x, ends.y, du.blend) > min(1.0, max(ends.x, ends.y) * 0.5);

    LineOut out;
    if (!stands) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.px = out.a = out.b = float2(0.0);
        return out;
    }

    // Centers sit on pixel edges for an even width and on pixel centers for an odd one.
    float2 offset = fract(lu.halfWidth);
    a = mix(a, round(a - offset) + offset, du.snap);
    b = mix(b, round(b - offset) + offset, du.snap);

    out.px = mix(min(a, b) - lu.extent, max(a, b) + lu.extent, quadCorner(vid));
    out.position = toClip(out.px, lu.viewportSize);
    out.a = a;
    out.b = b;
    return out;
}

struct CompositeOut {
    float4 position [[position]];
};

// The glow of the depth chart. The distance to a staircase has a crease at every inner corner, and a glow that follows it
// shows them as dark seams. So this glow is the curve blurred, by kernels of the form (1 - r^2)^2: their integral along a
// segment is a polynomial, so segments simply add up, however the curve is cut. A straight line shines with (1 - d^2)^2.5
// at distance d; DepthGlow weighs four widths of it to match the falloff of line_fragment.

struct DepthGlowOut {
    float4 position [[position]];
    float2 px;
    float2 a [[flat]];
    float2 b [[flat]];
    float weight [[flat]];
    uint side [[flat]];
};

vertex DepthGlowOut depth_glow_vertex(uint vid [[vertex_id]],
                                      uint iid [[instance_id]],
                                      constant ChartUniforms &u [[buffer(0)]],
                                      const device float4 *points [[buffer(1)]],
                                      constant DepthUniforms &du [[buffer(2)]],
                                      constant LineUniforms &lu [[buffer(3)]])
{
    // From this point of the curve to the next one, or flat to the edge.
    float4 from = points[iid];
    float4 to = iid + 1 < du.count ? points[iid + 1] : float4(du.edge, from.yzw);
    float2 a = depthToPx(from.x, depthCumulative(from, du), u);
    float2 b = depthToPx(to.x, depthCumulative(to, du), u);

    DepthGlowOut out;
    // Levels that grow from nothing or shrink to it light up as they rise.
    float2 ends = to.yz * u.viewportSize.y / (u.yHi - u.yLo);
    out.weight = min(ends.x, ends.y) > 0.0 ? 1.0 : saturate(2.0 * mix(ends.x, ends.y, du.blend) / max(max(ends.x, ends.y), 1e-6));
    out.side = du.side;
    float2 d = b - a;
    float len = length(d);
    if (len < 1e-4 || out.weight <= 0.0) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.px = out.a = out.b = float2(0.0);
        return out;
    }
    float2 dir = d / len;
    float2 q = quadCorner(vid);
    out.px = a + dir * mix(-lu.extent, len + lu.extent, q.x) + float2(-dir.y, dir.x) * mix(-lu.extent, lu.extent, q.y);
    out.position = toClip(out.px, lu.viewportSize);
    out.a = a;
    out.b = b;
    return out;
}

static inline float depthGlowPulse(float x, constant LineUniforms &lu) {
    return max(0.0, 1.0 + lu.pulseAmount * sin(lu.time * lu.pulseSpeed * 6.2831853 - x * 0.006));
}

// The core of line_fragment, with its own glow but none beside it.
fragment LayerOut depth_line_fragment(LineOut in [[stage_in]], constant LineUniforms &lu [[buffer(3)]])
{
    float d = segmentDistance(in.px, in.a, in.b);
    float core = 1.0 - smoothstep(lu.halfWidth - lu.aa * 0.5, lu.halfWidth + lu.aa * 0.5, d);
    float heat = saturate(lu.coreHeat * min(lu.glowIntensity, 1.0));
    float3 color = mix(lu.lineColor.rgb, float3(1.0), heat) * lu.lineColor.a
        + lu.glowColor.rgb * (lu.glowColor.a * lu.glowIntensity * depthGlowPulse(in.px.x, lu));
    LayerOut out;
    out.layer = float4(color * core, core * lu.lineColor.a);
    return out;
}

// Adds the segment's light to the layer, split into its horizontal and vertical shares: the bids' in rg, the asks' in ba.
fragment LayerOut depth_glow_fragment(DepthGlowOut in [[stage_in]],
                                      constant DepthUniforms &du [[buffer(2)]],
                                      constant LineUniforms &lu [[buffer(3)]])
{
    float2 dir = normalize(in.b - in.a);
    float2 pa = in.a - in.px;
    float4 scale = 1.0 / (depthGlowRadii * lu.extent);
    float4 h = (pa.x * dir.y - pa.y * dir.x) * scale;
    float4 s2 = max(1.0 - h * h, 0.0);
    float4 s = sqrt(s2);
    float along = dot(pa, dir);
    float4 t0 = clamp(along * scale, -s, s);
    float4 t1 = clamp((along + length(in.b - in.a)) * scale, -s, s);
    float4 q0 = t0 * t0, q1 = t1 * t1;
    float4 light = t1 * (s2 * s2 + q1 * (q1 * 0.2 - s2 * (2.0 / 3.0))) - t0 * (s2 * s2 + q0 * (q0 * 0.2 - s2 * (2.0 / 3.0)));
    float sum = in.weight * (15.0 / 16.0) * dot(max(light, 0.0), du.kernels);
    LayerOut out;
    float2 shares = sum * abs(dir);
    out.layer = in.side == 0 ? float4(shares, 0.0, 0.0) : float4(0.0, 0.0, shares);
    return out;
}

// A slope of small steps is up to 1.4 times as long as the slope itself and would outshine a flat line if treads and risers
// just added up. As the sides of a triangle they give the slope's own length, but leave a single corner dark. This is between.
static inline float depthGlowSum(float2 light) {
    float2 l = light * sqrt(light);
    float sum = l.x + l.y;
    return sum > 0.0 ? pow(sum, 2.0 / 3.0) : 0.0;
}

// Gives the light its color, in place, before the lines are drawn over it.
#if defined(DECHART_SIMULATOR)
fragment LayerOut depth_light_fragment(CompositeOut in [[stage_in]], texture2d<float> layer [[texture(0)]],
                                       constant LineUniforms &bid [[buffer(2)]], constant LineUniforms &ask [[buffer(3)]])
{
    constexpr sampler nearest(coord::pixel, filter::nearest);
    float4 field = layer.sample(nearest, in.position.xy);
#else
fragment LayerOut depth_light_fragment(CompositeOut in [[stage_in]], float4 field [[color(1)]],
                                       constant LineUniforms &bid [[buffer(2)]], constant LineUniforms &ask [[buffer(3)]])
{
#endif
    LayerOut out;
    out.layer = float4(0.0);
    if (max(max(field.r, field.g), max(field.b, field.a)) <= 0.0) return out;
    float b = depthGlowSum(field.rg) * bid.glowIntensity * depthGlowPulse(in.position.x, bid);
    float a = depthGlowSum(field.ba) * ask.glowIntensity * depthGlowPulse(in.position.x, ask);
    // Where the sides meet, the nearer one's light fades out before the other's begins, instead of mixing to a third color.
    float ratio = min(a, b) / max(max(a, b), 1e-6);
    float left = 1.0 - ratio * ratio;
    float3 light = b >= a ? bid.glowColor.rgb * (bid.glowColor.a * b) : ask.glowColor.rgb * (ask.glowColor.a * a);
    out.layer = float4(light * left, 0.0);
    return out;
}

// MARK: Composite the line layer over the frame (programmable blending reads the layer in tile memory)

vertex CompositeOut composite_vertex(uint vid [[vertex_id]])
{
    float2 uv = float2((vid << 1) & 2, vid & 2);
    CompositeOut out;
    out.position = float4(uv * 2.0 - 1.0, 0.0, 1.0);
    return out;
}

#if defined(DECHART_SIMULATOR)
// The iOS Simulator cannot read render targets from a fragment shader (programmable blending /
// framebuffer fetch fails pipeline creation with "reading from a rendertarget is not supported").
// There the line layer is rendered into a stored private texture in a separate pass, and this
// composite samples it as an ordinary texture. Same blend math, same pixels.
fragment float4 composite_fragment(CompositeOut in [[stage_in]], texture2d<float> layer [[texture(0)]])
{
    constexpr sampler nearest(coord::pixel, filter::nearest);
    return layer.sample(nearest, in.position.xy);
}
#else
fragment float4 composite_fragment(CompositeOut in [[stage_in]], float4 layer [[color(1)]])
{
    // Blend state: dst = src + dst * (1 - src.a). Glow adds light; the opaque core covers.
    return layer;
}
#endif

#endif

#if !defined(DECHART_WITHOUT_HEATMAP)
// MARK: Order book heatmap (one quad per column: a snapshot, or the maximum over several)

// Layouts must match HeatmapUniforms and HeatmapDrawUniforms (HeatmapLayer.swift) and OrderBookColumn
// (OrderBookSegment.swift).

struct HeatmapUniforms {
    float4 bidColor;
    float4 askColor;
    float4 wallColor;
    float opacity;
    float gain;
    float contrast;
    float codeLow;
    float codeScale;
    float slotMs;
    uint candleCount;
    uint _pad;
};

struct HeatmapDrawUniforms {
    long startMs;
    uint firstHeader;
    uint count;
    uint endMs;
    uint candleLow;
    uint candleHigh;
    int referenceBucket;
    float referencePrice;
    float bucketSize;
    float bucketsPerPixel;
    uint level;
};

struct HeatmapColumn {
    uint offset;
    int low;
    uint rows;            // 0 in a pause
    uint startMs;
    uint endMs;           // 0: until the snapshot after it. In a pause: when the next book comes, if known
};

constant int HEATMAP_PRICE_LEVELS = 6;

// Candle index plus the fraction of its slot for a time. Times in missing candles have no slot and
// collapse onto the edge of the last one, as do times before the first and after the newest candle.
static inline float heatmapPosition(long t, constant ChartUniforms &u, constant HeatmapUniforms &h,
                                    constant HeatmapDrawUniforms &d, const device long *times)
{
    uint lo = d.candleLow, hi = d.candleHigh;
    while (lo + 1 < hi) {
        uint mid = (lo + hi) / 2;
        if (times[mid] <= t) lo = mid; else hi = mid;
    }
    long since = t - times[lo];
    float fraction = 0.0;
    if (since > 0) {
        float length = lo + 1 < h.candleCount ? float(times[lo + 1] - times[lo]) : h.slotMs;
        if (length > h.slotMs * 1.5) length = h.slotMs;
        fraction = min(float(since) / max(length, 1.0), 1.0);
    }
    return float(int(lo) - u.xOrigin) + fraction;
}

struct HeatmapOut {
    float4 position [[position]];
    float row;                     // buckets above the column's lowest edge
    uint offset [[flat]];
    int low [[flat]];
    int rows [[flat]];
};

vertex HeatmapOut heatmap_vertex(uint vid [[vertex_id]],
                                 uint iid [[instance_id]],
                                 constant ChartUniforms &u [[buffer(0)]],
                                 constant HeatmapUniforms &h [[buffer(8)]],
                                 constant HeatmapDrawUniforms &d [[buffer(9)]],
                                 const device HeatmapColumn *columns [[buffer(11)]],
                                 const device long *times [[buffer(12)]])
{
    HeatmapColumn c = columns[iid];
    float2 q = quadCorner(vid);
    float pixels = u.viewportSize.x / max(u.xHi - u.xLo, 1e-3);
    float x = (heatmapPosition(d.startMs + long(c.startMs), u, h, d, times) - u.xLo) * pixels;
    if (q.x > 0.5) {
        // A column lasts until the snapshot after it, whose own column comes first in the buffer.
        bool isLast = iid + 1 >= d.firstHeader + d.count;
        uint t = c.endMs != 0 ? min(c.endMs, d.endMs) : isLast ? d.endMs : columns[(iid + 1 - d.firstHeader) << d.level].startMs;
        float end = (heatmapPosition(d.startMs + long(t), u, h, d, times) - u.xLo) * pixels;
        uint resumes = d.endMs;
        if (!isLast) {
            HeatmapColumn next = columns[iid + 1];
            resumes = next.rows > 0 ? next.startMs : max(next.endMs, t);
        }
        float light = resumes > t ? (heatmapPosition(d.startMs + long(resumes), u, h, d, times) - u.xLo) * pixels : end;
        if (light > end && light - end < 1.0) {
            x = light; // a pause shorter than a pixel would flicker while panning
        } else {
            // With nothing behind it, the column may hold only a few snapshots. A full pixel keeps it from falling
            // between two pixel centers.
            bool endsHere = isLast || c.endMs != 0 || columns[(iid + 1 - d.firstHeader) << d.level].rows == 0;
            x = endsHere && end > x ? max(end, x + 1.0) : end;
        }
    }

    // Buckets are centered on their price.
    float row = q.y * float(c.rows);
    float price = d.referencePrice + (float(c.low - d.referenceBucket) - 0.5 + row) * d.bucketSize;
    float y = (price - u.yLo) * u.viewportSize.y / max(u.yHi - u.yLo, 1e-9);

    HeatmapOut out;
    out.position = toClip(float2(x, y), u.viewportSize);
    out.row = row;
    out.offset = c.offset;
    out.low = c.low;
    out.rows = int(c.rows);
    return out;
}

fragment float4 heatmap_fragment(HeatmapOut in [[stage_in]],
                                 constant HeatmapUniforms &h [[buffer(8)]],
                                 constant HeatmapDrawUniforms &d [[buffer(9)]],
                                 const device ushort *cells [[buffer(10)]])
{
    // The buckets this pixel covers. One when zoomed in, so cell edges stay sharp.
    float reach = d.bucketsPerPixel > 1.0 ? d.bucketsPerPixel * 0.5 : 0.0;
    int top = in.low + in.rows - 1;
    int a = clamp(in.low + int(floor(in.row - reach)), in.low, top);
    int b = clamp(in.low + int(floor(in.row + reach)), in.low, top);

    // Climb the price pyramid until a handful of cells covers them; the largest size wins, so no wall is skipped.
    const device ushort *level = cells + in.offset;
    int low = in.low;
    for (int p = 1; p < HEATMAP_PRICE_LEVELS && b - a > 3; p++) {
        level += top - low + 1;
        low >>= 2;
        top >>= 2;
        a >>= 2;
        b >>= 2;
    }
    uint best = 0;
    for (int i = a; i <= min(b, a + 64); i++) {
        uint code = level[i - low];
        if ((code & 0x7fff) > (best & 0x7fff)) best = code;
    }
    if (best == 0) discard_fragment();

    // Codes are logarithmic, so this is a log scale. The regular range fills most of the ramp; sizes beyond it
    // ease into the rest instead of clipping, so an exceptional wall still stands out from a common one.
    float s = max((float(best & 0x7fff) - h.codeLow) * h.codeScale * h.gain, 0.0);
    float t = s < 1.0 ? 0.7 * pow(s, h.contrast) : 1.0 - 0.3 * exp(-2.5 * (s - 1.0));
    // Brightness only rises with size: the side's color, a light tint of it, then the wall color. Going through
    // the tint keeps blue from turning gray on its way to a warm wall color.
    float4 side = (best & 0x8000) ? h.askColor : h.bidColor;
    float3 color = mix(side.rgb, mix(side.rgb, float3(1.0), 0.45), smoothstep(0.3, 0.75, t));
    float wall = smoothstep(0.75, 0.88, t) * h.wallColor.a;
    color = mix(color, h.wallColor.rgb, wall);
    float alpha = h.opacity * min(t * 1.15, 1.0) * mix(side.a, 1.0, wall);
    return float4(color * alpha, alpha);
}
#endif
