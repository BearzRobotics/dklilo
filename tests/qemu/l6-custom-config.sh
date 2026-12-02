#!/bin/sh
# L6: `--config FILE` writes a custom configuration where the loader looks, and
# refuses when the loader would not read the copy (SPEC 5.10). Works on image
# files with a made-up mount table, so it needs no root; every case runs.
#
# Skips (77) without sfdisk, mkfs.ext4, mkfs.vfat or mtools.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
dk="$root/zig-out/bin/dklilo"
for tool in sfdisk mkfs.ext4 mkfs.vfat mcopy mmd; do
    command -v $tool >/dev/null || { echo "SKIP: no $tool"; exit 77; }
done
d=$(mktemp -d); trap 'rm -rf "${d:?}"' EXIT
d=$(realpath "$d")
failures=0
bad() { echo "FAIL: $*"; failures=$((failures + 1)); }
sum() { sha256sum "$1" | cut -d' ' -f1; }

# The filesystem of the system being installed, and the directory that stands
# for it mounted.
mkdir -p "$d/fs/boot" "$d/target/boot"
python3 -I "$here/fake-bzimage.py" "$d/fs/boot/vmlinuz"
truncate -s 8M "$d/root.fs"; mkfs.ext4 -F -q -b 4096 -d "$d/fs" "$d/root.fs"
printf 'prompt\nimage = /boot/vmlinuz\n    label = mine\n' > "$d/mine.conf"
printf 'prompt\nimage = /boot/vmlinuz\n    label = other\n' > "$d/other.conf"
printf 'prompt\nimage = /boot/missing\n    label = broken\n' > "$d/broken.conf"

# disk <name>: MBR, the root filesystem on partition 2 behind an empty one.
disk() {
    img="$d/$1.img"
    rm -f "${img:?}"; truncate -s 24M "$img"
    printf 'label: dos\nlabel-id: 0x11223344\nstart=2048, size=16384, type=83\nstart=18432, size=16384, type=83\n' |
        sfdisk -q "$img"
    dd if="$d/root.fs" of="$img" bs=512 seek=18432 conv=notrunc 2>/dev/null
    # What names partition 2 of it in the mount table.
    printf '30 1 8:2 / %s rw - ext4 /dev/..%s2 rw\n' "$d/target" "$img" > "$d/mounts"
}
bios() { # image arguments...
    img="$1"; shift
    "$dk" install-bios "$d/$img.img" --mountinfo "$d/mounts" --system-root "$d/target" --yes "$@" > "$d/out.txt" 2>&1
}
conf="$d/target/boot/dklilo.conf"

# refused <description> <image> <text> <arguments...>: nothing may change.
refused() {
    what="$1"; img="$2"; text="$3"; shift 3
    before=$(sum "$d/$img.img"); had=$( [ -e "$conf" ] && sum "$conf" || echo none)
    if bios "$img" "$@"; then bad "$what: installed"
    elif [ "$(sum "$d/$img.img")" != "$before" ]; then bad "$what: refused, but the disk changed"
    elif [ "$( [ -e "$conf" ] && sum "$conf" || echo none)" != "$had" ]; then bad "$what: refused, but the configuration changed"
    elif ! grep -qF -- "$text" "$d/out.txt"; then bad "$what: said: $(cat "$d/out.txt")"
    else echo "ok: refuses $what"; fi
}

if "$dk" --help > "$d/help.txt" 2>/dev/null && grep -qF -- "--replace-config" "$d/help.txt" &&
   [ "$(awk 'length > 80' "$d/help.txt" | wc -l)" -eq 0 ]; then
    echo "ok: --help describes the commands within 80 columns"
else bad "--help"; fi

disk a
refused "a configuration that doesn't pass the check" a "is not installed" --config "$d/broken.conf"
refused "a file that isn't there" a "cannot read" --config "$d/none.conf"
refused "--replace-config alone" a "Usage:" --replace-config
refused "--config with --config-partition" a "Usage:" --config "$d/mine.conf" --config-partition 2

