package issuez

/*
#include "issuez.h"
*/
import "C"

import (
	"context"
	"runtime"
)

// ConfigSetting is a [mirrors] key of .gitissuez.
type ConfigSetting uint32

const (
	ConfigDefaultMirror ConfigSetting = C.ISSUEZ_CONFIG_DEFAULT_MIRROR
	ConfigCommitNumbers ConfigSetting = C.ISSUEZ_CONFIG_COMMIT_NUMBERS
	ConfigDeletions     ConfigSetting = C.ISSUEZ_CONFIG_DELETIONS
	ConfigMaxDeletes    ConfigSetting = C.ISSUEZ_CONFIG_MAX_DELETES
	ConfigMaxWrites     ConfigSetting = C.ISSUEZ_CONFIG_MAX_WRITES
	ConfigPriorityLabel ConfigSetting = C.ISSUEZ_CONFIG_PRIORITY_LABEL
	ConfigWorkflowLabel ConfigSetting = C.ISSUEZ_CONFIG_WORKFLOW_LABEL
)

// IssueSetting is an [issue] key of .gitissuez.
type IssueSetting uint32

const (
	IssueWorkflowStates IssueSetting = C.ISSUEZ_ISSUE_SETTING_WORKFLOW_STATES
	IssueDoneStates     IssueSetting = C.ISSUEZ_ISSUE_SETTING_DONE_STATES
	IssueWorkDays       IssueSetting = C.ISSUEZ_ISSUE_SETTING_WORK_DAYS
	IssueHoursPerDay    IssueSetting = C.ISSUEZ_ISSUE_SETTING_HOURS_PER_DAY
)

// PersonField is a [person]'s name or email.
type PersonField uint32

const (
	PersonName  PersonField = C.ISSUEZ_PERSON_NAME
	PersonEmail PersonField = C.ISSUEZ_PERSON_EMAIL
)

// ConfigMirror is a [mirror "<name>"] of .gitissuez.
type ConfigMirror struct {
	Name, URL, Alias string
	// [mirrors] default names it, or it is the only mirror.
	IsDefault bool
}

// ConfigSettings are .gitissuez's [mirrors] settings, defaults filled in.
type ConfigSettings struct {
	DefaultMirror, CommitNumbers string // "": none set
	Deletions                    string // mirror or hub
	MaxDeletes, MaxWrites        int
	PriorityLabel, WorkflowLabel string
}

// ConfigLogin is a person's login on a mirror.
type ConfigLogin struct{ Mirror, Login string }

// ConfigPerson is a [person "<key>"]: the identity a forge's changes are
// written as, and their logins (the first on each mirror is written to).
type ConfigPerson struct {
	Key, Name, Email string
	Logins           []ConfigLogin
}

// ConfigView is a [view "<name>"]: a terminal UI view everyone gets. Read
// with the view's own defaults for what the file leaves out.
type ConfigView struct {
	Name string
	// Key pins its tab: '5' to '9' or '0'; 0 for none.
	Key  byte
	Kind ViewKind
	// Filter is words and key:value terms, as in the terminal UI's filter.
	Filter string
	// Scope, Sort, Then, ThenReverse and Tree are for every kind but
	// ViewMilestones; a zero Scope or Sort is the kind's default. Sort and
	// Then are not SortNumber or SortComments. Then orders the issues equal
	// in Sort; zero for none.
	Scope ViewScope
	Sort  Sort
	// MilestoneScope and MilestoneSort are for ViewMilestones only.
	MilestoneScope    MilestoneScope
	MilestoneSort     MilestoneSort
	Reverse           bool
	Then              Sort
	ThenReverse, Tree bool
}

// ViewKind is what a ConfigView shows.
type ViewKind uint32

const (
	ViewList       ViewKind = C.ISSUEZ_VIEW_LIST
	ViewBoard      ViewKind = C.ISSUEZ_VIEW_BOARD
	ViewMilestones ViewKind = C.ISSUEZ_VIEW_MILESTONES
	ViewTimeline   ViewKind = C.ISSUEZ_VIEW_TIMELINE
)

