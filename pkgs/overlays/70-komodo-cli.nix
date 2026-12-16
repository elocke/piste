# @overlay-update github:moghtech/komodo
# Komodo CLI (`km`) — build/deploy/stack/server management for Komodo.
# Ships prebuilt release binaries (raw ELF/Mach-O, not tarballs).
self: super:

let
  version = "2.4.0";

  # Release assets: km-x86_64 (linux), km-aarch64 (linux), km-apple (macOS universal).
  platformMap = {
    "x86_64-linux" = {
      asset = "km-x86_64";
      hash = "069r1wcd3flklkq7kgp4vzl88iw24xg0x8lc45xdyhfhb6831lzn";
    };
    "aarch64-linux" = {
      asset = "km-aarch64";
      hash = "1j5l5px1lw55krr1b87zfkdgwq4230lm0b93hbmy6m55xj88pmaj";
    };
    "x86_64-darwin" = {
      asset = "km-apple";
      hash = "0859d18c4akg6kk1z7j60979z8w1x74v7n3sj017g1rmdg3k4pz7";
    };
    "aarch64-darwin" = {
      asset = "km-apple";
      hash = "0859d18c4akg6kk1z7j60979z8w1x74v7n3sj017g1rmdg3k4pz7";
    };
  };

  platform = platformMap.${super.stdenv.hostPlatform.system} or null;
  isLinux = super.stdenv.hostPlatform.isLinux;
in
{
  komodo-cli = super.stdenv.mkDerivation {
    pname = "komodo-cli";
    inherit version;

    src = super.fetchurl {
      url = "https://github.com/moghtech/komodo/releases/download/v${version}/${platform.asset}";
      sha256 = platform.hash;
    };

    dontUnpack = true;
    dontStrip = true;

    # The Linux binaries are dynamically linked glibc PIEs (libgcc_s, libm, libc);
    # patch them onto the Nix runtime. macOS binaries need no patching.
    nativeBuildInputs = super.lib.optionals isLinux [ super.autoPatchelfHook ];
    buildInputs = super.lib.optionals isLinux [ super.stdenv.cc.cc.lib ];

    installPhase = ''
      runHook preInstall
      install -Dm755 $src $out/bin/km
      runHook postInstall
    '';

    meta = with super.lib; {
      description = "Komodo CLI (km) — manage Komodo builds, deploys, stacks, and servers";
      homepage = "https://komo.do/docs/ecosystem/cli";
      license = licenses.gpl3Only;
      platforms = builtins.attrNames platformMap;
      mainProgram = "km";
    };
  };
}
