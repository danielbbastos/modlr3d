//
//  Shaders.metal
//  modlr3d
//
//  All render pipelines for the CAD viewport: background gradient, lit solids,
//  procedural grid, unlit color (gizmo/lines), feature edges, sketch lines.
//

#include <metal_stdlib>
#include "ShaderTypes.h"

using namespace metal;

// Section view (spec §16.1): true when the fragment lies beyond the clip
// plane and must be discarded. clipEnabled == 0 keeps everything.
static bool sectionClipped(float3 worldPosition, constant FrameUniforms &frame) {
    return frame.clipEnabled > 0.5
        && dot(worldPosition, frame.clipPlane.xyz) + frame.clipPlane.w < 0.0;
}

// Visualization (spec §14): the sun's colour, and how far its light wraps
// around a surface. The modelling headlight keeps its soft half-Lambert wrap
// in white; a visualization sun is coloured and casts a firmer terminator.
static float3 keyLightColor(constant FrameUniforms &frame) {
    return frame.keyLightColor.w > 0.5 ? frame.keyLightColor.rgb : float3(1.0);
}
static float keyLightWrap(constant FrameUniforms &frame) {
    return frame.keyLightColor.w > 0.5 ? 0.2 : 0.5;
}

// MARK: - Background gradient (fullscreen triangle, no buffers)

struct FullscreenOut {
    float4 position [[position]];
    float2 uv;
};

vertex FullscreenOut vertex_fullscreen(uint vid [[vertex_id]]) {
    // Oversized triangle covering the screen: (-1,-1), (3,-1), (-1,3)
    float2 pos = float2(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0);
    FullscreenOut out;
    out.position = float4(pos, 0.999999, 1.0);
    out.uv = pos * 0.5 + 0.5;
    return out;
}

fragment float4 fragment_backgroundGradient(
    FullscreenOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]]
) {
    float t = saturate(in.uv.y);
    float4 color = mix(frame.backgroundBottom, frame.backgroundTop, t);
    // Subtle radial vignette so the center reads brighter, CAD-style.
    float2 centered = in.uv - float2(0.5, 0.45);
    float vignette = 1.0 - 0.18 * dot(centered, centered) * 2.2;
    return float4(color.rgb * vignette, 1.0);
}

// MARK: - Surface analysis (Display Modes ▸ Zebra / Curvature Map)

/// Zebra (1): black and white bands of the reflected view direction — a
/// break in a band's flow is a break in tangency or curvature. Curvature
/// (2): the normal's change per unit of surface, from screen-space
/// derivatives, as a log-scaled ramp by radius: blue flat (r ≥ 1 m), green
/// gentle, yellow, red tight (r ≤ 1 mm).
static float3 surfaceAnalysisColor(float mode, float3 N, float3 V, float3 worldPosition, float ndl) {
    if (mode < 1.5) {
        float3 R = reflect(-V, N);
        float band = step(0.5, fract(atan2(R.z, R.x) * 1.9098593 + R.y * 3.0));
        return mix(float3(0.06), float3(0.97), band) * (0.88 + 0.12 * ndl);
    }
    float dp = length(fwidth(worldPosition));
    float k = dp > 1e-7 ? length(fwidth(N)) / dp : 0.0;
    float t = k < 1e-4 ? 0.0 : saturate((log10(k) + 3.0) / 3.0);
    float3 ramp = t < 0.5
        ? mix(float3(0.15, 0.40, 0.95), float3(0.25, 0.85, 0.35), t * 2.0)
        : mix(float3(0.95, 0.85, 0.20), float3(0.95, 0.20, 0.15), (t - 0.5) * 2.0);
    return ramp * (0.6 + 0.4 * ndl);
}

// MARK: - Lit solid bodies

struct LitOut {
    float4 position [[position]];
    float3 worldPosition;
    float3 worldNormal;
    /// Body-local, mm: where a material pattern is computed.
    float3 localPosition;
    float3 localNormal;
};

// MARK: - Material patterns (spec §14 texture mapping)
//
// Computed from the body's own coordinates, so a pattern is fixed to the part.
// Mirrored in renderer.ts (LIT_FS) — keep the two in step.

static float patternHash(float3 p) {
    p = fract(p * 0.3183099 + 0.1);
    p *= 17.0;
    return fract(p.x * p.y * p.z * (p.x + p.y + p.z));
}

static float patternNoise(float3 x) {
    float3 i = floor(x);
    float3 f = fract(x);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(mix(patternHash(i + float3(0, 0, 0)), patternHash(i + float3(1, 0, 0)), f.x),
                   mix(patternHash(i + float3(0, 1, 0)), patternHash(i + float3(1, 1, 0)), f.x), f.y),
               mix(mix(patternHash(i + float3(0, 0, 1)), patternHash(i + float3(1, 0, 1)), f.x),
                   mix(patternHash(i + float3(0, 1, 1)), patternHash(i + float3(1, 1, 1)), f.x), f.y), f.z);
}

static float patternFbm(float3 p) {
    return patternNoise(p) * 0.5 + patternNoise(p * 2.03 + 1.7) * 0.3 + patternNoise(p * 4.01 + 3.1) * 0.2;
}

/// The `.image` pattern (7): the user's picture laid on the part from its
/// three sides, blended by how much the surface faces each (so a curve has
/// no hard seam); `size` is the picture's width in mm, its height follows
/// the picture, `rotation` turns it on every side. Each side reads the
/// right way round from outside the part.
static float3 imageAlbedo(texture2d<float> image, float3 tint, float size, float rotation, float3 P, float3 N) {
    constexpr sampler tiled(address::repeat, filter::linear, mip_filter::linear);
    float aspect = float(image.get_height()) / max(float(image.get_width()), 1.0);
    float c = cos(rotation), s = sin(rotation);
    float3 q = P / max(size, 1e-4);
    float3 w = pow(abs(N), float3(4.0));
    w /= max(w.x + w.y + w.z, 1e-5);
    float2 uvs[3] = {
        float2(-sign(N.x) * q.z, q.y),   // seen from ±X
        float2(q.x, -sign(N.y) * q.z),   // from above / below
        float2(sign(N.z) * q.x, q.y),    // from ±Z
    };
    float3 color = float3(0.0);
    for (int i = 0; i < 3; i++) {
        float2 uv = float2(c * uvs[i].x - s * uvs[i].y, s * uvs[i].x + c * uvs[i].y);
        uv.y /= aspect;
        color += image.sample(tiled, float2(uv.x + 0.5, 0.5 - uv.y)).rgb * w[i];
    }
    return tint * color;
}

