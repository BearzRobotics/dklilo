//! `dklilo`: installs and checks the boot loader. Static, no libc.
//!
//!   dklilo check [conf] [--device DEV]
//!   dklilo password [--iterations N]
//!   dklilo install-bios <disk> [--config FILE [--replace-config] | --config-partition N|none] [--force] [--yes]
//!   dklilo install-uefi <esp-dir> [--removable [--force]] [--config FILE [--replace-config]] [--loader FILE] [--replace-signed] [--entry-file F] [--device DEV] [--yes]
//!   dklilo config [--boot DIR] [-o FILE] [--force] [--root DEV] [--append STR] [--no-windows] [--no-bls]
//!   dklilo mkiso-images <dir> [--loader FILE]
//!   dklilo efi-loader <file> [--arch ARCH] [--force]
//!   dklilo isohybrid <iso> [--yes]
//!
//! Every disk write is listed first and needs --yes or a typed confirmation.

const std = @import("std");
const common = @import("common");
const build_options = @import("build_options");
const plan = @import("plan.zig");
const fat12 = @import("fat12.zig");
const genconfig = @import("genconfig.zig");
const addmissing = @import("addmissing.zig");
const bootvars = @import("bootvars.zig");
const blockinfo = @import("blockinfo.zig");
const mounts = @import("mounts.zig");
const safefile = @import("safefile.zig");
const pe = @import("pe.zig");
const arch_mod = @import("arch.zig");
const Arch = arch_mod.Arch;

const Io = std.Io;

const stage1_image = @embedFile("stage1.bin");
const stage2_image = @embedFile("stage2.bin");
const cdstub_image = @embedFile("cdstub.bin");
/// The UEFI loader for each architecture; every one is embedded so the tool can
/// prepare a disk for a machine of a different architecture.
fn efiImage(a: Arch) []const u8 {
    return switch (a) {
        .x64 => @embedFile("dkliloX64.efi"),
        .aa64 => @embedFile("dkliloAA64.efi"),
        .arm => @embedFile("dkliloARM.efi"),
        .riscv64 => @embedFile("dkliloRISCV64.efi"),
    };
}

/// Parses `--arch` values, or reports the valid ones.
fn parseArch(v: []const u8) ?Arch {
    return arch_mod.parse(v) orelse {
        err("dklilo: unknown architecture '{s}' (use x64, aa64, arm or riscv64)\n", .{v});
        return null;
    };
}

var io_global: Io = undefined;
var gpa_global: std.mem.Allocator = undefined;
/// Freed when the program ends.
var arena_global: std.mem.Allocator = undefined;

fn print(file: Io.File, comptime fmt: []const u8, args: anytype) void {
    // Long paths make long lines: none may be dropped.
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch
        std.fmt.allocPrint(arena_global, fmt, args) catch return;
    file.writeStreamingAll(io_global, s) catch {};
}

/// `nowarn` in the configuration being checked.
var nowarn = false;

fn out(comptime fmt: []const u8, args: anytype) void {
    if (comptime std.mem.startsWith(u8, fmt, "warn:")) {
        if (nowarn) return;
    }
    print(Io.File.stdout(), fmt, args);
}

fn err(comptime fmt: []const u8, args: anytype) void {
    print(Io.File.stderr(), fmt, args);
}

/// Whether an argument is meant as an option, so an unknown one is not taken
/// for a path.
fn isOption(a: []const u8) bool {
    return a.len > 1 and a[0] == '-';
}

const help_text =
    \\Usage: dklilo COMMAND [OPTIONS]
    \\
    \\Set up a configuration:
    \\
    \\  config                      Write a first dklilo.conf
    \\      --boot DIR                Where the kernels are (default /boot)
    \\      -o FILE                   Write to FILE, not standard output
    \\      --force                   Overwrite that FILE
    \\      --root DEV                Root device to put in the entries
    \\      --append STR              Kernel options (default "ro quiet")
    \\      --no-windows              Add no Windows entry
    \\      --no-bls                  Do not look for boot loader entry files
    \\      --label-style plain|versioned
    \\                                Entry names: linux, linux-VER (default) or
    \\                                NAME VER
    \\      --os-name NAME            Product name for versioned labels
    \\                                (default: os-release NAME)
    \\
    \\  config --add-missing         Add entries for kernels the configuration lacks
    \\      --config FILE             The configuration (default /boot/dklilo.conf)
    \\      --boot DIR                Where the kernels are (default /boot)
    \\      --dry-run                 Show what would be added (exit 3 if anything)
    \\      --no-backup               Do not keep the old file as FILE.old
    \\      --yes                     Do not ask
    \\
    \\  check [CONF]                Check a configuration (default /boot/dklilo.conf)
    \\      --device DEV              Check the one on DEV, found as the loader would
    \\
    \\  password                    Make a "password =" line
    \\      --iterations N            How much work each guess takes
    \\
    \\Install the boot loader:
    \\
    \\  install-bios [DISK]         Install on a BIOS disk, such as /dev/sda
    \\                                (DISK may be left out with --config:
    \\                                its "boot =")
    \\      --config-partition N      Record the partition that holds dklilo.conf
    \\                                (or "none")
    \\      --force                   Replace an older dklilo of unknown length
    \\
    \\  install-uefi ESP-DIR        Install on a mounted EFI System Partition
    \\      --arch ARCH               x64, aa64, arm or riscv64
    \\      --removable               Install as the fallback loader, no boot entry
    \\      --force                   With --removable, replace another loader
    \\      --loader FILE             Install FILE, such as a signed loader
    \\      --replace-signed          Let an unsigned loader replace a signed one
    \\      --entry-file FILE         Write the boot entry to FILE, not the firmware
    \\      --device DEV              The partition ESP-DIR is on
    \\
    \\  Both installers also take:
    \\      --config FILE             Install FILE as the configuration
    \\      --replace-config          Replace a different one (kept as .old)
    \\      --yes                     Don't ask before writing
    \\
    \\Build images and loaders:
    \\
    \\  mkiso-images DIR            Write the boot images for an ISO into DIR
    \\      --arch ARCH
    \\      --loader FILE
    \\
    \\  efi-loader FILE             Write the unsigned UEFI loader, to be signed
    \\      --arch ARCH
    \\      --force                   Overwrite FILE
    \\
    \\  isohybrid ISO               Make a built ISO boot from USB under BIOS
    \\      --yes                     Don't ask before writing
    \\
    \\Exit status: 0 success or help, 1 failure or declined, 2 bad usage,
    \\3 "config --add-missing --dry-run" found something to add.
    \\
    \\"dklilo COMMAND --help" or "dklilo help COMMAND" describes one command.
    \\"dklilo --version" shows the version. After "--", every argument is a
    \\path, even one that starts with "-". dklilo(1) and dklilo.conf(5) say more.
    \\
;

/// For a command line that can't be understood.
fn usage() u8 {
    err(help_text, .{});
    return 2;
}

/// One command: its help, and which of its options take a value (so that
/// "-h" given as a value is not taken for a request for help).
const Command = struct {
    name: []const u8,
    values: []const []const u8,
    help: []const u8,
};

const commands = [_]Command{
    .{ .name = "check", .values = &.{ "--device", "--mountinfo", "--efivars" }, .help =
    \\Usage: dklilo check [CONF] [--device DEV]
    \\
    \\Check a configuration (default /boot/dklilo.conf): its syntax, and that
    \\every kernel, initrd and device it names can be found. With Secure Boot on
    \\on this machine, a configuration without a password is a problem.
    \\
    \\  --device DEV   Check the configuration on DEV, found as the loader would
    \\
    \\Exit status: 0 no problem found, 1 a problem found, 2 bad usage.
    \\
    },
    .{ .name = "password", .values = &.{"--iterations"}, .help =
    \\Usage: dklilo password [--iterations N]
    \\
    \\Ask for a password and print a "password =" line for dklilo.conf.
    \\
    \\  --iterations N   How much work each guess takes, 1 to 5000000
    \\                   (default 300000)
    \\
    },
    .{ .name = "install-bios", .values = &.{ "--config", "--system-root", "--config-partition", "--mountinfo" }, .help =
    \\Usage: dklilo install-bios [DISK] [OPTIONS]
    \\
    \\Install the boot loader on a BIOS disk, such as /dev/sda (the whole disk,
    \\not a partition). DISK may be left out with --config: its "boot =" is used.
    \\
    \\  --config FILE            Install FILE as the configuration
    \\  --replace-config         Replace a different one (kept as .old)
    \\  --config-partition N     Record the partition that holds dklilo.conf
    \\                           (or "none"); not with --config
    \\  --force                  Replace an older dklilo of unknown length
    \\  --yes                    Don't ask before writing
    \\
    \\Every write is listed first and needs --yes or a typed "yes".
    \\
    },
    .{ .name = "install-uefi", .values = &.{ "--arch", "--loader", "--config", "--system-root", "--entry-file", "--device", "--mountinfo" }, .help =
    \\Usage: dklilo install-uefi ESP-DIR [OPTIONS]
    \\
    \\Install on a mounted EFI System Partition.
    \\
    \\  --arch ARCH          x64, aa64, arm or riscv64
    \\  --removable          Install as the fallback loader, no boot entry
    \\  --force              With --removable, replace another loader
    \\  --loader FILE        Install FILE, such as a signed loader
    \\  --replace-signed     Let an unsigned loader replace a signed one
    \\  --entry-file FILE    Write the boot entry to FILE, not the firmware
    \\  --device DEV         The partition ESP-DIR is on
    \\  --config FILE        Install FILE as the configuration
    \\  --replace-config     Replace a different one (kept as .old)
    \\  --yes                Don't ask before writing
    \\
    },
    .{ .name = "config", .values = &.{ "--label-style", "--os-name", "--config", "--boot", "-o", "--root", "--append", "--mountinfo", "--scan" }, .help =
    \\Usage: dklilo config [OPTIONS]
    \\       dklilo config --add-missing [OPTIONS]
    \\
    \\Write a first dklilo.conf, or add entries for kernels one lacks.
    \\
    \\  --boot DIR                Where the kernels are (default /boot)
    \\  --root DEV                Root device to put in the entries
    \\  --append STR              Kernel options (default "ro quiet")
    \\  --label-style plain|versioned
    \\                            Entry names: linux, linux-VER (default) or
    \\                            NAME VER
    \\  --os-name NAME            Product name for versioned labels
    \\
    \\Without --add-missing:
    \\  -o FILE                   Write to FILE, not standard output
    \\  --force                   Overwrite that FILE
    \\  --no-windows              Add no Windows entry
    \\  --no-bls                  Do not look for other systems' boot loader
    \\                            entry files (Bazzite, Fedora)
    \\
    \\Only with --add-missing:
    \\  --config FILE             The configuration (default /boot/dklilo.conf)
    \\  --dry-run                 Show what would be added (exit 3 if anything)
    \\  --no-backup               Do not keep the old file as FILE.old
    \\  --yes                     Do not ask
    \\
    },
    .{ .name = "mkiso-images", .values = &.{ "--arch", "--loader" }, .help =
    \\Usage: dklilo mkiso-images DIR [--arch ARCH] [--loader FILE]
    \\
    \\Write the boot images for an ISO into DIR.
    \\
    \\  --arch ARCH     x64, aa64, arm or riscv64
    \\  --loader FILE   Use FILE as the UEFI loader
    \\
    },
    .{ .name = "efi-loader", .values = &.{"--arch"}, .help =
    \\Usage: dklilo efi-loader FILE [--arch ARCH] [--force]
    \\
    \\Write the unsigned UEFI loader to FILE, to be signed.
    \\
    \\  --arch ARCH   x64, aa64, arm or riscv64
    \\  --force       Overwrite FILE
    \\
    },
    .{ .name = "isohybrid", .values = &.{}, .help =
    \\Usage: dklilo isohybrid ISO [--yes]
    \\
    \\Make a built ISO boot from USB under BIOS.
    \\
    \\  --yes   Don't ask before writing
    \\
    },
};

fn findCommand(name: []const u8) ?*const Command {
    for (&commands) |*c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

fn isHelpFlag(a: []const u8) bool {
    return std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help");
}

/// What `main` hands a command: its arguments with the "--" removed, and the
/// arguments after it made into paths ("-x" becomes "./-x"), so that no
/// parser takes one for an option.
const Prepared = union(enum) {
    args: []const [:0]const u8,
    /// Help was asked for; it has been printed.
    help,
    /// A diagnostic has been printed.
    bad,
};

fn prepare(cmd: *const Command, args: []const [:0]const u8) !Prepared {
    var end = args.len;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            end = i;
            break;
        }
        const takes_value = for (cmd.values) |v| {
            if (std.mem.eql(u8, a, v)) break true;
        } else false;
        if (takes_value) {
            if (i + 1 >= args.len or std.mem.eql(u8, args[i + 1], "--")) {
                err("dklilo: option {s} requires an argument\n", .{a});
                return .bad;
            }
            i += 1;
        } else if (isHelpFlag(a)) {
            out("{s}", .{cmd.help});
            return .help;
        }
    }
    if (end == args.len) return .{ .args = args };
    const list = try arena_global.alloc([:0]const u8, args.len - 1);
    @memcpy(list[0..end], args[0..end]);
    for (args[end + 1 ..], end..) |a, k| {
        list[k] = if (isOption(a)) try std.fmt.allocPrintSentinel(arena_global, "./{s}", .{a}, 0) else a;
    }
    return .{ .args = list };
}

// ---- devices ---------------------------------------------------------------

