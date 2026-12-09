//! Keyboard focus: which node keys go to, where Tab moves it, what a click
//! does to it, and how a button is pressed with the pointer.
//!
//! In core and linking nothing, like `editing.zig`, and over the
//! accessibility tree rather than the layout tree. That is deliberate: what
//! can take focus is exactly what a screen reader is told is focusable, so
//! the two cannot disagree, and the layout elements that are not things --
//! the caret's three boxes, a row's gap -- are not candidates for either.
//! Focus order is the accessibility tree's order, which is the order the
//! builder registered things in, which is reading order.
//!
//! **The platforms disagree about two things, and they are options rather
//! than guesses.** On a Mac, Tab stops at buttons only when the user has
//! turned on keyboard navigation (System Settings, Keyboard), and a click on
//! a button presses it without taking focus from the text field; on Windows
//! and in GTK, Tab always stops at buttons and a click focuses what it
//! presses. A Mac user who clicks "OK" and then types expects the text to go
//! where it went before.

const std = @import("std");

const access = @import("access.zig");
const tree_mod = @import("tree.zig");
const keys = @import("keys.zig");

const NodeId = access.NodeId;
const no_node = access.no_node;
const LayoutTree = tree_mod.Tree;
const Index = tree_mod.Index;

pub const Options = struct {
    /// Whether Tab stops at a control you press -- a button, a check box.
    /// Always, except on a Mac without keyboard navigation turned on.
    ///
    /// It governs *pressed* controls only, which is not a simplification: the
    /// macOS setting this models is the one whose own wording is "text boxes
    /// and lists only", so a text field and a list row taking Tab with this
    /// off is what the platform does rather than what is convenient here.
    ///
    /// Named for controls and not for buttons since there are two of them.
    /// It is one System Settings switch on a Mac and AppKit applies it per
    /// control, so the two roles are treated alike here; **only the button
    /// half of that was watched on a Mac**, and a check box is assumed to
    /// follow it rather than measured doing so.
    tab_to_controls: bool = true,
    /// Whether a click on such a control focuses it as well as pressing it.
    /// Yes on Windows and in GTK; no on a Mac, where a user who clicks "OK"
    /// and then types expects the text to go where it went before. The same
    /// note about the check box applies.
    click_focuses_controls: bool = true,

    pub const mac: Options = .{ .tab_to_controls = false, .click_focuses_controls = false };
};

fn takesTab(at: *const access.Tree, id: NodeId, n: *const access.Node, opt: Options) bool {
    if (!n.state.focusable or n.state.disabled) return false;
    // The two questions in the order they are actually asked. This used to
    // return `true` for anything that is not pressed, *before* the group
    // rule, which was right while the only group was radio buttons -- they
    // are pressed as well as grouped. A list row is grouped and not pressed,
    // and under the old order every row of a nine-row list was its own Tab
    // stop; the group rule was unreachable for exactly the role the comment
    // in `access.isOneOfAGroup` said would need it.
    if (access.isPressable(n.role) and !opt.tab_to_controls) return false;
    // A run of radio buttons, or of list rows, is **one** stop and not one
    // each: Tab arrives at the current member and leaves the group, and the
    // arrows move inside it. Tabbing through five choices -- or twenty rows
    // -- to get past them is what this avoids, and every desktop platform
    // does it.
    return !access.isOneOfAGroup(n.role) or isGroupStop(at, id);
}

