//go:build e2e

package phone

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

// TestMeasure prints how long `git commit` takes with no signature, with a key in a normal ssh-agent, and
// through the relay. The phone here approves at once, so the third number has no time of a person in it.
// `e2e/run.sh measure` runs it. The three kinds take turns, so a slow moment of the machine hits all of them.
func TestMeasure(t *testing.T) {
	const rounds = 60
	p, err := New()
	check(t, err)
	pair(t, p)
	script := `set -e
cd "$(mktemp -d)" && git init -q repo && ssh-keygen -q -t ecdsa -N '' -f key && cd repo
git config user.name Measure && git config user.email e2e@example.com && git config gpg.format ssh
relay=$SSH_AUTH_SOCK
eval "$(ssh-agent)" >/dev/null && ssh-add -q ../key
plain=$SSH_AUTH_SOCK
commit() { # <kind> <socket> <git options>
  kind=$1 SSH_AUTH_SOCK=$2; shift 2
  a=$(date +%s%N); git "$@" >/dev/null; b=$(date +%s%N)
  echo "took $kind $((b - a))"
}
for i in $(seq ` + strconv.Itoa(rounds) + `); do
  commit none "$plain" commit -q --allow-empty -m "$i"
  commit agent "$plain" -c user.signingkey="key::$(cat ../key.pub)" commit -q --allow-empty -S -m "$i"
  commit relay "$relay" -c gpg.ssh.program=/usr/local/bin/agent-sign-git -c user.signingkey='key::` + p.Line("git") + `' commit -q --allow-empty -S -m "$i"
done
SSH_AUTH_SOCK=$plain ssh-agent -k >/dev/null
`
	done := start(t, script, asAgent("sh")...)
	var res result
	for ended := false; !ended; {
		select {
		case res = <-done:
			ended = true
		case <-time.After(5 * time.Millisecond):
			rs, err := p.Pending()
			check(t, err)
			for _, r := range rs {
				sig, err := p.SignGit(r)
				check(t, err)
				check(t, p.Approve(r.ID, sig))
			}
		}
	}
	if res.code != 0 {
		t.Fatalf("exit %d\n%s", res.code, res.out)
	}
	times := map[string][]float64{}
	for _, l := range strings.Split(res.out, "\n") {
		if f := strings.Fields(l); len(f) == 3 && f[0] == "took" {
			ns, err := strconv.ParseFloat(f[2], 64)
			check(t, err)
			times[f[1]] = append(times[f[1]], ns/1e6)
		}
	}
	for _, kind := range []string{"none", "agent", "relay"} {
		v := times[kind]
		if len(v) != rounds {
			t.Fatalf("%d times for %s, want %d\n%s", len(v), kind, rounds, res.out)
		}
		fmt.Printf("all %s %.1f\n", kind, v)
		slices.Sort(v)
		fmt.Printf("%-6s median %.1f ms, p10 %.1f, p90 %.1f, n %d\n", kind, v[rounds/2], v[rounds/10], v[rounds*9/10], rounds)
	}
}
