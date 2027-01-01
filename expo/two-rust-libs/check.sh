#!/bin/sh
# macOS: links two Rust static libraries, C++ and Objective-C into one binary the way an iOS app
# does, and runs it. ../own-symbols.rs has to make that possible.
set -e
here=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
cd "$out"
# (one object each, with the standard library in it, like the real ones)
for n in one two; do
  sed "s/NAME/$n/" "$here/lib.rs" > "$n.rs"
  rustc --edition 2021 -O -C panic=unwind -C lto=fat -C codegen-units=1 --crate-type staticlib --target aarch64-apple-darwin -o "lib$n.a" "$n.rs"
done
rustc --edition 2021 -O -o own-symbols "$here/../own-symbols.rs"
xcrun clang++ -c -O2 "$here/cxx.cpp" -o cxx.o
xcrun clang -c -O2 -fobjc-arc "$here/main.m" -o main.o
link() { xcrun clang++ main.o cxx.o "$@" -framework Foundation -liconv; }
personalities() { nm -m a.out | grep -i personality || true; }

echo "== as they are: must not link"
if link libone.a libtwo.a 2> err.txt; then echo "linked: this check proves nothing"; exit 1; fi
grep -E "duplicate|personality" err.txt | head -3

echo "== a name of its own for the personality routine: must not link either"
# (same length, everywhere in the file: what own-symbols.rs did before)
LC_ALL=C sed 's/_rust_eh_personality/_feat_eh_personality/g; s/EMPTY_PANIC/FEATH_PANIC/g' libtwo.a > libnamed.a
if link libone.a libnamed.a 2> err.txt; then echo "linked: this check proves nothing"; exit 1; fi
grep "Too many personality routines" err.txt || { cat err.txt; exit 1; }

echo "== weak"
./own-symbols libtwo.a
for libs in "libone.a libtwo.a" "libtwo.a libone.a"; do
  echo "-- $libs"
  link $libs
  ./a.out
  personalities
done
echo "== PASS"
