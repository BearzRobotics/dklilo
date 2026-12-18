#!/bin/sh
# L13: Secure Boot, on OVMF with enforcement on (docs/secure-boot.md). The
# signed loader starts what the firmware trusts, says plainly when the firmware
# refuses an image, and lets nothing be typed without the password. With a
# kernel, a hybrid ISO carrying the signed loader also boots Linux from a CD
# and from a USB stick.
#
# The keys are Ubuntu's "snakeoil" test keys, which OVMF_VARS_4M.snakeoil.fd
# has enrolled; their private key is published, for tests like this one.
#
# Skips (77) without qemu-system-x86_64, the Secure Boot firmware and keys,
# sbsign, openssl or mtools.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
dk="$root/zig-out/bin/dklilo"
code=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd
vars=/usr/share/OVMF/OVMF_VARS_4M.snakeoil.fd
key=/usr/share/ovmf/PkKek-1-snakeoil.key
cert=/usr/share/ovmf/PkKek-1-snakeoil.pem
for tool in qemu-system-x86_64 sbsign sbverify openssl mcopy; do
    command -v $tool >/dev/null || { echo "SKIP: no $tool"; exit 77; }
done
for f in "$code" "$vars" "$key" "$cert"; do [ -f "$f" ] || { echo "SKIP: no $f"; exit 77; }; done
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
failures=0
bad() { echo "FAIL: $*"; failures=$((failures + 1)); }

openssl rsa -in "$key" -passin pass:snakeoil -out "$d/db.key" 2>/dev/null
# A key of our own that the firmware has never heard of.
openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=not enrolled/" \
    -keyout "$d/other.key" -out "$d/other.crt" 2>/dev/null
sign() { sbsign --key "$d/db.key" --cert "$cert" --output "$2" "$1" >/dev/null 2>&1; }

# ---- every loader the signing tool accepts -----------------------------------
# (sbsign 0.9.4 does not know the 32-bit ARM machine type; see the docs.)
for arch in x64 aa64 riscv64; do
    "$dk" efi-loader --arch $arch "$d/loader-$arch.efi" >/dev/null
    if sign "$d/loader-$arch.efi" "$d/signed-$arch.efi" &&
       sbverify --cert "$cert" "$d/signed-$arch.efi" >/dev/null 2>&1; then
        echo "ok: the $arch loader signs and verifies"
    else bad "sbsign or sbverify rejects the $arch loader"; fi
done

app="$root/zig-out/bin/fake-bootmgfw.efi"
sign "$app" "$d/signed.efi"
sbsign --key "$d/other.key" --cert "$d/other.crt" --output "$d/stranger.efi" "$app" >/dev/null 2>&1

truncate -s 33M "$d/esp.img"
mkfs.fat -F 16 -n ESP "$d/esp.img" >/dev/null
mmd -i "$d/esp.img" ::/EFI ::/EFI/BOOT ::/EFI/dklilo
mcopy -i "$d/esp.img" "$d/signed-x64.efi" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$d/esp.img" "$d/signed.efi" ::/signed.efi
mcopy -i "$d/esp.img" "$app" ::/unsigned.efi
mcopy -i "$d/esp.img" "$d/stranger.efi" ::/stranger.efi
printf '0123456789' > "$d/initrd.img" # unsigned, as an initramfs is
mcopy -i "$d/esp.img" "$d/initrd.img" ::/initrd.img

