{
  cargoLock,
  checks ? null,
  checkTools ? {},
  craneLib,
  depsExtraArgs ? {},
  extraArgs ? {},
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

  # Attributes that change how the dependency graph compiles. Both crane
  # derivations must see the same values, or the deps cache misses when they
  # change.
  sharedArgs = {
    inherit pname version src;
    cargoLock = cargoLockConfig.lockFile;
    outputHashes = cargoLockConfig.outputHashes or {};
    # `buildRustPackage` sets strictDeps; crane leaves it at the stdenv
    # default. Keep the hook ordering and PATH the current builds rely on.
    strictDeps = true;
    buildInputs = extraArgs.buildInputs or [];
    nativeBuildInputs = extraArgs.nativeBuildInputs or [];
  };

  # The final derivation takes every caller attribute.
  commonArgs = sharedArgs // extraArgs;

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

  finalArgs =
    commonArgs
    // {
      postFixup = (commonArgs.postFixup or "") + darwinPostFixup;
    };

  # Dependencies only. crane derives a dummy source from Cargo.lock and the
  # Cargo.toml files, so editing crate sources does not dirty this derivation.
  #
  # Only `sharedArgs` and the caller's `depsExtraArgs` reach it. The rest of
  # `extraArgs` would key the deps derivation on caller-volatile values: an `env`
  # that changes every commit, the build and install hooks, and `doCheck`, which
  # consumers set to false and which would then skip crane's check phase and
  # leave the dev-dependencies out of the artifacts. Crane's default build
  # (`cargo check --all-targets`, then `cargo build`) and check (`cargo test
  # --no-run`) commands apply.
  depsArgs = sharedArgs // depsExtraArgs;
in
  if workspaceMember != null
  then
    # Member builds keep the pre-crane engine. `buildRustPackage` accepts a
    # derivation as `src` and honours the nixpkgs cargo flags consumers pass
    # through `extraArgs` (e.g. `buildFeatures`); crane does neither.
    (pkgs.makeRustPlatform {
      cargo = toolchain;
      rustc = toolchain;
    }).buildRustPackage ({
        inherit pname version src cargoLock cargoBuildFlags;
        buildInputs = extraArgs.buildInputs or [];
        nativeBuildInputs = extraArgs.nativeBuildInputs or [];

        postFixup = darwinPostFixup;
      }
      // extraArgs)
  else let
    # The whole-workspace split returns both derivations so the caller can
    # export the deps drv: a binary cache can push it on its own.
    deps = craneLib.buildDepsOnly depsArgs;

    # Check derivations reuse the deps artifacts, so they recompile only the
    # workspace crates. Their own inputs (`nativeCheckInputs`, `env`) stay here
    # and never reach `depsArgs`, or the deps cache would break.
    checkBaseArgs = sharedArgs // {cargoArtifacts = deps;};

    # `overrideToolchain` splices `clippy`/`rustfmt` from the shared toolchain,
    # which carries neither component unless a caller asks for them. The tools
    # from the same fenix release go here instead, so the versions match rustc
    # and the shared toolchain, and therefore the deps drv, stays untouched.
    mkCheckArgs = base: extraArgs: tools:
      base
      // extraArgs
      // {
        nativeBuildInputs =
          (base.nativeBuildInputs or [])
          ++ (extraArgs.nativeBuildInputs or [])
          ++ tools;
      };

    checkDrvs =
      if checks == null
      then {}
      else
        pkgs.lib.optionalAttrs (checks ? nextest) {
          nextest = craneLib.cargoNextest (mkCheckArgs checkBaseArgs checks.nextest []);
        }
        // pkgs.lib.optionalAttrs (checks ? clippy) {
          clippy = craneLib.cargoClippy (
            mkCheckArgs checkBaseArgs checks.clippy (
              pkgs.lib.optional (checkTools ? clippy) checkTools.clippy
            )
          );
        }
        // pkgs.lib.optionalAttrs (checks ? fmt) {
          # `cargoFmt` sets `cargoArtifacts = null`: it reads sources only.
          fmt = craneLib.cargoFmt (
            mkCheckArgs sharedArgs checks.fmt (
              pkgs.lib.optional (checkTools ? rustfmt) checkTools.rustfmt
            )
          );
        };
  in {
    final = craneLib.buildPackage (finalArgs
      // {
        cargoArtifacts = deps;
      });
    inherit deps;
    checks = checkDrvs;
  }
