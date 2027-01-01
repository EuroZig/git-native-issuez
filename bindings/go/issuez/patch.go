package issuez

/*
#include "issuez.h"
*/
import "C"

import (
	"context"
	"runtime"
	"time"
)

// Patch is what a patch has beyond an issue's fields (Issue.Patch). One is
// made and changed like any issue: Create with Edit.SetBase proposes a
// branch, Update with Edit.SetRevision records its new commits.
type Patch struct {
	Status PatchStatus
	Base   string // the branch it is to be merged into
	Head   string // the branch it comes from; "" for none
	// The commits proposed, in the order they were recorded first. git
	// keeps each, whatever happens to the branch.
	Revisions []PatchRevision
	// The number of the one proposed now, from 1: Revisions[Current-1]. 0
	// for none.
	Current int
	Merged  OID // the revision merged; zero otherwise
	// Every review, oldest first. Their summaries are comments too.
	Reviews []Review
	// Whose review is asked for, whether they gave one or not.
	Reviewers []Person
	// The issues merging it closes.
	Closes []string
}

// Latest is the revision proposed now, nil for none.
func (p *Patch) Latest() *PatchRevision {
	if p.Current < 1 || p.Current > len(p.Revisions) {
		return nil
	}
	return &p.Revisions[p.Current-1]
}

// PatchStatus is where a patch is in its life.
type PatchStatus uint32

const (
	PatchOpen   PatchStatus = C.ISSUEZ_PATCH_OPEN
	PatchDraft  PatchStatus = C.ISSUEZ_PATCH_DRAFT // open, and not ready for review
	PatchMerged PatchStatus = C.ISSUEZ_PATCH_MERGED
	PatchClosed PatchStatus = C.ISSUEZ_PATCH_CLOSED // without being merged
)

// PatchRevision is a commit a patch proposed: what it changes is the diff
// from Base to Commit.
type PatchRevision struct {
	Commit OID
	// Its merge base with the base branch then; zero when unknown.
	Base OID
	// The commit of the issue that recorded it first.
	RecordedIn OID
	// Who recorded it, whoever synced first, and when: the commit says who
	// wrote it.
	Author Person
	At     time.Time
}

// Review is a verdict on one revision of a patch.
type Review struct {
	Comment  OID // the comment with its summary
	Revision OID // the revision it judges
	Verdict  Verdict
	Author   Person
	At       time.Time
	// An approval that counts (of the current revision, not the author's
	// own), or a change request that stands.
	Counts bool
}

// Verdict is what a review says.
type Verdict uint32

const (
	VerdictApprove Verdict = C.ISSUEZ_VERDICT_APPROVE
	// Stands in a merge's way until its reviewer's next verdict.
	VerdictRequestChanges Verdict = C.ISSUEZ_VERDICT_REQUEST_CHANGES
	// Neither.
	VerdictComment Verdict = C.ISSUEZ_VERDICT_COMMENT
)

// Side is which version of a file lines are counted in.
type Side uint32

const (
	SideNew Side = C.ISSUEZ_SIDE_NEW
	SideOld Side = C.ISSUEZ_SIDE_OLD // as in the base, for deleted lines
)

// Anchor is where a comment was written: in which revision, file and
// lines. Where that is now: Repo.PatchThreads.
type Anchor struct {
	Revision OID
	Path     string
	Side     Side
	// 0: on the whole file.
	FirstLine, LastLine int
}

func goAnchor(a *C.issuez_anchor) Anchor {
	return Anchor{
		Revision: goOID(a.revision), Path: goStr(a.path), Side: Side(a.side),
		FirstLine: int(a.first_line), LastLine: int(a.last_line),
	}
}

