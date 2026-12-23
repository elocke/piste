# Agents and MCP servers (`piste agents`, `piste mcp`)

- How do Claude Code, Codex and the Antigravity CLI (`agy`) get skills, instructions and hooks from piste?
- How do I write an agent (a role) once and have every harness get it?
- How do I add third-party skills, plugins and MCP servers, and keep every machine in step?
- How do I add my own beside a team layer's?
- How does an overlay prove its agent content stays in its zone?
- How can an agent search Nix packages and options?

piste treats agent content as configuration: your overlay declares it, a switch
deploys it, and `piste agents` / `piste mcp` check and reconcile what the
harnesses' own CLIs install. Nothing here writes a harness's own config file
directly; piste drives each harness's CLI, because Nix can't own files those
clients rewrite while they run.

## Skills and instructions (`piste.agents`)

`homeManagerModules.agents` (`modules/programs/agents.nix`) deploys the agent
zones: the engine's `agents/` (the zone `shared`) plus your overlay's own
`agents/`. A host sets `piste.agents = { enable = true; zone = "personal";
presets = [ … ]; }` and adds its zone's folder as a source; the starter does
this for you ([customising.md](customising.md#agents)). A zone is any name of
lowercase letters, digits and dashes (`personal`, `work`, `agent`, `jane`);
`shared` is the engine's own and is never a host's. The resolver
(`lib/agents.nix`) fails the build on a zone mix (a source neither `shared`
nor the host's zone, a work host with a personal source, say), a skill name
defined twice, or a preset naming something that would not deploy.

- **The `base` preset** is what every host gets: the `agent-registry` skill and
  two instructions, the never-publish-secrets rules and a short "this machine
  is set up by piste" note (edit the overlay, don't `brew install` or
  `npm install -g`, the person runs `piste switch`). Everything else is a
  preset you list: `guard` and `rtk` (below), a skill such as `htmx` in a
  preset of your zone.
- **Skills:** links from the checkout into `~/.claude/skills/<name>` and
  `~/.agents/skills/<name>` (Codex reads `.agents`). A `SKILL.md` edit is live;
  adding or removing a skill needs a switch. Nothing is forced: an existing
  copy in the way fails activation.
- **Instructions:** fragments composed at build time and spliced by
  `piste agents apply` into the `<!-- piste-agents:begin/end -->` block of
  `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md`; the rest of each file is
  never touched. `@file` imports are inlined for Codex.
- **Antigravity (`agy`), hooks on agy and roles** have their own sections below;
  `subagents` and the other presets that list roles render them per harness.
- **Hooks** are declared in a zone's `hooks.toml` (an event, a tool matcher, a
  script in `hooks/`, the harnesses); a host gets one when a preset lists it
  under `hooks = [ … ]`. The engine has two presets of them, both opt-in:
  `guard` (a guard against destructive commands, dotenv reads and commits that
  leak a secret) and `rtk` (the rtk token-saving rewrite, its instruction, and
  the rtk binary on PATH). `piste agents sync --user` delivers them: Claude Code as a
  local plugin, Codex as trusted entries in `~/.codex/hooks.json`, agy as one
  entry, `piste-harness`, in `~/.gemini/config/hooks.json` (agy keys that file
  by hook name; every other entry is left alone, and nothing needs trusting).
  After selecting `rtk`, run `rtk init -g` once: Claude's rtk instruction imports
  `~/.claude/RTK.md`, which only that command creates. agy has its own section
  below, *Hooks on agy*.
- **Claude profiles:** `piste.agents.claudeProfiles.<name> = "<preset>"`
  renders a `kind = "claude-profile"` preset to `~/.claude/profiles/<name>.json`
  for `claude --settings`.
- **`piste agents check`** compares the manifest
  (`~/.config/piste-agents/manifest.json`) with the disk, plus plugins,
  marketplaces, tools and pins with the zone's `agents.lock`, read-only: each
  item is `ok`, `missing`, `drift`, `undeclared`, `policy`, `tolerated` or
  `floating`. Its hints name `piste agents sync --user`: in a project, a plain
  `piste agents sync` syncs the project only. The Codex app's own plugins (its
  `openai-bundled` and `openai-primary-runtime` marketplaces: browser,
  documents, pdf and the rest) are `tolerated` in every zone, and `sync --user --prune`
  leaves them.

