//! One frame of the viewport, flattened for a renderer.
//!
//! `RenderState` is ghostty's own dirty-tracking snapshot, bound as a handle.
//! What is added here is the flat `RenderCell` array a frame crosses the
//! boundary as, with palette indices resolved and defaults filled in so Go
//! never carries a palette.
const std = @import("std");
const vt = @import("ghostty_vt");
const common = @import("common.zig");
const kitty = @import("kitty.zig");

const Allocator = std.mem.Allocator;
const Terminal = common.Terminal;
const RGB = common.RGB;
const packColor = common.packColor;
const Underline = common.Underline;

// -- Rendering -------------------------------------------------------------
//
// ghostty ships `RenderState` for exactly this: a stateful, dirty-tracking
// snapshot of the viewport built for renderers. It is bound as a handle, and
// the viewport is handed to Go as one flat array of `RenderCell` so a frame
// costs a single crossing.

pub const RenderState = vt.RenderState;

/// How wide a cell is, and whether it is a spacer another cell owns.
pub const CellWidth = vt.page.Cell.Wide;

/// Everything about a cell that is not a codepoint or a color.
///
/// A `packed struct` rather than a hand-packed integer: the bit layout is
/// ghostty's and Go should not have to know it. zigo mirrors the fields and
/// still passes one `u32` across the boundary.
pub const CellFlags = packed struct(u32) {
    bold: bool = false,
    italic: bool = false,
    faint: bool = false,
    blink: bool = false,
    inverse: bool = false,
    invisible: bool = false,
    strikethrough: bool = false,
    overline: bool = false,
    underline: Underline = .none,
    /// Narrow, wide, or a spacer the renderer should skip.
    wide: CellWidth = .narrow,
    /// Whether the cell falls inside the screen's selection.
    selected: bool = false,
    /// Whether the base codepoint has combining marks or other grapheme data.
    /// A renderer can skip `renderGraphemes` for the common single-codepoint case.
    has_grapheme: bool = false,
    _pad: u17 = 0,
};

/// One cell of the viewport, flattened for the C ABI.
///
/// Colors are already resolved: palette indices are looked up in the render
/// state's palette and defaults are filled in from the terminal's own
/// foreground and background, so Go never has to carry a palette. `inverse`
/// is applied here too, for the same reason.
pub const RenderCell = extern struct {
    /// The cell's codepoint, or 0 for an empty cell. Only the first codepoint
    /// of a grapheme cluster; combining marks are not carried across.
    codepoint: u32,
    /// Foreground, already resolved: palette indices and
    /// defaults are looked up, so this is the colour to paint with.
    fg: RGB,
    /// Background, resolved the same way as `fg`.
    bg: RGB,
    /// Style bits for this cell -- bold, underline, selection and the rest.
    flags: CellFlags,
};

/// An empty render state, filled by the first `RenderState.update`. Returned
/// by value so zigo boxes it and `RenderState.deinit` frees it; ghostty spells
/// the empty state as a constant, which has no function to bind.
pub fn newRenderState() RenderState {
    return .empty;
}

/// Snapshot `t`'s viewport into `self`.
///
/// Wraps ghostty's `RenderState.update` so dynamic default foreground or
/// background changes (OSC 10/11/110/111) also raise `dirty` to `.full`:
/// `RenderCell` bakes the resolved defaults into every cell, and ghostty
/// updates `colors` without marking rows dirty when only those defaults move.
pub fn renderUpdate(self: *RenderState, gpa: Allocator, t: *Terminal) !void {
    const prev_fg = self.colors.foreground;
    const prev_bg = self.colors.background;
    try self.update(gpa, t);
    if (!std.meta.eql(prev_fg, self.colors.foreground) or
        !std.meta.eql(prev_bg, self.colors.background))
    {
        self.dirty = .full;
    }
}

/// How many `RenderCell`s `renderCells` needs: `rows * cols`.
pub fn renderCellCount(self: *RenderState) usize {
    return @as(usize, self.rows) * @as(usize, self.cols);
}

