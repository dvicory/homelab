{ lib, rustPlatform }:
rustPlatform.buildRustPackage {
  pname = "preserve";
  version = "0.1.0";
  src = lib.cleanSource ./.;
  cargoLock.lockFile = ./Cargo.lock;
  meta = {
    mainProgram = "preserve";
    description = "Inspect backup coverage and rehearse recovery in fresh scratch";
    platforms = lib.platforms.unix;
  };
}
