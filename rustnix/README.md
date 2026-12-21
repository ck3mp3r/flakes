# rustnix

Reusable Nix library functions for multi-architecture Rust builds with fenix toolchain management, artifact archiving/hashing, and platform/architecture helpers.

## Provided Utilities

### Rust Build Functions

- **`buildTargetOutputs`**: Rust build helper for one system. Builds the package with the crane split, and returns `{ packages; checks; pkgs; }`: the package set, the optional check derivations, and the pkgs instance the derivations were built with.
- **`mkPkgs`**: Import nixpkgs with standard configuration (allowUnfree, optional crossSystem support).
- **`mkToolchain`**: Create a Rust toolchain with fenix, supporting additional targets and extra components (rustfmt, clippy, rust-analyzer, llvm-tools, rust-src, rustc-dev).
- **`mkRustPlatform`**: Convenience function combining `mkPkgs` and `mkToolchain` to create a configured Rust platform.
- **`overlays.fenix`**: Fenix overlay for consumers who need direct access to fenix packages.
- **mkCrossPkgs**: Configure cross-compilation pkgs and toolchain for a specific target. Returns { callPackage, pkgs, toolchain }.
- **mkPackageSet**: Assemble the package attribute set from components (`default`, `<pname>`, the deps keys, and the optional `bundle` and `install-from-release` keys).
### Helper Functions

- **`archiveAndHash`**: Archive a build output into a `.tgz` and generate both a Nix-style hash and a standard SHA256 hash, all with user-friendly names. Useful for distributing and verifying build artifacts.
- **`utils`**: Helper functions for system/platform mapping:
  - `systemMap`: Extracts architecture and platform from a Nix system string.
  - `getTarget`: Maps a Nix system string to a Rust target triple (defaults to musl variant).

## Usage

### Flake Inputs

Add this flake as an input to your own flake. **Note:** the only inputs you declare are `nixpkgs` and `rustnix`:

```nix
inputs = {
  nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
  rustnix.url = "github:ck3mp3r/flakes?dir=rustnix&ref=main";

  # Make rustnix follow your nixpkgs version
  rustnix.inputs.nixpkgs.follows = "nixpkgs";
};
```

### Importing the Library

Use the utilities from `lib` in your `flake.nix`:

```nix
# Individual imports
archiveAndHash = rustnix.lib.archiveAndHash;
utils = rustnix.lib.utils;
rustBuild = rustnix.lib.rust.buildTargetOutputs;
# Or access the entire rust lib
rust = rustnix.lib.rust;
```

## Core Functions

### `buildTargetOutputs`

Builds one Rust package for the `system` it is given, and returns the package set, the check derivations and the pkgs instance that built them.

**Parameters:**
```nix
{
  # Required
  src                  # Source directory
  system               # Build system (e.g., "x86_64-linux")
  nixpkgs              # nixpkgs flake input
  cargoToml            # Parsed Cargo.toml (use builtins.fromTOML)
  cargoLock            # Cargo.lock reference { lockFile = ./Cargo.lock; }

  # Optional
  overlays             # List of nixpkgs overlays (default: [])
  pname                # Package name, both build paths (default: null, falls back to workspaceMember, then cargoToml.package.name, then cargoToml.workspace.package.name)
  version              # Package version (default: null, falls back to cargoToml.package.version, then cargoToml.workspace.package.version)
  workspaceMember      # Build one member with `-p <name>` instead of the workspace (default: null)
  args                 # The crane argument set every derivation receives (default: {})
  finalArgs            # Overlay for the final derivation only: volatile env, hooks, doCheck (default: {})
  overrideVendorCargoPackage # crane's override for one vendored lock package (default: identity)
  overrideVendorGitCheckout  # crane's override for one vendored git checkout (default: identity)
  checks               # Check derivations to build: { nextest; clippy; fmt; } (default: {})
  bundle               # Also produce the .tgz archive under `bundle` (default: false)
  installData          # Pre-built release archives by system, adds `install-from-release` (default: null)
}
```

`buildTargetOutputs` accepts exactly the 16 parameters listed above. The
argument pattern has no catch-all, so any other attribute fails evaluation
instead of being silently ignored. Native inputs go in `args.nativeBuildInputs`,
and `bundle = true` produces the archive in the same call.

