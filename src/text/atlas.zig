//! A glyph atlas: one 8-bit coverage channel, packed in shelves.
//!
//! Deliberately knows nothing about fonts. The packer is the one part of the
//! text stack that is pure arithmetic, so it is the one part that can be tested
//! without a font installed, and it is separated for that reason.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ui = @import("zig-uikit");

pub const Error = error{
    OutOfMemory,
    /// The atlas has no room left, and is already as large as it may grow
    /// (`max_side` on both sides).
    AtlasFull,
};

/// The largest an atlas grows to on either side. Every desktop GPU this runs
/// on samples 8192-texel images -- Vulkan guarantees 4096 and the drivers
/// here offer 16384 -- and 64 MB of coverage is more text than a window has.
pub const max_side: u16 = 8192;

/// A rectangle in atlas texels. `u16` because an atlas larger than 65535 on a
/// side exceeds `maxImageDimension2D` on every GPU this will run on.
pub const Slot = struct {
    u0: u16,
    v0: u16,
    u1: u16,
    v1: u16,

    pub fn width(self: Slot) u16 {
        return self.u1 - self.u0;
    }

    pub fn height(self: Slot) u16 {
        return self.v1 - self.v0;
    }
};

pub const Atlas = struct {
    gpa: Allocator,
    pixels: []u8,
    w: u16,
    h: u16,

    /// Shelf packing: fill a row left to right, and when a glyph does not fit,
    /// start a new row below the tallest glyph in the old one.
    ///
    /// Chosen over skyline packing because glyphs from one font at one size are
    /// all within a few pixels of the same height, which is the case shelves
    /// are efficient for -- the wasted strip above each glyph is the difference
    /// between it and the tallest glyph on its shelf, a pixel or two, not the
    /// arbitrary gaps a general rectangle packer has to cope with. A skyline
    /// packer is four times the code to recover a few percent.
    shelf_x: u16 = 0,
    shelf_y: u16 = 0,
    shelf_h: u16 = 0,
    /// The column the shelves are in: the whole atlas until it has grown as
    /// tall as it may, then each new strip added on the right.
    col_x: u16 = 0,
    col_w: u16 = 0,

    /// Texels actually handed out, for reporting how full the atlas is.
    used: u32 = 0,

    /// Bumped whenever texels change.
    ///
    /// The GPU holds a copy of this image, and the only way to know whether it
    /// is stale is to be told. Comparing fill ratios would miss a glyph that
    /// happened to replace one of the same area; re-uploading every frame
    /// would cost a texture upload per frame for text that almost never
    /// changes. A counter answers the question exactly: typing a character the
    /// font has already rasterised changes nothing and uploads nothing.
    generation: u32 = 0,

    /// Times the atlas has grown, for reporting.
    grown: u32 = 0,
    /// The largest it may grow to on either side: `max_side`, or less for a
    /// test that wants to see the end.
    max: u16 = max_side,

    pub fn init(gpa: Allocator, w: u16, h: u16) Error!Atlas {
        const pixels = try gpa.alloc(u8, @as(usize, w) * h);
        // Zero is "no coverage", so an empty atlas is a transparent one and a
        // slot nothing was blitted into draws nothing rather than garbage.
        @memset(pixels, 0);
        return .{ .gpa = gpa, .pixels = pixels, .w = w, .h = h, .col_w = w };
    }

    pub fn deinit(self: *Atlas) void {
        self.gpa.free(self.pixels);
        self.* = undefined;
    }

    pub fn view(self: *const Atlas) ui.AtlasView {
        return .{ .pixels = self.pixels, .w = self.w, .h = self.h };
    }

    /// Reserves space for a `w` by `h` bitmap.
    ///
    /// No gutter between slots, and that is not an oversight. A gutter exists
    /// to stop a filtered sampler reading a neighbour's texels; this atlas is
    /// read with `texelFetch` against the slot's own bounds, on the GPU and in
    /// the software reference alike, so no sample can reach outside a slot and
    /// there is nothing for a gutter to prevent. Exact texel addressing pays
    /// for itself twice: crisp text, and a denser atlas.
    pub fn reserve(self: *Atlas, w: u16, h: u16) Error!Slot {
        if (w == 0 or h == 0) {
            // A space has an advance and no ink. Giving it an empty slot at the
            // origin keeps it in the glyph list -- it is a real glyph with a
            // real cluster, and the text layer will need it when it maps a
            // caret position back to a byte offset.
            return .{ .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0 };
        }
        // Wider than the column: a new column, wide enough, to the right.
        if (w > self.col_w) try self.newColumn(w);

        while (true) {
            if (@as(u32, self.shelf_x) + w <= @as(u32, self.col_x) + self.col_w) {
                // Beside the last glyph on the current shelf, which grows to
                // the tallest glyph on it.
                if (@as(u32, self.shelf_y) + h <= self.h) break;
            } else if (@as(u32, self.shelf_y) + self.shelf_h + h <= self.h) {
                self.shelf_y += self.shelf_h;
                self.shelf_x = self.col_x;
                self.shelf_h = 0;
                break;
            }
            // No room. Taller first: the column goes on down, every shelf
            // in it as wide as before, and nothing is wasted. At the tallest
            // the atlas may be, a new column to the right, from the top.
            // Widening instead and carrying on along the current shelf
            // leaves the right of every shelf above it empty: measured, the
            // demo grown from 64 texels that way was 14% full at 512x1024,
            // where columns leave it as full as it was before growing.
            if (self.h < self.max) try self.grow(self.w, self.h *| 2) else try self.newColumn(w);
        }

        const slot: Slot = .{
            .u0 = self.shelf_x,
            .v0 = self.shelf_y,
            .u1 = self.shelf_x + w,
            .v1 = self.shelf_y + h,
        };
        self.shelf_x += w;
        self.shelf_h = @max(self.shelf_h, h);
        self.used += @as(u32, w) * h;
        return slot;
    }

    /// Copies an 8-bit bitmap into a reserved slot. `src_stride` is FreeType's
    /// `bitmap.pitch`, which is not always equal to the width.
    pub fn blit(self: *Atlas, slot: Slot, src: []const u8, src_stride: usize) void {
        const w = slot.width();
        const h = slot.height();
        self.generation += 1;
        for (0..h) |row| {
            const dst = (@as(usize, slot.v0) + row) * self.w + slot.u0;
            const from = row * src_stride;
            @memcpy(self.pixels[dst..][0..w], src[from..][0..w]);
        }
    }

    /// Widens the atlas by a column at least `min_w` wide -- doubling it, or
    /// more for a glyph wider than that -- and starts packing at its top.
    fn newColumn(self: *Atlas, min_w: u16) Error!void {
        const old_w = self.w;
        const want = @max(@as(u32, old_w) * 2, @as(u32, old_w) + min_w);
        if (@min(want, self.max) - @as(u32, old_w) < min_w) return Error.AtlasFull;
        try self.grow(want, self.h);
        self.col_x = old_w;
        self.col_w = self.w - old_w;
        self.shelf_x = self.col_x;
        self.shelf_y = 0;
        self.shelf_h = 0;
    }

    /// Makes the atlas `nw` by `nh`, larger in either or both, keeping every
    /// texel at the coordinates it had.
    ///
    /// That is the whole reason growth is safe here: a glyph is addressed in
    /// texels, not in fractions of the atlas, so a run shaped before the atlas
    /// grew, and copied into the tree, still points at its own coverage
    /// afterwards. Nothing is re-shaped and nothing is repacked. Rows added
    /// below are a longer buffer with the same stride; columns added to the
    /// right are a new stride, every row copied across. The GPU learns of it
    /// from `generation`, like any other change, and makes a texture of the
    /// new size.
    fn grow(self: *Atlas, want_w: u32, want_h: u32) Error!void {
        const nw: u16 = @intCast(@min(want_w, self.max));
        const nh: u16 = @intCast(@min(want_h, self.max));
        if (nw == self.w and nh == self.h) return Error.AtlasFull;
        const pixels = try self.gpa.alloc(u8, @as(usize, nw) * nh);
        @memset(pixels, 0);
        for (0..self.h) |row| {
            @memcpy(pixels[row * nw ..][0..self.w], self.pixels[row * self.w ..][0..self.w]);
        }
        self.gpa.free(self.pixels);
        self.pixels = pixels;
        self.w = nw;
        self.h = nh;
        self.grown += 1;
        self.generation += 1;
    }

    pub fn fillRatio(self: *const Atlas) f32 {
        const total: f32 = @floatFromInt(@as(u32, self.w) * self.h);
        return @as(f32, @floatFromInt(self.used)) / total;
    }
};