/// A disk or image file, read and written by byte offset.
const Device = struct {
    file: Io.File,
    size: u64,
    /// The disk's logical sector size; 512 for an image file.
    sector_size: u32 = 512,

    fn open(path: []const u8, write: bool) !Device {
        const f = try Io.Dir.cwd().openFile(io_global, path, .{ .mode = if (write) .read_write else .read_only });
        var size = f.length(io_global) catch 0;
        var sector_size: u32 = 512;
        if (size == 0) {
            // Block devices report no length; ask the kernel. BLKGETSIZE64 is
            // _IOR(0x12, 114, size_t): the number depends on the word size,
            // the result is 64 bits either way.
            var bytes: u64 = 0;
            const BLKGETSIZE64: u32 = if (@sizeOf(usize) == 8) 0x80081272 else 0x80041272;
            if (std.os.linux.ioctl(f.handle, BLKGETSIZE64, @intFromPtr(&bytes)) == 0) size = bytes;
        }
        var logical: c_int = 0;
        const BLKSSZGET: u32 = 0x1268;
        const rc = std.os.linux.ioctl(f.handle, BLKSSZGET, @intFromPtr(&logical));
        if (std.os.linux.errno(rc) == .SUCCESS and logical >= 512 and logical <= common.blockdev.max_sector_size)
            sector_size = @intCast(logical);
        return .{ .file = f, .size = size, .sector_size = sector_size };
    }
    fn close(self: *Device) void {
        self.file.close(io_global);
    }
    /// Drops what Linux has cached of a block device. A whole disk is cached
    /// apart from its partitions, so what was read from it earlier stays as it
    /// was while a filesystem mounted from a partition changes the disk. Needs
    /// privileges; without them nothing is dropped. Does nothing to a file.
    fn dropCache(self: *Device) void {
        const BLKFLSBUF: u32 = 0x1261;
        _ = std.os.linux.ioctl(self.file.handle, BLKFLSBUF, 0);
    }
    fn readAt(self: *Device, off: u64, buf: []u8) !void {
        const n = try self.file.readPositionalAll(io_global, buf, off);
        if (n != buf.len) return error.ShortRead;
    }
    fn writeAt(self: *Device, off: u64, data: []const u8) !void {
        try self.file.writePositionalAll(io_global, data, off);
    }
    fn blockDev(self: *Device) common.blockdev.BlockDev {
        return .{ .ctx = self, .readSectorsFn = read, .sector_size = self.sector_size, .sector_count = self.size / self.sector_size };
    }
    fn read(ctx: *anyopaque, lba: u64, buf: []u8) common.blockdev.Error!void {
        const self: *Device = @ptrCast(@alignCast(ctx));
        self.readAt(lba * self.sector_size, buf) catch return error.IoError;
    }
};

/// The device number of the block device `path` names (symlinks followed), or
/// null if it names something else or nothing.
fn blockDeviceNumber(path: []const u8) ?struct { major: u32, minor: u32 } {
    const linux = std.os.linux;
    const z = arena_global.dupeSentinel(u8, path, 0) catch return null;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &st)) != .SUCCESS) return null;
    if (st.mode & linux.S.IFMT != linux.S.IFBLK) return null;
    return .{ .major = st.rdev_major, .minor = st.rdev_minor };
}

fn confirm(yes: bool) bool {
    if (yes) return true;
    out("Proceed? Type 'yes': ", .{});
    var buf: [64]u8 = undefined;
    var r = Io.File.stdin().reader(io_global, &buf);
    const line = r.interface.takeDelimiterExclusive('\n') catch return false;
    return std.mem.eql(u8, std.mem.trim(u8, line, " \r\t"), "yes");
}

/// Does `path` (symlinks followed) name a partition's block device? Anything
/// that is not a block device, an image file for one, is not.
fn namesPartition(path: [:0]const u8) !bool {
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    // A path that cannot be examined is left to the open to report.
    if (linux.errno(linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .TYPE = true }, &st)) != .SUCCESS) return false;
    if (st.mode & linux.S.IFMT != linux.S.IFBLK) return false;
    var sys = try Io.Dir.cwd().openDir(io_global, "/sys/dev/block", .{});
    defer sys.close(io_global);
    return blockinfo.isPartition(io_global, sys, st.rdev_major, st.rdev_minor);
}

// ---- install-bios ----------------------------------------------------------

/// The `boot =` of the configuration `file`, as the disk to install to.
fn bootFromConfig(file: []const u8) !?[:0]const u8 {
    const data = Io.Dir.cwd().readFileAlloc(io_global, file, arena_global, .limited(1 << 20)) catch |e| {
        err("dklilo: cannot read {s}: {s}\n", .{ file, @errorName(e) });
        return null;
    };
    var diag = common.config.Diagnostic{};
    var cfg = common.config.parse(arena_global, data, &diag) catch |e| {
        err("dklilo: {s} line {d}: {s}\n", .{ file, diag.line, @errorName(e) });
        return null;
    };
    defer cfg.deinit();
    const boot = cfg.boot orelse {
        err("dklilo: no disk given, and {s} has no 'boot =' line\n", .{file});
        return null;
    };
    out("Installing to {s}, from 'boot =' in {s}\n", .{ boot, file });
    const z = try arena_global.allocSentinel(u8, boot.len, 0);
    @memcpy(z, boot);
    return z;
}

