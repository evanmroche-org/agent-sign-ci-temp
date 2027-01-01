// Package qrterm draws a QR code in a terminal, two modules in each character.
package qrterm

import (
	"strings"

	"rsc.io/qr"
)

// quiet is the empty border that a reader needs, in modules.
const quiet = 4

// Fixed colors, black on white. The 16 basic colors follow the theme of the terminal, and a reader
// can fail on a gray or an inverted code.
const (
	ink   = "\x1b[38;5;16;48;5;231m"
	reset = "\x1b[0m"
)

// Code is a QR code, ready to draw.
type Code struct{ m *qr.Code }

// New encodes text with the lowest error correction, because a screen has no damage and a small code fits more windows.
func New(text string) (Code, error) {
	m, err := qr.Encode(text, qr.L)
	return Code{m}, err
}

// Columns is the width in characters.
func (c Code) Columns() int { return c.m.Size + 2*quiet }

// Rows is the height in lines.
func (c Code) Rows() int { return (c.Columns() + 1) / 2 }

// String is the drawing. Each line ends with a newline.
func (c Code) String() string {
	var b strings.Builder
	// Black is false outside of the code, also for the row after an odd last one.
	for y := -quiet; y < c.m.Size+quiet; y += 2 {
		b.WriteString(ink)
		for x := -quiet; x < c.m.Size+quiet; x++ {
			switch top, bottom := c.m.Black(x, y), c.m.Black(x, y+1); {
			case top && bottom:
				b.WriteRune('█')
			case top:
				b.WriteRune('▀')
			case bottom:
				b.WriteRune('▄')
			default:
				b.WriteByte(' ')
			}
		}
		b.WriteString(reset + "\n")
	}
	return b.String()
}
