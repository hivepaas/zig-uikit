//! Tests that need a Vulkan device, kept out of `zig build test` on purpose.
//!
//! Each one skips rather than fails when there is no device, so that running
//! them on a machine without a GPU reports "skipped" instead of a red build
//! that means nothing.

const std = @import("std");
const testing = std.testing;
const ui = @import("zig-uikit");
const vk = @import("vulkan.zig");

fn openGpu() !vk.Gpu {
    return vk.Gpu.init(testing.allocator, .{}) catch return error.SkipZigTest;
}

test "a device can be opened and reports a name" {
    var gpu = try openGpu();
    defer gpu.deinit();
    try testing.expect(gpu.name().len > 0);
    try testing.expect(gpu.device != null);
    try testing.expect(gpu.queue != null);
}

test "clear and read back returns exactly the clear colour" {
    var gpu = try openGpu();
    defer gpu.deinit();
    var target = try vk.Target.init(&gpu, 64, 48);
    defer target.deinit();

    const c = ui.Color.rgba(0x33, 0x66, 0x99, 0xFF);
    try vk.clearOnly(&gpu, &target, c);

    const px = target.pixels();
    try testing.expectEqual(@as(usize, 64 * 48 * 4), px.len);
    for (0..64 * 48) |i| {
        try testing.expectEqual(c.r, px[i * 4 + 0]);
        try testing.expectEqual(c.g, px[i * 4 + 1]);
        try testing.expectEqual(c.b, px[i * 4 + 2]);
    }
}

test "a target can be resized by making another one" {
    var gpu = try openGpu();
    defer gpu.deinit();
    for ([_]u32{ 1, 17, 256 }) |n| {
        var target = try vk.Target.init(&gpu, n, n);
        defer target.deinit();
        try vk.clearOnly(&gpu, &target, ui.Color.white);
        try testing.expectEqual(@as(u8, 255), target.pixels()[0]);
    }
}

test "a shader module is rejected before Vulkan sees it" {
    var gpu = try openGpu();
    defer gpu.deinit();
    // Too short, and the right length with the wrong magic number: two ways
    // for a build step to hand over a file that is not SPIR-V. A length that is
    // not a multiple of four is the third, and it is also rejected.
    const short: [4]u8 align(4) = .{ 1, 2, 3, 4 };
    try testing.expectError(vk.Error.ShaderRejected, vk.Renderer.init(&gpu, &short, &short));
    const zeros: [32]u8 align(4) = @splat(0);
    try testing.expectError(vk.Error.ShaderRejected, vk.Renderer.init(&gpu, &zeros, &zeros));
    const odd: [33]u8 align(4) = @splat(0);
    try testing.expectError(vk.Error.ShaderRejected, vk.Renderer.init(&gpu, &odd, &odd));
}

/// A plain fill, a rounded fill, a thick border, and a clipped overflow:
/// every branch the fragment shader has, laid out at `w` by `h`.
fn buildBranches(t: *ui.Tree, w: f32, h: f32) !void {
    t.setPaint(t.root(), .{ .background = ui.Color.hex(0x202225) });
    try t.setStyle(t.root(), .{ .axis = .col, .padding = 10, .gap = 8, .align_items = .stretch });

    const plain = try t.appendChild(t.root(), .{ .height = .{ .fixed = 20 }, .flex_shrink = 0 });
    t.setPaint(plain, .{ .background = ui.Color.hex(0xE06C75) });

    const round = try t.appendChild(t.root(), .{ .height = .{ .fixed = 24 }, .flex_shrink = 0 });
    t.setPaint(round, .{ .background = ui.Color.hex(0x61AFEF), .corner_radius = 11 });

    const bordered = try t.appendChild(t.root(), .{ .height = .{ .fixed = 26 }, .flex_shrink = 0 });
    t.setPaint(bordered, .{
        .background = ui.Color.rgba(0x98, 0xC3, 0x79, 0x80),
        .border_color = ui.Color.hex(0xE5C07B),
        .border_width = 3,
        .corner_radius = 6,
    });

    const clipper = try t.appendChild(t.root(), .{
        .axis = .col,
        .height = .{ .fixed = 18 },
        .flex_shrink = 0,
        // Without this the overflowing child sizes to its own content, which
        // is nothing, and is culled for being zero-wide rather than clipped.
        .align_items = .stretch,
    });
    t.setPaint(clipper, .{
        .background = ui.Color.hex(0x2C313A),
        .border_color = ui.Color.hex(0x5C6370),
        .border_width = 2,
        .corner_radius = 5,
        .clip_children = true,
    });
    const overflow = try t.appendChild(clipper, .{ .height = .{ .fixed = 60 }, .flex_shrink = 0 });
    t.setPaint(overflow, .{ .background = ui.Color.hex(0xC678DD) });

    t.layout(.{ .w = w, .h = h });
}

