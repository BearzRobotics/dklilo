# NAME

dklilo - install and check the dklilo boot loader

# SYNOPSIS

**dklilo help** [*command*] | **--help** | **-h**

**dklilo --version** | **-V**

**dklilo** *command* **--help** | **-h**

**dklilo check** [*conf*] [**--device** *DEV*]

**dklilo password** [**--iterations** *N*]

**dklilo install-bios** [*disk*] [**--config** *FILE* [**--replace-config**] | **--config-partition** *N*|**none**] [**--force**] [**--yes**]

**dklilo install-uefi** *esp-dir* [**--arch** *ARCH*] [**--removable** [**--force**]] [**--config** *FILE* [**--replace-config**]] [**--loader** *FILE*] [**--replace-signed**] [**--entry-file** *FILE*] [**--device** *DEV*] [**--yes**]

**dklilo config** [**--boot** *DIR*] [**-o** *FILE*] [**--force**] [**--root** *DEV*] [**--append** *STR*] [**--no-windows**] [**--no-bls**] [**--label-style** *STYLE*] [**--os-name** *NAME*]

**dklilo config --add-missing** [**--config** *FILE*] [**--boot** *DIR*] [**--dry-run**] [**--no-backup**] [**--yes**] [**--root** *DEV*] [**--append** *STR*] [**--label-style** *STYLE*] [**--os-name** *NAME*]

**dklilo mkiso-images** *dir* [**--arch** *ARCH*] [**--loader** *FILE*]

**dklilo efi-loader** *file* [**--arch** *ARCH*] [**--force**]

**dklilo isohybrid** *iso* [**--yes**]

# DESCRIPTION

dklilo is a boot loader with LILO's configuration syntax that reads the

filesystems itself at boot time (ext2/3/4, btrfs, FAT, ISO 9660). The

**dklilo** command is its installer and helper tool. It is one static

executable that contains the BIOS and UEFI boot images.

The boot loader reads its configuration, **dklilo.conf**(5), when the machine

boots. Changing the configuration, or adding and removing kernels, needs no

reinstall. The commands below are needed only to install the loader, to

generate and check a configuration, and to build bootable ISO images.

**install-bios** and **install-uefi**, which write to a disk or to the EFI

System Partition, list the writes first and ask for confirmation (see

**--yes**). So does **isohybrid** when it is given a disk rather than a file.

# COMMANDS

**check** [*conf*] [**--device** *DEV*]
:   Parses a configuration and confirms that every `image` and `initrd` is a
    file that exists, using the same filesystem and parser code as the boot
    loader. `iso` entries are mounted and checked inside the ISO. Chainload
    (`other`) entries are listed but not verified. An empty kernel is an
    error; an empty initramfs, or a kernel that is neither a bzImage nor an
    EFI program, is a warning. It also fails on a password hash that nothing
    could match and a command line too long for the loader, and warns about
    unsalted password hashes, passwords that protect less than they seem to, repeated keys, and a `root=LABEL=`
    or `root=UUID=` on an entry without `initrd`. A configuration with no
    entries is accepted.

    With UEFI Secure Boot on **on the machine running check** (the
    `SecureBoot` variable, also with **--device**), a configuration with no
    global `password` line is a problem (`FAIL: password:`, status 1), because
    nothing could be edited or booted by hand. **install-uefi --config** only
    warns about it and installs.

    Output: one `ok:`, `warn:` or `FAIL:` line per finding on standard output
    (`warn:` lines are dropped when the configuration has `nowarn`), then
    `all files found` and status 0, or `dklilo: N problem(s) found` on
    standard error and status 1. Warnings alone never change the status.

    Without **--device**, *conf* (default `/boot/dklilo.conf`) is a file on the
    running system, and the device holding it is found from
    `/proc/self/mountinfo`. `LABEL=`, `UUID=` and `PARTUUID=` are looked for on
    the other disks too, as far as permissions allow. The filesystem is read
    from the device beneath its mount, after a sync; on a journaling
    filesystem a very recent change may still not be seen. With **--device**,
    the configuration is searched for on that disk the way the boot loader
    searches (see FILES in **dklilo.conf**(5)), only that disk is read, and
    *conf* is not used.

