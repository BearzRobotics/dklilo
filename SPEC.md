# dklilo — Specification

Status: **Draft v0.7** (what is built and tested is in section 9 and 9a; known
defects are in [docs/bugs](docs/bugs/README.md)). Anything marked **OPEN** is an undecided question.
Resolve it here before writing code that depends on it.

---

## 1. Vision

A modern LILO: a small, understandable boot loader with LILO's simple
configuration file, written in Zig, that boots Linux and Windows on both BIOS
and UEFI machines.

LILO was loved because it was simple and hated because it was fragile. Its
fragility came from one design choice: it never read a filesystem. The
installer recorded the disk block numbers of each kernel in a map file, so
every kernel update, file move or defragment silently broke booting until
`lilo` was run again. dklilo keeps LILO's simplicity and drops that design.
It reads ext2/3/4, btrfs and FAT itself at boot time, so the configuration
and kernels can change freely without reinstalling anything.

```
# /boot/dklilo.conf
timeout = 50                     # tenths of a second, as in LILO
default = dkrescue
serial  = 0,115200

image   = /boot/vmlinuz-6.19-dkrescue
    label  = dkrescue
    root   = PARTUUID=4a6f8c21-02
    append = "ro quiet"

image   = /boot/vmlinuz-6.19-dkrescue
    label  = dkrescue-safe
    root   = PARTUUID=4a6f8c21-02
    append = "ro nomodeset"

other   = windows                # finds Windows automatically
    label  = Windows
```

### 1.1 Relationship to LILO

- The original LILO 24.2 source and Slackware's patches (in `original/`) are
  **reference material**, not a code base. dklilo is a new implementation.
  LILO's behaviour and configuration syntax are the model; its code is not
  ported.
- The configuration file keeps LILO's syntax and keyword names wherever the
  meaning is unchanged, so a LILO user can read it immediately.
- Slackware's NVMe and `/dev/disk/by-id` (with colons) patches show what
  real systems need from the installer's device handling. Both are
  requirements here (see 5.6).

## 2. Goals and non-goals

### Goals (v1)

- Boots Linux on **BIOS** (MBR and GPT disks) and **UEFI** (x86_64).
- Reads kernels, initramfs files and its own configuration from **ext2/3/4,
  btrfs and FAT** at boot time. No block maps, no reinstall after a kernel
  update.
- **Boots Windows**: by chainloading Windows Boot Manager on UEFI, and by
  chainloading the Windows partition's boot sector on BIOS.
- A text menu with a timeout, a default entry, and a line editor for
  changing the kernel command line at boot.
- Works over a **serial console** as well as the screen.
- Boots the DKRescue **hybrid ISO** from DVD and USB on both firmware types.
- Written in Zig 0.17.1, with no C and no separate assembler (see 3.1).

### Non-goals (v1)

These are explicitly out of scope. Adding any of them requires changing this
spec first.

- **Secure Boot through Microsoft's keys, shim or MOK.** (Secure Boot with the
  user's own keys is supported, see 5.8; verifying the configuration, boot
  options and initramfs is planned, see 5.9.)
- **Themes, loadable fonts, mouse support, and a graphics menu on BIOS.**
  (The UEFI BMP menu, milestone L11, is built.)
- **Encrypted `/boot`** (LUKS) and `/boot` on **LVM or software RAID**. The
  kernel and initramfs must be on a plain partition.
- **btrfs RAID5/6 and RAID0** for the filesystem holding the kernel. Single,
  DUP and RAID1 are supported (see 5.4).
- **Reading NTFS or XFS.** Windows is booted by chainloading, which doesn't
  need NTFS.
- **Network boot**, **Multiboot**, **32-bit (i386) kernels**, and
  BIOS on anything but x86. (UEFI on x86_64, AArch64, 32-bit ARM and RISC-V 64 is supported, see docs/zig-uefi-targets.md.)

## 3. Stack

| Layer | Choice |
|---|---|
| Language | Zig **0.17.1**, pinned in `build.zig.zon` |
| BIOS stage 1 | 16-bit real-mode code as global `asm` blocks in `.zig` files |
| BIOS stage 2 | Zig, `x86-freestanding`, 32-bit protected mode |
| UEFI loader | Zig, `x86_64-uefi`, using `std.os.uefi` |
| Installer and tools | Zig, `x86_64-linux-none`, static, no libc |
| Decompression | `std.compress.flate` (zlib), `std.compress.zstd`, and dklilo's own LZO decoder |
| Dependencies | None |
| License | MIT (see `LICENSE`) |

### 3.1 What "pure Zig" means here

Everything is Zig source built by `zig build`, with no C files and no
external assembler. One part can't be ordinary Zig: the BIOS starts the
machine in 16-bit real mode, and Zig doesn't generate 16-bit code. So:

