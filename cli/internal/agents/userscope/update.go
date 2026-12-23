package userscope

// update: resolve pins and write a zone's agents.lock.
// Network: git ls-remote, a Nix fetchgit prefetch for skill
// narHashes, the npm / PyPI registries for integrity, and a scratch
// CLAUDE_CONFIG_DIR for plugin versions.

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Today is the fetched date (a var for tests).
var Today = func() string { return time.Now().Format("2006-01-02") }

var hex40 = regexp.MustCompile(`^[0-9a-f]{40}$`)

// LsRemote resolves a ref (tag, branch, or "" = HEAD) to a commit.
func LsRemote(url, ref string) (string, error) {
	if hex40.MatchString(ref) {
		return ref, nil
	}
	var wanted, args []string
	if ref != "" {
		wanted = []string{"refs/tags/" + ref + "^{}", "refs/tags/" + ref, "refs/heads/" + ref}
		args = []string{"refs/tags/" + ref + "*", "refs/heads/" + ref}
	} else {
		wanted, args = []string{"HEAD"}, []string{"HEAD"}
	}
	out, errs, code, err := run(append([]string{"git", "ls-remote", url}, args...), 60*time.Second, nil, false)
	if err != nil || code != 0 {
		return "", lockErrf("git ls-remote %s: %s", url, truncate(strings.TrimSpace(errs), 200))
	}
	refs := map[string]string{}
	for _, line := range strings.Split(out, "\n") {
		sha, name, _ := strings.Cut(line, "\t")
		if line != "" {
			refs[name] = sha
		}
	}
	for _, w := range wanted {
		if s, ok := refs[w]; ok {
			return s, nil
		}
	}
	r := ref
	if r == "" {
		r = "HEAD"
	}
	return "", lockErrf("%s: ref %s not found", url, r)
}

// PrefetchSkill is the narHash of pkgs.fetchgit at commit (sparse to path),
// computed by building it with a fake hash.
func PrefetchSkill(url, commit, path, nix string) (string, error) {
	sparse := ""
	if path != "" && path != "." {
		q, _ := json.Marshal(path)
		sparse = fmt.Sprintf("sparseCheckout = [ %s ];", q)
	}
	qu, _ := json.Marshal(url)
	qc, _ := json.Marshal(commit)
	expr := fmt.Sprintf(`let pkgs = import (builtins.getFlake "nixpkgs") { }; in pkgs.fetchgit { url = %s; rev = %s; hash = pkgs.lib.fakeHash; %s }`, qu, qc, sparse)
	_, errs, _, err := run([]string{nix, "build", "--no-link", "--impure", "--expr", expr}, 1800*time.Second, nil, false)
	for _, line := range strings.Split(errs, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "got:") {
			return strings.TrimSpace(strings.SplitN(line, ":", 2)[1]), nil
		}
	}
	tail := errs
	if err != nil { // nix didn't run, or timed out
		tail += err.Error()
	}
	if r := []rune(tail); len(r) > 600 {
		tail = string(r[len(r)-600:])
	}
	return "", lockErrf("prefetch %s@%s (%s): no hash in nix output:\n%s", url, commit, path, tail)
}

// FetchURL GETs a URL (a var for tests).
var FetchURL = func(url string) ([]byte, error) {
	c := &http.Client{Timeout: 30 * time.Second}
	resp, err := c.Get(url)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("HTTP Error %d: %s", resp.StatusCode, http.StatusText(resp.StatusCode))
	}
	return io.ReadAll(resp.Body)
}

// RegistryBase is overridable for tests.
var RegistryBase = map[string]string{"npm": "https://registry.npmjs.org", "pypi": "https://pypi.org/pypi"}

// registryJSON GETs a registry document.
func registryJSON(url string) (*Obj, error) {
	b, err := FetchURL(url)
	if err != nil {
		return nil, err
	}
	v, err := ParseOrdered(b)
	if err != nil {
		return nil, err
	}
	o, ok := v.(*Obj)
	if !ok {
		return nil, fmt.Errorf("%s: not a JSON object", url)
	}
	return o, nil
}

