//! UEFI loader. Finds `dklilo.conf` on the boot disk with dklilo's own
//! filesystem code (through `BlockIo`), shows the menu, then starts the
//! chosen Linux kernel as an EFI application (its EFI stub). The initramfs is
//! handed over through a `LoadFile2` protocol on the well-known
//! `LINUX_EFI_INITRD_MEDIA_GUID` device path, which kernels since 5.8 use.
//!
//! With Secure Boot on, the firmware checks every image's signature inside
//! `LoadImage`. dklilo adds no way around a refusal, and restricts what can be
//! typed at its menu (docs/secure-boot.md).
//!
//! Disk reads, `LoadImage` and `StartImage` are called directly, not through
//! Zig's wrappers: those turn the firmware's status into a few error names,
//! which loses what a report of a failure needs.

const std = @import("std");
const uefi = std.os.uefi;
const common = @import("common");
const Console = common.console.Console;
const Key = common.console.Key;

const BlockIo = uefi.protocol.BlockIo;
const DevicePath = uefi.protocol.DevicePath;
const LoadedImage = uefi.protocol.LoadedImage;
const Status = uefi.Status;
const Guid = uefi.Guid;
const cc = uefi.cc;

const allocator = uefi.pool_allocator;

/// A failed safety check: say what it was and leave. The firmware can then try
/// its next boot option, which a hang would not let it do.
pub const panic = std.debug.FullPanic(crash);

var crashing = false;

fn crash(message: []const u8, address: ?usize) noreturn {
    @branchHint(.cold);
    if (!crashing) { // not again if reporting it fails too
        crashing = true;
        say("\r\ndklilo: internal error: {s} (at 0x{x})\r\n", .{ message, address orelse @returnAddress() });
        if (uefi.system_table.boot_services) |bs| {
            bs.stall(10_000_000) catch {}; // time to read it
            bs.exit(uefi.handle, .aborted, null) catch {};
        }
    }
    while (true) {}
}

// ---- console ---------------------------------------------------------------

const UefiConsole = struct {
    const vt = Console.VTable{
        .clear = clear,
        .moveTo = moveTo,
        .setHighlight = setHighlight,
        .setAttr = setAttr,
        .puts = puts,
        .getKey = getKey,
        .size = size,
    };
    var dummy: u8 = 0;

    fn console() Console {
        return .{ .ctx = &dummy, .vtable = &vt };
    }

    fn out() *uefi.protocol.SimpleTextOutput {
        return uefi.system_table.con_out.?;
    }

    fn clear(_: *anyopaque) void {
        out().clearScreen() catch {};
        out().enableCursor(true) catch {};
    }
    fn moveTo(_: *anyopaque, row: u16, col: u16) void {
        out().setCursorPosition(col, row) catch {};
    }
    fn setHighlight(_: *anyopaque, on: bool) void {
        const attr: uefi.protocol.SimpleTextOutput.Attribute = if (on)
            .{ .foreground = .black, .background = .lightgray }
        else
            .{};
        out().setAttribute(attr) catch {};
    }
    fn setAttr(_: *anyopaque, attr: u8) void {
        out().setAttribute(@bitCast(attr & 0x7F)) catch {};
    }
    fn puts(_: *anyopaque, s: []const u8) void {
        var buf: [129]u16 = undefined;
        var i: usize = 0;
        while (i < s.len) {
            var n = @min(s.len - i, 128);
            // Don't cut a UTF-8 character in two.
            if (i + n < s.len) {
                while (n > 125 and s[i + n] & 0xC0 == 0x80) n -= 1;
            }
            const units = common.console.utf16FromUtf8(&buf, s[i..][0..n]);
            buf[units] = 0;
            _ = out().outputString(@ptrCast(&buf)) catch {};
            i += n;
        }
    }
    fn size(_: *anyopaque) common.console.Size {
        const mode = out().mode.mode;
        const g = out().queryMode(@intCast(mode)) catch return .{ .rows = 25, .cols = 80 };
        return .{ .rows = @intCast(g.rows), .cols = @intCast(g.columns) };
    }
    fn getKey(_: *anyopaque, timeout_ms: ?u32) Key {
        const cin = uefi.system_table.con_in.?;
        const bs = uefi.system_table.boot_services.?;
        var waited: u32 = 0;
        while (true) {
            if (cin.readKeyStroke()) |k| {
                switch (k.scan_code) {
                    0x01 => return .up,
                    0x02 => return .down,
                    0x03 => return .right,
                    0x04 => return .left,
                    0x05 => return .home,
                    0x06 => return .end,
                    0x08 => return .delete,
                    0x17 => return .esc,
                    else => switch (k.unicode_char) {
                        0x0D => return .enter,
                        0x08 => return .backspace,
                        0x09 => return .tab,
                        0x20...0x7E => return .{ .char = @intCast(k.unicode_char) },
                        else => return .other,
                    },
                }
            } else |_| {}
            if (timeout_ms) |t| if (waited >= t) return .timeout;
            bs.stall(10_000) catch {};
            waited += 10;
        }
    }
};