**Returns:** always the same three keys:

```nix
{
  packages = { default; "<pname>"; deps; "<pname>-deps"; ... };  # derivations only
  checks = { nextest; clippy; fmt; };                           # {} when none asked
  pkgs;                                                         # the instance the derivations were built with
}
```

`packages` holds `default` and `"<pname>"` (the same built-from-source
derivation), plus `deps` and `"<pname>-deps"` for a whole-workspace build, plus
`bundle` when `bundle = true`, plus `install-from-release` when `installData` is
set. A member build has no deps keys: `default` and `"<pname>"` only, plus
`bundle`/`install-from-release` when asked.

**Build split:** a whole-workspace build runs as two crane derivations.
`buildDepsOnly` builds the dependency graph from `Cargo.lock` and the `Cargo.toml`
files alone, so crate source edits keep that derivation cached. The final
derivation compiles the workspace crates and consumes the dependency artifacts
through `cargoArtifacts`. A member build (`workspaceMember = "name"`) does not
split: it keeps the single `buildRustPackage` derivation.

The split is internal: `packages.default` is the final derivation in both
paths.

The returned `packages` set also carries the deps derivation, under `deps` and
under `<pname>-deps`. Both keys point at the same derivation that
`packages.default.cargoArtifacts` references, so CI can build and push it before
the final build:

```nix
build.packages.deps                  # crane's buildDepsOnly output
build.packages."my-workspace-deps"   # the same derivation
```

A member build is a single derivation and exports no deps attribute.

`buildTargetOutputs` passes one crane-shaped argument set to every derivation and
one overlay to the final derivation:

- `args` — forwarded verbatim to `craneLib.buildDepsOnly`, to
  `craneLib.buildPackage` and to the `cargoNextest`/`cargoClippy`/`cargoFmt`
  calls, the way crane's own quick-start forwards one argument set. Everything that
  decides how dependencies compile goes here: `env`, `buildInputs`,
  `nativeBuildInputs`, `cargoExtraArgs`, `cargoBuildExtraArgs`. A change here keys
  the deps derivation.
- `finalArgs` — an overlay the library merges into the final `buildPackage` call
  only: volatile env, the build and install hooks, `doCheck`. A change here leaves
  the deps derivation keyed exactly as it was.

The library adds `pname`, `version`, `src`, the lock file, `outputHashes` and
`strictDeps = true` to `args` itself, so the package set keys, the bundle name and
both derivations agree.

`env` is the one attribute the overlay adds to: `args.env` and `finalArgs.env` are
unioned key by key, and the overlay wins on a duplicate key. No other attribute
merges, and nothing merges below `env`. Callers still keep one whole `env` per
set: shared keys in `args.env`, volatile keys in `finalArgs.env`.

Crane forces `CRANE_BUILD_DEPS_ONLY = 1` into the deps env after the caller env,
so an `args.env` key of that name is a caller error.

