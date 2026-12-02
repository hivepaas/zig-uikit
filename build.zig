const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library. No platform dependencies yet: the layout core is pure
    // computation and is tested without a window, a GPU or a compositor.
    const mod = b.addModule("zig-uikit", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // --- the text stack ---
    //
    // A separate module, for the same reason the renderers are: shaping and
    // rasterisation need fontconfig, FreeType and HarfBuzz, and the layout core
    // is tested on machines with none of them. `src/glyph.zig` carries the
    // plain-data types that let the core lay out and paint text it cannot
    // itself produce.
    //
    // Not behind the platform switch, because nothing in it is
    // platform-specific -- but see `test-text` in the README: the three
    // libraries have to be installed, which on macOS means Homebrew.
    const text_c = b.addTranslateC(.{
        .root_source_file = b.path("src/text.h"),
        .target = target,
        .optimize = optimize,
    });
    for (pkgIncludes(b, &.{ "freetype2", "harfbuzz", "fontconfig" })) |dir| {
        text_c.addIncludePath(.{ .cwd_relative = dir });
    }

    const text_mod = b.addModule("zig-uikit-text", .{
        .root_source_file = b.path("src/text/text.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = text_c.createModule() },
            .{ .name = "zig-uikit", .module = mod },
        },
    });
    text_mod.linkSystemLibrary("freetype", .{});
    text_mod.linkSystemLibrary("harfbuzz", .{});
    text_mod.linkSystemLibrary("fontconfig", .{});

    const text_tests = b.addTest(.{ .root_module = text_mod });
    const run_text_tests = b.addRunArtifact(text_tests);
    b.step("test-text", "Run the tests that need a font installed").dependOn(&run_text_tests.step);

    // A window's worth of interface, rasterised in software and written as a
    // PPM. There is no renderer yet, so this is how the scene layer is looked
    // at rather than only asserted about.
    const demo = b.addExecutable(.{
        .name = "demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "zig-uikit-text", .module = text_mod },
            },
        }),
    });
    const run_demo = b.addRunArtifact(demo);
    b.step("demo", "Render a demo interface to demo.ppm").dependOn(&run_demo.step);

    // Scene build and rasterisation cost, against the figures in the benchmark
    // repository that the design was chosen from.
    const bench = b.addExecutable(.{
        .name = "scene_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/scene_bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "zig-uikit-text", .module = text_mod },
            },
        }),
    });
    // Deliberately inherits -Doptimize rather than forcing ReleaseFast: the
    // library module carries its own optimize mode, so forcing it here would
    // link release-built benchmark code against a debug-built library and
    // report a number that is neither. The benchmark says so at runtime
    // instead of producing a quiet lie.
    const run_bench = b.addRunArtifact(bench);
    b.step("bench", "Measure scene build and raster cost").dependOn(&run_bench.step);

    // The platform layer. One set of step names, and the backend behind them
    // follows the target: Vulkan and Wayland on Linux, Metal and AppKit on
    // macOS. `zig build window` means the same thing on both.
    switch (target.result.os.tag) {
        .macos => addMacos(b, target, optimize, mod, text_mod),
        else => {
            addLinux(b, target, optimize, mod, text_mod);
            addMacosCheck(b, text_c);
        },
    }

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run the layout tests").dependOn(&run_tests.step);
    b.getInstallStep().dependOn(&run_tests.step);
}

