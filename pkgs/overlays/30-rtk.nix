# @overlay-update github:rtk-ai/rtk
self: super:

let
  version = "1.3.0";

  platformMap = {
    "aarch64-darwin" = {
      asset = "rtk-aarch64-apple-darwin.tar.gz";
      hash = "0d7idscygp69ymlzdlxq4737l0526zinpkfmnh7ib54js7jfs5gq";
    };
    "x86_64-darwin" = {
      asset = "rtk-x86_64-apple-darwin.tar.gz";
      hash = "0bzfnr45mp0q68590rz5g0z4iw87h1vq3mysklyha6dig0q082n6";
    };
    "x86_64-linux" = {
      asset = "rtk-x86_64-unknown-linux-musl.tar.gz";
      hash = "0qrim1m8f1rw9m190zvm1m1srpys9k14xaj2khd6m4hm249q9vyd";
    };
    "aarch64-linux" = {
      asset = "rtk-aarch64-unknown-linux-gnu.tar.gz";
      hash = "0aqrnbizma95m2a9vadjy1g9vrl5rx0h83ps8yj2fs0kj7lh3x45";
    };
  };

  platform = platformMap.${super.stdenv.hostPlatform.system} or null;
in
{
  rtk = super.stdenv.mkDerivation {
    pname = "rtk";
    inherit version;

    src = super.fetchurl {
      url = "https://github.com/rtk-ai/rtk/releases/download/v${version}/${platform.asset}";
      sha256 = platform.hash;
    };

    sourceRoot = ".";
    dontStrip = true;

    installPhase = ''
      mkdir -p $out/bin
      install -m755 rtk $out/bin/rtk
    '';

    meta = with super.lib; {
      description = "CLI proxy that reduces LLM token consumption by 60-90%";
      homepage = "https://github.com/rtk-ai/rtk";
      license = licenses.unfree;
      platforms = builtins.attrNames platformMap;
      mainProgram = "rtk";
    };
  };
}
