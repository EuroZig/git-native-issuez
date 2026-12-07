package issuez_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"github.com/EuroZig/git-native-issuez/bindings/go/issuez"
)

// TestNumber_String: an issue's numbers as written, .gitissuez's mirrors
// first in their order (read when the repository is opened), then the
// others; String is the Provider-ID.
func TestNumber_String(t *testing.T) {
	dir := initRepo(t)
	cfg := "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" +
		"[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n"
	if err := os.WriteFile(filepath.Join(dir, ".gitissuez"), []byte(cfg), 0o644); err != nil {
		t.Fatal(err)
	}
	r := open(t, dir)
	w := create(t, r, "Mirrored")
	ref := "refs/issues/" + w.ID
	tree := git(t, dir, "hash-object", "-t", "tree", "-w", "/dev/null")
	for _, pid := range []string{"github:other/x#1", "github:acme/app#40", "forgejo:acme/app#7"} {
		tip := git(t, dir, "commit-tree", tree, "-p", ref, "-m", "Record export\n\nProvider-ID: "+pid)
		git(t, dir, "update-ref", ref, tip)
	}
	i, err := r.Load(context.Background(), w.ID)
	if err != nil {
		t.Fatal(err)
	}
	want := []issuez.Number{
		{Provider: "github:acme/app", Number: 40},
		{Provider: "forgejo:acme/app", Number: 7},
		{Provider: "github:other/x", Number: 1},
	}
	if len(i.Numbers) != len(want) {
		t.Fatalf("Numbers = %v, want %v", i.Numbers, want)
	}
	for k := range want {
		if i.Numbers[k] != want[k] {
			t.Errorf("Numbers[%d] = %+v, want %+v", k, i.Numbers[k], want[k])
		}
	}
	if got := i.Numbers[0].String(); got != "github:acme/app#40" {
		t.Errorf("String() = %q, want github:acme/app#40", got)
	}
}

// mirroredRepo is a repository whose .gitissuez has one mirror,
// github:acme/app (so its numbers are what #n names), opened.
func mirroredRepo(t *testing.T) (*issuez.Repo, string) {
	t.Helper()
	dir := initRepo(t)
	cfg := "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n"
	if err := os.WriteFile(filepath.Join(dir, ".gitissuez"), []byte(cfg), 0o644); err != nil {
		t.Fatal(err)
	}
	return open(t, dir), dir
}

// trailerCommit adds a commit with message to issue id, as another tool
// (an export, an older client) writes one.
func trailerCommit(t *testing.T, dir, id, message string) {
	t.Helper()
	ref := "refs/issues/" + id
	tree := git(t, dir, "hash-object", "-t", "tree", "-w", "/dev/null")
	tip := git(t, dir, "commit-tree", tree, "-p", ref, "-m", message)
	git(t, dir, "update-ref", ref, tip)
}

// exported gives issue id the GitHub number n (its Provider-ID).
func exported(t *testing.T, dir, id string, n int) {
	t.Helper()
	trailerCommit(t, dir, id, "Record export\n\nProvider-ID: github:acme/app#"+strconv.Itoa(n))
}

// TestEdit_SetNumber: X-Number isn't written any more; the op is refused.
func TestEdit_SetNumber(t *testing.T) {
	r := newRepo(t)
	_, err := r.Create(context.Background(), new(issuez.Edit).SetTitle("N").SetNumber(7), ada)
	var e *issuez.Error
	if !errors.As(err, &e) || len(e.Problems) == 0 || e.Problems[0].Kind != issuez.ProblemReadOnlyField {
		t.Fatalf("SetNumber: %v", err)
	}
}

// TestEdit_SetProviderID: alone in an update, a record of the issue's
// number on a forge, which Numbers and #n then read.
func TestEdit_SetProviderID(t *testing.T) {
	ctx := context.Background()
	r, _ := mirroredRepo(t)
	w := create(t, r, "Recorded")
	if _, err := r.Update(ctx, w.ID, new(issuez.Edit).SetProviderID("github:acme/app#40"), ada); err != nil {
		t.Fatal(err)
	}
	i, err := r.Load(ctx, w.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(i.Numbers) != 1 || i.Numbers[0].String() != "github:acme/app#40" {
		t.Fatalf("after SetProviderID: %v", i.Numbers)
	}
	if got, err := r.ResolveNumber(ctx, 40); err != nil || got != w.ID {
		t.Fatalf("#40: %q %v", got, err)
	}
	for _, bad := range []string{"not an ID", "github:acme/app", "forgejo:#3"} {
		if _, err := r.Update(ctx, w.ID, new(issuez.Edit).SetProviderID(bad), ada); err == nil {
			t.Errorf("update took a malformed Provider-ID %q", bad)
		}
		e := new(issuez.Edit).SetTitle("T").SetProviderID(bad)
		if _, err := r.Create(ctx, e, ada); err == nil {
			t.Errorf("create took a malformed Provider-ID %q", bad)
		}
	}
	// Another tracker's ID is kept as it is.
	e := new(issuez.Edit).SetTitle("Imported").SetProviderID("gitlab:group/app#3")
	if _, err := r.Create(ctx, e, ada); err != nil {
		t.Errorf("create refused another tracker's Provider-ID: %v", err)
	}
}
