{ lib, beamPackages, stdenv, openssl, fetchurl, autoPatchelfHook }:

# The one program of ExOS with administrator's access to Incus. See docs/incus-access.md.
let
  teals = import ./teals.nix { inherit lib stdenv openssl fetchurl autoPatchelfHook; };
in
beamPackages.mixRelease (teals // rec {
  pname = "exos-incus-access";
  version = "0.1.0-dev";
  elixir = beamPackages.elixir_1_19;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      # Core's own code for the seed and the canonical form, which mix.exs names.
      ../lib/exos/canonical_json.ex
      ../lib/exos/crypto/xwing.ex
      ../lib/exos/gateway/seed.ex
      ../providers/exos-incus-access/mix.exs
      ../providers/exos-incus-access/mix.lock
      ../providers/exos-incus-access/config
      ../providers/exos-incus-access/lib
    ];
  };
  sourceRoot = "source/providers/exos-incus-access";
  # Update the hash when mix.lock changes, as in package.nix.
  mixFodDeps = beamPackages.fetchMixDeps {
    pname = "${pname}-mix-deps";
    inherit src version elixir sourceRoot;
    hash = "sha256-3eRd2pOO1TNAlLXN3MeWBuAwJjIV6K6RM+lsxchsqQM=";
  };

  passthru.stateVersion = import ./state-version.nix lib
    (lib.importJSON ../providers/exos-incus-access/state.json);
})
