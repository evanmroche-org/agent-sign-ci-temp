package connect

import (
	"bytes"
	"encoding/json"
	"errors"
	"strings"
)

// The functions here change one value in the text of a JSON file and keep every other byte. They
// need text that json.Valid accepted, and they use the last of two equal keys, as JSON.parse does.

var errNotObject = errors.New("not an object")

type member struct {
	key                                string
	keyStart, keyEnd, valStart, valEnd int
}

func skipSpace(b []byte, i int) int {
	for i < len(b) && strings.IndexByte(" \t\r\n", b[i]) >= 0 {
		i++
	}
	return i
}

// valueEnd returns the index after the value that starts at i.
func valueEnd(b []byte, i int) int {
	depth := 0
	for i < len(b) {
		switch b[i] {
		case '"':
			for i++; i < len(b) && b[i] != '"'; i++ {
				if b[i] == '\\' {
					i++
				}
			}
			i++
		case '{', '[':
			depth++
			i++
		case '}', ']':
			depth--
			i++
		default:
			if depth == 0 { // a number, true, false, or null
				for i < len(b) && strings.IndexByte(" \t\r\n,]}", b[i]) < 0 {
					i++
				}
				return i
			}
			i++
		}
		if depth == 0 {
			return i
		}
	}
	return i
}

// members returns the members of the object that starts at i.
func members(b []byte, i int) []member {
	var ms []member
	for i = skipSpace(b, i+1); i < len(b) && b[i] != '}'; {
		m := member{keyStart: i, keyEnd: valueEnd(b, i)}
		json.Unmarshal(b[m.keyStart:m.keyEnd], &m.key)
		m.valStart = skipSpace(b, skipSpace(b, m.keyEnd)+1)
		m.valEnd = valueEnd(b, m.valStart)
		ms = append(ms, m)
		i = skipSpace(b, m.valEnd)
		if i < len(b) && b[i] == ',' {
			i = skipSpace(b, i+1)
		}
	}
	return ms
}

// elements returns the start and the end of each element of the array that starts at i.
func elements(b []byte, i int) [][2]int {
	var es [][2]int
	for i = skipSpace(b, i+1); i < len(b) && b[i] != ']'; {
		e := [2]int{i, valueEnd(b, i)}
		es = append(es, e)
		i = skipSpace(b, e[1])
		if i < len(b) && b[i] == ',' {
			i = skipSpace(b, i+1)
		}
	}
	return es
}

func findMember(ms []member, key string) int {
	for i := len(ms) - 1; i >= 0; i-- {
		if ms[i].key == key {
			return i
		}
	}
	return -1
}

// jsonFind returns the member at path. ok is false when it is not there. err says that a value on
// the way to it is no object.
func jsonFind(b []byte, path ...string) (m member, ok bool, err error) {
	at := skipSpace(b, 0)
	for _, key := range path {
		if b[at] != '{' {
			return m, false, errNotObject
		}
		ms := members(b, at)
		i := findMember(ms, key)
		if i < 0 {
			return m, false, nil
		}
		m = ms[i]
		at = m.valStart
	}
	return m, true, nil
}

func splice(b []byte, from, to int, text string) []byte {
	out := make([]byte, 0, len(b)+len(text))
	out = append(out, b[:from]...)
	out = append(out, text...)
	return append(out, b[to:]...)
}

func quote(s string) string {
	var b bytes.Buffer
	e := json.NewEncoder(&b)
	e.SetEscapeHTML(false)
	e.Encode(s)
	return strings.TrimSpace(b.String())
}

// layout reads the style of the file: the line end and one step of the indent. nl is empty when the
// file has everything on one line.
func layout(b []byte) (nl, unit string) {
	root := skipSpace(b, 0)
	ms := members(b, root)
	if len(ms) == 0 {
		return newline(b), "  "
	}
	gap := string(b[root+1 : ms[0].keyStart])
	at := strings.LastIndexByte(gap, '\n')
	if at < 0 {
		return "", ""
	}
	return newline(b), gap[at+1:]
}

// insertMember adds a member at the end of the object that starts at obj. The new text looks like
// the member before it. value gets the indent of the new line.
func insertMember(b []byte, obj int, key string, value func(indent string) string) []byte {
	ms := members(b, obj)
	if n := len(ms); n > 0 {
		last := ms[n-1]
		gap := string(b[obj+1 : last.keyStart])
		if n > 1 {
			gap = string(b[ms[n-2].valEnd:last.keyStart])
			gap = gap[strings.IndexByte(gap, ',')+1:]
		}
		indent := gap[strings.LastIndexByte(gap, '\n')+1:]
		colon := string(b[last.keyEnd:last.valStart])
		return splice(b, last.valEnd, last.valEnd, ","+gap+quote(key)+colon+value(indent))
	}
	nl, unit := layout(b)
	end := skipSpace(b, obj+1)
	if nl == "" {
		return splice(b, obj+1, end, quote(key)+": "+value(""))
	}
	line := string(b[bytes.LastIndexByte(b[:obj], '\n')+1 : obj])
	outer := line[:len(line)-len(strings.TrimLeft(line, " \t"))]
	return splice(b, obj+1, end, nl+outer+unit+quote(key)+": "+value(outer+unit)+nl+outer)
}

