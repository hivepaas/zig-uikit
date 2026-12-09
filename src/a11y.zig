//! What a widget tells assistive technology about itself.
//!
//! This is `docs/text-and-accessibility.md` §4 and §5 in core, linking
//! nothing: no DBus, no AT-SPI, no UI Automation. The adapter that speaks a
//! protocol lives in `src/platform/`, and everything it has to get right about
//! *meaning* -- roles, states, and above all offsets -- is decided and tested
//! here, where the tests need no screen reader running.
//!
//! **The finding spike C exists to record, and it is a trap rather than a
//! difficulty:**
//!
//!     AT-SPI text offsets are in CHARACTERS.
//!     zwp_text_input_v3 offsets are in BYTES.
//!
//! The same text field speaks bytes to the input method and characters to the
//! screen reader. `Document` is byte-indexed throughout, deliberately, because
//! that is what the input method needs -- so every offset crossing into
//! accessibility has to be converted. Getting it backwards does not crash and
//! is invisible in ASCII: the screen reader simply reads the wrong characters.
//!
//! `tiếng việt` is 14 bytes and 10 characters, which is why that string is in
//! the tests. Spike C verified the conversion live against Orca, and the
//! numbers it captured are asserted below rather than described.
//!
//! The role and state numbers are from
//! `/usr/include/at-spi-2.0/atspi/atspi-constants.h`, not from memory. They
//! are not obvious -- `entry` is 79 and `frame` is 23 -- and a wrong one is a
//! widget a screen reader describes as the wrong kind of thing.

const std = @import("std");

const access = @import("access.zig");
const document = @import("document.zig");
const offsets = @import("offsets.zig");
const geometry = @import("geometry.zig");

const Document = document.Document;
const Edit = document.Edit;
const Rect = geometry.Rect;

/// What kind of thing a widget is.
///
/// The values are AT-SPI's. A second adapter maps this enum onto its own
/// vocabulary -- UI Automation calls an entry an `Edit` control type -- which
/// is the reason this is an enum with a conversion rather than a bare number.
/// Only the roles something in this toolkit can currently be are listed;
/// AT-SPI has 132.
pub const Role = enum(u32) {
    unknown = 67,
    /// Space with no meaning. What most of a laid-out tree is, and what should
    /// therefore never reach a screen reader.
    filler = 20,
    frame = 23,
    label = 29,
    list = 31,
    list_item = 32,
    panel = 39,
    /// A choice that can be checked or unchecked, with an indicator of its
    /// own. `State.checked` is the state; `checkable` says it has one.
    check_box = 7,
    button = 43,
    /// One choice of several. AT-SPI has no role for the *group*: a group is
    /// a `panel` of these, tied by `member-of` relations. 44 and the name
    /// below were read off the library, not recalled -- `Atspi.Role` answers
    /// 44 and `Atspi.role_get_name` answers "radio button".
    radio_button = 44,
    /// 48 and "scroll bar" read off the library, like the rest:
    /// `Atspi.Role.SCROLL_BAR` answers 48 and `Atspi.role_get_name` answers
    /// "scroll bar". Only worth sending with the `Value` interface behind
    /// it -- see `access.Role.scroll_bar`.
    scroll_bar = 48,
    /// A scrolled view. 49, read off the library with the rest.
    scroll_pane = 49,
    separator = 50,
    /// A multi-line text view. A single-line field is `entry`.
    text = 61,
    window = 69,
    application = 75,
    entry = 79,
    section = 85,
    /// Text that is not a label for anything else.
    static = 116,

    /// What `Accessible.GetRoleName` answers: AT-SPI's own lowercase spelling,
    /// the enum name with its underscores turned into spaces.
    ///
    /// Read out of the libraries rather than from memory. `button` was
    /// "push button" here until this was checked: on this machine both
    /// `Atk.role_get_name(PUSH_BUTTON)` and `Atspi.role_get_name` answer
    /// `"button"`, and the two tables are independent. Six other entries in
    /// this switch match them exactly, so the one that did not was the one
    /// that was wrong. The role *number* is unchanged (43) and is what a
    /// client switches on; `GetRoleName` is answered by the application, so
    /// matching what GTK answers is the whole of its job.
    pub fn atspiName(self: Role) [:0]const u8 {
        return switch (self) {
            .unknown => "unknown",
            .filler => "filler",
            .frame => "frame",
            .label => "label",
            .list => "list",
            .list_item => "list item",
            .panel => "panel",
            .button => "button",
            .check_box => "check box",
            .radio_button => "radio button",
            .scroll_bar => "scroll bar",
            .scroll_pane => "scroll pane",
            .separator => "separator",
            .text => "text",
            .window => "window",
            .application => "application",
            .entry => "entry",
            .section => "section",
            .static => "static",
        };
    }
};