## Antigravity (`agy`)

`antigravity` is a third harness, off by default: a host gets it with
`piste.agents.targets = [ "claude" "codex" "antigravity" ]`. The default stays
claude + codex, so a host that doesn't list it gets nothing for it, whatever
its presets say (a preset's own `targets` is intersected with the host's).

| What | Where it lands |
|---|---|
| skills | `~/.agents/skills/<name>`, the links Codex uses (agy reads that folder) |
| instructions | the managed block of `~/.gemini/GEMINI.md`; imports are inlined at build time, since agy's import syntax (`@[label](path)`) differs |
| hooks | one owned entry, `piste-harness`, in `~/.gemini/config/hooks.json` (see *Hooks on agy*) |
| roles | `~/.gemini/config/agents/<name>/agent.md` (see *Roles*) |
| MCP servers | `agy mcp add`, for servers that name `antigravity` (see *MCP servers*) |

`piste agents sync --user` writes the hooks entry; `piste switch` the rest.
Commands (slash commands) aren't wired for agy: a preset that routes one there
fails the build instead of skipping it. A hook that doesn't list `antigravity`
in its `targets` is skipped for agy.

## Hooks on agy

agy has its own event and answer shapes, so each hook runs through
`agy-adapter`. It turns agy's camelCase event (`toolCall.name` `run_command`,
`read_file`, `edit_file`, …) into the Claude shape the shared scripts read, and
their answer back:

- a deny (or ask) is exit 0 with `{"decision":"deny","reason":…}`;
- an rtk rewrite is an `overwrite` of `CommandLine` with no decision, so agy
  keeps its own permission flow for the new command;
- no opinion is `{}`.

What differs from Claude and Codex:

- **Only `preToolUse` hooks** can target agy; naming `antigravity` on another
  event fails the build.
- **Tool names.** A hook's matcher is written with Claude's names and the
  resolver maps each to agy's (`Bash` → `run_command`, `Read` → `read_file` and
  `view_file`, `Grep` → `grep_search`, `Edit`, `Write`, `MultiEdit` likewise);
  agy's file-tool names vary between builds, so each Claude tool lists all the
  names seen. A matcher naming a Claude tool with no mapping fails the build.
- **`NotebookEdit` has no agy tool.** `guard-edit` lists it, and on agy the
  entry covers the other edit tools only (a matcher of nothing but
  `NotebookEdit` isn't rendered for agy). agy has no notebook tool to guard.
- **Only the tools in the adapter's table** reach the hook; a call to any other
  agy tool is no opinion and the hook isn't run.

Two limits to know:

- **agy fails open.** A user hook that errors, times out, exits non-zero,
  prints something agy can't parse, or whose binary is missing does not block
  the call; only a valid `deny` does (agy's organization-required hooks fail
  closed, a user's don't). So the guard on agy is an accident guard, as it is
  elsewhere, and weaker in that a broken install silently allows everything.
  `piste agents check` reports the entry as `missing` or `stale`, which is the
  only signal. The adapter itself always exits 0 and notes on stderr why it had
  no opinion.
- **The hook sees every agy session.** `piste-harness` is in the user-level
  file, so it runs for the main agent, every subagent and any custom agent. A
  role's own guard is scoped to that role instead (see *Roles*).

## Roles

Roles (agents) are written once, in a neutral format, and rendered for every
harness the host targets. A role is a file `agents/<name>.md` inside a zone's agents folder (in an
overlay, `agents/agents/<name>.md`; in the engine, `agents/agents/<name>.md` of
the checkout), and a preset lists it by name under `agents = [ … ]`. The engine's `subagents` preset has two,
`implementer` and `adversarial-reviewer`; a host gets them for each harness it
targets, which now includes Codex and, if listed, agy.