**password** [**--iterations** *N*]
:   Asks for a password (twice, without showing it, when typed at a terminal;
    otherwise it reads one line of standard input) and prints the `password =`
    line for **dklilo.conf**(5): PBKDF2 with HMAC-SHA-256, a random salt and
    *N* iterations (default 300000, at most 5000000). More iterations make
    guessing slower and the boot menu's check slower by the same amount; the
    default takes about 2 seconds in the BIOS loader under unaccelerated
    QEMU. The password must be 1 to 256 printable ASCII characters, which is
    what can be typed at the menu. **Update the installed boot loader before
    using the line**: loaders older than 0.0.5 treat it as a broken
    configuration, which brings up a prompt without a password.

**install-bios** [*disk*] [**--config** *FILE* [**--replace-config**] | **--config-partition** *N*|**none**] [**--force**] [**--yes**]
:   Installs stage 1 into the MBR boot code of *disk* and stage 2 into the gap
    before the first partition (MBR) or into the BIOS boot partition, type
    EF02 (GPT), wherever that is. The partition table is preserved. If *disk*
    is left out, it is taken from the `boot =` line of the file given with
    **--config** (an error if there is none); the command says so.

    Where the pieces go (BIOS boot, MBR disk; sector numbers illustrative):

        sector 0     +-------------------------------+
                     | stage 1 (boot code, <= 440 B) |  <- replaced
                     | partition table + signature   |  <- preserved
        sector 1..N  +-------------------------------+
                     | stage 2 + recorded settings   |  <- must be zeros or an
                     | (gap before 1st partition;    |     older dklilo; with
                     |  BIOS boot partition on GPT)  |     GPT: type EF02
                     +-------------------------------+
        partitions   | /boot (dklilo.conf, kernels)  |  <- read at boot by
                     +-------------------------------+     stage 2 itself

    Stage 1 holds a block list pointing at stage 2; stage 2 reads the
    filesystem and `dklilo.conf` directly, so no reinstall follows a
    configuration or kernel change. It refuses
    to run if *disk* has sectors other than 512 bytes, is a partition, if its first sector is a FAT, NTFS or exFAT boot sector,
    if there is no partition table, or it is empty or has an invalid status
    byte, if a GPT disk has no BIOS boot partition, if there is not enough
    room, or if the space for stage 2 holds anything other than zeros or an
    earlier dklilo.

    It also records in stage 2 which partition holds `dklilo.conf`, and the
    loader looks there first (and searches as before if it finds none there).
    Without **--config-partition** it takes, of the partitions of *disk* that
    have one: the one mounted at `/boot` or `/` of the running system; else
    the only one mounted; else the only one; else the one recorded last time.
    If that settles nothing, nothing is recorded and a note lists them. The
    plan shown before writing says which. Run it again after moving the
    configuration to another partition.

    An earlier stage 2 owns the sectors recorded in the MBR block list, and
    what follows them must be zeros. A longer earlier stage 2 is zeroed
    completely. If the MBR no longer records the length (for example because
    another system rewrote the boot code), it refuses unless **--force** is
    given.

**install-uefi** *esp-dir* [**--arch** *ARCH*] [**--removable** [**--force**]] [**--loader** *FILE*] [**--replace-signed**] [**--entry-file** *FILE*] [**--device** *DEV*] [**--yes**]
:   Copies the UEFI loader to the mounted EFI System Partition *esp-dir*:
    `EFI/dklilo/dklilo<ARCH>.efi` (`dkliloX64.efi`, `dkliloAA64.efi`,
    `dkliloARM.efi`, `dkliloRISCV64.efi`), or
    `EFI/BOOT/BOOT<ARCH>.EFI` with **--removable**. Without **--removable** it also creates a firmware boot
    entry and puts it first in BootOrder through efivarfs
    (`/sys/firmware/efi/efivars`). With **--removable**, an existing file at
    that path is replaced only if it is a dklilo loader (of any version);
    anything else needs **--force**. The new loader is written beside the old
    one, synced and renamed over it, so a failure leaves the old one.

    Without **--removable** and **--device**, *esp-dir* must be on a mounted
    FAT filesystem: otherwise the ESP is probably not mounted. The partition
    may be named by any link to it, such as one in `/dev/disk/by-id`. A
    warning is printed if its type is not EFI System Partition.

    If the file to be replaced carries a signature and the new loader does
    not, nothing is written and the status is 1, even with **--yes** or
    **--force**: with Secure Boot on, the firmware would refuse the new
    loader. Install a signed one with **--loader**, or give
    **--replace-signed**. After every update of dklilo, the new loader has to
    be signed again. The signature itself is not verified.

    A boot entry named "dklilo" for the same partition and loader path is
    updated; otherwise the lowest unused number is taken. If an existing boot
    variable or BootOrder cannot be read, no boot variable is written.