test "the GPU renders what the software reference renders" {
    // The one test that guards the real duplication in this design: the signed
    // distance field exists twice, once in GLSL and once in Zig. They are not
    // expected to be bit-identical -- the reference blends fill and border as
    // two eight-bit steps where the shader folds them into one premultiplied
    // source -- so this bounds the disagreement rather than forbidding it.
    var gpu = try openGpu();
    defer gpu.deinit();

    const w = 160;
    const h = 120;

    var t = try ui.Tree.init(testing.allocator);
    defer t.deinit();
    try buildBranches(&t, w, h);

    var scene = ui.Scene.init(testing.allocator);
    defer scene.deinit();
    const stats = try scene.build(&t);
    try testing.expectEqual(@as(u32, 6), stats.emitted);

    const clear = ui.Color.hex(0x202225);
    var fb = try ui.Framebuffer.init(testing.allocator, w, h);
    defer fb.deinit();
    fb.clear(clear);
    ui.raster.drawScene(&fb, &scene, null);

    var target = try vk.Target.init(&gpu, w, h);
    defer target.deinit();
    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();
    try renderer.render(&target, &scene, clear);

    const got = target.pixels();
    var worst: u32 = 0;
    var worst_at: usize = 0;
    for (0..@as(usize, w) * h) |i| {
        for (0..3) |ch| {
            const a = got[i * 4 + ch];
            const b = fb.px[i * 4 + ch];
            const d: u32 = if (a > b) a - b else b - a;
            if (d > worst) {
                worst = d;
                worst_at = i;
            }
        }
    }
    if (worst > 2) {
        std.debug.print(
            "  GPU and reference differ by {d} at pixel ({d},{d})\n",
            .{ worst, worst_at % w, worst_at / w },
        );
        return error.RendererDivergedFromReference;
    }
}

test "at a buffer scale of two, or one in between, the GPU still agrees with the reference" {
    // The scene is laid out in layout units and drawn at `s` pixels per unit,
    // with the scaling done in the vertex shader. The reference draws the same
    // quads scaled on the CPU. If the shader scaled a length the reference
    // does not, or forgot one -- the corner radius, the border, the clip --
    // this differs by far more than two. The fractional scales are a
    // Wayland compositor's (`wp_fractional_scale_v1`): edges land between
    // pixels, and both sides antialias them the same way.
    var gpu = try openGpu();
    defer gpu.deinit();

    const w = 160;
    const h = 120;
    var t = try ui.Tree.init(testing.allocator);
    defer t.deinit();
    try buildBranches(&t, w, h);
    var scene = ui.Scene.init(testing.allocator);
    defer scene.deinit();
    _ = try scene.build(&t);

    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();
    const clear = ui.Color.hex(0x202225);
    for ([_]f32{ 2, 1.5, 1.25, 1.75 }) |s| {
        const pw: u32 = @intFromFloat(w * s);
        const ph: u32 = @intFromFloat(h * s);
        var fb = try ui.Framebuffer.init(testing.allocator, pw, ph);
        defer fb.deinit();
        fb.clear(clear);
        for (scene.items()) |q| ui.raster.drawQuad(&fb, q.scaled(s), null);

        var target = try vk.Target.init(&gpu, pw, ph);
        defer target.deinit();
        try renderer.renderScaled(&target, &scene, clear, s);

        const got = target.pixels();
        var worst: u32 = 0;
        var worst_at: usize = 0;
        for (0..@as(usize, pw) * ph) |i| {
            for (0..3) |ch| {
                const a = got[i * 4 + ch];
                const b = fb.px[i * 4 + ch];
                const d: u32 = if (a > b) a - b else b - a;
                if (d > worst) {
                    worst = d;
                    worst_at = i;
                }
            }
        }
        if (worst > 2) {
            std.debug.print("  GPU and reference differ by {d} at pixel ({d},{d}), scale {d}\n", .{ worst, worst_at % pw, worst_at / pw, s });
            return error.RendererDivergedFromReference;
        }
    }
}

