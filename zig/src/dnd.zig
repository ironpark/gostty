//! Kitty's drag and drop protocol (OSC 72), both directions.
//!
//! A program running in the terminal can register to receive native drags: the
//! user drags a file over the window, the terminal tells the program where the
//! pointer is and what it could hand over, the program says whether it wants
//! it, and on drop the terminal holds the data until the program has read it.
//!
//! That makes this the one part of the binding where the embedder is not just
//! draining what a program did, but driving a conversation with it. The
//! terminal side is `terminal.kitty_dnd`, allocated when a program registers
//! and freed when it unregisters; every call here is a no-op while it is null,
//! which is the normal state.
//!
//! Everything written goes into the stream's reply buffer, so it leaves with
//! the next `writeReplies` like any other answer.
const std = @import("std");
const vt = @import("ghostty_vt");
const common = @import("common.zig");
const stream_mod = @import("stream.zig");

const Terminal = common.Terminal;
const Stream = stream_mod.Stream;
const dnd = vt.kitty.dnd;

/// One staged or dropped representation held on the stream so data requests
/// (`t=r`) from the program can be served lazily after `dragDrop`.
pub const DragItem = struct {
    mime: []const u8,
    data: []const u8,
};

/// Cap on the representations staged for one drop or offered on one move.
const max_items = 16;

/// ghostty's protocol-independent drop event. Not named by `lib_vt.zig`, so it
/// is recovered from the effect's own signature.
const DropEvent = @typeInfo(@typeInfo(@typeInfo(
    @FieldType(vt.TerminalStream.Handler.Effects, "drop"),
).optional.child).pointer.child).@"fn".param_types[1].?;

comptime {
    // Fail loudly at compile time if upstream adds or renames a DropEvent tag.
    std.debug.assert(@typeInfo(DropEvent).@"union".field_names.len == 4);
    std.debug.assert(@hasField(DropEvent, "registration"));
    std.debug.assert(@hasField(DropEvent, "acceptance"));
    std.debug.assert(@hasField(DropEvent, "data_request"));
    std.debug.assert(@hasField(DropEvent, "concluded"));
}

/// What changed on the program's side of a drag.
///
/// Delivered to the handler `onDrag` installs, with the payload as arguments
/// rather than as accessors to read afterwards: everything here is a scalar,
/// so the signature can carry it, and a handler that needs no follow-up call
/// cannot pair the wrong payload with the wrong event.
pub const DragEvent = enum(u8) {
    /// The program registered to accept drops, re-registered, or unregistered.
    /// `dragActive` says which, and `dragRegisteredMimes` lists the types it
    /// asked for so they can be registered with the window system.
    registration,
    /// The program answered the drag currently over the terminal. The
    /// `accepted` argument carries the answer.
    acceptance,
    /// The program finished with the drop and did nothing with it.
    concluded_none,
    /// The program copied the drop.
    concluded_copy,
    /// The program moved the drop.
    concluded_move,
};

/// What a drag source offers, or what a program did with a drop.
pub const DragOperation = enum(u8) {
    none,
    copy,
    move,
};

/// Which operations the drag source allows. A `packed struct` so Go sees named
/// fields and the C ABI sees one byte.
pub const DragOperations = packed struct(u8) {
    copy: bool = false,
    move: bool = false,
    _pad: u6 = 0,
};

/// Where a native drag is over the terminal, and what it allows.
pub const DragMove = extern struct {
    /// Column of the cell under the pointer, zero-based from the top left.
    cell_x: u32 = 0,
    /// Row of that cell, zero-based from the top left.
    cell_y: u32 = 0,
    /// Pointer x in pixels, relative to the top left of the content area.
    pixel_x: i32 = 0,
    /// Pointer y in pixels, relative to the top left of the content area.
    pixel_y: i32 = 0,
    /// What the source is offering -- copy, move, link -- as a flag set. The
    /// reply picks one of these and no other.
    operations: DragOperations = .{},

    fn toGhostty(self: DragMove) dnd.MoveEvent {
        return .{
            .cell_x = self.cell_x,
            .cell_y = self.cell_y,
            .pixel_x = self.pixel_x,
            .pixel_y = self.pixel_y,
            .operations = .{ .copy = self.operations.copy, .move = self.operations.move },
        };
    }
};