**config** [**--boot** *DIR*] [**-o** *FILE*] [**--force**] [**--root** *DEV*] [**--append** *STR*] [**--no-windows**] [**--no-bls**] [**--label-style** *STYLE*] [**--os-name** *NAME*]
:   Generates a first `dklilo.conf`. It lists the kernels (`vmlinuz*`) in
    *DIR*, newest first, each with its initramfs, preceded by `amd-ucode.img`
    and `intel-ucode.img` where present. Paths are written relative to the
    filesystem (or btrfs subvolume) that holds *DIR*, where the configuration
    belongs. It names the root by PARTUUID when it can: the filesystem
    mounted at `/`, or, if *DIR* is the `boot` directory of a system mounted
    elsewhere, that system's. **--label-style** is `plain` (default: `linux`,
    `linux-VERSION`) or `versioned` (`NAME VERSION`, just `NAME` for a single
    kernel; `default` follows the newest); *NAME* is **--os-name**, else NAME
    in that system's os-release, else `Linux`. It adds a Windows entry when it finds Windows:
    Windows Boot Manager, or on a machine started by BIOS an NTFS boot sector.
    For btrfs it adds `subvol=` and `rootflags=subvol=` as needed. The result
    is parsed with the loader's own parser before it is written. **-o** never
    leaves a partly written file.

    It also reads every disk it can open (run it as root) for a
    `loader/entries` or `boot/loader/entries` directory, and adds a `bls` entry
    for each, labelled by the first word of the newest entry's title (see
    **dklilo.conf**(5)). This finds Bazzite and other Fedora-based systems on
    this or another disk. A partition that holds both *DIR*'s kernels and such
    files is not listed twice. **--no-bls** skips the search. Other systems
    installed without entry files are not looked for. Disks are only read.

**config --add-missing** [**--config** *FILE*] [**--boot** *DIR*] [**--dry-run**] [**--no-backup**] [**--yes**] [**--label-style** *STYLE*] [**--os-name** *NAME*]
:   Adds an entry for every kernel in *DIR* that *FILE* (default
    `/boot/dklilo.conf`) does not list, and changes nothing else in it:
    comments, order, `default`, passwords and hand edits stay byte for byte.
    A kernel is listed when an `image` names the same file, by path or as a
    hard link (same inode); several names for one file are one kernel, named
    by the entry that exists, else the one ending in `.old`, else the
    shortest. Names ending in `.keep-stash` are ignored. Each new entry is
    appended after the last one, copied from the first Linux entry of *FILE*
    that is not `optional` (its `root`, `append`, `vga` and the like; its
    `label`, `alias`, passwords and `iso` are not), with its own `image` and
    the initramfs found for it. The template's other `initrd` lines, such as
    microcode, are kept; a template without `initrd` gets none. A name ending in `.old`
    gets the label `LABEL (previous kernel)` and `optional`; any other the
    label `LABEL RELEASE`, the release being read from the file name. The
    result is parsed with the loader's parser before it is written, through a
    temporary file that is renamed, and the old file is kept as `FILE.old`.
    With nothing to add it prints `nothing to add` and writes nothing. On a
    terminal it shows the added lines and asks, unless **--yes**. With no
    Linux entry to copy from it needs **--root** and **--append**.
    **--label-style versioned** names new entries `NAME RELEASE` (a lone
    kernel just `NAME`; an unversioned `.old` file `NAME (previous kernel)`);
    existing entries are never renamed. Entries of
    kernels whose files are gone are not removed. Not run by any package: the
    configuration changes when you decide.

**mkiso-images** *dir* [**--arch** *ARCH*]
:   Writes `eltorito.bin`, `efiboot.img` and `mbr.bin` into the existing
    directory *dir*: the pieces **xorriso**(1) needs for a hybrid BIOS and
    UEFI ISO. With **--loader**, `efiboot.img` holds that file, normally the
    signed loader, instead of the built-in one. The output says whether the
    loader is signed.

**efi-loader** *file* [**--arch** *ARCH*] [**--force**]
:   Writes the built-in, unsigned UEFI loader to *file*, to be signed (with
    **sbsign**(1), for example) and given back with **--loader**. An existing
    *file* is replaced only with **--force**.

**isohybrid** *iso* [**--yes**]
:   After **xorriso** has built the ISO, points stage 1 in its system area at
    stage 2 so the ISO also boots from a USB stick under BIOS. Only the
    10-byte block list in the ISO is rewritten, with the length of the stage 2
    in that ISO. It refuses an ISO whose system area does not hold dklilo's
    stage 1.