func goPatch(i *C.issuez_issue) *Patch {
	p := C.issuez_issue_patch(i)
	if p == nil {
		return nil
	}
	return &Patch{
		Status: PatchStatus(p.status), Base: goStr(p.base), Head: goStr(p.head),
		Current: int(p.current), Merged: goOID(p.merged_revision),
		Revisions: goList(C.issuez_issue_revision_count(i), func(k C.size_t) PatchRevision {
			r := C.issuez_issue_revision_at(i, k)
			return PatchRevision{
				Commit: goOID(r.commit), Base: goOID(r.base), RecordedIn: goOID(r.recorded_in),
				Author: goPerson(r.author), At: goTime(r.at),
			}
		}),
		Reviews: goList(C.issuez_issue_review_count(i), func(k C.size_t) Review {
			r := C.issuez_issue_review_at(i, k)
			return Review{
				Comment: goOID(r.comment), Revision: goOID(r.revision), Verdict: Verdict(r.verdict),
				Author: goPerson(r.author), At: goTime(r.at), Counts: bool(r.counts),
			}
		}),
		Reviewers: goList(C.issuez_issue_reviewer_count(i), func(k C.size_t) Person {
			return goPerson(C.issuez_issue_reviewer_at(i, k))
		}),
		Closes: goStrs(C.issuez_issue_closes_count(i), func(k C.size_t) C.issuez_str {
			return C.issuez_issue_closes_at(i, k)
		}),
	}
}

// ─── Edits ─────────────────────────────────────────────────────────────

// SetBase makes a Create propose a patch, to be merged into this branch;
// what it proposes is SetRevision, or what the branch of SetHead is at. On
// an Update it is another branch to merge into.
func (e *Edit) SetBase(branch string) *Edit { return e.str(VerbSet, FieldBase, branch) }

// SetHead sets the branch a patch comes from; "" clears it (updates only).
func (e *Edit) SetHead(branch string) *Edit { return e.optional(FieldHead, branch) }

// SetRevision records commit as what a patch proposes now; the zero OID
// what its head branch is at. One it has had is proposed again.
func (e *Edit) SetRevision(commit OID) *Edit {
	return e.add(op{verb: VerbSet, target: uint32(FieldRevision), oid: commit})
}

// SetDraft says whether a patch is a draft, not ready for review.
func (e *Edit) SetDraft(draft bool) *Edit { return e.num(VerbSet, FieldDraft, b2i(draft)) }

// AddReviewer asks p (its Email, and its UserID if set) to review a patch.
func (e *Edit) AddReviewer(p Person) *Edit {
	return e.add(op{verb: VerbAdd, target: uint32(FieldReviewers), person: p})
}

// RemoveReviewer takes the request back.
func (e *Edit) RemoveReviewer(p Person) *Edit {
	return e.add(op{verb: VerbRemove, target: uint32(FieldReviewers), person: p})
}

// AddCloses adds an issue, by UUID, that merging the patch closes.
func (e *Edit) AddCloses(id string) *Edit { return e.str(VerbAdd, FieldCloses, id) }

// RemoveCloses takes one off.
func (e *Edit) RemoveCloses(id string) *Edit { return e.str(VerbRemove, FieldCloses, id) }

// ReplyTo makes the comment of AddComment an answer to comment, on an issue
// or a patch.
func (e *Edit) ReplyTo(comment OID) *Edit {
	return e.add(op{verb: VerbSet, target: C.ISSUEZ_OPT_REPLY_TO, oid: comment})
}

// ResolveThread makes an update settle the thread comment is in: a commit
// of its own, with only SetSubject beside it.
func (e *Edit) ResolveThread(comment OID) *Edit {
	return e.add(op{verb: VerbSet, target: C.ISSUEZ_OPT_RESOLVE_THREAD, oid: comment})
}

// UnresolveThread makes an update open the thread again.
func (e *Edit) UnresolveThread(comment OID) *Edit {
	return e.add(op{verb: VerbSet, target: C.ISSUEZ_OPT_UNRESOLVE_THREAD, oid: comment})
}

// ─── Threads ───────────────────────────────────────────────────────────

// Thread is a comment and its answers, and where the lines it is on are in
// the revision asked for.
type Thread struct {
	Resolved bool
	// Its lines changed or went since: it has no place, and
	// Comments[0].Anchor says where it was.
	Outdated bool
	// "" when outdated, or on no file.
	Path string
	Side Side
	// 0: on the whole file.
	FirstLine, LastLine int
	// The one that starts it, then the answers, oldest first. Without
	// Reactions, History and Edits, which Issue.Comments has.
	Comments []Comment
}

// ThreadsQuery says which threads, and in what. The zero value: all, in
// the current revision.
type ThreadsQuery struct {
	Revision OID  // another revision, or any commit
	WorkTree bool // the work tree's files instead; HEAD's in a bare repository
	Drafts   bool // with the drafts in this repository (AddDraft)
	Paths    []string
}

