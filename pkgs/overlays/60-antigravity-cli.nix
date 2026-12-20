# Google Antigravity CLI — agent-first terminal that succeeds gemini-cli for
# Google One / unpaid Code Assist users (gemini-cli stops serving those tiers
# on 2026-06-18). The official installer ships a flat native Go binary called
# `agy` via a Cloud Run manifest service; we mirror the per-platform tarballs
# from storage.googleapis.com using the manifest's sha512 values.
#
# Bump procedure (no @overlay-update support — Antigravity isn't on GitHub):
#   for p in darwin_arm64 darwin_amd64 linux_amd64 linux_arm64; do
#     curl -s "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/$p.json"
#   done
# Copy version, url, sha512 into platformMap below.
self: super:

let
  version = "1.6.1";

  platformMap = {
    "aarch64-darwin" = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/darwin-arm/cli_mac_arm64.tar.gz";
      sha512 = "d520f3b82986213f36b05220ce6fd4b249b4d41a5ac6b18de3db81631d79bbb6cf996550ebe74e7c46c638e11e9e01a3af05a9d95c375df4be956aac4c961e78";
    };
    "x86_64-darwin" = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/darwin-x64/cli_mac_x64.tar.gz";
      sha512 = "9c1679e9c8bee175a1bfea011b31df1621e3078a9f60e5d4b83a065f64af80f08617b9d40d98d50574a8d09345b6c1cb2ccf62a5f292ca009386ca8d7cb7215e";
    };
    "x86_64-linux" = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/linux-x64/cli_linux_x64.tar.gz";
      sha512 = "30b9f46b8d3574f6b264ea4599d98ef026e32b46e0bcb1605221d8e2796968adf7ab5e5fafefde73719bca5fc3cc481fdc2716061d0463c76961533e3ebcf2c0";
    };
    "aarch64-linux" = {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.1-5833254750781440/linux-arm/cli_linux_arm64.tar.gz";
      sha512 = "285b61051acd1d6ff45caf837e7ec8c967fd19ebaae3f9f497f1e1518d90c7eed0cff59a5d210d59f52488655868e405f4fef4cd3d9c9908cd7288edf75cd474";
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