/// Which member of a group Tab stops at: the chosen one, or the first that
/// can take focus when none is chosen.
///
/// **A group is the nodes of one role under one accessibility parent.** The
/// alternative is an explicit grouping -- HTML's shared `name`, AT-SPI's
/// `member-of` relations -- and this tree already has a parent that means
/// the same thing, since a node's parent is its nearest registered ancestor
/// in layout and two radio buttons in one box share it. It does mean a
/// container that is not registered makes one group of everything under it,
/// which is why `radio.Group` registers itself.
fn isGroupStop(at: *const access.Tree, id: NodeId) bool {
    const parent = at.parent(id) orelse return true;
    const role = (at.get(id) orelse return false).role;
    var first: NodeId = no_node;
    for (at.children(parent)) |c| {
        const n = at.get(c) orelse continue;
        if (n.role != role or !n.state.focusable or n.state.disabled) continue;
        if (first == no_node) first = c;
        // The first current one wins, so two marked by mistake still give
        // exactly one Tab stop rather than none or two.
        if (access.isCurrentInGroup(n.*)) return c == id;
    }
    return first == id;
}

/// Where an arrow key moves focus from `from`: the next member of its group,
/// wrapping at either end, skipping any that cannot take focus.
///
/// Null when `from` is not in such a group, which is how a caller knows to
/// give the key to whatever is focused instead -- a text field moves its
/// caret with the same four keys, and asking this first is what keeps the
/// two from fighting.
///
/// What *moving* means is the caller's, as with `activates`: on every
/// desktop platform an arrow inside a radio group also chooses, and
/// `focus.zig` does not know what choosing is.
pub fn arrow(at: *const access.Tree, from: NodeId, backward: bool) ?NodeId {
    const n = at.get(from) orelse return null;
    if (!access.isOneOfAGroup(n.role)) return null;
    const parent = at.parent(from) orelse return null;

    var prev: NodeId = no_node;
    var first: NodeId = no_node;
    var last: NodeId = no_node;
    var take_next = false;
    var after: NodeId = no_node;
    for (at.children(parent)) |c| {
        const m = at.get(c) orelse continue;
        if (m.role != n.role or !m.state.focusable or m.state.disabled) continue;
        if (first == no_node) first = c;
        last = c;
        if (take_next and after == no_node) after = c;
        if (c == from) {
            take_next = true;
        } else if (!take_next) {
            prev = c;
        }
    }
    if (first == no_node) return null;
    if (backward) return if (prev != no_node) prev else last;
    return if (after != no_node) after else first;
}

/// Where Tab moves focus from `from` -- Shift+Tab with `backward` --
/// wrapping at either end. From `no_node`, the first (or last). Null when
/// nothing takes focus. `from` itself is the answer when it is the only
/// thing that does, which is a Tab that goes nowhere and says so.
///
/// **In registration order, which is node id order.** That is what this
/// repository has always said focus order is, and for a long time it was
/// only incidentally true: this walked the accessibility tree depth-first,
/// which gives the same sequence exactly as long as the tree's shape is the
/// layout's. A popup is the one thing that breaks that -- AT-SPI wants it
/// hung near the top of the tree, while on screen it is where its anchor is
/// -- and walking the tree moved its controls to the end of the Tab order,
/// which the demo's windowless check caught the moment it happened.
///
/// Registration order follows the build, which follows layout, which is
/// reading order. So the id is the order, and a node's place in the
/// accessibility tree is now free to be something else.
pub fn next(at: *const access.Tree, from: NodeId, backward: bool, opt: Options) ?NodeId {
    var first: ?NodeId = null;
    var last: ?NodeId = null;
    var before: ?NodeId = null;
    var found: ?NodeId = null;
    var passed = false;

    for (0..at.len()) |i| {
        const id: NodeId = @intCast(i);
        const n = at.get(id) orelse continue;
        const candidate = takesTab(at, id, n, opt);
        if (candidate) {
            if (first == null) first = id;
            last = id;
        }
        if (id == from) {
            passed = true;
            if (backward and before != null) found = before;
        } else if (candidate) {
            if (!passed) before = id;
            if (!backward and passed and found == null) found = id;
        }
    }
    if (found) |f| return f;
    // Wrapped: the first going forward, the last going back.
    return if (backward) last else first;
}