// PatchThreads is the comments of a patch as threads. They follow their
// lines through changes and renames. An issue's are on no file.
func (r *Repo) PatchThreads(ctx context.Context, id string, q ThreadsQuery) ([]Thread, error) {
	var list []op
	if !q.Revision.IsZero() {
		list = append(list, op{verb: VerbSet, target: uint32(FieldRevision), oid: q.Revision})
	}
	if q.WorkTree {
		list = append(list, op{verb: VerbSet, target: C.ISSUEZ_OPT_WORK_TREE, num: 1})
	}
	if q.Drafts {
		list = append(list, op{verb: VerbSet, target: C.ISSUEZ_OPT_DRAFTS, num: 1})
	}
	addAll(C.ISSUEZ_OPT_PATH, q.Paths)(&list)
	var pin runtime.Pinner
	defer pin.Unpin()
	ops, n := cOps(&pin, list)
	return fetch(ctx, r, func(a cArgs, t **C.issuez_threads) C.issuez_code {
		return C.issuez_patch_threads(a.repo, cStr(id), ops, n, a.tok, t, a.cerr)
	}, func(ts *C.issuez_threads) []Thread {
		defer C.issuez_threads_free(ts)
		return goList(C.issuez_threads_len(ts), func(k C.size_t) Thread {
			t := C.issuez_threads_at(ts, k)
			return Thread{
				Resolved: bool(t.resolved), Outdated: bool(t.outdated),
				Path: goStr(t.path), Side: Side(t.side),
				FirstLine: int(t.first_line), LastLine: int(t.last_line),
				Comments: goList(t.comment_count, func(k C.size_t) Comment {
					return goComment(C.issuez_thread_comment_at(t, k))
				}),
			}
		})
	})
}

// ─── Diffs ─────────────────────────────────────────────────────────────

// CommitDiff is what two commits differ in.
type CommitDiff struct {
	Files []DiffFile // by path, as git orders them
	// The hunks are too many to hand out: there are none. Ask for single
	// files (DiffOptions.Paths).
	TooLong bool
}

// DiffFile is a file that changed.
type DiffFile struct {
	Status  FileStatus
	OldPath string // "" when added
	NewPath string // "" when deleted
	// As in a tree: 0o100644, 0o100755, 0o120000 (a symlink), 0o160000 (a
	// submodule); 0 for none.
	OldMode, NewMode uint32
	// Zero for none.
	OldBlob, NewBlob OID
	Similarity       int // FileRenamed, FileCopied: in percent
	// It has no lines: no hunks, and nothing is counted.
	Binary         bool
	Added, Deleted int
	Hunks          []DiffHunk
}

// FileStatus is what happened to a file.
type FileStatus uint32

const (
	FileAdded       FileStatus = C.ISSUEZ_FILE_ADDED
	FileDeleted     FileStatus = C.ISSUEZ_FILE_DELETED
	FileModified    FileStatus = C.ISSUEZ_FILE_MODIFIED
	FileRenamed     FileStatus = C.ISSUEZ_FILE_RENAMED
	FileCopied      FileStatus = C.ISSUEZ_FILE_COPIED
	FileTypeChanged FileStatus = C.ISSUEZ_FILE_TYPE_CHANGED // a file that became a symlink, say
)

// DiffHunk is a change and the lines around it.
type DiffHunk struct {
	// From 1; the line before when the hunk has none on that side.
	OldStart, OldCount int
	NewStart, NewCount int
	Section            string // what git found it to be in: a function's line, often
	Lines              []DiffLine
}

// DiffLine is a line of a hunk, its number 0 in the file that hasn't it.
type DiffLine struct {
	Kind     LineKind
	Old, New int
	Text     string // without its LF; bytes of any encoding
	// The file ends here without an LF.
	NoNewline bool
}

// LineKind is which of the two files have a line.
type LineKind uint32

const (
	LineContext LineKind = C.ISSUEZ_LINE_CONTEXT
	LineAdded   LineKind = C.ISSUEZ_LINE_ADDED
	LineDeleted LineKind = C.ISSUEZ_LINE_DELETED
)

// DiffOptions narrow a diff. The zero value: everything, with git's three
// lines around a change.
type DiffOptions struct {
	Paths []string // only these files and directories
	// Unchanged lines around a change: 0 is git's 3, negative none.
	Context int
	// Only the files and how many lines changed.
	NoHunks bool
}

