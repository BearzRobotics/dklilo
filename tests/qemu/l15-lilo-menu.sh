#!/bin/sh
# L15: LILO's menu keys on the BIOS loader, over the serial console: `message`
# is shown above the menu, `menu-title` replaces the name, `menu-scheme`
# colours the screen (as ANSI colours on the serial line), and `single-key`
# boots an entry by its first letter.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
printf 'Welcome to the test machine\r\n\f\tsecond line\n' > "$d/message.txt"
cat > "$d/dklilo.conf" <<'C'
prompt
timeout = 600
single-key
message = /boot/message.txt
menu-title = "John's Computer"
menu-scheme = Wm
image = /boot/vmlinuz
    label = alpha
    append = "console=ttyS0 quiet"
    initrd = /boot/initrd1.img
image = /boot/vmlinuz
    label = zulu
    append = "console=ttyS0 quiet dkl=zulu"
    initrd = /boot/initrd1.img
C
rc=0; MESSAGE_FILE="$d/message.txt" "$here/make-bios-disk.sh" "$d/disk.img" "$d/dklilo.conf" || rc=$?
[ $rc -eq 77 ] && exit 77
[ $rc -eq 0 ] || exit $rc
: > "$d/serial.txt"
(
    i=0
    while [ $i -lt 60 ]; do
        grep -qa "Booting in" "$d/serial.txt" 2>/dev/null && break
        sleep 1; i=$((i+1))
    done
    sleep 1
    printf 'z'            # single-key: the entry starting with z
    sleep 40
) | timeout 120 qemu-system-x86_64 -m 1024 -display none -no-reboot \
    -drive format=raw,file="$d/disk.img" -serial mon:stdio > "$d/serial.txt" 2>&1 || true
fail=0
for want in "Welcome to the test machine" "second line" "John's Computer" "dkl=zulu" "DKLILO-DONE"; do
    grep -aqF -- "$want" "$d/serial.txt" || { echo "missing: $want"; fail=1; }
done
# Intense white on magenta: ANSI bright, white foreground, magenta background.
grep -aqF -- "$(printf '\033[0;1;37;45m')" "$d/serial.txt" || { echo "missing: the scheme's colours"; fail=1; }
grep -aqF -- "dklilo boot menu" "$d/serial.txt" && { echo "the default title was shown"; fail=1; }
if [ $fail -eq 0 ]; then echo "PASS: message, menu-title, menu-scheme and single-key on the BIOS loader"
else echo "FAIL; serial tail:"; tail -c 1800 "$d/serial.txt" | cat -v | tail -30; exit 1; fi
