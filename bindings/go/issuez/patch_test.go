package issuez_test

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/EuroZig/git-native-issuez/bindings/go/issuez"
)

var bob = issuez.Actor{Name: "Bob", Email: "bob@example.com"}

// code is a repository with a branch main and a branch fix of it, which
// changes the second of three lines of a.txt.
type code struct {
	t    *testing.T
	dir  string
	r    *issuez.Repo
	base issuez.OID
	fix  issuez.OID
}

func newCode(t *testing.T, opts ...issuez.Option) *code {
	t.Helper()
	c := &code{t: t, dir: initRepo(t)}
	git(t, c.dir, "checkout", "-q", "-b", "main")
	c.base = c.commit("Start", "one\ntwo\nthree\n")
	git(t, c.dir, "checkout", "-q", "-b", "fix")
	c.fix = c.commit("Shout", "one\nTWO\nthree\n")
	c.r = open(t, c.dir, opts...)
	return c
}

// commit commits a.txt with this text on the branch checked out.
func (c *code) commit(message, text string) issuez.OID {
	c.t.Helper()
	if err := os.WriteFile(filepath.Join(c.dir, "a.txt"), []byte(text), 0o644); err != nil {
		c.t.Fatal(err)
	}
	git(c.t, c.dir, "add", "a.txt")
	git(c.t, c.dir, "commit", "-q", "-m", message)
	return c.at("HEAD")
}

func (c *code) at(name string) issuez.OID {
	c.t.Helper()
	oid, err := issuez.ParseOID(git(c.t, c.dir, "rev-parse", name))
	if err != nil {
		c.t.Fatal(err)
	}
	return oid
}

// propose makes Ada's patch of fix, with what else e says.
func (c *code) propose(e *issuez.Edit) string {
	c.t.Helper()
	w, err := c.r.Create(c.t.Context(), e.SetTitle("Shout").SetBase("main").SetHead("fix"), ada)
	if err != nil {
		c.t.Fatal(err)
	}
	return w.ID
}

func (c *code) update(id string, e *issuez.Edit) *issuez.Write {
	c.t.Helper()
	w, err := c.r.Update(c.t.Context(), id, e, ada, issuez.Reload())
	if err != nil {
		c.t.Fatal(err)
	}
	return w
}

func (c *code) review(id string, v issuez.NewReview) *issuez.Write {
	c.t.Helper()
	w, err := c.r.Review(c.t.Context(), id, v, bob, issuez.Reload())
	if err != nil {
		c.t.Fatal(err)
	}
	return w
}

func (c *code) threads(id string, q issuez.ThreadsQuery) []issuez.Thread {
	c.t.Helper()
	out, err := c.r.PatchThreads(c.t.Context(), id, q)
	if err != nil {
		c.t.Fatal(err)
	}
	return out
}

func onLines(text string, first, last int) issuez.ReviewComment {
	return issuez.ReviewComment{Text: text, Path: "a.txt", FirstLine: first, LastLine: last}
}