/// The node a press on layout element `el` lands on: the one it carries, or
/// the nearest registered ancestor's. A click on the field's text lands on
/// the field, because the text is not a node of its own.
pub fn nodeAt(at: *const access.Tree, layout: *const LayoutTree, el: Index) NodeId {
    var e = el;
    while (e != tree_mod.none) : (e = layout.parentOf(e)) {
        if (at.nodeFor(e)) |n| return n;
    }
    return access.Tree.root;
}

/// What a press on `node` does to focus: the node to focus, or null to leave
/// focus where it is. A press on something that cannot take focus -- a label,
/// the background -- leaves it alone, which is what every desktop platform
/// does and what a web page does not.
pub fn onPress(at: *const access.Tree, node: NodeId, opt: Options) ?NodeId {
    var id = node;
    while (true) {
        const n = at.get(id) orelse return null;
        if (n.state.focusable and !n.state.disabled) {
            if (access.isPressable(n.role) and !opt.click_focuses_controls) return null;
            return id;
        }
        id = at.parent(id) orelse return null;
    }
}

/// Whether a key activates the focused node: Space on a button or a check
/// box. Not Enter, which in a dialog means the default button wherever focus
/// is, and is the dialog's to decide.
///
/// What activation *means* is the caller's: a button fires, a check box
/// toggles. This answers only whether the key did it.
pub fn activates(at: *const access.Tree, focused: NodeId, ev: keys.KeyEvent) bool {
    const n = at.get(focused) orelse return false;
    if (!access.isPressable(n.role) or n.state.disabled) return false;
    return std.mem.eql(u8, ev.text(), " ") and !ev.mods.anyAccel();
}

/// The pressable control `node` is, or is inside. A press on a button's
/// caption is a press on the button, because the caption is not a node.
fn pressableOf(at: *const access.Tree, node: NodeId) ?NodeId {
    var id = node;
    while (true) {
        const n = at.get(id) orelse return null;
        if (access.isPressable(n.role)) return if (n.state.disabled) null else id;
        id = at.parent(id) orelse return null;
    }
}

/// What a press *chooses* there and then, rather than arming: the member of
/// a group at or above `node` that is not a pressable control. A list row is
/// the only one today.
///
/// The asymmetry with `Press` is the point, and it is not an inconsistency.
/// A radio button is a member of a group too, and it is pressable, so it
/// goes the other way -- armed on the press, chosen on a release over it,
/// which is how a user backs out of a click they have started. A row has
/// nothing to back out of, because in a list the selection *is* where the
/// keyboard is: `isGroupStop` puts the group's Tab stop on the selected row,
/// so a press that moved focus and left the selection behind would make Tab
/// out and back throw the clicked row away. Measured before this existed:
/// pressing the fourth row of a four-row list focused it, left the selection
/// on the first, and the list's one Tab stop stayed on the first.
///
/// Null for a row that is disabled, and for one in a list that has no notion
/// of a current item -- `selectable` is the same bit that decides whether an
/// arrow has anywhere to go, so a list a keyboard cannot pick from is a list
/// a pointer cannot pick from either.
///
/// It takes no `Options`: the Mac's `click_focuses_controls` is about a
/// *control* not taking focus from a click, and a row is not one. Clicking a
/// row of a Mac table selects it, as it does everywhere else.
pub fn choosesOnPress(at: *const access.Tree, node: NodeId) ?NodeId {
    var id = node;
    while (true) {
        const n = at.get(id) orelse return null;
        if (access.isOneOfAGroup(n.role) and !access.isPressable(n.role)) {
            if (n.state.disabled or !n.state.selectable) return null;
            return id;
        }
        id = at.parent(id) orelse return null;
    }
}

