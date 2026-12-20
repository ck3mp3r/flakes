# Verifies that the shared toolchain carries the `clippy` and `rustfmt` components,
# so the clippy check on a Linux target resolves a sysroot that holds both the
# host stdlib and the target musl stdlib.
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

  # The static musl cross instance `buildTargetOutputs` uses for any Linux
  # target. Evaluated only, so it works on any host.
  muslCross = rustLib.mkCrossPkgs {
    system = "x86_64-linux";
    target = "x86_64-linux";
    inherit nixpkgs;
    overlays = [];
  };

  # `paths` holds store paths, so the component name is the base name.
  componentNames = builtins.map baseNameOf muslCross.toolchain.paths;

  toolchainCarriesChecks =
    builtins.any (n: builtins.match ".*clippy.*" n != null) componentNames
    && builtins.any (n: builtins.match ".*rustfmt.*" n != null) componentNames;

  # `buildTargetOutputs` builds its cross instance with itself as the target.
  ownCross = rustLib.mkCrossPkgs {
    inherit system nixpkgs;
    target = system;
    overlays = [];
  };

  withChecks = rustLib.buildTargetOutputs {
    inherit cargoToml system nixpkgs;
    cargoLock = {lockFile = fixture + "/Cargo.lock";};
    src = fixture;
    overlays = [];
    finalArgs.doCheck = false;
    checks = {
      clippy = {};
      fmt = {};
    };
  };

  clippyCheck = withChecks.checks.clippy;
  clippyInputs = clippyCheck.nativeBuildInputs or [];

  clippyUsesSharedToolchain =
    builtins.elem (toString ownCross.toolchain)
    (builtins.map (p: p.outPath or (toString p)) clippyInputs);

  # A standalone fenix clippy bundles only the host stdlib, which is the sysroot
  # that fails a musl target with "can't find crate for std".
  clippyHasNoStandaloneClippy =
    !(builtins.any (p: lib.hasPrefix "clippy-" (p.name or "")) clippyInputs);

  libFiles = dir:
    builtins.concatLists (
      lib.mapAttrsToList (
        name: type:
          if type == "directory"
          then libFiles (dir + "/${name}")
          else [(dir + "/${name}")]
      ) (builtins.readDir dir)
    );

  noCheckToolsPlumbing =
    !(lib.any (f: lib.hasInfix "checkTools" (builtins.readFile f)) (libFiles ../lib));
in
  assert lib.assertMsg toolchainCarriesChecks
  "the shared toolchain carries no clippy or rustfmt component";
  assert lib.assertMsg clippyUsesSharedToolchain
  "the clippy check does not use the shared toolchain";
  assert lib.assertMsg clippyHasNoStandaloneClippy
  "the clippy check still takes a standalone clippy derivation";
  assert lib.assertMsg noCheckToolsPlumbing
  "the rustnix lib still references checkTools";
    pkgs.runCommand "toolchain-components-tests" {} ''
      touch $out
    ''
