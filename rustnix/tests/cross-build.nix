# Verifies the crane split under cross-compilation: the deps derivation and the
# final derivation both bind to the cross pkgs from `mkCrossPkgs`, compile for
# the target triple, and produce a statically linked musl binary.
{
  system,
  pkgs,
  nixpkgs,
  rustLib,
  lib ? pkgs.lib,
}: let
  fixture = ./fixtures/split-workspace;
  utils = import ../lib/utils.nix;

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

  # The build system is the flake system. Every mapping picks a Linux target, so
  # the build exercises the musl static path and, on Darwin, an architecture
  # change as well.
  target =
    {
      "aarch64-darwin" = "aarch64-linux";
      "aarch64-linux" = "x86_64-linux";
      "x86_64-linux" = "aarch64-linux";
    }
    .${
      system
    };

  targetTriple = utils.getTarget {system = target;};
  arch =
    if lib.hasPrefix "aarch64" target
    then "ARM aarch64"
    else "x86-64";

  cross = rustLib.mkCrossPkgs {
    inherit nixpkgs system target;
    overlays = [];
  };

  # The library itself for a Linux system: `pkgs` in the return must be the static
  # musl instance `mkCrossPkgs` builds, not a native one. nixpkgs reports the cross
  # configuration through `stdenv.hostPlatform` (it has no `pkgs.crossSystem`
  # attribute). Evaluated only, never built, so this works from any host.
  linuxResult = rustLib.buildTargetOutputs {
    inherit cargoToml nixpkgs;
    system = "x86_64-linux";
    cargoLock = {lockFile = fixture + "/Cargo.lock";};
    src = fixture;
    overlays = [];
  };
  linuxPkgsIsTheStaticCrossInstance =
    linuxResult.pkgs.stdenv.hostPlatform.isStatic
    && linuxResult.pkgs.stdenv.hostPlatform.isMusl;

  # Same wiring as `buildTargetOutputs`: one crane lib bound to the cross pkgs,
  # one toolchain, both engine paths.
  craneLib = rustLib.mkCraneLib {inherit (cross) pkgs toolchain;};

  # `build.nix` takes the name and version from its caller; the library resolves
  # them in `default.nix`. The fixture is a virtual manifest, so the fallback name
  # comes from its `workspace.package` section.
  fixturePname = cargoToml.workspace.package.name;
  fixtureVersion = cargoToml.workspace.package.version;

  mkPackage = {
    pname ? null,
    version ? null,
    workspaceMember ? null,
  }:
    cross.callPackage ../lib/rust/build.nix {
      inherit craneLib workspaceMember;
      # The same precedence `default.nix` applies: an explicit name wins, then the
      # member name, then the parsed Cargo.toml.
      pname =
        if pname != null
        then pname
        else if workspaceMember != null
        then workspaceMember
        else fixturePname;
      version =
        if version != null
        then version
        else fixtureVersion;
      cargoLock = {lockFile = fixture + "/Cargo.lock";};
      src = fixture;
      inherit (cross) toolchain;
      extraArgs.doCheck = false;
    };

  # The whole-workspace path returns `{ final; deps; }`; the member path returns the
  # single `buildRustPackage` derivation.
  workspacePackage = mkPackage {};
  workspace = workspacePackage.final;
  member = mkPackage {workspaceMember = "split-app";};

  # A caller `pname`/`version` replaces the parsed Cargo.toml on both paths, and
  # `workspaceMember` still selects the crate on the member path. A cross target
  # adds a `static-<triple>-` infix to the name, so match by prefix and version.
  renamedWorkspace =
    (mkPackage {
      pname = "label";
      version = "9.9.9";
    }).final;
  renamedMember = mkPackage {
    pname = "label";
    version = "9.9.9";
    workspaceMember = "split-app";
  };

  nameOverrides =
    lib.hasPrefix "label" renamedWorkspace.name
    && lib.hasInfix "9.9.9" renamedWorkspace.name
    && lib.hasPrefix "label" renamedMember.name
    && lib.hasPrefix "split-app" member.name
    && lib.hasPrefix "split-workspace" workspace.name;

  staticElf = pkg: ''
    file -b ${pkg}/bin/split-app | grep -E "^ELF 64-bit LSB (pie )?executable, ${arch}, .*(statically|static-pie) linked"
  '';
in
  assert lib.assertMsg (cross.pkgs.stdenv.hostPlatform.system == target)
  "the crane lib is not bound to the cross pkgs";
  assert lib.assertMsg cross.pkgs.stdenv.hostPlatform.isStatic
  "the musl static linking of the cross pkgs is lost";
  assert lib.assertMsg (cross.pkgs.stdenv.hostPlatform.rust.rustcTarget == targetTriple)
  "the cross pkgs target the wrong triple";
  assert lib.assertMsg (system != target)
  "the build system equals the target system, so nothing is cross-compiled";
  assert lib.assertMsg (workspace ? cargoArtifacts && lib.hasInfix "-deps" (baseNameOf "${workspace.cargoArtifacts}"))
  "the cross whole-workspace build does not consume a deps derivation";
  assert lib.assertMsg (!(member ? cargoArtifacts))
  "the cross member build gained a deps derivation, so it no longer uses a single derivation";
  assert lib.assertMsg (workspacePackage.deps == workspace.cargoArtifacts)
  "the cross build does not export the deps derivation the final build consumes";
  assert lib.assertMsg nameOverrides
  "the explicit pname/version do not replace the Cargo.toml name chain";
  assert lib.assertMsg linuxPkgsIsTheStaticCrossInstance
  "the returned pkgs for a Linux system is not the static musl cross instance";
    pkgs.runCommand "cross-build-tests" {
      nativeBuildInputs = [pkgs.file pkgs.gnugrep pkgs.gnutar pkgs.zstd];
    } ''
      # Both crane derivations of the split produce a statically linked musl
      # binary for the target architecture.
      ${staticElf workspace}
      ${staticElf member}

      # The deps derivation compiled dependencies for the target triple, so its
      # artifacts carry the target's profile directory.
      zstd -dc ${workspace.cargoArtifacts}/target.tar.zst > target.tar
      tar -tf target.tar | grep -F "./${targetTriple}/release/" > target-matches
      test -s target-matches

      touch $out
    ''