/// Flatten the viewport into `dst`, row-major from the top, and report how
/// many cells were written.
pub fn renderCells(self: *RenderState, dst: []RenderCell) !usize {
    const width: usize = self.cols;
    const total = @as(usize, self.rows) * width;
    if (dst.len < total) return error.NoSpaceLeft;
    const defaults = rowDefaults(self);
    for (0..self.rows) |y| fillRow(self, defaults, y, dst[y * width .. (y + 1) * width]);
    return total;
}

/// Flatten one viewport row into `dst` and report how many cells were
/// written: `cols`, or zero for a row off the grid. For a renderer that
/// redraws only the rows `renderDirtyRows` names.
pub fn renderRowCells(self: *RenderState, y: u16, dst: []RenderCell) !usize {
    if (y >= self.rows) return 0;
    const width: usize = self.cols;
    if (dst.len < width) return error.NoSpaceLeft;
    fillRow(self, rowDefaults(self), y, dst[0..width]);
    return width;
}

/// What every cell of a frame starts from: the colors the terminal falls back
/// to, resolved once per frame rather than once per row.
const RowDefaults = struct { fg: RGB, bg: RGB };

fn rowDefaults(self: *RenderState) RowDefaults {
    return .{
        .fg = packColor(self.colors.foreground),
        .bg = packColor(self.colors.background),
    };
}

fn fillRow(self: *RenderState, defaults: RowDefaults, y: usize, dst: []RenderCell) void {
    const row = self.row_data.items(.cells)[y];
    const raw = row.items(.raw);
    const styles = row.items(.style);
    const n = @min(raw.len, dst.len);
    for (raw[0..n], styles[0..n], dst[0..n]) |cell, style, *out| {
        out.* = .{
            .codepoint = 0,
            .fg = defaults.fg,
            .bg = defaults.bg,
            .flags = .{
                .wide = cell.wide,
                .has_grapheme = cell.content_tag == .codepoint_grapheme,
            },
        };

        switch (cell.content_tag) {
            .codepoint, .codepoint_grapheme => out.codepoint = cell.content.codepoint.data,
            // A cell with no text but a background color; the color is in
            // the cell itself rather than the style map.
            .bg_color_palette => out.bg = packColor(self.colors.palette[cell.content.color_palette.data]),
            .bg_color_rgb => out.bg = packColor(.{
                .r = cell.content.color_rgb.r,
                .g = cell.content.color_rgb.g,
                .b = cell.content.color_rgb.b,
            }),
        }

        // `style` is only meaningful when the cell carries a style id;
        // the default-styled cells keep the defaults filled in above.
        if (cell.style_id != 0) {
            if (resolveColor(self, style.fg_color)) |c| out.fg = c;
            if (resolveColor(self, style.bg_color)) |c| out.bg = c;
            out.flags = mergeFlags(out.flags, style.flags);
            if (style.flags.inverse) {
                const tmp = out.fg;
                out.fg = out.bg;
                out.bg = tmp;
            }
        }
    }

    // The selection is one span per row, so mark it in one pass over the span
    // rather than testing every cell against it.
    if (self.row_data.items(.selection)[y]) |range| {
        const end = @min(@as(usize, range[1]) + 1, n);
        if (range[0] < end) for (dst[range[0]..end]) |*out| {
            out.flags.selected = true;
        };
    }
}

/// How much of the render state changed since it was last cleaned.
pub const RenderDirty = enum(u8) {
    /// Nothing: a renderer can skip the frame.
    clean,
    /// Some rows; `renderDirtyRows` names them.
    partial,
    /// Everything: colors or dimensions changed, so every row needs drawing.
    full,
};

/// What changed since `RenderState.clean`. `RenderState.update` raises this;
/// nothing lowers it but `clean`.
pub fn renderDirty(self: *RenderState) RenderDirty {
    return switch (self.dirty) {
        .false => .clean,
        .partial => .partial,
        .full => .full,
    };
}

