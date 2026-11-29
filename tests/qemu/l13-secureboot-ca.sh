#!/bin/sh
# L13: Secure Boot in the two-key arrangement. The firmware trusts only a
# certificate authority; the loader, kernel and programs are signed with a
# separate key that the authority issued, whose certificate the firmware has
# never been given. The keys are made for this run and thrown away.
#
# Skips (77) without qemu-system-x86_64, the Secure Boot firmware, sbsign,
# openssl, mtools or a kernel.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
code=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd
blank=/usr/share/OVMF/OVMF_VARS_4M.fd
kernel="${DKLILO_KERNEL:-$HOME/.cache/dklilo/vmlinuz}"
for tool in qemu-system-x86_64 sbsign openssl mcopy sfdisk; do
    command -v $tool >/dev/null || { echo "SKIP: no $tool"; exit 77; }
done
for f in "$code" "$blank"; do [ -f "$f" ] || { echo "SKIP: no $f"; exit 77; }; done
[ -f "$kernel" ] || { echo "SKIP: no kernel at $kernel"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "${d:?}"' EXIT
failures=0
bad() { echo "FAIL: $*"; failures=$((failures + 1)); }

mkdir "$d/keys" "$d/other"
"$here/make-secureboot-keys.sh" "$d/keys"
"$here/make-secureboot-keys.sh" "$d/other" # a second authority, never enrolled
# sign <key directory> <in> <out>
sign() { sbsign --key "$1/signer.key" --cert "$1/signer.crt" --output "$3" "$2" > "$d/sbsign.log" 2>&1 || { cat "$d/sbsign.log"; exit 1; }; }

# disk <image> <ESP image>
disk() {
    rm -f "$1"; truncate -s 100M "$1"
    printf 'label: gpt\nstart=2048, size=196608, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B\n' | sfdisk -q "$1"
    dd if="$2" of="$1" bs=512 seek=2048 conv=notrunc 2>/dev/null
}
new_esp() { rm -f "$1"; truncate -s 96M "$1"; mkfs.fat -F 32 -n ESP "$1" >/dev/null; mmd -i "$1" ::/EFI ::/EFI/BOOT; }

# qemu <serial file> <vars file> <disk> <seconds>
qemu() {
    timeout "$4" qemu-system-x86_64 -machine q35,smm=on -m 1024 -display none -no-reboot -serial "file:$1" \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive if=pflash,format=raw,unit=0,readonly=on,file="$code" \
        -drive if=pflash,format=raw,unit=1,file="$2" \
        -drive format=raw,file="$3" >/dev/null 2>&1 || true
}

# ---- put the keys in a firmware that has none --------------------------------
new_esp "$d/enroll.esp"
mmd -i "$d/enroll.esp" ::/keys
mcopy -i "$d/enroll.esp" "$d/keys/db.auth" "$d/keys/KEK.auth" "$d/keys/PK.auth" ::/keys/
mcopy -i "$d/enroll.esp" "$root/zig-out/bin/enroll-keys.efi" ::/EFI/BOOT/BOOTX64.EFI
disk "$d/enroll.img" "$d/enroll.esp"
cp "$blank" "$d/enrolled.fd"
qemu "$d/enroll.txt" "$d/enrolled.fd" "$d/enroll.img" 60
grep -qa ENROLL-OK "$d/enroll.txt" || { echo "FAIL: the keys were not enrolled:"; tail -c 400 "$d/enroll.txt"; exit 1; }
echo "ok: enrolled, with only the certificate authority in db"

"$root/zig-out/bin/dklilo" efi-loader --arch x64 "$d/loader.efi" >/dev/null
sign "$d/keys" "$d/loader.efi" "$d/loader.signed"
sign "$d/keys" "$kernel" "$d/vmlinuz.signed"
sign "$d/other" "$kernel" "$d/vmlinuz.other"
sign "$d/other" "$d/loader.efi" "$d/loader.other"
python3 "$root/tests/initramfs/mkcpio.py" "$d/initrd.cpio" --init "$root/zig-out/bin/init" --file marker1=from-initrd-1

# case <description> <loader file> <kernel file> <text expected> <text forbidden>
check() {
    new_esp "$d/esp.img"
    mcopy -i "$d/esp.img" "$2" ::/EFI/BOOT/BOOTX64.EFI
    mcopy -i "$d/esp.img" "$3" ::/vmlinuz
    mcopy -i "$d/esp.img" "$d/initrd.cpio" ::/initrd.cpio
    printf 'timeout = 1\nprompt\nimage = /vmlinuz\n  label = ca\n  append = "console=ttyS0 quiet dkl=ca"\n  initrd = /initrd.cpio\n' > "$d/dklilo.conf"
    mmd -i "$d/esp.img" ::/EFI/dklilo
    mcopy -i "$d/esp.img" "$d/dklilo.conf" ::/EFI/dklilo/dklilo.conf
    disk "$d/disk.img" "$d/esp.img"
    cp "$d/enrolled.fd" "$d/vars.fd"
    rm -f "$d/serial.txt"
    qemu "$d/serial.txt" "$d/vars.fd" "$d/disk.img" 60
    if grep -qaF -- "$4" "$d/serial.txt" && ! grep -qaF -- "$5" "$d/serial.txt"; then echo "ok: $1"
    else bad "$1"; sed 's/\x1b\[[0-9;]*[A-Za-z]/ /g' "$d/serial.txt" | tail -c 700; echo; fi
}
check "loader and kernel signed by the issued key boot, with their initramfs" \
    "$d/loader.signed" "$d/vmlinuz.signed" "file /marker1: from-initrd-1" "refused this image"
grep -qaF "(Secure Boot)" "$d/serial.txt" || bad "the menu doesn't say Secure Boot is on"
check "an unsigned kernel is refused" \
    "$d/loader.signed" "$kernel" "the firmware refused this image" "DKLILO-INITRAMFS-OK"
check "a kernel signed under another authority is refused" \
    "$d/loader.signed" "$d/vmlinuz.other" "the firmware refused this image" "DKLILO-INITRAMFS-OK"
check "an unsigned loader is refused" \
    "$d/loader.efi" "$d/vmlinuz.signed" "Access Denied" "dklilo boot menu"
check "a loader signed under another authority is refused" \
    "$d/loader.other" "$d/vmlinuz.signed" "Access Denied" "dklilo boot menu"

[ $failures -eq 0 ] || { echo "FAIL: $failures two-key case(s)"; exit 1; }
echo "PASS: with only a CA in db, what its issued key signed boots and nothing else"