/// Switches the display to the mode `res` names, if the firmware has one. Any
/// failure leaves the mode alone.
fn setResolution(res: common.config.Resolution) void {
    const bs = uefi.system_table.boot_services.?;
    const gop = (bs.locateProtocol(uefi.protocol.GraphicsOutput, null) catch null) orelse return;
    var i: u32 = 0;
    while (i < gop.mode.max_mode) : (i += 1) {
        const info = gop.queryMode(i) catch continue;
        if (info.horizontal_resolution != res.width or info.vertical_resolution != res.height) continue;
        if (i != gop.mode.mode) {
            gop.setMode(i) catch return;
            UefiConsole.clear(&UefiConsole.dummy);
        }
        return;
    }
}

// ---- graphics menu -----------------------------------------------------------

/// The `bitmap` menu: the canvas of `common.gfx` shown on the graphics output,
/// scaled up by a whole number and centred.
const GfxMenu = struct {
    gop: *uefi.protocol.GraphicsOutput,
    scale: u32,
    x0: usize,
    y0: usize,
    /// The scaled rows being shown.
    buf: []u32,
    screen: common.gfx.Screen,

    fn flush(ctx: *anyopaque, canvas: []const u32, y0: u32, y1: u32) void {
        const self: *GfxMenu = @ptrCast(@alignCast(ctx));
        const s = self.scale;
        common.gfx.scaleRows(self.buf, canvas, y0, y1, s);
        const px: [*]uefi.protocol.GraphicsOutput.BltPixel = @ptrCast(self.buf.ptr);
        self.gop.blt(px, .blt_buffer_to_video, 0, 0, self.x0, self.y0 + y0 * s, common.gfx.width * s, (y1 - y0) * s, 0) catch {};
    }

    fn getKey(_: *anyopaque, timeout_ms: ?u32) common.console.Key {
        return UefiConsole.getKey(&UefiConsole.dummy, timeout_ms);
    }
};

/// Why the graphics menu is not used; the text menu follows.
fn gfxFailed(comptime fmt: []const u8, args: anytype) ?*GfxMenu {
    say("bitmap: " ++ fmt ++ ", showing the text menu\r\n", args);
    _ = UefiConsole.getKey(&UefiConsole.dummy, 2500);
    return null;
}

/// Sets up the graphics menu for `cfg.bitmap`, or says why it can't be.
fn openGfx(set: *common.volumes.Set, vol: *common.volumes.Volume, cfg: *const common.config.Config) ?*GfxMenu {
    const spec = cfg.bitmap orelse return null;
    const bs = uefi.system_table.boot_services.?;
    const gop = (bs.locateProtocol(uefi.protocol.GraphicsOutput, null) catch null) orelse return gfxFailed("no graphics output", .{});
    const info = gop.mode.info;
    const w = info.horizontal_resolution;
    const h = info.vertical_resolution;
    const scale = common.gfx.scaleFor(w, h);
    if (scale == 0) return gfxFailed("the screen ({d}x{d}) is smaller than 640x480", .{ w, h });
    const data = set.readSpec(vol, spec, null) catch |e| return gfxFailed("cannot read {s}: {s}", .{ spec, @errorName(e) });
    defer allocator.free(data);
    var bmp = common.gfx.decodeBmp(allocator, data) catch |e| return gfxFailed("{s}: {s}", .{ spec, @errorName(e) });
    defer bmp.deinit(allocator);

    const self = allocator.create(GfxMenu) catch return gfxFailed("out of memory", .{});
    const buf = allocator.alloc(u32, common.gfx.width * common.gfx.height * scale * scale) catch return gfxFailed("out of memory", .{});
    self.* = .{
        .gop = gop,
        .scale = scale,
        .x0 = (w - common.gfx.width * scale) / 2,
        .y0 = (h - common.gfx.height * scale) / 2,
        .buf = buf,
        .screen = undefined,
    };
    self.screen = common.gfx.Screen.init(allocator, .{ .ctx = self, .flush = GfxMenu.flush, .getKey = GfxMenu.getKey }, bmp) catch return gfxFailed("out of memory", .{});
    // Black around the picture, and no text cursor over it.
    var black = uefi.protocol.GraphicsOutput.BltPixel{ .blue = 0, .green = 0, .red = 0 };
    gop.blt(@ptrCast(&black), .blt_video_fill, 0, 0, 0, 0, w, h, 0) catch {};
    UefiConsole.out().enableCursor(false) catch {};
    return self;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print(fmt, args) catch {}; // a long message is cut short, not dropped
    UefiConsole.puts(&UefiConsole.dummy, w.buffered());
}