/// Discard the cached frame so the next `update` rebuilds every row and
/// re-snapshots the palette and colors, without freeing internal buffers.
/// Until the next `update`, `dirty` is `full` and `rows`/`cols` are zero.
pub fn renderInvalidate(self: *RenderState) void {
    self.rows = 0;
    self.cols = 0;
    self.dirty = .full;
}

/// Write the indexes of the dirty viewport rows into `dst`, top to bottom,
/// and report how many there are. `error.NoSpaceLeft` if `dst` is shorter
/// than that; size it to `rows`.
pub fn renderDirtyRows(self: *RenderState, dst: []u16) !usize {
    var n: usize = 0;
    for (self.row_data.items(.dirty)[0..self.rows], 0..) |dirty, y| {
        if (!dirty) continue;
        if (n >= dst.len) return error.NoSpaceLeft;
        dst[n] = @intCast(y);
        n += 1;
    }
    return n;
}

/// The codepoints of the cell at viewport `x`, `y`: the base codepoint
/// followed by any combining marks or ZWJ sequence members, which
/// `RenderCell.codepoint` alone drops. Copies them into `dst` and returns
/// how many were written; zero for an empty cell or a position off the grid.
/// `error.NoSpaceLeft` if `dst` is shorter than the cluster.
pub fn renderGraphemes(self: *RenderState, x: u16, y: u16, dst: []u32) !usize {
    if (x >= self.cols or y >= self.rows) return 0;
    const cells = self.row_data.items(.cells)[y];
    const cell = cells.items(.raw)[x];
    switch (cell.content_tag) {
        .codepoint => {
            // A blank cell is a codepoint of zero, the same rule `renderCells`
            // applies.
            if (cell.content.codepoint.data == 0) return 0;
            if (dst.len < 1) return error.NoSpaceLeft;
            dst[0] = cell.content.codepoint.data;
            return 1;
        },
        .codepoint_grapheme => {
            const extra = cells.items(.grapheme)[x];
            if (dst.len < 1 + extra.len) return error.NoSpaceLeft;
            dst[0] = cell.content.codepoint.data;
            for (dst[1 .. 1 + extra.len], extra) |*out, cp| out.* = cp;
            return 1 + extra.len;
        },
        else => return 0,
    }
}

/// The OSC 8 hyperlink under viewport `x`, `y`, or null when the cell has
/// none. Valid only until the terminal changes: like ghostty's own
/// `linkCells`, this reads page memory through the pins `RenderState.update`
/// captured, so call it right after an update.
pub fn renderHyperlinkAt(self: *RenderState, gpa: Allocator, x: u16, y: u16) !?[]const u8 {
    if (x >= self.cols or y >= self.rows) return null;
    const pin = self.row_data.items(.pin)[y];
    const pg = pin.node.page();
    const rac = pg.getRowAndCell(x, pin.y);
    if (!rac.cell.hyperlink) return null;
    const id = pg.lookupHyperlink(rac.cell) orelse return null;
    const entry = pg.hyperlink_set.get(pg.memory, id);
    return try gpa.dupe(u8, entry.uri.slice(pg.memory));
}

fn resolveColor(self: *RenderState, c: vt.Style.Color) ?RGB {
    return switch (c.value()) {
        .none => null,
        .palette => |i| packColor(self.colors.palette[i]),
        .rgb => |v| packColor(v),
    };
}

/// Fold ghostty's style flags into ours, leaving the fields this binding owns
/// (`wide`, `selected`) as they were.
pub fn mergeFlags(out: CellFlags, f: anytype) CellFlags {
    var merged = out;
    merged.bold = f.bold;
    merged.italic = f.italic;
    merged.faint = f.faint;
    merged.blink = f.blink;
    merged.inverse = f.inverse;
    merged.invisible = f.invisible;
    merged.strikethrough = f.strikethrough;
    merged.overline = f.overline;
    merged.underline = f.underline;
    return merged;
}