The overlay keeps caller-volatile values out of the deps hash. `env` is the
common case: a CI commit SHA or a timestamp belongs in `finalArgs.env`. Were it in
`args.env`, it would change the deps derivation on every commit and the binary
cache would never hit. The build and install hooks stay in the overlay for the
same reason, and so does `doCheck`. Crane skips its check phase when `doCheck` is
false, and that phase runs `cargo test --no-run`, which is what compiles the
dev-dependencies into the cached artifacts. Because the overlay never reaches the
deps derivation, crane's default build and check commands apply there: `cargo
check --all-targets`, then `cargo build`, then `cargo test --no-run`.

A volatile value in `finalArgs.env` leaves the dependency artifacts cached. A
workspace crate whose build script declares `rerun-if-env-changed=X` reruns that
build script in the final build when `X` differs from the deps build, and that
recompiles the workspace crate only, never the dependency split.

A variable that changes how dependencies compile (for example `PKG_CONFIG_PATH`
or a `*-sys` crate's system-library switch) goes in `args.env`: both derivations
then see it. Cargo fingerprints the env vars a build script declares with
`cargo:rerun-if-env-changed`; the deps derivation stores those fingerprints in
the artifacts and the final derivation reads them, so an env that differs between
the two makes the final build rerun the dependency build scripts and recompile the
crates they steer. `RUSTFLAGS` is fingerprinted the same way, so it belongs in
`args.env` too. A variable that only the workspace's own crates read (a git SHA, a
timestamp) belongs in `finalArgs.env`:

```nix
buildTargetOutputs {
  # ...
  args = {
    env = {
      PKG_CONFIG_PATH = "${pkgs.openssl.dev}/lib/pkgconfig";
    };
  };
  finalArgs = {
    doCheck = false;
    env.AGENT_GIT_SHA = self.rev or "dirty";
  };
}
```

Two crane facts to keep in mind:

- `buildFeatures` and `cargoBuildFlags` do nothing under crane: nixpkgs runs them
  through `cargoBuildFeaturesHook`, which is not in crane's hook list. Put
  features and flags in `cargoExtraArgs` / `cargoBuildExtraArgs` instead. The
  member build (`workspaceMember`) still runs `buildRustPackage`, which honours
  them.
- `RUSTFLAGS` is fingerprinted by cargo, so an overlay-only value recompiles the
  dependency graph in the final build. Keep it in `args.env`.

`finalArgs` reaches a member build too: a member build is a single
`buildRustPackage` derivation, so both sets apply to it.

There is no deps-only argument channel. No caller needs one, and a further bucket
recreates the vocabulary drift this API avoids. If the deps build ever needs
library-level plumbing (for example a `RUSTC_WRAPPER` remap that makes the cargo
`.d` dep-info files deterministic), it belongs inside the `buildDepsOnly` call in
the library, not in a caller argument.

**Checks:** pass `checks` to build the crane check derivations next to the
final one. The default, `{}`, produces none. The value is an attrset with
optional keys `nextest`, `clippy` and `fmt`; every check derivation receives
`args` — including `args.env` — and the matching entry is merged on top of it:

```nix
buildTargetOutputs {
  # ...
  checks = {
    nextest = {
      nativeCheckInputs = [pkgs.nushell]; # tools the test suite spawns
      env.TEST_DATA = "/build/data"; # check-only environment
      partitions = 4; # cargo-nextest partitioning
      partitionType = "hash";
    };
    clippy = {}; # cargoClippyExtraArgs, env, nativeCheckInputs, ...
    fmt = {}; # rustFmtExtraArgs, env, nativeCheckInputs, ...
  };
}
```

`nextest` and `clippy` take the deps derivation through `cargoArtifacts`, so
they reuse its artifacts. `fmt` does not: it reads sources only. Inputs the
checks need (`nativeCheckInputs`, `env`) stay out of the deps derivation, so
enabling a check does not change its hash. A check entry's own `env` is unioned
with `args.env`, the entry winning a duplicate key, so a test-time variable never
drops a compile-affecting one and never makes the check rebuild the dependency
graph. `clippy` and `rustfmt` are components of the shared toolchain, so crane
takes both from it, and the clippy driver resolves the sysroot that carries the
host and the target stdlibs.

`checks` sits beside `packages` in the single return, so a flake-parts consumer
binds both without tripping the `package` type check on `perSystem`. One call also
covers the archive (`bundle = true`) and the release installer
(`installData`), so there is no second call to keep in sync:

```nix
let
  build = inputs.rustnix.lib.rust.buildTargetOutputs {
    inherit src system nixpkgs cargoToml cargoLock;
    overlays = [];
    args.nativeBuildInputs = [pkgs.pkg-config];
    finalArgs.doCheck = false;
    checks.nextest = {nativeCheckInputs = [pkgs.nushell];};
    bundle = true; # packages.bundle: the .tgz plus both hashes
    installData = {
      ${system} = {
        url = "https://example.invalid/my-workspace.tgz";
        hash = "sha256-...";
      };
    };
  };