// ---- block devices ---------------------------------------------------------

/// A disk read through the firmware's BlockIo. Reads go through an aligned
/// bounce buffer when the caller's buffer doesn't satisfy `io_align`.
const UefiDisk = struct {
    bio: *BlockIo,
    bounce: []align(4096) u8,
    /// The disk's number in the volume set, for messages.
    index: usize,

    const bounce_size = 256 * 1024;

    fn blockDev(self: *UefiDisk) common.blockdev.BlockDev {
        return .{
            .ctx = self,
            .readSectorsFn = read,
            .sector_size = self.bio.media.block_size,
            .sector_count = self.bio.media.last_block + 1,
        };
    }

    fn read(ctx: *anyopaque, lba: u64, buf: []u8) common.blockdev.Error!void {
        const self: *UefiDisk = @ptrCast(@alignCast(ctx));
        const media = self.bio.media;
        const align_req: usize = @max(media.io_align, 1);
        const bounce: ?[]u8 = if (@intFromPtr(buf.ptr) % align_req == 0) null else self.bounce;
        try common.firmwareread.read(DiskSource{ .disk = self }, lba, media.block_size, buf, bounce);
    }

    /// One `ReadBlocks` call, for `firmwareread`.
    fn firmwareRead(self: *UefiDisk, lba: u64, buf: []u8) Status {
        return self.bio._read_blocks(self.bio, self.bio.media.media_id, lba, buf.len, buf.ptr);
    }
};

const ReadFailure = struct { disk: usize, sector_size: u32, failure: common.firmwareread.Failure };

/// The read attempts that have failed since dklilo started, and the last one.
var failed_reads: u32 = 0;
var last_failure: ?ReadFailure = null;

fn sayReadFailure(r: ReadFailure) void {
    const f = r.failure;
    say("\r\ndisk {d}: reading {d} sectors of {d} bytes at LBA {d}: {s} (status 0x{x}){s}", .{
        r.disk,
        f.blocks,
        r.sector_size,
        f.lba,
        common.firmwareread.statusName(f.status),
        @backingInt(f.status),
        if (f.in_pieces) ", reading it again in smaller pieces\r\n" else "",
    });
    if (!f.in_pieces) say(", attempt {d} of {d}{s}\r\n", .{
        f.attempt,
        common.firmwareread.max_attempts,
        if (f.retrying) ", trying again" else ", giving up",
    });
}

/// Before a kernel takes over the screen: the menu may have cleared the
/// messages about failed reads, and a boot that works after a retry would
/// otherwise hide them. Repeats the last one and leaves it up.
fn showReadFailures(bs: *uefi.tables.BootServices) void {
    const last = last_failure orelse return;
    say("\r\nwarning: disk read attempts that failed since dklilo started: {d}. The last:", .{failed_reads});
    sayReadFailure(last);
    bs.stall(5_000_000) catch {};
}

/// How `firmwareread` reaches the firmware for one disk.
const DiskSource = struct {
    disk: *UefiDisk,

    pub fn read(self: DiskSource, lba: u64, buf: []u8) Status {
        return self.disk.firmwareRead(lba, buf);
    }

    /// Once a read has failed, every call is put on the screen before it is
    /// made and marked when it returns: if the firmware never returns, the
    /// last line says from which call.
    pub fn asking(self: DiskSource, a: common.firmwareread.Attempt) void {
        if (failed_reads == 0) return;
        say("disk {d}: {d} sectors at LBA {d}, attempt {d}... ", .{ self.disk.index, a.blocks, a.lba, a.attempt });
    }

    pub fn answered(_: DiskSource, a: common.firmwareread.Attempt) void {
        if (failed_reads == 0) return;
        if (a.attempt == 1) say("ok\r\n", .{}) else say("ok, the retry worked\r\n", .{});
    }

    pub fn failed(self: DiskSource, f: common.firmwareread.Failure) void {
        const seen = ReadFailure{ .disk = self.disk.index, .sector_size = self.disk.bio.media.block_size, .failure = f };
        failed_reads +|= 1;
        last_failure = seen;
        sayReadFailure(seen);
    }

    pub fn pause(_: DiskSource, microseconds: usize) void {
        uefi.system_table.boot_services.?.stall(microseconds) catch {};
    }
};

/// Bytes of a device path without its terminating end node.
fn pathPrefix(p: *const DevicePath) []const u8 {
    const total = p.size();
    const bytes: [*]const u8 = @ptrCast(p);
    return bytes[0..total -| 4];
}