/// The albedo with `pattern` over it: 1 wood grain, 2 brushed, 3 carbon fibre,
/// 4 knurl, 5 speckle, 6 marble (MaterialPattern.shaderValue); `size` is one
/// repeat in mm, `rotation` radians.
static float3 patternAlbedo(float3 albedo, float pattern, float size, float rotation, float3 P, float3 N) {
    if (pattern < 0.5) return albedo;
    float c = cos(rotation), s = sin(rotation);
    float3 q = P / max(size, 1e-4);
    // The plane the surface mostly faces, for flat patterns.
    float3 a = abs(N);
    float2 uv = (a.x > a.y && a.x > a.z) ? q.yz : ((a.y > a.z) ? q.xz : q.xy);
    uv = float2(c * uv.x - s * uv.y, s * uv.x + c * uv.y);
    float k = 1.0;
    if (pattern < 1.5) {
        // Rings round the part's (turned) vertical axis, wobbling, with fibres.
        float3 r = float3(c * q.x - s * q.z, q.y, s * q.x + c * q.z);
        float d = length(r.xz) + patternFbm(r * 0.35) * 1.2;
        float ring = fract(d);
        float early = smoothstep(0.0, 0.3, ring) * smoothstep(1.0, 0.6, ring);
        float fibre = patternNoise(float3(r.x * 3.0, r.y * 40.0, r.z * 3.0));
        k = mix(0.62, 1.06, early) * (0.92 + 0.14 * fibre);
    } else if (pattern < 2.5) {
        // Fine streaks along one direction.
        float n = patternNoise(float3(uv.x * 0.6, uv.y * 120.0, 0.0)) * 0.6
            + patternNoise(float3(uv.x * 2.0, uv.y * 400.0, 1.7)) * 0.4;
        k = 0.86 + 0.24 * n;
    } else if (pattern < 3.5) {
        // 2×2 twill: tows across and along in diagonal steps, each with a sheen.
        float2 g = uv * 2.0;
        float2 cell = floor(g);
        float2 f = g - cell;
        float step2 = (cell.x + cell.y) * 0.25;
        bool across = step2 - floor(step2) < 0.5;
        float along = across ? f.x : f.y;
        float sheen = 0.5 + 0.5 * sin(along * 3.14159265);
        float fibres = patternNoise(float3((across ? f.y : f.x) * 60.0, cell.x, cell.y));
        k = (0.55 + 0.75 * sheen) * (0.92 + 0.12 * fibres);
    } else if (pattern < 4.5) {
        // Diamond knurl: two crossing sets of ridges.
        float d1 = abs(fract(uv.x + uv.y) - 0.5) * 2.0;
        float d2 = abs(fract(uv.x - uv.y) - 0.5) * 2.0;
        float h = min(d1, d2);
        k = 0.5 + 0.7 * smoothstep(0.0, 0.7, h) + 0.08 * (d1 - d2);
    } else if (pattern < 5.5) {
        // Speckle: mottling with dark and light grains.
        float mottle = patternNoise(q * 1.5);
        float dark = step(0.78, patternNoise(q * 6.0 + 11.0));
        float light = step(0.8, patternNoise(q * 7.0 + 23.0));
        k = (0.88 + 0.22 * mottle) * (1.0 - 0.4 * dark) * (1.0 + 0.25 * light);
    } else {
        // Marble: thin wandering veins.
        float v = sin((q.x + q.y * 0.5 + q.z * 0.3) * 6.2831853 + patternFbm(q * 1.5) * 5.0);
        float vein = pow(1.0 - abs(v), 30.0);
        k = (1.0 - 0.55 * vein) * (0.96 + 0.06 * patternNoise(q * 4.0));
    }
    return albedo * k;
}