// DiffCommits is what two commits differ in, renames found; with a zero
// from everything is added. A commit that isn't here is ErrNotFound.
func (r *Repo) DiffCommits(ctx context.Context, from, to OID, o DiffOptions) (*CommitDiff, error) {
	var list []op
	addAll(C.ISSUEZ_OPT_PATH, o.Paths)(&list)
	if o.Context != 0 {
		list = append(list, op{verb: VerbSet, target: C.ISSUEZ_OPT_CONTEXT, num: int64(max(o.Context, 0))})
	}
	if o.NoHunks {
		list = append(list, op{verb: VerbSet, target: C.ISSUEZ_OPT_HUNKS})
	}
	var pin runtime.Pinner
	defer pin.Unpin()
	ops, n := cOps(&pin, list)
	cFrom, cTo := optOID(&pin, from), optOID(&pin, to)
	return fetch(ctx, r, func(a cArgs, d **C.issuez_diff) C.issuez_code {
		return C.issuez_diff_commits(a.repo, cFrom, cTo, ops, n, a.tok, d, a.cerr)
	}, func(d *C.issuez_diff) *CommitDiff {
		defer C.issuez_diff_free(d)
		return &CommitDiff{
			TooLong: bool(C.issuez_diff_too_long(d)),
			Files: goList(C.issuez_diff_file_count(d), func(k C.size_t) DiffFile {
				return goDiffFile(C.issuez_diff_file_at(d, k))
			}),
		}
	})
}

func goDiffFile(f *C.issuez_diff_file) DiffFile {
	return DiffFile{
		Status: FileStatus(f.status), OldPath: goStr(f.old_path), NewPath: goStr(f.new_path),
		OldMode: uint32(f.old_mode), NewMode: uint32(f.new_mode),
		OldBlob: goOID(f.old_blob), NewBlob: goOID(f.new_blob),
		Similarity: int(f.similarity), Binary: bool(f.binary),
		Added: int(f.added), Deleted: int(f.deleted),
		Hunks: goList(f.hunk_count, func(k C.size_t) DiffHunk {
			h := C.issuez_diff_file_hunk_at(f, k)
			return DiffHunk{
				OldStart: int(h.old_start), OldCount: int(h.old_count),
				NewStart: int(h.new_start), NewCount: int(h.new_count),
				Section: goStr(h.section),
				Lines: goList(h.line_count, func(k C.size_t) DiffLine {
					l := C.issuez_diff_hunk_line_at(h, k)
					return DiffLine{
						Kind: LineKind(l.kind), Old: int(l.old_line), New: int(l.new_line),
						Text: goStr(l.text), NoNewline: bool(l.no_newline),
					}
				}),
			}
		}),
	}
}

// CommitPair is what became of a commit from one revision to another.
type CommitPair struct {
	Change CommitChange
	// Zero when added, or deleted.
	Old, New OID
	Subject  string
	// CommitChanged: the diff of the two commits' patches, each line with
	// +, - or a space for what changed between them, then the patch's own.
	Lines []string
}

// CommitChange is how a CommitPair differs.
type CommitChange uint32

const (
	CommitSame    CommitChange = C.ISSUEZ_COMMIT_SAME
	CommitChanged CommitChange = C.ISSUEZ_COMMIT_CHANGED
	CommitAdded   CommitChange = C.ISSUEZ_COMMIT_ADDED
	CommitDeleted CommitChange = C.ISSUEZ_COMMIT_DELETED
)

// RangeDiff is how the commits of one revision became those of another (git
// range-diff), in the order of the new one. Of the revisions only Base and
// Commit are used.
func (r *Repo) RangeDiff(ctx context.Context, from, to PatchRevision) ([]CommitPair, error) {
	var pin runtime.Pinner
	defer pin.Unpin()
	oldBase, oldCommit := optOID(&pin, from.Base), optOID(&pin, from.Commit)
	newBase, newCommit := optOID(&pin, to.Base), optOID(&pin, to.Commit)
	return fetch(ctx, r, func(a cArgs, d **C.issuez_range_diff) C.issuez_code {
		return C.issuez_range_diff_commits(a.repo, oldBase, oldCommit, newBase, newCommit, a.tok, d, a.cerr)
	}, func(d *C.issuez_range_diff) []CommitPair {
		defer C.issuez_range_diff_free(d)
		return goList(C.issuez_range_diff_len(d), func(k C.size_t) CommitPair {
			p := C.issuez_range_diff_at(d, k)
			return CommitPair{
				Change: CommitChange(p.change), Old: goOID(p.old_commit), New: goOID(p.new_commit),
				Subject: goStr(p.subject),
				Lines: goStrs(p.line_count, func(k C.size_t) C.issuez_str {
					return C.issuez_range_pair_line_at(p, k)
				}),
			}
		})
	})
}

