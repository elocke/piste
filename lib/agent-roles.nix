# Roles: the neutral agent format (agents/agents/<name>.md in the engine or an
# overlay, i.e. agents/<name>.md under a zone source's folder) and its
# renderers for Claude Code, Codex and Antigravity (agy). Pure: the resolver
# (lib/agents.nix) calls it; nothing here touches $HOME.
#
# A role file is Markdown with a small YAML frontmatter (a subset: `key: value`
# scalars, `[a, b]` lists, and one level of per-harness sections):
#
#   ---
#   name: implementer              # == the file name
#   description: ...               # when to use it
#   writes: true                   # false: best-effort read-only per harness
#   tier: medium                   # max | heavy | medium | light (tiers.toml)
#   default-provider: claude       # claude | codex | antigravity (Paseo's pick)
#   paseo-only: false              # true: no native agent anywhere
#   guard: none                    # optional: drop the role-level guard
#   claude:                        # optional per-harness keys, written as is
#     color: green
#   codex:
#     model_reasoning_effort: high
#   antigravity:
#     tools: [read_file, run_command]
#   ---
#   <prompt body>
#
# A file without `writes:` and `tier:` is a Claude-shaped agent (the format
# before roles): linked as authored, Claude only.
{ lib, splitFrontmatter }:

