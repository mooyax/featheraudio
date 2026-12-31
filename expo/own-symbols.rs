//! Gives a static library for iOS its own names for the global symbols of Rust's standard
//! library.
//!
//! An iOS app links everything into one binary, and every Rust static library brings these: two
//! of them (this engine and another Rust module) would stop the link with "duplicate symbol".
//! The new names have the same length, so they are written over the old ones wherever they stand
//! (symbol tables and the archive's index).
//!
//!     rustc --edition 2021 own-symbols.rs && ./own-symbols libfeatheraudio_core.a
use std::{env, fs, process};

/// (old, new); the first must be there, the second only with FA_SMALL (expo/build-mobile.sh)
const NAMES: [(&[u8], &[u8]); 2] = [
    (b"\0_rust_eh_personality\0", b"\0_feat_eh_personality\0"),
    (b"9panicking11EMPTY_PANIC\0", b"9panicking11FEATH_PANIC\0"),
];

fn main() {
    for path in env::args().skip(1) {
        let mut d = fs::read(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
        let mut total = 0;
        for (i, (old, new)) in NAMES.iter().enumerate() {
            assert_eq!(old.len(), new.len());
            let mut n = 0;
            for at in 0..d.len().saturating_sub(old.len() - 1) {
                if d[at..].starts_with(old) {
                    d[at..at + new.len()].copy_from_slice(new);
                    n += 1;
                }
            }
            // none is fine if it was done before
            if i == 0 && n == 0 && !d.windows(new.len()).any(|w| w == *new) {
                eprintln!("{path}: rust_eh_personality not found");
                process::exit(1);
            }
            total += n;
        }
        fs::write(&path, d).unwrap_or_else(|e| panic!("{path}: {e}"));
        println!("{path}: {total} names changed");
    }
}
