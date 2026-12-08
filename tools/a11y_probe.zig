//! The accessibility bridge, driven with no window, so its signals can be
//! read off the bus.
//!
//! Until this existed the only way to make the bridge emit anything was
//! `window_demo --a11y-events`, which needs a compositor that delivers frame
//! callbacks: the script runs inside the frame loop. On a machine where that
//! does not happen the bridge could not be exercised at all, so a new signal
//! could only be claimed and not captured. `atspi.Bridge.init` takes two
//! trees and no window, which is what makes this twenty lines instead of a
//! second demo.
//!
//! It builds a small interface by hand -- a window with a text field and two
//! buttons -- registers it, and then changes the states a widget changes,
//! printing what it did. Run it under `dbus-monitor` to see the other side:
//!
//! ```sh
//! dbus-monitor --address "$(…a11y bus address…)" "interface='org.a11y.atspi.Event.Object'" &
//! zig build a11y-probe
//! ```
//!
//! `tools/a11y_capture.sh` does both and prints the capture, which is where
//! the table in the README comes from.
//!
//! `always_emit` is on, for the reason the option exists: this machine has no
//! screen reader, so the registry reports no listeners and a correct bridge
//! stays silent. The listener count is printed so that the override is
//! visible rather than hidden.

const std = @import("std");
const ui = @import("zig-uikit");
const atspi = @import("zig-uikit-atspi");