fn installBios(args: []const [:0]const u8) !u8 {
    var disk_path: ?[:0]const u8 = null;
    var yes = false;
    var force = false;
    var config_choice: ConfigChoice = .automatic;
    var config_file: ?[]const u8 = null;
    var replace_config = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--yes")) {
            yes = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, a, "--config") and i + 1 < args.len) {
            i += 1;
            config_file = args[i];
        } else if (std.mem.eql(u8, a, "--replace-config")) {
            replace_config = true;
        } else if (std.mem.eql(u8, a, "--system-root") and i + 1 < args.len) {
            i += 1;
            system_root = args[i];
        } else if (std.mem.eql(u8, a, "--config-partition") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "none")) {
                config_choice = .none;
            } else {
                const n = std.fmt.parseInt(u8, args[i], 10) catch return usage();
                config_choice = .{ .partition = n };
            }
        } else if (std.mem.eql(u8, a, "--mountinfo") and i + 1 < args.len) {
            i += 1;
            mountinfo_override = args[i];
        } else if (disk_path == null and !isOption(a)) disk_path = a else return usage();
    }
    // LILO's `boot =` names the disk when none is given.
    const path = disk_path orelse (try bootFromConfig(config_file orelse return usage())) orelse return 1;
    if (replace_config and config_file == null) return usage();
    // A custom configuration settles which partition is recorded.
    if (config_file != null and config_choice != .automatic) return usage();
    const partition = namesPartition(path) catch |e| {
        err("dklilo: cannot tell whether {s} is a disk or a partition: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    if (partition) {
        err("dklilo: {s} is a partition. install-bios takes the whole disk (for example /dev/sda, not /dev/sda1).\n", .{path});
        return 1;
    }

    var dev = Device.open(path, true) catch |e| {
        err("dklilo: cannot open {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    defer dev.close();
    if (dev.sector_size != 512) {
        err("dklilo: {s} has {d}-byte sectors; the BIOS loader can only be installed on 512-byte ones.\n", .{ path, dev.sector_size });
        return 1;
    }

    // The plan needs the start of the disk: the MBR, GPT, the gap and the BIOS
    // boot partition. Tools align the first partition to 1 MiB, so a BIOS boot
    // partition normally spans 1-2 MiB; one placed further in is read apart.
    const head_len: usize = @intCast(@min(dev.size, 4 * 1024 * 1024));
    const head = try gpa_global.alloc(u8, head_len);
    defer gpa_global.free(head);
    try dev.readAt(0, head);

    var far: ?plan.Area = null;
    if (plan.biosBootPartition(head)) |bb| {
        // Typed: `@min` with a constant would give a type too narrow for the
        // byte count.
        const sectors: u64 = @min(bb.sectors, plan.max_stage2_sectors);
        const disk_sectors = dev.size / plan.sector_size;
        if (bb.lba < disk_sectors and sectors <= disk_sectors - bb.lba and
            (bb.lba + sectors) * plan.sector_size > head.len)
        {
            const data = try arena_global.alloc(u8, @intCast(sectors * plan.sector_size));
            try dev.readAt(bb.lba * plan.sector_size, data);
            far = .{ .lba = bb.lba, .data = data };
        }
    }

    const padded = try gpa_global.alloc(u8, plan.max_stage2_sectors * plan.sector_size);
    defer gpa_global.free(padded);
    const p = plan.planBios(head, stage1_image, stage2_image, padded, force, far) catch |e| {
        switch (e) {
            error.ForeignData => err("dklilo: the space for stage 2 holds data that is not zeros or an older dklilo.\n  Refusing to overwrite it (another boot loader may live there).\n", .{}),
            error.NoRoom => err("dklilo: not enough room before the first partition for stage 2 ({d} bytes).\n", .{stage2_image.len}),
            error.BiosBootTooSmall => err("dklilo: the BIOS boot partition is too small for stage 2 ({d} bytes).\n", .{stage2_image.len}),
            error.NoBiosBootPartition => err("dklilo: this GPT disk has no BIOS boot partition (type EF02) to hold stage 2.\n", .{}),
            error.NoPartitionTable => err("dklilo: {s} has no partition table (no 0x55AA MBR signature).\n", .{path}),
            error.BadImage => err("dklilo: internal error: bad embedded boot images.\n", .{}),
            error.UnrecordedStage2 => err("dklilo: an older dklilo stage 2 is there, but the MBR no longer records its length,\n  so what follows it cannot be checked. If nothing else uses that space, repeat with --force.\n", .{}),
            error.FilesystemBootSector => err("dklilo: {s} starts with a filesystem's boot sector, not a partition table. Refusing:\n  installing would destroy that filesystem. Give the whole disk.\n", .{path}),
            error.BadPartitionTable => err("dklilo: {s} has no valid MBR partition table (bad status byte in an entry).\n", .{path}),
            error.NoPartitions => err("dklilo: the partition table of {s} is empty.\n", .{path}),
        }
        return 1;
    };

    var custom: ?CustomConfig = null;
    if (config_file) |file| {
        custom = (try prepareConfig(.{
            .source = file,
            .destination = try systemConfigPath(),
            .disk = path,
            .firmware = .bios,
            .replace = replace_config,
        })) orelse return 1;
    }
    const found: ConfigRecord = if (custom) |c| .{
        .record = c.record,
        .note = try std.fmt.allocPrint(arena_global, "  configuration: recorded as partition {d}\n", .{c.number}),
    } else (try configRecord(path, config_choice, p.previous_record)) orelse return 1;
    plan.setConfigRecord(padded, found.record);

    out("Installing the BIOS boot loader on {s}:\n", .{path});
    if (custom) |c| c.describe();
    const writes = p.writes();
    for (writes) |w| out("  write {s}: offset {d}, {d} bytes\n", .{ w.what, w.offset, w.data.len });
    out("  stage 2 at LBA {d} ({d} sectors)\n", .{ p.stage2_lba, p.stage2_sectors });
    out("{s}", .{found.note});
    const cleared = p.writes()[0].data.len / plan.sector_size - p.stage2_sectors;
    if (cleared > 0) out("  note: the write also zeroes {d} more sectors left by a longer older stage 2\n", .{cleared});
    if (p.replaces_boot_code) out("  note: the existing MBR boot code will be replaced\n", .{});
    if (!confirm(yes)) {
        out("Aborted; nothing was written.\n", .{});
        return 1;
    }
    if (custom) |c| if (!c.install()) return 1;
    // Each write is on the disk before the next starts, so the MBR never
    // points at a stage 2 that isn't there.
    for (writes) |w| {
        dev.writeAt(w.offset, w.data) catch |e| {
            err("dklilo: writing {s} to {s} failed: {s}. The boot loader is not installed.\n", .{ w.what, path, @errorName(e) });
            return 1;
        };
        dev.file.sync(io_global) catch |e| {
            err("dklilo: {s} may not have reached {s}: {s}. The boot loader may not be installed.\n", .{ w.what, path, @errorName(e) });
            return 1;
        };
    }
    out("Done.\n", .{});
    return 0;
}

const ConfigChoice = union(enum) { automatic, none, partition: u8 };

const ConfigRecord = struct {
    record: common.bootrecord.Record,
    note: []const u8,
};

/// What to record about where `dklilo.conf` is, and the line that says so.
/// Null if it can't be done as asked (reported).
fn configRecord(disk_path: []const u8, choice: ConfigChoice, previous: common.bootrecord.Record) !?ConfigRecord {
    if (choice == .none) return .{ .record = .none, .note = "  configuration: not recorded; the loader will search for it\n" };
    var disks: Disks = .{};
    defer disks.deinit();
    var set = common.volumes.Set.init(gpa_global);
    defer set.deinit();
    _ = disks.add(&set, disk_path) catch |e| {
        err("dklilo: cannot read {s}: {s}\n", .{ disk_path, @errorName(e) });
        return null;
    };

    if (choice == .partition) {
        const vol = set.findPartition(0, choice.partition) orelse {
            err("dklilo: {s} has no partition {d}\n", .{ disk_path, choice.partition });
            return null;
        };
        return .{
            .record = .of(vol),
            .note = try std.fmt.allocPrint(arena_global, "  configuration: recorded as partition {d}\n", .{choice.partition}),
        };
    }

    var candidates: std.ArrayList(plan.Candidate) = .empty;
    var mounted: [256]bool = @splat(false);
    try addMountedConfigs(disk_path, &set, &candidates, &mounted);
    // The rest are read as the loader would read them. (A mounted one isn't:
    // what is on the disk beneath it may be behind.)
    for (set.vols.items) |*v| {
        if (v.number == 0 or mounted[v.number] or set.configOn(v) == null) continue;
        try candidates.append(arena_global, .{ .number = v.number, .record = .of(v) });
    }
    if (plan.chooseConfig(candidates.items, previous)) |c| return .{
        .record = c.record,
        .note = try std.fmt.allocPrint(arena_global, "  configuration: recorded as partition {d}\n", .{c.number}),
    };
    if (candidates.items.len == 0) return .{
        .record = .none,
        .note = "  note: no dklilo.conf found on this disk; the loader will search for it at boot\n",
    };
    var numbers: Io.Writer.Allocating = .init(arena_global);
    for (candidates.items, 0..) |c, n| {
        try numbers.writer.print("{s}{d}", .{ if (n == 0) "" else ", ", c.number });
    }
    return .{
        .record = .none,
        .note = try std.fmt.allocPrint(arena_global, "  note: dklilo.conf is on partitions {s}; none is recorded, so the loader takes the first.\n" ++
            "        Choose one with --config-partition N.\n", .{numbers.written()}),
    };
}

/// Adds the configurations seen through the mounted filesystems of the disk,
/// and marks which of its partitions are mounted.
fn addMountedConfigs(
    disk_path: []const u8,
    set: *common.volumes.Set,
    candidates: *std.ArrayList(plan.Candidate),
    mounted: *[256]bool,
) !void {
    const text = readStreamed(mountinfoPath()) catch return;
    const disk = canonical(disk_path);
    for (try mounts.list(arena_global, text)) |m| {
        const source = m.device() orelse continue;
        const p = (findPartition(source) catch continue) orelse continue;
        if (!std.mem.eql(u8, canonical(p.disk), disk)) continue;
        const vol = set.findPartition(0, std.math.cast(u8, p.number) orelse continue) orelse continue;
        mounted[vol.number] = true;
        // Only the top of the filesystem (or of a subvolume) shows the paths
        // the loader looks for.
        if ((try m.pathOf(arena_global, m.point)).len != 0) continue;
        const esp = std.mem.eql(u8, m.fstype, "vfat") or std.mem.eql(u8, m.fstype, "msdos");
        const names = [_][]const u8{ "boot/dklilo.conf", "dklilo.conf", "EFI/dklilo/dklilo.conf" };
        const has_config = for (names[0..if (esp) 3 else 2]) |name| {
            const file = try std.fs.path.join(arena_global, &.{ m.point, name });
            // Not one that another filesystem, mounted below, supplies.
            const holder = (try mounts.find(arena_global, text, file)) orelse continue;
            if (!std.mem.eql(u8, holder.point, m.point)) continue;
            const stat = Io.Dir.cwd().statFile(io_global, file, .{}) catch continue;
            if (stat.kind == .file) break true;
        } else false;
        if (!has_config) continue;
        const running: u2 = if (std.mem.eql(u8, m.point, "/boot")) 2 else if (std.mem.eql(u8, m.point, "/")) 1 else 0;
        for (candidates.items) |*c| {
            if (c.number != vol.number) continue;
            c.running = @max(c.running, running);
            break;
        } else try candidates.append(arena_global, .{ .number = vol.number, .record = .of(vol), .running = running, .mounted = true });
    }
}

// ---- a custom configuration ------------------------------------------------

/// The directory `/` of the system being installed, given as `--system-root
/// DIR` by tests. In a chroot into that system it is `/`.
var system_root: []const u8 = "/";

fn systemConfigPath() ![]const u8 {
    return std.fs.path.join(arena_global, &.{ canonical(system_root), "boot/dklilo.conf" });
}

/// A configuration given with `--config`, checked and ready to be written
/// where the loader will look (SPEC 5.10).
const CustomConfig = struct {
    source: []const u8,
    destination: []const u8,
    data: []const u8,
    /// The different file now at `destination`, which is kept.
    old: ?[]const u8,
    unchanged: bool,
    /// The partition `destination` is on.
    number: u8,
    record: common.bootrecord.Record,

    const old_suffix = ".old";

    fn describe(c: CustomConfig) void {
        if (c.unchanged) return out("  configuration: {s} is already the same as {s}\n", .{ c.destination, c.source });
        if (c.old != null) out("  keep the old configuration as {s}{s}\n", .{ c.destination, old_suffix });
        out("  write the configuration: {s} to {s} ({d} bytes)\n", .{ c.source, c.destination, c.data.len });
    }

    /// Puts the file in place and on disk. False if it can't be (reported).
    fn install(c: CustomConfig) bool {
        if (c.unchanged) return true;
        c.write() catch |e| {
            err("dklilo: cannot write {s}: {s}. The boot loader is not installed.\n", .{ c.destination, @errorName(e) });
            return false;
        };
        return true;
    }

    fn write(c: CustomConfig) !void {
        const parent = std.fs.path.dirname(c.destination) orelse return error.BadPathName;
        const name = std.fs.path.basename(c.destination);
        try Io.Dir.cwd().createDirPath(io_global, parent);
        // `iterate` for a real descriptor: `syncfs` refuses a path-only one.
        var dir = try Io.Dir.cwd().openDir(io_global, parent, .{ .iterate = true });
        defer dir.close(io_global);
        if (c.old) |old| {
            const kept = try std.mem.concat(arena_global, u8, &.{ name, old_suffix });
            try safefile.write(io_global, dir, kept, old, true);
        }
        try safefile.write(io_global, dir, name, c.data, true);
        if (std.os.linux.errno(std.os.linux.syncfs(dir.handle)) != .SUCCESS) return error.SyncFailed;
    }
};

/// The mount `path` is on, or would be: of the nearest directory that exists.
fn mountHolding(path: []const u8) ?struct { mount: mounts.Mount, dir: []const u8 } {
    var dir = std.fs.path.dirname(path) orelse return null;
    while (true) {
        if (Io.Dir.cwd().statFile(io_global, dir, .{})) |_| break else |_| {}
        dir = std.fs.path.dirname(dir) orelse return null;
    }
    const mount = mountOf(canonical(dir)) orelse return null;
    return .{ .mount = mount, .dir = canonical(dir) };
}

/// The value of `name=` among a mount's options.
fn mountOption(options: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, options, ',');
    while (it.next()) |option| {
        if (std.mem.startsWith(u8, option, name) and option.len > name.len and option[name.len] == '=')
            return option[name.len + 1 ..];
    }
    return null;
}

/// Which names hold a configuration on each partition of `disk_path` that
/// matters: as seen through the mounted filesystem where there is one (the disk
/// beneath it may be behind), as the loader would read it otherwise.
fn configsOnDisk(disk_path: []const u8, set: *common.volumes.Set) ![]plan.ConfigsOn {
    var all: std.ArrayList(plan.ConfigsOn) = .empty;
    const text = readStreamed(mountinfoPath()) catch "";
    const disk = canonical(disk_path);
    const table = try mounts.list(arena_global, text);
    for (set.vols.items) |*v| {
        if (v.disk != 0 or v.number == 0) continue;
        var here = plan.ConfigsOn{ .number = v.number };
        // The mount showing the top of this partition's filesystem, if any.
        const top: ?mounts.Mount = for (table) |m| {
            const source = m.device() orelse continue;
            const p = (findPartition(source) catch continue) orelse continue;
            if (p.number != v.number or !std.mem.eql(u8, canonical(p.disk), disk)) continue;
            if ((try m.pathOf(arena_global, m.point)).len == 0) break m;
        } else null;
        const fat = if (v.filesystem(gpa_global)) |fs| fs.* == .fat else false;
        for (std.enums.values(plan.ConfigName)) |name| {
            if (name == .esp and !fat) continue;
            const found = if (top) |m| blk: {
                const file = try std.fs.path.join(arena_global, &.{ m.point, name.path()[1..] });
                const holder = (try mounts.find(arena_global, text, file)) orelse break :blk false;
                if (!std.mem.eql(u8, holder.point, m.point)) break :blk false;
                const stat = Io.Dir.cwd().statFile(io_global, file, .{}) catch break :blk false;
                break :blk stat.kind == .file;
            } else blk: {
                const fs = v.filesystem(gpa_global) orelse break :blk false;
                const file = fs.lookup(name.path()) catch break :blk false;
                break :blk file.is_regular;
            };
            if (!found) continue;
            switch (name) {
                .esp => here.esp = true,
                .boot => here.boot = true,
                .root => here.root = true,
            }
        }
        try all.append(arena_global, here);
    }
    return all.items;
}

/// Does the loader, reading the filesystem on `vol` from the disk, find the
/// directory `dir` (as it would name it) to be the one that `mount` shows?
/// It reads a btrfs filesystem's default subvolume, which need not be the one
/// mounted. (FAT has nothing like that.)
fn loaderSeesDirectory(vol: *common.volumes.Volume, dir: []const u8, live_dir: []const u8, mount: mounts.Mount) bool {
    const fs = vol.filesystem(gpa_global) orelse return false;
    if (fs.* == .fat) return true;
    const seen = fs.lookup(if (dir.len == 0) "/" else dir) catch return false;
    if (!seen.is_dir) return false;
    // A test's made-up mount table shows a directory that only stands for the
    // one on the disk: their inode numbers have nothing to do with each other.
    if (mountinfo_override != null) return true;
    const stat = Io.Dir.cwd().statFile(io_global, live_dir, .{}) catch return false;
    switch (seen.impl) {
        .ext4 => |inode| return inode.number == stat.inode,
        .btrfs => |inode| {
            // Inode numbers repeat between subvolumes.
            const id = mountOption(mount.options, "subvolid") orelse return inode.ino == stat.inode;
            const mounted = std.fmt.parseInt(u64, id, 10) catch return false;
            return inode.ino == stat.inode and inode.subvol == mounted;
        },
        .iso9660, .fat => return true,
    }
}

/// Reads and checks the file given with `--config`, and makes sure that the
/// loader would read the copy at `destination`. Nothing is written. Null if it
/// can't be installed as asked (reported).
fn prepareConfig(request: struct {
    source: []const u8,
    destination: []const u8,
    /// The disk the loader is being installed to.
    disk: []const u8,
    firmware: plan.Firmware,
    replace: bool,
    /// The partition device `destination` is on, if not the one mounted there.
    device: ?[]const u8 = null,
}) !?CustomConfig {
    const destination = request.destination;
    const data = Io.Dir.cwd().readFileAlloc(io_global, request.source, arena_global, .limited(1 << 20)) catch |e| {
        err("dklilo: cannot read {s}: {s}\n", .{ request.source, @errorName(e) });
        return null;
    };

    const holding = mountHolding(destination) orelse {
        err("dklilo: cannot tell which filesystem {s} would be on.\n  (In a chroot, the directory you change into has to be a mount point.)\n", .{destination});
        return null;
    };
    const mount = holding.mount;
    const device = request.device orelse mount.device() orelse {
        err("dklilo: {s} would be on a {s} filesystem mounted at {s}, with no device; the loader could not read it\n", .{ destination, mount.fstype, mount.point });
        return null;
    };
    const target = (findPartition(device) catch null) orelse {
        err("dklilo: {s} would be on {s}, which is not a partition; the loader could not read it\n", .{ destination, device });
        return null;
    };
    if (!std.mem.eql(u8, canonical(target.disk), canonical(request.disk))) {
        err("dklilo: {s} is on {s}, not on {s}, which the loader is being installed to\n", .{ destination, target.disk, request.disk });
        return null;
    }
    const number = std.math.cast(u8, target.number) orelse {
        err("dklilo: partition {d} is beyond what the loader looks at\n", .{target.number});
        return null;
    };

    // The disk is read underneath the mounted filesystem: write out what is
    // still only in memory.
    std.os.linux.sync();
    var disks: Disks = .{};
    defer disks.deinit();
    var set = common.volumes.Set.init(gpa_global);
    defer set.deinit();
    _ = disks.add(&set, request.disk) catch |e| {
        err("dklilo: cannot read {s}: {s}\n", .{ request.disk, @errorName(e) });
        return null;
    };
    const vol = set.findPartition(0, number) orelse {
        err("dklilo: {s} has no partition {d}\n", .{ request.disk, number });
        return null;
    };
    const record = common.bootrecord.Record.of(vol);
    const fs = vol.filesystem(gpa_global) orelse {
        err("dklilo: the loader cannot read the filesystem on partition {d} of {s}\n", .{ number, request.disk });
        return null;
    };
    const fat = fs.* == .fat;

    // What the loader would call the file. The directory may not be made yet.
    const parent = std.fs.path.dirname(destination) orelse return null;
    const existing = try mount.pathOf(arena_global, holding.dir);
    const missing = std.mem.trim(u8, canonical(parent)[@min(canonical(parent).len, holding.dir.len)..], "/");
    const named = try std.mem.concat(arena_global, u8, &.{
        existing, if (missing.len > 0) "/" else "", missing, "/", std.fs.path.basename(destination),
    });
    const name = plan.ConfigName.of(named, fat) orelse {
        err("dklilo: on its filesystem {s} would be {s}, where the loader does not look\n", .{ destination, named });
        return null;
    };
    if (!loaderSeesDirectory(vol, existing, holding.dir, mount)) {
        err("dklilo: the loader would not find {s}: reading the disk, it sees another directory\n  there (on btrfs it reads the default subvolume, not the mounted one)\n", .{destination});
        return null;
    }
    const others = try configsOnDisk(request.disk, &set);
    if (plan.preferredConfig(request.firmware, others, number, name)) |other| {
        err("dklilo: the loader would read {s} on partition {d} instead of {s}.\n  Remove or rename that one first.\n", .{ other.name.path(), other.number, destination });
        return null;
    }

    var old: ?[]const u8 = null;
    var unchanged = false;
    if (Io.Dir.cwd().statFile(io_global, destination, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind != .file) {
            err("dklilo: {s} is not an ordinary file; it is not replaced\n", .{destination});
            return null;
        }
        const present = Io.Dir.cwd().readFileAlloc(io_global, destination, arena_global, .limited(1 << 20)) catch |e| {
            err("dklilo: cannot read {s}: {s}\n", .{ destination, @errorName(e) });
            return null;
        };
        if (std.mem.eql(u8, present, data)) {
            unchanged = true;
        } else if (request.replace) {
            old = present;
        } else {
            err("dklilo: {s} exists and differs from {s}. Nothing was written.\n  Repeat with --replace-config to replace it; the old one is kept as {s}{s}.\n", .{ destination, request.source, destination, CustomConfig.old_suffix });
            return null;
        }
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => {
            err("dklilo: cannot examine {s}: {s}\n", .{ destination, @errorName(e) });
            return null;
        },
    }

    // The same checks as `dklilo check`, on the filesystem it will be on.
    out("Checking {s}:\n", .{request.source});
    const no_password: NoPassword = if (request.firmware == .uefi and secureBootOn(efivars)) .warn else .ignore;
    if (try checkText(&set, &disks, data, null, number, no_password) != 0) {
        err("dklilo: {s} is not installed, and neither is the boot loader\n", .{request.source});
        return null;
    }
    return .{
        .source = request.source,
        .destination = destination,
        .data = data,
        .old = old,
        .unchanged = unchanged,
        .number = number,
        .record = record,
    };
}

// ---- install-uefi ----------------------------------------------------------

const efivars = "/sys/firmware/efi/efivars";

const PartitionName = struct { disk: []const u8, number: u32 };

/// The disk and number of the partition `dev` names. Block devices (by any
/// name, such as a `/dev/disk/by-*` link) are looked up in sysfs; the name of
/// anything else, an image's partition for a test, is taken apart.
fn findPartition(dev: []const u8) !?PartitionName {
    const number = blockDeviceNumber(dev) orelse return splitPartitionName(dev);
    var sys = try Io.Dir.cwd().openDir(io_global, "/sys/dev/block", .{});
    defer sys.close(io_global);
    var name: [64]u8 = undefined;
    const p = (try blockinfo.partition(io_global, sys, number.major, number.minor, &name)) orelse return null;
    return .{ .disk = try std.fmt.allocPrint(arena_global, "/dev/{s}", .{p.disk}), .number = p.number };
}

/// Splits `/dev/nvme0n1p1` into (`/dev/nvme0n1`, 1) and `/dev/sda2` into
/// (`/dev/sda`, 2).
fn splitPartitionName(dev: []const u8) ?PartitionName {
    var end = dev.len;
    while (end > 0 and std.ascii.isDigit(dev[end - 1])) end -= 1;
    if (end == dev.len or end == 0) return null;
    const number = std.fmt.parseInt(u32, dev[end..], 10) catch return null;
    var base = dev[0..end];
    // nvme0n1p1, mmcblk0p1: the 'p' separates a disk name that ends in a digit.
    if (base.len >= 2 and base[base.len - 1] == 'p' and std.ascii.isDigit(base[base.len - 2])) base = base[0 .. base.len - 1];
    return .{ .disk = base, .number = number };
}

/// /proc/self/mountinfo, or the file given as `--mountinfo FILE` (tests).
var mountinfo_override: ?[]const u8 = null;
fn mountinfoPath() []const u8 {
    return mountinfo_override orelse "/proc/self/mountinfo";
}

/// Reads a whole file by streaming until EOF. `readFileAlloc` trusts the size
/// from stat, which is 0 for files in /proc, so it returns nothing for them.
fn readStreamed(path: []const u8) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io_global, path, .{});
    defer file.close(io_global);
    var fr = file.readerStreaming(io_global, &.{});
    return fr.interface.allocRemaining(arena_global, .limited(1 << 20)) catch |e| switch (e) {
        error.ReadFailed => return fr.err.?,
        error.OutOfMemory, error.StreamTooLong => |x| return x,
    };
}