test "at 1.5 a glyph on a position binary cannot hold still lands one texel per pixel" {
    // At 1.5 the device grid is every two thirds of a unit, which f32 cannot
    // hold: the scene builder snaps a glyph to round(y * 1.5) / 1.5, and for
    // device row 2 that is 1.3333334. Scaled back on the GPU it is a hair
    // off 2, either side; the fragment shader floors the offset from a pixel
    // *centre*, so it reads texel 0 for row 2 regardless, and the result is
    // still bit-exact against the reference, which rounds.
    var gpu = try openGpu();
    defer gpu.deinit();

    var pixels: [9]u8 = @splat(0);
    for (0..3) |i| pixels[i * 3 + i] = 255;
    const atlas: ui.AtlasView = .{ .pixels = &pixels, .w = 3, .h = 3 };

    const w = 9;
    const h = 9;
    const clear = ui.Color.hex(0x101010);
    const fg = ui.Color.hex(0xE0C040);

    var scene = ui.Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.quads.append(testing.allocator, .{
        // Device (3, 2), three texels square.
        .x = 2,
        .y = @round(1.3333 * 1.5) / 1.5,
        .w = 2,
        .h = 2,
        .background = fg.pack(),
        .border_color = 0,
        .border_width = 0,
        .corner_radius = 0,
        .cx = 0,
        .cy = 0,
        .cw = 6,
        .ch = 6,
        .u0 = 0,
        .v0 = 0,
        .u1 = 3,
        .v1 = 3,
        .flags = .{ .textured = true },
    });

    var fb = try ui.Framebuffer.init(testing.allocator, w, h);
    defer fb.deinit();
    fb.clear(clear);
    for (scene.items()) |q| ui.raster.drawQuad(&fb, q.scaled(1.5), atlas);

    var target = try vk.Target.init(&gpu, w, h);
    defer target.deinit();
    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();
    try renderer.setAtlas(atlas);
    try renderer.renderScaled(&target, &scene, clear, 1.5);

    const got = target.pixels();
    try testing.expectEqualSlices(u8, fb.px, got);
    for (0..3) |i| {
        const on = (2 + i) * w + (3 + i);
        try testing.expectEqual(fg.r, got[on * 4 + 0]);
    }
}

test "at 2x a glyph shaped for the device lands one texel per device pixel" {
    // The diagonal again, now as a scene built for a buffer scale of two:
    // four texels are two layout units, and the glyph sits on a half unit.
    // The vertex shader scales the quad to whole device pixels and the
    // fragment shader reads one texel each, so the result is bit-exact
    // against the reference drawn from `Quad.scaled` -- the path the Wayland
    // window takes at scale 2, and the Mac's on a Retina display.
    var gpu = try openGpu();
    defer gpu.deinit();

    var pixels: [16]u8 = @splat(0);
    for (0..4) |i| pixels[i * 4 + i] = 255;
    const atlas: ui.AtlasView = .{ .pixels = &pixels, .w = 4, .h = 4 };

    const w = 12;
    const h = 12;
    const clear = ui.Color.hex(0x101010);
    const fg = ui.Color.hex(0xE0C040);

    var scene = ui.Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.quads.append(testing.allocator, .{
        .x = 1.5,
        .y = 1,
        .w = 2,
        .h = 2,
        .background = fg.pack(),
        .border_color = 0,
        .border_width = 0,
        .corner_radius = 0,
        .cx = 0,
        .cy = 0,
        .cw = w / 2,
        .ch = h / 2,
        .u0 = 0,
        .v0 = 0,
        .u1 = 4,
        .v1 = 4,
        .flags = .{ .textured = true },
    });

    var fb = try ui.Framebuffer.init(testing.allocator, w, h);
    defer fb.deinit();
    fb.clear(clear);
    for (scene.items()) |q| ui.raster.drawQuad(&fb, q.scaled(2), atlas);

    var target = try vk.Target.init(&gpu, w, h);
    defer target.deinit();
    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();
    try renderer.setAtlas(atlas);
    try renderer.renderScaled(&target, &scene, clear, 2);

    const got = target.pixels();
    try testing.expectEqualSlices(u8, fb.px, got);
    for (0..4) |i| {
        const on = (2 + i) * w + (3 + i);
        try testing.expectEqual(fg.r, got[on * 4 + 0]);
    }
}