/// A bit position in AT-SPI's state set.
///
/// The numbers are the header's enum ordinals, counted from
/// `ATSPI_STATE_INVALID = 0`. Counting rather than trusting: the derivation
/// reproduces every value that was already here -- `editable` 7, `enabled` 8,
/// `focusable` 11, `single_line` 26, `read_only` 43 -- which is what makes
/// `checked` 4 and `checkable` 41 believable from the same source.
pub const State = enum(u6) {
    active = 1,
    checked = 4,
    editable = 7,
    enabled = 8,
    focusable = 11,
    focused = 12,
    /// 14, and `vertical` at 29: read off `Atspi.StateType`, and both names
    /// appear verbatim in `libatspi.so.0`.
    ///
    /// Which way a bar runs is a *state* and not a role: AT-SPI has one
    /// `scroll bar` role and these two bits beside it. A bar that sends
    /// neither is a bar a client cannot tell from the other one on screen,
    /// and the cost is exact rather than theoretical -- Orca's spoken role
    /// name for anything with a value is a dispatch on these two
    /// (`ax_utilities_role.py:_get_value_role_name`), so with neither it
    /// says "scroll bar" twice instead of "horizontal scroll bar" and
    /// "vertical scroll bar".
    horizontal = 14,
    multi_line = 17,
    selectable = 22,
    /// 23, beside `selectable` at 22, both read off the library.
    ///
    /// AT-SPI announces a selection by its **absence**: Orca says "not
    /// selected" for a `list item` that is selectable and is not selected,
    /// and says nothing at all for the one that is
    /// (`speech_generator.py:_generate_state_unselected`). So the bit that
    /// has to be right is `selectable`, on exactly the items that live in a
    /// selection -- see `access.State.selectable`.
    selected = 23,
    sensitive = 24,
    showing = 25,
    single_line = 26,
    /// 29. See `horizontal`.
    vertical = 29,
    visible = 30,
    checkable = 41,
    read_only = 43,

    /// The `detail` string an `object:state-changed` signal carries.
    ///
    /// Read out of `libatspi.so.0` rather than from memory: all five appear
    /// in it verbatim, and a state of more than one word is hyphenated there
    /// (`multi-line`, `single-line`) and not underscored, which is the thing
    /// that would have been guessed wrong. None of these five has two words.
    ///
    /// Only the states this toolkit announces have a name here. The rest are
    /// reported inside a `StateSet` and never as a change, so asking for one
    /// is a bug caught here rather than a wrong string on the wire.
    pub fn changeName(self: State) [:0]const u8 {
        return switch (self) {
            .checked => "checked",
            .selected => "selected",
            .editable => "editable",
            .enabled => "enabled",
            .focusable => "focusable",
            .focused => "focused",
            .sensitive => "sensitive",
            // Sent by `Bridge.sceneBuilt`, from the scene, not by
            // `stateChangesBetween`: no bit of `access.State` moves it.
            .showing => "showing",
            else => unreachable,
        };
    }
};

/// One `object:state-changed` signal: which state, and whether it is now on.
///
/// On the wire the state's name is the signal's `detail` string and `on` is
/// `detail1`, which is how `focusChanged` has always sent `focused`.
pub const StateChange = struct {
    state: State,
    on: bool,
};

/// The states this toolkit will announce a change to. Every one has a
/// `changeName`; a state outside this list is reported inside a `StateSet`
/// and never as a change, because nothing here can move it.
pub const announced = [_]State{ .checked, .editable, .enabled, .focusable, .focused, .selected, .sensitive };

/// The signals that take a listener from the state set `statesOf` described
/// **before** a change to the one it describes **after** it.
///
/// Computed from the two sets and not from `access.State`'s bits, which is
/// the whole point. `statesOf` reports states this layer has no bit for --
/// `focusable` for any node whose role is `button`, whatever its own flag
/// says -- so a signal list built from the bits announced `focusable` going
/// off for a button that a fresh `statesOf` still reports as focusable. A
/// screen reader that applied that would hold a state set this toolkit would
/// never describe. Taking the difference of the two sets cannot drift from
/// `statesOf`, because it is made of nothing else.
pub fn stateChangesBetween(
    before: StateSet,
    after: StateSet,
    out: *[announced.len]StateChange,
) []StateChange {
    var n: usize = 0;
    for (announced) |st| {
        if (before.has(st) == after.has(st)) continue;
        out[n] = .{ .state = st, .on = after.has(st) };
        n += 1;
    }
    return out[0..n];
}

/// `statesOf` for a node as it was before its `State` was replaced: what a
/// listener was last told. `access.Tree.setState` returns the old `State` for
/// exactly this.
pub fn statesWere(node: *const access.Node, was: access.State, focused: bool) StateSet {
    var copy = node.*;
    copy.state = was;
    return statesOf(&copy, focused);
}

/// AT-SPI sends the state set as two 32-bit words, low first. Kept as one u64
/// here because that is what it is.
pub const StateSet = struct {
    bits: u64 = 0,

    pub fn of(list: []const State) StateSet {
        var s: StateSet = .{};
        for (list) |st| s = s.with(st);
        return s;
    }

    pub fn with(self: StateSet, st: State) StateSet {
        return .{ .bits = self.bits | (@as(u64, 1) << @backingInt(st)) };
    }

    pub fn without(self: StateSet, st: State) StateSet {
        return .{ .bits = self.bits & ~(@as(u64, 1) << @backingInt(st)) };
    }

    pub fn set(self: StateSet, st: State, on: bool) StateSet {
        return if (on) self.with(st) else self.without(st);
    }

    pub fn has(self: StateSet, st: State) bool {
        return self.bits & (@as(u64, 1) << @backingInt(st)) != 0;
    }

    pub fn low(self: StateSet) u32 {
        return @truncate(self.bits);
    }

    pub fn high(self: StateSet) u32 {
        return @truncate(self.bits >> 32);
    }
};

/// What `access.Role` means to AT-SPI.
///
/// The internal tree's roles are deliberately few, because the platforms each
/// have dozens and they do not line up; this is the Linux half of that
/// mapping and the only place in this project that knows AT-SPI's numbers.
///
/// `window` becomes `frame` and not `window`: AT-SPI's `window` is a top-level
/// with no title bar or border, which is a popup, and `frame` is the ordinary
/// application window.
pub fn roleOf(r: access.Role) Role {
    return switch (r) {
        .window => .frame,
        .group => .panel,
        .static_text => .label,
        .text_field => .entry,
        .button => .button,
        .check_box => .check_box,
        .radio_button => .radio_button,
        .scroll_bar => .scroll_bar,
        .scroll_pane => .scroll_pane,
        // 31 and 32, which were in this table from the start and had no
        // sender until now. `list_box` is 98 and is *not* what this is: see
        // the README on what Orca does differently with each.
        .list => .list,
        .list_item => .list_item,
    };
}

