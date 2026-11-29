#!/bin/sh
# Makes throwaway Secure Boot keys for a test, in the two-key arrangement: the
# firmware's db holds only a certificate authority, and boot files are signed
# with a separate key whose certificate that authority issued.
#
# Usage: make-secureboot-keys.sh <empty directory>
# Leaves in it:
#   signer.key signer.crt   what boot files are signed with (not in db)
#   ca.key ca.crt           the authority: the only certificate in db
#   PK.* KEK.*              the platform and key-exchange keys
#   db.auth KEK.auth PK.auth  signed variable updates (tests/fake/enroll.zig)
# Needs openssl and python3.
set -eu
d="$1"
quiet() { "$@" > "$d/openssl.log" 2>&1 || { cat "$d/openssl.log" >&2; exit 1; }; }
self_signed() { # name subject [extensions...]
    n="$1"; subject="$2"; shift 2
    quiet openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -sha256 -subj "$subject" \
        "$@" -keyout "$d/$n.key" -out "$d/$n.crt"
}
self_signed PK "/CN=dklilo test PK/"
self_signed KEK "/CN=dklilo test KEK/"
self_signed ca "/CN=dklilo test CA/" -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign"
quiet openssl req -new -newkey rsa:2048 -nodes -subj "/CN=dklilo test signer/" \
    -keyout "$d/signer.key" -out "$d/signer.csr"
printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n' > "$d/signer.ext"
quiet openssl x509 -req -in "$d/signer.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -set_serial 2 \
    -days 2 -sha256 -extfile "$d/signer.ext" -out "$d/signer.crt"
for n in PK KEK ca; do quiet openssl x509 -in "$d/$n.crt" -outform DER -out "$d/$n.der"; done

# auth <variable> <GUID> <certificate> <signing key name>
# An EFI_VARIABLE_AUTHENTICATION_2 update that sets the variable to a
# signature list holding that one certificate (UEFI 2.10, sections 8.2.2 and
# 32.4.1).
auth() {
    python3 -I - "$d" "$@" <<'PY'
import struct, subprocess, sys, uuid
d, name, guid, cert, signer = sys.argv[1:]
X509 = uuid.UUID("a5c059a1-94e4-4aa7-87b5-ab155c2bf072").bytes_le
PKCS7 = uuid.UUID("4aafd29d-68df-49ee-8aa9-347d375665a7").bytes_le
owner = uuid.UUID(int=1).bytes_le
der = open(f"{d}/{cert}.der", "rb").read()
data = X509 + struct.pack("<III", 28 + 16 + len(der), 0, 16 + len(der)) + owner + der
# EFI_TIME: 2026-01-01, with the fields that must be zero left zero.
time = struct.pack("<HBBBBBBIhBB", 2026, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0)
attributes = struct.pack("<I", 0x27)
signed = name.encode("utf-16-le") + uuid.UUID(guid).bytes_le + attributes + time + data
open(f"{d}/{name}.tbs", "wb").write(signed)
sig = subprocess.run(["openssl", "smime", "-sign", "-binary", "-noattr", "-md", "sha256",
    "-signer", f"{d}/{signer}.crt", "-inkey", f"{d}/{signer}.key",
    "-in", f"{d}/{name}.tbs", "-outform", "DER"], check=True, capture_output=True).stdout
header = struct.pack("<IHH", 24 + len(sig), 0x0200, 0x0EF1) + PKCS7
open(f"{d}/{name}.auth", "wb").write(time + header + sig + data)
PY
}
global=8be4df61-93ca-11d2-aa0d-00e098032b8c
auth PK $global PK PK
auth KEK $global KEK PK
auth db d719b2cb-3d3a-4596-a3bc-dad00e67656f ca KEK