// ─── Reviews ───────────────────────────────────────────────────────────

// ReviewComment is a comment of a review: on the whole patch, on a file or
// lines of it, or an answer.
type ReviewComment struct {
	Text string // Markdown
	// The comment it answers, which has the place then; zero for none.
	ReplyTo OID
	Path    string // from the top of the tree; "": on the whole patch
	Side    Side   // zero: SideNew
	// From 1; 0: on the whole file. LastLine 0: the one line.
	FirstLine, LastLine int
	// The revision Path and the lines are of; zero: the one reviewed, or
	// the current one.
	Revision OID
}

func cReviewComment(pin *runtime.Pinner, x ReviewComment) C.issuez_review_comment {
	return C.issuez_review_comment{
		text: pinStr(pin, x.Text), reply_to: cOID(x.ReplyTo), path: pinStr(pin, x.Path),
		side: C.uint32_t(x.Side), first_line: cLine(x.FirstLine), last_line: cLine(x.LastLine),
		revision: cOID(x.Revision),
	}
}

// cLine is a line number; the library refuses one that can't be.
func cLine(n int) C.uint32_t {
	if n < 0 || n > 1<<32-1 {
		return 1<<32 - 1
	}
	return C.uint32_t(n)
}

// NewReview is a review to write.
type NewReview struct {
	// VerdictComment without a Summary writes only the comments: how to
	// comment on lines at once.
	Verdict  Verdict
	Summary  string
	Comments []ReviewComment
	// The revision judged; zero: the current one. Pass the one shown to the
	// reviewer.
	Revision OID
	// Submits the drafts kept in this repository too (AddDraft).
	Drafts bool
}

// Review writes the comments and the verdict, all at once or not at all,
// each a commit. Write.Commit is the last one, the review's when there is
// one; Load with Since(Write.OldTip) has the others as NewEntries. An
// approval by the patch's author doesn't count.
func (r *Repo) Review(ctx context.Context, id string, v NewReview, actor Actor, opts ...WriteOption) (*Write, error) {
	o := writeOptions(opts)
	var e Edit
	if v.Summary != "" {
		e.AddComment(v.Summary)
	}
	if !v.Revision.IsZero() {
		e.SetRevision(v.Revision)
	}
	if v.Drafts {
		e.add(op{verb: VerbSet, target: C.ISSUEZ_OPT_DRAFTS, num: 1})
	}
	return r.write(ctx, o, func(a cArgs, pin *runtime.Pinner, out **C.issuez_write) C.issuez_code {
		ops, n := cOps(pin, o.withExpect(&e))
		var first *C.issuez_review_comment
		if len(v.Comments) > 0 {
			list := make([]C.issuez_review_comment, len(v.Comments))
			for i, x := range v.Comments {
				list[i] = cReviewComment(pin, x)
			}
			first = &list[0]
			pin.Pin(first)
		}
		return C.issuez_patch_review(a.repo, cStr(id), C.issuez_verdict(v.Verdict), first,
			C.size_t(len(v.Comments)), ops, n, pinActor(pin, actor), a.tok, out, a.cerr)
	})
}

// AddDraft keeps a comment on a patch in this repository, for one person's
// clone: no sync sends it until a Review with Drafts submits it. Its ID
// comes back; PatchThreads shows it with Drafts. A host with many users
// keeps their drafts itself.
func (r *Repo) AddDraft(ctx context.Context, id string, x ReviewComment) (OID, error) {
	var pin runtime.Pinner
	defer pin.Unpin()
	c := cReviewComment(&pin, x)
	pin.Pin(&c)
	return fetch(ctx, r, func(a cArgs, out *C.issuez_oid) C.issuez_code {
		return C.issuez_patch_draft_add(a.repo, cStr(id), &c, a.tok, out, a.cerr)
	}, goOID)
}