/// AT-SPI relation types, numbered as the library numbers them.
///
/// `atspi-constants.h` declares `AtspiRelationType` with no explicit values,
/// so the numbers are positions in that list: `NULL` is 0 and `MEMBER_OF` is
/// the sixth entry. Checked against the library rather than counted by hand
/// --- `Atspi.RelationType.MEMBER_OF` answers 5 --- for the same reason the
/// role numbers were.
///
/// Only what is sent is listed. The list is 25 long.
pub const Relation = enum(u32) {
    /// "Object has a grouping relationship (e.g. 'same group as') to one or
    /// more other objects", which is what ties a run of radio buttons into
    /// one choice.
    ///
    /// **The targets include the object itself**, which the header's wording
    /// ("one or more *other* objects") does not say and the clients require.
    /// Orca names this relation as the one exception to its rule against
    /// self-reference, in `ax_utilities_relation.py`:
    ///
    /// ```python
    /// # We want to avoid self-referential relationships.
    /// type_includes_object = [Atspi.RelationType.MEMBER_OF]
    /// ```
    ///
    /// It is not a matter of taste. Orca answers "which of the set is this"
    /// with `members.index(obj)`, so a set that leaves the object out is a
    /// set the object is not in, and it says nothing at all rather than
    /// "2 of 3". That is measured in the README, by sending it both ways.
    member_of = 5,

    /// "Object is labelled by one or more target objects." Read off
    /// `Atspi.RelationType`, where `label_for` is 1 and this is 2.
    labelled_by = 2,

    /// "Object is a popup for another object", read off
    /// `Atspi.RelationType` at 15.
    ///
    /// Orca reads it in exactly one place -- `scripts/toolkits/gtk/
    /// script.py:_on_showing_changed`, to announce a popup the moment it is
    /// shown -- and that is a *GTK* script, which a toolkit answering to its
    /// own name does not get. So this changes nothing Orca says here. It is
    /// sent on the same grounds as `member_of`: a client should be told,
    /// not left to be right by agreement. What changes what Orca says is
    /// the popup's place in the tree, which is a separate thing and is
    /// measured in the README.
    popup_for = 15,
};

/// What `access.State` means to AT-SPI, plus the states every live node has.
///
/// `enabled` and `sensitive` are separate bits that AT-SPI expects to move
/// together for an ordinary widget, and `showing` and `visible` likewise --
/// which is why they are set here rather than asked of each caller, who would
/// have to know that to get a widget a screen reader will read at all.
pub fn statesOf(node: *const access.Node, focused: bool) StateSet {
    var s = StateSet.of(&.{ .showing, .visible });
    if (!node.state.disabled) s = s.with(.enabled).with(.sensitive);
    if (node.state.focusable) s = s.with(.focusable);
    if (node.state.editable) s = s.with(.editable);
    if (node.role == .text_field) s = s.with(.single_line);
    if (access.isPressable(node.role)) s = s.with(.focusable);
    // `checked` is reported only for a role that has an indicator, so a
    // stray bit on a label cannot reach the bus; `checkable` says the
    // indicator exists at all, which is what a screen reader needs to say
    // "check box, not checked" rather than nothing.
    if (node.role == .check_box or node.role == .radio_button) {
        s = s.with(.checkable).set(.checked, node.state.checked);
    }
    // The same discipline as `checked` above: reported only where the
    // question exists, so a stray bit cannot reach the bus, and only for the
    // role that can be in a selection.
    if (node.role == .list_item and node.state.selectable) {
        s = s.with(.selectable).set(.selected, node.state.selected);
    }
    // Which way the bar runs, derived from where it reads its value and not
    // from a field of its own. A bar reading `scroll_y` is vertical by
    // construction; a second place saying so could disagree with the first,
    // which is the bug `src/scroll_bar.zig` is written around twice over.
    //
    // Gated on the role for the same reason `checked` is: AT-SPI names
    // scroll bars, sliders, separators and vertically-flowing text as the
    // things this state is about, and this toolkit has exactly one of them.
    if (node.role == .scroll_bar) if (node.value) |v| switch (v) {
        .scroll_y => s = s.with(.vertical),
        .scroll_x => s = s.with(.horizontal),
    };
    return s.set(.focused, focused);
}

/// Whether a node is `showing`, given whether any of its element is on
/// screen (`Scene.onScreen`).
///
/// Told truthfully, except for a list's rows. Orca counts a set's members
/// by `showing` unless they are in a list box or a combo box, so a list
/// that said which of its rows are scrolled out of sight would be read as
/// "1 of 2" and the rest with no position at all -- see "A lie the client
/// requires" in the README. A row keeps `showing` wherever it is; what is
/// *in* a row, and everything else, says where it is.
pub fn showing(node: *const access.Node, on_screen: bool) bool {
    return on_screen or node.role == .list_item;
}

// ----------------------------------------------------------------- text, in
// ----------------------------------------------------------------- characters
//
// Every function below takes or returns CHARACTERS. That is the discipline
// spike C concluded is the only thing that makes this survivable: exactly two
// places convert, and no offset changes units anywhere else.

/// `Text.CharacterCount`.
pub fn characterCount(s: []const u8) usize {
    return offsets.byteToChar(s, s.len);
}

/// `Text.GetText(start, end)`, with both offsets in characters, clamped.
///
/// Returns a slice of `s`, so nothing is copied and the caller owns no memory.
pub fn getText(s: []const u8, start: usize, end: usize) []const u8 {
    const n = characterCount(s);
    const a = @min(start, n);
    const b = @min(@max(end, a), n);
    return s[offsets.charToByte(s, a)..offsets.charToByte(s, b)];
}

/// `Text.CaretOffset`, in characters.
pub fn caretOffset(doc: *const Document) usize {
    return offsets.byteToChar(doc.text(), doc.focus);
}

