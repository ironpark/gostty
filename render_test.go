package gostty

import "testing"

// A frame is one Update plus one Cells crossing. Colors come back resolved:
// the palette lookup and the default foreground/background fill happen in Zig,
// so Go never carries a palette.
func TestRenderCells(t *testing.T) {
	term, stream := newStreamPair(t, 10, 3)

	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()

	feed(t, stream, "\x1b[31;1mhi\x1b[m\x1b[2;1mok")
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}

	rows := state.Rows()
	cols := state.Cols()
	if rows != 3 || cols != 10 {
		t.Fatalf("viewport = %dx%d, want 10x3", cols, rows)
	}

	n := state.CellCount()
	if n != uint(rows)*uint(cols) {
		t.Fatalf("CellCount = %d, want %d", n, uint(rows)*uint(cols))
	}

	cells := make([]RenderCell, n)
	written, err := state.Cells(cells)
	if err != nil {
		t.Fatalf("Cells: %v", err)
	}
	if written != n {
		t.Fatalf("Cells wrote %d, want %d", written, n)
	}

	if cells[0].Codepoint != 'h' || cells[1].Codepoint != 'i' {
		t.Errorf("row 0 = %q%q, want \"hi\"", cells[0].Codepoint, cells[1].Codepoint)
	}
	if !cells[0].Flags.Bold {
		t.Errorf("flags = %+v, want bold set", cells[0].Flags)
	}
	// Palette index 1 is red; the render state resolves it for us.
	if cells[0].Fg == cells[0].Bg {
		t.Errorf("fg %#06x should differ from bg %#06x", cells[0].Fg, cells[0].Bg)
	}

	// A cell past the text keeps the terminal's defaults.
	colors := state.Colors()
	if cells[5].Codepoint != 0 || cells[5].Fg != colors.Foreground {
		t.Errorf("blank cell = %+v, want empty with default fg %#06x", cells[5], colors.Foreground)
	}
}

// A short buffer is refused rather than truncated.
func TestRenderCellsShortBuffer(t *testing.T) {
	term, _ := newStreamPair(t, 10, 3)
	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	if _, err := state.Cells(make([]RenderCell, 4)); err == nil {
		t.Fatal("Cells into a short buffer succeeded, want an error")
	}
}

// The cursor is reported in viewport coordinates, and is absent when scrolled
// out of view.
func TestRenderCursor(t *testing.T) {
	term, stream := newStreamPair(t, 10, 3)
	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()

	feed(t, stream, "\x1b[2;4H")
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	cursor := state.Cursor()
	if !cursor.ViewportHasValue || cursor.X != 3 || cursor.Y != 1 {
		t.Errorf("Cursor() = %+v; want viewport position 3,1", cursor)
	}
	if visible := state.CursorVisible(); !visible {
		t.Errorf("CursorVisible() = %v; want true", visible)
	}
}

// A drag selection is set in viewport coordinates and shows up two ways: as the
// text through the screen, and as a per-cell flag through the render state.
func TestRenderSelection(t *testing.T) {
	term, stream := newStreamPair(t, 10, 3)
	feed(t, stream, "abcdef")

	screen := term.ActiveScreen()
	ok, err := screen.SelectRange(1, 0, 3, 0, false)
	if err != nil || !ok {
		t.Fatalf("SelectRange = %v, %v; want true, nil", ok, err)
	}

	text, ok, err := screen.SelectionString()
	if err != nil || !ok || text != "bcd" {
		t.Errorf("SelectionString = %q, %v, %v; want \"bcd\"", text, ok, err)
	}

	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	cells := make([]RenderCell, 30)
	if _, err := state.Cells(cells); err != nil {
		t.Fatalf("Cells: %v", err)
	}

	for x, want := range []bool{false, true, true, true, false, false} {
		if got := cells[x].Flags.Selected; got != want {
			t.Errorf("cell %d selected = %v, want %v", x, got, want)
		}
	}

	// Out of the viewport is a refusal, not a panic: that is what a drag
	// leaving the window looks like.
	if ok, err := screen.SelectRange(0, 0, 0, 99, false); err != nil || ok {
		t.Errorf("SelectRange past the viewport = %v, %v; want false, nil", ok, err)
	}
}