// ViewScope is which issues a ConfigView starts from.
type ViewScope uint32

const (
	ViewScopeOpen ViewScope = C.ISSUEZ_VIEW_SCOPE_OPEN
	ViewScopeDone ViewScope = C.ISSUEZ_VIEW_SCOPE_DONE
	ViewScopeAll  ViewScope = C.ISSUEZ_VIEW_SCOPE_ALL
)

// MilestoneScope is which milestones a ViewMilestones view starts from.
type MilestoneScope uint32

const (
	MilestoneScopeOpen      MilestoneScope = C.ISSUEZ_MILESTONE_SCOPE_OPEN
	MilestoneScopeCompleted MilestoneScope = C.ISSUEZ_MILESTONE_SCOPE_COMPLETED
	MilestoneScopeRetired   MilestoneScope = C.ISSUEZ_MILESTONE_SCOPE_RETIRED
	MilestoneScopeAll       MilestoneScope = C.ISSUEZ_MILESTONE_SCOPE_ALL
)

// MilestoneSort is the order of a ViewMilestones view.
type MilestoneSort uint32

const (
	MilestoneSortDue      MilestoneSort = C.ISSUEZ_MILESTONE_SORT_DUE
	MilestoneSortName     MilestoneSort = C.ISSUEZ_MILESTONE_SORT_NAME
	MilestoneSortProgress MilestoneSort = C.ISSUEZ_MILESTONE_SORT_PROGRESS
	MilestoneSortOpen     MilestoneSort = C.ISSUEZ_MILESTONE_SORT_OPEN
	MilestoneSortHealth   MilestoneSort = C.ISSUEZ_MILESTONE_SORT_HEALTH
	MilestoneSortCreated  MilestoneSort = C.ISSUEZ_MILESTONE_SORT_CREATED
)

// ConfigProblem is what .gitissuez has that was skipped.
type ConfigProblem struct {
	Line    int
	Message string
}

// RepoConfig is the repository's .gitissuez (docs/config.md): the work
// tree's, else HEAD's; empty without one.
type RepoConfig struct {
	Mirrors  []ConfigMirror
	Settings ConfigSettings
	// Issue has the [issue] keys it sets, as written.
	Issue    map[IssueSetting]string
	People   []ConfigPerson
	Views    []ConfigView
	Problems []ConfigProblem
}

func takeConfig(c *C.issuez_repo_config) *RepoConfig {
	defer C.issuez_repo_config_free(c)
	s := C.issuez_repo_config_settings(c)
	out := &RepoConfig{
		Settings: ConfigSettings{
			DefaultMirror: goStr(s.default_mirror),
			CommitNumbers: goStr(s.commit_numbers),
			Deletions:     goStr(s.deletions),
			MaxDeletes:    int(s.max_deletes),
			MaxWrites:     int(s.max_writes),
			PriorityLabel: goStr(s.priority_label),
			WorkflowLabel: goStr(s.workflow_label),
		},
		Issue: map[IssueSetting]string{},
	}
	out.Mirrors = goList(C.issuez_repo_config_mirror_count(c), func(i C.size_t) ConfigMirror {
		m := C.issuez_repo_config_mirror_at(c, i)
		return ConfigMirror{Name: goStr(m.name), URL: goStr(m.url), Alias: goStr(m.alias), IsDefault: bool(m.is_default)}
	})
	for _, k := range []IssueSetting{IssueWorkflowStates, IssueDoneStates, IssueWorkDays, IssueHoursPerDay} {
		if v := goStr(C.issuez_repo_config_issue_setting(c, C.uint32_t(k))); v != "" {
			out.Issue[k] = v
		}
	}
	out.People = goList(C.issuez_repo_config_person_count(c), func(i C.size_t) ConfigPerson {
		p := C.issuez_repo_config_person_at(c, i)
		return ConfigPerson{
			Key: goStr(p.key), Name: goStr(p.name), Email: goStr(p.email),
			Logins: goList(p.login_count, func(k C.size_t) ConfigLogin {
				l := C.issuez_repo_config_login_at(c, i, k)
				return ConfigLogin{Mirror: goStr(l.mirror), Login: goStr(l.login)}
			}),
		}
	})
	out.Views = goList(C.issuez_repo_config_view_count(c), func(i C.size_t) ConfigView {
		v := C.issuez_repo_config_view_at(c, i)
		return ConfigView{
			Name: goStr(v.name), Key: byte(v.key), Kind: ViewKind(v.kind), Filter: goStr(v.filter),
			Scope: ViewScope(v.scope), Sort: Sort(v.sort),
			MilestoneScope: MilestoneScope(v.milestone_scope), MilestoneSort: MilestoneSort(v.milestone_sort),
			Reverse: bool(v.reverse), Then: Sort(v.then), ThenReverse: bool(v.then_reverse), Tree: bool(v.tree),
		}
	})
	out.Problems = goList(C.issuez_repo_config_problem_count(c), func(i C.size_t) ConfigProblem {
		p := C.issuez_repo_config_problem_at(c, i)
		return ConfigProblem{Line: int(p.line), Message: goStr(p.message)}
	})
	return out
}