/// A bounce buffer aligned for the device. Pages are aligned to 4 KiB, so a
/// stricter device gets extra room to move the start into.
fn alignedBounce(bs: *uefi.tables.BootServices, io_align: usize) ?[]align(4096) u8 {
    const extra = if (io_align > 4096) io_align else 0;
    const pages = bs.allocatePages(.any, .boot_services_data, (UefiDisk.bounce_size + extra) / 4096) catch return null;
    const start: [*]u8 = @ptrCast(pages.ptr);
    const skip = std.mem.alignForward(usize, @intFromPtr(start), @max(io_align, 4096)) - @intFromPtr(start);
    return @alignCast(start[skip..][0..UefiDisk.bounce_size]);
}

// ---- device tree ------------------------------------------------------------

const device_tree_guid align(8) = Guid{
    .time_low = 0xb1b621d5,
    .time_mid = 0xf19c,
    .time_high_and_version = 0x41a5,
    .clock_seq_high_and_reserved = 0x83,
    .clock_seq_low = 0x0b,
    .node = .{ 0xd9, 0x15, 0x2c, 0x69, 0xaa, 0xe0 },
};

/// Moves the firmware's device tree (the `EFI_DTB_TABLE_GUID` configuration
/// table, present on ARM and RISC-V machines) into memory we allocate, and
/// publishes the copy. On edk2's RISC-V "virt" platform the tree sits inside
/// the range the firmware's own stack grows through, and dklilo's deeper call
/// chains overwrite it, so the kernel's EFI stub then rejects it ("Invalid
/// header detected on UEFI supplied FDT") and cannot boot. The copy is made
/// first thing, before the stack is used deeply. Harmless where the tree is
/// not at risk, and a no-op where there is none (x86).
fn protectDeviceTree(bs: *uefi.tables.BootServices) void {
    const st = uefi.system_table;
    var i: usize = 0;
    while (i < st.number_of_table_entries) : (i += 1) {
        const t = st.configuration_table[i];
        if (!std.meta.eql(t.vendor_guid, device_tree_guid)) continue;
        const src: [*]const u8 = @ptrCast(t.vendor_table);
        // flattened device tree header: magic 0xd00dfeed, then totalsize (both big-endian)
        if (std.mem.readInt(u32, src[0..4], .big) != 0xd00dfeed) return;
        const size = std.mem.readInt(u32, src[4..8], .big);
        if (size < 40 or size > 4 << 20) return;
        // The operating system may reclaim boot services memory; the table
        // has to stay (the type for tables it frees once it has read them).
        const pages = bs.allocatePages(.any, .acpi_reclaim_memory, (size + 4095) / 4096) catch return;
        const dst: [*]u8 = @ptrCast(pages.ptr);
        @memcpy(dst[0..size], src[0..size]);
        bs.installConfigurationTable(&device_tree_guid, @ptrCast(dst)) catch {};
        return;
    }
}

// ---- initrd via LoadFile2 --------------------------------------------------

const LoadFile2 = extern struct {
    load_file: *const fn (*LoadFile2, ?*const anyopaque, bool, *usize, ?*anyopaque) callconv(cc) Status,

    pub const guid align(8) = Guid{
        .time_low = 0x4006c0c1,
        .time_mid = 0xfcb3,
        .time_high_and_version = 0x403e,
        .clock_seq_high_and_reserved = 0x99,
        .clock_seq_low = 0x6d,
        .node = .{ 0x4a, 0x6c, 0x87, 0x24, 0xe0, 0x6d },
    };
};

/// Vendor-media device path ending in the LINUX_EFI_INITRD_MEDIA_GUID
/// (5568e427-68fc-4f3d-ac74-ca555231cc68), followed by an end node.
const InitrdPath = extern struct {
    node_type: u8 = 0x04, // media
    node_subtype: u8 = 0x03, // vendor
    node_len: [2]u8 = .{ 20, 0 },
    vendor: [16]u8 = .{ 0x27, 0xe4, 0x68, 0x55, 0xfc, 0x68, 0x3d, 0x4f, 0xac, 0x74, 0xca, 0x55, 0x52, 0x31, 0xcc, 0x68 },
    end_type: u8 = 0x7F,
    end_subtype: u8 = 0xFF,
    end_len: [2]u8 = .{ 4, 0 },

    pub const guid align(8) = DevicePath.guid;
};

var initrd_data: []const u8 = &.{};

fn loadInitrd(_: *LoadFile2, _: ?*const anyopaque, boot_policy: bool, size: *usize, buffer: ?*anyopaque) callconv(cc) Status {
    if (boot_policy) return .unsupported;
    if (buffer == null or size.* < initrd_data.len) {
        size.* = initrd_data.len;
        return .buffer_too_small;
    }
    const dst: [*]u8 = @ptrCast(buffer.?);
    @memcpy(dst[0..initrd_data.len], initrd_data);
    size.* = initrd_data.len;
    return .success;
}

var lf2 = LoadFile2{ .load_file = loadInitrd };
var initrd_path = InitrdPath{};

// ---- Secure Boot -----------------------------------------------------------