# OPTIONS

**--yes**
:   Do not ask for confirmation (**install-bios**, **install-uefi**,
    **isohybrid** on a disk). Without
    it, the command prints what it will write and waits for `yes` on standard
    input. Anything else aborts with nothing written.

**--force**
:   (**install-bios**) Replace an earlier dklilo stage 2 whose length the MBR
    no longer records. It does not allow writing over other data, and none of
    the other refusals can be overridden. Check first that nothing else uses
    the space after it.

:   (**install-uefi --removable**) Replace a loader at
    `EFI/BOOT/BOOT<ARCH>.EFI` that is not dklilo's. No copy is kept.

:   (**config**) Overwrite an existing **-o** file.

:   (**efi-loader**) Overwrite an existing *file*.

**--loader** *FILE*
:   (**install-uefi**, **mkiso-images**) Use *FILE* as the UEFI loader. It must
    be a dklilo loader for the chosen **--arch**, signed or not.

**--replace-signed**
:   (**install-uefi**) Allow an unsigned loader to replace a signed one.

**--config** *FILE*
:   (**install-bios**, **install-uefi**) Install *FILE* as the configuration,
    writing it where the loader looks: `/boot/dklilo.conf` of the running
    system, which in a chroot is the system being installed, or with
    **install-uefi --removable** `EFI/dklilo/dklilo.conf` on *esp-dir*.
    *FILE* is first checked as by **check**, against the filesystem it will be
    on, so the files it names have to be there. Nothing is written if the
    check fails, or if the loader would not read the copy: it is on another
    disk than the one being installed to, on a filesystem the loader can't
    read or in a place the loader doesn't look (on btrfs it reads the default
    subvolume), or another configuration takes precedence (see FILES in
    **dklilo.conf**(5)). The configuration is on disk before the loader is
    written. **install-bios** records its partition, so
    **--config-partition** can't be given too. In a chroot, the directory
    changed into has to be a mount point.

**--replace-config**
:   (with **--config**) Replace a different configuration that is already
    there; it is kept as `dklilo.conf.old`. **--yes** and **--force** don't
    do this. An identical file is left alone.

**--config-partition** *N*|**none**
:   (**install-bios**) Record partition *N* of *disk* as the one holding
    `dklilo.conf`, or record none.

**--arch** *ARCH*
:   (**install-uefi**, **mkiso-images**, **efi-loader**) Which UEFI loader to install:
    `x64` (also `x86_64`, `amd64`), `aa64` (also `aarch64`, `arm64`), `arm`
    (32-bit ARM, Thumb-2) or `riscv64`.
    Default: the architecture the **dklilo** tool itself was built for, so
    that a tool built for a Raspberry Pi installs the AArch64 loader. Every
    loader is embedded in every build, so a disk or ISO for another
    architecture can be prepared from any host.

**--removable**
:   (**install-uefi**) Install as `\EFI\BOOT\BOOT<ARCH>.EFI` for removable media
    and create no boot entry.

**--entry-file** *FILE*
:   (**install-uefi**) Write the boot entry as an `EFI_LOAD_OPTION` structure
    to *FILE* instead of using efivarfs, for use with **efibootmgr**(8) or
    when efivarfs is unavailable.

**--device** *DEV*
:   (**install-uefi**) The partition holding *esp-dir*, such as `/dev/sda1` or
    `/dev/nvme0n1p1`, when it cannot be determined from
    `/proc/self/mountinfo`. (**check**) The disk to search for the
    configuration; see **check**.

**--boot** *DIR*
:   (**config**, **config --add-missing**) The directory containing the kernels. Default: `/boot`.

**-o** *FILE*
:   (**config**) Write the configuration to *FILE*. Default: standard output.
    An existing *FILE* is not overwritten without **--force**.

**--root** *DEV*
:   (**config**, **config --add-missing**) The root device or specification (`PARTUUID=`, `UUID=`,
    `LABEL=` or a device name). Default: the device mounted at `/`.

**--append** *STR*
:   (**config**, **config --add-missing**) Kernel command-line options for every
    generated Linux entry. Default: `ro quiet`. With **--add-missing** it is
    needed only when there is no Linux entry to copy from; otherwise the
    template's `append` is used.

**--no-windows**
:   (**config**) Do not add a Windows entry even if one is detected.

**--label-style** *STYLE*
:   (**config**, **config --add-missing**) `plain` or `versioned`; see **config**.
    Default: `plain`. May also be given as **--label-style=**`STYLE`.

