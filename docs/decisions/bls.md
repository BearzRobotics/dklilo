# Reading Boot Loader Specification entries (`bls =`)

Decided 2026-12-17, while making Bazzite boot.

## Problem

Bazzite, like other ostree systems, installs each deployment's kernel and
initramfs under a path with a checksum in it
(`/ostree/default-<hash>/vmlinuz-...`), and the kernel command line needs an
`ostree=` argument that changes too. Both are written only into Boot Loader
Specification files in `/boot/loader/entries`. An `image =` entry is stale
after the first update, and the system can't be expected to run a dklilo hook:
its `/usr` is read-only and it may be another disk than dklilo's.

## Decision

A `bls =` entry names the directory; the loaders read it at every boot and
make one menu entry per file (`src/common/bls.zig`). Specification: UAPI Group
Boot Loader Specification, Type #1
(https://uapi-group.org/specifications/specs/boot_loader_specification/).

## Alternatives

- **Chainload the system's own loader** (`other = \EFI\fedora\shimx64.efi`).
  Needs no code, but is UEFI only, shows a second menu, and can't tell apart
  two disks with the same path.
- **Generate `image =` entries with `dklilo config`.** Goes stale at the
  next update.
- **A hook inside the other system** that rewrites `dklilo.conf`. Needs
  installing into an immutable system, on every such system.

## Consequences

- The menu depends on files dklilo doesn't write. They are not verified, as
  the configuration isn't (docs/secure-boot.md).
- `fsread` gained directory listing (`fs.Fs.list`).
- Version ordering is a simplification of the UAPI version format: digit runs
  by value, the rest byte by byte.
- Not read: `devicetree`, `efi`, boot counting, Type #2 (unified kernel
  images).