fn nowMs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;

    // `--hold [seconds]`: stay on the bus after the signals, so that a client
    // can *read* the tree rather than only watch it change. Everything above
    // this was written to be captured with `dbus-monitor`, which sees signals
    // and nothing else; a relation, a role or a name is only visible to
    // something that asks. `tools/a11y_oracle.py` is what asks.
    var hold_ms: i64 = 0;
    {
        var args = std.process.Args.Iterator.init(init.args);
        _ = args.next();
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "--hold")) {
                hold_ms = 30_000;
                if (args.next()) |n| hold_ms = 1000 * (std.fmt.parseInt(i64, n, 10) catch 30);
            }
        }
    }

    var t = try ui.Tree.init(gpa);
    defer t.deinit();
    var at = try ui.access.Tree.init(gpa, "zig-uikit a11y probe");
    defer at.deinit();

    // A row with a field and two buttons in it. No fonts: nothing here is
    // drawn, and a node's name is a string rather than a shaped run.
    const row = try t.appendChild(t.root(), .{ .axis = .row, .gap = 8 });
    const field_el = try t.appendChild(row, .{ .width = .{ .fixed = 200 }, .height = .{ .fixed = 24 } });
    const field = try at.add(&t, field_el, .{
        .role = .text_field,
        .name = "Gõ được thật",
        .state = .{ .focusable = true, .editable = true },
    });

    var ok: ui.Button = try .init(&t, &at, row, null, "Đồng ý", .{}, .{ .flex_shrink = 0 });
    var later: ui.Button = .{
        .box = row,
        .label = row,
        .node = ui.access.no_node,
        .look = .{},
        .state = .{ .disabled = true },
    };
    try later.attach(&t, &at, row, null, "Để sau", .{ .flex_shrink = 0 });

    var agree: ui.CheckBox = try .init(&t, &at, row, null, "Tôi đồng ý", false, .{}, .{});

    var sort_items: [3]ui.radio.Radio = .{ .{}, .{}, .{} };
    var sort: ui.RadioGroup = try .init(
        &t,
        &at,
        row,
        null,
        "Sắp xếp",
        &sort_items,
        &.{ "theo tên", "theo cỡ", "theo ngày" },
        0,
        .{},
        .{},
    );

    // A scrolled box with more in it than fits, and a bar beside it. The
    // only widget here with a *value*: everything above is a name and some
    // bits. The box is 100 units tall and holds 400, so the bar's maximum
    // value is 300 and its current one is wherever the box is scrolled to.
    //
    // Two bars, on purpose: they have the same role and the same name, and
    // the *only* thing that can tell them apart is the orientation state.
    // See the README chapter on it.
    const pane = try t.appendChild(t.root(), .{ .axis = .col });
    // AT-SPI's shape for a scrolled view: a pane holding the box and the bars.
    _ = try at.add(&t, pane, .{ .role = .scroll_pane });
    const list_row = try t.appendChild(pane, .{ .axis = .row, .align_items = .stretch });
    // Eight items in a box that shows two, which is the case that matters:
    // six of them are scrolled out of sight, and whether a client is told
    // that is the question the README's chapter on `showing` is about.
    //
    // The rows are wider than the box as well as taller, so there is a
    // horizontal range to read too; `ValueSource.scroll_x` was written and
    // never once constructed before that.
    var row_store: [8][16]u8 = undefined;
    var row_names: [8][]const u8 = undefined;
    for (0..8) |i| row_names[i] = try std.fmt.bufPrint(&row_store[i], "Hàng {d}", .{i + 1});
    var rows: [8]ui.list.Item = @splat(.{});
    // `.one`, so there is a `selected` bit to move: this is the only list in
    // either tool that a selection can be driven through, and the capture of
    // that is below.
    var places: ui.List = try .init(&t, &at, list_row, "Danh sách", &rows, &row_names, .{ .one = 0 }, .{
        .row_width = .{ .fixed = 320 },
        .row_height = 50,
        // No inset, no gap and no radius: this list is here to be read off
        // the bus, and 8 x 50 in a box of 100 is what makes the bar's
        // maximum exactly 300.
        .spacing = 0,
        .padding = 0,
        .gap = 0,
        .corner_radius = 0,
    }, .{
        .width = .{ .fixed = 200 },
        .height = .{ .fixed = 100 },
    });
    const list = places.box;
    var bar: ui.ScrollBar = try .init(&t, &at, list_row, list, .vertical, "Danh sách", .{}, .{});
    var hbar: ui.ScrollBar = try .init(&t, &at, pane, list, .horizontal, "Danh sách", .{}, .{});

    t.layout(.{ .w = 400, .h = 200 });
    _ = t.flush();

    const bridge = atspi.Bridge.init(gpa, &at, &t, .{
        .app_name = "zig-uikit a11y probe",
        .always_emit = true,
    }) catch |e| {
        std.debug.print("no accessibility bus: {t}\n", .{e});
        std.debug.print("This needs one running; `busctl --user list | grep a11y` says whether there is.\n", .{});
        return e;
    };
    defer bridge.deinit();

    std.debug.print(
        "bridge on {s}, {d} registered listeners (emitting anyway)\n",
        .{ bridge.busName(), bridge.listeners() },
    );

    // Focus, so there is a `focused` signal in the capture beside the new
    // ones: the state change that already worked, for comparison.
    at.setFocus(ok.node);
    bridge.focusChanged(ok.node);
    std.debug.print("focused the button\n", .{});

    // The one this exists for. Each of these is a `setState` through the
    // widget, and each gives back the state the node had, which is what the
    // bridge turns into signals.
    bridge.stateChanged(later.node, later.setDisabled(&t, &at, false));
    std.debug.print("enabled \"Để sau\"\n", .{});

    bridge.stateChanged(ok.node, ok.setDisabled(&t, &at, true));
    std.debug.print("disabled \"Đồng ý\", tree focus now {s}\n", .{
        if (at.focus == ui.access.no_node) "nothing" else "something",
    });

    // Already disabled: the state it had equals the state it has, the
    // difference is empty, and a correct bridge sends nothing. The gap in the
    // capture is what proves it.
    bridge.stateChanged(ok.node, ok.setDisabled(&t, &at, true));
    std.debug.print("disabled it again: nothing moved\n", .{});

    // The field becoming read-only, so the capture covers a second toolkit
    // bit and not only `disabled`.
    bridge.stateChanged(field, at.setState(field, .{ .focusable = true, .editable = false }));
    std.debug.print("made the field read-only\n", .{});

    // The third widget's one bit, both ways. `checked` is the state AT-SPI
    // names, and `checkable` is reported once and never moves, so a toggle
    // is exactly one signal.
    bridge.stateChanged(agree.node, agree.toggle(&t, &at));
    std.debug.print("checked \"Tôi đồng ý\"\n", .{});
    bridge.stateChanged(agree.node, agree.toggle(&t, &at));
    std.debug.print("unchecked it\n", .{});

    // Disabled with the value kept: a screen reader still has to be able to
    // say "checked", so only the two enabled states move.
    bridge.stateChanged(agree.node, agree.setChecked(&t, &at, true));
    bridge.stateChanged(agree.node, agree.setDisabled(&t, &at, true));
    std.debug.print("checked it, then disabled it\n", .{});
    // And a toggle on a disabled one changes nothing and sends nothing.
    bridge.stateChanged(agree.node, agree.toggle(&t, &at));
    std.debug.print("toggled the disabled one: nothing moved\n", .{});

    // What the demo's popover does, which is the case neither widget alone
    // is: one control's value changing *another* control's state, so one
    // press is signals on two nodes. Both are put back the right way up
    // first, so that each toggle below moves both of them and the capture
    // shows the pair in each direction rather than one of them being
    // already where it was going.
    bridge.stateChanged(agree.node, agree.setDisabled(&t, &at, false));
    bridge.stateChanged(ok.node, ok.setDisabled(&t, &at, false));
    std.debug.print("both enabled again\n", .{});

    bridge.stateChanged(agree.node, agree.toggle(&t, &at));
    bridge.stateChanged(ok.node, ok.setDisabled(&t, &at, !agree.checked));
    std.debug.print("unchecked \"T\u{00f4}i \u{0111}\u{1ed3}ng \u{00fd}\", which disables \"\u{0110}\u{1ed3}ng \u{00fd}\"\n", .{});

    bridge.stateChanged(agree.node, agree.toggle(&t, &at));
    bridge.stateChanged(ok.node, ok.setDisabled(&t, &at, !agree.checked));
    std.debug.print("checked it again, which enables the button\n", .{});

    // The radio group. One choice is two nodes moving in opposite
    // directions, which is the shape neither the button nor the check box
    // has: `checked` goes off one and on the other, and nothing else moves.
    for (sort.choose(&t, &at, 2)) |m| bridge.stateChanged(m.node, m.state);
    std.debug.print("chose \"theo ngày\"\n", .{});
    // Choosing it again moves nothing, so the capture has a gap where a
    // second pair would be.
    for (sort.choose(&t, &at, 2)) |m| bridge.stateChanged(m.node, m.state);
    std.debug.print("chose it again: nothing moved\n", .{});
    for (sort.choose(&t, &at, 0)) |m| bridge.stateChanged(m.node, m.state);
    std.debug.print("chose \"theo tên\"\n", .{});

    // A list you pick from. The shape is the radio group's -- two nodes
    // moving in opposite directions -- but the state is `selected` and not
    // `checked`, and it is the only bit a list contributes to the bus.
    for (places.select(&t, &at, 3)) |m| bridge.stateChanged(m.node, m.state);
    std.debug.print("selected \"Hàng 4\"\n", .{});
    for (places.select(&t, &at, 3)) |m| bridge.stateChanged(m.node, m.state);
    std.debug.print("selected it again: nothing moved\n", .{});
    // And off, which a list allows and a radio group does not: `null` is a
    // list you pick from that nothing is picked from. One node moves.
    for (places.select(&t, &at, null)) |m| bridge.stateChanged(m.node, m.state);
    std.debug.print("selected nothing\n", .{});

    // The value interface, which is the first thing here a client has to
    // *ask* for rather than be told. `--hold` plus `tools/a11y_oracle.py` is
    // what asks; the signal below is sent for the sake of the clients that
    // want it, and the README is blunt about Orca throwing it away.
    {
        const v = at.valueOf(bar.node, &t).?;
        std.debug.print(
            "scroll bar: {d} of 0..{d}, step {d}\n",
            .{ v.current, v.max, v.increment },
        );
        const was = v.current;
        _ = try t.scrollBy(list, 0, 120);
        _ = try bar.refresh(&t);
        bridge.valueChanged(bar.node, was);
        std.debug.print(
            "scrolled the list to {d}\n",
            .{at.valueOf(bar.node, &t).?.current},
        );
        // And a scroll that moves nothing sends nothing, as with a state
        // that did not change: the gap in the capture is the assertion.
        const held = at.valueOf(bar.node, &t).?.current;
        _ = try t.scrollBy(list, 0, 10_000);
        _ = try t.scrollBy(list, 0, -10_000);
        _ = try t.scrollBy(list, 0, @floatCast(held));
        bridge.valueChanged(bar.node, at.valueOf(bar.node, &t).?.current);
        std.debug.print("put it back: nothing moved\n", .{});
    }

    // The other axis, which is the same node type reading the other field of
    // the same element. The two bars answer different numbers from one
    // scroll position, which is the assertion: a copy anywhere would have
    // let them agree wrongly.
    {
        const h = at.valueOf(hbar.node, &t).?;
        std.debug.print(
            "horizontal bar: {d} of 0..{d}\n",
            .{ h.current, h.max },
        );
        const was = h.current;
        _ = try t.scrollBy(list, 60, 0);
        _ = try hbar.refresh(&t);
        bridge.valueChanged(hbar.node, was);
        std.debug.print(
            "scrolled sideways to {d}; the vertical bar still says {d}\n",
            .{ at.valueOf(hbar.node, &t).?.current, at.valueOf(bar.node, &t).?.current },
        );
    }

    bridge.pump();
    std.debug.print("{d} signals emitted\n", .{bridge.events_emitted});

    if (hold_ms > 0) {
        // Answering, not emitting: every reply below is a query from a
        // client, and `calls_served` counting up is the proof that something
        // read the tree.
        std.debug.print("holding {d}ms for clients\n", .{hold_ms});
        const until = nowMs() + hold_ms;
        while (nowMs() < until) bridge.pumpFor(50);
        std.debug.print("{d} calls served\n", .{bridge.calls_served});
    }
}
