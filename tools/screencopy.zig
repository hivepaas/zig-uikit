//! The compositor's own picture of an output, through `ext-image-copy-capture-v1`.
//!
//! What `rfb.zig` is to Weston's VNC backend, this is to a compositor with
//! the capture protocol -- sway 1.11 has it, Weston 14 does not. It answers
//! the question a frame captured from the swapchain cannot: what the
//! compositor *did* with the buffer. A window drawn at 2 on a 1.5 display
//! and shrunk by the compositor looks right in its own swapchain and wrong
//! here.
//!
//! A connection of its own, so that nothing it reads or dispatches is in the
//! window's queue. The pointer is painted into the picture only when asked
//! (`Options.cursor`), which is how a test sees the cursor the compositor
//! draws: the same output with and without it.

const std = @import("std");
const c = @import("vk");

pub const Error = error{
    NoWaylandDisplay,
    /// The compositor lacks the capture protocol, shared memory or an output.
    Unsupported,
    /// No format this reads (32-bit RGB in either byte order) was offered.
    NoFormat,
    SharedMemory,
    /// The session stopped or the frame failed; `failure` says why if it was
    /// the frame.
    CaptureFailed,
} || std.mem.Allocator.Error;

pub const Picture = struct {
    width: u32,
    height: u32,
    /// RGBA, top row first, alpha 255.
    rgba: []u8,
};

const State = struct {
    shm: ?*c.struct_wl_shm = null,
    output: ?*c.struct_wl_output = null,
    sources: ?*c.struct_ext_output_image_capture_source_manager_v1 = null,
    capture: ?*c.struct_ext_image_copy_capture_manager_v1 = null,

    width: u32 = 0,
    height: u32 = 0,
    /// The first offered format this can read, or null.
    format: ?u32 = null,
    session_done: bool = false,
    stopped: bool = false,
    ready: bool = false,
    failure: ?u32 = null,
};

// wl_shm formats: the two the protocol defines by number, and two fourcc.
const ARGB8888: u32 = 0;
const XRGB8888: u32 = 1;
const ABGR8888: u32 = 0x34324241;
const XBGR8888: u32 = 0x34324258;

pub const Options = struct {
    /// Paint the pointer into the picture, as on screen.
    cursor: bool = false,
};

/// The first output, as the compositor paints it now.
pub fn captureFirstOutput(gpa: std.mem.Allocator) Error!Picture {
    return captureFirstOutputWith(gpa, .{});
}

pub fn captureFirstOutputWith(gpa: std.mem.Allocator, opts: Options) Error!Picture {
    const display = c.wl_display_connect(null) orelse return Error.NoWaylandDisplay;
    defer c.wl_display_disconnect(display);

    var st: State = .{};
    const reg = c.wl_display_get_registry(display);
    defer c.wl_registry_destroy(reg);
    _ = c.wl_registry_add_listener(reg, &registry_listener, &st);
    _ = c.wl_display_roundtrip(display);
    defer {
        if (st.capture) |m| c.ext_image_copy_capture_manager_v1_destroy(m);
        if (st.sources) |m| c.ext_output_image_capture_source_manager_v1_destroy(m);
        if (st.output) |o| c.wl_output_destroy(o);
        if (st.shm) |s| c.wl_shm_destroy(s);
    }
    const shm = st.shm orelse return Error.Unsupported;
    const output = st.output orelse return Error.Unsupported;
    const sources = st.sources orelse return Error.Unsupported;
    const capture = st.capture orelse return Error.Unsupported;

    const source = c.ext_output_image_capture_source_manager_v1_create_source(sources, output);
    defer c.ext_image_capture_source_v1_destroy(source);
    const flags: u32 = if (opts.cursor) c.EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_OPTIONS_PAINT_CURSORS else 0;
    const session = c.ext_image_copy_capture_manager_v1_create_session(capture, source, flags);
    defer c.ext_image_copy_capture_session_v1_destroy(session);
    _ = c.ext_image_copy_capture_session_v1_add_listener(session, &session_listener, &st);
    while (!st.session_done and !st.stopped) {
        if (c.wl_display_dispatch(display) < 0) return Error.CaptureFailed;
    }
    if (st.stopped or st.width == 0 or st.height == 0) return Error.CaptureFailed;
    const format = st.format orelse return Error.NoFormat;

    const stride = st.width * 4;
    const size: usize = @as(usize, stride) * st.height;
    const fd = std.c.memfd_create("zuk-screencopy", 0);
    if (fd < 0) return Error.SharedMemory;
    defer _ = std.c.close(fd);
    if (std.c.ftruncate(fd, @intCast(size)) != 0) return Error.SharedMemory;
    const mapped = std.c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (mapped == std.c.MAP_FAILED) return Error.SharedMemory;
    defer _ = std.c.munmap(@alignCast(mapped), size);

    const pool = c.wl_shm_create_pool(shm, fd, @intCast(size));
    defer c.wl_shm_pool_destroy(pool);
    const buffer = c.wl_shm_pool_create_buffer(pool, 0, @intCast(st.width), @intCast(st.height), @intCast(stride), format);
    defer c.wl_buffer_destroy(buffer);

    const frame = c.ext_image_copy_capture_session_v1_create_frame(session);
    defer c.ext_image_copy_capture_frame_v1_destroy(frame);
    _ = c.ext_image_copy_capture_frame_v1_add_listener(frame, &frame_listener, &st);
    c.ext_image_copy_capture_frame_v1_attach_buffer(frame, buffer);
    // All of it: a first frame has no previous contents to keep.
    c.ext_image_copy_capture_frame_v1_damage_buffer(frame, 0, 0, @intCast(st.width), @intCast(st.height));
    c.ext_image_copy_capture_frame_v1_capture(frame);
    while (!st.ready and st.failure == null) {
        if (c.wl_display_dispatch(display) < 0) return Error.CaptureFailed;
    }
    if (st.failure != null) return Error.CaptureFailed;

    const px: [*]const u8 = @ptrCast(mapped);
    const rgba = try gpa.alloc(u8, size);
    // Both are 32-bit little-endian words: ARGB8888 is B, G, R, A in memory
    // and ABGR8888 is R, G, B, A.
    const bgr = format == ARGB8888 or format == XRGB8888;
    var i: usize = 0;
    while (i < size) : (i += 4) {
        rgba[i + 0] = if (bgr) px[i + 2] else px[i + 0];
        rgba[i + 1] = px[i + 1];
        rgba[i + 2] = if (bgr) px[i + 0] else px[i + 2];
        rgba[i + 3] = 255;
    }
    return .{ .width = st.width, .height = st.height, .rgba = rgba };
}