// EditDraft gives a draft another text, in the same place. Its ID is another
// one after that.
func (r *Repo) EditDraft(ctx context.Context, id string, draft OID, text string) (OID, error) {
	var pin runtime.Pinner
	defer pin.Unpin()
	which := optOID(&pin, draft)
	return fetch(ctx, r, func(a cArgs, out *C.issuez_oid) C.issuez_code {
		return C.issuez_patch_draft_edit(a.repo, cStr(id), which, cStr(text), a.tok, out, a.cerr)
	}, goOID)
}

// RemoveDraft drops one draft.
func (r *Repo) RemoveDraft(ctx context.Context, id string, draft OID) error {
	if draft.IsZero() {
		return &Error{Code: CodeInvalidArgument, Message: "draft is zero"}
	}
	return r.removeDrafts(ctx, id, draft)
}

// RemoveDrafts drops all drafts on a patch.
func (r *Repo) RemoveDrafts(ctx context.Context, id string) error {
	return r.removeDrafts(ctx, id, OID{})
}

func (r *Repo) removeDrafts(ctx context.Context, id string, draft OID) error {
	var pin runtime.Pinner
	defer pin.Unpin()
	which := optOID(&pin, draft)
	_, err := fetch(ctx, r, func(a cArgs, _ *struct{}) C.issuez_code {
		return C.issuez_patch_draft_remove(a.repo, cStr(id), which, a.tok, a.cerr)
	}, func(none struct{}) struct{} { return none })
	return err
}

// ─── Merging ───────────────────────────────────────────────────────────

// MergeStrategy is how a patch's commits get into the base branch.
type MergeStrategy uint32

const (
	// A merge commit, always. The zero value is this one too.
	StrategyMerge MergeStrategy = C.ISSUEZ_MERGE_STRATEGY_MERGE
	// One commit with all changes, by the author of the first, the others
	// as Co-authored-by.
	StrategySquash MergeStrategy = C.ISSUEZ_MERGE_STRATEGY_SQUASH
	// Each commit again on top of the base, with its author and message.
	StrategyRebase MergeStrategy = C.ISSUEZ_MERGE_STRATEGY_REBASE
	// The base branch moves to the patch's commit, or it isn't merged.
	StrategyFFOnly MergeStrategy = C.ISSUEZ_MERGE_STRATEGY_FF_ONLY
)

// MergeOptions are how to merge. The zero value: a merge commit of the
// current revision, by the rules of .gitissuez.
type MergeOptions struct {
	// The one shown to who merges: with another by now, the patch is
	// MergeSuperseded. Zero: the current one.
	Revision OID
	Strategy MergeStrategy
	// Of the merge or the squashed commit; "": "Merge patch 1a2b3c4: title",
	// or the patch's title and description.
	Message string
	// Nil: [patches] requiredApprovals of .gitissuez.
	RequiredApprovals *int
	// Despite missing approvals, change requests and open blockers.
	Force bool
	// Deletes the branch it comes from too, if that has nothing more.
	DeleteHead bool
	// Everything but the merge: MergeReady says it would go through now.
	DryRun bool
}

func (o MergeOptions) ops() []op {
	var ops []op
	flag := func(target uint32, on bool) {
		if on {
			ops = append(ops, op{verb: VerbSet, target: target, num: 1})
		}
	}
	if !o.Revision.IsZero() {
		ops = append(ops, op{verb: VerbSet, target: uint32(FieldRevision), oid: o.Revision})
	}
	if o.Strategy != 0 {
		ops = append(ops, op{verb: VerbSet, target: C.ISSUEZ_OPT_MERGE_STRATEGY, num: int64(o.Strategy)})
	}
	if o.Message != "" {
		ops = append(ops, op{verb: VerbSet, target: C.ISSUEZ_OPT_MERGE_MESSAGE, str: o.Message})
	}
	if o.RequiredApprovals != nil {
		ops = append(ops, op{verb: VerbSet, target: C.ISSUEZ_OPT_REQUIRED_APPROVALS, num: int64(*o.RequiredApprovals)})
	}
	flag(C.ISSUEZ_OPT_FORCE, o.Force)
	flag(C.ISSUEZ_OPT_DELETE_HEAD, o.DeleteHead)
	flag(C.ISSUEZ_OPT_DRY_RUN, o.DryRun)
	return ops
}