// RegistryIntegrity: npm dist.integrity, or sha256 of the PyPI sdist.
func RegistryIntegrity(source, version string) (string, error) {
	kind, name, _ := strings.Cut(source, ":")
	switch kind {
	case "npm":
		v, err := registryJSON(fmt.Sprintf("%s/%s/%s", RegistryBase["npm"], name, version))
		if err != nil {
			return "", err
		}
		d, _ := v.Get("dist").(*Obj)
		return str(d.Get("integrity")), nil
	case "pypi":
		v, err := registryJSON(fmt.Sprintf("%s/%s/%s/json", RegistryBase["pypi"], name, version))
		if err != nil {
			return "", err
		}
		files := asAny(v.Get("urls"))
		var pick *Obj
		for _, f := range files {
			if fo, _ := f.(*Obj); str(fo.Get("packagetype")) == "sdist" {
				pick = fo
				break
			}
		}
		if pick == nil && len(files) > 0 {
			pick, _ = files[0].(*Obj)
		}
		if pick == nil {
			return "", lockErrf("%s==%s: no release files", source, version)
		}
		dg, _ := pick.Get("digests").(*Obj)
		return "sha256:" + str(dg.Get("sha256")), nil
	}
	return "", lockErrf("no registry for %s", source)
}

// SandboxPlugins installs the declared plugins into a scratch
// CLAUDE_CONFIG_DIR from marketplaces pinned at markets, and reads back
// version + gitCommitSha.
func SandboxPlugins(z *Zone, markets map[string]string, claude string) (map[string]Item, error) {
	tmp, err := os.MkdirTemp("", "piste-agents-update-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmp)
	env := append(childEnv(), "CLAUDE_CONFIG_DIR="+filepath.Join(tmp, "claude"))
	root := filepath.Join(tmp, "mirrors")
	for _, name := range sortedKeys(markets) {
		it := z.Decls["claude.marketplace"][name]
		var arg string
		git, _, path, rawErr := rawGitHubSource(gs(it, "source"))
		if rawErr == nil && strings.HasSuffix(path, pluginJSON) {
			// Claude refuses to install a fetched (url) marketplace's relative
			// plugin paths: read the versions from its directory in a mirror
			// at the locked commit instead.
			m, err := ensureMirror(name, git, markets[name], root)
			if err != nil {
				return nil, err
			}
			arg = filepath.Join(m, strings.TrimSuffix(path, pluginJSON))
		} else if floats(it) {
			if arg, err = sourceArg(it); err != nil {
				return nil, err
			}
		} else {
			u, err := githubURL(gs(it, "source"))
			if err != nil {
				return nil, err
			}
			if arg, err = ensureMirror(name, u, markets[name], root); err != nil {
				return nil, err
			}
		}
		_, errs, code, err := run([]string{claude, "plugin", "marketplace", "add", arg}, 300*time.Second, env, false)
		if err != nil || code != 0 {
			return nil, lockErrf("sandbox marketplace add %s: %s", name, truncate(strings.TrimSpace(errs), 300))
		}
	}
	for _, pid := range sortedKeys(z.Decls["claude.plugin"]) {
		_, m, _ := strings.Cut(pid, "@")
		if _, ok := markets[m]; !ok {
			continue
		}
		o, errs, code, err := run([]string{claude, "plugin", "install", pid, "--scope", "user"}, 600*time.Second, env, true)
		if err != nil || code != 0 {
			msg := errs
			if strings.TrimSpace(msg) == "" {
				msg = o
			}
			return nil, lockErrf("sandbox install %s: %s", pid, truncate(strings.TrimSpace(msg), 300))
		}
	}
	b, err := os.ReadFile(filepath.Join(tmp, "claude", "plugins", "installed_plugins.json"))
	if err != nil {
		return nil, err
	}
	v, err := ParseOrdered(b)
	if err != nil {
		return nil, err
	}
	out := map[string]Item{}
	if pl, ok := v.(*Obj).Get("plugins").(*Obj); ok {
		for _, pid := range pl.Keys {
			es := asAny(pl.Vals[pid])
			if len(es) == 0 {
				continue
			}
			e0, _ := es[0].(*Obj)
			out[pid] = Item{"version": e0.Get("version"), "gitCommitSha": e0.Get("gitCommitSha")}
		}
	}
	return out, nil
}

// previewPlugins stands in for SandboxPlugins in a preview: a plugin's version
// is in its marketplace's checkout, so it is only said to change.
func previewPlugins(pids []string, old map[string]Item) map[string]Item {
	got := map[string]Item{}
	for _, pid := range pids {
		got[pid] = Item{"version": "read when it moves", "gitCommitSha": old[pid]["gitCommitSha"]}
	}
	return got
}

func cloneItem(e Item) Item {
	c := Item{}
	for k, v := range e {
		c[k] = v
	}
	return c
}

// jsonToTOML converts observed JSON values into TOML-ish Go values for the
// lock (strings stay strings, numbers become strings of their literal).
func jsonToTOML(v any) any {
	switch x := v.(type) {
	case json.Number:
		return string(x)
	case nil:
		return nil
	}
	return v
}

// pathOr is a skill's path, the repo's root when it names none.
func pathOr(x Item) any {
	if v, ok := x["path"]; ok {
		return v
	}
	return "."
}

// sameSkill: a lock entry still matches its declaration.
func sameSkill(e, it Item) bool {
	return eqv(e["source"], it["source"]) && eqv(e["ref"], it["ref"]) && eqv(pathOr(e), pathOr(it))
}

// Update resolves the zone's pins: the new lock, what it left alone and why,
// and the new text of each agents.toml whose refs or versions moved (nothing
// is written). names nil = everything (--all), which moves text skills and
// lists the rest; otherwise those items move and the others keep their
// entries (an empty names only fills in what is missing). It updates z's
// declarations to match. See mover for what moves. A preview leaves out of the
// lock what is slow to resolve (UpdateOptions.Preview).
func Update(z *Zone, old ByKind, names map[string]bool, fromInstalled, skipUnreachable, preview bool, obs Observer, out io.Writer, nix, claude string) (ByKind, *Report, map[string]string, error) {
	mv := newMover(z, old, names, fromInstalled)
	mv.skipUnreachable, mv.preview = skipUnreachable, preview
	defer mv.close()
	if err := mv.decide(obs); err != nil {
		return nil, nil, nil, err
	}
	nw, err := mv.lock(obs, out, nix, claude)
	if err != nil {
		return nil, nil, nil, err
	}
	return nw, mv.report, mv.manifests, nil
}

// lock resolves every declaration: a locked item that isn't moving and still
// matches its declaration keeps its entry.
func (mv *mover) lock(obs Observer, out io.Writer, nix, claude string) (ByKind, error) {
	z, old, fromInstalled := mv.z, mv.old, mv.fromInstalled
	nw := emptyByKind()
	keep := func(kind, key string, valid func(Item) bool) bool {
		e, ok := old[kind][key]
		if ok && !mv.moving(kind, key) && valid(e) {
			nw[kind][key] = e
			return true
		}
		return false
	}
	for _, name := range sortedKeys(z.Decls["skill"]) {
		it := z.Decls["skill"][name]
		prev := old["skill"][name]
		lacks := SkillLacks(prev)
		if keep("skill", name, func(e Item) bool { return sameSkill(e, it) && lacks == "" }) {
			continue
		}
		// Given up on: its entry stays as it is, whatever it is.
		asItWas := func() {
			if prev != nil {
				nw["skill"][name] = prev
			}
		}
		if mv.gaveUp(name) {
			asItWas()
			continue
		}
		url, err := githubURL(gs(it, "source"))
		if err != nil {
			return nil, err
		}
		// A held skill stays at its commit, and so does one that isn't moving
		// and only has its entry completed.
		commit := lockedCommit(prev)
		stays := mv.held("skill", name) != "" && eqv(prev["source"], it["source"]) && eqv(prev["ref"], it["ref"]) ||
			!mv.moving("skill", name) && sameSkill(prev, it)
		if commit == "" || !stays {
			if commit, err = mv.newestSkill(name, url, prev); err != nil {
				if err = mv.leave(name, err); err != nil {
					return nil, err
				}
				asItWas()
				continue
			}
		}
		if gs(prev, "commit") == commit && sameSkill(prev, it) && lacks == "" {
			nw["skill"][name] = prev
			continue
		}
		// A preview shows no hash: the old one stands, so it isn't a change.
		narHash := prev["narHash"]
		if !mv.preview {
			refS := "HEAD"
			if truthyT(it["ref"]) {
				refS = gs(it, "ref")
			}
			fmt.Fprintf(out, "skill %s: %s %s -> %s; prefetching\n", name, url, refS, c12(commit))
			if narHash, err = PrefetchSkill(url, commit, tstr(pathOr(it)), nix); err != nil {
				if err = mv.leave(name, err); err != nil {
					return nil, err
				}
				asItWas()
				continue
			}
		}
		if prev != nil && lacks != "" {
			mv.report.Incomplete = append(mv.report.Incomplete, Pin{Kind: "skill", Name: name, From: pinText(it, prev), Reason: lacks})
		}
		e := Item{"name": name, "source": it["source"], "path": pathOr(it), "commit": commit, "narHash": narHash, "fetched": Today()}
		if v, ok := it["ref"]; ok {
			e["ref"] = v
		}
		nw["skill"][name] = e
	}
	for _, name := range sortedKeys(z.Decls["claude.marketplace"]) {
		it := z.Decls["claude.marketplace"][name]
		if keep("claude.marketplace", name, func(e Item) bool { return sameMarket(e, it) }) {
			continue
		}
		if strings.HasPrefix(gs(it, "source"), "url:") {
			// Lock the commit REF resolves to, plus the file's canonical hash
			// at that commit (what check compares; a url install has no git).
			git, ref, path, err := rawGitHubSource(gs(it, "source"))
			if err != nil {
				return nil, err
			}
			commit, err := mv.resolve(git, ref)
			if err != nil {
				return nil, err
			}
			prev := old["claude.marketplace"][name]
			if gs(prev, "commit") == commit && truthyT(prev["sha256"]) && eqv(prev["source"], it["source"]) {
				nw["claude.marketplace"][name] = prev
				continue
			}
			ownerRepo := strings.TrimSuffix(strings.TrimPrefix(git, "https://github.com/"), ".git")
			body, err := FetchURL(fmt.Sprintf("https://raw.githubusercontent.com/%s/%s/%s", ownerRepo, commit, path))
			if err != nil {
				return nil, err
			}
			sha, err := JSONSHA256(body)
			if err != nil {
				return nil, err
			}
			nw["claude.marketplace"][name] = Item{"name": name, "source": it["source"], "commit": commit, "sha256": sha, "fetched": Today()}
			continue
		}
		var commit string
		if im, ok := mv.installed[name]; fromInstalled && ok && truthyAny(im["commit"]) {
			commit = gs(im, "commit")
		} else {
			u, err := githubURL(gs(it, "source"))
			if err != nil {
				return nil, err
			}
			if commit, err = mv.resolve(u, gs(it, "ref")); err != nil {
				return nil, err
			}
		}
		prev := old["claude.marketplace"][name]
		if gs(prev, "commit") == commit && sameMarket(prev, it) {
			nw["claude.marketplace"][name] = prev
		} else {
			e := Item{"name": name, "source": it["source"], "commit": commit, "fetched": Today()}
			if v, ok := it["ref"]; ok {
				e["ref"] = v
			}
			nw["claude.marketplace"][name] = e
		}
	}
	var movingPlugins []string
	for _, pid := range z.Order["claude.plugin"] { // declaration order, like the dict
		_, m, _ := strings.Cut(pid, "@")
		_, locked := old["claude.plugin"][pid]
		was := gs(old["claude.marketplace"][m], "commit")
		repinned := was != "" && gs(nw["claude.marketplace"][m], "commit") != was
		if mv.moving("claude.plugin", pid) || repinned || !locked {
			movingPlugins = append(movingPlugins, pid)
		} else {
			nw["claude.plugin"][pid] = old["claude.plugin"][pid]
		}
	}
	if len(movingPlugins) > 0 {
		var got map[string]Item
		var err error
		if fromInstalled {
			got, err = obs.ClaudePlugins()
		} else if mv.preview {
			got = previewPlugins(movingPlugins, old["claude.plugin"])
		} else {
			markets := map[string]string{}
			for m := range nw["claude.marketplace"] {
				for _, p := range movingPlugins {
					if _, pm, _ := strings.Cut(p, "@"); pm == m {
						markets[m] = gs(nw["claude.marketplace"][m], "commit")
					}
				}
			}
			got, err = SandboxPlugins(z, markets, claude)
		}
		if err != nil {
			return nil, err
		}
		for _, pid := range movingPlugins {
			g, ok := got[pid]
			if !ok {
				where := " in the sandbox"
				if fromInstalled {
					where = " here"
				}
				return nil, lockErrf("claude plugin %s: not installed%s", pid, where)
			}
			prev := old["claude.plugin"][pid]
			entry := Item{"id": pid, "version": jsonToTOML(g["version"]), "gitCommitSha": jsonToTOML(g["gitCommitSha"])}
			if eqv(prev["version"], entry["version"]) && eqv(prev["gitCommitSha"], entry["gitCommitSha"]) {
				nw["claude.plugin"][pid] = prev
			} else {
				entry["fetched"] = Today()
				nw["claude.plugin"][pid] = entry
			}
		}
	}
	var seen map[string]*Obj
	need := false
	for pid := range z.Decls["codex.plugin"] {
		if _, locked := old["codex.plugin"][pid]; !locked || mv.moving("codex.plugin", pid) || (mv.all() && mv.held("codex.plugin", pid) == "") {
			need = true
		}
	}
	if need {
		v, err := jsonCmd([]string{"codex", "plugin", "list", "--json"})
		if err != nil {
			fmt.Fprintf(out, "codex plugins: kept as locked (%s)\n", truncate(err.Error(), 120))
		} else {
			seen = map[string]*Obj{}
			d, _ := v.(*Obj)
			for _, x := range append(asAny(d.Get("installed")), asAny(d.Get("available"))...) {
				if p, ok := x.(*Obj); ok {
					seen[str(p.Get("pluginId"))] = p
				}
			}
		}
	}
	for _, pid := range sortedKeys(z.Decls["codex.plugin"]) {
		if keep("codex.plugin", pid, func(Item) bool { return true }) {
			if p, ok := seen[pid]; ok && mv.all() && mv.held("codex.plugin", pid) == "" {
				mv.offerCodex(pid, gs(old["codex.plugin"][pid], "version"), p)
			}
			continue
		}
		// Without Codex's list, or (from installed, everything) a plugin that
		// isn't installed here, the locked entry stays.
		if prev, ok := old["codex.plugin"][pid]; ok && (seen == nil || (seen[pid] == nil && fromInstalled && mv.all())) {
			nw["codex.plugin"][pid] = prev
			continue
		}
		if seen == nil {
			return nil, lockErrf("codex plugin %s: not locked yet and `codex plugin list` is unavailable", pid)
		}
		p, ok := seen[pid]
		if !ok {
			return nil, lockErrf("codex plugin %s: not in `codex plugin list`", pid)
		}
		src := "local"
		if so, ok := p.Get("source").(*Obj); ok && truthy(so.Get("source")) {
			src = str(so.Get("source"))
		}
		entry := Item{"id": pid, "version": jsonToTOML(p.Get("version")), "source": src}
		prev := old["codex.plugin"][pid]
		if eqv(prev["id"], entry["id"]) && eqv(prev["version"], entry["version"]) && eqv(prev["source"], entry["source"]) {
			nw["codex.plugin"][pid] = prev
		} else {
			entry["fetched"] = Today()
			nw["codex.plugin"][pid] = entry
		}
	}
	for _, name := range sortedKeys(z.Decls["mcp"]) {
		pkg, ver, ok := mcpPackage(z.Decls["mcp"][name])
		if !ok || ver == "" {
			continue
		}
		prev := old["mcp"][name]
		if gs(prev, "package") == pkg && gs(prev, "version") == ver && truthyT(prev["integrity"]) {
			nw["mcp"][name] = prev
			continue
		}
		in, err := RegistryIntegrity(pkg, ver)
		if err != nil {
			return nil, err
		}
		nw["mcp"][name] = Item{"name": name, "package": pkg, "version": ver, "integrity": in, "fetched": Today()}
	}
	for _, name := range sortedKeys(z.Decls["hook"]) {
		it := z.Decls["hook"][name]
		if gs(it, "mode") != "managed" {
			continue
		}
		prev := old["hook"][name]
		if eqv(prev["installer"], it["installer"]) && eqv(prev["version"], it["version"]) && truthyT(prev["integrity"]) {
			nw["hook"][name] = prev
			continue
		}
		in, err := RegistryIntegrity(gs(it, "installer"), gs(it, "version"))
		if err != nil {
			return nil, err
		}
		nw["hook"][name] = Item{"name": name, "installer": it["installer"], "version": it["version"], "integrity": in, "fetched": Today()}
	}
	for _, name := range sortedKeys(z.Decls["tool"]) {
		it := z.Decls["tool"][name]
		src := gs(it, "source")
		prev := old["tool"][name]
		if strings.HasPrefix(src, "npm:") {
			if !truthyT(it["version"]) {
				return nil, lockErrf("tool %s: npm tools need an exact version (require = commit)", name)
			}
			if gs(prev, "source") == src && eqv(prev["version"], it["version"]) && truthyT(prev["integrity"]) {
				nw["tool"][name] = prev
			} else {
				in, err := RegistryIntegrity(src, gs(it, "version"))
				if err != nil {
					return nil, err
				}
				nw["tool"][name] = Item{"name": name, "source": src, "version": it["version"], "integrity": in, "fetched": Today()}
			}
		} else if gs(prev, "source") == src && prev != nil {
			nw["tool"][name] = prev
		} else {
			nw["tool"][name] = Item{"name": name, "source": src, "fetched": Today()}
		}
	}
	return nw, nil
}

// Change is a lock entry an update added (+), removed (-) or changed (~).
type Change struct {
	Op, Kind, Name string
	Diff           []string // "field: old -> new"
	Link           string   // what changed upstream
}

func (c Change) String() string {
	s := c.Op + " " + c.Kind + " " + c.Name
	if c.Op == "~" {
		s += ": " + strings.Join(c.Diff, "; ")
	}
	if c.Link != "" {
		s += " (" + c.Link + ")"
	}
	return s
}

// LockChanges is the lock entries that differ between old and nw.
func LockChanges(old, nw ByKind) []Change {
	var changes []Change
	for _, ks := range tpKinds {
		keys := map[string]bool{}
		for k := range old[ks.name] {
			keys[k] = true
		}
		for k := range nw[ks.name] {
			keys[k] = true
		}
		for _, k := range sortedKeys(keys) {
			a, aok := old[ks.name][k]
			b, bok := nw[ks.name][k]
			c := Change{Op: "~", Kind: ks.name, Name: k}
			switch {
			case !aok:
				c.Op = "+"
			case !bok:
				c.Op = "-"
			default:
				for _, f := range lockFields[ks.name] {
					if f != "fetched" && !eqv(a[f], b[f]) {
						c.Diff = append(c.Diff, fmt.Sprintf("%s: %s -> %s", f, pstr(a[f]), pstr(b[f])))
					}
				}
				if len(c.Diff) == 0 {
					continue
				}
				c.Link = compareLink(gs(b, "source"), gs(a, "commit"), gs(b, "commit"))
			}
			changes = append(changes, c)
		}
	}
	return changes
}
