package userscope

// What an update moves. Text skills move in any update; what runs code (hook,
// mcp, tool, codex.plugin, and claude.plugin with its claude.marketplace)
// moves only when it is named, and an update of everything lists it instead.
// An item with hold = "<reason>" in agents.toml never moves.
//
// These decisions come first: they set the declarations' new refs and versions
// (in memory, and in the text of agents.toml), and Update then resolves the
// lock from the declarations.

import (
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/elocke/piste/cli/internal/agents/edit"
	"github.com/elocke/piste/cli/internal/release"
)

// Pin is one item an update reports instead of moving.
type Pin struct {
	Kind, Name string
	// With is what moves with it, as "kind name": a marketplace's plugins.
	With     []string
	From, To string // the pin now, and the newest one ("" when not looked up)
	Link     string // what changed between them
	Command  string // moves it (NeedsOK)
	Reason   string // why it stays (Held, Kept, Skipped)
}

// Report is what an update left where it was.
type Report struct {
	NeedsOK []Pin // newer upstream, but it runs code: Command moves it
	Held    []Pin // hold in agents.toml
	Kept    []Pin // can't move
	Skipped []Pin // not compared with anything newer
	// Unreached are the skills whose repo couldn't be read, or whose files nix
	// couldn't fetch: left as locked
	// (UpdateOptions.SkipUnreachable).
	Unreached []Pin
	// Unlocked are the ones whose lock entry (none, or left as it is) isn't a
	// pin of what agents.toml declares, so that they aren't left as locked.
	Unlocked []Pin
	// Incomplete are the locked skills whose entry lacked its commit or
	// narHash (Reason): the update fills it in.
	Incomplete []Pin
}

const (
	keptCatalog = "pinned by the engine's catalog; moves with a piste release"
	keptCommit  = "its ref is a commit, so it stays there"
)

type mover struct {
	z             *Zone
	old           ByKind
	names         map[string]bool // nil: everything
	fromInstalled bool
	// skipUnreachable: a skill whose repo can't be read is reported in
	// Unreached and doesn't end the update.
	skipUnreachable bool
	preview         bool            // UpdateOptions.Preview
	installed       map[string]Item // Claude's marketplaces here (fromInstalled)
	report          *Report
	moves           map[string]bool   // "kind key"
	manifests       map[string]string // agents.toml path -> its new text
	refWas          map[string]string // skill -> its ref before the new tag
	tags            map[string]map[string]string
	seen            map[string]string // "url ref" -> its commit, for resolve
	trees           map[string]string // "url rev" -> a repo with that rev
	tmp             string
}

func newMover(z *Zone, old ByKind, names map[string]bool, fromInstalled bool) *mover {
	return &mover{z: z, old: old, names: names, fromInstalled: fromInstalled, report: &Report{},
		moves: map[string]bool{}, manifests: map[string]string{}, refWas: map[string]string{}, tags: map[string]map[string]string{}, seen: map[string]string{}, trees: map[string]string{}}
}

func (m *mover) close() {
	if m.tmp != "" {
		os.RemoveAll(m.tmp)
	}
}

func (m *mover) all() bool                 { return m.names == nil }
func (m *mover) selected(name string) bool { return m.all() || m.names[name] }
func (m *mover) moving(kind, key string) bool {
	return m.moves[kind+" "+key]
}

// held is an item's hold reason.
func (m *mover) held(kind, key string) string { return gs(m.z.Decls[kind][key], "hold") }

func checkHolds(z *Zone) error {
	for _, ks := range tpKinds {
		for _, key := range sortedKeys(z.Decls[ks.name]) {
			if v, ok := z.Decls[ks.name][key]["hold"]; ok {
				if s, _ := v.(string); strings.TrimSpace(s) == "" {
					return lockErrf(`%s %s: hold needs a reason: hold = "why it stays"`, ks.name, key)
				}
			}
		}
	}
	return nil
}

