#!/bin/sh
# L16 (BIOS): `boot-as`, `master-boot` and `map-drive` on a chainloaded
# system. Two disks: dklilo's (MBR signature byte '!') is drive 0x80, a second
# (signature byte 'B') is 0x81. A fake boot sector reports the drive it got
# and the signature byte of the disk that a BIOS read of that drive reaches.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
export LC_ALL=C FAKE_WINDOWS=1 FAKE_VBR=fake-drive-vbr.py

# A second disk with a different MBR signature.
truncate -s 8M "$d/second.img"
printf 'label: dos\nlabel-id: 0x42424242\nstart=2048, size=2048, type=83\n' | sfdisk -q "$d/second.img"

# try <description> <expected dl as octal> <expected signature byte> <config lines>
run() { # description, dl (octal), sig, global lines, entry lines
    what="$1"; dl="$2"; sig="$3"; glob="$4"; ent="$5"
    printf 'timeout = 1\n%s\nother = windows\n    label = Windows\n%s\n' "$glob" "$ent" > "$d/dklilo.conf"
    rc=0; "$here/make-bios-disk.sh" "$d/disk.img" "$d/dklilo.conf" mbr || rc=$?
    [ $rc -eq 77 ] && exit 77
    [ $rc -eq 0 ] || exit $rc
    : > "$d/serial.txt"
    timeout 40 qemu-system-x86_64 -m 256 -display none -no-reboot \
        -drive format=raw,file="$d/disk.img" -drive format=raw,file="$d/second.img" \
        -serial "file:$d/serial.txt" >/dev/null 2>&1 || true
    want="FAKE-VBR DL=$(printf "\\$dl") SIG=$sig"
    if grep -aqF -- "$want" "$d/serial.txt"; then echo "ok: $what"
    else echo "FAIL: $what; serial tail:"; tail -c 400 "$d/serial.txt" | cat -v; exit 1; fi
}

run "no rule: the boot drive, its own disk" 200 '!' "" ""
run "boot-as = 0x81: told 0x81, and 0x81 reaches our own disk" 201 '!' "" "    boot-as = 0x81"
run "a global master-boot leaves drive 0x80 alone" 200 '!' "master-boot" ""
run "a global boot-as, overridden by master-boot in the entry" 200 '!' "boot-as = 0x81" "    master-boot"
run "map-drive = 0x80 to = 0x81: the same drive code reaches the other disk" 200 B "" "    map-drive = 0x80
    to = 0x81"
echo "PASS: BIOS drive codes: boot-as, master-boot and map-drive"
