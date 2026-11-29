//! Just enough of the PE/COFF format to say which machine a UEFI image is for
//! and whether it carries a signature, from the headers at its start.
//!
//! "Signed" means that the image has an attribute certificate table, which is
//! where `sbsign` and other Authenticode signers put a signature. The
//! signature is not verified: which keys count is up to the firmware of the
//! machine that will run the image.
//!
//! Reference: Microsoft PE Format, "COFF File Header", "Optional Header Data
//! Directories" (entry 4, the Certificate Table, whose address is a file
//! offset) and "The Attribute Certificate Table".

const std = @import("std");

/// The index of the certificate table among the data directories.
const certificate_directory = 4;
/// A certificate entry's own header (`WIN_CERTIFICATE`).
const certificate_header = 8;

pub const Info = struct {
    machine: u16,
    signed: bool,
};

fn read(comptime T: type, bytes: []const u8, at: u64) ?T {
    if (at > bytes.len or @sizeOf(T) > bytes.len - at) return null;
    return std.mem.readInt(T, bytes[@intCast(at)..][0..@sizeOf(T)], .little);
}

/// `head` is the start of the file, at least all its headers (4 KiB is plenty
/// for any loader), and `file_len` the length of the whole file. Null if this
/// is not a PE image.
pub fn inspect(head: []const u8, file_len: u64) ?Info {
    if (!std.mem.startsWith(u8, head, "MZ")) return null;
    const pe: u64 = read(u32, head, 0x3C) orelse return null;
    const signature = read(u32, head, pe) orelse return null;
    if (signature != std.mem.readInt(u32, "PE\x00\x00", .little)) return null;
    const machine = read(u16, head, pe + 4) orelse return null;
    const optional_size = read(u16, head, pe + 20) orelse return null;
    const optional = pe + 24;
    // Where the count of data directories is, in a PE32 and a PE32+ header;
    // the directories follow it.
    const count_at: u64 = switch (read(u16, head, optional) orelse return null) {
        0x10B => 92,
        0x20B => 108,
        else => return null,
    };
    const count = read(u32, head, optional + count_at) orelse return null;
    var info: Info = .{ .machine = machine, .signed = false };
    const entry = count_at + 4 + 8 * certificate_directory;
    if (count <= certificate_directory or entry + 8 > optional_size) return info;
    const offset: u64 = read(u32, head, optional + entry) orelse return null;
    const size: u64 = read(u32, head, optional + entry + 4) orelse return null;
    info.signed = offset > 0 and size > certificate_header and offset <= file_len and size <= file_len - offset;
    return info;
}

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

/// The headers of a PE32+ (or PE32) image with 16 data directories.
fn fakeImage(wide: bool, cert_offset: u32, cert_size: u32) [512]u8 {
    var b = std.mem.zeroes([512]u8);
    @memcpy(b[0..2], "MZ");
    std.mem.writeInt(u32, b[0x3C..0x40], 0x80, .little);
    @memcpy(b[0x80..0x84], "PE\x00\x00");
    std.mem.writeInt(u16, b[0x84..0x86], 0x8664, .little);
    const count_at: usize = if (wide) 108 else 92;
    std.mem.writeInt(u16, b[0x80 + 20 ..][0..2], @intCast(count_at + 4 + 16 * 8), .little);
    const opt = 0x80 + 24;
    std.mem.writeInt(u16, b[opt..][0..2], if (wide) 0x20B else 0x10B, .little);
    std.mem.writeInt(u32, b[opt + count_at ..][0..4], 16, .little);
    std.mem.writeInt(u32, b[opt + count_at + 4 + 32 ..][0..4], cert_offset, .little);
    std.mem.writeInt(u32, b[opt + count_at + 4 + 36 ..][0..4], cert_size, .little);
    return b;
}

test "a certificate table that lies within the file means signed" {
    for ([_]bool{ false, true }) |wide| {
        const unsigned = fakeImage(wide, 0, 0);
        try testing.expectEqual(Info{ .machine = 0x8664, .signed = false }, inspect(&unsigned, 4096).?);
        const signed = fakeImage(wide, 4096, 1000);
        try testing.expect(inspect(&signed, 5096).?.signed);
        // Cut off: the table reaches past the end.
        try testing.expect(!inspect(&signed, 5095).?.signed);
        try testing.expect(!inspect(&signed, 100).?.signed);
        // No room for more than the entry's header.
        const hollow = fakeImage(wide, 4096, 8);
        try testing.expect(!inspect(&hollow, 8192).?.signed);
    }
}

test "what is not a PE image" {
    try testing.expect(inspect("", 0) == null);
    try testing.expect(inspect("MZ", 2) == null);
    var b = fakeImage(true, 0, 0);
    b[0x80] = 'N';
    try testing.expect(inspect(&b, b.len) == null);
    b = fakeImage(true, 0, 0);
    std.mem.writeInt(u32, b[0x3C..0x40], 0xFFFF_FFFF, .little);
    try testing.expect(inspect(&b, b.len) == null);
    // Headers cut short at every length: never out of bounds.
    const whole = fakeImage(true, 4096, 1000);
    for (0..whole.len) |n| _ = inspect(whole[0..n], 8192);
}
