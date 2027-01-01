package connect

import (
	"os"
	"syscall"
	"unsafe"
)

// isTerminal reports whether f is a terminal. The mode of the file is not enough, because
// /dev/null is a character device too.
func isTerminal(f *os.File) bool {
	if f == nil {
		return false
	}
	var t syscall.Termios
	_, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), syscall.TCGETS, uintptr(unsafe.Pointer(&t)))
	return e == 0
}
