# CLAUDE.md

@AGENTS.md

## Claude Code only

- The piste-* skills reach Claude through `.claude/skills/<n>` → `.agents/skills/<n>`
  (`/piste-fix`, `/piste-config`). Start sessions at the checkout root, so these
  and the overlays' skills are all in reach.
- `piste claude` launches Claude Code at the checkout root, with each overlay in `overlays/`
  added as an extra directory.
- `.claude/settings.json` denies `piste switch`, `rollback`, `update`, `host`, `adopt`,
  `secrets`, `github` and `clean` (also as `nix run <flake> -- <command>`), plus `sops`,
  `darwin-rebuild`, `nixos-rebuild`, `home-manager switch`, `./result/activate`, `sudo`,
  `git push` (also `git -C <path> push`), `gh pr merge`, `gh release`, `gh api -X`,
  `piste remote exec|move` and `brew install` / `npm install -g`, for any session started
  here (`piste fix` included). It asks before `piste mcp sync`, `piste agents sync --user`,
  `piste agents apply` (they rewrite the user-scope harness config and its guards) and
  `gh pr create`. The person runs the denied ones from their own shell. Add to the list
  there, not in a command's arguments.
