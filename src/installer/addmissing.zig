//! `dklilo config --add-missing`: appends an entry for every kernel in the
//! boot directory that the configuration does not list yet, and changes
//! nothing else in it. This file is pure (no I/O) so it can be unit-tested;
//! main.zig lists the directory, reads inode numbers and writes the result.

const std = @import("std");
const common = @import("common");
const config = common.config;
const genconfig = @import("genconfig.zig");

/// A kernel file of the boot directory. `id` is its inode number: names with
/// the same one are one file (hard links, as `kernel-keep` makes them).
pub const File = struct {
    name: []const u8,
    id: ?u64 = null,
};

/// The inode number of the file an entry's `image` names, when it is in the
/// boot directory (null: unknown, or not there).
pub const ListedId = ?u64;

/// What to copy from when the configuration has no Linux entry.
pub const Fallback = struct {
    root: []const u8,
    append: []const u8,
};

pub const Input = struct {
    /// The configuration as read, and what the loader's parser made of it.
    text: []const u8,
    cfg: *const config.Config,
    /// `listed_ids[i]` belongs to `cfg.entries[i]`.
    listed_ids: []const ListedId,
    /// Every name in the boot directory; initramfs and microcode files are
    /// found among them.
    names: []const []const u8,
    /// The kernel files among `names`, with their inode numbers.
    files: []const File,
    /// Directory prefix of the paths written, as `dklilo config` writes them.
    prefix: []const u8,
    fallback: ?Fallback = null,
    label_style: genconfig.LabelStyle = .plain,
    os_name: []const u8 = genconfig.default_os_name,
};

pub const Result = struct {
    /// The whole new configuration.
    text: []const u8,
    /// Only what was appended, for showing as a diff.
    block: []const u8,
    labels: []const []const u8,
};

pub const Error = error{
    /// No Linux entry to copy from, and no `--root` and `--append` given.
    NoTemplate,
    /// The entries found in the text are not the ones the parser listed.
    Unreadable,
} || std.mem.Allocator.Error || std.Io.Writer.Error;

/// Keys that belong to the template kernel alone, or to who may boot it.
const own_keys = [_][]const u8{ "image", "label", "optional", "alias", "password", "restricted", "mandatory", "bypass", "iso" };

const Kind = enum { keep, microcode, own_initrd };
const Line = struct { text: []const u8, kind: Kind };