vertex LitOut vertex_lit(
    uint vid [[vertex_id]],
    const device float3 *positions [[buffer(BufferIndexPositions)]],
    const device float3 *normals [[buffer(BufferIndexNormals)]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    float4 world = body.modelMatrix * float4(positions[vid], 1.0);
    LitOut out;
    out.position = frame.viewProjectionMatrix * world;
    out.worldPosition = world.xyz;
    // Uniform scale + rotation: transforming with the model matrix and
    // renormalizing is exact.
    out.worldNormal = normalize((body.modelMatrix * float4(normals[vid], 0.0)).xyz)
        * (body.flipNormal > 0.5 ? -1.0 : 1.0);
    out.localPosition = positions[vid];
    out.localNormal = normals[vid];
    return out;
}

fragment float4 fragment_lit(
    LitOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]],
    texture2d<float> image [[texture(0)]]
) {
    if (sectionClipped(in.worldPosition, frame)) {
        discard_fragment();
    }
    float3 N = normalize(in.worldNormal);
    float3 V = normalize(frame.cameraPosition.xyz - in.worldPosition);
    float3 L = normalize(-frame.keyLightDirection.xyz);

    float3 albedo = body.pattern > 6.5
        ? imageAlbedo(image, body.baseColor.rgb, body.patternSize, body.patternRotation,
                      in.localPosition, normalize(in.localNormal))
        : patternAlbedo(body.baseColor.rgb, body.pattern, body.patternSize, body.patternRotation,
                        in.localPosition, normalize(in.localNormal));
    float alpha = body.baseColor.a;
    if (body.selectionState == SelectionStateSelected) {
        albedo = mix(albedo, frame.accentColor.rgb, 0.45);
    } else if (body.selectionState == SelectionStateHovered) {
        albedo = mix(albedo, frame.accentColor.rgb, 0.18);
    } else if (body.selectionState == SelectionStatePreview) {
        albedo = mix(albedo, frame.accentColor.rgb, 0.30);
        alpha = body.baseColor.a; // Tool Preview Opacity (the renderer sets it)
    }

    // Half-lambert wrap for a soft CAD look that never goes fully dark.
    float wrap = keyLightWrap(frame);
    float ndl = saturate(dot(N, L)) * (1.0 - wrap) + wrap;
    float3 hemi = mix(frame.groundColor.rgb, frame.skyColor.rgb, N.z * 0.5 + 0.5);
    float3 H = normalize(L + V);
    // Material-lite (visualization v1): roughness 0 keeps the legacy fixed
    // highlight so default bodies render exactly as before; roughness > 0
    // maps to highlight tightness/strength, metallic tints the highlight
    // toward the albedo and damps diffuse.
    float specPower = 48.0;
    float specStrength = 0.30;
    if (body.roughness > 0.0) {
        float r = clamp(body.roughness, 0.05, 1.0);
        specPower = exp2(mix(9.0, 1.5, r));   // 512 (polished) … ~2.8 (matte)
        specStrength = mix(0.85, 0.06, r);
    }
    float3 specTint = mix(float3(1.0), albedo, body.metallic);
    float3 sun = keyLightColor(frame);
    float3 spec = pow(saturate(dot(N, H)), specPower) * specStrength * specTint * sun;
    float rim = pow(1.0 - saturate(dot(N, V)), 3.0) * 0.12;
    float3 rimColor = (body.selectionState == SelectionStateSelected)
        ? frame.accentColor.rgb : float3(1.0);

    float3 diffuse = albedo * (hemi * 0.45 + ndl * 0.70 * sun) * (1.0 - body.metallic * 0.55);
    float3 color = diffuse + spec + rim * rimColor;
    // Visualization: polished and metal surfaces mirror the environment's
    // sky and ground (a cheap stand-in for image-based lighting).
    if (frame.keyLightColor.w > 0.5) {
        float3 R = reflect(-V, N);
        float3 env = mix(frame.groundColor.rgb, frame.skyColor.rgb, saturate(R.z * 0.5 + 0.5));
        float gloss = 1.0 - (body.roughness > 0.0 ? body.roughness : 0.6);
        color += env * specTint * (0.08 + 0.55 * body.metallic) * gloss;
    }
    // Glow: the surface shows its own colour, brighter, whatever the light.
    color = mix(color, albedo * (1.0 + body.emission), saturate(body.emission));
    float analysis = frame.gridParams.w;
    if (analysis > 0.5 && body.selectionState != SelectionStatePreview) {
        color = surfaceAnalysisColor(analysis, N, V, in.worldPosition, ndl);
        if (body.selectionState == SelectionStateSelected) {
            color = mix(color, frame.accentColor.rgb, 0.25);
        }
    }
    return float4(color, alpha);
}

// MARK: - Lit + albedo texture (imported OBJ / glTF / USDZ bodies)

struct LitTexturedOut {
    float4 position [[position]];
    float3 worldPosition;
    float3 worldNormal;
    float2 uv;
};

vertex LitTexturedOut vertex_litTextured(
    uint vid [[vertex_id]],
    const device float3 *positions [[buffer(BufferIndexPositions)]],
    const device float3 *normals [[buffer(BufferIndexNormals)]],
    const device float2 *texcoords [[buffer(BufferIndexTexcoords)]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    float4 world = body.modelMatrix * float4(positions[vid], 1.0);
    LitTexturedOut out;
    out.position = frame.viewProjectionMatrix * world;
    out.worldPosition = world.xyz;
    out.worldNormal = normalize((body.modelMatrix * float4(normals[vid], 0.0)).xyz);
    out.uv = texcoords[vid];
    return out;
}

/// The `fragment_lit` model with the albedo read from the texture (times the
/// material's baseColor factor), so an imported textured part shades like a
/// native body — same lights, same selection tint, same section clip.
fragment float4 fragment_litTextured(
    LitTexturedOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]],
    texture2d<float> tex [[texture(0)]]
) {
    if (sectionClipped(in.worldPosition, frame)) {
        discard_fragment();
    }
    constexpr sampler linearSampler(mag_filter::linear, min_filter::linear,
                                    mip_filter::linear, address::repeat);
    float4 texel = tex.sample(linearSampler, in.uv);
    float3 N = normalize(in.worldNormal);
    float3 V = normalize(frame.cameraPosition.xyz - in.worldPosition);
    float3 L = normalize(-frame.keyLightDirection.xyz);

    float3 albedo = texel.rgb * body.baseColor.rgb;
    float alpha = body.baseColor.a * texel.a;
    if (body.selectionState == SelectionStateSelected) {
        albedo = mix(albedo, frame.accentColor.rgb, 0.45);
    } else if (body.selectionState == SelectionStateHovered) {
        albedo = mix(albedo, frame.accentColor.rgb, 0.18);
    } else if (body.selectionState == SelectionStatePreview) {
        albedo = mix(albedo, frame.accentColor.rgb, 0.30);
        alpha = body.baseColor.a; // Tool Preview Opacity (the renderer sets it)
    }
    float wrap = keyLightWrap(frame);
    float ndl = saturate(dot(N, L)) * (1.0 - wrap) + wrap;
    float3 hemi = mix(frame.groundColor.rgb, frame.skyColor.rgb, N.z * 0.5 + 0.5);
    float3 H = normalize(L + V);
    float specPower = 48.0;
    float specStrength = 0.30;
    if (body.roughness > 0.0) {
        float r = clamp(body.roughness, 0.05, 1.0);
        specPower = exp2(mix(9.0, 1.5, r));
        specStrength = mix(0.85, 0.06, r);
    }
    float3 specTint = mix(float3(1.0), albedo, body.metallic);
    float3 sun = keyLightColor(frame);
    float3 spec = pow(saturate(dot(N, H)), specPower) * specStrength * specTint * sun;
    float rim = pow(1.0 - saturate(dot(N, V)), 3.0) * 0.12;
    float3 rimColor = (body.selectionState == SelectionStateSelected)
        ? frame.accentColor.rgb : float3(1.0);
    float3 diffuse = albedo * (hemi * 0.45 + ndl * 0.70 * sun) * (1.0 - body.metallic * 0.55);
    float3 color = diffuse + spec + rim * rimColor;
    // Visualization: polished and metal surfaces mirror the environment's
    // sky and ground (a cheap stand-in for image-based lighting).
    if (frame.keyLightColor.w > 0.5) {
        float3 R = reflect(-V, N);
        float3 env = mix(frame.groundColor.rgb, frame.skyColor.rgb, saturate(R.z * 0.5 + 0.5));
        float gloss = 1.0 - (body.roughness > 0.0 ? body.roughness : 0.6);
        color += env * specTint * (0.08 + 0.55 * body.metallic) * gloss;
    }
    color = mix(color, albedo * (1.0 + body.emission), saturate(body.emission));
    return float4(color, alpha);
}

