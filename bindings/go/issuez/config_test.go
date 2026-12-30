package issuez_test

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/EuroZig/git-native-issuez/bindings/go/issuez"
)

const sampleConfig = "# the team's\n[issue]\n\tworkflowStates = todo,doing\n" +
	"[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" +
	"[person \"ada\"]\n\tname = Ada\n\tgithub = ada-l\n" +
	"[view \"Late\"]\n\tview = timeline\n\tfilter = is:blocked\n" +
	"[nope]\n\tx = 1\n"

func configRepo(t *testing.T) (*issuez.Repo, string) {
	t.Helper()
	dir := initRepo(t)
	if err := os.WriteFile(filepath.Join(dir, ".gitissuez"), []byte(sampleConfig), 0o644); err != nil {
		t.Fatal(err)
	}
	return open(t, dir), dir
}

// covers: ConfigSetting_String, IssueSetting_String, PersonField_String, ViewKind_String
// covers: ViewScope_String, MilestoneScope_String, MilestoneSort_String
func TestRepo_Config(t *testing.T) {
	ctx := t.Context()
	r, _ := configRepo(t)
	c, err := r.Config(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Mirrors) != 1 || c.Mirrors[0] != (issuez.ConfigMirror{Name: "github", URL: "github:acme/app", Alias: "gh", IsDefault: true}) {
		t.Errorf("mirrors: %+v", c.Mirrors)
	}
	if c.Settings.MaxWrites != 500 || c.Settings.Deletions != "mirror" || c.Settings.PriorityLabel != "priority:" {
		t.Errorf("settings: %+v", c.Settings)
	}
	if c.Issue[issuez.IssueWorkflowStates] != "todo,doing" || len(c.Issue) != 1 {
		t.Errorf("issue: %+v", c.Issue)
	}
	if len(c.People) != 1 || c.People[0].Name != "Ada" || len(c.People[0].Logins) != 1 ||
		c.People[0].Logins[0] != (issuez.ConfigLogin{Mirror: "github", Login: "ada-l"}) {
		t.Errorf("people: %+v", c.People)
	}
	// What the file leaves out is the view's own default: a timeline's tree.
	if len(c.Views) != 1 || c.Views[0].Kind != issuez.ViewTimeline ||
		c.Views[0].Sort != issuez.SortStartDate || c.Views[0].Scope != issuez.ViewScopeOpen || !c.Views[0].Tree || c.Views[0].Key != 0 {
		t.Errorf("views: %+v", c.Views)
	}
	if len(c.Problems) != 1 || c.Problems[0].Line == 0 {
		t.Errorf("problems: %+v", c.Problems)
	}
	if issuez.ConfigMaxWrites.String() != "max_writes" || issuez.IssueWorkDays.String() != "work_days" ||
		issuez.PersonEmail.String() != "email" || issuez.ViewBoard.String() != "board" ||
		issuez.ViewScopeDone.String() != "done" || issuez.MilestoneScopeRetired.String() != "retired" ||
		issuez.MilestoneSortHealth.String() != "health" {
		t.Error("enum names")
	}
}

// covers: Repo_RemoveMirror, Repo_SetMirrorAlias, Repo_SetMirrorURL
func TestRepo_AddMirror(t *testing.T) {
	ctx := t.Context()
	r, dir := configRepo(t)
	c, err := r.AddMirror(ctx, "", "https://codeberg.org/acme/app", "cb", false)
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Mirrors) != 2 || c.Mirrors[1].Name != "codeberg" || c.Settings.DefaultMirror != "github" {
		t.Errorf("added: %+v", c)
	}
	if text, _ := os.ReadFile(filepath.Join(dir, ".gitissuez")); !strings.HasPrefix(string(text), "# the team's\n") {
		t.Errorf("comments: %q", text)
	}
	if _, err := r.AddMirror(ctx, "", "github:acme/app", "", false); !errors.Is(err, issuez.ErrInvalidValue) {
		t.Errorf("again: %v", err)
	}
	if c, err = r.SetMirrorAlias(ctx, "codeberg", "berg"); err != nil || c.Mirrors[1].Alias != "berg" {
		t.Errorf("alias: %v %+v", err, c)
	}
	if c, err = r.SetMirrorURL(ctx, "codeberg", "forgejo:acme/other"); err != nil || c.Mirrors[1].URL != "forgejo:acme/other" {
		t.Errorf("url: %v %+v", err, c)
	}
	if _, err := r.SetMirrorURL(ctx, "nope", "github:a/b"); !errors.Is(err, issuez.ErrNotFound) {
		t.Errorf("url of none: %v", err)
	}
	if c, err = r.RemoveMirror(ctx, "codeberg"); err != nil || len(c.Mirrors) != 1 || c.Settings.DefaultMirror != "" {
		t.Errorf("removed: %v %+v", err, c)
	}
}

// covers: Repo_SetIssueSetting
func TestRepo_SetConfigSetting(t *testing.T) {
	ctx := t.Context()
	r, _ := configRepo(t)
	c, err := r.SetConfigSetting(ctx, issuez.ConfigDeletions, "hub")
	if err != nil || c.Settings.Deletions != "hub" {
		t.Fatalf("set: %v %+v", err, c)
	}
	if _, err := r.SetConfigSetting(ctx, issuez.ConfigMaxDeletes, "lots"); !errors.Is(err, issuez.ErrInvalidValue) {
		t.Errorf("bad: %v", err)
	}
	if c, err = r.SetIssueSetting(ctx, issuez.IssueHoursPerDay, "6"); err != nil || c.Issue[issuez.IssueHoursPerDay] != "6" {
		t.Errorf("issue: %v %+v", err, c)
	}
	if c, err = r.SetIssueSetting(ctx, issuez.IssueWorkflowStates, ""); err != nil || c.Issue[issuez.IssueWorkflowStates] != "" {
		t.Errorf("unset: %v %+v", err, c)
	}
}

