# Verified configuration, boot options and initramfs

**Status: accepted, 2026-11-29: option A. Nothing here is built.** It still
rests on one untested assumption (see A), which is prototyped first; if that
fails, the choice is made again. Requirements are in SPEC.md 5.9.

## Problem

With Secure Boot on, the firmware verifies programs only. Whoever can write to
the disk can add `init=/bin/sh`, swap the initramfs, or remove `password =`,
and the signed loader obeys (docs/secure-boot.md). The menu's lock only stops
someone at the keyboard.

## What any design needs

- The configuration is verified before anything in it is believed, the
  password included.
- With protection on, there is **no fallback** to an unverified `dklilo.conf`:
  otherwise deleting the signed one turns protection off. For the same reason
  the switch can't be in an unsigned file.
- An initramfs is hashed in the memory it will be handed over from, after
  reading, so that a disk can't give one answer to the check and another to
  the kernel.

## Options

### A. A signed settings image (recommended)

`dklilo` packs the configuration and the SHA-256 of every initramfs it names
into a small EFI program, in sections of dklilo's own names. The user signs it
with `sbsign`, like the loader. The loader reads it into memory and gives it to
`LoadImage`: **the firmware** checks the signature. dklilo takes the sections
from the loaded image, never starts it, and unloads it. It then boots only
what those settings say, comparing each initramfs with its hash. Kernels are
checked by the firmware as now; their hashes can be listed too, which stops an
older signed kernel being swapped in.

- No signature or certificate code in the loader. The CA arrangement works and
  `dbx` applies because the firmware does the checking (both still to be tested
  for this image).
- Keeps the menu, several entries and ordinary kernel files.
- Every change to the configuration or an initramfs needs a new image, signed.
- Anything signed by **any** key in `db` with those section names would be
  accepted. Where vendors' keys stay in `db`, that trusts them not to sign
  such a thing.
- **Untested assumption:** that firmware lets a loader read the sections of an
  image it loaded and never started. This gets a prototype first.

### B. One signed file per entry (unified kernel image)

Kernel, initramfs and command line in one signed EFI program, started with
`other =`.

- The firmware verifies all three at once, with a stub other projects maintain.
- Alone it **does not meet the requirement**: `dklilo.conf` is still unsigned,
  so an added `image =` entry could start any signed bare kernel with any
  initramfs and command line. dklilo would also need a protected mode that
  refuses `image =` entries, and it still would not know which password to
  believe. An older signed image could be chosen too.
- **Untested with dklilo.** The tools to build one are not on the test machine
  (no systemd EFI stub), so nothing about it has been checked. Whether a stub
  ignores a command line passed from outside depends on the stub and version.

### C. dklilo checks detached signatures itself

A signature file beside `dklilo.conf`, checked against a certificate built
into the loader.

- Trusts exactly one certificate of the user's, whatever else is in `db`.
- Puts X.509 chain and signature checking in the loader: the most security
  code to get right. Revocation would be dklilo's job. The certificate has to
  be put into the loader before it is signed.

## Costs that apply to A (and mostly to C)

- **Where the signing key lives.** Distributions rebuild the initramfs on the
  machine at kernel updates. Each rebuild then needs signing, so either the
  signing key is on that machine, or updates wait for another one. The CA
  arrangement limits the damage: the machine holds a key that can be revoked,
  not the CA's. Anyone with root on a machine that holds it can sign anything.
- **Recovery.** A forgotten signing step means that machine doesn't boot with
  Secure Boot on. `dklilo check` should compare hashes and fail beforehand.
- **Boot time:** hashing the initramfs. Not measured.
- **Rollback.** An older settings image stays validly signed, with its older
  password and options. Refusing it needs a minimum version that an attacker
  can't lower: for example one written into the loader before it is signed
  (and then the older loader must be revoked too), or a TPM. Not proposed for
  the first version; it would be documented as a gap.
- **Not covered:** root filesystems, a live ISO's squashfs, the contents of an
  `iso =` file other than the kernel and initramfs read from it. `other =`
  programs stay verified by the firmware only.

## Recommendation

A, switched on **when the loader is signed**: `dklilo efi-loader
--require-signed-settings` marks the loader before signing, so the choice is
covered by the loader's signature. A loader so marked uses nothing but a
verified settings image, with Secure Boot on or off. Unmarked loaders behave as
in 0.0.6-rc.1, so existing setups don't stop booting on an update. The cost:
someone who forgets the option gets no protection, so the menu and
`install-uefi` should say which kind it is. A loader someone signed *without*
the mark stays trusted by the firmware, and has to be revoked to stop its
being put back.

Order of work: prototype the untested assumption under OVMF with the CA
arrangement; then the image builder and `check`; then the loader; each with
tests that change one byte and expect refusal. B can be tested separately.

## Decided

1. Option A.
2. Protection is chosen when the loader is signed.
3. The first version accepts older signed settings. This is a known gap.
4. People who change what boots sign it with their own key. Their firmware has
   to trust it: with only someone else's CA in `db`, their certificate has to
   be added to `db`. Everything any key in `db` signs is then trusted.

An initramfs is **not** required. The settings list a hash for each one the
configuration names, and an entry without `initrd` gets none.