const testing = std.testing;

test "shelves advance across and then down" {
    var a = try Atlas.init(testing.allocator, 16, 16);
    defer a.deinit();

    const s1 = try a.reserve(10, 8);
    try testing.expectEqual(@as(u16, 0), s1.u0);
    try testing.expectEqual(@as(u16, 0), s1.v0);

    // Fits beside it.
    const s2 = try a.reserve(6, 4);
    try testing.expectEqual(@as(u16, 10), s2.u0);
    try testing.expectEqual(@as(u16, 0), s2.v0);

    // Does not: a new shelf below the TALLEST glyph on the old one, not below
    // the last one placed.
    const s3 = try a.reserve(4, 4);
    try testing.expectEqual(@as(u16, 0), s3.u0);
    try testing.expectEqual(@as(u16, 8), s3.v0);
}

fn fill(a: *Atlas, slot: Slot, base: u8) void {
    var src: [256]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = base +% @as(u8, @truncate(i));
    a.blit(slot, &src, slot.width());
}

fn same(a: *const Atlas, slot: Slot, base: u8) bool {
    var i: usize = 0;
    for (slot.v0..slot.v1) |v| for (slot.u0..slot.u1) |u| {
        if (a.view().at(@intCast(u), @intCast(v)) != base +% @as(u8, @truncate(i))) return false;
        i += 1;
    };
    return true;
}