/// What a drag event reports, packed so the C ABI sees one integer and Go sees
/// named fields.
///
/// `accepted` is the program's answer about the drag currently over the
/// terminal, meaningful only when `answered` is true: `none` is a refusal,
/// which is not the same as no answer yet.
pub const DragNotice = packed struct(u32) {
    event: DragEvent = .registration,
    accepted: DragOperation = .none,
    answered: bool = false,
    _pad: u15 = 0,
};

/// Called once per drag event, on the thread that fed the stream, with the
/// whole payload as arguments.
///
/// `mimes` is what the registered program asked the window system to accept,
/// space separated and empty when it named none or is no longer registered.
/// Both arguments are captured at the moment the effect fires, so a second
/// event in the same feed cannot replace them.
pub const DragFn = *const fn (
    notice: DragNotice,
    mimes: [*]const u8,
    mimes_len: usize,
    userdata: usize,
) callconv(.c) void;

fn toOperation(op: dnd.Operation) DragOperation {
    return common.mirror(DragOperation, op);
}

/// The effect ghostty calls. Data requests are answered immediately from the
/// representations held for the active drop; lifecycle events are forwarded to
/// the embedder's callback with their payload captured at the moment they fire.
pub fn onDragEffect(handler: *vt.TerminalStream.Handler, event: DropEvent) void {
    const self = stream_mod.streamFromHandler(handler);
    switch (event) {
        .data_request => |req| {
            if (handler.terminal.kitty_dnd) |state| {
                serveDataRequest(self, state, req);
            }
            return;
        },
        .concluded => clearDroppedItems(self),
        .registration => |reg| if (!reg.accepting) clearDroppedItems(self),
        .acceptance => {},
    }

    const callback = self.on_drag orelse return;
    emitDragNotice(self, handler.terminal.kitty_dnd, switch (event) {
        .registration => .registration,
        .acceptance => .acceptance,
        .concluded => |op| switch (op) {
            .none => .concluded_none,
            .copy => .concluded_copy,
            .move => .concluded_move,
        },
        .data_request => unreachable,
    }, callback);
}

fn emitDragNotice(self: *Stream, state_opt: ?*dnd.State, event: DragEvent, callback: DragFn) void {
    var mimes: []const u8 = "";
    var notice: DragNotice = .{ .event = event };
    if (state_opt) |state| {
        mimes = state.drop.registered_mimes.items;
        if (state.drop.clientAccepted()) |op| {
            notice.accepted = toOperation(op);
            notice.answered = true;
        }
    }
    callback(notice, mimes.ptr, mimes.len, self.drag_userdata);
}

fn serveDataRequest(
    self: *Stream,
    state: *dnd.State,
    first: @FieldType(DropEvent, "data_request"),
) void {
    // Write directly into `self.replies` to avoid an intermediate buffer copy.
    var aw: std.Io.Writer.Allocating = .fromArrayList(self.gpa, &self.replies);
    defer self.replies = aw.toArrayList();

    const offered_matches = if (state.drop.offered) |o|
        self.dropped_offered_ptr == o.payload.ptr
    else
        false;

    var current: ?dnd.DataRequest = .{
        .id = first.id,
        .mime_index = first.mime_index,
        .mime = first.mime,
    };
    while (current) |req| {
        // Checkpoint before each response so an allocation failure never
        // leaves a truncated OSC 72 sequence in `self.replies`.
        const mark = aw.writer.end;
        if (offered_matches and req.mime_index < self.dropped_items.items.len) {
            const data = self.dropped_items.items[req.mime_index].data;
            state.drop.respondData(&aw.writer, req.id, data) catch {
                aw.writer.end = mark;
                current = state.drop.respondError(&aw.writer, req.id, .ENOMEM) catch blk: {
                    aw.writer.end = mark;
                    break :blk null;
                };
                continue;
            };
            current = state.drop.respondEnd(&aw.writer, req.id) catch {
                aw.writer.end = mark;
                current = state.drop.respondError(&aw.writer, req.id, .ENOMEM) catch blk: {
                    aw.writer.end = mark;
                    break :blk null;
                };
                continue;
            };
        } else {
            current = state.drop.respondError(&aw.writer, req.id, .ENOENT) catch {
                aw.writer.end = mark;
                break;
            };
        }
    }
}

