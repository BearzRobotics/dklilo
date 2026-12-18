//! `bls =` entries: menu entries made at boot from a directory of Boot Loader
//! Specification files, so that a system which installs its kernels under new
//! names (ostree: Bazzite, Fedora Atomic) keeps booting without anything being
//! rewritten for dklilo.
//!
//! Specification: UAPI Group Boot Loader Specification, "Type #1" entries
//! (https://uapi-group.org/specifications/specs/boot_loader_specification/).
//! Read here: `title`, `version`, `linux`, `initrd` and `options`. Paths in an
//! entry are from the top of the filesystem (or btrfs subvolume) that holds
//! the directory. Not read: `devicetree`, `efi`, `architecture`, boot counting.
//! Variables (`$kernelopts`), which only GRUB's scripts define, are dropped.

const std = @import("std");
const config = @import("config.zig");
const volumes = @import("volumes.zig");

/// Entry files read from one directory; more are ignored.
const max_files = 32;
/// The largest entry file read.
const max_file = 16 * 1024;

/// One parsed entry file. Slices point into the text given to `parseEntry`,
/// except `options` and `initrds`, which the caller owns.
pub const Entry = struct {
    title: []const u8 = "",
    version: []const u8 = "",
    linux: []const u8,
    initrds: []const []const u8,
    options: []const u8,
};

/// Parses one entry file. Null: it names no kernel.
pub fn parseEntry(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?Entry {
    var title: []const u8 = "";
    var version: []const u8 = "";
    var linux: []const u8 = "";
    var initrds: std.ArrayList([]const u8) = .empty;
    var options: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const end = std.mem.indexOfAny(u8, line, " \t") orelse continue;
        const key = line[0..end];
        const value = std.mem.trim(u8, line[end..], " \t");
        if (std.mem.eql(u8, key, "title")) {
            title = value;
        } else if (std.mem.eql(u8, key, "version")) {
            version = value;
        } else if (std.mem.eql(u8, key, "linux")) {
            linux = value;
        } else if (std.mem.eql(u8, key, "initrd")) {
            var words = std.mem.tokenizeAny(u8, value, " \t");
            while (words.next()) |w| if (w[0] != '$') try initrds.append(arena, w);
        } else if (std.mem.eql(u8, key, "options")) {
            var words = std.mem.tokenizeAny(u8, value, " \t");
            while (words.next()) |w| {
                if (w[0] == '$') continue;
                if (options.items.len > 0) try options.append(arena, ' ');
                try options.appendSlice(arena, w);
            }
        }
    }
    if (linux.len == 0) return null;
    return .{ .title = title, .version = version, .linux = linux, .initrds = initrds.items, .options = options.items };
}

/// Compares version strings: runs of digits by their value, the rest byte by
/// byte. A simplification of UAPI's Version Format Specification that agrees
/// with it for plain numbers and kernel releases.
pub fn compareVersions(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            var ie = i;
            var je = j;
            while (ie < a.len and std.ascii.isDigit(a[ie])) ie += 1;
            while (je < b.len and std.ascii.isDigit(b[je])) je += 1;
            const x = std.mem.trimStart(u8, a[i..ie], "0");
            const y = std.mem.trimStart(u8, b[j..je], "0");
            if (x.len != y.len) return std.math.order(x.len, y.len);
            const o = std.mem.order(u8, x, y);
            if (o != .eq) return o;
            i = ie;
            j = je;
        } else {
            if (a[i] != b[j]) return std.math.order(a[i], b[j]);
            i += 1;
            j += 1;
        }
    }
    return std.math.order(a.len - i, b.len - j);
}

const Found = struct { file: []const u8, entry: Entry };

fn newer(_: void, a: Found, b: Found) bool {
    const v = compareVersions(a.entry.version, b.entry.version);
    if (v != .eq) return v == .gt;
    return compareVersions(a.file, b.file) == .gt;
}

const Names = struct {
    arena: std.mem.Allocator,
    list: [max_files][]const u8 = undefined,
    len: usize = 0,
    failed: bool = false,

    fn add(self: *Names, name: []const u8) bool {
        if (name.len == 0 or name[0] == '.' or !std.ascii.endsWithIgnoreCase(name, ".conf")) return false;
        self.list[self.len] = self.arena.dupe(u8, name) catch {
            self.failed = true;
            return true;
        };
        self.len += 1;
        return self.len == max_files;
    }
};

/// Reads the entries of the directory `spec` (a config path, perhaps with a
/// volume prefix), newest first. Everything returned lives in `arena`.
pub fn read(arena: std.mem.Allocator, set: *volumes.Set, default: *volumes.Volume, spec: []const u8, subvol: ?[]const u8) volumes.Error![]const Found {
    const at = try set.resolve(spec, default);
    const fs = at.vol.filesystem(set.allocator) orelse return error.NoFilesystem;
    try fs.selectSubvolume(subvol);
    const dir = try fs.lookup(at.path);
    var names = Names{ .arena = arena };
    try fs.list(&dir, &names, Names.add);
    if (names.failed) return error.OutOfMemory;

    var found: std.ArrayList(Found) = .empty;
    for (names.list[0..names.len]) |name| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, at.path, "/"), name });
        // One unreadable or oversized file must not hide the others.
        const file = fs.lookup(path) catch continue;
        if (file.is_dir or !file.is_regular or file.size > max_file) continue;
        const text = try arena.alloc(u8, @intCast(file.size));
        const n = fs.readAt(&file, 0, text) catch continue;
        const entry = (try parseEntry(arena, text[0..n])) orelse continue;
        try found.append(arena, .{ .file = name, .entry = entry });
    }
    std.mem.sort(Found, found.items, {}, newer);
    return found.items;
}

