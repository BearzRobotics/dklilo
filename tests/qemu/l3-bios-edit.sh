#!/bin/sh
# L3: the BIOS menu works over the serial console, and editing the kernel
# command line there changes what the kernel receives.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
cat > "$d/dklilo.conf" <<'C'
timeout = 600
prompt
image  = /boot/vmlinuz
    label  = test
    append = "console=ttyS0 quiet"
    initrd = /boot/initrd1.img
C
rc=0; "$here/make-bios-disk.sh" "$d/disk.img" "$d/dklilo.conf" || rc=$?
[ $rc -eq 77 ] && exit 77
[ $rc -eq 0 ] || exit $rc
# What is typed makes the line exactly 2047 bytes, the most there is room for:
# far more than one screen row.
base="console=ttyS0 quiet"
typed=$(python3 -I -c 'import sys
s = " edited=%s" % sys.argv[2]
i = 0
while len(s) < 2047 - len(sys.argv[1]) - 8:
    s += " dklpad.n%04d=abcdefghijklmnopqrstuvwxyz" % i
    i += 1
s = s[:2047 - len(sys.argv[1]) - 8] + " end=yes"
print(s, end="")' "$base" 2)
: > "$d/serial.txt"
(
    i=0
    while [ $i -lt 60 ]; do
        grep -qa "Booting in" "$d/serial.txt" 2>/dev/null && break
        sleep 1; i=$((i+1))
    done
    sleep 1
    printf 'e'; sleep 1
    printf '%s' "$typed"; sleep 5
    printf '\r'
    sleep 40
) | timeout 150 qemu-system-x86_64 -m 1024 -display none -no-reboot \
    -drive format=raw,file="$d/disk.img" -serial mon:stdio > "$d/serial.txt" 2>&1 || true
if grep -aqF "cmdline: $base$typed" "$d/serial.txt" && grep -aq "DKLILO-DONE" "$d/serial.txt"; then
    echo "PASS: BIOS menu over serial, command line edited, kernel received it"
else
    echo "FAIL; serial tail:"; tail -c 1500 "$d/serial.txt" | cat -v | tail -25; exit 1
fi
