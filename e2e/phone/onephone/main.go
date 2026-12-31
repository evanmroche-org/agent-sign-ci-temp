// Command onephone plays the phone for the onboarding test, one step for each call. It keeps its keys in a file.
//
//	onephone <file> pair <link>    pairs with the relay of the link, and prints the git public key
//	onephone <file> approve        waits for one git request, signs it, and prints the payload
//	onephone <file> deny           waits for one git request, denies it, and prints the payload
package main

import (
	"crypto/ecdsa"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"time"

	"github.com/evanmroche/agent-sign/e2e/phone"
)

// The keys are worth nothing outside of the container.
type saved struct {
	Relay     phone.Relay
	Transport []byte
	Keys      map[string][]byte
	NotifyKey []byte
}

func main() {
	log.SetFlags(0)
	log.SetPrefix("onephone: ")
	if err := run(os.Args[1:]); err != nil {
		log.Fatal(err)
	}
}

func run(args []string) error {
	switch {
	case len(args) == 3 && args[1] == "pair":
		return pair(args[0], args[2])
	case len(args) == 2 && (args[1] == "approve" || args[1] == "deny"):
		p, err := load(args[0])
		if err != nil {
			return err
		}
		return answer(p, args[1] == "approve")
	}
	return errors.New("usage: onephone <file> pair <link> | approve | deny")
}

func pair(file, link string) error {
	relay, code, err := phone.ParseLink(link)
	if err != nil {
		return err
	}
	p, err := phone.New()
	if err != nil {
		return err
	}
	p.Relay = relay
	if err := p.Pair(code, "Test iPhone"); err != nil {
		return err
	}
	if err := save(file, p); err != nil {
		return err
	}
	fmt.Println(p.Line("git"))
	return nil
}

// answer waits less than a request does, so a missing request ends with this error.
func answer(p *phone.Phone, approve bool) error {
	for end := time.Now().Add(45 * time.Second); time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
		rs, err := p.Pending()
		if err != nil {
			return err
		}
		if len(rs) == 0 {
			continue
		}
		if len(rs) > 1 {
			return fmt.Errorf("%d pending requests, want 1", len(rs))
		}
		sig, err := p.SignGit(rs[0])
		if err != nil {
			return err
		}
		if approve {
			err = p.Approve(rs[0].ID, sig)
		} else {
			err = p.Deny(rs[0].ID)
		}
		if err != nil {
			return err
		}
		fmt.Printf("user %s\n%s", rs[0].Caller.User, rs[0].Payload)
		return nil
	}
	return errors.New("no request came")
}

func save(file string, p *phone.Phone) error {
	s := saved{Relay: p.Relay, Keys: map[string][]byte{}, NotifyKey: p.NotifyKey}
	var err error
	if s.Transport, err = x509.MarshalECPrivateKey(p.Transport); err != nil {
		return err
	}
	for name, key := range p.Keys {
		if s.Keys[name], err = x509.MarshalECPrivateKey(key); err != nil {
			return err
		}
	}
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	return os.WriteFile(file, b, 0o600)
}

func load(file string) (*phone.Phone, error) {
	b, err := os.ReadFile(file)
	if err != nil {
		return nil, err
	}
	var s saved
	if err := json.Unmarshal(b, &s); err != nil {
		return nil, err
	}
	p := &phone.Phone{Relay: s.Relay, Keys: map[string]*ecdsa.PrivateKey{}, NotifyKey: s.NotifyKey}
	if p.Transport, err = x509.ParseECPrivateKey(s.Transport); err != nil {
		return nil, err
	}
	for name, der := range s.Keys {
		if p.Keys[name], err = x509.ParseECPrivateKey(der); err != nil {
			return nil, err
		}
	}
	return p, nil
}