```markdown
---
name: reviewer                 # == the file name
description: Reviews a change; read-only, evidence-backed findings.
writes: false                  # false: read-only, as far as each harness allows
tier: heavy                    # max | heavy | medium | light, from tiers.toml
default-provider: codex        # claude | codex | antigravity (default claude)
paseo-only: false              # true: no native agent (default false)
guard: none                    # the only value; leaves the role guard off
claude:                        # optional per-harness keys, written as they are
  color: red
---
The prompt.
```

`name`, `description`, `writes` and `tier` are required (`writes` must be
`true` or `false`); `default-provider`, `paseo-only` and `guard` are optional.
Any other top-level key, a tier or provider not in the lists above, or a name
that differs from the file name fails the build.

The frontmatter is a YAML subset: `key: value` (plain or quoted), `[a, b]`
lists, and one level of `claude:` / `codex:` / `antigravity:` sections. Block
scalars, anchors and deeper nesting are refused. A file with neither `writes`
nor `tier` is a Claude agent from before roles: it is linked as written, for
Claude only, and a preset that reaches it for Codex or agy fails the build.

What each harness gets:

| | Claude | Codex | agy |
|---|---|---|---|
| file | `~/.claude/agents/<n>.md` | `~/.codex/agents/<n>.toml` (subagent) and `~/.codex/<n>.config.toml` (profile) | `~/.gemini/config/agents/<n>/`, one store directory linked whole: `agent.md`, plus `hooks.json` beside it for a guarded role |
| start it | `claude --agent <n>` | `codex --profile <n>` | `agy --agent <n>` |
| model | the tier's `model` and `effort` | `model` and `model_reasoning_effort` | `model` from the tier's `agent-model` |
| `writes: false` | `disallowedTools: Write, Edit, NotebookEdit` | profile: `sandbox_mode = "read-only"`; subagent: nothing (below) | `tools:` without `edit_file` and `write_file` |
| role guard | the agent's own `PreToolUse` Bash hook | none (below) | the agent's own `hooks.json`, through `agy-adapter` |

