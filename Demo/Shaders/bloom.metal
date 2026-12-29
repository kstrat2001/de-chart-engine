// Light that spills from the bright parts of the chart.

float4 prefilter(float4 color, ChartInput in, Params p) {
    // Brightness over the background, so the threshold means the same on any theme.
    float level = max3(color.r, color.g, color.b) - max3(in.background.r, in.background.g, in.background.b);
    return float4(color.rgb * smoothstep(p.threshold - 0.1, p.threshold + 0.1, level), 1.0);
}

float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) {
    float r = p.radius * in.scale;
    // A tight core with a wide haze looks like a lens; a single blur looks like fog.
    float3 light = frame.blurred(in.uv, r * 0.2).rgb * 0.45
                 + frame.blurred(in.uv, r * 0.5).rgb * 0.35
                 + frame.blurred(in.uv, r).rgb * 0.45;
    // Overlapping red and green light turns gray; more saturation keeps the hue of the nearest candles.
    float gray = dot(light, float3(0.33));
    light = max(mix(float3(gray), light, 1.5), 0.0) * p.intensity;
    // Screen blend: bright areas saturate gently and keep their shape.
    return float4(1.0 - (1.0 - color.rgb) * exp(-light), color.a);
}
