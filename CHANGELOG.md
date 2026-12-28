# Changelog

What each piste release changed, newest first. `piste update` shows you the
notes between your release and the newest one. What a release promises to keep
working, and what it doesn't, is in
[docs/upgrading.md](docs/upgrading.md#what-a-release-promises).

Every pull request that changes what a person sees adds one line under
`## Unreleased`. A breaking change also adds a line under `### Upgrading`,
saying what an overlay must change. Breaking means that an overlay which built
on the last release fails to build, or that a machine changes without its
overlay asking for it. Before 1.0, a breaking change is a minor release.

Releases are cut from this file. A `flake.lock` update becomes a patch release
by itself, and a patch carries any change merged without an Upgrading note. A
minor or a major release is a pull request whose only change is
`go run ./cmd/changelog cut minor` (or `major`), run from `cli/`, and whose
branch is up to date with `main` when it merges: a cut that brings other
changes in with it isn't released.

## Unreleased

## v0.5.1 (2026-12-28)
- Inputs updated (flake.lock).

## v0.5.0 (2026-12-23)
- When `piste pkgs update`'s build fails with a release-following input or an agent pin moved, it puts them back (with any hash it re-derived), builds once more with only the plain input update (re-deriving a marked hash that needs it), and names what it rolled back. Lock changes that follow your own edits of `agents.toml` (a skill declared, removed or changed) stay. If that build works, the run switches and carries on, and exits 1; if not, nothing is switched.
- `piste pkgs update` moves your overlay's agent pins (`agents/agents.lock`) before the build, as `piste agents update --all` does, and lists what moved, what needs your OK and what is held or kept. What needs your OK is listed again at the end of the run, below the build's output. A skill whose repo can't be read, or whose files Nix can't fetch, is left as locked and the run exits 1; if its lock entry doesn't match your `agents.toml` or is incomplete, it is named as one that can't be locked. An incomplete entry is reported, and filled in when the skill can be fetched; `--only agents` runs this alone. `--dry-run` and `piste pkgs` show the plan from refs and commits alone: they prefetch no skill and install no plugin to read its version. A skill on a branch, or a marketplace on one that you move by name, now stays when its path is gone at the newest commit. Without an `agents.lock`, nothing changes.
- `piste pkgs update` moves an overlay input to its source's newest stable release when its url line is marked `# piste: follow-releases`: same tag prefix, majors included, pre-releases skipped, and never across calendar tags (`v2026.9.24`) and semver ones (`v0.23.0`). It rewrites the tag in your `flake.nix` and locks that input; one that can't move is named and stays, and the run goes on and exits 1. `--dry-run` and `piste pkgs` show the inputs that are behind. Unmarked inputs move as before (docs/customising.md, *An input that follows releases*).
- `piste agents update` finds newer tags: a skill whose `ref` is a version tag moves to the newest tag with the same prefix (`v…`, `skill-v…`), majors included and pre-releases skipped (never across calendar tags like `v2026.9.24` and semver ones), and the new `ref` is written in your `agents.toml` with the rest of the file as it was. A pin whose path is gone at the new tag stays, with the reason. `--all` now moves text skills only: newer hooks, MCP servers, tools and plugins (each with its marketplace) are listed with a link and the command that moves them, `piste agents update <name>`, which for npm and PyPI packages now also finds the newest version. A Codex plugin is listed only for a newer stable version, and `--all --from-installed` records the installed Codex plugin versions without asking. `hold = "why"` on any item in `agents.toml` keeps it where it is.
- `piste pkgs update` re-derives a fixed-output hash you mark in your overlay (`# piste: hash-for <derivation name>`): when the build fails with a mismatch for that derivation, it writes the hash nix got into the line and builds again, once for each marked hash that is stale (docs/customising.md, *A hash piste re-derives*).
- `piste.updateSteps`: a list of `{ name; run; check ? null; }` steps that `piste pkgs update` runs on this machine after the switch and the pnpm and Homebrew upgrades. A step that fails is named, the rest still run, and it exits 1; `--only steps` runs them again. `--dry-run` and `piste pkgs` show what their checks say. With none declared, nothing changes.
- The Google Antigravity CLI (`agy`) pin moves with the automatic `flake.lock` bump: `piste update-overlays` reads its per-platform manifests, and the bump runs it, so rtk, the zellij plugins, herdr and `agy` update together in the bump's patch release.
- Claude Code 2.1.355 (claude-code-nix input updated).
- The engine's `implementer` role gains three prompt additions and the `adversarial-reviewer` one, for Claude Opus 5.6 (per Anthropic's prompting guide): a short plan and progress updates, no needless check-ins (every hard rule stays), and keeping a quote or code block indented under its bullet.