// MARK: - Decals (spec §14)

/// A body drawn again (`vertex_lit`) keeping only what falls inside a
/// decal's box: projected along the decal's normal, faded where the surface
/// turns away from it, lit like a matte print on the surface.
fragment float4 fragment_decal(
    LitOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant DecalUniforms &decal [[buffer(BufferIndexDecal)]],
    texture2d<float> tex [[texture(0)]]
) {
    if (sectionClipped(in.worldPosition, frame)) {
        discard_fragment();
    }
    float3 d = in.worldPosition - decal.center.xyz;
    float s = dot(d, decal.axisU.xyz) / decal.axisU.w;
    float t = dot(d, decal.axisV.xyz) / decal.axisV.w;
    float3 N = normalize(in.worldNormal);
    float facing = dot(N, decal.normal.xyz);
    if (abs(s) > 1.0 || abs(t) > 1.0 || abs(dot(d, decal.normal.xyz)) > decal.normal.w || facing < 0.1) {
        discard_fragment();
    }
    constexpr sampler clampSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 texel = tex.sample(clampSampler, float2(s * 0.5 + 0.5, 0.5 - t * 0.5));
    float3 albedo = texel.rgb;
    if (decal.selected > 0.5) {
        albedo = mix(albedo, frame.accentColor.rgb, 0.25);
    }
    float3 V = normalize(frame.cameraPosition.xyz - in.worldPosition);
    float3 L = normalize(-frame.keyLightDirection.xyz);
    float wrap = keyLightWrap(frame);
    float ndl = saturate(dot(N, L)) * (1.0 - wrap) + wrap;
    float3 hemi = mix(frame.groundColor.rgb, frame.skyColor.rgb, N.z * 0.5 + 0.5);
    float3 H = normalize(L + V);
    float3 sun = keyLightColor(frame);
    float3 spec = pow(saturate(dot(N, H)), 12.0) * 0.08 * sun;
    float3 color = albedo * (hemi * 0.45 + ndl * 0.70 * sun) + spec;
    float alpha = texel.a * decal.opacity * smoothstep(0.1, 0.3, facing);
    return float4(color, alpha);
}

// MARK: - Unlit flat color (gizmo, generic lines)

struct UnlitOut {
    float4 position [[position]];
    float3 worldPosition;
};

