#!/bin/sh
# L7: UEFI boots from a CD and from USB, over and over, with an initramfs large
# enough to be read in many sectors; every byte of it must arrive. Then the
# disk is made to fail, and dklilo must try again and say what the firmware
# said.
#
# DKLILO_REPEAT is how often each kind of boot is run (default 5).
#
# Skips (77) without qemu-system-x86_64, OVMF, xorriso or a kernel.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
dk="$root/zig-out/bin/dklilo"
kernel="${DKLILO_KERNEL:-$HOME/.cache/dklilo/vmlinuz}"
code=/usr/share/OVMF/OVMF_CODE_4M.fd
repeat="${DKLILO_REPEAT:-5}"
[ -f "$kernel" ] || { echo "SKIP: no kernel at $kernel"; exit 77; }
command -v xorriso >/dev/null || { echo "SKIP: no xorriso"; exit 77; }
command -v qemu-system-x86_64 >/dev/null || { echo "SKIP: no qemu-system-x86_64"; exit 77; }
[ -f "$code" ] || { echo "SKIP: no OVMF"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
failures=0

mkdir -p "$d/img" "$d/tree/boot/dklilo"
"$dk" mkiso-images "$d/img" >/dev/null
cp "$d/img/eltorito.bin" "$d/img/efiboot.img" "$d/tree/boot/dklilo/"
cp "$kernel" "$d/tree/boot/vmlinuz"
head -c $((48 * 1024 * 1024 + 12345)) /dev/urandom > "$d/blob"
want=$(python3 -I -c 'import sys,zlib; b=open(sys.argv[1],"rb").read(); print("blob %d crc32 %08x" % (len(b), zlib.crc32(b)))' "$d/blob")
python3 "$root/tests/initramfs/mkcpio.py" "$d/tree/boot/initrd.cpio" --init "$root/zig-out/bin/init" --blob "blob=$d/blob"
printf 'timeout = 1\nimage = /boot/vmlinuz\n  label = repeat\n  append = "console=ttyS0 quiet"\n  initrd = /boot/initrd.cpio\n' \
    > "$d/tree/boot/dklilo.conf"
xorriso -as mkisofs -quiet -R -V DKLISO -o "$d/dklilo.iso" --grub2-mbr "$d/img/mbr.bin" \
    -b boot/dklilo/eltorito.bin -no-emul-boot -boot-load-size 4 -boot-info-table \
    -eltorito-alt-boot -e boot/dklilo/efiboot.img -no-emul-boot \
    -append_partition 2 0xEF "$d/img/efiboot.img" -appended_part_as_gpt \
    "$d/tree" > "$d/xorriso.log" 2>&1 || { cat "$d/xorriso.log"; exit 1; }
"$dk" isohybrid "$d/dklilo.iso" >/dev/null

# qemu <serial file> <seconds> <drive arguments...>
qemu() {
    serial="$1"; t="$2"; shift 2
    cp /usr/share/OVMF/OVMF_VARS_4M.fd "$d/vars.fd"
    rm -f "$serial"
    # DKLILO_QEMU_ACCEL=kvm runs it under KVM, where timing differs.
    timeout "$t" qemu-system-x86_64 -machine q35 -accel "${DKLILO_QEMU_ACCEL:-tcg}" -m 1024 -display none -no-reboot -serial "file:$serial" \
        -drive if=pflash,format=raw,readonly=on,file="$code" \
        -drive if=pflash,format=raw,file="$d/vars.fd" "$@" >/dev/null 2>&1 || true
}
tail_of() { sed 's/\x1b\[[0-9;]*[A-Za-z]/ /g' "$1" 2>/dev/null | tail -c 700; echo; }

# many <label> <drive arguments...>
many() {
    label="$1"; shift
    passed=0; reached=0; retried=0; n=0
    while [ $n -lt "$repeat" ]; do
        n=$((n + 1))
        qemu "$d/serial.txt" 150 "$@"
        grep -qaF "Loading /boot/vmlinuz" "$d/serial.txt" && reached=$((reached + 1))
        grep -qaF "trying again" "$d/serial.txt" && retried=$((retried + 1))
        if grep -qaF -- "$want" "$d/serial.txt" && grep -qaF DKLILO-DONE "$d/serial.txt"; then
            passed=$((passed + 1))
        else
            echo "--- $label, boot $n failed:"; tail_of "$d/serial.txt"
        fi
    done
    # A boot that never got as far as dklilo's kernel load failed below it.
    echo "$label: $passed of $repeat booted intact; $reached reached dklilo's loading; $retried needed a read retried"
    [ $passed -eq "$repeat" ] || failures=$((failures + 1))
}
many "SATA CD" -drive format=raw,media=cdrom,readonly=on,file="$d/dklilo.iso"
many "USB stick (xHCI)" -device qemu-xhci -drive if=none,id=stick,format=raw,readonly=on,file="$d/dklilo.iso" \
    -device usb-storage,drive=stick
many "USB CD (xHCI)" -device qemu-xhci -device usb-bot,id=bot \
    -drive if=none,id=disc,media=cdrom,format=raw,readonly=on,file="$d/dklilo.iso" -device scsi-cd,bus=bot.0,drive=disc

# ---- a disk that fails -------------------------------------------------------
# QEMU's blkdebug fails every read that covers one sector in the middle of the
# initramfs.
lba=$(xorriso -indev "$d/dklilo.iso" -find /boot/initrd.cpio -exec report_lba -- 2>/dev/null |
    awk -F, '/^File data lba:/ { print $2 + 0; exit }')
bad_sector=$((lba * 4 + 40000))
printf '[inject-error]\nevent = "read_aio"\nerrno = "5"\nsector = "%s"\n' "$bad_sector" > "$d/blkdebug.conf"
qemu "$d/fault.txt" 120 -device qemu-xhci \
    -drive if=none,id=stick,format=raw,file="blkdebug:$d/blkdebug.conf:$d/dklilo.iso" \
    -device usb-storage,drive=stick
# The line put up before each call, once something has failed. The large
# request fails first, then one piece of it, whose sector this looks for.
bad_lba=$(sed 's/\x1b\[[0-9;]*[A-Za-z]/ /g' "$d/fault.txt" | grep -a 'attempt 1 of 4' | grep -ao 'at LBA [0-9]*' | head -1 | grep -o '[0-9]*')
missing=
for text in "(status 0x8000000000000007), reading it again in smaller pieces" \
        "(status 0x8000000000000007), attempt 1 of 4, trying again" "attempt 4 of 4, giving up" \
        "sectors at LBA $bad_lba, attempt 2... " \
        "reading 2048 sectors of 512 bytes at LBA" "device_error" "/boot/initrd.cpio: " "Boot failed"; do
    grep -qaF -- "$text" "$d/fault.txt" || missing="$missing [$text]"
done
if [ -z "$missing" ]; then echo "ok: a failing disk is retried, and the firmware's status is reported"
else echo "FAIL: a failing disk: missing$missing"; tail_of "$d/fault.txt"; failures=$((failures + 1)); fi

# A second disk that fails, while the boot disk is sound: the boot works, and
# what failed is said again just before the kernel takes over the screen.
head -c $((8 * 1024 * 1024)) /dev/zero > "$d/spare.img"
printf '[inject-error]\nevent = "read_aio"\nerrno = "5"\nsector = "0"\n' > "$d/spare.conf"
# (Both on SATA: OVMF does not connect every device it boots past, a second
# USB stick for one.)
qemu "$d/spare.txt" 150 -drive format=raw,media=cdrom,readonly=on,file="$d/dklilo.iso" \
    -drive format=raw,file="blkdebug:$d/spare.conf:$d/spare.img"
if grep -qaF "disk read attempts that failed since dklilo started:" "$d/spare.txt" &&
   grep -qaF -- "$want" "$d/spare.txt"; then
    echo "ok: failures are said again before a kernel that does start"
else echo "FAIL: a failing second disk"; tail_of "$d/spare.txt"; failures=$((failures + 1)); fi
# A clean boot has no such warning (and so no pause).
qemu "$d/serial.txt" 150 -drive format=raw,media=cdrom,readonly=on,file="$d/dklilo.iso"
if grep -qaF -- "$want" "$d/serial.txt" && ! grep -qaF "read attempts that failed" "$d/serial.txt"; then
    echo "ok: a clean boot has no warning"
else echo "FAIL: clean boot"; tail_of "$d/serial.txt"; failures=$((failures + 1)); fi

[ $failures -eq 0 ] || { echo "FAIL: $failures repeat/fault case(s)"; exit 1; }
echo "PASS: repeated CD and USB boots, and read errors reported"