- **Stage 1** (the 440 bytes in the MBR) and the **real-mode trampoline**
  that stage 2 uses to call BIOS services are written as `.code16` assembly
  inside `comptime { asm(...); }` blocks in `.zig` files. Zig's built-in
  assembler handles them.
- Everything else (the filesystems, configuration, menu, and both Linux boot
  protocols) is ordinary Zig, shared between the BIOS and UEFI builds.

Every assembly block carries a comment explaining what each instruction
sequence is for, under the same documentation standard as the rest of the
code (see 8).

## 4. Architecture

### 4.1 Build artifacts

| Artifact | What it is |
|---|---|
| `stage1.bin` | 440-byte MBR boot code (BIOS) |
| `stage2.bin` | BIOS loader, a flat binary, loaded by stage 1 |
| `dkliloX64.efi`, `dkliloAA64.efi`, `dkliloARM.efi`, `dkliloRISCV64.efi` | UEFI loaders (PE applications), one per architecture, built from the same source |
| `eltorito.bin` | BIOS boot image for the ISO (stage 2 with a CD-specific start) |
| `dklilo` | The installer and checking tool, run under Linux |

### 4.2 Shared modules

The same code runs in the loaders and in the Linux tool. That's what makes it
testable: the filesystem readers are exercised against disk images in
ordinary unit tests long before they run on bare metal.

| Module | Job |
|---|---|
| `blockdev` | One interface: read N sectors at LBA. Backed by BIOS `int 13h`, UEFI `BlockIo`, or a file under Linux. |
| `part` | MBR (including extended partitions) and GPT parsing. |
| `devio` | Presents a `BlockDev` to the readers as a `std.Io` (see docs/std-io-freestanding.md). |
| `fsread` (package in `deps/fsread`) | Read-only ext4, btrfs, FAT and ISO 9660 readers, `crc`, and LZO for btrfs; they read through `std.Io` (5.4). |
| `config` | Parser for `dklilo.conf` (5.2). |
| `menu` | The menu and command-line editor, drawn through a small console interface. |
| `console` | Screen and serial output, keyboard and serial input, behind one interface. |
| `linux/bootparams` | The x86 Linux boot protocol structures (5.5). |

### 4.3 Boot flow

**BIOS:**

1. The firmware loads the MBR to `0x7C00`. Stage 1 loads stage 2 using a
   short list of LBAs the installer wrote into it (stage 2's own location
   is the only block list dklilo keeps).
2. Stage 2 switches to 32-bit protected mode. When it needs the BIOS (disk
   reads, memory map, keyboard, video), it drops briefly to real mode
   through the trampoline.
3. Stage 2 finds the partition holding `dklilo.conf`, reads it, and shows
   the menu.
4. For Linux: it loads the kernel and initramfs, fills in `boot_params`,
   and jumps to the kernel's 32-bit entry point (5.5).
   For Windows: it loads the target partition's boot sector to `0x7C00` and
   jumps to it in real mode, with `DL` set to the drive number.

**UEFI:**