let
  inherit (builtins) attrNames fromJSON toJSON;

  tierNames = [ "max" "heavy" "medium" "light" ];
  providers = [ "claude" "codex" "antigravity" ];
  sections = providers;
  topKeys = [ "name" "description" "writes" "tier" "default-provider" "paseo-only" "guard" ] ++ sections;

  # --- the frontmatter subset ------------------------------------------------

  scalar =
    where: raw:
    let
      v = lib.strings.trim raw;
      list = builtins.match "\\[(.*)]" v;
    in
    if v == "true" then
      true
    else if v == "false" then
      false
    else if builtins.match "-?[0-9]+" v != null then
      lib.toInt v
    else if builtins.match "\".*\"" v != null then
      fromJSON v
    else if builtins.match "'.*'" v != null then
      lib.replaceStrings [ "''" ] [ "'" ] (lib.removePrefix "'" (lib.removeSuffix "'" v))
    else if list != null then
      let
        inner = lib.strings.trim (lib.head list);
      in
      if inner == "" then [ ] else map (scalar where) (lib.splitString "," inner)
    else if v == "" || lib.elem (builtins.substring 0 1 v) [ "|" ">" "{" "&" "*" "!" "-" ] then
      throw "piste.agents: ${where}: value '${v}' is outside the role frontmatter subset (plain or quoted scalars, [a, b] lists)"
    else
      v;

  # The frontmatter lines -> { top = { key = value; }; sections = { claude = { ... }; }; }.
  parseFrontmatter =
    where: lines:
    let
      step =
        acc: line:
        let
          top = builtins.match "([A-Za-z][A-Za-z0-9_-]*):(.*)" line;
          sub = builtins.match "  ([A-Za-z][A-Za-z0-9_-]*):(.*)" line;
        in
        if lib.strings.trim line == "" || builtins.match "[[:space:]]*#.*" line != null then
          acc
        else if top != null && lib.strings.trim (lib.elemAt top 1) == "" then
          let
            k = lib.head top;
          in
          if !(lib.elem k sections) then
            throw "piste.agents: ${where}: '${k}:' opens a section; only ${lib.concatStringsSep ", " sections} have one"
          else
            acc // { section = k; sections = acc.sections // { ${k} = { }; }; }
        else if top != null then
          acc // { section = null; top = acc.top // { ${lib.head top} = scalar "${where}: ${lib.head top}" (lib.elemAt top 1); }; }
        else if sub != null && acc.section != null then
          acc
          // {
            sections = acc.sections // {
              ${acc.section} = acc.sections.${acc.section} // { ${lib.head sub} = scalar "${where}: ${acc.section}.${lib.head sub}" (lib.elemAt sub 1); };
            };
          }
        else
          throw "piste.agents: ${where}: frontmatter line '${line}' is outside the role subset";
    in
    removeAttrs (lib.foldl' step { top = { }; sections = { }; section = null; } lines) [ "section" ];

  # --- emitters ----------------------------------------------------------------

  # YAML: plain when it is safe, JSON-quoted (valid YAML) otherwise.
  yamlScalar =
    v:
    if builtins.isBool v then
      (if v then "true" else "false")
    else if builtins.isInt v then
      toString v
    else if builtins.isList v then
      "[${lib.concatMapStringsSep ", " yamlScalar v}]"
    else if builtins.match "[A-Za-z0-9_./-]+" v != null && !(lib.elem v [ "true" "false" "null" "yes" "no" ]) then
      v
    else
      toJSON v;

  tomlValue =
    v:
    if builtins.isBool v then
      (if v then "true" else "false")
    else if builtins.isInt v then
      toString v
    else if builtins.isList v then
      "[${lib.concatMapStringsSep ", " tomlValue v}]"
    else
      toJSON v; # a JSON string is a TOML basic string

  # A multi-line body is a ''' literal string unless it holds ''' itself.
  tomlBody =
    body:
    if lib.hasInfix "\n" body && !(lib.hasInfix "'''" body) then
      "'''\n${body}\n'''"
    else
      toJSON body;

  # [ { k; v; } ] in order -> the lines of a YAML mapping (one level of nesting
  # for the hooks block, which is passed pre-rendered).
  yamlLines = kvs: map (kv: if kv ? raw then kv.raw else "${kv.k}: ${yamlScalar kv.v}") kvs;

  markdown = kvs: body: "---\n${lib.concatStringsSep "\n" (yamlLines kvs)}\n---\n\n${body}\n";

  toml = kvs: lib.concatMapStrings (kv: "${kv.k} = ${if kv ? body then tomlBody kv.v else tomlValue kv.v}\n") kvs;

  # Ordered key/values from an attrset, keys sorted, minus `drop`.
  sortedKvs = drop: a: map (k: { inherit k; v = a.${k}; }) (lib.sort (x: y: x < y) (lib.subtractLists drop (attrNames a)));

  # Override `base` (ordered kvs) with `extra` (attrs): a key in both takes
  # extra's value in base's place; the rest of extra follows, sorted.
  overlayKvs =
    base: extra:
    map (kv: if !(kv ? raw) && extra ? ${kv.k} then { inherit (kv) k; v = extra.${kv.k}; } else kv) base
    ++ sortedKvs (map (kv: kv.k) (lib.filter (kv: kv ? k) base)) extra;

  # --- the role guard ----------------------------------------------------------

  # The tools each harness's best-effort read-only / writer form allows.
  # agy: the names agy 1.6.1 uses (read_file, edit_file, write_file; checked
  # live, as a role and as the default agent). Only these: agy's docs warn an
  # unknown tool name may hang the agent, so the other builds' aliases
  # (view_file, write_to_file, ...) that agy-adapter.py and the hook matchers
  # accept are not listed here. A new agy build is checked against this list.
  claudeEditTools = "Write, Edit, NotebookEdit";
  agyReadTools = [ "read_file" "run_command" "manage_task" "search_web" ];
  agyWriteTools = [ "read_file" "edit_file" "write_file" "run_command" "manage_task" "search_web" ];

  guardScript = "role-guard.sh";
  guardBin = "role-guard";
in
rec {
  inherit tierNames providers guardScript guardBin;

  # Is this agents/agents/<name>.md a role (the neutral format)?
  isRole =
    text:
    let
      fm = splitFrontmatter text;
    in
    lib.any (l: builtins.match "(writes|tier):.*" l != null) fm.fm;

  # The tier table: tiers.toml of the shared source, then the host zone's
  # (at most one zone source has one), merged per tier and harness. Each entry
  # is { model?, effort?, agent-model? }.
  tiers =
    { sources, zone }:
    let
      read = s: lib.optional (builtins.pathExists (s.store + "/tiers.toml")) {
        inherit (s) name;
        table = builtins.fromTOML (builtins.readFile (s.store + "/tiers.toml"));
      };
      shared = lib.concatMap read (lib.filter (s: s.zone == "shared") sources);
      own = lib.concatMap read (lib.filter (s: s.zone == zone) sources);
      check =
        t:
        let
          badTier = lib.subtractLists tierNames (attrNames t.table);
          badHarness = lib.subtractLists providers (lib.concatMap attrNames (lib.attrValues t.table));
          badKey = lib.subtractLists [ "model" "effort" "agent-model" ] (
            lib.concatMap (h: lib.concatMap attrNames (lib.attrValues h)) (lib.attrValues t.table)
          );
        in
        if badTier != [ ] then
          throw "piste.agents: ${t.name}/tiers.toml: unknown tier(s) ${lib.concatStringsSep ", " badTier}; tiers are ${lib.concatStringsSep ", " tierNames}"
        else if badHarness != [ ] then
          throw "piste.agents: ${t.name}/tiers.toml: unknown harness(es) ${lib.concatStringsSep ", " (lib.unique badHarness)}; known: ${lib.concatStringsSep ", " providers}"
        else if badKey != [ ] then
          throw "piste.agents: ${t.name}/tiers.toml: unknown key(s) ${lib.concatStringsSep ", " (lib.unique badKey)}; an entry has model, effort and (agy) agent-model"
        else
          t.table;
    in
    if lib.length own > 1 then
      throw "piste.agents: more than one ${zone} source has a tiers.toml (${lib.concatMapStringsSep ", " (t: t.name) own})"
    else
      lib.foldl' (
        acc: t: lib.recursiveUpdateUntil (path: _: _: lib.length path == 2) acc (check t)
      ) { } (shared ++ own);

  # Parse and check one role file.
  parse =
    { source, name, text }:
    let
      where = "role ${source}/agents/${name}.md";
      parts = splitFrontmatter text;
      p = parseFrontmatter where parts.fm;
      t = p.top;
      unknown = lib.subtractLists topKeys (attrNames t);
      need = k: t.${k} or (throw "piste.agents: ${where}: frontmatter lacks '${k}'");
      bool = k: d: let v = t.${k} or d; in if builtins.isBool v then v else throw "piste.agents: ${where}: '${k}' must be true or false";
      writes = bool "writes" null;
      guard = t.guard or null;
      provider = t.default-provider or "claude";
    in
    if unknown != [ ] then
      throw "piste.agents: ${where}: unknown frontmatter key(s) ${lib.concatStringsSep ", " unknown}; a role has ${lib.concatStringsSep ", " topKeys}"
    else if need "name" != name then
      throw "piste.agents: ${where}: name '${t.name}' != file name '${name}'"
    else if !(lib.elem (need "tier") tierNames) then
      throw "piste.agents: ${where}: unknown tier '${toString t.tier}'; tiers are ${lib.concatStringsSep ", " tierNames}"
    else if !(lib.elem provider providers) then
      throw "piste.agents: ${where}: default-provider '${toString provider}' is not one of ${lib.concatStringsSep ", " providers}"
    else if guard != null && guard != "none" then
      throw "piste.agents: ${where}: guard '${toString guard}': the only value is none (no role-level guard)"
    else
      {
        inherit name source writes provider;
        description = need "description";
        tier = t.tier;
        default-provider = provider;
        paseo-only = bool "paseo-only" false;
        # writer (writes) or read-only (doesn't), unless `guard: none`.
        guard = if guard == "none" then "none" else if writes then "writer" else "read-only";
        sections = p.sections;
        body = lib.strings.trim parts.body;
      };

  # The files one role renders to for one harness: [ { target; content; } ].
  # `paths` is capabilities.toml's table for the harness's agents (and Codex's
  # profiles). `tierTable` is `tiers` above.
  render =
    {
      role,
      harness,
      tierTable,
      caps,
    }:
    let
      r = role;
      at = path: lib.replaceStrings [ "{name}" ] [ r.name ] path;
      tierRow =
        tierTable.${r.tier}
          or (throw "piste.agents: role '${r.name}' (${r.source}): tier '${r.tier}' is not in the tier table (tiers.toml has ${lib.concatStringsSep ", " (attrNames tierTable)})");
      tier = tierRow.${harness} or { };
      opt = k: v: lib.optional (v != null) { inherit k v; };
      section = r.sections.${harness} or { };
      guarded = r.guard != "none";
      guardCmd = "\"$HOME/.local/share/piste-agents/hooks/bin/${guardBin}\" ${r.guard} ${r.name}";
    in
    if r.paseo-only then
      [ ]
    else if harness == "claude" then
      [
        {
          target = at caps.claude.agents.path;
          content = markdown (
            overlayKvs (
              [
                { k = "name"; v = r.name; }
                { k = "description"; v = r.description; }
              ]
              ++ opt "model" (tier.model or null)
              ++ opt "effort" (tier.effort or null)
              ++ lib.optional (!r.writes) { k = "disallowedTools"; v = claudeEditTools; }
              ++ lib.optional guarded {
                raw = lib.concatStringsSep "\n" [
                  "hooks:"
                  "  PreToolUse:"
                  "    - matcher: Bash"
                  "      hooks:"
                  "        - type: command"
                  "          command: ${toJSON guardCmd}"
                  "          timeout: 10"
                ];
              }
            ) section
          ) r.body;
        }
      ]
    else if harness == "codex" then
      let
        model = opt "model" (tier.model or null) ++ opt "model_reasoning_effort" (tier.effort or null);
        instructions = { k = "developer_instructions"; v = r.body; body = true; };
      in
      [
        # The subagent Codex spawns by name. Codex ignores sandbox_mode in an
        # agent file, so read-only is not expressible here (a known gap).
        {
          target = at caps.codex.agents.path;
          content = toml (overlayKvs ([ { k = "name"; v = r.name; } { k = "description"; v = r.description; } ] ++ model) section ++ [ instructions ]);
        }
        # The profile for `codex --profile <name>` in a terminal: the role's
        # instructions, model, and a read-only sandbox when it doesn't write.
        {
          target = at caps.codex.profiles.path;
          content = toml (overlayKvs (model ++ lib.optional (!r.writes) { k = "sandbox_mode"; v = "read-only"; }) section ++ [ instructions ]);
        }
      ]
    else if harness == "antigravity" then
      let
        agentFile = at caps.antigravity.agents.path;
        hooksFile = at caps.antigravity.agents.hooks;
        # Both files go in one store directory, linked whole (dir): agy reads
        # the agent's `./hooks.json` relative to the agent file, and through
        # per-file links into the store that would depend on agy not
        # resolving the link first (agy 1.6.1 doesn't; the layout holds
        # either way).
        dir = dirOf agentFile;
      in
      [
        {
          inherit dir;
          target = agentFile;
          content = markdown (
            overlayKvs (
              [
                { k = "name"; v = r.name; }
                { k = "description"; v = r.description; }
              ]
              ++ opt "model" (tier.agent-model or null)
              ++ [ { k = "tools"; v = if r.writes then agyWriteTools else agyReadTools; } ]
              # Relative to the agent file: its own hooks.json, beside it.
              ++ lib.optional guarded { k = "hooks"; v = [ "./${baseNameOf hooksFile}" ]; }
            ) section
          ) r.body;
        }
      ]
      ++ lib.optional guarded {
        inherit dir;
        target = hooksFile;
        # agy's hooks file, keyed by hook name; the guard runs through
        # agy-adapter.py, like the global hooks. agy fails open on a hook error.
        content = toJSON {
          "piste-role-guard" = {
            enabled = true;
            PreToolUse = [
              {
                matcher = "run_command";
                hooks = [
                  {
                    type = "command";
                    command = "\"$HOME/.local/share/piste-agents/hooks/bin/agy-adapter\" ${guardCmd}";
                    timeout = 10;
                  }
                ];
              }
            ];
          };
        };
      }
    else
      throw "piste.agents: role '${r.name}': no renderer for harness '${harness}'";

  # The machine-readable export of a role (Paseo's profile generator reads it).
  export = r: {
    inherit (r) name description writes tier default-provider paseo-only guard body source;
  };
}
