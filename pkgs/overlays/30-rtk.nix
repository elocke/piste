# @overlay-update github:rtk-ai/rtk
self: super:

let
  version = "1.4.0";

  platformMap = {
    "aarch64-darwin" = {
      asset = "rtk-aarch64-apple-darwin.tar.gz";
      hash = "0i3hbiqv9jix2sgyq6hv7zqlj67l6ddanp1z51js3w960d4w0agw";
    };
    "x86_64-darwin" = {
      asset = "rtk-x86_64-apple-darwin.tar.gz";
      hash = "0qnbmkyiwkvi0irb4pb2rva0w1nqxgp1k9s15filr1vhj6c160pq";
    };
    "x86_64-linux" = {
      asset = "rtk-x86_64-unknown-linux-musl.tar.gz";
      hash = "1ja1s5k18hgc9k18rkzayffx46k10gk98g53nxwcy2vd4qsbv16y";
    };
    "aarch64-linux" = {
      asset = "rtk-aarch64-unknown-linux-gnu.tar.gz";
      hash = "1xh9bi7xpy8k9n9lvn8jf2h0q17ia5sxfhqi2v6bp1yhwymw2myc";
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
