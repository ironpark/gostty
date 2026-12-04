//! The VT stream: escape sequences in, terminal state and events out.
//!
//! ghostty reports what a program asked *of the embedder* -- a bell, a
//! notification, a clipboard request -- through `Handler.effects`, a struct of
//! function pointers called mid-feed with borrowed payloads. Reflecting that
//! into Go would turn every slice into a loose pointer and length and leave a
//! borrow in a Go callback's hands, so the stream copies each one into a queue
//! that `nextEventValue` drains after the feed returns. Clipboard requests are the
//! exception: a program blocks on those, so they stay callbacks.
const std = @import("std");
const vt = @import("ghostty_vt");
const common = @import("common.zig");

const Allocator = std.mem.Allocator;
const Terminal = common.Terminal;

/// Something a running program asked the embedder to do, rather than a change
/// to terminal state.
///
/// ghostty reports these through `Handler.effects`, a struct of function
/// pointers called from inside a feed with payloads borrowed for the duration
/// of the call. Rather than reflect that into Go -- where a callback signature
/// is a raw C signature and the borrow would be a trap -- the stream copies
/// each one into a queue that `nextEventValue` drains after the feed returns.
pub const StreamEvent = enum(u8) {
    /// BEL. No payload.
    bell,
    /// OSC 0/2. The Event value carries the title.
    title_changed,
    /// OSC 7. The Event value carries the directory.
    pwd_changed,
    /// OSC 9 or 777. The Event value carries the title and body.
    desktop_notification,
    /// OSC 9;4. The Event value carries the progress state and percentage.
    progress_report,
    /// A sequence this library does not implement, captured so it can be
    /// looked at: an APC or an OSC. The Event value carries which one and
    /// its content.
    ///
    /// Off until `setUnknownMaxBytes` turns it on: capturing costs a buffer
    /// per stream, and a program that never sends an unknown sequence would
    /// pay it for nothing.
    unknown_sequence,
    /// The program asked the terminal to stop updating the screen (`held`
    /// true), or allowed it again (`held` false). The time in between is a
    /// render hold: a program draws its next frame inside one so the user
    /// never sees it half-drawn. Always in pairs.
    ///
    /// Today the only source is synchronized output (mode 2026). A hold ends
    /// when the program resets the mode, on a full reset, and on a resize
    /// through `Stream.resizeCells` -- not on one through the terminal, which
    /// the stream never sees.
    ///
    /// Reported after the feed, like every event, so the terminal is already
    /// past the sequence that began the hold: skip reading it until the hold
    /// ends, and keep drawing the last frame read. The terminal has no clock,
    /// so a renderer has to give up on a hold that never ends -- a second is
    /// the usual limit.
    render_hold,
};

/// Which color scheme the desktop is in, reported to a program that asks
/// (CSI ? 996 n) or that subscribed to changes (mode 2031).
pub const ColorScheme = vt.device_status.ColorScheme;

/// ghostty's device attributes reply. Not named by `lib_vt.zig`, so it is
/// recovered from the effect's own signature.
const Attributes = @typeInfo(@typeInfo(@typeInfo(
    @FieldType(vt.TerminalStream.Handler.Effects, "device_attributes"),
).optional.child).pointer.child).@"fn".return_type.?;

/// The DA1 reply and its feature codes, reached the same way.
const DaFeature = @FieldType(Attributes, "primary").Feature;

/// The DA1 feature codes this binding can advertise. Two today, so the
/// backing array is sized for the list rather than for ghostty's full set.
const max_da_features = 2;

/// How long an XTVERSION reply may be. ghostty drops anything longer.
const max_version_bytes = 256;

/// How long an ENQ reply may be. ghostty drops anything longer.
const max_enquiry_bytes = 255;

/// Which kind of escape sequence an `unknown_sequence` event captured.
pub const UnknownSequenceKind = enum(u8) {
    /// `ESC _`: the content after the introducer, identifier first.
    apc,
    /// `ESC ]`: the content after the introducer, number first, as in
    /// "7400;status=busy".
    osc,
};

/// How far along an OSC 9;4 progress report says the program is.
/// Event is an owned copy in Go. Payloads remain valid after Feed, the next
/// event, or Close. Only fields associated with Kind are populated.
/// In Zig these slices borrow Stream.current until the next queue advance;
/// zigo materializes them before returning to Go.
pub const Event = struct {
    kind: StreamEvent = .bell,
    title: []const u8 = "",
    pwd: []const u8 = "",
    body: []const u8 = "",
    sequence: []const u8 = "",
    sequence_kind: UnknownSequenceKind = .apc,
    held: bool = false,
    progress_state: ProgressState = .remove,
    progress: u8 = 0,
    has_progress: bool = false,
};

pub const ProgressState = vt.osc.Command.ProgressReport.State;

/// Which clipboard a request names.
pub const ClipboardLocation = vt.clipboard.Location;

/// Why a clipboard request was not served.
pub const ClipboardDenial = enum(u8) {
    /// Policy or the user said no.
    denied,
    /// This embedder cannot reach that clipboard.
    unsupported,
    /// The clipboard is temporarily unavailable.
    busy,
    /// Reading or writing the clipboard failed.
    io_error,

    /// The failure arm of a ghostty reply, which spells the same four reasons
    /// in two `Result` unions, one per direction.
    fn toGhostty(self: ClipboardDenial, comptime Result: type) Result {
        return switch (self) {
            .denied => .denied,
            .unsupported => .unsupported,
            .busy => .busy,
            .io_error => .io_error,
        };
    }
};