## v0.4.0 (2026-12-21)
- The Google Antigravity CLI (`agy`) is a harness `piste.agents` can target, off by default (`piste.agents.targets` stays claude + codex; add `"antigravity"` to a host's to opt in). It gets the skills through `~/.agents/skills`, the composed instructions in `~/.gemini/GEMINI.md`, and the roles below; `piste mcp` adds servers that name `antigravity` through `agy mcp add`.
- The `guard` and `rtk` hooks reach agy through an adapter, as one owned `piste-harness` entry in `~/.gemini/config/hooks.json`, written by `piste agents sync --user`. agy lets a call through when a hook errors, so the guard is an accident guard there; `NotebookEdit` has no agy tool (docs/agents-and-mcp.md, *Hooks on agy*).
- Roles: an agent is written once, as `agents/<name>.md` in a zone's agents folder (`agents/agents/<name>.md` in an overlay), listed by a preset's `agents = [ … ]`, with `writes`, `tier`, optional `default-provider`, `paseo-only` and `guard`, and per-harness sections, and rendered for every harness a host targets: a Claude agent, a Codex subagent plus a profile for `codex --profile <name>`, and an agy custom agent. A role that writes carries a guard against push, PR actions, deploys and switches, and a read-only role one against write commands (Claude and agy; Codex has none). `agents/tiers.toml` maps a tier to a model per harness, and a zone's own `tiers.toml` overrides entries. A zone's role replaces an engine role of the same name, with a warning. `~/.config/piste-agents/roles.json` exports the selected roles for a Paseo profile generator. The engine's `implementer` and `adversarial-reviewer` are roles now (docs/agents-and-mcp.md, *Roles*).
- A Codex subagent file no longer carries `sandbox_mode` from a `codex:` section, since Codex ignores it there; a role's read-only form for Codex is its profile.

### Upgrading
- A host with the `subagents` preset now gets `implementer` and `adversarial-reviewer` for every harness it targets, so a host that targets Codex (the default) gains `~/.codex/agents/<name>.toml` and `~/.codex/<name>.config.toml`, and one that targets `antigravity` gets `~/.gemini/config/agents/<name>/`. For Claude they behave as before (same tools and guard; the model now comes from `agents/tiers.toml`), with the guard run through `~/.local/share/piste-agents/hooks/bin/role-guard`. Nothing to change in an overlay; the Codex files appear on the next `piste switch`.
- `piste agents add` in a project refuses a role-format agent (one with `writes` or `tier`) for Claude and Codex: roles render only at user scope, from a preset. An overlay agent in the old Claude format (no `writes` or `tier`) works as before, for Claude only.
- A project whose `.agents/agents.toml` uses `shared:agent/implementer` or `shared:agent/adversarial-reviewer` (roles now) still syncs: `piste agents sync` skips that entry with a warning and removes the `.claude/agents/<name>.md` and `.codex/agents/<name>.toml` an earlier sync wrote. Drop the `[[use]]` entry, and select the `subagents` preset on the host to get the agent at user scope.

## v0.3.0 (2026-12-20)
- Gemini CLI is replaced by its successor, the Google Antigravity CLI (`agy`, 1.6.1), in the default package set; Google is retiring Gemini CLI. The `gemini-cli-nix` input is gone.
- Inputs updated (flake.lock): codex 0.179.0, claude-code 2.1.353, home-manager, nix-darwin and the rest. nixpkgs stays where v0.2.0 had it: on the next revision fresh-editor 0.5.11 fails its own tests.

### Upgrading
- `gemini-cli` is no longer in the package set or `overlays.ai`; `antigravity-cli` (`agy`) is, in its place, so a machine that had `gemini` gets `agy` instead (run it once to sign in). To keep it off a machine, `piste.packages.exclude = [ "antigravity-cli" ]` (a `gemini-cli` there is now a no-op). An overlay that lists `gemini-cli` in `extraPackages` or `fresh` must drop it; `antigravity-cli` in `extraPackages` is now redundant.

## v0.2.0 (2026-12-17)
- komodo-cli is no longer packaged by the engine: a tool one person uses belongs in their overlay.
- Herdr app 0.1.21 and herdr-core 0.1.23 (from 0.1.7 and 0.1.14), rtk 1.4.0 (from 1.1.0).
- Inputs updated (flake.lock), including codex-cli-nix, which now builds against `zlib` after nixpkgs removed `libz`.

### Upgrading
- `komodo-cli` left the engine's packages. An overlay that lists it in `piste.packages.extraPackages` or `home.packages` must package it itself (its old recipe is `pkgs/overlays/70-komodo-cli.nix` at v0.1.2).

## v0.1.2 (2026-11-30)
- piste-guard: a `guard-edit` hook (in the `guard` preset) denies Claude's edit tools inside main checkouts listed in `~/.config/piste/protected-checkouts`; no list, no effect.
- Inputs updated (flake.lock).

## v0.1.1 (2026-11-14)
- New: [docs/for-agents.md](docs/for-agents.md), a page an AI coding agent reads to help a person set up and use piste, a copy-paste prompt for it at the top of the README, and `llms.txt` at the docs site's root.
- Every `piste switch` keeps its output in `~/.local/state/piste/switch.log` (before, only a switch inside a Linux user service did), and `piste fix`, when its rebuild passes, shows that failed switch's error lines and hands them to the AI, which no longer has to ask what you saw. The switch's output now reaches the terminal through a pipe, so nix prints plain lines instead of its progress bar.
- On a Mac with `homebrew.onActivation.cleanup` set, `piste.homebrew.trustedFormulae`, `trustedCasks` and `trustedTaps` now survive the switch: `brew bundle`'s cleanup rebuilds `~/.homebrew/trust.json` from the Brewfile alone, and the activation now puts the declared entries back after it. While the cleanup runs, only the Brewfile's own trust holds, so a third-party formula it may load (such as a tapped dependency) belongs in `homebrew.brews` by its full name.

## v0.1.0 (2026-11-13)
The first public release. piste sets up a Mac, a Linux machine or a NixOS machine from one small repo of your own, and its `piste` command keeps every machine matching it. Start with the [README](https://github.com/elocke/piste#readme); the docs are also a site, https://elocke.github.io/piste/, which redeploys with each release. piste is provided as is, with no support.

### Getting started
- `nix run github:elocke/piste/stable -- setup` on a Mac or a Linux machine (a fresh NixOS has flakes off: [Getting started on NixOS](https://github.com/elocke/piste/blob/main/docs/start-nixos.md) has the command for it). `stable` is a branch that follows the newest release. `piste setup` checks what piste needs (Nix with flakes, git, and on a Mac the Xcode command-line tools), clones piste at its newest release, creates your overlay or adds one you already have, builds this machine, says what the switch will change, and offers the first switch.
- A guide for each platform (a Mac, Linux, NixOS), recipes to make it yours (a package, a Mac app, a default dropped, the extras pack, a second machine, a secret, any setting), troubleshooting and backing out, and generated references for every command and every option.
- Releases attach no binaries: the source tag is the release.

### Your overlay and your machines
- Your own setup (your user, your machines, your packages, your secrets) lives in an overlay: a small git repo of your own, inside the piste checkout. Its `flake.nix` is one call to `piste.lib.mkFlake`, which wires every host.
- Three kinds of machine. A Mac (Apple silicon) is a nix-darwin system, with Homebrew managed by nix-homebrew. A Linux machine is a standalone home-manager configuration: your user's tools and settings, and piste leaves the system alone. A NixOS machine (`nixos = true`, experimental) is the whole system with home-manager inside it; `piste host add` carries the machine's `/etc/nixos` into the overlay.
- `piste host add` (and `piste setup` on a second machine) adds this machine to the overlay with the roles of the overlay's other hosts of its kind, so `extras` carries over: it prints `Roles from overlays/<name>'s other Linux host (<host>): dev, extras; --role sets others`. Hosts that differ give the roles they all have; with no other host of its kind, the default roles. `--role` and `--extras` choose others.
- `mkFlake` checks what it's given and stops with one line per mistake, each starting `mkFlake:`. Among them: a host key, system or role it doesn't know (a role is `base`, `dev`, `desktop`, `container` or `extras`); aliases on a host that isn't a Mac, and an alias that is a host's name or is given twice; `nixos` on a Mac, or not `true` or `false`; a NixOS host named with `@` or a dot; a key `devcontainer` or `bundle` doesn't take; a `fresh` name it can't take; and a check of the overlay's named like one of the zone checks.

### What the engine sets up
- Lean by default: zsh with a starship prompt, git with delta, vim, tmux, gh, and a package set of command-line and dev tools on every kind of machine. On a Mac, also Ghostty (the only Homebrew cask), Alacritty, zellij, fonts, Touch ID for sudo and a few macOS settings; on Linux the `desktop` role adds zellij's and Ghostty's settings, and no terminal app. A NixOS machine gets a headless base: your user, sudo, the Nix settings piste needs, key-only OpenSSH and nix-ld.
- Claude Code, Codex and Gemini CLI come from their own flakes, the same versions on every kind of machine, and move with piste releases.
- `yq` is yq-go (mikefarah's yq), the `yq` piste itself uses: it takes yq-go's expressions, not jq's.
- The extras pack is the rest, opt-in: the `extras` role adds more aliases, tmux and Ghostty settings, git's editor and ignores, and on a Mac more apps (Firefox, Chrome, VS Code, Docker Desktop, Raycast and others) and a few input settings. `piste init` asks "Start minimal or with everything?" (`--extras` in a script). One toggle drops a part: `piste.roles.extras.<part>.enable = false;`. Nothing in it throws work away or writes the screen to disk: no `git nuke` or `git discard`, no `fetch.pruneTags`, and tmux's resurrect saves the layout without the panes' text (`piste.roles.extras.tmux.resurrectExtraConfig` turns that on).

### Making it yours
- Every default can be turned off: a role's toggle (`piste.roles.<role>.<toggle>.enable = false;`) turns its program off, a package set category has its own switch, and `piste.packages.exclude` drops one package. The macOS settings and the NixOS base's are defaults your plain value wins over. [docs/customising.md](https://github.com/elocke/piste/blob/main/docs/customising.md) shows how, and its "Who wins" table gives the priorities.
- Every engine piece has a module key, `pack:core/<piece>` (shell, git, ssh, starship, herdr, editor, tmux, uv, zellij, alacritty, ghostty, vscode) or `pack:extras/<piece>` (shell, editor, tmux, ghostty, casks, macos), and the keys are promised; file paths under `modules/` aren't. To take a piece over, turn it off with `disabledModules = [ { key = "pack:core/starship"; } ];` (the attribute-set form: a bare string matches nothing) and import your own copy with its key changed to `local:core/starship`. [docs/customising.md](https://github.com/elocke/piste/blob/main/docs/customising.md#take-over-a-piece) has the recipe and what a copy must keep.
- `piste.lib.mkPackDefault` (`lib.mkOverride 950`): a team layer's (later a pack's) default, which wins over the engine's `mkDefault` and loses to your plain value.
- `fresh` in `mkFlake`: the packages you name come from your overlay's own `nixpkgs-fresh` input, newer than the engine's tested nixpkgs; everything else stays on the engine's.
- `piste.packages.pnpm`: pnpm globals the engine installs, and `piste pkgs update` upgrades. Every `mkFlake` host has the option, and so does a `lib.mkDevcontainer` image.

### Commands
- `setup`, `init`, `add` and `host add`, `build`, `check`, `dry`, `gendiff`, `switch` and `rollback`, `update`, `where`, `status`, `log` and `clean`. `piste switch` checks that a new login shell starts and runs piste, and puts the previous generation back when it can't. A file of yours in the way of a link is moved aside as `<file>.backup-<epoch>`. After a switch, one line says when a newer release is out (one check a day at most).
- On NixOS, `piste switch` evaluates the new system first and refuses a config that would lock you out: SSH off or without your key while you're connected over SSH, sudo taken from you, no boot loader, or another machine's root filesystem. `--force` skips the checks.
- `piste update` moves your checkout and every overlay's engine pin to the newest release and shows each release's notes on the way. A note under Upgrading is a change you must act on.
- `piste pkgs` shows what is out of date on this machine, grouped by who updates it (your overlay, the engine, a team layer), and changes nothing. `piste pkgs update` takes the newest engine release and your overlay's inputs, builds with the version diff, offers the switch, then upgrades your pnpm globals and Homebrew apps. Both match a Homebrew app declared by an alias or an old name (`python` for `python@3.13`).
- `piste adopt` and `piste drift` find what you installed outside Nix (Homebrew, npm and pnpm globals, cargo, pip) and show where each would go; `adopt` writes the ones you tick into your overlay.
- `piste fix` rebuilds after a failed build or switch, keeps the error, and starts Claude Code (else Codex) at the checkout with it. `PISTE_AI=none` turns that off. The checkout's skills `piste-fix` and `piste-config`, and `piste claude`, help an agent change your overlay. A committed `.claude/settings.json` stops an agent started at the checkout from switching, updating or pushing.
- Plugins: `piste foo` runs `piste-foo` from your PATH when piste has no command `foo`.

### Secrets, GitHub and leaks
- Secrets with sops and age: encrypted in your overlay, decrypted on the machine when it switches, exported to your shell. `piste secrets` makes the key and edits the files; `piste secrets updatekeys` re-encrypts them for a new machine.
- `piste github` gives this machine its own GitHub SSH key, for pushing and for signing commits, uploaded with `gh`. Commits are signed by default only when there is a key to sign with. It finds this machine's host file through the overlay's hosts (a host named differently from the hostname works).
- `piste leaks` checks the commits a push would add, or an exported tree, for your leak-marker words, private (RFC1918) addresses, your home directory and secrets (via gitleaks, which ships with piste). The `.githooks/pre-push` hook runs it and blocks the push on a hit once a clone turns it on (`git config core.hooksPath .githooks`) and has a marker list.

### Agents
- `piste.agents` deploys skills, instructions and hooks to Claude Code and Codex from the engine and from your overlay, and `piste agents` and `piste mcp` pin and reconcile third-party plugins, skills and MCP servers. The `base` preset is lean; `guard` (blocks destructive commands and commits that leak a secret) and `rtk` (the rtk token saver) are presets you choose. Content is kept apart by trust zone, and the build refuses agent content from another zone. A zone's policy can also refuse sources you haven't listed. [docs/agents-and-mcp.md](https://github.com/elocke/piste/blob/main/docs/agents-and-mcp.md) says what is and isn't checked.
- `piste agents check` accepts the Codex app's own plugins (its `openai-bundled` and `openai-primary-runtime` marketplaces: browser, computer-use, documents, pdf, spreadsheets and the rest) in every zone, and `piste agents sync --user --prune` leaves them.
- Container images built from the same modules: `piste.lib.mkDevcontainer`, with the zone's agent bundle.

### Team layers (preview)
- A team shares a flake of modules, agent content and the names of the secrets it expects, and `piste init --layer <url>` (or `piste setup <layer url>`) starts an overlay on it. A layer's scalars use `piste.lib.mkPackDefault`, so your plain value wins over the team's and the team's over the engine's defaults.
- The whole surface is a preview, outside what a release promises: `piste-layer.toml`, the `pisteLayer` flake output, `piste init --layer` and `piste setup <layer url>`. It may change in a minor release; layers are expected to become packs ([docs/design/packs.md](https://github.com/elocke/piste/blob/main/docs/design/packs.md), a design, not shipped).

### What a release promises
- The options, `mkFlake`'s arguments and host keys, the commands and flags, the `lib` functions the docs name, the piece keys and the files piste reads. [docs/upgrading.md](https://github.com/elocke/piste/blob/main/docs/upgrading.md#what-a-release-promises) lists it, and what isn't promised.
- Reserved names: option prefixes `piste.packs.*`, `piste.managed.*` and `piste.internal.*`, the flake outputs `pistePacks` and `pisteGroups`, check prefixes `pack-*`, `managed-*` and `group-*`, the commands and plugins `pack`, `eject`, `managed` and `group`, and the rest listed in [docs/upgrading.md](https://github.com/elocke/piste/blob/main/docs/upgrading.md#reserved-names). Don't use them in an overlay, a layer or a plugin.
- SECURITY.md says how to report a vulnerability privately. The licence is BSD-3-Clause.
