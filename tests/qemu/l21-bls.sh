#!/bin/sh
# L21: `bls =` entries. The disk is laid out as ostree (Bazzite, Fedora Atomic)
# leaves its boot filesystem: /loader is a symlink to loader.1, which holds one
# entry file per deployment. Both loaders boot the newest and pass its options;
# the older one is in the menu; `check` and `config` find them too. Run on
# ext4 and, when mkfs.btrfs is there, btrfs.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
dk="$root/zig-out/bin/dklilo"
d=$(mktemp -d); trap 'rm -rf "${d:?}"' EXIT
failures=0
bad() { echo "FAIL: $*"; failures=$((failures + 1)); }

t="$d/tree"
mkdir -p "$t/loader.1/entries" "$t/ostree/default-aa" "$t/ostree/default-bb"
ln -s loader.1 "$t/loader"
# The kernels and initramfs make-linux-disk.sh puts in /boot, under the names
# the entries use.
for v in aa bb; do
    ln -s ../../boot/vmlinuz "$t/ostree/default-$v/vmlinuz"
    ln -s ../../boot/initrd1.img "$t/ostree/default-$v/initramfs.img"
done
# entry <file> <version> <dir> <mark>
entry() {
    cat > "$t/loader.1/entries/$1" <<C
title Bazzite 43 (ostree:$2)
version $2
options console=ttyS0 quiet \$kernelopts dkl=$4
linux /ostree/default-$3/vmlinuz
initrd /ostree/default-$3/initramfs.img
C
}
entry ostree-1.conf 1 aa older
entry ostree-2.conf 2 bb newest
cat > "$d/dklilo.conf" <<'C'
timeout = 1
default = bazzite
bls = /loader/entries
    label  = bazzite
    append = "dkl=extra"
C

kernel="${DKLILO_KERNEL:-$HOME/.cache/dklilo/vmlinuz}"
[ -f "$kernel" ] || { echo "SKIP: no kernel at $kernel (set DKLILO_KERNEL)"; exit 77; }
kinds=ext4
if command -v mkfs.btrfs >/dev/null || [ -x "${DKLILO_MKFS_BTRFS:-$HOME/.cache/dklilo/mkfs.btrfs}" ]; then
    kinds="ext4 btrfs"
else echo "SKIP (part): no mkfs.btrfs"; fi

# booted <description>: the newest entry's kernel ran with its options and ours.
booted() {
    for want in "DKLILO-INITRAMFS-OK" "dkl=newest dkl=extra" "file /marker1: from-initrd-1" "DKLILO-DONE"; do
        grep -qaF -- "$want" "$d/serial.txt" || { bad "$1: missing '$want'"; tail -c 1500 "$d/serial.txt" | cat -v; return; }
    done
    if grep -qaF 'kernelopts' "$d/serial.txt"; then bad "$1: a GRUB variable reached the kernel"; return; fi
    echo "ok: $1"
}

for fs in $kinds; do
    rm -f "$d/serial.txt"
    TREE="$t" ROOTFS=$fs "$here/make-linux-disk.sh" "$d/disk.img" "$d/dklilo.conf"
    "$here/qemu-uefi.sh" "$d/disk.img" "$d/serial.txt" 90
    booted "UEFI boots the newest entry ($fs)"
    rm -f "$d/serial.txt"
    TREE="$t" ROOTFS=$fs "$here/make-bios-disk.sh" "$d/bios.img" "$d/dklilo.conf"
    timeout 90 qemu-system-x86_64 -m 1024 -display none -no-reboot \
        -drive format=raw,file="$d/bios.img" -serial "file:$d/serial.txt" >/dev/null 2>&1 || true
    booted "BIOS boots the newest entry ($fs)"

    got=0; "$dk" check --device "$d/disk.img" > "$d/out.txt" 2>&1 || got=$?
    if [ $got -eq 0 ] && grep -qF "2 entries, labels unique, default 'bazzite'" "$d/out.txt" &&
       grep -qF "ok:   bazzite-2: image /ostree/default-aa/vmlinuz" "$d/out.txt"; then
        echo "ok: check lists both entries ($fs)"
    else bad "check ($fs): exit $got"; cat "$d/out.txt"; fi

    # `config` on another system, whose own boot directory has no kernel.
    mkdir -p "$d/emptyboot"
    got=0; "$dk" config --boot "$d/emptyboot" --scan "$d/disk.img" --no-windows > "$d/gen.conf" 2> "$d/out.txt" || got=$?
    if [ $got -eq 0 ] && grep -q '^bls    = UUID=[0-9a-f-]*:/loader/entries$' "$d/gen.conf" &&
       grep -q '^    label  = bazzite$' "$d/gen.conf" && grep -q '^default = bazzite$' "$d/gen.conf"; then
        echo "ok: config finds the entries ($fs)"
    else bad "config ($fs): exit $got"; cat "$d/gen.conf" "$d/out.txt"; fi
done

# The entries on a second drive, the configuration on the boot drive: the BIOS
# loader has to look at drives other than the one it started from.
mkdir -p "$d/conf/boot"
printf 'timeout = 1\ndefault = bazzite\nbls = LABEL=dklroot:/loader/entries\n label = bazzite\n append = "dkl=extra"\n' > "$d/conf/boot/dklilo.conf"
truncate -s 16M "$d/conf.fs"; mkfs.ext4 -F -q -d "$d/conf" "$d/conf.fs"
truncate -s 20M "$d/first.img"
echo 'start=2048, size=32768, type=83' | sfdisk -q --label dos "$d/first.img"
dd if="$d/conf.fs" of="$d/first.img" bs=512 seek=2048 conv=notrunc 2>/dev/null
"$dk" install-bios "$d/first.img" --config-partition 1 --yes >/dev/null
TREE="$t" NO_BOOTLOADER=1 "$here/make-bios-disk.sh" "$d/second.img" "$d/dklilo.conf"
rm -f "$d/serial.txt"
timeout 90 qemu-system-x86_64 -m 1024 -display none -no-reboot \
    -drive format=raw,file="$d/first.img" -drive format=raw,file="$d/second.img" \
    -serial "file:$d/serial.txt" >/dev/null 2>&1 || true
booted "BIOS boots entries from a second drive"

# A directory that isn't there: check says so, and fails unless optional.
printf 'bls = /nowhere\n label = gone\nimage = /boot/vmlinuz\n label = k\n' > "$d/gone.conf"
TREE="$t" "$here/make-linux-disk.sh" "$d/disk.img" "$d/gone.conf"
got=0; "$dk" check --device "$d/disk.img" > "$d/out.txt" 2>&1 || got=$?
if [ $got -eq 1 ] && grep -qF "FAIL: gone: bls /nowhere: NotFound" "$d/out.txt"; then echo "ok: a missing directory fails check"
else bad "missing directory: exit $got"; cat "$d/out.txt"; fi

[ $failures -eq 0 ] || { echo "FAIL: $failures bls case(s)"; exit 1; }
echo "PASS: bls entries boot from an ostree layout"
