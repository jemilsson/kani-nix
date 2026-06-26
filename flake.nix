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
#
# Consumers add this as a path input:
#   kani-nix.url = "path:/home/jonas/workspace/kani-nix";
# NOTE: replace with a git remote for CI or other machines.
#
# Consumer pattern (ON-DEMAND; heavy — not in default nix flake check):
#
#   kani-nix.url = "path:/home/jonas/workspace/kani-nix";
#
#   checks.x86_64-linux.kani = kani-nix.lib.mkKaniCheck {
#     inherit pkgs;
#     src = pkgs.runCommand "my-core-src" {} ''
#       mkdir -p $out/my-crate
#       cp -r ${self}/my-crate $out/
#       # minimal workspace Cargo.toml listing only this member:
#       cat > $out/Cargo.toml <<'EOF'
#       [workspace]
#       members = ["my-crate"]
#       resolver = "2"
#       EOF
#       cp ${self}/Cargo.lock $out/Cargo.lock
#     '';
#     package = "my-crate";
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

    # sha256 of kani-0.67.0-x86_64-unknown-linux-gnu.tar.gz (fetchurl FOD)
    kaniBundleHash = "sha256-O196/TtRYD7nINt7wbxP5GtaT1022q2ZOcS0xli1GsA=";

    # narHash of https://static.rust-lang.org/dist/2025-11-21/channel-rust-nightly.toml
    # Used by fenix to pin the nightly manifest (= pin rustc 1.93.0-nightly / 53732d5e0).
    fenixNightlySha256 = "sha256-P39FCgpfDT04989+ZTNEdM/k/AE869JKSB4qjatYTSs=";

    # -----------------------------------------------------------------------
    # Per-system (only x86_64-linux is realistic for CBMC)
    # -----------------------------------------------------------------------
    supportedSystems = [ "x86_64-linux" ];
    forAllSystems = f: nixpkgs.lib.genAttrs supportedSystems f;
    pkgsFor = system: import nixpkgs { inherit system; };

    # kani-bundle: kani 0.67.0 prebuilt release tarball unpacked + ELF-patched.
    # Contains: bin/{kani-driver,kani-compiler,cbmc,goto-*,kissat,kani-cov},
    #           lib/ (kani rlibs), library/ (kani_macros/std sources).
    # autoPatchelfHook patches ELF interpreters so binaries run on NixOS.
    # The dangling `toolchain` symlink is removed; we wire it in mkKaniCheck.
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
        pkgs.stdenv.cc.cc.lib  # libstdc++, libgcc_s for cbmc/goto-*
        pkgs.zlib
        pkgs.openssl
      ];
      # Ignore missing deps that cbmc/kissat don't actually need at runtime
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
        # Remove dangling toolchain symlink; wired in mkKaniCheck
        rm -f $out/toolchain
      '';
      dontCheckForBrokenSymlinks = true;
    };

    # Fenix nightly-2025-11-21 toolchain.
    # Provides: rustc, cargo, rust-src, rustc-dev (librustc_driver.so), llvm-tools-preview.
    # Must match the nightly kani-compiler was compiled against.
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

  in
  {
    # -----------------------------------------------------------------------
    # lib.mkKaniCheck — the public interface both consumers call
    # -----------------------------------------------------------------------
    #
    # Parameters:
    #   pkgs       — nixpkgs instance for the build system
    #   src        — source tree; MUST contain only the target crate and a
    #                minimal workspace Cargo.toml listing only that member,
    #                plus Cargo.lock. See comment at the top of this file.
    #   package    — cargo package name to verify (passed as `cargo kani -p`)
    #   kaniArgs   — additional cargo kani flags (default: --output-format terse)
    #
    # The derivation:
    #   1. Vendors all Cargo deps via cargoSetupHook (from src/Cargo.lock).
    #   2. Populates KANI_HOME/$kaniVersion from the patched bundle store path.
    #   3. Links the fenix nightly toolchain into KANI_HOME so kani-compiler
    #      can find librustc_driver.so via its $ORIGIN/../toolchain/lib RPATH.
    #   4. Exposes kani-driver as cargo-kani on PATH (thin wrapper not needed).
    #   5. Runs cargo kani -p <package> offline.
    lib.mkKaniCheck = { pkgs, src, package, kaniArgs ? "--output-format terse" }:
    let
      system        = pkgs.stdenv.hostPlatform.system;
      kani-bundle   = mkKaniBundleFor system;
      kaniToolchain = mkKaniToolchainFor system;
      # kani-driver reads this exact toolchain name from the bundle's
      # rust-toolchain-version file and resolves cargo/rustc through it, so it
      # must match. `rustup toolchain link` rejects this name (it parses as a
      # distributable spec), so we place the toolchain symlink under
      # RUSTUP_HOME/toolchains directly, bypassing that validation.
      toolchainName = "nightly-${kaniDate}-x86_64-unknown-linux-gnu";
    in
    pkgs.rustPlatform.buildRustPackage {
      pname   = "kani-check-${package}";
      version = kaniVersion;

      inherit src;

      # cargoLock: vendor deps from src/Cargo.lock (no network needed in sandbox)
      cargoLock.lockFile = "${src}/Cargo.lock";

      nativeBuildInputs = [
        pkgs.rustup
        kaniToolchain
        pkgs.gcc        # CBMC needs a C/C++ compiler on PATH
      ];
      buildInputs = [
        pkgs.openssl
        pkgs.stdenv.cc.cc.lib
      ];

      LD_LIBRARY_PATH = "${pkgs.lib.getLib pkgs.openssl}/lib:${pkgs.stdenv.cc.cc.lib}/lib";
      CARGO_NET_OFFLINE = "true";

      dontBuild  = true;
      doCheck    = true;

      checkPhase = ''
        runHook preCheck

        export HOME=$TMPDIR/home
        mkdir -p $HOME

        # Pre-populate KANI_HOME so kani-driver skips its network-based setup step
        export KANI_HOME=$TMPDIR/kani-home
        mkdir -p $KANI_HOME/kani-${kaniVersion}
        cp -rL ${kani-bundle}/. $KANI_HOME/kani-${kaniVersion}/
        chmod -R u+w $KANI_HOME

        # Wire the toolchain symlink so kani-compiler finds librustc_driver.so
        # via its RPATH $ORIGIN/../toolchain/lib
        export RUSTUP_HOME=$TMPDIR/rustup
        export CARGO_HOME=$TMPDIR/cargo-home
        mkdir -p $RUSTUP_HOME/toolchains $CARGO_HOME

        # Link the toolchain under the exact name kani-driver expects, without
        # `rustup toolchain link` (which rejects this name). Set it as the active
        # toolchain via RUSTUP_TOOLCHAIN so cargo/rustc resolve through it.
        ln -sfn ${kaniToolchain} "$RUSTUP_HOME/toolchains/${toolchainName}"
        export RUSTUP_TOOLCHAIN="${toolchainName}"

        ln -sfn ${kaniToolchain} $KANI_HOME/kani-${kaniVersion}/toolchain

        # Expose kani-driver as cargo-kani (cargo finds cargo-<subcmd> on PATH).
        # CRITICAL: point at the KANI_HOME copy, not the bundle store path.
        # kani-driver (Release mode) derives its cargo as
        # <kani_dir>/toolchain/bin/cargo from its own resolved binary location
        # (current_exe follows symlinks), so it must resolve inside KANI_HOME
        # where the `toolchain` symlink exists — the bundle's was removed.
        mkdir -p $TMPDIR/kani-wrap
        ln -s $KANI_HOME/kani-${kaniVersion}/bin/kani-driver $TMPDIR/kani-wrap/cargo-kani
        export PATH=$TMPDIR/kani-wrap:$KANI_HOME/kani-${kaniVersion}/bin:${kaniToolchain}/bin:$PATH

        # kani-compiler links librustc_driver-*.so via an $ORIGIN/../toolchain/lib
        # RUNPATH, but autoPatchelfHook rewrote that RUNPATH in the bundle. Put the
        # toolchain lib on LD_LIBRARY_PATH so the loader finds it at runtime.
        export LD_LIBRARY_PATH=${kaniToolchain}/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}

        cargo kani -p ${package} ${kaniArgs}

        runHook postCheck
      '';

      installPhase = ''
        mkdir -p $out
        echo "ok" > $out/kani-passed
      '';

      meta.description = "Kani ${kaniVersion} formal-verification check for ${package} (on-demand; heavy)";
    };

    # -----------------------------------------------------------------------
    # packages — expose bundle and toolchain for debugging
    # -----------------------------------------------------------------------
    packages = forAllSystems (system: {
      kani-bundle    = mkKaniBundleFor system;
      kani-toolchain = mkKaniToolchainFor system;
      default        = mkKaniBundleFor system;
    });

    # -----------------------------------------------------------------------
    # checks.selftest — proves mkKaniCheck drives cargo kani end-to-end
    # against the tiny ./selftest crate (a #[kani::proof] over all u8 inputs).
    # On-demand / heavy: `nix build .#checks.x86_64-linux.selftest`.
    # -----------------------------------------------------------------------
    checks = forAllSystems (system:
    let pkgs = pkgsFor system; in {
      selftest = self.lib.mkKaniCheck {
        inherit pkgs;
        src = pkgs.runCommand "kani-selftest-src" {} ''
          mkdir -p $out
          cp -r ${self}/selftest/. $out/
        '';
        package = "kani-selftest";
      };
    });
  };
}
