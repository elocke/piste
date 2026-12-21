# Resolver tests for lib/agents.nix (golden link map,
# instruction composition, zone guard). Pure: fixture zones only.
#
#   nix eval --json --impure --expr 'import ./tests/agents.nix { lib = (import <nixpkgs> {}).lib; }'
#
# flake check `agents-resolver` diffs `golden` against
# tests/fixtures/agents/golden/*.
{ lib }:

let
  agents = import ../lib/agents.nix { inherit lib; };
  fx = ./fixtures/agents;

  src = name: zone: {
    inherit name zone;
    store = fx + "/${name}";
    workdir = "/work/${name}";
    capabilities = name == "shared";
  };
  shared = src "shared" "shared";
  personal = src "personal" "personal";
  work = src "work" "work";
  workbad = src "workbad" "work";
  workinst = src "workinst" "work";
  workmcp = src "workmcp" "work";
  workuse = src "workuse" "work";
  workown = src "workown" "work";
  workownbare = src "workownbare" "work";
  workownloose = src "workownloose" "work";
  marketsOf = sources: lib.mapAttrs (_: map (m: m.name)) (agents.usedMarketplaces (agents.manifestDecls sources));
  workHost = extra: presets: agents.resolve {
    sources = [ shared ] ++ extra;
    inherit presets;
    targets = [ "claude" "codex" ];
    zone = "work";
  };
  collide = src "collide" "personal";
  badhook = src "badhook" "shared";

  hookHost = presets: targets: agents.resolve {
    sources = [ shared ];
    inherit presets targets;
    zone = "personal";
  };
  stale = src "stale" "personal";
  orphan = src "orphan" "personal";

  personalHost = agents.resolve {
    sources = [ shared personal ];
    presets = [ "base" "personal" ];
    targets = [ "claude" "codex" ];
    zone = "personal";
  };

  # The same zones for a host that also targets Antigravity (agy).
  agyHost = agents.resolve {
    sources = [ shared personal ];
    presets = [ "base" "personal" ];
    targets = [ "claude" "codex" "antigravity" ];
    zone = "personal";
  };

  # Roles: a host that targets all three harnesses, with the shared fixture
  # roles and the personal zone's replacement builder and tiers.toml.
  rolesHost = targets: agents.resolve {
    sources = [ shared personal ];
    presets = [ "roles" ];
    inherit targets;
    zone = "personal";
  };
  allRoles = rolesHost [ "claude" "codex" "antigravity" ];
  badtier = src "badtier" "personal";
  legacy = src "legacy" "personal";
  targetsOf = r: map (f: f.target) r.roles.files;

  # Does evaluating `x` fully throw? (tryEval catches `throw`.)
  throws = x: !(builtins.tryEval (builtins.deepSeq x x)).success;

  # A role whose tier no table defines (fixtures/agents/badtier).
  unknownTier = builtins.deepSeq (agents.resolve {
    sources = [ shared badtier ];
    presets = [ "badtier" ];
    targets = [ "claude" ];
    zone = "personal";
  }).roles.files null;
