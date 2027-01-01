//! Lets a static library for iOS live in one app with another Rust static library.
//!
//! An iOS app links everything into one binary, and every Rust static library brings the global
//! symbols of Rust's standard library: two of them (this engine and another Rust module) would
//! stop the link with "duplicate symbol".
//!
//! - `rust_eh_personality` becomes a weak definition: the linker then keeps one for the whole
//!   app (the other library's, or ours where it is the only one). It must not get a name of its
//!   own: a binary can hold only three different personality routines ("Too many personality
//!   routines for compact unwind to encode"), and C++, Objective-C and Rust already use them up.
//!   Any Rust version's routine will do, they read the same tables.
//! - The others get a name of their own, of the same length, so it is written over the old one
//!   wherever it stands (symbol tables and the archive's index).
//!
//!     rustc --edition 2021 own-symbols.rs && ./own-symbols libfeatheraudio_core.a
use std::{env, fs, process};

const PERSONALITY: &[u8] = b"_rust_eh_personality\0";
/// (old, new); only there with FA_SMALL (expo/build-mobile.sh)
const NAMES: [(&[u8], &[u8]); 1] = [(b"9panicking11EMPTY_PANIC\0", b"9panicking11FEATH_PANIC\0")];

fn u32_at(d: &[u8], at: usize) -> usize {
    u32::from_le_bytes(d[at..at + 4].try_into().unwrap()) as usize
}

/// Marks the definition of `name` in the 64-bit Mach-O object `d[base..]` as weak. True if it is there.
fn weaken(d: &mut [u8], base: usize, name: &[u8]) -> bool {
    const MH_MAGIC_64: usize = 0xfeed_facf;
    const LC_SYMTAB: usize = 2;
    const N_TYPE: u8 = 0x0e;
    const N_EXT: u8 = 0x01;
    const N_WEAK_DEF: u8 = 0x80; // low byte of n_desc
    if d.len() < base + 32 || u32_at(d, base) != MH_MAGIC_64 {
        return false;
    }
    let mut cmd = base + 32;
    for _ in 0..u32_at(d, base + 16) {
        if u32_at(d, cmd) == LC_SYMTAB {
            let (syms, count, strings) =
                (base + u32_at(d, cmd + 8), u32_at(d, cmd + 12), base + u32_at(d, cmd + 16));
            for s in (0..count).map(|i| syms + i * 16) {
                let kind = d[s + 4];
                let defined = kind & N_TYPE != 0 && kind & N_EXT != 0;
                if defined && d[strings + u32_at(d, s)..].starts_with(name) {
                    d[s + 6] |= N_WEAK_DEF;
                    return true;
                }
            }
        }
        cmd += u32_at(d, cmd + 4);
    }
    false
}

fn main() {
    for path in env::args().skip(1) {
        let mut d = fs::read(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
        assert!(d.starts_with(b"!<arch>\n"), "{path}: not a static library");
        let mut renamed = 0;
        for (old, new) in NAMES {
            assert_eq!(old.len(), new.len());
            for at in 0..d.len().saturating_sub(old.len() - 1) {
                if d[at..].starts_with(old) {
                    d[at..at + new.len()].copy_from_slice(new);
                    renamed += 1;
                }
            }
        }
        // the members: a 60-byte header (size in text at 48, a long name "#1/<length>" in front
        // of the contents), each at an even offset
        let (mut at, mut weak) = (8, 0);
        while at + 60 <= d.len() {
            let text = |r: std::ops::Range<usize>| String::from_utf8_lossy(&d[r]).trim().to_string();
            let size: usize = text(at + 48..at + 58).parse().expect("size of a member");
            let name = text(at..at + 16);
            let long = name.strip_prefix("#1/").map_or(0, |n| n.parse().expect("length of a name"));
            weak += weaken(&mut d, at + 60 + long, PERSONALITY) as usize;
            at += 60 + size + size % 2;
        }
        if weak != 1 {
            eprintln!("{path}: {weak} definitions of rust_eh_personality, expected 1");
            process::exit(1);
        }
        fs::write(&path, d).unwrap_or_else(|e| panic!("{path}: {e}"));
        println!("{path}: rust_eh_personality weak, {renamed} names changed");
    }
}
