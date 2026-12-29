{ lib, beamPackages }:

beamPackages.mixRelease rec {
  pname = "exos-test-provider";
  version = "0.1.0";
  elixir = beamPackages.elixir_1_19;
  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../providers/sdk/mix.exs
      ../../../providers/sdk/config
      ../../../providers/sdk/lib
      ./mix.exs
      ./mix.lock
      ./config
      ./lib
    ];
  };
  sourceRoot = "source/nix/tests/provider";
  # Update the hash when mix.lock changes, as in ../../package.nix.
  mixFodDeps = beamPackages.fetchMixDeps {
    pname = "${pname}-mix-deps";
    inherit src version elixir sourceRoot;
    hash = "sha256-ZA9SWLXh69qOGourmfcm8qjOjJMYsB8frO0kwT/TRZs=";
  };

  # The release reads EXOS_PROVIDER_UPLOAD_MIB.
  passthru.exosUploads = true;

  # The cassette and manifest come from the contracts in the release itself.
  postInstall = ''
    RELEASE_COOKIE=build RELEASE_DISTRIBUTION=none RELEASE_TMP="$TMPDIR" \
      BUNDLE="$out/share/exos/providers/exos-test" "$out/bin/exos_test" eval \
      'ExOS.TestProvider.package("exos-test", System.fetch_env!("BUNDLE"))'
  '';
}