fn addLinux(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    mod: *std.Build.Module,
    text_mod: *std.Build.Module,
) void {
    // --- the Vulkan backend ---
    //
    // A separate module on purpose. The library above has no platform
    // dependencies and its tests run anywhere; this links libvulkan and needs a
    // device, so it gets its own module and its own steps. A toolkit whose unit
    // tests need a GPU is a toolkit nobody runs the tests of.
    // wayland-scanner turns protocol XML into a header of request wrappers and
    // a .c file of interface tables. Both are needed: the header to call
    // through, the tables to link against.
    const proto_dir = "/usr/share/wayland-protocols";
    const Generated = struct { header: std.Build.LazyPath, code: std.Build.LazyPath };
    const scan = struct {
        fn run(bb: *std.Build, xml: std.Build.LazyPath, stem: []const u8) Generated {
            const h = bb.addSystemCommand(&.{ "wayland-scanner", "client-header" });
            h.addFileArg(xml);
            const header = h.addOutputFileArg(bb.fmt("{s}-client-protocol.h", .{stem}));
            const code = bb.addSystemCommand(&.{ "wayland-scanner", "private-code" });
            code.addFileArg(xml);
            return .{ .header = header, .code = code.addOutputFileArg(bb.fmt("{s}-protocol.c", .{stem})) };
        }
    }.run;

    const xdg = scan(b, .{ .cwd_relative = proto_dir ++ "/stable/xdg-shell/xdg-shell.xml" }, "xdg-shell");
    // Still "unstable" after seven years, and still the only way a Wayland
    // client talks to an input method. There is no stable successor to wait
    // for.
    const ti = scan(
        b,
        .{ .cwd_relative = proto_dir ++ "/unstable/text-input/text-input-unstable-v3.xml" },
        "text-input-unstable-v3",
    );

    // A surface drawn at a scale that is not a whole number -- 1.5 on a
    // laptop panel -- is sized with a viewport, and the compositor says what
    // the scale is through the fractional-scale protocol. Both are optional
    // at run time: a compositor without them gets the integer scale.
    const vp = scan(b, .{ .cwd_relative = proto_dir ++ "/stable/viewporter/viewporter.xml" }, "viewporter");
    const fs = scan(b, .{ .cwd_relative = proto_dir ++ "/staging/fractional-scale/fractional-scale-v1.xml" }, "fractional-scale-v1");
    // The pointer's image by name, drawn by the compositor at the user's
    // size and scale. Its tables name the tablet tool's interface, for the
    // request this never makes, so tablet-v2's tables are compiled too.
    const cs = scan(b, .{ .cwd_relative = proto_dir ++ "/staging/cursor-shape/cursor-shape-v1.xml" }, "cursor-shape-v1");
    const tab = scan(b, .{ .cwd_relative = proto_dir ++ "/stable/tablet/tablet-v2.xml" }, "tablet-v2");
    // Not for the library: how `window_demo` reads back the compositor's own
    // picture of an output, on a compositor that has it (sway does, Weston 14
    // does not).
    const ics = scan(b, .{ .cwd_relative = proto_dir ++ "/staging/ext-image-capture-source/ext-image-capture-source-v1.xml" }, "ext-image-capture-source-v1");
    const icc = scan(b, .{ .cwd_relative = proto_dir ++ "/staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml" }, "ext-image-copy-capture-v1");
    // Only because the capture-source tables name a toplevel's interface,
    // for capturing a window rather than an output, which this never does.
    const ftl = scan(b, .{ .cwd_relative = proto_dir ++ "/staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml" }, "ext-foreign-toplevel-list-v1");
    // A pointer for a compositor with no input devices, so that a headless
    // sway has a pointer to put over the window. wlroots' own protocol, not
    // in wayland-protocols, so the XML is in the repository (MIT, from
    // wlr-protocols).
    const vptr = scan(b, b.path("tools/protocols/wlr-virtual-pointer-unstable-v1.xml"), "wlr-virtual-pointer-unstable-v1");
    // And a keyboard, likewise (MIT, from wlroots).
    const vkb = scan(b, b.path("tools/protocols/virtual-keyboard-unstable-v1.xml"), "virtual-keyboard-unstable-v1");

    const vk_c = b.addTranslateC(.{
        .root_source_file = b.path("src/native.h"),
        .target = target,
        .optimize = optimize,
    });
    vk_c.addIncludePath(xdg.header.dirname());
    vk_c.addIncludePath(ti.header.dirname());
    vk_c.addIncludePath(vp.header.dirname());
    vk_c.addIncludePath(fs.header.dirname());
    vk_c.addIncludePath(cs.header.dirname());
    vk_c.addIncludePath(ics.header.dirname());
    vk_c.addIncludePath(icc.header.dirname());
    vk_c.addIncludePath(vptr.header.dirname());
    vk_c.addIncludePath(vkb.header.dirname());
    const c_mod = vk_c.createModule();

    const gpu_mod = b.addModule("zig-uikit-vulkan", .{
        .root_source_file = b.path("src/gpu/gpu.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vk", .module = c_mod },
            .{ .name = "zig-uikit", .module = mod },
        },
    });
    gpu_mod.linkSystemLibrary("vulkan", .{});

    // The window. Separate from the renderer because they are separate
    // concerns even on the one platform that exists so far: this module knows
    // nothing about Vulkan beyond handing over a surface.
    const wl_mod = b.addModule("zig-uikit-wayland", .{
        .root_source_file = b.path("src/platform/wayland.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vk", .module = c_mod },
            // For `keys.zig` only: the window fills a queue of plain-data key
            // events and knows nothing else about the toolkit.
            .{ .name = "zig-uikit", .module = mod },
        },
    });
    wl_mod.linkSystemLibrary("wayland-client", .{});
    wl_mod.linkSystemLibrary("wayland-cursor", .{});
    // Only this module. The keymap compiler is what turns an evdev scancode
    // into a character; the renderer never asks, so it never links it.
    wl_mod.linkSystemLibrary("xkbcommon", .{});
    // The generated interface tables are plain C and have to be compiled in.
    wl_mod.addCSourceFile(.{ .file = xdg.code, .flags = &.{"-std=c99"} });
    wl_mod.addCSourceFile(.{ .file = ti.code, .flags = &.{"-std=c99"} });
    wl_mod.addCSourceFile(.{ .file = vp.code, .flags = &.{"-std=c99"} });
    wl_mod.addCSourceFile(.{ .file = fs.code, .flags = &.{"-std=c99"} });
    wl_mod.addCSourceFile(.{ .file = cs.code, .flags = &.{"-std=c99"} });
    wl_mod.addCSourceFile(.{ .file = tab.code, .flags = &.{"-std=c99"} });

    // --- accessibility ---
    //
    // Its own module and its own library, because it is the one part of the
    // platform layer an application can do without: a window with no AT-SPI
    // bridge still runs, and on a machine with no accessibility bus the bridge
    // declines to start rather than taking the application down with it.
    const dbus_inc = pkgIncludes(b, &.{"dbus-1"});
    const dbus_c = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/atspi.h"),
        .target = target,
        .optimize = optimize,
    });
    for (dbus_inc) |p| dbus_c.addIncludePath(.{ .cwd_relative = p });

    // One module for both users of it: the accessibility bridge, and
    // `tools/mutter.zig`, which drives the compositor's own remote-desktop
    // interface. Two `createModule` calls would be two types for one
    // `DBusConnection`.
    const dbus_mod = dbus_c.createModule();

    const atspi_mod = b.addModule("zig-uikit-atspi", .{
        .root_source_file = b.path("src/platform/atspi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "dbus", .module = dbus_mod },
            .{ .name = "zig-uikit", .module = mod },
        },
    });
    for (dbus_inc) |p| atspi_mod.addIncludePath(.{ .cwd_relative = p });
    atspi_mod.linkSystemLibrary("dbus-1", .{});

    const window_demo = b.addExecutable(.{
        .name = "window_demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/window_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "zig-uikit-vulkan", .module = gpu_mod },
                .{ .name = "zig-uikit-wayland", .module = wl_mod },
                .{ .name = "zig-uikit-atspi", .module = atspi_mod },
                .{ .name = "zig-uikit-text", .module = text_mod },
                // The C declarations, for `screencopy.zig`: the same module
                // the window uses, so a `wl_output` is one type in both.
                .{ .name = "vk", .module = c_mod },
                // For `tools/mutter.zig`: `--mutter` sends the script's keys
                // through the compositor over its remote-desktop interface.
                .{ .name = "dbus", .module = dbus_mod },
            },
        }),
    });
    for (dbus_inc) |p| window_demo.root_module.addIncludePath(.{ .cwd_relative = p });
    window_demo.root_module.linkSystemLibrary("dbus-1", .{});
    window_demo.root_module.addCSourceFile(.{ .file = ics.code, .flags = &.{"-std=c99"} });
    window_demo.root_module.addCSourceFile(.{ .file = icc.code, .flags = &.{"-std=c99"} });
    window_demo.root_module.addCSourceFile(.{ .file = ftl.code, .flags = &.{"-std=c99"} });
    window_demo.root_module.addCSourceFile(.{ .file = vptr.code, .flags = &.{"-std=c99"} });
    window_demo.root_module.addCSourceFile(.{ .file = vkb.code, .flags = &.{"-std=c99"} });
    // Installed as well as runnable, because `zig build window` cannot forward
    // arguments -- `b.args` was removed in Zig 0.17 -- and the capture mode
    // needs one.
    b.installArtifact(window_demo);
    const run_window_demo = b.addRunArtifact(window_demo);
    b.step("window", "Open a window and render the demo on the GPU").dependOn(&run_window_demo.step);

    // The accessibility bridge with no window, so its signals can be read off
    // the bus on a machine where the window demo's frame loop does not run.
    const a11y_probe = b.addExecutable(.{
        .name = "a11y_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/a11y_probe.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "zig-uikit-atspi", .module = atspi_mod },
            },
        }),
    });
    b.installArtifact(a11y_probe);
    const run_a11y_probe = b.addRunArtifact(a11y_probe);
    b.step("a11y-probe", "Drive the accessibility bridge with no window")
        .dependOn(&run_a11y_probe.step);

    const gpu_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gpu/gpu_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "vk", .module = c_mod },
            },
        }),
    });
    gpu_tests.root_module.linkSystemLibrary("vulkan", .{});
    const run_gpu_tests = b.addRunArtifact(gpu_tests);
    b.step("test-gpu", "Run the tests that need a Vulkan device").dependOn(&run_gpu_tests.step);

    // The keyboard translation, without a compositor. `xkbcommon` compiles a
    // keymap from layout names alone, so the scancode-to-character path is
    // testable on any machine with a keyboard layout installed -- which is a
    // much weaker requirement than a seat, a window and someone pressing keys.
    const input_tests = b.addTest(.{ .root_module = wl_mod });
    const run_input_tests = b.addRunArtifact(input_tests);
    b.step("test-input", "Run the keyboard tests, which need xkbcommon and a layout")
        .dependOn(&run_input_tests.step);

    const gpu_demo = b.addExecutable(.{
        .name = "gpu_demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gpu_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "gpu", .module = gpu_mod },
                .{ .name = "zig-uikit-text", .module = text_mod },
            },
        }),
    });
    const run_gpu_demo = b.addRunArtifact(gpu_demo);
    b.step("gpu-demo", "Render the demo on the GPU and diff it against the software reference")
        .dependOn(&run_gpu_demo.step);
}