/// Cursor metadata copied from one render snapshot. Coordinates and wide_tail
/// are meaningful only when viewport_has_value is true.
pub const RenderCursor = packed struct(u64) {
    x: u16 = 0,
    y: u16 = 0,
    viewport_has_value: bool = false,
    wide_tail: bool = false,
    visible: bool = false,
    blinking: bool = false,
    password_input: bool = false,
    style: common.CursorStyle = .block,
    _pad: u25 = 0,
};

/// Resolved frame colors. Cursor is meaningful only when
/// cursor_has_value is true. Palette reads remain on Terminal.
pub const RenderColors = extern struct {
    /// The terminal's default background, after any OSC 11 the program set.
    /// What an unstyled cell should be painted with.
    background: RGB,
    /// The default foreground, after any OSC 10.
    foreground: RGB,
    /// The cursor colour, meaningful only when `cursor_has_value` is set.
    cursor: RGB,
    /// Whether the program set a cursor colour at all. When false the cursor
    /// is the embedder's to colour, conventionally with `foreground`.
    cursor_has_value: bool,
};

/// Copy all cursor metadata in one boundary crossing. Reading this value does
/// not touch the terminal; serialize reads with Update and Close on this state.
pub fn renderCursor(self: *RenderState) RenderCursor {
    var result: RenderCursor = .{
        .visible = self.cursor.visible,
        .blinking = self.cursor.blinking,
        .password_input = self.cursor.password_input,
        .style = self.cursor.visual_style,
    };
    if (self.cursor.viewport) |vp| {
        result.x = vp.x;
        result.y = vp.y;
        result.viewport_has_value = true;
        result.wide_tail = vp.wide_tail;
    }
    return result;
}

/// Copy the resolved colors of this frame in one boundary crossing.
pub fn renderColors(self: *RenderState) RenderColors {
    return .{
        .background = packColor(self.colors.background),
        .foreground = packColor(self.colors.foreground),
        .cursor = if (self.colors.cursor) |color| packColor(color) else .{ .r = 0, .g = 0, .b = 0 },
        .cursor_has_value = self.colors.cursor != null,
    };
}

// -- Images ----------------------------------------------------------------
//
// `update` also finds every image to draw in the captured rows: placements at
// a cell, placements relative to another one, and the runs of Kitty unicode
// placeholder cells, which only the cells can place. Each comes out as one
// rectangle to draw, the same shape whatever placed it.

/// How a Kitty graphics placement in a `RenderImagePlacement` was placed.
pub const RenderImageKind = enum(u8) {
    /// One run of neighboring unicode placeholder cells in a single row. Its
    /// `rows` is always 1 and its `z` always -1, in `below_text`.
    virtual,
    /// Positioned relative to another placement, which is a virtual or fixed
    /// one, possibly through a chain of other relative ones.
    relative,
    /// At a cell on the screen, scrolling with the text around it. Reported at
    /// full size when any part of it is captured, so it may need clipping.
    fixed,
};

