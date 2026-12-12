# Roadmap: LILO configuration compatibility

Goal: an existing `lilo.conf` loads in dklilo, every LILO key that means
something to dklilo works, and dklilo's own keys (`iso`, `subvol`,
`resolution`, ...) stay. Reference: the `lilo.conf(5)` page of LILO 24.2
(`original/lilo-24.2.tar.lz`). Only the documented behaviour is used; no LILO
code is copied (it is GPL, dklilo is MIT).

Method, for every batch: implement, add unit tests and QEMU tests, update
`docs/manpages/dklilo.conf.5.md`, commit, then start the next. One release
(0.0.7, with release candidates if a batch needs hardware) after the last.

0.0.6 is released first, from the current `main`.

## Batch 1: tolerance (done)

An old file loads. Nothing here changes how anything boots.

- A table of LILO keys that dklilo has no use for, accepted without error:
  `map`, `backup`, `force-backup`, `compact`, `install`, `fix-table`,
  `ignore-table`, `change-rules`, `lba32`, `linear`, `geometric`, `disk`,
  `disktab`, `bios-passes-dl`, `large-memory`, `static-BIOS-codes`,
  `suppress-boot-time-BIOS-data`, `noraid`, `raid-extra-boot`, `nodevcache`,
  `el-torito-bootable-CD`.
- `dklilo check` prints one line naming the ignored keys. The boot loader
  prints nothing.
- `bitmap` and `bmp-*` are reserved for the graphics menu (see the end):
  accepted, and `check` says they have no effect yet.
- Test: a real-world `lilo.conf` parses; unknown keys still fail.

## Batch 2: kernel command line (done)

Also: a trailing backslash joins lines, as in LILO. `vga` and `ramdisk` are
passed on the kernel command line (`vga=`, `ramdisk_size=`) rather than
written into the boot header.

- `delay` (same as `timeout`), `read-only`, `read-write`, `ramdisk`, `vga`
  (`normal`, `ext`, `ask`, a number), `literal`, `addappend`, `root=current`.
- `append`, `root`, `ramdisk`, `vga`, `read-only` and `read-write` given
  globally act as defaults for every entry.
- Test: QEMU boots that print `/proc/cmdline`, per key.

## Batch 3: menu behaviour (done)

Changed on the way: `lock` and `fallback` need to write a command line to the
disk, which dklilo never does, and `nokbdefault`, `nokbdisable`, `vmdefault`,
`vmwarn` and `vmdisable` depend on telling machines apart; they are accepted
and ignored, with their own line in `dklilo check`. LILO's `optional` means
"leave the entry out if its files are missing": here `dklilo check` only warns.

- `alias`, `lock`, `single-key`, `nokbdefault`, `vmdefault`, `fallback`,
  `mandatory`, `optional`, `bypass`, a global `restricted`, a per-entry
  `password`.
- Test: menu tests with scripted keys (BIOS and UEFI); password tests.

## Batch 4: how the text menu looks (done)

The border colour is parsed, but no border is drawn yet.

- `message` (a text file shown above the menu), `menu-title`, `menu-scheme`
  (colours), on BIOS, UEFI and serial.
- Test: screen captures from QEMU; a serial run must stay readable.

## Batch 5: installer keys (done)

`verbose` and `install=` are ignored (dklilo's tools already say what they do,
and it has one menu). `boot=` is used by `install-bios --config` only.

- `boot=` as the default target of `dklilo install-bios`, `verbose`,
  `nowarn`, `unattended`, `install=` (`text` and `menu` only).
- Test: installer tests in the chroot VM.

## Batch 6: BIOS chainloading (done)

Implemented: `boot-as`, `master-boot`, `map-drive`/`to`, with an int 13h hook
in the last kilobyte of conventional memory (QEMU test with two disks; no real
hardware yet). `loader`, `table` and `unsafe` are ignored, `change` and its
rules are unsupported (they rewrite partition tables).

The riskiest batch: these touch boot sectors and drive numbers.

- `loader`, `table`, `change`, `boot-as`, `master-boot`, `map-drive`,
  `unsafe`, `nokbdisable`; read LILO's page on `vmwarn` and `vmdisable`
  before deciding about them.
- Test: QEMU with two disks (Windows-style boot sector on the second);
  hardware test by the maintainer before release.

## Adding kernels to an existing configuration (done)

`dklilo config --add-missing` (0.0.7-rc.3): appends entries for new kernels and
the `.old` previous kernel, leaving the rest of the file unchanged. Not done:
the loader leaving out an `optional` entry whose files are missing, and
`config` listing `.old` kernels in a first configuration.

`--label-style=versioned` (0.0.7-rc.4) names entries `NAME VERSION` (NAME from
os-release or `--os-name`) instead of `linux` and `linux-VERSION`; `plain` stays the
default, so existing callers see no change.

## Release

Update the README and the compatibility section of `dklilo.conf.5.md` to
list what is supported, ignored and reserved; run the whole suite and
`tests/package-files.sh`; release candidate, hardware test, then 0.0.7.

## Graphics menu (UEFI part done)

`bitmap`, `bmp-colors`, `bmp-table`, `bmp-timer`, `bmp-retain`. UEFI first,
on the graphics output protocol that `resolution` already uses; BIOS needs
VESA, a separate piece of work. Design sketch: `docs/graphics-menu-design.md`.
