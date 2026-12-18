# golem-node, the program a node runs (node/ in this repo).
{ rustPlatform, lib }:

rustPlatform.buildRustPackage {
  pname = "golem-node";
  version = "0.1.0";
  src = lib.cleanSource ../node;
  cargoLock.lockFile = ../node/Cargo.lock;
  meta = {
    description = "Golem's node: runs work sessions on the user's machine";
    mainProgram = "golem-node";
  };
}
