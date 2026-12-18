# Secure Boot with your own keys

dklilo works with UEFI Secure Boot when you sign it, and the kernels it
starts, with keys your firmware trusts. It is not signed by Microsoft or by
anyone else, and it doesn't use shim or MOK. BIOS booting has no Secure Boot.

**Read [what it does not protect](#what-secure-boot-does-not-protect-here)
before relying on it.** The configuration, the kernel command line and the
initramfs are not verified by anything.

## What is checked

| Image | Checked by |
|---|---|
| The dklilo loader | the firmware, before it runs |
| Each Linux kernel (also from a `iso =` entry or typed by hand) | the firmware, inside the `LoadImage` call dklilo makes |
| Each chainloaded EFI program, Windows Boot Manager included | the firmware, inside `LoadImage` |
| `dklilo.conf`, the command line, the initramfs, root filesystems | **nothing** |

dklilo verifies no signature itself and has no way to start an image the
firmware refuses. For a refused image it says:

```
LoadImage failed for /boot/vmlinuz: access_denied (status 0x800000000000000f)
Secure Boot is on and the firmware refused this image. It is unsigned,
signed with a key the firmware doesn't trust, or forbidden by it (dbx).
Sign it with a key in the firmware's db, or add its key there.
dklilo will not start it any other way.
```

(Depending on the firmware the status is `access_denied` or
`security_violation`.) If the firmware refuses the loader itself, dklilo never
runs and only the firmware can say so.

## What changes at the menu

dklilo reads the firmware's `SecureBoot` variable. Only a value of 0, or no
such variable, counts as off: if the variable can't be read or makes no sense,
dklilo behaves as with Secure Boot on. It also reads `SetupMode`: the text
menu's title ends in `(Setup Mode)` while the firmware has no platform key
enrolled, which changes nothing else (a firmware in Setup Mode reports Secure
Boot off). The graphics menu (`bitmap`) shows neither. With Secure Boot on,
the menu's title ends in `(Secure Boot)` and:

| | Without a `password` line | With one |
|---|---|---|
| Booting an entry as written, including the countdown | allowed | allowed |
| `e`, editing any entry's command line | refused | needs the password (`restricted` or not) |
| `m`, booting by hand from the menu | refused | needs the password |
| No entries in the configuration | back to the firmware | the password, then the manual prompt |
| No configuration, or one that can't be read or parsed | back to the firmware | not applicable: there is no usable password |

So **a broken `dklilo.conf` leaves no prompt to recover from** with Secure
Boot on. Keep another way to boot: a rescue stick whose loader and kernel are
signed with your key, or access to the firmware setup to turn Secure Boot off.
Run `dklilo check` after every change. On a machine with Secure Boot on, it
fails (status 1) on a configuration with no global `password` line; installing
with `--config` only warns.

## Setting it up

You need `openssl` and `sbsign` (package `sbsigntool` or `sbsigntools`).

### 1. Make a key

```sh
openssl req -new -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
    -subj "/CN=my boot signing key/" -keyout db.key -out db.crt
openssl x509 -in db.crt -outform DER -out db.cer   # the form firmware setups take
```

Whoever has `db.key` can sign anything your machine will boot. Keep it off the
machine if you can, and never on the ESP or a live image.

#### Or: a certificate authority and a separate signing key

The firmware can instead be given only a certificate authority (CA). Files are
signed with another key, whose certificate the CA issued and the firmware never
sees. The CA's private key can then stay offline, and a new signing key needs
no change to the firmware.

```sh
openssl req -new -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
    -subj "/CN=my boot CA/" -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign" -keyout ca.key -out ca.crt
openssl req -new -newkey rsa:2048 -nodes -subj "/CN=my boot signer/" \
    -keyout signer.key -out signer.csr
printf '%s\n' 'basicConstraints=critical,CA:FALSE' \
    'keyUsage=critical,digitalSignature' 'extendedKeyUsage=codeSigning' > signer.ext
openssl x509 -req -in signer.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -days 730 -sha256 -extfile signer.ext -out signer.crt
openssl x509 -in ca.crt -outform DER -out ca.cer
```

Enrol **`ca.cer` only**, and wherever the steps below say `db.key` and
`db.crt`, use `signer.key` and `signer.crt`. Tested under OVMF
(`tests/qemu/l13-secureboot-ca.sh`), with a signing certificate issued directly
by the CA; with an intermediate between them it has not been tried. What other
firmware does with an expired signing certificate has not been looked into.
Revoking a signing key means adding it to `dbx`; that has not been tested.

### 2. Enrol the certificate in the firmware

The firmware's `db` has to hold your certificate. How to do that differs from
one firmware to the next (usually "custom" or "expert" Secure Boot keys in the
setup program, loading `db.cer` from a FAT drive). Replacing all keys (PK,
KEK and db) rather than adding to `db` also removes the vendors' and
Microsoft's. Then **Windows and anything else signed only by them stops
booting**, and some machines need Microsoft's keys to run their own firmware
add-ons, without which they may not show a picture. Know how your machine
restores its factory keys before you change them.

### 3. Sign the loader and install it

```sh
dklilo efi-loader --arch x64 dkliloX64.efi
sbsign --key db.key --cert db.crt --output dkliloX64.signed.efi dkliloX64.efi
dklilo install-uefi /boot/efi --loader dkliloX64.signed.efi
```

(`--removable` works the same way, for a USB stick.)

**After updating dklilo, do all of step 3 again.** `install-uefi` will not
replace a signed loader with an unsigned one: it stops, writes nothing, and
exits with status 1, whether or not `--yes` or `--force` was given. Only
`--replace-signed` allows it. A script that runs `install-uefi` after an
update therefore fails loudly instead of leaving a machine that no longer
starts. "Signed" means that the file carries a signature; the installer does
not check whose, so it can't tell you that a new signature uses a key your
firmware trusts.

### 4. Sign every kernel

```sh
sbsign --key db.key --cert db.crt --output /boot/vmlinuz.signed /boot/vmlinuz
```

Point `image =` at the signed file (or write the output over the kernel).
Do this after every kernel update, before you reboot: a package manager that
installs a new kernel installs it unsigned, or signed with its own key. A
kernel your distribution signed boots only if the distribution's certificate
is in your `db`. `sbverify --cert db.crt FILE` checks a signature of yours.
`dklilo check` does **not** check signatures.

#### A distribution's own certificate (Bazzite)

A distribution that uses shim may have its certificate enrolled only in MOK,
shim's key list. The firmware does not read MOK, and dklilo does not use shim,
so add the certificate to `db`, the same way as your own. Bazzite's kernel is
signed by Universal Blue, and an installed Bazzite has the certificate in the
form firmware setups take:

```sh
sudo cp /etc/pki/akmods/certs/akmods-ublue.der /boot/efi/ublue.der
```

Then load `ublue.der` into `db` in the firmware's setup program, **adding** to
`db`, not replacing it. The kernel then needs no signing by you, updates
included, for as long as Bazzite signs with that key. You still sign the
dklilo loader (step 3). From then on the firmware also starts anything else
signed with Universal Blue's key.

Tested under OVMF: Bazzite's kernel 7.3.9-ogc1.1.fc45 was refused, and with
this certificate added to `db` it started. Not tried: a firmware setup program
on real hardware, or Bazzite's kernel modules (such as NVIDIA's) afterwards.