/// One physical line, without its newline, and where the next one starts.
fn lineAt(text: []const u8, pos: usize) struct { line: []const u8, next: usize } {
    const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
    return .{ .line = text[pos..nl], .next = @min(nl + 1, text.len) };
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

fn keyOf(line: []const u8) []const u8 {
    const t = trim(line);
    return trim(if (std.mem.indexOfScalar(u8, t, '=')) |i| t[0..i] else t);
}

/// The value of an `initrd = ...` line: no comment, no quotes.
fn valueOf(line: []const u8) []const u8 {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return "";
    var v = trim(line[eq + 1 ..]);
    if (v.len > 0 and v[0] == '"') {
        const end = std.mem.indexOfScalarPos(u8, v, 1, '"') orelse return v[1..];
        return v[1..end];
    }
    if (std.mem.indexOfScalar(u8, v, '#')) |h| v = trim(v[0..h]);
    return v;
}

/// Whether a line is continued on the next one (see config.zig).
fn continues(line: []const u8) bool {
    const t = trim(line);
    return t.len > 0 and t[0] != '#' and t[t.len - 1] == '\\';
}

/// The lines of the entry whose `image` is on physical line `first` (1-based)
/// and which ends before line `stop` (0: the end of the text), minus its
/// identity, passwords and comments.
fn templateLines(arena: std.mem.Allocator, text: []const u8, first: usize, stop: usize, version: []const u8, out: *std.ArrayList(Line)) !void {
    var pos: usize = 0;
    var no: usize = 1;
    while (no < first and pos < text.len) : (no += 1) pos = lineAt(text, pos).next;
    var skipping_continuation = false;
    while (pos < text.len and (stop == 0 or no < stop)) : (no += 1) {
        const l = lineAt(text, pos);
        pos = l.next;
        const was_continuation = skipping_continuation;
        skipping_continuation = continues(l.line);
        const t = trim(l.line);
        if (t.len == 0 or t[0] == '#') continue;
        if (was_continuation) {
            // The rest of a line that was kept whole (below).
            const last = &out.items[out.items.len - 1];
            if (last.kind == .keep) last.text = try std.fmt.allocPrint(arena, "{s}{s}\n", .{ last.text, l.line });
            continue;
        }
        const key = keyOf(l.line);
        var dropped = false;
        for (own_keys) |k| if (std.mem.eql(u8, key, k)) {
            dropped = true;
        };
        const text_line = try std.fmt.allocPrint(arena, "{s}\n", .{l.line});
        if (dropped) {
            // Its continuation lines are dropped too.
            if (skipping_continuation) try out.append(arena, .{ .text = "", .kind = .microcode });
            continue;
        }
        var kind: Kind = .keep;
        if (std.mem.eql(u8, key, "initrd") and !skipping_continuation) {
            const name = std.fs.path.basename(valueOf(l.line));
            kind = if (genconfig.initrdRank(name, version) != null) .own_initrd else .microcode;
        }
        try out.append(arena, .{ .text = text_line, .kind = kind });
    }
}

fn writeLabel(w: *std.Io.Writer, label: []const u8) !void {
    try w.writeAll("    label = ");
    try genconfig.writeLabelValue(w, label);
    try w.writeAll("\n");
}

/// The label made unique among those in use.
fn uniqueLabel(arena: std.mem.Allocator, used: *std.StringHashMapUnmanaged(void), base: []const u8) ![]const u8 {
    var label = try arena.dupe(u8, base);
    var n: u32 = 2;
    while (used.contains(label)) : (n += 1) label = try std.fmt.allocPrint(arena, "{s} {d}", .{ base, n });
    try used.put(arena, label, {});
    return label;
}

/// The file name of `target` when it is directly under `prefix`.
pub fn nameUnder(prefix: []const u8, target: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, target, prefix)) return null;
    const rest = target[prefix.len..];
    if (rest.len < 2 or rest[0] != '/' or std.mem.indexOfScalar(u8, rest[1..], '/') != null) return null;
    return rest[1..];
}

fn listedPath(prefix: []const u8, target: []const u8, name: []const u8) bool {
    const n = nameUnder(prefix, target) orelse return false;
    return std.mem.eql(u8, n, name);
}

const Group = struct {
    /// The name the entry will use.
    name: []const u8,
    id: ?u64,
};

fn betterName(a: []const u8, b: []const u8) bool {
    const a_old = std.mem.endsWith(u8, a, ".old");
    const b_old = std.mem.endsWith(u8, b, ".old");
    if (a_old != b_old) return a_old;
    if (a.len != b.len) return a.len < b.len;
    return std.mem.lessThan(u8, a, b);
}

fn groupLess(_: void, a: Group, b: Group) bool {
    return genconfig.versionLess({}, .{ .image = a.name, .version = genconfig.versionOf(a.name) }, .{ .image = b.name, .version = genconfig.versionOf(b.name) });
}

