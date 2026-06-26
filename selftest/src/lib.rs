//! Minimal crate whose sole purpose is to prove kani-nix's mkKaniCheck
//! actually drives `cargo kani` to a successful verification end-to-end.

/// Saturating add is commutative — a trivially true property Kani can prove
/// exhaustively over all u8 inputs.
pub fn sat_add(a: u8, b: u8) -> u8 {
    a.saturating_add(b)
}

#[cfg(kani)]
mod proofs {
    use super::*;

    #[kani::proof]
    fn sat_add_commutes() {
        let a: u8 = kani::any();
        let b: u8 = kani::any();
        assert_eq!(sat_add(a, b), sat_add(b, a));
    }
}
