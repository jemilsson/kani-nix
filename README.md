# kani-nix

Nix flake packaging the [Kani](https://github.com/model-checking/kani) Rust model checker (0.67.0) for sandboxed, network-free use: the official release bundle plus a pinned rustc nightly, wired so `cargo kani` runs inside Nix builds.

## Outputs

- `packages.<system>.kani-bundle` — patched Kani binaries (cbmc etc.)
- `packages.<system>.kani-toolchain` — pinned fenix nightly toolchain
- `lib.mkKaniCheck` — helper producing a flake check that runs `cargo kani` on a crate
- `checks.<system>.selftest` — end-to-end proof that the toolchain works

## Usage

```nix
inputs.kani-nix.url = "github:jemilsson/kani-nix";

checks.x86_64-linux.kani = kani-nix.lib.mkKaniCheck {
  inherit pkgs;
  src = ./.;
};
```

Kani proofs are heavy (tens of minutes); keep them out of your default `nix flake check` and build the check attribute explicitly.

## License

MIT
