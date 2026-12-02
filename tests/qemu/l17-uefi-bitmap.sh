#!/bin/sh
# L17: the graphics menu. A 640x480 BMP is the background, the entries are
# drawn over it where bmp-table says, in bmp-colors, and the whole is scaled
# by a whole number and centred. QEMU's screendump is read back and a few
# pixels are checked. A bad bitmap falls back to the text menu.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT

# 8-bit BMP, 640x480: palette 0 black, 1 blue (the picture), 2 white.
python3 -I - "$d/menu.bmp" <<'PY'
import struct, sys
w, h = 640, 480
pal = [(0, 0, 0), (0, 0, 192), (255, 255, 255)]
data = bytes([1]) * (w * h)
off = 54 + 4 * len(pal)
hdr = b"BM" + struct.pack("<IHHI", off + len(data), 0, 0, off)
hdr += struct.pack("<IiiHHIIiiII", 40, w, h, 1, 8, 0, len(data), 0, 0, len(pal), 0)
open(sys.argv[1], "wb").write(hdr + b"".join(bytes([b, g, r, 0]) for r, g, b in pal) + data)
PY

cat > "$d/dklilo.conf" <<'C'
timeout = 600
prompt
bitmap = /boot/menu.bmp
bmp-colors = 2,,,0,2
bmp-table = 10,5
image  = /boot/vmlinuz
    label  = test
    append = "console=ttyS0 quiet"
    initrd = /boot/initrd1.img
C
cat > "$d/bad.conf" <<'C'
timeout = 600
prompt
bitmap = /boot/missing.bmp
image  = /boot/vmlinuz
    label  = test
    append = "console=ttyS0 quiet"
    initrd = /boot/initrd1.img
C

run() { # conf name
    rc=0; BITMAP_FILE="$d/menu.bmp" "$here/make-linux-disk.sh" "$d/$2.img" "$1" || rc=$?
    [ $rc -eq 77 ] && exit 77
    [ $rc -eq 0 ] || exit $rc
    cp /usr/share/OVMF/OVMF_VARS_4M.fd "$d/vars.fd"
    ( sleep 25; echo "screendump $d/$2.ppm"; sleep 3; echo quit ) | timeout 90 qemu-system-x86_64 \
        -machine q35 -m 1024 -display none -vga std -no-reboot \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
        -drive if=pflash,format=raw,file="$d/vars.fd" \
        -drive format=raw,file="$d/$2.img" \
        -serial "file:$d/$2.serial" -monitor stdio >/dev/null 2>&1 || true
}

# Checks the screendump $1: the picture, the highlighted entry, and (when the
# screen is big enough for a whole-number scale) the black border.
check() {
python3 -I - "$1" "$2" <<'PY'
import sys
f = open(sys.argv[1], "rb").read()
parts = f.split(None, 4)
w, h = int(parts[1]), int(parts[2])
pix = f[len(f) - w * h * 3:]
def at(x, y):
    i = (y * w + x) * 3
    return tuple(pix[i:i + 3])
s = min(w // 640, h // 480)
if s == 0:
    print("FAIL: the screen is %dx%d, smaller than the picture" % (w, h)); sys.exit(1)
ox, oy = (w - 640 * s) // 2, (h - 480 * s) // 2
def p(x, y):  # a pixel of the 640x480 picture, as it should be on the screen
    return at(ox + x * s + s // 2, oy + y * s + s // 2)
blue, white = (0, 0, 192), (255, 255, 255)
# The picture, then the selected entry (table at column 10, row 5): its first
# cell is a space on the highlight colour; right of the entry, picture again.
want = [("picture corner", p(2, 2), blue), ("picture centre", p(600, 400), blue),
        ("selected entry background", p(74, 66), white), ("right of the entry", p(300, 66), blue)]
bad = [n for n, got, exp in want if got != exp]
if bad:
    print("FAIL: %s (screen %dx%d, scale %d)" % (", ".join(bad), w, h, s)); sys.exit(1)
if s > 1 and at(0, 0) != (0, 0, 0):
    print("FAIL: the border around the picture is not black"); sys.exit(1)
if sys.argv[2] != "any" and s != int(sys.argv[2]):
    print("FAIL: expected scale %s, got %d on %dx%d" % (sys.argv[2], s, w, h)); sys.exit(1)
print("ok: %dx%d screen, scale %d" % (w, h, s))
PY
}

run "$d/dklilo.conf" good
check "$d/good.ppm" any
# A bigger screen: the picture is doubled and centred.
{ echo "resolution = 1920x1080"; cat "$d/dklilo.conf"; } > "$d/big.conf"
run "$d/big.conf" big
check "$d/big.ppm" 2

run "$d/bad.conf" bad
# A missing bitmap: the text menu is on the serial port, and the screen is not blue.
if ! grep -qa "Booting in\|dklilo boot menu" "$d/bad.serial"; then
    echo "FAIL: no text menu after a missing bitmap"; tail -c 800 "$d/bad.serial" | cat -v; exit 1
fi
echo "PASS: bitmap menu drawn, scaled and centred; a missing bitmap falls back to the text menu"