vertex UnlitOut vertex_unlit(
    uint vid [[vertex_id]],
    const device float3 *positions [[buffer(BufferIndexPositions)]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    float4 world = body.modelMatrix * float4(positions[vid], 1.0);
    UnlitOut out;
    out.position = frame.viewProjectionMatrix * world;
    out.worldPosition = world.xyz;
    return out;
}

fragment float4 fragment_flatColor(
    UnlitOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    return body.baseColor;
}

/// Flat color that honors the section clip plane — used by the edge pipeline
/// (feature edges, profile fills, sketch lines). The overlay pass (gizmo,
/// orientation cube) keeps the unclipped fragment_flatColor.
fragment float4 fragment_flatColorClipped(
    UnlitOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    if (sectionClipped(in.worldPosition, frame)) {
        discard_fragment();
    }
    return body.baseColor;
}

// MARK: - Feature edges (line list, depth bias applied in vertex shader)

vertex UnlitOut vertex_edge(
    uint vid [[vertex_id]],
    const device float3 *positions [[buffer(BufferIndexPositions)]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    float4 world = body.modelMatrix * float4(positions[vid], 1.0);
    UnlitOut out;
    out.position = frame.viewProjectionMatrix * world;
    out.worldPosition = world.xyz;
    // Pull toward the camera in NDC so edges win the depth fight with their
    // own faces. setDepthBias only affects fill primitives on Metal.
    out.position.z -= frame.edgeDepthBiasNDC * out.position.w;
    return out;
}

// MARK: - Thick lines (sketch strokes)

/// Metal's `.line` primitive is always ONE pixel wide, which reads as a hairline
/// on a Retina display. This expands each segment into a screen-space quad so
/// sketch strokes have a real weight.
///
/// The vertex buffer is the SAME endpoint-pair list the line pipeline uses — the
/// draw just asks for 6 vertices per segment and this derives which endpoint and
/// which side from `vertex_id`, so nothing has to be re-packed on the CPU.
///
/// It also applies a much larger depth bias than `vertex_edge`: a sketch drawn on
/// a solid's FACE is exactly coplanar with it, so the small bias tuned for a
/// body's own feature edges loses the depth fight at many angles and the stroke
/// vanishes into the face.
vertex UnlitOut vertex_thickLine(
    uint vid [[vertex_id]],
    const device float3 *positions [[buffer(BufferIndexPositions)]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    uint segment = vid / 6u;
    uint corner = vid % 6u;
    // Quad as two triangles: (a,-1) (b,-1) (b,+1) / (a,-1) (b,+1) (a,+1)
    const float2 layout[6] = {
        float2(0.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0),
        float2(0.0, -1.0), float2(1.0, 1.0), float2(0.0, 1.0)
    };
    float2 pick = layout[corner];

    float4 worldA = body.modelMatrix * float4(positions[segment * 2u], 1.0);
    float4 worldB = body.modelMatrix * float4(positions[segment * 2u + 1u], 1.0);
    float4 clipA = frame.viewProjectionMatrix * worldA;
    float4 clipB = frame.viewProjectionMatrix * worldB;

    float2 viewport = max(float2(frame.viewportWidth, frame.viewportHeight), float2(1.0));
    // Screen-space direction of the segment (guard the degenerate case).
    float2 screenA = clipA.xy / max(abs(clipA.w), 1e-6) * viewport;
    float2 screenB = clipB.xy / max(abs(clipB.w), 1e-6) * viewport;
    float2 delta = screenB - screenA;
    float len = length(delta);
    float2 dir = len > 1e-6 ? delta / len : float2(1.0, 0.0);
    float2 normal = float2(-dir.y, dir.x);

    bool useB = pick.x > 0.5;
    float4 clip = useB ? clipB : clipA;
    float3 world = useB ? worldB.xyz : worldA.xyz;

    // Offset by half the stroke width, converted from pixels to clip units.
    float2 offset = normal * pick.y * max(body.lineHalfWidthPx, 0.5);
    clip.xy += offset / viewport * clip.w;
    clip.z -= frame.edgeDepthBiasNDC * 12.0 * clip.w;

    UnlitOut out;
    out.position = clip;
    out.worldPosition = world;
    return out;
}

// MARK: - Thick body edges

/// A body's feature edges as screen-space quads, so they read (and can be
/// aimed at with a pencil) better than the 1px `.line` primitive. Same
/// endpoint-pair buffer and 6-vertices-per-segment draw as `vertex_thickLine`,
/// but:
/// - the depth bias is the plain edge bias: a larger one lets hidden edges
///   near a silhouette corner show through the solid;
/// - the segment is clipped to the near plane before the divide, because a
///   long edge seen zoomed in runs behind the camera and the divide would
///   flip its screen direction;
/// - ends get square caps, so box corners close without a notch.
/// `lineHalfWidthPx` is in drawable pixels here.
vertex UnlitOut vertex_thickEdge(
    uint vid [[vertex_id]],
    const device float3 *positions [[buffer(BufferIndexPositions)]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    uint segment = vid / 6u;
    uint corner = vid % 6u;
    const float2 layout[6] = {
        float2(0.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0),
        float2(0.0, -1.0), float2(1.0, 1.0), float2(0.0, 1.0)
    };
    float2 pick = layout[corner];

    float4 worldA = body.modelMatrix * float4(positions[segment * 2u], 1.0);
    float4 worldB = body.modelMatrix * float4(positions[segment * 2u + 1u], 1.0);
    float4 clipA = frame.viewProjectionMatrix * worldA;
    float4 clipB = frame.viewProjectionMatrix * worldB;

    UnlitOut out;
    if (clipA.z < 0.0 && clipB.z < 0.0) {
        // Wholly behind the near plane: emit a vertex the clipper drops.
        out.position = float4(0.0, 0.0, -1.0, 1.0);
        out.worldPosition = worldA.xyz;
        return out;
    }
    if (clipA.z < 0.0) {
        float t = clipA.z / (clipA.z - clipB.z);
        clipA = mix(clipA, clipB, t);
        worldA = mix(worldA, worldB, t);
    } else if (clipB.z < 0.0) {
        float t = clipB.z / (clipB.z - clipA.z);
        clipB = mix(clipB, clipA, t);
        worldB = mix(worldB, worldA, t);
    }

    float2 viewport = max(float2(frame.viewportWidth, frame.viewportHeight), float2(1.0));
    float2 screenA = clipA.xy / max(clipA.w, 1e-6) * viewport * 0.5;
    float2 screenB = clipB.xy / max(clipB.w, 1e-6) * viewport * 0.5;
    float2 delta = screenB - screenA;
    float len = length(delta);
    float2 dir = len > 1e-6 ? delta / len : float2(1.0, 0.0);
    float2 normal = float2(-dir.y, dir.x);

    bool useB = pick.x > 0.5;
    float4 clip = useB ? clipB : clipA;
    float3 world = useB ? worldB.xyz : worldA.xyz;

    float halfWidth = max(body.lineHalfWidthPx, 0.5);
    float2 offsetPx = normal * pick.y * halfWidth + dir * (useB ? halfWidth : -halfWidth);
    clip.xy += offsetPx * 2.0 / viewport * clip.w;
    clip.z -= frame.edgeDepthBiasNDC * clip.w;

    out.position = clip;
    out.worldPosition = world;
    return out;
}

// MARK: - Construction axes

// World-anchored 3D dash-dot axis: dashes render as tiny shaded cylinders
// (with rounded caps) and dots as tiny shaded spheres, bolted to fixed 3D
// positions along the axis so they never swim while orbiting.
struct AxisOut {
    float4 position [[position]];
    float3 worldPosition;
    // Perspective-correct coordinates along and across the axis in world units.
    float alongWorld;
    float acrossWorld;
    // Flat billboard frame and primitive dimensions in world units.
    float3 axisDir [[flat]];
    float3 sideDir [[flat]];
    float3 frontDir [[flat]];
    float halfLen [[flat]];
    float worldPeriod [[flat]];
    float dashHalfLen [[flat]];
    float dashRadius [[flat]];
    float dotRadius [[flat]];
};

/// One world-space billboard quad per axis spanning its full 3D length plus
/// a small margin for anti-aliased silhouettes. `lineHalfWidthPx` holds the
/// pixels in a screen point.
vertex AxisOut vertex_axisLine(
    uint vid [[vertex_id]],
    const device float3 *positions [[buffer(BufferIndexPositions)]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    uint segment = vid / 6u;
    const float2 layout[6] = {
        float2(0.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0),
        float2(0.0, -1.0), float2(1.0, 1.0), float2(0.0, 1.0)
    };
    float2 pick = layout[vid % 6u];

    float3 worldA = positions[segment * 2u];
    float3 worldB = positions[segment * 2u + 1u];
    float3 axisVec = worldB - worldA;
    float axisLen = length(axisVec);
    float3 axisDir = axisLen > 1e-6 ? axisVec / axisLen : float3(0.0, 0.0, 1.0);
    float3 mid = 0.5 * (worldA + worldB);
    float halfLen = 0.5 * axisLen;

    float4 clipA = frame.viewProjectionMatrix * float4(worldA, 1.0);
    float4 clipB = frame.viewProjectionMatrix * float4(worldB, 1.0);
    float4 clipMid = frame.viewProjectionMatrix * float4(mid, 1.0);

    AxisOut out;
    if (clipA.w <= 1e-4 && clipB.w <= 1e-4) {
        // Wholly behind the camera: emit a degenerate clip-space vertex.
        out.position = float4(0.0, 0.0, -1.0, 1.0);
        out.worldPosition = mid;
        out.alongWorld = 0.0;
        out.acrossWorld = 0.0;
        out.axisDir = axisDir;
        out.sideDir = float3(1.0, 0.0, 0.0);
        out.frontDir = float3(0.0, 0.0, 1.0);
        out.halfLen = halfLen;
        out.worldPeriod = 1.0;
        out.dashHalfLen = 0.24;
        out.dashRadius = 0.0;
        out.dotRadius = 0.0;
        return out;
    }

    // Choose a sample point strictly in front of the camera so `worldPerPt`
    // never flips or explodes when the axis midpoint orbits behind the eye.
    float3 samplePt = mid;
    float4 clipSample = clipMid;
    if (clipMid.w <= 1e-4) {
        bool aInFront = clipA.w > clipB.w;
        float3 frontPt = aInFront ? worldA : worldB;
        float3 behindPt = aInFront ? worldB : worldA;
        float frontW = aInFront ? clipA.w : clipB.w;
        float behindW = aInFront ? clipB.w : clipA.w;
        float t = max(saturate((0.5 - behindW) / max(frontW - behindW, 1e-5)), 0.5);
        samplePt = mix(behindPt, frontPt, t);
        clipSample = frame.viewProjectionMatrix * float4(samplePt, 1.0);
    }

    // 3D billboard basis facing the camera while staying aligned to `axisDir`.
    float3 toEye = frame.cameraPosition.xyz - samplePt;
    float toEyeLen = length(toEye);
    float3 viewDir = toEyeLen > 1e-6 ? toEye / toEyeLen : float3(0.0, 0.0, 1.0);
    float3 sideRaw = cross(viewDir, axisDir);
    float sideLen = length(sideRaw);
    float3 sideDir;
    if (sideLen > 1e-4) {
        sideDir = sideRaw / sideLen;
    } else {
        float3 fallback = abs(axisDir.x) < 0.9 ? float3(1.0, 0.0, 0.0) : float3(0.0, 1.0, 0.0);
        sideDir = normalize(cross(fallback, axisDir));
    }
    float3 frontDir = normalize(cross(axisDir, sideDir));

    // Camera-independent period in world units so dashes and dots stay fixed in 3D space.
    float worldPeriod = max(0.5, axisLen / 28.0);
    float dashHalfLen = worldPeriod * 0.24;

    // Compute world units per screen point for a crisp minimum radius floor.
    // Works for both perspective and orthographic projections.
    float4 clipSampleSide = frame.viewProjectionMatrix * float4(samplePt + sideDir, 1.0);
    float2 vpSize = max(float2(frame.viewportWidth, frame.viewportHeight), float2(1.0));
    float2 ndcSample = clipSample.xy / max(clipSample.w, 1e-4);
    float2 ndcSampleSide = clipSampleSide.xy / max(clipSampleSide.w, 1e-4);
    float pxPerUnit = max(length((ndcSampleSide - ndcSample) * vpSize * 0.5), 1e-4);
    float ptScale = max(body.lineHalfWidthPx, 0.5);
    float worldPerPt = ptScale / pxPerUnit;

    bool isReference = body.pattern >= 0.5;
    float dashRadius;
    float dotRadius;
    float margin;
    if (isReference) {
        // Thin continuous reference line (~1.4 pt total width, scaled by lineWidthScale).
        float lineRadius = 0.7 * worldPerPt;
        dashRadius = lineRadius;
        dotRadius = lineRadius;
        margin = lineRadius * 2.2;
    } else {
        dashRadius = max(worldPeriod * 0.055, 1.3 * worldPerPt);
        dotRadius = max(worldPeriod * 0.068, 1.6 * worldPerPt);
        margin = max(dashRadius, dotRadius) * 1.6;
    }

    bool useB = pick.x > 0.5;
    float alongWorld = useB ? (halfLen + margin) : -(halfLen + margin);
    float acrossWorld = pick.y * margin;
    float3 worldPos = mid + axisDir * alongWorld + sideDir * acrossWorld;

    float4 clip = frame.viewProjectionMatrix * float4(worldPos, 1.0);
    // As `vertex_thickLine`: an axis along an edge lies cleanly on the solid.
    clip.z -= frame.edgeDepthBiasNDC * 12.0 * clip.w;

    out.position = clip;
    out.worldPosition = worldPos;
    out.alongWorld = alongWorld;
    out.acrossWorld = acrossWorld;
    out.axisDir = axisDir;
    out.sideDir = sideDir;
    out.frontDir = frontDir;
    out.halfLen = halfLen;
    out.worldPeriod = worldPeriod;
    out.dashHalfLen = dashHalfLen;
    out.dashRadius = dashRadius;
    out.dotRadius = dotRadius;
    return out;
}

fragment float4 fragment_axisLine(
    AxisOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    if (sectionClipped(in.worldPosition, frame)) {
        discard_fragment();
    }

    if (body.pattern >= 0.5) {
        // Temporary tool reference axis: thin continuous line running to both
        // viewport edges without fading at its ends.
        float dist = abs(in.acrossWorld) - in.dashRadius;
        float aa = max(fwidth(dist), 1e-5);
        float coverage = saturate(0.5 - dist / aa);
        if (coverage <= 0.0) { discard_fragment(); }
        float alpha = body.baseColor.a * coverage;
        if (alpha <= 0.0) { discard_fragment(); }
        return float4(body.baseColor.rgb, alpha);
    }

    float p = max(in.worldPeriod, 1e-4);
    // Nearest dash (3D cylinder with rounded caps) centered at multiples of `p`.
    float dashCenter = p * round(in.alongWorld / p);
    float dashLocalX = in.alongWorld - dashCenter;
    float dashCapX = max(abs(dashLocalX) - in.dashHalfLen, 0.0);
    float dashDist = length(float2(dashCapX, in.acrossWorld)) - in.dashRadius;

    // Nearest dot (3D sphere) centered halfway between dashes.
    float dotCenter = p * (floor(in.alongWorld / p) + 0.5);
    float dotLocalX = in.alongWorld - dotCenter;
    float dotDist = length(float2(dotLocalX, in.acrossWorld)) - in.dotRadius;

    bool isDot = dotDist < dashDist;
    float dist = isDot ? dotDist : dashDist;
    float aa = max(fwidth(dist), 1e-5);
    float coverage = saturate(0.5 - dist / aa);
    if (coverage <= 0.0) { discard_fragment(); }

    // Smooth fade at both ends of the axis.
    float fadeSpan = max(in.halfLen * 0.16, p);
    float fade = saturate((in.halfLen - abs(in.alongWorld)) / fadeSpan);
    float alpha = body.baseColor.a * fade * coverage;
    if (alpha <= 0.0) { discard_fragment(); }

    // Analytical 3D normal in billboard (sideDir, axisDir, frontDir) space.
    float localSide;
    float localAlong;
    float radius;
    if (isDot) {
        localSide = in.acrossWorld;
        localAlong = dotLocalX;
        radius = max(in.dotRadius, 1e-5);
    } else {
        localSide = in.acrossWorld;
        localAlong = dashLocalX - clamp(dashLocalX, -in.dashHalfLen, in.dashHalfLen);
        radius = max(in.dashRadius, 1e-5);
    }
    float nx = clamp(localSide / radius, -1.0, 1.0);
    float ny = clamp(localAlong / radius, -1.0, 1.0);
    float nz = sqrt(max(0.0, 1.0 - min(1.0, nx * nx + ny * ny)));
    float3 N = normalize(in.sideDir * nx + in.axisDir * ny + in.frontDir * nz);

    float3 L = normalize(frame.keyLightDirection.xyz);
    float3 V = in.frontDir;
    float3 H = normalize(L + V);
    float ndl = saturate(dot(N, L) * 0.65 + 0.35);
    float spec = pow(saturate(dot(N, H)), 24.0) * 0.45;
    float3 litColor = body.baseColor.rgb * (0.42 + 0.68 * ndl) + float3(spec);

    return float4(litColor, alpha);
}

// MARK: - Sketch-plane / ground grid (procedural, anti-aliased)

struct GridOut {
    float4 position [[position]];
    float3 worldPosition;
};

vertex GridOut vertex_grid(
    uint vid [[vertex_id]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]]
) {
    // Quad as triangle strip corners, generated from vertex_id, sized by fade
    // distance and centered under the camera target so it never runs out.
    float extent = frame.gridParams.z * 2.0;
    float2 corner = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? 1.0 : -1.0);
    float3 world = frame.gridCenter.xyz
        + frame.gridXAxis.xyz * corner.x * extent
        + frame.gridYAxis.xyz * corner.y * extent;
    GridOut out;
    out.position = frame.viewProjectionMatrix * float4(world, 1.0);
    out.worldPosition = world;
    return out;
}

// Anti-aliased distance to the nearest line of a square grid with `spacing`.
static float gridLine(float2 p, float spacing, float2 fw) {
    float2 grid = abs(fract(p / spacing - 0.5) - 0.5) * spacing / fw;
    return 1.0 - saturate(min(grid.x, grid.y));
}

// Whether local coordinate `coord` along a grid axis lies on the world
// axis's positive side (by the axis's dominant world component).
static bool gridPositiveHalf(float coord, float3 axisDir) {
    float3 a = abs(axisDir);
    float d = (a.x >= a.y && a.x >= a.z) ? axisDir.x : ((a.y >= a.z) ? axisDir.y : axisDir.z);
    return coord * d >= 0.0;
}

fragment float4 fragment_grid(
    GridOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]]
) {
    float3 relative = in.worldPosition - frame.gridOrigin.xyz;
    float2 p = float2(dot(relative, frame.gridXAxis.xyz),
                      dot(relative, frame.gridYAxis.xyz));
    float2 fw = max(fwidth(p), 1e-6);

    float minorSpacing = frame.gridParams.x;
    float majorSpacing = frame.gridParams.x * frame.gridParams.y;

    // Minor lines fade out as cells crowd together on screen (zoomed out
    // within a grid size, or far away on a tilted grid): detail where there
    // is room for it, never a solid wash. Majors always draw.
    float cellPoints = minorSpacing / max(fw.x, fw.y);
    float minor = gridLine(p, minorSpacing, fw) * 0.35 * smoothstep(3.0, 10.0, cellPoints);
    float major = gridLine(p, majorSpacing, fw) * 0.6;

    // Color world-aligned axes consistently (X red, Y green, Z blue).
    // Arbitrary sketch axes use the same weighted world-direction palette.
    float axisWidth = max(fw.y, fw.x) * 1.2;
    float onXAxis = 1.0 - saturate(abs(p.y) / axisWidth); // z≈0 line along X
    float onZAxis = 1.0 - saturate(abs(p.x) / axisWidth); // x≈0 line along Z

    float3 lineColor = float3(0.45, 0.48, 0.52);
    float strength = max(minor, major);
    float3 color = lineColor;
    float alpha = strength;

    // Only the POSITIVE half of each axis is coloured; the
    // negative half is a plain, slightly stronger grid line. "Positive" is
    // the world direction: a grid axis that runs along −Z colours its
    // negative local half.
    if (onXAxis > 0.0) {
        float3 axis = abs(frame.gridXAxis.xyz);
        if (gridPositiveHalf(p.x, frame.gridXAxis.xyz)) {
            color = axis.x * float3(0.85, 0.30, 0.30)
                  + axis.y * float3(0.30, 0.70, 0.35)
                  + axis.z * float3(0.25, 0.45, 0.90);
            alpha = max(alpha, onXAxis * 0.9);
        } else {
            alpha = max(alpha, onXAxis * 0.55);
        }
    }
    if (onZAxis > 0.0) {
        float3 axis = abs(frame.gridYAxis.xyz);
        if (gridPositiveHalf(p.y, frame.gridYAxis.xyz)) {
            color = axis.x * float3(0.85, 0.30, 0.30)
                  + axis.y * float3(0.30, 0.70, 0.35)
                  + axis.z * float3(0.25, 0.45, 0.90);
            alpha = max(alpha, onZAxis * 0.9);
        } else {
            alpha = max(alpha, onZAxis * 0.55);
        }
    }

    // Fade with distance from the grid center and at grazing angles.
    float dist = length(in.worldPosition - frame.gridCenter.xyz);
    float fade = 1.0 - smoothstep(frame.gridParams.z * 0.35, frame.gridParams.z, dist);
    float3 viewDir = normalize(frame.cameraPosition.xyz - in.worldPosition);
    float3 normal = normalize(cross(frame.gridXAxis.xyz, frame.gridYAxis.xyz));
    float grazing = saturate(abs(dot(viewDir, normal)) * 4.0);

    return float4(color, alpha * fade * grazing * 0.85);
}

// MARK: - Textured quad (Insert Image) + blob shadow

struct TexturedQuadOut {
    float4 position [[position]];
    float2 uv;
};

vertex TexturedQuadOut vertex_texturedQuad(
    uint vid [[vertex_id]],
    const device float3 *positions [[buffer(BufferIndexPositions)]],
    const device float2 *texcoords [[buffer(BufferIndexTexcoords)]],
    constant FrameUniforms &frame [[buffer(BufferIndexFrameUniforms)]]
) {
    TexturedQuadOut out;
    out.position = frame.viewProjectionMatrix * float4(positions[vid], 1.0);
    out.uv = texcoords[vid];
    return out;
}

fragment float4 fragment_texturedQuad(
    TexturedQuadOut in [[stage_in]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]],
    texture2d<float> tex [[texture(0)]]
) {
    constexpr sampler linearSampler(mag_filter::linear, min_filter::linear,
                                    mip_filter::none, address::clamp_to_edge);
    float4 c = tex.sample(linearSampler, in.uv);
    // baseColor.a carries the per-image opacity.
    return float4(c.rgb, c.a * body.baseColor.a);
}

