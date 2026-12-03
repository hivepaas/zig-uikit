//! Renders the demo interface twice -- once through the GPU backend and once
//! through the software reference rasteriser -- and compares every pixel.
//!
//! The backend is whichever one the target has, Vulkan or Metal, imported as
//! `gpu`. They expose the same offscreen surface for exactly this reason: one
//! comparison program, not one per backend that could quietly stop checking
//! the same thing.
//!
//! This is the test that the GPU shader and `src/raster.zig` have not drifted.
//! They are two implementations of one signed distance field, written in two
//! languages, and the only thing stopping them disagreeing is this comparison.
//!
//! They are not expected to be bit-identical, and the report says by how much
//! they differ rather than passing or failing on exact equality. Two reasons,
//! both real: the reference blends the fill and then the border as separate
//! eight-bit steps while the shader folds them into one premultiplied source,
//! so a pixel on the seam rounds differently; and float-to-unorm conversion is
//! the driver's, not ours.
//!
//! Text is compared separately, because it has a tighter bound available. A
//! glyph's coverage is a byte fetched from the same atlas on both sides with
//! the same integer arithmetic -- no distance field, no ramp, no filtering --
//! so the two sides agree on *coverage* exactly. What they still round
//! independently is the blend of that coverage into the framebuffer, which is
//! worth one unit a blend. So a glyph pixel differing by more than the number
//! of fractional blends it went through -- one, or two where glyphs overlap
//! or a glyph lies over an antialiased underline -- means the two are
//! addressing different texels, and the run fails on it rather than letting
//! it hide in an average over the whole window.
//!
//! Measured on an AMD RADV device, the largest channel difference over the
//! whole demo is 1 of 255 and no pixel differs by more than that. The written
//! difference image is amplified 64x, so a difference of one shows as a visible
//! grey; it is black except along antialiased edges and corners.

const std = @import("std");
const ui = @import("zig-uikit");
const vk = @import("gpu");

/// The Vulkan run writes the file names the README quotes; any other backend
/// writes beside them rather than over them.
const suffix = if (std.mem.eql(u8, vk.backend_name, "vulkan")) "" else "-" ++ vk.backend_name;
const demo = @import("demo.zig");

const width = 900;
const height = 560;

/// Whether this backend can draw a textured quad. Only the Vulkan one has a
/// glyph atlas so far, so on Metal the demo is built with no text in it --
/// drawing a glyph through a shader with no atlas branch would produce a
/// rounded rectangle per letter, which is a picture of a bug rather than a
/// picture of missing text.
const has_text = @hasDecl(vk.Renderer, "setAtlas");

pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    var fonts: ?demo.Fonts = if (has_text) try demo.Fonts.init(gpa) else null;
    defer if (fonts) |*f| f.deinit();
    const atlas: ?ui.AtlasView = if (fonts) |*f| f.atlas.view() else null;

    var t = try ui.Tree.init(gpa);
    defer t.deinit();
    try demo.buildUi(&t, if (fonts) |*f| f else null);
    t.layout(.{ .w = width, .h = height });

    // Lay out, then wrap the editable field to the width that layout gave it,
    // then lay out again. That is the measure pass this engine does not have,
    // done by hand at the one call site that needs it -- and it is why
    // `buildUi` leaves the field's text on one line: it has no width to wrap
    // to until this has happened.
    // The document, the scratch and the line buffers are the field's own, so
    // there is nothing here but the call.
    defer if (demo.editable) |*e| e.deinit();
    try demo.selectForPicture();
    try demo.refreshEditable(&t);
    try demo.refreshBars(&t);
    _ = t.flush();

    var scene = ui.Scene.init(gpa);
    defer scene.deinit();
    const stats = try scene.build(&t);

    const bg = ui.Color.hex(0x1E1F22);

    // --- the reference ---
    var fb = try ui.Framebuffer.init(gpa, width, height);
    defer fb.deinit();
    fb.clear(bg);
    ui.raster.drawScene(&fb, &scene, atlas);

    // --- the GPU ---
    var gpu = vk.Gpu.init(gpa, .{}) catch |e| {
        var buf: [128]u8 = undefined;
        std.debug.print("no usable {s} device: {s} ({s})\n", .{ vk.backend_name, @errorName(e), vk.lastErrorMessage(&buf) });
        return e;
    };
    defer gpu.deinit();
    std.debug.print("device: {s}{s}\n{d} quads, {d} bytes uploaded with no repacking\n\n", .{
        gpu.name(),
        if (gpu.is_software) " (software)" else "",
        stats.emitted,
        scene.items().len * @sizeOf(ui.Quad),
    });
    if (fonts) |*f| {
        std.debug.print("{d} of those quads are glyphs, from a {d}x{d} atlas\n\n", .{
            stats.glyphs, f.atlas.w, f.atlas.h,
        });
    } else {
        std.debug.print("no text: this backend has no glyph atlas yet\n\n", .{});
    }

    var target = try vk.Target.init(&gpu, width, height);
    defer target.deinit();

    var renderer = vk.Renderer.initDefault(&gpu) catch |e| {
        var buf: [128]u8 = undefined;
        std.debug.print("pipeline: {s} ({s})\n", .{ @errorName(e), vk.lastErrorMessage(&buf) });
        return e;
    };
    defer renderer.deinit();
    // Metal compiles its shader at run time; say what that costs, since it is
    // the price of the build needing no shader compiler.
    if (@hasField(vk.Renderer, "compile_ns")) {
        std.debug.print("shader compiled at start-up in {d:.1} ms\n\n", .{
            @as(f64, @floatFromInt(renderer.compile_ns)) / 1e6,
        });
    }
    if (atlas) |a| try renderer.setAtlas(a);
    try renderer.render(&target, &scene, bg);

    // --- compare ---
    const gpu_px = target.pixels();

    // Which pixels any glyph quad touched. Built from the scene rather than
    // guessed at from the image, so the breakdown is about the primitive and
    // not about "the parts that look like text".
    const is_text = try gpa.alloc(bool, @as(usize, width) * height);
    defer gpa.free(is_text);
    @memset(is_text, false);
    for (scene.items()) |q| {
        if (!q.flags.textured) continue;
        // Clamped at both ends, because a quad may lie entirely outside the
        // window -- a popover hanging off the edge, or text wider than what
        // holds it -- and `x0..x1` with `x1 < x0` is an integer overflow
        // rather than an empty range. Found by a panic, not by a review.
        const x0: usize = @intFromFloat(std.math.clamp(q.x, 0, @as(f32, width)));
        const y0: usize = @intFromFloat(std.math.clamp(q.y, 0, @as(f32, height)));
        const x1: usize = @max(x0, @as(usize, @intFromFloat(std.math.clamp(q.x + q.w, 0, @as(f32, width)))));
        const y1: usize = @max(y0, @as(usize, @intFromFloat(std.math.clamp(q.y + q.h, 0, @as(f32, height)))));
        for (y0..y1) |y| for (x0..x1) |x| {
            is_text[y * width + x] = true;
        };
    }

    // How many blends of fractional coverage each pixel went through. Each
    // rounds to eight bits on the GPU and in the reference independently, so
    // each is worth one unit of difference, and a pixel under two of them --
    // two glyphs overlapping, or a glyph over an antialiased underline -- may
    // honestly differ by two. Counted: every glyph, and every other quad on
    // the pixels within its antialiased rim (an edge, a rounded corner, a
    // border) or everywhere when it is translucent. The interior of an
    // opaque quad blends at full coverage, which is exact on both sides.
    const blends = try gpa.alloc(u8, @as(usize, width) * height);
    defer gpa.free(blends);
    @memset(blends, 0);
    for (scene.items()) |q| {
        const x0: usize = @intFromFloat(std.math.clamp(@floor(q.x) - 1, 0, @as(f32, width)));
        const y0: usize = @intFromFloat(std.math.clamp(@floor(q.y) - 1, 0, @as(f32, height)));
        const x1: usize = @max(x0, @as(usize, @intFromFloat(std.math.clamp(@ceil(q.x + q.w) + 1, 0, @as(f32, width)))));
        const y1: usize = @max(y0, @as(usize, @intFromFloat(std.math.clamp(@ceil(q.y + q.h) + 1, 0, @as(f32, height)))));
        const translucent = (q.background >> 24) != 0xff or (q.border_width > 0 and (q.border_color >> 24) != 0xff);
        const rim = 1 + q.corner_radius + q.border_width;
        for (y0..y1) |y| for (x0..x1) |x| {
            const fx = @as(f32, @floatFromInt(x)) + 0.5;
            const fy = @as(f32, @floatFromInt(y)) + 0.5;
            const counts = if (q.flags.textured)
                fx >= q.x and fx < q.x + q.w and fy >= q.y and fy < q.y + q.h
            else
                translucent or fx < q.x + rim or fx > q.x + q.w - rim or fy < q.y + rim or fy > q.y + q.h - rim;
            if (counts) blends[y * width + x] +|= 1;
        };
    }
    var text_beyond: usize = 0;

    var text_pixels: usize = 0;
    var text_max: u32 = 0;
    var text_over1: usize = 0;
    var max_delta: u32 = 0;
    var over1: usize = 0;
    var over8: usize = 0;
    var sum: u64 = 0;
    var diff = try gpa.alloc(u8, @as(usize, width) * height * 4);
    defer gpa.free(diff);
    for (0..@as(usize, width) * height) |i| {
        var worst: u32 = 0;
        for (0..3) |ch| {
            const a = gpu_px[i * 4 + ch];
            const b = fb.px[i * 4 + ch];
            const d = if (a > b) a - b else b - a;
            worst = @max(worst, d);
        }
        sum += worst;
        max_delta = @max(max_delta, worst);
        if (is_text[i]) {
            text_pixels += 1;
            text_max = @max(text_max, worst);
            if (worst > 1) text_over1 += 1;
            if (worst > @max(1, blends[i])) text_beyond += 1;
        }
        if (worst > 1) over1 += 1;
        if (worst > 8) over8 += 1;
        // Amplified, because a difference of 3 in 255 is invisible and is
        // exactly the kind that matters here.
        const v: u8 = @intCast(@min(255, worst * 64));
        diff[i * 4 + 0] = v;
        diff[i * 4 + 1] = v;
        diff[i * 4 + 2] = v;
        diff[i * 4 + 3] = 255;
    }
    const total = @as(usize, width) * height;
    std.debug.print(
        \\GPU vs software reference, {d} pixels:
        \\  largest channel difference   {d}
        \\  mean channel difference      {d:.4}
        \\  pixels differing by > 1      {d} ({d:.3}%)
        \\  pixels differing by > 8      {d} ({d:.3}%)
        \\
    , .{
        total,
        max_delta,
        @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(total)),
        over1,
        100 * @as(f64, @floatFromInt(over1)) / @as(f64, @floatFromInt(total)),
        over8,
        100 * @as(f64, @floatFromInt(over8)) / @as(f64, @floatFromInt(total)),
    });
    std.debug.print(
        \\of which {d} pixels are covered by a glyph:
        \\  largest channel difference   {d}
        \\  glyph pixels differing by > 1 {d}
        \\  ...by more than one a blend   {d}
        \\
    , .{ text_pixels, text_max, text_over1, text_beyond });

    try writePng(gpa, io, gpu_px, "docs/demo-gpu" ++ suffix ++ ".png");
    try writePng(gpa, io, diff, "docs/demo-diff" ++ suffix ++ ".png");
    // Beyond what rounding can explain, the two sides read different texels.
    if (text_beyond > 0) return error.GlyphTexelsDiffer;
    std.debug.print("wrote docs/demo-gpu{s}.png and docs/demo-diff{s}.png\n", .{ suffix, suffix });
}

fn writePng(gpa: std.mem.Allocator, io: std.Io, rgba: []const u8, path: []const u8) !void {
    var fb: ui.Framebuffer = .{ .gpa = gpa, .w = width, .h = height, .px = @constCast(rgba) };
    try fb.writePng(io, path);
}