/// A button or a check box pressed with the pointer.
///
/// Armed on the press and activated on a release *over the same button*; a
/// release anywhere else cancels it. That is how a user backs out of a click
/// they have started, and a button that fired on the press would take that
/// away. While armed, `over` says whether the pointer is still on it, so the
/// button can look pressed only while letting go would press it.
pub const Press = struct {
    armed: NodeId = no_node,
    over: bool = false,

    /// Returns whether a button was armed.
    pub fn down(self: *Press, at: *const access.Tree, node: NodeId) bool {
        self.armed = pressableOf(at, node) orelse no_node;
        self.over = self.armed != no_node;
        return self.over;
    }

    pub fn moved(self: *Press, at: *const access.Tree, node: NodeId) void {
        if (self.armed == no_node) return;
        self.over = pressableOf(at, node) == self.armed;
    }

    /// The button activated, if the release was over the one that was armed.
    pub fn up(self: *Press, at: *const access.Tree, node: NodeId) ?NodeId {
        defer self.* = .{};
        if (self.armed == no_node) return null;
        // Removed while it was held: nothing to activate.
        if (at.get(self.armed) == null) return null;
        return if (pressableOf(at, node) == self.armed) self.armed else null;
    }
};

// ---------------------------------------------------------------------- tests

const testing = std.testing;

/// A window with a label, a text field holding a text element, a card with a
/// button, and a second field: two fields so that Tab without buttons still
/// has somewhere to go.
const Fixture = struct {
    lt: LayoutTree,
    at: access.Tree,
    label: NodeId,
    field: NodeId,
    field_text: Index,
    card: NodeId,
    button: NodeId,
    button_text: Index,
    field2: NodeId,

    fn init(self: *Fixture) !void {
        self.lt = try LayoutTree.init(testing.allocator);
        errdefer self.lt.deinit();
        self.at = try access.Tree.init(testing.allocator, "w");
        const r = self.lt.root();
        const label = try self.lt.appendChild(r, .{});
        const field = try self.lt.appendChild(r, .{});
        self.field_text = try self.lt.appendChild(field, .{});
        const card = try self.lt.appendChild(r, .{});
        const button = try self.lt.appendChild(card, .{});
        self.button_text = try self.lt.appendChild(button, .{});
        const field2 = try self.lt.appendChild(r, .{});
        const editable: access.State = .{ .focusable = true, .editable = true };
        self.label = try self.at.add(&self.lt, label, .{ .role = .static_text, .name = "Name" });
        self.field = try self.at.add(&self.lt, field, .{ .role = .text_field, .state = editable });
        self.card = try self.at.add(&self.lt, card, .{ .role = .group, .name = "card" });
        self.button = try self.at.add(&self.lt, button, .{ .role = .button, .name = "OK", .state = .{ .focusable = true } });
        self.field2 = try self.at.add(&self.lt, field2, .{ .role = .text_field, .state = editable });
    }

    fn deinit(self: *Fixture) void {
        self.at.deinit();
        self.lt.deinit();
    }
};

test "Tab goes through what takes focus in reading order, and wraps" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The button is inside a card, so reading order is depth first.
    try testing.expectEqual(@as(?NodeId, f.field), next(&f.at, no_node, false, .{}));
    try testing.expectEqual(@as(?NodeId, f.button), next(&f.at, f.field, false, .{}));
    try testing.expectEqual(@as(?NodeId, f.field2), next(&f.at, f.button, false, .{}));
    try testing.expectEqual(@as(?NodeId, f.field), next(&f.at, f.field2, false, .{}));
    // And back.
    try testing.expectEqual(@as(?NodeId, f.button), next(&f.at, f.field2, true, .{}));
    try testing.expectEqual(@as(?NodeId, f.field2), next(&f.at, f.field, true, .{}));
    try testing.expectEqual(@as(?NodeId, f.field2), next(&f.at, no_node, true, .{}));
}