// A Hangul syllable occupies two columns: the cell carrying the codepoint is
// marked wide, and the one after it is a spacer the renderer must skip rather
// than draw.
func TestRenderWideCells(t *testing.T) {
	term, stream := newStreamPair(t, 10, 2)
	feed(t, stream, "안녕")

	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	cells := make([]RenderCell, 20)
	if _, err := state.Cells(cells); err != nil {
		t.Fatalf("Cells: %v", err)
	}

	want := []struct {
		codepoint rune
		wide      CellWidth
	}{
		{'안', CellWidthWide},
		{0, CellWidthSpacerTail},
		{'녕', CellWidthWide},
		{0, CellWidthSpacerTail},
		{0, CellWidthNarrow},
	}
	for i, w := range want {
		if got := rune(cells[i].Codepoint); got != w.codepoint {
			t.Errorf("cell %d codepoint = %q, want %q", i, got, w.codepoint)
		}
		if got := cells[i].Flags.Wide; got != w.wide {
			t.Errorf("cell %d wide = %v, want %v", i, got, w.wide)
		}
	}

	// The width the grid uses is the width the terminal assigns.
	if w, err := CodepointWidth('안'); err != nil || w != 2 {
		t.Errorf("CodepointWidth('안') = %d, %v; want 2", w, err)
	}
}

// The word boundaries a double click uses are the embedder's choice, not
// ghostty's: its own UI reads them from configuration.
var wordBoundaries = []rune{0, ' ', '\t', '\'', '"', '`', '|', ':', ';', ',', '(', ')', '[', ']', '{', '}', '<', '>', '$'}

// Word and line selection are what a double and triple click do. ghostty owns
// what a "word" and a "line" are -- soft wraps, whitespace trimming, semantic
// prompt boundaries -- and hands back the selection.
func TestSelectWordAndLine(t *testing.T) {
	term, stream := newStreamPair(t, 40, 3)
	feed(t, stream, "  hello world  ")

	screen := term.ActiveScreen()

	// Column 4 is inside "hello".
	ok, err := screen.SelectWord(4, 0, wordBoundaries)
	if err != nil || !ok {
		t.Fatalf("SelectWord = %v, %v; want true, nil", ok, err)
	}
	if text, ok, err := screen.SelectionString(); err != nil || !ok || text != "hello" {
		t.Errorf("word = %q, %v, %v; want \"hello\"", text, ok, err)
	}

	// A line selection covers both words and trims the surrounding blanks.
	ok, err = screen.SelectLine(4, 0)
	if err != nil || !ok {
		t.Fatalf("SelectLine = %v, %v; want true, nil", ok, err)
	}
	if text, ok, err := screen.SelectionString(); err != nil || !ok || text != "hello world" {
		t.Errorf("line = %q, %v, %v; want \"hello world\"", text, ok, err)
	}

	// A boundary character is a run of its own rather than nothing: double
	// clicking the gap selects the gap, which is what every terminal does.
	if ok, err := screen.SelectWord(0, 0, wordBoundaries); err != nil || !ok {
		t.Fatalf("SelectWord on a blank = %v, %v; want true, nil", ok, err)
	}
	// The text of that run comes back empty: ghostty trims trailing whitespace
	// when it dumps a region, and a run of blanks is all trailing whitespace.
	if text, _, err := screen.SelectionString(); err != nil || len(text) != 0 {
		t.Errorf("blank run = %q, %v; want empty", text, err)
	}

	// Past the viewport is a refusal rather than a panic.
	if ok, err := screen.SelectLine(0, 99); err != nil || ok {
		t.Errorf("SelectLine past the viewport = %v, %v; want false, nil", ok, err)
	}
}

// Output selection needs the shell to mark its prompts with OSC 133. Without
// the marks there is no block to find; with them the command's output comes
// back on its own.
func TestSelectOutput(t *testing.T) {
	term, stream := newStreamPair(t, 40, 6)

	screen := term.ActiveScreen()
	feed(t, stream, "plain text\r\n")
	if ok, err := screen.SelectOutput(0, 0); err != nil || ok {
		t.Errorf("SelectOutput without prompt marks = %v, %v; want false, nil", ok, err)
	}

	// A prompt, the command, then its output.
	feed(t, stream, "\x1b]133;A\x07$ \x1b]133;B\x07ls\x1b]133;C\x07\r\nout one\r\nout two\r\n\x1b]133;D\x07")
	ok, err := screen.SelectOutput(0, 2)
	if err != nil {
		t.Fatalf("SelectOutput: %v", err)
	}
	if !ok {
		t.Fatal("SelectOutput found no block on a marked output row")
	}
	text, _, err := screen.SelectionString()
	if err != nil {
		t.Fatalf("SelectionString: %v", err)
	}
	if got := text; got != "out one\nout two" {
		t.Errorf("output = %q, want %q", got, "out one\nout two")
	}
}

