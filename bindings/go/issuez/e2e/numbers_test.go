//go:build e2e

package e2e_test

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/EuroZig/git-native-issuez/bindings/go/issuez"
)

// The hub as an issuez-host: its numbers are Provider-IDs naming it.
const hubRepository = "issuez:hub.example.org/app"

// TestNumbersAfterReceive: with the host's repository in the policy, the
// hook reports new issues as needing a number; once the push is in, the
// host records each one's (SetProviderID), and clients that name the hub
// in .gitissuez see and resolve hub#N after their next sync.
func TestNumbersAfterReceive(t *testing.T) {
	hub := newHub(t)
	installHook(t, hub, map[string]string{"hostRepository": hubRepository})
	ada := newClient(t, hub, "Ada")
	mirrorHub(t, ada)
	first := create(t, ada, "First")
	second := create(t, ada, "Second")
	cli(t, ada, "sync", "origin")

	// The post-receive side: number what the check reported, in order.
	data, err := os.ReadFile(filepath.Join(hub, "needs-number"))
	if err != nil {
		t.Fatal(err)
	}
	pending := strings.Fields(string(data))
	if len(pending) != 2 {
		t.Fatalf("needs a number: %v", pending)
	}
	r := openHost(t, hub)
	numbers := map[string]uint64{}
	for k, id := range pending {
		n := uint64(k + 1)
		pid := hubRepository + "#" + strconv.FormatUint(n, 10)
		if _, err := r.Update(bg, id, new(issuez.Edit).SetProviderID(pid), host); err != nil {
			t.Fatal(err)
		}
		numbers[id] = n
	}
	for _, id := range []string{first, second} {
		pid := hubRepository + "#" + strconv.FormatUint(numbers[id], 10)
		got, err := r.ResolveOne(bg, issuez.KindIssue, pid)
		if err != nil || got != id {
			t.Errorf("host resolves %s to %q: %v", pid, got, err)
		}
	}

	bob := newClient(t, hub, "Bob")
	mirrorHub(t, bob)
	for _, c := range []string{ada, bob} {
		cli(t, c, "sync", "origin")
		for _, id := range []string{first, second} {
			want := "hub#" + strconv.FormatUint(numbers[id], 10)
			s := show(t, c, want)
			if s.ID != id || len(s.Numbers) != 1 || s.Numbers[0].Provider != hubRepository ||
				s.Numbers[0].Number != numbers[id] {
				t.Errorf("%s in %s: %+v", want, filepath.Base(c), s)
			}
		}
	}

	// A later push: only the new issue needs one.
	third := create(t, bob, "Third")
	cli(t, bob, "comment", first, "-m", "Numbered already.")
	cli(t, bob, "sync", "origin")
	data, err = os.ReadFile(filepath.Join(hub, "needs-number"))
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Fields(string(data)); len(got) != 3 || got[2] != third {
		t.Errorf("needs a number after the second push: %v", got)
	}

	// A client may not number on the host itself.
	fourth := create(t, bob, "Fourth")
	bobRepo := openHost(t, bob)
	if _, err := bobRepo.Update(bg, fourth, new(issuez.Edit).SetProviderID(hubRepository+"#9"), host); err != nil {
		t.Fatal(err)
	}
	if out, err := gitTry(bob, env(), "issue", "sync", "origin"); err == nil {
		t.Errorf("a client's own number on the host was taken: %s", out)
	}
}

// mirrorHub names the hub as the client's issuez-host in .gitissuez, so
// hub#N is the hub's number.
func mirrorHub(t *testing.T, dir string) {
	t.Helper()
	cfg := "[host \"hub\"]\n\turl = " + hubRepository + "\n"
	if err := os.WriteFile(filepath.Join(dir, ".gitissuez"), []byte(cfg), 0o644); err != nil {
		t.Fatal(err)
	}
}