// decide fills in moves, manifests and the report.
func (m *mover) decide(obs Observer) error {
	if err := checkHolds(m.z); err != nil {
		return err
	}
	if err := m.decideSkills(); err != nil {
		return err
	}
	if err := m.decideMarketplaces(obs); err != nil {
		return err
	}
	for _, pid := range sortedKeys(m.z.Decls["codex.plugin"]) {
		if !m.selected(pid) {
			continue
		}
		if why := m.held("codex.plugin", pid); why != "" {
			m.report.Held = append(m.report.Held, Pin{Kind: "codex.plugin", Name: pid, From: gs(m.old["codex.plugin"][pid], "version"), Reason: why})
		} else if !m.all() || m.fromInstalled {
			m.moves["codex.plugin "+pid] = true
		}
	}
	for _, kind := range []string{"mcp", "hook", "tool"} {
		for _, name := range sortedKeys(m.z.Decls[kind]) {
			if m.selected(name) {
				if err := m.decidePackage(kind, name); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func (m *mover) decideSkills() error {
	for _, name := range sortedKeys(m.z.Decls["skill"]) {
		if !m.selected(name) {
			continue
		}
		it := m.z.Decls["skill"][name]
		p := Pin{Kind: "skill", Name: name, From: pinText(it, m.old["skill"][name])}
		if p.Reason = m.held("skill", name); p.Reason != "" {
			m.report.Held = append(m.report.Held, p)
			continue
		}
		if hex40.MatchString(gs(it, "ref")) {
			if !m.all() {
				p.Reason = keptCommit
				m.report.Kept = append(m.report.Kept, p)
			}
			continue
		}
		url, err := githubURL(gs(it, "source"))
		if err != nil {
			return err
		}
		ref := gs(it, "ref")
		newest, err := m.newerTag(url, ref)
		why := ""
		if err == nil && newest != "" {
			if why, err = m.moveRef("skill", name, url, newest, skillDir(it)); err == nil && why == "" {
				m.refWas[name] = ref
			}
		}
		if err != nil {
			if !m.unreached(name, err) {
				return err
			}
			continue
		}
		if why != "" {
			p.To, p.Reason = newest, why
			m.report.Kept = append(m.report.Kept, p)
			continue
		}
		m.moves["skill "+name] = true
	}
	return nil
}

func skillDir(it Item) string {
	if truthyT(it["path"]) {
		return gs(it, "path")
	}
	return "."
}

// unreached reports a skill that couldn't be read: its lock entry stays as it
// is, in Unlocked when that isn't a pin of what is declared. False when the
// update doesn't go past that.
func (m *mover) unreached(name string, err error) bool {
	if !m.skipUnreachable {
		return false
	}
	it, prev := m.z.Decls["skill"][name], m.old["skill"][name]
	p := Pin{Kind: "skill", Name: name, From: pinText(it, prev), Reason: oneLine(err)}
	why := ""
	if prev == nil {
		why = "it has no lock entry"
	} else if !sameSkill(prev, it) {
		why = "its lock entry doesn't match agents.toml"
	} else if lacks := SkillLacks(prev); lacks != "" {
		why = "its lock entry has " + lacks
	}
	if why == "" {
		m.report.Unreached = append(m.report.Unreached, p)
	} else {
		p.Reason = why + ", and " + p.Reason
		m.report.Unlocked = append(m.report.Unlocked, p)
	}
	return true
}

// gaveUp: unreached has reported the skill.
func (m *mover) gaveUp(name string) bool {
	is := func(p Pin) bool { return p.Name == name }
	return slices.ContainsFunc(m.report.Unreached, is) || slices.ContainsFunc(m.report.Unlocked, is)
}

var sriHash = regexp.MustCompile(`^sha(256|512)-.`)

// SkillLacks is what a skill's lock entry needs and doesn't have, "" for a
// whole one.
func SkillLacks(e Item) string {
	var lacks []string
	for _, f := range []struct {
		name string
		form *regexp.Regexp
	}{{"commit", hex40}, {"narHash", sriHash}} {
		if v, _ := e[f.name].(string); v == "" {
			lacks = append(lacks, "no "+f.name)
		} else if !f.form.MatchString(v) {
			lacks = append(lacks, "a malformed "+f.name)
		}
	}
	return strings.Join(lacks, " and ")
}

// lockedCommit is the commit a skill is locked at, "" for none.
func lockedCommit(e Item) string {
	if c := gs(e, "commit"); hex40.MatchString(c) {
		return c
	}
	return ""
}

// leave gives up on moving a skill after err: its lock entry stays as it was,
// so agents.toml must too. The error it returns ends the update.
func (m *mover) leave(name string, err error) error {
	if back := m.unmove(name); back != nil {
		return back
	}
	if !m.unreached(name, err) {
		return err
	}
	return nil
}

// unmove puts a skill's ref back to what it was before this update, in its
// declaration and in the new text of its agents.toml, which is dropped when no
// other edit is left in it.
func (m *mover) unmove(name string) error {
	was, ok := m.refWas[name]
	if !ok {
		return nil
	}
	it := m.z.Decls["skill"][name]
	if err := m.setValue("skill", name, "ref", gs(it, "ref"), was); err != nil {
		return err
	}
	it["ref"] = was
	f := gs(it, "_file")
	b, err := os.ReadFile(f)
	if err != nil {
		return err
	}
	if string(b) == m.manifests[f] {
		delete(m.manifests, f)
	}
	return nil
}

// newestSkill is the commit a skill's ref is at now. A branch can drop the
// skill's path as a tag can (the same lock entry, a new commit): then the
// commit stays the locked one and the skill is reported in Kept.
func (m *mover) newestSkill(name, url string, prev Item) (string, error) {
	it := m.z.Decls["skill"][name]
	commit, err := m.resolve(url, gs(it, "ref"))
	was := lockedCommit(prev)
	if err != nil || was == "" || was == commit || !sameSkill(prev, it) {
		return commit, err
	}
	why, err := m.vanished(url, gs(it, "ref"), commit, skillDir(it))
	if err != nil || why == "" {
		return commit, err
	}
	m.report.Kept = append(m.report.Kept, Pin{Kind: "skill", Name: name, From: pinText(it, prev), To: c12(commit), Reason: why})
	return was, nil
}

// vanished is why an item can't follow ref ("" is the default branch) to
// commit: the repo has no dir there any more ("" when it does).
func (m *mover) vanished(url, ref, commit, dir string) (string, error) {
	ok, err := m.hasPath(url, commit, dir)
	if err != nil || ok {
		return "", err
	}
	if ref == "" {
		ref = "its newest commit"
	}
	return fmt.Sprintf("%s has no %s", ref, dir), nil
}

// decideMarketplaces: a marketplace and its plugins are one item. Any of their
// names moves them all, and a hold on any holds them all.
func (m *mover) decideMarketplaces(obs Observer) error {
	if m.fromInstalled {
		var err error
		if m.installed, err = obs.ClaudeMarketplaces(); err != nil {
			return err
		}
	}
	plugins := map[string][]string{}
	for _, pid := range sortedKeys(m.z.Decls["claude.plugin"]) {
		_, market, _ := strings.Cut(pid, "@")
		plugins[market] = append(plugins[market], pid)
		if _, declared := m.z.Decls["claude.marketplace"][market]; declared || !m.selected(pid) {
			continue
		}
		p := Pin{Kind: "claude.plugin", Name: pid, From: gs(m.old["claude.plugin"][pid], "version")}
		if p.Reason = m.held("claude.plugin", pid); p.Reason != "" {
			m.report.Held = append(m.report.Held, p)
		} else if m.all() && !m.fromInstalled {
			p.Reason = "its marketplace isn't declared"
			m.report.Skipped = append(m.report.Skipped, p)
		} else {
			m.moves["claude.plugin "+pid] = true
		}
	}
	for _, name := range sortedKeys(m.z.Decls["claude.marketplace"]) {
		it := m.z.Decls["claude.marketplace"][name]
		prev := m.old["claude.marketplace"][name]
		p := Pin{Kind: "claude.marketplace", Name: name, From: pinText(it, prev)}
		sel, moveAll := m.selected(name), func() {
			m.moves["claude.marketplace "+name] = true
			for _, pid := range plugins[name] {
				m.moves["claude.plugin "+pid] = true
			}
		}
		for _, pid := range plugins[name] {
			p.With = append(p.With, "claude.plugin "+pid)
			sel = sel || m.selected(pid)
		}
		if !sel {
			continue
		}
		if held, ok := m.heldGroup(p, plugins[name]); ok {
			m.report.Held = append(m.report.Held, held)
			continue
		}
		if m.fromInstalled {
			// Pin to what already runs here: no new code, so no OK to ask for.
			moveAll()
			if m.all() && !truthyAny(m.installed[name]["commit"]) {
				delete(m.moves, "claude.marketplace "+name)
			}
			continue
		}
		if m.all() {
			if len(prev) > 0 && sameMarket(prev, it) {
				if err := m.offerMarketplace(p, it, prev); err != nil {
					p.Reason = "couldn't look for a newer one: " + oneLine(err)
					m.report.Skipped = append(m.report.Skipped, p)
				}
			}
			continue
		}
		if hex40.MatchString(gs(it, "ref")) {
			p.Reason = keptCommit
			m.report.Kept = append(m.report.Kept, p)
			continue
		}
		var err error
		if !strings.HasPrefix(gs(it, "source"), "url:") {
			url, err := githubURL(gs(it, "source"))
			if err != nil {
				return err
			}
			newest, err := m.newerTag(url, gs(it, "ref"))
			if err != nil {
				return err
			}
			if newest != "" {
				why, err := m.moveRef("claude.marketplace", name, url, newest, pluginJSON)
				if err != nil {
					return err
				}
				if why != "" {
					p.To, p.Reason = newest, why
					m.report.Kept = append(m.report.Kept, p)
					continue
				}
			}
		}
		if p.To, p.Reason, err = m.marketplaceGone(it, prev); err != nil {
			return err
		}
		if p.Reason != "" {
			m.report.Kept = append(m.report.Kept, p)
			continue
		}
		moveAll()
	}
	return nil
}

// marketplaceGone is the newest commit of a marketplace locked as declared, and
// why it can't move there, when its branch dropped its file ("" when it can).
func (m *mover) marketplaceGone(it, prev Item) (newest, why string, err error) {
	if len(prev) == 0 || !sameMarket(prev, it) {
		return "", "", nil
	}
	url, ref, file, err := marketplaceAt(it)
	if err != nil {
		return "", "", err
	}
	commit, err := m.resolve(url, ref)
	if err != nil {
		return "", "", err
	}
	// The lock takes this commit, not one pushed after the check.
	m.seen[url+" "+ref] = commit
	if commit == gs(prev, "commit") {
		return "", "", nil
	}
	why, err = m.vanished(url, ref, commit, file)
	return c12(commit), why, err
}

// marketplaceAt is the repo, ref and file a marketplace is read from.
func marketplaceAt(it Item) (url, ref, file string, err error) {
	if src := gs(it, "source"); strings.HasPrefix(src, "url:") {
		return rawGitHubSource(src)
	}
	url, err = githubURL(gs(it, "source"))
	return url, gs(it, "ref"), pluginJSON, err
}

// heldGroup is the report line of marketplace p when it or one of its plugins
// is held: the held item, with the rest beside it.
func (m *mover) heldGroup(p Pin, plugins []string) (Pin, bool) {
	if p.Reason = m.held("claude.marketplace", p.Name); p.Reason != "" {
		return p, true
	}
	for _, pid := range plugins {
		why := m.held("claude.plugin", pid)
		if why == "" {
			continue
		}
		with := []string{"claude.marketplace " + p.Name}
		for _, other := range p.With {
			if other != "claude.plugin "+pid {
				with = append(with, other)
			}
		}
		return Pin{Kind: "claude.plugin", Name: pid, With: with, From: gs(m.old["claude.plugin"][pid], "version"), Reason: why}, true
	}
	return p, false
}

// offerMarketplace reports a newer commit or tag of a locked marketplace.
func (m *mover) offerMarketplace(p Pin, it, prev Item) error {
	url, ref, _, err := marketplaceAt(it)
	if err != nil {
		return err
	}
	newest := ""
	if truthyT(it["ref"]) {
		if newest, err = m.newerTag(url, ref); err != nil {
			return err
		}
	}
	if newest != "" {
		p.To = newest
		if p.Reason, err = m.blocked(it, url, newest, pluginJSON); err != nil {
			return err
		}
		if p.Reason != "" {
			m.report.Kept = append(m.report.Kept, p)
			return nil
		}
		ref = newest
	}
	commit, err := m.resolve(url, ref)
	if err != nil {
		return err
	}
	if commit == gs(prev, "commit") && newest == "" {
		return nil
	}
	if newest == "" {
		p.From, p.To = c12(gs(prev, "commit")), c12(commit)
	}
	p.Link = compareLink(gs(it, "source"), gs(prev, "commit"), commit)
	m.report.NeedsOK = append(m.report.NeedsOK, p)
	return nil
}

// offerCodex reports the version Codex lists for a plugin when it is a stable
// one above the locked version was; an older one or a pre-release isn't
// offered.
func (m *mover) offerCodex(pid, was string, listed *Obj) {
	now := pstr(jsonToTOML(listed.Get("version")))
	if now == was {
		return
	}
	pin := Pin{Kind: "codex.plugin", Name: pid, From: was, To: now}
	newest, ok := release.NewestTag(was, []string{now})
	switch {
	case !ok:
		pin.Reason = "its version isn't X.Y.Z"
		m.report.Skipped = append(m.report.Skipped, pin)
	case newest == now:
		pin.Link = m.codexLink(listed, was, now)
		m.report.NeedsOK = append(m.report.NeedsOK, pin)
	}
}

// codexLink is where to read what changed in a listed Codex plugin, "" when
// its source gives nowhere: the npm page, or GitHub's page for the version
// tags of the repo it (or its marketplace) comes from.
func (m *mover) codexLink(listed *Obj, was, now string) string {
	src, _ := listed.Get("source").(*Obj)
	if src == nil {
		return ""
	}
	url := ""
	switch str(src.Get("source")) {
	case "npm":
		if truthy(src.Get("registry")) { // another registry has other pages
			return ""
		}
		return registryLink("npm:"+str(src.Get("package")), now)
	case "git", "git-subdir":
		url = str(src.Get("url"))
	case "local":
		if market, _ := listed.Get("marketplaceSource").(*Obj); market != nil && str(market.Get("sourceType")) == "git" {
			url = str(market.Get("source"))
		}
	}
	repo, ok := strings.CutPrefix(url, "https://github.com/")
	if !ok {
		return ""
	}
	repo = strings.TrimSuffix(strings.TrimSuffix(repo, "/"), ".git")
	tags, err := m.tagsOf("https://github.com/" + repo + ".git")
	if err != nil {
		return "" // only the link is lost
	}
	tagOf := func(version string) string {
		for _, t := range []string{"v" + version, version} {
			if _, ok := tags[t]; ok {
				return t
			}
		}
		return ""
	}
	from, to := tagOf(was), tagOf(now)
	switch {
	case to == "":
		return ""
	case from == "":
		return "https://github.com/" + repo + "/releases/tag/" + to
	}
	return "https://github.com/" + repo + "/compare/" + from + "..." + to
}

// packageOf is the npm or PyPI package and version an mcp, hook or tool item
// runs, or why it has none to compare.
func packageOf(kind string, it Item) (src, version, why string) {
	switch kind {
	case "mcp":
		src, version, _ = mcpPackage(it)
	case "hook":
		if gs(it, "mode") != "managed" {
			return "", "", "follows its binary"
		}
		src, version = gs(it, "installer"), gs(it, "version")
	case "tool":
		src, version = gs(it, "source"), gs(it, "version")
		if strings.HasPrefix(src, "nix:") {
			return "", "", "comes from Nix"
		}
	}
	if !strings.HasPrefix(src, "npm:") && !strings.HasPrefix(src, "pypi:") {
		return "", "", "not an npm or PyPI package"
	}
	if version == "" {
		return "", "", "names no version"
	}
	return src, version, ""
}

func (m *mover) decidePackage(kind, name string) error {
	it := m.z.Decls[kind][name]
	src, version, why := packageOf(kind, it)
	p := Pin{Kind: kind, Name: name, From: version}
	if p.Reason = m.held(kind, name); p.Reason != "" {
		m.report.Held = append(m.report.Held, p)
		return nil
	}
	if p.Reason = why; why != "" {
		m.report.Skipped = append(m.report.Skipped, p)
		return nil
	}
	newest, ok, err := registryNewest(src, version)
	if err != nil {
		if !m.all() {
			return lockErrf("%s %s: %s: %s", kind, name, src, oneLine(err))
		}
		p.Reason = "couldn't look for a newer one: " + oneLine(err)
		m.report.Skipped = append(m.report.Skipped, p)
		return nil
	}
	if !ok {
		p.Reason = "its version isn't X.Y.Z"
		m.report.Skipped = append(m.report.Skipped, p)
		return nil
	}
	if newest == version {
		return nil
	}
	p.To = newest
	if fromCatalog(it) {
		p.Reason = keptCatalog
		m.report.Kept = append(m.report.Kept, p)
		return nil
	}
	if m.all() {
		p.Link = registryLink(src, newest)
		m.report.NeedsOK = append(m.report.NeedsOK, p)
		return nil
	}
	field, was, now := "version", version, newest
	if kind == "mcp" {
		// The package and version are one argument.
		sep := "@"
		if strings.HasPrefix(src, "pypi:") {
			sep = "=="
		}
		_, pkg, _ := strings.Cut(src, ":")
		field, was, now = "args", pkg+sep+version, pkg+sep+newest
	}
	if err := m.setValue(kind, name, field, was, now); err != nil {
		if !errors.Is(err, edit.ErrNotFound) {
			return err
		}
		p.Reason = fmt.Sprintf("piste can't edit its %s in %s; set it by hand", field, filepath.Base(gs(it, "_file")))
		m.report.Kept = append(m.report.Kept, p)
		return nil
	}
	if kind != "mcp" {
		it["version"] = newest
		return nil
	}
	args := append([]any{}, asList(it["args"])...)
	for i, a := range args {
		if a == was {
			args[i] = now
			break
		}
	}
	it["args"] = args
	return nil
}

// fromCatalog: the engine's agents.base.toml declares it, which an overlay
// can't edit.
func fromCatalog(it Item) bool { return filepath.Base(gs(it, "_file")) == baseManifest }

// setValue edits one value of an item in the agents.toml that declares it (in
// memory: UpdatePlan.Write writes the file).
func (m *mover) setValue(kind, key, field, was, now string) error {
	f := gs(m.z.Decls[kind][key], "_file")
	text, ok := m.manifests[f]
	if !ok {
		b, err := os.ReadFile(f)
		if err != nil {
			return err
		}
		text = string(b)
	}
	for _, ks := range tpKinds {
		if ks.name != kind {
			continue
		}
		text, err := edit.SetTOMLValue(text, ks.path, ks.key, key, field, was, now)
		if err != nil {
			return err
		}
		m.manifests[f] = text
	}
	return nil
}

// moveRef sets an item's ref to tag, or says why it stays.
func (m *mover) moveRef(kind, key, url, tag, dir string) (string, error) {
	it := m.z.Decls[kind][key]
	if why, err := m.blocked(it, url, tag, dir); why != "" || err != nil {
		return why, err
	}
	err := m.setValue(kind, key, "ref", gs(it, "ref"), tag)
	if errors.Is(err, edit.ErrNotFound) {
		return fmt.Sprintf("piste can't edit its ref in %s; set it by hand", filepath.Base(gs(it, "_file"))), nil
	}
	if err != nil {
		return "", err
	}
	it["ref"] = tag
	return "", nil
}

// blocked is why an item can't move to tag ("" when it can).
func (m *mover) blocked(it Item, url, tag, dir string) (string, error) {
	if fromCatalog(it) {
		return keptCatalog, nil
	}
	ok, err := m.hasPath(url, "refs/tags/"+tag, dir)
	if err != nil || ok {
		return "", err
	}
	return fmt.Sprintf("%s has no %s", tag, dir), nil
}

// newerTag is the newest tag with ref's prefix, "" when ref is it already or
// isn't a version tag of the repo (a branch, a moving tag, a commit).
func (m *mover) newerTag(url, ref string) (string, error) {
	if _, ok := release.NewestTag(ref, nil); !ok {
		return "", nil
	}
	tags, err := m.tagsOf(url)
	if err != nil {
		return "", err
	}
	if _, ok := tags[ref]; !ok {
		return "", nil
	}
	if newest, _ := release.NewestTag(ref, sortedKeys(tags)); newest != ref {
		return newest, nil
	}
	return "", nil
}

// tagsOf is every tag of a repo with its commit.
func (m *mover) tagsOf(url string) (map[string]string, error) {
	if t, ok := m.tags[url]; ok {
		return t, nil
	}
	out, errs, code, err := run([]string{"git", "ls-remote", "--tags", url}, 60*time.Second, nil, false)
	if err != nil || code != 0 {
		return nil, lockErrf("git ls-remote %s: %s", url, truncate(strings.TrimSpace(errs), 200))
	}
	tags := map[string]string{}
	peeled := map[string]bool{}
	for _, line := range strings.Split(out, "\n") {
		sha, ref, _ := strings.Cut(line, "\t")
		name, ok := strings.CutPrefix(ref, "refs/tags/")
		if !ok {
			continue
		}
		// An annotated tag's commit is on its ^{} line.
		name, isPeeled := strings.CutSuffix(name, "^{}")
		if isPeeled || !peeled[name] {
			tags[name], peeled[name] = sha, isPeeled
		}
	}
	m.tags[url] = tags
	return tags, nil
}

// resolve is LsRemote, from the tags already listed, or the commit seen
// before, where it can be.
func (m *mover) resolve(url, ref string) (string, error) {
	if sha, ok := m.tags[url][ref]; ok {
		return sha, nil
	}
	if sha, ok := m.seen[url+" "+ref]; ok {
		return sha, nil
	}
	sha, err := LsRemote(url, ref)
	if err == nil && m.preview { // one question for the skills of one repo
		m.seen[url+" "+ref] = sha
	}
	return sha, err
}

// hasPath: the repo has dir at rev, a tag's ref or a commit. It fetches that
// one commit's trees, not its files (a server that can't filter sends the
// files too).
func (m *mover) hasPath(url, rev, dir string) (bool, error) {
	dir = path.Clean(dir)
	if dir == "." {
		return true, nil
	}
	want := rev
	if !hex40.MatchString(rev) {
		want = rev + ":" + rev
	}
	repo, ok := m.trees[url+" "+rev]
	if !ok {
		if m.tmp == "" {
			var err error
			if m.tmp, err = os.MkdirTemp("", "piste-agents-tags-"); err != nil {
				return false, err
			}
		}
		repo = filepath.Join(m.tmp, fmt.Sprint(len(m.trees)))
		for _, argv := range [][]string{
			{"git", "init", "--quiet", "--bare", repo},
			{"git", "-C", repo, "fetch", "--quiet", "--depth=1", "--no-tags", "--filter=blob:none", url, want},
		} {
			if _, errs, code, err := run(argv, 600*time.Second, nil, false); err != nil || code != 0 {
				return false, lockErrf("fetch %s %s: %s", url, rev, truncate(strings.TrimSpace(errs), 300))
			}
		}
		m.trees[url+" "+rev] = repo
	}
	out, errs, code, err := run([]string{"git", "-C", repo, "ls-tree", "--name-only", rev, "--", dir}, 60*time.Second, nil, false)
	if err != nil || code != 0 {
		return false, lockErrf("%s %s: %s", url, rev, truncate(strings.TrimSpace(errs), 300))
	}
	return strings.TrimSpace(out) != "", nil
}

// registryNewest is the newest stable version of an npm or PyPI package, from
// version up: the registry's own latest, or the highest release when that one
// is a pre-release. False when version isn't one piste can compare.
func registryNewest(src, version string) (string, bool, error) {
	if _, ok := release.NewestTag(version, nil); !ok {
		return "", false, nil
	}
	kind, name, _ := strings.Cut(src, ":")
	var latest string
	var versions []string
	if kind == "npm" {
		o, err := registryJSON(RegistryBase["npm"] + "/" + name + "/latest")
		if err != nil {
			return "", false, err
		}
		latest = str(o.Get("version"))
	} else {
		o, err := registryJSON(RegistryBase["pypi"] + "/" + name + "/json")
		if err != nil {
			return "", false, err
		}
		info, _ := o.Get("info").(*Obj)
		latest = str(info.Get("version"))
		if rel, _ := o.Get("releases").(*Obj); rel != nil {
			versions = rel.Keys
		}
	}
	if release.IsVersionTag(latest) {
		versions = []string{latest}
	} else if kind == "npm" {
		o, err := registryJSON(RegistryBase["npm"] + "/" + name)
		if err != nil {
			return "", false, err
		}
		if vs, _ := o.Get("versions").(*Obj); vs != nil {
			versions = vs.Keys
		}
	}
	newest, ok := release.NewestTag(version, versions)
	return newest, ok, nil
}

// registryLink is a version's page on its registry.
func registryLink(src, version string) string {
	kind, name, _ := strings.Cut(src, ":")
	if kind == "npm" {
		return "https://www.npmjs.com/package/" + name + "/v/" + version
	}
	return "https://pypi.org/project/" + name + "/" + version + "/"
}

// compareLink is GitHub's page of what changed between two commits of a
// source, "" when there is none.
func compareLink(source, from, to string) string {
	repo, ok := strings.CutPrefix(source, "github:")
	if !ok {
		git, _, _, err := rawGitHubSource(source)
		if err != nil {
			return ""
		}
		repo = strings.TrimSuffix(strings.TrimPrefix(git, "https://github.com/"), ".git")
	}
	if from == "" || to == "" {
		return ""
	}
	return fmt.Sprintf("https://github.com/%s/compare/%s...%s", repo, c12(from), c12(to))
}

// sameMarket: a lock entry still matches its declaration.
func sameMarket(e, it Item) bool { return eqv(e["source"], it["source"]) && eqv(e["ref"], it["ref"]) }

// pinText is where an item is now: its tag or branch, else the locked commit.
func pinText(it, locked Item) string {
	if ref := gs(it, "ref"); ref != "" && !hex40.MatchString(ref) {
		return ref
	}
	return c12(gs(locked, "commit"))
}

func oneLine(err error) string { return strings.Join(strings.Fields(err.Error()), " ") }
