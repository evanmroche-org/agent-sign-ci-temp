package setup

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"time"
	"unicode"

	"github.com/evanmroche/agent-sign/relay/internal/qrterm"
	"github.com/evanmroche/agent-sign/relay/internal/server"
)

// Pair is agent-sign pair. On a terminal it waits for the phone. It returns the exit code.
func Pair(ctx context.Context, w *World) int {
	var err error
	if w.OutTerminal {
		_, err = w.pair(ctx, true, w.command("pair"))
	} else {
		err = w.printLink()
	}
	switch {
	case err == nil:
		return 0
	case errors.Is(err, errStopped):
		fmt.Fprintln(w.Err, "\nStopped waiting. The code still works until its 10 minutes end.")
		return 130
	}
	fmt.Fprintln(w.Err, "agent-sign:", err)
	return 1
}

// printLink is for scripts, which look for the link. So this text does not change.
func (w *World) printLink() error {
	r, err := w.Ask("pair")
	if err != nil {
		return err
	}
	fmt.Fprintf(w.Out, "%s\nThe link works once, for 10 minutes.\nRelay ID (rk): %s\n", r.Link, r.RK)
	code, err := qrterm.New(r.Link)
	if err != nil {
		return err
	}
	fmt.Fprint(w.Out, code)
	return nil
}

// deviceID tells a pairing from an earlier one of the same device.
type deviceID struct {
	fp     string
	paired int64
}

func (w *World) devices() (map[deviceID]string, error) {
	r, err := w.Ask("devices")
	if err != nil {
		return nil, err
	}
	if r.Devices == nil {
		return nil, errors.New("the relay sent no list of devices")
	}
	out := map[deviceID]string{}
	for _, d := range *r.Devices {
		out[deviceID{d.TransportFP, d.Paired}] = clean(d.Device)
	}
	return out, nil
}

// pair shows a code and waits until a new device is there. It returns the name of the device. again is the command
// that the person runs for a new code.
func (w *World) pair(ctx context.Context, showID bool, again string) (string, error) {
	for {
		before, err := w.devices()
		if err != nil {
			return "", err
		}
		r, err := w.Ask("pair")
		if err != nil {
			return "", err
		}
		name, restarted, err := w.waitForPhone(ctx, r, before, showID)
		if err != nil || name != "" {
			return name, err
		}
		if restarted {
			fmt.Fprintln(w.Out, w.yellow("The relay started again, so here is a new code."))
			continue
		}
		fmt.Fprintln(w.Out, w.yellow("The code does not work any more."), "If your phone showed a problem, see: "+w.log())
		if !w.InTerminal {
			return "", errors.New("no phone came. For a new code: " + again)
		}
		switch yes, err := w.yes(ctx, "New code?"); {
		case err != nil:
			return "", err
		case !yes:
			return "", errors.New("no phone is paired yet. To go on: " + again)
		}
	}
}

// waitForPhone returns the name of the new device, or "" when the code ended. restarted says that the relay lost the code.
func (w *World) waitForPhone(ctx context.Context, r server.ControlReply, before map[deviceID]string, showID bool) (name string, restarted bool, err error) {
	code, err := qrterm.New(r.Link)
	if err != nil {
		return "", false, err
	}
	end := w.Now().Round(0).Add(pairLife)
	fmt.Fprintf(w.Out, "\nTo pair a Mac, paste this link there:\n%s\n", r.Link)
	if showID {
		fmt.Fprintf(w.Out, "Relay ID (rk): %s\n", r.RK)
	}
	fmt.Fprintln(w.Out)
	if link, err := url.Parse(r.Link); err == nil {
		if host, _ := hostOf(link.Query().Get("url")); strings.HasSuffix(host, ".ts.net") {
			fmt.Fprintln(w.Out, "Your iPhone needs Tailscale too, in the same tailnet.")
		}
	}
	columns, rows := needs(code)
	draw := func() bool {
		if !w.fits(columns, rows) {
			return false
		}
		fmt.Fprintf(w.Out, "%s\n%s", w.bold("Scan this code in Agent Sign on your iPhone."), code)
		fmt.Fprintln(w.Out, "Waiting for your phone. The code works for 10 minutes.")
		return true
	}
	drawn := draw()
	if !drawn {
		c, r := w.Size()
		fmt.Fprintf(w.Out, "%s It has %d columns and %d rows, and the code needs %d and %d.\nMake the window larger, or the text smaller. Then the code comes.\n",
			w.yellow("This window is too small for the code."), c, r, columns, rows)
		fmt.Fprintln(w.Out, "Waiting for your phone. The link works for 10 minutes.")
	}
	lost := time.Time{}
	for {
		if w.Sleep(ctx, time.Second) != nil {
			return "", false, errStopped
		}
		if !drawn {
			drawn = draw()
		}
		now, err := w.devices()
		switch {
		case err != nil && lost.IsZero():
			lost = w.Now()
		case err != nil && w.Now().Sub(lost) > 30*time.Second:
			return "", false, fmt.Errorf("the relay does not answer any more: %w. See: %s", err, w.log())
		case err == nil:
			for id, name := range now {
				if _, old := before[id]; !old {
					w.ok("Paired with " + name)
					return name, false, nil
				}
			}
			if !lost.IsZero() {
				// The relay keeps the code in memory only.
				return "", true, nil
			}
		}
		if !w.Now().Round(0).Before(end) {
			return "", false, nil
		}
	}
}

// needs is the size of the window for a code: one line above it, and two below it.
func needs(code qrterm.Code) (columns, rows int) { return code.Columns(), code.Rows() + 3 }

// fits says that the window has this size. A terminal that does not know its size says 0.
func (w *World) fits(columns, rows int) bool {
	c, r := w.Size()
	return c == 0 || r == 0 || c >= columns && r >= rows
}

// clean makes the name of a device safe for a terminal. The device chose it.
func clean(name string) string {
	name = strings.Map(func(r rune) rune {
		if !unicode.IsPrint(r) {
			return -1
		}
		return r
	}, name)
	if name == "" {
		return "a device with no name"
	}
	return name
}