### 5. Turn Secure Boot on

Check that the menu says `(Secure Boot)`, and that each entry you need boots.

## Live ISO

Sign the loader as in step 3 and give it to `mkiso-images`, which puts it in
`efiboot.img`:

```sh
dklilo mkiso-images img/ --loader dkliloX64.signed.efi
```

Sign the kernel in the ISO tree too, then run `xorriso` and `dklilo
isohybrid` as usual (see the README). Sign beforehand, on a machine that holds
the key: the image build then needs only the signed files. The ISO boots with
Secure Boot only on machines whose firmware has your certificate.

## Testing on real hardware

So far this has run only under QEMU. On a real machine:

1. Before changing any key, find out how its firmware restores the factory
   keys, and have a way in if dklilo or your signing doesn't work (turning
   Secure Boot off is the simplest).
2. With Secure Boot **off**, boot the stick or installed system several times
   from cold. Note any line starting `disk N: reading`, and any `LoadImage
   failed` or `StartImage failed` line, with its status. A photograph of the
   screen will do: if any read failed, dklilo shows the last one again for
   5 seconds before starting the kernel. Note too whether the failure came before the dklilo menu
   or `Loading ...` appeared: then it happened below dklilo.
3. Make a key, add its certificate to `db`, sign the loader and a kernel, and
   turn Secure Boot on. Adding to `db`, keeping the vendor's keys, is the
   less risky choice for a first test.
