{
  args ? {},
  cargoLock,
  checks ? null,
  craneLib,
  finalArgs ? {},
  overrideVendorCargoPackage ? _: drv: drv,
  overrideVendorGitCheckout ? _: drv: drv,
  pname,
  pkgs,
  src,
  toolchain,
  version,
  workspaceMember ? null,
}: let
  cargoBuildFlags =
    if workspaceMember != null
    then ["-p" workspaceMember]
    else [];

  # `buildRustPackage` takes the lock file and the git-dependency hashes inside a
  # `cargoLock` attribute set; crane takes the path plus `outputHashes`. Accept
  # both so either call style keeps working.
  cargoLockConfig =
    if builtins.isAttrs cargoLock
    then cargoLock
    else {lockFile = cargoLock;};

  # The library's one merge rule: `base // overlay`, plus a one-level `env` union
  # so an overlay that sets its own env keys keeps the base ones. The overlay wins
  # a duplicate key, and nothing merges below `env`.
  overlayArgs = base: overlay:
    base // overlay // {env = (base.env or {}) // (overlay.env or {});};

  # One crane-shaped argument set, forwarded verbatim to `buildDepsOnly`, to
  # `buildPackage` and to the check derivations. The library injects the name,
  # version, source, lock file, `strictDeps` and the vendor derivation so the
  # derivations and the package set keys agree; the caller's `args` supplies
  # everything else. The library-injected keys win on a duplicate, except
  # `cargoVendorDir`: a caller `args.cargoVendorDir` wins over the injected one.
  craneArgs =
    args
    // {
      inherit pname version src;
      cargoLock = cargoLockConfig.lockFile;
      # `buildRustPackage` sets strictDeps; crane leaves it at the stdenv
      # default. Keep the hook ordering and PATH the current builds rely on.
      strictDeps = true;
    }
    // pkgs.lib.optionalAttrs (cargoLockConfig ? outputHashes) {
      inherit (cargoLockConfig) outputHashes;
    }
    // pkgs.lib.optionalAttrs (!args ? cargoVendorDir) {
      cargoVendorDir = craneVendorDir;
    };

  # One vendor derivation for every crane derivation of this build: the deps drv,
  # the final drv and the check derivations all read the same vendored sources, so
  # the overrides apply once. crane would otherwise compute it per derivation.
  #
  # It receives the whole `craneArgs`, the same set crane's own internal
  # `vendorCargoDeps args` call gets, so every passthrough it consumes reaches it:
  # `src`, `cargoLock`, `cargoLockContents`, `cargoLockParsed`, `outputHashes` and
  # `registries`. `vendorCargoDeps` reads only those keys and never
  # `cargoVendorDir`, so referencing `craneArgs` here is not a recursion. A caller
  # `args.cargoVendorDir` wins and this binding is then never forced.
  craneVendorDir = craneLib.vendorCargoDeps (craneArgs
    // {
      inherit overrideVendorCargoPackage overrideVendorGitCheckout;
    });

  # The final derivation takes `craneArgs` and then the caller's `finalArgs`
  # overlay: volatile env, the build and install hooks, `doCheck`. `env` is the one
  # attribute the overlay adds to instead of replacing, because both caller sets
  # own env keys.
  finalSet = overlayArgs craneArgs finalArgs;

  # Only the final derivation installs binaries, so the Darwin rewrite of the
  # libiconv reference stays there.
  darwinPostFixup = pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
    for bin in $out/bin/*; do
      if [[ -f "$bin" && -x "$bin" ]]; then
        # Replace Nix store paths with system paths for common libraries
        ${pkgs.stdenv.cc.targetPrefix}install_name_tool -change \
          "${pkgs.libiconv}/lib/libiconv.2.dylib" \
          "/usr/lib/libiconv.2.dylib" \
          "$bin" 2>/dev/null || true
      fi
    done
  '';
in
  if workspaceMember != null
  then
    # Member builds keep the pre-crane engine. `buildRustPackage` accepts a
    # derivation as `src` and honours the nixpkgs cargo flags callers pass through
    # `args` (e.g. `buildFeatures`); crane does neither. Both caller sets reach
    # this single derivation.
    (pkgs.makeRustPlatform {
      cargo = toolchain;
      rustc = toolchain;
    }).buildRustPackage (overlayArgs
      ({
          inherit pname version src cargoLock cargoBuildFlags;
          buildInputs = args.buildInputs or [];
          nativeBuildInputs = args.nativeBuildInputs or [];

          postFixup = darwinPostFixup;
        }
        // args)
      finalArgs)
  else let
    # The whole-workspace split returns both derivations so the caller can export
    # the deps drv: a binary cache can push it on its own.
    #
    # The deps derivation sees `craneArgs` only. The overlay would key it on
    # caller-volatile values: an `env` that changes every commit, the hooks, and
    # `doCheck`, which callers set to false and which would then skip crane's
    # check phase and leave the dev-dependencies out of the artifacts. Crane's
    # default build (`cargo check --all-targets`, then `cargo build`) and check
    # (`cargo test --no-run`) commands apply. Editing crate sources does not dirty
    # it: crane derives a dummy source from Cargo.lock and the Cargo.toml files.
    deps = craneLib.buildDepsOnly craneArgs;

    # Check derivations reuse the deps artifacts, so they recompile only the
    # workspace crates. Each entry keeps its own inputs (`nativeCheckInputs`, `env`,
    # `partitions`) on top of the shared set, and its `env` unions with `args.env`
    # instead of replacing it: a test-time variable must not drop a
    # compile-affecting one and rerun the dependency build scripts.
    checkDrvs =
      if checks == null
      then {}
      else
        pkgs.lib.optionalAttrs (checks ? nextest) {
          nextest = craneLib.cargoNextest (overlayArgs (craneArgs // {cargoArtifacts = deps;}) checks.nextest);
        }
        // pkgs.lib.optionalAttrs (checks ? clippy) {
          clippy = craneLib.cargoClippy (overlayArgs (craneArgs // {cargoArtifacts = deps;}) checks.clippy);
        }
        // pkgs.lib.optionalAttrs (checks ? fmt) {
          # `cargoFmt` sets `cargoArtifacts = null`: it reads sources only.
          fmt = craneLib.cargoFmt (overlayArgs craneArgs checks.fmt);
        };
  in {
    final = craneLib.buildPackage (finalSet
      // {
        postFixup = (finalSet.postFixup or "") + darwinPostFixup;
        cargoArtifacts = deps;
      });
    inherit deps;
    checks = checkDrvs;
  }
