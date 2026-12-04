package input_test

import (
	"bytes"
	"errors"
	"strings"
	"testing"

	"github.com/ironpark/gostty"
	"github.com/ironpark/gostty/input"
)

// Local copies of the terminal helpers: these tests live in their own package.

func newTerm(t *testing.T, cols, rows uint16) *gostty.Terminal {
	t.Helper()
	term, err := gostty.NewTerminal(cols, rows)
	if err != nil {
		t.Fatalf("NewTerminal: %v", err)
	}
	t.Cleanup(func() { term.Close() })
	return term
}

func newStreamPair(t *testing.T, cols, rows uint16) (*gostty.Terminal, *gostty.Stream) {
	t.Helper()
	term, err := gostty.NewTerminal(cols, rows)
	if err != nil {
		t.Fatalf("NewTerminal: %v", err)
	}
	stream, err := term.NewStream(0)
	if err != nil {
		term.Close()
		t.Fatalf("NewStream: %v", err)
	}
	t.Cleanup(func() {
		stream.Close()
		term.Close()
	})
	return term, stream
}

func feed(t *testing.T, s *gostty.Stream, data string) {
	t.Helper()
	if _, err := s.Write([]byte(data)); err != nil {
		t.Fatalf("Write(%q): %v", data, err)
	}
}

func screen(t *testing.T, term *gostty.Terminal) string {
	t.Helper()
	got, err := term.PlainString()
	if err != nil {
		t.Fatalf("PlainString: %v", err)
	}
	return strings.TrimRight(string(got), "\n")
}

func encodeKey(t *testing.T, term *gostty.Terminal, ev input.KeyEvent, utf8 string) string {
	t.Helper()
	var buf bytes.Buffer
	if err := input.EncodeKey(&buf, term, ev, utf8); err != nil {
		t.Fatalf("input.EncodeKey: %v", err)
	}
	return buf.String()
}

func TestEncodePlainText(t *testing.T) {
	term := newTerm(t, 20, 3)
	ev := input.KeyEvent{Key: input.KeyKeyA}
	if got, want := encodeKey(t, term, ev, "a"), "a"; got != want {
		t.Errorf("encoded %q, want %q", got, want)
	}
}

func TestEncodeCtrlKey(t *testing.T) {
	term := newTerm(t, 20, 3)
	ev := input.KeyEvent{Key: input.KeyKeyC, Mods: input.KeyMods{Ctrl: true}}
	// ctrl+c is 0x03.
	if got, want := encodeKey(t, term, ev, ""), "\x03"; got != want {
		t.Errorf("encoded %q, want %q", got, want)
	}
}

func TestEncodeEnter(t *testing.T) {
	term := newTerm(t, 20, 3)
	if got, want := encodeKey(t, term, input.KeyEvent{Key: input.KeyEnter}, ""), "\r"; got != want {
		t.Errorf("encoded %q, want %q", got, want)
	}
}

// DECCKM (mode 1) switches the arrow keys between CSI and SS3 forms, so the
// encoding has to follow the terminal's current state.
func TestEncodeArrowFollowsCursorKeyMode(t *testing.T) {
	term, stream := newStreamPair(t, 20, 3)
	ev := input.KeyEvent{Key: input.KeyArrowUp}

	if got, want := encodeKey(t, term, ev, ""), "\x1b[A"; got != want {
		t.Errorf("normal mode encoded %q, want %q", got, want)
	}

	feed(t, stream, "\x1b[?1h") // DECCKM on
	if got, want := encodeKey(t, term, ev, ""), "\x1bOA"; got != want {
		t.Errorf("application mode encoded %q, want %q", got, want)
	}
}

// The zero KeyEvent is a press of no key: the event is a value, so a caller
// builds a fresh one per press instead of resetting a handle.
func TestKeyEventZeroValue(t *testing.T) {
	term := newTerm(t, 20, 3)
	if got := encodeKey(t, term, input.KeyEvent{}, ""); got != "" {
		t.Errorf("zero event encoded %q, want nothing", got)
	}
	if got, want := encodeKey(t, term, input.KeyEvent{Key: input.KeyEnter}, ""), "\r"; got != want {
		t.Errorf("encoded %q, want %q", got, want)
	}
}