/// `Text.GetSelection`, in characters.
pub fn selection(doc: *const Document) struct { start: usize, end: usize } {
    const sel = doc.selection();
    const s = doc.text();
    return .{
        .start = offsets.byteToChar(s, sel.start),
        .end = offsets.byteToChar(s, sel.end),
    };
}

/// One `object:text-changed` signal.
pub const TextChange = struct {
    pub const Kind = enum { insert, delete };

    kind: Kind,
    /// `detail1`. **Characters.**
    offset: usize,
    /// `detail2`. **Characters.**
    length: usize,
    /// The `any_data` variant: the text inserted or removed. Borrowed from
    /// whichever string it came out of.
    text: []const u8,
};

/// The signals an edit has to produce.
///
/// Zero, one or two: a replacement is a delete followed by an insert, in that
/// order, because that is the order a screen reader can follow -- an insert
/// first would describe text at offsets the delete then invalidates.
///
/// `before` is the text as it was. The adapter has to keep a copy, because
/// `object:text-changed:delete` carries the removed text and after the edit it
/// is gone. That copy is not overhead invented here: an adapter needs to know
/// what it last told the client anyway.
pub fn changesFor(
    edit: Edit,
    before: []const u8,
    after: []const u8,
    out: *[2]TextChange,
) []TextChange {
    var n: usize = 0;
    const removed = edit.removedChars();
    if (removed.len > 0) {
        out[n] = .{
            .kind = .delete,
            .offset = removed.start,
            .length = removed.len,
            .text = before[edit.bytes.start..edit.bytes.old_end],
        };
        n += 1;
    }
    const inserted = edit.insertedChars();
    if (inserted.len > 0) {
        out[n] = .{
            .kind = .insert,
            .offset = inserted.start,
            .length = inserted.len,
            .text = after[edit.bytes.start..edit.bytes.new_end],
        };
        n += 1;
    }
    return out[0..n];
}

/// The changes between two versions of a string, when no `Edit` is available.
///
/// An edit made by an input method is applied inside the platform layer and
/// the application never sees an `Edit` for it, so the adapter has to recover
/// one. The mirror it keeps for deletions is exactly what that needs: compare
/// what was last reported against what is there now.
///
/// It is a prefix/suffix comparison and not a real diff, which is right for
/// this: a text field's edits are contiguous, and a smallest-edit-script
/// algorithm would be slower and would report changes a screen reader cannot
/// use. Where an `Edit` is available it is exact and should be preferred --
/// this cannot tell `abc` -> `abcabc` inserted at the front from the same
/// inserted at the back, and the `Edit` can.
pub fn changesBetween(
    before: []const u8,
    after: []const u8,
    out: *[2]TextChange,
) []TextChange {
    // The common prefix, snapped back to a character boundary so that two
    // strings differing inside a multi-byte character are not reported as
    // sharing part of it.
    var p: usize = 0;
    while (p < before.len and p < after.len and before[p] == after[p]) p += 1;
    p = @min(offsets.alignToChar(before, p), offsets.alignToChar(after, p));

    // The common suffix, not allowed to overlap the prefix.
    var s_len: usize = 0;
    while (s_len < before.len - p and s_len < after.len - p and
        before[before.len - 1 - s_len] == after[after.len - 1 - s_len]) s_len += 1;
    var b_end = before.len - s_len;
    var a_end = after.len - s_len;
    b_end = @max(p, offsets.alignForward(before, b_end));
    a_end = @max(p, offsets.alignForward(after, a_end));

    const at = offsets.byteToChar(before, p);
    var n: usize = 0;
    if (b_end > p) {
        out[n] = .{
            .kind = .delete,
            .offset = at,
            .length = offsets.byteToChar(before, b_end) - at,
            .text = before[p..b_end],
        };
        n += 1;
    }
    if (a_end > p) {
        out[n] = .{
            .kind = .insert,
            .offset = at,
            .length = offsets.byteToChar(after, a_end) - offsets.byteToChar(after, p),
            .text = after[p..a_end],
        };
        n += 1;
    }
    return out[0..n];
}

/// The text an adapter last reported, so a deletion can say what was deleted.
pub const Mirror = struct {
    buf: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Mirror, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
    }

    pub fn text(self: *const Mirror) []const u8 {
        return self.buf.items;
    }

    pub fn sync(self: *Mirror, gpa: std.mem.Allocator, s: []const u8) !void {
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(gpa, s);
    }
};

/// Whether to emit anything at all.
///
/// With no assistive technology running, `GetRegisteredEvents` returns an
/// empty array and every signal goes to nobody. A toolkit that emits
/// unconditionally puts traffic on the accessibility bus for the great
/// majority of users who run no screen reader, which is why this is a question
/// the adapter asks rather than an assumption it makes. Spike C reported the
/// count and did not act on it; this does.
pub fn shouldEmit(registered_listeners: u32) bool {
    return registered_listeners > 0;
}

/// The bounds a screen reader is told, in **screen** coordinates.
///
/// This is the half of §7 that Wayland did not need: `set_cursor_rectangle` is
/// surface-local, and `Component.GetExtents` is not. A Wayland client is not
/// told where its window is, so the origin here is whatever the platform layer
/// can find out -- and on Wayland that is nothing, which the adapter has to
/// say rather than quietly report surface coordinates as screen ones.
pub fn screenRect(local: Rect, origin_x: f32, origin_y: f32) Rect {
    return .{
        .x = local.x + origin_x,
        .y = local.y + origin_y,
        .w = local.w,
        .h = local.h,
    };
}

/// `AtspiCoordType`: what a point a client sends is relative to.
pub const CoordType = enum(u32) {
    screen = 0,
    window = 1,
    /// The receiving object's parent.
    parent = 2,
    _,
};