/// Called while a feed is in flight, once per clipboard request, with the
/// request to answer. The request is valid until the callback returns; a
/// request that is not answered by then is denied.
pub const ClipboardFn = *const fn (request: *ClipboardRequest, userdata: usize) callconv(.c) void;

/// One clipboard request from the running program: an OSC 52 or Kitty OSC
/// 5522 write or read. Handed to the clipboard callback, which reads what it
/// needs and answers with `allow`, `replyText` or `deny` before returning.
///
/// Lives inside the stream rather than on the stack so the handle Go holds
/// stays valid; outside a callback nothing is pending and every accessor
/// answers its zero value while every reply is a no-op.
pub const ClipboardRequest = struct {
    /// Borrowed for the duration of the effect call and nulled after.
    write: ?vt.clipboard.Write = null,
    read: ?vt.clipboard.Read = null,
    /// Whether the callback answered. An unanswered request is denied so the
    /// program is not left waiting.
    answered: bool = false,
    /// Owned representations staged until the read is answered or returns.
    staged: std.ArrayList(vt.clipboard.Content) = .empty,

    fn clearContents(self: *ClipboardRequest, gpa: Allocator) void {
        for (self.staged.items) |content| {
            gpa.free(content.mime);
            gpa.free(content.data);
        }
        self.staged.clearRetainingCapacity();
    }

    /// Stage a MIME representation for a read. Both arguments are copied.
    /// Nothing is sent until ReplyContents. Outside an unanswered read this
    /// is a no-op, like the other reply methods.
    pub fn addContent(self: *ClipboardRequest, gpa: Allocator, mime_type: []const u8, data: []const u8) !void {
        if (self.answered or self.read == null) return;
        const mime_copy = try gpa.dupe(u8, mime_type);
        errdefer gpa.free(mime_copy);
        const data_copy = try gpa.dupe(u8, data);
        errdefer gpa.free(data_copy);
        try self.staged.append(gpa, .{ .mime = mime_copy, .data = data_copy });
    }

    /// Discard staged read representations without answering the request.
    pub fn clearReplyContents(self: *ClipboardRequest, gpa: Allocator) void {
        self.clearContents(gpa);
    }

    /// Answer a read atomically with all staged representations. An empty
    /// list is an explicit empty successful response. The callback must call
    /// this before returning; staged contents alone do not approve a read.
    pub fn replyContents(self: *ClipboardRequest, remember: bool) void {
        if (self.answered) return;
        const read = self.read orelse return;
        read.reply(.{ .success = .{ .contents = self.staged.items, .remember = remember } });
        self.answered = true;
    }

    /// Which clipboard the request names.
    pub fn location(self: *ClipboardRequest) ClipboardLocation {
        if (self.write) |write| return write.location;
        if (self.read) |read| return read.location;
        return .standard;
    }

    /// The requesting program's name, empty when the protocol carries none.
    pub fn name(self: *ClipboardRequest) []const u8 {
        if (self.write) |write| return write.name;
        if (self.read) |read| return read.name;
        return "";
    }

    /// True when the terminal already holds a session grant, so the embedder
    /// should skip its permission prompt.
    pub fn granted(self: *ClipboardRequest) bool {
        if (self.write) |write| return write.granted;
        if (self.read) |read| return read.granted;
        return false;
    }

    /// True when the program supplied a session password, so a decision can be
    /// remembered via the `remember` argument when answering.
    pub fn canRemember(self: *ClipboardRequest) bool {
        if (self.write) |write| return write.can_remember;
        if (self.read) |read| return read.can_remember;
        return false;
    }

    /// How many representations a write carries. Zero clears the destination.
    pub fn contentCount(self: *ClipboardRequest) usize {
        const write = self.write orelse return 0;
        return write.contents.len;
    }

    /// The MIME type of one representation of a write.
    pub fn contentMime(self: *ClipboardRequest, index: usize) []const u8 {
        const write = self.write orelse return "";
        if (index >= write.contents.len) return "";
        return write.contents[index].mime;
    }

    /// The bytes of one representation of a write. Binary safe.
    pub fn contentData(self: *ClipboardRequest, index: usize) []const u8 {
        const write = self.write orelse return "";
        if (index >= write.contents.len) return "";
        return write.contents[index].data;
    }

    /// How many MIME types a read asks for, in order of preference.
    pub fn mimeCount(self: *ClipboardRequest) usize {
        const read = self.read orelse return 0;
        return read.mimes.len;
    }

    /// One of the MIME types a read asks for.
    pub fn mime(self: *ClipboardRequest, index: usize) []const u8 {
        const read = self.read orelse return "";
        if (index >= read.mimes.len) return "";
        return read.mimes[index];
    }

    /// Accept a write. Answering a read this way serves empty text.
    pub fn allow(self: *ClipboardRequest, remember: bool) void {
        if (self.answered) return;
        if (self.write) |write| {
            write.reply(.{ .success = .{ .remember = remember } });
            self.answered = true;
            return;
        }
        if (self.read) |read| {
            read.reply(.{ .success = .{ .remember = remember } });
            self.answered = true;
        }
    }

    /// Serve a read with plain text.
    ///
    /// `text` is borrowed for this call only; the terminal copies what it
    /// needs before returning.
    pub fn replyText(self: *ClipboardRequest, text: []const u8, remember: bool) void {
        if (self.answered) return;
        const read = self.read orelse return;
        const contents: [1]vt.clipboard.Content = .{.{
            .mime = "text/plain",
            .data = text,
        }};
        read.reply(.{ .success = .{
            .contents = &contents,
            .remember = remember,
        } });
        self.answered = true;
    }

    /// Refuse the request.
    pub fn deny(self: *ClipboardRequest, reason: ClipboardDenial) void {
        if (self.answered) return;
        if (self.write) |write| {
            write.reply(reason.toGhostty(vt.clipboard.Write.Result));
        } else if (self.read) |read| {
            read.reply(reason.toGhostty(vt.clipboard.Read.Result));
        } else return;
        self.answered = true;
    }
};

