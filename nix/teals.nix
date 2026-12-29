# The post-quantum signatures of a release. The Hex package would download a prebuilt NIF, so
# the build puts the same archive into the cache where the package looks first.
{ lib, stdenv, openssl, fetchurl, autoPatchelfHook }:

let
  # Match the Teals Hex package's checksum-Elixir.Teals.Native.exs.
  version = "0.3.0";
  cpu = stdenv.hostPlatform.parsed.cpu.name;
  archive = "libteals_nif-v${version}-nif-2.17-${cpu}-unknown-linux-gnu.so.tar.gz";
  nif = fetchurl {
    url = "https://github.com/upmaru/teals/releases/download/v${version}/${archive}";
    hash = {
      aarch64 = "sha256-N5D2i8wkzDJvRLm7jle7h3erYT4d8/yz/lzLURgPez0=";
      x86_64 = "sha256-vbxZD+5CYISyawyX9/P0ILz4BRp/MxB4WRQ4m3pog14=";
    }.${cpu};
  };
in
{
  # Rustler checks the pinned archive again during offline compilation.
  preConfigure = ''
    export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$TMPDIR/teals-cache"
    mkdir -p "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH"
    cp ${nif} "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH/${archive}"
  '';
  nativeBuildInputs = [ stdenv.cc autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib openssl ];
  # Only the external NIF needs a library search path. ERTS is already
  # linked against the libraries selected by nixpkgs.
  dontAutoPatchelf = true;
  postInstall = ''
    autoPatchelf "$out/lib/teals-${version}/priv/native"
  '';
}