// covers: Repo_SetPersonField, Repo_SetPersonLogins, Repo_RemovePerson
func TestRepo_AddPerson(t *testing.T) {
	ctx := t.Context()
	r, _ := configRepo(t)
	c, err := r.AddPerson(ctx, "Ada Byron")
	if err != nil || len(c.People) != 2 || c.People[1].Key != "ada-2" {
		t.Fatalf("added: %v %+v", err, c)
	}
	if _, err = r.SetPersonField(ctx, "ada-2", issuez.PersonEmail, "ada@example.invalid"); err != nil {
		t.Fatal(err)
	}
	if c, err = r.SetPersonLogins(ctx, "ada-2", "github", "ada2 ada3"); err != nil ||
		c.People[1].Email != "ada@example.invalid" || len(c.People[1].Logins) != 2 {
		t.Errorf("logins: %v %+v", err, c)
	}
	if c, err = r.RemovePerson(ctx, "ada-2"); err != nil || len(c.People) != 1 {
		t.Errorf("removed: %v %+v", err, c)
	}
	if _, err := r.RemovePerson(ctx, "ada-2"); !errors.Is(err, issuez.ErrNotFound) {
		t.Errorf("again: %v", err)
	}
}

// covers: Repo_RemoveView
func TestRepo_SetView(t *testing.T) {
	ctx := t.Context()
	r, dir := configRepo(t)
	c, err := r.SetView(ctx, issuez.ConfigView{Name: "Bugs", Key: '6', Kind: issuez.ViewBoard, Filter: "label:bug", Reverse: true})
	if err != nil || len(c.Views) != 2 || c.Views[1].Key != '6' || !c.Views[1].Reverse || c.Views[1].Sort != issuez.SortRank {
		t.Fatalf("set: %v %+v", err, c)
	}
	if text, _ := os.ReadFile(filepath.Join(dir, ".gitissuez")); strings.Contains(string(text), "sort") {
		t.Errorf("a default written: %q", text)
	}
	for _, v := range []issuez.ConfigView{
		{Name: "x"},
		{Name: "x", Kind: 99},
		{Name: "x", Kind: issuez.ViewList, Sort: issuez.SortNumber},
		{Name: "x", Kind: issuez.ViewList, MilestoneSort: issuez.MilestoneSortDue},
		{Name: "x", Kind: issuez.ViewMilestones, Scope: issuez.ViewScopeAll},
		{Name: "x", Kind: issuez.ViewList, Filter: "is:overdue"},
	} {
		if _, err := r.SetView(ctx, v); !errors.Is(err, issuez.ErrInvalidValue) {
			t.Errorf("%+v: %v", v, err)
		}
	}
	if c, err = r.RemoveView(ctx, "Bugs"); err != nil || len(c.Views) != 1 {
		t.Errorf("removed: %v %+v", err, c)
	}
}

// covers: Repo_ViewMilestones
func TestRepo_ViewIssues(t *testing.T) {
	ctx := t.Context()
	r, _ := configRepo(t)
	for _, title := range []string{"b", "a", "c"} {
		if _, err := r.Create(ctx, new(issuez.Edit).SetTitle(title).AddLabel("bug"), ada); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := r.Create(ctx, new(issuez.Edit).SetTitle("other"), ada); err != nil {
		t.Fatal(err)
	}
	v := issuez.ConfigView{Kind: issuez.ViewList, Filter: "label:bug", Sort: issuez.SortTitle}
	page, err := r.ViewIssues(ctx, v, 2, "")
	if err != nil || len(page.Issues) != 2 || page.Issues[0].Title != "a" || page.Next == "" {
		t.Fatalf("page 1: %v %+v", err, page)
	}
	if page, err = r.ViewIssues(ctx, v, 2, page.Next); err != nil || len(page.Issues) != 1 ||
		page.Issues[0].Title != "c" || page.Next != "" {
		t.Fatalf("page 2: %v %+v", err, page)
	}
	if page, err = r.ViewIssues(ctx, v, 0, ""); err != nil || len(page.Issues) != 3 {
		t.Fatalf("all: %v %+v", err, page)
	}
	if _, err := r.CreateMilestone(ctx, new(issuez.MilestoneEdit).SetName("v1"), ada); err != nil {
		t.Fatal(err)
	}
	ms := issuez.ConfigView{Kind: issuez.ViewMilestones, Filter: "is:empty"}
	list, err := r.ViewMilestones(ctx, ms)
	if err != nil || len(list) != 1 || list[0].Name != "v1" {
		t.Fatalf("milestones: %v %+v", err, list)
	}
	if _, err := r.ViewIssues(ctx, ms, 0, ""); !errors.Is(err, issuez.ErrInvalidValue) {
		t.Errorf("a milestones view's issues: %v", err)
	}
	if _, err := r.ViewMilestones(ctx, v); !errors.Is(err, issuez.ErrInvalidValue) {
		t.Errorf("a list's milestones: %v", err)
	}
}
