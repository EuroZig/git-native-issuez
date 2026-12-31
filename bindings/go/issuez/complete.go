package issuez

/*
#include "issuez.h"
*/
import "C"

import "context"

// CompletionKind is what a completion item offers.
type CompletionKind uint32

const (
	// CompletionKey is a key, "label:", its value to follow.
	CompletionKey       CompletionKind = C.ISSUEZ_COMPLETION_KEY
	CompletionLabel     CompletionKind = C.ISSUEZ_COMPLETION_LABEL
	CompletionMilestone CompletionKind = C.ISSUEZ_COMPLETION_MILESTONE
	CompletionAssignee  CompletionKind = C.ISSUEZ_COMPLETION_ASSIGNEE
	CompletionPriority  CompletionKind = C.ISSUEZ_COMPLETION_PRIORITY
	CompletionState     CompletionKind = C.ISSUEZ_COMPLETION_STATE
	CompletionWorkflow  CompletionKind = C.ISSUEZ_COMPLETION_WORKFLOW
	CompletionIs        CompletionKind = C.ISSUEZ_COMPLETION_IS
	CompletionParent    CompletionKind = C.ISSUEZ_COMPLETION_PARENT
	// CompletionField is a milestones filter's has: or no: value.
	CompletionField CompletionKind = C.ISSUEZ_COMPLETION_FIELD
	// CompletionDue is a milestones filter's due: date.
	CompletionDue CompletionKind = C.ISSUEZ_COMPLETION_DUE
	// CompletionReview is whose review a patch waits for.
	CompletionReview CompletionKind = C.ISSUEZ_COMPLETION_REVIEW
)

// Completion is what may come in place of a filter's term at the cursor,
// as the terminal UI's filter offers it.
type Completion struct {
	// Start and End are the term's bytes in the text: what an item's Text
	// replaces. Equal for an empty term.
	Start, End int
	// Best first.
	Items []CompletionItem
}

// CompletionItem is one thing a Completion offers.
type CompletionItem struct {
	// Text goes in place of the term: a whole term ("label:bug", "-@ada"),
	// or a key ("label:") for its value to follow.
	Text string
	// Display is what a list shows: the value ("bug"), the key; a parent's
	// ID and title.
	Display string
	Kind    CompletionKind
	// Detail is how many issues have it, a milestone's status; "" for none.
	Detail string
	// Score is higher for a better match.
	Score int
	// Positions are the typed characters' byte offsets into Display.
	Positions []int
}

// CompleteFilter says what may come in place of the term at cursor, a byte
// offset into an issue filter's text (a list, board or timeline view's):
// keys, and the values the issues have, ranked by a fuzzy match of what is
// typed. limit 0 is up to 1024. is:unpushed and is:quarantined count no
// issues here.
func (r *Repo) CompleteFilter(ctx context.Context, text string, cursor, limit int) (Completion, error) {
	c, n := C.size_t(max(cursor, 0)), C.size_t(max(limit, 0))
	return fetch(ctx, r, func(a cArgs, out **C.issuez_completion) C.issuez_code {
		return C.issuez_complete_filter(a.repo, cStr(text), c, n, a.tok, out, a.cerr)
	}, takeCompletion)
}

// CompleteMilestoneFilter is CompleteFilter for a milestones view's
// filter: is:, has:, no:, due: and the milestones' names.
func (r *Repo) CompleteMilestoneFilter(ctx context.Context, text string, cursor, limit int) (Completion, error) {
	c, n := C.size_t(max(cursor, 0)), C.size_t(max(limit, 0))
	return fetch(ctx, r, func(a cArgs, out **C.issuez_completion) C.issuez_code {
		return C.issuez_complete_milestone_filter(a.repo, cStr(text), c, n, a.tok, out, a.cerr)
	}, takeCompletion)
}

func takeCompletion(c *C.issuez_completion) Completion {
	defer C.issuez_completion_free(c)
	out := Completion{
		Start: int(C.issuez_completion_start(c)),
		End:   int(C.issuez_completion_end(c)),
	}
	out.Items = goList(C.issuez_completion_len(c), func(i C.size_t) CompletionItem {
		it := C.issuez_completion_at(c, i)
		return CompletionItem{
			Text:    goStr(it.text),
			Display: goStr(it.display),
			Kind:    CompletionKind(it.kind),
			Detail:  goStr(it.detail),
			Score:   int(it.score),
			Positions: goList(it.position_count, func(k C.size_t) int {
				return int(C.issuez_completion_position_at(c, i, k))
			}),
		}
	})
	return out
}

// FuzzyMatch reports whether query's characters are in s in order, ASCII
// letters in any case, other bytes as they are; with the best match's score
// (higher is better: at the start, at word starts, in runs) and the byte
// offsets in s of query's characters. A query over 32 bytes or an s over
// 256 matches nothing; an empty query matches, with score 0.
func FuzzyMatch(query, s string) (score int, positions []int, ok bool) {
	var sc C.int32_t
	var pos [C.ISSUEZ_FUZZY_MAX_QUERY]C.uint32_t
	var n C.size_t
	if !C.issuez_fuzzy_match(cStr(query), cStr(s), &sc, &pos[0], &n) {
		return 0, nil, false
	}
	return int(sc), goList(n, func(k C.size_t) int { return int(pos[k]) }), true
}
