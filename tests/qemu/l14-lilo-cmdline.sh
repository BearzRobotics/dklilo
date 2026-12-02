#!/bin/sh
# L14: LILO's kernel keys reach the kernel as a command line: global defaults,
# a continued line, read-only, vga, ramdisk, addappend, and literal.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT

# boot <description> <expected cmdline fragment...>; config is in $d/dklilo.conf
boot() {
    what="$1"; shift
    rc=0; "$here/make-bios-disk.sh" "$d/disk.img" "$d/dklilo.conf" || rc=$?
    [ $rc -eq 77 ] && exit 77
    [ $rc -eq 0 ] || exit $rc
    : > "$d/serial.txt"
    timeout 90 qemu-system-x86_64 -m 1024 -display none -no-reboot \
        -drive format=raw,file="$d/disk.img" -serial "file:$d/serial.txt" >/dev/null 2>&1 || true
    for want in "$@" "DKLILO-DONE"; do
        if ! grep -aqF -- "$want" "$d/serial.txt"; then
            echo "FAIL: $what: missing '$want'; serial tail:"
            tail -c 1500 "$d/serial.txt" | cat -v | tail -15; exit 1
        fi
    done
    echo "ok: $what"
}

# Globals are defaults; the entry's own append replaces the global one and
# addappend follows it; a continued line is joined. (The loader hands the
# kernel the line in this order: root, ro, vga, ramdisk_size, append.)
cat > "$d/dklilo.conf" <<'C'
delay = 1
append = "console=ttyS0 quiet \
          dkl=global"
read-only
vga = normal
ramdisk = 4m
image = /boot/vmlinuz
    label = a
    initrd = /boot/initrd1.img
    addappend = "dkl=added"
C
boot "global settings and addappend" \
    "cmdline: ro vga=normal ramdisk_size=4096 console=ttyS0 quiet dkl=global dkl=added"

cat > "$d/dklilo.conf" <<'C'
timeout = 1
append = "console=ttyS0 quiet"
read-only
image = /boot/vmlinuz
    label = a
    initrd = /boot/initrd1.img
    read-write
    append = "console=ttyS0 dkl=local"
    ramdisk = 0
C
boot "an entry's own settings win" "cmdline: rw console=ttyS0 dkl=local"

cat > "$d/dklilo.conf" <<'C'
timeout = 1
append = "quiet"
image = /boot/vmlinuz
    label = a
    initrd = /boot/initrd1.img
    root = current
    literal = "console=ttyS0 dkl=literal"
C
boot "literal replaces everything" "cmdline: console=ttyS0 dkl=literal"

echo "PASS: LILO's kernel keys reach the kernel"