# disk [config file]: puts the ESP, with that configuration or none, on a disk.
disk() {
    mdel -i "$d/esp.img" ::/EFI/dklilo/dklilo.conf 2>/dev/null || true
    [ $# -eq 0 ] || mcopy -i "$d/esp.img" "$1" ::/EFI/dklilo/dklilo.conf
    rm -f "$d/disk.img"; truncate -s 40M "$d/disk.img"
    printf 'label: gpt\nstart=2048, size=67584, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B\n' | sfdisk -q "$d/disk.img"
    dd if="$d/esp.img" of="$d/disk.img" bs=512 seek=2048 conv=notrunc 2>/dev/null
}

# run <description> <step>... -- <drive arguments>
# Leaves the serial output in $d/serial.txt.
run() {
    what="$1"; shift
    steps="$d/steps"; : > "$steps"
    while [ "$1" != -- ]; do printf '%s\n' "$1" >> "$steps"; shift; done
    shift
    cp "$vars" "$d/vars.fd"
    rm -f "$d/serial.txt" "$d/monitor"
    # (The steps go first on the command line, one argument per line of the file.)
    if (
        IFS='
'
        set -f
        exec python3 -I "$here/bios-drive.py" "$d/serial.txt" "$d/monitor" $(cat "$steps") -- \
            qemu-system-x86_64 -machine q35,smm=on -m 1024 \
            -global driver=cfi.pflash01,property=secure,value=on \
            -drive if=pflash,format=raw,unit=0,readonly=on,file="$code" \
            -drive if=pflash,format=raw,unit=1,file="$d/vars.fd" "$@"
    ) > "$d/drive.txt" 2>&1; then
        echo "ok: $what"
    else
        bad "$what: $(cat "$d/drive.txt")"
        sed 's/\x1b\[[0-9;]*[A-Za-z]/ /g' "$d/serial.txt" 2>/dev/null | tail -c 900; echo
    fi
}
# never <description> <text>: the last run's output must not contain it.
never() { if grep -qaF -- "$2" "$d/serial.txt"; then bad "$1: '$2' appeared"; else echo "ok: $1"; fi; }
boot() { run "$@" -- -drive format=raw,file="$d/disk.img"; }

cat > "$d/open.conf" <<'C'
prompt
image  = /signed.efi
    label  = signed
    initrd = /initrd.img
image  = /unsigned.efi
    label  = unsigned
image  = /stranger.efi
    label  = stranger
other  = /unsigned.efi
    label  = chain-unsigned
other  = /signed.efi
    label  = chain-signed
C
disk "$d/open.conf"
boot "a signed image starts, with an unsigned initramfs" \
    "wait:(Secure Boot)" key:ret "wait:FAKE-BOOTMGR-OK" "wait:initrd=12"
boot "an unsigned image is refused, and why is said" \
    "wait:(Secure Boot)" key:down key:ret "wait:LoadImage failed for /unsigned.efi" \
    "wait:the firmware refused this image" "wait:dklilo will not start it any other way" \
    "wait:Press a key"
never "the unsigned image did not run" "FAKE-BOOTMGR-OK"
# Which status this firmware refuses with.
grep -ao "LoadImage failed for /unsigned.efi: [a-z_]* (status 0x[0-9a-f]*)" "$d/serial.txt" || true
boot "an image signed with an untrusted key is refused" \
    "wait:(Secure Boot)" key:down key:down key:ret "wait:LoadImage failed for /stranger.efi" \
    "wait:the firmware refused this image"
never "the stranger's image did not run" "FAKE-BOOTMGR-OK"
boot "chainloading an unsigned program is refused" \
    "wait:(Secure Boot)" key:up key:up key:ret "wait:the firmware refused this image" \
    "wait:Returned to dklilo"
never "the chainloaded program did not run" "FAKE-BOOTMGR-OK"
boot "chainloading a signed program works" \
    "wait:(Secure Boot)" key:up key:ret "wait:FAKE-BOOTMGR-OK"
boot "without a password, editing and booting by hand are refused" \
    "wait:(Secure Boot)" key:e "wait:needs a password (none is set)" \
    "wait:(Secure Boot)" key:m "wait:needs a password (none is set)" "wait:(Secure Boot)"
never "no editor opened" "Command line"
never "no manual prompt opened" "Kernel path"

secret=$(printf 'secret\n' | "$dk" password --iterations 1000 2>/dev/null)
{ echo "$secret"; cat "$d/open.conf"; } > "$d/locked.conf"
disk "$d/locked.conf"
boot "a wrong password opens nothing" \
    "wait:(Secure Boot)" key:e "wait:Password" key:x key:ret "wait:Access denied" "wait:(Secure Boot)"
never "no editor after a wrong password" "Command line"
boot "the password opens the editor of an entry that isn't restricted" \
    "wait:(Secure Boot)" key:e "wait:Password" key:s key:e key:c key:r key:e key:t key:ret \
    "wait:Command line"
boot "the password opens booting by hand" \
    "wait:(Secure Boot)" key:m "wait:Password" key:s key:e key:c key:r key:e key:t key:ret \
    "wait:Kernel path"

# ---- check, and Setup Mode ---------------------------------------------------
# check takes the Secure Boot state from this machine's firmware; --efivars
# gives it one to read instead.
mkdir "$d/on" "$d/off" "$d/none"
var=SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
printf '\006\000\000\000\001' > "$d/on/$var"
printf '\006\000\000\000\000' > "$d/off/$var"
# checked <description> <status> <efivars> <config>
checked() {
    disk "$4"
    got=0; "$dk" check --device "$d/disk.img" --efivars "$d/$3" > "$d/check.txt" 2>&1 || got=$?
    if [ $got -eq "$2" ]; then echo "ok: $1"; else bad "$1: exit $got, wanted $2"; cat "$d/check.txt"; fi
}
printf 'image = /signed.efi\n label = signed\n' > "$d/nopw.conf"
{ echo "$secret"; cat "$d/nopw.conf"; } > "$d/pw.conf"
: > "$d/nothing.conf"
checked "check fails without a password under Secure Boot" 1 on "$d/nopw.conf"
grep -q "FAIL: password: Secure Boot is on" "$d/check.txt" || bad "check does not say why"
checked "check fails on an empty configuration too" 1 on "$d/nothing.conf"
checked "check passes with a password under Secure Boot" 0 on "$d/pw.conf"
checked "check passes without one with Secure Boot off" 0 off "$d/nopw.conf"
checked "check passes without one on a machine with no such variable" 0 none "$d/nopw.conf"

# A firmware with no keys enrolled is in Setup Mode.
if [ -f /usr/share/OVMF/OVMF_VARS_4M.fd ]; then
    disk "$d/open.conf"
    mcopy -o -i "$d/disk.img@@1M" "$root/zig-out/bin/dkliloX64.efi" ::/EFI/BOOT/BOOTX64.EFI
    enrolled=$vars; vars=/usr/share/OVMF/OVMF_VARS_4M.fd
    boot "the menu says Setup Mode" "wait:(Setup Mode)"
    never "Secure Boot is not claimed in Setup Mode" "(Secure Boot)"
    vars=$enrolled
fi

disk
boot "with no configuration there is no manual prompt" \
    "wait:booting by hand needs the password" key:ret
never "no manual prompt without a configuration" "Kernel path"
{ echo "$secret"; echo "no-such-key = 1"; } > "$d/broken.conf"
disk "$d/broken.conf"
boot "with a broken configuration there is no manual prompt" \
    "wait:dklilo.conf line 2" "wait:booting by hand needs the password" key:ret
never "no manual prompt with a broken configuration" "Kernel path"
echo "$secret" > "$d/empty.conf"
disk "$d/empty.conf"
boot "with no entries, the password opens the manual prompt" \
    "wait:Password" key:s key:e key:c key:r key:e key:t key:ret "wait:Kernel path"

# The firmware, not dklilo, stops an unsigned loader.
mcopy -o -i "$d/esp.img" "$root/zig-out/bin/dkliloX64.efi" ::/EFI/BOOT/BOOTX64.EFI
disk "$d/open.conf"
boot "the firmware refuses an unsigned loader" "wait:Access Denied"
never "the unsigned loader did not run" "dklilo boot menu"

# ---- a signed loader on the live ISO -----------------------------------------
kernel="${DKLILO_KERNEL:-$HOME/.cache/dklilo/vmlinuz}"
if [ -f "$kernel" ] && command -v xorriso >/dev/null; then
    mkdir -p "$d/img" "$d/tree/boot/dklilo"
    "$dk" mkiso-images --loader "$d/signed-x64.efi" "$d/img" >/dev/null
    cp "$d/img/eltorito.bin" "$d/img/efiboot.img" "$d/tree/boot/dklilo/"
    sign "$kernel" "$d/tree/boot/vmlinuz"
    python3 "$root/tests/initramfs/mkcpio.py" "$d/tree/boot/initrd.cpio" --init "$root/zig-out/bin/init" --file marker1=from-initrd-1
    printf 'timeout = 1\nprompt\nimage = /boot/vmlinuz\n  label = iso\n  append = "console=ttyS0 quiet dkl=sb"\n  initrd = /boot/initrd.cpio\n' > "$d/tree/boot/dklilo.conf"
    xorriso -as mkisofs -quiet -R -V DKLISO -o "$d/sb.iso" --grub2-mbr "$d/img/mbr.bin" \
        -b boot/dklilo/eltorito.bin -no-emul-boot -boot-load-size 4 -boot-info-table \
        -eltorito-alt-boot -e boot/dklilo/efiboot.img -no-emul-boot \
        -append_partition 2 0xEF "$d/img/efiboot.img" -appended_part_as_gpt \
        "$d/tree" > "$d/xorriso.log" 2>&1
    "$dk" isohybrid "$d/sb.iso" >/dev/null
    run "a signed kernel boots from the ISO as a CD" "wait:(Secure Boot)" "wait:DKLILO-INITRAMFS-OK" "wait:DKLILO-DONE" -- \
        -drive format=raw,media=cdrom,readonly=on,file="$d/sb.iso"
    run "a signed kernel boots from the ISO on a USB stick" "wait:(Secure Boot)" "wait:DKLILO-INITRAMFS-OK" "wait:DKLILO-DONE" -- \
        -device qemu-xhci -drive if=none,id=stick,format=raw,readonly=on,file="$d/sb.iso" -device usb-storage,drive=stick
else
    echo "SKIP (part): no kernel at $kernel or no xorriso: the ISO is not booted"
fi

[ $failures -eq 0 ] || { echo "FAIL: $failures Secure Boot case(s)"; exit 1; }
echo "PASS: Secure Boot is enforced and not bypassed"
