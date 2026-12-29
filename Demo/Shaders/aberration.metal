// Splits colors around the last price, like the edge of a lens. Stronger while the newest candle moves.

float4 effect(float4 color, ChartInput in, Params p, ChartFrame frame) {
    float2 away = in.position - in.lastPrice;
    float d = length(away);
    float falloff = exp(-pow(d / (p.radius * in.scale), 2.0));
    float move = mix(1.0, saturate(abs(in.change) * 8.0), p.reactive);
    float2 offset = (d > 1e-3 ? away / d : float2(0.0)) * p.amount * in.scale * falloff * move
                  * smoothstep(0.0, 24.0 * in.scale, d); // the price itself stays sharp
    if (dot(offset, offset) < 0.01) return color;

    // Six samples from red to blue, so the split is a spectrum and not three copies.
    float3 sum = 0.0, weight = 0.0;
    for (int i = 0; i < 6; ++i) {
        float t = float(i) / 5.0;
        float3 w = float3(smoothstep(0.7, 0.0, t), 1.0 - abs(t * 2.0 - 1.0), smoothstep(0.3, 1.0, t));
        sum += frame.sample((in.position + offset * (t * 2.0 - 1.0)) / in.size).rgb * w;
        weight += w;
    }
    return float4(sum / weight, color.a);
}