/// The mount holding the absolute path `dir`.
fn mountOf(dir: []const u8) ?mounts.Mount {
    const text = readStreamed(mountinfoPath()) catch return null;
    return mounts.find(arena_global, text, dir) catch null;
}

/// `path` made absolute, with symlinks resolved. A path that can't be
/// resolved is returned as it is.
fn canonical(path: []const u8) []const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPathFile(io_global, path, &buf) catch return path;
    return arena_global.dupe(u8, buf[0..n]) catch path;
}

/// Far larger than our loaders, signed or not.
const max_loader = 16 << 20;
/// Enough of a PE file for all its headers.
const pe_head = 4096;

const Existing = struct { kind: enum { none, dklilo, foreign }, signed: bool = false };

/// What is at `path`, where a loader is about to be written.
fn existingLoader(path: []const u8) !Existing {
    var file = Io.Dir.cwd().openFile(io_global, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{ .kind = .none },
        else => return e,
    };
    defer file.close(io_global);
    const len = try file.length(io_global);
    // A large file (a unified kernel image, say) may be signed too.
    var head: [pe_head]u8 = undefined;
    const n = try file.readPositionalAll(io_global, &head, 0);
    const signed = if (pe.inspect(head[0..n], len)) |info| info.signed else false;
    if (len > max_loader) return .{ .kind = .foreign, .signed = signed };
    const data = try gpa_global.alloc(u8, @intCast(len));
    defer gpa_global.free(data);
    if (try file.readPositionalAll(io_global, data, 0) != data.len) return error.ShortRead;
    return .{ .kind = if (plan.isDkliloLoader(data)) .dklilo else .foreign, .signed = signed };
}

const Loader = struct { data: []const u8, signed: bool };

/// The UEFI loader to put in place: the one built into this program, or the
/// file given with `--loader` (normally that one, signed). Null if the file
/// can't be used (reported).
fn chooseLoader(path: ?[]const u8, arch: Arch) ?Loader {
    const file = path orelse return .{ .data = efiImage(arch), .signed = false };
    const data = Io.Dir.cwd().readFileAlloc(io_global, file, arena_global, .limited(max_loader)) catch |e| {
        err("dklilo: cannot read {s}: {s}\n", .{ file, @errorName(e) });
        return null;
    };
    const info = pe.inspect(data, data.len) orelse {
        err("dklilo: {s} is not an EFI program\n", .{file});
        return null;
    };
    if (info.machine != arch.peMachine()) {
        err("dklilo: {s} is not for {s} (see --arch)\n", .{ file, arch.tag() });
        return null;
    }
    if (!plan.isDkliloLoader(data)) {
        err("dklilo: {s} is not a dklilo loader\n", .{file});
        return null;
    }
    return .{ .data = data, .signed = info.signed };
}

fn installUefi(args: []const [:0]const u8) !u8 {
    var esp: ?[]const u8 = null;
    var removable = false;
    var force = false;
    var yes = false;
    var entry_file: ?[]const u8 = null;
    var loader_file: ?[]const u8 = null;
    var replace_signed = false;
    var config_file: ?[]const u8 = null;
    var replace_config = false;
    var device: ?[]const u8 = null;
    var arch = arch_mod.native();
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--arch") and i + 1 < args.len) {
            i += 1;
            arch = parseArch(args[i]) orelse return 2;
        } else if (std.mem.eql(u8, a, "--removable")) {
            removable = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, a, "--yes")) {
            yes = true;
        } else if (std.mem.eql(u8, a, "--loader") and i + 1 < args.len) {
            i += 1;
            loader_file = args[i];
        } else if (std.mem.eql(u8, a, "--config") and i + 1 < args.len) {
            i += 1;
            config_file = args[i];
        } else if (std.mem.eql(u8, a, "--replace-config")) {
            replace_config = true;
        } else if (std.mem.eql(u8, a, "--system-root") and i + 1 < args.len) {
            i += 1;
            system_root = args[i];
        } else if (std.mem.eql(u8, a, "--replace-signed")) {
            replace_signed = true;
        } else if (std.mem.eql(u8, a, "--entry-file") and i + 1 < args.len) {
            i += 1;
            entry_file = args[i];
        } else if (std.mem.eql(u8, a, "--device") and i + 1 < args.len) {
            i += 1;
            device = args[i];
        } else if (std.mem.eql(u8, a, "--mountinfo") and i + 1 < args.len) {
            i += 1;
            mountinfo_override = args[i];
        } else if (esp == null and !isOption(a)) {
            esp = a;
        } else return usage();
    }
    const esp_dir = esp orelse return usage();
    if (replace_config and config_file == null) return usage();

    const loader = chooseLoader(loader_file, arch) orelse return 1;
    var name_buf: [64]u8 = undefined;
    var rel_buf: [96]u8 = undefined;
    const installed = arch_mod.installedName(&name_buf, arch);
    const target_rel: []const u8 = if (removable)
        std.fmt.bufPrint(&rel_buf, "EFI/BOOT/{s}", .{arch_mod.fallbackName(&name_buf, arch)}) catch unreachable
    else
        std.fmt.bufPrint(&rel_buf, "EFI/dklilo/{s}", .{installed}) catch unreachable;

    var replacing: []const u8 = "";
    const full = try std.fs.path.join(arena_global, &.{ esp_dir, target_rel });
    const old = existingLoader(full) catch |e| {
        err("dklilo: cannot read the existing {s}: {s}\n", .{ full, @errorName(e) });
        return 1;
    };
    // The fallback path is shared: whatever else boots this medium may be
    // there. (EFI/dklilo/ is our own directory.)
    if (removable) {
        switch (old.kind) {
            .none => {},
            .dklilo => replacing = "  replacing the dklilo loader that is there\n",
            .foreign => if (force) {
                replacing = "  note: replacing a boot loader that is NOT dklilo (--force)\n";
            } else {
                err("dklilo: {s} exists and is not a dklilo loader; another system may need it.\n  Refusing to replace it. Repeat with --force if you are sure.\n", .{full});
                return 1;
            },
        }
    }
    // An unsigned loader in place of a signed one stops a machine with Secure
    // Boot from starting. `--yes` and `--force` don't cover it, so that an
    // update run by a script can't do this unnoticed.
    var losing_signature: []const u8 = "";
    if (old.signed and !loader.signed) {
        if (!replace_signed) {
            err(
                \\dklilo: {s} is signed, and the loader to be installed is not.
                \\  With Secure Boot on, the firmware would refuse it. Nothing was written.
                \\  Sign the new loader and install that:
                \\    dklilo efi-loader --arch {s} unsigned.efi
                \\    sbsign --key db.key --cert db.crt --output signed.efi unsigned.efi
                \\    (repeat this command with --loader signed.efi)
                \\  or, to install the unsigned loader anyway, repeat it with --replace-signed.
                \\
            , .{ full, arch.tag() });
            return 1;
        }
        losing_signature = "  WARNING: a signed loader is replaced by an unsigned one (--replace-signed);\n" ++
            "           with Secure Boot on, the firmware will refuse it\n";
    }

    // The boot entry (not needed for removable media).
    var load_option_buf: [512]u8 = undefined;
    var load_option: ?[]u8 = null;
    var entry_note: []const u8 = "";
    // The disk the loader will boot from, which a configuration has to be on.
    var boot_disk: ?[]const u8 = null;
    if (!removable) {
        const dev_path = device orelse blk: {
            const mount = mountOf(canonical(esp_dir)) orelse {
                err("dklilo: cannot tell which partition {s} is on; pass --device /dev/...\n", .{esp_dir});
                return 1;
            };
            // An ESP is FAT. Anything else here usually means that the ESP is
            // not mounted, and the directory is on the root filesystem.
            if (!std.mem.eql(u8, mount.fstype, "vfat") and !std.mem.eql(u8, mount.fstype, "msdos")) {
                err("dklilo: {s} is on a {s} filesystem mounted at {s}, not on a FAT partition.\n  Is the EFI System Partition mounted? (--device names it otherwise.)\n", .{ esp_dir, mount.fstype, mount.point });
                return 1;
            }
            break :blk mount.device() orelse {
                err("dklilo: cannot tell which partition {s} is on; pass --device /dev/...\n", .{esp_dir});
                return 1;
            };
        };
        const sp = (findPartition(dev_path) catch |e| {
            err("dklilo: cannot look up {s}: {s}\n", .{ dev_path, @errorName(e) });
            return 1;
        }) orelse {
            err("dklilo: {s} does not look like a partition\n", .{dev_path});
            return 1;
        };
        boot_disk = sp.disk;
        var disk = Device.open(sp.disk, false) catch |e| {
            err("dklilo: cannot open {s}: {s}\n", .{ sp.disk, @errorName(e) });
            return 1;
        };
        defer disk.close();
        const table = common.part.read(disk.blockDev()) catch {
            err("dklilo: cannot read the partition table of {s}\n", .{sp.disk});
            return 1;
        };
        var info: ?plan.PartitionInfo = null;
        for (table.slice()) |p| if (p.number == sp.number) {
            var sig = std.mem.zeroes([16]u8);
            if (table.kind == .gpt) sig = p.part_guid else std.mem.writeInt(u32, sig[0..4], table.disk_signature, .little);
            info = .{ .number = p.number, .start_lba = p.start_lba, .sector_count = p.sector_count, .signature = sig, .is_gpt = table.kind == .gpt };
            const is_esp = if (table.kind == .gpt) std.mem.eql(u8, &p.type_guid, &esp_type_guid) else p.mbr_type == 0xEF;
            if (!is_esp) entry_note = "  warning: that partition's type is not EFI System Partition; the firmware may not boot from it\n";
        };
        const pi = info orelse {
            err("dklilo: partition {d} not found on {s}\n", .{ sp.number, sp.disk });
            return 1;
        };
        var loader_path_buf: [96]u8 = undefined;
        const loader_path = std.fmt.bufPrint(&loader_path_buf, "\\EFI\\dklilo\\{s}", .{installed}) catch unreachable;
        load_option = plan.buildLoadOption(&load_option_buf, "dklilo", pi, loader_path);
        entry_note = try std.fmt.allocPrint(arena_global, "  boot entry: partition {d} of {s}, {s}\n{s}", .{ pi.number, sp.disk, loader_path, entry_note });
    }
    var custom: ?CustomConfig = null;
    if (config_file) |file| {
        // Removable media carry their own configuration, next to the loader.
        var destination: []const u8 = undefined;
        var holder: ?[]const u8 = null;
        if (removable) {
            const media = device orelse blk: {
                const mount = mountOf(canonical(esp_dir));
                break :blk (if (mount) |m| m.device() else null) orelse {
                    err("dklilo: cannot tell which partition {s} is on; pass --device /dev/...\n", .{esp_dir});
                    return 1;
                };
            };
            const sp = (findPartition(media) catch null) orelse {
                err("dklilo: {s} does not look like a partition\n", .{media});
                return 1;
            };
            boot_disk = sp.disk;
            holder = media;
            destination = try std.fs.path.join(arena_global, &.{ canonical(esp_dir), "EFI/dklilo/dklilo.conf" });
        } else destination = try systemConfigPath();
        custom = (try prepareConfig(.{
            .source = file,
            .destination = destination,
            .disk = boot_disk.?,
            .firmware = .uefi,
            .replace = replace_config,
            .device = holder,
        })) orelse return 1;
    }
    const signature: []const u8 = if (loader.signed) "signed" else "unsigned";
    out("Installing the {s} UEFI boot loader into {s}:\n  copy {d} bytes ({s}) to {s}/{s}\n{s}{s}{s}", .{
        arch.tag(), esp_dir, loader.data.len, signature, esp_dir, target_rel, replacing, losing_signature, entry_note,
    });
    if (custom) |c| c.describe();
    if (load_option != null) {
        if (entry_file) |f| out("  write the EFI_LOAD_OPTION to {s}\n", .{f}) else out("  create a Boot#### variable and put it first in BootOrder (efivarfs)\n", .{});
    }
    if (!confirm(yes)) {
        out("Aborted; nothing was written.\n", .{});
        return 1;
    }

    if (custom) |c| if (!c.install()) return 1;

    // Copy the loader.
    // `iterate` for a real descriptor: `syncfs` refuses a path-only one.
    var dir = Io.Dir.cwd().openDir(io_global, esp_dir, .{ .iterate = true }) catch |e| {
        err("dklilo: cannot open {s}: {s}\n", .{ esp_dir, @errorName(e) });
        return 1;
    };
    defer dir.close(io_global);
    writeLoader(dir, target_rel, loader.data) catch |e| {
        err("dklilo: cannot write {s}/{s}: {s}\n  A loader that was there before is unchanged.\n", .{ esp_dir, target_rel, @errorName(e) });
        return 1;
    };
    // The new name and the directories, as well as the contents, before
    // anything (BootOrder, for one) comes to depend on them.
    const synced = std.os.linux.errno(std.os.linux.syncfs(dir.handle));
    if (synced != .SUCCESS) {
        err("dklilo: {s}/{s} is written, but may not have reached the disk: {t}\n", .{ esp_dir, target_rel, synced });
        return 1;
    }

    if (load_option) |lo| {
        if (entry_file) |f| {
            try Io.Dir.cwd().writeFile(io_global, .{ .sub_path = f, .data = lo });
        } else {
            createBootEntry(lo) catch |e| {
                err("dklilo: the loader is installed, but creating the boot entry failed: {s}\n  (is efivarfs mounted at {s}? you can use --entry-file)\n", .{ @errorName(e), efivars });
                return 1;
            };
        }
    }
    out("Done.\n", .{});
    return 0;
}

