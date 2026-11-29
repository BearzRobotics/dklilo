//! Reads sectors through a UEFI firmware's `ReadBlocks`: in large requests,
//! and if one fails, that part again in small pieces with each tried more than
//! once. The firmware's own status is kept, so that a failure can be reported
//! as the firmware gave it.
//!
//! Some firmware has trouble with large transfers, which the small pieces are
//! for. As a precedent, Linux's EFI stub reads the files named on its command
//! line in 1 MiB pieces on x86 (`handle_cmdline_files` in
//! drivers/firmware/efi/libstub/file.c, which reads through the file protocol
//! rather than `ReadBlocks`).
//!
//! Small pieces are not used from the start because more requests can be worse.
//! With OVMF reading an IDE CD in QEMU under KVM, a request sometimes stays
//! unanswered until the firmware gives up on it, and the drive takes no later
//! one. In 20 boots each of a 50 MiB initramfs, asking for 1 MiB at a time
//! never got through and asking for each file at once did 8 times.
//!
//! The firmware is reached through a `source` so that this can be tested
//! without one. It provides:
//!
//!   read(lba: u64, buf: []u8) uefi.Status        one call to the firmware
//!   asking(Attempt) void                         told before every call
//!   answered(Attempt) void                       told of every call that worked
//!   failed(Failure) void                         told of every failed attempt
//!   pause(microseconds: usize) void              waits before another attempt

const std = @import("std");
const Status = std.os.uefi.Status;

/// The most asked of the firmware in one call. A multiple of every sector size
/// dklilo accepts, as `max_piece` is.
pub const max_request = 64 * 1024 * 1024;

/// The size of the pieces a failed request is read again in. A multiple of
/// every buffer alignment dklilo accepts, so each piece of an aligned buffer
/// is aligned too.
pub const max_piece = 1024 * 1024;

/// The waits before the second and later attempts at a piece, in
/// microseconds. They grow, to give a drive that is spinning up or a USB
/// device that is recovering more time.
const retry_waits = [_]usize{ 100_000, 500_000, 1_000_000 };

/// How many times one piece is asked for before giving up.
pub const max_attempts = retry_waits.len + 1;

/// One call to the firmware, about to be made or just made.
pub const Attempt = struct {
    lba: u64,
    /// Sectors asked for.
    blocks: usize,
    /// 1 for the first attempt at this piece.
    attempt: u8,
};

/// One attempt that failed.
pub const Failure = struct {
    lba: u64,
    /// Sectors asked for.
    blocks: usize,
    status: Status,
    /// 1 for the first attempt at this piece.
    attempt: u8,
    /// Whether these sectors are about to be asked for again.
    retrying: bool,
    /// They will be asked for in pieces of at most `max_piece`.
    in_pieces: bool = false,
};

/// Whether asking again could give another answer. These say that the request
/// or the medium is wrong, which waiting doesn't change. (`media_changed`
/// matters most: what was read so far may be from another disc.)
fn worthRetrying(status: Status) bool {
    return switch (status) {
        .no_media, .media_changed, .invalid_parameter, .bad_buffer_size, .unsupported, .access_denied, .security_violation => false,
        else => true,
    };
}

/// The name of a status, as in the UEFI specification without `EFI_`.
pub fn statusName(status: Status) []const u8 {
    return std.enums.tagName(Status, status) orelse "unknown status";
}

/// Fills `buf` (whole sectors) from `lba`. With `bounce`, the firmware reads
/// into it and the data is copied on, for a `buf` that isn't aligned as the
/// device needs; its size then limits every request. Without, it reads
/// straight into `buf`.
pub fn read(source: anytype, lba: u64, sector_size: u32, buf: []u8, bounce: ?[]u8) error{IoError}!void {
    if (bounce) |b| {
        const limit = @min(b.len, max_piece);
        var done: usize = 0;
        while (done < buf.len) {
            const piece = buf[done..][0..@min(buf.len - done, limit)];
            try readPiece(source, lba + done / sector_size, sector_size, b[0..piece.len]);
            @memcpy(piece, b[0..piece.len]);
            done += piece.len;
        }
        return;
    }
    var done: usize = 0;
    while (done < buf.len) {
        const part = buf[done..][0..@min(buf.len - done, max_request)];
        try readRequest(source, lba + done / sector_size, sector_size, part);
        done += part.len;
    }
}