1. The firmware runs `dkliloX64.efi` from the EFI System Partition.
2. It finds `dklilo.conf` (5.3) and shows the menu.
3. For Linux: it reads the kernel with dklilo's own filesystem code through
   `BlockIo`, starts it as an EFI application with `LoadImage`/`StartImage`
   (the kernel's EFI stub), passes the command line as load options, and
   provides the initramfs through the `LINUX_EFI_INITRD_MEDIA` `LoadFile2`
   protocol (5.5).
   For Windows: it starts `\EFI\Microsoft\Boot\bootmgfw.efi` from the ESP
   with `LoadImage`/`StartImage`.

## 5. Behaviour

### 5.1 Size limits

| Artifact | Limit | Why |
|---|---|---|
| `stage1.bin` | 440 bytes | The MBR code area before the disk signature. |
| `stage2.bin` | 512 KiB | Must fit in the 1 MiB gap after the MBR, or in a BIOS boot partition. |
| `dklilo<ARCH>.efi` | 640 KiB each | Keeps the ESP footprint small; enforced by a build check. (It was 512 KiB until 0.0.7 work: the RISC-V loader, which bundles compiler-rt, had 2 KiB left.) |

Every shipped Zig binary (stage 2, the UEFI loaders and the `dklilo` tool) is
built `ReleaseSafe`: an index out of bounds or an integer overflow stops with
a message instead of corrupting memory (the BIOS loader halts; the UEFI
loader returns to the firmware). At the time of writing the largest loader is
the RISC-V one, about 530 KiB.

### 5.2 Configuration file

Syntax follows LILO: `key = value`, one per line; `#` starts a comment;
`image` and `other` begin a new boot entry, and the indented lines after
them belong to it.

**Global keys:**

| Key | Meaning |
|---|---|
| `timeout` | Tenths of a second before the default boots. `0` boots immediately; absent means wait forever. |
| `default` | Label of the default entry. Absent means the first entry. |
| `prompt` | Always show the menu, even with one entry. |
| `serial` | `port,baud` for a serial console, used alongside the screen. |
| `password` | Optional password required to edit the command line of a `restricted` entry, and to boot by hand from the menu. Only a hash is stored: PBKDF2-HMAC-SHA-256 with a salt (`dklilo password`), or, as before, an unsalted SHA-256. It deliberately does not guard booting an entry as written (unlike LILO), so a machine can always boot unattended. |

**Entry keys:**

| Key | Applies to | Meaning |
|---|---|---|
| `image` | Linux | Path to the kernel (see paths, below). |
| `label` | both | Name shown in the menu. Must be unique. |
| `root` | Linux | Passed to the kernel as `root=`. |
| `append` | Linux | Extra kernel command-line text. |
| `initrd` | Linux | Path to the initramfs. May be given more than once; files are concatenated. |
| `subvol` | Linux | btrfs subvolume holding `image` and `initrd`, if not the default. |
| `other` | chainload | `windows` to find Windows Boot Manager automatically, or a partition (BIOS) / EFI file path (UEFI). |
| `restricted` | both | Editing this entry's command line needs `password`. |

`bls = PATH` begins a third kind of entry: a directory of Boot Loader
Specification files, which both loaders and `check` replace, at run time, by
one Linux entry per file, newest first (docs/decisions/bls.md,
dklilo.conf(5)). `dklilo config` adds one for each such directory on the
disks, so that ostree systems such as Bazzite are found and keep booting after
their updates.

**Paths** are absolute paths on a filesystem. Without a prefix they refer to
the filesystem `dklilo.conf` was read from. A prefix selects another one:
`LABEL=boot:/vmlinuz`, `UUID=…:/vmlinuz`, `PARTUUID=…:/vmlinuz`.

The kernel can't resolve `root=LABEL=…` or `root=UUID=…` without an
initramfs, so `dklilo check` warns when `root=` uses either and the entry
has no `initrd`. `PARTUUID=` works without one.

### 5.3 Finding the configuration

- **BIOS:** the installer records the partition holding `dklilo.conf` by
  GPT partition GUID, or MBR disk signature plus partition number. Stage 2
  looks there; if that fails, it searches every partition on the boot disk
  for `/boot/dklilo.conf` and then `/dklilo.conf`. The other hard drives are
  opened too, so that a volume prefix can name a filesystem on one (up to 16).
- With Secure Boot on, the manual prompt is restricted (5.8).
- **UEFI:** first `\EFI\dklilo\dklilo.conf` on any FAT volume of the boot
  disk, then `/boot/dklilo.conf` and `/dklilo.conf` on every volume of it,
  then the same on other disks.
- If no configuration is found, dklilo shows a prompt where a kernel path
  and command line can be typed by hand. A broken config never leaves the
  machine unbootable.
- Once a boot fails or returns, the menu is shown and nothing boots until a
  key says so. From the menu, `m` opens the same prompt for booting by hand;
  it needs the password if one is configured.

### 5.4 Filesystems

All readers are read-only and never write to the disk.

- **ext2/3/4:** block maps and extents, `64bit`, `flex_bg`, inline data,
  and htree directories (read as plain directories, which htree allows).
  `metadata_csum` checksums are verified, and a mismatch is reported rather
  than silently ignored (the separate checksums of hashed-directory index
  blocks are not verified).
- A volume with an incompatible feature the reader doesn't know is not read.
  Journals and logs are not replayed; the loaders warn when one is pending.
- **btrfs:** superblock, the system chunk array and chunk tree, the root
  tree, subvolumes, inline and regular extents, and zlib, LZO and zstd
  compression. Profiles: single, DUP and RAID1. A tree block is read from the
  first copy that passes its checks, falling back to the mirror. File data
  falls back only when a copy can't be read: data checksums are **not**
  verified (see 9a).
- **FAT12/16/32** with long file names: needed for the ESP.
- **ISO 9660** with Rock Ridge: needed to boot the DKRescue ISO.

### 5.5 Booting Linux

- **BIOS:** the 32-bit x86 boot protocol (2.10 or newer). dklilo loads the
  protected-mode kernel at 1 MiB, places the initramfs as high as
  `initrd_addr_max` allows, fills in `boot_params` (including the E820
  memory map from `int 15h, ax=E820h`), and jumps to `code32_start`. The
  kernel switches to 64-bit mode itself. `type_of_loader` is `0xFF`
  (undefined), since dklilo has no assigned ID.
- **UEFI:** the kernel is started as an EFI application through its EFI
  stub (kernels need `CONFIG_EFI_STUB`, which DKRescue's has). The
  initramfs is provided through `LoadFile2` on the
  `LINUX_EFI_INITRD_MEDIA_GUID` device path, which kernels since 5.8 use.
  This is the interface the kernel documents for loaders, rather than the
  older EFI handover protocol.

### 5.6 Booting Windows

- **UEFI:** `other = windows` finds `\EFI\Microsoft\Boot\bootmgfw.efi` and
  starts it: on the volume dklilo was loaded from, else elsewhere on that
  disk, else on another. Windows on UEFI machines is always installed this
  way.
- **BIOS:** `other = windows` takes an NTFS partition of the boot disk (one
  whose boot sector has the NTFS signature), preferring the active one; its
  loader is not looked for. `other = 2` or `other = /dev/sda2` picks a
  partition **of the boot disk** by number: the disk in a `/dev` name can't
  be honoured, so the loader says which partition it is starting and
  `dklilo check` looks for a mismatch. A sector without `0x55AA` is not
  started.

### 5.7 The installer (`dklilo`)

| Command | Does |
|---|---|
| `dklilo check [conf]` | Parses the configuration and, using the same filesystem code as the loaders, confirms every `image` and `initrd` exists and every label is unique. |
| `dklilo password` | Prints a `password =` line holding a salted PBKDF2 hash of a password read from the terminal or standard input. |
| `dklilo install-bios <disk>` | Writes stage 1 to the MBR (keeping the partition table and disk signature) and stage 2 to the post-MBR gap or the GPT BIOS boot partition, and records the configuration's partition (5.3; `--config-partition`). |
| `dklilo install-uefi <esp>` | Copies `dkliloX64.efi` to `\EFI\dklilo\` and creates a boot entry by writing the `Boot####` and `BootOrder` variables through `/sys/firmware/efi/efivars`. `--removable` installs to `\EFI\BOOT\BOOTX64.EFI` instead, for USB sticks. |
| `dklilo config [-o FILE] [--label-style plain\|versioned] [--os-name NAME]` | Writes a first `dklilo.conf` from `/boot` (kernels paired with initramfs files), the root `PARTUUID`, btrfs subvolume (`subvol=`, `rootflags=`) and Windows detection. Refuses to overwrite without `--force`. Entry names: see 5.7.1. |
| `dklilo config --add-missing [--config FILE] [--boot DIR] [--dry-run] [--no-backup] [--yes] [--label-style S] [--os-name NAME]` | Appends an entry for each kernel in `DIR` that `FILE` does not list (by path or as a hard link of the same inode), copied from the first non-`optional` Linux entry; a name ending in `.old` becomes `LABEL (previous kernel)` with `optional`. Existing lines stay byte for byte; the result is parsed before an atomic write, the old file kept as `FILE.old`. Nothing to add: writes nothing, exit 0; `--dry-run` exits 3 when something would be added. With no Linux entry it needs `--root` and `--append`. Test: `tests/qemu/l18-add-missing.sh`; label styles: `l19-label-style.sh`. |
| `dklilo efi-loader <file>` | Writes the built-in UEFI loader to a file, to be signed (5.8). |
| `dklilo mkiso-images <dir>` | Writes `eltorito.bin` and a FAT EFI image into a directory, ready for `xorriso` to build a hybrid ISO. |
| `dklilo isohybrid <iso>` | Points stage 1 of a hybrid ISO at the stage 2 inside it. Asks first when given a disk. |

#### 5.7.1 Entry names (`--label-style`)

`plain` (the default) names the newest kernel `linux` and the others
`linux-VERSION`. `versioned` names each kernel `NAME VERSION`, for example
`FenrirOS 7.0.1`; with a single kernel the label is just `NAME`. `NAME` is
`--os-name`, else `NAME=` of the os-release of the system whose `/boot` is
being read (the parent of a `--boot` directory called `boot`, else
`/etc/os-release`), else `Linux`. `default =` names the newest kernel's label
in either style. Labels may contain spaces: a value runs to the end of the
line, so only a `#` makes quoting necessary, and the installer quotes then.
Quotes and control characters in a name become `_`; a repeated label gets
` 2`, ` 3` (versioned) or `-2` (plain). With `--add-missing` existing entries
and `default` are never renamed or rewritten; new entries are named in the
style asked for (`NAME VERSION`, or `NAME (previous kernel)` for an unversioned
`.old` file) and a kernel already listed is not added again.

- Disks can be named as `/dev/sdX`, `/dev/nvmeXnY`, `/dev/vdX`, or any
  `/dev/disk/by-id/…`, `by-uuid`, `by-label` or `by-partuuid` path,
  including names containing colons.
- Every write is shown in a summary first (device, offsets, sizes) and
  needs `--yes` or an interactive confirmation.
- `install-uefi` builds the boot entry as a standard `EFI_LOAD_OPTION`
  (the same binary layout efibootmgr and efivar use). By default it writes
  it straight to efivarfs. With `--entry-file <path>` it writes the
  `Boot####` payload to a file instead, so efibootmgr-style tooling can
  import it and the entry can be created from environments without efivarfs.
- The installer refuses to overwrite anything in the post-MBR gap that
  isn't zeros or an older dklilo stage 2, so it never clobbers another
  boot loader or data it doesn't recognise. An older stage 2 owns only the
  sectors its MBR block list records; without that record, replacing it
  needs `--force`. A longer older stage 2 is zeroed completely.
- `install-bios` takes a whole disk with a partition table. It refuses a
  partition, a FAT, NTFS or exFAT boot sector, an empty table, and a table
  with an invalid status byte. None of these can be forced.
- `install-uefi --removable` replaces `\EFI\BOOT\BOOT<ARCH>.EFI` only if it
  is a dklilo loader; anything else needs `--force`. A dklilo loader is
  recognised by the headings of its two menu screens.
- A boot variable that exists but can't be read stops `install-uefi` before
  any variable is written. A `dklilo` boot entry is reused only for the same
  partition and loader path.

### 5.8 Secure Boot (UEFI)

The user signs dklilo and each kernel with a key in the firmware's `db`; the
firmware verifies them in `LoadImage`. User guide and limits:
`docs/secure-boot.md`; reasons: `docs/decisions/secure-boot.md`.

1. Every build of the x64, AA64 and RISC-V 64 loaders can be signed by
   `sbsign`. (The 32-bit ARM one can't with `sbsigntool` 0.9.4.)
2. Secure Boot counts as on unless the `SecureBoot` variable is 0 or absent.
   The text menu shows that, and `SetupMode` when it is 1. `dklilo check` fails
   on a configuration without a `password` on a machine with Secure Boot on;
   `install-uefi --config` warns.
3. A refused image is reported with the firmware's status and what to do.
   There is no way to start it from dklilo.
4. While on, editing a command line and booting by hand need the password.
   With no `password`, or no usable configuration, they are not available.
5. `install-uefi` replaces a signed loader with an unsigned one only with
   `--replace-signed`.
6. `install-uefi` and `mkiso-images` accept a signed loader (`--loader`);
   `efi-loader` writes the built-in one out for signing.
7. The documentation says that the configuration, command line and initramfs
   are not protected (until 5.9 is built).
8. Both arrangements of keys work: a `db` holding the signing certificate, and
   a `db` holding only a certificate authority that issued it.

### 5.9 Verified boot settings (planned, **not built**)

With Secure Boot on, changing files on a disk must not get around the menu's
protection. How is proposed in `docs/decisions/verified-boot.md`.

1. The configuration and every boot option it gives (kernel, command line,
   initramfs list, chainload target, password) are used only if verified
   against a key the firmware trusts. A changed or unverified one is refused
   and nothing is taken from it.
2. Each initramfs that is handed to a kernel is exactly what was signed. A
   changed, missing, added or reordered one is refused. What is checked is the
   copy in memory that the kernel receives.
3. Removing the protection's own files doesn't turn it off.
4. Both key arrangements of 5.8 item 8 work, and the firmware's `dbx` can
   revoke a signing key.
5. dklilo needs no private key at boot or in `check`.

Decided 2026-11-29 (`docs/decisions/verified-boot.md`):

- What is signed is a **settings image**: the configuration and the hashes of
  the initramfs files it names, in an EFI program the firmware verifies. An
  entry needs no initramfs; one that names none gets none.
- Protection is **chosen when the loader is signed**.
- The first version does **not** refuse older, validly signed settings.
- Custom kernels or settings are signed with the user's own key, which their
  firmware has to trust.
- Root filesystems, a live ISO's squashfs and the rest of an `iso =` file are
  not covered. `other =` programs are verified by the firmware only.

### 5.10 Installing a custom configuration

`install-bios` and `install-uefi` take `--config FILE`: the file is copied to
where the loader looks (5.3). The loaders don't change.

1. The destination is `/boot/dklilo.conf` of the running system, which in a
   chroot is the system being installed. With `install-uefi --removable` it is
   `EFI/dklilo/dklilo.conf` on that ESP (plain paths in it then mean the ESP).
2. Before anything is written, the file is checked as `dklilo check` does,
   against the filesystem it will be on. A failure stops the install.
3. It is refused if the loader would not use the copy: the destination is not
   on the disk being installed to, or is on a filesystem the loader can't
   read, or another configuration takes precedence over it (5.3).
4. A different file already at the destination is replaced only with
   `--replace-config`, and kept as `dklilo.conf.old`. `--yes` and `--force`
   don't cover it. An identical one is left alone.
5. The copy is listed with the other writes, made safely (the old file stays
   unless the new one is complete), and is on disk before the loader is
   installed. `install-bios` records the partition it is on.
6. On btrfs the loaders read the default subvolume, so a mounted subvolume
   that isn't it is refused by rule 3.
7. The installer drops Linux's cache of a disk before reading its
   filesystems: a whole disk is cached apart from its partitions, and
   `install-bios` has read from it already, so a file written just before
   could otherwise be seen as it was.

## 6. Shared conventions

- Code and documentation conventions are the same as dkde's (sections 6.4
  and 6.5 of the dkde spec): `zig fmt`, Zig's official naming, `//!` module
  comments, `///` on every public declaration, comments that explain why.
- Every on-disk structure (MBR, GPT, ext4 superblock, btrfs items,
  `boot_params`) is declared as an `extern struct` with a comment linking to
  its specification, and a `comptime` assertion of its size.
- `docs/boot-flow.md` walks through both boot paths from power-on to the
  kernel, and `docs/manpages/dklilo.conf.5.md` is the configuration reference and
  `docs/manpages/dklilo.1.md` documents the `dklilo` command.

## 7. Repository layout

```
build.zig
build.zig.zon
LICENSE              MIT
SPEC.md
original/            LILO 24.2 and Slackware patches (reference only, not built)
docs/
  boot-flow.md
  std-io-freestanding.md
  decisions/
  manpages/        dklilo.1.md, dklilo.conf.5.md, template.md
deps/
  fsread/          filesystem readers, crc, lzo (a reusable package)
src/
  common/
    bls.zig
    blockdev.zig  devio.zig  part.zig  volumes.zig  bootrecord.zig
    config.zig  menu.zig  console.zig  linux/
    firmwareread.zig  secureboot.zig  password.zig
    gfx.zig  font8x16.zig  root.zig  tests.zig
  bios/
    stage1.zig        MBR code (.code16 asm)
    cdstub.zig        El Torito boot sector
    realmode.zig      entry code and the real-mode trampoline
    stage2.zig        stage 2
    console.zig  disk.zig
  uefi/
    main.zig
  installer/
    main.zig  plan.zig  genconfig.zig  bootvars.zig  blockinfo.zig
    mounts.zig  safefile.zig  arch.zig  fat12.zig  pe.zig
    addmissing.zig  root.zig
tests/
  images/           scripts that build test disk images with mkfs tools
  qemu/             boot tests under SeaBIOS and OVMF
  fake/             stand-in boot manager and key enrolment, for tests
  initramfs/        PID 1 for the Linux boot tests
tools/
  elf2efi.zig       turns the RISC-V ELF into a PE (see docs/zig-uefi-targets.md)
```

## 8. Testing

- **Filesystem and partition readers** are unit-tested in userspace against
  disk images created by the real `mkfs.ext4`, `mkfs.btrfs` (with each
  compression type) and `mkfs.fat`, and compared file by file with the
  originals.
- **Fuzzing:** every on-disk parser is fuzzed with Zig's built-in fuzzer
  (`zig build test --fuzz`; an ordinary run only runs each target once).
  A corrupt disk must produce an error, never a hang or a crash, because a
  rescue disk's boot loader will meet damaged disks.
- **QEMU boot tests** for every combination of firmware (SeaBIOS, OVMF),
  partition table (MBR, GPT) and filesystem (ext4, btrfs), checking that
  the kernel prints its command line and the initramfs contents arrived.
- **Windows chainloading** is tested manually against a Windows VM on BIOS
  and UEFI, since it can't be automated without a Windows licence in CI.
- **Real hardware:** each release is booted on at least one BIOS-only and
  one UEFI machine before it's tagged.

## 9. Milestones

Each milestone is merged only when all its acceptance criteria pass.

### L0 — Skeleton
- `zig build` produces every artifact in 4.1. The UEFI loader and BIOS
  stage 2 print a message in QEMU.
- **Done when:** both boot in QEMU (OVMF and SeaBIOS) and print over serial.

### L1 — Partitions and ext4
- `blockdev`, MBR, GPT and the ext2/3/4 reader, in userspace.
- **Done when:** every file in a test ext4 image (extents, 64bit,
  metadata_csum, large directories) reads back identical to the original.

### L2 — UEFI Linux boot
- Configuration parser, menu, ext4 over `BlockIo`, EFI stub boot with
  `LoadFile2` initramfs.
- **Done when:** DKRescue boots on OVMF from an ext4 root with an initramfs,
  and editing the command line at the menu works.

### L3 — BIOS Linux boot
- Stage 1, the real-mode trampoline, `int 13h` extensions, E820, and the
  32-bit boot protocol.
- **Done when:** the same configuration boots DKRescue on SeaBIOS, from
  both an MBR and a GPT disk.

### L4 — btrfs
- Everything in 5.4 for btrfs, including all three compression types and
  subvolumes.
- **Done when:** DKRescue boots from a zstd-compressed btrfs subvolume on
  both firmware types.

### L5 — Windows
- Everything in 5.6.
- **Done when:** a menu entry boots Windows on a UEFI VM and on a BIOS VM.

### L6 — Installer
- Everything in 5.7 except `mkiso-images`.
- **Done when:** `dklilo install-bios` and `install-uefi` produce bootable
  disks from inside DKRescue, and the installer refuses to overwrite an
  unrecognised post-MBR gap.

### L7 — ISO
- ISO 9660 reader, El Torito BIOS image, EFI image, `mkiso-images`.
- **Done when:** a DKRescue ISO built with `xorriso` boots from a virtual
  DVD and as a USB disk image, on both firmware types.

### L8 — DKRescue integration
- dklilo replaces extlinux and GRUB in the DKRescue build posts.
- **Done when:** DKRescue's ISO and installed systems use only dklilo.

### L9 — Config generator (post-v1)
- `dklilo config`: detects disks, kernels and Windows installs and writes a
  first `dklilo.conf`, like Slackware's `liloconfig`.
- **Done when:** on a fresh DKRescue install, `dklilo config` produces a
  configuration that `dklilo check` accepts and that boots.

## 9a. Implementation notes (as built)

Details settled while building L0-L3 that the sections above leave open.

- **BIOS memory map.** Low memory: real-mode stack below `0x6C00`, a scratch
  buffer for BIOS results at `0x6C00`, the disk address packet at `0x6E00`
  (nothing the BIOS reads or writes lies below its stack pointer), the BIOS
  call register block at `0x6F00`, stage 2 at `0x8000-0x87FFF`, a 32 KiB disk
  bounce buffer at `0x88000`, `boot_params` at `0x90000`, the kernel command
  line at `0x91000`. Above 1 MiB: kernel at `0x100000`, stack just below
  `0x1F00000`, an 8 MiB heap at `0x2000000`. The initramfs goes as high as the
  E820 map and `initrd_addr_max` allow, never below the end of the heap.
  Machines need roughly 41 MiB of RAM or more.
- **Configuration record (5.3).** Stage 2 holds it: 24 bytes at offset 10,
  after its jump and `DKLILOS2` signature (`src/common/bootrecord.zig`), filled
  in by `install-bios`. The MBR has only 14 bytes to spare, too few for a
  GUID. With several configurations on the disk the installer takes the one
  on the running system's `/boot` or `/`, else on the only mounted partition,
  else the one recorded before; `--config-partition` decides otherwise.
- **BIOS memory checks.** Before using the stack and heap, stage 2 checks that
  the E820 map says they are usable RAM, and otherwise stops with a message.
  It refuses a kernel whose protected-mode part is over 29 MiB (loading it
  would reach the stack), and one whose load area, or the `init_size` bytes it
  needs to unpack itself, are not usable RAM. A BIOS that returns no E820 map
  gets neither RAM check.
- **BIOS file loading** reads kernel and initramfs straight to their final
  addresses; nothing buffers a whole file.
- **Block list.** Stage 1 holds one extent (u64 LBA, u16 sector count) at MBR
  offset 416, so stage 1 code must end before byte 416. On GPT disks stage 2
  lives in a BIOS boot partition (type `21686148-6449-6E6F-744E-656564454649`).
- **Menu.** A single entry with `timeout` set boots without showing the menu
  unless `prompt` is given. `timeout = 0` always boots immediately. Neither
  applies after a boot has failed or returned: the menu then waits for a key.
- **Password hashes** are in `src/common/password.zig`. The default 300000
  PBKDF2 iterations took about 2 s in the BIOS loader under QEMU without
  acceleration; no real hardware has been timed.
- **Console.** BIOS mirrors screen and COM1 (115200 8N1) and reads both; on
  UEFI the firmware's console already includes serial. `serial =` is parsed
  but only BIOS COM1 at 115200 is used so far.
- **Config search** tries `\EFI\dklilo\dklilo.conf` on every FAT volume
  of the boot disk first, then `/boot/dklilo.conf` and `/dklilo.conf` on each
  volume (then any disk, on UEFI). Plain paths in the config refer to the
  volume the config came from, so a config on the ESP names its kernel with a
  prefix such as `LABEL=root:/boot/vmlinuz`.
- **FAT.** FAT12/16/32 with long names, case-insensitive lookup, run-merging
  reads. FAT has no real UUID: `UUID=` does not match FAT volumes (use
  `LABEL=`). The Windows chainload on UEFI still uses the firmware's own FAT
  driver, because boot managers need a device path.
- **Testing kernel.** QEMU boot tests use a stock distribution kernel read from
  `$DKLILO_KERNEL` (default `~/.cache/dklilo/vmlinuz`); it is never copied into
  the repository, which ignores kernel and initramfs files. Tests skip when no
  kernel is present. `tests/run-all.sh` runs everything.
- **btrfs.** Tree blocks are always checksum-verified, with fallback to the
  next mirror (DUP/RAID1); file *data* is not verified, because the checksum
  tree is not consulted. A path may cross into a nested subvolume; `subvol =`
  selects one by its path under the top level. zstd extents are padded to a
  sector after the frame, so decoding stops at the first frame's end.
  Fixtures need `mkfs.btrfs` (btrfs-progs 6.x); tests skip btrfs without it.
- **ISO.** `dklilo mkiso-images <dir>` writes `eltorito.bin` (a 2048-byte CD
  boot sector followed by stage 2; the sector finds stage 2 through the boot
  info table `xorriso -boot-info-table` fills in), `efiboot.img` (a 4 MiB FAT12
  image holding `\EFI\BOOT\BOOTX64.EFI`) and `mbr.bin` (stage 1 for the hybrid
  MBR). After `xorriso ... --grub2-mbr mbr.bin -b .../eltorito.bin
  -no-emul-boot -boot-load-size 4 -boot-info-table -eltorito-alt-boot -e
  .../efiboot.img -no-emul-boot -append_partition 2 0xEF efiboot.img
  -appended_part_as_gpt`, run `dklilo isohybrid out.iso` to point stage 1 at
  stage 2 (it rewrites only the 10-byte block list). `tests/qemu/l7-iso.sh`
  is the reference recipe. The block list is at MBR offset 416 (not 424)
  because xorriso's GRUB2-style MBR option writes 8 bytes at offset 432.
- **Disk scan.** A device with an ISO 9660 signature at block 16 is one
  whole-device volume; on a hybrid USB disk the partitions are scanned too.
- **32-bit build.** The shared code is compiled for both 32-bit x86 (BIOS) and
  64-bit targets, so `usize` is not `u64` in it; offsets are `u64` and
  converted explicitly.
- **LLVM quirk.** In `.code16` assembly `retf` encodes as the 32-bit `retfd`;
  far transfers are written as explicit bytes (see `realmode.zig`).

### L10 — Loopback ISO boot (post-v1)
- An `image`/`initrd` can name a file inside an ISO file stored on another
  filesystem, for example `iso = /isos/rescue.iso` on an ext4 or btrfs
  partition: the ISO file becomes a `Region` for the ISO 9660 reader, with
  no copy into memory. A new entry key (`iso`) names the file; paths inside
  the entry then refer to the ISO.
- The kernel is told where the ISO lives (a `iso-scan/filename=...` style
  parameter appended to the command line) so DKRescue's initramfs can find
  and mount it as its root.
- **Done when:** a DKRescue ISO placed on an ext4 partition boots through a
  dklilo entry on both firmware types, and the same entry works from btrfs.

### L11 — Graphics menu (UEFI, post-v1)
- `bitmap`, `bmp-colors`, `bmp-table`, `bmp-timer` (LILO's keys) show a
  640x480 BMP behind the menu. `src/common/gfx.zig` decodes the BMP (1, 4, 8
  and 24 bits, uncompressed), draws the entries and the countdown into a
  640x480 canvas with a built-in 8x16 font (`font8x16.zig`, from DejaVu Sans
  Mono), and offers the screen as a `Console` so the password prompt and the
  command-line editor work unchanged. The UEFI loader shows the canvas with
  GOP `Blt`, scaled by the largest whole number that fits and centred.
- Any failure (no GOP, screen under 640x480, unreadable or unsupported
  file) prints a line and falls back to the text menu; it never blocks a
  boot. The BIOS loader ignores the keys; a VESA version is not built.
- **Done when:** `tests/qemu/l17-uefi-bitmap.sh` passes (pixels of the
  picture and the selected entry in the screendump, at scales 1 and 2, and
  the fallback).

## 10. Decisions

Resolved from the original open questions:

1. **License: MIT.** dklilo is new code, so it isn't bound by LILO's BSD
   license; `original/` stays reference-only under its own licenses.
2. **UEFI boot entries:** efivarfs is the default; `--entry-file` also
   emits the standard `EFI_LOAD_OPTION` format for efibootmgr-compatible
   tooling (5.7).
3. **Config generator:** `dklilo config` is planned after v1 as milestone L9.