test "a popup hung at the top keeps its place in the Tab order" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // A popup anchored to the card: in layout it is inside the card, and in
    // the accessibility tree it hangs off the root, which is what AT-SPI
    // wants and what `access.Info.parent` exists for.
    const pop_el = try f.lt.appendChild(f.lt.parentOf(f.button), .{});
    const pop = try f.at.add(&f.lt, pop_el, .{
        .role = .group,
        .name = "popup",
        .parent = access.Tree.root,
        .popup_for = f.card,
    });
    // Its contents are registered after it and find it the ordinary way --
    // the override moves one node, not a subtree.
    const inner_el = try f.lt.appendChild(pop_el, .{});
    const inner = try f.at.add(&f.lt, inner_el, .{
        .role = .button,
        .name = "Close",
        .state = .{ .focusable = true },
    });
    try testing.expectEqual(@as(?NodeId, access.Tree.root), f.at.parent(pop));
    try testing.expectEqual(@as(?NodeId, pop), f.at.parent(inner));
    try testing.expectEqual(@as(?NodeId, f.card), f.at.get(pop).?.popup_for);

    // And the Tab order is registration order, so the popup's button comes
    // after `field2` -- where it was registered -- and not wherever a walk
    // of the tree would now put it. Walking the tree would visit the root's
    // children in order and reach the popup last; it is last here too only
    // because it was registered last, which is the distinction this test is
    // for. The next one moves it.
    try testing.expectEqual(@as(?NodeId, inner), next(&f.at, f.field2, false, .{}));
    try testing.expectEqual(@as(?NodeId, f.field), next(&f.at, inner, false, .{}));
    try testing.expectEqual(@as(?NodeId, f.field2), next(&f.at, inner, true, .{}));
}

test "registration order is the Tab order, not the shape of the tree" {
    // The structure that tells the two orders apart, which is the one the
    // demo has. A popup is hung at the root early; its contents are
    // registered next; *then* more controls are registered inside the
    // sibling that came before it. A depth-first walk reaches that sibling's
    // controls first, because the sibling is the root's earlier child.
    // Registration order reaches the popup's first, because they were built
    // first. Only one of those is reading order, and it is the second.
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    var at = try access.Tree.init(testing.allocator, "w");
    defer at.deinit();

    const focusable: access.State = .{ .focusable = true };
    const side_el = try lt.appendChild(lt.root(), .{});
    const side = try at.add(&lt, side_el, .{ .role = .group, .name = "sidebar" });

    // Anchored inside the sidebar on screen, hung at the root in the tree.
    const pop_el = try lt.appendChild(side_el, .{});
    _ = try at.add(&lt, pop_el, .{ .role = .group, .name = "popup", .parent = access.Tree.root });
    const inner_el = try lt.appendChild(pop_el, .{});
    const inner = try at.add(&lt, inner_el, .{ .role = .button, .name = "in popup", .state = focusable });

    // Registered after the popup's contents, and *under the sidebar*, which
    // the root reaches before the popup.
    const below_el = try lt.appendChild(side_el, .{});
    const below = try at.add(&lt, below_el, .{ .role = .button, .name = "below", .state = focusable });

    try testing.expect(inner < below);
    try testing.expectEqual(@as(?NodeId, side), at.parent(below));
    try testing.expectEqual(@as(?NodeId, access.Tree.root), at.parent(at.nodeFor(pop_el).?));

    // Registration order: the popup's button, then the one below it. A walk
    // of the tree gives the opposite, and that is the bug this guards.
    try testing.expectEqual(@as(?NodeId, below), next(&at, inner, false, .{}));
    try testing.expectEqual(@as(?NodeId, inner), next(&at, below, false, .{}));
    try testing.expectEqual(@as(?NodeId, inner), next(&at, no_node, false, .{}));
    try testing.expectEqual(@as(?NodeId, below), next(&at, no_node, true, .{}));
    try testing.expectEqual(@as(?NodeId, inner), next(&at, below, true, .{}));

    // And the popup's subtree really did move: nothing of it is under the
    // sidebar, which is what makes the order above a claim about
    // registration and not about a tree that happens to agree.
    try testing.expectEqual(@as(usize, 1), countIn(&at, side));
}

