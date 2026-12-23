# piste.updateSteps: commands `piste pkgs update` runs after its switch and
# the pnpm and Homebrew upgrades. The engine declares none; nothing is set
# while the list is empty.
{ config, lib, pkgs, ... }:
let
  cfg = config.piste.updateSteps;
in
{
  options.piste.updateSteps = lib.mkOption {
    type = lib.types.listOf (lib.types.submodule {
      options = {
        name = lib.mkOption {
          type = lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
          example = "refresh-plugins";
          description = "The step's name, as the output shows it: letters, digits, `.`, `_` and `-`.";
        };
        run = lib.mkOption {
          type = lib.types.lines;
          example = "example-tool plugins update --yes";
          description = ''
            What the step does: bash, stopped at the first line that fails.
            It has the terminal, and the switched profile's tools on `PATH`.
          '';
        };
        check = lib.mkOption {
          type = lib.types.nullOr lib.types.lines;
          default = null;
          example = "example-tool plugins outdated";
          description = ''
            Prints what `run` would do, and must change nothing: `piste pkgs`
            and `piste pkgs update --dry-run` run it, with no input. With
            `null`, they say the step has no check.
          '';
        };
      };
    });
    default = [ ];
    example = [
      {
        name = "refresh-plugins";
        run = "example-tool plugins update --yes";
        check = "example-tool plugins outdated";
      }
    ];
    description = ''
      Steps `piste pkgs update` runs on this machine after the switch, and
      after the pnpm and Homebrew upgrades, in this order. One that fails is
      named, the rest still run, and the command exits 1. `piste pkgs update
      --only steps` runs them again. A `piste switch` doesn't run them. The
      commands are in the Nix store, which every user can read: no secrets.
    '';
  };

  config = lib.mkIf (cfg != [ ]) {
    home.packages = [ ((import ../../lib/update-steps.nix).script { inherit pkgs; steps = cfg; }) ];
  };
}