4. Check that the menu says `(Secure Boot)`, that the signed kernel boots,
   that an unsigned one is refused with the explanation above, and that `e`
   and `m` behave as in the table.
5. Install again without `--loader` and check that it is refused.

## Architectures

| Loader | `sbsign` | Booted with Secure Boot |
|---|---|---|
| `dkliloX64.efi` | signs, `sbverify` accepts | yes, QEMU with OVMF |
| `dkliloAA64.efi` | signs, `sbverify` accepts | not tried |
| `dkliloRISCV64.efi` | signs, `sbverify` accepts | not tried |
| `dkliloARM.efi` | **rejected**: `Invalid PE header magic` | not tried |

`sbsigntool` 0.9.4 doesn't accept the 32-bit ARM (Thumb-2) machine type: the
same file with only that field changed signs. Another signing tool may work;
none has been tried. Nothing here has been tried on real hardware.

## What Secure Boot does not protect here

Secure Boot here means only this: **the EFI programs that run were signed by a
key the firmware trusts.** It says nothing about what they are told to do.

| Not verified | What someone who can change it can do |
|---|---|
| `dklilo.conf` | Choose any trusted kernel, any initramfs and any command line. Remove `password =` or replace it with their own. |
| The kernel command line | For example `init=/bin/sh`: a root shell, with no password. It can also turn off kernel protections. |
| The initramfs | Run any program as root, before the real system starts. It can capture disk encryption passwords. |
| Root filesystems, a live ISO's squashfs, an `iso =` file (apart from the kernel in it) | Replace the whole system. |

All of these sit on ordinary disks or media. So:

- **The password protects against someone at the keyboard, not someone who can
  write to the disk.** Whoever can mount the disk, from another system or by
  taking it out, can rewrite the configuration. Its hash is also readable
  there and can be guessed at offline.
- **Someone with write access to the ESP, `/boot` or the live medium controls
  the machine**, with Secure Boot on and the menu still saying so.
- Secure Boot with dklilo is **not** a verified boot chain and does not
  protect the machine against physical tampering. It does not make disk
  encryption safe from an altered initramfs. If you need the initramfs and
  command line covered, use a signed unified kernel image, which dklilo can
  chainload with `other =` (not tested; the firmware then verifies the image
  as a whole, and the kernel's stub decides whether it takes a command line
  from outside).

Also:

- **Every image your key signed stays trusted**, old kernels with known holes
  included. dklilo keeps no revocation list and no minimum version (and has
  no SBAT section); revoking means adding to the firmware's `dbx`. The same
  goes for every other key in `db`.
- **Signing dklilo puts it in your trust chain.** It reads filesystems, which
  nothing has verified, so a bug in one of its readers could be used to run
  other code. The loader is built with safety checks on; it has not had a
  security audit.
- dklilo looks for its configuration on the disk it started from, and **on
  other disks if that one has none**, a plugged-in stick for example.
- What the kernel enforces after it starts (lockdown, module signatures) is
  the kernel's own configuration. dklilo neither turns it on nor checks it.
- Anyone who can enter the firmware setup can turn Secure Boot off or change
  the keys. Set a setup password if that matters.