/// Type-checks the macOS sources from a machine that has no macOS SDK.
///
/// **`zig build -Dtarget=aarch64-macos` does not do this**, which was found by
/// breaking a macOS source on purpose and watching the build not notice.
/// Linking a system library the host does not have fails during library
/// resolution, before semantic analysis runs, so the only errors that come
/// back are "unable to find freetype" -- and a genuine type error in
/// `window_demo_macos.zig` is invisible behind them. That had been treated as
/// a passing check in this repository for several commits.
///
/// `build-exe -fno-emit-bin` with the link inputs dropped does run semantic
/// analysis, and that is what this step is. It knows the macOS module graph by
/// hand, which is duplication -- and the kind that fails loudly rather than
/// quietly, because a module renamed on the other side makes this step error
/// instead of silently checking less.
fn addMacosCheck(b: *std.Build, text_c: *std.Build.Step.TranslateC) void {
    const check = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-fno-emit-bin",
        "-target",
        "aarch64-macos",
        "-mcpu",
        "baseline",
        "--dep",
        "zig-uikit",
        "--dep",
        "zig-uikit-metal",
        "--dep",
        "zig-uikit-macos",
        "--dep",
        "zig-uikit-text",
        "-Mroot=tools/window_demo_macos.zig",
        "-Mzig-uikit=src/root.zig",
        "--dep",
        "zig-uikit",
        "--dep",
        "objc",
        "-Mzig-uikit-metal=src/gpu/metal.zig",
        "--dep",
        "objc",
        "--dep",
        "zig-uikit",
        "-Mzig-uikit-macos=src/platform/macos.zig",
        "--dep",
        "c",
        "--dep",
        "zig-uikit",
        "-Mzig-uikit-text=src/text/text.zig",
        "-Mobjc=src/platform/objc.zig",
    });
    // The C surface is generated, so its path is not a string this file can
    // write down.
    check.addPrefixedFileArg("-Mc=", text_c.getOutput());
    check.expectExitCode(0);
    // Always run it.
    //
    // A `Run` step with no declared file inputs is cached on its argv, and
    // the argv does not change when a source does -- so the first version of
    // this step reported success without running, which is exactly the
    // failure it was added to stop. Declaring every macOS source as an input
    // would be a second list to keep in step with the first; running the
    // check every time it is asked for is what a check should do anyway.
    check.has_side_effects = true;
    b.step("check-macos", "Type-check the macOS sources without a macOS SDK").dependOn(&check.step);
}

