# SPDX-License-Identifier: MIT
#
# kani-nix — shared Kani 0.67.0 formal-verification flake.
#
# Exposes:
#   lib.mkKaniCheck { pkgs, src, package, kaniArgs ? "--output-format terse" }
#     -> a derivation that pre-seeds KANI_HOME from the pinned bundle + fenix
#        nightly, then runs `cargo kani -p <package> <kaniArgs>` offline.
#        Writes $out/kani-passed on success.
#
#   packages.<system>.kani-bundle    — patched kani 0.67.0 binaries (cbmc etc.)
#   packages.<system>.kani-toolchain — fenix nightly-2025-11-21 toolchain
#   packages.<system>.cargo-kani     — cargo-kani orchestrator binary
#
# Consumers add this as a path input:
#   kani-nix.url = "path:/home/jonas/workspace/kani-nix";
# NOTE: replace with a git remote for CI or other machines.
#
# Then define (ON-DEMAND; heavy — not in default nix flake check):
#   checks.x86_64-linux.kani = kani-nix.lib.mkKaniCheck {
#     inherit pkgs;
#     src     = <trimmed source tree (pure crate only)>;
#     package = "my-core-crate";
#   };
#   Invoke: nix build .#checks.x86_64-linux.kani --max-jobs 0
{
  description = "Shared Kani 0.67.0 formal-verification infrastructure";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, fenix }:
  let
    # -----------------------------------------------------------------------
    # Version pins — single upgrade point for both consumers
    # -----------------------------------------------------------------------
    kaniVersion = "0.67.0";
    kaniDate    = "2025-11-21";   # nightly rustc 1.93.0-nightly

    # sha256 of kani-0.67.0-x86_64-unknown-linux-gnu.tar.gz (FOD)
    kaniBundleHash = "sha256-O196/TtRYD7nINt7wbxP5GtaT1022q2ZOcS0xli1GsA=";

    # narHash of https://static.rust-lang.org/dist/2025-11-21/channel-rust-nightly.toml
    fenixNightlySha256 = "sha256-P39FCgpfDT04989+ZTNEdM/k/AE869JKSB4qjatYTSs=";

    # narHash of kani-0.67.0 GitHub tag tarball (--unpack)
    kaniRepoHash = "sha256-XsBqBCJpOKuedn0Q/m/tLkO+e9F/jx7lpqlqhxmzTX8=";

    # no cargoHash needed: we use cargoLock.lockFile pointing to the source

    # -----------------------------------------------------------------------
    # Per-system (only x86_64-linux is realistic for CBMC)
    # -----------------------------------------------------------------------
    supportedSystems = [ "x86_64-linux" ];
    forAllSystems = f: nixpkgs.lib.genAttrs supportedSystems f;
    pkgsFor = system: import nixpkgs { inherit system; };

    mkKaniBundleFor = system:
    let pkgs = pkgsFor system; in
    pkgs.stdenv.mkDerivation {
      pname   = "kani-bundle";
      version = kaniVersion;
      src = pkgs.fetchurl {
        url  = "https://github.com/model-checking/kani/releases/download/kani-${kaniVersion}/kani-${kaniVersion}-x86_64-unknown-linux-gnu.tar.gz";
        hash = kaniBundleHash;
      };
      nativeBuildInputs = [ pkgs.autoPatchelfHook ];
      buildInputs = [
        pkgs.stdenv.cc.cc.lib  # libstdc++, libgcc_s
        pkgs.zlib
        pkgs.openssl
      ];
      autoPatchelfIgnoreMissingDeps = [ "*" ];
      dontConfigure = true;
      dontBuild     = true;
      sourceRoot    = ".";
      installPhase  = ''
        mkdir -p $out
        cp -rL kani-${kaniVersion}/bin     $out/bin
        cp -rL kani-${kaniVersion}/lib     $out/lib     2>/dev/null || true
        cp -rL kani-${kaniVersion}/library $out/library
        cp -rL kani-${kaniVersion}/no_core $out/no_core 2>/dev/null || true
        cp -rL kani-${kaniVersion}/playback $out/playback 2>/dev/null || true
        for f in rustc-version rust-toolchain-version license-notes.txt scripts; do
          [ -e "kani-${kaniVersion}/$f" ] && cp -rL "kani-${kaniVersion}/$f" "$out/$f" || true
        done
        rm -f $out/toolchain
      '';
      dontCheckForBrokenSymlinks = true;
    };

    mkKaniToolchainFor = system:
    let pkgs = pkgsFor system; in
    (fenix.packages.${system}.toolchainOf {
      channel = "nightly";
      date    = kaniDate;
      sha256  = fenixNightlySha256;
    }).withComponents [
      "rustc"
      "cargo"
      "rust-src"
      "rustc-dev"
      "llvm-tools-preview"
    ];

    # cargo-kani: the thin orchestrator (kani-verifier crate at the kani repo root).
    # Builds only cargo-kani and kani binaries; does NOT build kani-compiler or CBMC.
    mkCargoKaniFor = system:
    let
      pkgs       = pkgsFor system;
      kaniSrc    = pkgs.fetchFromGitHub {
        owner = "model-checking";
        repo  = "kani";
        rev   = "kani-${kaniVersion}";
        hash  = kaniRepoHash;
      };
    in
    pkgs.rustPlatform.buildRustPackage {
      pname   = "cargo-kani";
      version = kaniVersion;
      src     = kaniSrc;
      # Build only the thin orchestrator (kani-verifier), not kani-compiler or CBMC.
      # cargoLock.lockFile avoids needing a cargoHash (points at the Cargo.lock in the FOD).
      cargoBuildFlags    = [ "-p" "kani-verifier" ];
      cargoLock = {
        lockFile             = "${kaniSrc}/Cargo.lock";
        allowBuiltinFetchGit = true;
      };
      doCheck            = false;
      meta.description   = "cargo-kani orchestrator for Kani ${kaniVersion}";
    };

  in
  {
    # -----------------------------------------------------------------------
    # lib.mkKaniCheck — the public interface both consumers call
    # -----------------------------------------------------------------------
    lib.mkKaniCheck = { pkgs, src, package, kaniArgs ? "--output-format terse" }:
    let
      system        = pkgs.stdenv.hostPlatform.system;
      kani-bundle   = mkKaniBundleFor system;
      kaniToolchain = mkKaniToolchainFor system;
      cargo-kani    = mkCargoKaniFor system;
      toolchainName = "nightly-${kaniDate}-x86_64-unknown-linux-gnu";
    in
    pkgs.stdenv.mkDerivation {
      pname   = "kani-check-${package}";
      version = kaniVersion;

      inherit src;

      nativeBuildInputs = [
        pkgs.rustup
        kaniToolchain
        cargo-kani
        pkgs.gcc        # CBMC needs a C/C++ compiler on PATH
      ];
      buildInputs = [
        pkgs.openssl
        pkgs.stdenv.cc.cc.lib
      ];

      LD_LIBRARY_PATH = "${pkgs.lib.getLib pkgs.openssl}/lib:${pkgs.stdenv.cc.cc.lib}/lib";
      CARGO_NET_OFFLINE = "true";

      dontConfigure = true;
      dontBuild     = true;

      checkPhase = ''
        runHook preCheck

        export HOME=$TMPDIR/home
        mkdir -p $HOME

        # Pre-populate KANI_HOME so cargo-kani skips its network-based setup
        export KANI_HOME=$TMPDIR/kani-home
        mkdir -p $KANI_HOME/kani-${kaniVersion}
        cp -rL ${kani-bundle}/. $KANI_HOME/kani-${kaniVersion}/
        chmod -R u+w $KANI_HOME

        # Wire the toolchain so kani-driver finds kani-compiler
        export RUSTUP_HOME=$TMPDIR/rustup
        export CARGO_HOME=$TMPDIR/cargo-home
        mkdir -p $RUSTUP_HOME/toolchains $CARGO_HOME

        rustup toolchain link "${toolchainName}" ${kaniToolchain}
        rustup default "${toolchainName}"

        ln -sfn ${kaniToolchain} $KANI_HOME/kani-${kaniVersion}/toolchain

        # Bundle binaries (cbmc, goto-*, kani-driver, kissat) + cargo-kani on PATH
        export PATH=${kani-bundle}/bin:${kaniToolchain}/bin:${cargo-kani}/bin:$PATH

        cargo kani -p ${package} ${kaniArgs}

        runHook postCheck
      '';
      doCheck = true;

      installPhase = ''
        mkdir -p $out
        echo "ok" > $out/kani-passed
      '';

      meta.description = "Kani ${kaniVersion} formal-verification check for ${package} (on-demand; heavy)";
    };

    # -----------------------------------------------------------------------
    # packages — expose bundle, toolchain, and cargo-kani for debugging
    # -----------------------------------------------------------------------
    packages = forAllSystems (system: {
      kani-bundle    = mkKaniBundleFor system;
      kani-toolchain = mkKaniToolchainFor system;
      cargo-kani     = mkCargoKaniFor system;
      default        = mkKaniBundleFor system;
    });
  };
}
