{ lib, beamPackages }:

# The provider for Incus. See docs/incus-provider.md.
beamPackages.mixRelease rec {
  pname = "exos-incus";
  version = "0.1.0-dev";
  elixir = beamPackages.elixir_1_19;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../providers/kit/mix.exs
      ../providers/kit/config
      ../providers/kit/lib
      ../providers/exos-incus/mix.exs
      ../providers/exos-incus/mix.lock
      ../providers/exos-incus/config
      ../providers/exos-incus/lib
    ];
  };
  sourceRoot = "source/providers/exos-incus";
  # Update the hash when mix.lock changes, as in package.nix.
  mixFodDeps = beamPackages.fetchMixDeps {
    pname = "${pname}-mix-deps";
    inherit src version elixir sourceRoot;
    hash = "sha256-JyK3/tI1ZRztvI1uBLXdv1h7X2LkEMuG0IiGUeTZKqM=";
  };

  passthru.stateVersion = import ./state-version.nix lib
    (lib.importJSON ../providers/exos-incus/state.json);

  # The cassette and manifest come from the contracts in the release itself.
  postInstall = ''
    mkdir -p "$out/share/exos/providers/exos-incus"
    RELEASE_COOKIE=build RELEASE_DISTRIBUTION=none RELEASE_TMP="$TMPDIR" \
      BUNDLE="$out/share/exos/providers/exos-incus" "$out/bin/exos_incus" eval \
      'ExOS.Incus.Application.package(System.fetch_env!("BUNDLE"))'
  '';
}
