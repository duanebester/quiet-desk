struct Params {
    float light_x;
    float light_y;
    float level;
    uint surface;
};

float4 shade(ShadeInput in, constant Params& parameters) {
    float2 uv = in.uv;
    float2 light = float2(parameters.light_x, parameters.light_y);
    bool rail = parameters.surface == 1;
    float3 frost = rail ? float3(0.927, 0.963, 0.982) : float3(0.914, 0.949, 0.969);
    float3 cool = rail ? float3(0.81, 0.88, 0.92) : float3(0.77, 0.85, 0.94);
    // Measure the clock highlight in points, so it remains round as the panel grows.
    // The narrow rail gets a static wash and only the light-facing edges brighten.
    float2 offset = rail ? (uv - light) * float2(0.6, 2.2)
                         : (uv - light) * in.size / float2(146.0, 101.0);
    float wash = 1.0 - smoothstep(0.0, 1.0, dot(offset, offset));
    float facing_edge = min(uv.x * in.size.x, uv.y * in.size.y);
    float rim = 1.0 - smoothstep(0.0, rail ? 4.0 : 2.0, facing_edge);
    float3 glass = mix(frost, cool, 0.22 * uv.y);
    glass = mix(glass, float3(1.0), parameters.level * (0.58 * wash + 0.19 * rim));
    return float4(glass, 1.0);
}
