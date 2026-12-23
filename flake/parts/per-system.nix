{ self, lib, inputs, ... }: {
  systems = [ "aarch64-darwin" "x86_64-linux" "aarch64-linux" ];

  perSystem = { pkgs, system, ... }:
  let
    # Zone-less base image: the container role and nothing else. The zones
    # build their own with piste.lib.mkDevcontainer; this one exists so
    # the shared layer can be built and smoke-tested on its own.
    devcontainer = self.lib.mkDevcontainer {
      inherit system;
      name = "piste-devcontainer";
    };
    # The Go piste and its runtime PATH (cli/default.nix).
    piste = import ../../cli { inherit pkgs; };
    # A home with the agents module and `modules` on top, for the module's
    # eval checks; `throws` forces a value and reports whether it failed.
    agentHome = modules: inputs.home-manager.lib.homeManagerConfiguration {
      inherit pkgs;
      modules = [
        self.homeManagerModules.agents
        {
          home.username = "t";
          home.homeDirectory = if pkgs.stdenv.hostPlatform.isDarwin then "/Users/t" else "/home/t";
          home.stateVersion = "24.05";
        }
      ] ++ modules;
    };
    throws = x: !(builtins.tryEval (builtins.deepSeq x x)).success;
    # A committed starter instance (tests/fixtures/template/*) as an overlay
    # of this engine.
    instance = dir: (import (dir + "/flake.nix")).outputs {
      self = { outPath = dir; };
      piste = self;
    };
    # docs/options.md: every option the engine declares, from a
    # home with every home module plus sops-nix and from the darwin starter
    # (Homebrew), in one list, declarations as links into the repo.
    # Built on x86_64-linux only, so one page fits every machine.
    docsOptions =
      let
        root = toString self.outPath + "/";
        home = inputs.home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = lib.attrValues self.homeManagerModules ++ [
            inputs.sops-nix.homeManagerModules.sops
            { home = { username = "jane"; homeDirectory = "/home/jane"; stateVersion = "24.05"; }; }
          ];
        };
        # With the extras role's Mac side, which no starter lists.
        darwin = ((instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac.extendModules {
          modules = [ self.darwinModules.extras ];
        });
        options = lib.recursiveUpdateUntil (_: l: r: lib.isOption l || lib.isOption r) darwin.options home.options;
        ours = opt: opt.declarations != [ ]
          && lib.all (d: lib.hasPrefix root (toString d)) opt.declarations
          && !(lib.hasPrefix "home-manager.users." opt.name);
        doc = pkgs.nixosOptionsDoc {
          inherit options;
          transformOptions = opt: opt // {
            visible = opt.visible && ours opt;
            declarations = map (d:
              let rel = lib.removePrefix root (toString d);
              in { name = rel; url = "../${rel}"; }) opt.declarations;
          };
        };
        header = pkgs.writeText "options-header.md" ''
          # Options reference

          - Which `piste.*` settings can my overlay set, and what does each default to?
          - Which engine file declares an option, so I can read what it does?

          Generated from the engine's modules by `nix build .#docs-options` (on
          x86_64-linux); don't edit it by hand. A change to an option fails
          `checks.docs-options` until the page is rebuilt: `nix build .#docs-options
          && install -m 644 result docs/options.md`. Set these in your overlay's host
          files; [customising.md](customising.md) shows where. Any home-manager,
          nix-darwin or NixOS option works there too.

        '';
      in
      pkgs.runCommand "options.md" { nativeBuildInputs = [ pkgs.python3 ]; } ''
        # One alphabetical list, an `enable` first under its parent (the
        # renderer's own order also floats every name starting "package").
        python3 - ${doc.optionsCommonMark} > body.md <<'EOF'
        import re, sys
        blocks = re.split(r"(?m)^(?=## \S+$)", open(sys.argv[1]).read())
        blocks = [b.rstrip("\n") + "\n" for b in blocks if b.strip()]
        name = lambda b: re.sub(r"\\(.)", r"\1", b.split("\n", 1)[0][3:])
        key = lambda b: [(c != "enable", c) for c in name(b).split(".")]
        print("\n\n".join(sorted(blocks, key=key)), end="")
        EOF
        cat ${header} body.md > $out
        # A default that prints a store path or a package changes with every
        # lock bump, and the bump PR's check would fail on it.
        if grep -n -e /nix/store/ -e '«derivation' -e '<derivation' $out >&2; then
          echo "docs-options: an option's default prints a store path or a package: give it a defaultText" >&2
          exit 1
        fi
        # Both evaluations reached the page: a home-only role, the darwin-only
        # Homebrew options, and none of the starter's own homes. The wiring
        # options (internal) are not on it.
        for h in '## piste\.agents\.enable' '## piste\.roles\.desktop\.ghostty\.enable' \
                 '## piste\.homebrew\.extraTaps'; do
          grep -qxF "$h" $out || { echo "docs-options: no '$h' on the page" >&2; exit 1; }
        done
        if grep -qF 'home-manager\.users' $out; then
          echo "docs-options: the page lists the darwin starter's home-manager.users.* options" >&2
          exit 1
        fi
        # One alphabetical list.
        line() { grep -nxF "$1" $out | cut -d: -f1; }
        if [ "$(line '## piste\.agents\.enable')" -gt "$(line '## piste\.packages\.brews\.enable')" ]; then
          echo "docs-options: the options aren't in alphabetical order" >&2
          exit 1
        fi
      '';
    # The docs site: README, CHANGELOG and docs/*.md staged flat (site/stage.pl
    # rewrites links that leave the book to GitHub at `ref`), built with
    # mdBook, then every internal link checked offline. Built on x86_64-linux
    # only, as docs-options is.
    docsSite = ref: pkgs.runCommand "piste-docs-site"
      {
        nativeBuildInputs = [ pkgs.mdbook pkgs.perl pkgs.lychee ];
        # lychee builds its HTTP client (and so loads roots) even offline.
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      }
      ''
        cp -r ${../../site} site && chmod -R u+w site
        mkdir build && cd build
        perl ../site/stage.pl ${self} src ${lib.escapeShellArg ref}
        cp ../site/SUMMARY.md src/SUMMARY.md
        cp ../site/book.toml book.toml
        # llms.txt (llmstxt.org) goes at the site root: mdBook copies a
        # non-.md file of src/ to the output as it is.
        cp ../site/llms.txt src/llms.txt
        mdbook build --dest-dir "$out"
        if ! cmp ../site/llms.txt "$out/llms.txt"; then
          echo "docs-site: llms.txt isn't at the site root, unchanged" >&2
          exit 1
        fi
        # Offline: external links are not fetched; a dead page link, image or
        # anchor fails the build. 404.html is skipped: it links with the
        # site-url base ("/piste/"), which only resolves once served.
        lychee --offline --no-progress --include-fragments --root-dir "$out" \
          --exclude-path "$out/404.html" "$out"
        if find "$out" | grep -e superpowers -e plans/; then
          echo "docs-site: a private path reached the built site" >&2
          exit 1
        fi
      '';
    # An attribute name on x86_64-linux, else null (no attribute). A name, not
    # a value: checks is a lazyAttrsOf, where mkIf false still leaves the
    # attribute, and optionalAttrs on system would stop flake-parts telling
    # that there's no formatter.
    onLinux = name: if system == "x86_64-linux" then name else null;
    # A host of zone z with only the shared zone: nothing but the option
    # type can refuse z (a zone source of its own would be refused by the
    # resolver guard first).
    bareHome = z: agentHome [ { piste.agents = { enable = true; zone = z; }; } ];
    # An `agent`-zone host over the fixture zone tests/fixtures/agents/agent.
    agentZone = {
      piste.agents = {
        enable = true;
        zone = "agent";
        presets = [ "base" "agent" ];
        sources.agent = {
          zone = "agent";
          store = ../../tests/fixtures/agents/agent;
          workdir = "/nonexistent";
        };
      };
    };
    # The static piste for machines without Nix:
    # piste-{linux,darwin}-{amd64,arm64} + SHA256SUMS, cross-compiled from the
    # same source and vendored modules as piste (CGO off: no runtime deps).
    # .github/workflows/piste-release.yml attaches it to a piste release.
    piste-release = pkgs.stdenvNoCC.mkDerivation {
      pname = "piste-release";
      inherit (piste.piste-go) version src;
      nativeBuildInputs = [ pkgs.go ];
      buildPhase = ''
        runHook preBuild
        export HOME=$TMPDIR GOCACHE=$TMPDIR/go-cache GOFLAGS="-mod=vendor -trimpath" CGO_ENABLED=0
        cp -r --no-preserve=mode ${piste.piste-go.goModules} vendor
        for t in linux/amd64 linux/arm64 darwin/amd64 darwin/arm64; do
          GOOS=''${t%/*} GOARCH=''${t#*/} go build \
            -ldflags "-s -w -X github.com/elocke/piste/cli/internal/cli.Version=${piste.piste-go.version}" \
            -o piste-''${t%/*}-''${t#*/} ./cmd/piste
        done
        sha256sum piste-* > SHA256SUMS
        runHook postBuild
      '';
      installPhase = ''
        mkdir -p $out
        cp piste-* SHA256SUMS $out/
      '';
      dontFixup = true; # static binaries, some for other platforms
      doInstallCheck = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
      installCheckPhase = ''
        $out/piste-linux-amd64 --version
        $out/piste-linux-amd64 agents --help >/dev/null
      '';
    };
  in {
    packages = {
      inherit piste piste-release;
    } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
      # nix-darwin's, at this engine's lock: piste runs it from the checkout on
      # a fresh Mac, before nix-darwin's first switch installs one.
      darwin-rebuild = inputs.darwin.packages.${system}.darwin-rebuild;
    } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      devcontainer = devcontainer.image;
      devcontainer-load = devcontainer.load;
    };

    apps.piste = {
      type = "app";
      program = "${piste}/bin/piste";
    };
    # `nix run github:elocke/piste/stable -- setup`.
    apps.default = self.apps.${system}.piste;

    devShells.default = with pkgs; mkShell {
      # python3 runs the fake claude / codex the Go tests use.
      nativeBuildInputs = [ bashInteractive git age age-plugin-yubikey go gopls python3 ];
      shellHook = ''
        export EDITOR=vim
      '';
    };

    # Builds the Go piste with its tests on: the unit tests and the
    # end-to-end harness (goldens in cli/e2e/testdata/golden). The piste a
    # machine builds is the same Go build with the tests off (cli/default.nix), so a
    # test that is flaky in a user's sandbox can't fail their switch.
    checks.piste = piste.piste-go-tested;
    # piste's names: it is the default app and the package, and the system's
    # openssh and a tests-off build stay as they are.
    checks.piste-names =
      let
        isPiste = lib.attrNames self.apps.${system} == [ "default" "piste" ]
          && self.apps.${system}.default.program == self.apps.${system}.piste.program;
        home = (agentHome [
          self.homeManagerModules.dev
          inputs.sops-nix.homeManagerModules.sops
          { piste.agents = { enable = true; zone = "work"; }; }
        ]).config;
        init = home.programs.zsh.initContent;
        files = lib.attrNames home.home.file;
      in
      assert lib.assertMsg (lib.hasInfix "pisteup()" init)
        "piste-names: the zsh init has no pisteup()";
      assert lib.assertMsg (lib.elem ".config/piste-agents/manifest.json" files)
        "piste-names: the manifest is not .config/piste-agents/manifest.json";
      # piste is also the default app: `nix run github:elocke/piste/stable -- setup`.
      assert lib.assertMsg isPiste
        "piste-names: apps are ${toString (lib.attrNames self.apps.${system})}, want default (= piste) and piste";
      assert lib.assertMsg (self.packages.${system} ? piste)
        "piste-names: packages lack piste";
      # A fresh Mac has no darwin-rebuild until nix-darwin's first switch:
      # piste runs this one from the checkout.
      assert lib.assertMsg (self.packages.aarch64-darwin ? darwin-rebuild)
        "piste-names: the darwin packages lack darwin-rebuild";
      # Users build without tests, checks.piste runs them.
      assert lib.assertMsg (!(piste.piste-go.doCheck or false) && piste.piste-go-tested.doCheck)
        "piste-names: piste-go must have doCheck = false and piste-go-tested doCheck = true";
      # The system's ssh is the one ~/.ssh/config was written for.
      assert lib.assertMsg (!(lib.any (d: lib.getName d == "openssh") piste.runtimeDeps))
        "piste-names: openssh is back in runtimeDeps";
      pkgs.runCommand "check-piste-names" { } "touch $out";
    # piste.lib.mkPackDefault, a pack's (and a team layer's) priority: 950,
    # between a person's plain value (100), which wins over it, and the
    # engine's mkDefault (1000), which it wins over.
    checks.pack-default =
      let
        inherit (self.lib) mkPackDefault;
        value = defs: (lib.evalModules {
          modules = [ { options.v = lib.mkOption { type = lib.types.str; }; } ] ++ map (d: { v = d; }) defs;
        }).config.v;
        # The NixOS base as the docs' "Who wins" has it (only these options
        # are evaluated): its defaults (openssh) give way to a pack's, and
        # the user's login shell, at 900, doesn't.
        nixos = (self.lib.mkFlake {
          inputs = { };
          self = { };
          user = "t";
          zone = "agent";
          hosts.box = {
            system = "x86_64-linux";
            nixos = true;
            modules = [ { services.openssh.enable = mkPackDefault false; users.users.t.shell = mkPackDefault pkgs.bash; } ];
          };
        }).nixosConfigurations.box.config;
      in
      assert lib.assertMsg ((mkPackDefault 1).priority == 950)
        "pack-default: mkPackDefault's priority is ${toString (mkPackDefault 1).priority}, not 950";
      assert lib.assertMsg (value [ (lib.mkDefault "engine") (mkPackDefault "pack") ] == "pack")
        "pack-default: a pack's value doesn't win over the engine's mkDefault";
      assert lib.assertMsg (value [ (mkPackDefault "pack") "mine" ] == "mine")
        "pack-default: a person's plain value doesn't win over a pack's";
      assert lib.assertMsg (!nixos.services.openssh.enable)
        "pack-default: on a NixOS host, a pack's services.openssh.enable doesn't win over the NixOS base's mkDefault";
      assert lib.assertMsg (lib.getName nixos.users.users.t.shell == "zsh")
        "pack-default: on a NixOS host, a pack's login shell wins over the base's (900): docs/customising.md's \"Who wins\" says it doesn't";
      pkgs.runCommand "check-pack-default" { } "touch $out";
    # templates.default, instantiated: the committed instances
    # (what `piste init` renders for fixed answers; cli/internal/overlay's
    # TestRenderInstances keeps them equal) evaluate as overlays against this
    # engine: the linux home, the darwin system and the instance's own checks.
    checks.template-instance =
      let
        linux = instance ../../tests/fixtures/template/linux;
        darwin = instance ../../tests/fixtures/template/darwin;
        # The linux instance with jane-mac added by piste host add.
        two = instance ../../tests/fixtures/template/two-hosts;
        twoLinux = two.homeConfigurations."jane@devbox".config;
        twoMac = two.darwinConfigurations.jane-mac.config.home-manager.users.jane;
        # A NixOS host: home-manager inside the system, the key its hostname.
        nixos = instance ../../tests/fixtures/template/nixos;
        nixosSystem = nixos.nixosConfigurations.devbox.config;
        fromHomeNix = h: h.programs.git.settings.user.email == "jane@example.com" && h.piste.agents.zone == "personal";
        drv = d: builtins.unsafeDiscardStringContext d.drvPath;
        hasPiste = lib.any (p: lib.getName p == "piste");
        optInToolNames = [ "crit" "psst" "herdr" ];
        optInTools = lib.any (p: lib.elem (lib.getName p) optInToolNames);
        linuxHome = linux.homeConfigurations."jane@devbox".config.home;
        darwinHome = darwin.darwinConfigurations.jane-mac.config.home-manager.users.jane.home;
        # What `piste drift` and `piste adopt` read of a host.
        declared = import ../../cli/internal/drift/declared.nix [ "hello" "no-such-package" ] darwin.darwinConfigurations.jane-mac;
        linuxLists = (import ../../cli/internal/drift/declared.nix [ ] linux.homeConfigurations."jane@devbox").files;
        engineCasks = darwin.darwinConfigurations.jane-mac.config.piste.packages.resolved.casks;
        ownLists = [ "piste.packages.extraPackages" "piste.packages.casks.extra" "piste.packages.brews.extra" ];
      in
      assert lib.assertMsg (builtins.pathExists (self.templates.default.path + "/flake.nix"))
        "template-instance: templates.default has no flake.nix";
      # `nix flake init -t` copies @placeholders@ as they are: say so.
      assert lib.assertMsg (self.templates.default ? welcomeText)
        "template-instance: templates.default has no welcomeText";
      # A new overlay starts at the engine's home-manager release: after a
      # home-manager bump, set the templates' stateVersion to it and re-render
      # the instances (PISTE_UPDATE_INSTANCES=1 go test ./internal/overlay/).
      assert lib.assertMsg (linuxHome.stateVersion == linuxHome.version.release && darwinHome.stateVersion == linuxHome.version.release)
        "template-instance: the templates' home.stateVersion (${linuxHome.stateVersion}, ${darwinHome.stateVersion}) isn't home-manager's release ${linuxHome.version.release}";
      # The opt-in tools (packaged in pkgs/overlays, not installed by default;
      # add them via piste.packages.extraPackages): a new overlay starts
      # without them.
      assert lib.assertMsg (!(optInTools linux.homeConfigurations."jane@devbox".config.home.packages))
        "template-instance: the linux instance installs an opt-in tool (${lib.concatStringsSep ", " optInToolNames})";
      assert lib.assertMsg (!(optInTools darwin.darwinConfigurations.jane-mac.config.environment.systemPackages
        || optInTools darwin.darwinConfigurations.jane-mac.config.home-manager.users.jane.home.packages))
        "template-instance: the darwin instance installs an opt-in tool (${lib.concatStringsSep ", " optInToolNames})";
      # piste is installed, so `piste switch` works after the first switch
      # (mkFlake installs it: on a Mac, in the system packages).
      assert lib.assertMsg (hasPiste linux.homeConfigurations."jane@devbox".config.home.packages)
        "template-instance: the linux instance doesn't install piste";
      assert lib.assertMsg (hasPiste darwin.darwinConfigurations.jane-mac.config.environment.systemPackages)
        "template-instance: the darwin instance doesn't install piste";
      # A second machine (piste host add) gets what's jane's on every machine
      # from home.nix, and its own checkout from its host file.
      assert lib.assertMsg (fromHomeNix twoLinux && fromHomeNix twoMac)
        "template-instance: a two-hosts host lacks home.nix's git email or zone";
      assert lib.assertMsg (twoLinux.piste.checkout == "/home/jane/piste"
          && twoMac.piste.checkout == "${twoMac.home.homeDirectory}/piste"
          && twoLinux.piste.checkout != twoMac.piste.checkout)
        "template-instance: the two-hosts hosts don't each set their own piste.checkout (${twoLinux.piste.checkout}, ${twoMac.piste.checkout})";
      # A NixOS host (hosts/devbox/) gets the same from home.nix, inside its
      # system, and the login key the host file sets for jane.
      assert lib.assertMsg (lib.attrNames nixos.nixosConfigurations == [ "devbox" ] && fromHomeNix nixosSystem.home-manager.users.jane)
        "template-instance: the nixos instance isn't nixosConfigurations.devbox with home.nix's git email and zone";
      assert lib.assertMsg (nixosSystem.users.users.jane.openssh.authorizedKeys.keys == [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleKeyOnlyForTests jane@example.com" ])
        "template-instance: the nixos instance's authorized keys aren't the host file's: ${builtins.toJSON nixosSystem.users.users.jane.openssh.authorizedKeys.keys}";
      # declared.nix on the darwin instance: a package here is found and a
      # missing one isn't; the engine's casks count as declared; the Mac's
      # own three lists are in its host file, where `piste adopt` writes.
      assert lib.assertMsg (lib.attrNames declared.pkgs == [ "hello" ])
        "template-instance: declared.nix found ${builtins.toJSON (lib.attrNames declared.pkgs)} of hello and no-such-package";
      assert lib.assertMsg (engineCasks != [ ] && lib.all (c: lib.elem c declared.casks) engineCasks)
        "template-instance: declared.nix's casks lack the engine's";
      assert lib.assertMsg (lib.all (o: (declared.files.${o} or [ ]) != [ ] && lib.all (lib.hasSuffix "/hosts/jane-mac.nix") declared.files.${o}) ownLists)
        "template-instance: the darwin instance's own lists aren't in hosts/jane-mac.nix: ${builtins.toJSON (lib.getAttrs ownLists declared.files)}";
      # The Linux host file keeps a home.packages list of its own, which
      # `piste adopt` finds first (hosts/ first): with only a shared module's
      # (home.nix, which every machine imports), one machine's finds would go
      # into every machine's config.
      assert lib.assertMsg (lib.any (lib.hasSuffix "/hosts/devbox.nix") (linuxLists."home.packages" or [ ]))
        "template-instance: the linux instance's hosts/devbox.nix has no home.packages list for piste adopt: ${builtins.toJSON (linuxLists."home.packages" or [ ])}";
      pkgs.runCommand "check-template-instance" {
        linux = drv linux.homeConfigurations."jane@devbox".activationPackage;
        darwin = drv darwin.darwinConfigurations.jane-mac.system;
        twoLinux = drv two.homeConfigurations."jane@devbox".activationPackage;
        twoMac = drv two.darwinConfigurations.jane-mac.system;
        nixosToplevel = drv nixosSystem.system.build.toplevel;
        nixosChecks = toString (map drv (lib.attrValues nixos.checks.${system}));
        checks = toString (map drv (lib.attrValues linux.checks.${system}));
        darwinChecks = toString (map drv (lib.attrValues darwin.checks.aarch64-darwin));
      } "touch $out";
    # The template's NixOS host booted in a QEMU VM: jane's login shell is
    # zsh, her home-manager service ran and left a home file, sshd refuses
    # passwords, nix-ld is on and piste is on her PATH. The node is the
    # instance's own nixosConfigurations.devbox, rebuilt from the module list
    # and special args mkFlake gave nixosSystem (eval-config keeps both for
    # "constructing a similar configuration"); the test framework adds
    # qemu-vm.nix, which owns the disks and the boot, over the host's
    # machine/configuration.nix. It wants KVM (without it QEMU falls back to
    # emulation, a minute or more to boot). CI doesn't run it: it evaluates
    # it (nix flake check --no-build) and builds the host's toplevel (its
    # "template (x86_64-linux NixOS)" step). Run it on a Linux machine:
    # nix build -L .#checks.x86_64-linux.nixos-vm.
    checks.${onLinux "nixos-vm"} =
      let
        devbox = (instance ../../tests/fixtures/template/nixos).nixosConfigurations.devbox;
      in
      pkgs.testers.runNixOSTest {
        name = "nixos-vm";
        # The host's own nixpkgs.* settings (overlays.shared first,
        # allowUnfree), not the test's read-only pkgs.
        node.pkgs = lib.mkForce null;
        node.specialArgs = removeAttrs devbox._module.specialArgs [ "modulesPath" ];
        # Named after the host: the test's networking.hostName default and
        # mkFlake's agree (a node called machine would need hostName forced).
        nodes.devbox.imports = devbox._module.args.modules;
        testScript = ''
          devbox.wait_for_unit("multi-user.target")
          shell = devbox.succeed("getent passwd jane | cut -d: -f7").strip()
          assert shell.endswith("/zsh"), f"jane's login shell is {shell}, not zsh"
          devbox.wait_for_unit("home-manager-jane.service")
          devbox.succeed("test -L /home/jane/.config/git/config")
          # -i: OpenSSH 10 prints the keyword as PasswordAuthentication.
          devbox.succeed("sshd -T | grep -qix 'passwordauthentication no'")
          devbox.succeed("test -e /run/current-system/sw/share/nix-ld")
          piste = devbox.succeed("su - jane -c 'command -v piste'").strip()
          assert piste.startswith(("/etc/profiles/per-user/jane/bin/", "/run/current-system/sw/bin/")), f"piste resolves to {piste}"
          print(f"piste resolves to {piste}")
        '';
      };
    # The Linux starter gets the engine's package set from mkFlake, as a Mac
    # gets it from its platform module, so the tools the shell's settings
    # call (zoxide, fzf, atuin, git's delta) come with it; the shell runs
    # each tool's init only when the tool is there. The engine's nixpkgs
    # overlays apply once, however many times a host lists them.
    checks.linux-starter-tools =
      let
        home = (instance ../../tests/fixtures/template/linux).homeConfigurations."jane@devbox".config;
        names = map lib.getName home.home.packages;
        tools = [ "zoxide" "fzf" "atuin" "delta" ];
        init = home.programs.zsh.initContent;
        guarded = tool: lib.hasInfix "if command -v ${tool} >/dev/null 2>&1; then" init;
        unguarded = lib.filter (t: !guarded t) [ "zoxide" "fzf" "atuin" ];
        # cd stays the builtin (the extras role aliases it to z; engine-defaults
        # and extras-role check that), and zoxide's own z and zi come from
        # its init, inside the guard.
        cut = re: str: builtins.split (lib.escapeRegex re) str;
        afterGuard = cut "if command -v zoxide >/dev/null 2>&1; then" init;
        zoxideBlock = if lib.length afterGuard < 3 then "" else lib.head (cut "\nfi" (lib.elemAt afterGuard 2));
        cdAlias = lib.hasInfix ''eval "$(zoxide init zsh)"'' zoxideBlock && !(lib.hasInfix "alias cd=" init);
        twice = import inputs.nixpkgs {
          inherit system;
          overlays = [ self.overlays.shared self.overlays.ai self.overlays.shared ];
          config.allowUnfree = true;
        };
        once = import inputs.nixpkgs {
          inherit system;
          overlays = [ self.overlays.shared ];
          config.allowUnfree = true;
        };
        same = n: twice.${n}.drvPath == once.${n}.drvPath;
      in
      assert lib.assertMsg (lib.all (t: lib.elem t names) tools)
        "linux-starter-tools: the Linux starter lacks ${toString (lib.filter (t: !(lib.elem t names)) tools)}";
      assert lib.assertMsg (unguarded == [ ])
        "linux-starter-tools: the shell runs the init of ${toString unguarded} without checking it is installed";
      assert lib.assertMsg cdAlias
        "linux-starter-tools: zoxide's init is outside its guard, or cd is aliased";
      assert lib.assertMsg (lib.all same [ "codex" "antigravity-cli" "rtk" "claude-code" ])
        "linux-starter-tools: overlays.shared or overlays.ai applied twice changes a package";
      pkgs.runCommand "check-linux-starter-tools" { } "touch $out";
    # A non-interactive shell on Linux (`ssh <host> <cmd>`) finds nix: a
    # Determinate install doesn't hook zshenv, so the shell module sources
    # nix-daemon.sh from it on Linux. A Mac's /etc/zshenv (nix-darwin) does it.
    # A single-user install (--no-daemon) has no daemon script: both the
    # .zshenv and the interactive init fall back to ~/.nix-profile's nix.sh,
    # since home-manager moves aside the files that installer hooked.
    checks.linux-zshenv-nix =
      let
        linux = (instance ../../tests/fixtures/template/linux).homeConfigurations."jane@devbox".config;
        mac = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac.config.home-manager.users.jane;
        sources = h: lib.hasInfix "/nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh" (h.programs.zsh.envExtra or "");
        singleUser = "elif [[ -f ~/.nix-profile/etc/profile.d/nix.sh ]]; then";
        singleEnv = h: lib.hasInfix singleUser (h.programs.zsh.envExtra or "");
        singleInit = h: lib.hasInfix singleUser (h.programs.zsh.initContent or "");
      in
      assert lib.assertMsg (sources linux) "linux-zshenv-nix: the Linux starter's .zshenv doesn't source nix-daemon.sh";
      assert lib.assertMsg (!(sources mac)) "linux-zshenv-nix: the Mac's .zshenv sources nix-daemon.sh too";
      assert lib.assertMsg (singleEnv linux) "linux-zshenv-nix: the Linux .zshenv doesn't fall back to ~/.nix-profile's nix.sh (single-user Nix)";
      assert lib.assertMsg (singleInit linux) "linux-zshenv-nix: the interactive init doesn't fall back to ~/.nix-profile's nix.sh (single-user Nix)";
      assert lib.assertMsg (!(singleInit mac)) "linux-zshenv-nix: the Mac's init falls back to ~/.nix-profile's nix.sh (Linux only)";
      pkgs.runCommand "check-linux-zshenv-nix" { } "touch $out";
    # Commits are signed by default only when there is a key to sign with
    # (programs.git.signing.key, or user.signingkey in programs.git.settings):
    # a newcomer's first commit doesn't fail with "No secret key". A person's
    # own commit.gpgsign, or home-manager's signing.signByDefault, decides
    # over that default.
    checks.git-sign-default =
      let
        linux = (instance ../../tests/fixtures/template/linux).homeConfigurations."jane@devbox";
        gitConfig = m: (linux.extendModules { modules = [ m ]; }).config.xdg.configFile."git/config".text;
        lines = m: map lib.strings.trim (lib.splitString "\n" (gitConfig m));
        # The [commit] section's gpgsign lines, any case, in file order; git
        # takes the last.
        signs = m:
          let
            ls = lines m;
            from = lib.lists.findFirstIndex (l: l == "[commit]") null ls;
            rest = if from == null then [ ] else lib.drop (from + 1) ls;
            section = lib.take (lib.lists.findFirstIndex (lib.hasPrefix "[") (lib.length rest) rest) rest;
          in
          lib.filter (l: lib.hasPrefix "gpgsign" (lib.toLower l)) section;
        signed = m: let s = signs m; in s != [ ] && lib.hasSuffix "true" (lib.last s);
        key = { programs.git.signing.key = "jane@example.com"; };
        cases = {
          "no key" = { m = { }; want = false; };
          "signing.key" = { m = key; want = true; };
          "settings user.signingkey" = { m = { programs.git.settings.user.signingkey = "~/.ssh/id_ed25519.pub"; }; want = true; };
          "a key, commit.gpgsign = false" = { m = { imports = [ key ]; programs.git.settings.commit.gpgsign = false; }; want = false; };
          "a key, signByDefault = false" = { m = { imports = [ key ]; programs.git.signing.signByDefault = false; }; want = false; };
          "no key, signByDefault = true" = { m = { programs.git.signing.signByDefault = true; }; want = true; };
        };
        wrong = lib.attrNames (lib.filterAttrs (_: c: signed c.m != c.want) cases);
      in
      assert lib.assertMsg (wrong == [ ]) "git-sign-default: wrong commit signing for: ${lib.concatStringsSep "; " wrong}";
      pkgs.runCommand "check-git-sign-default" { } "touch $out";
    # An overlay's plain ssh setting beats the engine's default, with no
    # mkForce: AddKeysToAgent = "no" in its own "*" block.
    checks.ssh-overridable =
      let
        linux = (instance ../../tests/fixtures/template/linux).homeConfigurations."jane@devbox";
        # Each Host block is a DAG entry: its fields are under data.
        conf = m: (linux.extendModules { modules = [ m ]; }).config.programs.ssh.settings."*".data.AddKeysToAgent;
        theirs = builtins.tryEval (conf { programs.ssh.settings."*".AddKeysToAgent = "no"; });
      in
      assert lib.assertMsg (conf { } == "yes") "ssh-overridable: the engine's AddKeysToAgent isn't yes";
      assert lib.assertMsg (theirs.success && theirs.value == "no")
        "ssh-overridable: a plain AddKeysToAgent = \"no\" doesn't win over the engine's";
      pkgs.runCommand "check-ssh-overridable" { } "touch $out";
    # piste.github (programs/github.nix): with a login, github.com uses the
    # account's key, commits are signed with it over SSH, and the git email is
    # the noreply address; an overlay's plain values win, and with no login
    # there is no github.com block at all (ssh's own defaults and agent find
    # the key: 1Password, Secretive, a YubiKey or id_rsa all keep working) and
    # no signing key.
    checks.github-account =
      let
        linux = (instance ../../tests/fixtures/template/linux).homeConfigurations."jane@devbox";
        with' = m: (linux.extendModules { modules = [ m ]; }).config;
        ident = c: c.programs.ssh.settings."github.com".data.IdentityFile;
        acct = { piste.github = { login = "jane"; id = 12345; }; };
        key = "/home/jane/.ssh/id_ed25519_github_jane";
        on = with' acct;
        plain = with' { };
        # The starter sets its own email, which wins; a home with only the
        # base role shows the default.
        bare = (inputs.home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = [
            self.homeManagerModules.base
            { home = { username = "jane"; homeDirectory = "/home/jane"; stateVersion = "24.05"; }; }
            acct
          ];
        }).config;
        own = with' {
          imports = [ acct ];
          programs.ssh.settings."github.com".IdentityFile = [ "/home/jane/.ssh/other" ];
          programs.git.settings.user.email = "jane@example.com";
        };
        gitConf = c: c.xdg.configFile."git/config".text;
      in
      assert lib.assertMsg (!(plain.programs.ssh.settings ? "github.com")) "github-account: without a login, there is a github.com block in ssh's config";
      assert lib.assertMsg (on.programs.ssh.settings."github.com".data.HostName == "github.com" && on.programs.ssh.settings."github.com".data.IdentitiesOnly)
        "github-account: with a login, github.com lacks its HostName or IdentitiesOnly";
      assert lib.assertMsg (plain.programs.git.signing.key or null == null) "github-account: without a login, a signing key is set";
      assert lib.assertMsg (ident on == [ key ]) "github-account: github.com doesn't use the account's key: ${toString (ident on)}";
      assert lib.assertMsg (on.programs.git.signing.key == "${key}.pub") "github-account: the signing key isn't the account's .pub";
      assert lib.assertMsg (on.programs.git.signing.format == "ssh") "github-account: the signing format isn't ssh";
      assert lib.assertMsg (bare.programs.git.settings.user.email == "12345+jane@users.noreply.github.com") "github-account: the git email isn't the noreply address";
      assert lib.assertMsg (lib.hasInfix "format = \"ssh\"" (gitConf on)) "github-account: git config has no gpg format = ssh";
      assert lib.assertMsg (ident own == [ "/home/jane/.ssh/other" ]) "github-account: an overlay's plain IdentityFile doesn't win";
      assert lib.assertMsg (own.programs.git.settings.user.email == "jane@example.com") "github-account: an overlay's plain email doesn't win";
      assert lib.assertMsg (bare.programs.git.settings.gpg.ssh.allowedSignersFile == "/home/jane/.config/git/allowed_signers") "github-account: allowedSignersFile isn't set";
      assert lib.assertMsg (lib.hasInfix "12345+jane@users.noreply.github.com" bare.home.activation.githubAllowedSigners.data
        && lib.hasInfix "${key}.pub" bare.home.activation.githubAllowedSigners.data) "github-account: allowed_signers doesn't pair the email with the key";
      assert lib.assertMsg (!(plain.home.activation ? githubAllowedSigners)) "github-account: without a login, allowed_signers is written";
      pkgs.runCommand "check-github-account" { } "touch $out";
    # The engine's defaults leave a stranger's habits alone: no classic
    # command is shadowed (grep, find, ps, du, df, diff, top, htop), cd is the
    # builtin, EDITOR and VISUAL are nano at mkDefault priority, git ignores no editor directory and has no
    # destructive aliases, tmux's prefix is C-b and it saves nothing to disk,
    # Ghostty reads no clipboard and changes no keys, and github.com gets an
    # ssh block only with a login. The extras role puts most of them back
    # (extras-role), but never the destructive git settings or tmux's capture
    # of pane text.
    checks.engine-defaults =
      let
        linux = (instance ../../tests/fixtures/template/linux).homeConfigurations."jane@devbox";
        mac = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac.config.home-manager.users.jane;
        h = linux.config;
        init = h.programs.zsh.initContent;
        git = h.programs.git;
        tmux = h.xdg.configFile."tmux/tmux.conf".text;
        ghostty = mac.xdg.configFile."ghostty/config".text;
        theirs = linux.extendModules { modules = [ { home.sessionVariables = { EDITOR = "vim"; VISUAL = "code -w"; }; } ]; };
        shadowed = lib.filter (a: lib.hasInfix "alias ${a}=" init) [ "grep" "find" "ps" "du" "df" "diff" "top" "htop" "cd" ];
        kept = lib.filter (a: !(lib.hasInfix "alias ${a}=" init)) [ "cat" "ls" "ll" "la" "lt" "tree" "rm" "cp" "mv" "cdi" ];
        habits = lib.filter (a: h.programs.zsh.shellAliases ? ${a}) [ "cc" "ccr" "cca" "top" "htop" "c" "q" "h" "j" "myip" ];
        in' = lib.flip lib.hasInfix;
        # The packages module alone: resolved.systemPackages is what a NixOS
        # host puts in environment.systemPackages, so it carries no Mac-only
        # package (terminal-notifier) on Linux and does on a Mac. Evaluation
        # only: the package list is read, nothing is built.
        systemPackagesOn = system:
          (lib.evalModules {
            modules = [
              ../../modules/packages-module.nix
              {
                _module.args.pkgs = import inputs.nixpkgs {
                  inherit system;
                  overlays = [ self.overlays.shared ];
                  config.allowUnfree = true;
                };
              }
            ];
          }).config.piste.packages.resolved.systemPackages;
        hasNotifier = lib.any (p: (p.pname or "") == "terminal-notifier");
      in
      assert lib.assertMsg (!(hasNotifier (systemPackagesOn "x86_64-linux")))
        "engine-defaults: resolved.systemPackages carries terminal-notifier on Linux";
      assert lib.assertMsg (hasNotifier (systemPackagesOn "aarch64-darwin"))
        "engine-defaults: resolved.systemPackages lacks terminal-notifier on aarch64-darwin";
      assert lib.assertMsg (shadowed == [ ]) "engine-defaults: the shell aliases ${toString shadowed}";
      assert lib.assertMsg (kept == [ ]) "engine-defaults: the shell lost the alias ${toString kept}";
      assert lib.assertMsg (habits == [ ]) "engine-defaults: the shell ships personal-taste aliases ${toString habits}";
      assert lib.assertMsg (!(lib.hasInfix "shell()" init) && !(lib.hasInfix "YSU_MODE" init))
        "engine-defaults: the shell defines shell() or sets YSU_MODE";
      assert lib.assertMsg (h.home.sessionVariables.EDITOR == "nano" && h.home.sessionVariables.VISUAL == "nano")
        "engine-defaults: EDITOR and VISUAL aren't nano";
      assert lib.assertMsg (!(lib.hasInfix "export EDITOR" init) && !(lib.hasInfix "export VISUAL" init))
        "engine-defaults: the zsh init still exports EDITOR or VISUAL";
      assert lib.assertMsg (theirs.config.home.sessionVariables.EDITOR == "vim" && theirs.config.home.sessionVariables.VISUAL == "code -w")
        "engine-defaults: an overlay's plain EDITOR or VISUAL doesn't win";
      assert lib.assertMsg (!(git.settings.core ? editor)) "engine-defaults: git has a core.editor";
      assert lib.assertMsg (lib.all (i: !(lib.elem i git.ignores)) [ ".idea/" ".vscode/" ".envrc" ])
        "engine-defaults: git ignores .idea/, .vscode/ or .envrc globally";
      assert lib.assertMsg (!(git.settings.fetch ? pruneTags)) "engine-defaults: git sets fetch.pruneTags";
      assert lib.assertMsg (!(git.settings.alias ? discard) && !(git.settings.alias ? nuke))
        "engine-defaults: git defines the discard or nuke alias";
      assert lib.assertMsg (h.programs.tmux.prefix == null && !(in' tmux "prefix C-x")) "engine-defaults: tmux's prefix isn't its own default, C-b";
      assert lib.assertMsg (!(in' tmux "resurrect") && !(in' tmux "continuum") && !(in' tmux "unbind C-x"))
        "engine-defaults: tmux saves or restores sessions";
      assert lib.assertMsg (!(in' tmux "bind-key x split-window") && !(in' tmux "unbind '\"'"))
        "engine-defaults: tmux rebinds x, v or the default splits";
      assert lib.assertMsg (lib.all (k: !(in' ghostty k)) [ "clipboard-read" "confirm-close-surface" "macos-option-as-alt" ])
        "engine-defaults: Ghostty reads the clipboard, closes without asking, or takes option as alt";
      assert lib.assertMsg (in' ghostty "clipboard-write = allow") "engine-defaults: Ghostty lost clipboard-write";
      assert lib.assertMsg (!(h.programs.ssh.settings ? "github.com")) "engine-defaults: ssh has a github.com block without a login";
      assert lib.assertMsg (h.programs.ssh.includes == [ "~/.ssh/config-external" ])
        "engine-defaults: ssh includes ${toString h.programs.ssh.includes}, not ~/.ssh/config-external";
      pkgs.runCommand "check-engine-defaults" { } "touch $out";
    # The extras role (modules/extras) brings the extras back, a part
    # at a time: shell (aliases that shadow classic tools, a few shortcuts,
    # shell(), YSU_MODE, cd as z), editor (git's vim), tmux (prefix C-x, split
    # keys, resurrect without pane capture, and continuum), ghostty (clipboard-read, no close
    # prompt, option as alt). A part's toggle off drops just that part.
    checks.extras-role =
      let
        out = self.lib.mkFlake {
          inputs = { };
          self = { };
          user = "jane";
          zone = "personal";
          hosts = {
            "jane@devbox" = { system = "x86_64-linux"; roles = [ "dev" "extras" ]; modules = [ ../../tests/fixtures/template/linux/hosts/devbox.nix ]; };
            "jane@desk" = { system = "x86_64-linux"; roles = [ "desktop" "extras" ]; modules = [ ../../tests/fixtures/template/linux/hosts/devbox.nix ]; };
            jane-mac = { system = "aarch64-darwin"; roles = [ "extras" ]; modules = [ ../../tests/fixtures/template/darwin/hosts/jane-mac.nix ]; };
          };
        };
        off = parts: { piste.roles.extras = lib.genAttrs parts (_: { enable = false; }); };
        linux = parts: (out.homeConfigurations."jane@devbox".extendModules { modules = [ (off parts) ]; }).config;
        desk = parts: (out.homeConfigurations."jane@desk".extendModules { modules = [ (off parts) ]; }).config;
        mac = parts: (out.darwinConfigurations.jane-mac.extendModules {
          modules = [ { home-manager.users.jane = off parts; } ];
        }).config.home-manager.users.jane;
        tmuxWith = lines: (out.homeConfigurations."jane@devbox".extendModules {
          modules = [ { piste.roles.extras.tmux.resurrectExtraConfig = lines; } ];
        }).config;
        in' = lib.flip lib.hasInfix;
        init = c: c.programs.zsh.initContent;
        aliases = c: c.programs.zsh.shellAliases;
        tmux = c: c.xdg.configFile."tmux/tmux.conf".text;
        ghostty = c: c.xdg.configFile."ghostty/config".text;
        on = linux [ ];
        shellBack = c:
          lib.all (a: in' (init c) "alias ${a}=") [ "grep" "find" "ps" "du" "df" "diff" ]
          && lib.all (a: in' (init c) "alias ${a}=") [ "cc" "cca" "top" "htop" ]
          && in' (init c) ''alias cd="z"'' && in' (init c) "shell()" && in' (init c) "YSU_MODE=ALL"
          && lib.all (a: aliases c ? ${a}) [ "ccr" "c" "q" "h" "j" "myip" ];
        shellGone = c:
          lib.all (a: !(in' (init c) "alias ${a}=")) [ "grep" "find" "ps" "du" "df" "diff" "cc" "cca" "top" "htop" "cd" ]
          && !(in' (init c) "shell()") && !(in' (init c) "YSU_MODE")
          && lib.all (a: !(aliases c ? ${a})) [ "cc" "ccr" "cca" "top" "htop" "c" "q" "h" "j" "myip" ];
        tmuxBack = c: lib.all (k: in' (tmux c) k) [ "prefix C-x" "resurrect.tmux" "continuum.tmux" "@continuum-restore 'on'" "bind-key x split-window -v" ];
        tmuxGone = c: lib.all (k: !(in' (tmux c) k)) [ "prefix C-x" "resurrect" "continuum" "bind-key x split-window" ];
        ghosttyBack = c: lib.all (k: in' (ghostty c) k) [ "clipboard-read = allow" "confirm-close-surface = false" "macos-option-as-alt = true" ];
        ghosttyGone = c: lib.all (k: !(in' (ghostty c) k)) [ "clipboard-read" "confirm-close-surface" "macos-option-as-alt" ];
      in
      assert lib.assertMsg (shellBack on) "extras-role: the extras shell lacks an alias, shell(), YSU_MODE or cd as z";
      assert lib.assertMsg (shellGone (linux [ "shell" ])) "extras-role: extras.shell.enable = false leaves shell habits on";
      # The same guard as the engine's own human aliases: no agent shell gets
      # the shadows (the text from the extras header to the alias has it).
      # cc and top shadow the C compiler and top just as much: same guard.
      assert lib.assertMsg (lib.all (a:
        let
          fromHeader = lib.elemAt (lib.splitString "# === Extras: modern replacements (humans only) ===" (init on)) 1;
          beforeAlias = lib.head (lib.splitString "alias ${a}=" fromHeader);
        in
        in' beforeAlias ''-z "$CLAUDECODE"'' && in' beforeAlias "PASEO_AGENT_ID" && in' beforeAlias "CODEX_") [ "grep" "cc" "cca" "top" "htop" ])
        "extras-role: the extras shell aliases grep, cc, cca, top or htop outside the agent-shell guard";
      # Nothing in the pack throws work away: with every part on, git has the
      # same aliases and the same fetch settings as with every part off (so no
      # discard, nuke or fetch.pruneTags, nor any other).
      assert lib.assertMsg (let
          bare = (linux [ "shell" "editor" "tmux" "ghostty" ]).programs.git.settings;
          g = on.programs.git.settings;
        in g.alias == bare.alias && (g.fetch or { }) == (bare.fetch or { })
          && !(g.alias ? discard) && !(g.alias ? nuke) && !(g.fetch ? pruneTags))
        "extras-role: the extras pack gives git an alias or a fetch setting (no discard, nuke or fetch.pruneTags)";
      assert lib.assertMsg (on.programs.git.settings.core.editor == "vim"
        && lib.all (i: lib.elem i on.programs.git.ignores) [ ".idea/" ".vscode/" ".envrc" ])
        "extras-role: git's editor isn't vim, or it doesn't ignore .idea/, .vscode/ and .envrc";
      assert lib.assertMsg (let g = (linux [ "editor" ]).programs.git; in !(g.settings.core ? editor) && !(lib.elem ".idea/" g.ignores))
        "extras-role: extras.editor.enable = false leaves git's vim or its ignores";
      assert lib.assertMsg (on.home.sessionVariables.EDITOR == "nano") "extras-role: the extras role changed EDITOR";
      assert lib.assertMsg (tmuxBack on) "extras-role: tmux lacks the extras prefix, split keys, resurrect or continuum";
      assert lib.assertMsg (tmuxGone (linux [ "tmux" ])) "extras-role: extras.tmux.enable = false leaves tmux's taste on";
      # resurrect doesn't capture pane text unless the person asks: the
      # capture setting is in no default, and resurrectExtraConfig puts it
      # (and what it adds) with resurrect's own lines, ahead of its run-shell.
      assert lib.assertMsg (!(in' (tmux on) "capture-pane-contents") && !(in' (tmux on) "pane-contents-area"))
        "extras-role: tmux's resurrect captures pane contents by default";
      assert lib.assertMsg (let
          t = tmux (tmuxWith "set -g @resurrect-capture-pane-contents 'on'\nset -g @resurrect-pane-contents-area 'visible'\n");
          resurrect = lib.elemAt (lib.splitString "# tmuxplugin-resurrect" t) 1;
          before = lib.head (lib.splitString "resurrect.tmux" resurrect);
        in in' before "set -g @resurrect-dir '$HOME/.cache/tmux/resurrect'\nset -g @resurrect-capture-pane-contents 'on'\nset -g @resurrect-pane-contents-area 'visible'\n\nrun-shell")
        "extras-role: resurrectExtraConfig doesn't land in resurrect's block, before it loads";
      assert lib.assertMsg (ghosttyBack (mac [ ])) "extras-role: the Mac's Ghostty lacks the extras lines";
      assert lib.assertMsg (ghosttyGone (mac [ "ghostty" ])) "extras-role: extras.ghostty.enable = false leaves Ghostty's lines on";
      assert lib.assertMsg (ghosttyBack (desk [ ])) "extras-role: a desktop host's Ghostty lacks the extras lines";
      # No desktop role, no Ghostty: extras doesn't write a config of its own.
      assert lib.assertMsg (!(on.xdg.configFile ? "ghostty/config" && on.xdg.configFile."ghostty/config".enable))
        "extras-role: a host without the desktop role gets a Ghostty config from extras";
      pkgs.runCommand "check-extras-role" {
        linux = builtins.unsafeDiscardStringContext out.homeConfigurations."jane@devbox".activationPackage.drvPath;
        mac = builtins.unsafeDiscardStringContext out.darwinConfigurations.jane-mac.system.drvPath;
      } "touch $out";
    # A Mac's app settings that the app itself writes (Karabiner's keymap)
    # aren't linked from the store by the engine: they'd be one person's,
    # and every switch would move the app's own copy aside.
    checks.darwin-no-app-configs =
      let
        home = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac.config.home-manager.users.jane;
        linked = lib.filter (lib.hasInfix "karabiner") (map (f: f.target) (lib.attrValues home.home.file));
      in
      assert lib.assertMsg (linked == [ ]) "darwin-no-app-configs: the engine links ${toString linked}";
      pkgs.runCommand "check-darwin-no-app-configs" { } "touch $out";
    # The sops-nix home module is the engine's export too, so an overlay
    # needn't reach into piste.inputs: homeManagerModules.sops. Imported
    # both ways in one home, it counts once.
    checks.sops-reexport =
      let
        home = (agentHome [
          self.homeManagerModules.sops
          inputs.sops-nix.homeManagerModules.sops
          { sops.age.keyFile = "/home/t/.config/sops/age/keys.txt"; }
        ]).config;
      in
      assert lib.assertMsg (self.homeManagerModules ? sops) "sops-reexport: no homeManagerModules.sops";
      assert lib.assertMsg (home.sops.age.keyFile == "/home/t/.config/sops/age/keys.txt")
        "sops-reexport: a home importing homeManagerModules.sops and sops-nix's own doesn't evaluate";
      pkgs.runCommand "check-sops-reexport" { } "touch $out";
    # Every role toggle in docs/options.md turns its program off, on the
    # starters' hosts with the extras role added through mkFlake (roles dev +
    # extras on Linux; extras on the Mac, which has desktop already): the
    # linux home (base's, dev's and extras' home toggles) and the darwin one
    # (all nine of base/dev/desktop, extras' home parts, and extras' Mac parts
    # casks and macos, which are nix-darwin options, so read and set on the
    # system). Each is on as the host has it, off with only its toggle set to
    # false, and a home with every toggle off still evaluates to a build.
    # An extras part has no program of its own until its track fills it in:
    # until then its toggle is the option itself.
    checks.role-toggles =
      let
        fx = ../../tests/fixtures/template;
        out = self.lib.mkFlake {
          inputs = { };
          self = { };
          user = "jane";
          zone = "personal";
          hosts = {
            "jane@devbox" = { system = "x86_64-linux"; roles = [ "dev" "extras" ]; modules = [ (fx + "/linux/hosts/devbox.nix") ]; };
            jane-mac = { system = "aarch64-darwin"; roles = [ "extras" ]; modules = [ (fx + "/darwin/hosts/jane-mac.nix") ]; };
          };
        };
        linux = out.homeConfigurations."jane@devbox";
        darwin = out.darwinConfigurations.jane-mac;
        extrasOn = part: h: h.piste.roles.extras.${part}.enable;
        # piste.roles.<role>.<part>.enable, and what it turns off.
        toggles = {
          "base.shell" = h: h.programs.zsh.enable;
          "base.git" = h: h.programs.git.enable;
          "base.ssh" = h: h.programs.ssh.enable;
          "base.starship" = h: h.programs.starship.enable;
          "dev.editor" = h: h.programs.vim.enable;
          "dev.tmux" = h: h.programs.tmux.enable;
          "desktop.alacritty" = h: h.programs.alacritty.enable;
          "desktop.ghostty" = h: h.xdg.configFile."ghostty/config".enable;
        }
        // lib.genAttrs (map (p: "extras.${p}") [ "shell" "editor" "tmux" "ghostty" ])
          (t: extrasOn (lib.removePrefix "extras." t));
        # The Mac's own (nix-darwin) parts, read and set on the system.
        sysToggles = lib.genAttrs [ "extras.casks" "extras.macos" ]
          (t: s: s.piste.roles.extras.${lib.removePrefix "extras." t}.enable);
        off = ts: lib.foldl' lib.recursiveUpdate { } (map (t:
          let p = lib.splitString "." t; in
          { piste.roles.${lib.elemAt p 0}.${lib.elemAt p 1}.enable = false; }) ts);
        homeOnly = lib.filter (t: !(sysToggles ? ${t}));
        sysOnly = lib.filter (t: sysToggles ? ${t});
        darwinWith = ts: darwin.extendModules {
          modules = [ (off (sysOnly ts)) { home-manager.users.jane = off (homeOnly ts); } ];
        };
        homes = {
          linux = {
            names = lib.filter (t: !lib.hasPrefix "desktop." t) (lib.attrNames toggles);
            read = ts: t: toggles.${t} (linux.extendModules { modules = [ (off ts) ]; }).config;
            build = ts: (linux.extendModules { modules = [ (off ts) ]; }).activationPackage;
          };
          darwin = {
            names = lib.attrNames toggles ++ lib.attrNames sysToggles;
            read = ts: t:
              let c = (darwinWith ts).config; in
              if sysToggles ? ${t} then sysToggles.${t} c else toggles.${t} c.home-manager.users.jane;
            build = ts: (darwinWith ts).system;
          };
        };
        wrong = lib.concatLists (lib.mapAttrsToList (os: h:
          map (t: "${os}: ${t} is off by default") (lib.filter (t: !(h.read [ ] t)) h.names)
          ++ map (t: "${os}: ${t}.enable = false leaves it on") (lib.filter (t: h.read [ t ] t) h.names)
        ) homes);
      in
      assert lib.assertMsg (wrong == [ ]) "role-toggles: ${lib.concatStringsSep "; " wrong}";
      pkgs.runCommand "check-role-toggles" {
        linux = builtins.unsafeDiscardStringContext (homes.linux.build homes.linux.names).drvPath;
        darwin = builtins.unsafeDiscardStringContext (homes.darwin.build homes.darwin.names).drvPath;
      } "touch $out";
    # Every engine opinion file has a stable key, pack:core/<piece> or
    # pack:extras/<piece>, the handle an overlay takes a piece over with:
    # disabledModules = [ { key = K; } ] and its own copy of the file under
    # another key. For each key, on the starters' hosts (roles dev + extras on
    # Linux and NixOS, extras on the Mac, with the pieces' own switches on):
    #   - a round trip: K disabled and the engine's own file imported again
    #     under a local key builds the same home or system as the engine's
    #     piece (a Mac's home pieces are disabled inside its home, the extras
    #     Mac parts casks and macos at the system's top level);
    #   - K disabled alone drops the piece's program, and the options it
    #     declares, on a host that sets none of them. A piece whose options
    #     the host does set (herdr, zellij, vscode) drops its program there
    #     too once those settings are sunk: a bare disable would leave them
    #     undeclared;
    #   - disabledModules' string form ("pack:core/starship", read as a path
    #     under modulesPath) and the file's path match nothing.
    # A NixOS host holds its home as a Mac does (home-manager.users.<user>),
    # and has no system pieces: starship (the docs' example) is tried there
    # too, with all of the above, its round trip comparing the NixOS home's
    # activation package. Each NixOS evaluation costs memory, so the other
    # pieces are left to the home-manager host, where the module system and
    # the modules are the same.
    checks.piece-keys =
      let
        fx = ../../tests/fixtures/template;
        mod = ../../modules;
        out = self.lib.mkFlake {
          inputs = { };
          self = { };
          user = "jane";
          zone = "personal";
          hosts = {
            "jane@devbox" = {
              system = "x86_64-linux";
              roles = [ "dev" "extras" ];
              overlays = [ self.overlays.vscode ];
              modules = [ (fx + "/linux/hosts/devbox.nix") self.homeManagerModules.vscode ];
            };
            jane-mac = { system = "aarch64-darwin"; roles = [ "extras" ]; modules = [ (fx + "/darwin/hosts/jane-mac.nix") ]; };
            devbox = { system = "x86_64-linux"; nixos = true; roles = [ "dev" "extras" ]; modules = [ (fx + "/nixos/hosts/devbox") ]; };
          };
        };
        # Each host as the starter has it (plain) and with the pieces' own
        # switches on (on): the round trips run on `on`, so they cover what
        # those pieces do.
        evals = {
          linux = rec {
            plain = out.homeConfigurations."jane@devbox";
            on = plain.extendModules {
              modules = [ { piste.programs = { vscode.enable = true; zellij.enable = true; herdr.enable = true; }; } ];
            };
            with' = base: _side: ms: base.extendModules { modules = ms; };
            home = e: e.config;
            sys = e: e.config;
            drv = e: e.activationPackage.drvPath;
          };
          mac = rec {
            plain = out.darwinConfigurations.jane-mac;
            on = plain.extendModules { modules = [ { home-manager.users.jane.piste.programs.herdr.enable = true; } ]; };
            with' = base: side: ms: base.extendModules {
              modules = if side == "system" then ms else [ { home-manager.users.jane.imports = ms; } ];
            };
            home = e: e.config.home-manager.users.jane;
            sys = e: e.config;
            drv = e: e.system.drvPath;
          };
          nixos = rec {
            plain = out.nixosConfigurations.devbox;
            # starship, the one piece tried here, has no switch of its own.
            on = plain;
            with' = base: _side: ms: base.extendModules { modules = [ { home-manager.users.jane.imports = ms; } ]; };
            home = e: e.config.home-manager.users.jane;
            sys = e: e.config;
            drv = e: e.config.home-manager.users.jane.home.activationPackage.drvPath;
          };
        };
        in' = lib.flip lib.hasInfix;
        # key: the file, the host it's tried on, its side (home, else
        # system), its program (has, read on that side's config), the
        # options it declares (opts, a path under config) and the options
        # whose order a copy changes (reorders): a list or lines option's
        # definitions of equal priority merge in module order, and an
        # overlay's copy comes after the engine's modules (the editor's nano
        # after the other packages, extras' shell lines after zellij's, both
        # mkAfter).
        pieces = {
          "pack:core/shell" = { file = mod + "/programs/shell.nix"; on = "linux"; has = h: h.programs.zsh.enable; };
          "pack:core/git" = { file = mod + "/programs/git.nix"; on = "linux"; has = h: h.programs.git.enable; };
          "pack:core/ssh" = { file = mod + "/programs/ssh.nix"; on = "linux"; has = h: h.programs.ssh.enable; };
          "pack:core/starship" = { file = mod + "/programs/starship.nix"; on = "linux"; has = h: h.programs.starship.enable; };
          "pack:core/editor" = {
            file = mod + "/programs/editor.nix"; on = "linux";
            has = h: h.programs.vim.enable && h.home.file ? ".nanorc";
            reorders = [ [ "home" "packages" ] ];
          };
          "pack:core/tmux" = { file = mod + "/programs/tmux.nix"; on = "linux"; has = h: h.programs.tmux.enable; };
          "pack:core/uv" = { file = mod + "/programs/uv.nix"; on = "linux"; has = h: h.programs.uv.enable; };
          "pack:core/zellij" = {
            file = mod + "/programs/zellij.nix"; on = "linux";
            has = h: h.xdg.configFile ? "zellij/config.kdl";
            opts = [ "piste" "programs" "zellij" ];
          };
          "pack:core/vscode" = {
            file = mod + "/programs/vscode.nix"; on = "linux";
            has = h: h.programs.vscode.enable;
            opts = [ "piste" "programs" "vscode" ];
          };
          "pack:core/herdr" = {
            file = mod + "/programs/herdr.nix"; on = "mac";
            has = h: h.home.activation ? herdrAppSettings;
            opts = [ "piste" "programs" "herdr" ];
          };
          "pack:core/alacritty" = { file = mod + "/programs/alacritty.nix"; on = "mac"; has = h: h.programs.alacritty.enable; };
          "pack:core/ghostty" = {
            file = mod + "/programs/ghostty.nix"; on = "mac";
            has = h: in' (h.xdg.configFile."ghostty/config".text or "") "font-family = Hack Nerd Font";
          };
          "pack:extras/shell" = {
            file = mod + "/extras/shell.nix"; on = "linux";
            has = h: in' h.programs.zsh.initContent "YSU_MODE=ALL";
            opts = [ "piste" "roles" "extras" "shell" ];
            reorders = [ [ "programs" "zsh" "initContent" ] ];
          };
          "pack:extras/editor" = {
            file = mod + "/extras/editor.nix"; on = "linux";
            has = h: h.programs.git.settings.core ? editor;
            opts = [ "piste" "roles" "extras" "editor" ];
          };
          "pack:extras/tmux" = {
            file = mod + "/extras/tmux.nix"; on = "linux";
            has = h: h.programs.tmux.prefix == "C-x";
            opts = [ "piste" "roles" "extras" "tmux" ];
          };
          "pack:extras/ghostty" = {
            file = mod + "/extras/ghostty.nix"; on = "mac";
            has = h: in' (h.xdg.configFile."ghostty/config".text or "") "clipboard-read = allow";
            opts = [ "piste" "roles" "extras" "ghostty" ];
          };
          "pack:extras/casks" = {
            file = mod + "/extras/casks.nix"; on = "mac"; side = "system";
            has = s: lib.elem "firefox" s.piste.packages.resolved.casks;
            opts = [ "piste" "roles" "extras" "casks" ];
          };
          "pack:extras/macos" = {
            file = mod + "/extras/macos.nix"; on = "mac"; side = "system";
            has = s: s.system.defaults.trackpad.TrackpadThreeFingerDrag == true;
            opts = [ "piste" "roles" "extras" "macos" ];
          };
        };
        sideOf = p: p.side or "home";
        # The engine's file again under a key of its own, as an overlay's copy
        # of it would be.
        copy = k: file:
          let
            m = import file;
            local = { key = "local:" + lib.removePrefix "pack:" k; };
          in
          if lib.isFunction m then lib.setFunctionArgs (a: m a // local) (lib.functionArgs m) else m // local;
        disable = k: { disabledModules = [ { key = k; } ]; };
        # A sink for the settings a disabled piece's options are left with.
        sink = p: lib.setAttrByPath ([ "options" ] ++ p.opts) (lib.mkSinkUndeclaredOptions { });
        # The problems of key k, piece p, tried on host `on` (with the round
        # trip when roundTrip).
        problemsOf = on: roundTrip: k: p:
          let
            e = evals.${on};
            with' = base: ms: e.with' base (sideOf p) ms;
            read = x: if sideOf p == "system" then e.sys x else e.home x;
            has = x: p.has (read x);
            declares = x: lib.hasAttrByPath p.opts (read x);
            drv = x: builtins.unsafeDiscardStringContext (e.drv x);
            # A test that fails to evaluate fails (with the key's name, not
            # the first error's).
            holds = t: let r = builtins.tryEval t; in r.success && r.value;
            took = with' e.on [ (disable k) (copy k p.file) ];
            dropped = with' e.plain [ (disable k) ];
            sunk = with' e.on [ (disable k) (sink p) ];
            # A reordered option: the copy's value is the engine's, reordered
            # (the same lines or packages), and with each such option pinned
            # to the engine's value, the two builds are the same.
            reorders = p.reorders or [ ];
            value = o: x: lib.getAttrFromPath o (read x);
            items = v: lib.sort lib.lessThan
              (if lib.isString v then lib.splitString "\n" v else map (i: builtins.unsafeDiscardStringContext (toString i)) v);
            pins = map (o: lib.setAttrByPath o (lib.mkForce (value o e.on))) reorders;
            same =
              lib.all (o: items (value o took) == items (value o e.on)) reorders
              && drv (with' e.on ([ (disable k) (copy k p.file) ] ++ pins)) == drv (if reorders == [ ] then e.on else with' e.on pins);
          in
          lib.optional (!holds (has e.on)) "${k}: the ${on} host doesn't have the piece's program"
          ++ lib.optional (roundTrip && !holds same) "${k}: taken over with the engine's own file, the ${on} build differs or fails"
          ++ lib.optional (!holds (!has dropped)) "${k}: disabled, its program is still on on ${on} (or the host fails)"
          ++ lib.optional (p ? opts && !holds (!declares dropped)) "${k}: disabled, its options are still declared on ${on}"
          ++ lib.optional (p ? opts && !holds (!has sunk)) "${k}: disabled with its settings sunk, its program is still on on ${on} (or the host fails)";
        nixosRoundTrips = [ "pack:core/starship" ];
        problems =
          lib.concatLists (lib.mapAttrsToList (k: p: problemsOf p.on true k p) pieces)
          ++ lib.concatLists (lib.mapAttrsToList (problemsOf "nixos" true)
            (lib.filterAttrs (k: _: lib.elem k nixosRoundTrips) pieces));
        # The key is the handle: the string form and the file's path are not.
        starshipWith = ms: (evals.linux.plain.extendModules { modules = ms; }).config.programs.starship.enable;
      in
      assert lib.assertMsg (problems == [ ]) "piece-keys: ${lib.concatStringsSep "; " problems}";
      assert lib.assertMsg (starshipWith [ { disabledModules = [ "pack:core/starship" ]; } ])
        "piece-keys: disabledModules = [ \"pack:core/starship\" ] (a string, not { key = ...; }) disables starship";
      assert lib.assertMsg (starshipWith [ { disabledModules = [ (mod + "/programs/starship.nix") ]; } ])
        "piece-keys: disabledModules with starship.nix's path disables it (the key is the handle, not the path)";
      pkgs.runCommand "check-piece-keys" { } "touch $out";
    # zjstatus's clock can't read the machine's zone, so the zone is
    # piste.programs.zellij.timezone: UTC unless an overlay sets one.
    checks.zellij-timezone =
      let
        darwin = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac;
        kdl = m: (darwin.extendModules { modules = [ { home-manager.users.jane = m; } ]; })
          .config.home-manager.users.jane.xdg.configFile."zellij/config.kdl".text;
        has = tz: m: lib.hasInfix ''datetime_timezone "${tz}"'' (kdl m);
      in
      assert lib.assertMsg (has "Etc/UTC" { }) "zellij-timezone: the default isn't Etc/UTC";
      assert lib.assertMsg (has "America/New_York" { piste.programs.zellij.timezone = "America/New_York"; })
        "zellij-timezone: an overlay's zone doesn't reach config.kdl";
      pkgs.runCommand "check-zellij-timezone" { } "touch $out";
    # The Homebrew names the engine installs exist in the pinned taps: a lock
    # bump that loses a cask (microsoft-remote-desktop went to windows-app)
    # goes red here, where it would otherwise stop a fresh Mac's first switch
    # in `brew bundle`. Covers the engine's own casks and brews and the
    # extras role's, as a Mac that lists the role resolves them; a name from
    # another tap (user/tap/name) isn't ours to check.
    checks.tap-names =
      let
        darwin = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac.extendModules {
          modules = [ self.darwinModules.extras ];
        };
        resolved = darwin.config.piste.packages.resolved;
        # Paths joined with +, not interpolated: lazy trees refuse a read
        # through "${store}/f". A cask sits in Casks/<first letter>/, a
        # formula in Formula/<first letter>/ (Formula/lib/ for lib*).
        first = n: builtins.substring 0 1 n;
        caskIn = n: builtins.pathExists (inputs.homebrew-cask + "/Casks/${first n}/${n}.rb");
        brewIn = n: builtins.pathExists (inputs.homebrew-core + "/Formula/${if lib.hasPrefix "lib" n then "lib" else first n}/${n}.rb");
        official = lib.filter (n: !lib.hasInfix "/" n);
        missingCasks = lib.filter (n: !caskIn n) (official resolved.casks);
        missingBrews = lib.filter (n: !brewIn n) (official resolved.brews);
      in
      assert lib.assertMsg (lib.elem "ghostty" resolved.casks && lib.elem "visual-studio-code" resolved.casks)
        "tap-names: the Mac doesn't resolve the engine's and the extras role's casks (${toString resolved.casks})";
      # The predicates can fail: a name the tap doesn't have is found missing.
      assert lib.assertMsg (!caskIn "piste-no-such-cask" && !brewIn "piste-no-such-formula")
        "tap-names: the tap lookups find a name that isn't there";
      assert lib.assertMsg (missingCasks == [ ])
        "tap-names: casks not in the pinned homebrew-cask: ${toString missingCasks}";
      assert lib.assertMsg (missingBrews == [ ])
        "tap-names: brews not in the pinned homebrew-core: ${toString missingBrews}";
      pkgs.runCommand "check-tap-names" { } "touch $out";
    # A file in the way of a Mac's home-manager links is moved aside under a
    # name that never collides, <file>.backup-<epoch> (the Linux switch's
    # names), so the second switch has nothing to refuse or delete; the
    # script runs here, on files, as home-manager runs it.
    checks.darwin-backup-command =
      let
        macSystem = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac;
        mac = macSystem.config.home-manager;
        text = builtins.unsafeDiscardStringContext mac.backupCommand.text;
        # The same script with this machine's coreutils.
        script = pkgs.writeShellScript "piste-hm-backup-test"
          (builtins.replaceStrings [ "${builtins.unsafeDiscardStringContext macSystem.pkgs.coreutils}/bin/" ] [ "${pkgs.coreutils}/bin/" ] text);
      in
      assert lib.assertMsg (mac.backupFileExtension == null)
        "darwin-backup-command: a fixed backup extension is set (the second switch stops on, or deletes, the first one's)";
      assert lib.assertMsg (mac.backupCommand != null && lib.hasInfix ".backup-" text)
        "darwin-backup-command: home-manager.backupCommand isn't the .backup-<epoch> mover";
      pkgs.runCommand "check-darwin-backup-command" { } ''
        set -euo pipefail
        mkdir home && cd home
        echo one > .zshrc; echo two > "a file"
        ${script} "$PWD/.zshrc"
        ${script} "$PWD/a file"
        test ! -e .zshrc && test ! -e "a file"
        test "$(cat .zshrc.backup-[0-9]*)" = one
        test "$(cat "a file".backup-[0-9]*)" = two
        # A second round, as the second switch would see it: the first
        # backup is still there and the new one lands beside it.
        echo three > .zshrc
        sleep 1
        ${script} "$PWD/.zshrc"
        test "$(ls .zshrc.backup-* | wc -l)" = 2
        # The mover says where it put the file (home-manager's own notice is
        # verbose-only with a backupCommand).
        echo four > .zshrc
        ${script} "$PWD/.zshrc" 2>msg
        grep -q "^piste: moved .*/.zshrc aside to .*/.zshrc.backup-[0-9]*$" msg
        touch $out
      '';
    # A Mac's input and system defaults are defaults (lib.mkDefault): a
    # host's plain value wins with no mkForce. Press-and-hold and
    # three-finger drag are the extras role's, off the engine's list; the
    # stateVersion is a default for the host's own.
    checks.macos-defaults =
      let
        darwin = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac;
        with' = ms: (darwin.extendModules { modules = ms; }).config.system;
        d = ms: (with' ms).defaults;
        extras = [ self.darwinModules.extras ];
      in
      assert lib.assertMsg ((d [ ]).NSGlobalDomain.ApplePressAndHoldEnabled == null && (d [ ]).trackpad.TrackpadThreeFingerDrag == null)
        "macos-defaults: the engine alone changes press-and-hold or three-finger drag";
      assert lib.assertMsg ((d [ ]).NSGlobalDomain.KeyRepeat == 2 && (d [ ]).dock.autohide == true)
        "macos-defaults: the engine's key repeat or Dock defaults are gone";
      assert lib.assertMsg ((d extras).NSGlobalDomain.ApplePressAndHoldEnabled == false && (d extras).trackpad.TrackpadThreeFingerDrag == true)
        "macos-defaults: the extras role doesn't set press-and-hold or three-finger drag";
      assert lib.assertMsg ((d (extras ++ [ { system.defaults.NSGlobalDomain.ApplePressAndHoldEnabled = true; } ])).NSGlobalDomain.ApplePressAndHoldEnabled == true)
        "macos-defaults: a plain press-and-hold of the host's doesn't win over the extras role's";
      assert lib.assertMsg ((d (extras ++ [ { piste.roles.extras.macos.enable = false; } ])).NSGlobalDomain.ApplePressAndHoldEnabled == null)
        "macos-defaults: piste.roles.extras.macos.enable = false leaves the extras settings on";
      assert lib.assertMsg (
        (d [ { system.defaults.NSGlobalDomain.KeyRepeat = 6; system.defaults.dock.autohide = false; } ]).NSGlobalDomain.KeyRepeat == 6
        && (d [ { system.defaults.dock.autohide = false; } ]).dock.autohide == false)
        "macos-defaults: a plain KeyRepeat or Dock value of the host's conflicts with the engine's";
      # The starter's Mac host sets system.stateVersion = 7 plainly:
      # it evaluates, and wins over the engine's lib.mkDefault 4.
      assert lib.assertMsg ((with' [ ]).stateVersion == 7)
        "macos-defaults: the host's plain system.stateVersion (7) doesn't win over the engine's default";
      pkgs.runCommand "check-macos-defaults" { } "touch $out";
    # The extras role's casks go through casks.extra, so casks.exclude drops
    # one (an app an employer's MDM pushes) as it does an engine cask; a Mac
    # without the role has Ghostty alone. The file associations follow VS
    # Code, and are the role's, not the engine's.
    checks.extras-casks =
      let
        darwin = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac;
        with' = ms: (darwin.extendModules { modules = ms; }).config;
        casks = ms: (with' ms).piste.packages.resolved.casks;
        extras = [ self.darwinModules.extras ];
        duti = ms: lib.any (p: lib.getName p == "duti") (with' ms).home-manager.users.jane.home.packages;
        assoc = ms: (with' ms).home-manager.users.jane.home.activation ? setFileAssociations;
      in
      assert lib.assertMsg (casks [ ] == [ "ghostty" ])
        "extras-casks: a Mac without the extras role has casks besides ghostty: ${toString (casks [ ])}";
      assert lib.assertMsg (lib.all (c: lib.elem c (casks extras)) [ "ghostty" "firefox" "visual-studio-code" "raycast" ])
        "extras-casks: the extras role's casks aren't resolved: ${toString (casks extras)}";
      assert lib.assertMsg (!(lib.elem "google-chrome" (casks (extras ++ [ { piste.packages.casks.exclude = [ "google-chrome" ]; } ]))))
        "extras-casks: casks.exclude doesn't drop an extras cask";
      assert lib.assertMsg (!(lib.elem "firefox" (casks (extras ++ [ { piste.roles.extras.casks.enable = false; } ]))))
        "extras-casks: piste.roles.extras.casks.enable = false leaves the extras casks";
      assert lib.assertMsg (lib.elem "mine" (casks (extras ++ [ { piste.packages.casks.extra = [ "mine" ]; } ])))
        "extras-casks: a host's own casks.extra is lost beside the extras role's";
      assert lib.assertMsg (!duti [ ] && !assoc [ ])
        "extras-casks: the engine alone sets file associations";
      assert lib.assertMsg (duti extras && assoc extras)
        "extras-casks: the extras role doesn't set file associations";
      assert lib.assertMsg (!duti (extras ++ [ { piste.packages.casks.exclude = [ "visual-studio-code" ]; } ]))
        "extras-casks: .md is bound to VS Code with VS Code excluded";
      pkgs.runCommand "check-extras-casks" { } "touch $out";
    # What a Linux home profile and a Mac don't carry: no Nix openssh (a Mac's
    # UseKeychain and a distribution's GSSAPI options are ssh_config the
    # machine's own ssh reads), no daemon (docker-client on Linux), no fish or
    # powerlevel10k, no Alacritty on Linux (GL), no dockutil. The container
    # image brings its own ssh. zellij has the one switch.
    checks.lean-closure =
      let
        linuxHome = (instance ../../tests/fixtures/template/linux).homeConfigurations."jane@devbox".config.home.packages;
        mac = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac.config;
        macPkgs = mac.environment.systemPackages ++ mac.home-manager.users.jane.home.packages;
        named = ps: map lib.getName ps;
        gone = [ "openssh" "fish" "zsh-powerlevel10k" "dockutil" ];
        linuxPkgs = import inputs.nixpkgs { inherit system; overlays = [ self.overlays.shared ]; config.allowUnfree = true; };
        drvs = ps: map (p: p.drvPath) ps;
        container = (inputs.home-manager.lib.homeManagerConfiguration {
          pkgs = linuxPkgs;
          modules = [
            self.homeManagerModules.container
            inputs.sops-nix.homeManagerModules.sops
            { home = { username = "t"; homeDirectory = "/home/t"; stateVersion = "24.05"; }; }
          ];
        }).config.home.packages;
        desktop = ms: (agentHome ([ self.homeManagerModules.desktop inputs.sops-nix.homeManagerModules.sops ] ++ ms)).config;
        zellij = ms: (desktop ms).piste.programs.zellij.enable;
      in
      assert lib.assertMsg (lib.all (n: !(lib.elem n (named linuxHome))) (gone ++ [ "alacritty" ]))
        "lean-closure: the Linux home carries one of ${toString (gone ++ [ "alacritty" ])}";
      assert lib.assertMsg (lib.all (n: !(lib.elem n (named macPkgs))) gone)
        "lean-closure: the Mac carries one of ${toString gone}";
      assert lib.assertMsg (lib.elem "alacritty" (named macPkgs)) "lean-closure: the Mac lost Alacritty";
      assert lib.assertMsg (lib.elem linuxPkgs.docker-client.drvPath (drvs linuxHome) && !(lib.elem linuxPkgs.docker.drvPath (drvs linuxHome)))
        "lean-closure: the Linux home's docker isn't docker-client";
      assert lib.assertMsg (lib.elem linuxPkgs.docker-client.drvPath (drvs container) && lib.elem "openssh" (named container))
        "lean-closure: the container role lost the docker client or the ssh client";
      assert lib.assertMsg (pkgs.stdenv.hostPlatform.isDarwin || !(desktop [ ]).programs.alacritty.enable)
        "lean-closure: a Linux home on the desktop role installs Alacritty";
      assert lib.assertMsg (zellij [ ] && !(zellij [ { piste.programs.zellij.enable = false; } ]))
        "lean-closure: zellij isn't on with the desktop role, or a plain false doesn't turn it off";
      assert lib.assertMsg (!(lib.hasAttrByPath [ "piste" "roles" "desktop" "zellij" ] (desktop [ ])))
        "lean-closure: a second zellij switch (piste.roles.desktop.zellij) is back";
      pkgs.runCommand "check-lean-closure" { } "touch $out";
    # A team layer's starter, rendered: the committed instances
    # tests/fixtures/template/layer-{linux,darwin} (piste init --layer's
    # output for jane; cli/internal/overlay's TestRenderInstances keeps them
    # equal), on the fixture layer, evaluate with the layer's tool, cask,
    # zone and secret names beside jane's own. Evaluated, not built: their
    # sops file is written by a real init.
    checks.layer-instance =
      let
        fixtureLayer = (import ../../tests/fixtures/layer/flake.nix).outputs {
          self = { outPath = ../../tests/fixtures/layer; };
          piste = self;
        };
        instance = dir: (import (dir + "/flake.nix")).outputs {
          self = { outPath = dir; };
          piste = self;
          layer = fixtureLayer;
        };
        linux = (instance ../../tests/fixtures/template/layer-linux).homeConfigurations."jane@devbox".config;
        darwin = (instance ../../tests/fixtures/template/layer-darwin).darwinConfigurations.jane-mac.config;
        mac = darwin.home-manager.users.jane;
        noSecrets = (instance ../../tests/fixtures/template/layer-linux-nosecrets).homeConfigurations."jane@devbox".config;
        # jane's Linux home with her overlay's own agents/ as a second work
        # source (docs/agents-and-mcp.md, "Your own items beside a team layer's").
        withOwn = fixture: ((instance ../../tests/fixtures/template/layer-linux).homeConfigurations."jane@devbox".extendModules {
          modules = [ {
            piste.agents.sources.work-own = {
              zone = "work";
              store = ../../tests/fixtures/agents + "/${fixture}";
              workdir = "/home/jane/piste/overlays/work/agents";
            };
          } ];
        }).config;
        ownAgents = fixture: builtins.tryEval (builtins.deepSeq (withOwn fixture).piste.agents.resolved.links true);
        ownPolicy = (import ../../lib/agents.nix { inherit lib; }).zonePolicy
          (lib.attrValues (withOwn "layer-own").piste.agents.sources) "work";
        names = ps: map lib.getName ps;
        # piste comes from mkFlake: in a Mac's system packages (system), a
        # Linux home's home.packages.
        ok = h: system: lib.elem "hello" (names h.home.packages)
          && lib.elem "piste" (names (h.home.packages ++ system))
          && h.home.sessionVariables.TEAM_LAYER == "fixture"
          && h.piste.agents.zone == "work"
          && h.piste.secrets.enable
          && h.piste.secrets.envVars ? EXAMPLE_TOKEN
          && h.programs.git.settings.user.email == "jane@example.com";
      in
      assert lib.assertMsg (ok linux [ ]) "layer-instance: the Linux home lacks the layer's tool, zone or secret names, or jane's own";
      # Secrets declined (no sops file yet): the home still evaluates down to
      # its activation package, secrets off.
      assert lib.assertMsg (!noSecrets.piste.secrets.enable
          && lib.hasSuffix ".drv" (instance ../../tests/fixtures/template/layer-linux-nosecrets).homeConfigurations."jane@devbox".activationPackage.drvPath)
        "layer-instance: the starter with secrets declined doesn't evaluate, or has secrets on";
      assert lib.assertMsg (ok mac darwin.environment.systemPackages) "layer-instance: the Mac home lacks the layer's tool, zone or secret names, or jane's own";
      assert lib.assertMsg (lib.elem "example-team-app" (map (c: c.name) darwin.homebrew.casks))
        "layer-instance: the Mac lacks the layer's cask";
      # The layer's zone denies unlisted third-party sources, so an overlay on
      # it gets the zone check that an unapproved one is refused.
      assert lib.assertMsg ((instance ../../tests/fixtures/template/layer-linux).checks.${system} ? zone-unapproved-rejected)
        "layer-instance: the fixture layer's zone doesn't deny unlisted sources";
      # jane's own third-party items beside the layer's (her overlay's
      # agents/, [policy] extends = true): they evaluate under the layer's
      # deny once she allows their source, and are refused when she doesn't.
      assert lib.assertMsg (ownAgents "layer-own").success
        "layer-instance: jane's own agents/ beside the layer's doesn't evaluate";
      assert lib.assertMsg (ownPolicy.unlisted == "deny" && lib.elem "github:example/own-plugins" ownPolicy.allow)
        "layer-instance: jane's own allow entries don't join the layer's deny policy";
      assert lib.assertMsg (!(ownAgents "layer-own-unlisted").success)
        "layer-instance: jane's own marketplace, which nobody allows, evaluates under the layer's deny";
      # The layer's scalars are piste.lib.mkPackDefault (its lists plain):
      # jane's plain value wins, with no mkForce, as the starter's host files
      # say, and the layer's wins over an engine default (mkDefault).
      assert lib.assertMsg (let
          teamLayer = m: builtins.tryEval ((instance ../../tests/fixtures/template/layer-linux).homeConfigurations."jane@devbox".extendModules {
            modules = [ { home.sessionVariables.TEAM_LAYER = m; } ];
          }).config.home.sessionVariables.TEAM_LAYER;
          mine = teamLayer "mine";
          engine = teamLayer (lib.mkDefault "engine");
        in mine.success && mine.value == "mine" && engine.success && engine.value == "fixture")
        "layer-instance: jane's plain home.sessionVariables.TEAM_LAYER doesn't win over the layer's, or the layer's doesn't win over a mkDefault";
      pkgs.runCommand "check-layer-instance" { } "touch $out";
    # mkFlake does a host's wiring (the thin starter): its hosts bring none of
    # it. A Mac whose home module takes `piste`, a Linux home on the dev
    # role (which sets sops options) and a NixOS host whose home module takes
    # `piste` evaluate with no imports of their own;
    # all have the sops and agents home modules and piste installed (the
    # Mac's and the NixOS host's in the system packages), and an overlay's
    # piste.packages.piste = null leaves piste out. Adding the NixOS host
    # changes neither other host's drvPath. The older hosts that
    # wire it all themselves are checks.mkflake-fixture's.
    checks.mkflake-wiring =
      let
        # A home module that takes the engine as an argument.
        takesPiste = { piste, ... }: { home.sessionVariables.PISTE_ARG = if piste ? lib then "engine" else "?"; };
        mk = hosts: self.lib.mkFlake {
          inputs = { };
          self = { };
          user = "t";
          zone = "agent";
          inherit hosts;
        };
        hosts = {
          mac = {
            system = "aarch64-darwin";
            modules = [ { home-manager.users.t = { imports = [ takesPiste ]; home.stateVersion = "26.11"; }; } ];
          };
          "t@box" = {
            system = "x86_64-linux";
            roles = [ "dev" ];
            modules = [ takesPiste { home = { username = "t"; homeDirectory = "/home/t"; stateVersion = "26.11"; }; } ];
          };
        };
        out = mk hosts;
        withNixos = mk (hosts // {
          nb = {
            system = "x86_64-linux";
            nixos = true;
            roles = [ "dev" ];
            modules = [ {
              fileSystems."/" = { device = "/dev/disk/by-label/nixos"; fsType = "ext4"; };
              boot.loader.grub.devices = [ "/dev/vda" ];
              system.stateVersion = "26.11";
              home-manager.users.t = { imports = [ takesPiste ]; home.stateVersion = "26.11"; };
            } ];
          };
        });
        mac = out.darwinConfigurations.mac;
        box = out.homeConfigurations."t@box";
        nb = withNixos.nixosConfigurations.nb;
        macHome = mac.config.home-manager.users.t;
        noPiste = m: m.extendModules { modules = [ { piste.packages.piste = null; } ]; };
        # piste isn't a cli tool: dropping the category keeps the command
        # that switches back (only piste.packages.piste = null drops it).
        noCli = m: m.extendModules { modules = [ { piste.packages.cli.enable = false; } ]; };
        hasPiste = lib.any (p: lib.getName p == "piste");
        wired = h: h ? sops && h.piste ? agents && h.home.sessionVariables.PISTE_ARG == "engine";
        drv = d: builtins.unsafeDiscardStringContext d.drvPath;
      in
      assert lib.assertMsg (wired macHome) "mkflake-wiring: the Mac's home lacks the sops or agents module, or its modules don't get piste";
      assert lib.assertMsg (wired box.config) "mkflake-wiring: the Linux home lacks the sops or agents module, or piste";
      assert lib.assertMsg (wired nb.config.home-manager.users.t)
        "mkflake-wiring: the NixOS host's home lacks the sops or agents module, or its modules don't get piste";
      assert lib.assertMsg (hasPiste mac.config.environment.systemPackages) "mkflake-wiring: the Mac doesn't install piste";
      assert lib.assertMsg (hasPiste box.config.home.packages) "mkflake-wiring: the Linux home doesn't install piste";
      assert lib.assertMsg (hasPiste nb.config.environment.systemPackages) "mkflake-wiring: the NixOS host doesn't install piste";
      assert lib.assertMsg (!(hasPiste (noPiste mac).config.environment.systemPackages)
          && !(hasPiste (noPiste box).config.home.packages)
          && !(hasPiste (noPiste nb).config.environment.systemPackages))
        "mkflake-wiring: piste.packages.piste = null still installs piste";
      assert lib.assertMsg (hasPiste (noCli mac).config.environment.systemPackages
          && hasPiste (noCli box).config.home.packages
          && hasPiste (noCli nb).config.environment.systemPackages)
        "mkflake-wiring: piste.packages.cli.enable = false drops piste";
      # Always present, empty without a NixOS host; one added leaves the
      # other hosts as they were.
      assert lib.assertMsg (out.nixosConfigurations == { }) "mkflake-wiring: nixosConfigurations isn't { } without a NixOS host";
      assert lib.assertMsg
        (lib.attrNames withNixos.darwinConfigurations == lib.attrNames out.darwinConfigurations
          && lib.attrNames withNixos.homeConfigurations == lib.attrNames out.homeConfigurations
          && drv withNixos.darwinConfigurations.mac.system == drv mac.system
          && drv withNixos.homeConfigurations."t@box".activationPackage == drv box.activationPackage)
        "mkflake-wiring: adding a NixOS host changes the Mac or the Linux home";
      pkgs.runCommand "check-mkflake-wiring" {
        mac = drv mac.system;
        box = drv box.activationPackage;
        nb = drv nb.config.system.build.toplevel;
      } "touch $out";
    # mkFlake's fresh: the listed packages come from the overlay's own
    # nixpkgs-fresh on every kind of host, last of all overlays, and nothing
    # else changes; no fresh (or []) is no overlay at all; the three mistakes
    # (no input, a name it lacks, a name the engine provides) throw, their
    # message from lib/fresh.nix's check.
    checks.mkflake-fresh =
      let
        # A package set of marked packages, standing in for nixpkgs-fresh.
        freshInput = { outPath = ../../tests/fixtures/fresh; };
        withFresh = { inputs = { nixpkgs-fresh = freshInput; }; fresh = [ "hello" ]; };
        mk = args: self.lib.mkFlake ({ inputs = { }; self = { }; user = "t"; zone = "agent"; inherit hosts; } // args);
        hosts = {
          mac = {
            system = "aarch64-darwin";
            modules = [ { home-manager.users.t.home.stateVersion = "26.11"; } ];
          };
          "t@box" = {
            system = "x86_64-linux";
            modules = [ { home = { username = "t"; homeDirectory = "/home/t"; stateVersion = "26.11"; }; } ];
          };
          nb = {
            system = "x86_64-linux";
            nixos = true;
            modules = [ {
              fileSystems."/" = { device = "/dev/disk/by-label/nixos"; fsType = "ext4"; };
              boot.loader.grub.devices = [ "/dev/vda" ];
              system.stateVersion = "26.11";
              home-manager.users.t.home.stateVersion = "26.11";
            } ];
          };
        };
        plain = mk { };
        fresh = mk withFresh;
        emptyFresh = mk { fresh = [ ]; };
        dotted = mk (withFresh // { fresh = [ "python3Packages.pisteFreshProbe" ]; });
        marked = p: p.hello.pisteFresh or false;
        drv = d: builtins.unsafeDiscardStringContext d.drvPath;
        # A host overlay that sets hello is beaten by fresh, which is last.
        ordered = mk (withFresh // {
          hosts = {
            "t@box" = hosts."t@box" // { overlays = [ (_: prev: { hello = prev.hello.overrideAttrs { pisteFresh = false; }; }) ]; };
          };
        });
        msg = names: input: (import ../../lib/fresh.nix {
          inherit lib names;
          freshInput = input;
          engineOverlay = self.overlays.shared;
        }).check pkgs.stdenv.hostPlatform.system pkgs;
        has = needle: s: s != null && lib.hasInfix needle s;
        box = c: c.homeConfigurations."t@box";
        good = withFresh.inputs.nixpkgs-fresh;
        # nixpkgs-fresh as lib/fresh.nix binds it, once per host system.
        bound = system: import freshInput { inherit system; config.allowUnfree = true; };
        # Another package set of the home's: i686 (built for itself), and
        # aarch64 cross-built here.
        i686 = (box fresh).pkgs.pkgsi686Linux.hello;
        cross = (box fresh).pkgs.pkgsCross.aarch64-multiplatform.hello;
      in
      # A host's own package set takes the bound set: the same derivation, so
      # no other import of nixpkgs-fresh (one would record its platforms).
      assert lib.assertMsg (drv (box fresh).pkgs.hello == drv (bound "x86_64-linux").hello
          && drv fresh.darwinConfigurations.mac.pkgs.hello == drv (bound "aarch64-darwin").hello
          && drv fresh.nixosConfigurations.nb.pkgs.hello == drv (bound "x86_64-linux").hello)
        "mkflake-fresh: a host's own pkgs.hello isn't the bound nixpkgs-fresh's";
      assert lib.assertMsg (marked { hello = i686; } && (i686.pisteLocal or null) == "i686-linux" && !(i686 ? pisteCross))
        "mkflake-fresh: pkgsi686Linux.hello isn't from a nixpkgs-fresh for i686-linux";
      assert lib.assertMsg (marked { hello = cross; } && (cross.pisteLocal or null) == "x86_64-linux" && (cross.pisteCross or null) == "aarch64-linux")
        "mkflake-fresh: pkgsCross.aarch64-multiplatform.hello isn't from a nixpkgs-fresh built here for aarch64-linux";
      assert lib.assertMsg (marked (box fresh).pkgs) "mkflake-fresh: the home's pkgs.hello isn't from nixpkgs-fresh";
      assert lib.assertMsg (marked fresh.darwinConfigurations.mac.pkgs) "mkflake-fresh: the Mac's pkgs.hello isn't from nixpkgs-fresh";
      assert lib.assertMsg (marked fresh.nixosConfigurations.nb.pkgs) "mkflake-fresh: the NixOS host's pkgs.hello isn't from nixpkgs-fresh";
      assert lib.assertMsg (!(marked (box plain).pkgs)) "mkflake-fresh: pkgs.hello is marked without fresh";
      # A dotted path sets one attribute and keeps the rest of its set.
      assert lib.assertMsg
        ((box dotted).pkgs.python3Packages.pisteFreshProbe.pisteFresh && (box dotted).pkgs.python3Packages ? numpy)
        "mkflake-fresh: a dotted path isn't set, or drops the rest of its set";
      assert lib.assertMsg (marked (box ordered).pkgs) "mkflake-fresh: a host overlay comes after fresh";
      assert lib.assertMsg (drv (box fresh).pkgs.jq == drv (box plain).pkgs.jq) "mkflake-fresh: fresh changes an unlisted package";
      assert lib.assertMsg (drv fresh.darwinConfigurations.mac.pkgs.jq == drv plain.darwinConfigurations.mac.pkgs.jq)
        "mkflake-fresh: fresh changes an unlisted package on the Mac";
      assert lib.assertMsg (drv (box emptyFresh).activationPackage == drv (box plain).activationPackage
          && drv emptyFresh.darwinConfigurations.mac.system == drv plain.darwinConfigurations.mac.system
          && drv emptyFresh.nixosConfigurations.nb.config.system.build.toplevel == drv plain.nixosConfigurations.nb.config.system.build.toplevel)
        "mkflake-fresh: fresh = [ ] changes a host";
      # A mistake throws when the package set is used.
      assert lib.assertMsg (throws (box (mk { fresh = [ "hello" ]; })).pkgs.hello.drvPath) "mkflake-fresh: no nixpkgs-fresh input doesn't throw";
      assert lib.assertMsg (throws (box (mk (withFresh // { fresh = [ "no-such-pkg-zz" ]; }))).pkgs.hello.drvPath) "mkflake-fresh: an unknown name doesn't throw";
      assert lib.assertMsg (throws (box (mk (withFresh // { fresh = [ "claude-code" ]; }))).pkgs.hello.drvPath) "mkflake-fresh: an engine name doesn't throw";
      assert lib.assertMsg (msg [ "hello" ] good == null) "mkflake-fresh: a good list is a problem";
      assert lib.assertMsg (has ''nixpkgs-fresh.url = "github:nixos/nixpkgs/nixos-unstable"'' (msg [ "hello" ] null))
        "mkflake-fresh: no input's message lacks the input line";
      assert lib.assertMsg (has "fresh lists hello, but this overlay has no nixpkgs-fresh input" (msg [ "hello" ] null))
        "mkflake-fresh: no input's message is wrong";
      assert lib.assertMsg (has "nixpkgs-fresh has no package no-such-pkg-zz" (msg [ "no-such-pkg-zz" ] good))
        "mkflake-fresh: an unknown name's message is wrong";
      assert lib.assertMsg (has "claude-code comes from the engine (piste.overlays.shared)" (msg [ "claude-code" ] good))
        "mkflake-fresh: an engine name's message is wrong";
      assert lib.assertMsg (has "comes from the engine" (msg [ "claude-code.foo" ] good))
        "mkflake-fresh: a dotted path under an engine name isn't caught";
      pkgs.runCommand "check-mkflake-fresh" { } "touch $out";
    # piste.packages.pnpm: empty by default, and then it changes nothing (no
    # script, no activation entry, no other package); a list puts the piste-pnpm script in
    # home.packages and the install hook in home.activation.pistePnpm, on a
    # Linux home and a Mac's.
    checks.pnpm-option =
      let
        mk = hosts: self.lib.mkFlake { inputs = { }; self = { }; user = "t"; zone = "agent"; inherit hosts; };
        hosts = {
          mac = {
            system = "aarch64-darwin";
            modules = [ { home-manager.users.t.home.stateVersion = "26.11"; } ];
          };
          "t@box" = {
            system = "x86_64-linux";
            roles = [ "dev" ];
            modules = [ { home = { username = "t"; homeDirectory = "/home/t"; stateVersion = "26.11"; }; } ];
          };
        };
        out = mk hosts;
        box = out.homeConfigurations."t@box";
        macHome = out.darwinConfigurations.mac.config.home-manager.users.t;
        set = { piste.packages.pnpm = [ "tsx" "serve@14.2.0" ]; };
        boxOn = (box.extendModules { modules = [ set ]; }).config;
        macOn = (out.darwinConfigurations.mac.extendModules {
          modules = [ { home-manager.users.t = set; } ];
        }).config.home-manager.users.t;
        hasScript = c: lib.any (p: lib.getName p == "piste-pnpm") c.home.packages;
        hookOk = c:
          let data = c.home.activation.pistePnpm.data; in
          lib.hasInfix ''"tsx"'' data && lib.hasInfix ''"serve@14.2.0"'' data;
      in
      assert lib.assertMsg (box.config.piste.packages.pnpm == [ ]) "pnpm-option: the default isn't [ ]";
      assert lib.assertMsg (!hasScript box.config) "pnpm-option: an empty list still installs piste-pnpm";
      assert lib.assertMsg (!(box.config.home.activation ? pistePnpm)) "pnpm-option: an empty list still sets the activation entry";
      # The list adds the script and nothing else to home.packages.
      assert lib.assertMsg (lib.length boxOn.home.packages == lib.length box.config.home.packages + 1)
        "pnpm-option: a list adds more than the script to home.packages";
      assert lib.assertMsg (!hasScript macHome) "pnpm-option: an empty list installs piste-pnpm on the Mac";
      assert lib.assertMsg (!(macHome.home.activation ? pistePnpm)) "pnpm-option: an empty list sets the activation entry on the Mac";
      assert lib.assertMsg (hasScript boxOn && boxOn.home.activation ? pistePnpm && hookOk boxOn)
        "pnpm-option: a list doesn't give the script and the hook on a Linux home";
      assert lib.assertMsg (hasScript macOn && macOn.home.activation ? pistePnpm && hookOk macOn)
        "pnpm-option: a list doesn't give the script and the hook on the Mac's home";
      # A zone's devcontainer takes the same modules as its hosts, so a layer
      # that sets the option must still build its image.
      assert lib.assertMsg ((self.lib.mkDevcontainer {
          system = "x86_64-linux";
          name = "pnpm-option";
          modules = [ set ];
        }).home.config.piste.packages.pnpm == [ "tsx" "serve@14.2.0" ])
        "pnpm-option: a devcontainer's home doesn't have piste.packages.pnpm";
      pkgs.runCommand "check-pnpm-option" { } "touch $out";
    # The Mac's Homebrew names, for `piste pkgs` and `piste pkgs update`; with
    # Homebrew off (homebrew.enable = false), still written: enabled false and
    # no names.
    checks.homebrew-manifest =
      let
        out = self.lib.mkFlake {
          inputs = { };
          self = { };
          user = "t";
          zone = "agent";
          hosts.mac = {
            system = "aarch64-darwin";
            modules = [ { piste.packages.casks.extra = [ "example-app" ]; home-manager.users.t.home.stateVersion = "26.11"; } ];
          };
        };
        config = out.darwinConfigurations.mac.config;
        manifest = c: builtins.fromJSON c.environment.etc."piste/homebrew.json".text;
        json = manifest config;
        off = manifest (out.darwinConfigurations.mac.extendModules {
          modules = [ { homebrew.enable = lib.mkForce false; } ];
        }).config;
      in
      assert lib.assertMsg (json.enabled == true) "homebrew-manifest: enabled isn't true with Homebrew on";
      assert lib.assertMsg (off == { enabled = false; brews = [ ]; casks = [ ]; })
        "homebrew-manifest: with Homebrew off, it isn't enabled false with no names";
      assert lib.assertMsg (lib.elem "example-app" json.casks) "homebrew-manifest: the extra cask isn't in casks";
      assert lib.assertMsg (json.brews == map (b: b.name) config.homebrew.brews)
        "homebrew-manifest: brews aren't nix-darwin's homebrew.brews names";
      assert lib.assertMsg (json.casks == map (c: c.name) config.homebrew.casks)
        "homebrew-manifest: casks aren't nix-darwin's homebrew.casks names";
      pkgs.runCommand "check-homebrew-manifest" { } "touch $out";
    # piste-pnpm against a fake pnpm: outdated lists the declared, unpinned,
    # installed packages with a newer latest (pnpm's exit 1 with JSON is that
    # list; no output and exit 0 is nothing), and fails when pnpm is missing
    # or gives no JSON; upgrade adds every unpinned one; declared prints the
    # list as written.
    checks.${onLinux "piste-pnpm-script"} =
      let
        pnpm = import ../../lib/pnpm.nix;
        script = pnpm.script { inherit pkgs; pnpmPackages = [ "tsx" "serve@14.2.0" "absent" ]; };
        fake = pkgs.writeShellScriptBin "pnpm" ''
          echo "$*" >> "$CALLS"
          case "$*" in
            "list -g --depth=0 --json")
              echo '[{"dependencies":{"tsx":{"version":"4.0.0"},"serve":{"version":"14.2.0"}}}]' ;;
            "outdated -g --format json")
              case "''${FAKE_OUTDATED:-}" in
                broken) echo "ERR_PNPM_META_FETCH_FAIL" >&2; exit 1 ;;
                empty) exit 0 ;;
              esac
              echo '{"tsx":{"current":"4.0.0","latest":"4.19.0"},"serve":{"current":"14.2.0","latest":"14.3.0"},"other":{"current":"1.0.0","latest":"2.0.0"}}'
              exit 1 ;;
          esac
        '';
      in
      pkgs.runCommand "check-piste-pnpm-script" { nativeBuildInputs = [ fake ]; } ''
        export HOME=$TMPDIR CALLS=$TMPDIR/calls
        : > $CALLS
        ${script}/bin/piste-pnpm outdated > got
        printf 'tsx\t4.0.0\t4.19.0\n' > want
        diff want got
        FAKE_OUTDATED=empty ${script}/bin/piste-pnpm outdated > got
        [ ! -s got ]
        if FAKE_OUTDATED=broken ${script}/bin/piste-pnpm outdated > got 2> err; then
          echo "piste-pnpm outdated passed pnpm's failure off as up to date" >&2; exit 1
        fi
        [ ! -s got ]
        grep -q 'gave no JSON' err
        if PATH=${pkgs.coreutils}/bin ${script}/bin/piste-pnpm outdated > got 2> err; then
          echo "piste-pnpm outdated succeeded without pnpm" >&2; exit 1
        fi
        grep -qF "pnpm isn't on PATH" err
        ${script}/bin/piste-pnpm declared > got
        printf 'tsx\nserve@14.2.0\nabsent\n' > want
        diff want got
        ${script}/bin/piste-pnpm upgrade
        grep -qxF 'add -g tsx@latest' $CALLS
        grep -qxF 'add -g absent@latest' $CALLS
        if grep -q serve@ $CALLS || grep -q 'add.*serve' $CALLS; then
          echo "piste-pnpm upgrade touched a pinned entry" >&2; exit 1
        fi
        mkdir $out; cp $CALLS $out/calls
      '';
    # piste.updateSteps: empty by default, and then nothing is installed; a
    # list adds the piste-update-steps script and no other package, on a
    # Linux home, a Mac's and a devcontainer's.
    checks.update-steps-option =
      let
        out = self.lib.mkFlake {
          inputs = { };
          self = { };
          user = "t";
          zone = "agent";
          hosts = {
            mac = {
              system = "aarch64-darwin";
              modules = [ { home-manager.users.t.home.stateVersion = "26.11"; } ];
            };
            "t@box" = {
              system = "x86_64-linux";
              roles = [ "dev" ];
              modules = [ { home = { username = "t"; homeDirectory = "/home/t"; stateVersion = "26.11"; }; } ];
            };
          };
        };
        set = { piste.updateSteps = [ { name = "refresh-plugins"; run = "true"; } ]; };
        box = out.homeConfigurations."t@box";
        boxOn = (box.extendModules { modules = [ set ]; }).config;
        mac = out.darwinConfigurations.mac;
        macOn = mac.extendModules { modules = [ { home-manager.users.t = set; } ]; };
        macHome = m: m.config.home-manager.users.t;
        image = self.lib.mkDevcontainer { system = "x86_64-linux"; name = "update-steps"; modules = [ set ]; };
        hasScript = c: lib.any (p: lib.getName p == "piste-update-steps") c.home.packages;
        added = on: off: lib.length on.home.packages - lib.length off.home.packages;
      in
      assert lib.assertMsg (box.config.piste.updateSteps == [ ]) "update-steps-option: the default isn't [ ]";
      assert lib.assertMsg (!hasScript box.config && !hasScript (macHome mac))
        "update-steps-option: an empty list still installs piste-update-steps";
      assert lib.assertMsg (hasScript boxOn && added boxOn box.config == 1)
        "update-steps-option: a list doesn't add the script alone on a Linux home";
      assert lib.assertMsg (hasScript (macHome macOn) && added (macHome macOn) (macHome mac) == 1)
        "update-steps-option: a list doesn't add the script alone on a Mac's home";
      assert lib.assertMsg (hasScript image.home.config)
        "update-steps-option: a devcontainer's home doesn't take the option";
      pkgs.runCommand "check-update-steps-option" { } "touch $out";
    # piste-update-steps: list, check and run go in the declared order; check
    # never runs a step; a step that fails (in any of its lines) is named,
    # the rest still run, and it exits 1.
    checks.${onLinux "piste-update-steps-script"} =
      let
        script = (import ../../lib/update-steps.nix).script {
          inherit pkgs;
          steps = [
            { name = "zeta"; run = "echo run-zeta >> $CALLS"; check = "printf 'one behind\\ntwo behind'"; }
            { name = "broken"; run = "false\necho past-the-failure >> $CALLS"; check = "echo no network >&2; exit 3"; }
            { name = "bare"; run = "echo run-bare >> $CALLS; exit 4"; check = null; }
            { name = "alpha"; run = "read -r answer; echo \"run-alpha $answer\" >> $CALLS"; check = "true"; }
          ];
        };
        ok = (import ../../lib/update-steps.nix).script {
          inherit pkgs;
          steps = [ { name = "fine"; run = "new-tool"; check = "new-tool"; } ];
        };
      in
      pkgs.runCommand "check-piste-update-steps-script" { } ''
        export HOME=$TMPDIR CALLS=$TMPDIR/calls
        : > $CALLS
        steps=${script}/bin/piste-update-steps
        $steps list > got
        printf 'zeta\nbroken\nbare\nalpha\n' > want
        diff want got

        rc=0; $steps check > got 2> err || rc=$?
        [ $rc -eq 1 ]
        cat > want <<'EOF'
        zeta: one behind
        zeta: two behind
        broken: no network
        bare: no check declared; it would run
        alpha: nothing to report
        EOF
        diff want got
        echo 'piste-update-steps: failed: broken (exit 3)' > want
        diff want err
        [ ! -s $CALLS ]

        rc=0; echo yes | $steps run > got 2> err || rc=$?
        [ $rc -eq 1 ]
        printf 'run-zeta\nrun-bare\nrun-alpha yes\n' > want
        diff want $CALLS
        printf 'zeta...\nbroken...\nbare...\nalpha...\n' > want
        diff want got
        echo 'piste-update-steps: failed: broken (exit 1), bare (exit 4)' > want
        diff want err

        # A tool that came with the switch is found, and success is exit 0.
        mkdir -p $HOME/.nix-profile/bin
        printf '#!${pkgs.runtimeShell}\necho found\n' > $HOME/.nix-profile/bin/new-tool
        chmod +x $HOME/.nix-profile/bin/new-tool
        ${ok}/bin/piste-update-steps check > got
        echo 'fine: found' > want
        diff want got
        ${ok}/bin/piste-update-steps run

        rc=0; $steps > got 2> err || rc=$?
        [ $rc -eq 2 ]
        grep -q '^usage: piste-update-steps list|check|run$' err
        touch $out
      '';
    # The starters' stateVersions are the releases at the engine's pin: a new
    # Mac starts at nix-darwin's newest system.stateVersion (not the engine's
    # mkDefault 4), and every new home at home-manager's release. A lock bump
    # that moves past them fails here: set the templates' literals to the new
    # values and re-render the instances (PISTE_UPDATE_INSTANCES=1 go test
    # ./internal/overlay/).
    checks.template-stateversion =
      let
        fx = ../../tests/fixtures/template;
        layer = (import ../../tests/fixtures/layer/flake.nix).outputs {
          self = { outPath = ../../tests/fixtures/layer; };
          piste = self;
        };
        # An instance, the layer ones with the fixture layer as their input.
        of = dir: (import (fx + "/${dir}/flake.nix")).outputs {
          self = { outPath = fx + "/${dir}"; };
          piste = self;
          inherit layer;
        };
        macs = lib.genAttrs [ "darwin" "two-hosts" "layer-darwin" ] (d: (of d).darwinConfigurations.jane-mac.config);
        # A NixOS host starts at a release of its own, and so does its home.
        nixos = (of "nixos").nixosConfigurations.devbox.config;
        homes = lib.mapAttrs (_: c: c.home-manager.users.jane.home) macs
          // lib.mapAttrs (_: d: (of d).homeConfigurations."jane@devbox".config.home)
            { linux = "linux"; two-hosts-linux = "two-hosts"; layer-linux = "layer-linux"; }
          // { nixos = nixos.home-manager.users.jane.home; };
        release = homes.linux.version.release;
        badMacs = lib.filterAttrs (_: c: c.system.stateVersion != c.system.maxStateVersion) macs;
        badHomes = lib.filterAttrs (_: h: h.stateVersion != release) homes;
      in
      assert lib.assertMsg (badMacs == { })
        "template-stateversion: system.stateVersion isn't nix-darwin's newest (${toString macs.darwin.system.maxStateVersion}): ${toString (lib.mapAttrsToList (n: c: "${n} has ${toString c.system.stateVersion}") badMacs)}";
      assert lib.assertMsg (badHomes == { })
        "template-stateversion: home.stateVersion isn't home-manager's release ${release}: ${toString (lib.mapAttrsToList (n: h: "${n} has ${h.stateVersion}") badHomes)}";
      # A new NixOS machine starts at nixpkgs' release.
      assert lib.assertMsg (nixos.system.stateVersion == nixos.system.nixos.release)
        "template-stateversion: system.stateVersion isn't NixOS' release ${nixos.system.nixos.release}: the nixos instance has ${nixos.system.stateVersion}";
      pkgs.runCommand "check-template-stateversion" { } "touch $out";

    # The agent-bundle validator against a minimal bundle fixture.
    checks.devcontainer-agent-bundle =
      self.lib.validateAgentBundle pkgs ../../tests/fixtures/agent-bundle;

    # piste.agents resolver: golden link map, composed
    # instruction blocks, and the zone / collision / silent-drop guards, all
    # against fixture zones in tests/fixtures/agents.
    checks.agents-resolver =
      let
        t = import ../../tests/agents.nix { inherit lib; };
        failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) t.negatives);
        golden = ../../tests/fixtures/agents/golden;
      in
      if failed != [ ] then
        throw "agents-resolver: negative case(s) did not fail as expected: ${lib.concatStringsSep ", " failed}"
      else
        pkgs.runCommand "check-agents-resolver" {
          nativeBuildInputs = [ pkgs.python3 pkgs.nix ];
          linkmap = builtins.toJSON t.golden.linkmap;
          profile = builtins.toJSON t.golden.profile;
          claude = t.golden.blocks.claude;
          codex = t.golden.blocks.codex;
          agyLinkmap = builtins.toJSON t.golden.agyLinkmap;
          agyBlock = t.golden.agyBlock;
          roles = builtins.toJSON t.golden.roles;
          passAsFile = [ "linkmap" "profile" "claude" "codex" "agyLinkmap" "agyBlock" "roles" ];
        } ''
          python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), indent=2, sort_keys=True))' \
            "$linkmapPath" > linkmap.json
          diff -u ${golden}/linkmap.json linkmap.json
          # A throw's message, which tryEval can't see: evaluate the probe here.
          export NIX_STATE_DIR=$TMPDIR/nix-state NIX_LOG_DIR=$TMPDIR/nix-log NIX_CONF_DIR=$TMPDIR HOME=$TMPDIR
          ! nix-instantiate --eval --strict --readonly-mode -E \
            'let t = import ${self}/tests/agents.nix { lib = import ${inputs.nixpkgs}/lib; }; in t.probes.unknownTier' 2> tier.err
          grep -q "unknown tier 'gigantic'" tier.err || { echo "agents-resolver: the unknown-tier error does not name the tier:"; cat tier.err; exit 1; }
          python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), indent=2, sort_keys=True))' \
            "$profilePath" > profile.json
          diff -u ${golden}/profile-lean.json profile.json
          diff -u ${golden}/claude-block.md "$claudePath"
          diff -u ${golden}/codex-block.md "$codexPath"
          python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), indent=2, sort_keys=True))' \
            "$agyLinkmapPath" > agy-linkmap.json
          diff -u ${golden}/linkmap-agy.json agy-linkmap.json
          diff -u ${golden}/antigravity-block.md "$agyBlockPath"
          # Roles: every rendered file at its $HOME path, and the export.
          python3 - "$rolesPath" <<'PY'
          import json, pathlib, sys
          d = json.load(open(sys.argv[1]))
          for f in d["files"]:
              p = pathlib.Path("roles/home") / f["target"]
              p.parent.mkdir(parents=True, exist_ok=True)
              p.write_text(f["content"])
          pathlib.Path("roles/export.json").write_text(json.dumps(d["export"], indent=2, sort_keys=True) + "\n")
          PY
          diff -ru ${golden}/roles/home roles/home
          diff -u ${golden}/roles/export.json roles/export.json
          touch $out
        '';

    # The agent hooks (agents/hooks): piste-guard and the subagent guards. The
    # engine itself is tested in Go (checks.piste).
    checks.agents-hooks = pkgs.runCommand "check-agents-hooks" {
      nativeBuildInputs = [ pkgs.python3 pkgs.git pkgs.gitleaks pkgs.jq pkgs.bash pkgs.coreutils ];
    } ''
      cp -r ${../../tests/agents} tests
      chmod -R u+w tests
      patchShebangs tests/fakes
      PISTE_HOOKS_DIR=${../../agents/hooks} PISTE_ROLES_DIR=${../../agents/agents} \
      PISTE_GUARD_PY=${../../agents/hooks/piste-guard.py} HOME=$TMPDIR \
        python3 -m unittest discover -s tests -v
      touch $out
    '';

    # The registry derivation: a work registry of the shared
    # zone builds, loads back verified, carries no personal item, and
    # offers the agent-registry skill.
    checks.agents-registry =
      let
        reg = self.lib.mkAgentRegistry {
          inherit pkgs;
          zone = "work";
          sources = [ { name = "piste-agents"; zone = "shared"; store = ../../agents; } ];
        };
        pisteGo = piste.piste-go; # tested by checks.piste
      in
      pkgs.runCommand "check-agents-registry" { nativeBuildInputs = [ pkgs.jq ]; } ''
        export HOME=$TMPDIR
        jq -e '.zone == "work" and ([.items[].id | select(startswith("personal:"))] | length == 0)' ${reg}/registry.json
        ${pisteGo}/bin/piste agents --registry ${reg} show shared:skill/agent-registry | grep -q '^trust: *first-party'
        ${pisteGo}/bin/piste agents --registry ${reg} search --harness codex registry | grep -q '^shared:skill/agent-registry'
        touch $out
      '';

    # Any zone name works: an `agent` host resolves its own
    # zone's skills, and the zone guard holds for it as for personal / work.
    # A host zone of shared, a malformed name, or a source of another zone
    # fails evaluation.
    checks.agents-open-zones =
      let
        agent = extra: agentHome [ agentZone extra ];
        drv = extra: (agent extra).activationPackage.drvPath;
        links = (agent { }).config.piste.agents.resolved.links;
        bare = z: (bareHome z).activationPackage.drvPath;
        accepted = lib.filter (z: !throws (bare z)) [ "shared" "Work" "a:b" "my zone" "-x" "../x" ];
      in
      assert lib.assertMsg (!throws (drv { })) "agents-open-zones: an `agent` host fails to evaluate";
      assert lib.assertMsg (lib.any (l: l.name == "beta2" && l.repo == "agent") links)
        "agents-open-zones: the `agent` host does not link its own skill beta2";
      assert lib.assertMsg (!throws (bare "agent"))
        "agents-open-zones: an `agent` host with only the shared zone fails to evaluate";
      assert lib.assertMsg (accepted == [ ])
        "agents-open-zones: host zone(s) accepted: ${lib.concatMapStringsSep ", " (z: "\"${z}\"") accepted}";
      assert lib.assertMsg (throws (drv {
        piste.agents.sources.intruder = {
          zone = "work";
          store = ../../tests/fixtures/agents/work;
          workdir = "/nonexistent";
        };
      })) "agents-open-zones: a work source on an `agent` host is accepted";
      # The engine's skill links point into the piste checkout:
      # ~/piste by default, wherever piste.checkout says otherwise.
      assert lib.assertMsg
        ((agent { }).config.piste.agents.sources.piste-agents.workdir
          == "${(agent { }).config.home.homeDirectory}/piste/agents")
        "agents-open-zones: the engine's workdir is not <home>/piste/agents by default";
      assert lib.assertMsg
        ((agent { piste.checkout = "/srv/ck"; }).config.piste.agents.sources.piste-agents.workdir == "/srv/ck/agents")
        "agents-open-zones: the engine's workdir does not follow piste.checkout";
      pkgs.runCommand "check-agents-open-zones" { } "touch $out";

    # lib.zoneChecks against fixtures. A clean `agent`
    # overlay's checks build; a registry or bundle naming another zone fails
    # to build; a home of another zone, or a withSource that drops the
    # foreign source, fails evaluation. zone-unapproved-rejected comes only
    # for a deny zone that doesn't allow its fixture's marketplace, which
    # evaluates where no policy denies it (so only the policy can refuse it).
    checks.zone-checks-selftest =
      let
        fx = ../../tests/fixtures/zone-checks;
        home = (agentHome [ agentZone ]).config;
        # `agent` hosts: one with no zone source, so no [policy]; one whose
        # zone denies unlisted items but allows github:*.
        noPolicy = m: (agentHome [ { piste.agents = { enable = true; zone = "agent"; }; } m ]).config;
        wildcard = m: (agentHome [ {
          piste.agents = {
            enable = true;
            zone = "agent";
            sources.agent = {
              zone = "agent";
              store = fx + "/deny-wildcard";
              workdir = "/nonexistent";
            };
          };
        } m ]).config;
        unapproved = {
          piste.agents.sources.zone-check-unapproved = {
            zone = "agent";
            store = ../../lib/fixtures/unapproved;
            workdir = "/nonexistent";
          };
        };
        good = self.lib.zoneChecks {
          inherit pkgs;
          zone = "agent";
          homes.h = home;
          withSource = m: (agentHome [ agentZone m ]).config;
          bundle = fx + "/good-bundle";
          registry = fx + "/good-registry";
        };
        bad = self.lib.zoneChecks {
          inherit pkgs;
          zone = "agent";
          homes.h = home;
          bundle = fx + "/bad-bundle";
          registry = fx + "/bad-registry";
        };
        failure = pkgs.testers.testBuildFailure;
      in
      assert lib.assertMsg
        (lib.attrNames good == [ "zone-bundle" "zone-clean" "zone-foreign-rejected" "zone-registry" "zone-unapproved-rejected" ])
        "zone-checks-selftest: zoneChecks returned ${toString (lib.attrNames good)}";
      assert lib.assertMsg (lib.attrNames bad == [ "zone-bundle" "zone-clean" "zone-registry" ])
        "zone-checks-selftest: zone-foreign-rejected without withSource";
      assert lib.assertMsg
        (throws (self.lib.zoneChecks { inherit pkgs; zone = "work"; homes.h = home; }).zone-clean.drvPath)
        "zone-checks-selftest: zone-clean passes an `agent` home as zone work";
      assert lib.assertMsg
        (throws (self.lib.zoneChecks { inherit pkgs; zone = "agent"; homes.h = (bareHome "personal").config; }).zone-clean.drvPath)
        "zone-checks-selftest: zone-clean passes a home whose own zone is personal";
      assert lib.assertMsg
        (throws (self.lib.zoneChecks { inherit pkgs; zone = "agent"; homes.h = home; withSource = _: home; }).zone-foreign-rejected.drvPath)
        "zone-checks-selftest: zone-foreign-rejected passes a withSource that drops the foreign source";
      assert lib.assertMsg
        (throws (self.lib.zoneChecks { inherit pkgs; zone = "agent"; homes.h = home; withSource = _: home; }).zone-unapproved-rejected.drvPath)
        "zone-checks-selftest: zone-unapproved-rejected passes a withSource that drops the unapproved source";
      assert lib.assertMsg
        (!(self.lib.zoneChecks { inherit pkgs; zone = "agent"; homes.h = (bareHome "agent").config; withSource = noPolicy; }
          ? zone-unapproved-rejected))
        "zone-checks-selftest: zone-unapproved-rejected for a zone with no deny policy";
      assert lib.assertMsg ((lib.importTOML (fx + "/deny-wildcard/agents.toml")).policy.unlisted or "" == "deny")
        "zone-checks-selftest: the deny-wildcard fixture is no longer deny-unlisted";
      assert lib.assertMsg
        (!(self.lib.zoneChecks { inherit pkgs; zone = "agent"; homes.h = wildcard { }; withSource = wildcard; }
          ? zone-unapproved-rejected))
        "zone-checks-selftest: zone-unapproved-rejected for a deny zone that allows github:*";
      assert lib.assertMsg (!throws { inherit ((noPolicy unapproved).piste.agents.resolved) links deferred; })
        "zone-checks-selftest: the unapproved fixture source fails to evaluate where no policy denies it";
      assert lib.assertMsg (throws (self.lib.zoneChecks { inherit pkgs; zone = "shared"; homes.h = home; }).zone-clean.drvPath)
        "zone-checks-selftest: zone = \"shared\" accepted";
      assert lib.assertMsg (throws (self.lib.zoneChecks { inherit pkgs; zone = "agent"; homes = { }; }).zone-clean.drvPath)
        "zone-checks-selftest: zone-clean with no homes passes";
      pkgs.runCommand "check-zone-checks-selftest" { } ''
        ${lib.concatMapStrings (c: "test -e ${c}\n") (lib.attrValues good)}
        grep -q 'personal:skill/x' ${failure bad.zone-registry}/testBuildFailure.log
        grep -q 'intruder (work)' ${failure bad.zone-bundle}/testBuildFailure.log
        touch $out
      '';

    # lib.mkFlake over a fixture overlay: a darwin host with
    # an alias, a home host with a role and its own nixpkgs overlay, a NixOS
    # host with a role (its home wired as a Mac's is, the engine's piste and
    # overlays.shared in the system), and the
    # engine's packages and apps re-exported beside the overlay's. The zone
    # (`agent`, a deny zone) gets its registry, bundle and devcontainer, and
    # every zone check builds; an overlay with no agents/ gets hosts and the
    # zone checks that need none. Smaller calls, evaluated only: a Mac-only
    # overlay gets packages and checks for Linux and for an x86_64-darwin
    # host, an overlay package replaces the engine's of that name whole,
    # attrsets do for the per-system arguments, and bad hosts, a role that
    # isn't one, an unknown devcontainer or bundle key, or an overlay check
    # named like a zone check throw (the new refusals with their messages).
    checks.mkflake-fixture =
      let
        fx = ../../tests/fixtures/mkflake;
        out = self.lib.mkFlake {
          inputs = { };
          self = { };
          user = "t";
          zone = "agent";
          hosts = {
            mac = {
              system = "aarch64-darwin";
              modules = [ (fx + "/hosts/mac.nix") ];
              aliases = [ "mac-alias" ];
            };
            "t@box" = {
              system = "x86_64-linux";
              roles = [ "dev" ];
              modules = [ (fx + "/hosts/box.nix") ];
              overlays = [ (final: prev: { mkflake-probe = prev.hello; }) ];
            };
            # Named ahead of "t@box" (see the zone checks below).
            nb = nbHost;
          };
          packages = system: { probe = inputs.nixpkgs.legacyPackages.${system}.hello; };
          agents = ../../tests/fixtures/agents/agent;
          bundle.presets = [ "shared:bundle/base" ];
          devcontainer.name = "mkflake-fixture";
          checks = _: { probe = pkgs.runCommand "mkflake-probe" { } "touch $out"; };
        };
        mk = args: self.lib.mkFlake ({ inputs = { }; self = { }; user = "t"; zone = "agent"; } // args);
        nbHost = {
          system = "x86_64-linux";
          nixos = true;
          roles = [ "dev" ];
          modules = [ (fx + "/hosts/nix.nix") ];
        };
        # An overlay with only a NixOS host: withSource is its home's.
        nixosOnly = mk { hosts.nb = nbHost; };
        # Image-shaped NixOS hosts, as host add carries them: an EC2 image
        # sets networking.hostName = mkDefault "" (as GCE, Azure and
        # DigitalOcean do), which the host's name must beat without a
        # conflict; a Proxmox container forces it to "" unless
        # proxmoxLXC.manageHostName (host add warns), asserted so a nixpkgs
        # change is noticed. The base's own defaults evaluate beside each
        # image's, and its PermitRootLogin "no" gives way to an image's own
        # (GCE's mkDefault, EC2's plain value) without a conflict. Only those
        # options are evaluated.
        imageHost = image: {
          system = "x86_64-linux";
          nixos = true;
          modules = [
            ({ modulesPath, ... }: { imports = [ (modulesPath + "/virtualisation/${image}.nix") ]; })
          ];
        };
        images = mk {
          hosts = {
            ec2 = imageHost "amazon-image";
            gce = imageHost "google-compute-image";
            vm = imageHost "proxmox-image";
            ct = imageHost "proxmox-lxc";
          };
        };
        rootLogin = h: h.config.services.openssh.settings.PermitRootLogin;
        # The base's defaults, as it sets them, read on a host.
        baseDefaults = h:
          let c = h.config; in
          c.programs.zsh.enable && c.security.sudo.enable && !c.documentation.doc.enable
          && c.services.openssh.enable && !c.services.openssh.settings.PasswordAuthentication
          && !c.services.openssh.settings.KbdInteractiveAuthentication && c.programs.nix-ld.enable
          && c.users.users.t.isNormalUser && lib.getName c.users.users.t.shell == "zsh";
        # A home host with the shared zone only.
        bareBox = {
          system = "x86_64-linux";
          modules = [
            inputs.sops-nix.homeManagerModules.sops
            self.homeManagerModules.agents
            {
              home = { username = "t"; homeDirectory = "/home/t"; stateVersion = "24.05"; };
              piste.agents = { enable = true; zone = "agent"; };
            }
          ];
        };
        # An overlay with no agents/ of its own: shared content only.
        noAgents = mk { hosts."t@box" = bareBox; };
        # A Mac-only overlay, one of its hosts on x86_64-darwin (which nixpkgs
        # no longer builds for; nothing here evaluates that host).
        macOnly = mk {
          hosts = {
            mac = { system = "aarch64-darwin"; modules = [ (fx + "/hosts/mac.nix") ]; };
            old = { system = "x86_64-darwin"; };
          };
        };
        # An overlay package named like an engine one replaces it whole.
        hello = inputs.nixpkgs.legacyPackages.x86_64-linux.hello;
        swapped = (mk {
          hosts."t@box" = bareBox;
          packages = _: { piste = hello; };
        }).packages.x86_64-linux;
        # Attrsets where functions of the system may go; the probe module
        # needs the special arg probeArg.
        probeModule = { probeArg, ... }: { home.sessionVariables.PROBE = probeArg; };
        attrs = mk {
          hosts."t@box" = bareBox // { modules = bareBox.modules ++ [ probeModule ]; };
          extraSpecialArgs.probeArg = "probe";
          packages.probe = hello;
          checks.probe = pkgs.emptyFile;
          devcontainer = {
            name = "mkflake-attrs";
            modules = [ probeModule ];
            extraSpecialArgs.probeArg = "probe";
          };
        };
        # Hosts mkFlake refuses: forcing its outputs' names throws.
        badHosts = {
          alias-is-a-host = { a = { system = "aarch64-darwin"; aliases = [ "b" ]; }; b.system = "aarch64-darwin"; };
          alias-twice.a = { system = "aarch64-darwin"; aliases = [ "x" "x" ]; };
          alias-on-two-hosts = { a = { system = "aarch64-darwin"; aliases = [ "x" ]; }; b = { system = "aarch64-darwin"; aliases = [ "x" ]; }; };
          alias-on-linux."t@box" = { system = "x86_64-linux"; aliases = [ "y" ]; };
          unknown-key."t@box" = { system = "x86_64-linux"; role = [ "dev" ]; };
          other-system."t@box".system = "x86_64-windows";
          no-system."t@box".modules = [ ];
        };
        acceptedHosts = lib.attrNames (lib.filterAttrs
          (_: hosts: !throws (lib.attrNames (mk { inherit hosts; }).darwinConfigurations))
          badHosts);
        # Arguments mkFlake refuses, end to end (checks.mkflake-mistakes has
        # each host rule's own text): a role that isn't one of lib/roles.nix
        # (another name in homeManagerModules or nixosModules included, on
        # each kind of host) and a devcontainer or bundle key it doesn't read
        # (devcontainer.overlays, which mkDevcontainer takes, included).
        boxWith = roles: { "t@box" = bareBox // { inherit roles; }; };
        badArgs = lib.genAttrs [ "vscode" "sops" "agents" "packages" "secrets" "nope" ] (r: { hosts = boxWith [ "dev" r ]; })
          // {
            mac-role.hosts.mac = { system = "aarch64-darwin"; roles = [ "packages" ]; };
            nixos-role.hosts.nb = nbHost // { roles = [ "sops" ]; };
            devcontainer-overlays = { hosts = boxWith [ ]; devcontainer = { name = "x"; overlays = [ ]; }; };
            bundle-zone = { hosts = boxWith [ ]; agents = ../../tests/fixtures/agents/agent; bundle = { presets = [ ]; zone = "agent"; }; };
          };
        acceptedArgs = lib.attrNames (lib.filterAttrs
          (_: args: !throws (lib.attrNames (mk args).darwinConfigurations))
          badArgs);
        # What mkFlake says: its message, with the throw handed back as a value.
        said = args: (import ../../lib/mk-flake.nix { piste = self; fail = msg: { error = msg; }; }
          ({ inputs = { }; self = { }; user = "t"; zone = "agent"; } // args)).error or "(no error)";
        saying = name: want: lib.optional (said badArgs.${name} != want) "${name}: ${said badArgs.${name}}";
        rolesAre = "roles are ${lib.concatStringsSep ", " (import ../../lib/roles.nix)}";
        wrongWords =
          saying "vscode" "mkFlake: host t@box: unknown role vscode (${rolesAre})"
          ++ saying "mac-role" "mkFlake: host mac: unknown role packages (${rolesAre})"
          ++ saying "nixos-role" "mkFlake: host nb: unknown role sops (${rolesAre})"
          ++ saying "devcontainer-overlays" "mkFlake: devcontainer: unknown key overlays (devcontainer takes name, modules, extraSpecialArgs)"
          ++ saying "bundle-zone" "mkFlake: bundle: unknown key zone (bundle takes presets)"
          ++ lib.optional (said { hosts = boxWith [ "sops" "nope" ]; }
              != "mkFlake: host t@box: unknown role sops (${rolesAre})\nmkFlake: host t@box: unknown role nope (${rolesAre})")
            "two bad roles: ${said { hosts = boxWith [ "sops" "nope" ]; }}"
          # A role that isn't a string (a module, say) still gets its line.
          ++ lib.optional (said { hosts = boxWith [ (x: x) ]; }
              != "mkFlake: host t@box: unknown role <function> (${rolesAre})")
            "a function role: ${said { hosts = boxWith [ (x: x) ]; }}"
          ++ lib.optional (said { hosts = boxWith (import ../../lib/roles.nix); } != "(no error)")
            "every role: ${said { hosts = boxWith (import ../../lib/roles.nix); }}";
        checksOf = o: lib.attrNames o.checks.x86_64-linux;
        darwin = out.darwinConfigurations;
        box = out.homeConfigurations."t@box";
        nb = out.nixosConfigurations.nb;
        nbHome = nb.config.home-manager.users.t;
      in
      assert lib.assertMsg (lib.attrNames darwin == [ "mac" "mac-alias" ])
        "mkflake-fixture: darwinConfigurations = ${toString (lib.attrNames darwin)}";
      assert lib.assertMsg (darwin.mac-alias.system.drvPath == darwin.mac.system.drvPath)
        "mkflake-fixture: the alias is a different system";
      assert lib.assertMsg (darwin.mac.config.home-manager.users.t.home.username == "t")
        "mkflake-fixture: the darwin host has no home-manager user t";
      # The Mac's AI tools are the engine's (overlays.ai), not nixpkgs' own.
      assert lib.assertMsg ((darwin.mac.pkgs.pisteOverlays.ai or false)
          && darwin.mac.pkgs.codex.version == (pkgs.extend self.overlays.ai).codex.version)
        "mkflake-fixture: the darwin host's nixpkgs.overlays lack overlays.ai";
      assert lib.assertMsg (box.config.piste.roles.dev.editor.enable or false)
        "mkflake-fixture: roles = [ \"dev\" ] did not import the dev role";
      assert lib.assertMsg (box.pkgs ? mkflake-probe)
        "mkflake-fixture: the home host's overlays are not applied";
      assert lib.assertMsg (lib.attrNames out.nixosConfigurations == [ "nb" ])
        "mkflake-fixture: nixosConfigurations = ${toString (lib.attrNames out.nixosConfigurations)}";
      assert lib.assertMsg (!(out.homeConfigurations ? nb) && !(darwin ? nb))
        "mkflake-fixture: the NixOS host is also a home-manager or darwin configuration";
      assert lib.assertMsg (nb.config.networking.hostName == "nb")
        "mkflake-fixture: the NixOS host's hostName is ${nb.config.networking.hostName}, not its name";
      assert lib.assertMsg (images.nixosConfigurations.ec2.config.networking.hostName == "ec2")
        "mkflake-fixture: an EC2 image host's hostName is ${images.nixosConfigurations.ec2.config.networking.hostName}, not its name";
      assert lib.assertMsg (images.nixosConfigurations.ct.config.networking.hostName == "")
        "mkflake-fixture: a Proxmox container's hostName is no longer forced to \"\" (nixpkgs changed: revisit host add's hostname warning)";
      assert lib.assertMsg (lib.all baseDefaults (lib.attrValues images.nixosConfigurations))
        "mkflake-fixture: an image host lacks one of the base's defaults";
      assert lib.assertMsg (lib.mapAttrs (_: rootLogin) images.nixosConfigurations
          == { ec2 = "prohibit-password"; gce = "prohibit-password"; vm = "no"; ct = "no"; } && rootLogin nb == "no")
        "mkflake-fixture: PermitRootLogin is ${builtins.toJSON (lib.mapAttrs (_: rootLogin) images.nixosConfigurations)} on the images and ${rootLogin nb} on a plain host, not the image's own and \"no\"";
      assert lib.assertMsg (nbHome.piste.roles ? dev)
        "mkflake-fixture: roles = [ \"dev\" ] did not reach the NixOS host's home";
      assert lib.assertMsg (nbHome ? sops && nbHome.piste ? agents)
        "mkflake-fixture: the NixOS host's home lacks the sops or agents module";
      # (piste has a name, piste-<version>, and no pname.)
      assert lib.assertMsg (lib.elem "piste" (map lib.getName nb.config.environment.systemPackages))
        "mkflake-fixture: the NixOS host doesn't install the engine's piste";
      # nixpkgs has a claude-code of its own, so overlays.shared's mark is
      # what tells it applied.
      assert lib.assertMsg (nb.pkgs.pisteOverlays.shared or false)
        "mkflake-fixture: the NixOS host's nixpkgs.overlays lack overlays.shared";
      assert lib.assertMsg (nb.config.home-manager.extraSpecialArgs.piste == self)
        "mkflake-fixture: the NixOS host's home-manager.extraSpecialArgs.piste isn't the engine";
      # The zone checks that need withSource evaluate through the NixOS home
      # (the agent zone's deny policy, read from it, adds the unapproved one).
      assert lib.assertMsg
        (checksOf nixosOnly == [ "zone-clean" "zone-foreign-rejected" "zone-unapproved-rejected" ]
          && lib.all (c: lib.isString c.drvPath) (lib.attrValues nixosOnly.checks.x86_64-linux))
        "mkflake-fixture: a NixOS-only overlay gets checks ${toString (checksOf nixosOnly)}";
      assert lib.assertMsg
        (out.packages.x86_64-linux.piste.drvPath == self.packages.x86_64-linux.piste.drvPath
          && out.packages.x86_64-linux ? probe)
        "mkflake-fixture: packages are not the engine's plus the overlay's";
      assert lib.assertMsg (out.apps.x86_64-linux.piste.program == self.apps.x86_64-linux.piste.program)
        "mkflake-fixture: apps are not the engine's";
      # nb is named first: these (and their builds below) would fail if
      # withSource took it for a home-manager host.
      assert lib.assertMsg
        (checksOf out == [ "probe" "zone-bundle" "zone-clean" "zone-foreign-rejected" "zone-registry" "zone-unapproved-rejected" ])
        "mkflake-fixture: checks.x86_64-linux = ${toString (checksOf out)}";
      assert lib.assertMsg
        (lib.all (n: out.packages.x86_64-linux ? ${n}) [ "agent-registry" "agent-bundle" "devcontainer" "devcontainer-load" ])
        "mkflake-fixture: the zone's linux packages are missing";
      assert lib.assertMsg
        (out.packages.aarch64-darwin ? agent-registry && !(out.packages.aarch64-darwin ? agent-bundle))
        "mkflake-fixture: aarch64-darwin wants agent-registry and no agent-bundle";
      assert lib.assertMsg (checksOf noAgents == [ "zone-clean" "zone-foreign-rejected" ])
        "mkflake-fixture: an overlay with no agents/ gets checks ${toString (checksOf noAgents)}";
      assert lib.assertMsg (!(noAgents.packages.x86_64-linux ? agent-registry))
        "mkflake-fixture: an overlay with no agents/ gets an agent-registry";
      assert lib.assertMsg
        (lib.attrNames macOnly.packages == [ "aarch64-darwin" "aarch64-linux" "x86_64-darwin" "x86_64-linux" ])
        "mkflake-fixture: an overlay with an x86_64-darwin host has packages for ${toString (lib.attrNames macOnly.packages)}";
      assert lib.assertMsg (swapped.piste.drvPath == hello.drvPath && !(swapped.piste ? piste-go))
        "mkflake-fixture: the overlay's piste is merged into the engine's, not put in its place";
      assert lib.assertMsg (lib.attrNames out.checks == [ "aarch64-darwin" "aarch64-linux" "x86_64-linux" ])
        "mkflake-fixture: checks only for ${toString (lib.attrNames out.checks)}";
      assert lib.assertMsg
        (lib.attrNames macOnly.checks == lib.attrNames macOnly.packages
          && checksOf macOnly == [ "zone-clean" "zone-foreign-rejected" "zone-unapproved-rejected" ])
        "mkflake-fixture: a Mac-only overlay has checks ${toString (lib.attrNames macOnly.checks)}, on x86_64-linux ${toString (checksOf macOnly)}";
      assert lib.assertMsg
        (throws (checksOf (mk { hosts."t@box" = bareBox; checks = _: { zone-clean = pkgs.emptyFile; }; })))
        "mkflake-fixture: an overlay check named zone-clean is accepted";
      assert lib.assertMsg (acceptedHosts == [ ])
        "mkflake-fixture: mkFlake accepts the bad hosts ${toString acceptedHosts}";
      assert lib.assertMsg (acceptedArgs == [ ])
        "mkflake-fixture: mkFlake accepts the bad arguments ${toString acceptedArgs}";
      assert lib.assertMsg (wrongWords == [ ])
        "mkflake-fixture: mkFlake's messages: ${lib.concatStringsSep "; " wrongWords}";
      assert lib.assertMsg (attrs.homeConfigurations."t@box".config.home.sessionVariables.PROBE == "probe")
        "mkflake-fixture: extraSpecialArgs as an attrset does not reach the home host";
      assert lib.assertMsg
        (attrs.packages.aarch64-darwin.probe == hello && checksOf attrs == [ "probe" "zone-clean" "zone-foreign-rejected" ])
        "mkflake-fixture: packages / checks as attrsets give checks ${toString (checksOf attrs)}";
      assert lib.assertMsg (lib.isString attrs.packages.x86_64-linux.devcontainer.drvPath)
        "mkflake-fixture: devcontainer.extraSpecialArgs as an attrset does not reach the image's home";
      # The NixOS host's toplevel, evaluated (its assertions with it), not built.
      pkgs.runCommand "check-mkflake-fixture" {
        nb = builtins.unsafeDiscardStringContext nb.config.system.build.toplevel.drvPath;
      } ''
        ${lib.concatMapStrings (c: "test -e ${c}\n") (lib.attrValues out.checks.${system} ++ lib.attrValues noAgents.checks.${system})}
        touch $out
      '';

    # The host mistakes mkFlake throws on, asserted by their exact text (mkFlake
    # puts "mkFlake: " before each): lib/host-mistakes.nix imported directly,
    # with the roles mkFlake gives it (lib/roles.nix, each a home-manager
    # module of the engine's). Each case breaks one rule, except the ones that
    # pin the order when several break; valid-hosts gets no message.
    checks.mkflake-mistakes =
      let
        roles = import ../../lib/roles.nix;
        m = import ../../lib/host-mistakes.nix { inherit lib roles; };
        mac = { system = "aarch64-darwin"; };
        keys = "system, modules, overlays, roles, aliases, nixos";
        rolesAre = "roles are ${lib.concatStringsSep ", " roles}";
        cases = {
          alias-is-a-host = {
            hosts = { a = mac // { aliases = [ "b" ]; }; b = mac; };
            want = [ "alias b is also a host's name" ];
          };
          alias-twice = {
            hosts.a = mac // { aliases = [ "x" "x" ]; };
            want = [ "alias x is given more than once" ];
          };
          alias-on-two-hosts = {
            hosts = { a = mac // { aliases = [ "x" ]; }; b = mac // { aliases = [ "x" ]; }; };
            want = [ "alias x is given more than once" ];
          };
          alias-on-linux = {
            hosts."t@box" = { system = "x86_64-linux"; aliases = [ "y" ]; };
            want = [ "host t@box: aliases are for *-darwin hosts only" ];
          };
          unknown-key = {
            hosts."t@box" = { system = "x86_64-linux"; role = [ "dev" ]; };
            want = [ "host t@box: unknown key role (a host takes ${keys})" ];
          };
          other-system = {
            hosts."t@box".system = "x86_64-windows";
            want = [ ''host t@box: system "x86_64-windows" is neither *-darwin nor *-linux'' ];
          };
          no-system = {
            hosts."t@box".modules = [ ];
            want = [ "host t@box has no system (*-darwin or *-linux)" ];
          };
          nixos-with-aliases = {
            hosts.a = { system = "x86_64-linux"; nixos = true; aliases = [ "b" ]; };
            want = [ "host a: aliases are for *-darwin hosts only" ];
          };
          nixos-on-darwin = {
            hosts.a = { system = "aarch64-darwin"; nixos = true; };
            want = [ "host a: nixos is for *-linux hosts only" ];
          };
          nixos-named-user-at-host = {
            hosts."j@a" = { system = "x86_64-linux"; nixos = true; };
            want = [ "host j@a: a NixOS host is named by its hostname, without user@" ];
          };
          nixos-hostname-with-dot = {
            hosts."a.b" = { system = "x86_64-linux"; nixos = true; };
            want = [ "host a.b: a NixOS hostname can't contain dots" ];
          };
          nixos-not-a-bool = {
            hosts.a = { system = "x86_64-linux"; nixos = "yes"; };
            want = [ "host a: nixos must be true or false" ];
          };
          unknown-key-on-a-linux-host = {
            hosts.a = { system = "x86_64-linux"; foo = 1; };
            want = [ "host a: unknown key foo (a host takes ${keys})" ];
          };
          alias-is-its-own-host = {
            hosts.a = mac // { aliases = [ "a" ]; };
            want = [ "alias a is also a host's name" ];
          };
          # Several rules at once: the host's own in the order above, then the aliases'.
          user-at-host-and-dot = {
            hosts."j@a.b" = { system = "x86_64-linux"; nixos = true; };
            want = [
              "host j@a.b: a NixOS host is named by its hostname, without user@"
              "host j@a.b: a NixOS hostname can't contain dots"
            ];
          };
          unknown-key-then-nixos-on-darwin = {
            hosts.a = mac // { nixos = true; foo = 1; };
            want = [
              "host a: unknown key foo (a host takes ${keys})"
              "host a: nixos is for *-linux hosts only"
            ];
          };
          unknown-role = {
            hosts.a = mac // { roles = [ "dev" "gamer" ]; };
            want = [ "host a: unknown role gamer (${rolesAre})" ];
          };
          unknown-role-then-nixos-rules = {
            hosts."t@box" = { system = "x86_64-linux"; nixos = true; roles = [ "nixos" ]; };
            want = [
              "host t@box: a NixOS host is named by its hostname, without user@"
              "host t@box: unknown role nixos (${rolesAre})"
            ];
          };
          host-rules-then-alias-rules = {
            hosts = { a = mac // { aliases = [ "b" ]; nixos = true; }; b = mac; };
            want = [
              "host a: nixos is for *-linux hosts only"
              "alias b is also a host's name"
            ];
          };
          # No message: the three kinds of host, and nixos = false as a normal host.
          valid-hosts = {
            hosts = {
              mac = mac // { aliases = [ "mac-alias" ]; nixos = false; };
              "t@box" = { system = "x86_64-linux"; nixos = false; };
              box = { system = "aarch64-linux"; nixos = true; modules = [ ]; roles = [ "dev" ]; overlays = [ ]; };
            };
            want = [ ];
          };
        };
        wrong = lib.filterAttrs (_: c: m c.hosts != c.want) cases;
        noModule = lib.filter (r: !(self.homeManagerModules ? ${r})) roles;
      in
      assert lib.assertMsg (roles != [ ] && noModule == [ ])
        "mkflake-mistakes: lib/roles.nix is empty or names ${toString noModule}, not home-manager modules of the engine's";
      assert lib.assertMsg (wrong == { })
        "mkflake-mistakes: ${lib.concatStringsSep "; " (lib.mapAttrsToList (n: c: "${n} gives ${builtins.toJSON (m c.hosts)}, not ${builtins.toJSON c.want}") wrong)}";
      pkgs.runCommand "check-mkflake-mistakes" { } "touch $out";

    # The checkout layout: the engine's nixpkgs overlays live in
    # pkgs/overlays/, overlays/ is left to users' repos (gitignored), and
    # .piste marks the checkout root piste walks up to.
    checks.pkgs-overlays-moved =
      let
        shared = import inputs.nixpkgs {
          inherit system;
          overlays = [ self.overlays.shared ];
          config.allowUnfree = true;
        };
        ignored = lib.elem "/overlays/" (lib.splitString "\n" (builtins.readFile ../../.gitignore));
      in
      assert lib.assertMsg (!builtins.pathExists ../../overlays) "pkgs-overlays-moved: overlays/ still holds the engine's nixpkgs overlays";
      assert lib.assertMsg (builtins.pathExists ../../pkgs/overlays/30-rtk.nix) "pkgs-overlays-moved: no pkgs/overlays/30-rtk.nix";
      assert lib.assertMsg (builtins.pathExists ../../.piste) "pkgs-overlays-moved: no .piste marker at the root";
      assert lib.assertMsg ignored "pkgs-overlays-moved: .gitignore does not ignore /overlays/";
      assert lib.assertMsg (lib.all (n: shared ? ${n}) [ "rtk" "psst" "herdr" "crit" ])
        "pkgs-overlays-moved: overlays.shared lost a package";
      pkgs.runCommand "check-pkgs-overlays-moved" { } "touch $out";

    # The Herdr app's telemetry off: the module's wiring, for a Mac
    # and for Linux, and the merge itself, run against a home on disk.
    checks.herdr-settings =
      let
        merge = settings: import ../../modules/programs/herdr-app-settings.nix {
          inherit pkgs settings;
          inherit (inputs.home-manager.lib) hm;
          path = ".config/herdr-app/settings.json";
        };
        herdrHome = hostPkgs: modules: (inputs.home-manager.lib.homeManagerConfiguration {
          pkgs = hostPkgs;
          modules = [
            self.homeManagerModules.base
            {
              home.username = "t";
              home.homeDirectory = if hostPkgs.stdenv.hostPlatform.isDarwin then "/Users/t" else "/home/t";
              home.stateVersion = "24.05";
              piste.programs.herdr.enable = true;
            }
          ] ++ modules;
        }).config;
        mac = herdrHome inputs.nixpkgs.legacyPackages.aarch64-darwin;
        macHome = mac [ ];
        theirs = mac [ { piste.programs.herdr.app.settings.telemetry = true; } ];
        linuxHome = herdrHome pkgs [ ];
        step = macHome.home.activation.herdrAppSettings or null;
        off = merge { telemetry = false; };
      in
      assert lib.assertMsg (macHome.piste.programs.herdr.app.settings == { telemetry = false; })
        "herdr-settings: the module's default isn't { telemetry = false; }";
      assert lib.assertMsg (theirs.piste.programs.herdr.app.settings.telemetry == true
          && theirs.home.activation.herdrAppSettings.data != step.data)
        "herdr-settings: a person's own telemetry setting doesn't reach the merge";
      # The app opened from Finder reads ~/.config, whatever xdg.configHome says.
      assert lib.assertMsg ((mac [ { xdg.configHome = "/Users/t/elsewhere"; } ]).home.activation.herdrAppSettings.data == step.data)
        "herdr-settings: the merge follows xdg.configHome, but the app reads ~/.config";
      assert lib.assertMsg (step != null && lib.elem "linkGeneration" step.after)
        "herdr-settings: a Mac home has no herdrAppSettings step after linkGeneration";
      # A problem with the file warns; it never fails the switch.
      assert lib.assertMsg (builtins.match "[[:space:]]*run /nix/store/[^ ]*-herdr-app-settings \\|\\| warnEcho .*" step.data != null)
        "herdr-settings: the herdrAppSettings step can fail the switch";
      assert lib.assertMsg (!(linuxHome.home.activation ? herdrAppSettings))
        "herdr-settings: a Linux home has a herdrAppSettings step, but the app is Mac-only";
      pkgs.runCommand "check-herdr-settings" { nativeBuildInputs = [ pkgs.jq ]; } ''
        set -euo pipefail
        s=.config/herdr-app/settings.json
        mkdir home && cd home
        # A Mac where the app never ran: the file holds only the declared key.
        ${off}
        test "$(jq -c . $s)" = '{"telemetry":false}'
        # The app's own keys stay, in their order; telemetry goes back to false.
        echo '{"theme":"dark","telemetry":true,"ui":{"sidebar":32}}' > $s
        ${off}
        test "$(jq -c . $s)" = '{"theme":"dark","telemetry":false,"ui":{"sidebar":32}}'
        # A file that won't parse is left as it is, and the merge fails.
        printf '{"theme":' > $s
        if ${off}; then echo "herdr-settings: merged into a file that won't parse" >&2; exit 1; fi
        test "$(cat $s)" = '{"theme":'
        touch $out
      '';

    # docs/options.md, on x86_64-linux only: one page for every
    # machine. Not in packages, which lib.mkFlake re-exports into every
    # overlay, whose `nix flake check` would then evaluate it.
    legacyPackages.${onLinux "docs-options"} = docsOptions;
    # The site at the branch tip.
    legacyPackages.${onLinux "docs-site"} = docsSite "main";
    # The site at any ref, a function of it: piste-release.yml builds it at
    # the tag it made, docs.yml at the ref it's given, with `nix build --expr`
    # on getFlake at the checkout's commit (pure: no --impure).
    legacyPackages.${onLinux "docs-site-for"} = docsSite;
    checks.${onLinux "docs-site"} = docsSite "main";
    # site/stage.pl on a fixture repo gives exactly site/test/want.
    checks.${onLinux "docs-site-stage"} = pkgs.runCommand "check-docs-site-stage"
      { nativeBuildInputs = [ pkgs.perl ]; } ''
      perl ${../../site/stage.pl} ${../../site/test/in} out v9.9.9
      diff -r ${../../site/test/want} out
      touch $out
    '';
    # A relative link to a .md file the repo doesn't have fails staging, so the
    # site check stands alone (lychee only sees what staging left in the book).
    checks.${onLinux "docs-site-stage-missing"} = pkgs.runCommand "check-docs-site-stage-missing"
      { nativeBuildInputs = [ pkgs.perl ]; } ''
      if perl ${../../site/stage.pl} ${../../site/test/missing} out v9.9.9 2> err; then
        echo "stage.pl accepted a link to a missing .md file" >&2
        exit 1
      fi
      grep -q 'docs/nope.md' err
      touch $out
    '';
    # The committed page is the one docs-options builds.
    checks.${onLinux "docs-options"} = pkgs.runCommand "check-docs-options" { } (
      if builtins.pathExists ../../docs/options.md then ''
        if ! diff -u ${../../docs/options.md} ${docsOptions}; then
          echo "docs/options.md is stale: nix build .#docs-options && install -m 644 result docs/options.md" >&2
          exit 1
        fi
        touch $out
      '' else ''
        echo "docs/options.md is missing: nix build .#docs-options && install -m 644 result docs/options.md" >&2
        exit 1
      '');

    # The engine's own agent presets: base is lean (no rtk, no htmx, no
    # third-party plugins or tools), `guard` and `rtk` are two separate
    # opt-ins, rtk comes with its preset and not with the packages,
    # piste-agents is not a package, and .claude/settings.json holds the deny list.
    checks.agents-shared-presets =
      let
        ag = import ../../lib/agents.nix { inherit lib; };
        shared = { name = "shared"; zone = "shared"; store = ../../agents; workdir = "/x"; capabilities = true; };
        host = presets: ag.resolve { sources = [ shared ]; inherit presets; targets = [ "claude" "codex" ]; zone = "personal"; };
        hookNames = presets: map (e: e.name) (host presets).hooks.entries;
        linkNames = presets: map (l: l.name) (host presets).links;
        blockOf = presets: h: (lib.findFirst (i: i.harness == h) null (host presets).instructions).block;
        has = lib.hasInfix;
        decls = ag.manifestDecls [ shared ];
        settings = builtins.fromJSON (builtins.readFile ../../.claude/settings.json);
        pkgNames = presets: map lib.getName (agentHome [ { piste.agents = { enable = true; zone = "personal"; inherit presets; }; } ]).config.home.packages;
        denied = [
          "piste switch" "piste rollback" "piste update" "piste host" "piste adopt" "piste secrets"
          "piste github" "piste clean" "sops" "darwin-rebuild" "home-manager switch" "sudo" "git push"
        ];
        deny = settings.permissions.deny;
        agyRoleDir = n: (agentHome [ { piste.agents = { enable = true; zone = "personal"; presets = [ "base" "subagents" ]; targets = [ "claude" "codex" "antigravity" ]; }; } ]).config.home.file.".gemini/config/agents/${n}".source;
        subs = [ "switch" "rollback" "update" "host" "adopt" "secrets" "github" "clean" ];
        # A non-rtk preset that lists the rtk-rewrite hook still gets rtk on PATH.
        viaHook = (agentHome [ {
          piste.agents = {
            enable = true; zone = "personal"; presets = [ "base" "viahook" ];
            sources.own = { zone = "personal"; store = ../../tests/fixtures/agents/rtkhook; workdir = "/x/own"; };
          };
        } ]).config.home.packages;
      in
      assert lib.assertMsg (hookNames [ "base" ] == [ ] && !(lib.elem "htmx" (linkNames [ "base" ])))
        "agents-shared-presets: base carries hooks, or the htmx skill";
      assert lib.assertMsg (lib.all (h: !(has "rtk" (blockOf [ "base" ] h)) && !(has "RTK" (blockOf [ "base" ] h))) [ "claude" "codex" ])
        "agents-shared-presets: base still tells the agent about rtk";
      assert lib.assertMsg (lib.all (h: has "set up by piste" (blockOf [ "base" ] h)) [ "claude" "codex" ])
        "agents-shared-presets: base lacks the 'set up by piste' fragment";
      assert lib.assertMsg (hookNames [ "guard" ] == [ "guard-bash" "guard-edit" "guard-read" ])
        "agents-shared-presets: guard is not guard-bash, guard-edit and guard-read";
      assert lib.assertMsg (hookNames [ "rtk" ] == [ "rtk-rewrite" ] && has "RTK" (blockOf [ "rtk" ] "claude") && has "rtk" (blockOf [ "rtk" ] "codex"))
        "agents-shared-presets: rtk is not the rtk-rewrite hook and its instruction";
      assert lib.assertMsg (hookNames [ "guard" "rtk" ] == [ "guard-bash" "guard-edit" "guard-read" "rtk-rewrite" ])
        "agents-shared-presets: guard and rtk together are not all four hooks";
      assert lib.assertMsg (throws (host [ "hooks" ]).hooks)
        "agents-shared-presets: the old hooks preset still resolves";
      assert lib.assertMsg (lib.all (d: !(d ? tool) && !(d ? claude && d.claude ? plugin)) decls)
        "agents-shared-presets: agents.base.toml declares a plugin or tool (catalogue-only)";
      assert lib.assertMsg (!(lib.elem "rtk" (pkgNames [ "base" ])) && !(lib.elem "piste-agents" (pkgNames [ "base" "rtk" ])))
        "agents-shared-presets: rtk or piste-agents is in a base host's packages";
      assert lib.assertMsg (lib.elem "rtk" (pkgNames [ "base" "rtk" ]) && !(lib.elem "rtk" (pkgNames [ "base" "guard" ])))
        "agents-shared-presets: rtk is on PATH exactly when the rtk preset is selected";
      assert lib.assertMsg (lib.elem "rtk" (map lib.getName viaHook))
        "agents-shared-presets: rtk is not on PATH when a non-rtk preset lists the rtk-rewrite hook";
      # An agy host gets the adapter's wrapper beside the hook wrappers, and the rtk
      # instruction inlined (no @RTK.md import); a host without agy gets neither.
      assert lib.assertMsg (
        let
          agyHost = presets: targets: agentHome [ { piste.agents = { enable = true; zone = "personal"; inherit presets targets; }; } ];
          files = h: lib.attrNames h.config.home.file;
          adapter = ".local/share/piste-agents/hooks/bin/agy-adapter";
          withAgy = agyHost [ "base" "guard" "rtk" ] [ "claude" "codex" "antigravity" ];
          noAgy = agyHost [ "base" "guard" "rtk" ] [ "claude" "codex" ];
          agyBlock = (lib.findFirst (i: i.harness == "antigravity") null withAgy.config.piste.agents.resolved.instructions).block;
        in
        lib.elem adapter (files withAgy) && !(lib.elem adapter (files noAgy))
        && has "Always prefix shell commands with `rtk`" agyBlock && !(has "@RTK.md" agyBlock)
      ) "agents-shared-presets: agy host lacks the agy-adapter wrapper or the inlined rtk instruction, or a non-agy host has the wrapper";
      # The shared roles: a host with the subagents preset gets each role for
      # every harness it targets, the role guard's wrapper and the roles
      # export; the agy adapter's wrapper comes with an agy role guard; a host
      # without the preset gets none of it.
      assert lib.assertMsg (
        let
          roleHost = presets: targets: agentHome [ { piste.agents = { enable = true; zone = "personal"; inherit presets targets; }; } ];
          files = h: lib.attrNames h.config.home.file;
          all3 = roleHost [ "base" "subagents" ] [ "claude" "codex" "antigravity" ];
          work = roleHost [ "base" "subagents" ] [ "claude" "codex" ];
          none = roleHost [ "base" ] [ "claude" "codex" "antigravity" ];
          bin = n: ".local/share/piste-agents/hooks/bin/${n}";
          roleFiles = [
            ".claude/agents/implementer.md" ".claude/agents/adversarial-reviewer.md"
            ".codex/agents/implementer.toml" ".codex/implementer.config.toml"
            ".codex/agents/adversarial-reviewer.toml" ".codex/adversarial-reviewer.config.toml"
            # agy: each role is one store directory (agent.md + hooks.json),
            # linked whole, so its `./hooks.json` resolves next to agent.md
            # through the link and through the store path alike.
            ".gemini/config/agents/implementer" ".gemini/config/agents/adversarial-reviewer"
          ];
          export = all3.config.piste.agents.resolved.roles.export;
        in
        lib.all (f: lib.elem f (files all3)) (roleFiles ++ [ (bin "role-guard") (bin "agy-adapter") ".config/piste-agents/roles.json" ])
        && lib.all (f: lib.elem f (files work)) [ ".codex/agents/implementer.toml" ".claude/agents/implementer.md" (bin "role-guard") ]
        && !(lib.any (f: lib.hasPrefix ".gemini/config/agents" f) (files work)) && !(lib.elem (bin "agy-adapter") (files work))
        && !(lib.any (f: lib.elem f (files none)) (roleFiles ++ [ (bin "role-guard") ".config/piste-agents/roles.json" ]))
        && !(lib.any (f: lib.hasPrefix ".gemini/config/agents/implementer/" f) (files all3))
        && map (r: r.name) export.roles == [ "adversarial-reviewer" "implementer" ]
        && all3.config.warnings == [ ]
      ) "agents-shared-presets: the subagents preset's roles, role guard or export are missing, or reach a host that doesn't select them";
      assert lib.assertMsg (lib.all (c: lib.elem "Bash(${c})" deny && lib.elem "Bash(${c} *)" deny) denied)
        "agents-shared-presets: .claude/settings.json lacks a deny rule";
      assert lib.assertMsg (lib.all (c: lib.elem "Bash(piste * ${c})" deny && lib.elem "Bash(piste * ${c} *)" deny) subs
          && lib.elem "Bash(home-manager * switch)" deny && lib.elem "Bash(home-manager * switch *)" deny)
        "agents-shared-presets: the deny list misses a reworded piste or home-manager switch";
      assert lib.assertMsg (lib.all (r: lib.hasPrefix "Bash(" r) deny && !(lib.elem "Bash(git commit *)" deny))
        "agents-shared-presets: the deny list has a non-Bash rule, or denies git commit";
      pkgs.runCommand "check-agents-shared-presets" { } ''
        # An agy role's directory holds its agent file and the hooks.json it names.
        for d in ${lib.concatMapStringsSep " " (n: "${agyRoleDir n}") [ "implementer" "adversarial-reviewer" ]}; do
          test -f "$d/agent.md" && test -f "$d/hooks.json" || { echo "agents-shared-presets: $d lacks agent.md or hooks.json"; exit 1; }
          grep -qx 'hooks: \[./hooks.json\]' "$d/agent.md" || { echo "agents-shared-presets: $d/agent.md does not name ./hooks.json"; exit 1; }
        done
        touch $out
      '';

    checks.flake-structure = pkgs.runCommand "check-flake-structure" { } ''
      test -d ${../../modules} || (echo "missing modules/" && exit 1)
      test -d ${../../cli} || (echo "missing cli/" && exit 1)
      touch $out
    '';

    # init's "Start minimal or with everything?" (piste init and init --layer):
    # the committed instances tests/fixtures/template/extras-darwin (the
    # engine's starter on a Mac, everything) and layer-linux-extras (the team
    # layer's starter on Linux, everything; cli/internal/overlay's
    # TestRenderInstances keeps both equal to what init renders) list the
    # extras role and get every part of it, the Mac's own parts included; the
    # minimal starters have none of it.
    checks.extras-starter =
      let
        fixtureLayer = (import ../../tests/fixtures/layer/flake.nix).outputs {
          self = { outPath = ../../tests/fixtures/layer; };
          piste = self;
        };
        instance = dir: (import (dir + "/flake.nix")).outputs {
          self = { outPath = dir; };
          piste = self;
          layer = fixtureLayer;
        };
        mac = (instance ../../tests/fixtures/template/extras-darwin).darwinConfigurations.jane-mac;
        macHome = mac.config.home-manager.users.jane;
        layerHome = (instance ../../tests/fixtures/template/layer-linux-extras).homeConfigurations."jane@devbox".config;
        minimalLinux = (instance ../../tests/fixtures/template/linux).homeConfigurations."jane@devbox".config;
        minimalMac = (instance ../../tests/fixtures/template/darwin).darwinConfigurations.jane-mac.config;
        # Every part a config declares, each on.
        parts = c: lib.attrNames (c.piste.roles.extras or { });
        allOn = c: parts c != [ ] && lib.all (p: c.piste.roles.extras.${p}.enable) (parts c);
      in
      assert lib.assertMsg (allOn layerHome && layerHome.programs.tmux.enable
          && layerHome.home.sessionVariables.TEAM_LAYER == "fixture")
        "extras-starter: the layer starter with everything lacks an extras part, dev's tmux or the layer's settings";
      assert lib.assertMsg (allOn macHome && allOn mac.config && lib.elem "casks" (parts mac.config))
        "extras-starter: the Mac starter with everything lacks an extras part (home: ${toString (parts macHome)}; system: ${toString (parts mac.config)})";
      assert lib.assertMsg (parts minimalLinux == [ ] && parts minimalMac == [ ]
          && parts minimalMac.home-manager.users.jane == [ ])
        "extras-starter: a minimal starter has the extras role";
      pkgs.runCommand "check-extras-starter" {
        mac = builtins.unsafeDiscardStringContext mac.system.drvPath;
      } "touch $out";
    # nixosModules.platform, the NixOS base, on its own: the person's user (in
    # wheel, zsh), sudo, the Nix settings piste needs, key-only OpenSSH,
    # nix-ld, home-manager's NixOS module and the engine's package set. Every
    # value is a default, so a host's plain value wins (`overridden`). mkFlake
    # supplies nixpkgs.overlays; the module list below does the same.
    checks.nixos-platform =
      let
        stub = {
          fileSystems."/" = { device = "/dev/disk/by-label/nixos"; fsType = "ext4"; };
          boot.loader.grub.devices = [ "/dev/vda" ];
          system.stateVersion = "26.11";
          # The starter sets this in the host file (the release it started at);
          # the platform module picks no release for anyone.
          home-manager.users.jane.home.stateVersion = "26.11";
        };
        host = inputs.nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = { user = "jane"; };
          modules = [
            inputs.home-manager.nixosModules.home-manager
            self.nixosModules.platform
            { nixpkgs.overlays = [ self.overlays.shared ]; }
            stub
          ];
        };
        # A host's plain values win without a conflict.
        overridden = (host.extendModules {
          modules = [ {
            services.openssh.settings.PasswordAuthentication = true;
            security.sudo.enable = false;
            programs.nix-ld.enable = false;
            nixpkgs.config.allowUnfree = false;
            home-manager.useUserPackages = false;
            documentation.doc.enable = true;
            users.users.jane.shell = host.pkgs.bash;
          } ];
        }).config;
        c = host.config;
        jane = c.users.users.jane;
        ssh = c.services.openssh;
        hm = c.home-manager;
      in
      assert lib.assertMsg (jane.isNormalUser) "nixos-platform: the user isn't a normal user";
      assert lib.assertMsg (lib.elem "wheel" jane.extraGroups) "nixos-platform: the user isn't in wheel";
      assert lib.assertMsg (jane.shell == host.pkgs.zsh) "nixos-platform: the user's shell isn't zsh";
      assert lib.assertMsg c.programs.zsh.enable "nixos-platform: programs.zsh isn't enabled";
      assert lib.assertMsg c.security.sudo.enable "nixos-platform: sudo isn't enabled";
      assert lib.assertMsg (lib.elem "flakes" c.nix.settings.experimental-features
          && lib.elem "nix-command" c.nix.settings.experimental-features)
        "nixos-platform: flakes and nix-command aren't both on";
      assert lib.assertMsg (lib.elem "jane" c.nix.settings.trusted-users && lib.elem "root" c.nix.settings.trusted-users)
        "nixos-platform: root and the user aren't both trusted users";
      assert lib.assertMsg ssh.enable "nixos-platform: OpenSSH isn't enabled";
      assert lib.assertMsg (ssh.settings.PasswordAuthentication == false) "nixos-platform: ssh allows password login";
      assert lib.assertMsg (ssh.settings.KbdInteractiveAuthentication == false)
        "nixos-platform: ssh allows keyboard-interactive login";
      assert lib.assertMsg (ssh.settings.PermitRootLogin == "no") "nixos-platform: ssh allows root login";
      assert lib.assertMsg c.programs.nix-ld.enable "nixos-platform: nix-ld isn't enabled";
      assert lib.assertMsg (hm.useGlobalPkgs && hm.useUserPackages)
        "nixos-platform: home-manager lacks useGlobalPkgs or useUserPackages";
      assert lib.assertMsg (hm.extraSpecialArgs.user == "jane") "nixos-platform: home-manager's extraSpecialArgs lack user";
      assert lib.assertMsg (hm.backupCommand != null) "nixos-platform: home-manager has no backupCommand";
      # python3.12's -doc output doesn't build at the pinned nixpkgs: no /share/doc
      # by default (man pages stay on).
      assert lib.assertMsg (c.documentation.doc.enable == false && c.documentation.man.enable)
        "nixos-platform: documentation.doc isn't off, or man pages aren't on, by default";
      assert lib.assertMsg (!hm.users.jane.home.enableNixpkgsReleaseCheck)
        "nixos-platform: the home keeps the nixpkgs release check";
      assert lib.assertMsg (lib.any (p: (p.pname or "") == "ripgrep") c.environment.systemPackages)
        "nixos-platform: the engine's package set isn't in environment.systemPackages";
      # Both exactly the booleans (a nested lib.mkDefault would leave an override set).
      assert lib.assertMsg (c.nixpkgs.config.allowUnfree == true && c.nixpkgs.config.allowInsecure == false)
        "nixos-platform: nixpkgs.config isn't allowUnfree = true and allowInsecure = false";
      # Only the overlay mkFlake supplies: importing modules/shared would add
      # every pkgs/overlays file a second time.
      assert lib.assertMsg (lib.length c.nixpkgs.overlays == 1)
        "nixos-platform: nixpkgs.overlays holds ${toString (lib.length c.nixpkgs.overlays)} entries, not just the one supplied";
      assert lib.assertMsg (overridden.services.openssh.settings.PasswordAuthentication == true)
        "nixos-platform: a plain host value doesn't win over the default";
      assert lib.assertMsg (!overridden.security.sudo.enable && !overridden.programs.nix-ld.enable
          && !overridden.nixpkgs.config.allowUnfree && !overridden.home-manager.useUserPackages)
        "nixos-platform: a plain host value (sudo, nix-ld, allowUnfree or useUserPackages off) doesn't win over the default";
      assert lib.assertMsg (overridden.users.users.jane.shell == host.pkgs.bash)
        "nixos-platform: a plain host users.users.jane.shell doesn't win over the platform's zsh";
      assert lib.assertMsg overridden.documentation.doc.enable
        "nixos-platform: a plain host documentation.doc.enable = true doesn't win over the default";
      pkgs.runCommand "check-nixos-platform" {
        toplevel = builtins.unsafeDiscardStringContext c.system.build.toplevel.drvPath;
      } "touch $out";
  };
}