/// The GPT type of an EFI System Partition, in on-disk byte order.
const esp_type_guid = [16]u8{ 0x28, 0x73, 0x2A, 0xC1, 0x1F, 0xF8, 0xD2, 0x11, 0xBA, 0x4B, 0x00, 0xA0, 0xC9, 0x3E, 0xC9, 0x3B };

/// Replaces the loader, leaving the old one in place unless the new one is
/// complete.
fn writeLoader(dir: Io.Dir, path: []const u8, image: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io_global, parent);
    try safefile.write(io_global, dir, path, image, true);
}

fn createBootEntry(load_option: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io_global, efivars, .{ .iterate = true });
    defer dir.close(io_global);
    const number = try bootvars.install(io_global, gpa_global, dir, load_option);
    out("  boot entry Boot{X:0>4} created\n", .{number});
}

// ---- check -----------------------------------------------------------------

fn check(args: []const [:0]const u8) !u8 {
    var conf_path: ?[]const u8 = null;
    var device: ?[]const u8 = null;
    var efivars_dir: []const u8 = efivars;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--device") and i + 1 < args.len) {
            i += 1;
            device = args[i];
        } else if (std.mem.eql(u8, a, "--efivars") and i + 1 < args.len) {
            i += 1;
            efivars_dir = args[i];
        } else if (std.mem.eql(u8, a, "--mountinfo") and i + 1 < args.len) {
            i += 1;
            mountinfo_override = args[i];
        } else if (conf_path == null and !isOption(a)) conf_path = a else return usage();
    }

    var disks: Disks = .{};
    defer disks.deinit();
    var set = common.volumes.Set.init(gpa_global);
    defer set.deinit();

    // Where do the files live? With --device, in that disk's filesystems (and
    // the config is found the way the boot loader finds it). Otherwise the
    // config is a host file and its filesystem's device is looked up.
    var text: []u8 = undefined;
    var default_vol: *common.volumes.Volume = undefined;
    // The partition of the first disk holding the config; null for all of it.
    var partition_number: ?u32 = null;

    if (device) |dp| {
        _ = disks.add(&set, dp) catch |e| {
            err("dklilo: cannot open {s}: {s}\n", .{ dp, @errorName(e) });
            return 1;
        };
        const found = set.findConfig(null) orelse {
            err("dklilo: no dklilo.conf found on {s}\n", .{dp});
            return 1;
        };
        out("config: {s}\n", .{found.path});
        text = set.readFile(found.vol, found.path) catch |e| {
            err("dklilo: cannot read the config: {s}\n", .{@errorName(e)});
            return 1;
        };
        default_vol = found.vol;
    } else {
        const path = conf_path orelse "/boot/dklilo.conf";
        text = Io.Dir.cwd().readFileAlloc(io_global, path, gpa_global, .limited(1 << 20)) catch |e| {
            err("dklilo: cannot read {s}: {s}\n", .{ path, @errorName(e) });
            return 1;
        };
        const mount = mountOf(canonical(path));
        const src = (if (mount) |m| m.device() else null) orelse {
            err("dklilo: cannot tell which device holds {s}; use --device\n", .{path});
            gpa_global.free(text);
            return 1;
        };
        // The disk is read underneath the mounted filesystem: write out what
        // is still only in memory.
        std.os.linux.sync();
        // Add the whole disk when it can be opened, so that PARTUUID= works.
        var added = false;
        if (blockDeviceNumber(src) != null) {
            if (findPartition(src) catch null) |p| {
                if (disks.add(&set, p.disk)) |_| {
                    partition_number = p.number;
                    added = true;
                } else |_| {}
            }
        }
        if (!added) _ = disks.add(&set, src) catch |e| {
            err("dklilo: cannot open {s}: {s}\n", .{ src, @errorName(e) });
            gpa_global.free(text);
            return 1;
        };
    }
    defer gpa_global.free(text);
    const no_password: NoPassword = if (secureBootOn(efivars_dir)) .fail else .ignore;
    return checkText(&set, &disks, text, if (device != null) default_vol else null, partition_number, no_password);
}

/// Checks the configuration `text`. `on_device` is the volume it was read from
/// with `--device`. Without, it belongs to this machine, on partition
/// `partition_number` of the first disk of `set` (null for the whole disk).
/// One line for each kind of LILO key that was read and does nothing.
fn printIgnored(diag: *const common.config.Diagnostic) void {
    const Kind = @FieldType(common.config.Diagnostic.Ignored, "kind");
    for ([_]Kind{ .installer, .unsupported, .reserved }) |kind| {
        var n: usize = 0;
        for (diag.ignoredSlice()) |i| {
            if (i.kind == kind) n += 1;
        }
        if (n == 0) continue;
        switch (kind) {
            .installer => out("note: {d} LILO installer key{s} ignored, not needed by dklilo:", .{ n, if (n == 1) " is" else "s are" }),
            .unsupported => out("note: {d} LILO key{s} ignored, for something dklilo does not do (writing to the disk, or telling machines apart):", .{ n, if (n == 1) " is" else "s are" }),
            .reserved => out("note: LILO keys accepted but without effect (the picture of a graphics menu cannot be kept for the kernel):", .{}),
        }
        for (diag.ignoredSlice()) |i| if (i.kind == kind) out(" {s}", .{i.key});
        out("\n", .{});
    }
}

/// What `checkText` makes of a configuration without a `password` while this
/// machine has Secure Boot on. `check` fails on it; an install only warns,
/// because the entries still boot.
const NoPassword = enum { ignore, warn, fail };

/// Whether this machine's firmware has Secure Boot on, as efivarfs in `dir`
/// shows it. A BIOS machine has no such file: that is off.
fn secureBootOn(dir: []const u8) bool {
    const path = std.fs.path.join(arena_global, &.{ dir, "SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c" }) catch
        return common.secureboot.enforcing(.unreadable);
    const data = Io.Dir.cwd().readFileAlloc(io_global, path, arena_global, .limited(64)) catch |e|
        return common.secureboot.enforcing(if (e == error.FileNotFound) .absent else .unreadable);
    // Four bytes of attributes come before the value.
    if (data.len < 4) return common.secureboot.enforcing(.unreadable);
    return common.secureboot.enforcing(.{ .value = data[4..] });
}

fn checkText(
    set: *common.volumes.Set,
    disks: *Disks,
    text: []const u8,
    on_device: ?*common.volumes.Volume,
    partition_number: ?u32,
    no_password: NoPassword,
) !u8 {
    const live = on_device == null;
    var diag = common.config.Diagnostic{};
    var cfg = common.config.parse(gpa_global, text, &diag) catch |e| {
        err("dklilo: config line {d}: {s}\n", .{ diag.line, @errorName(e) });
        return 1;
    };
    defer cfg.deinit();
    nowarn = cfg.nowarn;
    var problems: u32 = 0;
    if (cfg.password == null) switch (no_password) {
        .ignore => {},
        .warn => out("warn: password: Secure Boot is on and there is none: nothing can be edited or booted by hand\n", .{}),
        .fail => {
            err("FAIL: password: Secure Boot is on and there is none: nothing can be edited or booted by hand\n", .{});
            problems += 1;
        },
    };
    if (cfg.entries.len == 0) {
        out("no entries: the loader will ask for a kernel and command line\n", .{});
        if (problems == 0) return 0;
        err("dklilo: {d} problem(s) found\n", .{problems});
        return 1;
    }
    // A mounted filesystem always looks like this; an unmounted one shouldn't.
    if (on_device) |v| if (v.filesystem(gpa_global)) |fs| {
        if (fs.needsRecovery()) out("warn: the configuration's filesystem was not unmounted cleanly; the loader may see older files\n", .{});
    };

    var default_vol: *common.volumes.Volume = undefined;
    if (on_device) |v| {
        default_vol = v;
    } else {
        // LABEL=, UUID= and PARTUUID= may name another disk.
        if (usesVolumePrefix(cfg)) disks.addLocal(set);
        // Only now that no more volumes are added does a pointer to one last.
        default_vol = for (set.vols.items) |*v| {
            if (v.disk == 0 and (partition_number == null or v.number == partition_number.?)) break v;
        } else {
            err("dklilo: cannot find the filesystem that holds the configuration\n", .{});
            return 1;
        };
    }

    for (diag.warningSlice()) |w| switch (w.kind) {
        .repeated => out("warn: line {d}: '{s}' is given again; the last one counts\n", .{ w.line, w.key }),
        .ignored_value => out("warn: line {d}: part of the value of '{s}' is ignored\n", .{ w.line, w.key }),
        .root_current => out("warn: line {d}: root = current means nothing to a boot loader: no root= is passed, so the kernel uses the root it was built with\n", .{w.line}),
    };
    printIgnored(&diag);
    var report = common.bls.Report{};
    try common.bls.expand(&cfg, set, default_vol, &report);
    for (report.slice()) |r| {
        if (r.optional) {
            out("warn: {s}: bls {s}: {s} (the entry is 'optional')\n", .{ r.label, r.spec, @errorName(r.err) });
        } else {
            err("FAIL: {s}: bls {s}: {s}\n", .{ r.label, r.spec, @errorName(r.err) });
            problems += 1;
        }
    }
    if (cfg.entries.len > 0) out("{d} entries, labels unique, default '{s}'\n", .{ cfg.entries.len, cfg.entries[cfg.defaultIndex()].label });
    if (cfg.message) |m| {
        if (set.openFile(default_vol, m, null)) |o| {
            out("ok:   message {s} ({d} bytes{s})\n", .{ m, o.file.size, if (o.file.size > 65535) ", only the first 65535 are shown" else "" });
        } else |e| out("warn: message {s}: {s}; the menu is shown without it\n", .{ m, @errorName(e) });
    }
    if (cfg.bitmap) |b| {
        if (set.readSpec(default_vol, b, null)) |data| {
            defer gpa_global.free(data);
            if (common.gfx.decodeBmp(gpa_global, data)) |decoded| {
                var bmp = decoded;
                defer bmp.deinit(gpa_global);
                out("ok:   bitmap {s} ({d}x{d}, UEFI only; the BIOS loader shows the text menu)\n", .{ b, bmp.width, bmp.height });
                if (bmp.width != common.gfx.width or bmp.height != common.gfx.height) out("warn: bitmap is not 640x480: a larger one is cut, a smaller one leaves black\n", .{});
                const c = cfg.bmp_colors orelse common.config.BmpColors{};
                const t = cfg.bmp_timer orelse common.config.BmpTimer{ .x = 0, .y = 0 };
                for ([_]?u8{ c.fg, c.bg, c.sh, c.hfg, c.hbg, c.hsh, t.fg, t.bg, t.sh }) |idx| if (idx) |i| if (i >= bmp.palette_len) {
                    out("warn: bmp-colors or bmp-timer names colour {d}, which the bitmap's palette ({d} colours) lacks; the default is used\n", .{ i, bmp.palette_len });
                    break;
                };
            } else |e| out("warn: bitmap {s}: {s}; the text menu is shown instead\n", .{ b, @errorName(e) });
        } else |e| out("warn: bitmap {s}: {s}; the text menu is shown instead\n", .{ b, @errorName(e) });
    } else if (cfg.bmp_colors != null or cfg.bmp_table != null or cfg.bmp_timer != null or cfg.bmp_timer_none) {
        out("warn: bmp-colors, bmp-table and bmp-timer do nothing without a 'bitmap'\n", .{});
    }
    if (cfg.menu_title) |t| if (t.len > 37) out("warn: menu-title is longer than LILO's 37 characters; a narrow screen cuts it off\n", .{});
    if (!cfg.passwordUsable()) {
        err("FAIL: password is not a hash that any password can match (see `dklilo password`)\n", .{});
        problems += 1;
    } else if (cfg.password) |hash| if (common.password.isUnsalted(hash)) {
        out("warn: password: an unsalted SHA-256 hash is quick to guess; `dklilo password` makes a better one\n", .{});
    };
    var any_restricted = false;
    for (cfg.entries) |e| {
        if (e.restricted) {
            any_restricted = true;
            if (cfg.password == null and e.password == null) out("warn: {s}: 'restricted' or 'mandatory' without a 'password' protects nothing\n", .{e.label});
        }
        if (e.password) |hash| if (common.password.isUnsalted(hash)) {
            out("warn: {s}: password: an unsalted SHA-256 hash is quick to guess; `dklilo password` makes a better one\n", .{e.label});
        };
    }
    if (cfg.password != null and !any_restricted) {
        out("warn: password: no entry is 'restricted', so entries can be booted and edited without it\n", .{});
    }
    if (cfg.single_key) {
        for (cfg.entries, 0..) |e, i| {
            const c = std.ascii.toLower(e.label[0]);
            if (c == 'e' or c == 'm') out("warn: {s}: with single-key, 'e' and 'm' keep their meaning, so this entry's first letter doesn't select it\n", .{e.label});
            for (cfg.entries[0..i]) |prev| if (std.ascii.toLower(prev.label[0]) == c) {
                out("warn: {s}: single-key: starts with the same letter as {s}, so neither can be chosen by it\n", .{ e.label, prev.label });
                break;
            };
        }
    }
    for (cfg.entries) |e| {
        // One byte more than the loaders have room for shows what doesn't fit.
        var cmdline: [common.menu.max_cmdline + 1]u8 = undefined;
        if (common.menu.buildCmdline(e, &cmdline).len > common.menu.max_cmdline) {
            err("FAIL: {s}: the command line is longer than {d} bytes and would be cut off\n", .{ e.label, common.menu.max_cmdline });
            problems += 1;
        }
        if (e.kind == .chain) {
            problems += checkChain(set, default_vol, disks, live, e.label, e.target);
            continue;
        }
        var vol = default_vol;
        var sub = e.subvol;
        if (e.iso) |iso| {
            // Loopback ISO: mount the file, then check inside it.
            vol = set.isoVolume(default_vol, iso, e.subvol) catch |er| {
                err("FAIL: {s}: iso {s}: {s}\n", .{ e.label, iso, @errorName(er) });
                problems += 1;
                continue;
            };
            sub = null;
            out("ok:   {s}: iso {s}\n", .{ e.label, iso });
        }
        problems += checkFile(set, vol, e.label, .image, e.target, sub, e.optional);
        for (e.initrds) |ir| problems += checkFile(set, vol, e.label, .initrd, ir, sub, e.optional);
        if (e.root) |r| {
            if ((std.mem.startsWith(u8, r, "LABEL=") or std.mem.startsWith(u8, r, "UUID=")) and e.initrds.len == 0) {
                out("warn: {s}: root={s} needs an initramfs to be resolved (PARTUUID= works without)\n", .{ e.label, r });
            }
        }
    }
    if (problems > 0) {
        err("dklilo: {d} problem(s) found\n", .{problems});
        return 1;
    }
    out("all files found\n", .{});
    return 0;
}