// Whether the viewport sits at the bottom is what decides if new output should
// scroll into view. ghostty takes the screen by value here, so it is reached
// through a wrapper.
func TestViewportIsBottom(t *testing.T) {
	term, stream := newStreamPair(t, 20, 3)
	screen := term.ActiveScreen()
	if bottom := screen.ViewportIsBottom(); !bottom {
		t.Errorf("a fresh screen reports %v; want true", bottom)
	}

	// Push rows into the scrollback, then look at them.
	feed(t, stream, "one\r\ntwo\r\nthree\r\nfour\r\nfive\r\n")
	term.ScrollViewport(ScrollViewportTop())
	if bottom := screen.ViewportIsBottom(); bottom {
		t.Errorf("after scrolling up, reports %v; want false", bottom)
	}
	term.ScrollViewport(ScrollViewportBottom())
	if bottom := screen.ViewportIsBottom(); !bottom {
		t.Errorf("after scrolling back, reports %v; want true", bottom)
	}
}

// The scrollback is a viewport position, not a pixel offset: scrolling moves
// what the render state hands back, so a renderer that draws the cells it is
// given follows the scrollback without tracking anything itself.
func TestRenderStateFollowsViewport(t *testing.T) {
	term, stream := newStreamPair(t, 20, 3)
	for _, line := range []string{"one", "two", "three", "four", "five"} {
		feed(t, stream, line+"\r\n")
	}
	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()

	topRow := func() string {
		t.Helper()
		if err := state.Update(term); err != nil {
			t.Fatalf("Update: %v", err)
		}
		n := state.CellCount()
		cells := make([]RenderCell, n)
		if _, err := state.Cells(cells); err != nil {
			t.Fatalf("Cells")
		}
		cols := state.Cols()
		var out []rune
		for _, cell := range cells[:cols] {
			if cell.Codepoint > ' ' {
				out = append(out, rune(cell.Codepoint))
			}
		}
		return string(out)
	}

	if got := topRow(); got != "four" {
		t.Errorf("top row at the bottom of the scrollback = %q, want %q", got, "four")
	}
	// A negative delta is up, which is the direction a wheel notch away from
	// the user means.
	term.ScrollViewport(ScrollViewportDelta(-1))
	if got := topRow(); got != "three" {
		t.Errorf("top row after scrolling up one = %q, want %q", got, "three")
	}
	term.ScrollViewport(ScrollViewportBottom())
	if got := topRow(); got != "four" {
		t.Errorf("top row after scrolling back to the bottom = %q, want %q", got, "four")
	}
}