/// Metal and AppKit, both reached through the Objective-C runtime: there is no
/// translate-c step, because Zig cannot read Objective-C headers, and no
/// shader compiler, because the Metal source is compiled at run time. Building
/// for macOS needs the SDK's frameworks and nothing else.
fn addMacos(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    mod: *std.Build.Module,
    text_mod: *std.Build.Module,
) void {
    const objc_mod = b.addModule("zig-uikit-objc", .{
        .root_source_file = b.path("src/platform/objc.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    objc_mod.linkSystemLibrary("objc", .{ .use_pkg_config = .no });
    objc_mod.linkFramework("Foundation", .{});

    const metal_mod = b.addModule("zig-uikit-metal", .{
        .root_source_file = b.path("src/gpu/metal.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zig-uikit", .module = mod },
            .{ .name = "objc", .module = objc_mod },
        },
    });
    metal_mod.linkFramework("Metal", .{});
    metal_mod.linkFramework("QuartzCore", .{});
    metal_mod.linkFramework("CoreGraphics", .{});

    // The window knows nothing about Metal beyond creating the layer it will
    // be drawn into, as the Wayland window knows nothing about Vulkan beyond
    // handing over a surface.
    const appkit_mod = b.addModule("zig-uikit-macos", .{
        .root_source_file = b.path("src/platform/macos.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "objc", .module = objc_mod },
            // For the key events, the document and the input-method model in
            // core, as the Wayland window imports it for `keys.zig`.
            .{ .name = "zig-uikit", .module = mod },
        },
    });
    appkit_mod.linkFramework("AppKit", .{});
    appkit_mod.linkFramework("QuartzCore", .{});
    appkit_mod.linkFramework("CoreGraphics", .{});

    const window_demo = b.addExecutable(.{
        .name = "window_demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/window_demo_macos.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "zig-uikit-metal", .module = metal_mod },
                .{ .name = "zig-uikit-macos", .module = appkit_mod },
                .{ .name = "zig-uikit-text", .module = text_mod },
            },
        }),
    });
    b.installArtifact(window_demo);
    const run_window_demo = b.addRunArtifact(window_demo);
    b.step("window", "Open a window and render the demo on the GPU").dependOn(&run_window_demo.step);

    // An accessibility client in another process, for `window_demo --ax`.
    // Links nothing of the toolkit: it sees only what any client sees.
    const ax_probe = b.addExecutable(.{
        .name = "ax_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/ax_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    ax_probe.root_module.linkFramework("ApplicationServices", .{});
    ax_probe.root_module.linkFramework("CoreFoundation", .{});
    b.installArtifact(ax_probe);

    const gpu_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gpu/metal_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "objc", .module = objc_mod },
            },
        }),
    });
    gpu_tests.root_module.linkFramework("Metal", .{});
    gpu_tests.root_module.linkFramework("QuartzCore", .{});
    gpu_tests.root_module.linkFramework("CoreGraphics", .{});
    const run_gpu_tests = b.addRunArtifact(gpu_tests);
    b.step("test-gpu", "Run the tests that need a Metal device").dependOn(&run_gpu_tests.step);

    const gpu_demo = b.addExecutable(.{
        .name = "gpu_demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gpu_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zig-uikit", .module = mod },
                .{ .name = "gpu", .module = metal_mod },
                .{ .name = "zig-uikit-text", .module = text_mod },
            },
        }),
    });
    const run_gpu_demo = b.addRunArtifact(gpu_demo);
    b.step("gpu-demo", "Render the demo on the GPU and diff it against the software reference")
        .dependOn(&run_gpu_demo.step);
}