/// Set once, at the start of `main`.
var secure_boot = false;
/// Set with it; only shown in the menu's title.
var setup_mode = false;

/// Reads a UEFI global variable of one byte. `buf` holds the value, with room
/// to show one that is longer than it should be.
fn readGlobal(name: [*:0]const u16, buf: *[8]u8) common.secureboot.Variable {
    const got = uefi.system_table.runtime_services.getVariable(name, &uefi.tables.global_variable, buf) catch
        return .unreadable;
    const value = got orelse return .absent;
    return .{ .value = value[0] };
}

// ---- starting images -------------------------------------------------------

/// Says why `call` failed on the image `what`, with the firmware's status, and
/// when that is Secure Boot turning the image down, what to do about it.
fn reportImageFailure(call: []const u8, what: []const u8, status: Status) void {
    say("\r\n{s} failed for {s}: {s} (status 0x{x})\r\n", .{
        call, what, common.firmwareread.statusName(status), @backingInt(status),
    });
    if (common.secureboot.isRefusal(secure_boot, status)) say(
        "Secure Boot is on and the firmware refused this image. It is unsigned,\r\n" ++
            "signed with a key the firmware doesn't trust, or forbidden by it (dbx).\r\n" ++
            "Sign it with a key in the firmware's db, or add its key there.\r\n" ++
            "dklilo will not start it any other way.\r\n",
        .{},
    );
}

/// The device path given with an image loaded from memory: a vendor media node
/// of dklilo's own (7d3b6c1e-52a4-4f0b-9c8e-1a6f2b9d4e57). With Secure Boot
/// on, OVMF refuses every buffer that comes with no path, however it is signed
/// (`invalid_parameter`). The path must not look like a firmware volume, whose
/// images edk2 trusts unchecked; this one is on no device, which edk2's
/// `GetImageType` classes as unknown. tests/qemu/l13-secureboot.sh checks that
/// unsigned images loaded this way are refused.
const MemoryImagePath = extern struct {
    node_type: u8 = 0x04, // media
    node_subtype: u8 = 0x03, // vendor
    node_len: [2]u8 = .{ 20, 0 },
    vendor: [16]u8 = .{ 0x1e, 0x6c, 0x3b, 0x7d, 0xa4, 0x52, 0x0b, 0x4f, 0x9c, 0x8e, 0x1a, 0x6f, 0x2b, 0x9d, 0x4e, 0x57 },
    end_type: u8 = 0x7F,
    end_subtype: u8 = 0xFF,
    end_len: [2]u8 = .{ 4, 0 },
};

const memory_image_path = MemoryImagePath{};

/// `LoadImage`, from memory (`data`, with `memory_image_path`) or from `path`.
/// Null if it failed, which has then been reported; no image is left loaded.
fn loadImage(bs: *uefi.tables.BootServices, what: []const u8, path: ?*const DevicePath, data: ?[]const u8) ?uefi.Handle {
    var handle: uefi.Handle = undefined;
    const status = bs._loadImage(
        false,
        uefi.handle,
        path,
        if (data) |d| d.ptr else null,
        if (data) |d| d.len else 0,
        &handle,
    );
    if (status == .success) return handle;
    if (common.secureboot.leavesImageLoaded(status)) _ = bs._unloadImage(handle);
    reportImageFailure("LoadImage", what, status);
    return null;
}

/// `StartImage`. Returns the status: the firmware's if the image wasn't
/// started, else what the image returned. A failure is reported.
fn startImage(bs: *uefi.tables.BootServices, what: []const u8, handle: uefi.Handle) Status {
    var data_size: usize = 0;
    var data: [*]u16 = undefined;
    const status = bs._startImage(handle, &data_size, &data);
    // An image may hand back a message in memory that is then ours to free.
    if (status != .security_violation and status != .invalid_parameter and data_size > 0) {
        bs.freePool(@ptrCast(@alignCast(data))) catch {};
    }
    if (status != .success) reportImageFailure("StartImage", what, status);
    return status;
}

// ---- booting ---------------------------------------------------------------

const BootError = error{ NotFound, ReadFailed, LoadFailed, StartFailed, OutOfMemory };

/// Reads `spec` (a path, maybe with a LABEL=/UUID=/PARTUUID= prefix).
fn readSpec(set: *common.volumes.Set, default: *common.volumes.Volume, spec: []const u8, subvol: ?[]const u8) BootError![]u8 {
    return set.readSpec(default, spec, subvol) catch |e| {
        say("\r\n{s}: {s}", .{ spec, @errorName(e) });
        return if (e == error.NotFound) error.NotFound else error.ReadFailed;
    };
}