/// A point a client sent, in layout units from the top-left of the window's
/// content: the inverse of `screenRect` for a screen point, as it is for a
/// window point (where `screenRect`'s origin is the window's), and offset
/// by the parent's position, given in layout units, for a parent-relative
/// one. An unknown type is read as screen, which is what a client that sends
/// one most likely meant.
pub fn pointToLocal(x: i32, y: i32, coord: CoordType, origin_x: f32, origin_y: f32, parent: Rect) geometry.Point {
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    return switch (coord) {
        .window => .{ .x = fx, .y = fy },
        .parent => .{ .x = fx + parent.x, .y = fy + parent.y },
        else => .{ .x = fx - origin_x, .y = fy - origin_y },
    };
}

// ---------------------------------------------------------------------- tests

const testing = std.testing;

const vi = "tiếng việt";

test "the Vietnamese string separates bytes from characters" {
    // If these two were equal the rest of this file would be untestable.
    try testing.expectEqual(@as(usize, 14), vi.len);
    try testing.expectEqual(@as(usize, 10), characterCount(vi));
}

test "GetText takes characters, as spike C verified over DBus" {
    // Transcribed from the live session: these four answers came back from the
    // running registry and are the reason the conversion is believed.
    try testing.expectEqualStrings(vi, getText(vi, 0, 10));
    // 5 characters is 7 bytes. Byte offsets would have cut `tiế` in half.
    try testing.expectEqualStrings("tiếng", getText(vi, 0, 5));
    // Offsets 6-10 land past two three-byte characters.
    try testing.expectEqualStrings("việt", getText(vi, 6, 10));
}

test "GetText clamps rather than failing" {
    try testing.expectEqualStrings(vi, getText(vi, 0, 999));
    try testing.expectEqualStrings("", getText(vi, 10, 10));
    try testing.expectEqualStrings("", getText(vi, 999, 999));
    // Backwards is empty, not a slice that runs the wrong way.
    try testing.expectEqualStrings("", getText(vi, 5, 2));
}

test "the state set is bit-exact against a value read off the bus" {
    // 1191188864 is what `GetState` returned for the spike's entry, checked
    // arithmetically at the time rather than eyeballed. It is here because a
    // wrong bit is a state a screen reader silently never mentions.
    const entry = StateSet.of(&.{
        .editable, .enabled, .focusable, .focused, .sensitive, .showing, .single_line, .visible,
    });
    try testing.expectEqual(@as(u64, 1191188864), entry.bits);
    try testing.expect(entry.has(.editable));
    try testing.expect(!entry.has(.read_only));

    // And the split AT-SPI actually sends: two 32-bit words, low first.
    try testing.expectEqual(@as(u32, 1191188864), entry.low());
    try testing.expectEqual(@as(u32, 0), entry.high());

    // A state above bit 31 lands in the high word, which the single-u64 shape
    // is what makes impossible to get wrong.
    const ro = StateSet.of(&.{.read_only});
    try testing.expectEqual(@as(u32, 0), ro.low());
    try testing.expectEqual(@as(u32, 1 << 11), ro.high());
}

test "the internal roles map onto AT-SPI's" {
    try testing.expectEqual(Role.entry, roleOf(.text_field));
    try testing.expectEqual(Role.panel, roleOf(.group));
    try testing.expectEqual(Role.label, roleOf(.static_text));
    try testing.expectEqual(Role.button, roleOf(.button));
    // AT-SPI's `window` is a top-level with no title bar -- a popup. An
    // application's window is a `frame`.
    try testing.expectEqual(Role.frame, roleOf(.window));
}

test "a text field's states are the ones read back off the bus" {
    var layout = try @import("tree.zig").Tree.init(testing.allocator);
    defer layout.deinit();
    var at = try access.Tree.init(testing.allocator, "demo");
    defer at.deinit();

    const el = try layout.appendChild(layout.root(), .{});
    const id = try at.add(&layout, el, .{
        .role = .text_field,
        .name = "field",
        .state = .{ .focusable = true, .editable = true },
    });
    at.setFocus(id);

    // 1191188864, the same number the bus returned for spike C's entry and
    // the same one the test above builds by hand -- now reached from the
    // internal tree instead.
    const st = statesOf(at.get(id).?, at.focus == id);
    try testing.expectEqual(@as(u64, 1191188864), st.bits);

    // Unfocused, the FOCUSED bit and nothing else goes.
    const un = statesOf(at.get(id).?, false);
    try testing.expectEqual(@as(u64, 1191188864 - (1 << 12)), un.bits);
}

test "a disabled node is neither enabled nor sensitive" {
    var layout = try @import("tree.zig").Tree.init(testing.allocator);
    defer layout.deinit();
    var at = try access.Tree.init(testing.allocator, "demo");
    defer at.deinit();

    const el = try layout.appendChild(layout.root(), .{});
    const id = try at.add(&layout, el, .{ .role = .button, .name = "x", .state = .{ .disabled = true } });
    const st = statesOf(at.get(id).?, false);
    try testing.expect(!st.has(.enabled));
    try testing.expect(!st.has(.sensitive));
    // Still visible: a greyed-out button is there, and a screen reader that
    // was never told about it could not explain why nothing happens.
    try testing.expect(st.has(.visible));
}

test "roles carry AT-SPI's numbers and AT-SPI's names" {
    try testing.expectEqual(@as(u32, 79), @backingInt(Role.entry));
    try testing.expectEqual(@as(u32, 23), @backingInt(Role.frame));
    try testing.expectEqual(@as(u32, 75), @backingInt(Role.application));
    // The name is not the enum name, and this is the one that catches it.
    try testing.expectEqualStrings("button", Role.button.atspiName());
    try testing.expectEqualStrings("check box", Role.check_box.atspiName());
    try testing.expectEqual(Role.check_box, roleOf(.check_box));
    try testing.expectEqualStrings("list item", Role.list_item.atspiName());
}

