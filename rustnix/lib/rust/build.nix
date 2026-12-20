{
  cargoLock,
  checks ? null,
  commonArgs ? {},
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

  # `//` is shallow, so a plain merge of two buckets that both carry `env` would
  # drop the sibling keys of one of them. Merge `env` one level deep instead.
  mergeArgs = a: b:
    a // b // {env = (a.env or {}) // (b.env or {});};

  # Attributes that change how the dependency graph compiles. Both crane
  # derivations must see the same values, or the deps cache misses when they
  # change. `commonArgs` carries the caller values both derivations need to see
  # identically (compile-affecting `env`: pkg-config paths, `-sys` flags).
  sharedArgs =
    {
      inherit pname version src;
      cargoLock = cargoLockConfig.lockFile;
      outputHashes = cargoLockConfig.outputHashes or {};
      # `buildRustPackage` sets strictDeps; crane leaves it at the stdenv
      # default. Keep the hook ordering and PATH the current builds rely on.
      strictDeps = true;
      buildInputs = extraArgs.buildInputs or [];
      nativeBuildInputs = extraArgs.nativeBuildInputs or [];
    }
    // commonArgs;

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

  # The final derivation takes `commonArgs` (through `sharedArgs`) and then every
  # caller `extraArgs` attribute. `extraArgs` is applied last, so on an attribute
  # set in both buckets `extraArgs` wins, including on a duplicate `env` key.
  finalBase = mergeArgs sharedArgs extraArgs;

  finalArgs =
    finalBase
    // {
      postFixup = (finalBase.postFixup or "") + darwinPostFixup;
    };

  # Dependencies only. crane derives a dummy source from Cargo.lock and the
  # Cargo.toml files, so editing crate sources does not dirty this derivation.
  #
  # Only `sharedArgs` (including `commonArgs`) and the caller's `depsExtraArgs`
  # reach it. The rest of `extraArgs` would key the deps derivation on
  # caller-volatile values: an `env` that changes every commit, the build and
  # install hooks, and `doCheck`, which consumers set to false and which would
  # then skip crane's check phase and leave the dev-dependencies out of the
  # artifacts. Crane's default build (`cargo check --all-targets`, then `cargo
  # build`) and check (`cargo test --no-run`) commands apply.
  #
  # crane itself forces `CRANE_BUILD_DEPS_ONLY = 1` into the deps env after the
  # caller env, so a `commonArgs.env` key of that name is a caller error.
  depsArgs = mergeArgs sharedArgs depsExtraArgs;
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
    # which carries both, so the checks need no extra tools.
    mkCheckArgs = base: extraArgs:
      mergeArgs base extraArgs
      // {
        nativeBuildInputs =
          (base.nativeBuildInputs or [])
          ++ (extraArgs.nativeBuildInputs or []);
      };

    checkDrvs =
      if checks == null
      then {}
      else
        pkgs.lib.optionalAttrs (checks ? nextest) {
          nextest = craneLib.cargoNextest (mkCheckArgs checkBaseArgs checks.nextest);
        }
        // pkgs.lib.optionalAttrs (checks ? clippy) {
          clippy = craneLib.cargoClippy (mkCheckArgs checkBaseArgs checks.clippy);
        }
        // pkgs.lib.optionalAttrs (checks ? fmt) {
          # `cargoFmt` sets `cargoArtifacts = null`: it reads sources only.
          fmt = craneLib.cargoFmt (mkCheckArgs sharedArgs checks.fmt);
        };
  in {
    final = craneLib.buildPackage (finalArgs
      // {
        cargoArtifacts = deps;
      });
    inherit deps;
    checks = checkDrvs;
  }
