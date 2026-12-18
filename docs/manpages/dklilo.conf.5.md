# dklilo.conf(5)

## NAME

dklilo.conf - configuration file of the dklilo boot loader

## DESCRIPTION

`dklilo.conf` is read by the boot loader at boot time, not by the installer:
changing it takes effect at the next boot with nothing to reinstall. Its
syntax follows LILO's.

A flag such as `prompt` or `restricted` may be written alone; giving it the
value `no`, `false`, `off` or `0` turns it off. If a key is repeated, the last
one counts, and `dklilo check` warns.

Each line is `key = value`. Text after `#` is a comment (a `#` inside double
quotes is text). Values may be put in double quotes, which is needed for
values with spaces. Blank lines are ignored.

`image` and `other` start a boot entry. The keys after them belong to that
entry until the next `image` or `other`. Keys before the first entry are
global.

An empty or missing configuration is not an error: the loader then asks for a
kernel path and command line.

## FINDING THE FILE

The BIOS loader first looks on the partition that `dklilo install-bios`
recorded, for `\EFI\dklilo\dklilo.conf` (on FAT), `/boot/dklilo.conf`, then
`/dklilo.conf`. If none is there it says so and goes on as below.

Both loaders then try, in order:

1. `\EFI\dklilo\dklilo.conf` on every FAT volume of the boot disk;
2. `/boot/dklilo.conf`, then `/dklilo.conf`, on every volume of the boot disk;
3. the same on any other disk (UEFI).

Under BIOS the file is looked for on the boot disk only, but a `LABEL=`,
`UUID=` or `PARTUUID=` prefix in it may name a filesystem on any hard drive the
BIOS reports (up to 16), as under UEFI.

Volumes are partitions, or a whole disk with no partition table (a DVD, or
an ISO written to a stick).

## GLOBAL KEYS

`timeout = N`
:   Tenths of a second before the default entry boots. `0` boots at once
    without a menu. Absent: wait forever.

`delay = N`
:   LILO's name for the same wait as `timeout`, in tenths of a second. If both
    are given, `timeout` counts.