// covers: Edit_SetHead, Edit_SetDraft, Edit_SetRevision, Edit_AddReviewer, Edit_RemoveReviewer
// covers: Edit_AddCloses, Edit_RemoveCloses, Patch_Latest
func TestEdit_SetBase(t *testing.T) {
	c := newCode(t)
	bug := create(t, c.r, "Too quiet")
	who := issuez.Person{Email: bob.Email}
	id := c.propose(new(issuez.Edit).SetDraft(true).AddReviewer(who).AddCloses(bug.ID))
	i, err := c.r.Load(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	p := i.Patch
	if i.Kind != issuez.KindPatch || p == nil {
		t.Fatalf("kind %v, patch %v", i.Kind, p)
	}
	if p.Status != issuez.PatchDraft || p.Base != "main" || p.Head != "fix" || !p.Merged.IsZero() {
		t.Errorf("patch %+v", p)
	}
	if r := p.Latest(); r == nil || r.Commit != c.fix || r.Base != c.base || r.RecordedIn != i.Tip ||
		r.Author.Name != "Ada" || r.At.IsZero() {
		t.Errorf("revision %+v", r)
	}
	if !slices.Equal(p.Reviewers, []issuez.Person{who}) || !slices.Equal(p.Closes, []string{bug.ID}) {
		t.Errorf("reviewers %v, closes %v", p.Reviewers, p.Closes)
	}

	more := c.commit("Louder", "one\nTWO!\nthree\n")
	w := c.update(id, new(issuez.Edit).SetRevision(issuez.OID{}).SetDraft(false).
		RemoveReviewer(who).RemoveCloses(bug.ID).AddComment("Handles that too"))
	p = w.Issue.Patch
	if p.Status != issuez.PatchOpen || p.Current != 2 || p.Latest().Commit != more ||
		p.Reviewers != nil || p.Closes != nil {
		t.Errorf("patch %+v", p)
	}
	p = c.update(id, new(issuez.Edit).SetRevision(c.fix).SetHead("")).Issue.Patch
	if p.Current != 1 || len(p.Revisions) != 2 || p.Head != "" {
		t.Errorf("patch %+v", p)
	}
	if (&issuez.Patch{}).Latest() != nil {
		t.Error("no revision has a latest one")
	}
	bugIssue, err := c.r.Load(t.Context(), bug.ID)
	if err != nil || bugIssue.Kind != issuez.KindIssue || bugIssue.Patch != nil {
		t.Errorf("issue %+v, %v", bugIssue, err)
	}
}

// Queries have patches only when asked.
func TestQuery_patches(t *testing.T) {
	c := newCode(t)
	create(t, c.r, "Too quiet")
	c.propose(new(issuez.Edit).AddReviewer(issuez.Person{Email: bob.Email}))
	for _, x := range []struct {
		q    issuez.Query
		want int
	}{
		{issuez.Query{}, 1},
		{issuez.Query{Patches: issuez.TriYes}, 1},
		{issuez.Query{Patches: issuez.TriAny}, 2},
		{issuez.Query{Patches: issuez.TriYes, ReviewRequested: []string{bob.Email}}, 1},
		{issuez.Query{Patches: issuez.TriYes, ReviewRequested: []string{ada.Email}}, 0},
	} {
		page, err := c.r.Query(t.Context(), x.q)
		if err != nil || len(page.Issues) != x.want {
			t.Errorf("%+v: %d issues, want %d (%v)", x.q, len(page.Issues), x.want, err)
		}
	}
}

// covers: Edit_ResolveThread, Edit_UnresolveThread
func TestEdit_ReplyTo(t *testing.T) {
	r := newRepo(t)
	w := create(t, r, "Talk")
	up := func(e *issuez.Edit) *issuez.Write {
		t.Helper()
		w, err := r.Update(t.Context(), w.ID, e, ada, issuez.Reload())
		if err != nil {
			t.Fatal(err)
		}
		return w
	}
	asked := up(new(issuez.Edit).AddComment("Why?")).Commit
	answer := up(new(issuez.Edit).AddComment("Because").ReplyTo(asked)).Commit
	got := up(new(issuez.Edit).ResolveThread(answer)).Issue.Comments
	if len(got) != 2 || !got[0].Resolved || got[1].ReplyTo != asked || got[1].Anchor != nil {
		t.Errorf("comments %+v", got)
	}
	if got = up(new(issuez.Edit).UnresolveThread(asked)).Issue.Comments; got[0].Resolved {
		t.Error("still resolved")
	}
}

// covers: Repo_PatchThreads
func TestRepo_Review(t *testing.T) {
	c := newCode(t)
	id := c.propose(new(issuez.Edit))
	old := onLines("Why was it quiet?", 2, 0)
	old.Side = issuez.SideOld
	w := c.review(id, issuez.NewReview{
		Verdict: issuez.VerdictRequestChanges, Summary: "Nearly",
		Comments: []issuez.ReviewComment{onLines("Too loud", 2, 3), old},
	})
	reviews := w.Issue.Patch.Reviews
	if len(reviews) != 1 || reviews[0].Comment != w.Commit || reviews[0].Revision != c.fix ||
		reviews[0].Verdict != issuez.VerdictRequestChanges || !reviews[0].Counts ||
		reviews[0].Author.Email != bob.Email {
		t.Errorf("reviews %+v", reviews)
	}
	comments := w.Issue.Comments
	if len(comments) != 3 {
		t.Fatalf("comments %+v", comments)
	}
	want := issuez.Anchor{Revision: c.fix, Path: "a.txt", Side: issuez.SideNew, FirstLine: 2, LastLine: 3}
	if a := comments[0].Anchor; a == nil || *a != want {
		t.Errorf("anchor %+v", a)
	}
	if comments[2].Verdict != issuez.VerdictRequestChanges || comments[2].Reviewed != c.fix {
		t.Errorf("summary %+v", comments[2])
	}

	// An answer alone is no review.
	w = c.review(id, issuez.NewReview{Verdict: issuez.VerdictComment, Comments: []issuez.ReviewComment{
		{Text: "By much", ReplyTo: comments[0].ID},
	}})
	if n := len(w.Issue.Patch.Reviews); n != 1 {
		t.Errorf("%d reviews", n)
	}

	// The lines move.
	c.commit("Number", "zero\nhalf\none\nTWO\nthree\n")
	c.update(id, new(issuez.Edit).SetRevision(issuez.OID{}))
	on := issuez.ThreadsQuery{Paths: []string{"a.txt"}}
	threads := c.threads(id, on)
	if len(threads) != 2 || threads[0].FirstLine != 4 || threads[0].LastLine != 5 ||
		threads[0].Path != "a.txt" || threads[1].Side != issuez.SideOld || threads[1].FirstLine != 2 {
		t.Fatalf("threads %+v", threads)
	}
	if said := threads[0].Comments; len(said) != 2 || said[1].Text != "By much" {
		t.Errorf("comments %+v", said)
	}
	on.Revision = c.fix
	if threads = c.threads(id, on); threads[0].FirstLine != 2 {
		t.Errorf("thread %+v", threads[0])
	}
	if err := os.WriteFile(filepath.Join(c.dir, "a.txt"), []byte("one\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	threads, err := c.r.PatchThreads(t.Context(), id, issuez.ThreadsQuery{WorkTree: true})
	if err != nil || !threads[0].Outdated || threads[0].Path != "" {
		t.Errorf("threads %+v, %v", threads, err)
	}

	// Judging the one before doesn't count for this one.
	w = c.review(id, issuez.NewReview{Verdict: issuez.VerdictApprove, Revision: c.fix})
	if last := w.Issue.Patch.Reviews[1]; last.Revision != c.fix || last.Counts {
		t.Errorf("review %+v", last)
	}

	ctx := t.Context()
	ok := onLines("Fine", 1, 1)
	for _, x := range []struct {
		what string
		v    issuez.NewReview
		opts []issuez.WriteOption
		want error
	}{
		{"nothing", issuez.NewReview{Verdict: issuez.VerdictComment}, nil, issuez.ErrInvalidValue},
		{"a line there isn't", issuez.NewReview{Verdict: issuez.VerdictComment,
			Comments: []issuez.ReviewComment{ok, onLines("x", 99, 0)}}, nil, issuez.ErrInvalidValue},
		{"a line that can't be", issuez.NewReview{Verdict: issuez.VerdictComment,
			Comments: []issuez.ReviewComment{ok, onLines("x", -1, 0)}}, nil, issuez.ErrInvalidValue},
		{"another revision", issuez.NewReview{Verdict: issuez.VerdictApprove, Revision: c.base},
			nil, issuez.ErrNotFound},
		{"changed meanwhile", issuez.NewReview{Verdict: issuez.VerdictApprove},
			[]issuez.WriteOption{issuez.ExpectTip(w.OldTip)}, issuez.ErrVersionMismatch},
	} {
		if _, err := c.r.Review(ctx, id, x.v, bob, x.opts...); !errors.Is(err, x.want) {
			t.Errorf("%s: %v, want %v", x.what, err, x.want)
		}
	}
	after, err := c.r.Load(ctx, id)
	if err != nil || after.Tip != w.NewTip {
		t.Errorf("a refused review wrote something: %v", err)
	}
}

// covers: Repo_EditDraft, Repo_RemoveDraft, Repo_RemoveDrafts
func TestRepo_AddDraft(t *testing.T) {
	c := newCode(t)
	ctx := t.Context()
	id := c.propose(new(issuez.Edit))
	add := func(x issuez.ReviewComment) issuez.OID {
		t.Helper()
		oid, err := c.r.AddDraft(ctx, id, x)
		if err != nil || oid.IsZero() {
			t.Fatal(oid, err)
		}
		return oid
	}
	first := add(onLines("Too loud", 2, 0))
	first, err := c.r.EditDraft(ctx, id, first, "Too loud?")
	if err != nil {
		t.Fatal(err)
	}
	second := add(onLines("Hm", 1, 0))
	if got := c.threads(id, issuez.ThreadsQuery{}); got != nil {
		t.Errorf("drafts shown unasked: %+v", got)
	}
	drafts := issuez.ThreadsQuery{Drafts: true}
	got := c.threads(id, drafts)
	if len(got) != 2 || !got[0].Comments[0].Draft || got[0].Comments[0].ID != first ||
		got[0].Comments[0].Text != "Too loud?" {
		t.Fatalf("drafts %+v", got)
	}
	if err := c.r.RemoveDraft(ctx, id, second); err != nil {
		t.Fatal(err)
	}
	if err := c.r.RemoveDraft(ctx, id, c.fix); !errors.Is(err, issuez.ErrNotFound) {
		t.Errorf("no such draft: %v", err)
	}
	var e *issuez.Error
	if err := c.r.RemoveDraft(ctx, id, issuez.OID{}); !errors.As(err, &e) || e.Code != issuez.CodeInvalidArgument {
		t.Errorf("zero draft: %v", err)
	}
	w := c.review(id, issuez.NewReview{Verdict: issuez.VerdictApprove, Drafts: true})
	if n := len(w.Issue.Comments); n != 2 || w.Issue.Comments[0].Draft {
		t.Errorf("comments %+v", w.Issue.Comments)
	}
	add(onLines("Never mind", 1, 0))
	if err := c.r.RemoveDrafts(ctx, id); err != nil {
		t.Fatal(err)
	}
	for _, x := range c.threads(id, drafts) {
		if x.Comments[0].Draft {
			t.Errorf("a draft is left: %+v", x)
		}
	}
}

func TestRepo_DiffCommits(t *testing.T) {
	c := newCode(t)
	ctx := t.Context()
	d, err := c.r.DiffCommits(ctx, c.base, c.fix, issuez.DiffOptions{Context: -1})
	if err != nil {
		t.Fatal(err)
	}
	if d.TooLong || len(d.Files) != 1 {
		t.Fatalf("diff %+v", d)
	}
	f := d.Files[0]
	if f.Status != issuez.FileModified || f.OldPath != "a.txt" || f.NewPath != "a.txt" ||
		f.NewMode != 0o100644 || f.OldBlob.IsZero() || f.Added != 1 || f.Deleted != 1 || len(f.Hunks) != 1 {
		t.Errorf("file %+v", f)
	}
	want := []issuez.DiffLine{
		{Kind: issuez.LineDeleted, Old: 2, Text: "two"},
		{Kind: issuez.LineAdded, New: 2, Text: "TWO"},
	}
	if h := f.Hunks[0]; h.OldStart != 2 || h.NewCount != 1 || !slices.Equal(h.Lines, want) {
		t.Errorf("hunk %+v", h)
	}
	// Three lines around a change unless told: all of this file.
	d, err = c.r.DiffCommits(ctx, c.base, c.fix, issuez.DiffOptions{})
	if err != nil || len(d.Files[0].Hunks[0].Lines) != 4 {
		t.Errorf("diff %+v, %v", d, err)
	}

	git(t, c.dir, "mv", "a.txt", "b.txt")
	git(t, c.dir, "commit", "-q", "-m", "Move")
	d, err = c.r.DiffCommits(ctx, c.fix, c.at("HEAD"), issuez.DiffOptions{NoHunks: true})
	if err != nil || len(d.Files) != 1 || d.Files[0].Status != issuez.FileRenamed ||
		d.Files[0].Similarity != 100 || d.Files[0].Hunks != nil {
		t.Errorf("diff %+v, %v", d, err)
	}
	d, err = c.r.DiffCommits(ctx, issuez.OID{}, c.fix, issuez.DiffOptions{Paths: []string{"b.txt"}})
	if err != nil || d.Files != nil {
		t.Errorf("diff %+v, %v", d, err)
	}
	gone, err := issuez.ParseOID("1234567890123456789012345678901234567890")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = c.r.DiffCommits(ctx, gone, c.fix, issuez.DiffOptions{}); !errors.Is(err, issuez.ErrNotFound) {
		t.Errorf("a commit that isn't here: %v", err)
	}
}

func TestRepo_RangeDiff(t *testing.T) {
	c := newCode(t)
	text := "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\n"
	before := c.commit("Count on", text)
	git(t, c.dir, "checkout", "-q", "-b", "again", "HEAD~1")
	after := c.commit("Count on\n\nTo eight.", text)
	got, err := c.r.RangeDiff(t.Context(),
		issuez.PatchRevision{Base: c.base, Commit: before}, issuez.PatchRevision{Base: c.base, Commit: after})
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0].Change != issuez.CommitSame || got[0].Subject != "Shout" || got[0].Lines != nil ||
		got[1].Change != issuez.CommitChanged || got[1].Old != before || got[1].New != after || len(got[1].Lines) == 0 {
		t.Errorf("pairs %+v", got)
	}
	if _, err := c.r.RangeDiff(t.Context(), issuez.PatchRevision{}, issuez.PatchRevision{}); err == nil {
		t.Error("no commits at all")
	}
}

// covers: Repo_PreviewMerge
func TestRepo_MergePatch(t *testing.T) {
	c := newCode(t)
	ctx := t.Context()
	bug := create(t, c.r, "Too quiet")
	first := create(t, c.r, "First this")
	id := c.propose(new(issuez.Edit).AddCloses(bug.ID).AddBlocker(first.ID))
	said := c.review(id, issuez.NewReview{Verdict: issuez.VerdictRequestChanges, Summary: "No"}).Commit

	m, err := c.r.PreviewMerge(ctx, id, issuez.MergeOptions{RequiredApprovals: new(2)})
	if err != nil {
		t.Fatal(err)
	}
	if m.Outcome != issuez.MergeRefused || m.Base != "main" || m.Revision != c.fix || !m.ConflictsKnown {
		t.Errorf("preview %+v", m)
	}
	kinds := map[issuez.ObstacleKind]issuez.Obstacle{}
	for _, o := range m.Obstacles {
		if !o.CanForce || o.Message == "" {
			t.Errorf("obstacle %+v", o)
		}
		kinds[o.Kind] = o
	}
	if o := kinds[issuez.ObstacleApprovals]; o.Have != 0 || o.Need != 2 {
		t.Errorf("approvals %+v", o)
	}
	if o := kinds[issuez.ObstacleChangesRequested]; o.Person == nil || o.Person.Email != bob.Email || o.Review != said {
		t.Errorf("changes requested %+v", o)
	}
	if o := kinds[issuez.ObstacleBlockedBy]; o.Blocker != first.ID {
		t.Errorf("blocked by %+v", o)
	}

	merge := func(o issuez.MergeOptions) *issuez.Merge {
		t.Helper()
		m, err := c.r.MergePatch(ctx, id, o, ada)
		if err != nil {
			t.Fatal(err)
		}
		return m
	}
	if m = merge(issuez.MergeOptions{}); m.Outcome != issuez.MergeRefused || len(m.Obstacles) != 2 {
		t.Errorf("merge %+v", m)
	}

	// Both sides change the line.
	git(t, c.dir, "checkout", "-q", "main")
	c.commit("Whisper", "one\n(two)\nthree\n")
	if m = merge(issuez.MergeOptions{Force: true}); m.Outcome != issuez.MergeConflicts ||
		!slices.Equal(m.Conflicts, []string{"a.txt"}) {
		t.Errorf("merge %+v", m)
	}
	git(t, c.dir, "reset", "-q", "--hard", "HEAD~1")
	git(t, c.dir, "commit", "-q", "--allow-empty", "-m", "Meanwhile")

	_, err = c.r.MergePatch(ctx, id, issuez.MergeOptions{Force: true, Strategy: issuez.StrategyFFOnly}, ada)
	if !errors.Is(err, issuez.ErrGuard) {
		t.Errorf("fast-forward: %v", err)
	}
	if m = merge(issuez.MergeOptions{Force: true, DryRun: true}); m.Outcome != issuez.MergeReady ||
		!m.Commit.IsZero() || len(m.Closes) != 1 || m.Closes[0].Result != issuez.ClosingClosed {
		t.Errorf("dry run %+v", m)
	}
	m = merge(issuez.MergeOptions{
		Force: true, Revision: c.fix, Strategy: issuez.StrategySquash, Message: "Shout, at last", DeleteHead: true,
	})
	if m.Outcome != issuez.MergeMerged || m.Commit != c.at("main") || m.Trouble != nil ||
		m.Head != "fix" || m.HeadLocal != issuez.HeadDeleted || m.HeadRemote != 0 || m.LocalBase != 0 {
		t.Errorf("merge %+v", m)
	}
	if len(m.Closes) != 1 || m.Closes[0].ID != bug.ID || m.Closes[0].Title != "Too quiet" {
		t.Errorf("closes %+v", m.Closes)
	}
	if got := git(t, c.dir, "log", "-1", "--format=%s", "main"); got != "Shout, at last" {
		t.Errorf("message %q", got)
	}
	i, err := c.r.Load(ctx, id)
	if err != nil || i.Patch.Status != issuez.PatchMerged || i.Patch.Merged != c.fix {
		t.Errorf("patch %+v, %v", i.Patch, err)
	}
	if _, err = c.r.PreviewMerge(ctx, bug.ID, issuez.MergeOptions{}); !errors.Is(err, issuez.ErrInvalidValue) {
		t.Errorf("an issue: %v", err)
	}
}

// The merge is made on the remote, and the branch here follows.
func TestWithPatchRemote(t *testing.T) {
	c := newCode(t)
	hub := initRepo(t, "--bare")
	git(t, c.dir, "remote", "add", "origin", hub)
	git(t, c.dir, "push", "-q", "origin", "main", "fix")
	git(t, c.dir, "fetch", "-q", "origin")
	c.r = open(t, c.dir, issuez.WithPatchRemote("origin"))
	id := c.propose(new(issuez.Edit))
	m, err := c.r.MergePatch(t.Context(), id, issuez.MergeOptions{DeleteHead: true}, ada)
	if err != nil {
		t.Fatal(err)
	}
	if m.Outcome != issuez.MergeMerged || m.Trouble != nil || m.LocalBase != issuez.BaseMoved ||
		m.HeadRemote != issuez.HeadDeleted {
		t.Errorf("merge %+v", m)
	}
	if got := git(t, hub, "rev-parse", "main"); got != m.Commit.String() {
		t.Errorf("main there is %s, want %s", got, m.Commit)
	}
}
