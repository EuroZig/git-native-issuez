package issuez

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/EuroZig/git-native-issuez/bindings/go/issuez/internal/enumgen"
)

// TestEnumsGenerated: enums_gen.go is what internal/enumgen writes from
// the package (go generate).
func TestEnumsGenerated(t *testing.T) {
	names, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	files := map[string][]byte{}
	for _, n := range names {
		if files[n], err = os.ReadFile(n); err != nil {
			t.Fatal(err)
		}
	}
	want, err := enumgen.Generate(files)
	if err != nil {
		t.Fatal(err)
	}
	if string(want) != string(files["enums_gen.go"]) {
		t.Fatal("enums_gen.go is stale: run go generate in bindings/go/issuez")
	}
}

// TestEnumNames: one name of each enum, written by hand, as a check on the
// generator: TestEnumsGenerated only says enums_gen.go is what it writes.
//
// covers: AuthorPolicy_String, ChangeKind_String, EntryKind_String, FsckKind_String, Kind_String
// covers: LogLevel_String, MilestoneStatus_String, Priority_String, ProblemKind_String
// covers: PushAction_String, RevisionKind_String, Sort_String
// covers: Tri_String, Verb_String, PatchStatus_String, Verdict_String, Side_String
// covers: FileStatus_String, LineKind_String, CommitChange_String, MergeStrategy_String
// covers: MergeOutcome_String, BranchMove_String, BranchDelete_String, ObstacleKind_String
// covers: ClosingResult_String
func TestEnumNames(t *testing.T) {
	for _, c := range []struct {
		v    fmt.Stringer
		want string
	}{
		{AuthorEnforce, "enforce"},
		{AuthorPolicy(99), "AuthorPolicy(99)"},
		{ChangeRemoved, "removed"},
		{EntryCommentEdit, "comment_edit"},
		{FsckQuarantined, "quarantined"},
		{KindMilestone, "milestone"},
		{LogWarn, "warn"},
		{MilestoneCompleted, "completed"},
		{PriorityNone, "none"},
		{PriorityCritical, "critical"},
		{ProblemTooLong, "too_long"},
		{PushFastForward, "fast_forward"},
		{RevisionEdit, "edit"},
		{SortDueDate, "due_date"},
		{TriAny, "any"},
		{VerbInherit, "inherit"},
		{KindPatch, "patch"},
		{PatchMerged, "merged"},
		{VerdictRequestChanges, "request_changes"},
		{SideOld, "old"},
		{FileTypeChanged, "type_changed"},
		{LineContext, "context"},
		{CommitChanged, "changed"},
		{StrategyFFOnly, "ff_only"},
		{MergeSuperseded, "superseded"},
		{BaseInUse, "in_use"},
		{HeadDeleted, "deleted"},
		{ObstacleBlockedBy, "blocked_by"},
		{ClosingMissing, "missing"},
	} {
		if got := c.v.String(); got != c.want || fmt.Sprint(c.v) != c.want {
			t.Errorf("%T: String() = %q, %%v = %q, want %q", c.v, got, fmt.Sprint(c.v), c.want)
		}
	}
}