in
{
  # Values that must throw, for a check that reads the message (tryEval
  # can't): agents-resolver evaluates each with nix-instantiate and greps
  # its stderr.
  probes = { inherit unknownTier; };

  golden = {
    linkmap = {
      inherit (personalHost) links deferred;
      instructions = map (i: { inherit (i) harness target fragments; }) personalHost.instructions;
    };
    profile = agents.resolveProfile {
      sources = [ shared personal ];
      preset = "lean";
    };
    blocks = lib.listToAttrs (map (i: lib.nameValuePair i.harness i.block) personalHost.instructions);
    # What a host targeting Antigravity gets, beside Claude and Codex.
    agyLinkmap = {
      inherit (agyHost) links deferred;
      instructions = map (i: { inherit (i) harness target fragments; }) agyHost.instructions;
    };
    agyBlock = (lib.head (lib.filter (i: i.harness == "antigravity") agyHost.instructions)).block;
    # Every file the roles render, at its $HOME-relative path, and the export.
    roles = {
      files = map (f: { inherit (f) target content; }) allRoles.roles.files;
      export = allRoles.roles.export;
    };
  };

  # Each must be true.
  negatives = {
    # A work host that lists a personal source fails evaluation.
    workHostRejectsPersonal = throws (agents.resolve {
      sources = [ shared personal ];
      presets = [ "base" ];
      targets = [ "claude" ];
      zone = "work";
    });
    # And a work host with shared + work resolves, with nothing personal,
    # under the work zone's deny-unlisted policy.
    workHostClean =
      let
        r = workHost [ work ] [ "work" ];
      in
      lib.all (l: l.repo != "personal") r.links
      && lib.any (l: l.name == "gamma") r.links
      && lib.any (l: l.name == "alpha" && l.repo == "shared") r.links;
    # Work policy: each of these fails `piste build`.
    # A third-party skill from a source the policy does not allow (and unlocked).
    workPolicyRejectsSkill = throws (workHost [ work ] [ "base" "work" ]);
    # A marketplace the work zone declares itself, which its policy does not
    # allow (checked whether or not a plugin uses it).
    workPolicyRejectsMarketplace = throws (workHost [ workbad ] [ "workbad" ]);
    # The shared catalog's marketplaces no plugin of the zone uses ("catalog",
    # "codexcat", sources outside the work allow-list) are not the zone's:
    # the work host resolves, and they are not among its marketplaces.
    workIgnoresUnusedCatalogMarketplace =
      !(throws { inherit (workHost [ work ] [ "work" ]) links deferred instructions; })
      && marketsOf [ shared work ] == { claude = [ ]; codex = [ ]; };
    # A zone-declared marketplace counts even with no plugin using it.
    zoneMarketplaceUsed = marketsOf [ shared workbad ] == { claude = [ "sneaky" ]; codex = [ ]; };
    # Once a zone plugin names a catalog marketplace it is the zone's, and the
    # deny policy refuses its unlisted source.
    workPolicyRejectsUsedCatalogMarketplace =
      marketsOf [ shared workuse ] == { claude = [ "catalog" ]; codex = [ ]; }
      && throws (workHost [ workuse ] [ "workuse" ]);
    # An overlay's own root beside the zone's (a team layer's), with
    # [policy] extends = true: its allow entries join the zone's policy,
    # which is otherwise the layer's, and its own marketplace resolves.
    ownRootAdds =
      !(throws { inherit (workHost [ work workown ] [ "work" ]) links deferred instructions; })
      && agents.zonePolicy [ shared work workown ] "work" == {
        allow = [ "claude:market" "github:example/own" ];
        unlisted = "deny";
      };
    # The zone's deny holds for it: without its allow entry, refused.
    ownRootUnderZonePolicy = throws (workHost [ work workownbare ] [ "work" ]);
    # It can't loosen the zone's policy (unlisted and the rest are the
    # layer's), and a second root with a policy of its own is refused.
    ownRootCantSetPolicy = throws (workHost [ work workownloose ] [ "work" ]);
    twoPolicyRoots = throws (workHost [ work workbad ] [ "work" ]);
    # Any installer, even from an allowed source.
    workPolicyRejectsInstaller = throws (workHost [ workinst ] [ "workinst" ]);
    # An npx MCP server without an exact version.
    workPolicyRejectsLooseMcp = throws (workHost [ workmcp ] [ "workmcp" ]);
    # The personal zone's warn policy lets the same shared declarations through.
    personalPolicyWarns = !(throws { inherit (personalHost) links deferred instructions; });
    # The same skill name in two zones is an eval error.
    skillCollision = throws (agents.resolve {
      sources = [ shared collide ];
      presets = [ "collide" ];
      targets = [ "claude" ];
      zone = "personal";
    });
    # A preset naming an unknown skill is an error, not a silent drop.
    unknownSkill = throws (agents.resolve {
      sources = [ shared personal ];
      presets = [ "typo" ];
      targets = [ "claude" ];
      zone = "personal";
    });
    # A hermes-only preset on a workstation reaches no harness: error.
    hermesPresetOnWorkstation = throws (agents.resolve {
      sources = [ shared personal ];
      presets = [ "hermes-x" ];
      targets = [ "claude" "codex" ];
      zone = "personal";
    });
    # Hooks: a preset's hook reaches the harnesses both it and the
    # hook target; the command is the stable per-user bin path; `replaces` rides along.
    hooksResolve =
      let
        h = (hookHost [ "hooks-claude" ] [ "claude" "codex" ]).hooks;
        e = lib.head h.entries;
      in
      lib.length h.entries == 1
      && e.name == "guard"
      && e.harnesses == [ "claude" ]
      && e.eventName == "PreToolUse"
      && e.timeout == 10
      && e.command == "\"$HOME/.local/share/piste-agents/hooks/bin/guard\""
      && h.replaces.claude_plugins == [ "old@market" ];
    # No preset lists hooks: nothing rendered, nothing replaced.
    hooksNone =
      let
        h = (hookHost [ "base" ] [ "claude" "codex" ]).hooks;
      in
      h.entries == [ ] && h.replaces.claude_plugins == [ ];
    # A hook routed to a harness whose capabilities lack hooks is an error.
    hookWithoutCapability = throws (hookHost [ "hooks-both" ] [ "claude" "codex" ]).hooks;
    # ...but fine on a claude-only host.
    hookClaudeOnlyHost = (lib.head (hookHost [ "hooks-both" ] [ "claude" ]).hooks.entries).harnesses == [ "claude" ];
    # A preset naming an undeclared hook is an error.
    unknownHook = throws (hookHost [ "hooks-typo" ] [ "claude" ]).hooks;
    # An unknown event name is an error.
    unknownHookEvent = throws (agents.resolve {
      sources = [ shared badhook ];
      presets = [ "badhook" ];
      targets = [ "claude" ];
      zone = "personal";
    }).hooks;
    # A lock entry that no longer matches its declaration fails the switch.
    staleLock = throws (agents.resolve {
      sources = [ shared stale ];
      presets = [ "base" ];
      targets = [ "claude" ];
      zone = "personal";
    });
    # A lock entry nobody declares fails too.
    orphanLock = throws (agents.resolve {
      sources = [ shared orphan ];
      presets = [ "base" ];
      targets = [ "claude" ];
      zone = "personal";
    });
    # A profile preset is not a host preset.
    profileAsHostPreset = throws (agents.resolve {
      sources = [ shared personal ];
      presets = [ "lean" ];
      targets = [ "claude" ];
      zone = "personal";
    });
    # A profile may only enable declared plugins.
    profileUndeclaredPlugin = throws (agents.resolveProfile {
      sources = [ shared personal ];
      preset = "badprofile";
    });
    # A target that is not a known harness is an error naming it.
    unknownTarget = throws (hookHost [ "base" ] [ "claude" "nope" ]);
    knownHarnessesListed = agents.knownHarnesses == [ "claude" "codex" "antigravity" ];
    # A host that does not target Antigravity gets nothing for it: no link,
    # no instruction file, whatever the presets and fragments list.
    noAgyWithoutTarget =
      lib.all (l: l.harness != "antigravity") personalHost.links
      && lib.all (i: i.harness != "antigravity") personalHost.instructions
      && lib.all (l: l.harness != "antigravity") (workHost [ work ] [ "work" ]).links;
    # A hook that names only claude and codex does not reach an agy host.
    hooksSkipAgy =
      (lib.head (hookHost [ "hooks-both" ] [ "claude" "antigravity" ]).hooks.entries).harnesses
      == [ "claude" ];
    # A hook that targets agy reaches it: the Claude matcher becomes agy's tool
    # names (NotebookEdit has none), the command runs the adapter around the
    # same stable bin path, and the target is agy's hooks file.
    hooksAgy =
      let
        h = (hookHost [ "hooks-agyguard" ] [ "claude" "antigravity" ]).hooks;
        e = lib.head h.entries;
      in
      e.harnesses == [ "claude" "antigravity" ]
      && e.agyMatcher == "run_command|read_file|view_file|grep_search"
      && e.agyCommand == "\"$HOME/.local/share/piste-agents/hooks/bin/agy-adapter\" \"$HOME/.local/share/piste-agents/hooks/bin/guard\""
      && e.timeout == 20
      && h.antigravityTarget == ".gemini/config/hooks.json"
      && h.agyAdapterBin == "agy-adapter";
    # A matcher with no agy tool leaves nothing to render for agy.
    hooksAgyNoTool =
      (lib.head (hookHost [ "hooks-agynotebook" ] [ "antigravity" ]).hooks.entries).agyMatcher == null;
    # agy-adapter handles preToolUse only, and an unmapped tool is named.
    hooksAgyStop = throws (hookHost [ "hooks-agystop" ] [ "antigravity" ]).hooks;
    hooksAgyBadMatcher = throws (hookHost [ "hooks-agybadmatcher" ] [ "antigravity" ]).hooks.entries;
    # Roles. A host without agy gets no agy file; one with Claude only, only
    # Claude's.
    rolesNoAgyWithoutTarget =
      lib.all (f: f.harness != "antigravity") (rolesHost [ "claude" "codex" ]).roles.files
      && lib.all (f: f.harness == "claude") (rolesHost [ "claude" ]).roles.files
      && (rolesHost [ "claude" "codex" ]).roles.files != [ ];
    # A paseo-only role renders nothing native, and is in the export.
    rolesPaseoOnly =
      lib.all (f: f.name != "coord") allRoles.roles.files
      && lib.any (r: r.name == "coord" && r.paseo-only) allRoles.roles.export.roles;
    # The overlay's role of an engine role's name wins, with a warning.
    rolesOverlayWins =
      lib.any (f: f.name == "builder" && lib.hasInfix "You build exactly one task." f.content) allRoles.roles.files
      && !(lib.any (f: lib.hasInfix "Engine builder body." f.content) allRoles.roles.files)
      && allRoles.roles.warnings == [ "piste.agents: role 'builder' from personal replaces the one in shared" ];
    # Two zone sources with the same role: no winner, an error.
    rolesTwoOverlays = throws (agents.resolve {
      sources = [ shared personal (src "personal" "personal" // { name = "personal2"; }) ];
      presets = [ "roles" ];
      targets = [ "claude" ];
      zone = "personal";
    }).roles.files;
    # A tier that is not in the table fails, naming it.
    # (agents-resolver also checks that the error names the tier: probes.)
    rolesUnknownTier = !(builtins.tryEval unknownTier).success;
    # A Claude-shaped agent (no writes/tier) still links as authored, Claude
    # only; routing it to Codex is an error.
    legacyAgentLinks =
      let
        r = agents.resolve { sources = [ shared legacy ]; presets = [ "legacy" ]; targets = [ "claude" ]; zone = "personal"; };
      in
      r.links == [ { harness = "claude"; kind = "agents"; name = "old"; rel = "agents/old.md"; repo = "legacy"; target = ".claude/agents/old.md"; } ]
      && r.roles.files == [ ];
    # The engine's own roles render for all three harnesses through the real
    # capabilities.toml and tiers.toml (no zone table): Claude keeps sonnet for
    # the implementer and opus + high effort for the adversarial reviewer.
    engineRoles =
      let
        engine = { name = "piste-agents"; zone = "shared"; store = ../agents; workdir = "/x"; capabilities = true; };
        r = agents.resolve { sources = [ engine ]; presets = [ "subagents" ]; targets = [ "claude" "codex" "antigravity" ]; zone = "personal"; };
        file = t: (lib.findFirst (f: f.target == t) (throw "no ${t}") r.roles.files).content;
        impl = file ".claude/agents/implementer.md";
        adv = file ".claude/agents/adversarial-reviewer.md";
      in
      lib.hasInfix "\nmodel: sonnet\n" impl
      && lib.hasInfix "role-guard\\\" writer implementer" impl
      && !(lib.hasInfix "disallowedTools" impl)
      && lib.hasInfix "\nmodel: opus\n" adv
      && lib.hasInfix "\neffort: high\n" adv
      && lib.hasInfix "disallowedTools: \"Write, Edit, NotebookEdit\"" adv
      && lib.hasInfix "role-guard\\\" read-only adversarial-reviewer" adv
      && lib.hasInfix "sandbox_mode = \"read-only\"" (file ".codex/adversarial-reviewer.config.toml")
      && lib.hasInfix "hooks: [./hooks.json]" (file ".gemini/config/agents/implementer/agent.md")
      && r.roles.warnings == [ ];
    # Missing preset.
    unknownPreset = throws (agents.resolve {
      sources = [ shared ];
      presets = [ "nope" ];
      targets = [ "claude" ];
      zone = "personal";
    });
  };
}
