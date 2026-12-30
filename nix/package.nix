{ lib, beamPackages, stdenv, openssl, fetchurl, autoPatchelfHook }:

assert lib.versionAtLeast beamPackages.erlang.version "28.4";
assert lib.versionAtLeast openssl.version "3.5";

let
  stateVersion = import ./state-version.nix lib;
  teals = import ./teals.nix { inherit lib stdenv openssl fetchurl autoPatchelfHook; };
in
beamPackages.mixRelease (teals // rec {
  pname = "exos";
  version = "0.1.0-dev";
  elixir = beamPackages.elixir_1_19;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [ ../mix.exs ../mix.lock ../config ../lib ../priv/repo ../c_src ];
  };
  # Locked Hex sources for the prod dependency set. Update the hash when mix.lock changes:
  # build once with lib.fakeHash and copy the hash Nix reports.
  mixFodDeps = beamPackages.fetchMixDeps {
    pname = "${pname}-mix-deps";
    inherit src version elixir;
    hash = "sha256-nVlwFi47rO//JLoQ3TJy4buEDrXKSl0klUVEG49efPc=";
  };

  # The versions of what ExOS stores in its state directory and of the key file.
  passthru = {
    stateVersion = stateVersion (lib.importJSON ../state.json);
    checkpointKeyStateVersion = stateVersion (lib.importJSON ../checkpoint-key.state.json);
  };
})
