// The whole native C surface, in one translation unit on purpose.
//
// Vulkan's Wayland surface extension refers to `struct wl_display` and
// `struct wl_surface`, so the Wayland and Vulkan declarations have to come out
// of a single translate-c step. Two steps would produce two distinct Zig types
// for the same C type, and nothing would pass between the backend and the
// window.
//
// This does mean the Vulkan backend's module carries Wayland declarations it
// never calls when rendering offscreen. That costs nothing at link time, since
// Zig emits relocations only for symbols actually referenced, and it is simpler
// than keeping two parallel surface types in step.
#include <wayland-client.h>
// The pointer's image is the client's to supply, as a buffer on a surface of
// its own, and this library reads an Xcursor theme into such buffers. Every
// compositor accepts the result. Where `wp_cursor_shape_v1` is offered (sway,
// not Weston 14) the window names the shape instead and the compositor draws
// it.
#include <wayland-cursor.h>
#include "cursor-shape-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"
#include "text-input-unstable-v3-client-protocol.h"
// A scale that is not a whole number: the compositor says it in 120ths
// (fractional-scale), and the surface is drawn at that many pixels and told
// its size in surface units by a viewport.
#include "viewporter-client-protocol.h"
#include "fractional-scale-v1-client-protocol.h"
// For `tools/screencopy.zig`, which reads an output back from the compositor.
// Declarations only; their tables are compiled into the demo, not the window.
#include "ext-image-capture-source-v1-client-protocol.h"
#include "ext-image-copy-capture-v1-client-protocol.h"
// And `tools/virtual_input.zig`, a pointer and a keyboard for a compositor
// with no devices.
#include "wlr-virtual-pointer-unstable-v1-client-protocol.h"
#include "virtual-keyboard-unstable-v1-client-protocol.h"

// The keymap a compositor sends is a string in xkb's own text format, and
// turning a keycode into a character means compiling it. There is no way to
// do keyboard input on Wayland without this library: the protocol carries
// evdev scancodes and nothing else, so the client owns the entire translation
// from scancode to text. Only the window module links it -- the renderer
// never calls into it, so it costs the renderer nothing.
#include <xkbcommon/xkbcommon.h>

#define VK_USE_PLATFORM_WAYLAND_KHR
#include <vulkan/vulkan.h>
