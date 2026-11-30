{ lib, beamPackages }:

beamPackages.mixRelease {
  pname = "exos";
  version = "0.1.0-dev";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [ ../mix.exs ../lib ];
  };
}