/// Cheap planar ground shadow (visualization v1): a soft dark ellipse under a
/// body's AABB. uv spans 0…1 across the quad; baseColor.a is peak strength.
fragment float4 fragment_blobShadow(
    TexturedQuadOut in [[stage_in]],
    constant BodyUniforms &body [[buffer(BufferIndexBodyUniforms)]]
) {
    float r = length(in.uv * 2.0 - 1.0);
    float alpha = (1.0 - smoothstep(0.45, 1.0, r)) * body.baseColor.a;
    return float4(body.baseColor.rgb, alpha);
}

// MARK: - Depth of field (spec §14)

// The scene drawn first into a texture with its depth; this pass blurs each
// pixel by how far it lies from the focus distance (DepthOfFieldKit.radius):
// a disc of taps on a golden-angle spiral, each counted only where its own
// blur reaches the centre, so a sharp subject does not smear onto a blurred
// background and a blurred foreground still spreads over a sharp one.

static float dofDepth(depth2d<float> depth, uint2 p) { return depth.read(p); }
static float dofDepth(depth2d_ms<float> depth, uint2 p) { return depth.read(p, 0); }

static float dofRadius(float depth, float2 pixel, constant DepthOfFieldUniforms &u) {
    float2 ndc = float2((pixel.x + 0.5) / u.imageWidth * 2.0 - 1.0, 1.0 - (pixel.y + 0.5) / u.imageHeight * 2.0);
    float4 world = u.inverseViewProjection * float4(ndc, depth, 1.0);
    float distance = dot(world.xyz / world.w - u.cameraPosition.xyz, u.viewDirection.xyz);
    // DepthOfFieldKit.radius (falloff 3).
    return u.widestRadius * min(1.0, 3.0 * abs(distance - u.focusDistance) / max(u.focusDistance, 1e-4));
}

