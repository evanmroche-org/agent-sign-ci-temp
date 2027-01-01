package connect

import (
	"fmt"
	"slices"
	"strings"
)

// Declined is the exit status in agent-sign setup when the user wants no agent connected.
const Declined = 4

// ParseAgents reads a list such as "claude,codex": the names of the programs.
func ParseAgents(list string) ([]string, error) {
	var out, known []string
	for _, ag := range agents {
		known = append(known, ag.bin)
	}
	for _, name := range strings.Split(list, ",") {
		if name = strings.TrimSpace(name); !slices.Contains(known, name) {
			return nil, fmt.Errorf("--agents does not know %q. It takes: %s", clean(name, 40), strings.Join(known, ","))
		}
		if !slices.Contains(out, name) {
			out = append(out, name)
		}
	}
	return out, nil
}

func (a *app) isLeftOut(f found) bool { return slices.Contains(a.state.LeftOut, f.bin) }

// taken returns the agents that the user did not leave out.
func (a *app) taken(list []found) []found {
	return slices.DeleteFunc(slices.Clone(list), a.isLeftOut)
}

// newOnes returns the agents that are not connected yet, and that connect can change.
func (a *app) newOnes(list []found) []found {
	return slices.DeleteFunc(a.taken(list), func(f found) bool {
		return !slices.ContainsFunc(f.plans(a), func(p plan) bool { return !p.done && p.problem == "" })
	})
}

// missingAgent returns the first name of --agents that is not installed here.
func (a *app) missingAgent(list []found) string {
	for _, name := range a.only {
		if !slices.ContainsFunc(list, func(f found) bool { return f.bin == name }) {
			return name
		}
	}
	return ""
}

// choose settles which agents to connect, and asks when the user has to decide. more says that git or
// the shell has a change too. ok is false when the user wants no change.
func (a *app) choose(list []found, more bool) (ok bool) {
	if a.only != nil {
		a.leaveOut(list, func(f found) bool { return !slices.Contains(a.only, f.bin) })
		return true
	}
	fresh := a.newOnes(list)
	switch {
	case a.pick:
	case a.yes, len(fresh) == 0 && (a.inSetup || !more):
		return true
	default:
		if a.inSetup {
			var names []string
			for _, f := range fresh {
				names = append(names, f.name)
			}
			a.say("Found: " + strings.Join(names, ", "))
		} else {
			a.say("")
			if len(list) == 0 {
				a.say("No coding agent was found. This changes the settings of git and your shell.")
			} else {
				a.say("This changes the settings of git, your shell, and these agents.")
			}
			a.say("You can take it back with: agent-sign connect --undo")
		}
		if len(fresh) < 2 {
			return a.ask("Connect?", true)
		}
		switch a.askChoice("Connect all?") {
		case "":
			return false
		case "all":
			return true
		}
	}
	// A left-out agent stays out with Enter, and each other one gets connected.
	var out []string
	for _, f := range list {
		if !a.ask("Connect "+f.name+"?", !a.isLeftOut(f)) {
			out = append(out, f.bin)
		}
	}
	if len(out) == len(list) && len(a.state.Entries) == 0 {
		return false
	}
	a.leaveOut(list, func(f found) bool { return slices.Contains(out, f.bin) })
	return true
}

// leaveOut remembers the choice for the agents that are here. The choice for another one stays.
func (a *app) leaveOut(list []found, out func(found) bool) {
	left := slices.DeleteFunc(slices.Clone(a.state.LeftOut), func(bin string) bool {
		return slices.ContainsFunc(list, func(f found) bool { return f.bin == bin })
	})
	for _, f := range list {
		if out(f) {
			left = append(left, f.bin)
		}
	}
	a.state.LeftOut = left
}

// disconnect takes back what connect changed for the agents that the user left out. A file that another
// agent needs stays.
func (a *app) disconnect(list []found) (changed, failed bool) {
	same := func(p plan, e entry) bool { return p.Path == e.Path && p.Kind == e.Kind }
	keep := a.plans(a.taken(list))
	var drop []plan
	for _, f := range list {
		if !a.isLeftOut(f) {
			continue
		}
		drop = append(drop, f.plans(a)...)
		switch f.bin {
		case "claude":
			p, _ := a.claudeSandbox()
			drop = append(drop, p)
		case "codex":
			// codexSandbox names no file when our rule is there.
			drop = append(drop, plan{entry: entry{Path: a.codexRules(), Kind: kindFile}})
		}
	}
	var left []entry
	for _, e := range slices.Backward(a.state.Entries) {
		is := func(p plan) bool { return same(p, e) }
		if !slices.ContainsFunc(drop, is) || slices.ContainsFunc(keep, is) {
			left = append([]entry{e}, left...)
			continue
		}
		result, done := a.revert(e)
		if !done {
			left = append([]entry{e}, left...)
			fmt.Fprintf(a.err, "%s: %s\n", a.short(e.Path), result)
			failed = true
			continue
		}
		changed = true
	}
	a.state.Entries = left
	return changed, failed
}

// askChoice returns "all", "choose", or "" for a no.
func (a *app) askChoice(question string) string {
	fmt.Fprint(a.out, question+" [Y/n/choose] ")
	line, ok := a.readLine()
	if !ok {
		a.say("")
		return ""
	}
	switch strings.ToLower(strings.TrimSpace(line)) {
	case "", "y", "yes", "all":
		return "all"
	case "c", "choose":
		return "choose"
	}
	return ""
}
