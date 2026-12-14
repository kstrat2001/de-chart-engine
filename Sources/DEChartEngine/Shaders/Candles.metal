#include <metal_stdlib>
using namespace metal;

#if __METAL_VERSION__ < 400 && !defined(DECHART_ALLOW_MSL3)
#error "DEChartEngine targets Metal Shading Language 4.0 or newer"
#endif

// Must match ChartUniforms / CandleInstance in CandleRenderer.swift.
struct ChartUniforms {
    float2 viewportSize;   // pixels
    float xLo;             // candle index at left edge
    float xHi;             // candle index at right edge
    float yLo;             // price at bottom (relative to a CPU-side base)
    float yHi;             // price at top
    float bodyFraction;
    float wickWidthPx;
    float4 upColor;
    float4 downColor;
};

struct CandleInstance {
    float index;
    float open;
    float high;
    float low;
    float close;
};

struct CandleVertexOut {
    float4 position [[position]];
    float4 color;
};

// 12 vertices per instance: a wick quad (0-5) then a body quad (6-11).
vertex CandleVertexOut candle_vertex(uint vid [[vertex_id]],
                                     uint iid [[instance_id]],
                                     constant ChartUniforms &u [[buffer(0)]],
                                     const device CandleInstance *candles [[buffer(1)]])
{
    CandleInstance c = candles[iid];
    uint part = vid / 6;
    uint corner = vid % 6;
    float2 q = float2((corner == 1 || corner == 3 || corner == 4) ? 1.0 : 0.0,
                      (corner == 2 || corner == 4 || corner == 5) ? 1.0 : 0.0);

    float pxPerCandle = u.viewportSize.x / max(u.xHi - u.xLo, 1e-3);
    float pxPerPrice = u.viewportSize.y / max(u.yHi - u.yLo, 1e-9);
    float cx = (c.index + 0.5 - u.xLo) * pxPerCandle;

    float halfW;
    float p0;
    float p1;
    if (part == 0) {
        halfW = u.wickWidthPx * 0.5;
        p0 = c.low;
        p1 = c.high;
    } else {
        halfW = max(0.5, pxPerCandle * u.bodyFraction * 0.5);
        p0 = min(c.open, c.close);
        p1 = max(c.open, c.close);
    }
    float y0 = (p0 - u.yLo) * pxPerPrice;
    float y1 = (p1 - u.yLo) * pxPerPrice;
    y1 = max(y1, y0 + 1.0); // doji stays visible

    float x = cx - halfW + q.x * 2.0 * halfW;
    float y = mix(y0, y1, q.y);

    CandleVertexOut out;
    out.position = float4(x / u.viewportSize.x * 2.0 - 1.0, y / u.viewportSize.y * 2.0 - 1.0, 0.0, 1.0);
    out.color = (c.close >= c.open) ? u.upColor : u.downColor;
    return out;
}

fragment float4 candle_fragment(CandleVertexOut in [[stage_in]])
{
    return in.color;
}