/// One rectangle of one image to draw.
///
/// Draw the `source_*` rectangle of the image `width` by `height` pixels in
/// size, with its top-left corner at `x * cell_width + offset_x`,
/// `y * cell_height + offset_y` from the top-left of the viewport. Every
/// placement comes from the Kitty graphics protocol, so fetch the pixels with
/// `kittyImage` and `kittyImageData` by `image_id`.
pub const RenderImagePlacement = extern struct {
    /// The generation of the image's pixels when the placement was found. A
    /// texture cached for this image and generation is still current.
    image_generation: u64,
    /// The image to draw.
    image_id: u32,
    /// The placement ID, or zero when there is none. For a virtual run it is
    /// the one the placeholder cells ask for.
    placement_id: u32,
    /// The column of the top-left cell, 0 at the left of the viewport. Can be
    /// negative for a placement that starts off the left edge.
    x: i32,
    /// The row of the top-left cell, 0 at the top of the viewport. Negative
    /// above it, for overscan rows or a placement that starts above the
    /// captured rows.
    y: i32,
    /// How many columns of cells the placement covers.
    cols: u32,
    /// How many rows of cells the placement covers.
    rows: u32,
    /// Where the image starts within the top-left cell, in pixels. A virtual
    /// run centers an image that does not fill its cells, so this can be more
    /// than one cell.
    offset_x: u32,
    /// The vertical half of `offset_x`.
    offset_y: u32,
    /// The width to draw the image at, in pixels.
    width: u32,
    /// The height to draw the image at, in pixels.
    height: u32,
    /// The left edge of the part of the image to draw, in image pixels.
    source_x: u32,
    /// The top edge of that part, in image pixels.
    source_y: u32,
    /// The width of that part, in image pixels.
    source_width: u32,
    /// The height of that part, in image pixels.
    source_height: u32,
    /// The z-index, which orders images within a layer, lowest first.
    z: i32,
    /// The band to draw the image in, relative to backgrounds and text.
    layer: kitty.KittyLayer,
    /// How the placement was placed.
    kind: RenderImageKind,
    /// Padding so the struct's layout matches across the C ABI. Not data.
    _pad: u16 = 0,
};

/// How many placements `renderImagePlacements` will write.
pub fn renderImagePlacementCount(self: *RenderState) usize {
    if (self.rows == 0 or self.cols == 0) return 0;
    var it = self.imagePlacementIterator();
    var count: usize = 0;
    while (it.next()) |_| count += 1;
    return count;
}

/// Copy the image placements the last `update` found into `dst`, in the order
/// to draw them -- by layer, then by z -- and report how many.
///
/// Draw images in `below_background` before the cell backgrounds, those in
/// `below_text` before the text, and those in `above_text` after it. Do not
/// also draw the placements of a `KittyImages` snapshot, or images are drawn
/// twice.
pub fn renderImagePlacements(self: *RenderState, dst: []RenderImagePlacement) !usize {
    if (self.rows == 0 or self.cols == 0) return 0;
    var it = self.imagePlacementIterator();
    var n: usize = 0;
    while (it.next()) |placement| : (n += 1) {
        if (n >= dst.len) return error.NoSpaceLeft;
        const info = switch (placement.protocol) {
            .kitty => |info| info,
        };
        dst[n] = .{
            .image_generation = placement.image_generation,
            .image_id = placement.image_id,
            .placement_id = info.placement_id,
            .x = placement.x,
            .y = placement.y,
            .cols = placement.cols,
            .rows = placement.rows,
            .offset_x = placement.offset_x,
            .offset_y = placement.offset_y,
            .width = placement.width,
            .height = placement.height,
            .source_x = placement.source_x,
            .source_y = placement.source_y,
            .source_width = placement.source_width,
            .source_height = placement.source_height,
            .z = placement.z,
            .layer = switch (placement.layer) {
                .below_background => .below_bg,
                .below_text => .below_text,
                .above_text => .above_text,
            },
            .kind = common.mirror(RenderImageKind, info.kind),
        };
    }
    // ghostty hands placeholder runs over first and the rest after, which is
    // not an order to draw in. The sort is stable, so equal z keeps that order.
    std.mem.sort(RenderImagePlacement, dst[0..n], {}, struct {
        fn lessThan(_: void, a: RenderImagePlacement, b: RenderImagePlacement) bool {
            if (a.layer != b.layer) return @backingInt(a.layer) < @backingInt(b.layer);
            return a.z < b.z;
        }
    }.lessThan);
    return n;
}

/// A value that changes whenever an `update` changes the placements
/// `renderImagePlacements` would write. Equal to the value from the last read
/// means the list is unchanged and the draw list built from it still holds.
/// Compare for equality only: it wraps. Per-image pixel changes are
/// `image_generation` on each placement.
pub fn renderImagePlacementsGeneration(self: *RenderState) u64 {
    return self.imagePlacementsGeneration();
}
