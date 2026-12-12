#!/bin/sh
# L19: `dklilo config --label-style=versioned` names entries "NAME VERSION".
# Needs no disk and no root: fake kernels in a scratch directory.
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
mkdir "$d/boot"; b="$d/boot"; c="$b/dklilo.conf"
for f in vmlinuz-7.0.1 vmlinuz-6.19.3; do echo "$f" > "$b/$f"; done
cfg() { "$dk" config --boot "$b" --mountinfo "$d/mountinfo" --root /dev/vda2 --no-windows "$@"; }

# 1. Plain is the default.
cfg > "$d/p" 2>/dev/null || fail "plain"
grep -q '^default = linux$' "$d/p" && grep -q 'label  = linux-6.19.3' "$d/p" || fail "plain labels"
echo "PASS: plain labels unchanged"

# 2. Versioned, two kernels; default is the newest one's label.
cfg --label-style=versioned --os-name FenrirOS > "$d/v" 2>/dev/null || fail "versioned"
grep -q '^default = FenrirOS 7.0.1$' "$d/v" || fail "default"
grep -q 'label  = FenrirOS 6.19.3$' "$d/v" || fail "older label"
echo "PASS: versioned labels, default follows the newest"

# 3. One kernel: the name alone.
rm "$b/vmlinuz-6.19.3"
cfg --label-style versioned --os-name FenrirOS > "$d/one" 2>/dev/null || fail "one"
grep -q '^default = FenrirOS$' "$d/one" || fail "single default"
echo "PASS: a single kernel is just the name"

# 4. --add-missing keeps old entries, names the new one in the asked style.
cp "$d/one" "$c"; echo x > "$b/vmlinuz-7.1.0"; cp "$c" "$d/orig"
"$dk" config --add-missing --boot "$b" --config "$c" --mountinfo "$d/mountinfo" --label-style=versioned --os-name FenrirOS --yes >/dev/null 2>&1 || fail "add"
cmp -n "$(wc -c < "$d/orig")" "$d/orig" "$c" || fail "existing bytes changed"
grep -q 'label = FenrirOS 7.1.0$' "$c" || fail "new label"
echo "PASS: add-missing appends in the asked style"