test "an edit becomes the events spike C captured with dbus-monitor" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    var mirror: Mirror = .{};
    defer mirror.deinit(testing.allocator);
    var out: [2]TextChange = undefined;

    // insert "tiếng " at 0 -- 8 bytes, 6 characters. The emitted length is 6.
    {
        const before = mirror.text();
        const e = try doc.insert(.application, "tiếng ");
        const ch = changesFor(e, before, doc.text(), &out);
        try testing.expectEqual(@as(usize, 1), ch.len);
        try testing.expectEqual(TextChange.Kind.insert, ch[0].kind);
        try testing.expectEqual(@as(usize, 0), ch[0].offset);
        try testing.expectEqual(@as(usize, 6), ch[0].length);
        try testing.expectEqualStrings("tiếng ", ch[0].text);
        try mirror.sync(testing.allocator, doc.text());
    }

    // insert "việt" at character 6, whose byte offset is 8. The emitted
    // offset is 6. This is the whole argument in one number.
    {
        const before = mirror.text();
        const e = try doc.insert(.application, "việt");
        const ch = changesFor(e, before, doc.text(), &out);
        try testing.expectEqual(@as(usize, 6), ch[0].offset);
        try testing.expectEqual(@as(usize, 4), ch[0].length);
        try testing.expectEqualStrings("việt", ch[0].text);
        try testing.expectEqual(@as(usize, 8), e.bytes.start);
        try mirror.sync(testing.allocator, doc.text());
    }

    // backspace: delete at character 9, length 1.
    {
        const before = mirror.text();
        const e = try doc.deleteBackwards(.application);
        const ch = changesFor(e, before, doc.text(), &out);
        try testing.expectEqual(@as(usize, 1), ch.len);
        try testing.expectEqual(TextChange.Kind.delete, ch[0].kind);
        try testing.expectEqual(@as(usize, 9), ch[0].offset);
        try testing.expectEqual(@as(usize, 1), ch[0].length);
        try testing.expectEqualStrings("t", ch[0].text);
        try mirror.sync(testing.allocator, doc.text());
    }

    try testing.expectEqualStrings("tiếng việ", doc.text());
    try testing.expectEqual(@as(usize, 9), caretOffset(&doc));
}

test "a replacement is a delete and then an insert" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    var mirror: Mirror = .{};
    defer mirror.deinit(testing.allocator);
    _ = try doc.insert(.application, vi);
    try mirror.sync(testing.allocator, doc.text());

    // Select `tiếng` -- five characters, seven bytes -- and type over it.
    try doc.setSelection(0, offsets.charToByte(doc.text(), 5));
    var out: [2]TextChange = undefined;
    const before = mirror.text();
    const e = try doc.insert(.application, "chữ");
    const ch = changesFor(e, before, doc.text(), &out);

    try testing.expectEqual(@as(usize, 2), ch.len);
    try testing.expectEqual(TextChange.Kind.delete, ch[0].kind);
    try testing.expectEqual(@as(usize, 0), ch[0].offset);
    try testing.expectEqual(@as(usize, 5), ch[0].length);
    try testing.expectEqualStrings("tiếng", ch[0].text);

    try testing.expectEqual(TextChange.Kind.insert, ch[1].kind);
    try testing.expectEqual(@as(usize, 0), ch[1].offset);
    try testing.expectEqual(@as(usize, 3), ch[1].length);
    try testing.expectEqualStrings("chữ", ch[1].text);

    try testing.expectEqualStrings("chữ việt", doc.text());
}

test "a caret move produces no text change" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    var mirror: Mirror = .{};
    defer mirror.deinit(testing.allocator);
    _ = try doc.insert(.application, vi);
    try mirror.sync(testing.allocator, doc.text());

    try doc.setCaret(offsets.charToByte(doc.text(), 6));
    try testing.expectEqual(@as(usize, 6), caretOffset(&doc));
    // Character 6 is byte 8, so a caret event sent in bytes would put a
    // screen reader two characters off. Silently.
    try testing.expectEqual(@as(usize, 8), doc.focus);
}

test "a selection is reported in characters too" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    _ = try doc.insert(.application, vi);
    try doc.setSelection(offsets.charToByte(doc.text(), 6), offsets.charToByte(doc.text(), 10));

    const sel = selection(&doc);
    try testing.expectEqual(@as(usize, 6), sel.start);
    try testing.expectEqual(@as(usize, 10), sel.end);
    try testing.expectEqualStrings("việt", getText(doc.text(), sel.start, sel.end));
}

test "a change can be recovered by comparison when no Edit exists" {
    var out: [2]TextChange = undefined;

    // An insert in the middle, with multi-byte text on both sides so that a
    // byte-aligned comparison would report the wrong offsets.
    {
        const ch = changesBetween("tiếng việt", "tiếng Việt việt", &out);
        try testing.expectEqual(@as(usize, 1), ch.len);
        try testing.expectEqual(TextChange.Kind.insert, ch[0].kind);
        try testing.expectEqual(@as(usize, 6), ch[0].offset);
        try testing.expectEqualStrings("Việt ", ch[0].text);
        try testing.expectEqual(@as(usize, 5), ch[0].length);
    }
    // A pure deletion.
    {
        const ch = changesBetween("tiếng việt", "tiếng", &out);
        try testing.expectEqual(@as(usize, 1), ch.len);
        try testing.expectEqual(TextChange.Kind.delete, ch[0].kind);
        try testing.expectEqual(@as(usize, 5), ch[0].offset);
        try testing.expectEqualStrings(" việt", ch[0].text);
    }
    // A replacement: delete then insert, in that order.
    {
        const ch = changesBetween("tiếng việt", "tiếng Việt", &out);
        try testing.expectEqual(@as(usize, 2), ch.len);
        try testing.expectEqual(TextChange.Kind.delete, ch[0].kind);
        try testing.expectEqual(TextChange.Kind.insert, ch[1].kind);
        try testing.expectEqual(ch[0].offset, ch[1].offset);
    }
    // No change at all.
    try testing.expectEqual(@as(usize, 0), changesBetween(vi, vi, &out).len);
    // From nothing, and to nothing.
    try testing.expectEqual(TextChange.Kind.insert, changesBetween("", vi, &out)[0].kind);
    try testing.expectEqual(TextChange.Kind.delete, changesBetween(vi, "", &out)[0].kind);
}

