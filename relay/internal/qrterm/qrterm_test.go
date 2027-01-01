package qrterm

import (
	"strings"
	"testing"

	"rsc.io/qr"
)

func TestSizeOfAPairingLink(t *testing.T) {
	c, err := New("agentsign://pair?" + strings.Repeat("x", 183))
	if err != nil {
		t.Fatal(err)
	}
	if c.Columns() != 61 || c.Rows() != 31 {
		t.Errorf("a link of 200 characters needs %d by %d, want 61 by 31", c.Columns(), c.Rows())
	}
}

// The drawing, read back, must be the code with 4 white modules on each side.
func TestDrawingIsTheCode(t *testing.T) {
	const text = "agentsign://pair?v=1&name=build-vm"
	c, err := New(text)
	if err != nil {
		t.Fatal(err)
	}
	want, err := qr.Encode(text, qr.L)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSuffix(c.String(), "\n"), "\n")
	if len(lines) != c.Rows() {
		t.Fatalf("%d lines, want %d", len(lines), c.Rows())
	}
	for row, line := range lines {
		body, colored := strings.CutPrefix(line, ink)
		body, ended := strings.CutSuffix(body, reset)
		if !colored || !ended {
			t.Fatalf("line %d does not set and end its colors", row)
		}
		cells := []rune(body)
		if len(cells) != c.Columns() {
			t.Fatalf("line %d has %d columns, want %d", row, len(cells), c.Columns())
		}
		for x, r := range cells {
			top, bottom := r == '█' || r == '▀', r == '█' || r == '▄'
			if top != want.Black(x-4, 2*row-4) || bottom != want.Black(x-4, 2*row-3) {
				t.Fatalf("wrong module at column %d of line %d", x, row)
			}
		}
	}
}

func TestTextThatIsTooLong(t *testing.T) {
	if _, err := New(strings.Repeat("x", 4000)); err == nil {
		t.Error("no error")
	}
}