// Config reads the repository's .gitissuez.
func (r *Repo) Config(ctx context.Context) (*RepoConfig, error) {
	return fetch(ctx, r, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_load(a.repo, a.tok, c, a.cerr)
	}, takeConfig)
}

// configWrite makes one .gitissuez edit and gives the config as written.
// Every edit is checked as git issue checks it; a bare clone has no
// .gitissuez to write (CodeUnsupported). The repo's forge IDs keep the
// mirrors it was opened with.
func (r *Repo) configWrite(ctx context.Context, f func(cArgs, **C.issuez_repo_config) C.issuez_code) (*RepoConfig, error) {
	return fetch(ctx, r, f, takeConfig)
}

// AddMirror adds a mirror. url is any form git issue mirror add takes (a
// web or git URL, github:owner/repo); name "" takes one from its host,
// alias "" none. A second mirror makes the first the default unless
// makeDefault.
func (r *Repo) AddMirror(ctx context.Context, name, url, alias string, makeDefault bool) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_add_mirror(a.repo, cStr(name), cStr(url), cStr(alias), C.bool(makeDefault), c, a.cerr)
	})
}

// RemoveMirror removes a mirror, and the settings naming it.
func (r *Repo) RemoveMirror(ctx context.Context, name string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_remove_mirror(a.repo, cStr(name), c, a.cerr)
	})
}

// SetMirrorAlias sets a mirror's alias; "" removes it. Settings naming the
// mirror by its old alias follow.
func (r *Repo) SetMirrorAlias(ctx context.Context, name, alias string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_set_mirror_alias(a.repo, cStr(name), cStr(alias), c, a.cerr)
	})
}

// SetMirrorURL points a mirror at another repository, in any form AddMirror
// takes. Clones that trusted the old URL must trust it again.
func (r *Repo) SetMirrorURL(ctx context.Context, name, url string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_set_mirror_url(a.repo, cStr(name), cStr(url), c, a.cerr)
	})
}

// SetConfigSetting sets a [mirrors] key; "" or its default unsets it.
func (r *Repo) SetConfigSetting(ctx context.Context, s ConfigSetting, value string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_set_setting(a.repo, C.uint32_t(s), cStr(value), c, a.cerr)
	})
}

// SetIssueSetting sets an [issue] key, as git config issue.* takes it; ""
// or its default unsets it.
func (r *Repo) SetIssueSetting(ctx context.Context, s IssueSetting, value string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_set_issue_setting(a.repo, C.uint32_t(s), cStr(value), c, a.cerr)
	})
}

// AddPerson adds a person with this name, keyed from its first word: the
// config's last person.
func (r *Repo) AddPerson(ctx context.Context, name string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_add_person(a.repo, cStr(name), c, a.cerr)
	})
}

