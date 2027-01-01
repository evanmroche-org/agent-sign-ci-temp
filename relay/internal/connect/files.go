package connect

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"syscall"
)

const maxFile = 4 << 20

var errChanged = errors.New("another program changed it at the same time. Run the command again")

// target follows the links of path, also to a file that does not exist yet. So a link into a
// folder with dotfiles stays a link.
func target(path string) (string, error) {
	for range 40 {
		to, err := os.Readlink(path)
		if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.EINVAL) {
			return path, nil // nothing there, or no link
		}
		if err != nil {
			return "", err
		}
		if !filepath.IsAbs(to) {
			dir, err := filepath.EvalSymlinks(filepath.Dir(path))
			if err != nil {
				return "", err
			}
			to = filepath.Join(dir, to)
		}
		path = to
	}
	return "", errors.New("too many links")
}

// readFile returns the content of path. A missing file is no error.
func readFile(path string) (b []byte, exists bool, err error) {
	st, err := os.Stat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	if !st.Mode().IsRegular() || st.Size() > maxFile {
		return nil, true, errors.New("not a normal file of at most 4 MB")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, true, err
	}
	defer f.Close()
	b, err = io.ReadAll(io.LimitReader(f, maxFile+1))
	return b, true, err
}

// writable says why a file must stay as it is. A rename would replace a read-only file too.
func writable(path string) error {
	p, err := target(path)
	if err != nil {
		return err
	}
	st, err := os.Stat(p)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if st.Mode().Perm()&0o200 == 0 {
		return errors.New("read-only")
	}
	if s, ok := st.Sys().(*syscall.Stat_t); ok && int(s.Uid) != os.Geteuid() {
		return errors.New("owned by another user")
	}
	return nil
}

// replace writes text to path with a rename, when path still holds old. It keeps the mode and the
// owner. perm is for a new file.
func replace(path string, old, text []byte, existed bool, perm fs.FileMode) error {
	if err := writable(path); err != nil {
		return err
	}
	p, err := target(path)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(p), ".agent-sign-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	defer f.Close()
	if st, err := os.Stat(p); err == nil {
		perm = st.Mode().Perm()
		s, ok := st.Sys().(*syscall.Stat_t)
		if n, err := f.Stat(); ok && err == nil {
			if t, ok := n.Sys().(*syscall.Stat_t); ok && (t.Uid != s.Uid || t.Gid != s.Gid) {
				if err := f.Chown(int(s.Uid), int(s.Gid)); err != nil {
					return errors.New("its owner or group cannot be kept")
				}
			}
		}
	}
	if err := f.Chmod(perm); err != nil {
		return err
	}
	if _, err := f.Write(text); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := unchanged(p, old, existed); err != nil {
		return err
	}
	return os.Rename(f.Name(), p)
}

func unchanged(path string, old []byte, existed bool) error {
	now, exists, err := readFile(path)
	if err != nil {
		return err
	}
	if exists != existed || !bytes.Equal(now, old) {
		return errChanged
	}
	return nil
}

// makeDirs makes dir and returns the folders that were not there, the deepest one last.
func makeDirs(dir string, perm fs.FileMode) ([]string, error) {
	var made []string
	for d := dir; ; d = filepath.Dir(d) {
		if _, err := os.Stat(d); !errors.Is(err, fs.ErrNotExist) {
			break
		}
		made = append([]string{d}, made...)
	}
	return made, os.MkdirAll(dir, perm)
}

// An entry is one change that connect made. Undo needs it.
type entry struct {
	Path string `json:"path"`
	Kind string `json:"kind"`
	// Text is what connect wrote: the value, the lines, or the whole file.
	Text string `json:"text"`
	// Old is the JSON value that was there before.
	Old *string `json:"old,omitempty"`
	// What was not there before: the file, the content of the file, the object or list around the
	// value, the last line end, and folders.
	Created    bool     `json:"created,omitempty"`
	Empty      bool     `json:"empty,omitempty"`
	MadeParent bool     `json:"made_parent,omitempty"`
	NoEOL      bool     `json:"no_eol,omitempty"`
	Dirs       []string `json:"dirs,omitempty"`
}

// The kinds of an entry.
const (
	kindEnv     = "json-env"     // env.SSH_AUTH_SOCK of Claude Code
	kindExclude = "json-exclude" // sandbox.excludedCommands of Claude Code
	kindCodex   = "codex-env"    // the table in config.toml
	kindText    = "text"         // lines at the end of a file of the user
	kindFile    = "file"         // a file of our own
)

type state struct {
	Version int      `json:"version"`
	Git     bool     `json:"git,omitempty"`      // connect set up git
	GitFile bool     `json:"git_file,omitempty"` // and there was no ~/.gitconfig
	Dirs    []string `json:"dirs,omitempty"`     // folders that connect made for this file
	Entries []entry  `json:"entries,omitempty"`
	Refused []string `json:"refused,omitempty"`  // agents whose sandbox stays closed
	LeftOut []string `json:"left_out,omitempty"` // agents that the user does not want connected
}

func (s *state) find(path, kind string) *entry {
	for i := range s.Entries {
		if s.Entries[i].Path == path && s.Entries[i].Kind == kind {
			return &s.Entries[i]
		}
	}
	return nil
}

func (s *state) put(e entry) {
	if old := s.find(e.Path, e.Kind); old != nil {
		e.Created = e.Created || old.Created
		e.Empty = e.Empty || old.Empty
		e.MadeParent = e.MadeParent || old.MadeParent
		e.Dirs = append(old.Dirs, e.Dirs...)
		*old = e
		return
	}
	s.Entries = append(s.Entries, e)
}

func loadState(path string) (*state, error) {
	b, exists, err := readFile(path)
	if err != nil {
		return nil, err
	}
	s := &state{Version: 1}
	if !exists {
		return s, nil
	}
	if err := json.Unmarshal(b, s); err != nil {
		return nil, errors.New("not valid JSON")
	}
	if s.Version != 1 {
		return nil, fmt.Errorf("version %d is unknown to this program", s.Version)
	}
	return s, nil
}

// save writes the state, or removes the file when nothing is left to undo.
func (s *state) save(path string) error {
	old, existed, err := readFile(path)
	if err != nil {
		return err
	}
	if len(s.Entries) == 0 && !s.Git {
		if existed {
			err = os.Remove(path)
		}
		os.Remove(filepath.Dir(path)) // only when it is empty
		removeDirs(s.Dirs)
		s.Dirs = nil
		return err
	}
	made, err := makeDirs(filepath.Dir(path), 0o700)
	if err != nil {
		return err
	}
	s.Dirs = append(s.Dirs, made...)
	b, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	return replace(path, old, append(b, '\n'), existed, 0o600)
}