test "an opaque glyph is bit-exact, not merely close" {
    var gpu = try openGpu();
    defer gpu.deinit();

    // Everything else in this file allows a difference of one or two, because
    // the GPU folds a fill and a border into one premultiplied source while the
    // reference blends them as two eight-bit steps. A glyph has neither: its
    // coverage is a byte read from the atlas, and where that byte is 255 and
    // the colour is opaque, both sides write the source colour and nothing
    // else. So this one asserts equality, and any inequality means the two are
    // reading different texels.
    //
    // A 4x4 atlas with a diagonal of full coverage and zero elsewhere. The
    // diagonal is what makes misaddressing visible: an atlas of uniform
    // coverage would pass with the texel coordinates transposed, off by one, or
    // ignored entirely.
    var pixels: [16]u8 = @splat(0);
    for (0..4) |i| pixels[i * 4 + i] = 255;
    const atlas: ui.AtlasView = .{ .pixels = &pixels, .w = 4, .h = 4 };

    const w = 12;
    const h = 12;
    const clear = ui.Color.hex(0x101010);
    const fg = ui.Color.hex(0xE0C040);

    var scene = ui.Scene.init(testing.allocator);
    defer scene.deinit();
    // Built by hand rather than from a tree: the point is the renderer, and a
    // tree would need a font to put a glyph in it.
    try scene.quads.append(testing.allocator, .{
        .x = 3,
        .y = 2,
        .w = 4,
        .h = 4,
        .background = fg.pack(),
        .border_color = 0,
        .border_width = 0,
        .corner_radius = 0,
        .cx = 0,
        .cy = 0,
        .cw = w,
        .ch = h,
        .u0 = 0,
        .v0 = 0,
        .u1 = 4,
        .v1 = 4,
        .flags = .{ .textured = true },
    });

    var fb = try ui.Framebuffer.init(testing.allocator, w, h);
    defer fb.deinit();
    fb.clear(clear);
    ui.raster.drawScene(&fb, &scene, atlas);

    var target = try vk.Target.init(&gpu, w, h);
    defer target.deinit();
    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();
    try renderer.setAtlas(atlas);
    try renderer.render(&target, &scene, clear);

    const got = target.pixels();
    for (0..@as(usize, w) * h) |i| {
        const x = i % w;
        const y = i / w;
        for (0..3) |ch| {
            if (got[i * 4 + ch] != fb.px[i * 4 + ch]) {
                std.debug.print(
                    "  glyph pixel ({d},{d}) channel {d}: gpu {d}, reference {d}\n",
                    .{ x, y, ch, got[i * 4 + ch], fb.px[i * 4 + ch] },
                );
                return error.GlyphDivergedFromReference;
            }
        }
    }

    // And the diagonal is actually where it should be, so that a pass does not
    // just mean "both sides drew nothing".
    for (0..4) |i| {
        const on = (2 + i) * w + (3 + i);
        try testing.expectEqual(fg.r, got[on * 4 + 0]);
        // A texel beside the diagonal is zero coverage, so the clear shows.
        if (i + 1 < 4) {
            const off = (2 + i) * w + (3 + i + 1);
            try testing.expectEqual(clear.r, got[off * 4 + 0]);
        }
    }
}

test "the atlas can be replaced at a different size" {
    var gpu = try openGpu();
    defer gpu.deinit();
    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();

    // The renderer starts with a one-texel atlas so its descriptor is valid
    // before any text exists; growing past it recreates the image, the view and
    // the descriptor write, and shrinking again has to work too.
    var big: [64 * 32]u8 = @splat(200);
    try renderer.setAtlas(.{ .pixels = &big, .w = 64, .h = 32 });
    try testing.expectEqual(@as(u32, 64), renderer.atlas_w);

    var small: [8 * 8]u8 = @splat(7);
    try renderer.setAtlas(.{ .pixels = &small, .w = 8, .h = 8 });
    try testing.expectEqual(@as(u32, 8), renderer.atlas_w);

    // The same size again must reuse the image and only re-upload.
    const before = renderer.atlas_image;
    try renderer.setAtlas(.{ .pixels = &small, .w = 8, .h = 8 });
    try testing.expectEqual(before, renderer.atlas_image);
}