/// The include directories `pkg-config` reports for a set of libraries.
///
/// `linkSystemLibrary` finds these for a compilation, but translate-c is a
/// separate step that needs them spelled out, and FreeType and HarfBuzz both
/// live in a subdirectory rather than on the default include path. Hardcoding
/// `/usr/include/freetype2` works on this machine and not on a BSD, a Nix
/// store or a Mac, so the question is asked rather than assumed -- and if
/// `pkg-config` is absent the usual Linux paths are tried anyway, because
/// failing the whole build over a missing helper would be worse than a clear
/// compile error about a missing header.
fn pkgIncludes(b: *std.Build, libs: []const []const u8) []const []const u8 {
    // Resolved to an absolute path first. `runAllowFail` does not search PATH
    // for argv[0] (`expand_arg0` defaults to `.no_expand`), so a bare
    // "pkg-config" always failed to spawn and the Linux fallback below was
    // what ran everywhere -- correct on Debian by coincidence, and the reason
    // Homebrew's headers were never found on a Mac.
    const pkg_config = b.findProgram(.{ .names = &.{ "pkg-config", "pkgconf" } }) orelse "pkg-config";
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(b.allocator, &.{ pkg_config, "--cflags-only-I" }) catch @panic("OOM");
    argv.appendSlice(b.allocator, libs) catch @panic("OOM");

    var out: std.ArrayList([]const u8) = .empty;
    var code: u8 = 0;
    if (b.runAllowFail(argv.items, &code, .ignore)) |stdout| {
        var it = std.mem.tokenizeAny(u8, stdout, " \n\r\t");
        while (it.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "-I")) {
                out.append(b.allocator, tok[2..]) catch @panic("OOM");
            }
        }
    } else |_| {
        out.appendSlice(b.allocator, &.{
            "/usr/include/freetype2",
            "/usr/include/harfbuzz",
        }) catch @panic("OOM");
    }
    return out.items;
}