// Merge is what became of a merge, or what would.
type Merge struct {
	Outcome MergeOutcome
	// The revision merged, or to be; MergeSuperseded: the one it has now.
	Revision OID
	// MergeMerged: the merge, the last commit written, or Revision itself.
	Commit OID
	Base   string // the branch merged into
	// The base branch had it already, by a plain git merge say: only the
	// patch is closed.
	Found bool
	// MergeRefused: what is in its way; none left out.
	Obstacles []Obstacle
	// MergeConflicts: the files both sides changed.
	Conflicts []string
	// Whether it conflicts was looked at; a preview can't where the base
	// branch or the commits aren't here, or git is older than 2.40.
	ConflictsKnown bool
	// What became of the issues it closes; when MergeReady, what would.
	Closes []Closing
	// The base branch here, after a merge on the remote.
	LocalBase BranchMove
	// MergeOptions.DeleteHead: the branch it came from, and what became of
	// it on the remote and here.
	Head                  string
	HeadRemote, HeadLocal BranchDelete
	// MergeMerged, but what comes after went wrong with this, and the next
	// sync does the rest; nil otherwise.
	Trouble *Error
}

// MergeOutcome is whether a patch is merged, and why not.
type MergeOutcome uint32

const (
	MergeMerged MergeOutcome = C.ISSUEZ_MERGE_MERGED
	// PreviewMerge, DryRun: nothing is in its way.
	MergeReady     MergeOutcome = C.ISSUEZ_MERGE_READY
	MergeRefused   MergeOutcome = C.ISSUEZ_MERGE_REFUSED   // see Merge.Obstacles
	MergeConflicts MergeOutcome = C.ISSUEZ_MERGE_CONFLICTS // see Merge.Conflicts
	// It has another revision by now, not the one to merge: look at that
	// one first.
	MergeSuperseded MergeOutcome = C.ISSUEZ_MERGE_SUPERSEDED
)

// BranchMove is what became of the base branch here; 0: nothing was asked
// of it.
type BranchMove uint32

const (
	BaseMoved    BranchMove = C.ISSUEZ_BRANCH_MOVE_MOVED
	BaseCurrent  BranchMove = C.ISSUEZ_BRANCH_MOVE_CURRENT // it has the commit already
	BaseAbsent   BranchMove = C.ISSUEZ_BRANCH_MOVE_ABSENT
	BaseDiverged BranchMove = C.ISSUEZ_BRANCH_MOVE_DIVERGED // it has other commits: it stays
	// Changes in the work tree it is checked out in are in the way.
	BaseInUse BranchMove = C.ISSUEZ_BRANCH_MOVE_IN_USE
)

// BranchDelete is what became of the branch a patch came from; 0: nothing
// was asked of it.
type BranchDelete uint32

const (
	HeadDeleted BranchDelete = C.ISSUEZ_BRANCH_DELETE_DELETED
	HeadAbsent  BranchDelete = C.ISSUEZ_BRANCH_DELETE_ABSENT
	HeadMoved   BranchDelete = C.ISSUEZ_BRANCH_DELETE_MOVED  // it has other commits now: it stays
	HeadInUse   BranchDelete = C.ISSUEZ_BRANCH_DELETE_IN_USE // checked out in a work tree: it stays
	HeadNeeded  BranchDelete = C.ISSUEZ_BRANCH_DELETE_NEEDED // another open patch comes from it or goes into it: it stays
)

// Obstacle is one thing in a merge's way.
type Obstacle struct {
	Kind     ObstacleKind
	Message  string // in a few words, in English: "it has 1 of 2 approvals"
	CanForce bool   // MergeOptions.Force merges despite it
	// ObstacleApprovals.
	Have, Need int
	// ObstacleChangesRequested: by whom, and the review's comment.
	Person *Person
	Review OID
	// ObstacleBlockedBy: an issue's UUID.
	Blocker string
}

// ObstacleKind is what an Obstacle is.
type ObstacleKind uint32

const (
	ObstacleDone             ObstacleKind = C.ISSUEZ_OBSTACLE_DONE // merged, closed or deleted
	ObstacleDraft            ObstacleKind = C.ISSUEZ_OBSTACLE_DRAFT
	ObstacleNoRevision       ObstacleKind = C.ISSUEZ_OBSTACLE_NO_REVISION
	ObstacleApprovals        ObstacleKind = C.ISSUEZ_OBSTACLE_APPROVALS
	ObstacleChangesRequested ObstacleKind = C.ISSUEZ_OBSTACLE_CHANGES_REQUESTED
	ObstacleBlockedBy        ObstacleKind = C.ISSUEZ_OBSTACLE_BLOCKED_BY
)