in {
  packages = build.packages; # default, <pname>, deps, <pname>-deps, bundle, install-from-release
  checks = build.checks; # flake-parts: lands in checks.<system>, so nix flake check runs it
}
```

A classic (non-flake-parts) consumer writes `packages.${system} = build.packages;`
and `checks.${system} = build.checks;` instead.

`default` always holds the built-from-source derivation. The release installer,
also built from source but from a published archive, is the separate
`install-from-release` key. A member build produces no checks and no deps keys:
`checks` is `{}`, and `packages` holds `default` and `<pname>`, plus
`bundle`/`install-from-release` when asked.

### Per-crate flags for `-sys` crates

`*-sys` crates decide system vs bundled inside their build scripts. Those
build scripts run while the deps derivation compiles the dependencies, and the
final derivation reads the fingerprints the deps build stored. A flag that
reaches only one derivation makes those fingerprints differ, so the final build
reruns the dependency build scripts and recompiles the crates they steer. Put
the flags in `args.env`: every derivation sees one identical value, and the flags
key the deps derivation by design. `finalArgs.env` is for values the workspace's
own crates read (for example a git SHA), and never for a value that changes how
a dependency compiles.

```nix
buildTargetOutputs {
  # ...
  args = {
    # Compile-affecting values. Every derivation sees this block identically.
    env = {
      PKG_CONFIG_PATH = "${pkgs.libgit2.dev}/lib/pkgconfig:${pkgs.aws-lc.dev}/lib/pkgconfig";
      AWS_LC_SYS_USE_SYSTEM = "1";
      LIBSQLITE3_SYS_USE_PKG_CONFIG = "0";
    };
    buildInputs = [ pkgs.aws-lc ];
  };

  # Final-only: volatile values and values only the workspace's own crates read.
  finalArgs = {
    doCheck = false;
    env.AGENT_GIT_SHA = self.rev or "dirty";
  };
}
```

Source-level per-crate fixes (patching one dependency crate) use crane's
`overrideVendorCargoPackage` / `overrideVendorGitCheckout` parameters of
`buildTargetOutputs`, with crane's own names, defaults and signatures: a
function `p: drv: drv'` where `p` is the lock package (`{ name; version; source;
checksum; }`) and `drv` the downloaded crate. A typical override adds a
`prePatch` or returns a small patched derivation for one crate and leaves the
rest alone.

The library calls `vendorCargoDeps` once and injects the result as
`args.cargoVendorDir`, so the deps derivation, the final derivation and the check
derivations all read the same vendored tree and the override runs once. The
whole `args` set goes into that call, the same set crane's own internal call
gets, so crane's other vendoring inputs (`registries`, `cargoLockContents`,
`cargoLockParsed`) still reach it. Never set `registries` in `args`, though:
crane's own derivations cannot evaluate it (`mkCargoDerivation` does not strip
it, and an attrset does not coerce to a derivation attribute), so you get a bare
`cannot coerce a set to a string`. A private mirror needs a vendor dir built
with `craneLib.vendorCargoDeps` and handed in as `args.cargoVendorDir`, where
`registries` is accepted.

A caller `args.cargoVendorDir` wins over the injected vendor derivation; the
library's vendor derivation is then not built at all. The two overrides apply to
the crane split only: a member build (`workspaceMember`) vendors through
`buildRustPackage`, which ignores them.

The two names never appear in the forwarded `args`: they are consumed by the
vendor derivation only.

### `mkPkgs`

Import nixpkgs with standard configuration. Sets allowUnfree by default and supports optional crossSystem for cross-compilation.

**Parameters:**
```nix
{
  system      # Target system (e.g., "x86_64-linux")
  nixpkgs     # nixpkgs flake input
  overlays    # List of overlays to apply (default: [])
  config      # Custom nixpkgs config (default: {}, merged with {allowUnfree = true;})
  crossSystem # Optional cross-compilation system config (default: null)
}
```

**Example:**
```nix
pkgs = rustnix.lib.rust.mkPkgs {
  system = "x86_64-linux";
  nixpkgs = inputs.nixpkgs;
  overlays = [ myOverlay ];
};
```

### `mkToolchain`

Create a Rust toolchain from fenix with additional targets and components.

**Parameters:**
```nix
{
  system    # Build system (e.g., "x86_64-linux")
  targets   # Additional target triples to include (default: [])
  extras    # Extra fenix components: "rustfmt", "clippy", "rust-analyzer", "llvm-tools", "rust-src", "rustc-dev" (default: [])
  variant   # Linux variant: "musl" or "gnu" (default: "musl")
}
```

**Example:**
```nix
# Basic toolchain
toolchain = rustnix.lib.rust.mkToolchain {
  system = "x86_64-linux";
};