/// Returns null when every kernel is listed already.
pub fn merge(arena: std.mem.Allocator, in: Input) Error!?Result {
    // The kernels, one per file whatever the number of its names.
    var groups: std.ArrayList(Group) = .empty;
    for (in.files) |f| {
        if (!genconfig.isKernelName(f.name) or !genconfig.writable(f.name)) continue;
        if (std.mem.endsWith(u8, f.name, ".sig") or std.mem.endsWith(u8, f.name, ".keep-stash")) continue;
        var merged = false;
        if (f.id) |id| for (groups.items) |*g| {
            if (g.id != null and g.id.? == id) {
                if (betterName(f.name, g.name)) g.name = f.name;
                merged = true;
                break;
            }
        };
        if (!merged) try groups.append(arena, .{ .name = f.name, .id = f.id });
    }

    // Uncovered: no entry names the file by path, or as another link to it.
    var missing: std.ArrayList(Group) = .empty;
    for (groups.items) |g| {
        var covered = false;
        for (in.cfg.entries, in.listed_ids) |e, lid| {
            if (e.kind != .linux) continue;
            if (g.id != null and lid != null and g.id.? == lid.?) covered = true;
            for (in.files) |f| {
                if (g.id == null or f.id == null or f.id.? != g.id.?) {
                    if (!std.mem.eql(u8, f.name, g.name)) continue;
                }
                if (listedPath(in.prefix, e.target, f.name)) covered = true;
            }
        }
        if (!covered) try missing.append(arena, g);
    }
    if (missing.items.len == 0) return null;
    std.mem.sort(Group, missing.items, {}, groupLess);

    // The entry to copy: the first Linux one that is a kernel of its own.
    var template: ?usize = null;
    for (in.cfg.entries, 0..) |e, i| {
        if (e.kind != .linux or e.iso != null) continue;
        if (template == null or (in.cfg.entries[template.?].optional and !e.optional)) template = i;
        if (!in.cfg.entries[template.?].optional) break;
    }

    var lines: std.ArrayList(Line) = .empty;
    var base_label: []const u8 = "linux";
    if (template) |ti| {
        const e = in.cfg.entries[ti];
        const stop: usize = if (ti + 1 < in.cfg.entries.len) in.cfg.entries[ti + 1].line else 0;
        base_label = e.label;
        const version = genconfig.versionOf(std.fs.path.basename(e.target));
        try templateLines(arena, in.text, e.line + 1, stop, version, &lines);
    } else if (in.fallback) |fb| {
        try lines.append(arena, .{ .text = try std.fmt.allocPrint(arena, "    root = {s}\n", .{fb.root}), .kind = .keep });
        if (fb.append.len > 0) try lines.append(arena, .{ .text = try std.fmt.allocPrint(arena, "    append = \"{s}\"\n", .{fb.append}), .kind = .keep });
        var ubuf: [2][]const u8 = undefined;
        for (genconfig.findMicrocode(in.names, &ubuf)) |m| {
            var aw: std.Io.Writer.Allocating = .init(arena);
            try aw.writer.writeAll("    initrd = ");
            try genconfig.writePath(&aw.writer, in.prefix, m);
            try lines.append(arena, .{ .text = aw.written(), .kind = .microcode });
        }
    } else return error.NoTemplate;
    var has_initrd = false;
    for (lines.items) |l| if (l.kind != .keep and l.text.len > 0) {
        has_initrd = true;
    };

    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (in.cfg.entries) |e| {
        try used.put(arena, e.label, {});
        if (e.alias) |a| try used.put(arena, a, {});
    }

    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    var labels: std.ArrayList([]const u8) = .empty;
    for (missing.items) |g| {
        const old = std.mem.endsWith(u8, g.name, ".old");
        const release = genconfig.versionOf(g.name);
        const wanted = if (in.label_style == .versioned) blk: {
            // Existing entries are never renamed, so a new one always has
            // company unless it is the only Linux entry there will be.
            var linux_entries: usize = missing.items.len;
            for (in.cfg.entries) |e| if (e.kind == .linux and e.iso == null) {
                linux_entries += 1;
            };
            const stripped = if (old and std.mem.endsWith(u8, release, ".old")) release[0 .. release.len - 4] else release;
            if (old and stripped.len == 0)
                break :blk try std.fmt.allocPrint(arena, "{s} (previous kernel)", .{try genconfig.labelSafe(arena, in.os_name)});
            break :blk try genconfig.versionedLabel(arena, in.os_name, stripped, linux_entries == 1);
        } else if (old)
            try std.fmt.allocPrint(arena, "{s} (previous kernel)", .{base_label})
        else
            try std.fmt.allocPrint(arena, "{s} {s}", .{ base_label, if (release.len > 0) release else g.name });
        const label = try uniqueLabel(arena, &used, wanted);
        try labels.append(arena, label);

        try w.writeAll("\nimage = ");
        try genconfig.writePath(w, in.prefix, g.name);
        try writeLabel(w, label);
        const initramfs = if (old) null else genconfig.findInitrd(in.names, release);
        var placed = false;
        for (lines.items) |l| switch (l.kind) {
            .keep, .microcode => try w.writeAll(l.text),
            .own_initrd => if (!placed) {
                placed = true;
                if (initramfs) |ir| {
                    try w.writeAll("    initrd = ");
                    try genconfig.writePath(w, in.prefix, ir);
                }
            },
        };
        // A template that only has microcode still wants the new initramfs.
        if (!placed and has_initrd) if (initramfs) |ir| {
            try w.writeAll("    initrd = ");
            try genconfig.writePath(w, in.prefix, ir);
        };
        if (old) try w.writeAll("    optional\n");
    }

    // One blank line between the old text and the block.
    const block = aw.written();
    var all: std.Io.Writer.Allocating = .init(arena);
    try all.writer.writeAll(in.text);
    if (in.text.len > 0 and in.text[in.text.len - 1] != '\n') try all.writer.writeAll("\n");
    const had_blank = std.mem.endsWith(u8, in.text, "\n\n");
    const shown = if (had_blank) block[1..] else block;
    try all.writer.writeAll(shown);
    return .{ .text = all.written(), .block = shown, .labels = try labels.toOwnedSlice(arena) };
}

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

