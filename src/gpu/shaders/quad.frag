// The quad's shape, evaluated per fragment.
//
// `sdRoundedBox`, `coverage` and `boxCoverage` are transcriptions of
// `roundedBoxSdf`, `coverage` and `boxCoverage` in `src/raster.zig`, and that
// duplication is the one real risk in this file: two implementations of one
// formula drift. `tools/gpu_demo.zig` renders the same scene through both and
// compares the pixels, so a drift shows up as a number rather than as "the GPU
// looks slightly off".
#version 450

layout(location = 0) flat in vec4 v_rect;
layout(location = 1) flat in uvec2 v_color;
layout(location = 2) flat in vec2 v_params;
layout(location = 3) flat in vec4 v_clip;
layout(location = 4) flat in ivec4 v_uv;
layout(location = 5) flat in uint v_flags;

layout(set = 0, binding = 0) uniform sampler2D atlas;

// Dual-source blending: the second output is the per-channel alpha the
// blend unit multiplies the destination by (ONE, ONE_MINUS_SRC1_COLOR). For
// everything but subpixel text its three channels are equal, which is the
// ordinary premultiplied "over"; for subpixel text each channel has its own
// coverage.
layout(location = 0, index = 0) out vec4 out_color;
layout(location = 0, index = 1) out vec4 out_blend;

const uint FLAG_TEXTURED = 1u;
const uint FLAG_SUBPIXEL = 2u;

float sdRoundedBox(vec2 p, vec4 r, float radius) {
    vec2 h = r.zw * 0.5;
    float rad = min(radius, min(h.x, h.y));
    vec2 d = abs(p - (r.xy + h)) - (h - rad);
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - rad;
}

// Exact coverage of an axis-aligned rectangle over one pixel. Exact rather than
// a ramp because the clip rectangle is always axis-aligned.
float boxCoverage(vec2 p, vec4 r) {
    float ox = min(p.x + 0.5, r.x + r.z) - max(p.x - 0.5, r.x);
    float oy = min(p.y + 0.5, r.y + r.w) - max(p.y - 0.5, r.y);
    return clamp(ox, 0.0, 1.0) * clamp(oy, 0.0, 1.0);
}

vec4 unpack(uint v) {
    return vec4(
        float(v & 0xffu),
        float((v >> 8) & 0xffu),
        float((v >> 16) & 0xffu),
        float((v >> 24) & 0xffu)) / 255.0;
}

void main() {
    vec2 p = gl_FragCoord.xy;

    float in_clip = boxCoverage(p, v_clip);
    if (in_clip <= 0.0) discard;

    if ((v_flags & FLAG_TEXTURED) != 0u) {
        // One destination pixel, one atlas texel, no filtering. The scene
        // builder snapped this quad to the pixel grid, so the offset from the
        // quad's origin IS the offset into its atlas rectangle -- which is the
        // same arithmetic `drawGlyph` in `src/raster.zig` does, and why the two
        // agree exactly rather than approximately on text.
        ivec2 t = ivec2(floor(p - v_rect.xy));
        vec4 fg = unpack(v_color.x);
        if ((v_flags & FLAG_SUBPIXEL) != 0u) {
            // Three texels a pixel: red, green and blue coverage, as
            // `drawGlyph` reads them.
            if (t.x < 0 || t.y < 0 || t.x >= (v_uv.z - v_uv.x) / 3 || t.y >= v_uv.w - v_uv.y) discard;
            ivec2 at = ivec2(v_uv.x + t.x * 3, v_uv.y + t.y);
            vec3 cov = vec3(texelFetch(atlas, at, 0).r,
                            texelFetch(atlas, at + ivec2(1, 0), 0).r,
                            texelFetch(atlas, at + ivec2(2, 0), 0).r);
            if (cov.r <= 0.0 && cov.g <= 0.0 && cov.b <= 0.0) discard;
            vec3 a3 = fg.a * cov * in_clip;
            float amax = max(a3.r, max(a3.g, a3.b));
            out_color = vec4(fg.rgb * a3, amax);
            out_blend = vec4(a3, amax);
            return;
        }
        if (t.x < 0 || t.y < 0 || t.x >= v_uv.z - v_uv.x || t.y >= v_uv.w - v_uv.y) discard;
        float cov = texelFetch(atlas, ivec2(v_uv.x, v_uv.y) + t, 0).r;
        if (cov <= 0.0) discard;
        float a = fg.a * cov * in_clip;
        out_color = vec4(fg.rgb * a, a);
        out_blend = vec4(a);
        return;
    }

    float sd = sdRoundedBox(p, v_rect, v_params.y);
    float outer = clamp(0.5 - sd, 0.0, 1.0);
    if (outer <= 0.0) discard;

    float bw = v_params.x;
    // The fill is the shape inset by the border width. Subtracting coverages
    // rather than evaluating a second distance field is what makes the border
    // an exact complement of the fill: no seam and no double-blended pixel.
    float inner = bw > 0.0 ? clamp(0.5 - (sd + bw), 0.0, 1.0) : outer;

    vec4 bg = unpack(v_color.x);
    vec4 bc = unpack(v_color.y);
    float fill_a = bg.a * inner * in_clip;
    float border_a = bc.a * max(outer - inner, 0.0) * in_clip;

    // The reference rasteriser blends the fill into the target and then the
    // border over the result. Folding both into one premultiplied source has to
    // preserve that order, so the border is the one that is "over".
    vec3 rgb = bc.rgb * border_a + bg.rgb * fill_a * (1.0 - border_a);
    float a = border_a + fill_a * (1.0 - border_a);
    out_color = vec4(rgb, a);
    out_blend = vec4(a);
}