// Dirty tracking: Update raises the flags, Clean lowers them, and a change
// to one row dirties that row alone.
func TestRenderDirtyRows(t *testing.T) {
	term, stream := newStreamPair(t, 10, 4)
	feed(t, stream, "one\r\ntwo\r\nthree")
	state, err := NewRenderState()
	if err != nil {
		t.Fatal(err)
	}
	defer state.Close()
	if err := state.Update(term); err != nil {
		t.Fatal(err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Errorf("first Update Dirty() = %v, want full", d)
	}
	state.Clean()
	if d := state.Dirty(); d != RenderDirtyClean {
		t.Errorf("after Clean Dirty() = %v", d)
	}

	feed(t, stream, "\x1b[2;1HTWO")
	if err := state.Update(term); err != nil {
		t.Fatal(err)
	}
	if d := state.Dirty(); d != RenderDirtyPartial {
		t.Errorf("Dirty() after one row changed = %v, want partial", d)
	}
	// Row 1 changed, and row 2 lost the cursor, which ghostty also counts.
	rows := make([]uint16, 4)
	n, err := state.DirtyRows(rows)
	if err != nil || n != 2 || rows[0] != 1 || rows[1] != 2 {
		t.Errorf("DirtyRows() = %v %v, %v; want [1 2]", n, rows[:n], err)
	}
	cells := make([]RenderCell, 10)
	if n, err := state.RowCells(1, cells); err != nil || n != 10 || cells[0].Codepoint != 'T' {
		t.Errorf("RowCells(1) = %v, first %q, %v", n, cells[0].Codepoint, err)
	}
	if n, err := state.RowCells(9, cells); err != nil || n != 0 {
		t.Errorf("RowCells off grid = %v, %v", n, err)
	}
	if _, err := state.RowCells(1, cells[:3]); err == nil {
		t.Error("RowCells with a short buffer returned no error")
	}
	state.Clean()
	if n, _ := state.DirtyRows(rows); n != 0 {
		t.Errorf("DirtyRows after Clean = %d", n)
	}
}

// The cursor state a renderer needs beyond its position: whether to blink it,
// whether to hide it because a password is being typed, and whether it is
// sitting on the tail of a wide character.
func TestRenderCursorState(t *testing.T) {
	term, stream := newStreamPair(t, 10, 3)
	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()

	// DECSCUSR 1 is a blinking block, 2 a steady one.
	feed(t, stream, "\x1b[1 q")
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	if blinking := state.CursorBlinking(); !blinking {
		t.Errorf("CursorBlinking() after DECSCUSR 1 = %v; want true", blinking)
	}
	feed(t, stream, "\x1b[2 q")
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	if blinking := state.CursorBlinking(); blinking {
		t.Errorf("CursorBlinking() after DECSCUSR 2 = %v; want false", blinking)
	}

	// Nothing has claimed a password field, and the cursor is on a narrow cell.
	if pw := state.CursorPasswordInput(); pw {
		t.Errorf("CursorPasswordInput() = %v; want false", pw)
	}
	cursor := state.Cursor()
	if !cursor.ViewportHasValue || cursor.WideTail {
		t.Errorf("Cursor() = %+v; want narrow cursor in viewport", cursor)
	}
}

// The cursor color comes off the snapshot rather than the terminal, so it
// matches the cells drawn beside it. Absent until something sets one.
func TestRenderCursorColor(t *testing.T) {
	term, stream := newStreamPair(t, 10, 3)
	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()

	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	colors := state.Colors()
	if colors.CursorHasValue {
		t.Fatalf("Colors() before cursor color is set = %+v", colors)
	}

	// OSC 12 sets the cursor color.
	feed(t, stream, "\x1b]12;#ff0000\x07")
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	colors = state.Colors()
	if !colors.CursorHasValue || colors.Cursor.Uint32() != 0xff0000 {
		t.Errorf("Colors() = %+v; want cursor 0xff0000", colors)
	}
}

// Changing palette entries, configured defaults, or dynamic OSC 10/11 default
// colors marks the next RenderState.Update full so cells re-resolve
// automatically. Invalidate forces the same full rebuild for any additional
// render state on the same terminal.
func TestRenderPaletteDirtyAndInvalidate(t *testing.T) {
	term, stream := newStreamPair(t, 10, 2)
	state, err := NewRenderState()
	if err != nil {
		t.Fatalf("NewRenderState: %v", err)
	}
	defer state.Close()

	// Print a red cell using palette index 1 and a default-colored cell.
	feed(t, stream, "\x1b[31mA\x1b[0mB")
	if err := state.Update(term); err != nil {
		t.Fatalf("Update: %v", err)
	}
	state.Clean()

	cells := make([]RenderCell, state.CellCount())

	// Direct palette override via SetPaletteColor / ResetPaletteColor.
	override := NewRGB(0xaa, 0xbb, 0xcc)
	term.SetPaletteColor(1, override)
	if err := state.Update(term); err != nil {
		t.Fatalf("Update after SetPaletteColor: %v", err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Fatalf("Dirty() after SetPaletteColor = %v, want full", d)
	}
	if _, err := state.Cells(cells); err != nil {
		t.Fatalf("Cells: %v", err)
	}
	if cells[0].Fg != override {
		t.Errorf("cell 0 Fg = %v, want %v", cells[0].Fg, override)
	}
	state.Clean()

	term.ResetPaletteColor(1)
	if err := state.Update(term); err != nil {
		t.Fatalf("Update after ResetPaletteColor: %v", err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Fatalf("Dirty() after ResetPaletteColor = %v, want full", d)
	}
	state.Clean()

	// Updating the default palette and resetting must mark the next Update full
	// and re-resolve the cell's foreground color.
	want := NewRGB(0x12, 0x34, 0x56)
	if err := term.SetDefaultPaletteColor(1, want); err != nil {
		t.Fatalf("SetDefaultPaletteColor: %v", err)
	}
	term.ResetPalette()
	if err := state.Update(term); err != nil {
		t.Fatalf("Update after palette change: %v", err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Fatalf("Dirty() after palette change = %v, want full", d)
	}
	if _, err := state.Cells(cells); err != nil {
		t.Fatalf("Cells: %v", err)
	}
	if cells[0].Fg != want {
		t.Errorf("cell 0 Fg = %v, want %v", cells[0].Fg, want)
	}
	state.Clean()

	term.ResetDefaultPalette()
	if err := state.Update(term); err != nil {
		t.Fatalf("Update after ResetDefaultPalette: %v", err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Fatalf("Dirty() after ResetDefaultPalette = %v, want full", d)
	}
	state.Clean()

	// Configured default foreground/background setters mark dirty full.
	defBg := NewRGB(0x01, 0x02, 0x03)
	defFg := NewRGB(0xfe, 0xfd, 0xfc)
	term.SetDefaultBackgroundColor(defBg)
	if err := state.Update(term); err != nil {
		t.Fatalf("Update after SetDefaultBackgroundColor: %v", err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Fatalf("Dirty() after SetDefaultBackgroundColor = %v, want full", d)
	}
	state.Clean()

	term.SetDefaultForegroundColor(defFg)
	if err := state.Update(term); err != nil {
		t.Fatalf("Update after SetDefaultForegroundColor: %v", err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Fatalf("Dirty() after SetDefaultForegroundColor = %v, want full", d)
	}
	if _, err := state.Cells(cells); err != nil {
		t.Fatalf("Cells: %v", err)
	}
	if cells[1].Bg != defBg || cells[1].Fg != defFg {
		t.Errorf("cell 1 colors = (%v, %v), want (%v, %v)", cells[1].Fg, cells[1].Bg, defFg, defBg)
	}
	state.Clean()

	// Dynamic OSC 10 / OSC 11 default color changes from the program must also
	// raise Dirty() to RenderDirtyFull so partial-redraw renderers re-read
	// cells with the newly resolved defaults.
	feed(t, stream, "\x1b]10;#112233\x07\x1b]11;#445566\x07")
	if err := state.Update(term); err != nil {
		t.Fatalf("Update after OSC 10/11: %v", err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Fatalf("Dirty() after OSC 10/11 = %v, want full", d)
	}
	if _, err := state.Cells(cells); err != nil {
		t.Fatalf("Cells after OSC 10/11: %v", err)
	}
	if cells[1].Fg != NewRGB(0x11, 0x22, 0x33) || cells[1].Bg != NewRGB(0x44, 0x55, 0x66) {
		t.Errorf("cell 1 after OSC 10/11 = (%v, %v), want (#112233, #445566)", cells[1].Fg, cells[1].Bg)
	}
	state.Clean()

	// Invalidate forces a full rebuild on the next Update even when the
	// terminal itself has not changed, and keeps the empty state coherent.
	state.Invalidate()
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Fatalf("Dirty() right after Invalidate = %v, want full", d)
	}
	if state.Rows() != 0 || state.Cols() != 0 || state.ImagePlacementCount() != 0 {
		t.Errorf("invalidated state not coherently empty: rows=%d cols=%d imgs=%d", state.Rows(), state.Cols(), state.ImagePlacementCount())
	}
	if err := state.Update(term); err != nil {
		t.Fatalf("Update after Invalidate: %v", err)
	}
	if d := state.Dirty(); d != RenderDirtyFull {
		t.Errorf("Dirty() after Update following Invalidate = %v, want full", d)
	}
	if state.Rows() != 2 || state.Cols() != 10 {
		t.Errorf("dimensions after Invalidate+Update = %dx%d, want 10x2", state.Cols(), state.Rows())
	}
}
