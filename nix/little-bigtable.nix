{
  lib,
  buildGoModule,
  src,
}:

# Persistent (sqlite-backed) Cloud Bigtable emulator, a fork of Google's in-memory `cbtemulator`.
# Used as the storage backend for Signal's storage-service (groups, storage sync).
buildGoModule {
  pname = "little-bigtable";
  version = "0.2.1-unstable-2026-11-19";
  inherit src;

  vendorHash = "sha256-cyL534T6FtyuHnB+y/Yu7VL6gNhboLVcJECKHOswNSo=";

  # tests spin up servers and are slow; upstream CI runs them
  doCheck = false;

  meta = {
    description = "Local Cloud Bigtable emulator with sqlite persistence";
    homepage = "https://github.com/bitly/little_bigtable";
    license = lib.licenses.asl20;
    mainProgram = "little_bigtable";
  };
}