fn run(arena: std.mem.Allocator, text: []const u8, names: []const []const u8, ids: []const ?u64, fallback: ?Fallback) !?Result {
    var diag = config.Diagnostic{};
    const cfg = try arena.create(config.Config);
    cfg.* = try config.parse(arena, text, &diag);
    var files: std.ArrayList(File) = .empty;
    for (names, ids) |n, id| try files.append(arena, .{ .name = n, .id = id });
    var listed = try arena.alloc(ListedId, cfg.entries.len);
    for (cfg.entries, 0..) |e, i| {
        listed[i] = null;
        for (names, ids) |n, id| if (listedPath("/boot", e.target, n)) {
            listed[i] = id;
        };
    }
    return merge(arena, .{ .text = text, .cfg = cfg, .listed_ids = listed, .names = names, .files = files.items, .prefix = "/boot", .fallback = fallback });
}

const base_conf =
    "# mine\ntimeout = 50\ndefault = linux\n\nimage = /boot/vmlinuz-A\n    label = linux\n    root = PARTUUID=1\n" ++
    "    initrd = /boot/microcode.img\n    initrd = /boot/initramfs-A.img\n    append = \"ro quiet\"\n    restricted\n\nother = /dev/sda2\n    label = Windows\n";

test "a new kernel is appended and what was there is untouched" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const conf = "timeout = 50\nimage = /boot/vmlinuz-A\n    label = linux\n    root = PARTUUID=1\n    initrd = /boot/microcode.img\n    initrd = /boot/initramfs-A.img\n    restricted\n";
    const r = (try run(a, conf, &.{ "vmlinuz-A", "vmlinuz-B", "initramfs-B.img", "initramfs-A.img" }, &.{ 1, 2, 3, 4 }, null)).?;
    try testing.expect(std.mem.startsWith(u8, r.text, conf));
    try testing.expectEqual(@as(usize, 1), r.labels.len);
    try testing.expectEqualStrings("linux B", r.labels[0]);
    try testing.expect(std.mem.indexOf(u8, r.block, "image = /boot/vmlinuz-B\n") != null);
    try testing.expect(std.mem.indexOf(u8, r.block, "initrd = /boot/microcode.img\n    initrd = /boot/initramfs-B.img\n") != null);
    try testing.expect(std.mem.indexOf(u8, r.block, "restricted") == null);
    // The second run has nothing to do.
    try testing.expect((try run(a, r.text, &.{ "vmlinuz-A", "vmlinuz-B", "initramfs-B.img" }, &.{ 1, 2, 3 }, null)) == null);
}

test "the previous kernel is added once, optional, and its release-named copy is not" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const r = (try run(a, base_conf, &.{ "vmlinuz-A", "vmlinuz-A.old", "vmlinuz-A.0", "vmlinuz-A.keep-stash" }, &.{ 1, 2, 2, 9 }, null)).?;
    try testing.expectEqual(@as(usize, 1), r.labels.len);
    try testing.expectEqualStrings("linux (previous kernel)", r.labels[0]);
    try testing.expect(std.mem.indexOf(u8, r.block, "image = /boot/vmlinuz-A.old\n") != null);
    try testing.expect(std.mem.endsWith(u8, r.block, "    optional\n"));
    try testing.expect(std.mem.indexOf(u8, r.block, "initramfs") == null);
    try testing.expect(std.mem.indexOf(u8, r.block, "A.0") == null);
    var diag = config.Diagnostic{};
    var c = try config.parse(testing.allocator, r.text, &diag);
    defer c.deinit();
    try testing.expectEqual(@as(usize, 3), c.entries.len);
    try testing.expect(c.entries[2].optional and !c.entries[0].optional);
}

