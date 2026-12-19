import Foundation

/// Exact MSL port of `spatial-engine.mjs` lines 58-174 (C-infinity optical radial portal).
let portalMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct PortalUniforms {
    float2 boxMin;
    float2 boxSize;
    float immersion;
    float padding;
};

vertex VertexOut portalVertex(uint vid [[vertex_id]]) {
    float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    VertexOut out;
    float2 p = positions[vid];
    out.position = float4(p, 0.0, 1.0);
    out.uv = float2((p.x + 1.0) * 0.5, 1.0 - (p.y + 1.0) * 0.5);
    return out;
}

static inline float sdRoundBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static inline float ign(float2 px) {
    return fract(52.9829189 * fract(dot(px, float2(0.06711056, 0.00583715))));
}

static inline float3 sampleSceneLod(texture2d<float> tex, sampler samp, float2 uv, float lod) {
    float2 c = clamp(uv, float2(0.012), float2(0.988));
    return tex.sample(samp, c, level(lod)).rgb;
}

fragment float4 portalFragment(
    VertexOut in [[stage_in]],
    texture2d<float> uScene [[texture(0)]],
    sampler uSamp [[sampler(0)]],
    constant PortalUniforms &u [[buffer(0)]]
) {
    float2 photoUv = (in.uv - u.boxMin) / u.boxSize;
    float2 q = photoUv - 0.5;

    if (u.immersion <= 0.002) {
        float dWin = sdRoundBox(q, float2(0.495, 0.495), 0.055);
        float a = 1.0 - smoothstep(-0.004, 0.006, dWin);
        float3 c = sampleSceneLod(uScene, uSamp, photoUv, 0.0);
        return float4(c * a, a);
    }

    float2 absQ = max(abs(q), float2(1e-4));
    float rSoft = pow(pow(absQ.x, 3.4) + pow(absQ.y, 3.4), 1.0 / 3.4);

    float tRaw = clamp((rSoft - 0.29) / 0.34, 0.0, 1.0);
    float blurT = tRaw * tRaw * tRaw * (tRaw * (tRaw * 6.0 - 15.0) + 10.0) * u.immersion;

    if (blurT <= 0.0005) {
        return float4(sampleSceneLod(uScene, uSamp, photoUv, 0.0), 1.0);
    }

    float knee = 0.29;
    float rimCap = 0.458;
    float spanCap = rimCap - knee;
    float mappedR = rSoft <= knee ? rSoft : knee + spanCap * tanh((rSoft - knee) / spanCap);
    float effR = mix(rSoft, mappedR, u.immersion);
    float2 anchorQ = q * (effR / max(rSoft, 1e-4));

    float rLen = max(length(q), 1e-4);
    float2 radDir = q / rLen;
    float2 tanDir = float2(-radDir.y, radDir.x);

    float beyond = min(max(0.0, rSoft - 0.44), 0.55);
    float b2 = blurT * blurT;

    float radialSpan = min(b2 * 0.20 + beyond * 0.14 * u.immersion, 0.34);
    float pullDepth = b2 * 0.065 + (1.0 - exp(-beyond * 2.0)) * 0.06 * u.immersion;
    float tanSpan = b2 * 0.115 + beyond * 0.055 * u.immersion;
    float baseLod = b2 * 3.6 + clamp(beyond * 1.8, 0.0, 1.4) * u.immersion;

    float jitter = ign(in.position.xy) - 0.5;
    constexpr int TAPS = 18;
    float3 accum = float3(0.0);
    float wSum = 0.0;

    for (int i = 0; i < TAPS; i++) {
        float f = (float(i) + 0.5 + jitter * 0.4) / float(TAPS);
        float rStep = (f - 0.12 * (1.0 - blurT)) * radialSpan + pullDepth * f;
        float phase = sin(float(i) * 2.39996 + jitter * 3.14159);
        float tOff = phase * tanSpan * (0.25 + 0.75 * f);

        float2 sampleQ = anchorQ - radDir * rStep + tanDir * tOff;
        float2 sUv = sampleQ + 0.5;
        float tapLod = baseLod + f * (1.4 * blurT);

        float w = exp(-1.6 * f * f) * (0.75 + 0.25 * (1.0 - f));
        accum += sampleSceneLod(uScene, uSamp, sUv, tapLod) * w;
        wSum += w;
    }

    float3 col = accum / max(wSum, 1e-4);

    float farGlow = clamp(beyond * 1.4 + b2 * 0.35, 0.0, 1.0);
    float lum = dot(col, float3(0.2126, 0.7152, 0.0722));
    col = mix(float3(lum), col, 1.0 + 0.12 * farGlow);
    col *= mix(1.0, 0.64, farGlow * 0.85);

    float dWin = sdRoundBox(q, float2(0.495, 0.495), 0.055);
    float outerAlpha = mix(1.0 - smoothstep(-0.004, 0.006, dWin), 1.0, u.immersion);
    return float4(col * outerAlpha, outerAlpha);
}
"""