fn bootLinux(
    set: *common.volumes.Set,
    default_in: *common.volumes.Volume,
    kernel_spec: []const u8,
    initrd_specs: []const []const u8,
    subvol_in: ?[]const u8,
    iso: ?[]const u8,
    cmdline: []const u8,
) BootError!void {
    const bs = uefi.system_table.boot_services.?;
    // A loopback ISO entry reads the kernel and initramfs from inside the ISO.
    var default = default_in;
    var subvol = subvol_in;
    if (iso) |spec| {
        default = set.isoVolume(default_in, spec, subvol_in) catch |e| {
            say("\r\n{s}: {s}", .{ spec, @errorName(e) });
            return error.NotFound;
        };
        subvol = null;
    }

    say("\r\nLoading {s}...", .{kernel_spec});
    if (set.openFile(default, kernel_spec, subvol)) |o| {
        if (o.fs.needsRecovery()) say("\r\nwarning: that filesystem was not unmounted cleanly; files may be out of date", .{});
    } else |_| {}
    const kernel = try readSpec(set, default, kernel_spec, subvol);
    defer allocator.free(kernel);

    // Concatenate the initramfs files, each padded to 4 bytes so the kernel's
    // cpio unpacker finds the next archive on a boundary.
    var total: usize = 0;
    var parts: std.ArrayList([]u8) = .empty;
    defer {
        for (parts.items) |p| allocator.free(p);
        parts.deinit(allocator);
    }
    for (initrd_specs) |spec| {
        const data = try readSpec(set, default, spec, subvol);
        try parts.append(allocator, data);
        total += std.mem.alignForward(usize, data.len, 4);
    }
    // The initramfs is offered only while this attempt lasts: a kernel that
    // returns must not leave it for the next one.
    var joined: []u8 = &.{};
    defer {
        initrd_data = &.{};
        allocator.free(joined);
    }
    if (total > 0) {
        joined = try allocator.alloc(u8, total);
        var off: usize = 0;
        for (parts.items) |p| {
            @memcpy(joined[off..][0..p.len], p);
            const padded = std.mem.alignForward(usize, p.len, 4);
            @memset(joined[off + p.len ..][0 .. padded - p.len], 0);
            off += padded;
        }
        initrd_data = joined;
    }

    // UTF-16 command line for LoadedImage.load_options.
    const opts = try allocator.alloc(u16, cmdline.len + 1);
    defer allocator.free(opts);
    const units = common.console.utf16FromUtf8(opts, cmdline);
    opts[units] = 0;

    const handle = loadImage(bs, kernel_spec, @ptrCast(&memory_image_path), kernel) orelse return error.LoadFailed;
    // The firmware unloads an application that has run and returned; one that
    // was never started is ours to unload.
    var started = false;
    defer if (!started) {
        _ = bs.unloadImage(handle) catch {};
    };
    const li = (bs.handleProtocol(LoadedImage, handle) catch null) orelse return error.LoadFailed;
    li.load_options = opts.ptr;
    li.load_options_size = @intCast((units + 1) * 2);

    var initrd_handle: ?uefi.Handle = null;
    if (total > 0) {
        initrd_handle = bs.installProtocolInterfaces(null, .{ &initrd_path, &lf2 }) catch |e| {
            say("\r\ninitrd protocol install failed: {s}", .{@errorName(e)});
            return error.LoadFailed;
        };
    }
    defer if (initrd_handle) |h| {
        bs.uninstallProtocolInterfaces(h, .{ &initrd_path, &lf2 }) catch {};
    };

    showReadFailures(bs);
    say("\r\nStarting kernel...\r\n", .{});
    started = true;
    const status = startImage(bs, kernel_spec, handle);
    // These two mean that the image never ran.
    if (status == .security_violation or status == .invalid_parameter) started = false;
    if (status != .success) return error.StartFailed;
}

const SimpleFileSystem = uefi.protocol.SimpleFileSystem;

