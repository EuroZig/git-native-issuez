package issuez_test

import (
	"slices"
	"testing"

	"github.com/EuroZig/git-native-issuez/bindings/go/issuez"
)

func texts(c issuez.Completion) []string {
	var out []string
	for _, it := range c.Items {
		out = append(out, it.Text)
	}
	return out
}

// covers: CompletionKind_String
func TestRepo_CompleteFilter(t *testing.T) {
	ctx := t.Context()
	r := newRepo(t)
	create(t, r, "Login", "bug", "ui")
	create(t, r, "Crash", "bug", "rebuild")
	c, err := r.CompleteFilter(ctx, "x -l:bu y", 6, 0)
	if err != nil {
		t.Fatal(err)
	}
	if c.Start != 2 || c.End != 7 || !slices.Equal(texts(c), []string{"-label:bug", "-label:rebuild"}) {
		t.Fatalf("%+v", c)
	}
	it := c.Items[0]
	if it.Display != "bug" || it.Kind != issuez.CompletionLabel || it.Detail != "2 issues" ||
		it.Score <= 0 || !slices.Equal(it.Positions, []int{0, 1}) {
		t.Errorf("%+v", it)
	}
	if it.Kind.String() != "label" {
		t.Errorf("kind %s", it.Kind)
	}
	keys, err := r.CompleteFilter(ctx, "", 0, 2)
	if err != nil || !slices.Equal(texts(keys), []string{"label:", "milestone:"}) ||
		keys.Items[0].Kind != issuez.CompletionKey {
		t.Errorf("keys: %v %+v", err, keys)
	}
	none, err := r.CompleteFilter(ctx, "zzz", 3, 0)
	if err != nil || len(none.Items) != 0 {
		t.Errorf("nothing: %v %+v", err, none)
	}
}

func TestRepo_CompleteMilestoneFilter(t *testing.T) {
	ctx := t.Context()
	r := newRepo(t)
	if _, err := r.CreateMilestone(ctx, new(issuez.MilestoneEdit).SetName("2026 Q4"), ada); err != nil {
		t.Fatal(err)
	}
	c, err := r.CompleteMilestoneFilter(ctx, "is:ov", 5, 0)
	if err != nil || len(c.Items) == 0 || c.Items[0].Text != "is:overdue" || c.Items[0].Kind != issuez.CompletionIs {
		t.Fatalf("is: %v %+v", err, c)
	}
	// A name with a blank, by its longest piece.
	c, err = r.CompleteMilestoneFilter(ctx, "q4", 2, 0)
	if err != nil || len(c.Items) != 1 || c.Items[0].Text != "2026" || c.Items[0].Display != "2026 Q4" ||
		c.Items[0].Kind != issuez.CompletionMilestone {
		t.Fatalf("name: %v %+v", err, c)
	}
}

func TestFuzzyMatch(t *testing.T) {
	score, pos, ok := issuez.FuzzyMatch("V1", "Q4 v1 later")
	if !ok || !slices.Equal(pos, []int{3, 4}) {
		t.Fatalf("%d %v %v", score, pos, ok)
	}
	if better, _, _ := issuez.FuzzyMatch("v1", "v1.0"); better <= score {
		t.Errorf("v1.0 %d, Q4 v1 later %d", better, score)
	}
	if _, _, ok := issuez.FuzzyMatch("ub", "bug"); ok {
		t.Error("out of order matched")
	}
	if score, pos, ok := issuez.FuzzyMatch("", "bug"); !ok || score != 0 || pos != nil {
		t.Errorf("empty: %d %v %v", score, pos, ok)
	}
}