/// How many nodes hang under `id`, for a test that cares that a subtree
/// moved rather than that a parent pointer changed.
fn countIn(at: *const access.Tree, id: NodeId) usize {
    var n: usize = 0;
    for (at.children(id)) |c| n += 1 + countIn(at, c);
    return n;
}

test "on a Mac without keyboard navigation, Tab skips the button" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(?NodeId, f.field2), next(&f.at, f.field, false, Options.mac));
    try testing.expectEqual(@as(?NodeId, f.field), next(&f.at, f.field2, true, Options.mac));
    // With one field left, Tab stays on it rather than reporting nothing.
    f.at.remove(f.field2);
    try testing.expectEqual(@as(?NodeId, f.field), next(&f.at, f.field, false, Options.mac));
    try testing.expectEqual(@as(?NodeId, f.field), next(&f.at, f.field, true, Options.mac));
}

test "a removed node is not a Tab stop, and Tab from it still finds one" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.at.remove(f.card);
    try testing.expectEqual(@as(?NodeId, f.field2), next(&f.at, f.field, false, .{}));
    // Focus was on the button when its card went away.
    try testing.expectEqual(@as(?NodeId, f.field), next(&f.at, f.button, false, .{}));
}

test "a press lands on the nearest node, and only a focusable one takes focus" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The field's text is not a node: the press is the field's.
    try testing.expectEqual(f.field, nodeAt(&f.at, &f.lt, f.field_text));
    try testing.expectEqual(@as(?NodeId, f.field), onPress(&f.at, f.field, .{}));
    // A label cannot take focus, and neither can anything above it.
    try testing.expectEqual(@as(?NodeId, null), onPress(&f.at, f.label, .{}));
    try testing.expectEqual(@as(?NodeId, null), onPress(&f.at, access.Tree.root, .{}));
    // A button does, except on a Mac.
    const b = nodeAt(&f.at, &f.lt, f.button_text);
    try testing.expectEqual(f.button, b);
    try testing.expectEqual(@as(?NodeId, f.button), onPress(&f.at, b, .{}));
    try testing.expectEqual(@as(?NodeId, null), onPress(&f.at, b, Options.mac));
}

