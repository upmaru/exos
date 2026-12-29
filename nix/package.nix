{ lib, beamPackages, stdenv, openssl, fetchurl, autoPatchelfHook }:

assert lib.versionAtLeast beamPackages.erlang.version "28.4";
assert lib.versionAtLeast openssl.version "3.5";

let
  stateVersion = import ./state-version.nix lib;
  # Match the Teals Hex package's checksum-Elixir.Teals.Native.exs.
  tealsVersion = "0.3.0";
  cpu = stdenv.hostPlatform.parsed.cpu.name;
  archive = "libteals_nif-v${tealsVersion}-nif-2.17-${cpu}-unknown-linux-gnu.so.tar.gz";
  tealsNif = fetchurl {
    url = "https://github.com/upmaru/teals/releases/download/v${tealsVersion}/${archive}";
    hash = {
      aarch64 = "sha256-N5D2i8wkzDJvRLm7jle7h3erYT4d8/yz/lzLURgPez0=";
      x86_64 = "sha256-vbxZD+5CYISyawyX9/P0ILz4BRp/MxB4WRQ4m3pog14=";
    }.${cpu};
  };
in
beamPackages.mixRelease rec {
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
    hash = "sha256-sUyHp6gZZcUzZFpNbC0rqTIn36AVz/ArH7a20YUIFx0=";
  };

  # The versions of what ExOS stores in its state directory and of the key file.
  passthru = {
    stateVersion = stateVersion (lib.importJSON ../state.json);
    checkpointKeyStateVersion = stateVersion (lib.importJSON ../checkpoint-key.state.json);
  };

  # Rustler checks the pinned archive again during offline compilation.
  preConfigure = ''
    export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$TMPDIR/teals-cache"
    mkdir -p "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH"
    cp ${tealsNif} "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH/${archive}"
  '';
  nativeBuildInputs = [ stdenv.cc autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib openssl ];
  # Only the external NIF needs a library search path. ERTS is already
  # linked against the libraries selected by nixpkgs.
  dontAutoPatchelf = true;
  postInstall = ''
    autoPatchelf "$out/lib/teals-${tealsVersion}/priv/native"
  '';
}