**--os-name** *NAME*
:   (**config**, **config --add-missing**) The product name used by
    **--label-style versioned**. Default: NAME from the system's os-release,
    else `Linux`.

**--add-missing**
:   (**config**) Add the entries that are missing to an existing configuration
    instead of writing a first one. Cannot be combined with **-o** or **--force**.

**--config** *FILE*
:   (**config --add-missing**) The configuration to update. Default:
    `/boot/dklilo.conf`.

**--dry-run**
:   (**config --add-missing**) Print the lines that would be added, write
    nothing, and exit with status 3 if there are any.

**--no-backup**
:   (**config --add-missing**) Do not keep the old file as `FILE.old`.

**--iterations** *N*
:   (**password**) PBKDF2 iterations, a whole number from 1 to 5000000.
    Default: 300000. Anything else is refused with status 2.

Options are matched by exact spelling (no abbreviations); the
`--option=value` form is accepted only for **--label-style**. An option
missing its value is reported as `dklilo: option --config requires an
argument` (status 2). A **--** ends the options: every argument after it is
a path, so a path that starts with `-` can be given (it is used as
`./-name`).

**--help**, **-h**
:   Print the usage of the command to standard output and exit with status 0,
    changing nothing. Without a command, print the summary of all commands.
    **dklilo help** *command* does the same as **dklilo** *command* **--help**.

**--version**, **-V**
:   Print `dklilo VERSION` to standard output and exit with status 0.

Options that only apply to **config --add-missing** (**--config**,
**--dry-run**, **--no-backup**, **--yes**) are refused with status 2 and a
message naming the option when **--add-missing** is not given; **-o** and
**--force** are refused with it.

Disks may be given as `/dev/sdX`, `/dev/nvmeXnY`, `/dev/vdX` or any

`/dev/disk/by-*` path.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Success, or help or the version was asked for. A **check** that finds only warnings succeeds. |
| 1 | The command failed, the user declined the confirmation, or **check** found a problem. A message is written to standard error. |
| 2 | Invalid command-line usage (unknown command or option, option without its value, missing operand, bad **--arch**, **--iterations** out of range, an option that does not go with the others given); a one-line diagnostic or the usage summary is written to standard error. |
| 3 | **config --add-missing --dry-run**: something would be added. |

# TEST OPTIONS

**--system-root** *DIR* (**install-bios**, **install-uefi**) treats *DIR* as `/`
of the system being installed, and **--mountinfo** *FILE* (**install-bios**,
**install-uefi**, **check**, **config**) reads *FILE* in place of
`/proc/self/mountinfo`. They exist for the test suite, are not listed in the
help, and are not a stable interface; do not use them on a real system.
**--scan** *IMAGE* (**config**) looks for `bls` directories in *IMAGE* only.
**--efivars** *DIR* (**check**) likewise reads the `SecureBoot` variable from
*DIR* instead of `/sys/firmware/efi/efivars`.

# FILES

`/boot/dklilo.conf`
:   Default configuration read by **check** and the usual place for **config -o**.

`/proc/self/mountinfo`
:   Read to find the device that holds a file or directory.

`/sys/firmware/efi/efivars`
:   efivarfs, written by **install-uefi** to create the boot entry, and read by
    **check** and **install-uefi --config** for the `SecureBoot` variable.

# EXAMPLES

Generate a configuration and check it:

    dklilo config -o /boot/dklilo.conf
    dklilo check /boot/dklilo.conf

Install for BIOS, then for UEFI:

    dklilo install-bios /dev/sda
    dklilo install-uefi /boot/efi

Prepare an AArch64 machine's ESP (for example a Raspberry Pi running UEFI firmware):

    dklilo install-uefi /boot/efi --arch aa64

Prepare a USB stick's ESP without touching the firmware's boot entries:

    dklilo install-uefi /mnt/usb --removable

Build a hybrid BIOS and UEFI ISO (kernel and `dklilo.conf` go in `tree/`):

    dklilo mkiso-images img/
    mkdir -p tree/boot/dklilo
    cp img/eltorito.bin img/efiboot.img tree/boot/dklilo/
    xorriso -as mkisofs -R -V MYLIVE -o live.iso \
        --grub2-mbr img/mbr.bin \
        -b boot/dklilo/eltorito.bin -no-emul-boot -boot-load-size 4 -boot-info-table \
        -eltorito-alt-boot -e boot/dklilo/efiboot.img -no-emul-boot \
        -append_partition 2 0xEF img/efiboot.img -appended_part_as_gpt \
        tree
    dklilo isohybrid live.iso