/// Handle drag and drop events from the running program. Without a handler
/// the protocol still works -- the terminal answers the program's queries --
/// but nothing connects it to the window system, so no native drag reaches it.
pub fn onDrag(self: *Stream, callback: DragFn, userdata: usize) void {
    self.on_drag = callback;
    self.drag_userdata = userdata;
}

/// Remove any registered drag and drop handler. The Go callback handle slot is
/// released on the next registration or when the stream closes.
pub fn clearDrag(self: *Stream) void {
    self.on_drag = null;
    self.drag_userdata = 0;
}

/// Whether a program is currently registered to accept drops.
///
/// False is the normal state, and the answer to "should I hand this drag to
/// the program or handle it myself".
pub fn dragActive(self: *Stream) bool {
    return terminalOf(self).kitty_dnd != null;
}

/// The MIME types the registered program asked the window system to accept,
/// space separated, empty when it named none (the common case).
///
/// Space separated because that is how the protocol carries it and how
/// `dragMove` takes it back; MIME types cannot contain a space.
pub fn dragRegisteredMimes(self: *Stream) []const u8 {
    const state = terminalOf(self).kitty_dnd orelse return "";
    return state.drop.registered_mimes.items;
}

/// What the program answered about the drag currently over the terminal, or
/// null before it has answered. `none` is a refusal, which is not the same as
/// no answer: an embedder that has no answer yet should show its own default.
pub fn dragClientAccepted(self: *Stream) ?DragOperation {
    const state = terminalOf(self).kitty_dnd orelse return null;
    return toOperation(state.drop.clientAccepted() orelse return null);
}

/// Tell the program a native drag is over the terminal, offering `mimes`
/// (space separated) if it is dropped.
///
/// The order matters: it is what the program's data requests index into, and
/// what `dragAddItem` has to match at drop time. A no-op when no program is
/// registered.
pub fn dragMove(self: *Stream, ev: DragMove, mimes: []const u8) !void {
    const state = terminalOf(self).kitty_dnd orelse return;
    var list = mimeList(mimes);
    var stack_buf: [1024]u8 = undefined;
    var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.gpa);
    var aw: std.Io.Writer.Allocating = .init(stack.allocator());
    defer aw.deinit();
    const discarded = state.drop.dragMove(terminalOf(self).gpa(), &aw.writer, ev.toGhostty(), list.slice()) catch |err| {
        clearDroppedItems(self);
        return err;
    };
    if (discarded) clearDroppedItems(self);
    try appendReply(self, aw.written());
}

/// Tell the program the drag left without dropping. A no-op after a drop:
/// some window systems report the drop itself as a leave, and the data has to
/// survive until the program is done with it.
pub fn dragLeave(self: *Stream) !void {
    const state = terminalOf(self).kitty_dnd orelse return;
    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try state.drop.dragLeave(terminalOf(self).gpa(), &writer);
    try appendReply(self, writer.buffered());
}