test "running out adds rows below, and every texel stays where it was" {
    var a = try Atlas.init(testing.allocator, 8, 8);
    defer a.deinit();
    const first = try a.reserve(8, 8);
    fill(&a, first, 1);
    const gen = a.generation;
    const next = try a.reserve(3, 2);
    try testing.expectEqual(@as(u16, 8), a.w);
    try testing.expectEqual(@as(u16, 16), a.h);
    try testing.expectEqual(@as(u16, 8), next.v0);
    try testing.expect(a.generation > gen);
    try testing.expectEqual(@as(u32, 1), a.grown);
    // The first glyph's coverage, at the coordinates a run already holds.
    try testing.expect(same(&a, first, 1));
}

test "a glyph wider than the atlas gets a column of its own, every row copied across" {
    var a = try Atlas.init(testing.allocator, 8, 8);
    defer a.deinit();
    const s1 = try a.reserve(3, 2);
    const s2 = try a.reserve(4, 3);
    fill(&a, s1, 10);
    fill(&a, s2, 100);
    const wide = try a.reserve(20, 1);
    // 8 + 20 wide, the glyph at the top of the new column.
    try testing.expectEqual(@as(u16, 28), a.w);
    try testing.expectEqual(@as(u16, 8), a.h);
    try testing.expectEqual(@as(u16, 8), wide.u0);
    try testing.expectEqual(@as(u16, 0), wide.v0);
    try testing.expect(same(&a, s1, 10));
    try testing.expect(same(&a, s2, 100));
    // And what is right of the old width is empty, not the next row.
    try testing.expectEqual(@as(u8, 0), a.view().at(8, 1));
}

test "at the tallest it may be, a new column starts at the top on the right" {
    var a = try Atlas.init(testing.allocator, 8, 8);
    defer a.deinit();
    a.max = 16;
    _ = try a.reserve(8, 8);
    _ = try a.reserve(8, 8); // rows below: 8x16
    try testing.expectEqual(@as(u16, 16), a.h);
    const s = try a.reserve(4, 4);
    try testing.expectEqual(@as(u16, 16), a.w);
    try testing.expectEqual(@as(u16, 16), a.h);
    try testing.expectEqual(@as(u16, 8), s.u0);
    try testing.expectEqual(@as(u16, 0), s.v0);
    // The column packs down as the first did.
    const t = try a.reserve(4, 4);
    try testing.expectEqual(@as(u16, 12), t.u0);
    const u = try a.reserve(8, 4);
    try testing.expectEqual(@as(u16, 8), u.u0);
    try testing.expectEqual(@as(u16, 4), u.v0);
}

test "growth stops at the largest side, and only then is it full" {
    var a = try Atlas.init(testing.allocator, 8, 8);
    defer a.deinit();
    a.max = 16;
    for (0..4) |_| _ = try a.reserve(8, 8);
    try testing.expectEqual(@as(u16, 16), a.w);
    try testing.expectEqual(@as(u16, 16), a.h);
    try testing.expectEqual(@as(u32, 16 * 16), a.used);
    try testing.expectError(Error.AtlasFull, a.reserve(1, 1));
    try testing.expectError(Error.AtlasFull, a.reserve(17, 1));
}

test "an empty glyph takes no space and still gets a slot" {
    var a = try Atlas.init(testing.allocator, 8, 8);
    defer a.deinit();
    const s = try a.reserve(0, 0);
    try testing.expectEqual(@as(u16, 0), s.width());
    try testing.expectEqual(@as(u32, 0), a.used);
}

test "blit respects a pitch wider than the glyph" {
    var a = try Atlas.init(testing.allocator, 8, 8);
    defer a.deinit();
    const s = try a.reserve(2, 2);
    // 2x2 glyph stored with a pitch of 4.
    const src = [_]u8{ 1, 2, 99, 99, 3, 4, 99, 99 };
    a.blit(s, &src, 4);
    try testing.expectEqual(@as(u8, 1), a.view().at(0, 0));
    try testing.expectEqual(@as(u8, 2), a.view().at(1, 0));
    try testing.expectEqual(@as(u8, 3), a.view().at(0, 1));
    try testing.expectEqual(@as(u8, 4), a.view().at(1, 1));
    // The pitch padding did not come along.
    try testing.expectEqual(@as(u8, 0), a.view().at(2, 0));
}

test "a view reports zero outside itself" {
    var a = try Atlas.init(testing.allocator, 4, 4);
    defer a.deinit();
    const v = a.view();
    try testing.expectEqual(@as(u8, 0), v.at(-1, 0));
    try testing.expectEqual(@as(u8, 0), v.at(0, -1));
    try testing.expectEqual(@as(u8, 0), v.at(4, 0));
    try testing.expectEqual(@as(u8, 0), v.at(0, 4));
}