template <typename Depth>
static float4 dofBlur(Depth depth, texture2d<float> color, float2 pixel, constant DepthOfFieldUniforms &u) {
    uint2 size = uint2(color.get_width(), color.get_height());
    uint2 centre = min(uint2(pixel), size - 1);
    float radius = dofRadius(dofDepth(depth, centre), float2(centre), u);
    float4 sum = color.read(centre);
    float weight = 1.0;
    if (radius < 0.5) return sum;
    const int taps = 48;
    for (int i = 1; i <= taps; i++) {
        // Golden-angle spiral filling the widest disc.
        float r = sqrt(float(i) / float(taps)) * u.widestRadius;
        float a = float(i) * 2.39996323;
        float2 at = pixel + float2(cos(a), sin(a)) * r;
        if (at.x < 0 || at.y < 0 || at.x >= float(size.x) || at.y >= float(size.y)) continue;
        uint2 q = uint2(at);
        float own = dofRadius(dofDepth(depth, q), float2(q), u);
        // A tap counts where its own blur, or the centre's, covers it.
        float w = saturate(min(own, radius) - r + 1.0);
        sum += color.read(q) * w;
        weight += w;
    }
    return sum / weight;
}

fragment float4 fragment_depthOfField(
    FullscreenOut in [[stage_in]],
    texture2d<float> color [[texture(0)]],
    depth2d<float> depth [[texture(1)]],
    constant DepthOfFieldUniforms &u [[buffer(0)]]
) {
    return dofBlur(depth, color, in.position.xy, u);
}

fragment float4 fragment_depthOfFieldMS(
    FullscreenOut in [[stage_in]],
    texture2d<float> color [[texture(0)]],
    depth2d_ms<float> depth [[texture(1)]],
    constant DepthOfFieldUniforms &u [[buffer(0)]]
) {
    return dofBlur(depth, color, in.position.xy, u);
}
