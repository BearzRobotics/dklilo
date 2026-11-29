//! Test tool: enrols Secure Boot keys into a firmware in setup mode, then
//! powers off. It reads `\keys\db.auth`, `\keys\KEK.auth` and
//! `\keys\PK.auth` from the volume it was loaded from: signed variable
//! updates, made by tests/qemu/make-secureboot-keys.sh. PK goes last, because
//! writing it ends setup mode.
//!
//! UEFI Specification 2.10, section 8.2 (authenticated variables) and section
//! 32.3 (the signature databases).

const std = @import("std");
const uefi = std.os.uefi;

/// EFI_IMAGE_SECURITY_DATABASE_GUID (d719b2cb-3d3a-4596-a3bc-dad00e67656f).
const image_security_database align(8) = uefi.Guid{
    .time_low = 0xd719b2cb,
    .time_mid = 0x3d3a,
    .time_high_and_version = 0x4596,
    .clock_seq_high_and_reserved = 0xa3,
    .clock_seq_low = 0xbc,
    .node = .{ 0xda, 0xd0, 0x0e, 0x67, 0x65, 0x6f },
};

const Update = struct {
    file: [*:0]const u16,
    name: [*:0]const u16,
    guid: *const uefi.Guid,
};

const L = std.unicode.utf8ToUtf16LeStringLiteral;

var contents: [16 * 1024]u8 = undefined;

fn say(comptime fmt: []const u8, args: anytype) void {
    var text: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&text, fmt ++ "\r\n", args) catch return;
    var wide: [160:0]u16 = undefined;
    for (line, 0..) |c, i| wide[i] = c;
    wide[line.len] = 0;
    _ = uefi.system_table.con_out.?.outputString(wide[0..line.len :0]) catch {};
}

fn enroll() !void {
    const bs = uefi.system_table.boot_services.?;
    const rs = uefi.system_table.runtime_services;
    const me = (try bs.handleProtocol(uefi.protocol.LoadedImage, uefi.handle)).?;
    const volume = (try bs.handleProtocol(uefi.protocol.SimpleFileSystem, me.device_handle.?)).?;
    const root = try volume.openVolume();
    for ([_]Update{
        .{ .file = L("\\keys\\db.auth"), .name = L("db"), .guid = &image_security_database },
        .{ .file = L("\\keys\\KEK.auth"), .name = L("KEK"), .guid = &uefi.tables.global_variable },
        .{ .file = L("\\keys\\PK.auth"), .name = L("PK"), .guid = &uefi.tables.global_variable },
    }) |u| {
        const file = try root.open(u.file, .read, .{});
        const n = try file.read(&contents);
        try file.close();
        const status = rs._setVariable(u.name, u.guid, .{
            .non_volatile = true,
            .bootservice_access = true,
            .runtime_access = true,
            .time_based_authenticated_write_access = true,
        }, n, &contents);
        if (status != .success) {
            say("ENROLL-FAILED {s} (status 0x{x})", .{ std.enums.tagName(uefi.Status, status) orelse "?", @backingInt(status) });
            return;
        }
    }
    say("ENROLL-OK", .{});
}

pub fn main() void {
    enroll() catch |e| say("ENROLL-FAILED {s}", .{@errorName(e)});
    uefi.system_table.runtime_services.resetSystem(.shutdown, .success, null);
}
