#!/bin/sh
# L18: `dklilo config --add-missing` appends entries for new kernels and
# changes nothing else. Needs no disk and no root: the kernels are fake files
# in a scratch directory and mountinfo is faked so paths read /boot/....
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
dk="$root/zig-out/bin/dklilo"
d=$(mktemp -d); trap 'chmod -R u+w "$d" 2>/dev/null; rm -rf "$d"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
cat > "$d/mountinfo" <<M
30 1 0:27 / / rw - ext4 /dev/vda1 rw
31 30 0:28 / $d rw - ext4 /dev/vda2 rw
M
mkdir "$d/boot"
b="$d/boot"; c="$b/dklilo.conf"
add() { "$dk" config --add-missing --boot "$b" --config "$c" --mountinfo "$d/mountinfo" "$@"; }
fresh() { rm -f "$b"/* ; for f in "$@"; do echo "$f" > "$b/$f"; done; }
sum() { cksum < "$c"; }

# 1. One entry for vmlinuz-A; vmlinuz-B appears.
fresh vmlinuz-A vmlinuz-B initramfs-B.img intel-ucode.img
cat > "$c" <<'C'
# hand edited
timeout = 50
default = second

image = /boot/vmlinuz-A
    label = second
    root = PARTUUID=aaaa-02
    initrd = /boot/intel-ucode.img
    append = "ro quiet"
    restricted

other = /dev/sda1
    label = Windows
C
cp "$c" "$d/orig"
add --yes > "$d/o" 2>&1 || { cat "$d/o"; fail "add"; }
cmp -n "$(wc -c < "$d/orig")" "$d/orig" "$c" || fail "existing bytes changed"
[ "$(grep -c '^image' "$c")" = 2 ] || { cat "$c"; fail "B not added once"; }
grep -q '^image = /boot/vmlinuz-B$' "$c" || { cat "$c"; fail "image line"; }
grep -q 'initrd = /boot/initramfs-B.img' "$c" || fail "initramfs of B"
grep -q 'initrd = /boot/intel-ucode.img' "$c" || fail "microcode kept"
tail -n 8 "$c" | grep -q restricted && fail "restricted copied"
grep -q '^default = second' "$c" || fail "default touched"
[ -f "$c.old" ] && cmp -s "$c.old" "$d/orig" || fail "backup"
echo "PASS: new kernel appended, existing bytes unchanged"

# 4. Second run: nothing changes, FILE.old not rewritten.
s1=$(sum); touch -d '2001-01-01' "$c.old"; m1=$(stat -c %Y "$c.old")
add --yes > "$d/o" 2>&1 || fail "second run status"
grep -q 'nothing to add' "$d/o" || fail "second run message"
[ "$s1" = "$(sum)" ] && [ "$m1" = "$(stat -c %Y "$c.old")" ] || fail "second run wrote"
echo "PASS: safe to run again"

# 2, 3. vmlinuz-A.old, hard link of a release-named copy; another link to A.
fresh vmlinuz-A vmlinuz-7.3.0
ln "$b/vmlinuz-A" "$b/vmlinuz-A.series"
ln "$b/vmlinuz-7.3.0" "$b/vmlinuz-A.old"
ln "$b/vmlinuz-7.3.0" "$b/vmlinuz-7.3.0.keep-stash"
cat > "$c" <<'C'
image = /boot/vmlinuz-A
    label = FenrirOS
    root = PARTUUID=aaaa-02
C
add --yes > "$d/o" 2>&1 || { cat "$d/o"; fail "previous"; }
[ "$(grep -c '^image' "$c")" = 2 ] || { cat "$c"; fail "expected one added entry"; }
grep -q '^image = /boot/vmlinuz-A.old$' "$c" || fail "no .old entry"
grep -q 'label = FenrirOS (previous kernel)' "$c" || fail "previous-kernel label"
tail -n 3 "$c" | grep -q '^    optional$' || fail "not optional"
grep -q '7.3.0\|series\|keep-stash' "$c" && fail "other names listed"
echo "PASS: previous kernel added once; links and .keep-stash not"

# 11. dklilo check finds every file of the result, in a real ext4 image.
if command -v mkfs.ext4 >/dev/null 2>&1; then
    mkdir -p "$d/img/boot"; rm -f "$d/img/boot"/*
    for f in vmlinuz-A vmlinuz-7.3.0; do python3 -I "$here/fake-bzimage.py" "$d/img/boot/$f"; done
    ln "$d/img/boot/vmlinuz-7.3.0" "$d/img/boot/vmlinuz-A.old"
    cp "$c" "$d/img/boot/dklilo.conf"
    truncate -s 16M "$d/c.img"; mkfs.ext4 -F -q -d "$d/img" "$d/c.img"
    "$dk" check --device "$d/c.img" > "$d/chk" 2>&1 || { cat "$d/chk"; fail "check"; }
    grep -q "all files found" "$d/chk" || { cat "$d/chk"; fail "check output"; }
    echo "PASS: the result passes dklilo check"
else
    echo "SKIP: no mkfs.ext4 (check of the result)"
fi

# 6. --dry-run: diff, nothing written, exit 3; nothing to add: exit 0.
fresh vmlinuz-A vmlinuz-B
printf 'image = /boot/vmlinuz-A\n    label = a\n    root = /dev/sda1\n' > "$c"
s1=$(sum); rc=0; add --dry-run > "$d/o" 2>&1 || rc=$?
[ "$rc" = 3 ] || fail "dry-run exit $rc"
grep -q '^+image = /boot/vmlinuz-B$' "$d/o" || { cat "$d/o"; fail "dry-run diff"; }
[ "$s1" = "$(sum)" ] && [ ! -e "$c.old" ] || fail "dry-run wrote"
rm "$b/vmlinuz-B"; rc=0; add --dry-run > "$d/o" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "dry-run with nothing: $rc"
echo "PASS: --dry-run"

# 5 (no trailing newline) and --no-backup.
echo B > "$b/vmlinuz-B"
printf 'image = /boot/vmlinuz-A\n    label = a\n    root = /dev/sda1' > "$c"
add --yes --no-backup > "$d/o" 2>&1 || fail "no-backup"
[ ! -e "$c.old" ] || fail "backup made"
grep -q '^    root = /dev/sda1$' "$c" || fail "newline not added"
echo "PASS: no final newline, --no-backup"

# 7. A file that does not parse.
printf 'image = /boot/vmlinuz-A\nbogus-key = 1\n' > "$c"
s1=$(sum); rc=0; add --yes > "$d/o" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -q 'line 2' "$d/o" && [ "$s1" = "$(sum)" ] || { cat "$d/o"; fail "unparsable file"; }
echo "PASS: a file that does not parse"

# 8. Only a Windows entry needs --root and --append.
printf 'other = /dev/sda2\n    label = Windows\n' > "$c"
rc=0; add --yes > "$d/o" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -q -- '--root' "$d/o" || { cat "$d/o"; fail "no template"; }
add --yes --root PARTUUID=aaaa-02 --append "ro" > "$d/o" 2>&1 || { cat "$d/o"; fail "with --root"; }
grep -q 'root = PARTUUID=aaaa-02' "$c" || fail "root not written"
echo "PASS: no Linux entry asks for --root and --append"

# 10. A read-only file.
fresh vmlinuz-A vmlinuz-B
printf 'image = /boot/vmlinuz-A\n    label = a\n    root = /dev/sda1\n' > "$c"; chmod a-w "$c"
if [ "$(id -u)" != 0 ]; then
    rc=0; add --yes > "$d/o" 2>&1 || rc=$?
    [ "$rc" = 1 ] && grep -q 'cannot write' "$d/o" || { cat "$d/o"; fail "read-only"; }
    echo "PASS: read-only file"
fi