# Toolchain with cross-compilation and dev tools
toolchain = rustnix.lib.rust.mkToolchain {
  system = "x86_64-linux";
  targets = [ "aarch64-unknown-linux-musl" "x86_64-unknown-linux-gnu" ];
  extras = [ "rustfmt" "clippy" "rust-analyzer" ];
};
```

### `mkRustPlatform`

Convenience function combining `mkPkgs` and `mkToolchain` to create a configured Rust build platform.

**Parameters:**
```nix
{
  system      # Build system
  nixpkgs     # nixpkgs flake input
  overlays    # nixpkgs overlays (default: [])
  targets     # Additional Rust targets (default: [])
  extras      # Extra components (default: [])
  variant     # Linux variant (default: "musl")
  config      # nixpkgs config (default: {})
}
```

**Example:**
```nix
rustPlatform = rustnix.lib.rust.mkRustPlatform {
  system = "x86_64-linux";
  nixpkgs = inputs.nixpkgs;
  targets = [ "aarch64-unknown-linux-musl" ];
  extras = [ "clippy" ];
};

# Use it
myPackage = rustPlatform.buildRustPackage {
  pname = "my-package";
  version = "0.1.0";
  src = ./.;
  cargoLock.lockFile = ./Cargo.lock;
};
```

### `overlays.fenix`

Direct access to the fenix overlay for consumers who need it:

```nix
pkgs = import nixpkgs {
  system = "x86_64-linux";
  overlays = [ rustnix.lib.rust.overlays.fenix ];
};
```

### `mkCrossPkgs`

Configure cross-compilation nixpkgs and toolchain for a specific target.

**Parameters:**
```nix
{
  system              # Build system (e.g., "x86_64-linux")
  target              # Target system (e.g., "aarch64-linux")
  nixpkgs             # nixpkgs flake input
  overlays            # List of nixpkgs overlays
  additionalTargets   # Extra Rust targets (default: [])
  extras              # Extra fenix components, e.g. ["llvm-tools"] (default: [])
  linuxVariant        # "musl" or "gnu" (default: "musl")
}
```

**Returns:** `{ callPackage, pkgs, toolchain }`

### `mkPackageSet`

Assemble the package attribute set from components.

**Parameters:**
```nix
{
  binaryPackage    # The built-from-source derivation (`default` and `<pname>`)
  pname            # Package name, used for the `<pname>` and `<pname>-deps` keys
  depsPackage      # The deps derivation to export, or null (default: null)
  bundlePackage    # The archive bundle, or null (default: null)
  installPackage   # The release installer, or null (default: null)
}
```

**Returns:** `{ default; "<pname>"; }` plus `deps`/`"<pname>-deps"` when
`depsPackage` is set, `bundle` when `bundlePackage` is set, and
`install-from-release` when `installPackage` is set.

## Complete Examples

### Multi-Architecture Build with flake-parts

```nix
{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    rustnix.url = "github:ck3mp3r/flakes?dir=rustnix";
    rustnix.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = inputs @ { flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = ["x86_64-linux" "aarch64-linux" "aarch64-darwin"];

      perSystem = { system, ... }: let
        build = inputs.rustnix.lib.rust.buildTargetOutputs {
          inherit system;
          nixpkgs = inputs.nixpkgs;
          cargoToml = builtins.fromTOML (builtins.readFile ./Cargo.toml);
          cargoLock = { lockFile = ./Cargo.lock; };
          src = ./.;
        };
      in {
        packages = build.packages;
        checks = build.checks;
      };
    };
}
```

This creates:
```
packages.x86_64-linux.default      # x86_64 Linux package
packages.aarch64-linux.default     # ARM64 Linux package
packages.aarch64-darwin.default    # ARM64 macOS package
```

### With the Archive Bundle

```nix
build = inputs.rustnix.lib.rust.buildTargetOutputs {
  inherit src system nixpkgs cargoToml cargoLock;
  pname = "my-tool";
  bundle = true; # packages.bundle holds the .tgz plus both hashes
};
# build.packages = { default; my-tool; deps; my-tool-deps; bundle; }
```

### Custom Rust Toolchain for Development

```nix
{
  perSystem = { system, ... }: {
    devShells.default = let
      pkgs = inputs.rustnix.lib.rust.mkPkgs {
        inherit system;
        nixpkgs = inputs.nixpkgs;
      };
      toolchain = inputs.rustnix.lib.rust.mkToolchain {
        inherit system;
        targets = [ "wasm32-unknown-unknown" ];
        extras = [ "rustfmt" "clippy" "rust-analyzer" ];
      };
    in pkgs.mkShellNoCC {
      packages = [ toolchain ];
    };
  };
}
```

### Coverage with cargo-llvm-cov

`mkToolchain` accepts `llvm-tools` as an extra component. The resulting toolchain ships
`llvm-cov` and `llvm-profdata` under `lib/rustlib/<host>/bin`, which is where
`cargo llvm-cov` looks for them relative to `rustc --print sysroot`.

```nix
{
  perSystem = {pkgs, system, ...}: let
    rustLib = inputs.rustnix.lib.rust;
    toolchain = rustLib.mkToolchain {
      inherit system;
      extras = ["llvm-tools"];
    };
    cargoLlvmCov = pkgs.cargo-llvm-cov.overrideAttrs (_: {doCheck = false;});
  in {
    devShells.coverage = pkgs.mkShellNoCC {
      packages = [toolchain cargoLlvmCov];
    };
  };
}
```

Run it from the shell:

```bash
nix develop .#coverage -c cargo llvm-cov --summary-only
```

`doCheck = false` is required because the cargo-llvm-cov test suite runs instrumented
binaries and fails inside the Nix build sandbox.

Notes:

- Coverage is a development-shell feature; `buildTargetOutputs` does not run instrumented builds.
- On Linux the toolchain must contain the host `rust-std` (`gnu`) in addition to any cross
  target stdlibs. `mkToolchain` defaults to musl, so pass the host target in `targets` when
  running coverage on Linux.
- `llvm-tools` is a host component. It does not provide coverage for cross-compiled binaries.

### Using archiveAndHash Standalone

```nix
let
  pkgs = import nixpkgs { system = "x86_64-linux"; };
  myDrv = pkgs.stdenv.mkDerivation {
    name = "my-artifact";
    src = ./.;
    buildPhase = ":";
    installPhase = ''
      mkdir -p $out/bin
      echo "#!/bin/sh" > $out/bin/hello
      echo "echo 'Hello, world!'" >> $out/bin/hello
      chmod +x $out/bin/hello
    '';
  };
  archive = inputs.rustnix.lib.archiveAndHash {
    pkgs = pkgs;
    drv = myDrv;
    name = "my-artifact";
  };