# DIAGNOSTICS

`dklilo: cannot open PATH: REASON`
:   A disk, directory or file could not be opened. Check the path and that you
    have permission (installing to a disk needs root).

`dklilo: the space for stage 2 holds data that is not zeros or an older dklilo.`
:   **install-bios** refused to overwrite what may be another boot loader.
    Nothing was written.

`dklilo: PATH is a partition.` / `PATH starts with a filesystem's boot sector`
:   **install-bios** was given something other than a whole disk. Nothing was
    written.

`dklilo: an older dklilo stage 2 is there, but the MBR no longer records its length`
:   See **--force**. Nothing was written.

`dklilo: FILE exists and is not a dklilo loader`
:   **install-uefi --removable** refused to replace another boot loader. See
    **--force**. Nothing was written.

`dklilo: PATH is signed, and the loader to be installed is not.`
:   **install-uefi** refused to take a signature away. Sign the new loader and
    use **--loader**, or see **--replace-signed**. Nothing was written.

`dklilo: FILE is not an EFI program` / `is not for ARCH` / `is not a dklilo loader`
:   The **--loader** file can't be used. Nothing was written.

`dklilo: cannot tell which partition DIR is on; pass --device /dev/...`
:   **install-uefi** could not map the ESP to a partition. Use **--device**.

`dklilo: DIR is on a TYPE filesystem mounted at PATH, not on a FAT partition.`
:   **install-uefi** found no EFI System Partition at *esp-dir*. Mount it, or
    name the partition with **--device**. Nothing was written.

`dklilo: cannot write PATH: ERROR`
:   The loader could not be written completely; any earlier one is unchanged.

`dklilo: PATH is written, but may not have reached the disk`
:   The sync failed. Do not rely on the new loader.

`dklilo: the loader is installed, but creating the boot entry failed`
:   The file was copied but efivarfs could not be written. Mount efivarfs, or
    use **--entry-file**.

`dklilo: config line N: ERROR`
:   **check** could not parse the configuration at line N.

`FAIL: LABEL: image PATH: ERROR`
:   **check** could not find or read that file.

# SECURITY CONSIDERATIONS

The installer writes raw disk sectors and needs privileges that allow it.

It writes only the locations it lists beforehand, and refuses to overwrite

unrecognised data in the stage 2 area. The boot menu password in

`dklilo.conf` is stored as a salted, slow hash (see **password**; the older

unsalted SHA-256 is still accepted). It guards editing the command line of

`restricted` entries and booting by hand from the menu. It does not guard

booting an entry as written, the prompt shown when there is no usable

configuration, or the files on disk. With UEFI Secure Boot on, the loader
requires it for all editing and manual booting (see **dklilo.conf**(5)).

With Secure Boot, the firmware verifies the loader and the kernels, which you
sign with your own key. The configuration, the command line and the initramfs
are **not** verified. See `docs/secure-boot.md`.

# COMPATIBILITY

Linux host for the tool. It is built for x86_64 by default, and for another

architecture with `zig build -Dtarget=aarch64-linux-none`. The loader boots

Linux and chainloads Windows on BIOS (MBR or GPT, x86 only) and on UEFI

(x86_64, AArch64, 32-bit ARM and RISC-V 64). x86_64, AArch64 and

RISC-V 64 are tested by booting Linux under QEMU with edk2 firmware; 32-bit

ARM is only built and its file names checked. None of the non-x86 loaders has

been run on real hardware. Built with Zig 0.17.1.

# LIMITATIONS

See the non-goals in the project's README and SPEC.md: no Secure Boot through
shim or Microsoft's keys, no

encrypted or LVM/RAID `/boot`, no btrfs RAID0/5/6, no NTFS or XFS readers, no

network boot, no 32-bit kernels. BIOS support is x86 only; UEFI is x86_64, AArch64, 32-bit ARM and RISC-V 64, with the testing limits above.

# SEE ALSO

**dklilo.conf**(5), **xorriso**(1), **efibootmgr**(8)

Project documentation: `README.md`, `SPEC.md`, `docs/boot-flow.md`.

# AUTHOR

Dakota Keeler and contributors.

# LICENSE

MIT. The full text is in the `LICENSE` file of the source tree.

# AVAILABILITY

Source code and issue tracker: <https://github.com/BearzRobotics/dklilo>

# VERSION

This manual describes dklilo version 0.0.7-rc.7.