/// One request of at most `max_request`: whole at first, then in pieces.
fn readRequest(source: anytype, lba: u64, sector_size: u32, target: []u8) error{IoError}!void {
    if (target.len <= max_piece) return readPiece(source, lba, sector_size, target);
    const asked = Attempt{ .lba = lba, .blocks = target.len / sector_size, .attempt = 1 };
    source.asking(asked);
    const status = source.read(lba, target);
    if (status == .success) return source.answered(asked);
    const retrying = worthRetrying(status);
    source.failed(.{
        .lba = lba,
        .blocks = asked.blocks,
        .status = status,
        .attempt = 1,
        .retrying = retrying,
        .in_pieces = retrying,
    });
    if (!retrying) return error.IoError;
    source.pause(retry_waits[0]);
    var done: usize = 0;
    while (done < target.len) {
        const piece = target[done..][0..@min(target.len - done, max_piece)];
        try readPiece(source, lba + done / sector_size, sector_size, piece);
        done += piece.len;
    }
}

fn readPiece(source: anytype, lba: u64, sector_size: u32, target: []u8) error{IoError}!void {
    var attempt: u8 = 1;
    while (true) : (attempt += 1) {
        const asked = Attempt{ .lba = lba, .blocks = target.len / sector_size, .attempt = attempt };
        source.asking(asked);
        const status = source.read(lba, target);
        if (status == .success) return source.answered(asked);
        const retrying = attempt < max_attempts and worthRetrying(status);
        source.failed(.{
            .lba = lba,
            .blocks = target.len / sector_size,
            .status = status,
            .attempt = attempt,
            .retrying = retrying,
        });
        if (!retrying) return error.IoError;
        source.pause(retry_waits[attempt - 1]);
    }
}

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

/// A firmware that reads from a pattern, fails when told to, and records what
/// it was asked.
const FakeSource = struct {
    const sector = 2048;

    /// The statuses of the first calls; later ones succeed.
    script: []const Status = &.{},
    calls: usize = 0,
    largest: usize = 0,
    next_lba: u64 = 0,
    failures: usize = 0,
    last: ?Failure = null,
    paused: usize = 0,
    asked: usize = 0,
    worked: usize = 0,
    /// The attempt number of the last call that worked.
    worked_on: u8 = 0,

    fn asking(self: *FakeSource, _: Attempt) void {
        self.asked += 1;
    }

    fn answered(self: *FakeSource, a: Attempt) void {
        self.worked += 1;
        self.worked_on = a.attempt;
    }

    fn byteAt(offset: u64) u8 {
        return @truncate(offset *% 31 +% offset / sector);
    }

    fn read(self: *FakeSource, lba: u64, buf: []u8) Status {
        defer self.calls += 1;
        self.largest = @max(self.largest, buf.len);
        self.next_lba = lba;
        const status = if (self.calls < self.script.len) self.script[self.calls] else .success;
        if (status != .success) {
            @memset(buf, 0xEE); // a failed read leaves nothing of use
            return status;
        }
        for (buf, 0..) |*b, i| b.* = byteAt(lba * sector + i);
        return .success;
    }

    fn failed(self: *FakeSource, f: Failure) void {
        self.failures += 1;
        self.last = f;
    }

    fn pause(self: *FakeSource, microseconds: usize) void {
        self.paused += microseconds;
    }

    fn expectData(lba: u64, buf: []const u8) !void {
        for (buf, 0..) |b, i| if (b != byteAt(lba * sector + i)) return error.WrongData;
    }
};

test "a large read is asked for at once" {
    const buf = try testing.allocator.alloc(u8, 3 * max_piece + FakeSource.sector);
    defer testing.allocator.free(buf);
    var fw = FakeSource{};
    try read(&fw, 7, FakeSource.sector, buf, null);
    try testing.expectEqual(@as(usize, 1), fw.calls);
    try testing.expectEqual(buf.len, fw.largest);
    try FakeSource.expectData(7, buf);
}

test "no request is larger than the limit" {
    const buf = try testing.allocator.alloc(u8, max_request + FakeSource.sector);
    defer testing.allocator.free(buf);
    var fw = FakeSource{};
    try read(&fw, 7, FakeSource.sector, buf, null);
    try testing.expectEqual(@as(usize, 2), fw.calls);
    try testing.expectEqual(@as(usize, max_request), fw.largest);
    try testing.expectEqual(@as(u64, 7 + max_request / FakeSource.sector), fw.next_lba);
    try FakeSource.expectData(7, buf);
}