/// Checks an `other =` target as far as it can be: returns the number of
/// problems. `live` means the config is on this machine, so that a `/dev` name
/// can be looked up.
fn checkChain(
    set: *common.volumes.Set,
    config_vol: *common.volumes.Volume,
    disks: *const Disks,
    live: bool,
    label: []const u8,
    target: []const u8,
) u32 {
    if (std.mem.eql(u8, target, "windows")) {
        const bios = set.findWindowsBoot(config_vol.disk) != null;
        if (bios or onSomeFat(set, "/EFI/Microsoft/Boot/bootmgfw.efi")) {
            out("ok:   {s}: chainload Windows\n", .{label});
        } else out("warn: {s}: no Windows found on the disks looked at\n", .{label});
        return 0;
    }
    if (common.config.chainPartition(target)) |wanted| {
        if (set.findPartition(config_vol.disk, wanted.number) == null) {
            err("FAIL: {s}: no partition {d} on the disk the configuration is on (BIOS chainload)\n", .{ label, wanted.number });
            return 1;
        }
        if (wanted.device_name) {
            const named: ?PartitionName = if (live and blockDeviceNumber(target) != null)
                findPartition(target) catch null
            else
                null;
            if (named) |n| {
                if (!std.mem.eql(u8, n.disk, disks.list.items[config_vol.disk].path)) {
                    err("FAIL: {s}: {s} is on another disk; the BIOS loader would start partition {d} of its own\n", .{ label, target, wanted.number });
                    return 1;
                }
            } else out("warn: {s}: the disk name in {s} is not checked: BIOS starts partition {d} of its boot disk\n", .{ label, target, wanted.number });
        }
        out("ok:   {s}: chainload partition {d} (BIOS)\n", .{ label, wanted.number });
        return 0;
    }
    // Anything else is an EFI program, for the UEFI loader.
    if (onSomeFat(set, target)) {
        out("ok:   {s}: chainload {s} (UEFI)\n", .{ label, target });
    } else out("warn: {s}: {s} was not found on a FAT volume looked at\n", .{ label, target });
    return 0;
}

fn onSomeFat(set: *common.volumes.Set, path: []const u8) bool {
    for (set.vols.items) |*v| {
        const fs = v.filesystem(gpa_global) orelse continue;
        if (fs.* != .fat) continue;
        const file = fs.lookup(path) catch continue;
        if (!file.is_dir) return true;
    }
    return false;
}

fn usesVolumePrefix(cfg: common.config.Config) bool {
    for (cfg.entries) |e| {
        if (e.kind == .chain) continue;
        const specs = [_]?[]const u8{ e.target, e.iso };
        for (specs) |maybe| if (maybe) |s| if (common.config.specPath(s).len != s.len) return true;
        for (e.initrds) |s| if (common.config.specPath(s).len != s.len) return true;
    }
    return false;
}

/// Checks one file of an entry; returns the number of problems.
fn checkFile(set: *common.volumes.Set, def: *common.volumes.Volume, label: []const u8, what: enum { image, initrd }, spec: []const u8, subvol: ?[]const u8, optional: bool) u32 {
    var o = set.openFile(def, spec, subvol) catch |e| {
        if (optional) {
            out("warn: {s}: {t} {s}: {s} (the entry is 'optional')\n", .{ label, what, spec, @errorName(e) });
            return 0;
        }
        err("FAIL: {s}: {t} {s}: {s}\n", .{ label, what, spec, @errorName(e) });
        return 1;
    };
    out("ok:   {s}: {t} {s} ({d} bytes)\n", .{ label, what, spec, o.file.size });
    if (o.file.size == 0) {
        if (what == .initrd) {
            out("warn: {s}: initrd {s} is empty\n", .{ label, spec });
            return 0;
        }
        err("FAIL: {s}: image {s} is empty\n", .{ label, spec });
        return 1;
    }
    if (what != .image) return 0;
    var head: [4096]u8 = undefined;
    const n = o.fs.readAt(&o.file, 0, &head) catch |e| {
        err("FAIL: {s}: cannot read {s}: {s}\n", .{ label, spec, @errorName(e) });
        return 1;
    };
    // A bzImage, or a program UEFI can start (every EFI stub kernel is one).
    // Other formats may exist, so this only warns.
    const bzimage = if (common.bootparams.parseKernel(head[0..n], o.file.size)) |_| true else |_| false;
    if (!bzimage and !std.mem.startsWith(u8, head[0..n], "MZ")) {
        out("warn: {s}: {s} does not look like a kernel\n", .{ label, spec });
    }
    return 0;
}

/// The disks `check` and `config` read.
const Disks = struct {
    list: std.ArrayList(Opened) = .empty,

    const Opened = struct { path: []const u8, device: *Device };

    /// Opens `path` and adds its volumes to `set`.
    fn add(self: *Disks, set: *common.volumes.Set, path: []const u8) !usize {
        const d = try arena_global.create(Device);
        d.* = try Device.open(path, false);
        errdefer d.close();
        // `install-bios` has the disk open, and has read the start of it.
        d.dropCache();
        try self.list.append(arena_global, .{ .path = try arena_global.dupe(u8, path), .device = d });
        return set.addDisk(d.blockDev());
    }

    /// Adds every other disk of this machine that can be opened.
    fn addLocal(self: *Disks, set: *common.volumes.Set) void {
        var sys = Io.Dir.cwd().openDir(io_global, "/sys/block", .{ .iterate = true }) catch return;
        defer sys.close(io_global);
        var it = sys.iterate();
        next: while (it.next(io_global) catch null) |e| {
            const skip = [_][]const u8{ "loop", "ram", "zram", "sr", "dm-", "md", "nbd", "fd" };
            for (skip) |p| if (std.mem.startsWith(u8, e.name, p)) continue :next;
            const path = std.fmt.allocPrint(arena_global, "/dev/{s}", .{e.name}) catch continue;
            for (self.list.items) |open| if (std.mem.eql(u8, open.path, path)) continue :next;
            _ = self.add(set, path) catch continue;
        }
    }

    fn deinit(self: *Disks) void {
        for (self.list.items) |d| d.device.close();
    }
};

// ---- password ---------------------------------------------------------------

/// The loaders take printable ASCII, up to this many characters.
const max_typed_password = 256;

/// Reads one line of standard input into `buf`, without echoing it when that
/// is a terminal.
fn readPassword(buf: []u8, terminal: bool, prompt: []const u8) ![]u8 {
    const stdin = std.posix.STDIN_FILENO;
    var old: std.posix.termios = undefined;
    if (terminal) {
        old = try std.posix.tcgetattr(stdin);
        var quiet = old;
        quiet.lflag.ECHO = false;
        err("{s}", .{prompt});
        try std.posix.tcsetattr(stdin, .FLUSH, quiet);
    }
    defer if (terminal) {
        std.posix.tcsetattr(stdin, .FLUSH, old) catch {};
        err("\n", .{});
    };
    // A byte at a time, so that nothing past this line is taken.
    var n: usize = 0;
    while (true) {
        var byte: [1]u8 = undefined;
        if (try std.posix.read(stdin, &byte) == 0 or byte[0] == '\n') break;
        if (n == buf.len) return error.PasswordTooLong;
        buf[n] = byte[0];
        n += 1;
    }
    if (n > 0 and buf[n - 1] == '\r') n -= 1;
    return buf[0..n];
}

fn passwordCmd(args: []const [:0]const u8) !u8 {
    var iterations: u32 = common.password.default_iterations;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--iterations") and i + 1 < args.len) {
            i += 1;
            iterations = std.fmt.parseInt(u32, args[i], 10) catch return usage();
            if (iterations == 0 or iterations > common.password.max_iterations) {
                err("dklilo: --iterations must be from 1 to {d}\n", .{common.password.max_iterations});
                return 2;
            }
        } else return usage();
    }
    const terminal = if (std.posix.tcgetattr(std.posix.STDIN_FILENO)) |_| true else |_| false;
    // One byte more than allowed shows that it is too long.
    var first: [max_typed_password + 1]u8 = undefined;
    var again: [max_typed_password + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &first);
    defer std.crypto.secureZero(u8, &again);
    const typed = readPassword(&first, terminal, "Password: ") catch |e| {
        err("dklilo: cannot read the password: {s}\n", .{@errorName(e)});
        return 1;
    };
    if (typed.len == 0 or typed.len > max_typed_password) {
        err("dklilo: the password must be 1 to {d} characters\n", .{max_typed_password});
        return 1;
    }
    for (typed) |c| if (c < 0x20 or c > 0x7E) {
        err("dklilo: only printable ASCII characters can be typed at the boot menu\n", .{});
        return 1;
    };
    if (terminal) {
        const repeated = readPassword(&again, true, "Again:    ") catch "";
        if (!std.mem.eql(u8, typed, repeated)) {
            err("dklilo: the two passwords differ\n", .{});
            return 1;
        }
    }
    var salt: [16]u8 = undefined;
    io_global.randomSecure(&salt) catch |e| {
        err("dklilo: cannot get random bytes: {s}\n", .{@errorName(e)});
        return 1;
    };
    var line: [common.password.max_len]u8 = undefined;
    const hash = common.password.format(&line, typed, &salt, iterations) catch unreachable;
    out("password = {s}\n", .{hash});
    err("Put this line before the first entry of dklilo.conf. First make sure the installed\n" ++
        "boot loader is this version or newer: an older one treats the line as a broken\n" ++
        "configuration, which brings up a prompt without a password.\n", .{});
    return 0;
}

// ---- config ----------------------------------------------------------------

/// `/dev/disk/by-partuuid/X -> ../../sda2` lookup: the PARTUUID of `dev`.
fn partuuidOf(dev: []const u8, buf: []u8) ?[]const u8 {
    var dir = Io.Dir.cwd().openDir(io_global, "/dev/disk/by-partuuid", .{ .iterate = true }) catch return null;
    defer dir.close(io_global);
    var it = dir.iterate();
    const want = std.fs.path.basename(dev);
    while (it.next(io_global) catch null) |e| {
        var lb: [256]u8 = undefined;
        const n = dir.readLink(io_global, e.name, &lb) catch continue;
        if (std.mem.eql(u8, std.fs.path.basename(lb[0..n]), want) and e.name.len <= buf.len) {
            @memcpy(buf[0..e.name.len], e.name);
            return buf[0..e.name.len];
        }
    }
    return null;
}

/// Is there a Windows install on any local disk? On a machine started by UEFI
/// that takes Windows Boot Manager on a FAT partition; on a BIOS one, an NTFS
/// boot sector will do.
fn detectWindows() bool {
    const uefi_host = if (Io.Dir.cwd().access(io_global, "/sys/firmware/efi", .{})) |_| true else |_| false;
    var disks: Disks = .{};
    defer disks.deinit();
    var set = common.volumes.Set.init(gpa_global);
    defer set.deinit();
    disks.addLocal(&set);
    for (set.vols.items) |*v| {
        if (!uefi_host and v.number != 0 and v.hasNtfsBootSector()) return true;
        const fs = v.filesystem(gpa_global) orelse continue;
        if (fs.* != .fat) continue;
        if (fs.lookup("/EFI/Microsoft/Boot/bootmgfw.efi")) |ino| {
            if (ino.is_regular) return true;
        } else |_| {}
    }
    return false;
}