test "another name for a listed kernel is not added" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const r = try run(ar.allocator(), base_conf, &.{ "vmlinuz-A", "vmlinuz-7.3" }, &.{ 1, 1 }, null);
    try testing.expect(r == null);
}

test "a file without a final newline, and a Windows entry, keep what they are" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const conf = "image = /boot/vmlinuz-A\n    label = a\n    root = /dev/sda1\nother = /dev/sda2\n    label = Windows";
    const r = (try run(a, conf, &.{ "vmlinuz-A", "vmlinuz-B" }, &.{ 1, 2 }, null)).?;
    try testing.expect(std.mem.startsWith(u8, r.text, conf ++ "\n\nimage = /boot/vmlinuz-B\n"));
    // A template without an initrd gets none.
    try testing.expect(std.mem.indexOf(u8, r.block, "initrd") == null);
}

test "no Linux entry needs --root and --append" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const conf = "other = /dev/sda2\n    label = Windows\n";
    try testing.expectError(error.NoTemplate, run(a, conf, &.{"vmlinuz-A"}, &.{1}, null));
    const r = (try run(a, conf, &.{ "vmlinuz-A", "intel-ucode.img" }, &.{ 1, 2 }, .{ .root = "PARTUUID=9", .append = "ro" })).?;
    try testing.expect(std.mem.indexOf(u8, r.block, "root = PARTUUID=9\n    append = \"ro\"\n    initrd = /boot/intel-ucode.img\n") != null);
}

test "versioned style: new entries are named NAME VERSION, old ones untouched" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const names: []const []const u8 = &.{ "vmlinuz-7.0.1", "vmlinuz-7.1.0", "vmlinuz-7.0.1.old" };
    var diag = config.Diagnostic{};
    const cfg = try a.create(config.Config);
    cfg.* = try config.parse(a, base_conf, &diag);
    var files: std.ArrayList(File) = .empty;
    for (names, 0..) |n, i| try files.append(a, .{ .name = n, .id = i + 10 });
    const listed = [_]ListedId{ null, null };
    const r = (try merge(a, .{ .text = base_conf, .cfg = cfg, .listed_ids = &listed, .names = names, .files = files.items, .prefix = "/boot", .label_style = .versioned, .os_name = "FenrirOS" })).?;
    try testing.expect(std.mem.startsWith(u8, r.text, base_conf));
    try testing.expectEqual(@as(usize, 3), r.labels.len);
    try testing.expectEqualStrings("FenrirOS 7.1.0", r.labels[0]);
    try testing.expectEqualStrings("FenrirOS 7.0.1", r.labels[1]);
    try testing.expectEqualStrings("FenrirOS 7.0.1 2", r.labels[2]);
    var again = try config.parse(a, r.text, null);
    again.deinit();
}

test "versioned style: the only kernel is just the name" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const r = (try run2(a, "timeout = 5\n", &.{"vmlinuz-7.0.1"}, .{ .root = "/dev/sda1", .append = "ro" })).?;
    try testing.expectEqualStrings("FenrirOS", r.labels[0]);
    // Not duplicated on a second run, whatever the label is called.
    try testing.expect((try run2(a, r.text, &.{"vmlinuz-7.0.1"}, .{ .root = "/dev/sda1", .append = "ro" })) == null);
}

fn run2(arena: std.mem.Allocator, text: []const u8, names: []const []const u8, fb: Fallback) !?Result {
    var diag = config.Diagnostic{};
    const cfg = try arena.create(config.Config);
    cfg.* = try config.parse(arena, text, &diag);
    var files: std.ArrayList(File) = .empty;
    for (names, 0..) |n, i| try files.append(arena, .{ .name = n, .id = i + 1 });
    var listed = try arena.alloc(ListedId, cfg.entries.len);
    for (cfg.entries, 0..) |e, i| {
        listed[i] = null;
        for (names, 0..) |n, j| if (listedPath("/boot", e.target, n)) {
            listed[i] = j + 1;
        };
    }
    return merge(arena, .{ .text = text, .cfg = cfg, .listed_ids = listed, .names = names, .files = files.items, .prefix = "/boot", .fallback = fb, .label_style = .versioned, .os_name = "FenrirOS" });
}