if bios a --config "$d/mine.conf" && cmp -s "$conf" "$d/mine.conf" &&
   grep -qF "recorded as partition 2" "$d/out.txt"; then
    echo "ok: writes the configuration and records its partition"
else bad "install --config: $(cat "$d/out.txt")"; fi

disk a
if bios a --config "$d/mine.conf" && grep -qF "already the same" "$d/out.txt" && [ ! -e "$conf.old" ]; then
    echo "ok: leaves an identical configuration alone"
else bad "identical: $(cat "$d/out.txt")"; fi

disk a
refused "to replace a different configuration unasked" a "--replace-config" --config "$d/other.conf"
refused "to replace it with --force" a "--replace-config" --config "$d/other.conf" --force
if bios a --config "$d/other.conf" --replace-config && cmp -s "$conf" "$d/other.conf" &&
   cmp -s "$conf.old" "$d/mine.conf" && [ ! -e "$conf.dklilo-new" ]; then
    echo "ok: --replace-config replaces it and keeps the old one"
else bad "--replace-config: $(cat "$d/out.txt")"; fi

# Without --yes nothing is written until 'yes' is typed.
rm -f "${conf:?}" "${conf:?}.old"
disk a
if printf 'no\n' | "$dk" install-bios "$d/a.img" --mountinfo "$d/mounts" --system-root "$d/target" \
    --config "$d/mine.conf" > "$d/out.txt" 2>&1; then bad "'no' installed"
elif [ -e "$conf" ]; then bad "'no' still wrote the configuration"
elif ! grep -qF "write the configuration" "$d/out.txt"; then bad "the write isn't listed: $(cat "$d/out.txt")"
else echo "ok: lists the write and asks first"; fi

ln -s elsewhere "$conf"
refused "to replace a symlink" a "not an ordinary file" --config "$d/mine.conf" --replace-config
rm -f "${conf:?}"

# The system is on another disk than the one being installed to.
disk b; disk a
printf '30 1 8:2 / %s rw - ext4 /dev/..%s2 rw\n' "$d/target" "$d/a.img" > "$d/mounts"
refused "a configuration on another disk" b "not on" --config "$d/mine.conf"
printf '30 1 0:5 / %s rw - tmpfs tmpfs rw\n' "$d/target" > "$d/mounts"
refused "a destination with no device" a "no device" --config "$d/mine.conf"
: > "$d/mounts"
refused "a destination whose filesystem is unknown" a "cannot tell which filesystem" --config "$d/mine.conf"
# A directory in the middle of the filesystem, bind mounted as the root.
printf '30 1 8:2 /deep %s rw - ext4 /dev/..%s2 rw\n' "$d/target" "$d/a.img" > "$d/mounts"
refused "a place the loader doesn't look" a "does not look" --config "$d/mine.conf"

# ---- UEFI ----------------------------------------------------------------------
# GPT: an ESP and the root filesystem.
uefi_disk() { # files to put on the ESP, as mtools names
    truncate -s 8M "$d/esp.fs"; mkfs.vfat -F 12 "$d/esp.fs" >/dev/null
    for f in "$@"; do
        mmd -i "$d/esp.fs" ::/EFI ::/EFI/dklilo
        mcopy -i "$d/esp.fs" "$d/other.conf" "$f"
    done
    rm -f "${d:?}/u.img"; truncate -s 24M "$d/u.img"
    printf 'label: gpt\nstart=2048, size=16384, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B\nstart=18432, size=16384, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4\n' |
        sfdisk -q "$d/u.img"
    dd if="$d/esp.fs" of="$d/u.img" bs=512 seek=2048 conv=notrunc 2>/dev/null
    dd if="$d/root.fs" of="$d/u.img" bs=512 seek=18432 conv=notrunc 2>/dev/null
    rm -rf "${d:?}/esp"; mkdir -p "$d/esp"
    printf '30 1 8:2 / %s rw - ext4 /dev/..%s2 rw\n31 30 8:1 / %s rw - vfat /dev/..%s1 rw\n' \
        "$d/target" "$d/u.img" "$d/esp" "$d/u.img" > "$d/mounts"
}
uefi() {
    "$dk" install-uefi "$d/esp" --arch x64 --mountinfo "$d/mounts" --system-root "$d/target" \
        --entry-file "$d/entry" --yes "$@" > "$d/out.txt" 2>&1
}

