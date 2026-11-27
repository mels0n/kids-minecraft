#!/usr/bin/env bash
# mc-zip.pl produces archives that unzip reads back byte for byte.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"
t_sandbox

src=$SB/src
make_world "$src"
: >"$src/empty.bin"
mkdir -p "$src/db/deep/er"
head -c 5000000 /dev/urandom >"$src/db/big.ldb"
head -c 2000000 /dev/zero >"$src/db/zeros.ldb"
printf 'name with spaces' >"$src/db/a file.txt"
for i in $(seq 1 300); do printf '%s' "$i" >"$src/db/deep/er/f$i"; done
ln -s level.dat "$src/link"

assert_true "zip is written" perl "$MC_ZIP" "$SB/w.mcworld" "$src"
assert_true "unzip -t passes" unzip -tqq "$SB/w.mcworld"
mkdir "$SB/out"
assert_true "extracts" unzip -qq "$SB/w.mcworld" -d "$SB/out"
rm "$src/link"
assert_true "tree is identical (symlink skipped)" diff -r "$src" "$SB/out"
assert_true "has db/CURRENT" bash -c "unzip -Z1 '$SB/w.mcworld' | grep -qx db/CURRENT"
assert_false "bad usage fails" perl "$MC_ZIP"
assert_false "missing dir fails" perl "$MC_ZIP" "$SB/x.zip" "$SB/nope"
t_finish
