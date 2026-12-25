package gostty

import (
	"debug/elf"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// linuxGlibcFloor is the oldest glibc the Linux libraries load on: the one
// zig/build.zig names in their triples.
var linuxGlibcFloor = [2]int{2, 17}

// A symbol a library imports names the glibc version it was introduced or
// last changed in, and the loader refuses the whole library on a host whose
// glibc lacks that version. Read from the committed files, so this holds on
// whatever platform runs the tests.
func TestLinuxLibrariesLoadOnOldGlibc(t *testing.T) {
	paths, err := filepath.Glob("libs/linux_*/libgostty_zigo.so")
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) == 0 {
		t.Fatal("no Linux library under libs/")
	}
	for _, path := range paths {
		f, err := elf.Open(path)
		if err != nil {
			t.Errorf("%s: %v", path, err)
			continue
		}
		symbols, err := f.ImportedSymbols()
		f.Close()
		if err != nil {
			t.Errorf("%s: %v", path, err)
			continue
		}
		for _, s := range symbols {
			version, ok := strings.CutPrefix(s.Version, "GLIBC_")
			if !ok {
				continue
			}
			if got := glibcVersion(t, version); got[0] > linuxGlibcFloor[0] || got[0] == linuxGlibcFloor[0] && got[1] > linuxGlibcFloor[1] {
				t.Errorf("%s: %s needs glibc %s, newer than %d.%d", path, s.Name, version, linuxGlibcFloor[0], linuxGlibcFloor[1])
			}
		}
	}
}

// glibcVersion is the major and minor of a version such as 2.17 or 2.3.4.
func glibcVersion(t *testing.T, s string) [2]int {
	t.Helper()
	parts := strings.Split(s, ".")
	if len(parts) < 2 {
		t.Fatalf("glibc version %q", s)
	}
	var v [2]int
	for i := range v {
		n, err := strconv.Atoi(parts[i])
		if err != nil {
			t.Fatalf("glibc version %q", s)
		}
		v[i] = n
	}
	return v
}
