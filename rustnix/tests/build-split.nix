# Verifies that `buildTargetOutputs` splits the whole-workspace build into a deps
# derivation and a final derivation, and keeps the member build on `-p <member>`.
#
# The fixture carries a non-Rust asset pulled in with `include_str!`, so a source
# filter that keeps only `.rs` and `.toml` files fails the build here.
{
  system,
  pkgs,
  nixpkgs,
  rustLib,
  lib ? pkgs.lib,
}: let
  fixture = ./fixtures/split-workspace;

  # rustnix derives pname from `workspace.package.name` on virtual manifests; the
  # fixture manifest declares version and edition only.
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

  # The 16-parameter signature: only the optional `installData` is left unset here,
  # because the installer fetches a published archive.
  buildTargetOutputs = options:
    rustLib.buildTargetOutputs ({
        inherit cargoToml system nixpkgs;
        cargoLock = {lockFile = fixture + "/Cargo.lock";};
        src = fixture;
        overlays = [];
      }
      // options);

  depsOf = build: build.packages.default.cargoArtifacts;
  outOf = build: build.packages.default.outPath;

  # Mirrors the nu-agent consumer: the Nix build fills a cache, tests run in CI.
  callerFinalArgs = {doCheck = false;};

  workspace = buildTargetOutputs {finalArgs = callerFinalArgs;};
  member = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    workspaceMember = "split-app";
  };

  workspaceDeps = depsOf workspace;

  # One return type, three keys, whatever the options.
  returnShape =
    builtins.attrNames workspace
    == ["checks" "packages" "pkgs"]
    && builtins.attrNames (buildTargetOutputs {
      finalArgs = callerFinalArgs;
      checks = {};
      bundle = false;
    })
    == ["checks" "packages" "pkgs"]
    && builtins.attrNames member == ["checks" "packages" "pkgs"];

  # `packages` holds derivations only, so flake-parts can type it as
  # `perSystem.packages`.
  packageSetKeys =
    builtins.attrNames workspace.packages
    == ["default" "deps" "split-workspace" "split-workspace-deps"];
  packageValuesAreDerivations =
    lib.all lib.isDerivation (builtins.attrValues workspace.packages)
    && lib.all lib.isDerivation (builtins.attrValues workspace.checks);

  # `pkgs` is the instance the derivations were built with.
  pkgsIsTheBuildInstance = workspace.pkgs.stdenv.hostPlatform.system == system;

  # One crate source file dropped: the deps derivation must not notice, the final
  # derivation must.
  withoutModule = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    # crane derives the dummy-source name from the source directory name, so the
    # filtered copy must keep it.
    src = lib.cleanSourceWith {
      name = "split-workspace";
      src = fixture;
      filter = path: _: baseNameOf path != "util.rs";
    };
  };

  # Cargo.lock changed: the deps derivation must rebuild.
  bumpedLock = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    cargoLock = {lockFile = ./fixtures/split-workspace-bumped.lock;};
  };

  # Caller-only attributes: an `env` that changes every commit, the build and
  # install hooks, and `doCheck` in either state must leave the deps derivation
  # keyed exactly as it is when they are absent.
  depsArgsInvariant = [
    workspace
    (buildTargetOutputs {finalArgs = {};})
    (buildTargetOutputs {finalArgs = callerFinalArgs // {env = {AGENT_GIT_SHA = "0badc0de";};};})
    (buildTargetOutputs {finalArgs = callerFinalArgs // {doCheck = true;};})
    (buildTargetOutputs {
      finalArgs =
        callerFinalArgs
        // {
          preBuild = "echo pre-build";
          postBuild = "echo post-build";
          preInstall = "echo pre-install";
          postInstall = "echo post-install";
          preFixup = "echo pre-fixup";
          postFixup = "echo post-fixup";
        };
    })
  ];
  depsArgsAreStable = lib.all (build: depsOf build == workspaceDeps) depsArgsInvariant;

  # `args` is the one forwarded set: a change there keys the deps derivation.
  depsFollowArgs =
    workspaceDeps
    != depsOf (buildTargetOutputs {
      finalArgs = callerFinalArgs;
      args = {env = {SPLIT_FIXTURE_FLAG = "1";};};
    });

  # `args` is forwarded verbatim to both derivations: an env key set there reaches
  # the deps drv and the final drv with the same value. An `env` key lands as a
  # top-level derivation attribute, like `doCheck` below.
  withArgs = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    args.env.SPLIT_SHARED_FLAG = "1";
  };
  withArgsDeps = depsOf withArgs;
  argsEnvReachesBoth =
    (withArgsDeps.SPLIT_SHARED_FLAG or null)
    == "1"
    && (withArgs.packages.default.SPLIT_SHARED_FLAG or null) == "1";

  argsKeysDeps =
    workspaceDeps
    != withArgsDeps
    && withArgsDeps
    != depsOf (buildTargetOutputs {
      finalArgs = callerFinalArgs;
      args.env.SPLIT_SHARED_FLAG = "2";
    });

  # The `finalArgs` overlay reaches the final derivation only: the volatile env is
  # on the final drv, the deps drv keeps the shared env and is the same drv as
  # without the overlay.
  withOverlay = buildTargetOutputs {
    args.env.SPLIT_SHARED_FLAG = "1";
    finalArgs = callerFinalArgs // {env.AGENT_GIT_SHA = "sha";};
  };
  withOverlayDeps = depsOf withOverlay;
  overlayStaysFinalOnly =
    (withOverlayDeps.SPLIT_SHARED_FLAG or null)
    == "1"
    && !(withOverlayDeps ? AGENT_GIT_SHA)
    && (withOverlay.packages.default.SPLIT_SHARED_FLAG or null) == "1"
    && (withOverlay.packages.default.AGENT_GIT_SHA or null) == "sha"
    && withOverlayDeps == withArgsDeps;

  # A check derivation reads the shared `args` set and keeps the deps drv; its own
  # inputs reach only its own derivation.
  checkWithArgs = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    args.env.SPLIT_SHARED_FLAG = "1";
    checks = {
      clippy = {};
      nextest = {
        nativeCheckInputs = [pkgs.hello];
        env.SPLIT_CHECK_ENV = "1";
      };
    };
  };
  clippyWithArgs = checkWithArgs.checks.clippy;
  nextestWithArgs = checkWithArgs.checks.nextest;
  checksShareDepsAndArgs =
    clippyWithArgs.cargoArtifacts
    == withArgsDeps
    && nextestWithArgs.cargoArtifacts == withArgsDeps
    && (clippyWithArgs.SPLIT_SHARED_FLAG or null) == "1"
    && (nextestWithArgs.SPLIT_SHARED_FLAG or null) == "1"
    && lib.elem pkgs.hello (nextestWithArgs.nativeBuildInputs or [])
    && (nextestWithArgs.SPLIT_CHECK_ENV or null) == "1"
    && !(withArgsDeps ? SPLIT_CHECK_ENV)
    && !(checkWithArgs.packages.default ? SPLIT_CHECK_ENV);

  # crane's vendoring overrides: the identity defaults change nothing, and a real
  # override patches the fixture's one registry crate (`hex`) once, in the
  # vendor derivation the deps drv, the final drv and the checks all read.
  identityOverrides = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    overrideVendorCargoPackage = _: drv: drv;
    overrideVendorGitCheckout = _: drv: drv;
  };
  identityOverridesChangeNothing =
    depsOf identityOverrides
    == workspaceDeps
    && outOf identityOverrides == outOf workspace;

  patchedVendor = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    checks = {
      nextest = {};
      clippy = {};
    };
    overrideVendorCargoPackage = p: drv:
      if p.name == "hex"
      then drv.overrideAttrs (old: {postInstall = (old.postInstall or "") + "touch $out/hex-vendor-marker";})
      else drv;
  };
  patchedVendorDeps = depsOf patchedVendor;
  patchedVendorDir = patchedVendorDeps.cargoVendorDir;
  vendorOverridePatchesOneCrate =
    patchedVendorDeps
    != workspaceDeps
    && patchedVendorDir == patchedVendor.packages.default.cargoVendorDir
    && patchedVendorDir == patchedVendor.checks.nextest.cargoVendorDir
    && patchedVendorDir == patchedVendor.checks.clippy.cargoVendorDir
    && !(patchedVendorDeps ? overrideVendorCargoPackage)
    && !(patchedVendorDeps ? overrideVendorGitCheckout)
    && !(patchedVendor.packages.default ? overrideVendorCargoPackage)
    && !(patchedVendor.packages.default ? overrideVendorGitCheckout);

  # A caller `args.cargoVendorDir` wins over the vendor derivation the library
  # injects.
  callerVendorDir = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    args.cargoVendorDir = pkgs.emptyDirectory;
  };
  callerVendorDirWins =
    toString (depsOf callerVendorDir).cargoVendorDir
    == toString pkgs.emptyDirectory
    && toString callerVendorDir.packages.default.cargoVendorDir
    == toString pkgs.emptyDirectory;

  # The whole forwarded set goes into `vendorCargoDeps`, the same set crane's own
  # internal call gets, so crane's other vendoring inputs still reach it: here
  # `args.registries` (an alternate registry for vendoring) builds a different
  # vendor derivation. Only `cargoVendorDir` is read from that build: crane also
  # hands `registries` to `mkDerivation`, where nixpkgs cannot coerce an attrset,
  # so its derivation path is not asked for.
  registriesVendor = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    args.registries = {mirror = "https://github.com/rust-lang/crates.io-index";};
  };
  registriesReachTheVendorDir =
    (depsOf registriesVendor).cargoVendorDir
    != workspaceDeps.cargoVendorDir;

  # Crane's defaults: `cargo check --all-targets` then `cargo build` in the build
  # phase, and `cargo test --no-run` in the check phase, which is what compiles
  # the dev-dependencies into the artifacts. The deps drv marks itself deps-only.
  depsDrv = depsOf workspace;
  depsKeepsCraneDefaults =
    depsDrv.doCheck
    && depsDrv.CRANE_BUILD_DEPS_ONLY == 1
    && lib.hasInfix "cargoWithProfile check" depsDrv.buildPhase
    && lib.hasInfix "--all-targets" depsDrv.buildPhase
    && lib.hasInfix "cargoWithProfile build" depsDrv.buildPhase
    && lib.hasInfix "cargoWithProfile test" depsDrv.checkPhase
    && lib.hasInfix "--no-run" depsDrv.checkPhase;

  # `default` is the built final derivation: it consumes the deps derivation
  # through `cargoArtifacts` and is not that derivation itself.
  workspaceReferencesDeps =
    workspace.packages.default ? cargoArtifacts
    && !lib.hasInfix "-deps" (baseNameOf (outOf workspace));

  # The deps drv is exported under both names so a binary cache can build and
  # push it on its own. Both keys are the drv the final build consumes.
  depsPackageIsExported =
    workspace.packages.deps
    == workspace.packages.default.cargoArtifacts
    && workspace.packages."split-workspace-deps" == workspace.packages.deps;

  # The `<pname>` key replaces the old `packageName` label.
  pnameKeyIsTheBuild = workspace.packages."split-workspace" == workspace.packages.default;

  # A member build is a single derivation: no deps keys.
  memberExportsNoDeps =
    builtins.attrNames member.packages
    == ["default" "split-app"]
    && !(member.packages ? deps)
    && !(builtins.hasAttr "split-app-deps" member.packages);

  # Check derivations share the deps drv. Their own inputs are theirs alone.
  withChecks = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    checks = {
      nextest = {
        nativeCheckInputs = [pkgs.hello];
        env.SPLIT_CHECK_ENV = "1";
      };
      clippy = {};
      fmt = {};
    };
  };
  nextestCheck = withChecks.checks.nextest;
  clippyCheck = withChecks.checks.clippy;
  fmtCheck = withChecks.checks.fmt;

  checksAreProduced =
    builtins.attrNames withChecks.checks
    == ["clippy" "fmt" "nextest"]
    && builtins.attrNames withChecks.packages
    == ["default" "deps" "split-workspace" "split-workspace-deps"]
    && !(withChecks.packages ? checks)
    && lib.all lib.isDerivation (builtins.attrValues withChecks.checks);

  checksShareDeps =
    nextestCheck.cargoArtifacts
    == workspaceDeps
    && clippyCheck.cargoArtifacts == workspaceDeps;

  # `cargoFmt` sets `cargoArtifacts = null` inside: it reads sources only.
  fmtSkipsDeps = fmtCheck.cargoArtifacts == null;

  # `nativeCheckInputs`, `env`, `partitions` and `partitionType` reach the nextest
  # drv and nothing else.
  nextestEnvVariant =
    (buildTargetOutputs {
      finalArgs = callerFinalArgs;
      checks.nextest.env.SPLIT_CHECK_ENV = "2";
    }).checks.nextest;
  nextestPartitioned =
    (buildTargetOutputs {
      finalArgs = callerFinalArgs;
      checks.nextest = {
        partitions = 2;
        partitionType = "hash";
      };
    }).checks.nextest;

  nextestForwardsPassthroughs =
    lib.elem pkgs.hello (nextestCheck.nativeBuildInputs or [])
    && nextestCheck != nextestEnvVariant
    && nextestPartitioned.name == "cargo-nextest-tests"
    && !(lib.elem pkgs.hello (depsDrv.nativeBuildInputs or []))
    && depsOf withChecks == workspaceDeps;

  noChecksByDefault =
    workspace.checks
    == {}
    && !(workspace.packages ? checks);

  # A member build produces no checks, and the return shape does not change.
  memberWithChecks = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    workspaceMember = "split-app";
    checks.nextest = {};
  };
  memberProducesNoChecks =
    builtins.attrNames memberWithChecks.packages
    == ["default" "split-app"]
    && memberWithChecks.checks == {};

  # `pname` replaces the workspace name in the package set keys and the derivation
  # name, and `version` replaces the parsed version. A cross target adds a
  # `static-<triple>-` infix to the name, so match by prefix and version.
  labelled = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    pname = "label";
    version = "9.9.9";
  };
  labelledName = labelled.packages.default.name;
  pnameKeysThePackageSet =
    builtins.attrNames labelled.packages
    == ["default" "deps" "label" "label-deps"]
    && labelled.packages.deps == labelled.packages.default.cargoArtifacts
    && lib.hasPrefix "label" labelledName
    && lib.hasInfix "9.9.9" labelledName;

  # `bundle = true` replaces the second `buildTargetOutputs` call a consumer used to
  # make with `archiveAndHash = true`: one call, one build.
  bundled = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    bundle = true;
  };
  bundleIsExported =
    builtins.attrNames bundled.packages
    == ["bundle" "default" "deps" "split-workspace" "split-workspace-deps"]
    && lib.hasInfix "split-workspace" bundled.packages.bundle.name
    && bundled.packages.default.outPath == workspace.packages.default.outPath;

  # The release installer is an extra key, never `default`. The fixture is a virtual
  # manifest, so this also covers the workspace fallback the installer name needs.
  installData = {
    ${system} = {
      url = "https://example.invalid/split-workspace.tgz";
      hash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
    };
  };

  withInstall = buildTargetOutputs {
    finalArgs = callerFinalArgs;
    inherit installData;
  };

  # An explicit `pname`/`version` reaches the installer name too, and `default` stays
  # the source build of that same call.
  overrideArgs = {
    finalArgs = callerFinalArgs;
    pname = "installer";
    version = "1.2.3";
  };
  withInstallOverride = buildTargetOutputs (overrideArgs // {inherit installData;});
  overrideWithoutInstall = buildTargetOutputs overrideArgs;

  installName = withInstall.packages.install-from-release.name;
  installOverrideName = withInstallOverride.packages.install-from-release.name;

  installIsExported =
    builtins.attrNames withInstall.packages
    == ["default" "deps" "install-from-release" "split-workspace" "split-workspace-deps"]
    && !(workspace.packages ? install-from-release)
    && (withInstall.packages.install-from-release.phases or []) == ["unpackPhase" "installPhase"]
    # Virtual manifest, no `[package]` section: the name comes from the resolved
    # workspace values. Cross targets add a `static-<triple>-` infix.
    && lib.hasPrefix "split-workspace" installName
    && lib.hasInfix "0.1.0" installName
    && withInstall.packages.default.outPath == workspace.packages.default.outPath;

  installFollowsOverrides =
    lib.hasPrefix "installer" installOverrideName
    && lib.hasInfix "1.2.3" installOverrideName
    && withInstallOverride.packages.default.outPath
    == overrideWithoutInstall.packages.default.outPath;

  # The member branch must stay on `buildRustPackage`: crane adds
  # `cargoArtifacts` and never receives the nixpkgs `cargoBuildFlags`.
  memberKeepsBuildRustPackage =
    !(member.packages.default ? cargoArtifacts) && member.packages.default ? cargoBuildFlags;
in
  assert lib.assertMsg returnShape
  "the return is not `{ checks; packages; pkgs; }` for every option set";
  assert lib.assertMsg packageSetKeys
  "the package set does not hold exactly `default`, `<pname>`, `deps` and `<pname>-deps`";
  assert lib.assertMsg packageValuesAreDerivations
  "a value in the packages or checks set is not a derivation";
  assert lib.assertMsg pkgsIsTheBuildInstance
  "the returned pkgs is not the instance the derivations were built with";
  assert lib.assertMsg (lib.hasInfix "-deps" (baseNameOf workspaceDeps))
  "the whole-workspace build does not consume a deps derivation";
  assert lib.assertMsg workspaceReferencesDeps
  "`default` is not the final derivation, or does not consume the deps derivation";
  assert lib.assertMsg (workspaceDeps == depsOf withoutModule)
  "a workspace source edit changed the deps derivation";
  assert lib.assertMsg depsArgsAreStable
  "a caller-only attribute keyed the deps derivation";
  assert lib.assertMsg depsFollowArgs
  "an `args` change did not key the deps derivation";
  assert lib.assertMsg argsEnvReachesBoth
  "an `args.env` key did not reach the deps and the final derivation with the same value";
  assert lib.assertMsg argsKeysDeps
  "an `args` change did not key the deps derivation";
  assert lib.assertMsg overlayStaysFinalOnly
  "the `finalArgs` overlay did not stay on the final derivation, or it changed the deps derivation";
  assert lib.assertMsg checksShareDepsAndArgs
  "a check derivation did not share the deps derivation, lost the shared `args.env`, or leaked its own inputs";
  assert lib.assertMsg identityOverridesChangeNothing
  "an identity `overrideVendorCargoPackage`/`overrideVendorGitCheckout` changed a derivation";
  assert lib.assertMsg vendorOverridePatchesOneCrate
  "a `overrideVendorCargoPackage` did not key the deps derivation, or the derivations do not share one vendor derivation, or an override leaked into the derivation args";
  assert lib.assertMsg callerVendorDirWins
  "an `args.cargoVendorDir` did not win over the vendor derivation the library injects";
  assert lib.assertMsg registriesReachTheVendorDir
  "an `args.registries` value did not reach the vendor derivation";
  assert lib.assertMsg depsKeepsCraneDefaults
  "the deps derivation does not run crane's default build and check commands";
  assert lib.assertMsg depsPackageIsExported
  "the deps derivation is not exported, or is not the one the final build consumes";
  assert lib.assertMsg pnameKeyIsTheBuild
  "the `<pname>` key does not hold the final derivation";
  assert lib.assertMsg memberExportsNoDeps
  "a member build exported a deps derivation";
  assert lib.assertMsg checksAreProduced
  "the checks option did not produce `nextest`, `clippy` and `fmt`";
  assert lib.assertMsg checksShareDeps
  "a check derivation does not share the deps derivation";
  assert lib.assertMsg fmtSkipsDeps
  "the fmt check uses cargo artifacts";
  assert lib.assertMsg nextestForwardsPassthroughs
  "the nextest passthroughs did not reach the check derivation, or they keyed the deps derivation";
  assert lib.assertMsg noChecksByDefault
  "the return carries check derivations without the option";
  assert lib.assertMsg memberProducesNoChecks
  "a member build produced checks";
  assert lib.assertMsg pnameKeysThePackageSet
  "an explicit pname/version did not reach the package set keys and the final derivation name";
  assert lib.assertMsg bundleIsExported
  "`bundle = true` did not add a bundle key holding the archive";
  assert lib.assertMsg installIsExported
  "`installData` did not add an `install-from-release` key beside a source `default`, or its name did not follow the resolved workspace values";
  assert lib.assertMsg installFollowsOverrides
  "an explicit pname/version did not reach the install-from-release derivation name";
  assert lib.assertMsg (outOf workspace != outOf withoutModule)
  "a workspace source edit did not change the final derivation";
  assert lib.assertMsg (workspaceDeps != depsOf bumpedLock)
  "a Cargo.lock change did not change the deps derivation";
  assert lib.assertMsg memberKeepsBuildRustPackage
  "the member build is not on the buildRustPackage engine";
    pkgs.runCommand "build-split-tests" {
      nativeBuildInputs = [pkgs.findutils pkgs.gnugrep pkgs.gnutar pkgs.zstd];
    } ''
      test -x ${workspace.packages.default}/bin/split-app
      grep -q hello-from-asset-file ${workspace.packages.default}/bin/split-app
      # Member path: built from source with `-p split-app`, not symlinked.
      test -x ${member.packages.default}/bin/split-app
      test ! -L ${member.packages.default}/bin/split-app
      grep -q hello-from-asset-file ${member.packages.default}/bin/split-app
      test "$(${member.packages.default}/bin/split-app)" = hello-from-asset-file
      # `bundle = true` yields the archive next to the source build, in one call.
      test -f ${bundled.packages.bundle}/split-workspace.tgz
      # The deps artifacts carry a compiled dev-dependency. Crane's default
      # `cargo check --all-targets` and `cargo test --no-run` passes both pull it
      # in; `cargo build` alone does not.
      mkdir deps-artifacts
      ${pkgs.zstd}/bin/zstd -dc ${workspaceDeps}/target.tar.zst | tar -x -C deps-artifacts
      find deps-artifacts -name 'libsplit_devkit-*' | grep -q .
      # The check derivations build. `nextest` runs the fixture test suite against
      # the shared deps artifacts; `clippy` and `fmt` gate the source.
      test -e ${nextestCheck}
      test -e ${clippyCheck}
      test -e ${fmtCheck}
      # The vendoring override patched the vendored `hex` crate, and the deps
      # drv builds against that patched vendor derivation.
      find -L ${patchedVendorDir} -name hex-vendor-marker | grep -q .
      test -e ${patchedVendorDeps}
      touch $out
    ''