`boot = DEVICE`
:   LILO's install target. The loaders ignore it. `dklilo install-bios
    --config FILE` with no disk on the command line installs to this one, which
    has to be a whole disk, not a partition. `install-uefi` does not use it.

`unattended`
:   For a noisy serial line: a typed character, or noise, starts the
    `timeout` countdown over instead of stopping it, and the countdown always
    ends by booting the default entry. The arrow keys and Enter still work.

`nowarn`
:   `dklilo check`, and the installer commands that check a configuration,
    leave out their warnings (the lines that start `warn:`). Failures are still
    reported.

`default = LABEL`
:   The entry to boot by default. It must exist. Absent: the first entry.

`prompt`
:   Always show the menu. Without it, a configuration with a single entry
    and a `timeout` boots that entry without showing the menu.

`message = PATH`
:   A text file (up to 65535 bytes; a path as `image` takes) shown above the
    menu. Tabs are shown as spaces; other control characters, including LILO's
    form feed that cleared the screen, are dropped, and long lines are cut at
    the edge of the screen. Only as many lines are shown as leave room for
    the menu. Absent or unreadable: nothing is shown (`dklilo check` says
    which).

`menu-title = TEXT`
:   The heading of the menu instead of "dklilo boot menu". LILO allows 37
    characters; `dklilo check` warns beyond that, and the loader cuts it at the
    screen's width.

`menu-scheme = TEXT:HIGHLIGHT:BORDER:TITLE`
:   Colours of the menu, as in LILO. Each part is a foreground letter and a
    background letter from `k b g c r m y w` (black, blue, green, cyan, red,
    magenta, yellow, white); a capital foreground is the intense colour. Only
    the first part is needed: the highlight (the selected entry) defaults to
    the text colours reversed, and the border and title to the text colours.
    `wr:bw:wr:Yr` is LILO's own scheme. With a `menu-scheme`, dklilo draws a
    box of plain `+`, `-` and `|` characters round the entries in the border
    colour; without one the menu has no box. On UEFI and BIOS the colours go to the screen, and on
    a serial line they are sent as ANSI escapes.

`single-key`
:   A key that is the first letter of exactly one label (case ignored)
    boots that entry. `e` and `m` keep their meaning, so an entry starting
    with either must be chosen with the arrow keys. `dklilo check` warns about
    labels that share a first letter.

`serial = PORT,BAUD`
:   Parsed, but not used: the BIOS loader always uses COM1 at 115200 8N1, and
    the UEFI loader the firmware's console.

`resolution = WIDTHxHEIGHT`
:   The graphics mode the UEFI loader switches to before showing the menu,
    for example `1280x720`. A smaller mode makes the text larger. If the
    firmware has no such mode, nothing changes. Absent, or `auto`: the
    firmware's choice. The BIOS loader ignores it.

`password = HASH`
:   A hash of the password needed to edit the command line of `restricted`
    entries, and to boot by hand from the menu. Never store the password
    itself. `dklilo password` makes the line:

        password = pbkdf2-sha256$300000$<salt>$<hash>

    This is PBKDF2 with HMAC-SHA-256: iterations (1 to 5000000), a salt of 8
    to 64 bytes and a 32-byte hash, the last two in hexadecimal. The older
    form, 64 hexadecimal digits holding the SHA-256 of the password
    (`printf %s 'secret' | sha256sum`), is still accepted; it is unsalted and
    quick to guess, and `dklilo check` says so. Boot loaders older than 0.0.5
    know only the older form: with the newer one they treat the whole file as
    broken and prompt without a password. A password may be up to 256
    characters. After a wrong one the menu pauses.

    Unlike LILO's, it does not guard booting an entry as written. With no
    `restricted` entry, anyone can edit command lines; `dklilo check` warns.
    It also does not protect the prompt shown when there is no usable
    configuration, which includes a broken one.

    **With UEFI Secure Boot on** it is different: see SECURE BOOT.

## ENTRY KEYS

The keys `root`, `append`, `addappend`, `read-only`, `read-write`, `vga` and
`ramdisk` may also be given before the first entry. They are then the
defaults of every Linux entry that doesn't give its own; an entry's `append`
replaces a global one, as in LILO, while `addappend` adds to whichever
`append` applies.

`image = PATH`
:   Starts a Linux entry. The path of the kernel (a bzImage; on UEFI it must
    have the EFI stub).

`other = TARGET`
:   Starts an entry that chainloads another system. `windows` finds Windows
    Boot Manager (UEFI: `\EFI\Microsoft\Boot\bootmgfw.efi`, taken from the
    volume dklilo was loaded from, else from another volume of that disk, else
    from another disk, among those the firmware has made readable; BIOS:
    the NTFS partition with a Windows-style boot sector, preferring the active
    one). On BIOS, a partition number (`2`, `/dev/sda2`) selects the partition
    to chainload. On UEFI, any other value is the path of an EFI application
    on a FAT volume.

`alias = NAME`
:   A second name for the entry. `default` may use it. It must differ from
    every label and alias.

`boot-as = N`
:   BIOS only, `other` entries. The drive code (decimal, or hexadecimal with
    `0x`) the system is told it boots from. If dklilo itself was loaded from
    another drive code, BIOS disk calls (int 13h) are redirected as the system
    starts: calls for N reach the disk it is on, and calls for the code that
    disk really has reach what N was. DOS and Windows boot sectors that insist
    on `0x80` need it when the system is on a second disk. Before the first
    entry it applies to all `other` entries, and `master-boot` in an entry
    overrides it.

`master-boot`
:   BIOS only, `other` entries. Like `boot-as`, with the code 0x80 for a hard
    disk (0 for a floppy), whatever the disk really is. It is decided at boot
    time. Before the first entry it applies to all `other` entries and
    `boot-as` in an entry overrides it.

`map-drive = N` and `to = M`
:   BIOS only, `other` entries. Each `map-drive` line is followed by a `to`
    line: BIOS calls for drive N are sent to drive M. To swap two drives, give
    two pairs. Up to four pairs. They are added to whatever `boot-as` or
    `master-boot` says.

    The hook that does all this lives in the last kilobyte of conventional
    memory, which is taken off the size the BIOS reports so that the next
    system does not use it. The UEFI loader ignores these three keys: UEFI has
    no drive codes.

`label = NAME`
:   The name shown in the menu. Must be unique. Default: the file name of
    `image`, or the `other` target.

`root = VALUE`
:   Passed to the kernel as `root=VALUE`. The kernel cannot resolve
    `LABEL=` or `UUID=` without an initramfs, so use `PARTUUID=` or a device
    name if there is none (`dklilo check` warns about this).

`append = "OPTIONS"`
:   Added to the kernel command line after `root=`.

`addappend = "OPTIONS"`
:   Added after `append`: a global `append` for all entries plus options of
    this entry's own.

`literal = "COMMAND LINE"`
:   The whole kernel command line. It replaces `root`, `read-only`,
    `read-write`, `vga`, `ramdisk`, `append` and `addappend`. Not allowed
    before the first entry. (An `iso` entry still gets its
    `iso-scan/filename=`.)

`read-only`, `read-write`
:   Pass `ro` or `rw`, which says how the kernel first mounts the root.

`vga = MODE`
:   Passes `vga=`: `normal`, `ext` (or `extended`), `ask`, or a number in
    decimal or `0x` hexadecimal. It matters on BIOS; UEFI kernels ignore it.

`ramdisk = SIZE`
:   Passes `ramdisk_size=` in KiB. The size is a number, with `k` (the
    default) or `m`. `0` passes nothing, and so cancels a global one.

The command line is built in this order: `root=`, `ro` or `rw`, `vga=`,
`ramdisk_size=`, `append`, `addappend`.

`initrd = PATH`
:   An initramfs. May be repeated; the files are concatenated in order, each
    padded to a 4-byte boundary, which the kernel unpacks as one.

`iso = PATH`
:   Boots from an ISO file stored on a filesystem instead of from the entry's
    own: `image` and `initrd` are then paths inside the ISO. The ISO is read
    in place, not copied into memory. The kernel command line gets
    `iso-scan/filename=PATH` appended after `root=` and `append`, which the
    initramfs of live distributions use to find the ISO. `PATH` may carry a
    `LABEL=`, `UUID=` or `PARTUUID=` prefix (see PATHS). Linux entries only.

`subvol = PATH`
:   For btrfs: the subvolume that contains `image` and `initrd`, as a path
    under the top-level subvolume. Default: the filesystem's default subvolume.

`restricted`
:   Editing this entry's command line needs the password. Without a
    `password` it does nothing. Before the first entry it applies to every
    entry that doesn't say otherwise; `restricted = no` turns it off.

`mandatory`
:   Booting the entry needs the password, even as written, and also when its
    countdown ends: the menu then asks. Implies `restricted`. Before the first
    entry it applies to every entry. It needs a `password` to do anything.

`bypass`
:   No password for this entry: neither to boot nor to edit it (but
    `m`, and Secure Boot's rules, still apply). It is for the entries that
    a global `restricted` or `mandatory` would otherwise guard. Entries only.

`password = HASH`
:   A password of this entry's own, in the same form as the global one, used
    instead of the global one for `restricted` and `mandatory`.

`optional`
:   `dklilo check` only warns when this entry's files are missing, and the
    configuration still passes. LILO leaves such an entry out of its map; the
    loader here shows it and fails when it is chosen. Before the first entry,
    it applies to all.

## BOOT LOADER ENTRY FILES (bls)

`bls = PATH`
:   Starts an entry that stands for a directory of Boot Loader Specification
    files, usually `loader/entries`. Some systems (Bazzite, Fedora Atomic and
    other ostree systems, Fedora) install each kernel under a new name and
    describe it in such a file. Naming the directory instead of a kernel means
    nothing has to be rewritten when they update. `PATH` takes a volume prefix
    (see PATHS), and the paths inside the files are read on that same volume.

    When the loader starts, the entry is replaced by one menu entry for each
    `*.conf` file, newest `version` first: the newest has the entry's `label`
    (default `linux`), older ones `label-2`, `label-3`. So `default =` with the
    label follows the newest. From each file `title`, `version`, `linux`,
    `initrd` and `options` are used; `devicetree`, `efi` and boot counting are
    not, and words starting with `$` (GRUB variables) are dropped. At most 32
    files of up to 16 KiB are read.

    Keys allowed in the entry: `label`, `append` and `addappend` (added after
    the file's `options`; global ones apply too), `subvol` (the btrfs subvolume
    holding the directory and the files), `alias` (names the newest),
    `password`, `restricted`, `mandatory`, `bypass`, `optional`. `root`,
    `initrd` and the other `image` keys are not: the files say.

    A directory that can't be read, or with no usable file, gives no entry: the
    loader says why, waits 3 seconds and shows the rest.

    For Bazzite installed with its usual partitions, `/boot` is a separate
    ext4 filesystem, so:

        bls = UUID=00112233-4455-6677-8899-aabbccddeeff:/loader/entries
            label = bazzite

    `dklilo config` finds such directories and writes this for you. The entry
    files are not verified by Secure Boot, like the configuration itself.

## PATHS

A path is absolute. Without a prefix it refers to the filesystem the
configuration was read from. A prefix selects another one:

    LABEL=boot:/vmlinuz
    UUID=1b0e3c2a-...:/vmlinuz      (ext4, btrfs)
    PARTUUID=4a6f8c21-02:/vmlinuz   (GPT GUID, or MBR signature-NN)

A configuration stored on the ESP therefore normally names its kernel with a
prefix. `UUID=` does not match FAT or ISO 9660 volumes. When more than one volume
matches a prefix, one on the same disk as the configuration is preferred, so
that a cloned disk or a USB stick does not take over.

A command line (`root=`, `append` and what dklilo adds) may be up to 2047
bytes. A path must name a regular file, or a symlink to one.

Journals and btrfs logs are not replayed. On a filesystem that was not
unmounted cleanly, the loader warns, and may see files as they were earlier.
A volume with a feature the loader does not know is not read.

Supported filesystems: ext2, ext3, ext4, btrfs (single, DUP and RAID1 profiles;
zlib, LZO and zstd compression), FAT12/16/32 and ISO 9660 with Rock Ridge.

## THE MENU

Up/Down choose an entry and Enter boots it; a list too long for the screen
scrolls. `e` edits the kernel command line on a screen of its own
(Enter boots, Esc goes back), where a long line wraps onto further rows and
scrolls once it fills them; Left, Right, Up, Down, Home and End move in it.
For a `restricted` entry it asks for the password first, and a `mandatory`
entry asks for it before it boots. `m` boots a kernel by hand: it asks for the kernel's path and a
command line, after the password if one is configured. Any key stops the
countdown. The menu appears on the screen and on the serial port at the same
time.

After a boot fails, or returns to the loader, the menu is shown and waits for a
key, even if the configuration would boot without it.

## GRAPHICS MENU

On UEFI, a picture can be the background of the menu, as in LILO's `bitmap`
menu. The keys are LILO's, and a `lilo.conf` that has them keeps its picture.
The BIOS loader ignores them and shows the text menu.

`bitmap = FILE`
:   An uncompressed BMP of 640x480 pixels, with 1, 4, 8 or 24 bits per pixel
    (LILO's own pictures have 4). The path is read as `image` is. A picture of
    another size is cut or leaves black. If the file is missing or not usable,
    or the firmware has no graphics output, or the screen is smaller than
    640x480, the loader says why and shows the text menu instead.

`bmp-colors = FG,BG,SH,HFG,HBG,HSH`
:   The colours of the entries, as numbers of the picture's palette: text,
    background and shadow, then the same for the selected entry. Any may be
    left out: no background means the picture shows through, no shadow means
    none. Without this key the text is light grey and the selected entry is
    black on grey. A 24-bit picture has no palette, so the defaults are used.

`bmp-table = X,Y,NCOL,NROW,XSEP,SPILL`
:   Where the entries go. `X` and `Y` are the top left corner in character
    cells (columns 1 to 80, rows 1 to 30; the cell is 8x16 pixels). A `p`
    after a number makes it pixels. `NCOL` columns (up to 5) of `NROW` entries
    each, with `XSEP` character cells from one column's left edge to the next's,
    and `SPILL` entries in a column before the next one is used (at most
    `NROW`). Only `X` and `Y` are needed; the table is then one column of
    ten. Without the key the table is at column 11, row 11. A longer list
    scrolls to keep the selection in view.

`bmp-timer = X,Y,FG,BG,SH`
:   Where the countdown is shown (as seconds), and its colours. Without this
    key no countdown is drawn; `bmp-timer = none` says so outright.

Only the entries and the countdown are drawn over the picture; the picture
should hold the title and any help text. The keys are the text menu's: arrows,
Enter, `e`, `m`, and `single-key`. The password and command-line prompts are
drawn in the same font, on black, over the picture.

dklilo draws its own 8x16 text (the firmware's text screen cannot be used over a
picture), and shows the 640x480 picture at the largest whole-number scale that
fits the screen, centred on black: on a 1920x1080 screen it is doubled. The
screen's mode is not changed unless `resolution` says so. `dklilo check` opens
the picture and reports its size, a missing file, and colour numbers the
palette doesn't have.

## LILO COMPATIBILITY

A `lilo.conf` can be used as a start. The syntax is the same, and these LILO
keys are accepted anywhere in the file, with or without a value, and do
nothing, because they describe how LILO installs itself (its map file, boot
sector, BIOS disk geometry, RAID and device handling), which dklilo does not
need: `map`, `backup`, `force-backup`, `compact`, `install`, `fix-table`,
`ignore-table`, `change-rules`, `lba32`, `linear`, `geometric`, `disk`,
`disktab`, `bios-passes-dl`, `large-memory`, `static-BIOS-codes`,
`suppress-boot-time-BIOS-data`, `noraid`, `raid-extra-boot`, `nodevcache`,
`el-torito-bootable-CD` and `verbose`. (`install` chooses among LILO's `text`,
`menu` and `bmp` interfaces; dklilo has one menu.) `dklilo check` lists the
ones a file uses, once each; the loader says nothing.

`loader`, `table` and `unsafe` (of `other`) are accepted and ignored too:
dklilo has one chain loader of its own, and passes on the partition entry
without needing a table.

These LILO keys are accepted, anywhere in the file and with or without a
value, and also do nothing, for things dklilo doesn't do: `change` (with
`automatic`, `partition`, `set`, `activate` and `deactivate`) rewrites
partition tables; `lock` and `fallback` store a command line on the disk,
which dklilo never writes to; `nokbdefault`, `nokbdisable`, `vmdefault`,
`vmwarn` and `vmdisable` depend on telling a PC with a keyboard, or a real
machine, from a headless or virtual one. `dklilo check` lists them on a line
of their own.

`bmp-retain` (keep the picture for the kernel) is accepted and does nothing.
The other graphics-menu keys work; see GRAPHICS MENU.

`root = current` means the root of the running system, which a boot loader
cannot know: no `root=` is passed, and `dklilo check` says so.

A line ending in a backslash is joined to the next one, as in LILO; the
next line's leading blanks are dropped.

Any other key that is not described on this page makes the file unusable
(`dklilo check` names the line), as before. The plan for the rest of LILO's
keys is in `docs/roadmap-lilo-compat.md`.

## SECURE BOOT

With UEFI Secure Boot on, `e` (on any entry, `restricted` or not) and `m`
need `password`, and without a `password` line they are refused. With no
entries, the manual prompt needs the password. With no configuration, or a
broken one, there is no prompt: dklilo returns to the firmware, so keep other
boot media and run `dklilo check` after each change. Booting an entry as
written needs no password.

**This file is not signed or verified**, and neither are the command line and
the initramfs. Whoever can change the file can change what boots and how, and
can remove or replace the password. See `docs/secure-boot.md`.

## EXAMPLE

    # /boot/dklilo.conf
    timeout = 50
    default = dkrescue
    prompt

    image   = /boot/vmlinuz-6.19-dkrescue
        label  = dkrescue
        root   = PARTUUID=4a6f8c21-02
        append = "ro quiet"
        initrd = /boot/initrd.img

    image   = /boot/vmlinuz-6.19-dkrescue
        label  = dkrescue-safe
        root   = PARTUUID=4a6f8c21-02
        append = "ro nomodeset"

    other   = windows
        label  = Windows

## SEE ALSO

`dklilo`(1). `dklilo config` writes a first configuration, and `dklilo check` verifies a configuration with the same code the loader uses:
every `image` and `initrd` must exist, labels must be unique.

This page describes dklilo version 0.0.7-rc.6.