/// A `bls` entry that gave no menu entry, and why.
pub const Failure = struct {
    label: []const u8,
    spec: []const u8,
    optional: bool,
    /// `error.NoEntries`: the directory was read and holds none.
    err: anyerror,
};

pub const Report = struct {
    buf: [8]Failure = undefined,
    len: usize = 0,

    pub fn slice(self: *const Report) []const Failure {
        return self.buf[0..self.len];
    }

    fn add(self: *Report, f: Failure) void {
        if (self.len == self.buf.len) return;
        self.buf[self.len] = f;
        self.len += 1;
    }
};

/// Replaces every `bls` entry of `cfg` by one `image` entry for each entry file
/// found: the newest under the entry's label, older ones as `label-2`,
/// `label-3`. An entry whose directory can't be read is left out and reported.
/// The new strings belong to `cfg`.
pub fn expand(cfg: *config.Config, set: *volumes.Set, default: *volumes.Volume, report: *Report) error{OutOfMemory}!void {
    for (cfg.entries) |e| {
        if (e.kind == .bls) break;
    } else return;

    const gpa = cfg.allocator;
    var scratch = std.heap.ArenaAllocator.init(set.allocator);
    defer scratch.deinit();

    var entries: std.ArrayList(config.Entry) = .empty;
    var owned: std.ArrayList([]u8) = .empty;
    var added: std.ArrayList([]const []const u8) = .empty;
    defer added.deinit(gpa);
    errdefer {
        for (added.items) |i| gpa.free(i);
        for (owned.items) |o| gpa.free(o);
        owned.deinit(gpa);
        entries.deinit(gpa);
    }

    for (cfg.entries) |e| {
        if (e.kind != .bls) {
            try entries.append(gpa, e);
            continue;
        }
        const found = read(scratch.allocator(), set, default, e.target, e.subvol) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            report.add(.{ .label = e.label, .spec = e.target, .optional = e.optional, .err = err });
            continue;
        };
        if (found.len == 0) {
            report.add(.{ .label = e.label, .spec = e.target, .optional = e.optional, .err = error.NoEntries });
            continue;
        }
        const prefix = e.target[0 .. e.target.len - config.specPath(e.target).len];
        var number: u32 = 1;
        for (found, 0..) |f, i| {
            var new = e;
            new.kind = .linux;
            if (i > 0) {
                // `alias` names the newest only.
                new.alias = null;
                while (true) {
                    number += 1;
                    const label = try keep(gpa, &owned, "{s}-{d}", .{ e.label, number });
                    if (cfg.find(label) == null) {
                        new.label = label;
                        break;
                    }
                }
            }
            new.target = try keep(gpa, &owned, "{s}{s}", .{ prefix, f.entry.linux });
            const initrds = try gpa.alloc([]const u8, f.entry.initrds.len);
            added.append(gpa, initrds) catch |err| {
                gpa.free(initrds);
                return err;
            };
            for (f.entry.initrds, initrds) |from, *to| to.* = try keep(gpa, &owned, "{s}{s}", .{ prefix, from });
            new.initrds = initrds;
            const extra = e.append orelse "";
            new.append = try keep(gpa, &owned, "{s}{s}{s}", .{ f.entry.options, if (f.entry.options.len > 0 and extra.len > 0) " " else "", extra });
            try entries.append(gpa, new);
        }
    }

    const all_owned = try gpa.alloc([]u8, cfg.owned.len + owned.items.len);
    errdefer gpa.free(all_owned);
    @memcpy(all_owned[0..cfg.owned.len], cfg.owned);
    @memcpy(all_owned[cfg.owned.len..], owned.items);
    const new_entries = try entries.toOwnedSlice(gpa);
    owned.deinit(gpa);
    gpa.free(cfg.owned);
    gpa.free(cfg.entries);
    cfg.owned = all_owned;
    cfg.entries = new_entries;
}

fn keep(gpa: std.mem.Allocator, owned: *std.ArrayList([]u8), comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
    const s = try std.fmt.allocPrint(gpa, fmt, args);
    owned.append(gpa, s) catch |e| {
        gpa.free(s);
        return e;
    };
    return s;
}

const testing = std.testing;

test "an ostree entry file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const e = (try parseEntry(arena.allocator(),
        \\title Bazzite 43 (ostree:0)
        \\version 2
        \\options rd.luks.options=discard $kernelopts root=UUID=ab rw
        \\options ostree=/ostree/boot.1/default/ff/0
        \\linux /ostree/default-ff/vmlinuz-6.17
        \\initrd /ostree/default-ff/initramfs-6.17.img
        \\
    )).?;
    try testing.expectEqualStrings("2", e.version);
    try testing.expectEqualStrings("/ostree/default-ff/vmlinuz-6.17", e.linux);
    try testing.expectEqual(@as(usize, 1), e.initrds.len);
    try testing.expectEqualStrings("rd.luks.options=discard root=UUID=ab rw ostree=/ostree/boot.1/default/ff/0", e.options);
    try testing.expectEqual(@as(?Entry, null), try parseEntry(arena.allocator(), "title x\nefi /a.efi\n"));
}

test "versions compare by number" {
    try testing.expectEqual(std.math.Order.gt, compareVersions("10", "9"));
    try testing.expectEqual(std.math.Order.gt, compareVersions("6.17.10-200", "6.17.9-200"));
    try testing.expectEqual(std.math.Order.lt, compareVersions("6.17", "6.17.1"));
    try testing.expectEqual(std.math.Order.eq, compareVersions("007", "7"));
}
