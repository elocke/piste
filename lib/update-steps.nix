# piste.updateSteps (modules/programs/update-steps.nix) as the script
# `piste pkgs update` runs after its switch and upgrades.
#
#   script: { pkgs, steps } -> derivation (bin/piste-update-steps)
#
# `piste-update-steps list`: each step's name, one per line.
# `piste-update-steps check`: each step's check, its output (stderr too) as
# `name: line`; a step with none is said to have none. No step is run.
# `piste-update-steps run`: each step's run, the terminal inherited.
# All go in the declared order, past a failure; then the failed ones are named
# on stderr, with their exit codes, and it exits 1.
{
  script = { pkgs, steps }:
    let
      inherit (pkgs) lib;
      # A script of its own per command: an exit or a cd in one step doesn't
      # reach the next, and a step stops at its first failing line.
      command = name: text: pkgs.writeShellScript "piste-update-step-${name}" ''
        set -eo pipefail
        ${text}
      '';
    in
    pkgs.writeShellApplication {
      name = "piste-update-steps";
      text = ''
        # The switched generation's tools first: a step may use one that came
        # with this switch.
        export PATH="$HOME/.nix-profile/bin:/etc/profiles/per-user/''${USER:-$(id -un)}/bin:/run/current-system/sw/bin:$PATH"

        NAMES=(${lib.escapeShellArgs (map (s: s.name) steps)})
        RUNS=(${lib.escapeShellArgs (map (s: command s.name s.run) steps)})
        # "" is a step with no check.
        CHECKS=(${lib.escapeShellArgs (map (s: if s.check == null then "" else command "${s.name}-check" s.check) steps)})

        failed=""
        fail() { failed="''${failed:+$failed, }$1 (exit $2)"; }

        case "''${1:-}" in
          list)
            printf '%s\n' "''${NAMES[@]}"
            ;;
          check)
            for i in "''${!NAMES[@]}"; do
              name=''${NAMES[$i]}
              if [ -z "''${CHECKS[$i]}" ]; then
                echo "$name: no check declared; it would run"
                continue
              fi
              rc=0
              out=$("''${CHECKS[$i]}" 2>&1 </dev/null) || rc=$?
              if [ -n "$out" ]; then
                while IFS= read -r line; do
                  printf '%s: %s\n' "$name" "$line"
                done <<<"$out"
              elif [ "$rc" -eq 0 ]; then
                echo "$name: nothing to report"
              fi
              [ "$rc" -eq 0 ] || fail "$name" "$rc"
            done
            ;;
          run)
            for i in "''${!NAMES[@]}"; do
              echo "''${NAMES[$i]}..."
              rc=0
              "''${RUNS[$i]}" || rc=$?
              [ "$rc" -eq 0 ] || fail "''${NAMES[$i]}" "$rc"
            done
            ;;
          *)
            echo "usage: piste-update-steps list|check|run" >&2
            exit 2
            ;;
        esac

        if [ -n "$failed" ]; then
          echo "piste-update-steps: failed: $failed" >&2
          exit 1
        fi
      '';
    };
}
