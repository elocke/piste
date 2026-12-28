# Google Antigravity CLI — agent-first terminal that succeeds gemini-cli for
# Google One / unpaid Code Assist users (gemini-cli stops serving those tiers
# on 2026-06-18). The official installer ships a flat native Go binary called
# `agy` via a Cloud Run manifest service; we mirror the per-platform tarballs
# from storage.googleapis.com using the manifest's sha512 values.
#
# Not on GitHub: `piste update-overlays` reads its per-platform manifests and
# rewrites version, url and sha512 in platformMap below.
# @overlay-update manifest:antigravity-cli
self: super:

let
  version = "1.6.4";

  platformMap = {
    "aarch64-darwin" = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.4-4620199824064512/darwin-arm/cli_mac_arm64.tar.gz";
      sha512 = "e250fdfbb7203499e66f1516668378a42695ce4500808cfc2bed571579c0f567d66fd7918c60782021685642cf4ac1ccb371f8785e5b3c69b6ea97b6b43c31e9";
    };
    "x86_64-darwin" = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.4-4620199824064512/darwin-x64/cli_mac_x64.tar.gz";
      sha512 = "722eef2cb110c311eda0ea161cc87234d87591f52c3af3c87f4f1c64071fd4cbcf273ac4f4670f06d2f17dfc2dfaa493c0eccf3b672d58e97453da4eddc68d3e";
    };
    "x86_64-linux" = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.4-4620199824064512/linux-x64/cli_linux_x64.tar.gz";
      sha512 = "ec5844c3130cd78b9ccdb10ec9bf6f6ec960933b4cc3efe7c23c6a80b4635591d2a4b3cc9d8e25c5afe0b60adddca3452cbea67112bade42f09240ad5e1d3272";
    };
    "aarch64-linux" = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.4-4620199824064512/linux-arm/cli_linux_arm64.tar.gz";
      sha512 = "4ccca64dd7eb8aafcc0513350f4d7f3b46c71c2a71751eca329a0c492b4c59fe627d9e741786dcba0fb02c70143747392eb1380573ce0629690868afee409265";
    };
  };

  system = super.stdenv.hostPlatform.system;
  platform = platformMap.${system} or (throw "antigravity-cli: unsupported platform ${system}");
in
{
  antigravity-cli = super.stdenv.mkDerivation {
    pname = "antigravity-cli";
    inherit version;

    src = super.fetchurl {
      inherit (platform) url sha512;
    };

    # Tarball contains a single file `antigravity` at the root.
    sourceRoot = ".";
    dontStrip = true;

    # Linux release is a glibc-linked Go binary; autoPatchelfHook fixes the
    # interpreter and library paths so it runs from the Nix store.
    nativeBuildInputs = super.lib.optionals super.stdenv.hostPlatform.isLinux [ super.autoPatchelfHook ];
    buildInputs = super.lib.optionals super.stdenv.hostPlatform.isLinux [ super.stdenv.cc.cc.lib ];

    installPhase = ''
      runHook preInstall
      install -Dm755 antigravity $out/bin/agy
      runHook postInstall
    '';

    meta = with super.lib; {
      description = "Google Antigravity CLI (agy) — agent-first terminal succeeding gemini-cli";
      homepage = "https://antigravity.google";
      license = licenses.unfree;
      platforms = builtins.attrNames platformMap;
      mainProgram = "agy";
    };
  };
}