/// Stage one representation of a drop.
///
/// Staged rather than passed to `dragDrop` because a drop is a list of
/// (type, bytes) pairs and a slice of slices has no C representation. Call it
/// once per representation, in the order `dragMove` offered them, then
/// `dragDrop` on the stream that is fed the program's output. The bytes are
/// copied.
pub fn dragAddItem(self: *Stream, mime: []const u8, data: []const u8) !void {
    if (self.drag_items.items.len >= max_items) return error.NoSpaceLeft;
    const gpa = self.gpa;
    const mime_copy = try gpa.dupe(u8, mime);
    errdefer gpa.free(mime_copy);
    const data_copy = try gpa.dupe(u8, data);
    errdefer gpa.free(data_copy);
    try self.drag_items.append(gpa, .{ .mime = mime_copy, .data = data_copy });
}

/// Drop the staged representations onto the program.
///
/// Call this on the stream that is fed the program's output: that stream holds
/// the staged bytes until the program reads them and concludes, or until a new
/// drag replaces the drop. The staging list is emptied either way, so a failed
/// drop does not leak into the next.
pub fn dragDrop(self: *Stream, ev: DragMove) !void {
    defer dragClearItems(self);
    const state = terminalOf(self).kitty_dnd orelse return;
    var mimes_buf: [max_items][]const u8 = undefined;
    const n = @min(self.drag_items.items.len, max_items);
    for (self.drag_items.items[0..n], 0..) |item, i| {
        mimes_buf[i] = item.mime;
    }
    var stack_buf: [1024]u8 = undefined;
    var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.gpa);
    var aw: std.Io.Writer.Allocating = .init(stack.allocator());
    defer aw.deinit();
    // Ghostty resets any previous drop before allocating the new MIME list, so
    // clear our held items on error too rather than leaving stale data behind.
    _ = state.drop.dragDrop(terminalOf(self).gpa(), &aw.writer, ev.toGhostty(), mimes_buf[0..n]) catch |err| {
        clearDroppedItems(self);
        return err;
    };
    // Commit the new drop's items immediately so they always match
    // `state.drop.offered`, even if appending the reply fails with OOM.
    clearDroppedItems(self);
    std.mem.swap(std.ArrayList(DragItem), &self.dropped_items, &self.drag_items);
    self.dropped_offered_ptr = if (state.drop.offered) |o| o.payload.ptr else null;
    try appendReply(self, aw.written());
}

/// Drop the staged representations without sending anything. For a drag the
/// window system cancelled after the embedder had already staged it.
pub fn dragClearItems(self: *Stream) void {
    freeItemList(self.gpa, &self.drag_items);
}

/// Free representations held for a drop that has ended or been replaced.
pub fn clearDroppedItems(self: *Stream) void {
    freeItemList(self.gpa, &self.dropped_items);
    self.dropped_offered_ptr = null;
}

fn freeItemList(gpa: std.mem.Allocator, list: *std.ArrayList(DragItem)) void {
    for (list.items) |item| {
        gpa.free(item.mime);
        gpa.free(item.data);
    }
    list.clearRetainingCapacity();
}

/// Split a space-separated MIME list into the slice ghostty wants. Bounded by
/// `max_items`, so it needs no allocation.
const MimeList = struct {
    buf: [max_items][]const u8 = undefined,
    len: usize = 0,

    fn slice(self: *MimeList) []const []const u8 {
        return self.buf[0..self.len];
    }
};

fn mimeList(mimes: []const u8) MimeList {
    var result: MimeList = .{};
    var it = std.mem.tokenizeScalar(u8, mimes, ' ');
    while (it.next()) |mime| {
        if (result.len == result.buf.len) break;
        result.buf[result.len] = mime;
        result.len += 1;
    }
    return result;
}

fn terminalOf(self: *Stream) *Terminal {
    return self.inner.handler.terminal;
}

fn appendReply(self: *Stream, bytes: []const u8) !void {
    try self.replies.appendSlice(self.gpa, bytes);
}
