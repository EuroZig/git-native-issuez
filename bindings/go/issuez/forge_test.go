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

// TestForgeID_String: an issue's IDs on .gitissuez's mirrors, read when
// the repository is opened, shown as gh#40.
func TestForgeID_String(t *testing.T) {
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
	for _, pid := range []string{"github:acme/app#40", "forgejo:acme/app#7"} {
		tip := git(t, dir, "commit-tree", tree, "-p", ref, "-m", "Record export\n\nProvider-ID: "+pid)
		git(t, dir, "update-ref", ref, tip)
	}
	i, err := r.Load(context.Background(), w.ID)
	if err != nil {
		t.Fatal(err)
	}
	want := []issuez.ForgeID{
		{Mirror: "github", Label: "gh", Number: 40, URL: "https://github.com/acme/app/issues/40"},
		{Mirror: "codeberg", Label: "codeberg", Number: 7, URL: "https://codeberg.org/acme/app/issues/7"},
	}
	if len(i.ForgeIDs) != len(want) {
		t.Fatalf("ForgeIDs = %v, want %v", i.ForgeIDs, want)
	}
	for k := range want {
		if i.ForgeIDs[k] != want[k] {
			t.Errorf("ForgeIDs[%d] = %+v, want %+v", k, i.ForgeIDs[k], want[k])
		}
	}
	if got := i.ForgeIDs[0].String(); got != "gh#40" {
		t.Errorf("String() = %q, want gh#40", got)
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
// number on a forge, which ForgeIDs and #n then read.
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
	if i.Number != 40 || len(i.ForgeIDs) != 1 || i.ForgeIDs[0].String() != "gh#40" {
		t.Fatalf("after SetProviderID: %d %v", i.Number, i.ForgeIDs)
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