test "a comparison never splits a character" {
    var out: [2]TextChange = undefined;
    // `ế` and `ệ` share their first two bytes, so a byte-wise prefix would
    // stop in the middle of a character and report text that is not UTF-8.
    const ch = changesBetween("tiếng", "tiệng", &out);
    for (ch) |x| try testing.expect(std.unicode.utf8ValidateSlice(x.text));
    try testing.expectEqual(@as(usize, 2), ch.len);
    try testing.expectEqualStrings("ế", ch[0].text);
    try testing.expectEqualStrings("ệ", ch[1].text);
    try testing.expectEqual(@as(usize, 2), ch[0].offset);
}

test "nothing is emitted when nothing is listening" {
    // Outside a test, this is the common case: `GetRegisteredEvents` comes
    // back empty unless a screen reader is running.
    try testing.expect(!shouldEmit(0));
    try testing.expect(shouldEmit(1));
}

test "an empty edit produces no events" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    _ = try doc.insert(.application, vi);

    var out: [2]TextChange = undefined;
    // Backspace at the start of the document: nothing to delete.
    try doc.setCaret(0);
    const e = try doc.deleteBackwards(.application);
    const ch = changesFor(e, doc.text(), doc.text(), &out);
    try testing.expectEqual(@as(usize, 0), ch.len);
}

test "one toolkit bit is two AT-SPI states, and an unmoved set is no signals" {
    var out: [announced.len]StateChange = undefined;

    // Nothing moved: nothing to say.
    const same = StateSet.of(&.{ .showing, .visible, .enabled, .sensitive });
    try testing.expectEqual(@as(usize, 0), stateChangesBetween(same, same, &out).len);

    // Enabled again. `enabled` and `sensitive` move together, because that is
    // how `statesOf` describes a node and these signals have to agree with it.
    const off = StateSet.of(&.{ .showing, .visible, .focusable });
    const on = off.with(.enabled).with(.sensitive);
    const back = stateChangesBetween(off, on, &out);
    try testing.expectEqual(@as(usize, 2), back.len);
    try testing.expectEqual(State.enabled, back[0].state);
    try testing.expectEqual(State.sensitive, back[1].state);
    try testing.expect(back[0].on and back[1].on);

    // And the other way, off.
    const gone = stateChangesBetween(on, off, &out);
    try testing.expectEqual(@as(usize, 2), gone.len);
    try testing.expect(!gone[0].on and !gone[1].on);

    // A state outside the announced list is not reported as a change, because
    // nothing in this toolkit can move it.
    const resized = stateChangesBetween(on, on.without(.single_line), &out);
    try testing.expectEqual(@as(usize, 0), resized.len);

    // The names are the ones in the library, not invented here.
    try testing.expectEqualStrings("enabled", State.enabled.changeName());
    try testing.expectEqualStrings("sensitive", State.sensitive.changeName());
    try testing.expectEqualStrings("focusable", State.focusable.changeName());
    try testing.expectEqualStrings("editable", State.editable.changeName());
    try testing.expectEqualStrings("focused", State.focused.changeName());
    try testing.expectEqualStrings("showing", State.showing.changeName());
}

test "the signals for a change land exactly on what statesOf then reports" {
    var lt = try @import("tree.zig").Tree.init(testing.allocator);
    defer lt.deinit();
    var at = try access.Tree.init(testing.allocator, "w");
    defer at.deinit();
    const row = try lt.appendChild(lt.root(), .{});
    const b_el = try lt.appendChild(row, .{});
    const f_el = try lt.appendChild(row, .{});
    const b = try at.add(&lt, b_el, .{ .role = .button, .name = "OK", .state = .{ .focusable = true } });
    const f = try at.add(&lt, f_el, .{
        .role = .text_field,
        .name = "x",
        .state = .{ .focusable = true, .editable = true },
    });

    // The invariant, with nothing patched: a listener holding the set this
    // node described, told only these signals, ends up with the set a fresh
    // query would answer. This is what the bit-wise version got wrong -- a
    // button is `focusable` to AT-SPI by its role, so disabling one announced
    // `focusable` going off while `statesOf` went on reporting it.
    var out: [announced.len]StateChange = undefined;
    for ([_]access.NodeId{ b, f }) |id| {
        for ([_]access.State{
            .{ .focusable = false, .disabled = true },
            .{ .focusable = true, .disabled = false },
            .{ .focusable = true, .editable = false },
            .{ .focusable = true, .editable = true },
            .{},
        }) |next_state| {
            const node = at.get(id).?;
            const focused = at.focus == id;
            const before = statesOf(node, focused);
            const was = at.setState(id, next_state);
            const after = statesOf(at.get(id).?, at.focus == id);
            var applied = before;
            for (stateChangesBetween(statesWere(at.get(id).?, was, focused), after, &out)) |ch| {
                applied = applied.set(ch.state, ch.on);
            }
            try testing.expectEqual(after.bits, applied.bits);
        }
    }

    // And the case that motivated it, stated on its own: a disabled button is
    // still focusable to AT-SPI, so that is not one of the signals.
    _ = at.setState(b, .{ .focusable = true, .disabled = false });
    const node = at.get(b).?;
    const before = statesOf(node, false);
    const was = at.setState(b, .{ .focusable = false, .disabled = true });
    const changes = stateChangesBetween(statesWere(at.get(b).?, was, false), statesOf(at.get(b).?, false), &out);
    try testing.expectEqual(@as(usize, 2), changes.len);
    try testing.expect(before.has(.focusable) and statesOf(at.get(b).?, false).has(.focusable));
    for (changes) |ch| try testing.expect(ch.state != .focusable);
}