/// Where kernel paths start in the configuration: the path of `abs` inside
/// the filesystem (or btrfs subvolume) that holds it.
fn bootPrefix(abs: []const u8, boot_mount: ?mounts.Mount) ![]const u8 {
    return if (boot_mount) |m| try m.pathOf(arena_global, abs) else std.mem.trimEnd(u8, abs, "/");
}

/// The value for `root =` that names `rd`: a PARTUUID where there is one,
/// since device names can change between boots.
fn rootSpec(rd: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, rd, "PARTUUID=") or std.mem.startsWith(u8, rd, "UUID=") or std.mem.startsWith(u8, rd, "LABEL=")) return rd;
    const uuid_buf = arena_global.alloc(u8, 64) catch return rd;
    if (partuuidOf(rd, uuid_buf)) |u| return std.fmt.allocPrint(arena_global, "PARTUUID={s}", .{u}) catch null;
    if (std.mem.eql(u8, rd, "/dev/root")) return null;
    err("dklilo: note: no PARTUUID for {s}; using the device name, which can change between boots\n", .{rd});
    return rd;
}

const AddOptions = struct {
    on: bool = false,
    conf: ?[]const u8 = null,
    boot: []const u8 = "/boot",
    dry_run: bool = false,
    backup: bool = true,
    yes: bool = false,
    root: ?[]const u8 = null,
    append: ?[]const u8 = null,
    label_style: genconfig.LabelStyle = .plain,
    os_name: ?[]const u8 = null,
};

/// The product name for labels: `--os-name`, else NAME in the os-release of
/// the system whose /boot `boot` is (when it ends in /boot), else of the
/// running one, else "Linux".
fn osNameFor(given: ?[]const u8, boot: []const u8) []const u8 {
    if (given) |g| return g;
    var cand: [3][]const u8 = undefined;
    var n: usize = 0;
    const abs = canonical(boot);
    if (std.mem.eql(u8, std.fs.path.basename(abs), "boot")) {
        if (std.fs.path.dirname(abs)) |parent| {
            if (!std.mem.eql(u8, parent, "/")) {
                for ([_][]const u8{ "/etc/os-release", "/usr/lib/os-release" }) |rel| {
                    cand[n] = std.fmt.allocPrint(arena_global, "{s}{s}", .{ parent, rel }) catch continue;
                    n += 1;
                }
            }
        }
    }
    cand[n] = "/etc/os-release";
    n += 1;
    for (cand[0..n]) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io_global, path, arena_global, .limited(1 << 16)) catch continue;
        if (genconfig.osNameOf(text)) |nm| return nm;
    }
    return genconfig.default_os_name;
}

/// `dklilo config --add-missing`: see addmissing.zig for what it does.
fn addMissing(o: AddOptions) !u8 {
    const conf_arg = o.conf orelse "/boot/dklilo.conf";
    // Write to the file a symlink points at, not over the link.
    const conf_path = canonical(conf_arg);
    const text = Io.Dir.cwd().readFileAlloc(io_global, conf_path, arena_global, .limited(1 << 20)) catch |e| {
        err("dklilo: cannot read {s}: {s}\n", .{ conf_arg, @errorName(e) });
        return 1;
    };
    var diag = common.config.Diagnostic{};
    var cfg = common.config.parse(gpa_global, text, &diag) catch |e| {
        err("dklilo: {s}: line {d}: {s}; nothing written\n", .{ conf_arg, diag.line, @errorName(e) });
        return 1;
    };
    defer cfg.deinit();

    const abs = canonical(o.boot);
    const prefix = try bootPrefix(abs, mountOf(abs));

    var names: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList(addmissing.File) = .empty;
    const listed_ids = try arena_global.alloc(addmissing.ListedId, cfg.entries.len);
    @memset(listed_ids, null);
    {
        var dir = Io.Dir.cwd().openDir(io_global, o.boot, .{ .iterate = true }) catch |e| {
            err("dklilo: cannot open {s}: {s}\n", .{ o.boot, @errorName(e) });
            return 1;
        };
        defer dir.close(io_global);
        var it = dir.iterate();
        while (try it.next(io_global)) |e| try names.append(arena_global, try arena_global.dupe(u8, e.name));
        for (names.items) |n| {
            if (!genconfig.isKernelName(n)) continue;
            const st = dir.statFile(io_global, n, .{}) catch null;
            try files.append(arena_global, .{ .name = n, .id = if (st) |s| s.inode else null });
        }
        // The inode behind each `image`, for names that are links to one.
        for (cfg.entries, listed_ids) |e, *id| {
            const n = addmissing.nameUnder(prefix, e.target) orelse continue;
            if (dir.statFile(io_global, n, .{})) |st| id.* = st.inode else |_| {}
        }
    }

    const fallback: ?addmissing.Fallback = if (o.root != null and o.append != null) .{ .root = o.root.?, .append = o.append.? } else null;
    const result = addmissing.merge(arena_global, .{
        .text = text,
        .cfg = &cfg,
        .listed_ids = listed_ids,
        .names = names.items,
        .files = files.items,
        .prefix = prefix,
        .fallback = fallback,
        .label_style = o.label_style,
        .os_name = osNameFor(o.os_name, o.boot),
    }) catch |e| switch (e) {
        error.NoTemplate => {
            err("dklilo: {s} has no Linux entry to copy from; give --root DEV and --append STR\n", .{conf_arg});
            return 1;
        },
        else => return e,
    } orelse {
        out("nothing to add\n", .{});
        return 0;
    };

    // What is written must be a configuration the loader reads.
    var diag2 = common.config.Diagnostic{};
    var again = common.config.parse(gpa_global, result.text, &diag2) catch |e| {
        err("dklilo: the new entries do not parse ({s}, line {d}); nothing written\n", .{ @errorName(e), diag2.line });
        return 1;
    };
    again.deinit();

    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, result.block, "\n"), '\n');
    const show = o.dry_run or (!o.yes and (Io.File.stdin().isTty(io_global) catch false));
    if (show) while (lines.next()) |l| out("+{s}\n", .{l});
    if (o.dry_run) return 3;
    if (show and !askYesNo("Add these entries? [y/N] ")) {
        err("dklilo: nothing written\n", .{});
        return 1;
    }

    Io.Dir.cwd().access(io_global, conf_path, .{ .write = true }) catch |e| {
        err("dklilo: cannot write {s}: {s}\n", .{ conf_arg, @errorName(e) });
        return 1;
    };
    var old_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const old_path = std.fmt.bufPrint(&old_buf, "{s}.old", .{conf_path}) catch {
        err("dklilo: the name of {s} is too long\n", .{conf_arg});
        return 1;
    };
    if (o.backup) safefile.write(io_global, Io.Dir.cwd(), old_path, text, true) catch |e| {
        err("dklilo: cannot write {s}: {s}; nothing changed\n", .{ old_path, @errorName(e) });
        return 1;
    };
    safefile.write(io_global, Io.Dir.cwd(), conf_path, result.text, true) catch |e| {
        err("dklilo: cannot write {s}: {s}\n", .{ conf_arg, @errorName(e) });
        return 1;
    };
    const joined = try std.mem.join(arena_global, ", ", result.labels);
    out("added {d} entr{s} ({s})", .{ result.labels.len, if (result.labels.len == 1) "y" else "ies", joined });
    if (o.backup) out("; the old file is {s}", .{old_path});
    out("\n", .{});
    return 0;
}

fn askYesNo(prompt: []const u8) bool {
    out("{s}", .{prompt});
    var buf: [64]u8 = undefined;
    var r = Io.File.stdin().reader(io_global, &buf);
    const line = r.interface.takeDelimiterExclusive('\n') catch return false;
    const t = std.mem.trim(u8, line, " \r\t");
    return std.ascii.eqlIgnoreCase(t, "y") or std.ascii.eqlIgnoreCase(t, "yes");
}

fn configCmd(args: []const [:0]const u8) !u8 {
    var boot: []const u8 = "/boot";
    var out_path: ?[]const u8 = null;
    var force = false;
    var root_dev: ?[]const u8 = null;
    var append: []const u8 = "ro quiet";
    var append_given = false;
    var want_windows = true;
    var want_bls = true;
    var scan: ?[]const u8 = null;
    var add: AddOptions = .{};
    var style: genconfig.LabelStyle = .plain;
    var os_name: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        const has_next = i + 1 < args.len;
        if (std.mem.eql(u8, a, "--add-missing")) {
            add.on = true;
        } else if (std.mem.eql(u8, a, "--label-style") and has_next) {
            i += 1;
            style = std.meta.stringToEnum(genconfig.LabelStyle, args[i]) orelse return usage();
        } else if (std.mem.startsWith(u8, a, "--label-style=")) {
            style = std.meta.stringToEnum(genconfig.LabelStyle, a["--label-style=".len..]) orelse return usage();
        } else if (std.mem.eql(u8, a, "--os-name") and has_next) {
            i += 1;
            os_name = args[i];
        } else if (std.mem.eql(u8, a, "--config") and has_next) {
            i += 1;
            add.conf = args[i];
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            add.dry_run = true;
        } else if (std.mem.eql(u8, a, "--no-backup")) {
            add.backup = false;
        } else if (std.mem.eql(u8, a, "--yes")) {
            add.yes = true;
        } else if (std.mem.eql(u8, a, "--boot") and has_next) {
            i += 1;
            boot = args[i];
        } else if (std.mem.eql(u8, a, "-o") and has_next) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, a, "--root") and has_next) {
            i += 1;
            root_dev = args[i];
        } else if (std.mem.eql(u8, a, "--append") and has_next) {
            i += 1;
            append = args[i];
            append_given = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, a, "--mountinfo") and has_next) {
            i += 1;
            mountinfo_override = args[i];
        } else if (std.mem.eql(u8, a, "--no-windows")) {
            want_windows = false;
        } else if (std.mem.eql(u8, a, "--no-bls")) {
            want_bls = false;
        } else if (std.mem.eql(u8, a, "--scan") and has_next) {
            i += 1;
            scan = args[i];
        } else return usage();
    }
    if (add.on) {
        if (out_path != null or force) {
            err("dklilo: config: -o and --force do not apply with --add-missing (it updates --config in place)\n", .{});
            return 2;
        }
        add.boot = boot;
        add.root = if (root_dev) |r| rootSpec(r) else null;
        add.append = if (append_given) append else null;
        add.label_style = style;
        add.os_name = os_name;
        return addMissing(add);
    }
    const only_add_missing: ?[]const u8 = if (add.conf != null) "--config" else if (add.dry_run) "--dry-run" else if (!add.backup) "--no-backup" else if (add.yes) "--yes" else null;
    if (only_add_missing) |o| {
        err("dklilo: config: {s} only applies with --add-missing\n", .{o});
        return 2;
    }

    // List the boot directory.
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| gpa_global.free(n);
        names.deinit(gpa_global);
    }
    {
        var dir = Io.Dir.cwd().openDir(io_global, boot, .{ .iterate = true }) catch |e| {
            err("dklilo: cannot open {s}: {s}\n", .{ boot, @errorName(e) });
            return 1;
        };
        defer dir.close(io_global);
        var it = dir.iterate();
        while (try it.next(io_global)) |e| try names.append(gpa_global, try gpa_global.dupe(u8, e.name));
    }
    const kernels = try genconfig.findKernels(gpa_global, names.items);
    defer gpa_global.free(kernels);

    // Kernel paths are written as the loader will see them: from the top of
    // the filesystem (or btrfs subvolume) that holds the boot directory,
    // where the configuration belongs too.
    const abs = canonical(boot);
    const boot_mount = mountOf(abs);
    const prefix = try bootPrefix(abs, boot_mount);

    // The system these kernels are for: the one whose /boot this is, when it
    // is mounted somewhere (a new installation), else the one running.
    var root_mount: ?mounts.Mount = null;
    if (std.mem.eql(u8, std.fs.path.basename(abs), "boot")) {
        if (std.fs.path.dirname(abs)) |parent| {
            if (mountOf(parent)) |m| if (!std.mem.eql(u8, m.point, "/")) {
                root_mount = m;
            };
        }
    }
    if (root_mount == null) root_mount = mountOf("/");
    const root_src: ?[]const u8 = if (root_mount) |m| m.device() else null;

    const rdev = root_dev orelse root_src;
    const root_val: ?[]const u8 = if (rdev) |rd| rootSpec(rd) else null;
    // Only kernel entries need it: `bls` entries bring their own.
    if (root_val == null and kernels.len > 0) err("dklilo: warning: could not work out the root device; pass --root\n", .{});

    // btrfs: kernels may live in a subvolume, and the kernel must be told which
    // subvolume is the root.
    var rf_buf: [320]u8 = undefined;
    var app_buf: [512]u8 = undefined;
    const boot_sub: ?[]const u8 = if (boot_mount) |m| m.subvolume() else null;
    const root_sub: ?[]const u8 = if (root_mount) |m| m.subvolume() else null;
    if (root_sub) |rs| {
        if (std.mem.indexOf(u8, append, "rootflags=") == null) {
            const rf = std.fmt.bufPrint(&rf_buf, "rootflags=subvol={s}", .{rs}) catch "";
            append = std.fmt.bufPrint(&app_buf, "{s}{s}{s}", .{ append, if (append.len > 0) " " else "", rf }) catch append;
        }
    }
    if (boot_sub != null) {
        err("dklilo: note: {s} is in btrfs subvolume '{s}'. The loader finds dklilo.conf only in the filesystem's default\n" ++
            "        subvolume or on the ESP (\\EFI\\dklilo\\dklilo.conf); put the config there, or run\n" ++
            "        `btrfs subvolume set-default` on that subvolume.\n", .{ boot, boot_sub.? });
    }

    const windows = want_windows and detectWindows();
    var disks: Disks = .{};
    defer disks.deinit();
    var set = common.volumes.Set.init(gpa_global);
    defer set.deinit();
    var found: std.ArrayList(genconfig.BlsDir) = .empty;
    defer found.deinit(gpa_global);
    if (want_bls) {
        if (scan) |path| {
            _ = disks.add(&set, path) catch |e| {
                err("dklilo: cannot open {s}: {s}\n", .{ path, @errorName(e) });
                return 1;
            };
        } else {
            std.os.linux.sync();
            disks.addLocal(&set);
        }
        // With kernels in the boot directory, its filesystem's entry files
        // would only list the same kernels again.
        const own: ?PartitionName = if (kernels.len > 0) if (boot_mount) |m| if (m.device()) |dev| findPartition(dev) catch null else null else null else null;
        try findBlsDirs(&disks, &set, own, &found);
    }
    var aw: Io.Writer.Allocating = .init(gpa_global);
    defer aw.deinit();
    if (kernels.len == 0 and found.items.len == 0) err("dklilo: warning: no kernels (vmlinuz*) found in {s}\n", .{boot});
    var ucode_buf: [2][]const u8 = undefined;
    try genconfig.render(arena_global, &aw.writer, kernels, .{
        .prefix = prefix,
        .root = root_val,
        .append = append,
        .subvol = boot_sub,
        .windows = windows,
        .bls = found.items,
        .microcode = genconfig.findMicrocode(names.items, &ucode_buf),
        .label_style = style,
        .os_name = osNameFor(os_name, boot),
    });

    // The loader must be able to parse what we wrote.
    var diag = common.config.Diagnostic{};
    var parsed = common.config.parse(gpa_global, aw.written(), &diag) catch |e| {
        err("dklilo: internal error: generated config does not parse (line {d}): {s}\n", .{ diag.line, @errorName(e) });
        return 1;
    };
    defer parsed.deinit();
    // Options given on the command line must read back as given.
    for (parsed.entries) |e| {
        if (e.kind == .linux and append.len > 0 and !std.mem.eql(u8, e.append orelse "", append)) {
            err("dklilo: --append cannot be written in a configuration as given (check its quotes)\n", .{});
            return 1;
        }
    }

    if (out_path) |op| {
        // With --force, replace what a symlink points at, not the link.
        const target = if (force) canonical(op) else op;
        safefile.write(io_global, Io.Dir.cwd(), target, aw.written(), force) catch |e| {
            if (e == error.PathAlreadyExists) {
                err("dklilo: {s} exists; use --force to overwrite it\n", .{op});
            } else {
                err("dklilo: cannot write {s}: {s}\n", .{ op, @errorName(e) });
            }
            return 1;
        };
        err("wrote {s}: {d} Linux entr{s}{s}; check it with `dklilo check {s}`\n", .{ op, kernels.len, if (kernels.len == 1) "y" else "ies", if (windows) " + Windows" else "", op });
        for (found.items) |b| err("  and '{s}', the boot entries in {s}\n", .{ b.label, b.spec });
    } else {
        Io.File.stdout().writeStreamingAll(io_global, aw.written()) catch {};
    }
    return 0;
}