- **Tiers.** A role names a tier, never a model. The engine's
  `agents/tiers.toml` maps each tier to a Claude model alias (`max` and `heavy`
  opus, `medium` sonnet, `light` haiku); Codex and agy have no entry, so they
  inherit the session's model. Your zone replaces entries with its own
  `agents/tiers.toml` (one per zone); an entry is replaced whole, so give it
  every key you want:

  ```toml
  [heavy.codex]
  model = "gpt-6.3-astra"
  effort = "high"
  [heavy.antigravity]
  model = "gemini-4-neon-high"   # for `agy --model` and Paseo
  agent-model = "pro"            # what the agent file can say
  ```

  An entry has `model`, `effort` and (agy) `agent-model`, under a harness named
  `claude`, `codex` or `antigravity`; anything else, or a role whose tier is
  missing from the table, fails the build. **agy's two model values:** an agent
  file takes `inherit`, `pro` or `flash` only (agy 1.6.1 drops an agent with
  any other value; piste doesn't check it), so the exact model goes in `model`,
  which only `agy --model` and Paseo use.
- **Precedence.** For a rendered file, a key in the role's per-harness section
  (`claude:`, `codex:`, `antigravity:`) wins over the tier's value, which wins
  over nothing. A zone's tier entry wins over the engine's. A zone's role of an
  engine role's name replaces it, with a build warning; two roles of that name
  in the zone's sources are an error.
- **`paseo-only: true`** renders nothing native: the role exists only in the
  export. `default-provider` doesn't change what is rendered; it is the
  provider the export suggests for the role.
- **The export,** `~/.config/piste-agents/roles.json` (also
  `config.piste.agents.resolved.roles.export` in Nix), is written when the host
  selects at least one role. It has `version`, every selected role (name,
  description, writes, tier, default-provider, paseo-only, guard, body,
  source), the tier table and the warnings, for a Paseo profile generator to
  read. `guard` there is `writer`, `read-only` or `none`.
- **In a project.** `piste agents add` refuses a role for Claude and Codex (its
  tier's model and role guard need the user-scope renderer) and renders no agent
  for agy; Claude-style agents still work.

## Read-only and guard limits, per harness

A role's guard and read-only form are as strong as each harness lets them be.
None of it is a sandbox.

| | Claude | Codex | agy |
|---|---|---|---|
| read-only role, edit tools | removed (`disallowedTools`) | the profile runs in a read-only sandbox; **the subagent can't be made read-only**: Codex ignores `sandbox_mode` in agent files | removed (`tools:`) |
| role guard (writer: push, PR actions, deploys, switches; read-only: the common write forms too) | yes | **none**: Codex agent files carry no per-role hook; only the global `guard` hooks apply | yes, through the adapter; fails open |
| global `guard` hooks | Bash, Read/Grep, edit tools | Bash only (no Read/Grep tools; edits through `apply_patch` aren't covered) | Bash, Read/Grep, edit tools; fails open |
| edits to a main checkout listed in `~/.config/piste/protected-checkouts` | blocked | not covered | blocked |

- **The role guard** (`agents/hooks/role-guard.sh`, one script for Claude and
  agy) blocks, for a role that writes, push, PR actions, deploys and switches,
  and for one that doesn't, the common write forms as well: redirects to files,
  `tee`, `sed -i`, `rm`/`mv`/`cp`, git writes, applies. The shell stays open
  for tests and greps. `guard: none` leaves it off (a role that merges or
  releases).
- So on Codex a writer role has only the global guard, and a read-only
  subagent can still edit through its shell and `apply_patch`; use its profile
  (`codex --profile <name>`) when read-only matters.

## Third-party skills, plugins and marketplaces

Third-party content is declared in the engine's `agents/agents.base.toml` and
in your zone's `agents/agents.toml`, and pinned in the zone's `agents.lock` by
`piste agents update` (run inside the overlay). For example, a Claude Code
plugin from a marketplace:

```toml
[[claude.plugin]]
id    = "commit-commands@claude-plugins-official"
scope = "user"
```

- `agents.base.toml` declares no plugin: Claude Code's four starter plugins
  (`commit-commands`, `astral`, and the pyright and typescript LSPs) are
  listed in its comments, and you copy the ones you want into your zone's
  `agents.toml`. A declared plugin is installed by `piste agents sync --user`
  for every host of the zone.
- Locked skills are fetched into the store at the locked commit; unlocked ones
  are *deferred*.
- `piste agents sync --user` adds marketplaces from a local mirror at the
  locked commit (`pin = "source"` for ones Claude only loads from their own
  source), installs the plugins, Codex plugins and pinned npm tools, then runs
  `piste mcp sync`. `--prune` lists undeclared items and shadowing binaries,
  and removes them only with `--apply`. `piste setup` runs it after the first
  switch.
- `agents.base.toml` is a catalogue. A marketplace counts for a zone only when
  a `[[claude.plugin]]` (Codex: `[[codex.plugin]]`) in the zone's manifests
  names it (`x@<name>`), and a skill only when a preset selects it (for `piste
  build` and `piste agents check`, the host's presets; for `piste agents
  update`, any preset of the zone's roots, since the lock is per zone). An
  unused one is not policy-checked, locked, checked, installed or put in a
  bundle for that zone. What the zone declares in its own `agents.toml` always
  counts.
- A marketplace can come from a raw GitHub URL:
  `source = "url:https://raw.githubusercontent.com/OWNER/REPO/REF/PATH/marketplace.json"`.
  The lock records the commit `REF` resolves to and the `sha256` of the file at
  that commit (canonical JSON: Claude re-serialises it). `check` compares that
  hash with the installed copy; a different one is `floating`, like `pin =
  "source"`, and `sync` adds it from the URL and never mirrors it. Allow it in
  `[policy]` by its `url:` string. (Claude Code refuses to install a url
  marketplace's relative plugin paths, so `update` reads plugin versions from a
  mirror of the repo at the locked commit instead.)
- `enabled = false` on a `[[claude.plugin]]` declares it installed but
  disabled: `check` treats a disabled install as `ok` (and an enabled one as
  `drift`), and `sync` installs it if missing and disables it.
- A zone whose `agents.toml` has `[policy] unlisted = "deny"` refuses
  third-party sources it doesn't list.

### Updating the pins

Run `piste agents update` inside the overlay:

- **With nothing else**, it only fills in what `agents.lock` lacks.
- **`--all`** moves every text skill. A skill whose `ref` is a version tag
  goes to the newest tag with the same prefix: `v1.3.2` to `v2.0.0`,
  `skill-v4.8.0` to `skill-v4.9.0`. Majors are included, pre-releases are
  skipped. Calendar tags (a major that looks like a year, `v2026.9.24`) and
  semver tags don't move to each other. A skill with no `ref`, or with a branch, goes to its newest commit.
  One whose `ref` is a full commit stays.
- **What runs code waits for you.** Hooks, MCP servers, tools, Codex plugins,
  and Claude plugins together with their marketplace are not moved by `--all`:
  it lists the newer version of each, a link to what changed, and the command
  that moves it.
- **A Codex plugin** is listed only for a newer stable version than the locked
  one, not an older one or a pre-release. A version that isn't `X.Y` or `X.Y.Z`
  can't be compared, so it is named under `not checked`. Its link is the npm
  page, or GitHub's page for the version tags of the repo it or its marketplace
  comes from; without one, the list says `no link to what changed`.
- **`piste agents update <name>`** moves the items with that name. A
  marketplace's name, or any of its plugins', moves them all. For an npm or
  PyPI package (an MCP server run by `npx` or `uvx`, a tool, a hook's
  installer) it takes the registry's newest stable version.

A new `ref` or version is written in your `agents.toml` as well as the lock;
nothing else in the file changes. Some pins stay, and the summary says why: the
path no longer exists at the new tag, or the engine's catalog
(`agents.base.toml`) sets the pin, which then moves with a piste release.

To keep an item where it is, give it a `hold` with the reason:

```toml
[[skill]]
name   = "example"
source = "github:example/skills"
path   = "skills/example"
ref    = "v1.4.0"
hold   = "matched to the server we run"
```

No update moves it, by name or with `--all`; each one lists it with the
reason. A hold on a plugin holds its marketplace and that marketplace's other
plugins, too. `hold` goes in `agents.toml` only, never in the lock.

`--from-installed` pins plugins and marketplaces to what this machine has. It
moves them with `--all`, too, since they already run here: Codex plugins to the
installed version, whatever it is.

A skill on a branch, or with no `ref`, also stays when its path is gone at the
newest commit. So does a marketplace you move by name, with its plugins, when
its `marketplace.json` is gone there.

### In `piste pkgs update`

For an overlay with an `agents/agents.lock`, `piste pkgs update` runs
`piste agents update --all` on it after the inputs and before the build, so the
switch installs what moved. It uses the checkout's `agents.base.toml`, and lists
what moved, what needs your OK (with the command), and what is held or kept.
When a build, a switch or an upgrade follows, what needs your OK is listed
again at the end of the run. `--only agents` does that alone. Your `agents.toml` and `agents.lock` are left for you to
commit.

`--dry-run` and `piste pkgs` say what would move and write nothing. They only
look up refs and commits: no skill is prefetched, so its new `narHash` isn't
shown, and no plugin is installed to read its version.

A skill whose repo can't be read, or whose files Nix can't fetch, is left as
locked and named with the reason, the rest still move, and the command exits 1.
If its lock entry isn't for what `agents.toml` says (you changed its path, say),
lacks its `commit` or `narHash`, or isn't there, it is listed under `can't lock`:
neither file changes for it, and a build may refuse the old entry until an update
succeeds or you undo your edit. An entry that only lacks something is listed as
incomplete, and the next update that can fetch the skill fills it in.

### What the policy checks, and what it doesn't

With `[policy] unlisted = "deny"`, the build fails when a zone declares a
third-party skill, marketplace, plugin, pinned tool or installer whose source
isn't in `allow`, or a skill that isn't locked. It also checks an MCP server
that runs a package through `npx`, `pnpx`, `bunx` or `uvx`, by the package's
source.

It doesn't check:

- an MCP server with any other command (a script, a binary on `PATH`);
- an `http` MCP server: its URL is not looked at;
- what an allowed plugin or skill does once it runs, or what an agent does
  with its tools;
- anything outside agent content: packages, settings and secrets are not part
  of it.

It keeps a zone's declared content to a list you wrote. It isn't a sandbox.
On a work machine, your employer's device management (MDM) is the real
control.

### Your own items beside a team layer's

Team layers are a preview in v0.1.0 ([what a release promises](upgrading.md#what-a-release-promises)). An overlay on a team layer takes the layer's `agents/` as its zone's source,
with the layer's `[policy]`, allow list and `agents.lock`. For third-party
plugins, marketplaces, skills or MCP servers of your own, which the team
doesn't get, give your overlay an `agents/agents.toml` whose policy extends the
zone's:

```toml
# agents/agents.toml in your overlay
[policy]
extends = true                              # the zone's policy is the layer's
allow   = ["github:example/own-plugins"]    # what this file adds to its allow list

[[claude.marketplace]]
name   = "own-plugins"
source = "github:example/own-plugins"

[[claude.plugin]]
id    = "mine@own-plugins"
scope = "user"
```

and add that folder as a second source of the zone, in a module every host of
yours imports. `store` is a path relative to that module's file: `./agents`
from your overlay's root (`home.nix`), `../agents` from a module in `modules/`:

```nix
# modules/agents.nix in your overlay
piste.agents.sources.work-own = {
  zone = "work";                            # the layer's zone
  store = ../agents;
  workdir = "${config.piste.checkout}/overlays/<your overlay>/agents";
};
```

- `extends = true` adds the `allow` entries to the zone's policy and may set
  nothing else: `unlisted`, `require`, `installers` and `tolerate` stay the
  layer's, so its `unlisted = "deny"` refuses anything neither allow list
  names. Two sources of a zone that each set a policy are refused.
- `piste agents update`, run in your overlay, writes its `agents/agents.lock`
  with what your `agents.toml` declares, plus any marketplace of the shared
  catalog (`agents.base.toml`) that your plugins use and the layer's lock
  doesn't pin. Update reads the layer's lock from the installed manifest
  when that manifest is of this zone and names this folder as a source's
  workdir; elsewhere (on a host of another zone, or in another checkout) it
  keeps the catalog marketplaces your lock already has. The rest of the
  shared catalog's items stay in the layer's lock, and an item locked in
  both is an error.
- `piste build` checks your items against the zone's policy, and `piste agents
  check` and `piste agents sync --user` read both sources and both locks.
- `mkFlake`'s `agents` stays the layer's folder: the registry, the bundle and
  the zone checks are the team's.

## MCP servers (`piste mcp`)

Which MCP servers each host should have is declared per zone, in `[[mcp]]`
entries of `agents/agents.toml`:

```toml
[[mcp]]
name = "playwright"
transport = "stdio"
command = "npx"
args = ["-y", "@playwright/mcp"]
harnesses = ["claude-code", "codex"]

[[mcp]]
name = "gateway"
transport = "http"
url = "https://mcp.example.com/mcp"
bearerEnv = "GATEWAY_TOKEN"            # the token comes from this env var, never the file
harnesses = ["claude-code"]
hosts = ["jane-mac"]                   # only on these machines
```

A server may also name `antigravity` (agy). `piste mcp` then runs
`agy mcp add` / `agy mcp remove` and reads `~/.gemini/config/mcp_config.json`
to compare; a manifest that names no antigravity server never mentions agy.
agy keeps a `${VAR}` in a header or env value as written, and its docs don't
say it expands it, so check a `bearerEnv` server from agy before relying on it.

```bash
piste mcp check                # report missing, drifted and prunable servers; non-zero if any
piste mcp sync                 # add missing servers, re-add drifted ones (remove + add)
piste mcp sync --prune         # also show what would be removed: a dry run
piste mcp sync --prune --apply # ...and remove it
```

`piste mcp` drives each harness's own CLI and never writes Claude's global
config or `~/.codex/config.toml` itself. It reads them to compare definitions
(Claude's user scope; Codex through `codex mcp list --json`), and reports only
the names of drifted fields, never their values.

- Claude's global config is found the way Claude Code finds it: a legacy
  `<config home>/.config.json` wins if present (`$CLAUDE_CONFIG_DIR` or
  `~/.claude`), else `<$CLAUDE_CONFIG_DIR or ~>/.claude.json`. A leftover
  `~/.claude.json` next to a live `.config.json` is reported with its server
  names and never touched. If an add still answers "already exists", `sync`
  treats it as drift (remove + add). Codex's own built-ins (`node_repl`,
  `cua_repl`, `codex_app(s)`, `computer-use`, `mcp-search`) are foreign, like
  claude.ai connectors.
- `--prune` removes only servers the manifest owns: names in its top-level
  `retired` list, and servers it declares for another host or harness. A
  server declared nowhere is listed as *undeclared* and left alone; plugin and
  claude.ai connector servers are never touched. To retire a server, move its
  name from `[[mcp]]` to `[retired] mcp`. agy is reconciled while a server
  names `antigravity`, and also while its `mcp_config.json` still holds a
  server the manifest retires or declares, so its last one can be pruned.
- Per-harness environment goes in `[mcp.harnessEnv.<harness>]`; a leading `~/`
  in `command` or `args` expands to the home directory.
- Nix-packaged servers come from the engine's `mcp-servers-nix` input, exposed
  one by one through `overlays.ai` (today: `playwright-mcp`).

## Zone checks

An overlay proves its isolation with `piste.lib.zoneChecks`
(`lib/zone-checks.nix`). An overlay built with `piste.lib.mkFlake` gets them
for every host system, over every host's home, and `nix flake check` in the
overlay runs them. One wired by hand merges them into its `checks.<system>`:

```nix
piste.lib.zoneChecks {
  inherit pkgs;
  zone = "work";                                   # the overlay's host zone
  homes = { devbox = devboxHome.config; mac = macHome; };  # each host's home-manager config
  withSource = m: (mkDevbox [ m ]).config;         # optional: one host plus a module
  bundle = agentBundle;                            # optional: has manifest.json
  registry = agentRegistry;                        # optional: has registry.json
}
# => zone-clean               every home links something, from shared + zone sources only
#    zone-foreign-rejected    a source of another zone fails evaluation (with withSource)
#    zone-unapproved-rejected an unlisted marketplace fails evaluation, when the
#                             zone's own [policy] is unlisted = "deny" and doesn't
#                             allow lib/fixtures/unapproved's source (with withSource)
#    zone-bundle              manifest.json names only shared + zone (with bundle)
#    zone-registry            registry.json zone, roots and item ids likewise (with registry)
```

An overlay's own policy (approved third-party sources, words that must never
appear in its agent content) goes in its own checks (`mkFlake`'s `checks`).

## Searching Nix from an agent

An agent that has the NixOS MCP server ([mcp-nixos](https://github.com/utensils/mcp-nixos),
declared in `[[mcp]]` like any other) can search packages and options instead
of guessing:

```
# Search packages
mcp__nixos__nix action:search source:nixos type:packages query:<name>

# Search nix-darwin options
mcp__nixos__nix action:options source:darwin query:<topic>

# Search home-manager options/programs
mcp__nixos__nix action:options source:home-manager query:<topic>

# Get package version history
mcp__nixos__nix_versions package:<name>
```

The tool names assume the server is declared as `name = "nixos"`. For the
engine's own options, [options.md](options.md) is the reference.