test "a press chooses a row, and a radio button it arms instead" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // A list of two rows, the first one current, and a caption inside the
    // second that is not a node of its own -- what a pointer actually lands
    // on when it lands on a row.
    const list_el = try f.lt.appendChild(f.lt.root(), .{});
    const row0_el = try f.lt.appendChild(list_el, .{});
    const row1_el = try f.lt.appendChild(list_el, .{});
    const caption_el = try f.lt.appendChild(row1_el, .{});
    // A second row whose caption *is* a node: the file list's rows have
    // four, so a press inside a row often lands on a node of its own and
    // the walk up to the row is load-bearing.
    const row2_el = try f.lt.appendChild(list_el, .{});
    const size_el = try f.lt.appendChild(row2_el, .{});
    _ = try f.at.add(&f.lt, list_el, .{ .role = .list, .name = "Places" });
    const row0 = try f.at.add(&f.lt, row0_el, .{
        .role = .list_item,
        .name = "one",
        .state = .{ .focusable = true, .selectable = true, .selected = true },
    });
    const row1 = try f.at.add(&f.lt, row1_el, .{
        .role = .list_item,
        .name = "two",
        .state = .{ .focusable = true, .selectable = true },
    });

    const row2 = try f.at.add(&f.lt, row2_el, .{
        .role = .list_item,
        .name = "three",
        .state = .{ .focusable = true, .selectable = true },
    });
    const size = try f.at.add(&f.lt, size_el, .{ .role = .static_text, .name = "12 kB" });

    // A radio button is grouped *and* pressable, so it is armed, never
    // chosen on the press. This is the case the role pair exists for.
    const radio_el = try f.lt.appendChild(f.lt.root(), .{});
    // `selectable` on a radio button is not a state the radio widget ever
    // writes -- its bit is `checked`. It is here on purpose, so that what
    // keeps this press from choosing it is the *role* and not the state: with
    // `!isPressable` dropped from the rule, this is the node that catches it.
    const radio = try f.at.add(&f.lt, radio_el, .{
        .role = .radio_button,
        .name = "By name",
        .state = .{ .focusable = true, .checked = true, .selectable = true },
    });

    // The caption is not a node, so the press is the row's, and the row is
    // chosen by it.
    try testing.expectEqual(row1, nodeAt(&f.at, &f.lt, caption_el));
    try testing.expectEqual(@as(?NodeId, row1), choosesOnPress(&f.at, row1));
    try testing.expectEqual(@as(?NodeId, row0), choosesOnPress(&f.at, row0));

    // And armed by nothing: a row is not pressable, which is why choosing it
    // on the press is the only way a click on it does anything at all.
    var p: Press = .{};
    try testing.expect(!p.down(&f.at, row1));
    try testing.expectEqual(@as(?NodeId, null), p.up(&f.at, row1));

    // A press on a node inside a row chooses the row, not the node: the
    // size label is a `static_text`, which is neither grouped nor pressable.
    try testing.expectEqual(@as(?NodeId, row2), choosesOnPress(&f.at, size));

    // The radio button is armed, not chosen -- the whole asymmetry in one
    // line. Breaking `choosesOnPress` into "grouped" without "not pressable"
    // chooses it here and fires it twice: once now, once on the release.
    try testing.expectEqual(@as(?NodeId, null), choosesOnPress(&f.at, radio));

    // A button and a label are not chosen by a press. The button is armed
    // instead and fires on the release, which is the asymmetry the doc
    // comment argues for.
    try testing.expectEqual(@as(?NodeId, null), choosesOnPress(&f.at, f.button));
    try testing.expectEqual(@as(?NodeId, null), choosesOnPress(&f.at, f.label));
    try testing.expect(p.down(&f.at, f.button));

    // A row in a list with no current item is not chosen: `selectable` is the
    // same bit that keeps an arrow out, so a pointer stays out too.
    _ = f.at.setState(row1, .{ .focusable = true });
    try testing.expectEqual(@as(?NodeId, null), choosesOnPress(&f.at, row1));

    // Nor a disabled one.
    _ = f.at.setState(row0, .{ .focusable = true, .selectable = true, .selected = true, .disabled = true });
    try testing.expectEqual(@as(?NodeId, null), choosesOnPress(&f.at, row0));
}

test "a button fires on a release over it, and a release elsewhere backs out" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var p: Press = .{};
    try testing.expect(p.down(&f.at, f.button));
    try testing.expectEqual(@as(?NodeId, f.button), p.up(&f.at, f.button));

    try testing.expect(p.down(&f.at, f.button));
    p.moved(&f.at, f.field);
    try testing.expect(!p.over);
    // Back on it before letting go still counts.
    p.moved(&f.at, f.button);
    try testing.expect(p.over);
    p.moved(&f.at, f.label);
    try testing.expectEqual(@as(?NodeId, null), p.up(&f.at, f.label));

    // A press that did not start on a button arms nothing.
    try testing.expect(!p.down(&f.at, f.field));
    try testing.expectEqual(@as(?NodeId, null), p.up(&f.at, f.button));

    // The button removed while held.
    try testing.expect(p.down(&f.at, f.button));
    f.at.remove(f.card);
    try testing.expectEqual(@as(?NodeId, null), p.up(&f.at, f.button));
}

test "Space presses a focused button, and is only a space in a field" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const space = keys.KeyEvent.typed(" ");
    try testing.expect(activates(&f.at, f.button, space));
    try testing.expect(!activates(&f.at, f.field, space));
    try testing.expect(!activates(&f.at, f.button, keys.KeyEvent.named(.enter)));
    try testing.expect(!activates(&f.at, f.button, keys.KeyEvent.typed(" ").withMods(.{ .ctrl = true })));
}