// jsonSet sets parent.key to the string value. madeParent says that parent was not there.
func jsonSet(b []byte, parent, key, value string) (out []byte, madeParent bool, err error) {
	root := skipSpace(b, 0)
	if b[root] != '{' {
		return nil, false, errNotObject
	}
	raw := func(string) string { return quote(value) }
	p, ok, _ := jsonFind(b, parent)
	if !ok {
		nl, unit := layout(b)
		return insertMember(b, root, parent, func(indent string) string {
			if nl == "" {
				return "{" + quote(key) + ": " + quote(value) + "}"
			}
			return "{" + nl + indent + unit + quote(key) + ": " + quote(value) + nl + indent + "}"
		}), true, nil
	}
	if b[p.valStart] != '{' {
		return nil, false, errNotObject
	}
	if m, ok, _ := jsonFind(b, parent, key); ok {
		return splice(b, m.valStart, m.valEnd, quote(value)), false, nil
	}
	return insertMember(b, p.valStart, key, raw), false, nil
}

// jsonRemove removes the last member of path. Its parent stays.
func jsonRemove(b []byte, path ...string) []byte {
	obj := skipSpace(b, 0)
	if len(path) > 1 {
		p, ok, err := jsonFind(b, path[:len(path)-1]...)
		if !ok || err != nil {
			return b
		}
		obj = p.valStart
	}
	if b[obj] != '{' {
		return b
	}
	ms := members(b, obj)
	i := findMember(ms, path[len(path)-1])
	switch {
	case i < 0:
		return b
	case len(ms) == 1:
		return splice(b, obj+1, skipSpace(b, ms[0].valEnd), "")
	case i == len(ms)-1:
		return splice(b, ms[i-1].valEnd, ms[i].valEnd, "")
	}
	return splice(b, ms[i].keyStart, ms[i+1].keyStart, "")
}

// jsonAppend adds the string value to the array at path. The object that holds the array must be
// there. made says that the array was not.
func jsonAppend(b []byte, value string, path ...string) (out []byte, made bool, err error) {
	n := len(path) - 1
	p, ok, err := jsonFind(b, path[:n]...)
	if err != nil || !ok || b[p.valStart] != '{' {
		return nil, false, errNotObject
	}
	a, ok, _ := jsonFind(b, path...)
	if !ok {
		return insertMember(b, p.valStart, path[n], func(string) string { return "[" + quote(value) + "]" }), true, nil
	}
	if b[a.valStart] != '[' {
		return nil, false, errors.New("not a list")
	}
	es := elements(b, a.valStart)
	if len(es) == 0 {
		return splice(b, a.valStart, a.valEnd, "["+quote(value)+"]"), false, nil
	}
	last := es[len(es)-1]
	gap := string(b[a.valStart+1 : last[0]])
	if len(es) > 1 {
		gap = string(b[es[len(es)-2][1]:last[0]])
		gap = gap[strings.IndexByte(gap, ',')+1:]
	}
	return splice(b, last[1], last[1], ","+gap+quote(value)), false, nil
}

// jsonStrings returns the strings of the array at path.
func jsonStrings(b []byte, path ...string) []string {
	var out []string
	m, ok, err := jsonFind(b, path...)
	if !ok || err != nil || b[m.valStart] != '[' {
		return nil
	}
	for _, e := range elements(b, m.valStart) {
		var s string
		if json.Unmarshal(b[e[0]:e[1]], &s) == nil {
			out = append(out, s)
		}
	}
	return out
}

// jsonDrop removes the last element of the array at path that is the string value.
func jsonDrop(b []byte, value string, path ...string) (out []byte, found bool) {
	m, ok, err := jsonFind(b, path...)
	if !ok || err != nil || b[m.valStart] != '[' {
		return b, false
	}
	es := elements(b, m.valStart)
	for i := len(es) - 1; i >= 0; i-- {
		var s string
		if json.Unmarshal(b[es[i][0]:es[i][1]], &s) != nil || s != value {
			continue
		}
		switch {
		case len(es) == 1:
			return splice(b, m.valStart, m.valEnd, "[]"), true
		case i == len(es)-1:
			return splice(b, es[i-1][1], es[i][1], ""), true
		}
		return splice(b, es[i][0], es[i+1][0], ""), true
	}
	return b, false
}