/// Looks on every volume of `set` for a directory of boot loader entry files
/// (an installed Bazzite or other ostree or BLS system) and adds one `bls`
/// entry for each. `own`: a partition to leave out.
fn findBlsDirs(disks: *const Disks, set: *common.volumes.Set, own: ?PartitionName, list: *std.ArrayList(genconfig.BlsDir)) !void {
    for (set.vols.items) |*v| {
        if (own) |p| if (v.number == p.number and std.mem.eql(u8, disks.list.items[v.disk].path, p.disk)) continue;
        const fs = v.filesystem(gpa_global) orelse continue;
        for ([_][]const u8{ "/loader/entries", "/boot/loader/entries" }) |path| {
            const entries = common.bls.read(arena_global, set, v, path, null) catch continue;
            if (entries.len == 0) continue;
            // Name the volume as the loader can: FAT has no usable UUID.
            var id: [36]u8 = undefined;
            const spec = if (fs.* == .ext4 or fs.* == .btrfs) blk: {
                common.volumes.formatUuid(fs.uuid(), &id);
                break :blk try std.fmt.allocPrint(arena_global, "UUID={s}:{s}", .{ &id, path });
            } else if (v.part_guid) |g| blk: {
                common.part.formatGuid(g, &id);
                break :blk try std.fmt.allocPrint(arena_global, "PARTUUID={s}:{s}", .{ &id, path });
            } else if (v.mbr_signature) |sig|
                try std.fmt.allocPrint(arena_global, "PARTUUID={x:0>8}-{x:0>2}:{s}", .{ sig, v.number, path })
            else
                continue;
            try list.append(gpa_global, .{ .spec = spec, .label = try genconfig.blsLabel(arena_global, entries[0].entry.title, list.items) });
            break;
        }
    }
}

// ---- ISO images ------------------------------------------------------------

const cd_sector = 2048;

/// Writes the three files `xorriso` needs to build a bootable hybrid ISO:
///   eltorito.bin  El Torito BIOS image: a boot sector, then stage 2
///   efiboot.img   FAT image holding \EFI\BOOT\BOOT<arch>.EFI (the built-in
///                 loader, or the signed one given with --loader)
///   mbr.bin       stage 1 as the 440-byte MBR code of the hybrid ISO
fn mkisoImages(args: []const [:0]const u8) !u8 {
    var dir_arg: ?[]const u8 = null;
    var loader_file: ?[]const u8 = null;
    var arch = arch_mod.native();
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        const a: []const u8 = args[k];
        if (std.mem.eql(u8, a, "--arch") and k + 1 < args.len) {
            k += 1;
            arch = parseArch(args[k]) orelse return 2;
        } else if (std.mem.eql(u8, a, "--loader") and k + 1 < args.len) {
            k += 1;
            loader_file = args[k];
        } else if (dir_arg == null and !isOption(a)) dir_arg = a else return usage();
    }
    const dir_path = dir_arg orelse return usage();
    // Before anything is written: a loader that can't be used stops it all.
    const loader = chooseLoader(loader_file, arch) orelse return 1;
    var dir = Io.Dir.cwd().openDir(io_global, dir_path, .{}) catch |e| {
        err("dklilo: cannot open {s}: {s}\n", .{ dir_path, @errorName(e) });
        return 1;
    };
    defer dir.close(io_global);

    // eltorito.bin: the boot sector, then stage 2 padded to CD sectors.
    const s2_sectors = (stage2_image.len + cd_sector - 1) / cd_sector;
    const el = try gpa_global.alloc(u8, cd_sector * (1 + s2_sectors));
    defer gpa_global.free(el);
    @memset(el, 0);
    if (cdstub_image.len > cd_sector) return error.StubTooBig;
    @memcpy(el[0..cdstub_image.len], cdstub_image);
    std.mem.writeInt(u16, el[0x40..][0..2], @intCast(s2_sectors), .little);
    @memcpy(el[cd_sector..][0..stage2_image.len], stage2_image);
    try dir.writeFile(io_global, .{ .sub_path = "eltorito.bin", .data = el });

    var fb_buf: [64]u8 = undefined;
    const efi = fat12.buildEfiImage(gpa_global, loader.data, arch_mod.fallbackName(&fb_buf, arch)) catch |e| {
        err("dklilo: cannot build the EFI image: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer gpa_global.free(efi);
    try dir.writeFile(io_global, .{ .sub_path = "efiboot.img", .data = efi });
    try dir.writeFile(io_global, .{ .sub_path = "mbr.bin", .data = stage1_image[0..plan.mbr_code_size] });
    out("wrote eltorito.bin ({d} bytes), efiboot.img ({d} bytes), mbr.bin ({d} bytes) in {s}\n", .{ el.len, efi.len, plan.mbr_code_size, dir_path });
    out("the UEFI loader in efiboot.img is {s}\n", .{
        if (loader.signed) "signed" else "unsigned (Secure Boot will refuse it; see --loader)",
    });
    return 0;
}

/// Writes the built-in UEFI loader to a file, to be signed.
fn efiLoader(args: []const [:0]const u8) !u8 {
    var file: ?[]const u8 = null;
    var arch = arch_mod.native();
    var force = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--arch") and i + 1 < args.len) {
            i += 1;
            arch = parseArch(args[i]) orelse return 2;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (file == null and !isOption(a)) file = a else return usage();
    }
    const path = file orelse return usage();
    safefile.write(io_global, Io.Dir.cwd(), path, efiImage(arch), force) catch |e| {
        if (e == error.PathAlreadyExists) {
            err("dklilo: {s} exists; use --force to overwrite it\n", .{path});
        } else err("dklilo: cannot write {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    out("wrote the unsigned {s} UEFI loader to {s}\n", .{ arch.tag(), path });
    return 0;
}

/// Makes a built ISO bootable from a USB stick under BIOS: finds eltorito.bin
/// through the El Torito boot catalog and points stage 1 (in the ISO's system
/// area, installed there by `xorriso --grub2-mbr mbr.bin`) at the stage 2 that
/// follows its boot sector. Only the 10-byte block list is rewritten.
fn isohybrid(args: []const [:0]const u8) !u8 {
    var path_arg: ?[:0]const u8 = null;
    var yes = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--yes")) {
            yes = true;
        } else if (path_arg == null and !isOption(a)) path_arg = a else return usage();
    }
    const path = path_arg orelse return usage();
    var dev = Device.open(path, true) catch |e| {
        err("dklilo: cannot open {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    defer dev.close();

    var vd: [cd_sector]u8 = undefined;
    try dev.readAt(17 * cd_sector, &vd);
    if (vd[0] != 0 or !std.mem.eql(u8, vd[1..6], "CD001") or !std.mem.startsWith(u8, vd[7..], "EL TORITO SPECIFICATION")) {
        err("dklilo: {s} has no El Torito boot record; build it with xorriso -b ... first\n", .{path});
        return 1;
    }
    const catalog = std.mem.readInt(u32, vd[71..75], .little);
    var cat: [cd_sector]u8 = undefined;
    try dev.readAt(@as(u64, catalog) * cd_sector, &cat);
    // Validation entry, then the default (BIOS) entry.
    if (cat[0] != 1 or cat[30] != 0x55 or cat[31] != 0xAA or cat[32] != 0x88) {
        err("dklilo: unexpected boot catalog layout\n", .{});
        return 1;
    }
    const rba = std.mem.readInt(u32, cat[32 + 8 ..][0..4], .little);
    var second: [cd_sector]u8 = undefined;
    try dev.readAt((@as(u64, rba) + 1) * cd_sector, &second);
    if (!std.mem.eql(u8, second[2..10], plan.stage2_magic)) {
        err("dklilo: the El Torito image is not a dklilo eltorito.bin\n", .{});
        return 1;
    }
    // The length of the stage 2 in this ISO, which may be from another
    // version of dklilo: `mkiso-images` records it in the boot sector.
    var length: [2]u8 = undefined;
    try dev.readAt(@as(u64, rba) * cd_sector + 0x40, &length);
    const s2_cd_sectors = std.mem.readInt(u16, &length, .little);
    if (s2_cd_sectors == 0 or s2_cd_sectors > plan.max_stage2_sectors * 512 / cd_sector) {
        err("dklilo: {s}: eltorito.bin records an impossible stage 2 length\n", .{path});
        return 1;
    }
    var mbr_code: [plan.mbr_code_size]u8 = undefined;
    try dev.readAt(0, &mbr_code);
    if (!plan.looksLikeStage1(&mbr_code)) {
        err("dklilo: {s} does not have dklilo's boot code in its system area; build it with\n  xorriso --grub2-mbr mbr.bin\n", .{path});
        return 1;
    }
    // A file is being built; a disk is being overwritten.
    if (blockDeviceNumber(path) != null) {
        out("Writing 10 bytes of stage 1's block list to the disk {s}.\n", .{path});
        if (!confirm(yes)) {
            out("Aborted; nothing was written.\n", .{});
            return 1;
        }
    }
    const lba512: u64 = (@as(u64, rba) + 1) * 4;
    const sectors512: u16 = s2_cd_sectors * 4;
    var bl: [10]u8 = undefined;
    std.mem.writeInt(u64, bl[0..8], lba512, .little);
    std.mem.writeInt(u16, bl[8..10], sectors512, .little);
    try dev.writeAt(plan.blocklist_offset, &bl);
    dev.file.sync(io_global) catch |e| {
        err("dklilo: the change to {s} may not have been saved: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    out("stage 1 now loads stage 2 from 512-byte sector {d} ({d} sectors)\n", .{ lba512, sectors512 });
    return 0;
}

// ---- main ------------------------------------------------------------------

pub fn main(init: std.process.Init) !u8 {
    io_global = init.io;
    gpa_global = init.gpa;
    arena_global = init.arena.allocator();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return usage();
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        out("dklilo {s}\n", .{build_options.version});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "help") or isHelpFlag(cmd)) {
        if (args.len == 2 or !std.mem.eql(u8, cmd, "help")) {
            out(help_text, .{});
            return 0;
        }
        const c = findCommand(args[2]) orelse {
            err("dklilo: help: unknown command '{s}'\n", .{args[2]});
            return 2;
        };
        out("{s}", .{c.help});
        return 0;
    }
    const known = findCommand(cmd) orelse return usage();
    const rest = switch (try prepare(known, args[2..])) {
        .args => |a| a,
        .help => return 0,
        .bad => return 2,
    };
    if (std.mem.eql(u8, cmd, "check")) return check(rest);
    if (std.mem.eql(u8, cmd, "password")) return passwordCmd(rest);
    if (std.mem.eql(u8, cmd, "install-bios")) return installBios(rest);
    if (std.mem.eql(u8, cmd, "install-uefi")) return installUefi(rest);
    if (std.mem.eql(u8, cmd, "config")) return configCmd(rest);
    if (std.mem.eql(u8, cmd, "mkiso-images")) return mkisoImages(rest);
    if (std.mem.eql(u8, cmd, "isohybrid")) return isohybrid(rest);
    return efiLoader(rest);
}
