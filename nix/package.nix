{ lib, beamPackages }:

beamPackages.mixRelease rec {
  pname = "exos";
  version = "0.1.0-dev";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [ ../mix.exs ../mix.lock ../config ../lib ../priv ];
  };
  # Locked Hex sources for the prod dependency set. Update the hash when mix.lock changes:
  # build once with lib.fakeHash and copy the hash Nix reports.
  mixFodDeps = beamPackages.fetchMixDeps {
    pname = "${pname}-mix-deps";
    inherit src version;
    hash = "sha256-VSpULl1gY22EPhUthp9TwhcvYFhwfNS8+Md56qc9VWY=";
  };
}