func TestEncodeFocus(t *testing.T) {
	for _, tc := range []struct {
		event input.FocusEvent
		want  string
	}{
		{input.FocusEventGained, "\x1b[I"},
		{input.FocusEventLost, "\x1b[O"},
	} {
		var buf bytes.Buffer
		if err := input.EncodeFocus(&buf, tc.event); err != nil {
			t.Fatalf("input.EncodeFocus(%v): %v", tc.event, err)
		}
		if buf.String() != tc.want {
			t.Errorf("input.EncodeFocus(%v) = %q, want %q", tc.event, buf.String(), tc.want)
		}
	}
}

func TestIsSafePaste(t *testing.T) {
	if !input.IsSafePaste([]byte("plain text")) {
		t.Error("plain text reported unsafe")
	}
	if input.IsSafePaste([]byte("two\nlines")) {
		t.Error("text with a newline reported safe")
	}
	if input.IsSafePaste([]byte("escape \x1b[201~ hatch")) {
		t.Error("text with a bracketed-paste terminator reported safe")
	}
}

// Bracketed paste mode (2004) wraps the payload; without it the bytes go
// through untouched.
func TestEncodePasteFollowsBracketedMode(t *testing.T) {
	term, stream := newStreamPair(t, 20, 3)

	var plain bytes.Buffer
	if err := input.EncodePaste(&plain, term, []byte("hello")); err != nil {
		t.Fatalf("input.EncodePaste: %v", err)
	}
	if got, want := plain.String(), "hello"; got != want {
		t.Errorf("unbracketed paste = %q, want %q", got, want)
	}

	feed(t, stream, "\x1b[?2004h")
	var bracketed bytes.Buffer
	if err := input.EncodePaste(&bracketed, term, []byte("hello")); err != nil {
		t.Fatalf("input.EncodePaste: %v", err)
	}
	if got, want := bracketed.String(), "\x1b[200~hello\x1b[201~"; got != want {
		t.Errorf("bracketed paste = %q, want %q", got, want)
	}
}

// A key event round-trips through the terminal it targets.
func TestKeyEventThroughStream(t *testing.T) {
	term, stream := newStreamPair(t, 20, 3)
	var buf bytes.Buffer
	if err := input.EncodeKey(&buf, term, input.KeyEvent{Key: input.KeyKeyH}, "h"); err != nil {
		t.Fatalf("input.EncodeKey: %v", err)
	}
	feed(t, stream, buf.String())

	if got, want := screen(t, term), "h"; got != want {
		t.Errorf("screen = %q, want %q", got, want)
	}
}

// A 10x20 pixel cell with no padding, so pixel (x, y) is cell (x/10, y/20).
var testSize = input.RenderSize{
	ScreenWidth:  800,
	ScreenHeight: 480,
	CellWidth:    10,
	CellHeight:   20,
}

func encodeMouse(t *testing.T, term *gostty.Terminal, ev input.MouseEvent, pressed bool) string {
	t.Helper()
	var buf bytes.Buffer
	if err := input.EncodeMouse(&buf, term, ev, testSize, pressed); err != nil {
		t.Fatalf("input.EncodeMouse: %v", err)
	}
	return buf.String()
}

// Nothing is reported until the program turns mouse tracking on.
func TestEncodeMouseSilentWithoutTracking(t *testing.T) {
	term, _ := newStreamPair(t, 80, 24)
	ev := input.MouseEvent{Action: input.MouseActionPress, Button: input.MouseButtonLeft, HasButton: true}
	if got := encodeMouse(t, term, ev, true); got != "" {
		t.Errorf("encoded %q with tracking off, want nothing", got)
	}
}