test "selectable is what decides whether a selection is described at all" {
    const Node = access.Node;
    var item: Node = .{
        .id = 1,
        .role = .list_item,
        .name = &.{},
        .element = 0,
        .state = .{},
        .parent = 0,
    };

    // A row of a list with no selection: neither state is reported, so
    // nothing says "not selected" about it. This is the file list, twenty
    // times over.
    const plain = statesOf(&item, false);
    try testing.expect(!plain.has(.selectable) and !plain.has(.selected));

    // Selectable and not selected. The pair Orca reads as "not selected" --
    // it says that for a selectable item that is not selected, and nothing
    // for the one that is, so this is the state that *speaks*.
    item.state = .{ .selectable = true };
    const unchosen = statesOf(&item, false);
    try testing.expect(unchosen.has(.selectable) and !unchosen.has(.selected));

    item.state = .{ .selectable = true, .selected = true };
    const chosen = statesOf(&item, false);
    try testing.expect(chosen.has(.selectable) and chosen.has(.selected));

    // `selected` without `selectable` is not reported, the way `checked` is
    // not reported on a label: one bit says the question exists and the
    // other answers it, and an answer to a question nobody asked does not
    // reach the bus.
    item.state = .{ .selected = true };
    const stray = statesOf(&item, false);
    try testing.expect(!stray.has(.selectable) and !stray.has(.selected));

    // Nor on a role that is not in a selection, however the bits are set.
    for ([_]access.Role{ .button, .static_text, .check_box, .list, .group }) |r| {
        var other = item;
        other.role = r;
        other.state = .{ .selectable = true, .selected = true };
        const s = statesOf(&other, false);
        try testing.expect(!s.has(.selectable) and !s.has(.selected));
    }

    // Moving the selection is one signal on each of the two rows, which is
    // the shape `radio.Group.choose` already has: the one that lost it and
    // the one that gained it.
    var out: [announced.len]StateChange = undefined;
    const was = statesOf(&item, false);
    item.state = .{ .selectable = true, .selected = true };
    const now = statesOf(&item, false);
    const changes = stateChangesBetween(was, now, &out);
    try testing.expectEqual(@as(usize, 1), changes.len);
    try testing.expectEqual(State.selected, changes[0].state);
    try testing.expect(changes[0].on);
    // The name is the library's, like the other six: `selected` appears
    // verbatim in `libatspi.so.0`.
    try testing.expectEqualStrings("selected", State.selected.changeName());
}

test "a bar's orientation is read off where it reads its value" {
    const Node = access.Node;
    var bar: Node = .{
        .id = 1,
        .role = .scroll_bar,
        .name = &.{},
        .element = 7,
        .state = .{},
        .parent = 0,
        .value = .{ .scroll_y = 7 },
    };

    // Exactly one of the two, and the one the value source implies. Orca
    // dispatches its spoken role name on these, so a bar with both or with
    // neither is a bar it calls "scroll bar" like the other one.
    const down = statesOf(&bar, false);
    try testing.expect(down.has(.vertical) and !down.has(.horizontal));

    bar.value = .{ .scroll_x = 7 };
    const across = statesOf(&bar, false);
    try testing.expect(across.has(.horizontal) and !across.has(.vertical));

    // No value, no claim about an axis. Reachable only by hand -- every bar
    // `ScrollBar.attach` builds has one -- and silence is the right answer
    // rather than a default of vertical.
    bar.value = null;
    const mute = statesOf(&bar, false);
    try testing.expect(!mute.has(.vertical) and !mute.has(.horizontal));

    // And not on a role the question is not about, the way `checked` is not
    // reported on a label. A `scroll pane` holds both axes at once; saying
    // it runs one way would be a claim neither bar made.
    for ([_]access.Role{ .scroll_pane, .list, .group, .button }) |r| {
        var other = bar;
        other.role = r;
        other.value = .{ .scroll_y = 7 };
        const s = statesOf(&other, false);
        try testing.expect(!s.has(.vertical) and !s.has(.horizontal));
    }

    // Neither is announceable: a bar does not change axis, so asking for a
    // change name is a bug and `changeName` has no case for one. The two
    // are reported inside a `StateSet` and never as a signal.
    for (announced) |a| try testing.expect(a != .vertical and a != .horizontal);
}

test "a point a client sends is read back in layout units" {
    const parent: Rect = .{ .x = 30, .y = 40, .w = 100, .h = 50 };
    // Screen: less the window's origin, the inverse of `screenRect`.
    const r = screenRect(.{ .x = 12, .y = 7, .w = 1, .h = 1 }, 100, 200);
    const back = pointToLocal(@intFromFloat(r.x), @intFromFloat(r.y), .screen, 100, 200, parent);
    try testing.expectEqual(@as(f32, 12), back.x);
    try testing.expectEqual(@as(f32, 7), back.y);
    // Window: as it is.
    try testing.expectEqual(@as(f32, 12), pointToLocal(12, 7, .window, 100, 200, parent).x);
    // Parent: plus where the parent is.
    const p = pointToLocal(5, 6, .parent, 100, 200, parent);
    try testing.expectEqual(@as(f32, 35), p.x);
    try testing.expectEqual(@as(f32, 46), p.y);
    // An unknown type is screen.
    try testing.expectEqual(@as(f32, -88), pointToLocal(12, 7, @fromBackingInt(@intCast(9)), 100, 200, parent).x);
}

test "showing is where the element is, except for a list's rows" {
    var no_name: [0]u8 = .{};
    var n: access.Node = .{ .id = 1, .role = .static_text, .name = &no_name, .element = 0, .state = .{}, .parent = 0 };
    try testing.expect(showing(&n, true));
    try testing.expect(!showing(&n, false));
    // A row scrolled out of its list still shows, so Orca still counts it.
    n.role = .list_item;
    try testing.expect(showing(&n, false));
}