in archive
```

### Using Platform Helpers

```nix
let
  utils = inputs.rustnix.lib.utils;
  systemInfo = utils.systemMap "x86_64-linux";
  targetTriple = utils.getTarget { system = "x86_64-linux"; variant = "musl"; };
in
  # systemInfo = { arch = "x86_64"; platform = "linux"; }
  # targetTriple = "x86_64-unknown-linux-musl"
```

## Cross-Compilation

Each call builds for the `system` it is given. Call `buildTargetOutputs` once per
system in your `perSystem` block; your `perSystem` decides which systems exist.

For a Linux system the build uses the static musl cross instance, and the return
hands it back:

- `result.pkgs` is the instance the derivations were built with. On Linux it is
the static musl set (`result.pkgs.stdenv.hostPlatform.isStatic`), not the pkgs
instance of your flake.

**Example:** `perSystem` for `aarch64-linux`, built from an `x86_64-linux` host,
returns packages whose `pkgs` is the `aarch64-unknown-linux-musl` static set.

## Development

This flake includes a development shell with Rust stable toolchain from fenix:

```bash
nix develop
```

The dev shell includes:
- Rust stable toolchain (cargo, rustc, rust-std)
- Alejandra Nix formatter

## Notes

- **Pure evaluation**: the library evaluates in pure mode
- **fenix input**: fenix is a rustnix-internal input; consumers declare only `nixpkgs` and `rustnix`
- **Static linking by default**: Linux targets use musl for static binaries
- **Per-system results**: `buildTargetOutputs` returns one result for the `system` it is given, shaped `{ packages; checks; pkgs; }`
- **packages.toolchain**: Pre-built stable Rust toolchain available as a flake package output (`inputs.rustnix.packages.${system}.toolchain`)
- **packages.cargo-llvm-cov**: cargo-llvm-cov built without the upstream test suite; also provided by `devShells.coverage`

See the source in `lib/` for more information on available helpers and detailed options.
