// Northern lights behind the chart. They rise from the last price and take the color of its direction.

static float hash(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float noise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash(i), hash(i + float2(1, 0)), f.x),
               mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), f.x), f.y);
}

float4 effect(float4 color, ChartInput in, Params p) {
    // Candles and lines cover the light; the empty background lets it through.
    float cover = saturate(distance(color.rgb, in.background.rgb) * 3.5);
    if (cover == 1.0) return color;

    float t = in.time * p.speed;
    float x = in.uv.x * in.size.x / in.size.y; // same shapes on wide and tall charts
    // The foot of the curtains follows the last price while it is in view.
    float foot = mix(0.72, clamp(in.lastPrice.y / in.size.y, 0.4, 0.9), p.follow);

    // `change` eases with the live candle, so the color turns smoothly. It passes through the crown color,
    // because green and red mixed directly are a muddy brown.
    float turn = clamp(in.change * 30.0, -1.0, 1.0);
    float3 base = mix(p.crown.rgb, turn > 0.0 ? p.up.rgb : p.down.rgb, smoothstep(0.0, 0.8, abs(turn)));

    float3 aurora = 0.0;
    for (int i = 0; i < 3; ++i) {
        float k = float(i);
        // A ribbon that folds slowly, seen edge-on where it turns.
        float fold = noise(float2(x * 1.3 + k * 11.7 + t * 0.05, t * 0.07 + k * 3.0));
        float fine = noise(float2(x * 3.7 - t * 0.09, k * 5.0 + t * 0.11));
        float h = foot + 0.10 - k * 0.15 + (fold - 0.5) * 0.55 + (fine - 0.5) * 0.10 - in.uv.y;
        if (h < -0.035) continue; // below this ribbon
        // Rays stand on the ribbon and lean with its folds.
        float along = x * 14.0 + fold * 16.0 + k * 40.0;
        float rays = 0.35 + 0.45 * noise(float2(along + t * 0.25, t * 0.18)) + 0.35 * pow(noise(float2(along * 3.1 - t * 0.4, k)), 2.0);
        float reach = 0.16 + 0.20 * noise(float2(along * 0.35, k * 9.0 + t * 0.08));
        float body = smoothstep(-0.035, 0.03, h) * exp(-max(h, 0.0) / reach);
        // Where the ribbon is thin the light fades out, so it never becomes an even haze.
        float patch = smoothstep(0.22, 0.75, noise(float2(x * 0.9 - t * 0.04 + k * 5.1, k * 2.0 + t * 0.05)));
        float3 tint = mix(base, p.crown.rgb, smoothstep(0.02, 0.30, h));
        aurora += tint * body * rays * patch * (1.0 - 0.2 * k);
    }
    aurora *= p.intensity * 0.54;
    // Hides 8-bit banding in the dark gradient.
    aurora += (hash(in.position + fract(in.time) * 61.0) - 0.5) / 255.0;

    return float4(color.rgb + max(aurora, 0.0) * (1.0 - cover), color.a);
}
