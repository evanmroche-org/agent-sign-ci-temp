//go:build !linux

package connect

import "os"

// isTerminal is false here, because connect runs on Linux only.
func isTerminal(*os.File) bool { return false }