/// Starts an EFI application stored on a FAT volume the firmware can read
/// (normally the ESP). `windows` means Windows Boot Manager; anything else is
/// taken as the path of an EFI file (`/` or `\\` separated). The image is
/// loaded through its device path, not from memory, because boot managers
/// find their own volume from it.
fn chainEfi(target: []const u8) void {
    const bs = uefi.system_table.boot_services.?;
    const path8 = if (std.mem.eql(u8, target, "windows")) "\\EFI\\Microsoft\\Boot\\bootmgfw.efi" else target;

    var path16: [256:0]u16 = undefined;
    if (path8.len + 1 > path16.len) return;
    var n: usize = 0;
    if (path8.len == 0 or (path8[0] != '/' and path8[0] != '\\')) {
        path16[0] = '\\';
        n = 1;
    }
    for (path8) |c| {
        path16[n] = if (c == '/') '\\' else c;
        n += 1;
    }
    path16[n] = 0;

    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &SimpleFileSystem.guid }) catch null) orelse {
        say("\r\nNo FAT volumes found.", .{});
        return;
    };
    defer bs.freePool(@ptrCast(@alignCast(handles.ptr))) catch {};
    // The volume dklilo was loaded from first (normally the ESP), then the
    // rest of its disk, then other disks: a stick left plugged in must not
    // replace the installed system.
    var found_any = false;
    for ([_]Nearness{ .own_volume, .own_disk, .elsewhere }) |pass| for (handles) |h| {
        if (nearness(bs, h) != pass) continue;
        const sfs = (bs.handleProtocol(SimpleFileSystem, h) catch null) orelse continue;
        const root = sfs.openVolume() catch continue;
        const f = root.open(&path16, .read, .{}) catch {
            root.close() catch {};
            continue;
        };
        f.close() catch {};
        root.close() catch {};

        const dp = (bs.handleProtocol(DevicePath, h) catch null) orelse continue;
        const full = dp.createFileDevicePath(allocator, path16[0..n]) catch continue;
        // As long as `createFileDevicePath` allocated it.
        const full_len = dp.size() + 2 * (n + 1) + @sizeOf(DevicePath);
        defer allocator.free(@as([*]const u8, @ptrCast(full))[0..full_len]);
        say("\r\nStarting {s}...\r\n", .{path8});
        found_any = true;
        // Another volume may have one that works.
        const img = loadImage(bs, path8, full, null) orelse continue;
        const status = startImage(bs, path8, img);
        if (status == .security_violation) _ = bs._unloadImage(img);
        return;
    };
    if (!found_any) say("\r\n{s} not found on any FAT volume.", .{path8});
}

/// Device paths (without their end nodes) of the volume dklilo was loaded
/// from and of the disk it is on, where the firmware says.
var own_volume_path: ?[]const u8 = null;
var own_disk_path: ?[]const u8 = null;

const Nearness = enum { own_volume, own_disk, elsewhere };

fn nearness(bs: *uefi.tables.BootServices, h: uefi.Handle) Nearness {
    const dp = (bs.handleProtocol(DevicePath, h) catch null) orelse return .elsewhere;
    const path = pathPrefix(dp);
    if (own_volume_path) |own| if (std.mem.eql(u8, own, path)) return .own_volume;
    if (own_disk_path) |disk| if (std.mem.startsWith(u8, path, disk)) return .own_disk;
    return .elsewhere;
}

/// The text of `message`, or nothing if there is none or it can't be read.
fn readMessage(set: *common.volumes.Set, vol: *common.volumes.Volume, cfg: *const common.config.Config) []const u8 {
    const spec = cfg.message orelse return "";
    const text = set.readSpec(vol, spec, null) catch return "";
    return text[0..@min(text.len, 65535)];
}

