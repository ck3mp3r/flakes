{
  fenix,
  crane,
}: let
  utils = import ../utils.nix;

  mkPkgs = {
    system,
    nixpkgs,
    overlays ? [],
    config ? {},
    crossSystem ? null,
  }:
    import nixpkgs ({
        inherit system overlays;
        config = {allowUnfree = true;} // config;
      }
      // (
        if crossSystem != null
        then {inherit crossSystem;}
        else {}
      ));

  # fenix bug: on Darwin, rust-objcopy/rust-lld load `@rpath/libLLVM.dylib`
  # relative to `@loader_path/../lib`, i.e. `$lib/rustlib/<triplet>/lib`, but the
  # dylib only ships at `$out/lib/libLLVM.dylib`. The fenix `combine` (symlinkJoin)
  # only materializes `$out/bin` and `librustc_driver-*`, so this must be fixed in
  # the rustc component itself (rustc-unwrapped) before toolchain assembly.
  rustcFor = system: let
    p = fenix.packages.${system};
    isDarwin = builtins.match ".*-darwin" system != null;
    rustc =
      if isDarwin
      then p.stable.rustc-unwrapped
      else p.stable.rustc;
  in
    if !isDarwin
    then rustc
    else
      rustc.overrideAttrs (old: {
        installPhase =
          (old.installPhase or "")
          + ''
            if [ -d "$out/lib" ] && [ -e "$out/lib/libLLVM.dylib" ]; then
              for tgt in "$out"/lib/rustlib/*; do
                if [ -d "$tgt" ] && [ -e "$tgt/bin/rust-objcopy" ]; then
                  mkdir -p "$tgt/lib"
                  if [ ! -e "$tgt/lib/libLLVM.dylib" ]; then
                    ln -s "$out/lib/libLLVM.dylib" "$tgt/lib/libLLVM.dylib"
                  fi
                fi
              done
            fi
          '';
      });

  mkToolchain = {
    system,
    targets ? [],
    extras ? [],
    variant ? "musl",
  }: let
    fenixTarget = utils.getTarget {inherit system variant;};
    baseToolchain = [
      fenix.packages.${system}.stable.cargo
      (rustcFor system)
      fenix.packages.${system}.targets.${fenixTarget}.stable.rust-std
    ];
    additionalStd = map (t: fenix.packages.${system}.targets.${t}.stable.rust-std) targets;
    extraComponents = map (e: fenix.packages.${system}.stable.${e}) extras;
  in
    fenix.packages.${system}.combine (baseToolchain ++ additionalStd ++ extraComponents);

  mkRustPlatform = {
    system,
    nixpkgs,
    overlays ? [],
    targets ? [],
    extras ? [],
    variant ? "musl",
    config ? {},
  }: let
    pkgs = mkPkgs {inherit system nixpkgs overlays config;};
    toolchain = mkToolchain {inherit system targets extras variant;};
  in
    pkgs.makeRustPlatform {
      cargo = toolchain;
      rustc = toolchain;
    };

  # The function form splices the toolchain, which crane requires when
  # cross-compiling; a bare derivation triggers a crane evaluation warning.
  mkCraneLib = {
    pkgs,
    toolchain,
  }:
    (crane.mkLib pkgs).overrideToolchain (_: toolchain);

  # Configure cross-compilation pkgs for a specific target
  mkCrossPkgs = {
    system,
    target,
    nixpkgs,
    overlays,
    additionalTargets ? [],
    extras ? [],
    linuxVariant ? "musl",
  }: let
    fenixTarget = utils.getTarget {
      system = target;
      variant = linuxVariant;
    };
    isTargetLinux = builtins.match ".*-linux" target != null;
    isCrossCompiling = target != system;

    # Import nixpkgs with cross-compilation support when needed
    tmpPkgs =
      if isCrossCompiling || isTargetLinux
      then
        mkPkgs {
          inherit system nixpkgs overlays;
          crossSystem = {
            config = fenixTarget;
            rustc = {config = fenixTarget;};
            isStatic = isTargetLinux; # Static musl builds for Linux
          };
        }
      else mkPkgs {inherit system nixpkgs overlays;};

    # Toolchain always comes from build system
    toolchain = with fenix.packages.${system};
      combine (
        [
          stable.cargo
          (rustcFor system)
          # Build-script and proc-macro stdlib for the build system. Cargo
          # compiles them for its host, so a target-only stdlib fails the build
          # with "can't find crate for std".
          stable.rust-std
          targets.${fenixTarget}.stable.rust-std # Target-specific stdlib
          # crane splices `clippy`/`rustfmt` from the toolchain, and the clippy
          # driver resolves its sysroot from its own package, so the components
          # belong in this shared toolchain whose sysroot carries both stdlibs.
          stable.clippy
          stable.rustfmt
        ]
        ++ (map (t: targets.${t}.stable.rust-std) additionalTargets)
        ++ (map (e: stable.${e}) extras)
      );
    callPackage = tmpPkgs.lib.callPackageWith (tmpPkgs
      // {
        config = fenixTarget;
        inherit toolchain;
      });
  in {
    inherit callPackage;
    pkgs = tmpPkgs;
    inherit toolchain;
  };

  # Assemble the package attribute set from components. `default` and the `<pname>`
  # key both hold the built-from-source derivation; `deps`, `bundle` and
  # `install-from-release` are added only when the caller asked for them.
  mkPackageSet = {
    binaryPackage,
    bundlePackage ? null,
    depsPackage ? null,
    installPackage ? null,
    pname,
  }: let
    # The deps drv is exported under its own name so a binary cache can build and
    # push it before anything else.
    depsPackages =
      if depsPackage != null
      then {
        deps = depsPackage;
        "${pname}-deps" = depsPackage;
      }
      else {};
    bundlePackages =
      if bundlePackage != null
      then {bundle = bundlePackage;}
      else {};
    installPackages =
      if installPackage != null
      then {"install-from-release" = installPackage;}
      else {};
  in
    {
      default = binaryPackage;
      "${pname}" = binaryPackage;
    }
    // depsPackages
    // bundlePackages
    // installPackages;

  # The caller decides which systems to build: this returns one result for the
  # `system` it is given. The argument pattern has no catch-all, so an unknown
  # attribute (a pre-consolidation name, for instance) fails evaluation instead of
  # being ignored.
  buildTargetOutputs = {
    src,
    system,
    nixpkgs,
    cargoToml,
    cargoLock,
    overlays ? [],
    pname ? null,
    version ? null,
    workspaceMember ? null,
    args ? {},
    finalArgs ? {},
    overrideVendorCargoPackage ? _: drv: drv,
    overrideVendorGitCheckout ? _: drv: drv,
    checks ? {},
    bundle ? false,
    installData ? null,
  }: let
    cross = mkCrossPkgs {
      inherit system nixpkgs overlays;
      target = system;
    };

    # Both crane derivations of the workspace split (deps and final) take the
    # toolchain and native inputs of this target, so the deps cache stays valid
    # for it.
    craneLib = mkCraneLib {
      inherit (cross) pkgs toolchain;
    };

    # The single name/version site for the whole chain. A caller `pname` wins on
    # both paths; otherwise the parsed Cargo.toml decides, and `workspaceMember`
    # supplies the name only when it is set. `pname`/`version` are read here and
    # nowhere else, so the package set keys, the bundle name and both derivations
    # agree.
    resolvedPname =
      if pname != null
      then pname
      else if workspaceMember != null
      then workspaceMember
      else if cargoToml ? package
      then cargoToml.package.name
      else cargoToml.workspace.package.name;

    resolvedVersion =
      if version != null
      then version
      else if cargoToml ? package
      then cargoToml.package.version
      else cargoToml.workspace.package.version;

    # `checks = {}` means no check derivations, which `build.nix` spells `null`.
    # The whole-workspace path returns both derivations of the crane split; the
    # member path returns the single `buildRustPackage` derivation.
    buildResult = cross.callPackage ./build.nix {
      inherit args cargoLock craneLib finalArgs overrideVendorCargoPackage overrideVendorGitCheckout src workspaceMember;
      inherit (cross) toolchain;
      checks =
        if checks == {}
        then null
        else checks;
      pname = resolvedPname;
      version = resolvedVersion;
    };

    binaryPackage =
      if workspaceMember != null
      then buildResult
      else buildResult.final;

    # A member build is a single derivation, so it has no deps drv to export.
    depsPackage =
      if workspaceMember != null
      then null
      else buildResult.deps;

    # A member build produces no checks either.
    checkPackages =
      if workspaceMember != null
      then {}
      else buildResult.checks;

    # `bundle = true` replaces the second `buildTargetOutputs` call a consumer used
    # to make with `archiveAndHash = true`.
    bundlePackage =
      if bundle
      then
        (import ../archiveAndHash.nix) {
          drv = binaryPackage;
          pkgs = mkPkgs {inherit system nixpkgs overlays;};
          name = resolvedPname;
        }
      else null;

    # The release installer reads a published archive, so it is an extra key and not
    # `default`: `default` always holds the built-from-source derivation.
    installPackage =
      if installData != null && installData ? ${system}
      then
        cross.pkgs.callPackage ./install.nix {
          data = installData.${system};
          pname = resolvedPname;
          version = resolvedVersion;
        }
      else null;

    packageSet = mkPackageSet {
      inherit binaryPackage bundlePackage depsPackage installPackage;
      pname = resolvedPname;
    };
  in {
    packages = packageSet;
    checks = checkPackages;
    # The instance the derivations were built with: for a Linux target this is the
    # static musl cross set, not the caller's native `pkgs`.
    inherit (cross) pkgs;
  };
in {
  inherit buildTargetOutputs mkCraneLib mkCrossPkgs mkPackageSet mkPkgs mkToolchain mkRustPlatform;
  overlays.fenix = fenix.overlays.default;
}