test "an atlas changed between frames reaches the shader" {
    var gpu = try openGpu();
    defer gpu.deinit();

    // The upload is no longer a submit of its own: `setAtlas` stages into one
    // of two buffers and the copy is recorded into whichever command buffer
    // draws next. So the thing worth testing is that two changes in a row
    // each land -- a single staging buffer would let the second memcpy
    // overwrite what the first frame was still reading.
    const w = 8;
    const h = 8;
    const clear = ui.Color.hex(0x000000);
    const fg = ui.Color.hex(0xFFFFFF);

    var scene = ui.Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.quads.append(testing.allocator, .{
        .x = 0,
        .y = 0,
        .w = 4,
        .h = 4,
        .background = fg.pack(),
        .border_color = 0,
        .border_width = 0,
        .corner_radius = 0,
        .cx = 0,
        .cy = 0,
        .cw = w,
        .ch = h,
        .u0 = 0,
        .v0 = 0,
        .u1 = 4,
        .v1 = 4,
        .flags = .{ .textured = true },
    });

    var target = try vk.Target.init(&gpu, w, h);
    defer target.deinit();
    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();

    // Two atlases of the same size, so nothing is recreated and the only
    // thing that can carry the difference is the staged copy.
    var first: [16]u8 = @splat(0);
    first[0] = 255;
    var second: [16]u8 = @splat(0);
    second[5] = 255; // (1,1)

    const uploads_before = renderer.atlas_uploads;
    try renderer.setAtlas(.{ .pixels = &first, .w = 4, .h = 4 });
    try renderer.render(&target, &scene, clear);
    {
        const px = target.pixels();
        try testing.expectEqual(fg.r, px[0]);
        try testing.expectEqual(clear.r, px[(1 * w + 1) * 4]);
    }

    try renderer.setAtlas(.{ .pixels = &second, .w = 4, .h = 4 });
    try renderer.render(&target, &scene, clear);
    {
        const px = target.pixels();
        try testing.expectEqual(clear.r, px[0]);
        try testing.expectEqual(fg.r, px[(1 * w + 1) * 4]);
    }

    // Two changes, two copies folded into two frames.
    try testing.expectEqual(uploads_before + 2, renderer.atlas_uploads);

    // And a frame with nothing staged records no copy at all, which is what
    // keeps an unchanged frame free.
    try renderer.render(&target, &scene, clear);
    try testing.expectEqual(uploads_before + 2, renderer.atlas_uploads);
}

test "subpixel text blends each colour channel by its own coverage, as the reference does" {
    var gpu = try openGpu();
    defer gpu.deinit();

    // Four pixels by four, three coverages a pixel: a 12x4 atlas. Row 0 is
    // red only, green only, blue only and all three, at full coverage, which
    // both sides must agree on exactly. Rows 1-3 are partial and unequal,
    // where the GPU's eight-bit blend and the reference's float one may
    // differ by one.
    var pixels: [48]u8 = @splat(0);
    const row0 = [_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255 };
    @memcpy(pixels[0..12], &row0);
    for (12..48) |i| pixels[i] = @intCast((i * 37) % 256);
    const atlas: ui.AtlasView = .{ .pixels = &pixels, .w = 12, .h = 4 };

    const w = 10;
    const h = 8;
    const clear = ui.Color.hex(0x203040);
    const fg = ui.Color.hex(0xF0E0D0);

    var scene = ui.Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.quads.append(testing.allocator, .{
        .x = 3,
        .y = 2,
        .w = 4,
        .h = 4,
        .background = fg.pack(),
        .border_color = 0,
        .border_width = 0,
        .corner_radius = 0,
        .cx = 0,
        .cy = 0,
        .cw = w,
        .ch = h,
        .u0 = 0,
        .v0 = 0,
        .u1 = 12,
        .v1 = 4,
        .flags = .{ .textured = true, .subpixel = true },
    });

    var fb = try ui.Framebuffer.init(testing.allocator, w, h);
    defer fb.deinit();
    fb.clear(clear);
    ui.raster.drawScene(&fb, &scene, atlas);

    var target = try vk.Target.init(&gpu, w, h);
    defer target.deinit();
    var renderer = try vk.Renderer.initDefault(&gpu);
    defer renderer.deinit();
    try renderer.setAtlas(atlas);
    try renderer.render(&target, &scene, clear);

    const got = target.pixels();
    for (0..@as(usize, w) * h) |i| {
        const x = i % w;
        const y = i / w;
        const full = y == 2;
        for (0..3) |ch| {
            const d = @abs(@as(i32, got[i * 4 + ch]) - fb.px[i * 4 + ch]);
            if (d > @as(i32, if (full) 0 else 1)) {
                std.debug.print(
                    "  subpixel pixel ({d},{d}) channel {d}: gpu {d}, reference {d}\n",
                    .{ x, y, ch, got[i * 4 + ch], fb.px[i * 4 + ch] },
                );
                return error.SubpixelDivergedFromReference;
            }
        }
    }
    // Red coverage alone colours the red channel alone, and so on: a blend
    // by one alpha for the whole pixel would tint all three or none.
    const at = struct {
        fn f(px: []const u8, x: usize) [3]u8 {
            const i = (2 * w + x) * 4;
            return .{ px[i], px[i + 1], px[i + 2] };
        }
    }.f;
    try testing.expectEqual([3]u8{ fg.r, clear.g, clear.b }, at(got, 3));
    try testing.expectEqual([3]u8{ clear.r, fg.g, clear.b }, at(got, 4));
    try testing.expectEqual([3]u8{ clear.r, clear.g, fg.b }, at(got, 5));
    try testing.expectEqual([3]u8{ fg.r, fg.g, fg.b }, at(got, 6));
}