/// A VT stream: parses escape sequences and applies them to a `Terminal`.
///
/// A stream borrows its terminal and must be closed before it: ghostty's
/// `Handler.deinit` reaches through the terminal for its allocator. The binding
/// declares the stream a child of its terminal, so closing the terminal first is
/// refused rather than left to the caller to get right.
pub const Stream = struct {
    inner: vt.TerminalStream,
    gpa: Allocator,

    /// Events collected during a feed, oldest first.
    queue: std.ArrayList(Queued) = .empty,
    /// Events before this index have been handed out; `nextEventValue` reads from
    /// here rather than shifting the array on every event.
    queue_head: usize = 0,

    /// Bytes the terminal answered a query with, waiting to be written back to
    /// the program. Collected during a feed and drained by `writeReplies`.
    replies: std.ArrayList(u8) = .empty,

    /// The clipboard request being answered, if a callback is running. Kept
    /// here so the pointer the callback receives stays valid.
    request: ClipboardRequest = .{},

    on_clipboard_write: ?ClipboardFn = null,
    write_userdata: usize = 0,
    on_clipboard_read: ?ClipboardFn = null,
    read_userdata: usize = 0,

    /// The XTVERSION reply, "name version". Empty means ghostty's own
    /// fallback, which is the library name rather than the embedder's.
    version_buf: [max_version_bytes]u8 = undefined,
    version_len: usize = 0,
    /// The ENQ (0x05) reply. Empty means no answer, which is the usual
    /// choice: an answerback string is a security hazard as often as a
    /// feature.
    enquiry_buf: [max_enquiry_bytes]u8 = undefined,
    enquiry_len: usize = 0,
    /// The desktop color scheme, or null to leave CSI ? 996 n unanswered.
    color_scheme: ?ColorScheme = null,
    /// Backing storage for the DA1 feature list, which ghostty borrows for
    /// the duration of the effect call.
    da_features: [max_da_features]DaFeature = undefined,

    /// Drag and drop, in `dnd.zig`: the handler for what the program does,
    /// the representations staged for the next drop, and the ones held for an
    /// active drop until the program concludes it.
    on_drag: ?@import("dnd.zig").DragFn = null,
    drag_userdata: usize = 0,
    drag_items: std.ArrayList(@import("dnd.zig").DragItem) = .empty,
    dropped_items: std.ArrayList(@import("dnd.zig").DragItem) = .empty,
    /// Identity pointer of `state.drop.offered.payload` when `dropped_items`
    /// was committed (compared by address only, never dereferenced), so stale
    /// items from an older drop are never served if another stream replaced it.
    dropped_offered_ptr: ?[*]const u8 = null,
    /// What `nextEventValue` is materializing. Its payload stays readable until
    /// the following call.
    current: ?Queued = null,
    /// Set as a render hold ends, for `feedThroughHoldEnd`.
    hold_ended: bool = false,

    const Queued = struct {
        kind: StreamEvent,
        /// Title change or notification title. Owned.
        title: []const u8 = "",
        /// Working directory captured at emission. Owned.
        pwd: []const u8 = "",
        /// Notification body. Owned.
        body: []const u8 = "",
        /// An unknown sequence's content. Owned. Kept apart from `body` so
        /// each accessor means one thing: an accessor that changes meaning
        /// with the event tag is a trap for the caller.
        sequence: []const u8 = "",
        sequence_kind: UnknownSequenceKind = .apc,
        /// Whether a render hold began or ended.
        held: bool = false,
        progress_state: ProgressState = .remove,
        /// 0..100, or 255 when the report carried no percentage.
        progress: u8 = 255,

        fn deinit(self: Queued, gpa: Allocator) void {
            gpa.free(self.title);
            gpa.free(self.pwd);
            gpa.free(self.body);
            gpa.free(self.sequence);
        }
    };

    /// Dropping an event beats failing the feed: the terminal state the same
    /// sequence produced has already been applied.
    fn push(self: *Stream, event: Queued) void {
        self.queue.append(self.gpa, event) catch event.deinit(self.gpa);
    }

    fn onBell(handler: *vt.TerminalStream.Handler) void {
        streamFromHandler(handler).push(.{ .kind = .bell });
    }

    fn onTitleChanged(handler: *vt.TerminalStream.Handler) void {
        const self = streamFromHandler(handler);
        const title = self.gpa.dupe(u8, handler.terminal.getTitle() orelse "") catch return;
        self.push(.{ .kind = .title_changed, .title = title });
    }

    fn onPwdChanged(handler: *vt.TerminalStream.Handler) void {
        const self = streamFromHandler(handler);
        const pwd = self.gpa.dupe(u8, handler.terminal.getPwd() orelse "") catch return;
        self.push(.{ .kind = .pwd_changed, .pwd = pwd });
    }

    fn onDesktopNotification(
        handler: *vt.TerminalStream.Handler,
        notification: vt.TerminalStream.Action.ShowDesktopNotification,
    ) void {
        const self = streamFromHandler(handler);
        const title = self.gpa.dupe(u8, notification.title) catch return;
        const body = self.gpa.dupe(u8, notification.body) catch {
            self.gpa.free(title);
            return;
        };
        self.push(.{ .kind = .desktop_notification, .title = title, .body = body });
    }

    fn onProgressReport(
        handler: *vt.TerminalStream.Handler,
        report: vt.osc.Command.ProgressReport,
    ) void {
        streamFromHandler(handler).push(.{
            .kind = .progress_report,
            .progress_state = report.state,
            .progress = report.progress orelse 255,
        });
    }

    fn onRenderHold(handler: *vt.TerminalStream.Handler, held: bool) void {
        const self = streamFromHandler(handler);
        if (!held) self.hold_ended = true;
        self.push(.{ .kind = .render_hold, .held = held });
    }

    /// A query the terminal answered itself, such as a device status report or
    /// a Kitty graphics acknowledgement. The bytes are borrowed for the call,
    /// so they are copied out and handed over after the feed like the events;
    /// writing to the pty from inside a feed would reenter the caller.
    fn onWritePty(handler: *vt.TerminalStream.Handler, data: []const u8) void {
        const self = streamFromHandler(handler);
        // A dropped reply leaves the program waiting, but so does failing the
        // feed, and this way the rest of the screen still arrives.
        self.replies.appendSlice(self.gpa, data) catch {};
    }

    /// The geometry XTWINOPS (CSI 14/16/18 t) and in-band size reports answer
    /// with. Read off the terminal, which is where `resizeCells` put it.
    fn onSize(handler: *vt.TerminalStream.Handler) ?vt.size_report.Size {
        const term = handler.terminal;
        if (term.cols == 0 or term.rows == 0) return null;
        return .{
            .rows = term.rows,
            .columns = term.cols,
            .cell_width = @intCast(term.width_px / term.cols),
            .cell_height = @intCast(term.height_px / term.rows),
        };
    }

    fn onClipboardWrite(
        handler: *vt.TerminalStream.Handler,
        write: vt.clipboard.Write,
    ) void {
        const self = streamFromHandler(handler);
        const callback = self.on_clipboard_write orelse {
            write.reply(.denied);
            return;
        };
        self.request = .{ .write = write };
        defer {
            self.request.clearContents(self.gpa);
            self.request.staged.deinit(self.gpa);
            self.request = .{};
        }
        callback(&self.request, self.write_userdata);
        if (!self.request.answered) write.reply(.denied);
    }

    fn onClipboardRead(
        handler: *vt.TerminalStream.Handler,
        read: vt.clipboard.Read,
    ) void {
        const self = streamFromHandler(handler);
        const callback = self.on_clipboard_read orelse {
            read.reply(.denied);
            return;
        };
        self.request = .{ .read = read };
        defer {
            self.request.clearContents(self.gpa);
            self.request.staged.deinit(self.gpa);
            self.request = .{};
        }
        callback(&self.request, self.read_userdata);
        if (!self.request.answered) read.reply(.denied);
    }

    /// A sequence the library does not implement. The content is borrowed
    /// for the call, so it is copied like the notification strings.
    fn onUnknownSequence(
        handler: *vt.TerminalStream.Handler,
        value: vt.UnknownSequence,
    ) void {
        const self = streamFromHandler(handler);
        const kind: UnknownSequenceKind, const content = switch (value) {
            .apc => |apc| .{ .apc, apc.content },
            .osc => |osc| .{ .osc, osc.content },
        };
        const copy = self.gpa.dupe(u8, content) catch return;
        self.push(.{ .kind = .unknown_sequence, .sequence = copy, .sequence_kind = kind });
    }

    /// What the terminal answers `CSI c`, `CSI > c` and `CSI = c` with.
    ///
    /// Not configurable: the conformance level and device type describe what
    /// the parser implements, which is ghostty's business rather than the
    /// embedder's. The one part that varies is whether OSC 52 is served, and
    /// the stream already knows that from whether a clipboard callback was
    /// installed -- an embedder should not have to declare a fact about its
    /// own wiring.
    fn onDeviceAttributes(handler: *vt.TerminalStream.Handler) Attributes {
        const self = streamFromHandler(handler);
        var n: usize = 0;
        self.da_features[n] = .ansi_color;
        n += 1;
        if (self.on_clipboard_read != null or self.on_clipboard_write != null) {
            self.da_features[n] = .clipboard;
            n += 1;
        }
        return .{ .primary = .{ .features = self.da_features[0..n] } };
    }

    fn onXtversion(handler: *vt.TerminalStream.Handler) []const u8 {
        const self = streamFromHandler(handler);
        return self.version_buf[0..self.version_len];
    }

    fn onEnquiry(handler: *vt.TerminalStream.Handler) []const u8 {
        const self = streamFromHandler(handler);
        return self.enquiry_buf[0..self.enquiry_len];
    }

    fn onColorScheme(handler: *vt.TerminalStream.Handler) ?ColorScheme {
        return streamFromHandler(handler).color_scheme;
    }

    fn effects() vt.TerminalStream.Handler.Effects {
        var result: vt.TerminalStream.Handler.Effects = .readonly;
        result.bell = onBell;
        result.title_changed = onTitleChanged;
        result.pwd_changed = onPwdChanged;
        result.desktop_notification = onDesktopNotification;
        result.progress_report = onProgressReport;
        result.write_pty = onWritePty;
        result.size = onSize;
        result.render_hold = onRenderHold;
        result.clipboard_write = onClipboardWrite;
        result.clipboard_read = onClipboardRead;
        // Wired unconditionally. These answer queries a program blocks on --
        // `CSI c` and ENQ go unanswered without them -- and every answer is
        // either fixed or already known to the stream, so there is nothing
        // for an embedder to configure before they are correct.
        result.device_attributes = onDeviceAttributes;
        result.xtversion = onXtversion;
        result.enquiry = onEnquiry;
        result.color_scheme = onColorScheme;
        result.drop = @import("dnd.zig").onDragEffect;
        return result;
    }

    /// Feed bytes to the parser, applying them to the terminal.
    pub fn feed(self: *Stream, bytes: []const u8) void {
        self.inner.nextSlice(bytes);
    }

    /// Feed bytes through the first render hold that ends in them, and return
    /// how many were consumed: all of them when no hold ends.
    ///
    /// A program drawing frame after frame, each in a hold, begins the next in
    /// the same piece of output that ends the last. Fed whole, the terminal is
    /// always amid a frame when a renderer looks, and the last frame it read
    /// stays up until the program stops. Fed through the end of each hold, a
    /// renderer can copy the frame just finished before feeding the rest.
    pub fn feedThroughHoldEnd(self: *Stream, data: []const u8) usize {
        self.hold_ended = false;
        var at: usize = 0;
        while (at < data.len) {
            if (self.inner.ground()) {
                // Up to the next escape, nothing can end a hold.
                const esc = std.mem.indexOfScalarPos(u8, data, at, 0x1b) orelse data.len;
                self.inner.nextSlice(data[at..esc]);
                at = esc;
                if (at == data.len) break;
                // The escape itself, leaving ground, so asking for ground
                // stops at the end of its sequence rather than at once.
                self.inner.nextSlice(data[at .. at + 1]);
                at += 1;
            }
            const stop = self.inner.nextSliceUntil(data[at..], .initOne(.ground)) orelse return data.len;
            at += stop.consumed;
            if (self.hold_ended) return at;
        }
        return at;
    }

    /// Whether the parser is between UTF-8 codepoints and VT sequences.
    pub fn atGround(self: *Stream) bool {
        return self.inner.ground();
    }

    /// Consume only through the next parser ground boundary. Already at ground
    /// consumes zero bytes. If no boundary is reached, consumes the entire
    /// input and returns reached=false. Only consumed bytes produce effects.
    pub fn feedUntilGround(self: *Stream, data: []const u8) FeedBoundary {
        const stop = self.inner.nextSliceUntil(data, .initOne(.ground)) orelse
            return .{ .consumed = data.len, .reached = false };
        return .{ .consumed = stop.consumed, .reached = true };
    }

    /// Consume through the first byte that reaches one of `boundaries` and
    /// describe it: a return to ground, or the start or end of an APC, DCS or
    /// OSC string. Null when no boundary is reached, in which case the whole
    /// input was consumed. Only consumed bytes produce effects.
    ///
    /// Asking for `ground` while already at ground stops at once with zero
    /// bytes consumed, so a loop that keeps asking for it with the same input
    /// never moves; feed the next bytes without it. A string that ends with
    /// `ESC \` stops on the ESC, and the backslash is the next byte to feed.
    pub fn feedUntil(self: *Stream, data: []const u8, boundaries: FeedBoundaries) ?FeedStop {
        const stop = self.inner.nextSliceUntil(data, boundaries.toGhostty()) orelse return null;
        return .fromGhostty(stop);
    }

    /// Whether any queued stream events are waiting to be drained.
    pub fn hasEvents(self: *Stream) bool {
        return self.queue_head < self.queue.items.len;
    }

    /// Whether the terminal has answered a query since the last `writeReplies`.
    pub fn hasReplies(self: *Stream) bool {
        return self.replies.items.len > 0;
    }

    /// Write everything the terminal has answered to `writer` and forget it.
    ///
    /// These are the terminal's own replies -- device status, Kitty graphics
    /// acknowledgements, size reports -- and they go back to the program the
    /// same way a keystroke does. Nothing is written from inside a feed, so
    /// this belongs next to it: feed, then drain.
    /// Replies are cleared only after the writer flushes successfully. On
    /// failure the whole batch is kept; retrying a partially completed write
    /// can repeat bytes the writer already accepted.
    pub fn writeReplies(self: *Stream, writer: *std.Io.Writer) !void {
        if (self.replies.items.len == 0) return;
        try writer.writeAll(self.replies.items);
        try writer.flush();
        self.replies.clearRetainingCapacity();
    }

    /// Resize the terminal this stream feeds, as a window resize should.
    ///
    /// The same resize as `Terminal.resizeCells`, plus what a running program
    /// is owed when its window changes size, which only the stream can give
    /// it: an in-band size report (mode 2048) for a program that subscribed,
    /// queued with the other replies, and the end of any render hold, since
    /// a frame drawn for the old size is not worth waiting for. Resize
    /// through the terminal and a program relying on mode 2048 never learns
    /// the new size.
    pub fn resizeCells(
        self: *Stream,
        cols: u16,
        rows: u16,
        cell_width: u32,
        cell_height: u32,
    ) !void {
        try self.inner.handler.resize(
            @import("terminal.zig").cellResize(cols, rows, cell_width, cell_height),
        );
    }

    /// Write the unfinished sequence suffix, when continuation tracking is on.
    pub fn writeContinuation(self: *Stream, writer: *std.Io.Writer) !void {
        try self.inner.writeContinuation(writer);
    }

    /// Write a snapshot of the terminal this stream feeds, with the
    /// stream's unfinished sequence so a restored stream can pick up
    /// mid-sequence.
    pub fn writeSnapshot(self: *Stream, writer: *std.Io.Writer) !void {
        var suffix: std.Io.Writer.Allocating = .init(self.gpa);
        defer suffix.deinit();
        const cont: vt.snapshot.Continuation = if (self.inner.ground()) .ground else blk: {
            self.inner.writeContinuation(&suffix.writer) catch |err| switch (err) {
                error.ContinuationDisabled, error.ContinuationUnavailable => break :blk .ground,
                else => |e| return e,
            };
            break :blk .{ .bytes = suffix.written() };
        };
        try vt.snapshot.encode(self.gpa, writer, self.inner.handler.terminal, .{ .continuation = cont });
    }

    /// Advance to the next queued event, keeping its owned payload alive while
    /// nextEventValue copies it into the materialized result.
    fn nextEvent(self: *Stream) ?StreamEvent {
        if (self.current) |event| {
            event.deinit(self.gpa);
            self.current = null;
        }
        if (self.queue_head == self.queue.items.len) {
            // Drained: reuse the buffer from the front for the next feed.
            self.queue.clearRetainingCapacity();
            self.queue_head = 0;
            return null;
        }
        const event = self.queue.items[self.queue_head];
        self.queue_head += 1;
        self.current = event;
        return event.kind;
    }

    /// Consume one queued event and materialize its complete payload in one
    /// binding call.
    pub fn nextEventValue(self: *Stream) ?Event {
        const kind = self.nextEvent() orelse return null;
        const queued = self.current.?;
        var event: Event = .{ .kind = kind };
        switch (kind) {
            .title_changed => event.title = queued.title,
            .pwd_changed => event.pwd = queued.pwd,
            .desktop_notification => {
                event.title = queued.title;
                event.body = queued.body;
            },
            .unknown_sequence => {
                event.sequence = queued.sequence;
                event.sequence_kind = queued.sequence_kind;
            },
            .render_hold => event.held = queued.held,
            .progress_report => {
                event.progress_state = queued.progress_state;
                if (queued.progress <= 100) {
                    event.progress = queued.progress;
                    event.has_progress = true;
                }
            },
            else => {},
        }
        return event;
    }

    /// Capture up to `max` bytes of the sequences this library does not
    /// implement, and report them as `unknown_sequence` events. Zero, the
    /// default, turns capture off.
    ///
    /// A diagnostic: it is how you find out that a program is speaking a
    /// graphics protocol you did not wire up, rather than watching it draw
    /// nothing. The buffer is per stream, which is why it is off by default.
    pub fn setUnknownMaxBytes(self: *Stream, max: usize) void {
        self.inner.handler.apc_handler.unknown_max_bytes = max;
        self.inner.parser.osc_parser.unknown_max_bytes = max;
        self.inner.handler.unknown_sequence = if (max > 0) onUnknownSequence else null;
    }

    /// Report the embedder's name and version to programs that ask
    /// (XTVERSION, `CSI > 0 q`).
    ///
    /// Takes the two parts rather than one string because the reply is parsed
    /// as `"name version"`, and a caller with one string to hand over has no
    /// reason to know that. Without this the terminal answers `libghostty`,
    /// which is true of the parser and useless as an application identity.
    ///
    /// Silently truncated past 256 bytes, which is ghostty's cap.
    pub fn setVersionReport(self: *Stream, name: []const u8, version: []const u8) void {
        var writer: std.Io.Writer = .fixed(&self.version_buf);
        if (version.len == 0) {
            writer.writeAll(name) catch {};
        } else {
            writer.print("{s} {s}", .{ name, version }) catch {};
        }
        self.version_len = writer.end;
    }

    /// Answer ENQ (0x05) with `reply`. Empty, the default, answers nothing.
    ///
    /// An answerback string is echoed to anything that sends a single control
    /// byte, so it leaks whatever it holds to any program that asks. Terminals
    /// leave it empty for that reason and so does this.
    ///
    /// Silently truncated past 255 bytes, which is ghostty's cap.
    pub fn setEnquiryResponse(self: *Stream, reply: []const u8) void {
        const n = @min(reply.len, self.enquiry_buf.len);
        @memcpy(self.enquiry_buf[0..n], reply[0..n]);
        self.enquiry_len = n;
    }

    /// Tell the terminal the desktop is in `scheme`.
    ///
    /// Both halves of the protocol, because doing one without the other is a
    /// silent bug: a program that asks (CSI ? 996 n) gets the answer, and a
    /// program that subscribed (mode 2031) is told right now. The report goes
    /// into the reply buffer, so it leaves with the next `writeReplies`.
    ///
    /// Named for the event rather than the field it sets: this writes to the
    /// program, which `setColorScheme` would not have said.
    pub fn colorSchemeChanged(self: *Stream, scheme: ColorScheme) void {
        const previous = self.color_scheme;
        self.color_scheme = scheme;
        if (previous != null and previous.? == scheme) return;
        if (!self.inner.handler.terminal.modes.get(.report_color_scheme)) return;
        var buf: [vt.device_status.max_color_scheme_report_encode_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        vt.device_status.encodeColorSchemeReport(&writer, scheme) catch return;
        self.replies.appendSlice(self.gpa, writer.buffered()) catch {};
    }

    /// Leave color scheme queries unanswered, which is ghostty's default. For
    /// an embedder with no desktop to ask.
    pub fn clearColorScheme(self: *Stream) void {
        self.color_scheme = null;
    }

    /// Handle clipboard writes (OSC 52 set, Kitty OSC 5522). Without a
    /// callback the terminal answers every write with `denied`.
    pub fn onClipboardWriteRequest(
        self: *Stream,
        callback: ClipboardFn,
        userdata: usize,
    ) void {
        self.on_clipboard_write = callback;
        self.write_userdata = userdata;
    }

    /// Remove any registered clipboard-write handler; subsequent writes are
    /// denied. The Go callback handle slot is released on the next registration
    /// or when the stream closes.
    pub fn clearClipboardWriteRequest(self: *Stream) void {
        self.on_clipboard_write = null;
        self.write_userdata = 0;
    }

    /// Handle clipboard reads (OSC 52 query, Kitty OSC 5522). Without a
    /// callback OSC 52 reads are denied, which is the safe default: answering
    /// one lets the running program read the user's clipboard.
    pub fn onClipboardReadRequest(
        self: *Stream,
        callback: ClipboardFn,
        userdata: usize,
    ) void {
        self.on_clipboard_read = callback;
        self.read_userdata = userdata;
    }

    /// Remove any registered clipboard-read handler; subsequent reads are
    /// denied. The Go callback handle slot is released on the next registration
    /// or when the stream closes.
    pub fn clearClipboardReadRequest(self: *Stream) void {
        self.on_clipboard_read = null;
        self.read_userdata = 0;
    }
};

/// The stream a ghostty handler belongs to. `dnd.zig` needs it to reach the
/// callback and the reply buffer from inside an effect.
pub fn streamFromHandler(handler: *vt.TerminalStream.Handler) *Stream {
    const inner: *vt.TerminalStream = @fieldParentPtr("handler", handler);
    return @fieldParentPtr("inner", inner);
}

/// Create a VT stream that applies escape sequences to `terminal`.
///
/// `continuation_max_bytes` caps the unfinished-sequence suffix the stream
/// tracks across feeds; zero disables tracking.
///
/// The bare constructor. `NewStreamWithOptions` is the usual way to make a
/// stream with any other setting, and `NewStreamWithConfig` the same from a
/// struct; most programs want neither and use `New`, which builds a terminal
/// and its stream together.
pub fn newStream(gpa: Allocator, terminal: *Terminal, continuation_max_bytes: usize) !*Stream {
    const self = try gpa.create(Stream);
    errdefer gpa.destroy(self);
    self.* = .{
        .inner = .init(.{
            .allocator = gpa,
            .handler = handler: {
                var value: vt.TerminalStream.Handler = .init(terminal);
                value.effects = Stream.effects();
                break :handler value;
            },
            .continuation_max_bytes = continuation_max_bytes,
        }),
        .gpa = gpa,
    };
    return self;
}

/// Destroys a stream created by `newStream`.
pub fn freeStream(self: *Stream, gpa: Allocator) void {
    @import("dnd.zig").dragClearItems(self);
    @import("dnd.zig").clearDroppedItems(self);
    self.drag_items.deinit(gpa);
    self.dropped_items.deinit(gpa);
    for (self.queue.items[self.queue_head..]) |event| event.deinit(gpa);
    self.queue.deinit(gpa);
    self.replies.deinit(gpa);
    if (self.current) |event| event.deinit(gpa);
    self.inner.deinit();
    gpa.destroy(self);
}

/// Result of a bounded parser feed. Consumed is valid even if Reached is false.
pub const FeedBoundary = extern struct {
    /// Bytes taken from the input. When `reached` is false this is all of
    /// them; otherwise it stops just past the sequence that ended at ground.
    consumed: usize,
    /// Whether the parser came back to ground within the input. False means
    /// the input ended mid-sequence and the rest is still pending.
    reached: bool,
};

/// The points in the byte stream `Stream.feedUntil` can stop at, as a set.
///
/// Each boundary is reached by exactly one byte, and the feed stops right
/// after it. `ground` is the exception: it is a state between sequences, a
/// safe point to insert output of your own, rather than a byte inside one.
/// SOS and PM strings report as APC, because the parser handles all three
/// the same way.
pub const FeedBoundaries = packed struct(u16) {
    /// The parser is not inside any escape sequence or partial UTF-8
    /// character.
    ground: bool = false,
    /// The byte that started an APC, SOS or PM string: `_`, `X` or `^` after
    /// ESC, or 0x9F, 0x98 or 0x9E.
    apc_start: bool = false,
    /// The byte that ended an APC, SOS or PM string.
    apc_end: bool = false,
    /// The byte that started a DCS string: `P` after ESC, or 0x90. The DCS
    /// header follows it.
    dcs_start: bool = false,
    /// The byte that ended a DCS string, in its header or its payload.
    dcs_end: bool = false,
    /// The byte that started an OSC string: `]` after ESC, or 0x9D.
    osc_start: bool = false,
    /// The byte that ended an OSC string, including one with a number the
    /// terminal does not know.
    osc_end: bool = false,
    _pad: u9 = 0,

    fn toGhostty(self: FeedBoundaries) vt.StreamBoundary.Set {
        var set: vt.StreamBoundary.Set = .empty;
        inline for (@typeInfo(vt.StreamBoundary).@"enum".field_names) |name| {
            if (@field(self, name)) set.insert(@field(vt.StreamBoundary, name));
        }
        return set;
    }

    fn fromGhostty(set: vt.StreamBoundary.Set) FeedBoundaries {
        var result: FeedBoundaries = .{};
        inline for (@typeInfo(vt.StreamBoundary).@"enum".field_names) |name| {
            @field(result, name) = set.contains(@field(vt.StreamBoundary, name));
        }
        return result;
    }
};

/// The kind of control string a `FeedStop` started or ended. `apc` covers SOS
/// and PM too.
pub const ControlString = enum(u8) { apc, dcs, osc };

/// How a control string started.
pub const ControlStringStart = enum(u8) {
    /// ESC followed by the introducer byte. Only that byte is counted in the
    /// stop's `consumed`, because the ESC may have arrived in an earlier feed.
    esc,
    /// A single 8-bit introducer, 0x9F, 0x98, 0x9E, 0x90 or 0x9D. At ground
    /// these bytes decode as UTF-8, so they only start a string inside
    /// another escape sequence.
    c1,
};

/// How a control string ended.
pub const ControlStringEnd = enum(u8) {
    /// ESC, the first byte of the terminator `ESC \`. The ESC is consumed and
    /// the byte after it is not.
    st_esc,
    /// 0x9C, the 8-bit terminator.
    st_c1,
    /// CAN (0x18) or SUB (0x1A) cut the string short.
    cancelled,
    /// Another 8-bit control byte cut the string short. It runs as a control
    /// or starts a sequence of its own; see the stop's `reached`.
    aborted,
    /// BEL (0x07). Only an OSC ends this way.
    bel,
};

/// Where `Stream.feedUntil` stopped and why.
///
/// The start fields are set when `reached` holds a string start, and the end
/// fields when it holds a string end; otherwise they are zero. One byte can
/// reach two boundaries: it can end a string and return to ground, or, inside
/// an APC or a DCS header, end one string with `aborted` and start another.
pub const FeedStop = extern struct {
    /// Bytes taken from the input, including the one that reached the
    /// boundary. Zero when the parser was already at ground and `ground` was
    /// asked for.
    consumed: usize,
    /// Every asked-for boundary the stopping byte reached.
    reached: FeedBoundaries,
    /// The kind of string that started.
    start_kind: ControlString = .apc,
    /// How the string started.
    start_introducer: ControlStringStart = .esc,
    /// The byte that started the string, such as `_`, `P`, `]` or 0x9F.
    start_byte: u8 = 0,
    /// The kind of string that ended.
    end_kind: ControlString = .apc,
    /// Why the string ended.
    end_reason: ControlStringEnd = .st_esc,
    /// The byte that ended the string, such as ESC, BEL or 0x9C.
    end_byte: u8 = 0,

    fn fromGhostty(stop: vt.StreamBoundary.Stop) FeedStop {
        var result: FeedStop = .{
            .consumed = stop.consumed,
            .reached = .fromGhostty(stop.reached),
        };
        if (stop.start) |start| {
            result.start_kind = common.mirror(ControlString, start.kind);
            result.start_introducer = common.mirror(ControlStringStart, start.introducer);
            result.start_byte = start.byte;
        }
        if (stop.end) |end| {
            result.end_kind = common.mirror(ControlString, end.kind);
            result.end_reason = common.mirror(ControlStringEnd, end.reason);
            result.end_byte = end.byte;
        }
        return result;
    }
};
