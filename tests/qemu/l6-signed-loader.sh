#!/bin/sh
# L6: signed UEFI loaders. The installer doesn't replace a signed loader with
# an unsigned one unless told to by name, installs a signed one given with
# --loader, and puts one on the live ISO. Works on temporary directories; needs
# no QEMU and no kernel.
#
# Skips (77) without sbsign, openssl or mtools.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
dk="$root/zig-out/bin/dklilo"
for tool in sbsign openssl mcopy sfdisk; do
    command -v $tool >/dev/null || { echo "SKIP: no $tool"; exit 77; }
done
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
failures=0
bad() { echo "FAIL: $*"; failures=$((failures + 1)); }
sum() { sha256sum "$1" | cut -d' ' -f1; }

openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test/" \
    -keyout "$d/db.key" -out "$d/db.crt" 2>/dev/null
sign() { sbsign --key "$d/db.key" --cert "$d/db.crt" --output "$2" "$1" >/dev/null 2>&1; }

"$dk" efi-loader --arch x64 "$d/unsigned.efi" >/dev/null || bad "efi-loader"
sign "$d/unsigned.efi" "$d/signed.efi"
before=$(sum "$d/signed.efi")
if "$dk" efi-loader --arch x64 "$d/signed.efi" >/dev/null 2>&1 || [ "$(sum "$d/signed.efi")" != "$before" ]; then
    bad "efi-loader overwrote a file without --force"
else echo "ok: efi-loader doesn't overwrite without --force"; fi

# accepts <description> <installed file> <expected file> <install-uefi arguments...>
accepts() {
    what="$1"; target="$2"; want="$3"; shift 3
    if ! "$dk" install-uefi --arch x64 --yes "$@" > "$d/out.txt" 2>&1; then bad "$what: $(tail -3 "$d/out.txt")"
    elif ! cmp -s "$target" "$want"; then bad "$what: the installed loader is not the expected one"
    else echo "ok: $what"; fi
}
# refuses <description> <file that must not change> <text in the output> <arguments...>
refuses() {
    what="$1"; target="$2"; text="$3"; shift 3
    before=$(sum "$target")
    if "$dk" install-uefi --arch x64 --yes "$@" > "$d/out.txt" 2>&1; then bad "$what: installed"
    elif [ "$(sum "$target")" != "$before" ]; then bad "$what: refused, but the loader changed"
    elif ! grep -qF -- "$text" "$d/out.txt"; then bad "$what: said: $(cat "$d/out.txt")"
    else echo "ok: refuses $what"; fi
}

# ---- removable media ---------------------------------------------------------
mkdir "$d/usb"
f="$d/usb/EFI/BOOT/BOOTX64.EFI"
accepts "installs a signed loader" "$f" "$d/signed.efi" --removable --loader "$d/signed.efi" "$d/usb"
grep -qF "(signed)" "$d/out.txt" || bad "the summary doesn't say the loader is signed"
refuses "the unsigned built-in loader over a signed one" "$f" "is signed, and the loader to be installed is not" \
    --removable "$d/usb"
refuses "it with --force too" "$f" "--replace-signed" --removable --force "$d/usb"
refuses "an unsigned --loader over a signed one" "$f" "--replace-signed" \
    --removable --loader "$d/unsigned.efi" "$d/usb"
accepts "replaces a signed loader with a signed one" "$f" "$d/signed.efi" --removable --loader "$d/signed.efi" "$d/usb"
accepts "replaces it with an unsigned one when told to" "$f" "$d/unsigned.efi" --removable --replace-signed "$d/usb"
grep -qF "WARNING: a signed loader is replaced" "$d/out.txt" || bad "--replace-signed gave no warning"
accepts "replaces unsigned with unsigned as before" "$f" "$d/unsigned.efi" --removable "$d/usb"

# Somebody else's signed loader: --force alone doesn't give up the signature.
sign "$root/zig-out/bin/fake-bootmgfw.efi" "$f.new" && mv "$f.new" "$f"
refuses "an unsigned loader over another system's signed one" "$f" "--replace-signed" --removable --force "$d/usb"

# ---- the installed system's own directory ------------------------------------
truncate -s 40M "$d/disk.img"
printf 'label: gpt\nstart=2048, size=67584, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B\n' | sfdisk -q "$d/disk.img"
cp "$d/disk.img" "$d/disk.img1" # names partition 1 of disk.img for --device
mkdir "$d/esp"
f="$d/esp/EFI/dklilo/dkliloX64.efi"
set -- --device "$d/disk.img1" --entry-file "$d/entry"
accepts "installs a signed loader with a boot entry" "$f" "$d/signed.efi" "$@" --loader "$d/signed.efi" "$d/esp"
rm -f "$d/entry"
refuses "an update that would unsign the installed loader" "$f" "--replace-signed" "$@" "$d/esp"
[ ! -e "$d/entry" ] || bad "the refused update still wrote the boot entry"

# ---- what --loader accepts ---------------------------------------------------
"$dk" efi-loader --arch aa64 "$d/aa64.efi" >/dev/null
echo "not a program" > "$d/text.efi"
refuses "a loader for another architecture" "$f" "is not for X64" "$@" --loader "$d/aa64.efi" "$d/esp"
refuses "a file that isn't an EFI program" "$f" "is not an EFI program" "$@" --loader "$d/text.efi" "$d/esp"
refuses "an EFI program that isn't dklilo" "$f" "is not a dklilo loader" "$@" \
    --loader "$root/zig-out/bin/fake-bootmgfw.efi" "$d/esp"
refuses "a missing --loader file" "$f" "cannot read" "$@" --loader "$d/none.efi" "$d/esp"

# ---- the live ISO ------------------------------------------------------------
mkdir "$d/iso" "$d/iso-bad"
if "$dk" mkiso-images --arch x64 --loader "$d/signed.efi" "$d/iso" > "$d/out.txt" 2>&1 &&
   mcopy -n -i "$d/iso/efiboot.img" ::/EFI/BOOT/BOOTX64.EFI "$d/from-iso.efi" &&
   cmp -s "$d/from-iso.efi" "$d/signed.efi" && grep -qF "is signed" "$d/out.txt"; then
    echo "ok: mkiso-images puts the signed loader in the EFI image"
else bad "mkiso-images --loader: $(cat "$d/out.txt")"; fi
if "$dk" mkiso-images --arch x64 --loader "$d/text.efi" "$d/iso-bad" > "$d/out.txt" 2>&1 ||
   [ -n "$(ls -A "$d/iso-bad")" ]; then
    bad "mkiso-images with an unusable --loader wrote something"
else echo "ok: mkiso-images writes nothing with an unusable --loader"; fi

[ $failures -eq 0 ] || { echo "FAIL: $failures signed-loader case(s)"; exit 1; }
echo "PASS: signed loaders are installed and kept"
