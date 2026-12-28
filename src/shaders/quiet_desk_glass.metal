struct Params {
    float light_x;
    float light_y;
    float level;
    uint surface;
};

float glow(float2 delta, float falloff) {
    return exp2(-falloff * dot(delta, delta));
}

// Thin-film interference follows Halo's moving spectrum, biased toward ice and orchid.
float3 film(float angle) {
    return float3(0.58, 0.61, 0.81) + float3(0.42, 0.37, 0.19) *
           cos(angle + float3(0.0, 2.1, 4.2));
}

// A radial cut catches the light on opposite sides of the titanium bezel.
float3 crystal(float2 p, float2 light, float level) {
    float r = length(p);
    float2 normal = p / max(r, 0.001);
    float2 source = normalize(float3(light - 0.5, 0.36)).xy;
    float facing = dot(normal, source);
    float3 blue = float3(0.22, 0.66, 1.0);
    float3 violet = float3(0.52, 0.35, 1.0);
    float3 dial = float3(0.035, 0.055, 0.108) + 0.032 * (1.0 - p.y);
    dial += level * (blue * glow(p - source, 3.8) * 0.29 + violet * glow(p + source, 4.0) * 0.19);
    // A domed crystal reflects a softbox above the hands and a moving lamp at the rim.
    float depth = sqrt(saturate(1.0 - r * r));
    float3 tint = film(dot(p, float2(3.8, -4.9)) + 5.2 * depth + 2.4 * source.x);
    float glint = saturate(dot(float3(p, depth), normalize(float3(source, 0.8))));
    float arc = p.y + 0.43 - 0.27 * p.x + 0.32 * r * r - source.y * 0.24;
    float reflection = 1.0 - smoothstep(-0.18, 0.01, arc);
    dial += level * tint * (0.37 * (1.0 - depth) + 0.21 * reflection);
    dial += level * (0.25 * pow(glint, 24.0) + 0.085 * exp2(-60.0 * abs(arc)));
    dial += blue * (0.12 + level * 0.5 * abs(facing)) * exp2(-65.0 * abs(r - 0.889));
    float brush = 0.025 * sin(r * 610.0);
    float shine = pow(abs(facing), 6.0) + 0.4 * pow(1.0 - abs(facing), 8.0);
    float3 metal = float3(0.17, 0.21, 0.31) + brush + 0.08 * cos((r - 0.944) * 79.0);
    float3 silver = mix(float3(0.6, 0.76, 1.0), tint, 0.42);
    metal += level * (shine + 0.32) * silver;
    metal += (0.22 + level * shine) * exp2(-165.0 * abs(r - 0.985));
    metal += 0.3 * exp2(-140.0 * abs(r - 0.924));
    return mix(dial, metal, smoothstep(0.909, 0.918, r));
}

float4 shade(ShadeInput in, constant Params& parameters) {
    float2 uv = in.uv;
    float level = parameters.level;
    // Keep the idle tint fixed as the reflection fades out at its last pointer position.
    float hover = saturate((level - 0.35) / 0.65);
    float2 light = float2(parameters.light_x, parameters.light_y);
    if (parameters.surface == 3) {
        float2 lamp = mix(float2(0.24, 0.16), light, hover);
        return float4(crystal(2.0 * uv - 1.0, lamp, level * 0.65), 1.0);
    }

    float3 blue = float3(0.06, 0.39, 0.69);
    float3 violet = float3(0.39, 0.17, 0.7);
    float3 color = float3(0.024, 0.035, 0.087);
    if (parameters.surface == 0) {
        color += level * blue * glow(uv - float2(0.18, 0.16), 8.0);
        color += level * violet * glow(uv - float2(0.86, 0.84), 7.0);
        color += level * float3(0.35, 0.11, 0.27) * glow(uv - float2(0.94, 0.1), 12.0);
        return float4(color, 1.0);
    }

    // Distance in points keeps the polished lip the same width on the dock and panels.
    float2 q = abs(in.position - in.size * 0.5) - in.size * 0.5 + 24.0;
    float depth = max(0.0, 24.0 - length(max(q, 0.0)) - min(max(q.x, q.y), 0.0));
    float bend = exp2(-depth * 0.34);
    float2 lens = uv + (uv - 0.5) * bend * 0.2;
    float2 delta = lens - light;
    float proximity = glow(delta, 8.0);
    float3 edge = film(dot(lens, float2(5.8, -4.9)) + 1.6 * bend);
    float lip = 1.0 - smoothstep(0.35, 1.65, depth);
    float bevel = exp2(-0.7 * abs(depth - 3.2));
    float sweep = delta.x + 0.32 * delta.y;
    float sheen = exp2(-17.0 * abs(sweep));
    color += float3(0.035, 0.043, 0.069) + 0.032 * (1.0 - uv.y);
    color += hover * (0.09 * blue * proximity + 0.074 * edge * sheen);
    color += edge * (0.06 * level + 0.22 * hover * sheen) * (bend + 0.45 * bevel);
    color += lip * (0.14 + 0.23 * level * edge + hover * (0.35 * sheen + 0.2 * proximity));
    float transmission = parameters.surface == 2 ? 0.32 : 0.23;
    return float4(color, 1.0 - transmission * (1.0 - lip));
}