uefi_disk; rm -f "${conf:?}"
if uefi --config "$d/mine.conf" && cmp -s "$conf" "$d/mine.conf" && [ -e "$d/esp/EFI/dklilo/dkliloX64.efi" ]; then
    echo "ok: install-uefi writes /boot/dklilo.conf"
else bad "install-uefi --config: $(cat "$d/out.txt")"; fi

# An ESP configuration wins, whether the ESP is mounted or not.
for how in mounted unmounted; do
    uefi_disk ::/EFI/dklilo/dklilo.conf; rm -f "${conf:?}" "${d:?}/entry"
    set --
    if [ $how = mounted ]; then
        mkdir -p "$d/esp/EFI/dklilo"; cp "$d/other.conf" "$d/esp/EFI/dklilo/dklilo.conf"
    else
        sed -i '/vfat/d' "$d/mounts"; set -- --device "$d/u.img1"
        cp "$d/u.img" "$d/u.img1" # names partition 1 of u.img for --device
    fi
    if uefi --config "$d/mine.conf" "$@"; then bad "$how: installed behind an ESP configuration"
    elif [ -e "$conf" ] || [ -e "$d/esp/EFI/dklilo/dkliloX64.efi" ] || [ -e "$d/entry" ]; then bad "$how: refused, but wrote something"
    elif ! grep -qF "would read /EFI/dklilo/dklilo.conf on partition 1" "$d/out.txt"; then bad "$how: ESP precedence: $(cat "$d/out.txt")"
    else echo "ok: refuses when a configuration on the $how ESP would be read instead"; fi
done

# Removable media carry theirs on the ESP, and their paths mean the ESP.
uefi_disk; rm -f "${conf:?}"
printf 'prompt\nother = /EFI/BOOT/BOOTX64.EFI\n    label = again\n' > "$d/usb.conf"
if uefi --removable --config "$d/usb.conf" && cmp -s "$d/esp/EFI/dklilo/dklilo.conf" "$d/usb.conf" && [ ! -e "$conf" ]; then
    echo "ok: --removable writes EFI/dklilo/dklilo.conf on the ESP"
else bad "--removable --config: $(cat "$d/out.txt")"; fi
uefi_disk; rm -rf "${d:?}/esp"; mkdir "$d/esp"
if uefi --removable --config "$d/mine.conf"; then bad "installed a configuration naming files the ESP hasn't got"
elif [ -n "$(ls -A "$d/esp")" ]; then bad "refused, but wrote to the ESP"
else echo "ok: --removable checks paths against the ESP"; fi

# LILO's `boot =` names the disk when none is given.
disk bootkey; rm -f "${conf:?}"
printf 'boot = %s\nprompt\nimage = /boot/vmlinuz\n    label = mine\n' "$d/bootkey.img" > "$d/boot.conf"
if "$dk" install-bios --config "$d/boot.conf" --mountinfo "$d/mounts" --system-root "$d/target" --yes > "$d/out.txt" 2>&1 &&
   grep -qF "from 'boot ='" "$d/out.txt" && cmp -s "$conf" "$d/boot.conf"; then
    echo "ok: install-bios --config takes the disk from boot ="
else bad "boot =: $(cat "$d/out.txt")"; fi
printf 'prompt\nimage = /boot/vmlinuz\n    label = mine\n' > "$d/noboot.conf"
if "$dk" install-bios --config "$d/noboot.conf" --mountinfo "$d/mounts" --system-root "$d/target" --yes > "$d/out.txt" 2>&1; then
    bad "installed with no disk and no boot ="
elif grep -qF "no 'boot =' line" "$d/out.txt"; then echo "ok: no disk and no boot = is refused"
else bad "no boot =: $(cat "$d/out.txt")"; fi

[ $failures -eq 0 ] || { echo "FAIL: $failures custom config case(s)"; exit 1; }
echo "PASS: a custom configuration is written where the loader will read it"