test "a large request that fails is read again in pieces" {
    const buf = try testing.allocator.alloc(u8, 3 * max_piece + FakeSource.sector);
    defer testing.allocator.free(buf);
    var fw = FakeSource{ .script = &.{.device_error} };
    try read(&fw, 7, FakeSource.sector, buf, null);
    try testing.expectEqual(@as(usize, 5), fw.calls);
    try testing.expectEqual(@as(usize, 1), fw.failures);
    try testing.expect(fw.last.?.in_pieces);
    try testing.expectEqual(buf.len / FakeSource.sector, fw.last.?.blocks);
    try testing.expectEqual(@as(u64, 7 + 3 * max_piece / FakeSource.sector), fw.next_lba);
    try FakeSource.expectData(7, buf);
}

test "through a bounce buffer, pieces are no larger than it" {
    var buf: [10 * FakeSource.sector]u8 = undefined;
    var bounce: [4 * FakeSource.sector]u8 = undefined;
    var fw = FakeSource{};
    try read(&fw, 3, FakeSource.sector, &buf, &bounce);
    try testing.expectEqual(@as(usize, 3), fw.calls);
    try testing.expectEqual(@as(usize, bounce.len), fw.largest);
    try FakeSource.expectData(3, &buf);
}

test "a failed piece is asked for again, and only that piece" {
    const buf = try testing.allocator.alloc(u8, 2 * max_piece);
    defer testing.allocator.free(buf);
    // The whole request fails, then the second piece fails twice.
    var fw = FakeSource{ .script = &.{ .device_error, .success, .device_error, .timeout } };
    try read(&fw, 0, FakeSource.sector, buf, null);
    try testing.expectEqual(@as(usize, 5), fw.calls);
    try testing.expectEqual(@as(usize, 3), fw.failures);
    try testing.expectEqual(Status.timeout, fw.last.?.status);
    try testing.expectEqual(@as(u8, 2), fw.last.?.attempt);
    try testing.expect(fw.last.?.retrying and !fw.last.?.in_pieces);
    try testing.expectEqual(@as(u64, max_piece / FakeSource.sector), fw.last.?.lba);
    try testing.expectEqual(@as(usize, 2 * retry_waits[0] + retry_waits[1]), fw.paused);
    // Every call is announced, and every one that works is reported, with the
    // attempt it worked on: silence after a retry must not look like success.
    try testing.expectEqual(@as(usize, 5), fw.asked);
    try testing.expectEqual(@as(usize, 2), fw.worked);
    try testing.expectEqual(@as(u8, 3), fw.worked_on);
    try FakeSource.expectData(0, buf);
}

test "giving up keeps the firmware's status" {
    var buf: [FakeSource.sector]u8 = undefined;
    var fw = FakeSource{ .script = &@as([max_attempts]Status, @splat(.device_error)) };
    try testing.expectError(error.IoError, read(&fw, 5, FakeSource.sector, &buf, null));
    try testing.expectEqual(@as(usize, max_attempts), fw.calls);
    try testing.expectEqual(@as(usize, max_attempts), fw.failures);
    try testing.expect(!fw.last.?.retrying);
    try testing.expectEqual(Status.device_error, fw.last.?.status);
    try testing.expectEqual(@as(usize, 1), fw.last.?.blocks);
}

test "a status that waiting can't change is not retried" {
    var buf: [FakeSource.sector]u8 = undefined;
    const large = try testing.allocator.alloc(u8, 2 * max_piece);
    defer testing.allocator.free(large);
    for ([_]Status{ .no_media, .media_changed, .invalid_parameter }) |status| {
        for ([_][]u8{ &buf, large }) |into| {
            var fw = FakeSource{ .script = &.{status} };
            try testing.expectError(error.IoError, read(&fw, 0, FakeSource.sector, into, null));
            try testing.expectEqual(@as(usize, 1), fw.calls);
            try testing.expectEqual(@as(usize, 0), fw.paused);
            try testing.expect(!fw.last.?.in_pieces);
        }
    }
}

test "a status without a name is still reported" {
    try testing.expectEqualStrings("device_error", statusName(.device_error));
    try testing.expectEqualStrings("unknown status", statusName(@fromBackingInt(@intCast(12345))));
}
