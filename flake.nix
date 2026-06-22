# SPDX-License-Identifier: MIT
#
# kani-nix — shared Kani 0.67.0 formal-verification flake.
#
# Exposes:
#   lib.mkKaniCheck { pkgs, src, package, kaniArgs ? "" }
#     -> a derivation that pre-seeds KANI_HOME from the pinned bundle + fenix
#        nightly, then runs `cargo kani -p <package> <kaniArgs>` offline.
#        Writes $out/kani-passed on success.
#
#   packages.<system>.kani-bundle    — patched kani 0.67.0 binaries (cbmc etc.)
#   packages.<system>.kani-toolchain — fenix nightly-2025-11-21 toolchain
#
# Consumers add this as a path input:
#   kani-nix.url = "path:/home/jonas/workspace/kani-nix";
# NOTE: replace with a git remote for CI or other machines.
#
# Then define:
#   checks.x86_64-linux.kani = kani-nix.lib.mkKaniCheck {
#     inherit pkgs;
#     src     = <trimmed source tree (pure crate only)>;
#     package = "my-core-crate";
#     # kaniArgs = "--output-format terse"; # optional
#   };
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
    kaniVersion    = "0.67.0";
    kaniDate       = "2025-11-21";   # nightly rustc 1.93.0-nightly
    kaniBundleHash = "sha256-O196/TtRYD7nINt7wbxP5GtaT1022q2ZOcS0xli1GsA=";

    # fenix nightly sha256 — resolved on first build (replace fakeSha256 below)
    fenixNightlySha256 = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

    # -----------------------------------------------------------------------
    # Per-system packages (only x86_64-linux is realistic for CBMC)
    # -----------------------------------------------------------------------
    supportedSystems = [ "x86_64-linux" ];

    forAllSystems = f: nixpkgs.lib.genAttrs supportedSystems f;

    pkgsFor = system: import nixpkgs { inherit system; };

    mkKaniBundleFor = system:
    let
      pkgs = pkgsFor system;
    in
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
      # Ignore missing deps that CBMC/kissat don't actually need at runtime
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
        # Delete dangling toolchain symlink — wired in mkKaniCheck
        rm -f $out/toolchain
      '';
      dontCheckForBrokenSymlinks = true;
    };

    mkKaniToolchainFor = system:
    let
      pkgs = pkgsFor system;
    in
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
      toolchainName = "nightly-${kaniDate}-x86_64-unknown-linux-gnu";
    in
    pkgs.stdenv.mkDerivation {
      pname   = "kani-check-${package}";
      version = kaniVersion;

      inherit src;

      nativeBuildInputs = [
        pkgs.rustup
        kaniToolchain
        pkgs.gcc        # CBMC needs a C/C++ compiler on PATH
        pkgs.cargo      # stable cargo for workspace resolution bootstrap
      ];
      buildInputs = [
        pkgs.openssl
        pkgs.stdenv.cc.cc.lib
      ];

      LD_LIBRARY_PATH = "${pkgs.lib.getLib pkgs.openssl}/lib:${pkgs.stdenv.cc.cc.lib}/lib";

      # cargo-kani binary: lives in kani-bundle/bin/cargo-kani
      # (the kani release bundle ships cargo-kani alongside cbmc etc.)
      # Put both bundle/bin and nightly/bin on PATH.
      PATH_EXTRA = "${kani-bundle}/bin:${kaniToolchain}/bin";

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

        # Wire the toolchain symlink so kani-driver finds kani-compiler
        export RUSTUP_HOME=$TMPDIR/rustup
        export CARGO_HOME=$TMPDIR/cargo-home
        mkdir -p $RUSTUP_HOME/toolchains $CARGO_HOME

        rustup toolchain link "${toolchainName}" ${kaniToolchain}
        rustup default "${toolchainName}"

        ln -sfn ${kaniToolchain} $KANI_HOME/kani-${kaniVersion}/toolchain

        # Bundle binaries (cbmc, goto-*, kani-driver, cargo-kani, kissat) on PATH
        export PATH=${kani-bundle}/bin:${kaniToolchain}/bin:$PATH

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
    # packages — expose bundle and toolchain for debugging / nix build
    # -----------------------------------------------------------------------
    packages = forAllSystems (system: {
      kani-bundle    = mkKaniBundleFor system;
      kani-toolchain = mkKaniToolchainFor system;
      default        = mkKaniBundleFor system;
    });
  };
}