// SetPersonField sets a person's name or email; "" unsets it.
func (r *Repo) SetPersonField(ctx context.Context, key string, f PersonField, value string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_set_person_field(a.repo, cStr(key), C.uint32_t(f), cStr(value), c, a.cerr)
	})
}

// SetPersonLogins sets a person's logins on a mirror, in place of the ones
// there: words, any separator; the first is the one written to. "" removes
// them.
func (r *Repo) SetPersonLogins(ctx context.Context, key, mirror, logins string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_set_person_logins(a.repo, cStr(key), cStr(mirror), cStr(logins), c, a.cerr)
	})
}

// RemovePerson removes a person.
func (r *Repo) RemovePerson(ctx context.Context, key string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_remove_person(a.repo, cStr(key), c, a.cerr)
	})
}

// cView is v for a call; it lives as long as pin.
func cView(pin *runtime.Pinner, v ConfigView) *C.issuez_config_view {
	cv := &C.issuez_config_view{
		name: pinStr(pin, v.Name), key: C.uint8_t(v.Key), kind: C.uint32_t(v.Kind),
		filter: pinStr(pin, v.Filter), scope: C.uint32_t(v.Scope), sort: C.uint32_t(v.Sort),
		milestone_scope: C.uint32_t(v.MilestoneScope), milestone_sort: C.uint32_t(v.MilestoneSort),
		reverse: C.bool(v.Reverse), then: C.uint32_t(v.Then), then_reverse: C.bool(v.ThenReverse),
		tree: C.bool(v.Tree),
	}
	pin.Pin(cv)
	return cv
}

// ViewIssues gives the issues of a list, board or timeline view, in its
// order: what the terminal UI shows for it. v is one of RepoConfig.Views or
// your own (its Name and Key don't matter). Only the matches, flat: with
// Tree, put them under their parents; on a board, in the columns of their
// workflow states. limit 0 is all of them; after is Page.Next of the page
// before, or "". ErrInvalidValue for a ViewMilestones view, or a Filter term
// with a value there isn't (is:overdue).
func (r *Repo) ViewIssues(ctx context.Context, v ConfigView, limit int, after string) (Page, error) {
	var pin runtime.Pinner
	defer pin.Unpin()
	cv, from := cView(&pin, v), pinStr(&pin, after)
	n := C.size_t(max(limit, 0))
	return fetch(ctx, r, func(a cArgs, l **C.issuez_issue_list) C.issuez_code {
		return C.issuez_view_issues(a.repo, cv, n, from, a.tok, l, a.cerr)
	}, takePage)
}

// ViewMilestones gives the milestones of a ViewMilestones view, in its
// order. ErrInvalidValue for another kind, or as ViewIssues.
func (r *Repo) ViewMilestones(ctx context.Context, v ConfigView) ([]*Milestone, error) {
	var pin runtime.Pinner
	defer pin.Unpin()
	cv := cView(&pin, v)
	return fetch(ctx, r, func(a cArgs, l **C.issuez_milestone_list) C.issuez_code {
		return C.issuez_view_milestones(a.repo, cv, a.tok, l, a.cerr)
	}, takeMilestones)
}

// SetView writes a view in place of the one of that name: only what
// differs from the view's defaults. ErrInvalidValue for a value outside the
// enums, one of milestones on another kind and the other way round, or a
// Filter term with a value there isn't.
func (r *Repo) SetView(ctx context.Context, v ConfigView) (*RepoConfig, error) {
	var pin runtime.Pinner
	defer pin.Unpin()
	cv := cView(&pin, v)
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_set_view(a.repo, cv, c, a.cerr)
	})
}

// RemoveView removes a view.
func (r *Repo) RemoveView(ctx context.Context, name string) (*RepoConfig, error) {
	return r.configWrite(ctx, func(a cArgs, c **C.issuez_repo_config) C.issuez_code {
		return C.issuez_repo_config_remove_view(a.repo, cStr(name), c, a.cerr)
	})
}