fn regGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface: [*c]const u8, _: u32) callconv(.c) void {
    const st: *State = @ptrCast(@alignCast(data.?));
    const s = std.mem.span(iface);
    if (std.mem.eql(u8, s, "wl_shm")) {
        st.shm = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_shm_interface, 1));
    } else if (std.mem.eql(u8, s, "wl_output")) {
        if (st.output == null) st.output = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_output_interface, 1));
    } else if (std.mem.eql(u8, s, "ext_output_image_capture_source_manager_v1")) {
        st.sources = @ptrCast(c.wl_registry_bind(reg, name, &c.ext_output_image_capture_source_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, s, "ext_image_copy_capture_manager_v1")) {
        st.capture = @ptrCast(c.wl_registry_bind(reg, name, &c.ext_image_copy_capture_manager_v1_interface, 1));
    }
}
fn regRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}
const registry_listener: c.struct_wl_registry_listener = .{ .global = regGlobal, .global_remove = regRemove };

fn sessBufferSize(data: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_session_v1, w: u32, h: u32) callconv(.c) void {
    const st: *State = @ptrCast(@alignCast(data.?));
    st.width = w;
    st.height = h;
}
fn sessShmFormat(data: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_session_v1, f: u32) callconv(.c) void {
    const st: *State = @ptrCast(@alignCast(data.?));
    if (st.format != null) return;
    if (f == ARGB8888 or f == XRGB8888 or f == ABGR8888 or f == XBGR8888) st.format = f;
}
fn sessDmabufDevice(_: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_session_v1, _: [*c]c.struct_wl_array) callconv(.c) void {}
fn sessDmabufFormat(_: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_session_v1, _: u32, _: [*c]c.struct_wl_array) callconv(.c) void {}
fn sessDone(data: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_session_v1) callconv(.c) void {
    const st: *State = @ptrCast(@alignCast(data.?));
    st.session_done = true;
}
fn sessStopped(data: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_session_v1) callconv(.c) void {
    const st: *State = @ptrCast(@alignCast(data.?));
    st.stopped = true;
}
const session_listener: c.struct_ext_image_copy_capture_session_v1_listener = .{
    .buffer_size = sessBufferSize,
    .shm_format = sessShmFormat,
    .dmabuf_device = sessDmabufDevice,
    .dmabuf_format = sessDmabufFormat,
    .done = sessDone,
    .stopped = sessStopped,
};

fn frameTransform(_: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_frame_v1, _: u32) callconv(.c) void {}
fn frameDamage(_: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_frame_v1, _: i32, _: i32, _: i32, _: i32) callconv(.c) void {}
fn framePresented(_: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_frame_v1, _: u32, _: u32, _: u32) callconv(.c) void {}
fn frameReady(data: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_frame_v1) callconv(.c) void {
    const st: *State = @ptrCast(@alignCast(data.?));
    st.ready = true;
}
fn frameFailed(data: ?*anyopaque, _: ?*c.struct_ext_image_copy_capture_frame_v1, reason: u32) callconv(.c) void {
    const st: *State = @ptrCast(@alignCast(data.?));
    st.failure = reason;
}
const frame_listener: c.struct_ext_image_copy_capture_frame_v1_listener = .{
    .transform = frameTransform,
    .damage = frameDamage,
    .presentation_time = framePresented,
    .ready = frameReady,
    .failed = frameFailed,
};
