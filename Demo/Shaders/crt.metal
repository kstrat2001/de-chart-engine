// An old monitor: a slightly curved tube, scanlines, a phosphor mask and a dim edge.

float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) {
    float2 c = in.uv * 2.0 - 1.0;
    float2 bent = c * (1.0 + p.curvature * 0.06 * (c.yx * c.yx));
    float2 uv = bent * 0.5 + 0.5;

    // The tube's edge, one point wide so it stays smooth.
    float2 edge = (1.0 - abs(bent)) * in.size * 0.5;
    float inside = saturate(min(edge.x, edge.y) / in.scale);

    // Red and blue land slightly off, more toward the sides.
    float2 split = c * p.bleed * in.scale / in.size;
    float3 light = float3(frame.sample(uv - split).r, frame.sample(uv).g, frame.sample(uv + split).b);
    light += frame.blurred(uv, 9.0 * in.scale).rgb * p.glow;

    // Three points per line. Bright lines are thicker, so candles stay solid and only the dark gaps deepen.
    float line = 0.5 + 0.5 * cos(uv.y * in.size.y / in.scale * 2.0943951);
    float bright = max3(light.r, light.g, light.b);
    light *= 1.0 - p.scanlines * (1.0 - line) * (1.0 - 0.55 * bright);
    // Red, green and blue stripes, one point each.
    float3 stripe = 0.5 + 0.5 * cos((in.position.x / in.scale + float3(0.0, -1.0, 1.0)) * 2.0943951);
    light *= mix(float3(1.0), 0.72 + 0.56 * stripe, p.mask);
    // A faint band rolling down the tube.
    light *= 1.0 + 0.035 * p.scanlines * smoothstep(0.75, 1.0, sin((uv.y - in.time * 0.09) * 6.2831853));

    light *= 1.0 + 0.18 * p.scanlines; // gives back what the gaps take
    float2 v = uv * (1.0 - uv);
    light *= mix(1.0, saturate(pow(16.0 * v.x * v.y, 0.22)), p.vignette);
    return float4(light * inside, color.a);
}