// Mode 1000 turns on button tracking; mode 1006 selects the SGR format.
func TestEncodeMouseSGR(t *testing.T) {
	term, stream := newStreamPair(t, 80, 24)
	feed(t, stream, "\x1b[?1000h\x1b[?1006h")

	// Pixel (25, 45) with a 10x20 cell is column 3, row 3 one-based.
	ev := input.MouseEvent{Action: input.MouseActionPress, Button: input.MouseButtonLeft, HasButton: true, X: 25, Y: 45}
	if got, want := encodeMouse(t, term, ev, true), "\x1b[<0;3;3M"; got != want {
		t.Errorf("press encoded %q, want %q", got, want)
	}

	ev.Action = input.MouseActionRelease
	if got, want := encodeMouse(t, term, ev, false), "\x1b[<0;3;3m"; got != want {
		t.Errorf("release encoded %q, want %q", got, want)
	}
}

// The button and modifier bits land in the same field.
func TestEncodeMouseModifiers(t *testing.T) {
	term, stream := newStreamPair(t, 80, 24)
	feed(t, stream, "\x1b[?1000h\x1b[?1006h")

	ev := input.MouseEvent{
		Action:    input.MouseActionPress,
		Button:    input.MouseButtonRight,
		HasButton: true,
		Mods:      input.KeyMods{Shift: true},
	}
	// Right button is 2, shift adds 4.
	if got, want := encodeMouse(t, term, ev, true), "\x1b[<6;1;1M"; got != want {
		t.Errorf("encoded %q, want %q", got, want)
	}
}

// A motion event with no held button leaves HasButton clear; the button
// field is then ignored.
func TestEncodeMouseMotionWithoutButton(t *testing.T) {
	term, stream := newStreamPair(t, 80, 24)
	feed(t, stream, "\x1b[?1003h\x1b[?1006h")

	ev := input.MouseEvent{Action: input.MouseActionMotion, Button: input.MouseButtonRight, X: 25, Y: 45}
	// Motion with no button is 35 in the SGR encoding.
	if got, want := encodeMouse(t, term, ev, false), "\x1b[<35;3;3M"; got != want {
		t.Errorf("encoded %q, want %q", got, want)
	}
}

func TestEncodeIntoZeroCallback(t *testing.T) {
	term, stream := newStreamPair(t, 80, 24)
	feed(t, stream, "\x1b[?1000h\x1b[?1006h")

	var dst [64]byte

	n, err := input.EncodeKeyInto(dst[:], term, input.KeyEvent{Key: input.KeyKeyA, Mods: input.KeyMods{Ctrl: true}}, "")
	if err != nil || string(dst[:n]) != "\x01" {
		t.Fatalf("EncodeKeyInto(Ctrl+A) = %q, %v; want %q", dst[:n], err, "\x01")
	}
	if _, err := input.EncodeKeyInto(dst[:0], term, input.KeyEvent{Key: input.KeyKeyA}, "a"); !errors.Is(err, input.ErrNoSpaceLeft) {
		t.Errorf("EncodeKeyInto short buf err = %v, want ErrNoSpaceLeft", err)
	}

	ev := input.MouseEvent{Action: input.MouseActionPress, Button: input.MouseButtonLeft, HasButton: true, X: 25, Y: 45}
	n, err = input.EncodeMouseInto(dst[:], term, ev, testSize, true)
	if err != nil || string(dst[:n]) != "\x1b[<0;3;3M" {
		t.Fatalf("EncodeMouseInto = %q, %v; want %q", dst[:n], err, "\x1b[<0;3;3M")
	}
	if _, err := input.EncodeMouseInto(dst[:2], term, ev, testSize, true); !errors.Is(err, input.ErrNoSpaceLeft) {
		t.Errorf("EncodeMouseInto short buf err = %v, want ErrNoSpaceLeft", err)
	}

	n, err = input.EncodeFocusInto(dst[:], input.FocusEventGained)
	if err != nil || string(dst[:n]) != "\x1b[I" {
		t.Fatalf("EncodeFocusInto(Gained) = %q, %v; want %q", dst[:n], err, "\x1b[I")
	}
	if _, err := input.EncodeFocusInto(dst[:2], input.FocusEventLost); !errors.Is(err, input.ErrNoSpaceLeft) {
		t.Errorf("EncodeFocusInto short buf err = %v, want ErrNoSpaceLeft", err)
	}
}