pub fn main() void {
    const bs = uefi.system_table.boot_services.?;
    protectDeviceTree(bs);
    bs.setWatchdogTimer(0, 0, null) catch {};
    const con = UefiConsole.console();
    var variable: [8]u8 = undefined;
    secure_boot = common.secureboot.enforcing(readGlobal(std.unicode.utf8ToUtf16LeStringLiteral("SecureBoot"), &variable));
    setup_mode = common.secureboot.inSetupMode(readGlobal(std.unicode.utf8ToUtf16LeStringLiteral("SetupMode"), &variable));

    var set = common.volumes.Set.init(allocator);
    var boot_disk: ?usize = null;

    // Which disk are we on? Our own partition's device path starts with the
    // disk's device path.
    var self_path: ?[]const u8 = null;
    if (bs.handleProtocol(LoadedImage, uefi.handle) catch null) |me| {
        if (me.device_handle) |dh| {
            if (bs.handleProtocol(DevicePath, dh) catch null) |p| self_path = pathPrefix(p);
            own_volume_path = self_path;
        }
    }

    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &BlockIo.guid }) catch null) orelse &[_]uefi.Handle{};
    for (handles) |h| {
        const bio = (bs.handleProtocol(BlockIo, h) catch null) orelse continue;
        if (!bio.media.media_present or bio.media.logical_partition) continue;
        const ss = bio.media.block_size;
        if (ss < 512 or ss > common.blockdev.max_sector_size or !std.math.isPowerOfTwo(ss)) continue;
        const io_align: usize = @max(bio.media.io_align, 1);
        if (!std.math.isPowerOfTwo(io_align) or io_align > 1 << 16) continue;
        const bounce = alignedBounce(bs, io_align) orelse continue;
        const disk = allocator.create(UefiDisk) catch continue;
        disk.* = .{ .bio = bio, .bounce = bounce, .index = set.disks };
        const idx = set.addDisk(disk.blockDev()) catch continue;
        if (self_path) |sp| if (bs.handleProtocol(DevicePath, h) catch null) |dp| {
            if (std.mem.startsWith(u8, sp, pathPrefix(dp))) {
                boot_disk = idx;
                own_disk_path = pathPrefix(dp);
            }
        };
    }

    // Config: the boot disk first, then any disk.
    var found = set.findConfig(boot_disk);
    if (found == null and boot_disk != null) found = set.findConfig(null);

    if (found) |f| {
        const text = set.readFile(f.vol, f.path) catch |e| {
            say("cannot read {s}: {s}\r\n", .{ f.path, @errorName(e) });
            _ = con.getKey(3000);
            return manual(&set, con, null);
        };
        var diag = common.config.Diagnostic{};
        var cfg = common.config.parse(allocator, text, &diag) catch |e| {
            say("dklilo.conf line {d}: {s}\r\n", .{ diag.line, @errorName(e) });
            _ = con.getKey(3000);
            return manual(&set, con, null);
        };
        if (cfg.resolution) |res| setResolution(res);
        var report = common.bls.Report{};
        common.bls.expand(&cfg, &set, f.vol, &report) catch {
            say("out of memory reading boot entries\r\n", .{});
            _ = con.getKey(3000);
            return manual(&set, con, &cfg);
        };
        for (report.slice()) |r| say("{s}: {s}: {s}\r\n", .{ r.label, r.spec, @errorName(r.err) });
        if (report.len > 0) _ = con.getKey(3000);
        const picture = openGfx(&set, f.vol, &cfg);
        var failed = false; // from then on, only a key starts anything
        while (true) {
            var cmd: [common.menu.max_cmdline]u8 = undefined;
            const menu_con = if (picture) |g| g.screen.console() else con;
            const ran = common.menu.run(menu_con, &cfg, &cmd, .{
                .after_failure = failed,
                .secure_boot = secure_boot,
                .setup_mode = setup_mode,
                .message = readMessage(&set, f.vol, &cfg),
                .gfx = if (picture) |g| &g.screen else null,
            });
            // Back to the text screen for whatever follows.
            if (picture != null) con.clear();
            const result = ran orelse return manual(&set, con, &cfg);
            failed = true;
            const choice = switch (result) {
                .boot => |choice| choice,
                .manual => {
                    var pbuf: [256]u8 = undefined;
                    if (common.menu.manualPrompt(con, .chosen, &pbuf, &cmd)) |r| {
                        bootLinux(&set, f.vol, r.path, &.{}, null, null, r.cmdline) catch {};
                        say("\r\nBoot failed. Press a key.", .{});
                        _ = con.getKey(null);
                    }
                    continue;
                },
            };
            const entry = cfg.entries[choice.index];
            switch (entry.kind) {
                .linux => {
                    bootLinux(&set, f.vol, entry.target, entry.initrds, entry.subvol, entry.iso, choice.cmdline) catch {};
                    say("\r\nBoot failed. Press a key.", .{});
                    _ = con.getKey(null);
                },
                .bls => unreachable, // replaced by `bls.expand`
                .chain => {
                    chainEfi(entry.target);
                    say("\r\nReturned to dklilo. Press a key.", .{});
                    _ = con.getKey(null);
                },
            }
        }
    }
    if (found == null) reportProbeErrors(&set, con);
    manual(&set, con, null);
}

/// With no configuration found, says which volumes couldn't be looked into.
fn reportProbeErrors(set: *common.volumes.Set, con: Console) void {
    var any = false;
    for (set.vols.items) |v| if (v.probe_error) |e| {
        say("disk {d} partition {d}: {s}\r\n", .{ v.disk, v.number, @errorName(e) });
        any = true;
    };
    if (any) _ = con.getKey(5000);
}

/// No menu to show: let the user type a kernel path and command line. `cfg` is
/// the configuration, if one could be read and parsed. With Secure Boot on this
/// takes its password; without one, dklilo returns to the firmware.
fn manual(set: *common.volumes.Set, con: Console, cfg: ?*const common.config.Config) void {
    if (!common.menu.unlockWithoutMenu(con, cfg, secure_boot)) {
        say("\r\ndklilo: Secure Boot is on, so booting by hand needs the password of a\r\n" ++
            "usable dklilo.conf. Press a key to return to the firmware.\r\n", .{});
        _ = con.getKey(null);
        return;
    }
    var default: ?*common.volumes.Volume = null;
    for (set.vols.items) |*v| if (v.filesystem(allocator) != null) {
        default = v;
        break;
    };
    const vol = default orelse {
        say("dklilo: no readable filesystem found.\r\n", .{});
        _ = con.getKey(null);
        return;
    };
    while (true) {
        var pbuf: [256]u8 = undefined;
        var cbuf: [common.menu.max_cmdline]u8 = undefined;
        const r = common.menu.manualPrompt(con, .no_config, &pbuf, &cbuf) orelse return;
        bootLinux(set, vol, r.path, &.{}, null, null, r.cmdline) catch {};
        say("\r\nBoot failed. Press a key.", .{});
        _ = con.getKey(null);
    }
}
