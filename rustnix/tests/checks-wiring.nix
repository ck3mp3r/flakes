# Proves the consumer wiring end to end. A flake-parts consumer binds
# `packages = build.packages` and `checks = build.checks`, so `perSystem.packages`
# holds derivations only and `nix flake check` runs the workspace's own suite.
{
  system,
  pkgs,
  nixpkgs,
  rustLib,
  lib ? pkgs.lib,
}: let
  fixture = ./fixtures/split-workspace;

  cargoToml = let
    raw = builtins.fromTOML (builtins.readFile (fixture + "/Cargo.toml"));
  in
    raw
    // {
      workspace =
        raw.workspace
        // {
          package = (raw.workspace.package or {}) // {name = "split-workspace";};
        };
    };

  # The shape a consumer writes; `checks.nextest` mirrors nu-agent's need for a
  # tool the test suite spawns. One call yields packages and checks together.
  build = rustLib.buildTargetOutputs {
    inherit cargoToml system nixpkgs;
    cargoLock = {lockFile = fixture + "/Cargo.lock";};
    src = fixture;
    overlays = [];
    finalArgs.doCheck = false;
    checks = {
      nextest.nativeCheckInputs = [pkgs.hello];
      clippy = {};
      fmt = {};
    };
  };

  # `pkgs` is renamed: the argument `pkgs` above stays the native instance this
  # test runs in.
  inherit (build) packages checks;
  buildPkgs = build.pkgs;

  wrapperShape =
    builtins.attrNames build
    == ["checks" "packages" "pkgs"]
    && builtins.attrNames packages
    == ["default" "deps" "split-workspace" "split-workspace-deps"]
    && builtins.attrNames checks == ["clippy" "fmt" "nextest"]
    && !(packages ? checks);

  # `pkgs` is the instance the derivations were built with, not the argument.
  pkgsIsTheBuildInstance = buildPkgs.stdenv.hostPlatform.system == system;

  # flake-parts types `perSystem.packages` and `perSystem.checks` as derivations, so
  # every value of both sets must be one.
  allDerivations =
    lib.all lib.isDerivation (builtins.attrValues packages)
    && lib.all lib.isDerivation (builtins.attrValues checks);
in
  assert lib.assertMsg wrapperShape
  "the return shape is not `{ packages; checks; }` with a derivation-only package set";
  assert lib.assertMsg allDerivations
  "a value in the packages or checks set is not a derivation";
  assert lib.assertMsg pkgsIsTheBuildInstance
  "`pkgs` is not the instance the derivations were built with";
    pkgs.runCommand "checks-wiring-tests" {} ''
      # `perSystem.checks` reaches the crate's own suite: building the nextest check
      # runs it.
      test -e ${checks.nextest}
      test -x ${packages.default}/bin/split-app
      touch $out
    ''