func TestEncodeIntoZeroAllocs(t *testing.T) {
	if testing.Short() {
		t.Skip("allocation counts are measured in the full run")
	}
	term, stream := newStreamPair(t, 80, 24)
	feed(t, stream, "\x1b[?1003h\x1b[?1006h")

	var dst [64]byte
	keyEv := input.KeyEvent{Key: input.KeyKeyA, Mods: input.KeyMods{Ctrl: true}}
	mouseEv := input.MouseEvent{Action: input.MouseActionMotion, X: 25, Y: 45}

	for _, tc := range []struct {
		name string
		call func()
	}{
		{"EncodeKeyInto", func() { _, _ = input.EncodeKeyInto(dst[:], term, keyEv, "") }},
		{"EncodeMouseInto", func() { _, _ = input.EncodeMouseInto(dst[:], term, mouseEv, testSize, false) }},
		{"EncodeFocusInto", func() { _, _ = input.EncodeFocusInto(dst[:], input.FocusEventGained) }},
	} {
		if got := testing.AllocsPerRun(100, tc.call); got != 0 {
			t.Errorf("%s: %v allocations per call, want 0", tc.name, got)
		}
	}
}

func BenchmarkEncodeKey(b *testing.B) {
	term, err := gostty.NewTerminal(80, 24)
	if err != nil {
		b.Fatal(err)
	}
	defer term.Close()
	ev := input.KeyEvent{Key: input.KeyKeyA, Mods: input.KeyMods{Ctrl: true}}

	var verify [64]byte
	if n, err := input.EncodeKeyInto(verify[:], term, ev, ""); err != nil || string(verify[:n]) != "\x01" {
		b.Fatalf("EncodeKeyInto verify = %q, %v", verify[:n], err)
	}

	b.Run("Writer", func(b *testing.B) {
		var buf bytes.Buffer
		b.ReportAllocs()
		for b.Loop() {
			buf.Reset()
			_ = input.EncodeKey(&buf, term, ev, "")
		}
	})
	b.Run("Into", func(b *testing.B) {
		var dst [64]byte
		b.ReportAllocs()
		for b.Loop() {
			_, _ = input.EncodeKeyInto(dst[:], term, ev, "")
		}
	})
}

func BenchmarkEncodeMouse(b *testing.B) {
	term, err := gostty.NewTerminal(80, 24)
	if err != nil {
		b.Fatal(err)
	}
	defer term.Close()
	stream, err := term.NewStream(0)
	if err != nil {
		b.Fatal(err)
	}
	defer stream.Close()
	if _, err := stream.WriteString("\x1b[?1003h\x1b[?1006h"); err != nil {
		b.Fatal(err)
	}
	ev := input.MouseEvent{Action: input.MouseActionMotion, X: 25, Y: 45}

	var verify [64]byte
	if n, err := input.EncodeMouseInto(verify[:], term, ev, testSize, false); err != nil || string(verify[:n]) != "\x1b[<35;3;3M" {
		b.Fatalf("EncodeMouseInto verify = %q, %v; want %q", verify[:n], err, "\x1b[<35;3;3M")
	}

	b.Run("Writer", func(b *testing.B) {
		var buf bytes.Buffer
		b.ReportAllocs()
		for b.Loop() {
			buf.Reset()
			_ = input.EncodeMouse(&buf, term, ev, testSize, false)
		}
	})
	b.Run("Into", func(b *testing.B) {
		var dst [64]byte
		b.ReportAllocs()
		for b.Loop() {
			_, _ = input.EncodeMouseInto(dst[:], term, ev, testSize, false)
		}
	})
}

// Text that no physical key describes -- anything from an IME, and most
// non-Latin layouts -- is encoded from the UTF-8 alone. An embedder that has a
// composed string but no key code needs this to work.
func TestEncodeTextWithoutKey(t *testing.T) {
	term := newTerm(t, 20, 3)
	ev := input.KeyEvent{Key: input.KeyUnidentified}
	if got, want := encodeKey(t, term, ev, "안"), "안"; got != want {
		t.Errorf("encoded %q, want %q", got, want)
	}
}