// Closing is an issue that merging a patch closes.
type Closing struct {
	ID      string
	Title   string // "" when ClosingMissing
	Result  ClosingResult
	Message string // ClosingRefused: why, open sub-issues say
}

// ClosingResult is what became of a Closing.
type ClosingResult uint32

const (
	ClosingClosed  ClosingResult = C.ISSUEZ_CLOSING_CLOSED
	ClosingDone    ClosingResult = C.ISSUEZ_CLOSING_DONE // it was already, or is deleted
	ClosingMissing ClosingResult = C.ISSUEZ_CLOSING_MISSING
	ClosingRefused ClosingResult = C.ISSUEZ_CLOSING_REFUSED // it stays open
)

func takeMerge(m *C.issuez_merge) *Merge {
	defer C.issuez_merge_free(m)
	r := C.issuez_merge_info_of(m)
	out := &Merge{
		Outcome: MergeOutcome(r.outcome), Revision: goOID(r.revision), Commit: goOID(r.commit),
		Base: goStr(r.base), Found: bool(r.found), ConflictsKnown: bool(r.conflicts_known),
		LocalBase: BranchMove(r.local_base), Head: goStr(r.head),
		HeadRemote: BranchDelete(r.head_remote), HeadLocal: BranchDelete(r.head_local),
		Obstacles: goList(C.issuez_merge_obstacle_count(m), func(k C.size_t) Obstacle {
			o := C.issuez_merge_obstacle_at(m, k)
			return Obstacle{
				Kind: ObstacleKind(o.kind), Message: goStr(o.message), CanForce: bool(o.can_force),
				Have: int(o.have), Need: int(o.need),
				Person: goOptPerson(o.person), Review: goOID(o.review), Blocker: goStr(o.blocker),
			}
		}),
		Conflicts: goStrs(C.issuez_merge_conflict_count(m), func(k C.size_t) C.issuez_str {
			return C.issuez_merge_conflict_at(m, k)
		}),
		Closes: goList(C.issuez_merge_closing_count(m), func(k C.size_t) Closing {
			c := C.issuez_merge_closing_at(m, k)
			return Closing{
				ID: goStr(c.id), Title: goStr(c.title),
				Result: ClosingResult(c.result), Message: goStr(c.message),
			}
		}),
	}
	if r.trouble != 0 {
		out.Trouble = &Error{Code: Code(r.trouble), Message: goStr(r.trouble_message)}
	}
	return out
}

// MergePatch merges a patch, and then closes the issues it closes. That it
// wasn't merged is no error but Merge.Outcome. It needs no work tree: with
// WithPatchRemote it is made on the base branch as the remote has it now,
// and goes there together with the closed patch or not at all; the branch
// here follows if it can. Without, the base branch here is merged into: a
// host's own hooks don't run, and it tells its clients.
//
// ErrGuard says that this way to merge can't do it (StrategyFFOnly on a
// base that moved on), or that nothing of it is left to merge. After any
// other error it may be merged all the same: load it to see.
func (r *Repo) MergePatch(ctx context.Context, id string, o MergeOptions, actor Actor) (*Merge, error) {
	var pin runtime.Pinner
	defer pin.Unpin()
	ops, n := cOps(&pin, o.ops())
	who := pinActor(&pin, actor)
	return fetch(ctx, r, func(a cArgs, m **C.issuez_merge) C.issuez_code {
		return C.issuez_patch_merge(a.repo, cStr(id), ops, n, who, a.tok, m, a.cerr)
	}, takeMerge)
}

// PreviewMerge is what a merge would meet as far as is known here, for a
// page that shows the patch: it asks no remote and writes nothing. It has
// all obstacles and the conflicts at once. Of the options only
// RequiredApprovals and Force matter.
func (r *Repo) PreviewMerge(ctx context.Context, id string, o MergeOptions) (*Merge, error) {
	var pin runtime.Pinner
	defer pin.Unpin()
	ops, n := cOps(&pin, o.ops())
	return fetch(ctx, r, func(a cArgs, m **C.issuez_merge) C.issuez_code {
		return C.issuez_patch_merge_preview(a.repo, cStr(id), ops, n, a.tok, m, a.cerr)
	}, takeMerge)
}
